# Prometheus exporter of nginx (port 9113), it reads the `stub_status` page given by `--nginx.scrape-uri`
FROM --platform=$BUILDPLATFORM golang:1.27.5 AS builder
ARG TARGETOS
ARG TARGETARCH
# renovate: datasource=github-releases depName=nginx/nginx-prometheus-exporter
ARG NGINX_EXPORTER_VERSION=v1.5.5
RUN apt-get update && apt-get install -y --no-install-recommends upx-ucl=4.2.4-1.1 && \
    git clone --depth 1 --branch "$NGINX_EXPORTER_VERSION" https://github.com/nginx/nginx-prometheus-exporter /src && \
    cd /src && \
    CGO_ENABLED=0 GOOS=${TARGETOS} GOARCH=${TARGETARCH} go build -trimpath \
        -ldflags="-s -w -X github.com/prometheus/common/version.Version=${NGINX_EXPORTER_VERSION#v}" -o /nginx-prometheus-exporter . && \
    upx --best --lzma /nginx-prometheus-exporter

FROM scratch
COPY --from=builder /nginx-prometheus-exporter /nginx-prometheus-exporter
USER 65534:65534
ENTRYPOINT ["/nginx-prometheus-exporter"]
