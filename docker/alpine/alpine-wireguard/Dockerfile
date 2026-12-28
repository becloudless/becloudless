FROM alpine:3.25.1

RUN apk add --no-cache \
    curl=8.24.0-r0 \
    iproute2=7.3.0-r0 \
    iptables=1.8.13-r0 \
    iputils=20250605-r2 \
    speedtest-cli=2.1.3-r8 \
    wireguard-tools=1.0.20260223-r1

# wg genkey | tee privatekey | wg pubkey > publickey

