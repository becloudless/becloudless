FROM rust:1.100.1-alpine3.24 AS pam-oauth2-device

RUN apk add --no-cache build-base=0.5-r4 curl=8.23.0-r0 linux-pam-dev=1.7.1-r2 openssl-dev=3.5.10-r0 pkgconf=2.5.1-r0

# PAM module of the OAuth 2.0 device authorization grant: the user approves the login in a browser, on its identity provider
# renovate: datasource=github-tags depName=Nithe14/pam_oauth2_device
ARG PAM_OAUTH2_DEVICE_VERSION=0.4.3
WORKDIR /src
RUN curl -fsSL "https://github.com/Nithe14/pam_oauth2_device/archive/refs/tags/${PAM_OAUTH2_DEVICE_VERSION}.tar.gz" | tar -xz --strip-components=1
# musl links the C runtime statically by default, which a shared library can not do
RUN RUSTFLAGS="-C target-feature=-crt-static" cargo build --release

FROM alpine:3.24.4

# sshd with PAM, only for the sftp subsystem: the configuration is made by the pod at its start
RUN apk add --no-cache \
    ca-certificates=20261020-r0 \
    libgcc=15.2.0-r5 \
    linux-pam=1.7.1-r2 \
    openssh-server-pam=10.3_p1-r2 \
    openssh-sftp-server=10.3_p1-r2 \
    openssl=3.5.10-r0
COPY --from=pam-oauth2-device /src/target/release/libpam_oauth2_device.so /usr/lib/security/pam_oauth2_device.so
