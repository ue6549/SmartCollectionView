#import "SmartCollectionView.h"
#import <React/RCTLog.h>
#import <React/RCTUIManager.h>
#import <React/RCTBridge.h>
#import <React/RCTBridge+Private.h>
#import <React/UIView+React.h>
#import <React/RCTShadowView.h>
#import <yoga/Yoga.h>
#import <float.h>
#import "SmartCollectionViewLocalData.h"
#import "SmartCollectionViewShadowView.h"
#import "SmartCollectionViewLayoutCache.h"
#import "SmartCollectionViewLayoutSpec.h"
#import "SmartCollectionViewVisibilityTracker.h"
#import "SmartCollectionViewMountController.h"
#import "SmartCollectionViewEventBus.h"
#import "SmartCollectionViewScheduler.h"
#import "SmartCollectionItem.h"
#import "SmartCollectionItemShadowView.h"
#import <QuartzCore/QuartzCore.h>
#import "SmartCollectionViewLogging.h"
#import "HorizontalListLayoutProvider.h"

@interface SmartCollectionView ()

@property (nonatomic, strong) SmartCollectionViewLocalData *localData;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, UIView *> *childViewRegistry;
@property (nonatomic, strong) NSMutableSet<NSNumber *> *renderedIndices; // Track which indices JS has rendered
@property (nonatomic, assign) BOOL isUpdatingVisibleItems;
@property (nonatomic, strong, readwrite) SmartCollectionViewLayoutCache *layoutCache;
@property (nonatomic, strong, readwrite) SmartCollectionViewVisibilityTracker *visibilityTracker;
@property (nonatomic, strong, readwrite) SmartCollectionViewMountController *mountController;
@property (nonatomic, strong, readwrite) SmartCollectionViewEventBus *eventBus;
@property (nonatomic, strong, readwrite) SmartCollectionViewScheduler *scheduler;
@property (nonatomic, strong) NSMutableSet<NSNumber *> *appliedIndicesThisTick;
@property (nonatomic, assign) BOOL hasScrolled; // Track if user has scrolled (to switch from initial to scroll props)
@property (nonatomic, strong) NSTimer *updateVisibleItemsTimer; // Debounce updateVisibleItems after scroll stops
@property (nonatomic, assign) CFTimeInterval lastRecomputeTime; // Prevent multiple recomputeLayout calls
@property (nonatomic, strong) id<SmartCollectionViewLayoutProvider> layoutProvider; // Layout provider for current layout type

#if SCV_LOG_FRAME || SCV_LOG_FLICKER
// Instrumentation: Flicker diagnosis (only compiled if instrumentation enabled)
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSMutableArray<NSNumber *> *> *frameUpdateTimestamps; // Track frame updates per index
@property (nonatomic, assign) CGSize lastContentSize; // Track content size changes
@property (nonatomic, strong) NSMutableArray<NSNumber *> *contentSizeChangeTimestamps; // Track content size change frequency
#endif

- (NSInteger)itemCount;
- (CGSize)sizeForItemAtIndex:(NSInteger)index;
- (UIView *)viewForItemAtIndex:(NSInteger)index;
- (CGSize)metadataSizeForItemAtIndex:(NSInteger)index;

@end

@implementation SmartCollectionView
{
    // _reactChildrenHolder removed - replaced by Gatekeeper Pattern
    NSMutableArray<UIView *> *_allReactChildren; // Track ALL React children (mounted + unmounted)
}

- (instancetype)initWithFrame:(CGRect)frame
{
    self = [super initWithFrame:frame];
    if (self) {
        [self commonInit];
    }
    return self;
}

- (void)commonInit
{
    _virtualItems = [NSMutableDictionary dictionary];
    _layoutCache = [[SmartCollectionViewLayoutCache alloc] init];
    _cumulativeOffsets = [NSMutableArray array];
    _childViewRegistry = [NSMutableDictionary dictionary];
    _renderedIndices = [NSMutableSet set];
    _mountedIndices = [NSMutableSet set];
    _allReactChildren = [NSMutableArray array]; // Gatekeeper: Track all React children
    
#if SCV_LOG_FRAME || SCV_LOG_FLICKER
    // Instrumentation: Initialize flicker diagnosis tracking (only if enabled)
    _frameUpdateTimestamps = [NSMutableDictionary dictionary];
    _lastContentSize = CGSizeZero;
    _contentSizeChangeTimestamps = [NSMutableArray array];
#endif
    __weak typeof(self) weakSelf = self;
    _visibilityTracker = [[SmartCollectionViewVisibilityTracker alloc] initWithSizeProvider:^CGSize(NSInteger index) {
        return [weakSelf sizeForItemAtIndex:index];
    }];
    _visibilityTracker.horizontal = YES;
    _eventBus = [[SmartCollectionViewEventBus alloc] initWithOwner:self];
    
    // Default values
    _initialNumToRender = 10;
    _maxToRenderPerBatch = 10;
    _overscanCount = 5;
    _overscanLength = 1.0;
    _shadowBufferMultiplier = 2.0; // Default: request 2x the mount range
    _initialMaxToRenderPerBatch = 0; // 0 = use maxToRenderPerBatch
    _initialOverscanCount = 0; // 0 = use overscanCount
    _initialOverscanLength = 0; // 0 = use overscanLength
    _initialShadowBufferMultiplier = 0; // 0 = use shadowBufferMultiplier
    _visibleRangeScrollThreshold = 20.0; // Default: 20px threshold for visibleRange cache invalidation
    _hasScrolled = NO;
    _horizontal = YES;
    _defaultItemSize = CGSizeMake(100, 80);
    _totalItemCount = 0;
    _needsFullRecompute = YES;
    _mountedCount = 0;
    _scrollOffset = 0;
    _contentSize = CGSizeZero;
    _lastRecomputeTime = 0;
    
    // Initialize layout provider (currently only horizontal list)
    _layoutProvider = [[HorizontalListLayoutProvider alloc] init];
    
    // Create scroll view
    _scrollView = [[UIScrollView alloc] initWithFrame:self.bounds];
    _scrollView.delegate = self;
    _scrollView.showsHorizontalScrollIndicator = NO;
    _scrollView.showsHorizontalScrollIndicator = YES;
    _scrollView.showsVerticalScrollIndicator = YES;
    _scrollView.bounces = YES;
    _scrollView.scrollEnabled = YES;
    [self addSubview:_scrollView];
    
    // Create container view for items
    _containerView = [[UIView alloc] initWithFrame:CGRectZero];
    [_scrollView addSubview:_containerView];

    _mountController = [[SmartCollectionViewMountController alloc] initWithContainerView:_containerView];
    _scheduler = [[SmartCollectionViewScheduler alloc] initWithOwner:self
                                                         layoutCache:_layoutCache
                                                  visibilityTracker:_visibilityTracker
                                                    mountController:_mountController
                                                           eventBus:_eventBus];
    _scheduler.horizontal = _horizontal;
    _scheduler.initialNumToRender = _initialNumToRender;
    [self updateSchedulerWithEffectiveValues];
    _appliedIndicesThisTick = [NSMutableSet set];
    
    SCVLog(@"SmartCollectionView initialized with scrollView");
    // BREAKPOINT: Set breakpoint here to check reactTag after initialization
    // Note: reactTag might not be set immediately, check again in didMoveToWindow
}


- (void)didMoveToWindow
{
    [super didMoveToWindow];
    // BREAKPOINT: Set breakpoint here - reactTag should be set by now
    SCVLog(@"didMoveToWindow - view in window: %@, reactTag: %@", self.window ? @"YES" : @"NO", self.reactTag);
    
    // Sync props to shadow view once we have a reactTag
    if (self.window && self.reactTag) {
        [self syncPropsToShadowView];
        
        // Request initial items after view is in window
        // This ensures onUpdateIndices is emitted on initial mount
//        dispatch_async(dispatch_get_main_queue(), ^{
//            [self requestItemsForVisibleRange];
//        });
    }
}

#pragma mark - FULL GATEKEEPER PATTERN: View Management

// CRITICAL: Block RCTView's default behavior
- (void)didUpdateReactSubviews
{
    // INTENTIONAL NO-OP
    // RCTView's implementation adds all reactSubviews to self.
    // We strictly forbid this to prevent hierarchy thrashing.
    SCVMountingLog(@"🛡️ Gatekeeper: Blocked didUpdateReactSubviews auto-reparenting");
}

- (void)insertReactSubview:(UIView *)subview atIndex:(NSInteger)atIndex
{
    // 1. LOGICAL TREE: Track the child
    if (!subview) return;
    
    // 1. LOGICAL TREE: Track the child
    // Note: We use addObject instead of insertObject:atIndex: because React may add items
    // out of order (e.g., indices 0, 5, 10) based on virtualization. The atIndex parameter
    // from React refers to the position in React's shadow tree, not our array order.
    // Our array just needs to track all children, order doesn't matter for reactSubviews.
    [_allReactChildren addObject:subview];
    
    // 2. ILLUSION: Set up weak reference for the child to report us as parent
    if ([subview isKindOfClass:[SmartCollectionItem class]]) {
        SmartCollectionItem *item = (SmartCollectionItem *)subview;
        item.smartCollectionViewReference = self;
        
        // Register in our registry (by reactTag and by item.index)
        _childViewRegistry[item.reactTag] = item;
        [_virtualItems setObject:item forKey:@(item.index)];
        
        SCVMountingLog(@"🛡️ Gatekeeper: Registered item %ld (reactTag=%@), total tracked=%lu", 
                      (long)item.index, item.reactTag, (unsigned long)_allReactChildren.count);
    }
    
    // 3. PHYSICAL TREE: Do NOT add to hierarchy yet (wait for mount)
}

- (void)removeReactSubview:(UIView *)subview
{
    // GATEKEEPER: React's shadow tree removal does NOT affect our physical view hierarchy!
    // We only remove from React's logical tracking arrays.
    // Items remain in _containerView until OUR visibility tracker unmounts them.
    
    // 1. LOGICAL TREE: Untrack from React's array
    if ([_allReactChildren containsObject:subview]) {
        [_allReactChildren removeObject:subview];
    }
    
    if ([subview isKindOfClass:[SmartCollectionItem class]]) {
        SmartCollectionItem *item = (SmartCollectionItem *)subview;
        
        // 2. PHYSICAL TREE: DO NOT unmount here!
        // Let visibility tracker / unmountItemAtIndex handle physical hierarchy.
        // This is the key to decoupling React's shadow tree from our view hierarchy.
        BOOL isStillMounted = (item.superview == _containerView);
        
        // 3. Keep item in registries so we can still find it!
        // Only clear when explicitly unmounted by our scheduler.
        // DO NOT clear _virtualItems, _childViewRegistry, or smartCollectionViewReference here.
        
        SCVMountingLog(@"🛡️ Gatekeeper: Untracked item %ld from React tree (stillMounted=%@, container.subviews=%lu)", 
                      (long)item.index, 
                      isStillMounted ? @"YES" : @"NO",
                      (unsigned long)_containerView.subviews.count);
    }
}

- (NSArray<UIView *> *)reactSubviews
{
    // Report our logical children to UIManager
    return _allReactChildren;
}

#pragma mark - GATEKEEPER: Native Interception

- (void)addSubview:(UIView *)view
{
    // ALLOW: Internal views
    if (view == _scrollView || view == _containerView) {
        [super addSubview:view];
        return;
    }
    
    // BLOCK: SmartCollectionItems trying to sneak in
    if ([view isKindOfClass:[SmartCollectionItem class]]) {
        SmartCollectionItem *item = (SmartCollectionItem *)view;
        SCVHierarchyLog(@"🚫 Gatekeeper: Blocked direct addSubview for item %ld. This view must be managed via mountItemAtIndex.", (long)item.index);
        return;
    }
    
    // ALLOW: Other views (scroll indicators, decorators)
    [super addSubview:view];
}

- (void)insertSubview:(UIView *)view atIndex:(NSInteger)index
{
    if ([view isKindOfClass:[SmartCollectionItem class]]) {
         SCVHierarchyLog(@"🚫 Gatekeeper: Blocked direct insertSubview for item.");
         return;
    }
    [super insertSubview:view atIndex:index];
}

#pragma mark - Iron Dome Diagnostics: Subview Insertion Variants

// IRON DOME: Log insertSubview:aboveSubview:
- (void)insertSubview:(UIView *)view aboveSubview:(UIView *)siblingSubview
{
    if ([view isKindOfClass:[SmartCollectionItem class]]) {
        SmartCollectionItem *item = (SmartCollectionItem *)view;
        SCVIronDomeLog(@"🚫 insertSubview:aboveSubview: blocked for item %ld", (long)item.index);
        return;
    }
    SCVIronDomeLog(@"📎 insertSubview:aboveSubview: view=%@ above=%@", 
                  NSStringFromClass([view class]),
                  NSStringFromClass([siblingSubview class]));
    [super insertSubview:view aboveSubview:siblingSubview];
}

