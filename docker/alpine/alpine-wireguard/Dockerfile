FROM alpine:3.25.1

RUN apk add --no-cache \
    curl \
    iproute2 \
    iptables \
    iputils \
    speedtest-cli \
    wireguard-tools

# wg genkey | tee privatekey | wg pubkey > publickey

