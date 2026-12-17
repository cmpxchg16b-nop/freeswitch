# syntax=docker/dockerfile:1.7
#
# BuildKit multi-platform build (Debian 13 / trixie):
#   docker buildx build --platform linux/amd64 -t freeswitch:amd64 --load .
#   docker buildx build --platform linux/arm64 -t freeswitch:arm64 --load .
#
# The dependency and FreeSWITCH build stages always execute natively on
# BUILDPLATFORM. Only the delivery stage uses TARGETPLATFORM. When the
# architectures differ, Debian's native cross toolchain and multiarch sysroot
# are used; no target binaries are executed in either build stage.

ARG DEBIAN_IMAGE=debian:trixie-slim

###############################################################################
# 1. Download dependency sources and build target-architecture dependency debs
###############################################################################
FROM --platform=${BUILDPLATFORM} ${DEBIAN_IMAGE} AS dependency-packages

SHELL ["/bin/bash", "-c"]
ENV DEBIAN_FRONTEND=noninteractive

ARG BUILDPLATFORM
ARG TARGETPLATFORM
ARG BUILDARCH
ARG TARGETARCH
ARG JOBS

# Tested, reproducible upstream revisions. Any branch, tag, or commit accepted
# by "git checkout" can be supplied with the corresponding --build-arg.
ARG LIBKS_REF=8fecef159cad2d0bd4630fec15179c9dd28b4be7
ARG SOFIASIP_REF=22a2c2a3cb7221324ac9faa91bbd885bdb86495c
ARG SPANDSP_REF=51c5f417b1a9b9375a1b9c53ad7b78180de37611
ARG SIGNALWIRE_C_REF=6143976e8c8c78ad716bee777d1c7ed9bb8c1b0c

