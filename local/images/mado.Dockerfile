# syntax=docker/dockerfile:1
# Local build of Mado: the web console is built first and embedded, as in the service's own Dockerfile.
FROM oven/bun:1.3-alpine AS web
WORKDIR /src/web
COPY web/package.json web/bun.lock ./
RUN bun install --frozen-lockfile
COPY web ./
RUN bun run build

FROM golang:1.27.5-alpine AS build
WORKDIR /src
ENV GOTOOLCHAIN=local CGO_ENABLED=0 GOFLAGS=-trimpath GOWORK=off
COPY --from=libs . /libs
COPY go.mod go.sum ./
RUN --mount=type=cache,target=/go/pkg/mod go mod download
COPY . .
COPY --from=web /src/web/dist ./internal/platform/webui/dist
RUN --mount=type=cache,target=/go/pkg/mod --mount=type=cache,target=/root/.cache/go-build \
    go build -ldflags "-s -w -X main.version=local" -o /out/service ./cmd/platform-mado

FROM gcr.io/distroless/static-debian12:nonroot
COPY --from=build /out/service /service
COPY config /etc/kumi
ENV KUMI_CONFIG_DIR=/etc/kumi
EXPOSE 8080 8081
ENTRYPOINT ["/service"]
