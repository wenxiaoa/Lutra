#!/usr/bin/env bash
set -euo pipefail

HOMEBREW_PREFIX="${HOMEBREW_PREFIX:-/opt/homebrew}"
export PATH="${HOMEBREW_PREFIX}/bin:/usr/local/bin:$PATH"

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
OUT_PREFIX="${PROJECT_DIR}/.build/embedded-mpv"
CACHE_DIR="${PROJECT_DIR}/.build/mpv-src-cache"
MPV_VER="0.42.0"
BUILD_STAMP="lutra-moltenvk-v3-nostubs-no-mac-client"

if [ -f "${OUT_PREFIX}/lib/libmpv.2.dylib" ] && [ -f "${OUT_PREFIX}/.build-stamp" ]; then
    if [ "$(cat "${OUT_PREFIX}/.build-stamp")" = "${BUILD_STAMP}" ] && \
       ! nm -u "${OUT_PREFIX}/lib/libmpv.2.dylib" | grep -qE '^_cocoa_' && \
       strings "${OUT_PREFIX}/lib/libmpv.2.dylib" | grep -q "Embedded CAMetalLayer/MoltenVK"; then
        echo "   Embedded MoltenVK libmpv.2.dylib already verified at ${OUT_PREFIX}/lib/libmpv.2.dylib"
        exit 0
    fi
fi

if ! command -v meson >/dev/null 2>&1 || ! command -v ninja >/dev/null 2>&1 || ! command -v pkgconf >/dev/null 2>&1; then
    echo "⚠️  meson/ninja/pkgconf not found; falling back to system Homebrew libmpv (OpenGL EDR fallback)."
    exit 0
fi

echo "==> Building embedded windowless MoltenVK + libplacebo libmpv ${MPV_VER}..."
mkdir -p "${CACHE_DIR}" "${OUT_PREFIX}"

TARBALL="${CACHE_DIR}/mpv-${MPV_VER}.tar.gz"
SRC_ROOT="${CACHE_DIR}/mpv-${MPV_VER}"

if [ ! -f "${TARBALL}" ]; then
    curl -fsSL "https://github.com/mpv-player/mpv/archive/refs/tags/v${MPV_VER}.tar.gz" -o "${TARBALL}"
fi

rm -rf "${SRC_ROOT}"
tar -xzf "${TARBALL}" -C "${CACHE_DIR}"

cat << 'EOF' > "${SRC_ROOT}/video/out/vulkan/context_moltenvk.m"
#import <QuartzCore/CAMetalLayer.h>
#import <Metal/Metal.h>
#import <os/lock.h>
#import <math.h>

#ifndef VK_USE_PLATFORM_METAL_EXT
#define VK_USE_PLATFORM_METAL_EXT
#endif
#include <vulkan/vulkan.h>
#include <vulkan/vulkan_metal.h>

#include "options/options.h"
#include "video/out/vo.h"
#include "video/out/gpu/context.h"
#include "common.h"
#include "context.h"
#include "utils.h"

static void *const kLutraMetalKVOContext = (void *)&kLutraMetalKVOContext;

@interface _LutraMPVMoltenVKObserver : NSObject {
    os_unfair_lock _lock;
    struct vo *_vo;
    CAMetalLayer *_observedLayer;
    BOOL _registered;
    BOOL _invalidated;
}
- (instancetype)initWithVO:(struct vo *)vo layer:(CAMetalLayer *)layer;
- (void)invalidate;
@end

@implementation _LutraMPVMoltenVKObserver

- (instancetype)initWithVO:(struct vo *)vo layer:(CAMetalLayer *)layer {
    self = [super init];
    if (self) {
        _lock = OS_UNFAIR_LOCK_INIT;
        _vo = vo;
        _observedLayer = [layer retain];
        _registered = NO;
        _invalidated = NO;

        _LutraMPVMoltenVKObserver *retainedSelf = [self retain];
        void (^registerBlock)(void) = ^{
            os_unfair_lock_lock(&retainedSelf->_lock);
            BOOL shouldRegister = !retainedSelf->_invalidated && !retainedSelf->_registered && retainedSelf->_observedLayer != nil;
            CAMetalLayer *target = shouldRegister ? retainedSelf->_observedLayer : nil;
            if (shouldRegister) {
                retainedSelf->_registered = YES;
            }
            os_unfair_lock_unlock(&retainedSelf->_lock);

            if (target) {
                [target addObserver:retainedSelf
                         forKeyPath:@"drawableSize"
                            options:NSKeyValueObservingOptionNew
                            context:kLutraMetalKVOContext];
                [target addObserver:retainedSelf
                         forKeyPath:@"bounds"
                            options:NSKeyValueObservingOptionNew
                            context:kLutraMetalKVOContext];
            }
            [retainedSelf release];
        };

        if ([NSThread isMainThread]) {
            registerBlock();
        } else {
            dispatch_async(dispatch_get_main_queue(), registerBlock);
        }
    }
    return self;
}