// IRON DOME: Log insertSubview:belowSubview:
- (void)insertSubview:(UIView *)view belowSubview:(UIView *)siblingSubview
{
    if ([view isKindOfClass:[SmartCollectionItem class]]) {
        SmartCollectionItem *item = (SmartCollectionItem *)view;
        SCVIronDomeLog(@"🚫 insertSubview:belowSubview: blocked for item %ld", (long)item.index);
        return;
    }
    SCVIronDomeLog(@"📎 insertSubview:belowSubview: view=%@ below=%@", 
                  NSStringFromClass([view class]),
                  NSStringFromClass([siblingSubview class]));
    [super insertSubview:view belowSubview:siblingSubview];
}

// IRON DOME: Log exchangeSubviewAtIndex:withSubviewAtIndex:
- (void)exchangeSubviewAtIndex:(NSInteger)index1 withSubviewAtIndex:(NSInteger)index2
{
    SCVIronDomeLog(@"🔀 exchangeSubviewAtIndex: %ld with %ld", (long)index1, (long)index2);
    [super exchangeSubviewAtIndex:index1 withSubviewAtIndex:index2];
}

// IRON DOME: Log bringSubviewToFront:
- (void)bringSubviewToFront:(UIView *)view
{
    if ([view isKindOfClass:[SmartCollectionItem class]]) {
        SmartCollectionItem *item = (SmartCollectionItem *)view;
        SCVIronDomeLog(@"⬆️ bringSubviewToFront: item %ld", (long)item.index);
    }
    [super bringSubviewToFront:view];
}

// IRON DOME: Log sendSubviewToBack:
- (void)sendSubviewToBack:(UIView *)view
{
    if ([view isKindOfClass:[SmartCollectionItem class]]) {
        SmartCollectionItem *item = (SmartCollectionItem *)view;
        SCVIronDomeLog(@"⬇️ sendSubviewToBack: item %ld", (long)item.index);
    }
    [super sendSubviewToBack:view];
}

// IRON DOME: Log setNeedsLayout on SmartCollectionView
- (void)setNeedsLayout
{
    // Get abbreviated call stack
    NSArray *symbols = [NSThread callStackSymbols];
    NSString *caller = symbols.count > 1 ? [symbols[1] componentsSeparatedByString:@" "].lastObject : @"unknown";
    
    SCVIronDomeLog(@"🔧 SCV.setNeedsLayout (caller: %@)", caller);
    [super setNeedsLayout];
}


// INVESTIGATION: Track when views are removed from hierarchy
- (void)willRemoveSubview:(UIView *)subview
{
    [super willRemoveSubview:subview];
    
    // Only log SmartCollectionItem removals
    if ([subview isKindOfClass:[SmartCollectionItem class]]) {
        SmartCollectionItem *item = (SmartCollectionItem *)subview;
        NSInteger dataIndex = item.index;
        BOOL wasInMountedIndices = [_mountedIndices containsObject:@(dataIndex)];
        BOOL wasInContainerView = (item.superview == _containerView);
        
        SCVHierarchyLog(@"🚨 willRemoveSubview: SmartCollectionItem index=%ld, reactTag=%@, wasInMountedIndices=%@, wasInContainerView=%@, currentSuperview=%@",
                        (long)dataIndex, item.reactTag,
                        wasInMountedIndices ? @"YES" : @"NO",
                        wasInContainerView ? @"YES" : @"NO",
                        item.superview ? NSStringFromClass([item.superview class]) : @"nil");
        
        // Log stack trace if this is unexpected (item was in mountedIndices but being removed externally)
        if (wasInMountedIndices && wasInContainerView) {
            SCVHierarchyLog(@"⚠️ UNEXPECTED REMOVAL: Item %ld was in mountedIndices and containerView - React may be removing it", (long)dataIndex);
            // Log abbreviated call stack
            NSArray *symbols = [NSThread callStackSymbols];
            if (symbols.count > 2) {
                SCVHierarchyLog(@"   Call stack: %@", [symbols subarrayWithRange:NSMakeRange(1, MIN(5, symbols.count - 1))]);
            }
        }
    }
}

#pragma mark - React Subview Management Override (Proposal 2: Separate Mounting Layer)

// Proposal 2 methods removed - replaced by Gatekeeper above


- (void)layoutSubviews
{
    // CRITICAL: Do NOT call [super layoutSubviews]
    // Calling super would trigger React's Yoga layout engine, which would try to position
    // all views in reactSubviews (including our mounted items). Since Yoga doesn't know
    // about our virtualization logic, it would stack them at (0,0) or apply incorrect layout.
    // We are the authoritarian layout manager here - we dictate all positioning.
    
    // [super layoutSubviews]; // INTENTIONALLY COMMENTED OUT
    
    SCVLog(@"layoutSubviews called, bounds: %@, reactSubviews count: %lu", NSStringFromCGRect(self.bounds), (unsigned long)self.reactSubviews.count);
    
    // Check if viewport size just became known (was zero, now non-zero)
    BOOL viewportJustBecameKnown = (self.scheduler.viewportSize.width == 0 && self.scheduler.viewportSize.height == 0) &&
                                    (self.bounds.size.width > 0 || self.bounds.size.height > 0);
    
    self.scheduler.viewportSize = self.bounds.size;
    self.scheduler.scrollOffset = self.scrollView.contentOffset;
    
    // If viewport just became known, trigger range recalculation
    if (viewportJustBecameKnown) {
        SCVLog(@"Viewport just became known (%.2f x %.2f), triggering range recalculation with proper overscan/shadow buffer", 
               self.bounds.size.width, self.bounds.size.height);
        [self requestItemsForVisibleRange];
    }
    
    // Update scroll view frame to match our bounds
    _scrollView.frame = self.bounds;
    
    // CRITICAL: Enforce frames for all mounted items
    // This prevents React from overwriting our carefully calculated positions
    // We iterate through mounted indices and re-apply frames from layout cache
    NSInteger enforcedCount = 0;
    for (NSNumber *indexNumber in _mountedIndices) {
        NSInteger index = [indexNumber integerValue];
        SmartCollectionViewLayoutSpec *spec = [self.layoutCache specForIndex:index];
        
        if (spec) {
            UIView *view = [self viewForItemAtIndex:index];
            if (view && view.superview == _containerView) {
                CGRect expectedFrame = spec.frame;
                
                // Only update if frame is different (avoid unnecessary updates)
                if (!CGRectEqualToRect(view.frame, expectedFrame)) {
                    SCVMountingLog(@"⚡️ Enforcing frame for item %ld: %@ -> %@", 
                                  (long)index, 
                                  NSStringFromCGRect(view.frame), 
                                  NSStringFromCGRect(expectedFrame));
                    view.frame = expectedFrame;
                    enforcedCount++;
                }
            }
        }
    }
    
    if (enforcedCount > 0) {
        SCVMountingLog(@"✅ Enforced frames for %ld mounted items", (long)enforcedCount);
    }
    
    // Check if we have items to mount/update
    if ([self itemCount] > 0 && self.localData && self.localData.items.count > 0) {
        if (_needsFullRecompute || CGSizeEqualToSize(_scrollView.contentSize, CGSizeZero)) {
            // PERFORMANCE: Debounce recomputeLayout - don't recompute if we just did it recently
            CFTimeInterval now = CACurrentMediaTime();
            if (now - _lastRecomputeTime > 0.1) { // 100ms debounce
                SCVLog(@"Triggering layout recompute - needsFullRecompute: %@, contentSize: %@", 
                       _needsFullRecompute ? @"YES" : @"NO", NSStringFromCGSize(_scrollView.contentSize));
                [self recomputeLayout];
                _lastRecomputeTime = now;
            }
        }
    }
    
    // Request items if needed after layout
    [self requestItemsForVisibleRange];
}

- (void)addVirtualItem:(UIView *)item atIndex:(NSInteger)index
{
    if (index >= 0) {
        NSNumber *indexKey = @(index);
        NSNumber *reactTag = item.reactTag;
        
        // FIX: Check if there's already a different view registered for this index
        // If so, remove the old view from the hierarchy to prevent duplicates
        UIView *existingItem = _virtualItems[indexKey];
        if (existingItem && existingItem != item) {
            SCVLog(@"⚠️  Different view already registered for index %ld - removing old view (tag: %@)", 
                   (long)index, existingItem.reactTag);
            // Remove old item from view hierarchy
            if (existingItem.superview == _containerView) {
                [existingItem removeFromSuperview];
                [_mountedIndices removeObject:indexKey];
            }
            // Remove old item from registries
            NSNumber *oldReactTag = existingItem.reactTag;
            if (oldReactTag != nil) {
                [_childViewRegistry removeObjectForKey:oldReactTag];
            }
        }
        
        if (reactTag != nil) {
            _childViewRegistry[reactTag] = item;
        }

        // Only remove from superview if it's NOT already properly mounted in containerView
        // This prevents flickering during scrolling when React Native reconciles already-mounted items
        if (item.superview != nil && item.superview != _containerView) {
            SCVLog(@"Removing item at index %ld from old superview: %@ (will be added to containerView)", 
                   (long)index, item.superview);
            [item removeFromSuperview];
        } else if (item.superview == _containerView) {
            // Item is already in containerView - don't remove it, just update registry
            SCVLog(@"Item at index %ld already in containerView, skipping removeFromSuperview", (long)index);
        }

        _virtualItems[indexKey] = item;
        _needsFullRecompute = YES;
        self.scheduler.totalItemCount = [self itemCount];
        
        SCVLog(@"Added virtual item at index %ld, total items: %lu", (long)index, (unsigned long)_virtualItems.count);
        SCVLog(@"Child tag %@ initial frame %@", item.reactTag, NSStringFromCGRect(item.frame));
        
        // DON'T call recomputeLayout here - wait for updateWithLocalData to provide complete metadata
        // Layout will be triggered when localData arrives with all item sizes
        // This prevents multiple layout recomputes with incomplete data
    }
}

- (void)removeVirtualItem:(UIView *)item
{
    // Find the index by searching through dictionary values
    NSNumber *foundIndex = nil;
    for (NSNumber *indexKey in _virtualItems.allKeys) {
        if (_virtualItems[indexKey] == item) {
            foundIndex = indexKey;
            break;
        }
    }
    
    if (foundIndex) {
        NSInteger index = [foundIndex integerValue];
        [_virtualItems removeObjectForKey:foundIndex];
        NSNumber *reactTag = item.reactTag;
        if (reactTag != nil) {
            [_childViewRegistry removeObjectForKey:reactTag];
        }
        [_mountedIndices removeObject:foundIndex];
        _needsFullRecompute = YES;
        self.scheduler.totalItemCount = [self itemCount];
        
        SCVLog(@"Removed virtual item at index %ld, total items: %lu", (long)index, (unsigned long)_virtualItems.count);
        
        [self recomputeLayout];
    }
}

- (void)removeVirtualItemAtIndex:(NSInteger)index
{
    NSNumber *indexKey = @(index);
    UIView *item = _virtualItems[indexKey];
    if (item) {
        // MEMORY LEAK FIX: Remove item from superview before removing from registries
        // This ensures React Native can properly unmount SmartCollectionItem views
        if (item.superview) {
            [item removeFromSuperview];
        }
        
        [_virtualItems removeObjectForKey:indexKey];
        NSNumber *reactTag = item.reactTag;
        if (reactTag != nil) {
            [_childViewRegistry removeObjectForKey:reactTag];
        }
        [_mountedIndices removeObject:indexKey];
        _needsFullRecompute = YES;
        self.scheduler.totalItemCount = [self itemCount];
        
        SCVLog(@"Removed virtual item at index %ld, total items: %lu", (long)index, (unsigned long)_virtualItems.count);
    }
}

