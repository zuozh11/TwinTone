#import <AVFoundation/AVFoundation.h>
#import <Cocoa/Cocoa.h>
#import <VideoToolbox/VideoToolbox.h>
#import <stdatomic.h>
static NSString *root, *project, *msg = @"准备连接 iPhone",
                                 *sub = @"请允许相机访问，随后将手机横放，后置镜头对准两块屏幕";
static NSMutableArray<NSWindow *> *wins;
static NSImage *boards[2], *pic, *plain;
static AVCaptureSession *session;

static NSTask *child;
static NSFileHandle *sink;
static atomic_bool need;
static BOOL closing = NO, done = NO, demo = NO, allowRecording = NO, whitePage = NO;
static NSDictionary *config;
static NSString *mode = @"capture";
static NSView *controls;
static NSInteger warm, tint;
static NSTextField *warmValue, *tintValue;
static NSTimer *debounce;
static NSSlider *brightness;
static NSTextField *levelLabel;
static double baseline = .8, level = .8;
static void showLevel(void) {
    brightness.doubleValue = level;
    levelLabel.stringValue = [NSString stringWithFormat:@"%.1f%%", level * 100];
}
static NSInteger seq = 0;
static void setupControls(void);
static void paint(void);
static CGFloat progress = 0;
static NSInteger scalePercent = 75;
static BOOL acceptedICC = YES, samePaper = NO;
static void setScale(NSInteger value);
static NSView *zoomControls;
static NSTextField *zoomLabel;
static NSSize movieSize;
static int got = 0;
static void logline(NSString *t) {
    @synchronized(NSBundle.mainBundle) {
        NSString *s = [NSString stringWithFormat:@"%@ %@\n", [NSDate date], t];
        NSFileHandle *f = [NSFileHandle
            fileHandleForWritingAtPath:[root stringByAppendingPathComponent:@"ui.log"]];
        [f seekToEndOfFile];
        [f writeData:[s dataUsingEncoding:NSUTF8StringEncoding]];
        [f closeFile];
    }
}
static dispatch_queue_t camQ;
static AVAssetWriter *writer;
static AVAssetWriterInput *videoInput;
static AVAssetWriterInputPixelBufferAdaptor *adapt;
static BOOL recording = NO;
static CMTime startPTS;
static void writeFrame(CMSampleBufferRef frame) {
    if (!recording)
        return;
    CVPixelBufferRef px = CMSampleBufferGetImageBuffer(frame);
    CMTime t = CMSampleBufferGetPresentationTimeStamp(frame);
    if (!writer) {
        NSString *movie = [root stringByAppendingPathComponent:@"iphone.mov"];
        NSError *e = nil;
        writer = [[AVAssetWriter alloc] initWithURL:[NSURL fileURLWithPath:movie]
                                           fileType:AVFileTypeQuickTimeMovie
                                              error:&e];
        if (!writer) {
            logline(@"recording could not start");
            recording = NO;
            return;
        }
        NSDictionary *settings = @{
            AVVideoCodecKey : AVVideoCodecTypeH264,
            AVVideoWidthKey : @(CVPixelBufferGetWidth(px)),
            AVVideoHeightKey : @(CVPixelBufferGetHeight(px)),
            AVVideoCompressionPropertiesKey : @{
                AVVideoAverageBitRateKey : @16000000,
                AVVideoAllowFrameReorderingKey : @NO,
                AVVideoMaxKeyFrameIntervalKey : @30
            }
        };
        videoInput = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo
                                                        outputSettings:settings];
        videoInput.expectsMediaDataInRealTime = YES;
        adapt = [AVAssetWriterInputPixelBufferAdaptor
            assetWriterInputPixelBufferAdaptorWithAssetWriterInput:videoInput
                                       sourcePixelBufferAttributes:nil];
        if (![writer canAddInput:videoInput]) {
            logline(@"recording input unavailable");
            recording = NO;
            return;
        }
        [writer addInput:videoInput];
        if (![writer startWriting]) {
            logline(@"writer unavailable");
            recording = NO;
            return;
        }
        startPTS = t;
        [writer startSessionAtSourceTime:t];
        logline(
            [NSString stringWithFormat:@"record started %.4f", NSDate.date.timeIntervalSince1970]);
    }
    if (videoInput.readyForMoreMediaData && ![adapt appendPixelBuffer:px withPresentationTime:t]) {
        logline(
            [NSString stringWithFormat:@"recorder error %@", writer.error.localizedDescription]);
        recording = NO;
    }
}
static void finishVideo(void) {
    dispatch_async(camQ, ^{
      recording = NO;
      if (writer.status == AVAssetWriterStatusWriting) {
          [videoInput markAsFinished];
          [writer finishWritingWithCompletionHandler:^{
            logline([NSString stringWithFormat:@"record finished %ld %.4f", (long)writer.status,
                                               NSDate.date.timeIntervalSince1970]);
          }];
      }
    });
}

