#import "SmartCollectionItem.h"
#import <React/RCTLog.h>
#import <React/UIView+React.h>
#import "SmartCollectionViewLogging.h"
#import "SmartCollectionView.h"

@implementation SmartCollectionItem

- (instancetype)initWithFrame:(CGRect)frame
{
    self = [super initWithFrame:frame];
    if (self) {
        _index = -1;
        _activationState = nil;
        self.backgroundColor = [UIColor clearColor];
        SCVMemoryLog(@"🔵 SmartCollectionItem init: frame=%@, reactTag=%@", NSStringFromCGRect(frame), self.reactTag);
    }
    return self;
}

- (void)dealloc
{
    SCVMemoryLog(@"SmartCollectionItem dealloc: index=%ld, reactTag=%@", (long)_index, self.reactTag);
}

- (void)setActivationState:(NSString *)activationState
{
    if (![_activationState isEqualToString:activationState]) {
        NSString *oldState = _activationState;
        _activationState = [activationState copy];
        SCVMemoryLog(@"🟢 SmartCollectionItem[%ld] activationState changed: %@ -> %@, reactTag=%@", 
                     (long)_index, oldState ?: @"nil", activationState ?: @"nil", self.reactTag);
        // Activation state changes are handled by JS (conditional rendering)
        // Native side doesn't need to do anything special here
    }
}

- (void)setIndex:(NSInteger)index
{
    if (_index != index) {
        NSInteger oldIndex = _index;
        _index = index;
        SCVMemoryLog(@"🟡 SmartCollectionItem index set: %ld -> %ld, activationState=%@, reactTag=%@", 
                     (long)oldIndex, (long)index, _activationState ?: @"nil", self.reactTag);
        
        // Reset layout completion tracking when index changes
        self.hasNotifiedLayoutComplete = NO;
        self.lastNotifiedSize = CGSizeZero;
    }
}

- (void)layoutSubviews
{
    [super layoutSubviews];
    
    // Measure RN child content
    UIView *contentView = nil;
    for (UIView *subview in self.subviews) {
        if (subview.reactTag) {
            contentView = subview;
            break;
        }
    }
    
    CGSize contentSize = contentView ? contentView.bounds.size : self.bounds.size;
    
    // Only notify if first layout or size changed
    BOOL first = !self.hasNotifiedLayoutComplete;
    BOOL changed = !CGSizeEqualToSize(contentSize, self.lastNotifiedSize);
    
    if (first || changed) {
        self.hasNotifiedLayoutComplete = YES;
        self.lastNotifiedSize = contentSize;
        
        // Notify parent that layout is complete
        if ([self.superview respondsToSelector:@selector(itemDidCompleteLayoutAtIndex:size:)]) {
            [(SmartCollectionView *)self.superview itemDidCompleteLayoutAtIndex:self.index size:contentSize];
        }
    }
}

@end

