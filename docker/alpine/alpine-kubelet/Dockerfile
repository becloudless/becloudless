FROM alpine:3.24.4

RUN apk add --no-cache \
    ca-certificates=20261020-r0 \
    cni-plugins=1.9.1-r4 \
    conntrack-tools=1.4.9-r0 \
    containerd=2.3.9-r0 \
    etcd-ctl=3.6.11-r3 \
    iptables=1.8.13-r0 \
    kubeadm=1.36.8-r0 \
    kubelet=1.36.8-r0 \
    open-iscsi=2.1.12-r0 \
    s6-overlay=3.2.3.0-r0

COPY rootfs/ /

ENTRYPOINT ["/init"]
