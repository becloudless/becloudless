# Nginx with its stream module, for the devices with a small storage: only nginx, its libraries and the few commands of the
# entrypoint. The packages of the target platform are installed in a folder, nothing of them runs: no emulation is needed.
FROM --platform=$BUILDPLATFORM alpine:3.25.1 AS builder
ARG TARGETARCH
RUN apk add --no-cache lddtree=1.27-r0 upx=5.3.1-r0 && \
    case "$TARGETARCH" in amd64) arch=x86_64 ;; arm64) arch=aarch64 ;; *) exit 1 ;; esac && \
    apk add --no-cache --root /pkg --initdb --no-scripts --arch "$arch" --keys-dir "/usr/share/apk/keys/$arch" \
        --repositories-file /etc/apk/repositories busybox=1.38.0-r13 nginx=1.30.9-r0 nginx-mod-stream=1.30.9-r0 && \
    for f in $(lddtree -R /pkg/ -l /usr/sbin/nginx /usr/lib/nginx/modules/ngx_stream_module.so /bin/busybox | sort -u); do \
        mkdir -p "/out$(dirname "${f#/pkg}")" && cp -a "$f" "/out${f#/pkg}" || exit 1; done && \
    upx --best --lzma /out/usr/sbin/nginx /out/bin/busybox && \
    for c in sh find stat sort tail sleep; do ln -s busybox "/out/bin/$c" || exit 1; done && \
    mkdir -p /out/etc /out/var/lib /out/var/log/nginx /out/run/nginx /out/tmp && \
    cp -a /pkg/etc/nginx /out/etc/ && \
    cp -a /pkg/var/lib/nginx /out/var/lib/ && \
    printf 'root:x:0:0::/root:/bin/sh\nnginx:x:100:101::/var/lib/nginx:/sbin/nologin\n' > /out/etc/passwd && \
    printf 'root:x:0:\nnginx:x:101:\n' > /out/etc/group && \
    chown -R 100:101 /out/var/lib/nginx /out/var/log/nginx && \
    chmod 1777 /out/tmp

FROM scratch
COPY --from=builder /out /
COPY --chmod=755 entrypoint.sh /entrypoint.sh

# Runs nginx in the foreground plus a poll loop that reloads it (nginx -s reload,
# graceful: existing connections are kept until they finish) whenever any file
# under /etc/nginx changes, checked every NGINX_RELOAD_INTERVAL seconds (5 by
# default). This lets config changes be picked up without restarting the
# container or overriding its cmd.
ENTRYPOINT ["/entrypoint.sh"]
