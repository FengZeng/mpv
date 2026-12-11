#!/usr/bin/env bash

set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VENDOR_DIR="$PROJECT_ROOT/vendor"
MPV_DIR="$VENDOR_DIR/mpv"
MPV_VERSION="${MPV_VERSION:-0.41.0}"
VERSION_FILE="$MPV_DIR/.mpv-version"
TARBALL="$VENDOR_DIR/mpv-v${MPV_VERSION}.tar.gz"
SOURCE_URL="https://github.com/mpv-player/mpv/archive/refs/tags/v${MPV_VERSION}.tar.gz"

apply_disc_image_patch() {
    local patch_file="$PROJECT_ROOT/patches/mpv/0002-play-loopback-disc-images.patch"
    if git -C "$PROJECT_ROOT" apply --reverse --check --directory=vendor/mpv "$patch_file" 2>/dev/null; then
        return
    fi
    git -C "$PROJECT_ROOT" apply --directory=vendor/mpv "$patch_file"
}

apply_linux_wayland_vulkan_patch() {
    local linux_patch
    IFS= read -r -d '' linux_patch <<'PATCH' || true
diff --git a/video/out/gpu/context.c b/video/out/gpu/context.c
--- a/video/out/gpu/context.c
+++ b/video/out/gpu/context.c
@@ -33,6 +33,12 @@
 #include "context.h"
 #include "spirv.h"

+#if defined(__linux__) && HAVE_WAYLAND && HAVE_VULKAN
+#include "mpv/client.h"
+#include "video/out/vulkan/context.h"
+#include "video/out/vulkan/utils.h"
+#endif
+
 /* OpenGL */
 extern const struct ra_ctx_fns ra_ctx_glx;
 extern const struct ra_ctx_fns ra_ctx_x11_egl;
@@ -76,6 +82,31 @@
     .uninit         = dummy_uninit,
 };

+#if defined(__linux__) && HAVE_WAYLAND && HAVE_VULKAN
+extern const struct ra_ctx_fns ra_ctx_vulkan_soia_wayland;
+
+typedef void (*SoiaWaylandVkProc)(void);
+MPV_EXPORT SoiaWaylandVkProc mpv_soia_wayland_vk_resolve(const char *name);
+
+SoiaWaylandVkProc mpv_soia_wayland_vk_resolve(const char *name)
+{
+    if (!name)
+        return NULL;
+
+#define RESOLVE(fn) if (strcmp(name, #fn) == 0) return (SoiaWaylandVkProc)fn
+    RESOLVE(mpvk_init);
+    RESOLVE(mpvk_uninit);
+    RESOLVE(ra_vk_ctx_init);
+    RESOLVE(ra_vk_ctx_uninit);
+    RESOLVE(ra_vk_ctx_resize);
+    RESOLVE(vo_wakeup);
+    RESOLVE(ra_add_native_resource);
+    RESOLVE(vkGetInstanceProcAddr);
+#undef RESOLVE
+    return NULL;
+}
+#endif
+
 static const struct ra_ctx_fns *const contexts[] = {
     &ra_ctx_dummy,
 // Direct3D contexts:
@@ -90,6 +121,9 @@
 #endif
 #if HAVE_WAYLAND
     &ra_ctx_vulkan_wayland,
+#if defined(__linux__)
+    &ra_ctx_vulkan_soia_wayland,
+#endif
 #endif
 #if HAVE_X11
     &ra_ctx_vulkan_xlib,
PATCH
    if git -C "$PROJECT_ROOT" apply --reverse --check --directory=vendor/mpv - <<< "$linux_patch" 2>/dev/null; then
        return
    fi
    git -C "$PROJECT_ROOT" apply --directory=vendor/mpv - <<< "$linux_patch"
}

apply_linux_wayland_patch() {
    local egl_patch
    IFS= read -r -d '' egl_patch <<'PATCH' || true
diff --git a/video/out/gpu/context.c b/video/out/gpu/context.c
--- a/video/out/gpu/context.c
+++ b/video/out/gpu/context.c
@@ -33,10 +33,18 @@
 #include "context.h"
 #include "spirv.h"

-#if defined(__linux__) && HAVE_WAYLAND && HAVE_VULKAN
+#if defined(__linux__) && HAVE_WAYLAND
+#if HAVE_VULKAN || (HAVE_GL && HAVE_EGL)
 #include "mpv/client.h"
+#endif
+#if HAVE_GL && HAVE_EGL
+#include "video/out/opengl/context.h"
+#include "video/out/opengl/egl_helpers.h"
+#endif
+#if HAVE_VULKAN
 #include "video/out/vulkan/context.h"
 #include "video/out/vulkan/utils.h"
+#endif
 #endif

 /* OpenGL */
@@ -82,9 +90,15 @@
     .uninit         = dummy_uninit,
 };

