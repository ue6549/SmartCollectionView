#import <React/RCTView.h>

NS_ASSUME_NONNULL_BEGIN

@interface SmartCollectionItem : RCTView

@property (nonatomic, assign) NSInteger index;
@property (nonatomic, strong, nullable) NSString *activationState; // "active" or "placeholder"

@end

NS_ASSUME_NONNULL_END

