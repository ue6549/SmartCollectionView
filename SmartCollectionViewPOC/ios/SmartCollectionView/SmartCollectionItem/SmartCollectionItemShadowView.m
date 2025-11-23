#import "SmartCollectionItemShadowView.h"
#import <React/RCTShadowView+Layout.h>
#import <yoga/Yoga.h>
#import "SmartCollectionViewLogging.h"

@implementation SmartCollectionItemShadowView

- (instancetype)init
{
    self = [super init];
    if (self) {
        _frameLeft = 0;
        _frameTop = 0;
        _frameWidth = 0;
        _frameHeight = 0;
        
        // Set position to absolute (matches JS style: position: 'absolute')
        // Access Yoga node directly to set position type
        YGNodeStyleSetPositionType(self.yogaNode, YGPositionTypeAbsolute);
        
        SCVShadowLog(@"SmartCollectionItemShadowView initialized");
    }
    return self;
}

- (void)setFrameLeft:(CGFloat)frameLeft
{
    if (_frameLeft != frameLeft) {
        _frameLeft = frameLeft;
        [self updateYogaLayout];
    }
}

- (void)setFrameTop:(CGFloat)frameTop
{
    if (_frameTop != frameTop) {
        _frameTop = frameTop;
        [self updateYogaLayout];
    }
}

- (void)setFrameWidth:(CGFloat)frameWidth
{
    if (_frameWidth != frameWidth) {
        _frameWidth = frameWidth;
        [self updateYogaLayout];
    }
}

- (void)setFrameHeight:(CGFloat)frameHeight
{
    if (_frameHeight != frameHeight) {
        _frameHeight = frameHeight;
        [self updateYogaLayout];
    }
}

- (void)updateYogaLayout
{
    // Only update if we have valid frame values
    if (_frameWidth > 0 && _frameHeight > 0) {
        // Set left position
        YGValue leftValue = {_frameLeft, YGUnitPoint};
        self.left = leftValue;
        
        // Set top position
        YGValue topValue = {_frameTop, YGUnitPoint};
        self.top = topValue;
        
        // Set width
        YGValue widthValue = {_frameWidth, YGUnitPoint};
        self.width = widthValue;
        
        // Set height
        YGValue heightValue = {_frameHeight, YGUnitPoint};
        self.height = heightValue;
        
        // Mark as dirty to trigger layout recalculation
        [self dirtyLayout];
        
        SCVShadowLog(@"SmartCollectionItemShadowView: Updated Yoga layout - left=%.2f, top=%.2f, width=%.2f, height=%.2f",
                     _frameLeft, _frameTop, _frameWidth, _frameHeight);
    }
}

@end

