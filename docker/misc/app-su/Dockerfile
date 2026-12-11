FROM --platform=$BUILDPLATFORM golang:1.27.5 AS builder

ARG TARGETOS
ARG TARGETARCH

WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN CGO_ENABLED=0 GOOS=${TARGETOS} GOARCH=${TARGETARCH} go build -trimpath -ldflags="-s -w" -o /app-su .

FROM gcr.io/distroless/static:nonroot

COPY --from=builder /app-su /app-su
USER 65532:65532

ENTRYPOINT ["/app-su"]