RUN set -eux; \
    : "${BUILDPLATFORM:?BuildKit is required (BUILDPLATFORM is empty)}"; \
    : "${TARGETPLATFORM:?BuildKit is required (TARGETPLATFORM is empty)}"; \
    case "${TARGETARCH}" in amd64|arm64) ;; *) echo "Unsupported TARGETARCH=${TARGETARCH}" >&2; exit 2 ;; esac; \
    case "${BUILDARCH}" in amd64|arm64) ;; *) echo "Unsupported BUILDARCH=${BUILDARCH}" >&2; exit 2 ;; esac; \
    if [ "${TARGETARCH}" != "${BUILDARCH}" ]; then dpkg --add-architecture "${TARGETARCH}"; fi; \
    toolchain=build-essential; \
    if [ "${TARGETARCH}" != "${BUILDARCH}" ]; then toolchain="crossbuild-essential-${TARGETARCH}"; fi; \
    apt-get update; \
    apt-get install -y --no-install-recommends \
        autoconf automake autotools-dev bison build-essential ca-certificates \
        cmake debhelper devscripts dh-autoreconf docbook-xsl doxygen dpkg-dev \
        file git gzip libtool libtool-bin lsb-release pkg-config xsltproc \
        "${toolchain}" \
        "libglib2.0-dev:${TARGETARCH}" \
        "libjpeg-dev:${TARGETARCH}" \
        "libssl-dev:${TARGETARCH}" \
        "libtiff-dev:${TARGETARCH}" \
        "uuid-dev:${TARGETARCH}"; \
    rm -rf /var/lib/apt/lists/*; \
    mkdir -p /out/runtime /usr/src/libs; \
    echo "Native build stage: BUILDPLATFORM=${BUILDPLATFORM}, uname=$(uname -m), TARGETPLATFORM=${TARGETPLATFORM}"

# Export one consistent cross-build environment to every subsequent RUN. The
# compiler and linker are native executables which emit TARGETARCH objects.
RUN <<'BUILD_ENV_SCRIPT'
set -eux
host_gnu="$(dpkg-architecture -a"${TARGETARCH}" -qDEB_HOST_GNU_TYPE)"
build_gnu="$(dpkg-architecture -qDEB_BUILD_GNU_TYPE)"
jobs="${JOBS:-$(nproc)}"
cat > /etc/cross-build.env <<EOF
export BUILDARCH=${BUILDARCH}
export TARGETARCH=${TARGETARCH}
export DEB_BUILD_ARCH=${BUILDARCH}
export DEB_BUILD_GNU_TYPE=${build_gnu}
export DEB_HOST_ARCH=${TARGETARCH}
export DEB_HOST_GNU_TYPE=${host_gnu}
export DEB_HOST_MULTIARCH=${host_gnu}
export CC=${host_gnu}-gcc
export CXX=${host_gnu}-g++
export AR=${host_gnu}-ar
export AS=${host_gnu}-as
export LD=${host_gnu}-ld
export NM=${host_gnu}-nm
export OBJDUMP=${host_gnu}-objdump
export RANLIB=${host_gnu}-ranlib
export READELF=${host_gnu}-readelf
export STRIP=${host_gnu}-strip
export PKG_CONFIG=/usr/bin/pkg-config
export PKG_CONFIG_LIBDIR=/usr/lib/${host_gnu}/pkgconfig:/usr/lib/pkgconfig:/usr/share/pkgconfig
export PKG_CONFIG_PATH=
export LDFLAGS=-Wl,-rpath-link,/usr/lib/${host_gnu}\ -Wl,-rpath-link,/lib/${host_gnu}
export DEB_BUILD_OPTIONS=parallel=${jobs}\ nocheck
export JOBS=${jobs}
export PACKAGE_RELEASE=1
EOF
cat > /etc/cross-toolchain.cmake <<EOF
set(CMAKE_SYSTEM_NAME Linux)
set(CMAKE_SYSTEM_PROCESSOR ${TARGETARCH})
set(CMAKE_C_COMPILER ${host_gnu}-gcc)
set(CMAKE_CXX_COMPILER ${host_gnu}-g++)
set(CMAKE_AR ${host_gnu}-ar)
set(CMAKE_RANLIB ${host_gnu}-ranlib)
set(CMAKE_STRIP ${host_gnu}-strip)
set(CMAKE_FIND_ROOT_PATH /usr/${host_gnu})
set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY BOTH)
set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE BOTH)
set(CMAKE_FIND_ROOT_PATH_MODE_PACKAGE BOTH)
EOF
cat > /usr/local/bin/dpkg-target <<EOF
#!/bin/sh
if [ "\$1" = "--print-architecture" ]; then
    printf '%s\n' '${TARGETARCH}'
else
    exec /usr/bin/dpkg "\$@"
fi
EOF
chmod 0755 /usr/local/bin/dpkg-target
BUILD_ENV_SCRIPT

WORKDIR /usr/src/libs
RUN set -eux; \
    clone_at() { git clone "$1" "$2"; git -C "$2" checkout --detach "$3"; }; \
    clone_at https://github.com/signalwire/libks.git libks "${LIBKS_REF}"; \
    clone_at https://github.com/freeswitch/sofia-sip.git sofia-sip "${SOFIASIP_REF}"; \
    clone_at https://github.com/freeswitch/spandsp.git spandsp "${SPANDSP_REF}"; \
    clone_at https://github.com/signalwire/signalwire-c.git signalwire-c "${SIGNALWIRE_C_REF}"

# libks uses CPack. DPKG_CMD is pointed at a small wrapper because upstream
# otherwise stamps packages with dpkg's build (rather than target) architecture.
# Upstream's changelog rules assume an in-source CMake build.
RUN set -eux; \
    . /etc/cross-build.env; \
    cd libks; \
    cmake . \
        -DCMAKE_TOOLCHAIN_FILE=/etc/cross-toolchain.cmake \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_INSTALL_PREFIX=/usr \
        -DDPKG_CMD=/usr/local/bin/dpkg-target \
        -DWITH_KS_TEST=OFF \
        -DWITH_LIBBACKTRACE=OFF; \
    cmake --build . --parallel "${JOBS}"; \
    cmake --build . --target package; \
    cp ./*.deb /out/

# signalwire-c links against the just-built target libks package. apt installs
# it into the multiarch sysroot and resolves its target runtime dependencies.
RUN set -eux; \
    . /etc/cross-build.env; \
    apt-get update; \
    apt-get install -y --no-install-recommends /out/libks2_*.deb; \
    rm -rf /var/lib/apt/lists/*; \
    cd signalwire-c; \
    cmake . \
        -DCMAKE_TOOLCHAIN_FILE=/etc/cross-toolchain.cmake \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_INSTALL_PREFIX=/usr \
        -DDPKG_CMD=/usr/local/bin/dpkg-target; \
    cmake --build . --parallel "${JOBS}"; \
    cmake --build . --target package; \
    cp ./*.deb /out/

# Use dh_auto_configure so --build/--host and the Debian cross environment are
# propagated to Sofia's autotools build.
RUN set -eux; \
    . /etc/cross-build.env; \
    sed -i 's|^\t\./configure \\|\tdh_auto_configure -- \\|' sofia-sip/debian/rules; \
    sed -i 's|usr/lib/|usr/lib/*/|g' sofia-sip/debian/*.install; \
    cd sofia-sip; \
    dpkg-buildpackage -a"${TARGETARCH}" -B -us -uc; \
    cp /usr/src/libs/*sofia*.deb /out/

