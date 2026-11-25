// DualDesk bridging header.
//
// Private CoreGraphics virtual-display API (CGVirtualDisplay*), used by DeskPad,
// BetterDisplay and Chromium's display tests. Apple ships no public header for it.
// Declarations follow DeskPad's CGVirtualDisplayPrivate.h (Khaos Tian), corrected
// against the Objective-C runtime of macOS 27.2.1 (26B131): CGVirtualDisplayMode's
// width/height are `unsigned int` (type encoding "I"), not NSUInteger.
//
// ONLY mac/DualDesk/Display/DisplayManager.swift may use these classes, so the
// private API can be swapped out in one place if a macOS update breaks it.
//
// DD_WEAK_IMPORT makes the class references weak: if a future macOS drops a class,
// the app still launches (Mirror keeps working) and DisplayManager.checkPrivateAPI()
// reports the missing class instead of dyld refusing to load the binary.

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

#define DD_WEAK_IMPORT __attribute__((weak_import))

NS_ASSUME_NONNULL_BEGIN

@class CGVirtualDisplay;

DD_WEAK_IMPORT
@interface CGVirtualDisplayMode : NSObject

@property (readonly, nonatomic) unsigned int width;
@property (readonly, nonatomic) unsigned int height;
@property (readonly, nonatomic) double refreshRate;

- (instancetype)initWithWidth:(unsigned int)width
                       height:(unsigned int)height
                  refreshRate:(double)refreshRate;

@end

DD_WEAK_IMPORT
@interface CGVirtualDisplaySettings : NSObject

@property (strong, nonatomic) NSArray<CGVirtualDisplayMode *> *modes;
@property (nonatomic) unsigned int hiDPI;

- (instancetype)init;

@end

DD_WEAK_IMPORT
@interface CGVirtualDisplayDescriptor : NSObject

@property (strong, nonatomic, nullable) dispatch_queue_t queue;
@property (strong, nonatomic, nullable) NSString *name;
@property (nonatomic) unsigned int maxPixelsWide;
@property (nonatomic) unsigned int maxPixelsHigh;
@property (nonatomic) CGSize sizeInMillimeters;
@property (nonatomic) unsigned int serialNum;
@property (nonatomic) unsigned int productID;
@property (nonatomic) unsigned int vendorID;
@property (copy, nonatomic, nullable) void (^terminationHandler)(id _Nullable, CGVirtualDisplay *_Nullable);

- (instancetype)init;
- (nullable dispatch_queue_t)dispatchQueue;
- (void)setDispatchQueue:(dispatch_queue_t)queue;

@end

DD_WEAK_IMPORT
@interface CGVirtualDisplay : NSObject

@property (readonly, nonatomic) CGDirectDisplayID displayID;
@property (readonly, nonatomic) unsigned int hiDPI;
@property (readonly, nonatomic) NSArray *modes;
@property (readonly, nonatomic, nullable) NSString *name;
@property (readonly, nonatomic) unsigned int maxPixelsWide;
@property (readonly, nonatomic) unsigned int maxPixelsHigh;
@property (readonly, nonatomic) CGSize sizeInMillimeters;
@property (readonly, nonatomic) unsigned int serialNum;
@property (readonly, nonatomic) unsigned int productID;
@property (readonly, nonatomic) unsigned int vendorID;

- (nullable instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;

@end

NS_ASSUME_NONNULL_END
