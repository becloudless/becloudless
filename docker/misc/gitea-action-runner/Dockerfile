FROM gitea/act_runner:0.6.1

RUN apk add --no-cache docker=29.5.2-r0 nodejs=24.24.0-r0

ENV DOCKER_HOST=tcp://localhost:2376/
ENV DOCKER_TLS_CERTDIR="/certs"
ENV DOCKER_TLS_VERIFY=1
ENV DOCKER_CERT_PATH="/certs/client"

ADD start.sh /
ENTRYPOINT ["/start.sh"]
