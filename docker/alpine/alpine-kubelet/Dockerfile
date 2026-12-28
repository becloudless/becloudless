FROM alpine:3.24.4

RUN apk add --no-cache \
    ca-certificates \
    cni-plugins \
    conntrack-tools \
    containerd \
    etcd-ctl \
    iptables \
    kubeadm \
    kubelet \
    open-iscsi \
    s6-overlay

COPY rootfs/ /

ENTRYPOINT ["/init"]
