#import <React/RCTShadowView.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface SmartCollectionItemShadowView : RCTShadowView

// Frame properties set from native side to sync Yoga layout with native frame
@property (nonatomic, assign) CGFloat frameLeft;
@property (nonatomic, assign) CGFloat frameTop;
@property (nonatomic, assign) CGFloat frameWidth;
@property (nonatomic, assign) CGFloat frameHeight;

@end

NS_ASSUME_NONNULL_END

