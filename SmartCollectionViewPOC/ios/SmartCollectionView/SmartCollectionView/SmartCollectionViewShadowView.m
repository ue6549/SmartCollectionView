#import "SmartCollectionViewShadowView.h"
#import <React/RCTLog.h>
#import <React/RCTShadowView+Layout.h>
#import "SmartCollectionViewLocalData.h"
#import "SmartCollectionViewManager.h"
#import "SmartCollectionView.h"
#import <React/RCTBridge.h>
#import <React/RCTBridge+Private.h>
#import <React/RCTUIManager.h>
#import <yoga/Yoga.h>
#import "SmartCollectionViewLogging.h"

@interface SmartCollectionViewShadowView ()

@property (nonatomic, strong) NSMutableArray<RCTShadowView *> *mutableChildShadowViews;
@property (nonatomic, assign) BOOL needsLayoutUpdate;
@property (nonatomic, assign) NSInteger localDataVersion;
@property (nonatomic, assign) CGFloat currentMaxHeight;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, SmartCollectionViewItemMetadata *> *metadataPool; // Reuse metadata objects

@end

@implementation SmartCollectionViewShadowView

- (instancetype)init
{
    self = [super init];
    if (self) {
        _mutableChildShadowViews = [NSMutableArray array];
        _needsLayoutUpdate = YES;
        _localDataVersion = 0;
        _currentMaxHeight = 0;
        _horizontal = YES;
        _estimatedItemSize = CGSizeMake(100, 80);
        _metadataPool = [NSMutableDictionary dictionary];
        
        // Note: Cannot use measureFunc because Yoga doesn't allow nodes with
        // measure functions to have children. Instead, we calculate height
        // after Yoga lays out children in layoutSubviewsWithContext.
        
        SCVShadowLog(@"Initialized shadow view instance: %@", self);
        // BREAKPOINT: Set breakpoint here to verify shadow view creation
    }
    return self;
}

- (void)dealloc
{
    // No cleanup needed (no measureFunc)
}

- (NSArray<RCTShadowView *> *)childShadowViews
{
    return [_mutableChildShadowViews copy];
}

- (void)insertReactSubview:(RCTShadowView *)subview atIndex:(NSInteger)index
{
    [super insertReactSubview:subview atIndex:index];
    SCVShadowLog(@"insertReactSubview index %ld, subview tag: %@, my tag: %@", (long)index, subview.reactTag, self.reactTag);
    
    if (index < 0 || index > _mutableChildShadowViews.count) {
        index = _mutableChildShadowViews.count;
    }

    [_mutableChildShadowViews insertObject:subview atIndex:index];

    _needsLayoutUpdate = YES;
    
    // Mark ourselves as dirty to trigger layout recalculation when new children are added
    [self dirtyLayout];
    
    // Also mark parent to ensure layout cascade happens
    if (self.superview) {
        [self.superview dirtyLayout];
    }
    
    SCVShadowLog(@"Marked shadow view as dirty after adding child at index %ld (total children: %lu)", 
                 (long)index, (unsigned long)_mutableChildShadowViews.count);
}

- (void)removeReactSubview:(RCTShadowView *)subview
{
    [super removeReactSubview:subview];
    SCVShadowLog(@"removeReactSubview");
    
    NSInteger index = [_mutableChildShadowViews indexOfObject:subview];
    if (index != NSNotFound) {
        [_mutableChildShadowViews removeObjectAtIndex:index];
        _needsLayoutUpdate = YES;
        [self dirtyLayout];
    }
}

