#import "HorizontalListLayoutProvider.h"
#import "SmartCollectionViewLayoutCache.h"
#import "SmartCollectionViewLayoutSpec.h"
#import <QuartzCore/QuartzCore.h>
#import <React/RCTLog.h>

@implementation HorizontalListLayoutProvider

- (NSString *)layoutType {
    return @"horizontalList";
}

- (CGSize)contentSizeForItems:(NSArray<UIView *> *)items 
                    viewport:(CGSize)viewport
              scrollDirection:(BOOL)horizontal {
    
    if (items.count == 0) {
        return CGSizeZero;
    }
    
    // Calculate total width and max height for horizontal layout
    CGFloat totalWidth = 0;
    CGFloat maxHeight = 0;
    
    for (UIView *item in items) {
        // Force layout to get actual size
        [item setNeedsLayout];
        [item layoutIfNeeded];
        
        CGSize itemSize = item.frame.size;
        
        // If frame is zero, use estimated size
        if (itemSize.width == 0 || itemSize.height == 0) {
            itemSize = CGSizeMake(100, 80); // Default estimated size
        }
        
        totalWidth += itemSize.width;
        if (itemSize.height > maxHeight) {
            maxHeight = itemSize.height;
        }
        
        NSLog(@"HorizontalListLayoutProvider: Item size %@, totalWidth: %.2f, maxHeight: %.2f", 
              NSStringFromCGSize(itemSize), totalWidth, maxHeight);
    }
    
    CGSize contentSize = CGSizeMake(totalWidth, maxHeight);
    NSLog(@"HorizontalListLayoutProvider: Content size %@", NSStringFromCGSize(contentSize));
    
    return contentSize;
}

- (NSArray<NSValue *> *)layoutAttributesForElementsInRect:(CGRect)rect
                                                   items:(NSArray<UIView *> *)items
                                                viewport:(CGSize)viewport {
    
    NSMutableArray<NSValue *> *attributes = [NSMutableArray array];
    
    // Calculate cumulative positions for horizontal layout
    CGFloat currentX = 0;
    CGFloat maxHeight = 0;
    
    // First pass: calculate max height
    for (UIView *item in items) {
        [item setNeedsLayout];
        [item layoutIfNeeded];
        
        CGSize itemSize = item.frame.size;
        if (itemSize.width == 0 || itemSize.height == 0) {
            itemSize = CGSizeMake(100, 80);
        }
        
        if (itemSize.height > maxHeight) {
            maxHeight = itemSize.height;
        }
    }
    
    // Second pass: calculate frames and filter by rect
    for (NSInteger i = 0; i < items.count; i++) {
        UIView *item = items[i];
        [item setNeedsLayout];
        [item layoutIfNeeded];
        
        CGSize itemSize = item.frame.size;
        if (itemSize.width == 0 || itemSize.height == 0) {
            itemSize = CGSizeMake(100, 80);
        }
        
        CGRect frame = CGRectMake(currentX, 0, itemSize.width, maxHeight);
        
        // Check if this item intersects with the requested rect
        if (CGRectIntersectsRect(frame, rect)) {
            [attributes addObject:[NSValue valueWithCGRect:frame]];
            NSLog(@"HorizontalListLayoutProvider: Item %ld frame %@ intersects rect %@", 
                  (long)i, NSStringFromCGRect(frame), NSStringFromCGRect(rect));
        }
        
        currentX += itemSize.width;
    }
    
    NSLog(@"HorizontalListLayoutProvider: Found %ld items in rect %@", 
          (long)attributes.count, NSStringFromCGRect(rect));
    
    return [attributes copy];
}

