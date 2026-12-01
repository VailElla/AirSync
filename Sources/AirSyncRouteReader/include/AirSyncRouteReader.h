#import <Foundation/Foundation.h>

/// Reported IDs from the system audio context, or nil when macOS does not expose it.
FOUNDATION_EXPORT NSArray<NSString *> * _Nullable ASCurrentSystemAudioReceiverIDs(void);
