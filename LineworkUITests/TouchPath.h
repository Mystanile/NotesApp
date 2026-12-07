#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

/// One finger along `points` (window coordinates), `step` seconds between
/// points, held still for `hold` seconds at the end. Drives XCTest's own
/// event synthesizer, which XCUICoordinate uses for its straight drags.
/// Returns nil on success, or what went wrong.
NSString * _Nullable LWSynthesizeFingerPath(NSArray<NSValue *> *points, NSTimeInterval step,
                                            NSTimeInterval hold, NSInteger orientation);

NS_ASSUME_NONNULL_END
