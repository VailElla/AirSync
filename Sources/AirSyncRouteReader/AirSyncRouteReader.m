#import "AirSyncRouteReader.h"
#import <AVFoundation/AVFoundation.h>

static id ReadObject(id receiver, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    if (!receiver || ![receiver respondsToSelector:selector]) return nil;
    NSMethodSignature *signature = [receiver methodSignatureForSelector:selector];
    if (!signature || signature.numberOfArguments != 2 || signature.methodReturnType[0] != '@') return nil;
    id (*getter)(id, SEL) = (void *)[receiver methodForSelector:selector];
    return getter(receiver, selector);
}

NSArray<NSString *> *ASCurrentSystemAudioReceiverIDs(void) {
    // Optional, read-only SPI. Never use the per-app, predicted or discovered
    // device lists as evidence of the selected *system* audio receiver.
    @try {
        (void)[AVPlayer class];
        id context = ReadObject(NSClassFromString(@"AVOutputContext"), @"sharedSystemAudioContext");
        id devices = ReadObject(context, @"outputDevices");
        if (![devices isKindOfClass:NSArray.class] || ![devices count]) return nil;
        NSMutableArray<NSString *> *ids = [NSMutableArray array];
        for (id device in devices) {
            id value = ReadObject(device, @"deviceID");
            [ids addObject:[value isKindOfClass:NSString.class] ? value : @""];
        }
        return [ids copy];
    } @catch (NSException *exception) {
        return nil;
    }
}
