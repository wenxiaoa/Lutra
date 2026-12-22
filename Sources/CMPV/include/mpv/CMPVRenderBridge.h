#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import "client.h"

NS_ASSUME_NONNULL_BEGIN

/// Hardware-accelerated 16-bit Float EDR/HDR Video Surface Bridge for libmpv.
/// Primary path: Native Apple Metal `CAMetalLayer` + bundled `MoltenVK` + `libplacebo` (`vo=gpu-next`,
/// zero-copy `VK_EXT_metal_objects`, `VK_EXT_hdr_metadata`, and Dolby Vision Profile 5/8 dynamic RPU reshaping).
/// Fallback path: `CAOpenGLLayer` RGBA16Float (`vo=libmpv`) if Vulkan/MoltenVK ICD is unavailable.
@interface CMPVRenderBridge : NSObject

@property (nonatomic, strong, readonly) CALayer *layer;
@property (nonatomic, readonly) BOOL usesNativeMetalVulkan;
@property (nonatomic, readonly) int64_t metalLayerWid;
@property (nonatomic, readonly) BOOL hasRenderContext;
@property (nonatomic, copy, nullable) void (^onFirstFrameRendered)(void);

- (void)attachMPVHandle:(mpv_handle *)mpv;
- (void)setContentsScaleFactor:(CGFloat)scale;
- (void)syncDrawableFrame:(CGRect)bounds scale:(CGFloat)scale;
- (void)markForceRedraw;
- (void)destroyRenderContext;

@end

NS_ASSUME_NONNULL_END
