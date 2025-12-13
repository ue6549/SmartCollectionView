#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

@class SmartCollectionView;
@class SmartCollectionViewLayoutCache;
@class SmartCollectionViewVisibilityTracker;
@class SmartCollectionViewMountController;
@class SmartCollectionViewEventBus;

NS_ASSUME_NONNULL_BEGIN

@interface SmartCollectionViewScheduler : NSObject

@property (nonatomic, weak, readonly) SmartCollectionView *owner;
@property (nonatomic, strong, readonly) SmartCollectionViewLayoutCache *layoutCache;
@property (nonatomic, strong, readonly) SmartCollectionViewVisibilityTracker *visibilityTracker;
@property (nonatomic, strong, readonly) SmartCollectionViewMountController *mountController;
@property (nonatomic, strong, readonly) SmartCollectionViewEventBus *eventBus;

@property (nonatomic, assign) NSInteger initialNumToRender;
@property (nonatomic, assign) NSInteger maxToRenderPerBatch;
@property (nonatomic, assign) NSInteger overscanCount;
@property (nonatomic, assign) CGFloat overscanLength;
@property (nonatomic, assign) CGFloat shadowBufferMultiplier; // Multiplier for request range beyond mount range (default: 2.0)
@property (nonatomic, assign) NSInteger hysteresisMargin; // Demote-only hysteresis margin in items (default: 5)
@property (nonatomic, assign, getter=isHorizontal) BOOL horizontal;

@property (nonatomic, assign) CGPoint scrollOffset;
@property (nonatomic, assign) CGPoint scrollVelocity; // Last observed scroll velocity (for instrumentation)
@property (nonatomic, assign) CGSize viewportSize;
@property (nonatomic, assign) NSInteger totalItemCount;
@property (nonatomic, assign) CGFloat visibleRangeScrollThreshold; // Threshold for invalidating visibleRange cache (default: 20px)

- (instancetype)initWithOwner:(SmartCollectionView *)owner
                  layoutCache:(SmartCollectionViewLayoutCache *)layoutCache
           visibilityTracker:(SmartCollectionViewVisibilityTracker *)visibilityTracker
             mountController:(SmartCollectionViewMountController *)mountController
                    eventBus:(SmartCollectionViewEventBus *)eventBus NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

- (void)updateCumulativeOffsets:(NSArray<NSNumber *> *)offsets;
- (void)updateCumulativeOffsetsWithoutInvalidation:(NSArray<NSNumber *> *)offsets; // Priority 2: Update offsets without invalidating visibleRange cache
- (void)updateRenderedIndices:(NSSet<NSNumber *> *)renderedIndices;
- (void)notifyLayoutRecomputed;

- (NSRange)visibleRange;
- (NSRange)rangeToMount;
- (NSRange)rangeToRequest; // Larger range for requesting items (shadow buffer)
- (void)requestItemsIfNeeded;
// Optional: allow owner to inform scheduler that certain indices were requested (to dedupe)
- (void)noteItemsRequested:(NSArray<NSNumber *> *)indices;

// Batch lifecycle tracking
@property (nonatomic, strong, readonly) NSMutableSet<NSNumber *> *pendingBatchIndices; // Read-only access for checking if batch is in progress
- (void)markItemLayoutComplete:(NSInteger)index;
- (void)markItemMounted:(NSInteger)index; // Called when item is mounted in view hierarchy
- (BOOL)isItemPending:(NSInteger)index; // Check if item is in pending batch

// Step 4: Pipelined batch requests
- (void)requestNextBatchIfNeeded; // Request next batch after current batch completes
- (void)handleScrollDuringBatch; // Smart merge when scroll happens during batch

@end

NS_ASSUME_NONNULL_END