static NSImage *cameraImage;
static NSString *phase = @"00   /   准备", *detail = @"等待两张色卡入镜", *pairA = @"内屏背光",
                *pairB = @"外屏固定";
static AVAssetWriter *windowWriter;
static AVAssetWriterInput *windowInput;
static AVAssetWriterInputPixelBufferAdaptor *pool;
static double winStart;
static BOOL winActive = NO;
static NSTimer *refresh;
static long frames;
static void saveWindow(void) {
    NSView *view = wins.lastObject.contentView;
    NSRect r = view.bounds;
    int width = 2 * (int)movieSize.width, height = 2 * (int)movieSize.height;
    if (!windowWriter) {
        NSError *err = nil;
        windowWriter = [[AVAssetWriter alloc]
            initWithURL:[NSURL fileURLWithPath:[root stringByAppendingPathComponent:@"window.mov"]]
               fileType:AVFileTypeQuickTimeMovie
                  error:&err];
        NSDictionary *settings = @{
            AVVideoCodecKey : AVVideoCodecTypeH264,
            AVVideoWidthKey : @(width),
            AVVideoHeightKey : @(height),
            AVVideoCompressionPropertiesKey : @{
                AVVideoAverageBitRateKey : @10500000,
                AVVideoAllowFrameReorderingKey : @NO,
                AVVideoMaxKeyFrameIntervalKey : @24
            }
        };
        windowInput = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo
                                                         outputSettings:settings];
        windowInput.expectsMediaDataInRealTime = YES;
        pool = [AVAssetWriterInputPixelBufferAdaptor
            assetWriterInputPixelBufferAdaptorWithAssetWriterInput:windowInput
                                       sourcePixelBufferAttributes:@{
                                           (id)kCVPixelBufferPixelFormatTypeKey :
                                               @(kCVPixelFormatType_32BGRA),
                                           (id)kCVPixelBufferWidthKey : @(width),
                                           (id)kCVPixelBufferHeightKey : @(height),
                                           (id)kCVPixelBufferCGBitmapContextCompatibilityKey : @YES
                                       }];
        [windowWriter addInput:windowInput];
        if (![windowWriter startWriting]) {
            logline(@"window writer failed");
            return;
        }
        [windowWriter startSessionAtSourceTime:kCMTimeZero];
        winStart = CACurrentMediaTime();
        logline([NSString stringWithFormat:@"window started %d x %d", width, height]);
    }
    if (!windowInput.readyForMoreMediaData || !pool.pixelBufferPool)
        return;
    CVPixelBufferRef pb = NULL;
    if (CVPixelBufferPoolCreatePixelBuffer(NULL, pool.pixelBufferPool, &pb) != kCVReturnSuccess)
        return;
    CVPixelBufferLockBaseAddress(pb, 0);
    CGColorSpaceRef rgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx = CGBitmapContextCreate(
        CVPixelBufferGetBaseAddress(pb), width, height, 8, CVPixelBufferGetBytesPerRow(pb), rgb,
        kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst);
    CGColorSpaceRelease(rgb);
    if (ctx) {
        CGContextSetRGBFillColor(ctx, .10, .115, .125, 1);
        CGContextFillRect(ctx, CGRectMake(0, 0, width, height));
        CGContextTranslateCTM(ctx, round((width - 2 * NSWidth(r)) / 2),
                              round((height - 2 * NSHeight(r)) / 2));
        CGContextScaleCTM(ctx, 2, 2);
        NSGraphicsContext *gc = [NSGraphicsContext graphicsContextWithCGContext:ctx flipped:NO];
        [view displayRectIgnoringOpacity:r inContext:gc];
        CGContextRelease(ctx);
    }
    CVPixelBufferUnlockBaseAddress(pb, 0);
    if ([pool appendPixelBuffer:pb
            withPresentationTime:CMTimeMakeWithSeconds(CACurrentMediaTime() - winStart, 60000)])
        frames++;
    CVPixelBufferRelease(pb);
}
static void stopWindow(void) {
    winActive = NO;
    [refresh invalidate];
    if (windowWriter.status == AVAssetWriterStatusWriting) {
        [windowInput markAsFinished];
        [windowWriter finishWritingWithCompletionHandler:^{
          logline([NSString stringWithFormat:@"window finished %ld (%ld frames)",
                                             (long)windowWriter.status, frames]);
        }];
    }
}

