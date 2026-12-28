# Postmoogle (email <-> Matrix bridge, see app-postmoogle), built from the source of a commit of its main branch (the releases have no access token login),
# with one change: the bot refuses the unauthenticated emails whose envelope sender is on one of its domains, which also refuses the forwards of the mail
# server of the cluster for a domain shared with the bot (the envelope sender of a forward is rewritten by mailu to `SRS0=...@<its domain>`). The SRS
# addresses are accepted (the sender of the emails, `From`, is still the one that the bot shows and answers to).
FROM --platform=$BUILDPLATFORM golang:1.27.5 AS builder

ARG TARGETOS
ARG TARGETARCH

# renovate: datasource=github-commits depName=etkecc/postmoogle
ARG POSTMOOGLE_REVISION=1f30992c8d1e1d3c22d1387a4f514185bdf8d2db

WORKDIR /src
RUN set -eu; \
    curl -fsSL --retry 5 --retry-all-errors --retry-delay 5 "https://github.com/etkecc/postmoogle/archive/${POSTMOOGLE_REVISION}.tar.gz" \
      | tar -xz --strip-components=1

# a change that does not apply must fail the build, not ship the unpatched bot
RUN set -eu; \
    f=internal/smtp/session.go; \
    sed -i \
      -e 's|^\(\s*\)"slices"$|\1"slices"\n\1"strings"|' \
      -e 's|^\(\s*if slices.Contains(s.domains, utils.Hostname(from))\) {$|\1 \&\& !strings.HasPrefix(strings.ToUpper(from), "SRS") {|' \
      "$f"; \
    grep -q '^\s*"strings"$' "$f"; \
    grep -q 'strings.HasPrefix(strings.ToUpper(from), "SRS")' "$f"

RUN CGO_ENABLED=0 GOOS=${TARGETOS} GOARCH=${TARGETARCH} go build -trimpath -ldflags '-extldflags "-static"' -tags timetzdata,goolm -o /postmoogle ./cmd/postmoogle

FROM gcr.io/distroless/static:nonroot@sha256:8ce6dd87e9823c5b48dcfb2c8604714ccb351ce59607327bcc4957448da279b5

COPY --from=builder /postmoogle /bin/postmoogle
USER 65532:65532

ENTRYPOINT ["/bin/postmoogle"]
