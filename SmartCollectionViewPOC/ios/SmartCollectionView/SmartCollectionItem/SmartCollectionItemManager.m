#import "SmartCollectionItemManager.h"
#import "SmartCollectionItem.h"
#import "SmartCollectionItemShadowView.h"
#import <React/RCTUIManager.h>
#import <React/RCTLog.h>

@implementation SmartCollectionItemManager

RCT_EXPORT_MODULE(SmartCollectionItem)

- (UIView *)view
{
    SmartCollectionItem *view = [[SmartCollectionItem alloc] init];
    return view;
}

+ (RCTShadowView *)shadowView
{
    return [[SmartCollectionItemShadowView alloc] init];
}

RCT_EXPORT_VIEW_PROPERTY(index, NSInteger)
RCT_EXPORT_VIEW_PROPERTY(activationState, NSString)

// Frame properties to sync Yoga layout with native frame
RCT_EXPORT_SHADOW_PROPERTY(frameLeft, CGFloat)
RCT_EXPORT_SHADOW_PROPERTY(frameTop, CGFloat)
RCT_EXPORT_SHADOW_PROPERTY(frameWidth, CGFloat)
RCT_EXPORT_SHADOW_PROPERTY(frameHeight, CGFloat)

@end

