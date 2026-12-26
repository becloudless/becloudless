# Prometheus exporter of the switches of switchkit (port 9435). Mount its configuration, the targets and their logins, as
# /etc/switchkit/switchkit-exporter.yaml.
FROM --platform=$BUILDPLATFORM golang:1.27.5 AS builder
ARG TARGETOS
ARG TARGETARCH
# renovate: datasource=github-releases depName=becloudless/switchkit
ARG SWITCHKIT_VERSION=v0.0.6
RUN apt-get update && apt-get install -y --no-install-recommends upx-ucl=4.2.4-1.1 && \
    git clone --depth 1 --branch "$SWITCHKIT_VERSION" https://github.com/becloudless/switchkit /src && \
    cd /src && \
    CGO_ENABLED=0 GOOS=${TARGETOS} GOARCH=${TARGETARCH} go build -trimpath -ldflags="-s -w" -o /switchkit-exporter ./prometheus-exporter && \
    upx --best --lzma /switchkit-exporter

FROM scratch
COPY --from=builder /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
COPY --from=builder /switchkit-exporter /switchkit-exporter
USER 65534:65534
ENTRYPOINT ["/switchkit-exporter", "-config", "/etc/switchkit/switchkit-exporter.yaml"]
