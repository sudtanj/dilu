# syntax=docker/dockerfile:1
FROM alpine:3.25@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e AS build

ARG BASH_VERSION=5.3
ARG BASH_PATCHES=20
ARG BWS_VERSION=2.1.0
ARG BUSYBOX_VERSION=1.37.0

RUN apk add --no-cache build-base patch linux-headers

WORKDIR /src
COPY image/checksums.sha256 .
RUN set -eu; \
    wget -q "https://ftp.gnu.org/gnu/bash/bash-${BASH_VERSION}.tar.gz"; \
    for i in $(seq -w 1 "$BASH_PATCHES"); do \
        p="bash${BASH_VERSION%.*}${BASH_VERSION#*.}-0$i"; \
        wget -q "https://ftp.gnu.org/gnu/bash/bash-${BASH_VERSION}-patches/$p"; \
    done; \
    wget -q "https://github.com/bitwarden/sdk-sm/releases/download/bws-v${BWS_VERSION}/bws-x86_64-unknown-linux-musl-${BWS_VERSION}.zip"; \
    wget -q "https://busybox.net/downloads/busybox-${BUSYBOX_VERSION}.tar.bz2"; \
    sha256sum -c checksums.sha256

RUN set -eu; \
    tar xzf "bash-${BASH_VERSION}.tar.gz"; \
    cd "bash-${BASH_VERSION}"; \
    for p in ../bash5*-0*; do patch -p0 -s < "$p"; done; \
    touch y.tab.c y.tab.h; \
    ./configure --enable-static-link --without-bash-malloc --disable-nls \
        --disable-readline --disable-history --disable-bang-history \
        --disable-progcomp --disable-net-redirections --disable-help-builtin; \
    make -j"$(nproc)"; \
    strip bash; \
    ./bash -c 'echo "bash $BASH_VERSION static build ok"'; \
    install -D -m 0755 bash /out/usr/bin/bash; \
    ln -s bash /out/usr/bin/sh; \
    cd ..; \
    unzip -q "bws-x86_64-unknown-linux-musl-${BWS_VERSION}.zip"; \
    install -D -m 0755 bws /out/usr/local/bin/bws

# A busybox with only the tar applet (gzip built in): actions/checkout falls back to downloading a
# .tar.gz when the image has no git, and fails without tar.
RUN set -eu; \
    tar xjf "busybox-${BUSYBOX_VERSION}.tar.bz2"; \
    cd "busybox-${BUSYBOX_VERSION}"; \
    make -s allnoconfig; \
    opts="STATIC LONG_OPTS TAR FEATURE_TAR_LONG_OPTIONS FEATURE_TAR_GNU_EXTENSIONS FEATURE_SEAMLESS_GZ"; \
    for o in $opts; do sed -i "/^# CONFIG_$o is not set$/d" .config; echo "CONFIG_$o=y" >> .config; done; \
    yes '' | make -s oldconfig >/dev/null; \
    for o in $opts; do grep -qx "CONFIG_$o=y" .config; done; \
    make -s -j"$(nproc)" busybox; \
    strip busybox; \
    install -D -m 0755 busybox /out/usr/bin/tar; \
    /out/usr/bin/tar --help 2>&1 | head -1

ARG CURL_VERSION=8.24.0
ARG OPENSSL_APK_VERSION=3.5.10-r0

COPY image/curl.sha256 .
RUN set -eu; \
    apk add --no-cache "openssl-dev=${OPENSSL_APK_VERSION}" "openssl-libs-static=${OPENSSL_APK_VERSION}"; \
    wget -q "https://curl.se/download/curl-${CURL_VERSION}.tar.gz"; \
    sha256sum -c curl.sha256

# HTTPS-only static curl for dilu-env, off PATH. The gates fail the build on an extra protocol or a
# dynamic binary.
RUN set -eu; \
    tar xzf "curl-${CURL_VERSION}.tar.gz"; \
    cd "curl-${CURL_VERSION}"; \
    ./configure --disable-shared --enable-static --disable-dependency-tracking --with-openssl \
        --with-ca-bundle=/etc/ssl/certs/ca-certificates.crt \
        --disable-ftp --disable-file --disable-ldap --disable-ldaps --disable-rtsp --disable-dict \
        --disable-telnet --disable-tftp --disable-pop3 --disable-imap --disable-smtp \
        --disable-gopher --disable-mqtt --disable-ipfs --disable-websockets --disable-manual --disable-docs \
        --disable-libcurl-option --disable-cookies --disable-hsts --disable-alt-svc --disable-netrc \
        --without-zlib --without-brotli --without-zstd --without-libpsl --without-nghttp2 \
        --without-libidn2 --without-libssh2 --without-ngtcp2 --without-nghttp3 \
        CFLAGS=-Os; \
    make -j"$(nproc)" LDFLAGS=-all-static; \
    strip src/curl; \
    ./src/curl -V; \
    [ "$(./src/curl -V | sed -n 's/^Protocols: //p')" = "http https" ]; \
    if readelf -lW src/curl | grep -q INTERP; then echo "curl is dynamic" >&2; exit 1; fi; \
    install -D -m 0755 src/curl /out/usr/local/libexec/dilu/curl

COPY --chmod=0755 bin/dilu-env /out/usr/local/bin/dilu-env
COPY --chmod=0755 bin/tail /out/usr/bin/tail

