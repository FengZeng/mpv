#!/usr/bin/env bash

set -euo pipefail
export LC_ALL=C

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD_DIR="${PROJECT_ROOT}/vendor/mpv/buildout"
SOIA_UTILS_DIR="${PROJECT_ROOT}/vendor/soia_utils"
CONFIG_DATA_SRC="${PROJECT_ROOT}/vendor/config.data"
OUT_DIR="${PROJECT_ROOT}/release"
PKG_NAME=""
CREATE_ARCHIVE=false
DEFAULT_PKG_NAME="libmpv-local-linux"
ORIGINAL_ARGC="$#"
BUILD_MACHINE="$(uname -m)"
case "$BUILD_MACHINE" in
  aarch64|arm64)
    TARGET_TRIPLE="aarch64-unknown-linux-gnu"
    ELF_MACHINE="AArch64"
    FFMPEG_BUILD_ARCH="aarch64"
    ;;
  x86_64)
    TARGET_TRIPLE="x86_64-unknown-linux-gnu"
    ELF_MACHINE="Advanced Micro Devices X86-64"
    FFMPEG_BUILD_ARCH="x86_64"
    ;;
  *)
    echo "Unsupported Linux architecture: $BUILD_MACHINE" >&2
    exit 1
    ;;
esac
FFMPEG_BUILD_NAME="${FFMPEG_BUILD_NAME:-linux-$FFMPEG_BUILD_ARCH}"
FFMPEG_PREFIX="${FFMPEG_PREFIX:-$PROJECT_ROOT/vendor/ffmpeg-build/$FFMPEG_BUILD_NAME}"
LOCAL_INSTALL_PREFIX="${LOCAL_INSTALL_PREFIX:-$PROJECT_ROOT/install}"
SOIA_UTILS_SRC="$SOIA_UTILS_DIR/$TARGET_TRIPLE/libsoia_utils.so"

usage() {
  cat <<'USAGE'
Usage:
  bash ./package-linux-runtime.sh --pkg-name <name> [--build-dir <dir>] [--out-dir <dir>] [--archive]

Build a self-contained Linux runtime package:
  - libmpv shared libraries (.so*)
  - runtime dependencies (host provides glibc, EGL and PulseAudio)
  - runtime search path rewritten to $ORIGIN
  - with --archive, a .tar.xz and SHA256 checksum in the current directory
Defaults:
  (no args) --pkg-name libmpv-local-linux
USAGE
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --build-dir)
      BUILD_DIR="$2"
      shift 2
      ;;
    --out-dir)
      OUT_DIR="$2"
      shift 2
      ;;
    --pkg-name)
      PKG_NAME="$2"
      shift 2
      ;;
    --archive)
      CREATE_ARCHIVE=true
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      usage
      exit 1
      ;;
  esac
done

if [ -z "$PKG_NAME" ]; then
  if [ "$ORIGINAL_ARGC" -eq 0 ]; then
    PKG_NAME="$DEFAULT_PKG_NAME"
  else
    echo "--pkg-name is required" >&2
    usage
    exit 1
  fi
fi

if [ ! -d "$BUILD_DIR" ]; then
  echo "Build directory not found: $BUILD_DIR" >&2
  exit 1
fi

for tool in readelf patchelf; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "$tool not found in PATH" >&2
    exit 1
  fi