- (void)observeValueForKeyPath:(NSString *)keyPath
                      ofObject:(id)object
                        change:(NSDictionary<NSKeyValueChangeKey,id> *)change
                       context:(void *)context {
    if (context != kLutraMetalKVOContext) {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
        return;
    }
    os_unfair_lock_lock(&_lock);
    if (!_invalidated && _vo != NULL) {
        // vo_wakeup only signals a leaf mutex+condvar, guaranteeing _vo cannot be freed during wakeup.
        vo_wakeup(_vo);
    }
    os_unfair_lock_unlock(&_lock);
}

- (void)invalidate {
    os_unfair_lock_lock(&_lock);
    _invalidated = YES;
    _vo = NULL;
    os_unfair_lock_unlock(&_lock);

    _LutraMPVMoltenVKObserver *retainedSelf = [self retain];
    void (^teardownBlock)(void) = ^{
        os_unfair_lock_lock(&retainedSelf->_lock);
        CAMetalLayer *layerToRelease = retainedSelf->_observedLayer;
        BOOL wasRegistered = retainedSelf->_registered;
        retainedSelf->_observedLayer = nil;
        retainedSelf->_registered = NO;
        os_unfair_lock_unlock(&retainedSelf->_lock);

        if (layerToRelease) {
            if (wasRegistered) {
                @try {
                    [layerToRelease removeObserver:retainedSelf
                                        forKeyPath:@"drawableSize"
                                           context:kLutraMetalKVOContext];
                    [layerToRelease removeObserver:retainedSelf
                                        forKeyPath:@"bounds"
                                           context:kLutraMetalKVOContext];
                } @catch (NSException *exception) {
                    (void)exception;
                }
            }
            [layerToRelease release];
        }
        [retainedSelf release];
    };

    if ([NSThread isMainThread]) {
        teardownBlock();
    } else {
        dispatch_async(dispatch_get_main_queue(), teardownBlock);
    }
}

- (void)dealloc {
    if (_observedLayer) {
        [_observedLayer release];
        _observedLayer = nil;
    }
    [super dealloc];
}

@end

struct priv {
    struct mpvk_ctx vk;
    CAMetalLayer *layer;
    _LutraMPVMoltenVKObserver *observer;
    int last_w;
    int last_h;
};

static void query_layer_pixels(CAMetalLayer *layer, int *out_w, int *out_h)
{
    CGSize ds = layer.drawableSize;
    if (ds.width >= 16.0 && ds.height >= 16.0 && isfinite(ds.width) && isfinite(ds.height)) {
        *out_w = (int)llround(ds.width);
        *out_h = (int)llround(ds.height);
        return;
    }
    CGFloat scale = layer.contentsScale > 0.1 ? layer.contentsScale : 2.0;
    CGRect b = layer.bounds;
    double w = isfinite(b.size.width) ? b.size.width * scale : 64.0;
    double h = isfinite(b.size.height) ? b.size.height * scale : 64.0;
    *out_w = MPMAX((int)llround(w), 64);
    *out_h = MPMAX((int)llround(h), 64);
}

static void moltenvk_uninit(struct ra_ctx *ctx)
{
    struct priv *p = ctx->priv;
    if (!p)
        return;
    if (p->observer) {
        [p->observer invalidate];
        [p->observer release];
        p->observer = nil;
    }
    ra_vk_ctx_uninit(ctx);
    mpvk_uninit(&p->vk);
    if (p->layer) {
        CAMetalLayer *layerToRelease = p->layer;
        p->layer = nil;
        if ([NSThread isMainThread]) {
            [layerToRelease release];
        } else {
            dispatch_async(dispatch_get_main_queue(), ^{
                [layerToRelease release];
            });
        }
    }
}

