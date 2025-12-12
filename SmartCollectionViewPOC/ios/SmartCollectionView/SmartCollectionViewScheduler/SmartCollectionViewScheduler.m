#import "SmartCollectionViewScheduler.h"
#import "SmartCollectionView.h"
#import "SmartCollectionViewLayoutCache.h"
#import "SmartCollectionViewLayoutSpec.h"
#import "SmartCollectionViewVisibilityTracker.h"
#import "SmartCollectionViewMountController.h"
#import "SmartCollectionViewEventBus.h"
#import "SmartCollectionViewLogging.h"

// Demote-only hysteresis margin (in items). Set to 0 to disable.
static const NSInteger kHysteresisMarginItems = 2;

@interface SmartCollectionViewScheduler ()

@property (nonatomic, weak, readwrite) SmartCollectionView *owner;
@property (nonatomic, strong, readwrite) SmartCollectionViewLayoutCache *layoutCache;
@property (nonatomic, strong, readwrite) SmartCollectionViewVisibilityTracker *visibilityTracker;
@property (nonatomic, strong, readwrite) SmartCollectionViewMountController *mountController;
@property (nonatomic, strong, readwrite) SmartCollectionViewEventBus *eventBus;

@property (nonatomic, copy) NSArray<NSNumber *> *cumulativeOffsets;
@property (nonatomic, strong) NSSet<NSNumber *> *renderedIndices;
@property (nonatomic, strong) NSMutableSet<NSNumber *> *pendingRequestedIndices;
@property (nonatomic, assign) NSRange previousBufferRange; // Track buffer range changes for cleanup
@property (nonatomic, assign) NSRange previousOverscanRange; // Step 6: Track overscan range for demote logic
@property (nonatomic, strong) NSDictionary<NSNumber *, NSString *> *lastEmittedActivationMap; // Track last emitted activation map for change detection
@property (nonatomic, assign) NSInteger batchId; // Monotonic batch ID for ordering
@property (nonatomic, assign) NSInteger rangeSequenceId; // Monotonic sequence for range emissions
@property (nonatomic, copy) NSString *lastRangeReason; // Last emission reason for debugging/diagnostics

// Batch lifecycle tracking
@property (nonatomic, strong, readwrite) NSMutableSet<NSNumber *> *pendingBatchIndices; // Requested from JS, not yet laid out
@property (nonatomic, strong) NSMutableSet<NSNumber *> *mountedBatchIndices; // Wrapper attached and child mounted
@property (nonatomic, strong) NSMutableSet<NSNumber *> *laidOutBatchIndices; // layoutSubviews fired and size validated

// Phase 4: Throttling and visibleRange stabilization
@property (nonatomic, strong) CADisplayLink *requestThrottleLink; // Throttle requestItemsIfNeeded to frame rate
@property (nonatomic, assign) BOOL hasPendingRequest; // Flag to indicate pending request
@property (nonatomic, assign) NSRange cachedVisibleRange; // Cached visibleRange result
@property (nonatomic, assign) CGPoint cachedScrollOffset; // Scroll offset when visibleRange was cached
@property (nonatomic, assign) CGSize cachedViewportSize; // Viewport size when visibleRange was cached
@property (nonatomic, assign) BOOL visibleRangeCacheValid; // Whether cache is valid
// Note: visibleRangeScrollThreshold is declared in header, not redeclared here

// Priority 1: Cache derived ranges (gated on visibleRange changes)
@property (nonatomic, assign) NSRange cachedOverscanRange; // Cached overscanRange result
@property (nonatomic, assign) NSRange cachedBufferRange; // Cached bufferRange result
@property (nonatomic, assign) NSInteger cachedOverscanCount; // Track overscanCount when cached
@property (nonatomic, assign) CGFloat cachedShadowBufferMultiplier; // Track shadowBufferMultiplier when cached

@end

@interface SmartCollectionView (SchedulerAccess)
- (NSInteger)itemCount;
- (CGSize)sizeForItemAtIndex:(NSInteger)index;
- (BOOL)hasRenderedItemAtIndex:(NSInteger)index;
@end

@implementation SmartCollectionViewScheduler

- (instancetype)initWithOwner:(SmartCollectionView *)owner
                  layoutCache:(SmartCollectionViewLayoutCache *)layoutCache
           visibilityTracker:(SmartCollectionViewVisibilityTracker *)visibilityTracker
             mountController:(SmartCollectionViewMountController *)mountController
                    eventBus:(SmartCollectionViewEventBus *)eventBus
{
    NSParameterAssert(owner);
    NSParameterAssert(layoutCache);
    NSParameterAssert(visibilityTracker);
    NSParameterAssert(mountController);
    NSParameterAssert(eventBus);

    self = [super init];
    if (self) {
        _owner = owner;
        _layoutCache = layoutCache;
        _visibilityTracker = visibilityTracker;
        _mountController = mountController;
        _eventBus = eventBus;
        _cumulativeOffsets = @[];
        _renderedIndices = [NSSet set];
        _pendingRequestedIndices = [NSMutableSet set];
        _initialNumToRender = 10;
        _maxToRenderPerBatch = 10;
        _overscanCount = 5;
        _overscanLength = 0;
        _shadowBufferMultiplier = 2.0; // Default: request 2x the mount range
        _horizontal = YES;
        _scrollOffset = CGPointZero;
        _scrollVelocity = CGPointZero;
        _viewportSize = CGSizeZero;
        _totalItemCount = 0;
        _previousBufferRange = NSMakeRange(0, 0); // Initialize to empty range
        _previousOverscanRange = NSMakeRange(0, 0); // Step 6: Initialize to empty range
        _lastEmittedActivationMap = nil; // Initialize to nil
        _batchId = 0; // Initialize batch ID counter
        _rangeSequenceId = 0; // Initialize range sequence counter
        _lastRangeReason = @"init";
        
        // Initialize batch tracking sets
        _pendingBatchIndices = [NSMutableSet set];
        _mountedBatchIndices = [NSMutableSet set];
        _laidOutBatchIndices = [NSMutableSet set];
        
        // Phase 4: Initialize throttling and caching
        _hasPendingRequest = NO;
        _cachedVisibleRange = NSMakeRange(0, 0);
        _cachedScrollOffset = CGPointZero;
        _cachedViewportSize = CGSizeZero;
        _visibleRangeCacheValid = NO;
        _visibleRangeScrollThreshold = 20.0; // 20px threshold for cache invalidation (configurable via prop)
        
        // Priority 1: Initialize derived range caches
        _cachedOverscanRange = NSMakeRange(0, 0);
        _cachedBufferRange = NSMakeRange(0, 0);
        _cachedOverscanCount = 0;
        _cachedShadowBufferMultiplier = 0.0;
    }
    return self;
}

- (void)dealloc
{
    // Phase 4: Cleanup CADisplayLink
    [self.requestThrottleLink invalidate];
    self.requestThrottleLink = nil;
}

