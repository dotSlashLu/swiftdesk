FROM golang:1.24-alpine AS builder
WORKDIR /src
COPY go.mod ./
COPY cmd ./cmd
COPY internal ./internal
RUN CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags="-s -w" -o /swiftdesk-relay ./cmd/swiftdesk-relay

FROM scratch
COPY --from=builder /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/
COPY --from=builder /swiftdesk-relay /swiftdesk-relay
EXPOSE 8443
ENTRYPOINT ["/swiftdesk-relay"]