- (void)layoutSubviewsWithContext:(RCTLayoutContext)layoutContext
{
    [super layoutSubviewsWithContext:layoutContext];
    
    // Only apply height calculation for horizontal layout
    // Vertical list, grid layouts will have different calculations
    if (!_horizontal) {
        [self updateLocalDataIfNeeded];
        return;
    }
    
    // Get current height from layout metrics (persists across buffer changes)
    CGFloat currentHeight = self.layoutMetrics.frame.size.height;
    if (currentHeight == 0) {
        currentHeight = self.layoutMetrics.contentFrame.size.height;
    }
    
    // Calculate max height from currently rendered children
    CGFloat newMaxHeight = [self calculateMaxItemHeight];
    
    SCVShadowLog(@"layoutSubviewsWithContext: currentHeight=%.2f, newMaxHeight=%.2f, children=%lu", 
                 currentHeight, newMaxHeight, (unsigned long)_mutableChildShadowViews.count);
    
    // Use max of current height vs new proposed height (ensures height never shrinks)
    CGFloat finalHeight = MAX(currentHeight, newMaxHeight);
    
    // Check if we have children that haven't been laid out yet (zero height)
    // If so, we might need another layout pass to get their real sizes
    BOOL hasUnlaidOutChildren = NO;
    for (RCTShadowView *childShadow in _mutableChildShadowViews) {
        RCTLayoutMetrics metrics = childShadow.layoutMetrics;
        CGSize size = metrics.frame.size;
        if (CGSizeEqualToSize(size, CGSizeZero)) {
            size = metrics.contentFrame.size;
        }
        if (CGSizeEqualToSize(size, CGSizeZero)) {
            hasUnlaidOutChildren = YES;
            break;
        }
    }
    
    if (finalHeight > 0 && finalHeight != currentHeight) {
        SCVShadowLog(@"Height changed: %.2f -> %.2f (current: %.2f, new: %.2f), setting height via property setter", 
                     currentHeight, finalHeight, currentHeight, newMaxHeight);
        _currentMaxHeight = finalHeight;
        
        // Use property setter instead of direct Yoga API - this should handle dirty marking automatically
        YGValue heightValue = {finalHeight, YGUnitPoint};
        self.height = heightValue;
        
        SCVShadowLog(@"Set height property to %.2f, marking dirty to trigger relayout", finalHeight);
        
        // Mark ourselves as dirty to ensure our height change triggers a relayout
        [self dirtyLayout];
        
        // Also mark parent as dirty to trigger parent layout update
        if (self.superview) {
            [self.superview dirtyLayout];
        }
    } else if (hasUnlaidOutChildren && currentHeight > 0) {
        // We have children that haven't been laid out yet, but we have a current height
        // Mark as dirty to force another layout pass where children should have valid sizes
        SCVShadowLog(@"⚠️  Has unlaid-out children, marking dirty to force another layout pass");
        [self dirtyLayout];
        if (self.superview) {
            [self.superview dirtyLayout];
        }
    } else if (currentHeight == 0 && newMaxHeight == 0 && _estimatedItemSize.height > 0) {
        // Use estimated height if no children yet
        SCVShadowLog(@"Using estimated height: %.2f", _estimatedItemSize.height);
        YGValue heightValue = {_estimatedItemSize.height, YGUnitPoint};
        self.height = heightValue;
        _currentMaxHeight = _estimatedItemSize.height;
        
        // Mark ourselves as dirty
        [self dirtyLayout];
        
        // Trigger layout update for initial height
        if (self.superview) {
            [self.superview dirtyLayout];
        }
    } else if (finalHeight == currentHeight && currentHeight > 0) {
        SCVShadowLog(@"Height unchanged at %.2f", currentHeight);
    }
    
    [self updateLocalDataIfNeeded];
}

- (void)dirtyLayout
{
    [super dirtyLayout];
    _needsLayoutUpdate = YES;
}

