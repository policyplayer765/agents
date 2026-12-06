// 20261026-devchange: run a block and turn an Objective-C NSException into a returned reason
// (Swift do/catch cannot catch NSException, e.g. AVAudioNode installTap "format mismatch").
#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN
NSString * _Nullable MGTryObjC(NS_NOESCAPE void (^block)(void));
NS_ASSUME_NONNULL_END
