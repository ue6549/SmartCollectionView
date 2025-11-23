#import "SmartCollectionViewScheduler.h"
#import "SmartCollectionView.h"
#import "SmartCollectionViewLayoutCache.h"
#import "SmartCollectionViewLayoutSpec.h"
#import "SmartCollectionViewVisibilityTracker.h"
#import "SmartCollectionViewMountController.h"
#import "SmartCollectionViewEventBus.h"
#import "SmartCollectionViewLogging.h"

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
@property (nonatomic, strong) NSDictionary<NSNumber *, NSString *> *lastEmittedActivationMap; // Track last emitted activation map for change detection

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
        _viewportSize = CGSizeZero;
        _totalItemCount = 0;
        _previousBufferRange = NSMakeRange(0, 0); // Initialize to empty range
        _lastEmittedActivationMap = nil; // Initialize to nil
    }
    return self;
}

- (void)updateCumulativeOffsets:(NSArray<NSNumber *> *)offsets
{
    self.cumulativeOffsets = offsets ?: @[];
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
    // Placeholder for future scheduler logic (eviction, diffing, etc.)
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

    CGFloat startOffset = horizontal ? self.scrollOffset.x : self.scrollOffset.y;
    CGFloat endOffset = startOffset + viewportLength;

    NSInteger startIndex = 0;
    NSInteger endIndex = itemCount;

    // Binary search for start index using cumulative offsets if available
    if (self.cumulativeOffsets.count == itemCount) {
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

        // Ensure items actually intersect viewport
        if (endIndex > startIndex) {
            NSInteger intersectLeft = startIndex;
            NSInteger intersectRight = endIndex - 1;
            NSInteger lastIntersectingIndex = startIndex - 1;
            while (intersectLeft <= intersectRight) {
                NSInteger mid = (intersectLeft + intersectRight) / 2;
                CGFloat itemStart = [self.cumulativeOffsets[mid] doubleValue];
                CGSize itemSize = [self.owner sizeForItemAtIndex:mid];
                CGFloat itemEnd = itemStart + (horizontal ? itemSize.width : itemSize.height);
                if (itemEnd > startOffset) {
                    lastIntersectingIndex = mid;
                    intersectLeft = mid + 1;
                } else {
                    intersectRight = mid - 1;
                }
            }
            if (lastIntersectingIndex >= startIndex) {
                endIndex = lastIntersectingIndex + 1;
            } else {
                endIndex = startIndex;
            }
        }
    } else {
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
    }

    if (startIndex >= endIndex) {
        startIndex = MAX(0, MIN(startIndex, itemCount - 1));
        endIndex = startIndex;
    }

    return NSMakeRange(startIndex, endIndex - startIndex);
}

