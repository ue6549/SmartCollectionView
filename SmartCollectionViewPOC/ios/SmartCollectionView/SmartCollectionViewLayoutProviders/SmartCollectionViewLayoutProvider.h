#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@class SmartCollectionViewLayoutCache;
@class SmartCollectionViewLayoutSpec;

// Size provider block: given an index, return the item size
typedef CGSize (^SmartCollectionViewSizeProvider)(NSInteger index);

// Protocol for incremental layout recompute (used by SmartCollectionView)
@protocol SmartCollectionViewLayoutProvider <NSObject>

// Layout type identification
- (NSString *)layoutType;

// Incremental layout recompute - processes buffer range, updates layout cache and cumulative offsets
// This is the main method used by SmartCollectionView for efficient layout updates
- (void)performLayoutRecomputeForBufferRange:(NSRange)bufferRange
                                  itemCount:(NSInteger)itemCount
                               sizeProvider:(SmartCollectionViewSizeProvider)sizeProvider
                                 layoutCache:(SmartCollectionViewLayoutCache *)layoutCache
                           cumulativeOffsets:(NSMutableArray<NSNumber *> *)cumulativeOffsets
                              estimatedSize:(CGSize)estimatedSize
                              currentHeight:(CGFloat)currentHeight
                                 isHorizontal:(BOOL)isHorizontal;

// Calculate max height from buffer range (for horizontal layouts)
- (CGFloat)calculateMaxHeightForBufferRange:(NSRange)bufferRange
                                  itemCount:(NSInteger)itemCount
                               sizeProvider:(SmartCollectionViewSizeProvider)sizeProvider
                              currentHeight:(CGFloat)currentHeight
                                 isHorizontal:(BOOL)isHorizontal;

// Calculate content size from cumulative offsets and height
- (CGSize)contentSizeFromCumulativeOffsets:(NSArray<NSNumber *> *)cumulativeOffsets
                                      height:(CGFloat)height
                                 itemCount:(NSInteger)itemCount
                              estimatedSize:(CGSize)estimatedSize
                                 isHorizontal:(BOOL)isHorizontal;

// Legacy methods (for compatibility, may be deprecated)
- (CGSize)contentSizeForItems:(NSArray<UIView *> *)items 
                    viewport:(CGSize)viewport
              scrollDirection:(BOOL)horizontal;

- (NSArray<NSValue *> *)layoutAttributesForElementsInRect:(CGRect)rect
                                                   items:(NSArray<UIView *> *)items
                                                viewport:(CGSize)viewport;

- (CGRect)layoutAttributesForItemAtIndex:(NSInteger)index
                                    items:(NSArray<UIView *> *)items
                                 viewport:(CGSize)viewport;

@end

NS_ASSUME_NONNULL_END
