# Unbound alone (no shell), for the devices with a small storage. Its metrics come from `scratch-unbound-exporter`, share
# the folder of the control socket between the two: `control-interface: /run/unbound/unbound.ctl`.
# The packages of the target platform are installed in a folder, nothing of them runs: no emulation is needed.
FROM --platform=$BUILDPLATFORM alpine:3.25.1 AS builder
ARG TARGETARCH
RUN apk add --no-cache lddtree=1.27-r0 upx=5.3.1-r0 && \
    case "$TARGETARCH" in amd64) arch=x86_64 ;; arm64) arch=aarch64 ;; *) exit 1 ;; esac && \
    apk add --no-cache --root /pkg --initdb --no-scripts --arch "$arch" --keys-dir "/usr/share/apk/keys/$arch" \
        --repositories-file /etc/apk/repositories dnssec-root=20250524-r0 unbound=1.26.3-r0 && \
    for f in $(lddtree -R /pkg/ -l /usr/sbin/unbound | sort -u); do \
        mkdir -p "/out$(dirname "${f#/pkg}")" && cp -a "$f" "/out${f#/pkg}" || exit 1; done && \
    upx --best --lzma /out/usr/sbin/unbound && \
    mkdir -p /out/etc/unbound /out/run/unbound && \
    printf 'root:x:0:0::/root:/sbin/nologin\nunbound:x:100:101::/etc/unbound:/sbin/nologin\n' > /out/etc/passwd && \
    printf 'root:x:0:\nunbound:x:101:\n' > /out/etc/group && \
    install -D -m 644 /pkg/usr/share/dnssec-root/trusted-key.key /out/usr/share/dnssec-root/trusted-key.key && \
    chown -R 100:101 /out/usr/share/dnssec-root

FROM scratch
COPY --from=builder /out /
ENTRYPOINT ["/usr/sbin/unbound", "-d"]
