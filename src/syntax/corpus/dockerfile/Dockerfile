# A multi-stage build for a small Go service, written for the syntax corpus.
# It uses arguments, environment variables, labels, a health check and several
# stages, and every instruction here is one a real image might use.

# The Go toolchain is pinned so the build is reproducible.
ARG GO_VERSION=1.23
ARG ALPINE_VERSION=3.20

FROM golang:${GO_VERSION}-alpine AS builder
LABEL org.opencontainers.image.title="corpus-service" \
      org.opencontainers.image.description="A small service for the syntax corpus" \
      org.opencontainers.image.version="1.4.2" \
      org.opencontainers.image.licenses="MIT"

# Cross-compilation targets, passed by the build system.
ARG TARGETOS=linux
ARG TARGETARCH=amd64
ARG BUILD_SHA=unknown

ENV CGO_ENABLED=0 \
    GOOS=${TARGETOS} \
    GOARCH=${TARGETARCH} \
    GOFLAGS=-mod=readonly

WORKDIR /src

# Dependencies first: this layer is cached until go.mod or go.sum changes.
COPY go.mod go.sum ./
RUN --mount=type=cache,target=/go/pkg/mod \
    go mod download

# Then the rest of the tree.
COPY . .
RUN go build -trimpath -ldflags="-s -w -X main.buildSHA=${BUILD_SHA}" \
    -o /out/service ./cmd/service

# A second, throwaway stage runs the tests. It is not part of the final image.
FROM builder AS test
RUN go vet ./... \
    && go test -count=1 ./...

# A small inspection stage: the graph can be printed with `docker run`.
FROM alpine:${ALPINE_VERSION} AS inspect
RUN apk add --no-cache ca-certificates jq
COPY --from=builder /out/service /usr/local/bin/service
ENTRYPOINT ["/usr/local/bin/service", "--version"]

# The runtime image carries nothing but the binary and its configuration.
FROM alpine:${ALPINE_VERSION} AS runtime

ARG APP_USER=corpus
ARG APP_UID=10001
ENV APP_HOME=/app \
    APP_PORT=8080 \
    APP_ENV=production \
    PATH="${APP_HOME}/bin:${PATH}"

# A dedicated, unprivileged user owns the application directory.
RUN adduser -D -H -u "${APP_UID}" "${APP_USER}" \
    && mkdir -p "${APP_HOME}/bin" "${APP_HOME}/data" \
    && chown -R "${APP_USER}:${APP_USER}" "${APP_HOME}"

WORKDIR ${APP_HOME}
COPY --from=builder --chown=${APP_USER}:${APP_USER} /out/service ./bin/service
COPY --chown=${APP_USER}:${APP_USER} config.yaml ./

USER ${APP_USER}
EXPOSE 8080/tcp
VOLUME ["/app/data"]

# The service answers on /health once it is ready.
HEALTHCHECK --interval=30s --timeout=3s --start-period=5s --retries=3 \
    CMD wget -qO- "http://127.0.0.1:${APP_PORT}/health" || exit 1

STOPSIGNAL SIGTERM
SHELL ["/bin/sh", "-c"]
ENTRYPOINT ["/app/bin/service"]
CMD ["--config", "config.yaml", "--verbose"]