- (void)registerChildView:(UIView *)view atIndex:(NSInteger)index
{
    SCVLog(@"registerChildView: view tag %@ at index %ld", view.reactTag, (long)index);
    
    // Mark this index as rendered
    [_renderedIndices addObject:@(index)];
    [self.scheduler updateRenderedIndices:[NSSet setWithSet:_renderedIndices]];
    
    // Also add to registry immediately by reactTag
    if (view.reactTag != nil) {
        _childViewRegistry[view.reactTag] = view;
        SCVLog(@"Added to childViewRegistry: tag %@", view.reactTag);
    }
    
    [self addVirtualItem:view atIndex:index];
    
    // Track that this item is mounted (for batch tracking)
    [self.scheduler markItemMounted:index];
    
    // Explicitly trigger next batch if there are pending items
    // No throttling needed - React Native's async reconciliation handles timing
    // Batching in scheduler already prevents overwhelming JS
    [self requestItemsForVisibleRange];
    
    // After adding a new item, check if we should trigger layout and mounting
    // This handles the case where items arrive after scroll (requested via onRequestItems)
    // Throttle: Only trigger update if we don't have a pending update
    if (self.localData && self.localData.items.count > 0 && !self.isUpdatingVisibleItems) {
        // Local data exists, so layout should be possible
        // Trigger update to check if we can now mount items that were waiting
        dispatch_async(dispatch_get_main_queue(), ^{
            // Check if this item is in the current visible/mount range
            NSRange currentRange = [self computeRangeToLayout];
            if (index >= currentRange.location && index < NSMaxRange(currentRange)) {
                SCVLog(@"New item %ld is in current mount range %@ - triggering update", (long)index, NSStringFromRange(currentRange));
                [self updateVisibleItems];
            }
        });
    }
}

- (void)unregisterChildView:(UIView *)view
{
    [self removeVirtualItem:view];
}

- (void)updateWithLocalData:(SmartCollectionViewLocalData *)localData
{
    // BREAKPOINT: Set breakpoint here - this confirms localData arrived from manager
    SCVLog(@"🔥🔥🔥 updateWithLocalData CALLED - version %ld, items %lu, my tag: %@", (long)localData.version, (unsigned long)localData.items.count, self.reactTag);
    
    // Ensure we're on main queue (manager may call from shadow thread)
    dispatch_async(dispatch_get_main_queue(), ^{
        self.localData = localData;
        self.scheduler.totalItemCount = [self itemCount];
        SCVLog(@"✅ Received local data version %ld, items %lu", (long)localData.version, (unsigned long)localData.items.count);
        if (localData.items.count > 0) {
            SmartCollectionViewItemMetadata *first = localData.items.firstObject;
            SCVLog(@"First metadata tag %@ size %@", first.reactTag, NSStringFromCGSize(first.size));
            NSInteger sampleCount = MIN(5, localData.items.count);
            for (NSInteger i = 0; i < sampleCount; i++) {
                SmartCollectionViewItemMetadata *meta = localData.items[i];
                SCVLog(@"Metadata[%ld] tag %@ size %@ version %ld", (long)i, meta.reactTag, NSStringFromCGSize(meta.size), (long)meta.version);
            }
        }
        
        // Log all registered child views
        SCVLog(@"ChildViewRegistry has %lu entries:", (unsigned long)self->_childViewRegistry.count);
        for (NSNumber *tag in self->_childViewRegistry.allKeys) {
            UIView *view = self->_childViewRegistry[tag];
            SCVLog(@"  Tag %@ -> view frame: %@", tag, NSStringFromCGRect(view.frame));
        }
        
        self->_needsFullRecompute = YES;
        
        // Force layout recompute - handle zero bounds case
        if (CGRectEqualToRect(self.bounds, CGRectZero)) {
            SCVLog(@"⚠️  Bounds are zero, will recompute when bounds are set");
            // Layout will be triggered when bounds are set in layoutSubviews
        } else {
            // Bounds are available, compute layout immediately
            [self recomputeLayout];
        }
    });
}

- (NSInteger)itemCount
{
    // Use totalItemCount if set, otherwise fall back to rendered items
    if (_totalItemCount > 0) {
        return _totalItemCount;
    }
    NSInteger metadataCount = self.localData ? self.localData.items.count : 0;
    // For dictionary, count is number of keys (indices with views)
    // But we need total item count, so use metadataCount as primary source
    return MAX((NSInteger)_virtualItems.count, metadataCount);
}

- (CGSize)metadataSizeForItemAtIndex:(NSInteger)index
{
    if (self.localData) {
        SCVLog(@"metadataSizeForItemAtIndex %ld: localData.items.count=%lu", (long)index, (unsigned long)self.localData.items.count);
        if (index < self.localData.items.count) {
            SmartCollectionViewItemMetadata *metadata = self.localData.items[index];
            SCVLog(@"Metadata[%ld] tag %@ size %@", (long)index, metadata.reactTag, NSStringFromCGSize(metadata.size));
            return metadata.size;
        } else {
            SCVLog(@"Index %ld out of bounds for localData (count %lu)", (long)index, (unsigned long)self.localData.items.count);
        }
    } else {
        SCVLog(@"metadataSizeForItemAtIndex %ld: localData is nil", (long)index);
    }
    return CGSizeZero;
}

- (CGSize)sizeForItemAtIndex:(NSInteger)index
{
    CGSize metadataSize = [self metadataSizeForItemAtIndex:index];
    if (!CGSizeEqualToSize(metadataSize, CGSizeZero)) {
        SCVLog(@"sizeForItemAtIndex %ld: using metadata size %@", (long)index, NSStringFromCGSize(metadataSize));
        return metadataSize;
    }
    SCVLog(@"sizeForItemAtIndex %ld: using estimated size %@", (long)index, NSStringFromCGSize(_defaultItemSize));
    return _defaultItemSize;
}

- (UIView *)viewForItemAtIndex:(NSInteger)index
{
    SCVLog(@"viewForItemAtIndex %ld", (long)index);
    
    // First check _virtualItems dictionary (by index)
    NSNumber *indexKey = @(index);
    UIView *view = _virtualItems[indexKey];
    if (view) {
        SCVLog(@"Found view for index %ld in _virtualItems", (long)index);
        return view;
    }
    
    // Fallback to _childViewRegistry (by reactTag from localData)
    if (self.localData && index < self.localData.items.count) {
        SmartCollectionViewItemMetadata *metadata = self.localData.items[index];
        SCVLog(@"Looking for view with reactTag %@ in registry (count: %lu)", metadata.reactTag, (unsigned long)_childViewRegistry.count);
        
        // PERFORMANCE: Removed expensive loop that logged all registry keys
        // This was O(n) and called frequently during scrolling
        
        view = _childViewRegistry[metadata.reactTag];
        if (view) {
            SCVLog(@"Found view for index %ld with tag %@", (long)index, metadata.reactTag);
            return view;
        } else {
            SCVLog(@"No view found for tag %@", metadata.reactTag);
        }
    } else {
        if (!self.localData) {
            SCVLog(@"viewForItemAtIndex %ld: localData is nil", (long)index);
        } else {
            SCVLog(@"viewForItemAtIndex %ld: index out of bounds (localData.items.count=%lu)", (long)index, (unsigned long)self.localData.items.count);
        }
    }

    SCVLog(@"viewForItemAtIndex %ld: returning nil", (long)index);
    return nil;
}

- (void)recomputeLayout
{
    if (_needsFullRecompute) {
        [self performFullLayoutRecompute];
        _needsFullRecompute = NO;
    } else {
        [self performIncrementalLayoutUpdate];
    }
    
    [self mountVisibleItemsWithBatching];
    
    // After layout recompute, check if we need more items
    [self requestItemsForVisibleRange];
}

- (void)performFullLayoutRecompute
{
    SCVLog(@"Performing full layout recompute for %ld items, horizontal: %@", (long)[self itemCount], _horizontal ? @"YES" : @"NO");
    SCVLog(@"Bounds: %@", NSStringFromCGRect(self.bounds));
    SCVLog(@"localData: %@, items count: %lu", self.localData ? @"exists" : @"nil", (unsigned long)(self.localData ? self.localData.items.count : 0));
    
    // If localData is nil, we can't compute proper sizes - wait for it to arrive via setLocalData
    if (!self.localData || self.localData.items.count == 0) {
        SCVLog(@"WARNING: localData is nil or empty, cannot compute layout. Will retry when localData arrives.");
        return;
    }
    
    // If bounds are zero, use estimated sizes but still compute layout
    // This allows initial layout to happen even before bounds are set
    BOOL usingEstimatedBounds = CGRectEqualToRect(self.bounds, CGRectZero);
    if (usingEstimatedBounds) {
        SCVLog(@"⚠️  Bounds are zero, using estimated item sizes for initial layout calculation");
    }
    
    // CURRENTLY: Horizontal list/grid layout only
    // TODO: When adding vertical list or grid layouts, refactor into separate methods:
    //   - performHorizontalLayoutRecompute (current implementation)
    //   - performVerticalLayoutRecompute (future)
    //   - performHorizontalGridLayoutRecompute (future)
    //   - performVerticalGridLayoutRecompute (future)
    
    // For now, assert horizontal layout (POC scope)
    if (!_horizontal) {
        SCVLog(@"ERROR: Vertical layout not yet supported. Only horizontal layout is implemented.");
        return;
    }
    
    [self performHorizontalLayoutRecompute];
}

#pragma mark - Horizontal Layout (Current Implementation)



- (void)performHorizontalLayoutRecompute
{
    // Get current buffer range - only process items in buffer
    NSRange bufferRange = [self.scheduler rangeToRequest];
    NSInteger itemCount = [self itemCount];
    
    SCVLog(@"performHorizontalLayoutRecompute: bufferRange=%@, itemCount=%ld", 
           NSStringFromRange(bufferRange), (long)itemCount);
    
    // Get current list view height (persists across buffer changes)
    CGFloat currentHeight = self.frame.size.height;
    
    // Delegate to layout provider for layout calculation
    __weak typeof(self) weakSelf = self;
    SmartCollectionViewSizeProvider sizeProvider = ^CGSize(NSInteger index) {
        return [weakSelf sizeForItemAtIndex:index];
    };
    
    // Calculate max height using layout provider
    CGFloat maxHeight = [_layoutProvider calculateMaxHeightForBufferRange:bufferRange
                                                                  itemCount:itemCount
                                                               sizeProvider:sizeProvider
                                                              currentHeight:currentHeight
                                                              isHorizontal:_horizontal];
    
    // Fallback to estimated height if both are 0
    if (maxHeight == 0 && _defaultItemSize.height > 0) {
        maxHeight = _defaultItemSize.height;
    }
    
    // Perform layout recompute using layout provider
    [_layoutProvider performLayoutRecomputeForBufferRange:bufferRange
                                                 itemCount:itemCount
                                              sizeProvider:sizeProvider
                                                layoutCache:self.layoutCache
                                          cumulativeOffsets:_cumulativeOffsets
                                             estimatedSize:_defaultItemSize
                                             currentHeight:currentHeight
                                            isHorizontal:_horizontal];
    
    // Calculate content size using layout provider
    CGSize newContentSize = [_layoutProvider contentSizeFromCumulativeOffsets:_cumulativeOffsets
                                                                height:maxHeight
                                                            itemCount:itemCount
                                                                 estimatedSize:_defaultItemSize
                                                         isHorizontal:_horizontal];
    
    // Step 5: Content size thresholding - only update if delta > 1px
    const CGFloat kContentSizeTolerance = 1.0;
    CGSize currentContentSize = _scrollView.contentSize;
    BOOL contentSizeChanged = (fabs(newContentSize.width - currentContentSize.width) > kContentSizeTolerance ||
                              fabs(newContentSize.height - currentContentSize.height) > kContentSizeTolerance);
    
    if (contentSizeChanged || CGSizeEqualToSize(currentContentSize, CGSizeZero)) {
        _contentSize = newContentSize;
    _scrollView.contentSize = _contentSize;
    _containerView.frame = CGRectMake(0, 0, _contentSize.width, _contentSize.height);
        SCVLog(@"Updated scrollView.contentSize %@ (was %@)", NSStringFromCGSize(_contentSize), NSStringFromCGSize(currentContentSize));
    } else {
        // Content size didn't change significantly - keep existing
        _contentSize = currentContentSize;
        SCVLog(@"Skipped content size update (delta < %.1fpx): %@", kContentSizeTolerance, NSStringFromCGSize(newContentSize));
    }
    
#if SCV_LOG_FLICKER
    // Instrumentation: Track content size changes (only if enabled)
    [self trackContentSizeChange];
#endif
    
    // Update SmartCollectionView height to match max height
    CGFloat previousHeight = self.frame.size.height;
    if (maxHeight > 0 && maxHeight != previousHeight) {
        CGRect newFrame = self.frame;
        newFrame.size.height = maxHeight;
        self.frame = newFrame;
        SCVLog(@"Updated SCV frame height: %.2f -> %.2f", previousHeight, maxHeight);
    }
    
    // Log already handled above with thresholding
    SCVLog(@"Updated SCV frame %@", NSStringFromCGRect(self.frame));

    _lastComputedRange = bufferRange;
    self.scheduler.totalItemCount = itemCount;
    [self.scheduler updateCumulativeOffsets:[_cumulativeOffsets copy]];
    [self.scheduler notifyLayoutRecomputed];
}

