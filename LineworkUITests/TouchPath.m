#import "TouchPath.h"
#import <XCTest/XCTest.h>
#import <UIKit/UIKit.h>

// XCTest's private event types, as Appium's WebDriverAgent declares them.
@interface XCPointerEventPath : NSObject
- (instancetype)initForTouchAtPoint:(CGPoint)point offset:(double)offset;
- (void)moveToPoint:(CGPoint)point atOffset:(double)offset;
- (void)liftUpAtOffset:(double)offset;
@end

@interface XCSynthesizedEventRecord : NSObject
- (instancetype)initWithName:(NSString *)name interfaceOrientation:(NSInteger)orientation;
- (void)addPointerEventPath:(XCPointerEventPath *)path;
@end

@protocol LWEventSynthesizer <NSObject>
- (void)synthesizeEvent:(XCSynthesizedEventRecord *)event completion:(void (^)(BOOL, NSError *))completion;
@end

NSString *LWSynthesizeFingerPath(NSArray<NSValue *> *points, NSTimeInterval step, NSTimeInterval hold, NSInteger orientation) {
    if (points.count < 2) return @"need two points";
    Class pathClass = NSClassFromString(@"XCPointerEventPath");
    Class recordClass = NSClassFromString(@"XCSynthesizedEventRecord");
    if (!pathClass || !recordClass) return @"XCTest has no event synthesis classes";
    XCPointerEventPath *path = [[pathClass alloc] initForTouchAtPoint:points[0].CGPointValue offset:0];
    double t = 0;
    for (NSUInteger i = 1; i < points.count; i++) {
        t += step;
        [path moveToPoint:points[i].CGPointValue atOffset:t];
    }
    CGPoint last = points.lastObject.CGPointValue;
    double end = t + hold;
    while (t < end) {
        t += 0.05;
        [path moveToPoint:last atOffset:t];
    }
    [path liftUpAtOffset:t + 0.01];
    XCSynthesizedEventRecord *record = [[recordClass alloc] initWithName:@"path" interfaceOrientation:orientation];
    [record addPointerEventPath:path];

    id synthesizer = [XCUIDevice.sharedDevice valueForKey:@"eventSynthesizer"];
    if (![synthesizer respondsToSelector:@selector(synthesizeEvent:completion:)]) return @"no event synthesizer";
    __block NSString *failure = nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [(id<LWEventSynthesizer>)synthesizer synthesizeEvent:record completion:^(BOOL ok, NSError *error) {
        if (!ok || error) failure = error.localizedDescription ?: @"synthesis failed";
        dispatch_semaphore_signal(done);
    }];
    // The completion arrives on the main queue: spin the run loop while waiting.
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:t + 15];
    while (dispatch_semaphore_wait(done, DISPATCH_TIME_NOW) != 0) {
        if ([deadline timeIntervalSinceNow] < 0) return @"timed out";
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
    }
    return failure;
}
