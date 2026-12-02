#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

#import "mpv/CMPVRenderBridge.h"
#import "mpv/render.h"
#import "mpv/render_gl.h"
#import <OpenGL/gl.h>
#import <OpenGL/gl3.h>
#import <OpenGL/OpenGL.h>
#import <CoreGraphics/CoreGraphics.h>
#import <dlfcn.h>
#import <os/lock.h>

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

        // 16-bit Float Extended Dynamic Range (EDR / HDR10 / Dolby Vision headroom on Apple XDR displays)
        // Preserves 100% exact Rec.709/sRGB gamma inside [0.0, 1.0] while eliminating 8-bit dark-scene banding
        // and unlocking > 1.0 specular HDR highlights.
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
    // Request 64-bit floating-point RGBA16F FBO first for 10-bit/16-bit HDR & zero-banding output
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

@implementation CMPVRenderBridge {
    _CMPVEDRLayer *_edrLayer;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _edrLayer = [[_CMPVEDRLayer alloc] init];
    }
    return self;
}

- (CALayer *)layer {
    return _edrLayer;
}

- (BOOL)hasRenderContext {
    return [_edrLayer hasActiveRenderContext];
}

- (void (^)(void))onFirstFrameRendered {
    return _edrLayer.onFirstFrameRendered;
}

- (void)setOnFirstFrameRendered:(void (^)(void))onFirstFrameRendered {
    _edrLayer.onFirstFrameRendered = onFirstFrameRendered;
}

- (void)attachMPVHandle:(mpv_handle *)mpv {
    [_edrLayer setupMPVRenderContext:mpv];
}

- (void)setContentsScaleFactor:(CGFloat)scale {
    if (_edrLayer.contentsScale != scale) {
        _edrLayer.contentsScale = scale;
    }
}

- (void)markForceRedraw {
    [_edrLayer markForceRedraw];
}

- (void)destroyRenderContext {
    [_edrLayer destroyRenderContext];
}

@end

#pragma clang diagnostic pop