# dilu-gcp-ssh and dilu-ssh: gofmt, vet and tests run here, so a red check fails `docker build`.
# govulncheck and the race run are a separate release.yml job, because a cached layer would skip them.
# The Dockerfile is copied in because one test of each module reads it (no -tags). The working
# directory keeps the repo layout, so those tests find it at ../../Dockerfile.
FROM golang:1.26-alpine3.25@sha256:4d2cf55d41880773be5cf6ad35fbdd53d3555d44e476a7892594482eac973bbe AS gobase
ENV CGO_ENABLED=0 GOTOOLCHAIN=local GOPROXY=https://proxy.golang.org GOFLAGS="-mod=readonly -buildvcs=false"

FROM gobase AS gotest
WORKDIR /src/cmd/dilu-gcp-ssh
COPY cmd/dilu-gcp-ssh/go.mod cmd/dilu-gcp-ssh/go.sum ./
RUN go mod download && go mod verify
COPY Dockerfile /src/Dockerfile
COPY cmd/dilu-gcp-ssh/ ./
RUN set -eu; \
    [ -z "$(gofmt -l .)" ] || { gofmt -l . >&2; exit 1; }; \
    go vet ./...; \
    go test -count=1 -timeout 180s ./...

FROM gotest AS gobuild
RUN go build -trimpath -ldflags "-s -w" -o /out/dilu-gcp-ssh . \
 && go version -m /out/dilu-gcp-ssh | grep -q 'CGO_ENABLED=0' \
 && go version -m /out/dilu-gcp-ssh | grep -q -- '-trimpath=true'

FROM gobase AS sshtest
WORKDIR /src/cmd/dilu-ssh
COPY cmd/dilu-ssh/go.mod cmd/dilu-ssh/go.sum ./
RUN go mod download && go mod verify
COPY Dockerfile /src/Dockerfile
COPY cmd/dilu-ssh/ ./
RUN set -eu; \
    [ -z "$(gofmt -l .)" ] || { gofmt -l . >&2; exit 1; }; \
    go vet ./...; \
    go test -count=1 -timeout 180s ./...

FROM sshtest AS sshbuild
RUN go build -trimpath -ldflags "-s -w" -o /out/dilu-ssh . \
 && go version -m /out/dilu-ssh | grep -q 'CGO_ENABLED=0' \
 && go version -m /out/dilu-ssh | grep -q -- '-trimpath=true'

# tailscaled and tailscale as one binary, from the wrapper module. go.mod of v1.106.7 needs Go 1.27.4, so
# it has its own stage. -mod=readonly checks each module it fetches against go.sum.
FROM golang:1.27.5-alpine3.25@sha256:8a75a689dd0c842764e6df05ff6d8a06fd2c2824f3668352f747bef28e6b39fa AS tsbuild
ENV CGO_ENABLED=0 GOTOOLCHAIN=local GOPROXY=https://proxy.golang.org GOSUMDB=sum.golang.org \
    GOFLAGS="-mod=readonly -buildvcs=false"
WORKDIR /src
COPY image/tailscale/go.mod image/tailscale/go.sum ./
RUN set -eu; \
    V=$(go list -m -f '{{.Version}}' tailscale.com); V=${V#v}; \
    tags=$(go run tailscale.com/cmd/featuretags --min \
        --add=cli,netstack,outboundproxy,oauthkey,osrouter,nattraversal,ipnbus,unixsocketidentity); \
    echo "tags: $tags"; \
    case ",$tags," in *,ts_include_cli,*) ;; *) echo "ts_include_cli is missing" >&2; exit 1;; esac; \
    for t in netstack outboundproxy oauthkey osrouter; do \
        case ",$tags," in *",ts_omit_$t,"*) echo "ts_omit_$t is set" >&2; exit 1;; esac; \
    done; \
    go build -tags "$tags" -trimpath \
        -ldflags "-s -w -X tailscale.com/version.longStamp=$V -X tailscale.com/version.shortStamp=$V" \
        -o /out/usr/local/libexec/dilu/tailscaled tailscale.com/cmd/tailscaled; \
    info=$(go version -m /out/usr/local/libexec/dilu/tailscaled); \
    echo "$info" | head -n 4; \
    echo "$info" | grep -q 'CGO_ENABLED=0'; \
    echo "$info" | grep -q -- '-trimpath=true'; \
    echo "$info" | grep -Eq "(mod|dep)[[:space:]]+tailscale\.com[[:space:]]+v$V([[:space:]]|\$)"; \
    echo "tailscaled: $(wc -c </out/usr/local/libexec/dilu/tailscaled) bytes"; \
    ln -s tailscaled /out/usr/local/libexec/dilu/tailscale; \
    install -D -m 0644 "$(go list -m -f '{{.Dir}}' tailscale.com)/LICENSE" /out/usr/share/licenses/tailscale/LICENSE

FROM gcr.io/distroless/cc-debian13:nonroot@sha256:147226966a55b5d45e282d5c504872f2b0abcc2ef2a3a7eba44f8e175f872bdd
COPY --from=build /out/ /
COPY --from=gobuild --chmod=0755 /out/dilu-gcp-ssh /usr/local/bin/dilu-gcp-ssh
COPY --from=sshbuild --chmod=0755 /out/dilu-ssh /usr/local/bin/dilu-ssh
COPY --from=tsbuild /out/ /
LABEL org.opencontainers.image.source="https://github.com/sudtanj/dilu" \
      org.opencontainers.image.description="Distroless CI job image: static bash + Bitwarden Secrets Manager (bws) via dilu-env" \
      org.opencontainers.image.licenses="MIT"
CMD ["/usr/bin/bash"]
