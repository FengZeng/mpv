#!/usr/bin/env bash

set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_PREFIX="${LOCAL_INSTALL_PREFIX:-$PROJECT_ROOT/install}"
DVDCSS_VERSION="1.5.0"
DVDREAD_VERSION="6.1.3"

export PKG_CONFIG_PATH="$INSTALL_PREFIX/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"

dvd_libs_ready() {
    [ -f "$INSTALL_PREFIX/lib/libdvdcss.so.2" ] &&
        pkg-config --exact-version="$DVDCSS_VERSION" libdvdcss &&
        pkg-config --exact-version="$DVDREAD_VERSION" dvdread &&
        readelf -d "$INSTALL_PREFIX/lib/libdvdread.so.8" 2>/dev/null |
        grep -Eq '\(NEEDED\).*\[libdvdcss\.so\.2\]'
}

if dvd_libs_ready; then
    echo "DVD stream libraries already installed in $INSTALL_PREFIX"
    exit 0
fi

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

fetch_source() {
    local url="$1" sha256="$2" archive="${1##*/}"
    curl --fail --location --retry 3 --retry-delay 2 --output "$WORK_DIR/$archive" "$url"
    ( cd "$WORK_DIR" && printf '%s  %s\n' "$sha256" "$archive" | sha256sum --check - )
    tar -xf "$WORK_DIR/$archive" -C "$WORK_DIR"
}

fetch_source "https://download.videolan.org/pub/libdvdcss/$DVDCSS_VERSION/libdvdcss-$DVDCSS_VERSION.tar.xz" \
    529463e4d1befef82e5c6e470db7661a2db0343e092a2fb0d6c037cab8a5c399
fetch_source "https://download.videolan.org/pub/videolan/libdvdread/$DVDREAD_VERSION/libdvdread-$DVDREAD_VERSION.tar.bz2" \
    ce35454997a208cbe50e91232f0e73fb1ac3471965813a13b8730a8f18a15369

meson setup "$WORK_DIR/libdvdcss-build" "$WORK_DIR/libdvdcss-$DVDCSS_VERSION" \
    --prefix="$INSTALL_PREFIX" --libdir=lib --buildtype=release --default-library=shared
meson compile -C "$WORK_DIR/libdvdcss-build"
meson install -C "$WORK_DIR/libdvdcss-build"

(
    cd "$WORK_DIR/libdvdread-$DVDREAD_VERSION"
    # Direct linkage lets the runtime packager collect libdvdcss via ELF dependencies.
    CPPFLAGS="-I$INSTALL_PREFIX/include ${CPPFLAGS:-}" ./configure \
        --prefix="$INSTALL_PREFIX" --libdir="$INSTALL_PREFIX/lib" \
        --with-libdvdcss --disable-static --disable-apidoc
    make -j "$(getconf _NPROCESSORS_ONLN)"
    make install
)

if ! dvd_libs_ready; then
    echo "libdvdread was not linked against the bundled libdvdcss" >&2
    exit 1
fi