-#if defined(__linux__) && HAVE_WAYLAND && HAVE_VULKAN
+#if defined(__linux__) && HAVE_WAYLAND
+#if HAVE_GL && HAVE_EGL
+extern const struct ra_ctx_fns ra_ctx_opengl_soia_wayland;
+#endif
+#if HAVE_VULKAN
 extern const struct ra_ctx_fns ra_ctx_vulkan_soia_wayland;
-
+#endif
+
+#if HAVE_VULKAN || (HAVE_GL && HAVE_EGL)
 typedef void (*SoiaWaylandVkProc)(void);
 MPV_EXPORT SoiaWaylandVkProc mpv_soia_wayland_vk_resolve(const char *name);

@@ -94,17 +108,30 @@
         return NULL;

 #define RESOLVE(fn) if (strcmp(name, #fn) == 0) return (SoiaWaylandVkProc)fn
+#if HAVE_VULKAN
     RESOLVE(mpvk_init);
     RESOLVE(mpvk_uninit);
     RESOLVE(ra_vk_ctx_init);
     RESOLVE(ra_vk_ctx_uninit);
     RESOLVE(ra_vk_ctx_resize);
+    RESOLVE(vkGetInstanceProcAddr);
+#endif
+#if HAVE_GL && HAVE_EGL
+    RESOLVE(mpegl_get_display);
+    RESOLVE(mpegl_create_context_cb);
+    RESOLVE(mpegl_create_window_surface);
+    RESOLVE(mpegl_load_functions);
+    RESOLVE(ra_gl_ctx_init);
+    RESOLVE(ra_gl_ctx_uninit);
+    RESOLVE(ra_gl_ctx_resize);
+    RESOLVE(ta_zalloc_size);
+#endif
     RESOLVE(vo_wakeup);
     RESOLVE(ra_add_native_resource);
-    RESOLVE(vkGetInstanceProcAddr);
 #undef RESOLVE
     return NULL;
 }