- (void)updateLocalDataIfNeeded
{
    if (!_needsLayoutUpdate) {
        return;
    }

    NSMutableArray<SmartCollectionViewItemMetadata *> *items = [NSMutableArray arrayWithCapacity:_mutableChildShadowViews.count];

    // Only process _mutableChildShadowViews (already bounded by JS renderedIndices)
    NSInteger index = 0;
    for (RCTShadowView *shadowView in _mutableChildShadowViews) {
        NSNumber *reactTag = shadowView.reactTag;
        
        // Reuse existing metadata if available
        SmartCollectionViewItemMetadata *metadata = _metadataPool[reactTag];
        if (!metadata) {
            // Create new only if doesn't exist
            metadata = [[SmartCollectionViewItemMetadata alloc] initWithReactTag:reactTag 
                                                                             size:CGSizeZero 
                                                                            index:index 
                                                                          version:0];
            _metadataPool[reactTag] = metadata;
        }
        
        // Update existing metadata (don't create new)
        RCTLayoutMetrics metrics = shadowView.layoutMetrics;
        CGSize size = metrics.frame.size;
        if (CGSizeEqualToSize(size, CGSizeZero)) {
            size = metrics.contentFrame.size;
        }
        
        // Only update if changed
        if (!CGSizeEqualToSize(metadata.size, size) || metadata.index != index) {
            metadata.size = size;
            metadata.index = index;
            metadata.version = _localDataVersion;
        }
        
        [items addObject:metadata];
        index++;
    }
    
    // Clean up metadata for removed children
    NSMutableSet<NSNumber *> *currentTags = [NSMutableSet set];
    for (RCTShadowView *sv in _mutableChildShadowViews) {
        if (sv.reactTag) {
            [currentTags addObject:sv.reactTag];
        }
    }
    for (NSNumber *tag in [_metadataPool.allKeys copy]) {
        if (![currentTags containsObject:tag]) {
            [_metadataPool removeObjectForKey:tag];
        }
    }

    SmartCollectionViewLocalData *localData = [[SmartCollectionViewLocalData alloc] initWithItems:[items copy]
                                                                                        version:_localDataVersion++];

    SCVShadowLog(@"🔥 Publishing local data - version %ld, items %lu, my reactTag: %@", (long)localData.version, (unsigned long)localData.items.count, self.reactTag);
    if (localData.items.count > 0) {
        SmartCollectionViewItemMetadata *first = localData.items.firstObject;
        SCVShadowLog(@"First item tag %@ size %@", first.reactTag, NSStringFromCGSize(first.size));
    }

    // Instead of calling [self setLocalData:] which doesn't route to manager,
    // we'll access the manager directly via bridge and call its method
    SCVShadowLog(@"🔥 Publishing local data - attempting to route to native view via manager");
    
    // Get bridge to access manager
    RCTBridge *bridge = [RCTBridge currentBridge];
    if (!bridge) {
        SCVShadowLog(@"❌ ERROR: No current bridge available");
        _needsLayoutUpdate = NO;
        return;
    }
    
    // Get manager instance
    SmartCollectionViewManager *manager = [bridge moduleForClass:[SmartCollectionViewManager class]];
    if (!manager) {
        SCVShadowLog(@"❌ ERROR: Could not retrieve SmartCollectionViewManager from bridge");
        _needsLayoutUpdate = NO;
        return;
    }
    
    // Get UIManager to find native view by reactTag
    RCTUIManager *uiManager = bridge.uiManager;
    if (!uiManager) {
        SCVShadowLog(@"❌ ERROR: Could not retrieve UIManager from bridge");
        _needsLayoutUpdate = NO;
        return;
    }
    
    // Get native view by reactTag (on main queue)
    dispatch_async(dispatch_get_main_queue(), ^{
        UIView *nativeView = [uiManager viewForReactTag:self.reactTag];
        if (!nativeView) {
            SCVShadowLog(@"❌ ERROR: Could not find native view for reactTag %@", self.reactTag);
            return;
        }
        
        if (![nativeView isKindOfClass:[SmartCollectionView class]]) {
            SCVShadowLog(@"❌ ERROR: Native view is not SmartCollectionView, got: %@", NSStringFromClass([nativeView class]));
            return;
        }
        
        SCVShadowLog(@"✅ Found native view %@ for reactTag %@, calling manager.setLocalData:forView:", nativeView, self.reactTag);
        // Call manager's method directly - it will forward to native view's updateWithLocalData:
        [manager setLocalData:localData forView:(SmartCollectionView *)nativeView];
    });
    
    _needsLayoutUpdate = NO;
}

- (SmartCollectionViewLocalData *)localDataSnapshot
{
    [self updateLocalDataIfNeeded];
    
    // Access localData via RCTShadowView's mechanism
    id localDataObj = [self performSelector:@selector(localData)];
    if ([localDataObj isKindOfClass:[SmartCollectionViewLocalData class]]) {
        return localDataObj;
    }
    return nil;
}

- (CGFloat)calculateMaxItemHeight
{
    // Only for horizontal layout - vertical/grid layouts have different calculations
    if (!_horizontal) {
        return 0;
    }
    
    CGFloat maxHeight = 0;
    NSInteger itemsWithValidHeight = 0;
    
    // Iterate through child shadow views and find max height from currently rendered indices
    for (RCTShadowView *childShadow in _mutableChildShadowViews) {
        RCTLayoutMetrics metrics = childShadow.layoutMetrics;
        CGSize size = metrics.frame.size;
        
        if (CGSizeEqualToSize(size, CGSizeZero)) {
            // Try contentFrame if frame is zero
            size = metrics.contentFrame.size;
        }
        
        if (size.height > 0) {
            itemsWithValidHeight++;
            if (size.height > maxHeight) {
                maxHeight = size.height;
            }
        }
    }
    
    // Fallback to estimated size if no children or all have zero height
    if (maxHeight == 0 && _estimatedItemSize.height > 0) {
        maxHeight = _estimatedItemSize.height;
        SCVShadowLog(@"Using estimated height fallback: %.2f", maxHeight);
    }
    
    SCVShadowLog(@"calculateMaxItemHeight: maxHeight=%.2f (from %lu children, %ld with valid height)", 
                 maxHeight, (unsigned long)_mutableChildShadowViews.count, (long)itemsWithValidHeight);
    
    // If we have children but none have valid height yet, return 0
    // This will trigger the "hasUnlaidOutChildren" check in layoutSubviewsWithContext
    // which will mark as dirty and force another layout pass
    if (_mutableChildShadowViews.count > 0 && itemsWithValidHeight == 0) {
        SCVShadowLog(@"⚠️  All children have zero height (%lu children), returning 0 to trigger relayout check", 
                     (unsigned long)_mutableChildShadowViews.count);
        return 0; // Return 0 to trigger the unlaid-out children check
    }
    
    return maxHeight;
}

@end

