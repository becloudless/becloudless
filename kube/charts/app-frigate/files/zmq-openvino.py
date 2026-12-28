# The remote detector of Frigate (deployment `frigate-detector`, see the header of values.yaml): the OpenVINO detector of Frigate itself behind the
# protocol of its `zmq` detector (frigate/detectors/plugins/zmq_ipc.py), on a TCP socket. The model is the one given by the environment (by
# default the one of the image, same as the `model` of `cluster.yml`): it is not received from Frigate.
import json
import logging
import os
import sys

import numpy as np
import zmq

sys.path.insert(0, "/opt/frigate")

from frigate.detectors.detector_config import ModelConfig  # noqa: E402
from frigate.detectors.plugins.openvino import OvDetector, OvDetectorConfig  # noqa: E402

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
log = logging.getLogger("zmq-openvino")

model_path = os.environ.get("MODEL_PATH", "/openvino-model/ssdlite_mobilenet_v2.xml")
model_name = os.path.basename(model_path)
detector = OvDetector(
    OvDetectorConfig(
        type="openvino",
        device=os.environ.get("OPENVINO_DEVICE", "GPU"),
        model=ModelConfig(
            path=model_path,
            width=int(os.environ.get("MODEL_WIDTH", "300")),
            height=int(os.environ.get("MODEL_HEIGHT", "300")),
            input_tensor=os.environ.get("MODEL_INPUT_TENSOR", "nhwc"),
            input_pixel_format=os.environ.get("MODEL_INPUT_PIXEL_FORMAT", "bgr"),
            model_type=os.environ.get("MODEL_TYPE", "ssd"),
        ),
    )
)

socket = zmq.Context().socket(zmq.REP)
socket.bind(os.environ.get("ZMQ_ENDPOINT", "tcp://*:5555"))
log.info("serving %s", model_name)

while True:
    frames = socket.recv_multipart()
    try:
        header = json.loads(frames[0])
        if header.get("model_request"):
            available = header.get("model_name") == model_name
            if not available:
                log.error("Frigate asks for the model %s, this detector has %s", header.get("model_name"), model_name)
            socket.send_json({"model_available": available, "model_loaded": available})
        elif header.get("model_data"):
            log.error("Frigate sent the model %s: not supported, set MODEL_PATH", header.get("model_name"))
            socket.send_json({"model_saved": False, "model_loaded": False})
        else:
            tensor = np.frombuffer(frames[1], dtype=header["dtype"]).reshape(header["shape"])
            socket.send(np.ascontiguousarray(detector.detect_raw(tensor), dtype=np.float32).tobytes())
    except Exception:
        log.exception("request failed")
        socket.send(np.zeros((20, 6), np.float32).tobytes())
