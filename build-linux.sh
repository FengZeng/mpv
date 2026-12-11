#!/usr/bin/env bash

set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VENDOR_DIR="$PROJECT_ROOT/vendor"
MPV_DIR="$VENDOR_DIR/mpv"
BUILD_DIR="$MPV_DIR/buildout"
BUILD_MACHINE="$(uname -m)"
case "$BUILD_MACHINE" in
    arm64) FFMPEG_BUILD_ARCH="aarch64" ;;
    *) FFMPEG_BUILD_ARCH="$BUILD_MACHINE" ;;
esac
FFMPEG_BUILD_NAME="${FFMPEG_BUILD_NAME:-linux-$FFMPEG_BUILD_ARCH}"
FFMPEG_PREFIX="${FFMPEG_PREFIX:-$PROJECT_ROOT/vendor/ffmpeg-build/$FFMPEG_BUILD_NAME}"
LOCAL_INSTALL_PREFIX="${LOCAL_INSTALL_PREFIX:-$PROJECT_ROOT/install}"

if [ ! -d "$MPV_DIR" ]; then
    echo "Missing mpv source: $MPV_DIR"
    echo "Run: ./download.sh"
    exit 1
fi

for tool in git meson ninja pkg-config; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "$tool not found in PATH" >&2
        exit 1
    fi
done

bash "$PROJECT_ROOT/download.sh" --apply-linux-wayland-patch

BUILD_ARCH="$(uname -m)"
case "$BUILD_ARCH" in
    x86_64|aarch64|arm64) ;;
    *)
        echo "Warning: unverified Linux arch: $BUILD_ARCH" >&2
        ;;
esac

LOCAL_INSTALL_PREFIX="$LOCAL_INSTALL_PREFIX" bash "$PROJECT_ROOT/build-dvd-libs.sh"

PKG_CONFIG_DIRS=""
LD_LIBRARY_DIRS=""
if [ -d "$LOCAL_INSTALL_PREFIX/lib/pkgconfig" ]; then
    PKG_CONFIG_DIRS="$LOCAL_INSTALL_PREFIX/lib/pkgconfig"
    LD_LIBRARY_DIRS="$LOCAL_INSTALL_PREFIX/lib"
fi
if [ -d "$FFMPEG_PREFIX" ]; then
    PKG_CONFIG_DIRS="${PKG_CONFIG_DIRS:+$PKG_CONFIG_DIRS:}$FFMPEG_PREFIX/lib/pkgconfig"
    LD_LIBRARY_DIRS="${LD_LIBRARY_DIRS:+$LD_LIBRARY_DIRS:}$FFMPEG_PREFIX/lib"
fi
PKG_CONFIG_DIRS="${PKG_CONFIG_DIRS:+$PKG_CONFIG_DIRS:}/usr/local/lib/pkgconfig:/usr/local/share/pkgconfig"
export PKG_CONFIG_PATH="$PKG_CONFIG_DIRS:${PKG_CONFIG_PATH:-}"
if [ -n "$LD_LIBRARY_DIRS" ]; then
    export LD_LIBRARY_PATH="$LD_LIBRARY_DIRS:${LD_LIBRARY_PATH:-}"
fi
export XDG_CACHE_HOME="${XDG_CACHE_HOME:-$PROJECT_ROOT/.cache}"
mkdir -p "$XDG_CACHE_HOME"

echo "Building with FFMPEG_PREFIX=$FFMPEG_PREFIX (exists: $([ -d "$FFMPEG_PREFIX" ] && echo yes || echo no))"
echo "Using LOCAL_INSTALL_PREFIX=$LOCAL_INSTALL_PREFIX (exists: $([ -d "$LOCAL_INSTALL_PREFIX" ] && echo yes || echo no))"
echo "Using PKG_CONFIG_PATH=$PKG_CONFIG_PATH"

cd "$MPV_DIR"

MESON_ARGS=(
    --buildtype=release
    -Db_lundef=false
    -Dlibmpv=true
    -Dcplayer=false
    -Ddvdnav=enabled
    -Dlua=enabled
    -Dvulkan=enabled
    -Dwayland=enabled
    -Dgl=enabled
    -Dplain-gl=enabled
    -Degl=enabled
    -Degl-wayland=disabled
    -Degl-drm=disabled
    -Degl-x11=disabled
    -Dx11=disabled
    -Dpulse=enabled
)

if [ ! -d "$BUILD_DIR" ]; then
    echo "Configuring Meson..."
    meson setup buildout "${MESON_ARGS[@]}"
else
    echo "Reconfiguring Meson (wipe old options)..."
    meson setup buildout --reconfigure "${MESON_ARGS[@]}"
fi

echo "Building..."
meson compile -C buildout

SO_COUNT="$(ls -1 "$BUILD_DIR"/libmpv*.so* 2>/dev/null | wc -l | tr -d ' ')"
if [ "$SO_COUNT" = "0" ]; then
    echo "Build finished but no libmpv*.so* found in $BUILD_DIR" >&2
    exit 1
fi

echo "Build output ready in: $BUILD_DIR"
