#import <React/RCTView.h>

@class SmartCollectionView; // Forward declaration for circular reference

NS_ASSUME_NONNULL_BEGIN

@interface SmartCollectionItem : RCTView

@property (nonatomic, assign) NSInteger index;
@property (nonatomic, strong, nullable) NSString *activationState; // "active" or "placeholder"
// Weak reference to the parent SmartCollectionView for the "reactSuperview" illusion
@property (nonatomic, weak, nullable) SmartCollectionView *smartCollectionViewReference;

// Layout completion tracking
@property (nonatomic, assign) BOOL hasNotifiedLayoutComplete;
@property (nonatomic, assign) CGSize lastNotifiedSize;

@end

NS_ASSUME_NONNULL_END

