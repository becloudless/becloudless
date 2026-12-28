# Prometheus exporter of `scratch-unbound` (port 9167). It reads unbound through its control socket: share the folder
# /run/unbound of the two containers.
FROM --platform=$BUILDPLATFORM golang:1.27.5 AS builder
ARG TARGETOS
ARG TARGETARCH
# renovate: datasource=github-releases depName=letsencrypt/unbound_exporter
ARG UNBOUND_EXPORTER_VERSION=v0.6.0
RUN apt-get update && apt-get install -y --no-install-recommends upx-ucl=4.2.4-1.1 && \
    git clone --depth 1 --branch "$UNBOUND_EXPORTER_VERSION" https://github.com/letsencrypt/unbound_exporter /src && \
    cd /src && \
    CGO_ENABLED=0 GOOS=${TARGETOS} GOARCH=${TARGETARCH} go build -trimpath -ldflags="-s -w" -o /unbound_exporter . && \
    upx --best --lzma /unbound_exporter

FROM scratch
COPY --from=builder /unbound_exporter /unbound_exporter
ENTRYPOINT ["/unbound_exporter", "-unbound.ca", "", "-unbound.cert", "", "-unbound.host", "unix:///run/unbound/unbound.ctl"]
