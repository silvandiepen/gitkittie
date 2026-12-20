#import <Foundation/Foundation.h>
#import "../Compiler/CompilerRunner.h"

NS_ASSUME_NONNULL_BEGIN

// One disposable process-wide runner. Call its public methods from the main queue.
@interface ProofRunner : NSObject
- (void)run:(NSString *)command
         in:(NSURL *)workspace
       home:(NSURL *)home
 acceptsInput:(BOOL)acceptsInput
     output:(void (^)(NSData *))output
 completion:(void (^)(int))completion;
- (void)run:(NSString *)command
         in:(NSURL *)workspace
       home:(NSURL *)home
 acceptsInput:(BOOL)acceptsInput
 initialInput:(NSData * _Nullable)initialInput
     output:(void (^)(NSData *))output
 completion:(void (^)(int))completion;
- (void)cancel;
- (void)send:(NSData *)data;
- (void)resizeColumns:(int)columns rows:(int)rows;
@end

NS_ASSUME_NONNULL_END
