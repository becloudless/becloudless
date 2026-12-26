FROM alpine:3.24.4

RUN apk add --no-cache \
    curl=8.23.0-r0 \
    iproute2=7.0.0-r0 \
    iptables=1.8.13-r0 \
    iputils=20250605-r2 \
    speedtest-cli=2.1.3-r8 \
    wireguard-tools=1.0.20260223-r0

# wg genkey | tee privatekey | wg pubkey > publickey