- (CGRect)layoutAttributesForItemAtIndex:(NSInteger)index
                                    items:(NSArray<UIView *> *)items
                                 viewport:(CGSize)viewport {
    
    if (index < 0 || index >= items.count) {
        NSLog(@"HorizontalListLayoutProvider: Invalid index %ld for items count %ld", (long)index, (long)items.count);
        return CGRectZero;
    }
    
    NSLog(@"HorizontalListLayoutProvider: Calculating frame for item %ld, viewport: %@", 
          (long)index, NSStringFromCGSize(viewport));
    
    // Calculate cumulative positions for horizontal layout
    CGFloat currentX = 0;
    CGFloat maxHeight = 0;
    
    // First pass: calculate max height
    for (UIView *item in items) {
        [item setNeedsLayout];
        [item layoutIfNeeded];
        
        CGSize itemSize = item.frame.size;
        if (itemSize.width == 0 || itemSize.height == 0) {
            itemSize = CGSizeMake(100, 80);
        }
        
        if (itemSize.height > maxHeight) {
            maxHeight = itemSize.height;
        }
    }
    
    NSLog(@"HorizontalListLayoutProvider: Max height calculated: %.2f", maxHeight);
    
    // Second pass: find the specific item
    for (NSInteger i = 0; i <= index; i++) {
        UIView *item = items[i];
        [item setNeedsLayout];
        [item layoutIfNeeded];
        
        CGSize itemSize = item.frame.size;
        if (itemSize.width == 0 || itemSize.height == 0) {
            itemSize = CGSizeMake(100, 80);
        }
        
        if (i == index) {
            CGRect frame = CGRectMake(currentX, 0, itemSize.width, maxHeight);
            NSLog(@"HorizontalListLayoutProvider: Item %ld frame %@ (horizontal layout)", 
                  (long)index, NSStringFromCGRect(frame));
            return frame;
        }
        
        currentX += itemSize.width;
    }
    
    NSLog(@"HorizontalListLayoutProvider: Item %ld not found", (long)index);
    return CGRectZero;
}

#pragma mark - Incremental Layout Recompute (New API)

- (void)performLayoutRecomputeForBufferRange:(NSRange)bufferRange
                                  itemCount:(NSInteger)itemCount
                               sizeProvider:(SmartCollectionViewSizeProvider)sizeProvider
                                 layoutCache:(SmartCollectionViewLayoutCache *)layoutCache
                           cumulativeOffsets:(NSMutableArray<NSNumber *> *)cumulativeOffsets
                              estimatedSize:(CGSize)estimatedSize
                              currentHeight:(CGFloat)currentHeight
                                 isHorizontal:(BOOL)isHorizontal
{
    // Only handle horizontal layout
    if (!isHorizontal) {
        return;
    }
    
    NSInteger startIndex = bufferRange.location;
    NSInteger endIndex = NSMaxRange(bufferRange);
    
    // Clean up specs outside buffer range (beyond item count)
    NSArray<SmartCollectionViewLayoutSpec *> *allSpecs = [layoutCache allSpecs];
    for (SmartCollectionViewLayoutSpec *spec in allSpecs) {
        NSInteger index = spec.index;
        if (!NSLocationInRange(index, bufferRange) && index >= itemCount) {
            [layoutCache removeSpecForIndex:index];
        }
    }
    
    // Calculate max height from buffer range
    CGFloat maxFromBuffer = [self calculateMaxHeightForBufferRange:bufferRange
                                                          itemCount:itemCount
                                                       sizeProvider:sizeProvider
                                                      currentHeight:currentHeight
                                                      isHorizontal:isHorizontal];
    
    // Get starting offset from existing cumulative offsets
    CGFloat currentOffset = 0;
    if (startIndex > 0 && startIndex <= cumulativeOffsets.count) {
        currentOffset = [cumulativeOffsets[startIndex - 1] doubleValue];
    } else if (startIndex > 0 && cumulativeOffsets.count > 0) {
        // Estimate based on average item width
        CGFloat lastOffset = [cumulativeOffsets.lastObject doubleValue];
        CGFloat avgItemWidth = lastOffset / cumulativeOffsets.count;
        currentOffset = lastOffset + (avgItemWidth * (startIndex - cumulativeOffsets.count));
    }
    
    // Compute layout for items in buffer range
    for (NSInteger i = startIndex; i < endIndex && i < itemCount; i++) {
        CGSize itemSize = sizeProvider(i);
        
        // Check if spec already exists
        SmartCollectionViewLayoutSpec *existingSpec = [layoutCache specForIndex:i];
        
        if (existingSpec) {
            // REUSE existing spec - just update frame if size changed
            CGRect existingFrame = existingSpec.frame;
            BOOL needsUpdate = NO;
            
            if (!CGSizeEqualToSize(existingFrame.size, CGSizeMake(itemSize.width, maxFromBuffer))) {
                existingFrame.size.width = itemSize.width;
                existingFrame.size.height = maxFromBuffer;
                needsUpdate = YES;
            }
            
            if (fabs(existingFrame.origin.x - currentOffset) > 0.5) {
                existingFrame.origin.x = currentOffset;
                needsUpdate = YES;
            }
            
            if (needsUpdate) {
                existingSpec.frame = existingFrame;
                existingSpec.valid = YES;
                existingSpec.timestamp = CACurrentMediaTime();
            }
        } else {
            // Create NEW spec only if it doesn't exist
            CGRect frame = CGRectMake(currentOffset, 0, itemSize.width, maxFromBuffer);
            [layoutCache setFrame:frame forIndex:i];
        }
        
        currentOffset += itemSize.width;
        
        // Update cumulative offsets
        if (i < cumulativeOffsets.count) {
            cumulativeOffsets[i] = @(currentOffset);
        } else {
            // Extend array if needed
            while (cumulativeOffsets.count < i) {
                [cumulativeOffsets addObject:@(currentOffset)];
            }
            [cumulativeOffsets addObject:@(currentOffset)];
        }
    }
    
    // For items after buffer range, estimate cumulative offsets if needed
    if (endIndex < itemCount && cumulativeOffsets.count < itemCount) {
        CGFloat avgItemWidth = 0;
        if (endIndex > startIndex) {
            CGFloat startOffset = 0;
            if (startIndex > 0 && startIndex <= cumulativeOffsets.count) {
                startOffset = [cumulativeOffsets[startIndex - 1] doubleValue];
            }
            CGFloat bufferWidth = currentOffset - startOffset;
            avgItemWidth = bufferWidth / (endIndex - startIndex);
        } else {
            avgItemWidth = estimatedSize.width;
        }
        
        CGFloat estimatedOffset = currentOffset;
        for (NSInteger i = endIndex; i < itemCount; i++) {
            estimatedOffset += avgItemWidth;
            if (i >= cumulativeOffsets.count) {
                [cumulativeOffsets addObject:@(estimatedOffset)];
            }
        }
    }
}

