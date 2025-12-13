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

#pragma mark - Gatekeeper Pattern: React Hierarchy Illusion

- (UIView *)reactSuperview
{
    // CRITICAL: Always report SmartCollectionView as our React parent
    // This maintains the logical React tree even when we're physically:
    // - Detached (superview == nil)
    // - In _containerView (superview == _containerView)
    // - Being moved around for virtualization
    return self.smartCollectionViewReference;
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

#pragma mark - Iron Dome Diagnostics: Frame and Hierarchy Logging

// IRON DOME: Log when React tries to set frame via reactSetFrame
- (void)reactSetFrame:(CGRect)frame
{
    CGRect oldFrame = self.frame;
    BOOL frameChanged = !CGRectEqualToRect(oldFrame, frame);
    
    if (frameChanged) {
        SCVIronDomeLog(@"🎯 reactSetFrame[%ld]: %@ -> %@ (caller: React/Yoga)", 
                      (long)self.index,
                      NSStringFromCGRect(oldFrame),
                      NSStringFromCGRect(frame));
    }
    
    // Pass through - let React set the frame (we'll override in enforceFrames if needed)
    [super reactSetFrame:frame];
}

// IRON DOME: Log when setFrame is called directly
- (void)setFrame:(CGRect)frame
{
    CGRect oldFrame = self.frame;
    BOOL frameChanged = !CGRectEqualToRect(oldFrame, frame);
    
    if (frameChanged) {
        // Get abbreviated call stack to identify caller
        NSArray *symbols = [NSThread callStackSymbols];
        NSString *caller = symbols.count > 1 ? [symbols[1] componentsSeparatedByString:@" "].lastObject : @"unknown";
        
        SCVIronDomeLog(@"📐 setFrame[%ld]: %@ -> %@ (caller: %@)", 
                      (long)self.index,
                      NSStringFromCGRect(oldFrame),
                      NSStringFromCGRect(frame),
                      caller);
    }
    
    [super setFrame:frame];
}

// IRON DOME: Log when item is about to move to a different superview
- (void)willMoveToSuperview:(UIView *)newSuperview
{
    NSString *oldSuperviewClass = self.superview ? NSStringFromClass([self.superview class]) : @"nil";
    NSString *newSuperviewClass = newSuperview ? NSStringFromClass([newSuperview class]) : @"nil";
    
    // Only log if superview is actually changing
    if (self.superview != newSuperview) {
        // If being removed from UIView (container), log full stack trace
        if ([oldSuperviewClass isEqualToString:@"UIView"] && [newSuperviewClass isEqualToString:@"nil"]) {
            NSArray *symbols = [NSThread callStackSymbols];
            SCVIronDomeLog(@"🔄 willMoveToSuperview[%ld]: %@ -> %@ - FULL STACK TRACE:", 
                          (long)self.index,
                          oldSuperviewClass,
                          newSuperviewClass);
            for (NSInteger i = 0; i < MIN(10, symbols.count); i++) {
                SCVIronDomeLog(@"   [%ld] %@", (long)i, symbols[i]);
            }
        } else {
            // Normal case - just log abbreviated caller
            NSArray *symbols = [NSThread callStackSymbols];
            NSString *caller = symbols.count > 2 ? [symbols[2] componentsSeparatedByString:@" "].lastObject : @"unknown";
            
            SCVIronDomeLog(@"🔄 willMoveToSuperview[%ld]: %@ -> %@ (caller: %@)", 
                          (long)self.index,
                          oldSuperviewClass,
                          newSuperviewClass,
                          caller);
        }
    }
    
    [super willMoveToSuperview:newSuperview];
}

// IRON DOME: Log when item has moved to a different superview
- (void)didMoveToSuperview
{
    [super didMoveToSuperview];
    
    NSString *currentSuperviewClass = self.superview ? NSStringFromClass([self.superview class]) : @"nil";
    
    SCVIronDomeLog(@"✅ didMoveToSuperview[%ld]: now in %@", 
                  (long)self.index,
                  currentSuperviewClass);
}

// IRON DOME: Log when setNeedsLayout is called
- (void)setNeedsLayout
{
    // Get abbreviated call stack
    NSArray *symbols = [NSThread callStackSymbols];
    NSString *caller = symbols.count > 1 ? [symbols[1] componentsSeparatedByString:@" "].lastObject : @"unknown";
    
    SCVIronDomeLog(@"🔧 setNeedsLayout[%ld] (caller: %@)", 
                  (long)self.index,
                  caller);
    
    [super setNeedsLayout];
}

@end

