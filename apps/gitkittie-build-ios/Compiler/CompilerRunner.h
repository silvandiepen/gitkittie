#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface CompilerRunner : NSObject
+ (NSInteger)invoke:(NSString *)symbol
          arguments:(NSArray<NSString *> *)arguments
        diagnostics:(NSURL *)diagnostics;
@end

NS_ASSUME_NONNULL_END
