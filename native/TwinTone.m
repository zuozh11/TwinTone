#import "Nits.m"
#import <AVFoundation/AVFoundation.h>
#import <Cocoa/Cocoa.h>
#import <VideoToolbox/VideoToolbox.h>
#import <stdatomic.h>
static NSString *root, *project, *msg = @"先摆好两张色卡",
                                 *sub = @"准备好后，点右侧的「打开 iPhone 相机」";
static NSMutableArray<NSWindow *> *wins;
static NSImage *boards[2], *pic, *pencils;
typedef NS_ENUM(NSInteger, ComparisonImage) { PencilPhoto, ColorChart, WhiteField };
static ComparisonImage comparisonImage = PencilPhoto;
static NSSegmentedControl *imageSelector;
static AVCaptureSession *session;
static NSButton *cameraButton, *restartButton;
static AVCaptureVideoDataOutput *activeOutput;
static dispatch_queue_t sessionQueue;
static BOOL connecting = NO;
static BOOL phonePaused, streamStalled;
static CFTimeInterval retryAfter;
static NSString *phoneID;

static NSTask *child;
static NSFileHandle *sink;
static atomic_bool need;
static atomic_uintptr_t cameraSource;
static BOOL closing = NO, done = NO, demo = NO;
static NSDictionary *config;
static NSString *mode = @"capture";
static NSView *controls;
static NSInteger warm, tint;
static NSTextField *warmValue, *tintValue;
static NSTimer *debounce;
static NSSlider *brightness;
static NSTextField *levelLabel;
static double baseline = .8, level = .8;
static NSArray *panelCurve;
static NSSegmentedControl *levelUnit;
static BOOL preferNits = YES;
static BOOL inNits(void) { return panelCurve != nil && preferNits; }
static double minNits(void) {
    return ceil(toNits(panelCurve, brightness.minValue) * 10. - 1e-6) / 10.;
}
static double maxNits(void) {
    return floor([panelCurve.lastObject doubleValue] * 10. + 1e-6) / 10.;
}
static double stepNits(double value, NSInteger delta, NSEventModifierFlags modifiers) {
    double change = delta / ((modifiers & NSEventModifierFlagOption) ? 10. : 1.);
    double target = round(toNits(panelCurve, value) * 10.) / 10. + change;
    return fromNits(panelCurve, MIN(maxNits(), MAX(minNits(), target)));
}
static double adjustedLevel(double value, NSInteger delta, NSEventModifierFlags modifiers,
                            double minimum) {
    double change = delta / ((modifiers & NSEventModifierFlagOption) ? 1000.0 : 100.0);
    return MIN(1., MAX(minimum, round((value + change) * 10000.) / 10000.));
}
static void showLevel(void) {
    brightness.doubleValue = level;
    if (inNits()) {
        double n = round(toNits(panelCurve, level) * 10.) / 10.;
        levelLabel.stringValue = [NSString stringWithFormat:(n == floor(n) ? @"%.0f" : @"%.1f"), n];
        levelLabel.toolTip =
            [NSString stringWithFormat:@"输入 %.1f 至 %.0f 尼特，按回车应用", minNits(), maxNits()];
    } else {
        levelLabel.stringValue =
            [NSString stringWithFormat:llround(level * 10000) % 10 == 0 ? @"%.1f%%" : @"%.2f%%",
                                       level * 100.];
        levelLabel.toolTip = @"输入内屏亮度百分比，例如 88.8";
    }
}
static NSInteger seq = 0;
static void setupControls(void);
static void paint(void);
static CGFloat progress = 0;
static NSInteger scalePercent = 75;
static BOOL samePaper = NO;
static NSDictionary *scores;
static BOOL expanded;
static NSInteger savedScale;
static NSApplicationPresentationOptions savedPresentation;
static NSButton *expandButton;
static void toggleExpanded(void);
static NSString *choice = @"after";
static NSButton *saveButton;
static NSString *choiceTitle(NSString *key) {
    if ([key isEqual:@"gray"])
        return @"灰阶";
    if ([key isEqual:@"after"])
        return @"自动校色";
    if ([key isEqual:@"original"] || ([key isEqual:@"paper"] && samePaper))
        return @"原颜色";
    if ([key isEqual:@"paper"])
        return @"仅纸白";
    return nil;
}
static void selectProfile(NSString *key) {
    choice = key;
    for (NSControl *item in controls.subviews) {
        NSString *title = choiceTitle(item.identifier);
        if (!title || ![item isKindOfClass:NSButton.class])
            continue;
        NSButton *btn = (NSButton *)item;
        BOOL chosen = [item.identifier isEqual:choice];
        if (!samePaper && scores[item.identifier])
            title = [NSString
                stringWithFormat:@"%@  %.2f", title, [scores[item.identifier] doubleValue]];
        btn.title = chosen ? [@"✓ " stringByAppendingString:title] : title;
        btn.bezelColor = chosen ? NSColor.systemTealColor : nil;
    }
    saveButton.title = [choice isEqual:@"paper"] && !samePaper
                           ? @"保存纸白调整"
                           : [@"保存" stringByAppendingString:choiceTitle(choice)];
}
static void setScale(NSInteger value);
static NSView *zoomControls;
static NSTextField *zoomLabel;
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
static NSImage *cameraImage;
static NSDictionary *guide;
static CFTimeInterval guideEnd;
static void setGuide(id value) {
    guide = [value isKindOfClass:NSDictionary.class] ? value : nil;
    NSNumber *remaining = guide[@"remaining"];
    guideEnd =
        [remaining isKindOfClass:NSNumber.class] ? CACurrentMediaTime() + remaining.doubleValue : 0;
}
static NSPoint livePoint(NSRect rect, NSArray *p) {
    return NSMakePoint(NSMinX(rect) + [p[0] doubleValue] * NSWidth(rect),
                       NSMaxY(rect) - [p[1] doubleValue] * NSHeight(rect));
}
static void drawGuide(NSRect live, NSColor *mint) {
    if (!guide)
        return;
    NSPoint goal = NSMakePoint(NSMidX(live), NSMidY(live));
    CGFloat r = NSHeight(live) * [guide[@"radius"] doubleValue];
    BOOL aligned = [guide[@"aligned"] boolValue];
    NSColor *fg = aligned && !phonePaused ? mint : NSColor.systemOrangeColor;
    NSBezierPath *ring =
        [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(goal.x - r, goal.y - r, 2 * r, 2 * r)];
    [[NSColor colorWithWhite:0 alpha:.65] setStroke];
    ring.lineWidth = 3.5;
    [ring stroke];
    [fg setStroke];
    ring.lineWidth = 2;
    [ring stroke];
    if ([guide[@"point"] count] == 2) {
        NSPoint center = livePoint(live, guide[@"point"]);
        NSBezierPath *dot =
            [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(center.x - 4, center.y - 4, 8, 8)];
        [fg setFill];
        [dot fill];
        [NSColor.blackColor setStroke];
        dot.lineWidth = .8;
        [dot stroke];
    }
}
static NSString *phase = @"00   /   准备", *detail = @"等待两张色卡入镜", *pairA = @"内屏背光",
                *pairB = @"外屏固定";
