# syntax=docker/dockerfile:1
# Issues a throwaway license for the local cluster, signed by a key generated here, plus the trusted-keys file that
# the kumi_dev images accept. It is tied to no tenants file, since the cluster reads the registry from Kanri (ADR 39).
# Run with `--output type=local,dest=<dir>`.
FROM golang:1.27.5-alpine AS build
WORKDIR /src
ENV GOTOOLCHAIN=local CGO_ENABLED=0 GOFLAGS=-trimpath GOWORK=off
COPY --from=libs . /libs
COPY go.mod go.sum ./
RUN --mount=type=cache,target=/go/pkg/mod go mod download
COPY . .
RUN --mount=type=cache,target=/go/pkg/mod --mount=type=cache,target=/root/.cache/go-build go build -o /out/kumi-license .

FROM alpine:3.22 AS issue
RUN apk add --no-cache openssl
COPY --from=build /out/kumi-license /usr/local/bin/kumi-license
RUN mkdir /out && openssl ecparam -name prime256v1 -genkey -noout | openssl pkcs8 -topk8 -nocrypt > /tmp/signing.pem \
 && echo "{\"keys\":[$(kumi-license public-key -key-stdin < /tmp/signing.pem)]}" > /out/trusted_keys.json \
 && kumi-license issue -key-stdin -customer local -deployment-id local -products kura,mamori \
      -expires-at 2099-12-31T00:00:00Z -out /out/license.jwt < /tmp/signing.pem \
 && rm /tmp/signing.pem

FROM scratch
COPY --from=issue /out /