done
if "$CREATE_ARCHIVE"; then
  for tool in xz sha256sum; do
    if ! command -v "$tool" >/dev/null 2>&1; then
      echo "$tool not found in PATH" >&2
      exit 1
    fi
  done
  if [[ "$PKG_NAME" == */* ]]; then
    echo "--pkg-name must be a file name" >&2
    exit 1
  fi
fi

mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd -P)"
TMP_DIR="$(mktemp -d "$OUT_DIR/.mpv-runtime.XXXXXX")"
ARCHIVE_TMP_DIR=""
cleanup() {
  if [ -n "$ARCHIVE_TMP_DIR" ]; then
    rm -rf -- "$ARCHIVE_TMP_DIR"
  fi
  rm -rf -- "$TMP_DIR"
}
trap cleanup EXIT

LIB_DIR="$TMP_DIR/lib"
VISITED_FILE="${TMP_DIR}/visited.txt"
mkdir -p "$LIB_DIR"
touch "$VISITED_FILE"
shopt -s nullglob

already_visited() {
  grep -Fqx -- "$1" "$VISITED_FILE"
}

mark_visited() {
  printf '%s\n' "$1" >> "$VISITED_FILE"
}

canonical_path() {
  readlink -f "$1" 2>/dev/null || realpath "$1"
}

list_needed_deps() {
  readelf -d "$1" 2>/dev/null | awk '
    /\(NEEDED\)/ {
      line=$0
      sub(/^.*\[/, "", line)
      sub(/\].*$/, "", line)
      if (line != "") print line
    }'
}

list_rpaths() {
  readelf -d "$1" 2>/dev/null | awk -F'[][]' '
    /\(RPATH\)|\(RUNPATH\)/ {
      if ($2 != "") print $2
    }'
}

verify_elf() {
  local file="$1"
  if ! readelf -h "$file" | awk -v machine="$ELF_MACHINE" '
    /^[[:space:]]*Class:/ {elf64 = ($2 == "ELF64")}
    /^[[:space:]]*Type:/ {shared = ($2 == "DYN")}
    /^[[:space:]]*Machine:/ {
      sub(/^[[:space:]]*Machine:[[:space:]]*/, "")
      native = ($0 == machine)
    }
    END {exit !(elf64 && shared && native)}
  '; then
    echo "Expected an ELF shared library for $BUILD_MACHINE: $file" >&2
    return 1
  fi
}

is_system_dep_path() {
  case "$(basename "$1")" in
    linux-vdso.so.1)
      return 0
      ;;
    ld-linux-x86-64.so.2|ld-linux-aarch64.so.1|ld-linux.so.2)
      return 0
      ;;
    libc.so.6|libm.so.6|libdl.so.2|libpthread.so.0|librt.so.1|libresolv.so.2)
      return 0
      ;;
    libEGL.so.1)
      return 0
      ;;
    libpulse.so.0)
      return 0
      ;;
    libnsl.so.1|libutil.so.1|libcrypt.so.1)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

resolve_dep() {
  local owner_dir="$1"
  local dep="$2"
  local rpaths="$3"
  local candidate rpath expanded path_dir
  local arch_dir="$FFMPEG_BUILD_ARCH-linux-gnu"

  candidate="${dep//\$\{ORIGIN\}/$owner_dir}"
  candidate="${candidate//\$ORIGIN/$owner_dir}"
  if [[ "$candidate" == */* ]]; then
    if [[ "$candidate" != /* ]]; then
      candidate="$owner_dir/$candidate"
    fi
    [ -f "$candidate" ] && printf '%s\n' "$candidate"
    return
  fi

  while IFS= read -r rpath; do
    [ -n "$rpath" ] || continue
    IFS=':' read -r -a _rpaths <<< "$rpath"
    for expanded in "${_rpaths[@]}"; do
      [ -n "$expanded" ] || continue
      expanded="${expanded//\$\{ORIGIN\}/$owner_dir}"
      expanded="${expanded//\$ORIGIN/$owner_dir}"
      candidate="${expanded}/${dep}"
      [ -f "$candidate" ] && { echo "$candidate"; return 0; }
    done
  done <<< "$rpaths"

  for path_dir in \
    "$owner_dir" \
    "$BUILD_DIR" \
    "$LOCAL_INSTALL_PREFIX/lib" \
    "$FFMPEG_PREFIX/lib" \
    "/usr/local/lib" \
    "/usr/lib/${arch_dir}" \
    "/lib/${arch_dir}" \
    "/usr/lib64" \
    "/lib64" \
    "/usr/lib" \
    "/lib"; do
    [ -n "$path_dir" ] || continue
    candidate="${path_dir}/${dep}"
    [ -f "$candidate" ] && { echo "$candidate"; return 0; }
  done

  local -a library_paths
  IFS=':' read -r -a library_paths <<< "${LD_LIBRARY_PATH:-}"
  for path_dir in "${library_paths[@]}"; do
    [ -n "$path_dir" ] || continue
    candidate="${path_dir}/${dep}"
    if [ -f "$candidate" ]; then
      echo "$candidate"
      return 0
    fi
  done
  return 1
}

scan_and_copy_deps() {
  local owner="$1"
  local owner_canonical owner_dir needed rpaths dep resolved target

  owner_canonical="$(canonical_path "$owner")"
  if already_visited "$owner_canonical"; then
    return 0
  fi
  verify_elf "$owner"
  mark_visited "$owner_canonical"
  owner_dir="$(cd "$(dirname "$owner")" && pwd -P)"
  needed="$(list_needed_deps "$owner")"
  rpaths="$(list_rpaths "$owner")"

  while IFS= read -r dep; do
    [ -n "$dep" ] || continue

    if is_system_dep_path "$dep"; then
      continue
    fi

    if ! resolved="$(resolve_dep "$owner_dir" "$dep" "$rpaths")"; then
      echo "Unresolved non-system dependency: $dep (owner: $owner)" >&2
      return 1
    fi

    target="$LIB_DIR/${dep##*/}"
    if [ -e "$target" ]; then
      if ! cmp -s "$resolved" "$target"; then
        echo "Conflicting sources for $dep (owner: $owner, resolved: $resolved)" >&2
        return 1
      fi
    else
      cp -vL "$resolved" "$target"
      chmod u+w "$target"
    fi

    scan_and_copy_deps "$resolved"
  done <<< "$needed"
}

rewrite_runtime_paths() {
  local file needed dep
  for file in "$LIB_DIR"/*.so*; do
    [ -f "$file" ] || continue
    [ -L "$file" ] && continue
    needed="$(list_needed_deps "$file")"
    while IFS= read -r dep; do
      if [[ "$dep" == */* ]]; then
        patchelf --replace-needed "$dep" "${dep##*/}" "$file"
      fi
    done <<< "$needed"
    patchelf --set-rpath '$ORIGIN' "$file"
  done
}

