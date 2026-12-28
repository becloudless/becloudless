# CoreDNS with the plugins of a small DNS server (see rootfs/coredns/main.go) and blocklist, finalize and rrl
FROM --platform=$BUILDPLATFORM golang:1.27.5 AS builder
ARG TARGETOS
ARG TARGETARCH
RUN apt-get update && apt-get install -y --no-install-recommends upx-ucl=4.2.4-1.1
COPY rootfs/coredns /src
RUN cd /src && \
    CGO_ENABLED=0 GOOS=${TARGETOS} GOARCH=${TARGETARCH} go build -trimpath -ldflags="-s -w" -o /coredns . && \
    upx --best --lzma /coredns

FROM scratch
COPY --from=builder /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
COPY --from=builder /coredns /coredns
CMD [ "/coredns", "-conf", "/etc/coredns/Corefile" ]