static void paint(void) {
    for (NSWindow *w in wins)
        [w.contentView setNeedsDisplay:YES];
}
static void stopCam(void) {
    if (session.running)
        dispatch_async(dispatch_get_global_queue(0, 0), ^{
          [session stopRunning];
        });
}
static void signalAction(NSString *s) {
    if (closing)
        return;
    if (!child.running) {
        done = YES;
        [NSApp terminate:nil];
        return;
    }
    closing = YES;
    [debounce invalidate];
    if ([s isEqual:@"restart"]) {
        NSString *scale = [NSString stringWithFormat:@"%ld", (long)scalePercent];
        if (![scale writeToFile:[root stringByAppendingPathComponent:@"scale.txt"]
                     atomically:YES
                       encoding:NSUTF8StringEncoding
                          error:nil]) {
            closing = NO;
            return;
        }
    }
    [s writeToFile:[root stringByAppendingPathComponent:@"action"]
        atomically:YES
          encoding:NSUTF8StringEncoding
             error:nil];
    msg = @"正在恢复原有配置";
    sub = [s isEqual:@"restart"] ? @"即将重新开始" : @"请稍候";
    paint();
}
static void fail(NSString *s) {
    logline(s);
    msg = s;
    sub = @"按 Esc 退出";
    paint();
}
@interface App : NSObject <NSApplicationDelegate, AVCaptureVideoDataOutputSampleBufferDelegate>
@end
@interface Panel : NSWindow
@end
@implementation Panel
- (BOOL)canBecomeKeyWindow {
    return YES;
}
- (BOOL)canBecomeMainWindow {
    return YES;
}
- (void)keyDown:(NSEvent *)e {
    NSString *key = e.charactersIgnoringModifiers;
    if ([key isEqual:@"-"] || [key isEqual:@"+"] || [key isEqual:@"="]) {
        setScale(scalePercent + ([key isEqual:@"-"] ? -5 : 5));
        return;
    }
    if (e.isARepeat)
        return;
    if (e.keyCode == 53) {
        signalAction(@"cancel");
        return;
    }
    if (e.keyCode == 49 && [mode isEqual:@"result"]) {
        whitePage = !whitePage;
        paint();
    }
}
@end
static void label(NSString *s, CGFloat x, CGFloat y, CGFloat size, BOOL bold, NSColor *fg) {
    NSDictionary *d = @{
        NSFontAttributeName :
            [NSFont systemFontOfSize:size weight:bold ? NSFontWeightSemibold : NSFontWeightRegular],
        NSForegroundColorAttributeName : fg
    };
    [s drawAtPoint:NSMakePoint(round(x - [s sizeWithAttributes:d].width / 2), round(y))
        withAttributes:d];
}
@interface Scene : NSView
@property int idx;
@property NSRect board;
@property CGFloat ppm;
@property CGFloat baseWidth;
@property BOOL alignRight;
@end
@implementation Scene
- (BOOL)acceptsFirstMouse:(NSEvent *)e {
    return YES;
}
- (void)mouseDown:(NSEvent *)e {
    [self.window performWindowDragWithEvent:e];
}
- (void)drawRect:(NSRect)dirty {
    CGFloat x = NSMidX(_board), top = NSMaxY(_board), bottom = NSMinY(_board);
    NSColor *ink = [NSColor colorWithSRGBRed:.10 green:.115 blue:.125 alpha:1];
    NSColor *accent = [NSColor colorWithSRGBRed:.56 green:1 blue:.80 alpha:1];
    NSColor *dim = [NSColor colorWithWhite:.76 alpha:1];
    [ink setFill];
    NSRectFill(self.bounds);
    BOOL paper = [mode isEqual:@"white"], result = [mode isEqual:@"result"];
    if (_idx) {
        CGFloat l = NSMaxX(_board) + 24, mid = l + 188;
        [[NSColor colorWithWhite:.18 alpha:1] setFill];
        [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(l, bottom, 376, NSHeight(_board))
                                         xRadius:12
                                         yRadius:12] fill];
        if (paper || result) {
            label(paper ? @"02    纸白微调" : @"04    结果对比", mid, top - (paper ? 37 : 58), 21,
                  YES, accent);
            label(paper ? @"先调内屏亮度，再调外屏白色" : @"切换外屏配置，内屏保持不变", mid,
                  top - (paper ? 61 : 91), 15, NO, dim);
            label(detail, mid, bottom + (paper ? 78 : 87), 15, NO, accent);
        } else {
            label(@"iPhone    /    实时取景", mid, top - 38, 16, YES, NSColor.whiteColor);
            NSRect live = NSMakeRect(l + 12, top - 251, 352, 198);
            [NSColor.blackColor setFill];
            NSRectFill(live);
            if (cameraImage)
                [cameraImage drawInRect:live
                               fromRect:NSZeroRect
                              operation:NSCompositingOperationCopy
                               fraction:1];
            label(phase, mid, top - 292, 19, YES, accent);
            label(detail, mid, top - 324, 15, NO, NSColor.whiteColor);
        }
        [NSColor.darkGrayColor setFill];
        NSRectFill(NSMakeRect(l + 24, bottom + 70, 328, 1));
        label(pairA, l + 98, bottom + 29, 16, YES, NSColor.whiteColor);
        label(pairB, l + 274, bottom + 29, 16, YES, NSColor.whiteColor);
        label(winActive ? @"●   双路录制中    /    仅本机" : @"TwinTone", mid, top + 17, 16, YES,
              winActive ? accent : dim);
        label(@"Esc    取消并恢复", mid, bottom - 78, 13, NO, dim);
    }
    CGFloat h = round(_board.size.width * .65);
    NSRect patch = NSMakeRect(_board.origin.x, round(NSMidY(_board) - h / 2), _board.size.width, h);
    if (result || paper) {
        [[NSColor colorWithSRGBRed:1 green:1 blue:1 alpha:1] setFill];
        NSRectFill(patch);
        if (result && !whitePage)
            [pic drawInRect:NSMakeRect(_board.origin.x, NSMidY(_board) - _board.size.width * .3,
                                       _board.size.width, _board.size.width * .6)];
    } else
        [boards[_idx] drawInRect:patch];
    NSString *title = _idx ? @"TwinTone    /    外接屏" : @"TwinTone    /    内屏基准";
    label([NSString stringWithFormat:@"%@      %@", title,
                                     (result || paper)
                                         ? @""
                                         : ((got & (1 << _idx)) ? @"已识别" : @"等待识别")],
          x, top + 16, 18, YES, (got & (1 << _idx)) ? accent : NSColor.whiteColor);
    label(msg, x, bottom - 46, MIN(19, NSWidth(_board) / 20), YES, NSColor.whiteColor);
    label(sub, x, bottom - 78, MIN(15, NSWidth(_board) / 23), NO, dim);
    [NSColor.darkGrayColor setFill];
    NSRectFill(NSMakeRect(_board.origin.x, bottom - 6, NSWidth(_board), 5));
    if (progress > 0) {
        [accent setFill];
        NSRectFill(NSMakeRect(_board.origin.x, bottom - 6, NSWidth(_board) * MIN(progress, 1), 5));
    }
}
@end
static void command(NSString *which) {
    if (demo)
        return;
    NSDictionary *event = @{
        @"cmd" : which,
        @"seq" : @(++seq),
        @"warm" : @(warm),
        @"level" : @(level),
        @"tint" : @(tint)
    };
    NSData *data = [NSJSONSerialization dataWithJSONObject:event options:0 error:nil];
    [data writeToFile:[root stringByAppendingPathComponent:@"control.json"] atomically:YES];
}
@interface Actions : NSObject
@end
static Actions *actions;
@implementation Actions
- (void)change:(id)sender {
    if (sender == brightness)
        level = round(brightness.doubleValue * 1000) / 1000;
    showLevel();
    detail = demo ? @"界面预览" : @"正在应用调整…";
    [controls setNeedsDisplay:YES];
    paint();
    warmValue.stringValue = [NSString stringWithFormat:@"%+ld", (long)warm];
    tintValue.stringValue = [NSString stringWithFormat:@"%+ld", (long)tint];
    [debounce invalidate];
    debounce = [NSTimer timerWithTimeInterval:.09
                                      repeats:NO
                                        block:^(NSTimer *t) {
                                          command(@"white");
                                        }];
    [NSRunLoop.mainRunLoop addTimer:debounce forMode:NSRunLoopCommonModes];
}
- (void)press:(NSButton *)b {
    NSString *s = b.identifier;
    if ([s isEqual:@"smaller"] || [s isEqual:@"larger"] || [s isEqual:@"actual"]) {
        setScale([s isEqual:@"actual"] ? 100 : scalePercent + ([s isEqual:@"smaller"] ? -5 : 5));
        return;
    }
    [debounce invalidate];
    if ([s isEqual:@"restart"]) {
        if (!demo) {
            signalAction(@"restart");
            return;
        }
        warm = tint = 0;
        level = baseline;
        whitePage = NO;
        mode = @"white";
        msg = @"纸白微调    /    界面预览";
        setupControls();
        paint();
        return;
    }
    if ([s isEqual:@"level/reset"]) {
        level = baseline;
        [self change:nil];
        return;
    }
    if ([s hasPrefix:@"warm/"] || [s hasPrefix:@"tint/"]) {
        NSInteger *value = [s hasPrefix:@"warm/"] ? &warm : &tint;
        NSString *op = [s lastPathComponent];
        *value = [op isEqual:@"reset"] ? 0 : MAX(-100, MIN(100, *value + op.integerValue));
        [self change:nil];
        return;
    }
    if ([s isEqual:@"reset"]) {
        warm = 0;
        tint = 0;
        level = baseline;
        [self change:nil];
        return;
    }
    if ([s isEqual:@"image"]) {
        whitePage = !whitePage;
        paint();
        return;
    }
    if ([s isEqual:@"restore"]) {
        signalAction(@"cancel");
        return;
    }
    if ([s isEqual:@"keep"] && demo) {
        [NSApp terminate:nil];
        return;
    }
    if ([s isEqual:@"confirm"] && demo) {
        mode = @"result";
        msg = @"结果对比    /    界面预览";
        setupControls();
        paint();
        return;
    }
    if ([s isEqual:@"remeasure"] && demo) {
        setupControls();
        detail = @"预览模式，纸白数值已保留";
        paint();
        return;
    }
    if ([s isEqual:@"keep"] || [s isEqual:@"confirm"] || [s isEqual:@"remeasure"]) {
        for (NSControl *ctl in controls.subviews)
            ctl.enabled = NO;
        detail = [s isEqual:@"keep"] ? @"正在保留最终配置" : @"正在确认纸白";
        paint();
    }
    command(s);
}
@end
static NSTextField *caption(NSString *t, int x, int y, int w) {
    NSTextField *v = [NSTextField labelWithString:t];
    v.frame = NSMakeRect(x, y, w, 22);
    v.font = [NSFont systemFontOfSize:14];
    v.textColor = NSColor.whiteColor;
    [controls addSubview:v];
    return v;
}
static void button(NSString *title, NSString *tag, int x, int y, int width) {
    NSButton *b = [NSButton buttonWithTitle:title target:actions action:@selector(press:)];
    b.identifier = tag;
    b.frame = NSMakeRect(x, y, width, 38);
    b.bezelStyle = NSBezelStyleRounded;
    if ([tag isEqual:@"keep"] || [tag isEqual:@"confirm"])
        b.keyEquivalent = @"\r";
    [controls addSubview:b];
}
static NSTextField *stepRow(NSString *axis, NSString *name, int y) {
    caption(name, 4, y + 39, 245);
    button(@"重置", [axis stringByAppendingString:@"/reset"], 265, y + 35, 67);
    button(@"−10", [axis stringByAppendingString:@"/-10"], 0, y, 61);
    button(@"−1", [axis stringByAppendingString:@"/-1"], 66, y, 60);
    button(@"+1", [axis stringByAppendingString:@"/1"], 206, y, 60);
    button(@"+10", [axis stringByAppendingString:@"/10"], 271, y, 61);
    NSTextField *value = caption(@"+0", 126, y + 7, 80);
    value.font = [NSFont monospacedDigitSystemFontOfSize:18 weight:NSFontWeightSemibold];
    value.alignment = NSTextAlignmentCenter;
    return value;
}
static void setScale(NSInteger value) {
    scalePercent = MIN(100, MAX(50, value));
    for (NSWindow *w in wins) {
        Scene *v = w.contentView;
        CGFloat width = round(v.baseWidth * scalePercent / 100.);
        NSRect f = w.frame;
        CGFloat change = width - NSWidth(v.board);
        if (v.alignRight)
            f.origin.x -= change;
        f.size.width += change;
        NSRect avail = w.screen.visibleFrame;
        if (w.screen)
            f.origin.x = MAX(NSMinX(avail), MIN(f.origin.x, NSMaxX(avail) - NSWidth(f)));
        v.board = NSMakeRect(24, 100, width, NSHeight(v.board));
        [w setFrame:f display:NO];
        if (v.idx) {
            [controls setFrameOrigin:NSMakePoint(NSMaxX(v.board) + 46, NSMidY(v.board) - 111)];
            [zoomControls setFrameOrigin:NSMakePoint(NSMaxX(v.board) + 46, 41)];
        }
    }
    zoomLabel.stringValue = [NSString stringWithFormat:@"%ld%%", (long)scalePercent];
    paint();
}
static void addZoomControls(void) {
    if (!actions)
        actions = [Actions new];
    Scene *v = wins.lastObject.contentView;
    movieSize = v.bounds.size;
    zoomControls = [[NSView alloc] initWithFrame:NSMakeRect(NSMaxX(v.board) + 46, 41, 332, 40)];
    zoomControls.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    [v addSubview:zoomControls];
    controls = zoomControls;
    caption(@"色卡", 3, 8, 36);
    button(@"−", @"smaller", 36, 1, 39);
    zoomLabel = caption(@"", 75, 8, 52);
    zoomLabel.alignment = NSTextAlignmentCenter;
    zoomLabel.font = [NSFont monospacedDigitSystemFontOfSize:15 weight:NSFontWeightSemibold];
    button(@"+", @"larger", 127, 1, 39);
    button(@"原大", @"actual", 169, 1, 60);
    button(@"重新开始", @"restart", 239, 1, 93);
    controls = nil;
    setScale(scalePercent);
}