+#endif
 #endif

 static const struct ra_ctx_fns *const contexts[] = {
@@ -135,6 +162,9 @@
 #endif

 // OpenGL contexts:
+#if defined(__linux__) && HAVE_WAYLAND && HAVE_GL && HAVE_EGL
+    &ra_ctx_opengl_soia_wayland,
+#endif
 #if HAVE_EGL_ANDROID
     &ra_ctx_android,
 #endif
diff --git a/video/out/opengl/egl_helpers.h b/video/out/opengl/egl_helpers.h
--- a/video/out/opengl/egl_helpers.h
+++ b/video/out/opengl/egl_helpers.h
@@ -20,4 +20,6 @@ struct mpegl_cb {
     // be found.
     int (*refine_config)(void *user_data, EGLConfig *configs, int num_configs);
     void *user_data;
+    // Skip desktop OpenGL on a retry while respecting --opengl-es=no.
+    bool gles_only;
 };
diff --git a/video/out/opengl/egl_helpers.c b/video/out/opengl/egl_helpers.c
--- a/video/out/opengl/egl_helpers.c
+++ b/video/out/opengl/egl_helpers.c
@@ -322,5 +322,5 @@ bool mpegl_create_context_cb(struct ra_ctx *ctx, EGLDisplay display,
     bool r = false;
-    if (!r && (mode == GLES_NO || mode == GLES_AUTO))
+    if (!cb.gles_only && (mode == GLES_NO || mode == GLES_AUTO))
         r = create_context(ctx, display, false, cb, opts, out_context, out_config);
     if (!r && (mode == GLES_YES || mode == GLES_AUTO))
         r = create_context(ctx, display, true, cb, opts, out_context, out_config);
PATCH
    if git -C "$PROJECT_ROOT" apply --reverse --check --directory=vendor/mpv - <<< "$egl_patch" 2>/dev/null; then
        return
    fi
    apply_linux_wayland_vulkan_patch
    git -C "$PROJECT_ROOT" apply --directory=vendor/mpv - <<< "$egl_patch"
}

apply_runtime_patches() {
    apply_disc_image_patch
    if [ "$(uname -s)" = "Linux" ]; then
        apply_linux_wayland_patch
    fi
}

if [ "${1:-}" = "--apply-linux-wayland-patch" ]; then
    apply_linux_wayland_patch
    exit 0
fi

mkdir -p "$VENDOR_DIR"

if [ -f "$VERSION_FILE" ] && [ "$(cat "$VERSION_FILE")" = "$MPV_VERSION" ]; then
    apply_runtime_patches
    echo "mpv v${MPV_VERSION} already exists at $MPV_DIR"
    exit 0
fi

apply_patch() {
    patch -d vendor/mpv -p1 -N <<'PATCH'
diff --git a/player/scripting.c b/player/scripting.c
index cb3257e1b4..de23b7e893 100644
--- a/player/scripting.c
+++ b/player/scripting.c
@@ -38,6 +38,7 @@
 #include "mpv/client.h"
 #include "mpv/render.h"
 #include "mpv/stream_cb.h"
+#include "video/out/vulkan/context.h"

 extern const struct mp_scripting mp_scripting_lua;
 extern const struct mp_scripting mp_scripting_cplugin;
@@ -376,6 +377,8 @@ static void init_sym_table(struct mp_script_args *args, void *lib) {

     INIT_SYM(mpv_stream_cb_add_ro);

+    INIT_SYM(ra_vk_ctx_init);
+    INIT_SYM(ra_vk_ctx_uninit);
 #undef INIT_SYM
 }

diff --git a/video/out/gpu/context.c b/video/out/gpu/context.c
index 60c0641a70..9ce32d9566 100644
--- a/video/out/gpu/context.c
+++ b/video/out/gpu/context.c
@@ -50,6 +50,7 @@ extern const struct ra_ctx_fns ra_ctx_vulkan_xlib;
 extern const struct ra_ctx_fns ra_ctx_vulkan_android;
 extern const struct ra_ctx_fns ra_ctx_vulkan_display;
 extern const struct ra_ctx_fns ra_ctx_vulkan_mac;
+extern const struct ra_ctx_fns ra_ctx_vulkan_soia;

 /* Direct3D 11 */
 extern const struct ra_ctx_fns ra_ctx_d3d11;
@@ -94,6 +95,7 @@ static const struct ra_ctx_fns *const contexts[] = {
     &ra_ctx_vulkan_xlib,
 #endif
 #if HAVE_COCOA && HAVE_SWIFT
+    &ra_ctx_vulkan_soia,
     &ra_ctx_vulkan_mac,
 #endif
 #endif
diff --git a/video/out/vulkan/context.h b/video/out/vulkan/context.h
index c3013edbd1..ebcce72c7f 100644
--- a/video/out/vulkan/context.h
+++ b/video/out/vulkan/context.h
@@ -2,10 +2,11 @@

 #include "video/out/gpu/context.h"
 #include "common.h"
+#include "mpv/client.h"

 // Helpers for ra_ctx based on ra_vk. These initialize ctx->ra and ctx->swchain.
-void ra_vk_ctx_uninit(struct ra_ctx *ctx);
-bool ra_vk_ctx_init(struct ra_ctx *ctx, struct mpvk_ctx *vk,
+MPV_EXPORT void ra_vk_ctx_uninit(struct ra_ctx *ctx);
+MPV_EXPORT bool ra_vk_ctx_init(struct ra_ctx *ctx, struct mpvk_ctx *vk,
                     struct ra_ctx_params params,
                     VkPresentModeKHR preferred_mode);
PATCH
}

echo "Downloading mpv v${MPV_VERSION}..."
rm -rf "$MPV_DIR"
mkdir -p "$MPV_DIR"
curl --fail --location --retry 3 --retry-delay 2 --output "$TARBALL" "$SOURCE_URL"
tar -zxf "$TARBALL" -C "$MPV_DIR" --strip-components=1 && apply_patch
patch -d vendor/mpv -p1 -N < patches/mpv/0001-ao_coreaudio-fix-init-failure-on-macOS-27.patch
apply_runtime_patches
echo "$MPV_VERSION" > "$VERSION_FILE"
rm -f "$TARBALL"
echo "Done: $MPV_DIR"

#libdovi
LIBDOVI_VERSION="3.4.0"
LIBDOVI_TARBALL="$VENDOR_DIR/libdovi-${LIBDOVI_VERSION}.tar.gz"
LIBDOVI_DIR="$VENDOR_DIR/libdovi"
LIBDOVI_SRC_URL="https://github.com/quietvoid/dovi_tool/archive/refs/tags/libdovi-${LIBDOVI_VERSION}.tar.gz"
curl --fail --location --retry 3 --retry-delay 2 --output "$LIBDOVI_TARBALL" "$LIBDOVI_SRC_URL"
rm -rf "$LIBDOVI_DIR"
mkdir -p "$LIBDOVI_DIR"
tar -zxf "$LIBDOVI_TARBALL" -C "$LIBDOVI_DIR" --strip-components=1
rm -f "$LIBDOVI_TARBALL"
echo "Done: $LIBDOVI_DIR"

# libplacebo
LIBPLACEBO_REPO="https://github.com/haasn/libplacebo.git"
LIBPLACEBO_REF="v7.360.1"
LIBPLACEBO_DIR="$VENDOR_DIR/libplacebo"
rm -rf "$LIBPLACEBO_DIR"
echo "Downloading libplacebo ${LIBPLACEBO_REF}..."
git clone \
    --branch "$LIBPLACEBO_REF" \
    --depth 1 \
    --recurse-submodules \
    --shallow-submodules \
    "$LIBPLACEBO_REPO" \
    "$LIBPLACEBO_DIR"
echo "Done: $LIBPLACEBO_DIR"