static NSTimer *refresh;
static BOOL cameraStopped = NO;

static void paint(void) {
    for (NSWindow *w in wins)
        [w.contentView setNeedsDisplay:YES];
}
static void chooseImage(NSInteger index) {
    if (index < PencilPhoto || index > WhiteField)
        return;
    comparisonImage = (ComparisonImage)index;
    if (comparisonImage == PencilPhoto && !pencils.isValid)
        comparisonImage = ColorChart;
    imageSelector.selectedSegment = comparisonImage;
    paint();
}
static void nextImage(void) { chooseImage((comparisonImage + 1) % 3); }
static void detachCamera(void) {
    AVCaptureSession *old = session;
    atomic_store(&cameraSource, 0);
    [activeOutput setSampleBufferDelegate:nil queue:NULL];
    activeOutput = nil;
    session = nil;
    cameraImage = nil;
    if (old && sessionQueue)
        dispatch_async(sessionQueue, ^{
          if (old.running)
              [old stopRunning];
        });
}
static void stopCam(void) {
    if (cameraStopped)
        return;
    cameraStopped = YES;
    [refresh invalidate];
    detachCamera();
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
- (void)openPhone:(id)sender;
- (void)requestPhonePermission;
- (void)startCamera;
- (void)startEngine;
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
        if (expanded)
            toggleExpanded();
        else
            signalAction(@"cancel");
        return;
    }
    if (e.keyCode == 49 && [mode isEqual:@"result"]) {
        nextImage();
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
@property NSRect board, savedWindow, savedBoard, fullFrame;
@property NSPoint dragOffset;
@property CGFloat ppm;
@property CGFloat baseWidth;
@property BOOL alignRight;
@end
static void placeControls(Scene *v);
// The board reserves the original panel height even when the target is scaled down.
// Use the actual drawn pixels for dragging, docking and zoom anchoring.
static NSRect patchRect(NSRect board) {
    CGFloat h = round(NSWidth(board) * .65);
    return NSMakeRect(NSMinX(board), NSMinY(board) + round((NSHeight(board) - h) / 2),
                      NSWidth(board), h);
}
static NSRect sidebar(Scene *view) {
    NSRect board = view.board;
    CGFloat x = NSMaxX(board) + 24, y = NSMinY(board);
    if (expanded) {
        if (x + 376 > NSWidth(view.bounds))
            x = NSMinX(board) - 400;
        y = MAX(90, MIN(y, NSHeight(view.bounds) - NSHeight(board) - 50));
    }
    return NSMakeRect(x, y, 376, NSHeight(board));
}
static void dockPair(void);
@implementation Scene
- (BOOL)acceptsFirstMouse:(NSEvent *)e {
    return YES;
}
- (void)mouseDown:(NSEvent *)e {
    if (!expanded) {
        [self.window performWindowDragWithEvent:e];
        return;
    }
    NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
    if (e.clickCount == 2)
        dockPair();
    _dragOffset = NSMakePoint(p.x - NSMinX(_board), p.y - NSMinY(_board));
}
- (void)moveBoardTo:(NSPoint)p {
    NSRect patch = patchRect(_board);
    CGFloat inset = NSMinY(patch) - NSMinY(_board);
    CGFloat right = NSWidth(self.bounds) - NSWidth(patch);
    CGFloat top = NSHeight(self.bounds) - NSHeight(patch);
    CGFloat x = MAX(0, MIN(right, round(p.x)));
    CGFloat y = MAX(0, MIN(top, round(p.y + inset)));
    // On narrow screens move through the small gap where neither side fits the panel.
    if (_idx && x < 400 && right - x < 400)
        x = x < right / 2 ? right - 400 : 400;
    _board.origin = NSMakePoint(x, y - inset);
    placeControls(self);
    [self setNeedsDisplay:YES];
}
- (void)mouseDragged:(NSEvent *)e {
    if (!expanded)
        return;
    NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
    [self moveBoardTo:NSMakePoint(p.x - _dragOffset.x, p.y - _dragOffset.y)];
}
- (void)drawRect:(NSRect)dirty {
    CGFloat x = NSMidX(_board), top = NSMaxY(_board), bottom = NSMinY(_board);
    NSColor *ink = [NSColor colorWithSRGBRed:.10 green:.115 blue:.125 alpha:1];
    NSColor *accent = [NSColor colorWithSRGBRed:.56 green:1 blue:.80 alpha:1];
    NSColor *dim = [NSColor colorWithWhite:.76 alpha:1];
    [(expanded ? NSColor.blackColor : ink) setFill];
    NSRectFill(self.bounds);
    BOOL paper = [mode isEqual:@"white"], result = [mode isEqual:@"result"];
    if (_idx) {
        NSRect panel = sidebar(self);
        CGFloat l = NSMinX(panel), mid = NSMidX(panel);
        CGFloat top = NSMaxY(panel), bottom = NSMinY(panel);
        [(expanded ? NSColor.blackColor : [NSColor colorWithWhite:.18 alpha:1]) setFill];
        [[NSBezierPath bezierPathWithRoundedRect:panel xRadius:12 yRadius:12] fill];
        if (paper || result) {
            label(paper ? @"02    纸白微调" : @"04    结果对比", mid, top - (paper ? 34 : 58), 21,
                  YES, accent);
            if (result)
                label(@"选中想保留的颜色，再点保存", mid, top - 91, 15, NO, dim);
            label(detail, mid, bottom + (paper ? 72 : 87), 15, NO, accent);
        } else {
            if (phonePaused) {
                label(@"已暂停  ·  进度已保留", mid, top - 38, 16, YES, NSColor.systemOrangeColor);
            } else if (guide) {
                BOOL aligned = [guide[@"aligned"] boolValue];
                NSString *instruction =
                    aligned ? @"已对准，保持在圈内"
                            : ([guide[@"point"] count] == 2 ? @"把圆点移进圈内"
                                                            : @"让两张色卡同时入镜");
                label(instruction, mid - 46, top - 38, 16, YES,
                      aligned ? accent : NSColor.whiteColor);
                NSString *timer =
                    guideEnd > 0
                        ? [NSString
                              stringWithFormat:@"剩 %.1f 秒",
                                               ceil(MAX(0., guideEnd - CACurrentMediaTime()) * 10) /
                                                   10.]
                        : @"等待对准";
                label(timer, mid + 123, top - 38, 14, YES, dim);
            } else {
                label(cameraButton && !cameraButton.hidden ? @"iPhone    /    连续互通相机"
                                                           : @"iPhone    /    实时取景",
                      mid, top - 38, 16, YES, NSColor.whiteColor);
            }
            NSRect live = NSMakeRect(l + 12, top - 251, 352, 198);
            [(cameraButton && !cameraButton.hidden ? [NSColor colorWithWhite:.115 alpha:1]
                                                   : NSColor.blackColor) setFill];
            NSRectFill(live);
            if (cameraImage)
                [cameraImage drawInRect:live
                               fromRect:NSZeroRect
                              operation:NSCompositingOperationCopy
                               fraction:1];
            if (cameraImage)
                drawGuide(live, accent);
            if (cameraButton && !cameraButton.hidden)
                label(phonePaused ? @"恢复取景后会继续当前色卡"
                                  : (connecting ? @"请留意系统的相机权限提示"
                                                : @"锁定 iPhone，横放在 Mac 附近"),
                      mid, top - 207, 14, NO, dim);
            label(phase, mid, top - 292, 19, YES, accent);
            label(detail, mid, top - 324, 15, NO, NSColor.whiteColor);
        }
        [NSColor.darkGrayColor setFill];
        NSRectFill(NSMakeRect(l + 24, bottom + (paper ? 62 : 70), 328, 1));
        label(pairA, l + 103, bottom + 29, pairA.length > 14 ? 14 : 16, YES, NSColor.whiteColor);
        label(pairB, l + 274, bottom + 29, 16, YES, NSColor.whiteColor);
        label(@"TwinTone", mid, top + 17, 16, YES, dim);
        label(expanded ? @"双击色卡贴边    ·    Esc 退出全屏" : @"Esc    取消并恢复", mid, bottom - 78, 13, NO, dim);
    }
    NSRect patch = patchRect(_board);
    if (result && comparisonImage == PencilPhoto && pencils.isValid) {
        NSSize size = pencils.size;
        CGFloat ratio = MIN(NSWidth(patch) / size.width, NSHeight(patch) / size.height);
        NSRect target = NSMakeRect(NSMidX(patch) - size.width * ratio * .5,
                                   NSMidY(patch) - size.height * ratio * .5, size.width * ratio,
                                   size.height * ratio);
        [pencils drawInRect:target
                   fromRect:NSZeroRect
                  operation:NSCompositingOperationCopy
                   fraction:1];
    } else if (result || paper) {
        [[NSColor colorWithSRGBRed:1 green:1 blue:1 alpha:1] setFill];
        NSRectFill(patch);
        if (result && comparisonImage == ColorChart)
            [pic drawInRect:NSMakeRect(_board.origin.x, NSMidY(_board) - _board.size.width * .3,
                                       _board.size.width, _board.size.width * .6)];
    } else
        [boards[_idx] drawInRect:patch];
    CGFloat titleY = top + 16, barY = bottom - 6;
    CGFloat messageY = bottom - 46, hintY = bottom - 78;
    if (expanded) {
        // Move captions to the free side rather than drawing over the corner markers.
        CGFloat high = NSMaxY(patch), low = NSMinY(patch);
        BOOL above = low < 90;
        BOOL titleBelow = NSHeight(self.bounds) - high < 48;
        titleY = titleBelow ? low - 38 : high + (above ? 82 : 16);
        barY = above ? high + 1 : low - 6;
        messageY = above ? high + 48 : low - (titleBelow ? 70 : 46);
        hintY = above ? high + 18 : messageY - 32;
    }
    NSString *title = _idx ? @"TwinTone    /    外接屏" : @"TwinTone    /    内屏基准";
    label([NSString stringWithFormat:@"%@      %@", title,
                                     (result || paper)
                                         ? @""
                                         : ((got & (1 << _idx)) ? @"已识别" : @"等待识别")],
          x, titleY, 18, YES, (got & (1 << _idx)) ? accent : NSColor.whiteColor);
    label(msg, x, messageY, MIN(19, NSWidth(_board) / 20), YES, NSColor.whiteColor);
    label(sub, x, hintY, MIN(15, NSWidth(_board) / 23), NO, dim);
    [NSColor.darkGrayColor setFill];
    NSRectFill(NSMakeRect(_board.origin.x, barY, NSWidth(_board), 5));
    if (progress > 0) {
        [accent setFill];
        NSRectFill(NSMakeRect(_board.origin.x, barY, NSWidth(_board) * MIN(progress, 1), 5));
    }
}
@end
static void command(NSString *which) {
    if (demo)
        return;
    NSDictionary *event = @{
        @"cmd" : which,
        @"choice" : choice,
        @"seq" : @(++seq),
        @"warm" : @(warm),
        @"level" : @(level),
        @"tint" : @(tint)
    };
    NSData *data = [NSJSONSerialization dataWithJSONObject:event options:0 error:nil];
    [data writeToFile:[root stringByAppendingPathComponent:@"control.json"] atomically:YES];
}
static BOOL parseField(NSTextField *field, NSString *input, double *value) {
    NSString *raw =
        [input stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    raw = [raw stringByApplyingTransform:NSStringTransformFullwidthToHalfwidth reverse:NO];
    raw = [raw stringByReplacingOccurrencesOfString:@"−" withString:@"-"];
    BOOL backlight = field == levelLabel;
    if (backlight && inNits()) {
        raw = [raw lowercaseString];
        for (NSString *suffix in @[ @"尼特", @"nits", @"nit" ])
            if ([raw hasSuffix:suffix]) {
                raw = [[raw substringToIndex:raw.length - suffix.length]
                    stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
                break;
            }
        if ([raw rangeOfString:@"^[0-9]{1,4}([.,][0-9])?$" options:NSRegularExpressionSearch]
                .location == NSNotFound)
            return NO;
        double n = [raw stringByReplacingOccurrencesOfString:@"," withString:@"."].doubleValue;
        if (n < minNits() - 1e-8 || n > maxNits() + 1e-8)
            return NO;
        *value = n;
        return YES;
    }
    NSString *pattern = backlight ? @"^[+]?[0-9]{1,3}([.,][0-9]{1,2})?%?$" : @"^[+-]?[0-9]{1,3}$";
    if ([raw rangeOfString:pattern options:NSRegularExpressionSearch].location == NSNotFound)
        return NO;
    double n = [raw stringByReplacingOccurrencesOfString:@"," withString:@"."].doubleValue;
    if (backlight && (n < brightness.minValue * 100. - 1e-8 || n > 100))
        return NO;
    if (!backlight && fabs(n) > 100)
        return NO;
    *value = n;
    return YES;
}
@interface NumericField : NSTextField
@end
@implementation NumericField
- (void)mouseDown:(NSEvent *)event {
    BOOL first = self.currentEditor == nil;
    [super mouseDown:event];
    if (first)
        [self.currentEditor selectAll:nil];
}
@end
@interface Actions : NSObject <NSTextFieldDelegate>
- (void)change:(id)sender;
@end
static Actions *actions;
@implementation Actions
- (void)unitChanged:(NSSegmentedControl *)sender {
    if (levelLabel.currentEditor && ![levelLabel.window makeFirstResponder:nil]) {
        sender.selectedSegment = inNits() ? 0 : 1;
        return;
    }
    preferNits = sender.selectedSegment == 0;
    showLevel();
}
- (void)imageChanged:(NSSegmentedControl *)sender {
    chooseImage(sender.selectedSegment);
}
- (BOOL)control:(NSControl *)ctl textShouldEndEditing:(NSText *)editor {
    NSTextField *field = (NSTextField *)ctl;
    double n = 0;
    if (!parseField(field, editor.string, &n)) {
        detail = field == levelLabel
                     ? [NSString stringWithFormat:@"亮度请输入 %.0f 到 100，最多两位小数",
                                                  brightness.minValue * 100.]
                     : @"请输入 −100 到 +100 之间的整数";
        if (field == levelLabel && inNits())
            detail = [NSString
                stringWithFormat:@"请输入 %.1f 至 %.0f 尼特，最多一位小数", minNits(), maxNits()];
        [editor selectAll:nil];
        paint();
        return NO;
    }
    return YES;
}
- (void)controlTextDidEndEditing:(NSNotification *)note {
    NSTextField *field = note.object;
    double n = 0;
    if (![mode isEqual:@"white"] || !parseField(field, field.stringValue, &n))
        return;
    if (field == levelLabel)
        level = inNits() ? fromNits(panelCurve, n) : round(n * 100.) / 10000.;
    if (field == warmValue)
        warm = (NSInteger)n;
    if (field == tintValue)
        tint = (NSInteger)n;
    [self change:nil];
}
- (BOOL)control:(NSControl *)control
               textView:(NSTextView *)editor
    doCommandBySelector:(SEL)selector {
    if (selector == @selector(insertNewline:)) {
        [control.window makeFirstResponder:nil];
        return YES;
    }
    if (selector == @selector(cancelOperation:)) {
        if (expanded) {
            toggleExpanded();
            return YES;
        }
        [control abortEditing];
        [self change:nil];
        return YES;
    }
    return NO;
}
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
    if ([mode isEqual:@"white"] && ![s isEqual:@"restart"] && ![s isEqual:@"reset"] && b.window &&
        [b.window.firstResponder isKindOfClass:NSTextView.class] &&
        ![b.window makeFirstResponder:nil])
        return;
    if ([s isEqual:@"reset"]) {
        for (NSTextField *field in @[ levelLabel, warmValue, tintValue ])
            [field abortEditing];
    }
    if ([mode isEqual:@"result"] && choiceTitle(s)) {
        selectProfile(s);
        command(s);
        return;
    }
    if ([s isEqual:@"expand"]) {
        toggleExpanded();
        return;
    }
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
        comparisonImage = PencilPhoto;
        mode = @"white";
        msg = @"纸白微调    /    界面预览";
        setupControls();
        paint();
        return;
    }
    if ([s hasPrefix:@"level/"]) {
        NSString *op = s.lastPathComponent;
        if ([op isEqual:@"reset"])
            level = baseline;
        else if (inNits())
            level = stepNits(level, op.integerValue, NSApp.currentEvent.modifierFlags);
        else
            level = adjustedLevel(level, op.integerValue, NSApp.currentEvent.modifierFlags,
                                  brightness.minValue);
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
    if ([s isEqual:@"restore"]) {
        signalAction(@"cancel");
        return;
    }
    if ([s isEqual:@"keep"] && demo) {
        [NSApp terminate:nil];
        return;
    }
    if ([s isEqual:@"confirm"] && demo) {
        choice = @"after";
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
        detail = [s isEqual:@"keep"] ? [@"正在保存" stringByAppendingString:choiceTitle(choice)]
                                     : @"正在确认纸白";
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
    if ([tag isEqual:@"expand"])
        expandButton = b;
    if ([tag isEqual:@"restart"])
        restartButton = b;
    if ([tag hasPrefix:@"level/"])
        b.toolTip = [tag hasSuffix:@"reset"] ? @"回到本轮测得的内屏亮度"
                                             : @"按住 ⌥ 点击，步幅缩小到十分之一";
    b.frame = NSMakeRect(x, y, width, 38);
    b.bezelStyle = NSBezelStyleRounded;
    if ([tag isEqual:@"keep"])
        saveButton = b;
    if ([tag isEqual:@"keep"])
        b.keyEquivalent = @"\r";
    [controls addSubview:b];
}
static NSTextField *stepRow(NSString *axis, NSString *name, int y) {
    caption(name, 4, y + 39, [axis isEqual:@"level"] ? 65 : 245);
    button(@"重置", [axis stringByAppendingString:@"/reset"], 265, y + 35, 67);
    button(@"−10", [axis stringByAppendingString:@"/-10"], 0, y, 61);
    button(@"−1", [axis stringByAppendingString:@"/-1"], 66, y, 60);
    button(@"+1", [axis stringByAppendingString:@"/1"], 206, y, 60);
    button(@"+10", [axis stringByAppendingString:@"/10"], 271, y, 61);
    NSTextField *value = [[NumericField alloc] initWithFrame:NSZeroRect];
    value.stringValue = @"+0";
    value.editable = YES;
    value.selectable = YES;
    value.bezeled = YES;
    value.identifier = [axis stringByAppendingString:@"Input"];
    value.frame = NSMakeRect(128, y + 5, 76, 28);
    value.delegate = actions;
    value.bezelStyle = NSTextFieldRoundedBezel;
    value.usesSingleLineMode = YES;
    value.font = [NSFont monospacedDigitSystemFontOfSize:16 weight:NSFontWeightMedium];
    value.toolTip = [axis isEqual:@"level"] ? @"输入亮度百分比，例如 88.8"
                                            : @"输入 −100 到 +100 的整数，0 为不调整";
    [value setAccessibilityLabel:name];
    [controls addSubview:value];
    value.alignment = NSTextAlignmentCenter;
    return value;
}
static void placeControls(Scene *v) {
    if (!v.idx)
        return;
    [controls setFrameOrigin:NSMakePoint(NSMinX(sidebar(v)) + 22, NSMidY(sidebar(v)) - 107)];
    [cameraButton setFrameOrigin:NSMakePoint(NSMinX(sidebar(v)) + 67, NSMaxY(sidebar(v)) - 169)];
    [zoomControls setFrameOrigin:NSMakePoint(NSMinX(sidebar(v)) + 22, NSMinY(sidebar(v)) - 59)];
}
static void dockPair(void) {
    if (!expanded || wins.count != 2)
        return;
    Scene *a = wins.firstObject.contentView, *b = wins.lastObject.contentView;
    NSRect f = a.fullFrame, g = b.fullFrame;
    BOOL vertical = NSMaxY(f) <= NSMinY(g) || NSMaxY(g) <= NSMinY(f);
    CGFloat cx = (MAX(NSMinX(f), NSMinX(g)) + MIN(NSMaxX(f), NSMaxX(g))) / 2;
    CGFloat cy = (MAX(NSMinY(f), NSMinY(g)) + MIN(NSMaxY(f), NSMaxY(g))) / 2;
    for (Scene *v in @[a, b]) {
        NSRect screen = v.fullFrame, patch = patchRect(v.board);
        CGFloat x = vertical ? cx - NSMinX(screen) - NSWidth(patch) / 2
                             : (NSMidX(screen) < cx ? NSWidth(screen) - NSWidth(patch) : 0);
        CGFloat y = vertical ? (NSMidY(screen) < cy ? NSHeight(screen) - NSHeight(patch) : 0)
                             : cy - NSMinY(screen) - NSHeight(patch) / 2;
        [v moveBoardTo:NSMakePoint(x, y - (NSMinY(patch) - NSMinY(v.board)))];
    }
}
static void setScale(NSInteger value) {
    scalePercent = MIN(100, MAX(50, value));
    for (NSWindow *w in wins) {
        Scene *v = w.contentView;
        CGFloat width = round(v.baseWidth * scalePercent / 100.);
        if (expanded) {
            NSRect board = v.board, old = patchRect(board);
            board.size.width = width;
            NSRect next = patchRect(board);
            if (NSMaxX(old) == NSWidth(v.bounds))
                board.origin.x += NSWidth(old) - width;
            else if (NSMinX(old) > 0)
                board.origin.x += (NSWidth(old) - width) / 2;
            if (NSMinY(old) == 0)
                board.origin.y -= NSMinY(next);
            else if (NSMaxY(old) == NSHeight(v.bounds))
                board.origin.y += NSMaxY(old) - NSMaxY(next);
            v.board = board;
            [v moveBoardTo:board.origin];
            continue;
        } else {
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
        }
        placeControls(v);
    }
    zoomLabel.stringValue = [NSString stringWithFormat:@"%ld%%", (long)scalePercent];
    paint();
}
static void toggleExpanded(void) {
    if (expanded) {
        expanded = NO;
        if (!demo)
            NSApp.presentationOptions = savedPresentation;
        for (NSWindow *w in wins) {
            Scene *v = w.contentView;
            w.hasShadow = YES;
            w.movableByWindowBackground = YES;
            [w setFrame:v.savedWindow display:NO];
            v.board = v.savedBoard;
            placeControls(v);
        }
        scalePercent = savedScale;
        zoomLabel.stringValue = [NSString stringWithFormat:@"%ld%%", (long)scalePercent];
        expandButton.title = @"全屏";
        paint();
        return;
    }
    for (NSWindow *w in wins) {
        Scene *v = w.contentView;
        NSScreen *screen = w.screen;
        if (!screen)
            return;
        v.savedWindow = w.frame;
        v.savedBoard = v.board;
        v.fullFrame = screen.frame;
    }
    savedScale = scalePercent;
    savedPresentation = NSApp.presentationOptions;
    expanded = YES;
    if (!demo)
        NSApp.presentationOptions =
            NSApplicationPresentationAutoHideDock | NSApplicationPresentationAutoHideMenuBar;
    for (NSWindow *w in wins) {
        Scene *v = w.contentView;
        w.hasShadow = NO;
        w.movableByWindowBackground = NO;
        [w setFrame:v.fullFrame display:NO];
        // Only the black surround grows. Preserve the chart's desktop coordinates.
        [v moveBoardTo:NSMakePoint(NSMinX(v.savedWindow) + NSMinX(v.savedBoard) - NSMinX(w.frame),
                                   NSMinY(v.savedWindow) + NSMinY(v.savedBoard) - NSMinY(w.frame))];
    }
    expandButton.title = @"退出全屏";
    paint();
}
static void addZoomControls(void) {
    if (!actions)
        actions = [Actions new];
    Scene *v = wins.lastObject.contentView;
    zoomControls = [[NSView alloc]
        initWithFrame:NSMakeRect(NSMinX(sidebar(v)) + 22, NSMinY(sidebar(v)) - 59, 332, 40)];
    zoomControls.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    [v addSubview:zoomControls];
    controls = zoomControls;
    button(@"−", @"smaller", 0, 1, 32);
    zoomLabel = caption(@"", 32, 8, 48);
    zoomLabel.alignment = NSTextAlignmentCenter;
    zoomLabel.font = [NSFont monospacedDigitSystemFontOfSize:15 weight:NSFontWeightSemibold];
    button(@"+", @"larger", 80, 1, 32);
    button(@"原大", @"actual", 113, 1, 48);
    button(@"全屏", @"expand", 162, 1, 76);
    button(@"重新开始", @"restart", 239, 1, 93);
    controls = nil;
    setScale(scalePercent);
}

static void showCameraButton(App *target) {
    Scene *v = wins.lastObject.contentView;
    cameraButton = [NSButton buttonWithTitle:@"打开 iPhone 相机"
                                      target:target
                                      action:@selector(openPhone:)];
    cameraButton.identifier = @"openPhone";
    cameraButton.bezelStyle = NSBezelStyleRounded;
    cameraButton.controlSize = NSControlSizeLarge;
    cameraButton.font = [NSFont systemFontOfSize:16 weight:NSFontWeightSemibold];
    cameraButton.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    cameraButton.image = [NSImage imageWithSystemSymbolName:@"camera.fill"
                                   accessibilityDescription:nil];
    cameraButton.imagePosition = NSImageLeading;
    cameraButton.bezelColor = NSColor.systemTealColor;
    cameraButton.frame = NSMakeRect(NSMinX(sidebar(v)) + 67, NSMaxY(sidebar(v)) - 169, 242, 48);
    [v addSubview:cameraButton];
    restartButton.enabled = NO;
    phase = @"等待打开相机";
    detail = @"摆好两张色卡后打开相机";
    paint();
}
static void retryPhone(NSString *reason, NSString *tip) {
    detachCamera();
    connecting = NO;
    cameraButton.title = @"重新连接 iPhone";
    cameraButton.enabled = YES;
    cameraButton.hidden = NO;
    if (child && phonePaused) {
        phase = @"等待 iPhone 恢复";
        detail = @"将自动重连，也可以点上方按钮";
        retryAfter = CACurrentMediaTime() + 5;
        logline(reason);
        paint();
        return;
    }
    phase = @"连接未完成";
    detail = reason;
    msg = reason;
    sub = tip;
    if (root)
        logline(reason);
    paint();
}
static void setupControls(void) {
    [controls removeFromSuperview];
    controls = nil;
    imageSelector = nil;
    if ([mode isEqual:@"capture"])
        return;
    if (!actions)
        actions = [Actions new];
    Scene *v = (Scene *)wins.lastObject.contentView;
    controls = [[NSView alloc]
        initWithFrame:NSMakeRect(NSMinX(sidebar(v)) + 22, NSMidY(sidebar(v)) - 107, 332, 280)];
    controls.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    [v addSubview:controls];
    if ([mode isEqual:@"white"]) {
        levelLabel = stepRow(@"level", @"内屏亮度", 205);
        levelLabel.font = [NSFont monospacedDigitSystemFontOfSize:14 weight:NSFontWeightSemibold];
        brightness = [NSSlider sliderWithValue:level
                                      minValue:MIN(.15, baseline)
                                      maxValue:1.0
                                        target:actions
                                        action:@selector(change:)];
        levelUnit = nil;
        if (panelCurve) {
            levelUnit =
                [NSSegmentedControl segmentedControlWithLabels:@[ @"尼特", @"%" ]
                                                  trackingMode:NSSegmentSwitchTrackingSelectOne
                                                        target:actions
                                                        action:@selector(unitChanged:)];
            levelUnit.frame = NSMakeRect(177, 241, 84, 28);
            levelUnit.segmentStyle = NSSegmentStyleRounded;
            levelUnit.selectedSegment = inNits() ? 0 : 1;
            levelUnit.toolTip = @"根据内屏的系统亮度曲线换算。切换单位不改亮度。";
            [controls addSubview:levelUnit];
        }
        brightness.frame = NSMakeRect(70, 243, panelCurve ? 102 : 182, 23);
        brightness.continuous = YES;
        [controls addSubview:brightness];
        showLevel();
        warmValue = stepRow(@"warm", @"色温微调     − 偏冷    + 偏暖", 138);
        tintValue = stepRow(@"tint", @"色调     − 偏绿    + 品红", 71);
        warmValue.stringValue = [NSString stringWithFormat:@"%+ld", (long)warm];
        tintValue.stringValue = [NSString stringWithFormat:@"%+ld", (long)tint];
        levelLabel.nextKeyView = warmValue;
        warmValue.nextKeyView = tintValue;
        tintValue.nextKeyView = levelLabel;
        button(@"返回重测亮度", @"remeasure", 0, 4, 114);
        button(@"全部重置", @"reset", 115, 4, 88);
        button(@"确认并继续", @"confirm", 204, 4, 128);
    } else {
        if (samePaper) {
            NSArray *keys = @[ @"paper", @"gray", @"after" ];
            for (int i = 0; i < 3; i++) {
                NSString *key = keys[i];
                int x = i * 112;
                button(choiceTitle(key), key, x, 174, 108);
                if (scores[key]) {
                    NSTextField *sc =
                        caption([NSString stringWithFormat:@"%.2f", [scores[key] doubleValue]], x,
                                151, 108);
                    sc.alignment = NSTextAlignmentCenter;
                    sc.font = [NSFont monospacedDigitSystemFontOfSize:15 weight:NSFontWeightMedium];
                }
            }
        } else {
            button(@"原颜色", @"original", 0, 179, 163);
            button(@"仅纸白", @"paper", 169, 179, 163);
            button(@"灰阶", @"gray", 0, 142, 163);
            button(@"自动校色", @"after", 169, 142, 163);
        }
        NSTextField *compareLabel = caption(@"对比画面    ·    空格切换", 4, 115, 324);
        compareLabel.textColor = NSColor.secondaryLabelColor;
        imageSelector =
            [NSSegmentedControl segmentedControlWithLabels:@[ @"彩色铅笔", @"色卡", @"纯白" ]
                                              trackingMode:NSSegmentSwitchTrackingSelectOne
                                                    target:actions
                                                    action:@selector(imageChanged:)];
        imageSelector.frame = NSMakeRect(0, 77, 332, 34);
        imageSelector.segmentStyle = NSSegmentStyleRounded;
        imageSelector.segmentDistribution = NSSegmentDistributionFillEqually;
        [imageSelector setEnabled:pencils.isValid forSegment:PencilPhoto];
        [controls addSubview:imageSelector];
        chooseImage(comparisonImage);
        button(@"恢复原设置", @"restore", 0, 22, 133);
        button(@"保存自动校色", @"keep", 140, 22, 192);
        selectProfile(choice);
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
      if (o[@"paused"] && !closing) {
          BOOL stalled = [o[@"stalled"] boolValue];
          if (stalled && !streamStalled)
              retryAfter = CACurrentMediaTime() + 4;
          streamStalled = stalled;
          phonePaused = [o[@"paused"] boolValue];
          if (!phonePaused || !stalled) {
              cameraButton.hidden = YES;
              connecting = NO;
          }
          if (phonePaused) {
              detail = stalled ? @"相机恢复后自动继续" : @"对准当前色卡后自动继续";
          }
      }
      if (o[@"guide"]) {
          setGuide(o[@"guide"]);
          if (o.count == 1 || (o[@"paused"] && !o[@"title"])) {
              [wins.lastObject.contentView setNeedsDisplay:YES];
              return;
          }
      }
      phase = o[@"phase"] ?: phase;
      if (!o[@"ack"] || [o[@"ack"] integerValue] == seq)
          detail = o[@"detail"] ?: detail;
      if (o[@"bars"]) {
          pairA = o[@"bars"][0];
          pairB = o[@"bars"][1];
          double n = 0, position = 0;
          NSArray *t = readNits([config[@"displays"][0][@"id"] unsignedIntValue], &n, &position);
          if (o[@"baseline"])
              panelCurve = t;
          if (t && [o[@"bars"] count] > 2 && fabs(position - [o[@"bars"][2] doubleValue]) < .002) {
              pairA = [NSString stringWithFormat:@"%.1f 尼特 · %.2f%%", n, position * 100.];
          }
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
          stopCam();
      }
      if (o[@"preview"] && [o[@"ack"] integerValue] == seq)
          selectProfile(o[@"preview"]);
      if (o[@"initial_choice"]) {
          choice = o[@"initial_choice"];
          scores = o[@"scores"];
      }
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
- (void)applicationWillTerminate:(NSNotification *)note {
    done = YES;
    stopCam();
    if (!demo && !child && root)
        [@"{\"state\":\"Cancelled\"}"
            writeToFile:[root stringByAppendingPathComponent:@"result.json"]
             atomically:YES
               encoding:NSUTF8StringEncoding
                  error:nil];
}
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)a {
    if (done || !child.running)
        return NSTerminateNow;
    signalAction(@"cancel");
    return NSTerminateCancel;
}
- (void)captureOutput:(AVCaptureOutput *)o
    didOutputSampleBuffer:(CMSampleBufferRef)sample
           fromConnection:(AVCaptureConnection *)c {
    if (atomic_load(&cameraSource) != (uintptr_t)(__bridge void *)o)
        return;
    static double lastView = 0;
    static atomic_bool pending;
    double now = CACurrentMediaTime();
    if (now - lastView > .031 && !atomic_exchange(&pending, true)) {
        lastView = now;
        CVPixelBufferRef image = CMSampleBufferGetImageBuffer(sample);
        CGImageRef img = NULL;
        if (VTCreateCGImageFromCVPixelBuffer(image, NULL, &img) == noErr) {
            dispatch_async(dispatch_get_main_queue(), ^{
              if (!cameraStopped && activeOutput == o && !done) {
                  cameraImage = [[NSImage alloc] initWithCGImage:img size:NSZeroSize];
                  if (connecting && cameraImage) {
                      connecting = NO;
                      cameraButton.hidden = YES;
                      restartButton.enabled = YES;
                      if (!child)
                          [self startEngine];
                      else {
                          logline(@"camera reattached to existing worker");
                          retryAfter = CACurrentMediaTime() + 6;
                      }
                  }
              }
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
- (void)openPhone:(id)sender {
    if (demo || connecting || done || closing || cameraStopped)
        return;
    if (child) {
        if (!phonePaused || !streamStalled || !child.running)
            return;
        logline(@"reattaching iPhone without restarting calibration");
        retryAfter = CACurrentMediaTime() + 6;
        connecting = YES;
        cameraButton.enabled = NO;
        cameraButton.title = @"正在重连…";
        detachCamera();
        [self startCamera];
        return;
    }
    connecting = YES;
    cameraButton.enabled = NO;
    cameraButton.title = @"连接中…";
    phase = msg = @"正在连接 iPhone";
    detail = @"正在等待相机画面";
    sub = @"首次使用请允许 TwinTone 访问相机";
    paint();
    [self requestPhonePermission];
}
- (void)requestPhonePermission {
    logline(@"camera requested by user");
    [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo
                             completionHandler:^(BOOL ok) {
                               dispatch_async(dispatch_get_main_queue(), ^{
                                 if (done || closing || !connecting)
                                     return;
                                 if (ok)
                                     [self startCamera];
                                 else
                                     retryPhone(@"未获得相机权限",
                                                @"请在系统设置的「隐私与安全性」中允许相机访问");
                               });
                             }];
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
        if (d.isContinuityCamera && d.connected && (!phoneID || [phoneID isEqual:d.uniqueID])) {
            device = d;
            break;
        }
    if (!device) {
        retryPhone(@"未发现 iPhone", @"请锁定 iPhone 并靠近 Mac，然后点重新连接");
        return;
    }
    NSError *err = nil;
    AVCaptureDeviceInput *in = [AVCaptureDeviceInput deviceInputWithDevice:device error:&err];
    if (!in) {
        retryPhone(@"无法连接 iPhone 相机", @"检查其他应用是否正在使用相机，然后重试");
        return;
    }
    session = [AVCaptureSession new];
    [session beginConfiguration];
    if (![session canAddInput:in]) {
        [session commitConfiguration];
        retryPhone(@"无法打开连续互通相机", @"请检查 iPhone 连接后重试");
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
    if (!camQ)
        camQ = dispatch_queue_create("match.sample", DISPATCH_QUEUE_SERIAL);
    [out setSampleBufferDelegate:self queue:camQ];
    if (![session canAddOutput:out]) {
        [session commitConfiguration];
        retryPhone(@"无法读取相机画面", @"请检查 iPhone 连接后重试");
        return;
    }
    [session addOutput:out];
    [session commitConfiguration];
    phoneID = device.uniqueID;
    activeOutput = out;
    atomic_store(&cameraSource, (uintptr_t)(__bridge void *)out);
    if (!sessionQueue)
        sessionQueue = dispatch_queue_create("local.phone.session", DISPATCH_QUEUE_SERIAL);
    AVCaptureSession *candidate = session;
    dispatch_async(sessionQueue, ^{
      [candidate startRunning];
    });
    dispatch_after(
        dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
          if (connecting && !done && activeOutput == out)
              retryPhone(@"没有收到 iPhone 画面", @"确认手机已锁定并靠近 Mac，再点重新连接");
        });
}
- (void)startEngine {
    NSError *err = nil;
    refresh = [NSTimer scheduledTimerWithTimeInterval:1. / 25
                                              repeats:YES
                                                block:^(NSTimer *timer) {
                                                  [wins.lastObject.contentView setNeedsDisplay:YES];
                                                  if (phonePaused && streamStalled && !connecting &&
                                                      CACurrentMediaTime() >= retryAfter) {
                                                      [self openPhone:nil];
                                                  }
                                                }];
    phase = msg = @"已连接 iPhone";
    detail = sub = @"让两张色卡的四角都入镜";
    paint();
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
        if ([config[@"record"] boolValue])
            return 2;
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
        NSMenuItem *edit = [menu addItemWithTitle:@"编辑" action:nil keyEquivalent:@""];
        edit.submenu = [NSMenu new];
        [edit.submenu addItemWithTitle:@"剪切" action:@selector(cut:) keyEquivalent:@"x"];
        [edit.submenu addItemWithTitle:@"复制" action:@selector(copy:) keyEquivalent:@"c"];
        [edit.submenu addItemWithTitle:@"粘贴" action:@selector(paste:) keyEquivalent:@"v"];
        [edit.submenu addItemWithTitle:@"全选" action:@selector(selectAll:) keyEquivalent:@"a"];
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
        pencils = [[NSImage alloc]
            initWithContentsOfFile:
                [project stringByAppendingPathComponent:@"assets/Colored_Pencils.jpg"]];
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
        showCameraButton(app);
        logline(@"waiting for camera button");
        [NSApp run];
        (void)app;
    }
    return 0;
}