- (void)updateCumulativeOffsets:(NSArray<NSNumber *> *)offsets
{
    NSArray<NSNumber *> *oldOffsets = self.cumulativeOffsets;
    self.cumulativeOffsets = offsets ?: @[];
    
    // Log when cumulative offsets change
    BOOL offsetsChanged = ![oldOffsets isEqualToArray:self.cumulativeOffsets];
    if (offsetsChanged) {
        SCVVisibleRangeLog(@"🔄 updateCumulativeOffsets: count=%lu -> %lu, invalidating visibleRange cache", 
                          (unsigned long)oldOffsets.count, (unsigned long)self.cumulativeOffsets.count);
        if (self.cumulativeOffsets.count > 0 && self.cumulativeOffsets.count <= 10) {
            SCVVisibleRangeLog(@"   First few offsets: %@", 
                              [self.cumulativeOffsets subarrayWithRange:NSMakeRange(0, MIN(5, self.cumulativeOffsets.count))]);
        }
    }
    
    // Phase 4: Invalidate visibleRange cache when cumulative offsets change
    self.visibleRangeCacheValid = NO;
    // Priority 1: Invalidate derived range caches too (gated on visibleRange)
    self.cachedOverscanRange = NSMakeRange(0, 0);
    self.cachedBufferRange = NSMakeRange(0, 0);
}

- (void)updateCumulativeOffsetsWithoutInvalidation:(NSArray<NSNumber *> *)offsets
{
    // Priority 2: Update cumulative offsets without invalidating visibleRange cache
    // This is used for incremental updates during batch completion
    NSArray<NSNumber *> *oldOffsets = self.cumulativeOffsets;
    self.cumulativeOffsets = offsets ?: @[];
    
    // Log when cumulative offsets change (but don't invalidate cache)
    BOOL offsetsChanged = ![oldOffsets isEqualToArray:self.cumulativeOffsets];
    if (offsetsChanged) {
        SCVVisibleRangeLog(@"🔄 updateCumulativeOffsetsWithoutInvalidation: count=%lu -> %lu (cache preserved)", 
                          (unsigned long)oldOffsets.count, (unsigned long)self.cumulativeOffsets.count);
    }
    // Note: We intentionally do NOT invalidate visibleRangeCacheValid here
    // This allows incremental updates to preserve cache stability
}

- (void)updateRenderedIndices:(NSSet<NSNumber *> *)renderedIndices
{
    self.renderedIndices = renderedIndices ?: [NSSet set];
    // Clear from pending any indices that are now rendered
    if (renderedIndices.count > 0) {
        for (NSNumber *idx in renderedIndices) {
            [self.pendingRequestedIndices removeObject:idx];
        }
    }
}

- (void)notifyLayoutRecomputed
{
    SCVVisibleRangeLog(@"🔄 notifyLayoutRecomputed: invalidating visibleRange cache (layout changed)");
    
    // Phase 4: Invalidate visibleRange cache when layout recomputes
    // Layout changes can affect item positions, so cache needs to be invalidated
    self.visibleRangeCacheValid = NO;
    // Priority 1: Invalidate derived range caches too (gated on visibleRange)
    self.cachedOverscanRange = NSMakeRange(0, 0);
    self.cachedBufferRange = NSMakeRange(0, 0);
}