# spandsp's upstream rule accidentally used DEB_BUILD_MULTIARCH for installed
# headers. DEB_HOST_MULTIARCH is required when build and host differ.
RUN set -eux; \
    . /etc/cross-build.env; \
    apt-get update; \
    apt-get install -y --no-install-recommends libjpeg-dev libtiff-dev; \
    rm -rf /var/lib/apt/lists/*; \
    sed -i 's/DEB_BUILD_MULTIARCH/DEB_HOST_MULTIARCH/g' spandsp/debian/rules; \
    cd spandsp; \
    dpkg-buildpackage -a"${TARGETARCH}" -B -us -uc; \
    cp /usr/src/libs/*spandsp*.deb /out/

# Install development packages for FreeSWITCH, retain only runtime packages for
# delivery, and reject any accidentally mis-labelled architecture.
RUN set -eux; \
    . /etc/cross-build.env; \
    apt-get update; \
    apt-get install -y --no-install-recommends /out/*.deb; \
    rm -rf /var/lib/apt/lists/*; \
    cp /out/libks2_*.deb /out/signalwire-client-c2_*.deb \
       /out/libsofia-sip-ua0_*.deb /out/libspandsp4_*.deb /out/runtime/; \
    for deb in /out/*.deb; do \
        arch="$(dpkg-deb -f "${deb}" Architecture)"; \
        [ "${arch}" = "${TARGETARCH}" ] || [ "${arch}" = all ] || { \
            echo "${deb} has Architecture=${arch}, expected ${TARGETARCH}" >&2; exit 1; }; \
    done

###############################################################################
# 2. Build FreeSWITCH natively with the target cross toolchain and package it
###############################################################################
FROM --platform=${BUILDPLATFORM} dependency-packages AS freeswitch-package

ARG BUILDPLATFORM
ARG TARGETPLATFORM
ARG TARGETARCH

WORKDIR /usr/src/freeswitch
COPY . .

RUN set -eux; \
    . /etc/cross-build.env; \
    apt-get update; \
    apt-get install -y --no-install-recommends nasm; \
    target_dev_packages=( \
        libavcodec-dev libavformat-dev libavutil-dev libswscale-dev \
        libcurl4-openssl-dev libdb-dev libedit-dev libexpat1-dev libflac-dev \
        libfreetype-dev libgdbm-dev libgumbo-dev libjpeg-dev libldns-dev \
        liblua5.3-dev libminiupnpc-dev libmp3lame-dev libmpg123-dev \
        libnatpmp-dev libncurses-dev libogg-dev libopus-dev libpcre2-dev \
        libpng-dev libpq-dev libshout3-dev libsndfile1-dev libspeex-dev \
        libspeexdsp-dev libsqlite3-dev libssl-dev libsrtp2-dev libtiff-dev \
        libvorbis-dev unixodbc-dev uuid-dev zlib1g-dev \
    ); \
    apt-get install -y --no-install-recommends "${target_dev_packages[@]/%/:${TARGETARCH}}"; \
    rm -rf /var/lib/apt/lists/*; \
    echo "Native FreeSWITCH build: BUILDPLATFORM=${BUILDPLATFORM}, uname=$(uname -m), TARGETPLATFORM=${TARGETPLATFORM}"

RUN set -eux; \
    sed -i 's|^#formats/mod_shout$|formats/mod_shout|' build/modules.conf.in; \
    ./bootstrap.sh -j

# Supply known Linux values for run-time probes which cannot execute while
# cross compiling. Nested mutexes are mandatory: an incorrect "no" here makes
# switch_core_memory_init() abort with APR_ENOTIMPL on the target system.
RUN set -eux; \
    . /etc/cross-build.env; \
    printf '%s\n' \
        'ac_cv_file__dev_ptmx=yes' \
        'ac_cv_file__dev_zero=yes' \
        'ac_cv_func_sem_open=yes' \
        'apr_cv_epoll=yes' \
        'apr_cv_mutex_recursive=yes' \
        'apr_cv_process_shared_works=yes' \
        'apr_cv_mutex_robust_shared=no' \
        'apr_cv_tcp_nodelay_with_cork=yes' > /etc/cross-config.site; \
    printf '%s\n' \
        'export CONFIG_SITE=/etc/cross-config.site' \
        'export CPPFLAGS="-I/usr/include/${DEB_HOST_MULTIARCH}"' >> /etc/cross-build.env; \
    . /etc/cross-build.env; \
    ./configure \
        --build="${DEB_BUILD_GNU_TYPE}" \
        --host="${DEB_HOST_GNU_TYPE}" \
        --prefix=/usr \
        --libdir=/usr/lib \
        --localstatedir=/var \
        --sysconfdir=/etc \
        --with-gnu-ld \
        --with-openssl \
        --without-python3 \
        --enable-core-odbc-support \
        --enable-portable-binary

RUN set -eux; \
    . /etc/cross-build.env; \
    make -j"${JOBS}"; \
    rm -rf /pkgroot; \
    make install DESTDIR=/pkgroot; \
    rm -f /pkgroot/usr/lib/*.la /pkgroot/usr/lib/freeswitch/mod/*.la

# Use debhelper's dependency scanner against the installed multiarch sysroot,
# then create a normal binary deb containing binaries, modules and vanilla conf.
RUN <<'PACKAGE_SCRIPT'
set -eux
. /etc/cross-build.env
version="$(tr -d '\n' < build/next-release.txt)-1docker"
rm -rf /pkgwork
mkdir -p /pkgwork/debian
cp -a /pkgroot /pkgwork/debian/freeswitch
cat > /pkgwork/debian/control <<'EOF'
Source: freeswitch
Section: comm
Priority: optional
Maintainer: SignalWire, Inc <support@signalwire.com>
Build-Depends: debhelper-compat (= 13)
Standards-Version: 4.7.0

Package: freeswitch
Architecture: any
Depends: ${shlibs:Depends}, ${misc:Depends}
Description: FreeSWITCH telephony platform
 FreeSWITCH is a scalable open source cross-platform telephony platform
 designed to route and interconnect communication protocols using audio,
 video, text or any other form of media.
EOF
cat > /pkgwork/debian/changelog <<EOF
freeswitch (${version}) trixie; urgency=medium

  * Native cross-compiled container package.

 -- SignalWire, Inc <support@signalwire.com>  Thu, 01 Jan 2026 00:00:00 +0000
EOF
cd /pkgwork
(cd debian/freeswitch && find etc -type f -printf '/%p\n') > debian/conffiles
mkdir -p debian/freeswitch/DEBIAN
mv debian/conffiles debian/freeswitch/DEBIAN/conffiles
dh_shlibdeps -pfreeswitch
dh_gencontrol -pfreeswitch
dh_md5sums -pfreeswitch
dh_builddeb -pfreeswitch --destdir=/out/runtime
deb="$(find /out/runtime -maxdepth 1 -name 'freeswitch_*.deb' -print -quit)"
[ -n "${deb}" ]
[ "$(dpkg-deb -f "${deb}" Architecture)" = "${TARGETARCH}" ]
dpkg-deb --info "${deb}"
PACKAGE_SCRIPT

###############################################################################
# 3. Delivery: the only target-platform stage; install all locally built debs
###############################################################################
FROM --platform=${TARGETPLATFORM} ${DEBIAN_IMAGE} AS runtime

SHELL ["/bin/bash", "-c"]
ENV DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8
ARG TARGETARCH

LABEL org.opencontainers.image.title="FreeSWITCH" \
      org.opencontainers.image.description="FreeSWITCH built from source with native cross-compilation" \
      org.opencontainers.image.base.name="debian:trixie-slim"

COPY --from=freeswitch-package /out/runtime/ /tmp/freeswitch-packages/

RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends /tmp/freeswitch-packages/*.deb; \
    ldconfig; \
    groupadd --system freeswitch; \
    useradd --system --gid freeswitch --home-dir /var/lib/freeswitch \
        --shell /usr/sbin/nologin freeswitch; \
    mkdir -p /var/cache/freeswitch /var/log/freeswitch /var/run/freeswitch; \
    chown -R freeswitch:freeswitch \
        /etc/freeswitch /var/lib/freeswitch /var/log/freeswitch \
        /var/cache/freeswitch /var/run/freeswitch; \
    rm -rf /tmp/freeswitch-packages /var/lib/apt/lists/*; \
    test "$(dpkg --print-architecture)" = "${TARGETARCH}"; \
    /usr/bin/freeswitch -version

EXPOSE 5060/tcp 5060/udp 5061/tcp 5061/udp 5080/tcp 5080/udp 5081/tcp 5081/udp
EXPOSE 5066/tcp 7443/tcp 8021/tcp 8081/tcp 8082/tcp
EXPOSE 16384-32768/udp 64535-65535/udp

HEALTHCHECK --interval=30s --timeout=5s --start-period=20s --retries=3 \
    CMD fs_cli -x status | grep -q '^UP' || exit 1

USER freeswitch
WORKDIR /var/lib/freeswitch
STOPSIGNAL SIGTERM
ENTRYPOINT ["/usr/bin/freeswitch"]
CMD ["-nonat", "-c"]
