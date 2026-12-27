#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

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
#import <stdlib.h>

static BOOL cmpv_configure_moltenvk_icd_if_available(void) {
    static BOOL isConfigured = NO;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        id<MTLDevice> mtlDevice = MTLCreateSystemDefaultDevice();
        if (!mtlDevice) {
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
            setenv("VK_ICD_FILENAMES", resolvedICD.UTF8String, 1);
            setenv("VK_DRIVER_FILES", resolvedICD.UTF8String, 1);
            setenv("MVK_CONFIG_LOG_LEVEL", "0", 1);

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

@interface _CMPVEDRLayer : CAOpenGLLayer {
    os_unfair_lock _stateLock;
    mpv_render_context *_renderContext;
    CGLPixelFormatObj _initPixelFormat;
    CGLContextObj _initContext;
    BOOL _isFloatFBO;
    BOOL _hasPendingMPVUpdate;
    BOOL _forceRedraw;
    BOOL _hasRenderedFirstFrame;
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
    _CMPVEDRLayer *layer = (__bridge _CMPVEDRLayer *)ctx;
    [layer notifyMPVHasUpdate];
}

@implementation _CMPVEDRLayer

- (instancetype)init {
    self = [super init];
    if (self) {
        _stateLock = OS_UNFAIR_LOCK_INIT;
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
        if ([layer isKindOfClass:[_CMPVEDRLayer class]]) {
            _CMPVEDRLayer *other = (_CMPVEDRLayer *)layer;
            os_unfair_lock_lock(&other->_stateLock);
            _renderContext = other->_renderContext;
            os_unfair_lock_unlock(&other->_stateLock);
        }
    }
    return self;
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
        _isFloatFBO = YES;
        return pix;
    }

    _isFloatFBO = NO;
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

- (BOOL)hasActiveRenderContext {
    os_unfair_lock_lock(&_stateLock);
    BOOL active = (_renderContext != NULL);
    os_unfair_lock_unlock(&_stateLock);
    return active;
}

- (void)setupMPVRenderContext:(mpv_handle *)mpv {
    if (!mpv || [self hasActiveRenderContext]) {
        return;
    }

    CGLPixelFormatObj pf = [self copyCGLPixelFormatForDisplayMask:CGMainDisplayID()];
    CGLContextObj ctx = [self copyCGLContextForPixelFormat:pf];
    _initPixelFormat = pf;
    _initContext = ctx;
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
    if (err >= 0 && created != NULL) {
        os_unfair_lock_lock(&_stateLock);
        _renderContext = created;
        _hasPendingMPVUpdate = YES;
        os_unfair_lock_unlock(&_stateLock);

        mpv_render_context_set_update_callback(created, cmpv_render_update_callback, (__bridge void *)self);
    }
}

- (void)notifyMPVHasUpdate {
    os_unfair_lock_lock(&_stateLock);
    _hasPendingMPVUpdate = YES;
    os_unfair_lock_unlock(&_stateLock);
}

- (void)markForceRedraw {
    os_unfair_lock_lock(&_stateLock);
    _forceRedraw = YES;
    os_unfair_lock_unlock(&_stateLock);
}

- (void)destroyRenderContext {
    self.asynchronous = NO;
    os_unfair_lock_lock(&_stateLock);
    mpv_render_context *rc = _renderContext;
    _renderContext = NULL;
    _hasPendingMPVUpdate = NO;
    os_unfair_lock_unlock(&_stateLock);

    if (rc != NULL) {
        if (_initContext != NULL) {
            CGLSetCurrentContext(_initContext);
        }
        mpv_render_context_set_update_callback(rc, NULL, NULL);
        mpv_render_context_free(rc);
    }
    if (_initContext != NULL) {
        if (CGLGetCurrentContext() == _initContext) {
            CGLSetCurrentContext(NULL);
        }
        CGLReleaseContext(_initContext);
        _initContext = NULL;
    }
    if (_initPixelFormat != NULL) {
        CGLReleasePixelFormat(_initPixelFormat);
        _initPixelFormat = NULL;
    }
}

- (BOOL)canDrawInCGLContext:(CGLContextObj)ctx
                pixelFormat:(CGLPixelFormatObj)pf
               forLayerTime:(CFTimeInterval)t
                displayTime:(const CVTimeStamp *)ts {
    (void)ctx; (void)pf; (void)t; (void)ts;

    os_unfair_lock_lock(&_stateLock);
    mpv_render_context *rc = _renderContext;
    BOOL pending = _hasPendingMPVUpdate;
    BOOL forced = _forceRedraw;
    _hasPendingMPVUpdate = NO;
    _forceRedraw = NO;
    os_unfair_lock_unlock(&_stateLock);

    if (!rc) {
        return NO;
    }
    if (forced) {
        (void)mpv_render_context_update(rc);
        return YES;
    }
    if (!pending) {
        return NO;
    }
    uint64_t flags = mpv_render_context_update(rc);
    return (flags & MPV_RENDER_UPDATE_FRAME) != 0;
}

- (void)drawInCGLContext:(CGLContextObj)ctx
             pixelFormat:(CGLPixelFormatObj)pf
            forLayerTime:(CFTimeInterval)t
             displayTime:(const CVTimeStamp *)ts {
    (void)ctx; (void)pf; (void)t; (void)ts;

    os_unfair_lock_lock(&_stateLock);
    mpv_render_context *rc = _renderContext;
    os_unfair_lock_unlock(&_stateLock);

    if (!rc) {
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
        .internal_format = _isFloatFBO ? GL_RGBA16F : 0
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

    if (!_hasRenderedFirstFrame) {
        _hasRenderedFirstFrame = YES;
        void (^cb)(void) = self.onFirstFrameRendered;
        if (cb) {
            dispatch_async(dispatch_get_main_queue(), cb);
        }
    }
}

@end

// MARK: - Unified Metal (CAMetalLayer + MoltenVK + libplacebo) / OpenGL Fallback Render Bridge

@implementation CMPVRenderBridge {
    CAMetalLayer *_metalLayer;
    _CMPVEDRLayer *_glFallbackLayer;
    BOOL _usesNativeMetalVulkan;
    void (^_onFirstFrameRendered)(void);
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _usesNativeMetalVulkan = cmpv_configure_moltenvk_icd_if_available();
        if (_usesNativeMetalVulkan) {
            CAMetalLayer *ml = [CAMetalLayer layer];
            ml.device = MTLCreateSystemDefaultDevice();
            ml.opaque = YES;
            ml.backgroundColor = CGColorGetConstantColor(kCGColorBlack);
            ml.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;
            ml.wantsExtendedDynamicRangeContent = YES;
            ml.pixelFormat = MTLPixelFormatRGBA16Float;
            ml.contentsScale = 2.0;
            ml.frame = CGRectMake(0, 0, 1280, 720);
            CGColorSpaceRef edrCS = CGColorSpaceCreateWithName(kCGColorSpaceExtendedLinearSRGB);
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
        CGSize pixelSize = CGSizeMake(round(bounds.size.width * safeScale), round(bounds.size.height * safeScale));
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        _metalLayer.frame = bounds;
        if (!CGSizeEqualToSize(_metalLayer.drawableSize, pixelSize)) {
            _metalLayer.drawableSize = pixelSize;
        }
        [CATransaction commit];
    }
}

- (void)markForceRedraw {
    if (_usesNativeMetalVulkan) {
        [_metalLayer setNeedsDisplay];
    } else {
        [_glFallbackLayer markForceRedraw];
    }
}

- (void)destroyRenderContext {
    if (!_usesNativeMetalVulkan && _glFallbackLayer) {
        [_glFallbackLayer destroyRenderContext];
    }
}

@end

#pragma clang diagnostic pop