- (NSRange)visibleRange
{
    NSInteger itemCount = [self.owner itemCount];
    if (itemCount <= 0) {
        SCVMemoryLog(@"visibleRange: itemCount is 0, returning empty range");
        return NSMakeRange(0, 0);
    }

    BOOL horizontal = self.isHorizontal;
    CGFloat viewportLength = horizontal ? self.viewportSize.width : self.viewportSize.height;
    if (viewportLength <= 0) {
        // When viewport is unknown, use initialNumToRender directly (no multipliers)
        // Once viewport becomes known, this will recalculate properly
        NSInteger length = self.initialNumToRender > 0 ? self.initialNumToRender : 5;
        length = MIN(length, itemCount);
        NSRange fallbackRange = NSMakeRange(0, length);
        SCVMemoryLog(@"visibleRange: viewportLength is 0, using initialNumToRender=%ld directly (no multipliers)", 
                     (long)length);
        return fallbackRange;
    }

    // Phase 4: Stabilize visibleRange - cache result and only recalculate on significant scroll changes
    CGFloat startOffset = horizontal ? self.scrollOffset.x : self.scrollOffset.y;
    CGFloat cachedOffset = horizontal ? self.cachedScrollOffset.x : self.cachedScrollOffset.y;
    CGFloat scrollDelta = fabs(startOffset - cachedOffset);
    
    // Check if cache is valid (scroll hasn't changed significantly AND viewport size hasn't changed)
    BOOL viewportSizeChanged = !CGSizeEqualToSize(self.viewportSize, self.cachedViewportSize);
    if (self.visibleRangeCacheValid && scrollDelta < self.visibleRangeScrollThreshold && !viewportSizeChanged) {
        // Cache hit - return cached range
        SCVMemoryLog(@"✅ visibleRange cache HIT: scrollDelta=%.1f (threshold=%.1f), returning cached=%@", 
                     scrollDelta, self.visibleRangeScrollThreshold, NSStringFromRange(self.cachedVisibleRange));
        return self.cachedVisibleRange;
    }
    
    // Cache miss - log why
    SCVMemoryLog(@"❌ visibleRange cache MISS: scrollDelta=%.1f (threshold=%.1f), valid=%@, viewportChanged=%@, recalculating...", 
                 scrollDelta, self.visibleRangeScrollThreshold, 
                 self.visibleRangeCacheValid ? @"YES" : @"NO",
                 viewportSizeChanged ? @"YES" : @"NO");
    
    SCVVisibleRangeLog(@"📐 visibleRange CALCULATION START: scrollOffset=%.1f, viewportLength=%.1f, itemCount=%ld, cumulativeOffsets.count=%lu", 
                      startOffset, viewportLength, (long)itemCount, (unsigned long)self.cumulativeOffsets.count);
    
    // Cache miss or invalid - recalculate
    CGFloat endOffset = startOffset + viewportLength;
    SCVVisibleRangeLog(@"   Viewport boundaries: startOffset=%.1f, endOffset=%.1f", startOffset, endOffset);

    // Guard against overscroll (negative offsets)
    // During overscroll at the start edge, return a safe range to prevent layout issues
    // Note: Overscroll at the end edge is handled by the caller (scrollViewDidScroll)
    if (startOffset < 0) {
        // Overscrolling at the start edge - return first few items
        NSInteger length = MIN(self.initialNumToRender, itemCount);
        return NSMakeRange(0, length);
    }

    NSInteger startIndex = 0;
    NSInteger endIndex = itemCount;

    // Binary search for start index using cumulative offsets if available
    if (self.cumulativeOffsets.count == itemCount) {
        SCVVisibleRangeLog(@"   Using CUMULATIVE OFFSETS for calculation");
        
        NSInteger left = 0;
        NSInteger right = itemCount - 1;
        while (left <= right) {
            NSInteger mid = (left + right) / 2;
            CGFloat offset = [self.cumulativeOffsets[mid] doubleValue];
            if (offset < startOffset) {
                left = mid + 1;
            } else {
                right = mid - 1;
            }
        }
        startIndex = MAX(0, MIN(left, itemCount - 1));

        // Search for end index (first item whose start >= endOffset)
        left = startIndex;
        right = itemCount - 1;
        while (left <= right) {
            NSInteger mid = (left + right) / 2;
            CGFloat offset = [self.cumulativeOffsets[mid] doubleValue];
            if (offset < endOffset) {
                left = mid + 1;
            } else {
                right = mid - 1;
            }
        }
        endIndex = MAX(startIndex, MIN(left, itemCount));

        SCVVisibleRangeLog(@"   Initial range from binary search: [%ld, %ld)", (long)startIndex, (long)endIndex - 1);

        // Ensure items actually intersect viewport
        if (endIndex > startIndex) {
            NSInteger intersectLeft = startIndex;
            NSInteger intersectRight = endIndex - 1;
            NSInteger lastIntersectingIndex = startIndex - 1;
            NSInteger estimatedCount = 0;
            NSInteger actualCount = 0;
            while (intersectLeft <= intersectRight) {
                NSInteger mid = (intersectLeft + intersectRight) / 2;
                CGFloat itemStart = [self.cumulativeOffsets[mid] doubleValue];
                CGSize itemSize = [self.owner sizeForItemAtIndex:mid];
                // Check if size is estimated (compare with defaultItemSize)
                CGSize estimatedSize = self.owner.defaultItemSize;
                BOOL isEstimated = CGSizeEqualToSize(itemSize, estimatedSize);
                if (isEstimated) {
                    estimatedCount++;
                } else {
                    actualCount++;
                }
                CGFloat itemEnd = itemStart + (horizontal ? itemSize.width : itemSize.height);
                if (itemEnd > startOffset) {
                    lastIntersectingIndex = mid;
                    intersectLeft = mid + 1;
                } else {
                    intersectRight = mid - 1;
                }
            }
            SCVVisibleRangeLog(@"   Intersection check: estimated sizes=%ld, actual sizes=%ld", (long)estimatedCount, (long)actualCount);
            if (lastIntersectingIndex >= startIndex) {
                endIndex = lastIntersectingIndex + 1;
            } else {
                endIndex = startIndex;
            }
        }
    } else {
        SCVVisibleRangeLog(@"   Using LAYOUT CACHE for calculation (cumulativeOffsets.count=%lu != itemCount=%ld)", 
                          (unsigned long)self.cumulativeOffsets.count, (long)itemCount);
        
        // Fallback: linear scan using layout cache if cumulative offsets are not available
        // CRITICAL FIX: If layout cache is also empty (initial mount), use small initial range
        // This prevents returning {0, itemCount} which causes all items to be rendered
        BOOL hasLayoutData = NO;
        for (NSInteger i = 0; i < MIN(10, itemCount); i++) {
            SmartCollectionViewLayoutSpec *spec = [self.layoutCache specForIndex:i];
            if (spec && !CGRectEqualToRect(spec.frame, CGRectZero)) {
                hasLayoutData = YES;
                break;
            }
        }
        
        if (!hasLayoutData) {
            // No layout data available yet - use small initial range
            NSInteger initialLength = self.initialNumToRender > 0 ? self.initialNumToRender : MIN(10, itemCount);
            NSRange fallbackRange = NSMakeRange(0, initialLength);
            SCVMemoryLog(@"visibleRange: No cumulativeOffsets or layout cache, using initial fallback range=%@", 
                         NSStringFromRange(fallbackRange));
            SCVVisibleRangeLog(@"   FALLBACK: No layout data, returning initial range=%@", NSStringFromRange(fallbackRange));
            return fallbackRange;
        }
        
        // Layout cache has data - use it to find visible range
        NSInteger firstCandidate = 0;
        NSInteger lastCandidate = itemCount - 1;
        for (NSInteger i = 0; i < itemCount; i++) {
            SmartCollectionViewLayoutSpec *spec = [self.layoutCache specForIndex:i];
            CGRect frame = spec ? spec.frame : CGRectZero;
            CGFloat itemStart = horizontal ? CGRectGetMinX(frame) : CGRectGetMinY(frame);
            CGFloat itemEnd = horizontal ? CGRectGetMaxX(frame) : CGRectGetMaxY(frame);
            if (itemEnd > startOffset) {
                firstCandidate = i;
                break;
            }
        }
        for (NSInteger i = firstCandidate; i < itemCount; i++) {
            SmartCollectionViewLayoutSpec *spec = [self.layoutCache specForIndex:i];
            CGRect frame = spec ? spec.frame : CGRectZero;
            CGFloat itemStart = horizontal ? CGRectGetMinX(frame) : CGRectGetMinY(frame);
            if (itemStart >= endOffset) {
                lastCandidate = MAX(firstCandidate, i - 1);
                break;
            }
        }
        startIndex = firstCandidate;
        endIndex = MIN(itemCount, lastCandidate + 1);
        
        SCVVisibleRangeLog(@"   Layout cache scan result: [%ld, %ld]", (long)startIndex, (long)endIndex - 1);
    }

    if (startIndex >= endIndex) {
        startIndex = MAX(0, MIN(startIndex, itemCount - 1));
        endIndex = startIndex;
    }

    // Safe-range guard: avoid catastrophic fallback to head while scrolled
    CGFloat defaultStep = self.isHorizontal ? self.owner.defaultItemSize.width : self.owner.defaultItemSize.height;
    CGFloat guardThreshold = MAX(defaultStep * 2.0, 50.0); // align with Gemini3 proposal
    BOOL suspiciousHeadRange = (startIndex == 0 && endIndex <= MAX(self.initialNumToRender, 10));
    if (suspiciousHeadRange && startOffset > guardThreshold && self.cachedVisibleRange.length > 0) {
        SCVVisibleRangeLog(@"⚠️ visibleRange guard: computed head range [%ld,%ld) while scrolled (offset=%.1f). Using cached=%@", 
                           (long)startIndex, (long)endIndex, startOffset, NSStringFromRange(self.cachedVisibleRange));
        return self.cachedVisibleRange;
    }

    // Phase 4: Cache the result
    NSRange result = NSMakeRange(startIndex, endIndex - startIndex);
    
    // Priority 1: Check if visibleRange actually changed BEFORE updating cache
    // This is critical: we need to compare with the OLD cachedVisibleRange, not the new one
    NSRange oldCachedVisibleRange = self.cachedVisibleRange; // Capture old value before updating
    BOOL visibleRangeChanged = !NSEqualRanges(result, oldCachedVisibleRange);
    
    SCVVisibleRangeLog(@"📊 visibleRange RESULT: [%ld, %ld] (length=%ld)", 
                      (long)result.location, (long)NSMaxRange(result) - 1, (long)result.length);
    if (visibleRangeChanged) {
        SCVVisibleRangeLog(@"   ⚠️ CHANGED from previous: %@ -> %@", 
                          NSStringFromRange(oldCachedVisibleRange), NSStringFromRange(result));
    } else {
        SCVVisibleRangeLog(@"   ✓ UNCHANGED from previous: %@", NSStringFromRange(result));
    }
    
    // Log sample sizes for items in the range to see if estimated vs actual
    if (result.length > 0 && result.length <= 20) {
        CGSize estimatedSize = self.owner.defaultItemSize;
        NSMutableString *sizeInfo = [NSMutableString stringWithString:@"   Size sample: "];
        NSInteger sampleCount = MIN(5, result.length);
        for (NSInteger i = 0; i < sampleCount; i++) {
            NSInteger idx = result.location + i;
            CGSize itemSize = [self.owner sizeForItemAtIndex:idx];
            BOOL isEstimated = CGSizeEqualToSize(itemSize, estimatedSize);
            CGFloat sizeValue = horizontal ? itemSize.width : itemSize.height;
            [sizeInfo appendFormat:@"[%ld:%.1f%@] ", (long)idx, sizeValue, isEstimated ? @"(est)" : @"(act)"];
        }
        SCVVisibleRangeLog(@"%@", sizeInfo);
    }
    
    // Update cache
    self.cachedVisibleRange = result;
    self.cachedScrollOffset = self.scrollOffset;
    self.cachedViewportSize = self.viewportSize;
    self.visibleRangeCacheValid = YES;
    
    // Priority 1: If visibleRange changed, invalidate derived caches so they recalculate
    // This ensures rangeToMount knows visibleRange changed and recalculates overscanRange
    if (visibleRangeChanged) {
        SCVMemoryLog(@"🔄 visibleRange CHANGED: %@ -> %@, invalidating derived caches (overscanRange=%@, bufferRange=%@)", 
                     NSStringFromRange(oldCachedVisibleRange), NSStringFromRange(result),
                     NSStringFromRange(self.cachedOverscanRange), NSStringFromRange(self.cachedBufferRange));
        self.cachedOverscanRange = NSMakeRange(0, 0);
        self.cachedBufferRange = NSMakeRange(0, 0);
    } else {
        SCVMemoryLog(@"➡️ visibleRange UNCHANGED: %@ (cache hit, keeping derived caches)", 
                     NSStringFromRange(result));
    }
    
    return result;
}

