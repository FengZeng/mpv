#!/usr/bin/env bash

set -euo pipefail

INSTALL_PREFIX="${1:?Pass an absolute install prefix for libudfread}"
UDFREAD_VERSION="1.2.0"
UDFREAD_SHA256="bb477cbd4cfbfc7787d9d05b71ee5e70430f5cfebf1297497f7e83547958050f"
UDFREAD_ARCHIVE="libudfread-$UDFREAD_VERSION.tar.xz"

udfread_ready() {
    [ -f "$INSTALL_PREFIX/lib/libudfread.a" ] &&
        [ -f "$INSTALL_PREFIX/include/udfread/udfread.h" ] &&
        PKG_CONFIG_PATH= PKG_CONFIG_LIBDIR="$INSTALL_PREFIX/lib/pkgconfig" \
            "${PKG_CONFIG:-pkg-config}" --exact-version="$UDFREAD_VERSION" libudfread
}

if udfread_ready; then
    echo "libudfread $UDFREAD_VERSION already installed in $INSTALL_PREFIX"
    exit 0
fi

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

curl --fail --location --retry 3 --retry-delay 2 \
    --output "$WORK_DIR/$UDFREAD_ARCHIVE" \
    "https://download.videolan.org/pub/videolan/libudfread/$UDFREAD_ARCHIVE"
(
    cd "$WORK_DIR"
    printf '%s  %s\n' "$UDFREAD_SHA256" "$UDFREAD_ARCHIVE" | sha256sum --check -
    tar -xf "$UDFREAD_ARCHIVE"
)

meson setup "$WORK_DIR/build" "$WORK_DIR/libudfread-$UDFREAD_VERSION" \
    --prefix="$INSTALL_PREFIX" --libdir=lib --buildtype=release --default-library=static
meson compile -C "$WORK_DIR/build"
meson install -C "$WORK_DIR/build"

if ! udfread_ready; then
    echo "Static libudfread $UDFREAD_VERSION was not installed in $INSTALL_PREFIX" >&2
    exit 1
fi