strip_shared_libs_if_possible() {
  local file
  if ! command -v strip >/dev/null 2>&1; then
    echo "Warning: strip not found; skip symbol stripping." >&2
    return 0
  fi

  for file in "$LIB_DIR"/*.so*; do
    [ -f "$file" ] || continue
    [ -L "$file" ] && continue
    strip --strip-unneeded "$file" 2>/dev/null || strip "$file" || true
  done
}

verify_deps_resolved() {
  local file link_target needed dep

  for file in "$LIB_DIR"/*.so*; do
    if [ -L "$file" ]; then
      link_target="$(readlink "$file")"
      if [[ "$link_target" == */* || ! -f "$file" ]]; then
        echo "Invalid packaged library symlink: $file -> $link_target" >&2
        return 1
      fi
      continue
    fi
    needed="$(list_needed_deps "$file")"
    while IFS= read -r dep; do
      [ -n "$dep" ] || continue

      if is_system_dep_path "$dep"; then
        continue
      fi

      if [ -f "$LIB_DIR/$dep" ]; then
        continue
      fi

      echo "Packaged dependency missing: $dep (owner: $file)" >&2
      return 1
    done <<< "$needed"
  done
}

copy_root_mpv_libs() {
  local src
  if [ ! -f "$BUILD_DIR/libmpv.so.2" ]; then
    echo "Missing libmpv.so.2 in $BUILD_DIR" >&2
    return 1
  fi
  for src in "$BUILD_DIR"/libmpv*.so*; do
    if [ -f "$src" ] || [ -L "$src" ]; then
      cp -vP "$src" "$LIB_DIR/"
    fi
  done
}

copy_soia_utils_lib() {
  if [ ! -f "$SOIA_UTILS_SRC" ]; then
    echo "soia_utils shared library not found: $SOIA_UTILS_SRC" >&2
    return 1
  fi
  cp -vL "$SOIA_UTILS_SRC" "$LIB_DIR/"
}

