FROM alpine:3.25.1

RUN apk add --no-cache haproxy=3.4.11-r0 upx=5.3.1-r0 && upx  /usr/sbin/haproxy && apk del upx

USER 100:101

CMD [ "haproxy" ]

