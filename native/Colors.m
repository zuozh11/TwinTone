#import <Cocoa/Cocoa.h>
#import <ColorSync/ColorSync.h>
#import <CoreGraphics/CoreGraphics.h>

// Stable device identity for rollback; displayID alone can change after wake.
static int displays(void) {
    CGDirectDisplayID ids[32];
    uint32_t count;
    if (CGGetActiveDisplayList(32, ids, &count) != kCGErrorSuccess)
        return 1;
    NSMutableArray *rows = [NSMutableArray array];
    for (int i = 0; i < count; i++) {
        CGDirectDisplayID idn = ids[i];
        CFUUIDRef uuid = CGDisplayCreateUUIDFromDisplayID(idn);
        if (!uuid)
            return 2;
        NSString *key = CFBridgingRelease(CFUUIDCreateString(NULL, uuid));
        CFRelease(uuid);
        NSMutableDictionary *item = [@{
            @"id" : @(idn),
            @"uuid" : key,
            @"builtin" : @(CGDisplayIsBuiltin(idn) != 0),
            @"mirrored" : @(CGDisplayIsInMirrorSet(idn) != 0)
        } mutableCopy];
        if (!CGDisplayIsBuiltin(idn)) {
            for (NSScreen *screen in NSScreen.screens)
                if ([screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue] == idn)
                    item[@"hdr"] =
                        @(screen.maximumPotentialExtendedDynamicRangeColorComponentValue > 1.001);
            CFUUIDRef uid = CGDisplayCreateUUIDFromDisplayID(idn);
            NSDictionary *info =
                CFBridgingRelease(ColorSyncDeviceCopyDeviceInfo(kColorSyncDisplayDeviceClass, uid));
            CFRelease(uid);
            NSDictionary *factory = info[(__bridge NSString *)kColorSyncFactoryProfiles];
            NSString *ident = factory[(__bridge NSString *)kColorSyncDeviceDefaultProfileID];
            if (ident) {
                NSURL *factoryURL = factory[ident][(__bridge NSString *)kColorSyncDeviceProfileURL];
                NSURL *customURL = info[(__bridge NSString *)kColorSyncCustomProfiles][ident];
                if ([factoryURL isKindOfClass:NSURL.class])
                    item[@"factory"] = factoryURL.path;
                item[@"custom"] = @([customURL isKindOfClass:NSURL.class]);
                if ([customURL isKindOfClass:NSURL.class])
                    item[@"profile"] = customURL.path;
                else if (item[@"factory"])
                    item[@"profile"] = item[@"factory"];
            }
            ColorSyncProfileRef active = ColorSyncProfileCreateWithDisplayID(idn);
            if (active) {
                NSURL *url = (__bridge NSURL *)ColorSyncProfileGetURL(active, NULL);
                if (url.fileURL)
                    item[@"profile"] = url.path;
                CFRelease(active);
            }
        }
        [rows addObject:item];
    }
    NSData *json = [NSJSONSerialization dataWithJSONObject:rows options:0 error:nil];
    [[NSFileHandle fileHandleWithStandardOutput] writeData:json];
    return 0;
}
int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc == 1)
            return displays();
        if (argc == 4 && !strcmp(argv[1], "assign")) {
            CGDirectDisplayID d = (CGDirectDisplayID)strtoul(argv[2], NULL, 10);
            if (!CGDisplayIsActive(d) || CGDisplayIsBuiltin(d))
                return 9;
            CFUUIDRef uuid = CGDisplayCreateUUIDFromDisplayID(d);
            if (!uuid)
                return 10;
            id url =
                !strcmp(argv[3], "--factory") ? NSNull.null : [NSURL fileURLWithPath:@(argv[3])];
            NSDictionary *dict = @{(__bridge NSString *)kColorSyncDeviceDefaultProfileID : url};
            bool ok = ColorSyncDeviceSetCustomProfiles(kColorSyncDisplayDeviceClass, uuid,
                                                       (__bridge CFDictionaryRef)dict);
            CFRelease(uuid);
            return ok ? 0 : 11;
        }
        if (argc != 3)
            return 2;
        NSString *op = @(argv[1]);
        NSURL *file = [NSURL fileURLWithPath:@(argv[2])];
        if ([op isEqual:@"fixture"]) {
            CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
            NSData *data = CFBridgingRelease(CGColorSpaceCopyICCData(space));
            CGColorSpaceRelease(space);
            return [data writeToURL:file atomically:YES] ? 0 : 1;
        }
        ColorSyncProfileRef p = ColorSyncProfileCreateWithURL((__bridge CFURLRef)file, NULL);
        if (!p)
            return 3;
        if ([op isEqual:@"canonicalize"]) {
            ColorSyncMutableProfileRef m = ColorSyncProfileCreateMutableCopy(p);
            if (!m)
                return 4;
            NSData *data = CFBridgingRelease(ColorSyncProfileCopyData(m, NULL));
            if (!data || ![data writeToURL:file atomically:YES])
                return 5;
            CFRelease(m);
        } else if ([op isEqual:@"verify"]) {
            CFErrorRef err = NULL, warn = NULL;
            bool valid = ColorSyncProfileVerify(p, &err, &warn);
            if (err)
                CFShow(err);
            if (warn)
                CFShow(warn);
            if (!valid || err || warn)
                return 6;
            CGColorSpaceRef cs = CGColorSpaceCreateWithICCData(ColorSyncProfileCopyData(p, NULL));
            if (!cs || CGColorSpaceGetNumberOfComponents(cs) != 3)
                return 7;
            CGColorSpaceRelease(cs);
        } else
            return 8;
        CFRelease(p);
        return 0;
    }
}