verify_soia_wayland_backend() {
  local mpv_symbols soia_symbols vulkan_symbol suffix symbol resolver
  mpv_symbols="$(readelf --wide --dyn-syms "$LIB_DIR/libmpv.so.2")"
  soia_symbols="$(readelf --wide --dyn-syms "$LIB_DIR/libsoia_utils.so")"

  vulkan_symbol="$(awk '$7 == "UND" && $8 ~ /^ra_ctx_vulkan_soia_wayland(_v[[:digit:]]+)?$/ {print $8; exit}' <<< "$mpv_symbols")"
  if [ -z "$vulkan_symbol" ]; then
    echo "libmpv is missing the Soia Wayland Vulkan backend reference." >&2
    return 1
  fi
  suffix="${vulkan_symbol#ra_ctx_vulkan_soia_wayland}"

  for symbol in "$vulkan_symbol" "ra_ctx_opengl_soia_wayland$suffix"; do
    if ! awk -v symbol="$symbol" '$7 == "UND" && $8 == symbol {found = 1} END {exit !found}' <<< "$mpv_symbols"; then
      echo "libmpv must reference $symbol." >&2
      return 1
    fi
    if ! awk -v symbol="$symbol" '
      $4 == "OBJECT" && $5 == "GLOBAL" && $6 == "DEFAULT" && $7 != "UND" && $8 == symbol {found = 1}
      END {exit !found}
    ' <<< "$soia_symbols"; then
      echo "libsoia_utils.so must export $symbol. Rebuild it with the matching mpv build." >&2
      return 1
    fi
  done

  resolver="mpv_soia_wayland_vk_resolve$suffix"
  if ! awk -v symbol="$resolver" '
    $4 == "FUNC" && $5 == "GLOBAL" && $6 == "DEFAULT" && $7 != "UND" && $8 == symbol {found = 1}
    END {exit !found}
  ' <<< "$mpv_symbols"; then
    echo "libmpv must export $resolver." >&2
    return 1
  fi
}

copy_config_data() {
  if [ ! -f "$CONFIG_DATA_SRC" ]; then
    echo "Required config file not found: $CONFIG_DATA_SRC" >&2
    exit 1
  fi

  cp -vP "$CONFIG_DATA_SRC" "${LIB_DIR}/config.data"
}

install_runtime() {
  local final_dir="$OUT_DIR/lib"
  local previous_dir="$TMP_DIR/previous-lib"
  if [ -e "$final_dir" ] || [ -L "$final_dir" ]; then
    mv -T -- "$final_dir" "$previous_dir"
  fi
  if ! mv -T -- "$LIB_DIR" "$final_dir"; then
    if [ -e "$previous_dir" ] || [ -L "$previous_dir" ]; then
      mv -T -- "$previous_dir" "$final_dir"
    fi
    return 1
  fi
}

echo "Preparing Linux runtime bundle from: $BUILD_DIR"
copy_root_mpv_libs
copy_soia_utils_lib
verify_elf "$LIB_DIR/libmpv.so.2"
verify_elf "$LIB_DIR/libsoia_utils.so"
verify_soia_wayland_backend
copy_config_data

for file in "$BUILD_DIR"/libmpv*.so* "$SOIA_UTILS_SRC"; do
  [ -f "$file" ] || continue
  scan_and_copy_deps "$file"
done

rewrite_runtime_paths
if "$CREATE_ARCHIVE"; then
  strip_shared_libs_if_possible
fi
verify_deps_resolved

if "$CREATE_ARCHIVE"; then
  ARCHIVE_NAME="${PKG_NAME}.tar.xz"
  ARCHIVE_TMP_DIR="$(mktemp -d "$PWD/.mpv-runtime-archive.XXXXXX")"
  tar -cf - -C "$TMP_DIR" lib | xz -T2 -6 > "$ARCHIVE_TMP_DIR/$ARCHIVE_NAME"
  (cd "$ARCHIVE_TMP_DIR" && sha256sum -- "$ARCHIVE_NAME" > "$ARCHIVE_NAME.sha256")
fi

install_runtime
echo "Prepared runtime libraries: $OUT_DIR/lib"
if "$CREATE_ARCHIVE"; then
  mv -fT -- "$ARCHIVE_TMP_DIR/$ARCHIVE_NAME" "$ARCHIVE_NAME"
  mv -fT -- "$ARCHIVE_TMP_DIR/$ARCHIVE_NAME.sha256" "$ARCHIVE_NAME.sha256"
  echo "Created package: $ARCHIVE_NAME"
  echo "Created checksum: $ARCHIVE_NAME.sha256"
fi
