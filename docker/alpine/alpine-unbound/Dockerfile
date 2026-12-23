FROM alpine:3.21.2
RUN apk add sudo unbound && \
    apk add prometheus-unbound-exporter --repository=http://dl-cdn.alpinelinux.org/alpine/edge/testing/ && \
    chown -R unbound: /usr/share/dnssec-root && \
    rm -rf /var/cache/apk/*
CMD [ "sh", "-c", "sudo -u unbound unbound_exporter -unbound.ca '' -unbound.cert '' -unbound.host 'unix:///run/unbound.ctl' & { exec unbound -d; }" ]

# unbound-control reload
# unbound-host -rvD -t dnskey .
# unbound-anchor -a /usr/share/dnssec-root/trusted-key.key
