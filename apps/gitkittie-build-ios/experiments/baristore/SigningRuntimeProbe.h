#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface SigningRuntimeProbe : NSObject
+ (NSString *)check:(NSURL *)ipa;
+ (NSString *)signInWithEmail:(NSString *)email
                      password:(NSString *)password
                stateDirectory:(NSURL *)stateDirectory
                     challenge:(NSString * _Nullable (^)(NSString *))challenge
    NS_SWIFT_NAME(signIn(email:password:stateDirectory:challenge:));
+ (NSString *)refreshAuthorization:(NSString *)authorization stateDirectory:(NSURL *)stateDirectory
    NS_SWIFT_NAME(refreshAuthorization(_:stateDirectory:));
+ (NSString *)pairingStatusInStateDirectory:(NSURL *)stateDirectory
    NS_SWIFT_NAME(pairingStatus(stateDirectory:));
+ (NSString *)pairDeviceInStateDirectory:(NSURL *)stateDirectory
                                    event:(NSString * _Nullable (^)(NSString *))event
    NS_SWIFT_NAME(pairDevice(stateDirectory:event:));
+ (NSString *)installProject:(NSURL *)ipa
              stateDirectory:(NSURL *)stateDirectory
               authorization:(NSString *)authorization
                       event:(NSString * _Nullable (^)(NSString *))event
    NS_SWIFT_NAME(installProject(_:stateDirectory:authorization:event:));
+ (NSString *)checkDeviceRoute:(NSURL *)ipa;
+ (NSString *)checkAppleConnection:(NSURL *)ipa;
@end

NS_ASSUME_NONNULL_END
