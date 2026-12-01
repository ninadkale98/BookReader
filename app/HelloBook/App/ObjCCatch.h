#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Runs `block`. An Objective-C exception raised inside it (AVAudioEngine raises them on misuse: a tap already
/// installed, a player started while the engine is stopped, a 0 Hz input format…) becomes an NSError instead of
/// unwinding through Swift — which skips Swift's cleanup and can corrupt Swift Concurrency's state, so that a later,
/// unrelated button click crashes (Mac build 17, 2026-11-30).
BOOL HBCatchObjC(void (NS_NOESCAPE ^block)(void), NSError * _Nullable * _Nullable error);

NS_ASSUME_NONNULL_END