- (NSRange)rangeToMount
{
    NSRange visibleRange = [self visibleRange];
    NSInteger itemCount = [self.owner itemCount];
    if (visibleRange.length == 0 || itemCount == 0) {
        SCVMemoryLog(@"rangeToMount: visibleRange or itemCount is 0, returning empty range");
        return NSMakeRange(0, 0);
    }

    // Priority 1: Gate on visibleRange - only recalculate if visibleRange changed
    // If visibleRange is cached (cache hit), return cached overscanRange
    // Also check if overscanCount hasn't changed (tuning prop)
    BOOL visibleRangeMatches = NSEqualRanges(visibleRange, self.cachedVisibleRange);
    BOOL overscanCountMatches = (self.overscanCount == self.cachedOverscanCount);
    BOOL hasCachedOverscan = (self.cachedOverscanRange.length > 0);
    
    if (self.visibleRangeCacheValid && visibleRangeMatches && overscanCountMatches && hasCachedOverscan) {
        // Cache hit - visibleRange unchanged, return cached overscanRange
        SCVMemoryLog(@"✅ rangeToMount cache HIT: overscanRange=%@ (visibleRange=%@ unchanged, overscanCount=%ld)", 
                     NSStringFromRange(self.cachedOverscanRange), NSStringFromRange(visibleRange), (long)self.overscanCount);
        return self.cachedOverscanRange;
    }
    
    // Cache miss - log why
    SCVMemoryLog(@"❌ rangeToMount cache MISS: visibleRange=%@, cachedVisibleRange=%@, valid=%@, visibleMatch=%@, overscanMatch=%@, hasCached=%@, recalculating...", 
                 NSStringFromRange(visibleRange), NSStringFromRange(self.cachedVisibleRange),
                 self.visibleRangeCacheValid ? @"YES" : @"NO",
                 visibleRangeMatches ? @"YES" : @"NO",
                 overscanCountMatches ? @"YES" : @"NO",
                 hasCachedOverscan ? @"YES" : @"NO");

    // Check if viewport is known - if not, return visibleRange as-is (no overscan)
    BOOL horizontal = self.isHorizontal;
    CGFloat viewportLength = horizontal ? self.viewportSize.width : self.viewportSize.height;
    if (viewportLength <= 0) {
        // Viewport unknown: return visibleRange directly (already limited to initialNumToRender)
        SCVMemoryLog(@"rangeToMount: viewport unknown, returning visibleRange=%@ directly (no overscan)", 
                     NSStringFromRange(visibleRange));
        // Don't cache this case - viewport will become known later
        return visibleRange;
    }

    // Cache miss - recalculate
    // Viewport is known: apply overscan buffer
    NSInteger bufferCount = self.overscanCount;
    if (self.overscanLength > 0) {
        CGFloat averageItemLength = self.isHorizontal ? self.owner.defaultItemSize.width : self.owner.defaultItemSize.height;
        if (averageItemLength > 0) {
            NSInteger computed = (NSInteger)(self.overscanLength * viewportLength / averageItemLength);
            bufferCount = MAX(bufferCount, MIN(computed, 100));
            SCVMemoryLog(@"rangeToMount: overscanLength calculation - viewportLength=%.2f, averageItemLength=%.2f, computed=%ld, bufferCount=%ld", 
                         viewportLength, averageItemLength, (long)computed, (long)bufferCount);
        }
    }

    NSInteger start = (NSInteger)visibleRange.location - bufferCount;
    NSInteger end = NSMaxRange(visibleRange) + bufferCount;
    start = MAX(0, start);
    end = MIN(itemCount, end);

    if (start > end) {
        start = visibleRange.location;
        end = NSMaxRange(visibleRange);
    }
    
    NSRange mountRange = NSMakeRange(start, end - start);
    
    // Priority 1: Update cache (only when visibleRange changed or overscanCount changed)
    NSRange oldOverscanRange = self.cachedOverscanRange;
    self.cachedOverscanRange = mountRange;
    self.cachedOverscanCount = self.overscanCount;
    
    SCVMemoryLog(@"❌ rangeToMount RECALCULATED: overscanRange %@ -> %@ (visibleRange=%@, overscanCount=%ld)", 
                 NSStringFromRange(oldOverscanRange), NSStringFromRange(mountRange), 
                 NSStringFromRange(visibleRange), (long)self.overscanCount);

    return mountRange;
}