static bool moltenvk_init(struct ra_ctx *ctx)
{
    struct priv *p = ctx->priv = talloc_zero(ctx, struct priv);
    struct mpvk_ctx *vk = &p->vk;
    int msgl = ctx->opts.probing ? MSGL_V : MSGL_ERR;

    int64_t wid = ctx->vo->opts->WinID;
    if (wid <= 0) {
        MP_MSG(ctx, msgl, "moltenvk requires --wid set to a valid CAMetalLayer pointer.\n");
        return false;
    }

    id candidate = (id)(intptr_t)wid;
    if (!candidate || ![candidate isKindOfClass:[CAMetalLayer class]]) {
        MP_MSG(ctx, msgl, "moltenvk --wid is not a CAMetalLayer instance.\n");
        return false;
    }
    CAMetalLayer *layer = [(CAMetalLayer *)candidate retain];
    if (!layer.device) {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        layer.device = dev;
        [dev release];
    }
    p->layer = layer;

    if (!mpvk_init(vk, ctx, VK_EXT_METAL_SURFACE_EXTENSION_NAME))
        goto error;

    VkMetalSurfaceCreateInfoEXT metal_info = {
        .sType = VK_STRUCTURE_TYPE_METAL_SURFACE_CREATE_INFO_EXT,
        .pNext = NULL,
        .flags = 0,
        .pLayer = layer,
    };

    VkInstance inst = vk->vkinst->instance;
    VkResult res = vkCreateMetalSurfaceEXT(inst, &metal_info, NULL, &vk->surface);
    if (res != VK_SUCCESS) {
        MP_MSG(ctx, msgl, "Failed creating Vulkan Metal surface (%d)\n", (int)res);
        goto error;
    }

    struct ra_ctx_params params = {0};
    if (!ra_vk_ctx_init(ctx, vk, params, VK_PRESENT_MODE_FIFO_KHR))
        goto error;

    int w = 0, h = 0;
    query_layer_pixels(layer, &w, &h);
    p->last_w = w;
    p->last_h = h;
    ra_vk_ctx_resize(ctx, w, h);

    p->observer = [[_LutraMPVMoltenVKObserver alloc] initWithVO:ctx->vo layer:layer];
    return true;

error:
    moltenvk_uninit(ctx);
    return false;
}

static bool moltenvk_reconfig(struct ra_ctx *ctx)
{
    struct priv *p = ctx->priv;
    if (!p || !p->layer)
        return false;
    int w = 0, h = 0;
    query_layer_pixels(p->layer, &w, &h);
    p->last_w = w;
    p->last_h = h;
    return ra_vk_ctx_resize(ctx, w, h);
}

static int moltenvk_control(struct ra_ctx *ctx, int *events, int request, void *arg)
{
    (void)arg;
    struct priv *p = ctx->priv;
    if (!p || !p->layer)
        return VO_NOTIMPL;

    if (request == VOCTRL_CHECK_EVENTS) {
        int w = 0, h = 0;
        query_layer_pixels(p->layer, &w, &h);
        if (w != p->last_w || h != p->last_h) {
            p->last_w = w;
            p->last_h = h;
            ra_vk_ctx_resize(ctx, w, h);
            *events |= VO_EVENT_RESIZE | VO_EVENT_EXPOSE;
        }
        return VO_TRUE;
    }
    return VO_NOTIMPL;
}

const struct ra_ctx_fns ra_ctx_vulkan_moltenvk = {
    .type           = "vulkan",
    .name           = "moltenvk",
    .description    = "Embedded CAMetalLayer/MoltenVK",
    .reconfig       = moltenvk_reconfig,
    .control        = moltenvk_control,
    .init           = moltenvk_init,
    .uninit         = moltenvk_uninit,
};
EOF

python3 - "${SRC_ROOT}" << 'PY'
import sys, pathlib

root = pathlib.Path(sys.argv[1])

ctx_c = root / "video/out/gpu/context.c"
txt = ctx_c.read_text()
assert "ra_ctx_vulkan_mac;" in txt, "Expected ra_ctx_vulkan_mac declaration"
txt = txt.replace(
    "extern const struct ra_ctx_fns ra_ctx_vulkan_mac;",
    "extern const struct ra_ctx_fns ra_ctx_vulkan_moltenvk;\nextern const struct ra_ctx_fns ra_ctx_vulkan_mac;"
)
txt = txt.replace(
    "// Vulkan contexts:\n#if HAVE_VULKAN",
    "// Vulkan contexts:\n#if HAVE_VULKAN\n#if defined(__APPLE__)\n    &ra_ctx_vulkan_moltenvk,\n#endif"
)
ctx_c.write_text(txt)

meson_b = root / "meson.build"
mtxt = meson_b.read_text()
mtxt = mtxt.replace(
    "'osdep/mac/app_bridge.m',\n                     'player/clipboard/clipboard-mac.m')",
    "'osdep/mac/app_bridge.m')"
)
mtxt = mtxt.replace(
    "'video/out/vulkan/context.c',",
    "'video/out/vulkan/context.c',\n                     'video/out/vulkan/context_moltenvk.m',"
)
meson_b.write_text(mtxt)

clip_c = root / "player/clipboard/clipboard.c"
clip_c.write_text(clip_c.read_text().replace(
    "#if HAVE_COCOA\n    &clipboard_backend_mac,",
    "#if HAVE_COCOA && HAVE_SWIFT\n    &clipboard_backend_mac,"
))

