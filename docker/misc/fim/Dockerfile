# File Integrity Manager (https://github.com/becloudless/file-integrity-manager), the binary only: the init container of app-qbittorrent
# copies it in the pod, where the hook run when a torrent finishes sums the files with it.
FROM --platform=$BUILDPLATFORM golang:1.27.5 AS builder

ARG TARGETOS
ARG TARGETARCH

# renovate: datasource=github-commits depName=becloudless/file-integrity-manager
ARG FIM_REVISION=a652615505ccac5839043eb485a8bb216983b048

WORKDIR /src
RUN set -eu; \
    curl -fsSL --retry 5 --retry-all-errors --retry-delay 5 "https://github.com/becloudless/file-integrity-manager/archive/${FIM_REVISION}.tar.gz" \
      | tar -xz --strip-components=1

# `fim sum` panics at start: its `-H` (hash) is the `-H` (home) of the root command. The fix of the repository (`-a`) is not in the revision
# yet: remove this step when it is (it fails then, a change that does not apply must fail the build)
RUN set -eu; \
    grep -q '"hash", "H"' pkg/cmd/cmd-sum.go; \
    sed -i 's/"hash", "H"/"hash", "a"/' pkg/cmd/cmd-sum.go; \
    grep -q '"hash", "a"' pkg/cmd/cmd-sum.go

RUN CGO_ENABLED=0 GOOS=${TARGETOS} GOARCH=${TARGETARCH} go build -trimpath -ldflags="-s -w -X main.Version=${FIM_REVISION}" -o /fim .

FROM busybox:1.38.0

COPY --from=builder /fim /usr/bin/fim
