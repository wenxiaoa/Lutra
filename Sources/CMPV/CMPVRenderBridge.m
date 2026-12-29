#import "mpv/CMPVRenderBridge.h"
#import "mpv/render.h"
#import "mpv/render_gl.h"
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <OpenGL/gl.h>
#import <OpenGL/gl3.h>
#import <OpenGL/OpenGL.h>
#import <CoreGraphics/CoreGraphics.h>
#import <dlfcn.h>
#import <os/lock.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>

static id<MTLDevice> cmpv_shared_metal_device(void) {
    static id<MTLDevice> sharedDevice = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sharedDevice = MTLCreateSystemDefaultDevice();
    });
    return sharedDevice;
}

static BOOL cmpv_configure_moltenvk_icd_if_available(void) {
    static BOOL isConfigured = NO;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        if (!cmpv_shared_metal_device()) {
            isConfigured = NO;
            return;
        }

        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *bundledICD = [[NSBundle mainBundle] pathForResource:@"MoltenVK_icd"
                                                               ofType:@"json"
                                                          inDirectory:@"vulkan/icd.d"];
        NSString *resolvedICD = nil;
        if (bundledICD.length > 0 && [fm fileExistsAtPath:bundledICD]) {
            resolvedICD = bundledICD;
        } else {
            NSArray<NSString *> *devCandidates = @[
                @"/opt/homebrew/opt/molten-vk/etc/vulkan/icd.d/MoltenVK_icd.json",
                @"/opt/homebrew/etc/vulkan/icd.d/MoltenVK_icd.json",
                @"/usr/local/etc/vulkan/icd.d/MoltenVK_icd.json"
            ];
            for (NSString *cand in devCandidates) {
                if ([fm fileExistsAtPath:cand]) {
                    resolvedICD = cand;
                    break;
                }
            }
        }

        if (resolvedICD.length > 0) {
            // Preserve user-supplied overrides (overwrite=0 for log level)
            setenv("VK_ICD_FILENAMES", resolvedICD.UTF8String, 0);
            setenv("VK_DRIVER_FILES", resolvedICD.UTF8String, 0);
            setenv("MVK_CONFIG_LOG_LEVEL", "0", 0);

            // Runtime safety probe: NEVER use 'macvk' (which ignores --wid and spawns an external mpv NSWindow!).
            // Only enable CAMetalLayer + vo=gpu-next when libmpv embeds our 'moltenvk' CAMetalLayer --wid context.
            mpv_handle *probe = mpv_create();
            if (probe != NULL) {
                int rc = mpv_set_option_string(probe, "gpu-context", "moltenvk");
                mpv_destroy(probe);
                isConfigured = (rc == 0);
            }
        }
    });
    return isConfigured;
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

static void *cmpv_get_proc_address(void *ctx, const char *name) {
    (void)ctx;
    if (!name) {
        return NULL;
    }
    static void *openGLHandle = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        openGLHandle = dlopen("/System/Library/Frameworks/OpenGL.framework/OpenGL", RTLD_LAZY | RTLD_LOCAL);
    });
    if (!openGLHandle) {
        return NULL;
    }
    return dlsym(openGLHandle, name);
}

// MARK: - Fallback OpenGL 16-bit Float Layer (Used only if Metal/MoltenVK is unavailable)

@class _CMPVEDRLayer;

/// Weak-referencing callback token retained by libmpv's render update callback.
/// Invalidated under lock before `mpv_render_context_free` so concurrent callbacks
/// can never dereference a deallocating `_CMPVEDRLayer`.
@interface _CMPVRenderUpdateToken : NSObject {
    os_unfair_lock _lock;
    __weak _CMPVEDRLayer *_layer;
    BOOL _invalidated;
}
- (instancetype)initWithLayer:(_CMPVEDRLayer *)layer;
- (nullable _CMPVEDRLayer *)retainLayerIfValid;
- (void)invalidate;
@end

@implementation _CMPVRenderUpdateToken

