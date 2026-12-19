# syntax=docker/dockerfile:1
# Local build of a Kumi Go service. The service directory is the build context and the libs checkout comes in as the
# named context `libs`, which is what the services' go.mod `replace ../libs` directives need.
FROM golang:1.27.5-alpine AS build
ARG BIN
ARG TAGS=kumi_dev
WORKDIR /src
ENV GOTOOLCHAIN=local CGO_ENABLED=0 GOFLAGS=-trimpath GOWORK=off
COPY --from=libs . /libs
COPY go.mod go.sum ./
RUN --mount=type=cache,target=/go/pkg/mod go mod download
COPY . .
RUN --mount=type=cache,target=/go/pkg/mod --mount=type=cache,target=/root/.cache/go-build \
    go build -tags "${TAGS}" -ldflags "-s -w -X main.version=local" -o /out/service ./cmd/${BIN}

FROM gcr.io/distroless/static-debian12:nonroot
COPY --from=build /out/service /service
COPY config /etc/kumi
ENV KUMI_CONFIG_DIR=/etc/kumi
EXPOSE 8080 8081
ENTRYPOINT ["/service"]