// TODO: Future layout implementations
// - (void)performVerticalLayoutRecompute { ... }
// - (void)performHorizontalGridLayoutRecompute { ... }
// - (void)performVerticalGridLayoutRecompute { ... }

- (CGSize)actualSizeForItem:(UIView *)item
{
    // Force layout to get actual size
    [item setNeedsLayout];
    [item layoutIfNeeded];
    
    // Get the actual size from the item's intrinsic content size or frame
    CGSize size = item.frame.size;
    
    // If frame is zero, use estimated size
    if (size.width == 0 || size.height == 0) {
        size = _defaultItemSize;
    }
    
    return size;
}

- (void)performIncrementalLayoutUpdate
{
    NSRange visibleRange = [self computeRangeToLayout];
    
    // Find intersection with last computed range
    NSRange intersection = NSIntersectionRange(visibleRange, _lastComputedRange);
    
    if (intersection.length == 0) {
        // No overlap, recompute buffer range
        [self recomputeRange:visibleRange];
    } else {
        // Partial overlap, recompute only new items
        NSRange newRange = NSMakeRange(NSMaxRange(intersection), 
                                     NSMaxRange(visibleRange) - NSMaxRange(intersection));
        if (newRange.length > 0) {
            [self recomputeRange:newRange];
        }
    }
    
    _lastComputedRange = visibleRange;
}

- (void)recomputeRange:(NSRange)range
{
    // CURRENTLY: Horizontal layout only
    // TODO: When adding other layouts, extract horizontal-specific logic
    
    CGFloat currentOffset = 0;
    // Use cumulative offsets if available to avoid O(n) prefix sum
    if (range.location > 0 && _cumulativeOffsets.count >= range.location) {
        currentOffset = [_cumulativeOffsets[range.location - 1] doubleValue];
    } else {
        // Fallback: small prefix sum only if needed
        for (NSInteger i = 0; i < range.location; i++) {
            CGSize itemSize = [self estimatedSizeForItemAtIndex:i];
            currentOffset += itemSize.width;
        }
    }
    
    NSInteger totalCount = [self itemCount];
    for (NSInteger i = range.location; i < NSMaxRange(range); i++) {
        if (i < totalCount) {
            CGSize itemSize = [self estimatedSizeForItemAtIndex:i];
            
            // Horizontal layout: items side by side
            CGRect frame = CGRectMake(currentOffset, 0, itemSize.width, self.bounds.size.height);
            currentOffset += itemSize.width;
            
            [self.layoutCache setFrame:frame forIndex:i];
        }
    }
}

- (NSRange)computeRangeToLayout
{
    return [self.scheduler rangeToMount];
}

- (CGSize)estimatedSizeForItemAtIndex:(NSInteger)index
{
    return [self sizeForItemAtIndex:index];
}

- (void)mountVisibleItemsWithBatching
{
    // Ensure layout has run before attempting to mount
    // If layout cache is empty and we have data, layout needs to run first
    if ([self.layoutCache count] == 0 && self.localData && self.localData.items.count > 0 && _needsFullRecompute) {
        SCVLog(@"⚠️  Layout cache is empty but we have data - running layout first before mounting");
        [self performFullLayoutRecompute];
        _needsFullRecompute = NO;
    }
    
    NSRange rangeToMount = [self computeRangeToLayout];
    NSRange bufferRange = [self.scheduler rangeToRequest]; // Shadow buffer range (includes placeholders)
    
    // For initial render, mount all items that React Native rendered (up to initialNumToRender)
    // This ensures we mount items even if they're not yet in the visible range
    // After initial render, we only mount items in the visible range + overscan
    BOOL isInitialRender = (_mountedIndices.count == 0 && _initialNumToRender > 0);
    
    if (isInitialRender) {
        // For initial render, mount items in the visible range + overscan
        // NOT all items up to initialNumToRender - that's only for JS rendering
        // Native should only mount what's actually visible + overscan buffer
        NSMutableArray *itemsToMountArray = [NSMutableArray array];
        
        for (NSInteger i = rangeToMount.location; i < NSMaxRange(rangeToMount); i++) {
            if (![self.mountController isItemMountedAtIndex:i]) {
                SmartCollectionViewLayoutSpec *spec = [self.layoutCache specForIndex:i];
                UIView *view = [self viewForItemAtIndex:i];
                if (spec && view) {
                    [itemsToMountArray addObject:@(i)];
                } else {
                    SCVLog(@"Skipping initial mount of index %ld - frame: %@, view: %@",
                           (long)i, spec ? @"exists" : @"missing", view ? @"exists" : @"missing");
                }
            }
        }
        
        SCVLog(@"Initial render: mounting %ld items from rangeToMount %@ (initialNumToRender=%ld, total available=%ld)", 
               (long)itemsToMountArray.count, NSStringFromRange(rangeToMount), (long)_initialNumToRender, (long)[self itemCount]);
        if (itemsToMountArray.count > 0) {
            [self mountItemsBatched:itemsToMountArray batchSize:_maxToRenderPerBatch];
        } else {
            SCVLog(@"⚠️  No items ready for initial mount - layout may need to run first");
        }
    } else {
        // Normal operation: mount items in visible range + overscan
        NSMutableArray *itemsToMount = [NSMutableArray array];
        
        for (NSInteger i = rangeToMount.location; i < NSMaxRange(rangeToMount); i++) {
            if (![self.mountController isItemMountedAtIndex:i]) {
                SmartCollectionViewLayoutSpec *spec = [self.layoutCache specForIndex:i];
                UIView *view = [self viewForItemAtIndex:i];
                if (spec && view) {
                    [itemsToMount addObject:@(i)];
                }
            } else {
                SCVLog(@"Index %ld already mounted", (long)i);
            }
        }
        
        [self mountItemsBatched:itemsToMount batchSize:_maxToRenderPerBatch];
    }
    
    // Also mount placeholder items in shadow buffer range (outside overscan range)
    // These are items that JS has rendered but are not yet in the overscan range
    // Shadow buffer extends on BOTH sides of the mount range
    NSMutableArray *placeholderItemsToMount = [NSMutableArray array];
    NSInteger bufferStart = bufferRange.location;
    NSInteger bufferEnd = NSMaxRange(bufferRange);
    NSInteger mountStart = rangeToMount.location;
    NSInteger mountEnd = NSMaxRange(rangeToMount);
    
    // Mount placeholder items BEFORE mount range (left side for horizontal)
    for (NSInteger i = bufferStart; i < mountStart; i++) {
        if (![self.mountController isItemMountedAtIndex:i]) {
            UIView *view = [self viewForItemAtIndex:i];
            if (view) {
                // Check if this is a placeholder item
                if ([view isKindOfClass:[SmartCollectionItem class]]) {
                    SmartCollectionItem *item = (SmartCollectionItem *)view;
                    if ([item.activationState isEqualToString:@"placeholder"]) {
                        // Mount placeholder item using estimated size if layout spec doesn't exist
                        SmartCollectionViewLayoutSpec *spec = [self.layoutCache specForIndex:i];
                        if (!spec) {
                            // Create a temporary spec using estimated size
                            // This will be updated when layout runs
                            CGFloat estimatedWidth = _defaultItemSize.width > 0 ? _defaultItemSize.width : 173.2;
                            CGFloat estimatedHeight = _defaultItemSize.height > 0 ? _defaultItemSize.height : 200;
                            
                            // Calculate position for items BEFORE mount range
                            // Use the first item in mount range as reference and work backwards
                            CGFloat xOffset = 0;
                            if (mountStart > 0 && mountStart <= [self itemCount]) {
                                // Try to get the first mounted item's position
                                SmartCollectionViewLayoutSpec *firstMountSpec = [self.layoutCache specForIndex:mountStart];
                                if (firstMountSpec) {
                                    // Calculate backwards from first mount item
                                    CGFloat firstItemX = CGRectGetMinX(firstMountSpec.frame);
                                    NSInteger itemsBefore = mountStart - i;
                                    xOffset = firstItemX - (estimatedWidth * itemsBefore);
                                } else {
                                    // Fallback: estimate based on index
                                    xOffset = estimatedWidth * i;
                                }
                            } else {
                                // Fallback: estimate based on index
                                xOffset = estimatedWidth * i;
                            }
                            
                            CGRect estimatedFrame = CGRectMake(xOffset, 0, estimatedWidth, estimatedHeight);
                            [self.layoutCache setFrame:estimatedFrame forIndex:i];
                            SCVLog(@"Created estimated layout spec for placeholder index %ld (before mount): %@", (long)i, NSStringFromCGRect(estimatedFrame));
                        }
                        [placeholderItemsToMount addObject:@(i)];
                    }
                }
            }
        }
    }
    
    // Mount placeholder items AFTER mount range (right side for horizontal)
    for (NSInteger i = mountEnd; i < bufferEnd; i++) {
        if (![self.mountController isItemMountedAtIndex:i]) {
            UIView *view = [self viewForItemAtIndex:i];
            if (view) {
                // Check if this is a placeholder item
                if ([view isKindOfClass:[SmartCollectionItem class]]) {
                    SmartCollectionItem *item = (SmartCollectionItem *)view;
                    if ([item.activationState isEqualToString:@"placeholder"]) {
                        // Mount placeholder item using estimated size if layout spec doesn't exist
                        SmartCollectionViewLayoutSpec *spec = [self.layoutCache specForIndex:i];
                        if (!spec) {
                            // Create a temporary spec using estimated size
                            // This will be updated when layout runs
                            CGFloat estimatedWidth = _defaultItemSize.width > 0 ? _defaultItemSize.width : 173.2;
                            CGFloat estimatedHeight = _defaultItemSize.height > 0 ? _defaultItemSize.height : 200;
                            
                            // Calculate position based on previous item's spec or estimate
                            CGFloat xOffset = 0;
                            if (i > 0) {
                                SmartCollectionViewLayoutSpec *prevSpec = [self.layoutCache specForIndex:i - 1];
                                if (prevSpec) {
                                    xOffset = CGRectGetMaxX(prevSpec.frame);
                                } else {
                                    // Estimate: use average item width * index
                                    xOffset = estimatedWidth * i;
                                }
                            }
                            
                            CGRect estimatedFrame = CGRectMake(xOffset, 0, estimatedWidth, estimatedHeight);
                            [self.layoutCache setFrame:estimatedFrame forIndex:i];
                            SCVLog(@"Created estimated layout spec for placeholder index %ld: %@", (long)i, NSStringFromCGRect(estimatedFrame));
                        }
                        [placeholderItemsToMount addObject:@(i)];
                    }
                }
            }
        }
    }
    
    if (placeholderItemsToMount.count > 0) {
        SCVLog(@"Mounting %ld placeholder items from shadow buffer range (indices %@)", 
               (long)placeholderItemsToMount.count, placeholderItemsToMount);
        [self mountItemsBatched:placeholderItemsToMount batchSize:_maxToRenderPerBatch];
    }
}

- (void)mountItemsBatched:(NSArray *)items batchSize:(NSInteger)size
{
    dispatch_async(dispatch_get_main_queue(), ^{
        NSInteger end = MIN(self.mountedCount + size, items.count);
        
        for (NSInteger i = self.mountedCount; i < end; i++) {
            NSNumber *indexNumber = items[i];
            NSInteger index = [indexNumber integerValue];
            [self mountItemAtIndex:index];
        }
        
        _mountedCount = end;
        
        if (end < items.count) {
            [self mountItemsBatched:items batchSize:size];
        }
    });
}