- (instancetype)initWithLayer:(_CMPVEDRLayer *)layer {
    self = [super init];
    if (self) {
        _lock = OS_UNFAIR_LOCK_INIT;
        _layer = layer;
        _invalidated = NO;
    }
    return self;
}

- (nullable _CMPVEDRLayer *)retainLayerIfValid {
    os_unfair_lock_lock(&_lock);
    _CMPVEDRLayer *strongLayer = _invalidated ? nil : _layer;
    os_unfair_lock_unlock(&_lock);
    return strongLayer;
}

- (void)invalidate {
    os_unfair_lock_lock(&_lock);
    _invalidated = YES;
    _layer = nil;
    os_unfair_lock_unlock(&_lock);
}

@end

@interface _CMPVEDRLayer : CAOpenGLLayer {
    os_unfair_lock _stateLock;
    os_unfair_lock _renderLock;
    mpv_render_context *_renderContext;
    _CMPVRenderUpdateToken *_callbackToken;
    void *_callbackTokenCtx;
    CGLPixelFormatObj _initPixelFormat;
    CGLContextObj _initContext;
    BOOL _isFloatFBO;
    BOOL _hasPendingMPVUpdate;
    BOOL _forceRedraw;
    BOOL _hasRenderedFirstFrame;
    BOOL _isDestroyed;
    void (^_onFirstFrameRenderedBlock)(void);
}

@property (nonatomic, copy, nullable) void (^onFirstFrameRendered)(void);

- (BOOL)hasActiveRenderContext;
- (void)setupMPVRenderContext:(mpv_handle *)mpv;
- (void)markForceRedraw;
- (void)destroyRenderContext;
- (void)notifyMPVHasUpdate;

@end

static void cmpv_render_update_callback(void *ctx) {
    if (!ctx) {
        return;
    }
    _CMPVRenderUpdateToken *token = (__bridge _CMPVRenderUpdateToken *)ctx;
    _CMPVEDRLayer *layer = [token retainLayerIfValid];
    if (layer) {
        [layer notifyMPVHasUpdate];
    }
}

@implementation _CMPVEDRLayer

- (instancetype)init {
    self = [super init];
    if (self) {
        _stateLock = OS_UNFAIR_LOCK_INIT;
        _renderLock = OS_UNFAIR_LOCK_INIT;
        self.asynchronous = YES;
        self.opaque = YES;
        self.backgroundColor = CGColorGetConstantColor(kCGColorBlack);
        self.needsDisplayOnBoundsChange = YES;
        self.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;

        self.wantsExtendedDynamicRangeContent = YES;
        self.contentsFormat = kCAContentsFormatRGBA16Float;
        CGColorSpaceRef edrColorSpace = CGColorSpaceCreateWithName(kCGColorSpaceExtendedSRGB);
        if (edrColorSpace) {
            self.colorspace = edrColorSpace;
            CGColorSpaceRelease(edrColorSpace);
        }
    }
    return self;
}

- (instancetype)initWithLayer:(id)layer {
    self = [super initWithLayer:layer];
    if (self) {
        _stateLock = OS_UNFAIR_LOCK_INIT;
        _renderLock = OS_UNFAIR_LOCK_INIT;
        // Do NOT alias raw _renderContext onto CoreAnimation presentation copies.
        _renderContext = NULL;
        _callbackToken = nil;
        _callbackTokenCtx = NULL;
        _isDestroyed = YES;
    }
    return self;
}

- (void (^)(void))onFirstFrameRendered {
    os_unfair_lock_lock(&_stateLock);
    void (^cb)(void) = _onFirstFrameRenderedBlock;
    os_unfair_lock_unlock(&_stateLock);
    return cb;
}

- (void)setOnFirstFrameRendered:(void (^)(void))onFirstFrameRendered {
    void (^copied)(void) = [onFirstFrameRendered copy];
    os_unfair_lock_lock(&_stateLock);
    _onFirstFrameRenderedBlock = copied;
    os_unfair_lock_unlock(&_stateLock);
}

- (void)dealloc {
    [self destroyRenderContext];
}

