// Read-only CoreBrightness access. Actual backlight writes still use the built-in
// panel's existing DisplayServices path. Don't assume other displays use this curve.
#import <Foundation/Foundation.h>
#import <dlfcn.h>
#import <math.h>
@protocol PanelReader
- (id)copyPropertyForKey:(NSString *)key andDisplay:(uint64_t)display;
@end

static BOOL validCurve(NSArray *table) {
    if (![table isKindOfClass:NSArray.class] || table.count != 17)
        return NO;
    double last = -1;
    for (NSNumber *n in table) {
        if (![n isKindOfClass:NSNumber.class] || !isfinite(n.doubleValue) || n.doubleValue <= last)
            return NO;
        last = n.doubleValue;
    }
    return [table[0] doubleValue] == 0 && last >= 50 && last <= 9999;
}

// Apple slider positions are spaced at 1/16. Adjacent nonzero points are
// interpolated in log luminance; the zero interval is outside the adjustment UI.
static double toNits(NSArray *table, double fraction) {
    double pos = MIN(1., MAX(0., fraction)) * 16.;
    NSInteger i = MIN(15, (NSInteger)floor(pos));
    double a = [table[i] doubleValue], b = [table[i + 1] doubleValue];
    if (i == 0)
        return b * pos;
    return a * pow(b / a, pos - i);
}
static double fromNits(NSArray *table, double n) {
    if (n <= [table[1] doubleValue])
        return MAX(0., n) / [table[1] doubleValue] / 16.;
    for (NSInteger i = 1; i < 16; i++) {
        double a = [table[i] doubleValue], b = [table[i + 1] doubleValue];
        if (n <= b)
            return (i + log(n / a) / log(b / a)) / 16.;
    }
    return 1.;
}

static NSArray *readNits(uint32_t display, double *reported, double *position) {
    static id<PanelReader> client;
    static dispatch_once_t once;
    @try {
        dispatch_once(&once, ^{
          if (!dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness",
                      RTLD_LAZY | RTLD_LOCAL))
              return;
          id c = [[NSClassFromString(@"BrightnessSystemClient") alloc] init];
          if ([c respondsToSelector:@selector(copyPropertyForKey:andDisplay:)])
              client = c;
        });
        if (!client || !display)
            return nil;
        NSDictionary *cap = [client copyPropertyForKey:@"BrightnessControlCapabilities"
                                            andDisplay:display];
        if (![cap isKindOfClass:NSDictionary.class] || ![cap[@"BuiltIn"] boolValue])
            return nil;
        NSArray *t = cap[@"NitsToUserBrightnessTable"];
        if (!validCurve(t) || fabs([t.lastObject doubleValue] - [cap[@"MaxNits"] doubleValue]) > 1)
            return nil;
        NSNumber *s = [client copyPropertyForKey:@"DisplayServicesBrightness" andDisplay:display];
        NSNumber *n = [client copyPropertyForKey:@"DisplayNitsKey" andDisplay:display];
        if (![s isKindOfClass:NSNumber.class] || ![n isKindOfClass:NSNumber.class])
            return nil;
        double f = s.doubleValue, y = n.doubleValue;
        if (!isfinite(f) || !isfinite(y) || f < .0625 || f > 1 || y <= 0 ||
            fabs(y - toNits(t, f)) > MAX(.5, y * .015))
            return nil;
        *reported = y;
        *position = f;
        return t;
    } @catch (NSException *exception) {
        return nil;
    }
}