- (void)mountItemAtIndex:(NSInteger)index
{
    if (index < 0) {
        SCVLog(@"❌ mountItemAtIndex: Invalid index %ld", (long)index);
        return;
    }

    UIView *item = [self viewForItemAtIndex:index];
    if (!item) {
        SCVLog(@"❌ mountItemAtIndex: No view available for index %ld", (long)index);
        return;
    }
    
    SmartCollectionViewLayoutSpec *spec = [self.layoutCache specForIndex:index];
    CGRect frame;
    
    if (spec) {
        frame = spec.frame;
    } else {
        // No spec exists - compute estimated frame using defaultItemSize and cumulative offsets
        // This handles edge items that React created but layout hasn't computed yet (e.g., jsMargin items)
        SCVLog(@"⚠️ mountItemAtIndex: No layout spec for index %ld, computing estimated frame", (long)index);
        
        CGFloat estimatedWidth = _defaultItemSize.width > 0 ? _defaultItemSize.width : 173.2;
        CGFloat estimatedHeight = _defaultItemSize.height > 0 ? _defaultItemSize.height : 200;
        
        // Calculate x offset based on cumulative offsets or previous item
        CGFloat xOffset = 0;
        if (index > 0) {
            // Try to get previous item's spec
            SmartCollectionViewLayoutSpec *prevSpec = [self.layoutCache specForIndex:index - 1];
            if (prevSpec) {
                xOffset = CGRectGetMaxX(prevSpec.frame);
            } else if (index < _cumulativeOffsets.count) {
                xOffset = [_cumulativeOffsets[index] doubleValue];
            } else {
                // Fallback: estimate based on index * width
                xOffset = estimatedWidth * index;
            }
        }
        
        frame = CGRectMake(xOffset, 0, estimatedWidth, estimatedHeight);
        
        // Cache this estimated spec so layoutSubviews can enforce it
        [self.layoutCache setFrame:frame forIndex:index];
        
        SCVLog(@"📐 Created estimated layout spec for index %ld: %@", (long)index, NSStringFromCGRect(frame));
    }
    
    if (CGRectIsEmpty(frame) || CGRectIsNull(frame)) {
        SCVLog(@"❌ mountItemAtIndex: Invalid frame %@ for index %ld", NSStringFromCGRect(frame), (long)index);
        return;
    }

    SCVLog(@"🔵 mountItemAtIndex: %ld - frame: %@, item tag: %@", (long)index, NSStringFromCGRect(frame), item.reactTag);

    // CRITICAL: Update the item's index if it's a SmartCollectionItem
    // This ensures recycled views have the correct index for layout callbacks and any index-dependent logic
    if ([item isKindOfClass:[SmartCollectionItem class]]) {
        SmartCollectionItem *collectionItem = (SmartCollectionItem *)item;
        if (collectionItem.index != index) {
            SCVLog(@"🔄 Updating SmartCollectionItem index: %ld -> %ld", (long)collectionItem.index, (long)index);
            collectionItem.index = index;
        }
    }

    // SmartCollectionItem should be positioned directly in containerView (no wrapper needed)
    // Activation state is handled by JS (children rendered only when activationState='active')
    
    // Gatekeeper Pattern: Items are tracked in _allReactChildren but not in any view hierarchy
    // We simply add them to _containerView when mounting (they have no superview initially)
    if (item.superview != _containerView) {
        // Item is not in container - add it
        SCVMountingLog(@"🚀 MOUNT: Adding item %ld to container", (long)index);
        SCVMountingLog(@"   Before: container.subviews=%lu",
                      (unsigned long)_containerView.subviews.count);
        [_containerView addSubview:item];
        SCVMountingLog(@"   After: container.subviews=%lu",
                      (unsigned long)_containerView.subviews.count);
    } else if (item.superview == nil) {
        // Item has no superview - add directly to container
        SCVMountingLog(@"🚀 MOUNT: Adding item %ld to container (no superview)", (long)index);
        [_containerView addSubview:item];
    } else if (item.superview != _containerView) {
        // Item has unexpected superview - move to container
        SCVMountingLog(@"⚠️ MOUNT: Item %ld has unexpected superview %@, moving to container",
                      (long)index, NSStringFromClass([item.superview class]));
        [_containerView addSubview:item];
    }
    // else: item is already in _containerView, just update frame below
    
    // Update frame if item is in containerView (always update position for mounted items)
    if (item.superview == _containerView) {
        // Always update frame (even if already in containerView) to ensure correct position
        // Use tolerance check to avoid unnecessary updates that cause flickering
        const CGFloat kFrameUpdateTolerance = 1.0;
        CGRect currentFrame = item.frame;
        BOOL frameNeedsUpdate = (fabs(currentFrame.origin.x - frame.origin.x) > kFrameUpdateTolerance ||
                                 fabs(currentFrame.origin.y - frame.origin.y) > kFrameUpdateTolerance ||
                                 fabs(currentFrame.size.width - frame.size.width) > kFrameUpdateTolerance ||
                                 fabs(currentFrame.size.height - frame.size.height) > kFrameUpdateTolerance);
        
        if (frameNeedsUpdate) {
            // Step 5: Wrap frame updates in CATransaction to disable implicit animations
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            item.frame = frame;
            [CATransaction commit];
            
#if SCV_LOG_FRAME
            // Instrumentation: Track frame updates (only if enabled)
            [self trackFrameUpdateForIndex:index frame:frame];
#endif
            
            // Sync frame to shadow view to prevent Yoga layout conflict
            // This ensures Yoga's calculated layout matches our native frame
            [self syncItemFrameToShadowView:item frame:frame];
        }
    }
    
    // Don't call setNeedsLayout/layoutIfNeeded here - let React Native handle layout naturally
    // This prevents unnecessary layout passes that cause flickering during scrolling

    if (![_mountedIndices containsObject:@(index)]) {
        [_mountedIndices addObject:@(index)];
        SCVLog(@"✅ Successfully mounted item %ld - frame: %@, in hierarchy: %@, mounted count: %lu", 
               (long)index, NSStringFromCGRect(item.frame), item.superview ? @"YES" : @"NO", (unsigned long)_mountedIndices.count);
    } else {
        SCVLog(@"⚠️  Item %ld already in mountedIndices, skipping add", (long)index);
    }
    
    // Note: We don't need to verify item is in hierarchy here because:
    // 1. We already added it to containerView above (lines 925-939) if needed
    // 2. We already updated the frame above (lines 942-955) if it's in containerView
    // Adding another check here would interfere with React Native's reconciliation and cause flickering
    
    // After mounting, measure the actual item height (only if needed for layout calculations)
    // Don't force layout during scrolling - this causes flickering
    // Only measure if we're doing initial layout or the item size is unknown
    CGSize itemActualSize = item.frame.size;
    if (CGSizeEqualToSize(itemActualSize, CGSizeZero)) {
        // Only force layout if size is zero (item hasn't been laid out yet)
        [item setNeedsLayout];
        [item layoutIfNeeded];
        itemActualSize = item.frame.size;
    }
    
    // Check if this item's actual height is larger than what we calculated
    // If so, we need to recalculate layout with the new max height
    if (itemActualSize.height > 0) {
        // Get the current max height from our layout cache
        CGFloat currentCalculatedMaxHeight = 0;
        for (SmartCollectionViewLayoutSpec *existingSpec in [self.layoutCache allSpecs]) {
            if (existingSpec.frame.size.height > currentCalculatedMaxHeight) {
                currentCalculatedMaxHeight = existingSpec.frame.size.height;
            }
        }

        if (itemActualSize.height > currentCalculatedMaxHeight) {
            SCVLog(@"⚠️  Mounted item %ld has actual height %.2f > calculated max %.2f, triggering height recalculation",
                   (long)index, itemActualSize.height, currentCalculatedMaxHeight);

            spec.frame = CGRectMake(spec.frame.origin.x,
                                    spec.frame.origin.y,
                                    spec.frame.size.width,
                                    itemActualSize.height);
            [self.layoutCache setSpec:spec forIndex:index];

            _needsFullRecompute = YES;
            dispatch_async(dispatch_get_main_queue(), ^{
                [self recomputeLayout];
            });
        }
    }
}

- (void)unmountItemAtIndex:(NSInteger)index
{
    if ([_mountedIndices containsObject:@(index)]) {
        // Gatekeeper Pattern: Simply remove item from _containerView
        // Items remain tracked in _allReactChildren but have no superview when unmounted
        UIView *item = [self viewForItemAtIndex:index];
        if (item && item.superview == _containerView) {
            SCVMountingLog(@"📤 UNMOUNT: Removing item %ld from container", (long)index);
            SCVMountingLog(@"   Before: container.subviews=%lu",
                          (unsigned long)_containerView.subviews.count);
            [item removeFromSuperview]; // Detach from container
            SCVMountingLog(@"   After: container.subviews=%lu",
                          (unsigned long)_containerView.subviews.count);
        }
        [_mountedIndices removeObject:@(index)];
    }
}

#pragma mark - Layout Completion Callback

- (void)itemDidCompleteLayoutAtIndex:(NSInteger)index size:(CGSize)actualSize
{
    SmartCollectionViewLayoutSpec *spec = [self.layoutCache specForIndex:index];
    if (!spec) {
        SCVLog(@"⚠️  itemDidCompleteLayoutAtIndex: No layout spec for index %ld", (long)index);
        return;
    }
    
    CGSize specSize = spec.frame.size;
    CGFloat tolerance = 1.0;
    BOOL significantChange = (fabs(actualSize.width - specSize.width) > tolerance ||
                              fabs(actualSize.height - specSize.height) > tolerance);
    
    if (significantChange) {
        // Update layout spec with actual size
        spec.frame = CGRectMake(spec.frame.origin.x,
                               spec.frame.origin.y,
                               actualSize.width,
                               actualSize.height);
        [self.layoutCache setSpec:spec forIndex:index];
        
        SCVLog(@"📏 Item %ld size changed: spec=%@, actual=%@", 
               (long)index, NSStringFromCGSize(specSize), NSStringFromCGSize(actualSize));
        
        // Incremental layout update (no range recompute yet)
        // This will be implemented in Step 2
        // [self.scheduler updateLayoutIncrementallyFromIndex:index];
    }
    
    // Mark item as laid out in scheduler
    [self.scheduler markItemLayoutComplete:index];
}

#pragma mark - Phase 1: Activation State Cleanup

- (void)demoteItemAtIndex:(NSInteger)index
{
    // Demotion: overscan → buffer
    // SmartCollectionItem remains mounted, but activationState changes to 'placeholder'
    // JS will handle removing children (activationState='placeholder' → no children rendered)
    // Native side doesn't need to do anything - SmartCollectionItem stays in containerView
    
    // Persist layout metadata in layoutCache (if not already there)
    // This ensures content size doesn't regress when children are removed
    SmartCollectionViewLayoutSpec *spec = [self.layoutCache specForIndex:index];
    if (!spec) {
        // Create spec with estimated size as fallback
        CGSize estimatedSize = [self estimatedSizeForItemAtIndex:index];
        CGRect frame = CGRectMake(0, 0, estimatedSize.width, estimatedSize.height);
        spec = [[SmartCollectionViewLayoutSpec alloc] initWithIndex:index frame:frame];
        [self.layoutCache setSpec:spec forIndex:index];
    }
    // If spec exists, keep it (don't remove on demotion)
    // This ensures content size calculation continues to work
    
    // SmartCollectionItem remains in containerView
    // activationState change is handled by JS (children removed when state='placeholder')
    SCVLog(@"Demoted item at index %ld (activationState='placeholder', children removed by JS)", (long)index);
}

- (void)removeItemOutsideBuffer:(NSInteger)index
{
    // MEMORY LEAK FIX: Properly clean up items that left the buffer range
    // This ensures SmartCollectionItem views are unmounted and deallocated
    
    SCVMemoryLog(@"removeItemOutsideBuffer: index=%ld, _virtualItems.count=%lu, _mountedIndices.count=%lu", 
                 (long)index, (unsigned long)_virtualItems.count, (unsigned long)_mountedIndices.count);
    
    // Removal: buffer → outside
    // Remove SmartCollectionItem from containerView
    NSNumber *indexKey = @(index);
    UIView *item = _virtualItems[indexKey];
    if (item) {
        SCVMemoryLog(@"removeItemOutsideBuffer: Removing SmartCollectionItem for index %ld, reactTag=%@, superview=%@", 
                     (long)index, item.reactTag, item.superview ? @"YES" : @"NO");
        // Remove from superview if it's still attached
        if (item.superview == _containerView) {
            [item removeFromSuperview];
        }
        
        // Remove from registries
        [_virtualItems removeObjectForKey:indexKey];
        NSNumber *reactTag = item.reactTag;
        if (reactTag != nil) {
            [_childViewRegistry removeObjectForKey:reactTag];
        }
    } else {
        SCVMemoryLog(@"removeItemOutsideBuffer: No item found in _virtualItems for index %ld", (long)index);
    }
    
    // Remove layout metadata (optional - could keep for faster remounting)
    // For now, remove to keep memory bounded
    [self.layoutCache removeSpecForIndex:index];
    
    // Remove from mounted indices
    [_mountedIndices removeObject:@(index)];
    
    SCVMemoryLog(@"removeItemOutsideBuffer: Completed for index %ld, _virtualItems.count=%lu", 
                 (long)index, (unsigned long)_virtualItems.count);
    
    SCVLog(@"Removed item at index %ld (removed SmartCollectionItem and layout cache)", (long)index);
}

#pragma mark - UIScrollViewDelegate

#pragma mark - Request Items

- (BOOL)hasRenderedItemAtIndex:(NSInteger)index
{
    return [_renderedIndices containsObject:@(index)];
}