- (CGLPixelFormatObj)copyCGLPixelFormatForDisplayMask:(uint32_t)mask {
    CGLPixelFormatAttribute edrAttrs[] = {
        kCGLPFAOpenGLProfile, (CGLPixelFormatAttribute)kCGLOGLPVersion_3_2_Core,
        kCGLPFAColorSize, (CGLPixelFormatAttribute)64,
        kCGLPFAColorFloat,
        kCGLPFAAccelerated,
        kCGLPFAAllowOfflineRenderers,
        (CGLPixelFormatAttribute)0
    };
    CGLPixelFormatObj pix = NULL;
    GLint npix = 0;
    CGLChoosePixelFormat(edrAttrs, &pix, &npix);
    if (pix != NULL) {
        os_unfair_lock_lock(&_stateLock);
        _isFloatFBO = YES;
        os_unfair_lock_unlock(&_stateLock);
        return pix;
    }

    os_unfair_lock_lock(&_stateLock);
    _isFloatFBO = NO;
    os_unfair_lock_unlock(&_stateLock);
    CGLPixelFormatAttribute fallbackAttrs[] = {
        kCGLPFAOpenGLProfile, (CGLPixelFormatAttribute)kCGLOGLPVersion_3_2_Core,
        kCGLPFAAccelerated,
        kCGLPFAAllowOfflineRenderers,
        (CGLPixelFormatAttribute)0
    };
    CGLChoosePixelFormat(fallbackAttrs, &pix, &npix);
    if (pix != NULL) {
        return pix;
    }
    return [super copyCGLPixelFormatForDisplayMask:mask];
}

- (CGLContextObj)copyCGLContextForPixelFormat:(CGLPixelFormatObj)pf {
    os_unfair_lock_lock(&_stateLock);
    if (_initContext != NULL && !_isDestroyed) {
        CGLContextObj retained = CGLRetainContext(_initContext);
        os_unfair_lock_unlock(&_stateLock);
        return retained;
    }
    os_unfair_lock_unlock(&_stateLock);

    CGLContextObj created = [super copyCGLContextForPixelFormat:pf];
    if (created != NULL) {
        os_unfair_lock_lock(&_stateLock);
        if (_initContext == NULL && !_isDestroyed) {
            _initContext = CGLRetainContext(created);
        }
        os_unfair_lock_unlock(&_stateLock);
    }
    return created;
}

- (BOOL)hasActiveRenderContext {
    os_unfair_lock_lock(&_stateLock);
    BOOL active = (_renderContext != NULL && !_isDestroyed);
    os_unfair_lock_unlock(&_stateLock);
    return active;
}