- (NSRange)rangeToRequest
{
    // Request range is larger than mount range (shadow buffer)
    // This allows JS to render more items than we mount, reducing mount latency
    NSRange mountRange = [self rangeToMount];
    NSInteger itemCount = [self.owner itemCount];
    
    if (mountRange.length == 0 || itemCount == 0) {
        SCVMemoryLog(@"rangeToRequest: mountRange or itemCount is 0, returning empty range");
        return NSMakeRange(0, 0);
    }
    
    // Priority 1: Gate on overscanRange - only recalculate if overscanRange changed
    // If overscanRange is unchanged (from rangeToMount cache hit), return cached bufferRange
    // Also check if shadowBufferMultiplier hasn't changed (tuning prop)
    BOOL overscanRangeMatches = NSEqualRanges(mountRange, self.cachedOverscanRange);
    BOOL multiplierMatches = (self.shadowBufferMultiplier == self.cachedShadowBufferMultiplier);
    BOOL hasCachedBuffer = (self.cachedBufferRange.length > 0);
    
    if (overscanRangeMatches && multiplierMatches && hasCachedBuffer) {
        // Cache hit - overscanRange unchanged, return cached bufferRange
        SCVMemoryLog(@"✅ rangeToRequest cache HIT: bufferRange=%@ (overscanRange=%@ unchanged, multiplier=%.2f)", 
                     NSStringFromRange(self.cachedBufferRange), NSStringFromRange(mountRange), self.shadowBufferMultiplier);
        return self.cachedBufferRange;
    }
    
    // Cache miss - log why
    SCVMemoryLog(@"❌ rangeToRequest cache MISS: overscanRange=%@, cachedOverscanRange=%@, overscanMatch=%@, multiplierMatch=%@, hasCached=%@, recalculating...", 
                 NSStringFromRange(mountRange), NSStringFromRange(self.cachedOverscanRange),
                 overscanRangeMatches ? @"YES" : @"NO",
                 multiplierMatches ? @"YES" : @"NO",
                 hasCachedBuffer ? @"YES" : @"NO");
    
    // Check if viewport is known - if not, return mountRange as-is (no shadow buffer)
    BOOL horizontal = self.isHorizontal;
    CGFloat viewportLength = horizontal ? self.viewportSize.width : self.viewportSize.height;
    if (viewportLength <= 0) {
        // Viewport unknown: return mountRange directly (already limited to initialNumToRender)
        SCVMemoryLog(@"rangeToRequest: viewport unknown, returning mountRange=%@ directly (no shadow buffer)", 
                     NSStringFromRange(mountRange));
        // Don't cache this case - viewport will become known later
        return mountRange;
    }
    
    // Cache miss - recalculate
    // Viewport is known: apply shadow buffer multiplier
    NSInteger bufferExtension = (NSInteger)(mountRange.length * (self.shadowBufferMultiplier - 1.0));
    NSInteger start = MAX(0, (NSInteger)mountRange.location - bufferExtension);
    NSInteger end = MIN(itemCount, NSMaxRange(mountRange) + bufferExtension);
    
    if (start > end) {
        start = mountRange.location;
        end = NSMaxRange(mountRange);
    }
    
    NSRange bufferRange = NSMakeRange(start, end - start);
    
    // Priority 1: Update cache (only when overscanRange changed or shadowBufferMultiplier changed)
    NSRange oldBufferRange = self.cachedBufferRange;
    self.cachedBufferRange = bufferRange;
    self.cachedShadowBufferMultiplier = self.shadowBufferMultiplier;
    
    SCVMemoryLog(@"❌ rangeToRequest RECALCULATED: bufferRange %@ -> %@ (overscanRange=%@, multiplier=%.2f)", 
                 NSStringFromRange(oldBufferRange), NSStringFromRange(bufferRange), 
                 NSStringFromRange(mountRange), self.shadowBufferMultiplier);
    
    return bufferRange;
}

// Phase 4: Throttled version - called from CADisplayLink
- (void)requestItemsIfNeededThrottled
{
    if (!self.hasPendingRequest) {
        return;
    }
    
    self.hasPendingRequest = NO;
    [self requestItemsIfNeededInternal];
}

- (void)requestItemsIfNeeded
{
    // Phase 4: Throttle to frame rate using CADisplayLink
    if (!self.requestThrottleLink) {
        self.requestThrottleLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(requestItemsIfNeededThrottled)];
        self.requestThrottleLink.preferredFramesPerSecond = 60;
        [self.requestThrottleLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
    }
    
    // Mark that we have a pending request
    self.hasPendingRequest = YES;
}

