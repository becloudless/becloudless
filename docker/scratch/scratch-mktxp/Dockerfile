# MKTXP, the Prometheus exporter of RouterOS (port 49090), for the devices with a small storage: Python without the modules
# MKTXP can not use, compiled files only, the standard library in a zip. Mount its configuration (mktxp.conf, _mktxp.conf) in
# /etc/mktxp. The packages of the target platform are installed in a folder, nothing of them runs: no emulation is needed,
# the python of the builder (the same version) compiles the files.
FROM --platform=$BUILDPLATFORM alpine:3.25.1 AS builder
ARG TARGETARCH
# renovate: datasource=pypi depName=mktxp
ARG MKTXP_VERSION=2.2.0
RUN apk add --no-cache ca-certificates-bundle=20261020-r0 lddtree=1.27-r0 py3-pip=26.2.1-r1 python3=3.14.11-r0 zip=3.0-r13 && \
    case "$TARGETARCH" in amd64) arch=x86_64 ;; arm64) arch=aarch64 ;; *) exit 1 ;; esac && \
    apk add --no-cache --root /pkg --initdb --no-scripts --arch "$arch" --keys-dir "/usr/share/apk/keys/$arch" \
        --repositories-file /etc/apk/repositories python3=3.14.11-r0 && \
    python=$(basename /pkg/usr/lib/python3.*) && \
    cd "/pkg/usr/lib/$python" && \
    rm -rf __phello__ config-* curses dbm ensurepip idlelib pydoc_data site-packages/* sqlite3 test tkinter turtledemo venv && \
    rm -f lib-dynload/_test* lib-dynload/_ctypes_test* lib-dynload/xx* lib-dynload/_curses* lib-dynload/_dbm* \
        lib-dynload/_gdbm* lib-dynload/_sqlite3* lib-dynload/_tkinter* lib-dynload/readline* && \
    pip install --no-cache-dir --no-compile --target site-packages --platform "musllinux_1_2_$arch" \
        --python-version "${python#python}" --only-binary=:all: "mktxp==$MKTXP_VERSION" && \
    rm -rf site-packages/bin && \
    find . -name __pycache__ -prune -exec rm -rf {} + && \
    python3 -m compileall -q -b --invalidation-mode unchecked-hash . && \
    find . -name '*.py' -delete && \
    mkdir -p "/out/usr/lib/$python" && \
    zip -q -r -9 "/out/usr/lib/$(echo "$python" | tr -d .).zip" . -x 'site-packages/*' 'lib-dynload/*' && \
    cp -a lib-dynload site-packages os.pyc "/out/usr/lib/$python/" && \
    cd / && \
    modules=$(cd /pkg && find "usr/lib/$python/lib-dynload" -name '*.so' | sed 's|^|/|') && \
    for f in $(lddtree -R /pkg/ -l "/usr/bin/$python" $modules | grep -v '/lib-dynload/' | sort -u); do \
        mkdir -p "/out$(dirname "${f#/pkg}")" && cp -a "$f" "/out${f#/pkg}" || exit 1; done && \
    ln -s "$python" /out/usr/bin/python3 && \
    install -D -m 644 /etc/ssl/certs/ca-certificates.crt /out/etc/ssl/cert.pem && \
    mkdir -p /out/etc/mktxp /out/tmp && \
    chown 100:101 /out/etc/mktxp && \
    chmod 1777 /out/tmp && \
    printf 'root:x:0:0::/root:/sbin/nologin\nmktxp:x:100:101::/etc/mktxp:/sbin/nologin\n' > /out/etc/passwd && \
    printf 'root:x:0:\nmktxp:x:101:\n' > /out/etc/group

FROM scratch
COPY --from=builder /out /
# else the errors stay in the buffer of python and never reach the log of the container
ENV PYTHONUNBUFFERED=1
USER 100:101
ENTRYPOINT ["/usr/bin/python3", "-c", "from mktxp.cli.dispatch import main; main()", "--cfg-dir", "/etc/mktxp"]
CMD ["export"]