- (void)setupMPVRenderContext:(mpv_handle *)mpv {
    if (!mpv || [self hasActiveRenderContext]) {
        return;
    }

    os_unfair_lock_lock(&_renderLock);
    os_unfair_lock_lock(&_stateLock);
    if (_renderContext != NULL) {
        os_unfair_lock_unlock(&_stateLock);
        os_unfair_lock_unlock(&_renderLock);
        return;
    }
    _isDestroyed = NO;
    CGLContextObj ctx = _initContext;
    os_unfair_lock_unlock(&_stateLock);

    if (ctx == NULL) {
        CGOpenGLDisplayMask displayMask = CGDisplayIDToOpenGLDisplayMask(CGMainDisplayID());
        CGLPixelFormatObj pf = [self copyCGLPixelFormatForDisplayMask:displayMask];
        ctx = [super copyCGLContextForPixelFormat:pf];
        os_unfair_lock_lock(&_stateLock);
        _initPixelFormat = pf;
        _initContext = ctx;
        os_unfair_lock_unlock(&_stateLock);
    }

    if (ctx == NULL) {
        os_unfair_lock_unlock(&_renderLock);
        return;
    }

    CGLSetCurrentContext(ctx);

    mpv_opengl_init_params glInitParams = {
        .get_proc_address = cmpv_get_proc_address,
        .get_proc_address_ctx = NULL
    };
    int advancedControl = 0;

    mpv_render_param params[] = {
        {MPV_RENDER_PARAM_API_TYPE, (void *)MPV_RENDER_API_TYPE_OPENGL},
        {MPV_RENDER_PARAM_OPENGL_INIT_PARAMS, &glInitParams},
        {MPV_RENDER_PARAM_ADVANCED_CONTROL, &advancedControl},
        {MPV_RENDER_PARAM_INVALID, NULL}
    };

    mpv_render_context *created = NULL;
    int err = mpv_render_context_create(&created, mpv, params);
    CGLSetCurrentContext(NULL);

    if (err >= 0 && created != NULL) {
        _CMPVRenderUpdateToken *token = [[_CMPVRenderUpdateToken alloc] initWithLayer:self];
        void *retainedCtx = (void *)CFBridgingRetain(token);

        os_unfair_lock_lock(&_stateLock);
        _renderContext = created;
        _callbackToken = token;
        _callbackTokenCtx = retainedCtx;
        _hasPendingMPVUpdate = YES;
        os_unfair_lock_unlock(&_stateLock);

        mpv_render_context_set_update_callback(created, cmpv_render_update_callback, retainedCtx);
    } else {
        fprintf(stderr, "[CMPVRenderBridge] mpv_render_context_create failed (%d): %s\n", err, mpv_error_string(err));
    }
    os_unfair_lock_unlock(&_renderLock);
}

- (void)notifyMPVHasUpdate {
    os_unfair_lock_lock(&_stateLock);
    if (!_isDestroyed) {
        _hasPendingMPVUpdate = YES;
    }
    os_unfair_lock_unlock(&_stateLock);
}

- (void)markForceRedraw {
    os_unfair_lock_lock(&_stateLock);
    _forceRedraw = YES;
    os_unfair_lock_unlock(&_stateLock);
}

- (void)destroyRenderContext {
    if ([NSThread isMainThread]) {
        self.asynchronous = NO;
    }

    os_unfair_lock_lock(&_renderLock);
    os_unfair_lock_lock(&_stateLock);
    mpv_render_context *rc = _renderContext;
    _CMPVRenderUpdateToken *token = _callbackToken;
    void *callbackCtx = _callbackTokenCtx;
    CGLContextObj initCtx = _initContext;
    CGLPixelFormatObj initPF = _initPixelFormat;
    _renderContext = NULL;
    _callbackToken = nil;
    _callbackTokenCtx = NULL;
    _initContext = NULL;
    _initPixelFormat = NULL;
    _hasPendingMPVUpdate = NO;
    _forceRedraw = NO;
    _isDestroyed = YES;
    _onFirstFrameRenderedBlock = nil;
    os_unfair_lock_unlock(&_stateLock);

    // Invalidate token first so any concurrent libmpv callback becomes an immediate no-op.
    [token invalidate];

    if (rc != NULL) {
        if (initCtx != NULL) {
            CGLSetCurrentContext(initCtx);
        }
        mpv_render_context_set_update_callback(rc, NULL, NULL);
        mpv_render_context_free(rc);
    }
    if (callbackCtx != NULL) {
        CFRelease(callbackCtx);
    }
    if (initCtx != NULL) {
        if (CGLGetCurrentContext() == initCtx) {
            CGLSetCurrentContext(NULL);
        }
        CGLReleaseContext(initCtx);
    }
    if (initPF != NULL) {
        CGLReleasePixelFormat(initPF);
    }
    os_unfair_lock_unlock(&_renderLock);
}