static void setupControls(void) {
    [controls removeFromSuperview];
    controls = nil;
    if ([mode isEqual:@"capture"])
        return;
    if (!actions)
        actions = [Actions new];
    Scene *v = (Scene *)wins.lastObject.contentView;
    controls = [[NSView alloc]
        initWithFrame:NSMakeRect(NSMaxX(v.board) + 46, NSMidY(v.board) - 111, 332, 246)];
    controls.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    [v addSubview:controls];
    if ([mode isEqual:@"white"]) {
        caption(@"内屏亮度", 4, 216, 62);
        levelLabel = caption(@"", 202, 216, 60);
        levelLabel.alignment = NSTextAlignmentRight;
        levelLabel.font = [NSFont monospacedDigitSystemFontOfSize:14 weight:NSFontWeightMedium];
        brightness = [NSSlider sliderWithValue:level
                                      minValue:MIN(.15, baseline)
                                      maxValue:1.0
                                        target:actions
                                        action:@selector(change:)];
        brightness.frame = NSMakeRect(68, 216, 136, 22);
        brightness.continuous = YES;
        [controls addSubview:brightness];
        showLevel();
        button(@"重置", @"level/reset", 265, 208, 67);
        warmValue = stepRow(@"warm", @"冷暖     − 偏冷    + 偏暖", 135);
        tintValue = stepRow(@"tint", @"色调     − 偏绿    + 品红", 65);
        warmValue.stringValue = [NSString stringWithFormat:@"%+ld", (long)warm];
        tintValue.stringValue = [NSString stringWithFormat:@"%+ld", (long)tint];
        button(@"返回重测亮度", @"remeasure", 0, 12, 114);
        button(@"全部重置", @"reset", 115, 12, 88);
        button(@"确认并继续", @"confirm", 204, 12, 128);
    } else {
        if (samePaper) {
            button(@"开始前 / 纸白", @"paper", 0, 158, 162);
            button(acceptedICC ? @"校正后" : @"预览未采用的候选", @"after", 168, 158, 164);
        } else {
            button(@"开始前", @"original", 0, 158, 102);
            button(@"仅纸白", @"paper", 108, 158, 102);
            button(acceptedICC ? @"校正后" : @"候选预览", @"after", 216, 158, 116);
        }
        button(@"切换对比图与纯白    空格", @"image", 0, 95, 332);
        button(@"恢复原设置", @"restore", 0, 22, 133);
        button(acceptedICC ? @"保留最终配置" : @"保留亮度和纸白", @"keep", 140, 22, 192);
    }
}

