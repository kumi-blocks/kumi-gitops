# syntax=docker/dockerfile:1
# Local build of Kagi (the Casdoor fork, `kumi` build tag), with the libs checkout as the named context `libs`.
FROM golang:1.27.5-alpine AS build
WORKDIR /src
ENV GOTOOLCHAIN=local CGO_ENABLED=0 GOFLAGS=-trimpath GOWORK=off
COPY --from=libs . /libs
COPY go.mod go.sum ./
RUN --mount=type=cache,target=/go/pkg/mod go mod download
COPY . .
RUN --mount=type=cache,target=/go/pkg/mod --mount=type=cache,target=/root/.cache/go-build \
    go build -tags kumi -ldflags "-s -w" -o /out/server .

FROM alpine:3.22
RUN apk add --no-cache ca-certificates tzdata && adduser -D -u 1000 kagi
WORKDIR /
COPY --from=build /out/server /server
COPY --from=build /src/swagger /swagger
COPY --from=build /src/conf/app.conf /conf/app.conf
USER 1000
EXPOSE 8000 8081
ENTRYPOINT ["/server"]