- (BOOL)canDrawInCGLContext:(CGLContextObj)ctx
                pixelFormat:(CGLPixelFormatObj)pf
               forLayerTime:(CFTimeInterval)t
                displayTime:(const CVTimeStamp *)ts {
    (void)ctx; (void)pf; (void)t; (void)ts;

    if (!os_unfair_lock_trylock(&_renderLock)) {
        return NO;
    }

    os_unfair_lock_lock(&_stateLock);
    mpv_render_context *rc = _isDestroyed ? NULL : _renderContext;
    BOOL pending = _hasPendingMPVUpdate;
    BOOL forced = _forceRedraw;
    _hasPendingMPVUpdate = NO;
    _forceRedraw = NO;
    os_unfair_lock_unlock(&_stateLock);

    BOOL shouldDraw = NO;
    if (rc != NULL) {
        if (forced) {
            (void)mpv_render_context_update(rc);
            shouldDraw = YES;
        } else if (pending) {
            uint64_t flags = mpv_render_context_update(rc);
            shouldDraw = (flags & MPV_RENDER_UPDATE_FRAME) != 0;
        }
    }
    os_unfair_lock_unlock(&_renderLock);
    return shouldDraw;
}

- (void)drawInCGLContext:(CGLContextObj)ctx
             pixelFormat:(CGLPixelFormatObj)pf
            forLayerTime:(CFTimeInterval)t
             displayTime:(const CVTimeStamp *)ts {
    (void)ctx; (void)pf; (void)t; (void)ts;

    os_unfair_lock_lock(&_renderLock);
    os_unfair_lock_lock(&_stateLock);
    mpv_render_context *rc = _isDestroyed ? NULL : _renderContext;
    BOOL isFloatFBO = _isFloatFBO;
    os_unfair_lock_unlock(&_stateLock);

    if (!rc) {
        os_unfair_lock_unlock(&_renderLock);
        glClearColor(0.0f, 0.0f, 0.0f, 1.0f);
        glClear(GL_COLOR_BUFFER_BIT);
        glFlush();
        return;
    }

    GLint fbo = 0;
    glGetIntegerv(GL_DRAW_FRAMEBUFFER_BINDING, &fbo);

    GLint viewport[4] = {0, 0, 0, 0};
    glGetIntegerv(GL_VIEWPORT, viewport);

    CGFloat scale = self.contentsScale > 0 ? self.contentsScale : 2.0;
    int pixelW = viewport[2] > 0 ? viewport[2] : MAX((int)(self.bounds.size.width * scale), 1);
    int pixelH = viewport[3] > 0 ? viewport[3] : MAX((int)(self.bounds.size.height * scale), 1);

    mpv_opengl_fbo fboData = {
        .fbo = fbo,
        .w = pixelW,
        .h = pixelH,
        .internal_format = isFloatFBO ? GL_RGBA16F : 0
    };
    int flipY = 1;
    int blockForTargetTime = 0;

    mpv_render_param params[] = {
        {MPV_RENDER_PARAM_OPENGL_FBO, &fboData},
        {MPV_RENDER_PARAM_FLIP_Y, &flipY},
        {MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME, &blockForTargetTime},
        {MPV_RENDER_PARAM_INVALID, NULL}
    };

    (void)mpv_render_context_render(rc, params);
    glFlush();
    mpv_render_context_report_swap(rc);
    os_unfair_lock_unlock(&_renderLock);

    void (^cb)(void) = nil;
    os_unfair_lock_lock(&_stateLock);
    if (!_hasRenderedFirstFrame && !_isDestroyed) {
        _hasRenderedFirstFrame = YES;
        cb = _onFirstFrameRenderedBlock;
    }
    os_unfair_lock_unlock(&_stateLock);

    if (cb) {
        dispatch_async(dispatch_get_main_queue(), cb);
    }
}

@end

#pragma clang diagnostic pop

// MARK: - Unified Metal (CAMetalLayer + MoltenVK + libplacebo) / OpenGL Fallback Render Bridge

@implementation CMPVRenderBridge {
    CAMetalLayer *_metalLayer;
    _CMPVEDRLayer *_glFallbackLayer;
    BOOL _usesNativeMetalVulkan;
    void (^_onFirstFrameRendered)(void);
}

+ (void)configureMoltenVKEnvironmentIfNeeded {
    (void)cmpv_configure_moltenvk_icd_if_available();
}

