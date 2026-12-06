#import "ObjCCatch.h"
NSString * _Nullable MGTryObjC(NS_NOESCAPE void (^block)(void)) {
    @try { block(); return nil; }
    @catch (NSException *e) { return [NSString stringWithFormat:@"%@: %@", e.name, e.reason ?: @"?"]; }
}