- (NSRange)expandRangeWithOverscan:(NSRange)range
{
    NSInteger start = MAX(0, (NSInteger)range.location - _overscanCount);
    NSInteger end = MIN([self itemCount] - 1, NSMaxRange(range) + _overscanCount);
    return NSMakeRange(start, end - start + 1);
}

- (void)updateSchedulerWithEffectiveValues
{
    // Get effective values based on scroll state
    NSInteger effectiveMaxBatch = [self effectiveMaxToRenderPerBatch];
    NSInteger effectiveOverscanCount = [self effectiveOverscanCount];
    CGFloat effectiveOverscanLength = [self effectiveOverscanLength];
    CGFloat effectiveShadowBuffer = [self effectiveShadowBufferMultiplier];
    
    self.scheduler.maxToRenderPerBatch = effectiveMaxBatch;
    self.scheduler.overscanCount = effectiveOverscanCount;
    self.scheduler.overscanLength = effectiveOverscanLength;
    self.scheduler.shadowBufferMultiplier = effectiveShadowBuffer;
    self.scheduler.totalItemCount = [self itemCount]; // Ensure totalItemCount is always synced
    self.scheduler.visibleRangeScrollThreshold = _visibleRangeScrollThreshold > 0 ? _visibleRangeScrollThreshold : 20.0; // Default to 20px if not set
}

- (NSInteger)effectiveMaxToRenderPerBatch
{
    if (!_hasScrolled && _initialMaxToRenderPerBatch > 0) {
        return _initialMaxToRenderPerBatch;
    }
    return _maxToRenderPerBatch;
}

- (NSInteger)effectiveOverscanCount
{
    if (!_hasScrolled && _initialOverscanCount > 0) {
        return _initialOverscanCount;
    }
    return _overscanCount;
}

- (CGFloat)effectiveOverscanLength
{
    if (!_hasScrolled) {
        // If either initial overscan value is provided, use that specific one
        if (_initialOverscanCount > 0) {
            return 0; // Count takes precedence, ignore length
        }
        if (_initialOverscanLength > 0) {
            return _initialOverscanLength;
        }
    }
    return _overscanLength;
}

- (CGFloat)effectiveShadowBufferMultiplier
{
    if (!_hasScrolled && _initialShadowBufferMultiplier > 0) {
        return _initialShadowBufferMultiplier;
    }
    return _shadowBufferMultiplier;
}

- (void)requestItemsForVisibleRange
{
    // Removed throttling - just call immediately
    // React Native's async reconciliation handles timing naturally
    // Batching in scheduler (maxToRenderPerBatch) already prevents overwhelming JS
    [self updateSchedulerWithEffectiveValues]; // Update before requesting
    [self.scheduler requestItemsIfNeeded];
}

#pragma mark - UIScrollViewDelegate

- (void)scrollViewDidScroll:(UIScrollView *)scrollView
{
    [CATransaction begin];
    [CATransaction setDisableActions:YES];

    // Mark as scrolled on first scroll
    if (!_hasScrolled && (scrollView.contentOffset.x != 0 || scrollView.contentOffset.y != 0)) {
        _hasScrolled = YES;
        [self updateSchedulerWithEffectiveValues]; // Switch to scroll props
    }
    
    _scrollOffset = scrollView.contentOffset.x; // Horizontal scroll offset
    self.scheduler.scrollOffset = scrollView.contentOffset;
    self.scheduler.viewportSize = scrollView.bounds.size;
    self.scheduler.totalItemCount = [self itemCount];

    CGPoint velocity = CGPointZero;
    if (scrollView.isTracking || scrollView.isDecelerating) {
        velocity = [scrollView.panGestureRecognizer velocityInView:scrollView];
    }
    self.scheduler.scrollVelocity = velocity;
    [self.eventBus emitScrollWithOffset:scrollView.contentOffset
                                velocity:velocity
                                 content:scrollView.contentSize
                                 visible:scrollView.bounds.size];

    // CRITICAL: Don't trigger layout/state updates during overscroll (rubberband effect)
    // Overscroll happens when offset is negative or beyond content size
    // These updates can reset the scroll position and break the rubberband effect
    // This works for all layouts: horizontal (left/right edges) and vertical (top/bottom edges)
    // 
    // IMPORTANT: Use a small tolerance (2px) to allow updates when at the exact end
    // This ensures we can still load more items when scrolling to the end, while preventing
    // updates during actual rubberband overscroll
    BOOL isOverscrolling = NO;
    const CGFloat overscrollTolerance = 2.0; // pixels
    
    if (self.horizontal) {
        // Horizontal layout: check left edge (x < 0) and right edge (x > maxOffset + tolerance)
        CGFloat maxOffsetX = MAX(0, scrollView.contentSize.width - scrollView.bounds.size.width);
        isOverscrolling = (scrollView.contentOffset.x < 0) || 
                          (scrollView.contentOffset.x > maxOffsetX + overscrollTolerance);
    } else {
        // Vertical layout: check top edge (y < 0) and bottom edge (y > maxOffset + tolerance)
        CGFloat maxOffsetY = MAX(0, scrollView.contentSize.height - scrollView.bounds.size.height);
        isOverscrolling = (scrollView.contentOffset.y < 0) || 
                          (scrollView.contentOffset.y > maxOffsetY + overscrollTolerance);
    }
    
    // Only trigger layout/state updates when NOT overscrolling
    if (!isOverscrolling) {
        // Step 4: Smart merge - if there's a batch in progress, handle scroll during batch
        if (self.scheduler.pendingBatchIndices.count > 0) {
            [self.scheduler handleScrollDuringBatch];
        } else {
    [self.scheduler requestItemsIfNeeded];
        }
    
    // PERFORMANCE: Debounce updateVisibleItems - cancel previous timer, schedule new one
    // This prevents flickering from multiple updates when scrolling stops
    [self.updateVisibleItemsTimer invalidate];
    self.updateVisibleItemsTimer = [NSTimer scheduledTimerWithTimeInterval:0.05 // 50ms debounce
                                                                    target:self
                                                                  selector:@selector(updateVisibleItems)
                                                                  userInfo:nil
                                                                   repeats:NO];

    NSRange visibleRange = [self.scheduler visibleRange];
    [self.eventBus emitVisibleRange:visibleRange];
    } else {
        // During overscroll, cancel any pending updates to prevent scroll position reset
        [self.updateVisibleItemsTimer invalidate];
        self.updateVisibleItemsTimer = nil;
    }

    [CATransaction commit];
}

- (void)scrollViewWillBeginDragging:(UIScrollView *)scrollView
{
    [self.eventBus emitScrollBeginDrag];
}

- (void)scrollViewDidEndDragging:(UIScrollView *)scrollView willDecelerate:(BOOL)decelerate
{
    [self.eventBus emitScrollEndDrag];

    if (!decelerate) {
        [self.eventBus emitScrollEndDecelerating];
        // PERFORMANCE: When scrolling stops, immediately update visible items (don't wait for debounce)
        [self.updateVisibleItemsTimer invalidate];
        [self updateVisibleItems];
    }
}

- (void)scrollViewWillBeginDecelerating:(UIScrollView *)scrollView
{
    [self.eventBus emitMomentumScrollBegin];
}

- (void)scrollViewDidEndDecelerating:(UIScrollView *)scrollView
{
    [self.eventBus emitMomentumScrollEnd];
    [self.eventBus emitScrollEndDecelerating];
    [self.scheduler requestItemsIfNeeded];
    // PERFORMANCE: When deceleration stops, immediately update visible items (don't wait for debounce)
    [self.updateVisibleItemsTimer invalidate];
    [self updateVisibleItems];
}

- (void)updateContentSize
{
    NSInteger count = [self itemCount];
    if (count == 0) {
        _contentSize = CGSizeZero;
        return;
    }
    
    // Delegate to layout provider for content size calculation
    CGFloat height = self.frame.size.height;
    if (height == 0) {
        height = self.bounds.size.height;
    }
    
    CGSize newContentSize = [_layoutProvider contentSizeFromCumulativeOffsets:_cumulativeOffsets
                                                                height:height
                                                            itemCount:count
                                                                 estimatedSize:_defaultItemSize
                                                         isHorizontal:_horizontal];
    
    // Step 5: Content size thresholding - only update if delta > 1px
    const CGFloat kContentSizeTolerance = 1.0;
    CGSize currentContentSize = _scrollView.contentSize;
    BOOL contentSizeChanged = (fabs(newContentSize.width - currentContentSize.width) > kContentSizeTolerance ||
                              fabs(newContentSize.height - currentContentSize.height) > kContentSizeTolerance);
    
    if (contentSizeChanged || CGSizeEqualToSize(currentContentSize, CGSizeZero)) {
        _contentSize = newContentSize;
        _scrollView.contentSize = _contentSize;
        _containerView.frame = CGRectMake(0, 0, _contentSize.width, _contentSize.height);
        SCVLog(@"Updated content size %@ (was %@)", NSStringFromCGSize(_contentSize), NSStringFromCGSize(currentContentSize));
    } else {
        // Content size didn't change significantly - keep existing
        _contentSize = currentContentSize;
        SCVLog(@"Skipped content size update (delta < %.1fpx): %@", kContentSizeTolerance, NSStringFromCGSize(newContentSize));
    }
}

- (CGFloat)getCumulativeOffsetAtIndex:(NSInteger)index
{
    if (index < 0) {
        return 0;
    }
    if (index < _cumulativeOffsets.count) {
        return [_cumulativeOffsets[index] doubleValue];
    }
    // Estimate based on average item width if beyond known offsets
    if (_cumulativeOffsets.count > 0) {
        CGFloat lastOffset = [_cumulativeOffsets.lastObject doubleValue];
        CGFloat avgItemWidth = lastOffset / _cumulativeOffsets.count;
        return lastOffset + (avgItemWidth * (index - _cumulativeOffsets.count + 1));
    }
    return 0;
}

- (void)updateCumulativeOffsetsIncrementallyForIndices:(NSSet<NSNumber *> *)laidOutIndices
{
    // Priority 2: Update cumulative offsets incrementally for items that completed layout
    // This preserves visibleRange cache validity by avoiding full recompute
    
    if (!laidOutIndices || laidOutIndices.count == 0) {
        SCVLog(@"updateCumulativeOffsetsIncrementallyForIndices: No items to update");
        return;
    }
    
    NSMutableArray<NSNumber *> *newOffsets = [_cumulativeOffsets mutableCopy];
    NSInteger itemCount = [self itemCount];
    
    // Ensure newOffsets has enough entries
    while (newOffsets.count < itemCount) {
        // Extend with estimated offsets
        CGFloat lastOffset = newOffsets.count > 0 ? [newOffsets.lastObject doubleValue] : 0;
        CGFloat estimatedSize = _horizontal ? _defaultItemSize.width : _defaultItemSize.height;
        [newOffsets addObject:@(lastOffset + estimatedSize)];
    }
    
    // Sort laid out indices to process in order
    NSArray<NSNumber *> *sortedLaidOut = [[laidOutIndices allObjects] sortedArrayUsingSelector:@selector(compare:)];
    
    SCVLog(@"🔄 updateCumulativeOffsetsIncrementally: Updating %lu items", (unsigned long)sortedLaidOut.count);
    
    // Update offsets for each laid out item and propagate to following indices
    for (NSNumber *indexNum in sortedLaidOut) {
        NSInteger index = [indexNum integerValue];
        if (index < 0 || index >= itemCount) {
            continue;
        }
        
        SmartCollectionViewLayoutSpec *spec = [self.layoutCache specForIndex:index];
        if (!spec) {
            continue; // Skip if no spec available
        }
        
        // Calculate cumulative offset for this index
        CGFloat offset = 0;
        if (index > 0 && index <= newOffsets.count) {
            // Get previous item's cumulative offset
            offset = [newOffsets[index - 1] doubleValue];
        }
        
        // Add this item's size
        CGFloat itemSize = _horizontal ? spec.frame.size.width : spec.frame.size.height;
        offset += itemSize;
        
        // Update this index
        if (index < newOffsets.count) {
            newOffsets[index] = @(offset);
        } else {
            // Extend array if needed
            while (newOffsets.count <= index) {
                CGFloat prevOffset = newOffsets.count > 0 ? [newOffsets.lastObject doubleValue] : 0;
                CGFloat estimatedSize = _horizontal ? _defaultItemSize.width : _defaultItemSize.height;
                [newOffsets addObject:@(prevOffset + estimatedSize)];
            }
            newOffsets[index] = @(offset);
        }
        
        // Propagate changes to following indices
        for (NSInteger i = index + 1; i < itemCount && i < newOffsets.count; i++) {
            SmartCollectionViewLayoutSpec *prevSpec = [self.layoutCache specForIndex:i - 1];
            if (prevSpec) {
                CGFloat prevSize = _horizontal ? prevSpec.frame.size.width : prevSpec.frame.size.height;
                CGFloat prevOffset = [newOffsets[i - 1] doubleValue];
                newOffsets[i] = @(prevOffset + prevSize);
            } else {
                // Use estimated size if no spec
                CGFloat prevOffset = [newOffsets[i - 1] doubleValue];
                CGFloat estimatedSize = _horizontal ? _defaultItemSize.width : _defaultItemSize.height;
                newOffsets[i] = @(prevOffset + estimatedSize);
            }
        }
    }
    
    // Update cumulative offsets without invalidating cache
    _cumulativeOffsets = newOffsets;
    [self.scheduler updateCumulativeOffsetsWithoutInvalidation:[newOffsets copy]];
    
    SCVLog(@"✅ updateCumulativeOffsetsIncrementally: Updated offsets for %lu items (cache preserved)", 
           (unsigned long)sortedLaidOut.count);
}