- (instancetype)init {
    self = [super init];
    if (self) {
        // Stock Homebrew libmpv (macvk) does not embed into a host CAMetalLayer* wid
        // and opens a separate Cocoa window. Default to embedded vo=libmpv (_CMPVEDRLayer)
        // unless explicitly opted in for a custom-patched libmpv build.
        const char *optIn = getenv("LUTRA_ENABLE_MACVK_EMBED");
        BOOL wantsExperimentalMacVK = (optIn != NULL && strcmp(optIn, "1") == 0);
        _usesNativeMetalVulkan = wantsExperimentalMacVK && cmpv_configure_moltenvk_icd_if_available();
        if (_usesNativeMetalVulkan) {
            CAMetalLayer *ml = [CAMetalLayer layer];
            ml.device = cmpv_shared_metal_device();
            ml.opaque = YES;
            ml.backgroundColor = CGColorGetConstantColor(kCGColorBlack);
            ml.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;
            ml.wantsExtendedDynamicRangeContent = YES;
            ml.pixelFormat = MTLPixelFormatRGBA16Float;
            ml.contentsScale = 2.0;
            ml.frame = CGRectMake(0, 0, 1280, 720);
            CGColorSpaceRef edrCS = CGColorSpaceCreateWithName(kCGColorSpaceExtendedSRGB);
            if (edrCS) {
                ml.colorspace = edrCS;
                CGColorSpaceRelease(edrCS);
            }
            _metalLayer = ml;
        } else {
            _glFallbackLayer = [[_CMPVEDRLayer alloc] init];
        }
    }
    return self;
}

- (CALayer *)layer {
    return _usesNativeMetalVulkan ? _metalLayer : _glFallbackLayer;
}

- (BOOL)usesNativeMetalVulkan {
    return _usesNativeMetalVulkan;
}

- (int64_t)metalLayerWid {
    if (!_usesNativeMetalVulkan || !_metalLayer) {
        return 0;
    }
    return (int64_t)(intptr_t)(__bridge void *)_metalLayer;
}

- (BOOL)hasRenderContext {
    if (_usesNativeMetalVulkan) {
        return _metalLayer != nil;
    }
    return [_glFallbackLayer hasActiveRenderContext];
}

- (void (^)(void))onFirstFrameRendered {
    return _usesNativeMetalVulkan ? _onFirstFrameRendered : _glFallbackLayer.onFirstFrameRendered;
}

- (void)setOnFirstFrameRendered:(void (^)(void))onFirstFrameRendered {
    _onFirstFrameRendered = [onFirstFrameRendered copy];
    if (_glFallbackLayer) {
        _glFallbackLayer.onFirstFrameRendered = onFirstFrameRendered;
    }
}

- (void)attachMPVHandle:(mpv_handle *)mpv {
    if (!_usesNativeMetalVulkan && _glFallbackLayer) {
        [_glFallbackLayer setupMPVRenderContext:mpv];
    }
}

- (void)setContentsScaleFactor:(CGFloat)scale {
    CGFloat safeScale = scale > 0 ? scale : 2.0;
    if (_usesNativeMetalVulkan) {
        if (_metalLayer.contentsScale != safeScale) {
            _metalLayer.contentsScale = safeScale;
        }
    } else if (_glFallbackLayer.contentsScale != safeScale) {
        _glFallbackLayer.contentsScale = safeScale;
    }
}

- (void)syncDrawableFrame:(CGRect)bounds scale:(CGFloat)scale {
    CGFloat safeScale = scale > 0 ? scale : 2.0;
    [self setContentsScaleFactor:safeScale];
    if (_usesNativeMetalVulkan && _metalLayer && bounds.size.width > 1 && bounds.size.height > 1) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        _metalLayer.frame = bounds;
        [CATransaction commit];
    }
}

- (void)markForceRedraw {
    if (!_usesNativeMetalVulkan && _glFallbackLayer) {
        [_glFallbackLayer markForceRedraw];
    }
}

- (void)destroyRenderContext {
    if (!_usesNativeMetalVulkan && _glFallbackLayer) {
        [_glFallbackLayer destroyRenderContext];
    }
}

@end