- (NSRange)rangeToMount
{
    NSRange visibleRange = [self visibleRange];
    NSInteger itemCount = [self.owner itemCount];
    if (visibleRange.length == 0 || itemCount == 0) {
        SCVMemoryLog(@"rangeToMount: visibleRange or itemCount is 0, returning empty range");
        return NSMakeRange(0, 0);
    }

    // Check if viewport is known - if not, return visibleRange as-is (no overscan)
    BOOL horizontal = self.isHorizontal;
    CGFloat viewportLength = horizontal ? self.viewportSize.width : self.viewportSize.height;
    if (viewportLength <= 0) {
        // Viewport unknown: return visibleRange directly (already limited to initialNumToRender)
        SCVMemoryLog(@"rangeToMount: viewport unknown, returning visibleRange=%@ directly (no overscan)", 
                     NSStringFromRange(visibleRange));
        return visibleRange;
    }

    // Viewport is known: apply overscan buffer
    NSInteger bufferCount = self.overscanCount;
    if (self.overscanLength > 0) {
        CGFloat averageItemLength = self.isHorizontal ? self.owner.estimatedItemSize.width : self.owner.estimatedItemSize.height;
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
    SCVMemoryLog(@"rangeToMount: visibleRange=%@, bufferCount=%ld, mountRange=%@ (viewport known)", 
                 NSStringFromRange(visibleRange), (long)bufferCount, NSStringFromRange(mountRange));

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
    
    // Check if viewport is known - if not, return mountRange as-is (no shadow buffer)
    BOOL horizontal = self.isHorizontal;
    CGFloat viewportLength = horizontal ? self.viewportSize.width : self.viewportSize.height;
    if (viewportLength <= 0) {
        // Viewport unknown: return mountRange directly (already limited to initialNumToRender)
        SCVMemoryLog(@"rangeToRequest: viewport unknown, returning mountRange=%@ directly (no shadow buffer)", 
                     NSStringFromRange(mountRange));
        return mountRange;
    }
    
    // Viewport is known: apply shadow buffer multiplier
    NSInteger bufferExtension = (NSInteger)(mountRange.length * (self.shadowBufferMultiplier - 1.0));
    NSInteger start = MAX(0, (NSInteger)mountRange.location - bufferExtension);
    NSInteger end = MIN(itemCount, NSMaxRange(mountRange) + bufferExtension);
    
    if (start > end) {
        start = mountRange.location;
        end = NSMaxRange(mountRange);
    }
    
    NSRange bufferRange = NSMakeRange(start, end - start);
    SCVMemoryLog(@"rangeToRequest: mountRange=%@, shadowBufferMultiplier=%.2f, bufferExtension=%ld, bufferRange=%@, itemCount=%ld (viewport known)", 
                 NSStringFromRange(mountRange), self.shadowBufferMultiplier, (long)bufferExtension, 
                 NSStringFromRange(bufferRange), (long)itemCount);
    
    return bufferRange;
}

- (void)requestItemsIfNeeded
{
    if (self.totalItemCount <= 0) {
        SCVMemoryLog(@"requestItemsIfNeeded: totalItemCount is 0, returning");
        return;
    }

    NSRange visibleRange = [self visibleRange];
    SCVMemoryLog(@"requestItemsIfNeeded: visibleRange=%@, totalItemCount=%ld, viewportSize=%@, scrollOffset=%@, cumulativeOffsets.count=%lu", 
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
    
    for (NSInteger i = bufferRange.location; i < bufferUpperBound; i++) {
        NSNumber *num = @(i);
        
        // Determine activation state based on whether index is in overscan
        if (NSLocationInRange(i, overscanRange)) {
            activationMap[num] = @"active";
        } else {
            activationMap[num] = @"placeholder";
        }
        
        // Check if this index needs to be requested (not yet rendered)
        BOOL notRendered = ![self.renderedIndices containsObject:num] && ![self.owner hasRenderedItemAtIndex:i];
        BOOL notPending = ![self.pendingRequestedIndices containsObject:num];
        if (notRendered && notPending) {
            [needed addObject:num];
        }
    }

    // Batch limit for requested indices
    if (self.maxToRenderPerBatch > 0 && needed.count > self.maxToRenderPerBatch) {
        needed = [[needed subarrayWithRange:NSMakeRange(0, self.maxToRenderPerBatch)] mutableCopy];
    }
    
    SCVMemoryLog(@"requestItemsIfNeeded: activationMap.count=%lu, needed.count=%lu (after batching), renderedIndices.count=%lu", 
                 (unsigned long)activationMap.count, (unsigned long)needed.count, 
                 (unsigned long)self.renderedIndices.count);
    
    // IMPORTANT: activationMap should include ALL indices in buffer range, not just requested ones
    // This ensures JS knows the activation state of all items in the buffer window

    // Emit onUpdateIndices (new primary event)
    // Always emit if we have a buffer range, even if no new indices are needed
    // This ensures JS gets the full activation map for the current buffer window
    if (bufferRange.length > 0) {
        // MEMORY LEAK FIX: Clean up items that left the buffer range
        // This ensures SmartCollectionItem views are properly unmounted
        if (_previousBufferRange.length > 0) {
            // Find indices that left the buffer range
            NSInteger prevStart = _previousBufferRange.location;
            NSInteger prevEnd = NSMaxRange(_previousBufferRange);
            NSInteger currStart = bufferRange.location;
            NSInteger currEnd = NSMaxRange(bufferRange);
            
            NSMutableArray<NSNumber *> *indicesToRemove = [NSMutableArray array];
            
            // Check indices before current range
            for (NSInteger i = prevStart; i < MIN(prevEnd, currStart); i++) {
                if (i >= 0 && i < self.totalItemCount) {
                    [indicesToRemove addObject:@(i)];
                }
            }
            
            // Check indices after current range
            for (NSInteger i = MAX(prevStart, currEnd); i < prevEnd; i++) {
                if (i >= 0 && i < self.totalItemCount) {
                    [indicesToRemove addObject:@(i)];
                }
            }
            
            if (indicesToRemove.count > 0) {
                SCVMemoryLog(@"requestItemsIfNeeded: Removing %lu items that left buffer: %@", 
                             (unsigned long)indicesToRemove.count, indicesToRemove);
                for (NSNumber *idx in indicesToRemove) {
                    [self.owner removeItemOutsideBuffer:[idx integerValue]];
                }
            }
        }
        
        // Change detection: Only emit if bufferRange or activationMap changed
        BOOL bufferRangeChanged = !NSEqualRanges(bufferRange, _previousBufferRange);
        BOOL activationMapChanged = NO;
        
        if (!bufferRangeChanged && _lastEmittedActivationMap) {
            // Compare activation maps
            if (activationMap.count != _lastEmittedActivationMap.count) {
                activationMapChanged = YES;
            } else {
                // Check if any values changed
                for (NSNumber *key in activationMap) {
                    NSString *newValue = activationMap[key];
                    NSString *oldValue = _lastEmittedActivationMap[key];
                    if (![newValue isEqualToString:oldValue]) {
                        activationMapChanged = YES;
                        break;
                    }
                }
            }
        } else if (!_lastEmittedActivationMap) {
            // First emission
            activationMapChanged = YES;
        }
        
        // Only emit if something changed or we have new indices to request
        BOOL shouldEmit = bufferRangeChanged || activationMapChanged || needed.count > 0;
        
        if (shouldEmit) {
            // Update previous buffer range and activation map for next comparison
            _previousBufferRange = bufferRange;
            _lastEmittedActivationMap = [activationMap copy];
            
            SCVMemoryLog(@"requestItemsIfNeeded: Emitting onUpdateIndices - bufferRange=%@, activationMap.count=%lu, needed.count=%lu (changed: bufferRange=%@, activationMap=%@)", 
                         NSStringFromRange(bufferRange), (unsigned long)activationMap.count, (unsigned long)needed.count,
                         bufferRangeChanged ? @"YES" : @"NO", activationMapChanged ? @"YES" : @"NO");
            
            [self.eventBus emitUpdateIndices:needed 
                               activationMap:activationMap 
                                  bufferRange:bufferRange];
        } else {
            SCVMemoryLog(@"requestItemsIfNeeded: Skipping emit - no changes (bufferRange=%@, activationMap unchanged, needed.count=0)", 
                         NSStringFromRange(bufferRange));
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
    }
    
    // Also emit onRequestItems for backward compatibility
    if (needed.count > 0) {
        [self.eventBus emitRequestItems:needed];
        // Mark as pending
        for (NSNumber *n in needed) {
            [self.pendingRequestedIndices addObject:n];
        }
    }
}

- (void)noteItemsRequested:(NSArray<NSNumber *> *)indices
{
    for (NSNumber *n in indices) {
        [self.pendingRequestedIndices addObject:n];
    }
}

@end