- (NSRange)visibleItemRange
{
    return [self.scheduler visibleRange];
}

- (void)updateVisibleItems
{
    // Prevent re-entrant calls
    if (self.isUpdatingVisibleItems) {
        SCVLog(@"⚠️  updateVisibleItems already in progress, skipping");
        return;
    }
    
    self.isUpdatingVisibleItems = YES;
    [self.appliedIndicesThisTick removeAllObjects];
    
    NSRange visibleRange = [self visibleItemRange];
    NSRange rangeToMount = [self computeRangeToLayout];
    
    SCVLog(@"Visible range %@, rangeToMount %@", NSStringFromRange(visibleRange), NSStringFromRange(rangeToMount));
    
    // First, check which items in rangeToMount actually have views available
    NSMutableSet *itemsReadyToMount = [NSMutableSet set];
    NSMutableSet *itemsNotReady = [NSMutableSet set];
    
    for (NSInteger i = rangeToMount.location; i < NSMaxRange(rangeToMount); i++) {
        UIView *view = [self viewForItemAtIndex:i];
        SmartCollectionViewLayoutSpec *spec = [self.layoutCache specForIndex:i];
        if (view && spec) {
            [itemsReadyToMount addObject:@(i)];
        } else {
            [itemsNotReady addObject:@(i)];
            SCVLog(@"Item %ld not ready: view=%@, spec=%@", (long)i, view ? @"YES" : @"NO", spec ? @"YES" : @"NO");
        }
    }
    
    // Get buffer range (shadow buffer) - this includes placeholders that should stay mounted
    NSRange bufferRange = [self.scheduler rangeToRequest];
    
    // Only unmount items if they're outside the buffer range
    // Placeholders in the shadow buffer should remain mounted
    NSRange unmountRange = [self expandRangeWithOverscan:visibleRange];
    NSInteger unmountThreshold = _overscanCount * 2; // Items beyond 2x overscan are safe to unmount
    
    NSMutableSet *indicesToUnmount = [NSMutableSet set];
    for (NSNumber *mountedIndex in _mountedIndices) {
        NSInteger index = [mountedIndex integerValue];
        
        // Check if item is in buffer range (should keep mounted, including placeholders)
        BOOL isInBufferRange = (index >= bufferRange.location && index < NSMaxRange(bufferRange));
        
        // Unmount if:
        // 1. Item is outside the buffer range (beyond shadow buffer)
        // 2. AND item is far outside visible range (beyond unmount threshold)
        BOOL isFarOutsideVisible = (index < unmountRange.location - unmountThreshold || 
                                   index >= NSMaxRange(unmountRange) + unmountThreshold);
        
        // Only unmount if item is outside buffer range AND far from visible
        // This ensures placeholders in shadow buffer stay mounted
        if (!isInBufferRange && isFarOutsideVisible) {
            [indicesToUnmount addObject:mountedIndex];
            SCVLog(@"Marking index %ld for unmount: outside bufferRange=%@, isFarOutsideVisible=YES", 
                   (long)index, NSStringFromRange(bufferRange));
        } else if (isInBufferRange) {
            SCVLog(@"Keeping index %ld mounted: inside bufferRange=%@", (long)index, NSStringFromRange(bufferRange));
        }
    }
    
    // Mount items that are ready (mount before unmount to reduce churn)
    SCVLog(@"Mounting %lu ready items: %@", (unsigned long)itemsReadyToMount.count, itemsReadyToMount);
    SCVLog(@"Currently mounted indices: %@", _mountedIndices);
    
    NSInteger mountedCount = 0;
    NSInteger updatedCount = 0;
    NSInteger newMountCount = 0;
    
    for (NSNumber *indexNumber in itemsReadyToMount) {
        NSInteger i = [indexNumber integerValue];
        if ([self.appliedIndicesThisTick containsObject:indexNumber]) {
            continue; // assignment dedupe per tick
        }
        SmartCollectionViewLayoutSpec *spec = [self.layoutCache specForIndex:i];
        CGRect frame = spec ? [spec frame] : CGRectZero;

        if ([_mountedIndices containsObject:indexNumber]) {
            // Item already mounted - verify it's still in hierarchy and update if needed
            UIView *item = [self viewForItemAtIndex:i];
            if (!item) {
                SCVLog(@"⚠️  Item %ld marked as mounted but no view found! Re-mounting", (long)i);
                [_mountedIndices removeObject:indexNumber];
                [self mountItemAtIndex:i];
                newMountCount++;
            } else {
                // Item is already mounted - only update frame if it's in containerView
                // Don't manipulate view hierarchy here (let addVirtualItem/mountItemAtIndex handle that)
                // This prevents flickering from interfering with React Native's reconciliation
                if (item.superview == _containerView) {
                    // Update frame if needed (with tolerance to avoid micro-adjustments that cause flickering)
                    // Increased tolerance to prevent flickering from minor frame adjustments during scrolling
                    const CGFloat kFrameUpdateTolerance = 1.0; // 1.0pt tolerance (increased from 0.5)
                    CGRect currentFrame = item.frame;
                    BOOL frameChanged = (fabs(currentFrame.origin.x - frame.origin.x) > kFrameUpdateTolerance ||
                                         fabs(currentFrame.origin.y - frame.origin.y) > kFrameUpdateTolerance ||
                                         fabs(currentFrame.size.width - frame.size.width) > kFrameUpdateTolerance ||
                                         fabs(currentFrame.size.height - frame.size.height) > kFrameUpdateTolerance);
                    
                    if (frameChanged && !CGRectEqualToRect(frame, CGRectZero)) {
                        SCVLog(@"Updating mounted SmartCollectionItem for index %ld: %@ -> %@", (long)i, NSStringFromCGRect(item.frame), NSStringFromCGRect(frame));
                        // Step 5: Wrap frame updates in CATransaction to disable implicit animations
                        [CATransaction begin];
                        [CATransaction setDisableActions:YES];
                        item.frame = frame;
                        [CATransaction commit];
                        
#if SCV_LOG_FRAME
                        // Instrumentation: Track frame updates (only if enabled)
                        [self trackFrameUpdateForIndex:i frame:frame];
#endif
                        
                        // Sync frame to shadow view to prevent Yoga layout conflict
                        [self syncItemFrameToShadowView:item frame:frame];
                        
                        // Don't call setNeedsLayout/layoutIfNeeded here - let React Native handle layout
                        // This prevents unnecessary layout passes that cause flickering
                        updatedCount++;
                    }
                    // Removed verbose "already mounted with correct frame" log to reduce noise
                } else {
                    // Item is marked as mounted but not in containerView
                    // This means it was removed from the hierarchy (e.g. during reconciliation) but we still track it as mounted
                    SCVLog(@"⚠️  Item %ld marked as mounted but not in containerView (superview: %@) - Re-mounting", 
                           (long)i, item.superview ? NSStringFromClass([item.superview class]) : @"nil");
                    
                    // Force re-mount logic:
                    // 1. Remove from mounted indices temporarily to pass the check in mountItemAtIndex
                    [_mountedIndices removeObject:indexNumber];
                    // 2. Call mountItemAtIndex to re-add to view hierarchy
                    [self mountItemAtIndex:i];
                    
                    updatedCount++;
                }
            }
            mountedCount++;
        } else {
            // Item not mounted yet - mount it
            SCVLog(@"Mounting new item %ld", (long)i);
            [self mountItemAtIndex:i];
            newMountCount++;
        }
        [self.appliedIndicesThisTick addObject:indexNumber];
    }
    
    // Also mount placeholder items in shadow buffer range (outside overscan range)
    // These are items that JS has rendered but are not yet in the overscan range
    // Shadow buffer extends on BOTH sides of the mount range
    NSInteger bufferStart = bufferRange.location;
    NSInteger bufferEnd = NSMaxRange(bufferRange);
    NSInteger mountStart = rangeToMount.location;
    NSInteger mountEnd = NSMaxRange(rangeToMount);
    
    // Mount placeholder items BEFORE mount range (left side for horizontal)
    NSInteger placeholderMountCount = 0;
    for (NSInteger i = bufferStart; i < mountStart; i++) {
        if (![_mountedIndices containsObject:@(i)]) {
            UIView *view = [self viewForItemAtIndex:i];
            if (view) {
                // Check if this is a placeholder item
                if ([view isKindOfClass:[SmartCollectionItem class]]) {
                    SmartCollectionItem *item = (SmartCollectionItem *)view;
                    if ([item.activationState isEqualToString:@"placeholder"]) {
                        // Mount placeholder item using estimated size if layout spec doesn't exist
                        SmartCollectionViewLayoutSpec *spec = [self.layoutCache specForIndex:i];
                        if (!spec) {
                            // Create a temporary spec using estimated size
                            // This will be updated when layout runs
                            CGFloat estimatedWidth = _defaultItemSize.width > 0 ? _defaultItemSize.width : 173.2;
                            CGFloat estimatedHeight = _defaultItemSize.height > 0 ? _defaultItemSize.height : 200;
                            
                            // Calculate position for items BEFORE mount range
                            // Use the first item in mount range as reference and work backwards
                            CGFloat xOffset = 0;
                            if (mountStart > 0 && mountStart <= [self itemCount]) {
                                // Try to get the first mounted item's position
                                SmartCollectionViewLayoutSpec *firstMountSpec = [self.layoutCache specForIndex:mountStart];
                                if (firstMountSpec) {
                                    // Calculate backwards from first mount item
                                    CGFloat firstItemX = CGRectGetMinX(firstMountSpec.frame);
                                    NSInteger itemsBefore = mountStart - i;
                                    xOffset = firstItemX - (estimatedWidth * itemsBefore);
                                } else {
                                    // Fallback: estimate based on index
                                    xOffset = estimatedWidth * i;
                                }
                            } else {
                                // Fallback: estimate based on index
                                xOffset = estimatedWidth * i;
                            }
                            
                            CGRect estimatedFrame = CGRectMake(xOffset, 0, estimatedWidth, estimatedHeight);
                            [self.layoutCache setFrame:estimatedFrame forIndex:i];
                            SCVLog(@"Created estimated layout spec for placeholder index %ld (before mount): %@", (long)i, NSStringFromCGRect(estimatedFrame));
                        }
                        // Mount the placeholder
                        [self mountItemAtIndex:i];
                        placeholderMountCount++;
                    }
                }
            }
        }
    }
    
    // Mount placeholder items AFTER mount range (right side for horizontal)
    for (NSInteger i = mountEnd; i < bufferEnd; i++) {
        if (![_mountedIndices containsObject:@(i)]) {
            UIView *view = [self viewForItemAtIndex:i];
            if (view) {
                // Check if this is a placeholder item
                if ([view isKindOfClass:[SmartCollectionItem class]]) {
                    SmartCollectionItem *item = (SmartCollectionItem *)view;
                    if ([item.activationState isEqualToString:@"placeholder"]) {
                        // Mount placeholder item using estimated size if layout spec doesn't exist
                        SmartCollectionViewLayoutSpec *spec = [self.layoutCache specForIndex:i];
                        if (!spec) {
                            // Create a temporary spec using estimated size
                            // This will be updated when layout runs
                            CGFloat estimatedWidth = _defaultItemSize.width > 0 ? _defaultItemSize.width : 173.2;
                            CGFloat estimatedHeight = _defaultItemSize.height > 0 ? _defaultItemSize.height : 200;
                            
                            // Calculate position based on previous item's spec or estimate
                            CGFloat xOffset = 0;
                            if (i > 0) {
                                SmartCollectionViewLayoutSpec *prevSpec = [self.layoutCache specForIndex:i - 1];
                                if (prevSpec) {
                                    xOffset = CGRectGetMaxX(prevSpec.frame);
                                } else {
                                    // Estimate: use average item width * index
                                    xOffset = estimatedWidth * i;
                                }
                            }
                            
                            CGRect estimatedFrame = CGRectMake(xOffset, 0, estimatedWidth, estimatedHeight);
                            [self.layoutCache setFrame:estimatedFrame forIndex:i];
                            SCVLog(@"Created estimated layout spec for placeholder index %ld: %@", (long)i, NSStringFromCGRect(estimatedFrame));
                        }
                        // Mount the placeholder
                        [self mountItemAtIndex:i];
                        placeholderMountCount++;
                    }
                }
            }
        }
    }
    
    if (placeholderMountCount > 0) {
        SCVLog(@"Mounted %ld placeholder items from shadow buffer range", (long)placeholderMountCount);
    }
    
    // Now unmount after mounts
    SCVLog(@"Unmounting %lu items: %@", (unsigned long)indicesToUnmount.count, indicesToUnmount);
    for (NSNumber *indexNum in indicesToUnmount) {
        [self unmountItemAtIndex:[indexNum integerValue]];
    }
    
    SCVLog(@"Mount summary: %ld already mounted, %ld updated, %ld newly mounted, %ld placeholders", 
           (long)mountedCount, (long)updatedCount, (long)newMountCount, (long)placeholderMountCount);
    SCVLog(@"Final mounted indices: %@", _mountedIndices);
    
    // Log items that were requested but aren't ready yet
    if (itemsNotReady.count > 0) {
        SCVLog(@"⚠️  %lu items in rangeToMount but not ready yet: %@", (unsigned long)itemsNotReady.count, itemsNotReady);
    }
    
    self.isUpdatingVisibleItems = NO;
}