# Fix missing !HAVE_SWIFT no-op stubs in osdep/mac/app_bridge.m (otherwise mp_create jumps to NULL in cocoa_set_input_context!)
bridge_m = root / "osdep/mac/app_bridge.m"
btxt = bridge_m.read_text()
stub_block = """#else
void cocoa_init_media_keys(void) {}
void cocoa_uninit_media_keys(void) {}
void cocoa_set_input_context(struct input_ctx *input_context) { (void)input_context; }
void cocoa_set_mpv_handle(struct mpv_handle *ctx) { (void)ctx; }
void cocoa_init_cocoa_cb(void) {}
int cocoa_main(int argc, char *argv[]) { (void)argc; (void)argv; return 1; }
#endif
"""
assert btxt.rstrip().endswith("#endif"), "Expected trailing #endif in app_bridge.m"
btxt = btxt.rstrip()[:-len("#endif")] + stub_block
bridge_m.write_text(btxt)

# Prevent player/main.c from spawning an orphaned strong "mac" client when HAVE_SWIFT=0
# (otherwise mp_clients_all_initialized() waits forever and mp_terminate_destroy() deadlocks!).
main_c = root / "player/main.c"
main_txt = main_c.read_text()
old_mac_client = """#if HAVE_COCOA
    mpv_handle *ctx = mp_new_client(mpctx->clients, "mac");
    cocoa_set_mpv_handle(ctx);
#endif"""
new_mac_client = """#if HAVE_COCOA && HAVE_SWIFT
    mpv_handle *ctx = mp_new_client(mpctx->clients, "mac");
    cocoa_set_mpv_handle(ctx);
#endif"""
assert old_mac_client in main_txt, "Expected HAVE_COCOA mac client block in player/main.c"
main_txt = main_txt.replace(old_mac_client, new_mac_client)
main_txt = main_txt.replace(
    "#if HAVE_COCOA\n    cocoa_set_input_context(",
    "#if HAVE_COCOA && HAVE_SWIFT\n    cocoa_set_input_context("
)
main_c.write_text(main_txt)

input_c = root / "input/input.c"
input_txt = input_c.read_text()
old_input_media = "#if HAVE_COCOA\n    struct input_opts *opts = ictx->opts;"
assert old_input_media in input_txt, "Expected HAVE_COCOA media keys guard in input/input.c"
input_c.write_text(input_txt.replace(
    old_input_media,
    "#if HAVE_COCOA && HAVE_SWIFT\n    struct input_opts *opts = ictx->opts;"
))
PY

export PKG_CONFIG_PATH="${HOMEBREW_PREFIX}/lib/pkgconfig:${HOMEBREW_PREFIX}/share/pkgconfig:${PKG_CONFIG_PATH:-}"
export CFLAGS="-I${HOMEBREW_PREFIX}/include -mmacosx-version-min=26.0"
export OBJCFLAGS="-I${HOMEBREW_PREFIX}/include -mmacosx-version-min=26.0 -Wno-deprecated-declarations"
export LDFLAGS="-L${HOMEBREW_PREFIX}/lib -framework Metal -framework QuartzCore -framework Foundation"

BUILD_DIR="${SRC_ROOT}/build-embedded"
meson setup "${BUILD_DIR}" "${SRC_ROOT}" \
    --prefix="${OUT_PREFIX}" \
    --libdir=lib \
    -Dbuildtype=release \
    -Dlibmpv=true \
    -Dcplayer=false \
    -Dtests=false \
    -Dmanpage-build=disabled \
    -Dhtml-build=disabled \
    -Dpdf-build=disabled \
    -Dswift-build=disabled \
    -Dmacos-cocoa-cb=disabled \
    -Dmacos-media-player=disabled \
    -Dmacos-touchbar=disabled \
    -Dvulkan=enabled \
    -Dvideotoolbox-gl=enabled \
    -Dvideotoolbox-pl=enabled

ninja -C "${BUILD_DIR}" install

LIB_OUT="${OUT_PREFIX}/lib/libmpv.2.dylib"
# Strict undefined-symbol audit: forbid any unresolved _cocoa_* or _ra_ctx_vulkan_moltenvk symbols!
if nm -u "${LIB_OUT}" | grep -qE '^(_cocoa_|_ra_ctx_vulkan_moltenvk$)'; then
    echo "ERROR: Unresolved symbols detected in ${LIB_OUT}:" >&2
    nm -u "${LIB_OUT}" | grep -E '^(_cocoa_|_ra_ctx_vulkan_moltenvk$)' >&2
    exit 1
fi
if ! strings "${LIB_OUT}" | grep -q "Embedded CAMetalLayer/MoltenVK"; then
    echo "ERROR: moltenvk context missing from ${LIB_OUT}" >&2
    exit 1
fi

echo "${BUILD_STAMP}" > "${OUT_PREFIX}/.build-stamp"
echo "✅ Built & symbol-audited embedded windowless MoltenVK libmpv: ${LIB_OUT}"
