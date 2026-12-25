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

COPY --chmod=0755 bin/dilu-env /out/usr/local/bin/dilu-env
COPY --chmod=0755 bin/tail /out/usr/bin/tail

FROM gcr.io/distroless/cc-debian13:nonroot@sha256:147226966a55b5d45e282d5c504872f2b0abcc2ef2a3a7eba44f8e175f872bdd
COPY --from=build /out/ /
LABEL org.opencontainers.image.source="https://github.com/sudtanj/dilu" \
      org.opencontainers.image.description="Distroless CI job image: static bash + Bitwarden Secrets Manager (bws) via dilu-env" \
      org.opencontainers.image.licenses="MIT"
CMD ["/usr/bin/bash"]