- (void)requestItemsIfNeededInternal
{
    if (self.totalItemCount <= 0) {
        SCVMemoryLog(@"requestItemsIfNeededInternal: totalItemCount is 0, returning");
        return;
    }

    NSRange visibleRange = [self visibleRange];
    SCVMemoryLog(@"requestItemsIfNeededInternal: visibleRange=%@, totalItemCount=%ld, viewportSize=%@, scrollOffset=%@, cumulativeOffsets.count=%lu", 
                 NSStringFromRange(visibleRange), (long)self.totalItemCount, 
                 NSStringFromCGSize(self.viewportSize), NSStringFromCGPoint(self.scrollOffset),
                 (unsigned long)self.cumulativeOffsets.count);
    
    // On initial mount, visibleRange might be empty (no content size yet)
    // Use initialNumToRender directly when viewport is unknown (no multipliers)
    BOOL viewportKnown = (self.viewportSize.width > 0 || self.viewportSize.height > 0);
    if (visibleRange.length == 0) {
        NSInteger initialCount = self.initialNumToRender > 0 ? self.initialNumToRender : 10;
        NSInteger endIndex = MIN(initialCount, self.totalItemCount);
        SCVMemoryLog(@"requestItemsIfNeeded: visibleRange empty, viewportKnown=%@, using initialCount=%ld directly (no multipliers)", 
                     viewportKnown ? @"YES" : @"NO", (long)initialCount);
        if (endIndex > 0) {
            visibleRange = NSMakeRange(0, endIndex);
        } else {
            SCVMemoryLog(@"requestItemsIfNeeded: endIndex is 0, returning");
            return; // Still can't determine range
        }
    }

    // Compute ranges
    // When viewport is known, ranges will be calculated with proper multipliers
    // When viewport is unknown, visibleRange already uses initialNumToRender directly
    NSRange overscanRange = [self rangeToMount]; // overscan = mount range
    NSRange bufferRange = [self rangeToRequest]; // buffer = request range (overscan + shadow buffer)
    
    // If viewport just became known, we need to recalculate with proper multipliers
    // This happens automatically because visibleRange will now be calculated from viewport
    // and rangeToMount/rangeToRequest will apply multipliers correctly
    
    SCVMemoryLog(@"requestItemsIfNeeded: overscanRange=%@, bufferRange=%@, previousBufferRange=%@", 
                 NSStringFromRange(overscanRange), NSStringFromRange(bufferRange), 
                 NSStringFromRange(_previousBufferRange));
    
    // PERFORMANCE: Combine both loops into one pass to reduce iterations
    // Build activation map AND find needed indices in a single pass
    NSMutableDictionary<NSNumber *, NSString *> *activationMap = [NSMutableDictionary dictionary];
    NSMutableArray<NSNumber *> *needed = [NSMutableArray array];
    NSInteger bufferUpperBound = MIN(self.totalItemCount, NSMaxRange(bufferRange));
    
    // Sticky activation with demote-only hysteresis:
    // Active if: visible OR in overscan OR (in margin AND was previously active)
    NSInteger overscanStart = overscanRange.location;
    NSInteger overscanEnd = NSMaxRange(overscanRange) - 1;
    NSInteger marginStart = MAX(0, overscanStart - kHysteresisMarginItems);
    NSInteger marginEnd = MIN(self.totalItemCount - 1, overscanEnd + kHysteresisMarginItems);
    
    for (NSInteger i = bufferRange.location; i < bufferUpperBound; i++) {
        NSNumber *num = @(i);
        NSString *oldState = _lastEmittedActivationMap[num];
        BOOL wasActive = [oldState isEqualToString:@"active"];
        
        BOOL isVisible = NSLocationInRange(i, visibleRange);
        BOOL inOverscan = NSLocationInRange(i, overscanRange);
        BOOL inMargin = (kHysteresisMarginItems > 0) &&
                        ((i >= marginStart && i < overscanStart) ||
                         (i > overscanEnd && i <= marginEnd));
        
        BOOL targetActive = NO;
        if (isVisible || inOverscan) {
            targetActive = YES; // safety + promotion
        } else if (inMargin && wasActive) {
            targetActive = YES; // sticky hysteresis
            SCVFlickerLog(@"🧲 Hysteresis: index %ld kept active (in margin [%ld-%ld] or [%ld-%ld])", 
                          (long)i, (long)marginStart, (long)overscanStart - 1, 
                          (long)overscanEnd + 1, (long)marginEnd);
        }
        
        activationMap[num] = targetActive ? @"active" : @"placeholder";
        
        // Check if this index needs to be requested (not yet rendered)
        BOOL notRendered = ![self.renderedIndices containsObject:num] && ![self.owner hasRenderedItemAtIndex:i];
        // Check both pending sets (old system uses pendingRequestedIndices, new uses pendingBatchIndices)
        BOOL notPending = ![self.pendingRequestedIndices containsObject:num] && ![self.pendingBatchIndices containsObject:num];
        if (notRendered && notPending) {
            [needed addObject:num];
        }
    }

    // Batch limit for requested indices
    if (self.maxToRenderPerBatch > 0 && needed.count > self.maxToRenderPerBatch) {
        NSInteger originalCount = needed.count;
        needed = [[needed subarrayWithRange:NSMakeRange(0, self.maxToRenderPerBatch)] mutableCopy];
        SCVMemoryLog(@"requestItemsIfNeeded: Batch limit applied - requested %ld of %ld needed indices (remaining will be requested in next batch)", 
                     (long)needed.count, (long)originalCount);
    }
    
    SCVMemoryLog(@"requestItemsIfNeeded: activationMap.count=%lu, needed.count=%lu (after batching), renderedIndices.count=%lu", 
                 (unsigned long)activationMap.count, (unsigned long)needed.count, 
                 (unsigned long)self.renderedIndices.count);
    
    // IMPORTANT: activationMap should include ALL indices in buffer range, not just requested ones
    // This ensures JS knows the activation state of all items in the buffer window
    
    // Instrumentation: Check if activationMap includes all overscan indices
    if (SCV_LOG_FLICKER) {
        NSMutableSet<NSNumber *> *missingOverscan = [NSMutableSet set];
        for (NSInteger i = overscanRange.location; i < NSMaxRange(overscanRange); i++) {
            NSNumber *num = @(i);
            if (!activationMap[num]) {
                [missingOverscan addObject:num];
            }
        }
        if (missingOverscan.count > 0) {
            SCVFlickerLog(@"Batch omits %lu overscan indices: %@", (unsigned long)missingOverscan.count, missingOverscan);
        }
    }

    // Emit onUpdateIndices (new primary event)
    // Always emit if we have a buffer range, even if no new indices are needed
    // This ensures JS gets the full activation map for the current buffer window
    if (bufferRange.length > 0) {
        // Step 6: Clear Pruning Semantics - Separate demote vs remove logic
        // Demote: items that exit overscan but stay in buffer (activation='placeholder', wrapper stays, layout cache preserved)
        // Remove: items that exit buffer completely (unmount wrapper, clear layout cache)
        if (_previousBufferRange.length > 0) {
            NSMutableArray<NSNumber *> *indicesToDemote = [NSMutableArray array];
            NSMutableArray<NSNumber *> *indicesToRemove = [NSMutableArray array];
            
            NSInteger prevStart = _previousBufferRange.location;
            NSInteger prevEnd = NSMaxRange(_previousBufferRange);
            NSInteger currStart = bufferRange.location;
            NSInteger currEnd = NSMaxRange(bufferRange);
            NSInteger prevOverscanStart = _previousOverscanRange.location;
            NSInteger prevOverscanEnd = NSMaxRange(_previousOverscanRange);
            
            // Check all indices that were in the previous buffer range
            for (NSInteger i = prevStart; i < prevEnd; i++) {
                if (i < 0 || i >= self.totalItemCount) {
                    continue;
                }
                
                BOOL wasInPreviousBuffer = (i >= prevStart && i < prevEnd);
                BOOL isInCurrentBuffer = (i >= currStart && i < currEnd);
                BOOL wasInPreviousOverscan = (i >= prevOverscanStart && i < prevOverscanEnd);
                BOOL isInCurrentOverscan = NSLocationInRange(i, overscanRange);
                
                if (wasInPreviousBuffer) {
                    if (!isInCurrentBuffer) {
                        // Exited buffer completely → remove (unmount wrapper, clear cache)
                    [indicesToRemove addObject:@(i)];
                    } else if (wasInPreviousOverscan && !isInCurrentOverscan) {
                        // Exited overscan but still in buffer → demote (preserve layout cache, wrapper stays)
                        // Note: Activation state change ('active' → 'placeholder') is handled by JS via activationMapDelta
                        // This native call ensures layout metadata is preserved for content size calculation
                        [indicesToDemote addObject:@(i)];
                    }
                }
            }
            
            // Demote items that exited overscan but stay in buffer
            if (indicesToDemote.count > 0) {
                SCVMemoryLog(@"requestItemsIfNeeded: Demoting %lu items (exited overscan, still in buffer): %@", 
                             (unsigned long)indicesToDemote.count, indicesToDemote);
                for (NSNumber *idx in indicesToDemote) {
                    [self.owner demoteItemAtIndex:[idx integerValue]];
                }
            }
            
            // Remove items that exited buffer completely
            if (indicesToRemove.count > 0) {
                SCVMemoryLog(@"requestItemsIfNeeded: Removing %lu items that left buffer: %@", 
                             (unsigned long)indicesToRemove.count, indicesToRemove);
                for (NSNumber *idx in indicesToRemove) {
                    [self.owner removeItemOutsideBuffer:[idx integerValue]];
                }
            }
        }
        
        // Phase 1: Emission Gating - emit only when something material changed
        BOOL overscanRangeChanged = !NSEqualRanges(overscanRange, _previousOverscanRange);
        BOOL visibleItemsChanging = NO;
        if (_lastEmittedActivationMap) {
            for (NSInteger i = visibleRange.location; i < NSMaxRange(visibleRange); i++) {
                NSNumber *idxNum = @(i);
                NSString *oldState = _lastEmittedActivationMap[idxNum];
                NSString *newState = activationMap[idxNum];
                if (newState && (!oldState || ![newState isEqualToString:oldState])) {
                    visibleItemsChanging = YES;
                    break;
                }
            }
        } else {
            // First emission - ensure we emit to seed JS
            visibleItemsChanging = YES;
        }
        
        BOOL shouldEmit = overscanRangeChanged || visibleItemsChanging || needed.count > 0;
        
        NSMutableArray<NSString *> *reasonParts = [NSMutableArray array];
        if (overscanRangeChanged) [reasonParts addObject:@"overscanChanged"];
        if (visibleItemsChanging) [reasonParts addObject:@"visibleDelta"];
        if (needed.count > 0) [reasonParts addObject:@"request"];
        if (reasonParts.count == 0) [reasonParts addObject:@"noop"];
        NSString *reasonCode = [reasonParts componentsJoinedByString:@","];
        self.lastRangeReason = reasonCode;
        
        SCVMemoryLog(@"📡 Emission decision: overscanChanged=%@, visibleItemsChanging=%@, needed.count=%lu, reason=%@, prevOverscan=%@, newOverscan=%@", 
                     overscanRangeChanged ? @"YES" : @"NO",
                     visibleItemsChanging ? @"YES" : @"NO",
                     (unsigned long)needed.count,
                     reasonCode,
                     NSStringFromRange(_previousOverscanRange), NSStringFromRange(overscanRange));
        
        if (shouldEmit) {
            // Calculate activationMapDelta (only changed indices)
            NSMutableDictionary<NSNumber *, NSString *> *activationMapDelta = [NSMutableDictionary dictionary];
            
            if (_lastEmittedActivationMap) {
                // Find indices that changed
                NSMutableSet<NSNumber *> *allIndices = [NSMutableSet set];
                [allIndices addObjectsFromArray:activationMap.allKeys];
                [allIndices addObjectsFromArray:_lastEmittedActivationMap.allKeys];
                
                for (NSNumber *idx in allIndices) {
                    NSString *newValue = activationMap[idx];
                    NSString *oldValue = _lastEmittedActivationMap[idx];
                    
                    // Include if value changed or is new (oldValue is nil for new indices)
                    if (oldValue == nil || ![newValue isEqualToString:oldValue]) {
                        activationMapDelta[idx] = newValue;
                }
            }
            } else {
                // First emission - all indices are "new"
                [activationMapDelta addEntriesFromDictionary:activationMap];
        }
        
            // Increment batch ID (monotonic)
            _batchId++;
            _rangeSequenceId++;
            NSInteger sequenceId = _rangeSequenceId;
            
            // Track pending batch indices (items requested from JS)
            for (NSNumber *idx in needed) {
                [self.pendingBatchIndices addObject:idx];
            }
            
            SCVMemoryLog(@"requestItemsIfNeeded: Emitting delta-based onUpdateIndices - bufferRange=%@, overscanRange=%@ (changed: %@), delta.count=%lu, needed.count=%lu, batchId=%ld, seqId=%ld, reason=%@", 
                         NSStringFromRange(bufferRange), NSStringFromRange(overscanRange),
                         overscanRangeChanged ? @"YES" : @"NO",
                         (unsigned long)activationMapDelta.count, (unsigned long)needed.count, (long)_batchId, (long)sequenceId, reasonCode);
            
            // Emit delta-based event (Step 3)
            [self.eventBus emitUpdateIndices:needed 
                          activationMapDelta:activationMapDelta 
                                 bufferRange:bufferRange 
                               overscanRange:overscanRange 
                                     batchId:_batchId
                                  sequenceId:sequenceId
                                  reasonCode:reasonCode
                                scrollOffset:self.scrollOffset
                                viewportSize:self.viewportSize
                              scrollVelocity:self.scrollVelocity
                                visibleRange:visibleRange];
            
            // Step 6: Update previous ranges and activation map for next comparison
            _previousBufferRange = bufferRange;
            _previousOverscanRange = overscanRange;
            _lastEmittedActivationMap = [activationMap copy];
        } else {
            SCVMemoryLog(@"requestItemsIfNeeded: Skipping emit - overscanRange unchanged (bufferRange=%@, overscanRange=%@, needed.count=0)", 
                         NSStringFromRange(bufferRange), NSStringFromRange(overscanRange));
        }
    } else if (_previousBufferRange.length > 0) {
        // Buffer range became empty - clean up all previous items
        NSInteger prevStart = _previousBufferRange.location;
        NSInteger prevEnd = NSMaxRange(_previousBufferRange);
        for (NSInteger i = prevStart; i < prevEnd; i++) {
            if (i >= 0 && i < self.totalItemCount) {
                [self.owner removeItemOutsideBuffer:i];
            }
        }
        _previousBufferRange = NSMakeRange(0, 0);
        _previousOverscanRange = NSMakeRange(0, 0); // Step 6: Reset overscan range too
    }
}

