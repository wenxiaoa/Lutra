#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import "client.h"

NS_ASSUME_NONNULL_BEGIN

/// Hardware-accelerated 16-bit Float EDR/HDR Video Surface Bridge for libmpv.
/// Encapsulates CAOpenGLLayer + CGL 64-bit float pixel format + cached OpenGL symbol lookup
/// so Swift code interacts purely with CALayer with zero deprecated OpenGL API exposure.
@interface CMPVRenderBridge : NSObject

@property (nonatomic, strong, readonly) CALayer *layer;
@property (nonatomic, readonly) BOOL hasRenderContext;
@property (nonatomic, copy, nullable) void (^onFirstFrameRendered)(void);

- (void)attachMPVHandle:(mpv_handle *)mpv;
- (void)setContentsScaleFactor:(CGFloat)scale;
- (void)markForceRedraw;
- (void)destroyRenderContext;

@end

NS_ASSUME_NONNULL_END