- (void)setHorizontal:(BOOL)horizontal
{
    if (_horizontal == horizontal) {
        return;
    }

    _horizontal = horizontal;
    self.scheduler.horizontal = horizontal;
    
    // Sync to shadow view for measureFunc
    [self syncPropsToShadowView];

    // Update scroll view configuration to reflect orientation
    _scrollView.alwaysBounceHorizontal = _horizontal;
    _scrollView.alwaysBounceVertical = !_horizontal;
    _scrollView.showsHorizontalScrollIndicator = _horizontal;
    _scrollView.showsVerticalScrollIndicator = !_horizontal;

    // Trigger a full recompute with the new orientation
    _needsFullRecompute = YES;
    [self recomputeLayout];
}

- (void)setDefaultItemSize:(CGSize)defaultItemSize
{
    if (CGSizeEqualToSize(_defaultItemSize, defaultItemSize)) {
        return;
    }
    
    _defaultItemSize = defaultItemSize;
    
    // Sync to shadow view for measureFunc
    [self syncPropsToShadowView];
}

- (void)setOverscanCount:(NSInteger)overscanCount
{
    if (_overscanCount == overscanCount) {
        return;
    }
    _overscanCount = overscanCount;
    [self updateSchedulerWithEffectiveValues];
}

- (void)setOverscanLength:(CGFloat)overscanLength
{
    if (fabs(_overscanLength - overscanLength) < DBL_EPSILON) {
        return;
    }
    _overscanLength = overscanLength;
    [self updateSchedulerWithEffectiveValues];
}

- (void)setShadowBufferMultiplier:(CGFloat)shadowBufferMultiplier
{
    if (fabs(_shadowBufferMultiplier - shadowBufferMultiplier) < DBL_EPSILON) {
        return;
    }
    _shadowBufferMultiplier = shadowBufferMultiplier;
    [self updateSchedulerWithEffectiveValues];
}

- (void)setInitialMaxToRenderPerBatch:(NSInteger)initialMaxToRenderPerBatch
{
    if (_initialMaxToRenderPerBatch == initialMaxToRenderPerBatch) {
        return;
    }
    _initialMaxToRenderPerBatch = initialMaxToRenderPerBatch;
    [self updateSchedulerWithEffectiveValues];
}

- (void)setInitialOverscanCount:(NSInteger)initialOverscanCount
{
    if (_initialOverscanCount == initialOverscanCount) {
        return;
    }
    _initialOverscanCount = initialOverscanCount;
    [self updateSchedulerWithEffectiveValues];
}

- (void)setInitialOverscanLength:(CGFloat)initialOverscanLength
{
    if (fabs(_initialOverscanLength - initialOverscanLength) < DBL_EPSILON) {
        return;
    }
    _initialOverscanLength = initialOverscanLength;
    [self updateSchedulerWithEffectiveValues];
}

- (void)setInitialShadowBufferMultiplier:(CGFloat)initialShadowBufferMultiplier
{
    if (fabs(_initialShadowBufferMultiplier - initialShadowBufferMultiplier) < DBL_EPSILON) {
        return;
    }
    _initialShadowBufferMultiplier = initialShadowBufferMultiplier;
    [self updateSchedulerWithEffectiveValues];
}

- (void)setInitialNumToRender:(NSInteger)initialNumToRender
{
    if (_initialNumToRender == initialNumToRender) {
        return;
    }
    _initialNumToRender = initialNumToRender;
    self.scheduler.initialNumToRender = initialNumToRender;
}

- (void)setMaxToRenderPerBatch:(NSInteger)maxToRenderPerBatch
{
    if (_maxToRenderPerBatch == maxToRenderPerBatch) {
        return;
    }
    _maxToRenderPerBatch = maxToRenderPerBatch;
    [self updateSchedulerWithEffectiveValues];
}

- (void)setVisibleRangeScrollThreshold:(CGFloat)visibleRangeScrollThreshold
{
    if (fabs(_visibleRangeScrollThreshold - visibleRangeScrollThreshold) < DBL_EPSILON) {
        return;
    }
    _visibleRangeScrollThreshold = visibleRangeScrollThreshold;
    [self updateSchedulerWithEffectiveValues];
}

- (void)syncPropsToShadowView
{
    // Access shadow view via UIManager and sync props
    // Note: Props are synced from manager when they're set via RCT_EXPORT_VIEW_PROPERTY
    // This method can be called to force sync if needed, but for now we'll rely on
    // the shadow view's default values and props being set directly via the manager
    // TODO: Implement proper prop sync from view to shadow view if needed
    // For now, shadow view defaults to horizontal=YES and uses defaultItemSize from init
    
    if (!self.reactTag) {
        return;
    }
    
    // Props sync will be handled via manager's prop setters if needed
    // Shadow view already has defaults that match our initial values
    SCVLog(@"syncPropsToShadowView called (props synced via manager)");
}

- (void)syncItemFrameToShadowView:(UIView *)item frame:(CGRect)frame
{
    // Sync frame to shadow view to prevent Yoga layout conflict
    // This ensures Yoga's calculated layout matches our native frame
    if (!item.reactTag) {
        return;
    }
    
    RCTBridge *bridge = [RCTBridge currentBridge];
    if (!bridge) {
        return;
    }
    
    RCTUIManager *uiManager = bridge.uiManager;
    if (!uiManager) {
        return;
    }
    
    // Capture frame values for the block
    CGFloat frameLeft = frame.origin.x;
    CGFloat frameTop = frame.origin.y;
    CGFloat frameWidth = frame.size.width;
    CGFloat frameHeight = frame.size.height;
    NSNumber *reactTag = item.reactTag;
    
    // Access shadow view via UIManager
    // addUIBlock must be called on the UIManager's shadow queue
    // Get shadow queue using KVC (RCTUIManager has a shadowQueue property)
    dispatch_queue_t shadowQueue = nil;
    
    @try {
        // Try to get shadow queue via KVC
        shadowQueue = [uiManager valueForKey:@"shadowQueue"];
    } @catch (NSException *exception) {
        SCVLog(@"⚠️  Could not access UIManager shadow queue via KVC: %@", exception.reason);
    }
    
    if (!shadowQueue) {
        // Fallback: try runtime selector
        SEL shadowQueueSelector = NSSelectorFromString(@"shadowQueue");
        if ([uiManager respondsToSelector:shadowQueueSelector]) {
            shadowQueue = ((dispatch_queue_t (*)(id, SEL))[uiManager methodForSelector:shadowQueueSelector])(uiManager, shadowQueueSelector);
        }
    }
    
    if (!shadowQueue) {
        SCVLog(@"⚠️  Could not access UIManager shadow queue, skipping frame sync");
        return;
    }
    
    // Always dispatch to shadow queue to ensure addUIBlock: is called on the correct queue
    // This prevents the NSInternalInconsistencyException crash
    dispatch_async(shadowQueue, ^{
        // Now we're on the shadow queue, safe to call addUIBlock:
    [uiManager addUIBlock:^(__unused RCTUIManager *manager, NSDictionary<NSNumber *, UIView *> *viewRegistry) {
            RCTShadowView *shadowView = [manager shadowViewForReactTag:reactTag];
        if (!shadowView) {
            return;
        }
        
        // Check if this is a SmartCollectionItemShadowView
        if ([shadowView isKindOfClass:[SmartCollectionItemShadowView class]]) {
            SmartCollectionItemShadowView *itemShadowView = (SmartCollectionItemShadowView *)shadowView;
            // Set frame properties on shadow view
            // These will update Yoga layout to match native frame
                itemShadowView.frameLeft = frameLeft;
                itemShadowView.frameTop = frameTop;
                itemShadowView.frameWidth = frameWidth;
                itemShadowView.frameHeight = frameHeight;
            
                SCVLog(@"✅ Synced frame to shadow view for item %@: %@", reactTag, NSStringFromCGRect(frame));
            }
        }];
    });
}

#if SCV_LOG_FRAME || SCV_LOG_FLICKER
#pragma mark - Instrumentation: Flicker Diagnosis

- (void)trackFrameUpdateForIndex:(NSInteger)index frame:(CGRect)frame
{
    if (!SCV_LOG_FRAME) return;
    
    NSNumber *indexKey = @(index);
    NSMutableArray<NSNumber *> *timestamps = _frameUpdateTimestamps[indexKey];
    if (!timestamps) {
        timestamps = [NSMutableArray array];
        _frameUpdateTimestamps[indexKey] = timestamps;
    }
    
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    [timestamps addObject:@(now)];
    
    // Check for rapid frame updates (>10 in 1 second)
    if (timestamps.count > 10) {
        NSTimeInterval first = [timestamps[0] doubleValue];
        NSTimeInterval last = [timestamps.lastObject doubleValue];
        if (last - first < 1.0) {
            SCVFrameLog(@"Index %ld: %lu frame updates in %.2fs", (long)index, (unsigned long)timestamps.count, last - first);
        }
        [timestamps removeObjectAtIndex:0];
    }
    
    // Check for zero/negative frames
    if (frame.size.width <= 0 || frame.size.height <= 0 || frame.origin.x < 0 || frame.origin.y < 0) {
        SCVFlickerLog(@"Index %ld: Invalid frame %@", (long)index, NSStringFromCGRect(frame));
        }
}

- (void)trackContentSizeChange
{
    if (!SCV_LOG_FLICKER) return;
    
    if (!CGSizeEqualToSize(_lastContentSize, _contentSize)) {
        CGFloat widthDiff = fabs(_contentSize.width - _lastContentSize.width);
        CGFloat heightDiff = fabs(_contentSize.height - _lastContentSize.height);
        
        if (widthDiff > 1.0 || heightDiff > 1.0) {
            NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
            [_contentSizeChangeTimestamps addObject:@(now)];
            
            // Keep only last 10 changes
            if (_contentSizeChangeTimestamps.count > 10) {
                [_contentSizeChangeTimestamps removeObjectAtIndex:0];
}
            
            // Check frequency
            if (_contentSizeChangeTimestamps.count >= 5) {
                NSTimeInterval first = [_contentSizeChangeTimestamps[0] doubleValue];
                NSTimeInterval last = [_contentSizeChangeTimestamps.lastObject doubleValue];
                NSTimeInterval duration = last - first;
                if (duration < 1.0) {
                    SCVFlickerLog(@"ContentSize changed %lu times in %.2fs (width: %.1f→%.1f, height: %.1f→%.1f)",
                           (unsigned long)_contentSizeChangeTimestamps.count, duration,
                           _lastContentSize.width, _contentSize.width,
                           _lastContentSize.height, _contentSize.height);
                }
            }
        }
        _lastContentSize = _contentSize;
    }
}
#endif // SCV_LOG_FRAME || SCV_LOG_FLICKER

- (void)dealloc
{
    // Clean up timer to prevent leaks
    [self.updateVisibleItemsTimer invalidate];
    self.updateVisibleItemsTimer = nil;
}

@end