- (CGFloat)calculateMaxHeightForBufferRange:(NSRange)bufferRange
                                  itemCount:(NSInteger)itemCount
                               sizeProvider:(SmartCollectionViewSizeProvider)sizeProvider
                              currentHeight:(CGFloat)currentHeight
                                 isHorizontal:(BOOL)isHorizontal
{
    // Only for horizontal layout
    if (!isHorizontal) {
        return currentHeight;
    }
    
    NSInteger startIndex = bufferRange.location;
    NSInteger endIndex = NSMaxRange(bufferRange);
    
    // Calculate max height from buffer range
    CGFloat maxFromBuffer = 0;
    for (NSInteger i = startIndex; i < endIndex && i < itemCount; i++) {
        CGSize itemSize = sizeProvider(i);
        if (itemSize.height > maxFromBuffer) {
            maxFromBuffer = itemSize.height;
        }
    }
    
    // Use max of current height vs new proposed height (ensures height never shrinks)
    CGFloat maxHeight = MAX(currentHeight, maxFromBuffer);
    
    return maxHeight;
}

- (CGSize)contentSizeFromCumulativeOffsets:(NSArray<NSNumber *> *)cumulativeOffsets
                                      height:(CGFloat)height
                                 itemCount:(NSInteger)itemCount
                              estimatedSize:(CGSize)estimatedSize
                                 isHorizontal:(BOOL)isHorizontal
{
    // Only for horizontal layout
    if (!isHorizontal) {
        return CGSizeZero;
    }
    
    CGFloat totalWidth = 0;
    if (itemCount <= cumulativeOffsets.count) {
        // We have exact offsets for all items
        totalWidth = [cumulativeOffsets[itemCount - 1] doubleValue];
    } else {
        // Use last known offset + estimate for remaining items
        if (cumulativeOffsets.count > 0) {
            CGFloat lastOffset = [cumulativeOffsets.lastObject doubleValue];
            CGFloat avgItemWidth = lastOffset / cumulativeOffsets.count;
            totalWidth = lastOffset + (avgItemWidth * (itemCount - cumulativeOffsets.count));
        } else {
            // Fallback: estimate based on estimated item size
            totalWidth = estimatedSize.width * itemCount;
        }
    }
    
    return CGSizeMake(totalWidth, height);
}

@end
