FROM --platform=$BUILDPLATFORM golang:1.27.5 AS builder

ARG TARGETOS
ARG TARGETARCH

WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN CGO_ENABLED=0 GOOS=${TARGETOS} GOARCH=${TARGETARCH} go build -trimpath -ldflags="-s -w" -o /oidc-proxy .

FROM gcr.io/distroless/static:nonroot

COPY --from=builder /oidc-proxy /oidc-proxy
USER 65532:65532

ENTRYPOINT ["/oidc-proxy"]