- (void)noteItemsRequested:(NSArray<NSNumber *> *)indices
{
    for (NSNumber *n in indices) {
        [self.pendingRequestedIndices addObject:n];
    }
}

#pragma mark - Batch Lifecycle Tracking

- (void)markItemLayoutComplete:(NSInteger)index
{
    NSNumber *indexNum = @(index);
    
    // Track that this item's layout is complete
    [self.laidOutBatchIndices addObject:indexNum];
    
    SCVLog(@"✅ Item %ld layout complete (pending: %lu, laidOut: %lu)", 
           (long)index, (unsigned long)self.pendingBatchIndices.count, 
           (unsigned long)self.laidOutBatchIndices.count);
    
    // Check if current batch is complete
    [self checkBatchCompletion];
}

- (void)checkBatchCompletion
{
    // Batch is complete when all pending items are laid out
    // Check if all pendingBatchIndices are in laidOutBatchIndices
    BOOL allLaidOut = YES;
    for (NSNumber *index in self.pendingBatchIndices) {
        if (![self.laidOutBatchIndices containsObject:index]) {
            allLaidOut = NO;
            break;
        }
    }
    
    if (allLaidOut && self.pendingBatchIndices.count > 0) {
        SCVLog(@"🎯 Batch complete! Pending: %lu, LaidOut: %lu", 
               (unsigned long)self.pendingBatchIndices.count, 
               (unsigned long)self.laidOutBatchIndices.count);
        
        // Call batch completion handler
        [self onBatchComplete];
    }
}