static void update(NSString *line) {
    if ([line isEqual:@"F"]) {
        atomic_store(&need, true);
        return;
    }
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
    NSDictionary *o = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (!o)
        return;
    dispatch_async(dispatch_get_main_queue(), ^{
      if (o[@"record"] && allowRecording) {
          winActive = YES;
          dispatch_async(camQ, ^{
            recording = YES;
          });
      }
      phase = o[@"phase"] ?: phase;
      if (!o[@"ack"] || [o[@"ack"] integerValue] == seq)
          detail = o[@"detail"] ?: detail;
      if (o[@"bars"]) {
          pairA = o[@"bars"][0];
          pairB = o[@"bars"][1];
      }
      if (o[@"field"]) {
          int idx = [o[@"field"] intValue];
          for (int j = 0; j < 2; j++)
              boards[j] = [[NSImage alloc]
                  initWithContentsOfFile:[root stringByAppendingPathComponent:
                                                   [NSString stringWithFormat:@"board%d-%d.png",
                                                                              idx, j]]];
      }
      if (o[@"stop"]) {
          stopWindow();
          if (camQ)
              finishVideo();
          stopCam();
          cameraImage = nil;
      }
      if (o[@"accepted"])
          acceptedICC = [o[@"accepted"] boolValue];
      if (o[@"same_paper"])
          samePaper = [o[@"same_paper"] boolValue];
      if (o[@"baseline"])
          level = baseline = [o[@"baseline"] doubleValue];
      if (o[@"mode"]) {
          mode = o[@"mode"];
          setupControls();
      }
      if (o[@"exit"]) {
          done = YES;
          [NSApp terminate:nil];
          return;
      }
      if (o[@"error"]) {
          closing = NO;
          fail(o[@"error"]);
          return;
      }
      if (!closing) {
          msg = o[@"title"] ?: msg;
          sub = o[@"hint"] ?: sub;
          progress = [o[@"progress"] doubleValue];
          got = [o[@"got"] intValue];
          paint();
      }
    });
}
@implementation App
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)a {
    if (done || !child.running)
        return NSTerminateNow;
    signalAction(@"cancel");
    return NSTerminateCancel;
}
- (void)captureOutput:(AVCaptureOutput *)o
    didOutputSampleBuffer:(CMSampleBufferRef)sample
           fromConnection:(AVCaptureConnection *)c {
    writeFrame(sample);
    static double lastView = 0;
    static atomic_bool pending;
    double now = CACurrentMediaTime();
    if (now - lastView > .031 && !atomic_exchange(&pending, true)) {
        lastView = now;
        CVPixelBufferRef image = CMSampleBufferGetImageBuffer(sample);
        CGImageRef img = NULL;
        if (VTCreateCGImageFromCVPixelBuffer(image, NULL, &img) == noErr) {
            dispatch_async(dispatch_get_main_queue(), ^{
              cameraImage = [[NSImage alloc] initWithCGImage:img size:NSZeroSize];
              CGImageRelease(img);
              atomic_store(&pending, false);
            });
        } else
            atomic_store(&pending, false);
    }
    if (!atomic_exchange(&need, false))
        return;
    CVPixelBufferRef b = CMSampleBufferGetImageBuffer(sample);
    CVPixelBufferLockBaseAddress(b, kCVPixelBufferLock_ReadOnly);
    uint32_t dims[] = {(uint32_t)CVPixelBufferGetWidth(b), (uint32_t)CVPixelBufferGetHeight(b),
                       (uint32_t)CVPixelBufferGetBytesPerRow(b)};
    @try {
        [sink writeData:[NSData dataWithBytes:dims length:12]];
        [sink writeData:[NSData dataWithBytesNoCopy:CVPixelBufferGetBaseAddress(b)
                                             length:dims[1] * dims[2]
                                       freeWhenDone:NO]];
    } @catch (NSException *e) {
    }
    CVPixelBufferUnlockBaseAddress(b, kCVPixelBufferLock_ReadOnly);
}
- (void)startCamera {
    AVCaptureDevice *device = nil;
    for (AVCaptureDevice *d in [AVCaptureDeviceDiscoverySession
             discoverySessionWithDeviceTypes:@[
                 AVCaptureDeviceTypeContinuityCamera, AVCaptureDeviceTypeExternal
             ]
                                   mediaType:AVMediaTypeVideo
                                    position:AVCaptureDevicePositionUnspecified]
             .devices)
        if (d.isContinuityCamera && d.connected) {
            device = d;
            break;
        }
    if (!device) {
        fail(@"未发现 iPhone，请锁屏并靠近 Mac 后重新打开");
        return;
    }
    NSError *err = nil;
    AVCaptureDeviceInput *in = [AVCaptureDeviceInput deviceInputWithDevice:device error:&err];
    if (!in) {
        fail(@"无法连接 iPhone 相机");
        return;
    }
    session = [AVCaptureSession new];
    [session beginConfiguration];
    if (![session canAddInput:in]) {
        fail(@"无法打开连续互通相机");
        return;
    }
    [session addInput:in];
    if ([session canSetSessionPreset:AVCaptureSessionPreset1920x1080])
        session.sessionPreset = AVCaptureSessionPreset1920x1080;
    else if ([session canSetSessionPreset:AVCaptureSessionPreset1280x720])
        session.sessionPreset = AVCaptureSessionPreset1280x720;
    AVCaptureVideoDataOutput *out = [AVCaptureVideoDataOutput new];
    out.videoSettings = @{(id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_32BGRA)};
    out.alwaysDiscardsLateVideoFrames = YES;
    camQ = dispatch_queue_create("match.sample", DISPATCH_QUEUE_SERIAL);
    [out setSampleBufferDelegate:self queue:camQ];
    if (![session canAddOutput:out]) {
        fail(@"无法读取相机画面");
        return;
    }
    [session addOutput:out];
    [session commitConfiguration];
    refresh = [NSTimer scheduledTimerWithTimeInterval:1. / 25
                                              repeats:YES
                                                block:^(NSTimer *timer) {
                                                  [wins.lastObject.contentView setNeedsDisplay:YES];
                                                  if (winActive)
                                                      saveWindow();
                                                }];
    msg = @"正在连接 iPhone";
    sub = @"后置镜头对准两张色卡，四角小方块都要入镜    ·    Esc 取消";
    paint();
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
      [session startRunning];
    });
    child = [NSTask new];
    child.executableURL =
        [NSURL fileURLWithPath:[project stringByAppendingPathComponent:@".venv/bin/python"]];
    child.currentDirectoryURL = [NSURL fileURLWithPath:root];
    child.arguments = @[ @"-u", [project stringByAppendingPathComponent:@"src/worker.py"] ];
    NSPipe *ip = [NSPipe pipe], *op = [NSPipe pipe];
    child.standardInput = ip;
    child.standardOutput = op;
    sink = ip.fileHandleForWriting;
    child.standardError = [NSFileHandle
        fileHandleForWritingAtPath:[root stringByAppendingPathComponent:@"engine.log"]];
    child.terminationHandler = ^(NSTask *t) {
      dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC),
                     dispatch_get_main_queue(), ^{
                       if (!done) {
                           stopCam();
                           if (t.terminationStatus) {
                               closing = NO;
                               fail(@"测量中断，请按 Esc 退出");
                           }
                       }
                     });
    };
    if (![child launchAndReturnError:&err]) {
        stopCam();
        fail(@"测量模块未启动");
        return;
    }
    logline(@"iPhone only, engine started");
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
      FILE *f = fdopen(dup(op.fileHandleForReading.fileDescriptor), "r");
      char line[8192];
      while (fgets(line, sizeof line, f)) {
          line[strcspn(line, "\n")] = 0;
          update([NSString stringWithUTF8String:line]);
      }
      fclose(f);
    });
}
@end
int main(int argc, const char **argv) {
    @autoreleasepool {
        signal(SIGPIPE, SIG_IGN);
        project = NSBundle.mainBundle.bundlePath.stringByDeletingLastPathComponent
                      .stringByDeletingLastPathComponent;
        if (argc < 2)
            return 2;
        root = @(argv[1]);
        config = [NSJSONSerialization
            JSONObjectWithData:[NSData dataWithContentsOfFile:
                                           [root stringByAppendingPathComponent:@"initial.json"]]
                       options:0
                         error:nil];
        if (!config)
            return 2;
        demo = [config[@"demo"] boolValue];
        allowRecording = [config[@"record"] boolValue];
        [NSApplication sharedApplication];
        static App *app;
        app = [App new];
        NSApp.delegate = app;
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        NSMenu *menu = [NSMenu new];
        NSMenuItem *item = [menu addItemWithTitle:@"TwinTone" action:nil keyEquivalent:@""];
        NSMenu *subMenu = [NSMenu new];
        item.submenu = subMenu;
        [subMenu addItemWithTitle:@"退出并恢复" action:@selector(terminate:) keyEquivalent:@"q"];
        NSApp.mainMenu = menu;
        [NSApp finishLaunching];
        wins = [NSMutableArray array];
        for (int i = 0; i < 2; i++) {
            for (NSScreen *s in NSScreen.screens) {
                CGDirectDisplayID idx = [s.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
                if (idx != [config[@"displays"][i][@"id"] unsignedIntValue])
                    continue;
                CGFloat ppm = s.frame.size.width / CGDisplayScreenSize(idx).width;
                if (!isfinite(ppm) || ppm < 1)
                    ppm = 4;
                NSRect screen = s.visibleFrame;
                CGFloat limit =
                    MIN(screen.size.width - (i ? 478 : 78), (screen.size.height - 175) / .65);
                if (limit < 620)
                    return 3;
                CGFloat width = floor(MIN(MAX(660, 158 * ppm), limit) / 20) * 20;
                CGFloat ww = width + 48 + (i ? 400 : 0), hh = width * .65 + 161;
                BOOL left = NSMidX(screen) < NSMidX([NSScreen.screens.firstObject isEqual:s]
                                                        ? NSScreen.screens.lastObject.frame
                                                        : NSScreen.screens.firstObject.frame);
                NSRect rect = NSMakeRect(left ? NSMaxX(screen) - ww - 12 : screen.origin.x + 12,
                                         round(NSMidY(screen) - hh / 2), ww, hh);
                Panel *w = [[Panel alloc] initWithContentRect:rect
                                                    styleMask:NSWindowStyleMaskBorderless
                                                      backing:NSBackingStoreBuffered
                                                        defer:NO];
                w.releasedWhenClosed = NO;
                w.hasShadow = NO;
                w.title = i ? @"外接屏校正" : @"内屏基准";
                w.collectionBehavior = NSWindowCollectionBehaviorMoveToActiveSpace;
                Scene *v = [[Scene alloc]
                    initWithFrame:NSMakeRect(0, 0, rect.size.width, rect.size.height)];
                v.idx = i;
                v.ppm = ppm;
                v.baseWidth = width;
                v.alignRight = left;
                v.board = NSMakeRect(24, 100, width, width * .65);
                w.movableByWindowBackground = YES;
                w.level = NSFloatingWindowLevel;
                w.hasShadow = YES;
                boards[i] = [[NSImage alloc]
                    initWithContentsOfFile:[root
                                               stringByAppendingPathComponent:
                                                   [NSString stringWithFormat:@"chart%d.png", i]]];
                w.contentView = v;
                [wins addObject:w];
                [w setFrame:rect display:NO];
                break;
            }
        }
        if (wins.count != 2)
            return 3;
        pic = [[NSImage alloc]
            initWithContentsOfFile:[root stringByAppendingPathComponent:@"compare.png"]];
        warm = [config[@"warm"] integerValue];
        tint = [config[@"tint"] integerValue];
        if (config[@"scale"])
            scalePercent = [config[@"scale"] integerValue];
        addZoomControls();
        [NSApp activateIgnoringOtherApps:YES];
        for (NSWindow *w in wins)
            [w orderFrontRegardless];
        [wins.firstObject makeKeyAndOrderFront:nil];
        if (demo) {
            mode = @"white";
            msg = @"纸白微调    /    界面预览";
            sub = @"预览不使用相机，不修改显示配置";
            setupControls();
            paint();
            [NSApp run];
            return 0;
        }
        logline(@"awaiting camera permission");
        [AVCaptureDevice
            requestAccessForMediaType:AVMediaTypeVideo
                    completionHandler:^(BOOL ok) {
                      dispatch_async(dispatch_get_main_queue(), ^{
                        if (ok)
                            [app startCamera];
                        else
                            fail(@"相机权限未开启，请在系统设置中允许「TwinTone」访问相机");
                      });
                    }];
        [NSApp run];
        (void)app;
    }
    return 0;
}
