# The NFS CSI driver (see app-csi-nfs) with the tools of NFS over TLS (RFC 9289):
#  - `mount.nfs` of a recent nfs-utils: the one of the official image (debian bookworm, 2.6.2) does not know the mount option `xprtsec`;
#  - `tlshd` (ktls-utils), the daemon that does the TLS handshake for the kernel: the DaemonSet `tlshd` of app-csi-nfs runs it from this image.
# The driver is the binary of the official image, unchanged.
FROM registry.k8s.io/sig-storage/nfsplugin:v4.13.6 AS plugin

FROM debian:trixie-slim@sha256:faa19aad47c2bab02ff384beff2e98af8a452d6a089015a639b502e123d48979

RUN set -eu; \
    apt-get update; \
    apt-get install -y --no-install-recommends ca-certificates=20250419+deb13u1 ktls-utils=1.0.0-1 mount=2.41.5-0+deb13u1 netbase=6.5 nfs-common=1:2.8.3-1; \
    rm -rf /var/lib/apt/lists/*; \
    command -v tlshd; \
    mount.nfs -V

COPY --from=plugin /nfsplugin /nfsplugin

ENTRYPOINT ["/nfsplugin"]