- (void)onBatchComplete
{
    // Priority 2: Decouple layout updates from range recompute
    // Use incremental updates instead of full recompute to preserve cache stability
    
    // 1. Capture old content size before updates
    CGSize oldContentSize = self.owner.contentSize;
    
    // 2. Update cumulative offsets incrementally (preserves visibleRange cache)
    // Pass laid out indices to the incremental update method
    [self.owner updateCumulativeOffsetsIncrementallyForIndices:[self.laidOutBatchIndices copy]];
    
    // 3. Update content size from updated cumulative offsets
    [self.owner updateContentSize];
    
    // 4. Check if content size changed significantly (>20% or >100px threshold)
    CGSize newContentSize = self.owner.contentSize;
    
    CGFloat sizeDelta = self.isHorizontal ? 
        fabs(newContentSize.width - oldContentSize.width) : 
        fabs(newContentSize.height - oldContentSize.height);
    
    CGFloat sizeThreshold = self.isHorizontal ? 
        MAX(oldContentSize.width * 0.2, 100.0) : 
        MAX(oldContentSize.height * 0.2, 100.0);
    
    BOOL significantChange = (sizeDelta > sizeThreshold || CGSizeEqualToSize(oldContentSize, CGSizeZero));
    
    if (significantChange) {
        // Significant change - invalidate cache and recompute ranges
        SCVLog(@"⚠️  Batch complete: Significant content size change (delta=%.1f, threshold=%.1f), invalidating cache", 
               sizeDelta, sizeThreshold);
        self.visibleRangeCacheValid = NO;
        self.cachedOverscanRange = NSMakeRange(0, 0);
        self.cachedBufferRange = NSMakeRange(0, 0);
        
        // Trigger full recompute for significant changes
        [self.owner recomputeLayout];
    } else {
        // Minor change - cache preserved, no recompute needed
        SCVLog(@"✅ Batch complete: Minor content size change (delta=%.1f, threshold=%.1f), cache preserved", 
               sizeDelta, sizeThreshold);
    }
    
    // 5. Clear completed batch
    NSArray<NSNumber *> *completedIndices = [self.pendingBatchIndices allObjects];
    [self.pendingBatchIndices removeAllObjects];
    [self.mountedBatchIndices removeAllObjects];
    [self.laidOutBatchIndices removeAllObjects];
    
    SCVLog(@"🧹 Batch cleared: %lu items completed", (unsigned long)completedIndices.count);
    
    // 6. Request next batch if needed (Step 4: Pipelining - don't wait)
    dispatch_async(dispatch_get_main_queue(), ^{
        [self requestNextBatchIfNeeded];
    });
}

- (void)markItemMounted:(NSInteger)index
{
    NSNumber *indexNum = @(index);
    
    // Track that this item is mounted (for batch tracking)
    if ([self.pendingBatchIndices containsObject:indexNum]) {
        [self.mountedBatchIndices addObject:indexNum];
        SCVLog(@"📌 Item %ld mounted (pending: %lu, mounted: %lu)", 
               (long)index, (unsigned long)self.pendingBatchIndices.count,
               (unsigned long)self.mountedBatchIndices.count);
    }
}

- (BOOL)isItemPending:(NSInteger)index
{
    return [self.pendingBatchIndices containsObject:@(index)];
}

#pragma mark - Step 4: Pipelined Batch Requests

- (void)requestNextBatchIfNeeded
{
    // Check if there are more indices in the bufferRange that need to be requested
    NSRange bufferRange = [self rangeToRequest];
    if (bufferRange.length == 0) {
        return; // No buffer range, nothing to request
    }
    
    // Find indices in bufferRange that are not yet rendered and not pending
    NSMutableArray<NSNumber *> *needed = [NSMutableArray array];
    NSInteger bufferUpperBound = MIN(self.totalItemCount, NSMaxRange(bufferRange));
    
    for (NSInteger i = bufferRange.location; i < bufferUpperBound; i++) {
        NSNumber *num = @(i);
        
        // Check if this index needs to be requested (not yet rendered)
        BOOL notRendered = ![self.renderedIndices containsObject:num] && ![self.owner hasRenderedItemAtIndex:i];
        // Check both pending sets
        BOOL notPending = ![self.pendingRequestedIndices containsObject:num] && ![self.pendingBatchIndices containsObject:num];
        
        if (notRendered && notPending) {
            [needed addObject:num];
        }
    }
    
    // If there are needed indices, request them (this will apply batch limit if needed)
    if (needed.count > 0) {
        SCVMemoryLog(@"requestNextBatchIfNeeded: Found %lu additional indices to request in bufferRange %@", 
                     (unsigned long)needed.count, NSStringFromRange(bufferRange));
        // Call requestItemsIfNeeded which will handle batching and emission
        [self requestItemsIfNeeded];
    } else {
        SCVMemoryLog(@"requestNextBatchIfNeeded: No additional indices needed in bufferRange %@", 
                     NSStringFromRange(bufferRange));
    }
}

- (void)handleScrollDuringBatch
{
    // Step 4: Smart merge when scroll happens during batch
    // Recompute ranges based on new scroll position
    NSRange newBufferRange = [self rangeToRequest];
    NSRange newOverscanRange = [self rangeToMount];
    
    // Cancel pending indices that are now outside the new buffer range
    NSMutableArray<NSNumber *> *indicesToCancel = [NSMutableArray array];
    for (NSNumber *indexNum in self.pendingBatchIndices) {
        NSInteger index = [indexNum integerValue];
        if (!NSLocationInRange(index, newBufferRange)) {
            [indicesToCancel addObject:indexNum];
        }
    }
    
    // Remove canceled indices from pending batch
    for (NSNumber *indexNum in indicesToCancel) {
        [self.pendingBatchIndices removeObject:indexNum];
        [self.pendingRequestedIndices removeObject:indexNum];
    }
    
    if (indicesToCancel.count > 0) {
        SCVMemoryLog(@"handleScrollDuringBatch: Canceled %lu pending indices outside new bufferRange %@", 
                     (unsigned long)indicesToCancel.count, NSStringFromRange(newBufferRange));
    }
    
    // Keep indices that are still in the new buffer range (they're still needed)
    // Request new indices that are in the new buffer range but not yet pending
    // This is handled by requestItemsIfNeeded which will check pendingBatchIndices
    [self requestItemsIfNeeded];
}

@end

