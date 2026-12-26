FROM alpine:3.24.4

RUN apk add --no-cache haproxy=3.4.10-r0 upx=5.2.0-r0 && upx  /usr/sbin/haproxy && apk del upx

USER 100:101

CMD [ "haproxy" ]

