#define main twintoneMain
#import "native/TwinTone.m"
#undef main

@interface FakePhone : App
@property NSInteger requests;
@end
@implementation FakePhone
- (void)requestPhonePermission {
    self.requests++;
}
- (void)startCamera {
    abort();
}
@end

static void enterNumber(NSTextField *field, NSString *input) {
    assert(field.editable && field.window);
    [field selectText:nil];
    NSTextView *editor = (NSTextView *)field.currentEditor;
    assert(editor);
    [editor insertText:input replacementRange:NSMakeRange(0, editor.string.length)];
    assert([actions control:field textView:editor doCommandBySelector:@selector(insertNewline:)]);
    assert(field.currentEditor == nil);
}
static void renderWindow(Scene *v, NSString *name) {
    NSBitmapImageRep *rep = [v bitmapImageRepForCachingDisplayInRect:v.bounds];
    [v cacheDisplayInRect:v.bounds toBitmapImageRep:rep];
    [[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:name
                                                                            atomically:YES];
}
static void press(NSString *key) {
    for (NSControl *v in
         [(controls.subviews ?: @[]) arrayByAddingObjectsFromArray:zoomControls.subviews])
        if ([v.identifier isEqual:key]) {
            [actions press:(NSButton *)v];
            return;
        }
    NSLog(@"Missing test button %@", key);
    abort();
}
int main(int argc, char **argv) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        demo = YES;
        Panel *p = [[Panel alloc] initWithContentRect:NSMakeRect(0, 0, 1108, 590)
                                            styleMask:NSWindowStyleMaskBorderless
                                              backing:NSBackingStoreBuffered
                                                defer:NO];
        Scene *v = [[Scene alloc] initWithFrame:NSMakeRect(0, 0, 1108, 590)];
        v.board = NSMakeRect(24, 100, 660, 429);
        v.idx = 1;
        p.contentView = v;
        wins = [NSMutableArray arrayWithObject:p];
        v.baseWidth = 660;
        addZoomControls();
        assert(NSWidth(v.board) == 495 && [zoomLabel.stringValue isEqual:@"75%"]);
        setScale(10);
        assert(NSWidth(v.board) == 330);
        setScale(120);
        assert(NSWidth(v.board) == 660);
        setScale(75);
        NSRect before = p.frame, beforeBoard = v.board;
        press(@"expand");
        assert(expanded && NSEqualRects(p.frame, v.fullFrame) && scalePercent == 75);
        assert(NSEqualRects(NSOffsetRect(v.board, NSMinX(p.frame), NSMinY(p.frame)),
                            NSOffsetRect(beforeBoard, NSMinX(before), NSMinY(before))));
        [v mouseDown:[NSEvent mouseEventWithType:NSEventTypeLeftMouseDown
                                       location:NSMakePoint(100, 200) modifierFlags:0 timestamp:0
                                   windowNumber:p.windowNumber context:nil eventNumber:1 clickCount:1 pressure:1]];
        [v mouseDragged:[NSEvent mouseEventWithType:NSEventTypeLeftMouseDragged
                                          location:NSMakePoint(180, 245) modifierFlags:0 timestamp:0.1
                                      windowNumber:p.windowNumber context:nil eventNumber:2 clickCount:1 pressure:1]];
        assert(NSMinX(v.board) == NSMinX(beforeBoard) + 80 && NSMinY(v.board) == NSMinY(beforeBoard) + 45);
        assert(NSEqualRects(p.frame, v.fullFrame));
        [v moveBoardTo:NSMakePoint(10000, -10000)];
        assert(NSContainsRect(v.bounds, sidebar(v)) && NSContainsRect(v.bounds, zoomControls.frame));
        assert(NSMaxX(patchRect(v.board)) == NSWidth(v.bounds) && NSMinY(patchRect(v.board)) == 0);
        assert(!NSIntersectsRect(patchRect(v.board), sidebar(v)));
        press(@"smaller");
        assert(scalePercent == 70 && NSWidth(v.board) == 462 && NSContainsRect(v.bounds, zoomControls.frame));
        assert(NSMaxX(patchRect(v.board)) == NSWidth(v.bounds) && NSMinY(patchRect(v.board)) == 0);
        for (NSInteger n = 50; n <= 100; n += 5) {
            setScale(n);
            for (int j = 0; j < 4; j++) {
                [v moveBoardTo:NSMakePoint(j & 1 ? 10000 : -10000, j & 2 ? 10000 : -10000)];
                NSRect r = patchRect(v.board);
                assert(j & 1 ? NSMaxX(r) == NSWidth(v.bounds) : NSMinX(r) == 0);
                assert(j & 2 ? NSMaxY(r) == NSHeight(v.bounds) : NSMinY(r) == 0);
                assert(NSContainsRect(v.bounds, sidebar(v)) && NSContainsRect(v.bounds, zoomControls.frame));
                assert(!NSIntersectsRect(r, sidebar(v)) && !NSIntersectsRect(r, zoomControls.frame));
            }
        }
        Panel *built = [[Panel alloc] initWithContentRect:NSMakeRect(640, -1100, 1693, 1100)
                                                styleMask:NSWindowStyleMaskBorderless
                                                  backing:NSBackingStoreBuffered defer:NO];
        Scene *reference = [[Scene alloc] initWithFrame:NSMakeRect(0, 0, 1693, 1100)];
        reference.baseWidth = 700;
        reference.board = NSMakeRect(24, 100, 700, 455);
        built.contentView = reference;
        [wins insertObject:built atIndex:0];
        NSRect realFrame = v.fullFrame;
        v.fullFrame = v.bounds;
        reference.fullFrame = NSMakeRect(640, -1100, 1693, 1100);
        setScale(75);
        dockPair();
        for (NSNumber *n in @[@50, @90, @75]) {
            setScale(n.integerValue);
            NSRect r = patchRect(reference.board), t = patchRect(v.board);
            assert(NSMaxY(r) == NSHeight(reference.bounds) && NSMinY(t) == 0);
            assert(fabs(NSMidX(r) + 640 - NSMidX(t)) <= 1);
        }
        reference.fullFrame = NSMakeRect(-1693, 0, 1693, 1100);
        dockPair();
        assert(NSMaxX(patchRect(reference.board)) == 1693 && NSMinX(patchRect(v.board)) == 0);
        reference.fullFrame = NSMakeRect(NSWidth(v.bounds), 0, 1693, 1100);
        dockPair();
        assert(NSMinX(patchRect(reference.board)) == 0 && NSMaxX(patchRect(v.board)) == NSWidth(v.bounds));
        assert(NSContainsRect(v.bounds, sidebar(v)) && !NSIntersectsRect(patchRect(v.board), sidebar(v)));
        [wins removeObjectAtIndex:0];
        v.fullFrame = realFrame;
        press(@"expand");
        assert(!expanded && scalePercent == 75 && NSEqualRects(before, p.frame) &&
               NSEqualRects(beforeBoard, v.board));
        FakePhone *phone = [FakePhone new];
        demo = NO;
        showCameraButton(phone);
        assert(!child && !session && phone.requests == 0);
        assert(cameraButton.enabled && !restartButton.enabled);
        for (NSNumber *n in @[ @50, @100, @75 ]) {
            setScale(n.integerValue);
            assert(NSContainsRect(v.bounds, cameraButton.frame));
            assert(NSMidX(cameraButton.frame) == NSMaxX(v.board) + 212);
        }
        if (argc == 3) {
            boards[1] = [[NSImage alloc] initWithContentsOfFile:@(argv[1])];
            NSBitmapImageRep *rep = [v bitmapImageRepForCachingDisplayInRect:v.bounds];
            [v cacheDisplayInRect:v.bounds toBitmapImageRep:rep];
            [[rep representationUsingType:NSBitmapImageFileTypePNG
                               properties:@{}] writeToFile:@(argv[2]) atomically:YES];
        }
        [cameraButton performClick:nil];
        [phone openPhone:nil];
        assert(phone.requests == 1 && connecting && !cameraButton.enabled && !session && !child);
        retryPhone(@"未发现 iPhone", @"点击重试");
        assert([cameraButton.title isEqual:@"重新连接 iPhone"] && cameraButton.enabled);
        [cameraButton performClick:nil];
        assert(phone.requests == 2);
        [cameraButton removeFromSuperview];
        cameraButton = nil;
        connecting = NO;
        restartButton.enabled = YES;
        demo = YES;
        mode = @"white";
        setupControls();
        double n = 0;
        assert(parseField(levelLabel, @"88.81%", &n) && n == 88.81);
        assert(parseField(levelLabel, @"８８．８％", &n) && n == 88.8);
        assert(!parseField(levelLabel, @"100.1", &n) && !parseField(levelLabel, @"14.9", &n));
        assert(!parseField(levelLabel, @"1.2.3", &n));
        assert(!parseField(tintValue, @"", &n) && !parseField(tintValue, @"-101", &n) &&
               !parseField(warmValue, @"5.8", &n));
        enterNumber(levelLabel, @"88.81");
        enterNumber(warmValue, @"−7");
        enterNumber(tintValue, @"+12");
        assert(level == .8881 && brightness.doubleValue == level && warm == -7 && tint == 12 &&
               [mode isEqual:@"white"]);
        if (argc == 4) {
            msg = @"先调内屏亮度，再调外屏白色";
            sub = @"点数字直接输入，回车应用，Tab 换项";
            detail = @"已应用，左右比较白色";
            pairA = @"内屏背光   88.81%";
            renderWindow(v, @(argv[2]));
        }
        press(@"reset");
        assert(level == baseline && !warm && !tint);
        assert(!inNits() && !levelUnit);
        NSArray *curve = @[
            @0, @1, @2.025757, @4.103729, @8.313217, @16.840637, @34.115234, @69.109589, @140,
            @167.93103, @201.434525, @241.622131, @289.827454, @347.650299, @417.009003,
            @500.205566, @600
        ];
        assert(!validCurve(@[ @1, @2 ]) && validCurve(curve));
        NSMutableArray *bad = [curve mutableCopy];
        bad[6] = bad[5];
        assert(!validCurve(bad));
        assert(fabs(fromNits(curve, 400) - .86069241) < .000001);
        for (int i = 1500; i <= 10000; i++) {
            double f = i / 10000.;
            assert(fabs(f - fromNits(curve, toNits(curve, f))) < 1e-8);
        }
        panelCurve = curve;
        setupControls();
        assert(inNits() && levelUnit.selectedSegment == 0);
        assert(!parseField(levelLabel, @"400%", &n) && !parseField(levelLabel, @"601", &n) &&
               !parseField(levelLabel, @"0", &n));
        assert(parseField(levelLabel, @"４００ 尼特", &n) && n == 400);
        enterNumber(levelLabel, @"400");
        assert(fabs(level - .86069241) < .000001);
        double oldLevel = level;
        levelUnit.selectedSegment = 1;
        [actions unitChanged:levelUnit];
        assert([levelLabel.stringValue isEqual:@"86.07%"] && level == oldLevel);
        levelUnit.selectedSegment = 0;
        [actions unitChanged:levelUnit];
        assert([levelLabel.stringValue isEqual:@"400"] && level == oldLevel);
        press(@"level/10");
        assert([levelLabel.stringValue isEqual:@"410"]);
        press(@"level/-1");
        assert([levelLabel.stringValue isEqual:@"409"]);
        assert(fabs(toNits(curve, stepNits(level, 1, NSEventModifierFlagOption)) - 409.1) < .0001);
        enterNumber(levelLabel, @"600");
        press(@"level/1");
        assert(level == 1.);
        enterNumber(levelLabel, @"400 nits");
        if (argc == 5) {
            msg = @"先调内屏亮度，再调外屏白色";
            sub = @"点数字直接输入，回车应用，Tab 换项";
            detail = @"界面预览";
            pairA = @"400.0 尼特 · 86.07%";
            renderWindow(v, @(argv[4]));
        }
        press(@"level/reset");
        assert(level == baseline);
        panelCurve = nil;
        setupControls();
        assert(!inNits() && !levelUnit);
        brightness.doubleValue = .723;
        [actions change:brightness];
        assert(level == .723);
        press(@"level/reset");
        assert(level == baseline);
        baseline = level = .9037;
        assert(adjustedLevel(level, 1, NSEventModifierFlagOption, .15) == .9047);
        assert(adjustedLevel(level, -1, NSEventModifierFlagOption, .15) == .9027);
        assert(adjustedLevel(.9998, 1, NSEventModifierFlagOption, .15) == 1.);
        assert(adjustedLevel(.1501, -1, NSEventModifierFlagOption, .15) == .15);
        press(@"level/-10");
        assert(fabs(level - .8037) < .00001);
        press(@"level/1");
        assert(fabs(level - .8137) < .00001 && [levelLabel.stringValue isEqual:@"81.37%"]);
        press(@"level/-1");
        press(@"level/10");
        assert(level == baseline && brightness.doubleValue == level);
        press(@"level/10");
        assert(level == 1.0);
        for (int i = 0; i < 10; i++)
            press(@"level/-10");
        assert(level == .15);
        press(@"level/reset");
        assert(level == baseline && !warm && !tint);
        press(@"warm/-10");
        press(@"warm/1");
        press(@"tint/10");
        press(@"tint/-1");
        assert(warm == -9 && tint == 9);
        press(@"warm/reset");
        assert(warm == 0 && tint == 9);
        for (int i = 0; i < 15; i++)
            press(@"warm/10");
        assert(warm == 100);
        press(@"tint/reset");
        assert(tint == 0 && warm == 100);
        press(@"reset");
        assert(!warm && !tint);
        press(@"warm/-10");
        press(@"tint/1");
        msg = @"微调外屏，直到两边的纸白一致";
        sub = @"实时应用";
        assert(warm == -10 && tint == 1);
        press(@"remeasure");
        assert(warmValue.integerValue == -10 && tintValue.integerValue == 1);
        [tintValue selectText:nil];
        NSTextView *lastEditor = (NSTextView *)tintValue.currentEditor;
        assert(lastEditor);
        [lastEditor insertText:@"-6" replacementRange:NSMakeRange(0, lastEditor.string.length)];
        pencils = [[NSImage alloc] initWithContentsOfFile:@"assets/Colored_Pencils.jpg"];
        assert(pencils.isValid);
        press(@"confirm");
        assert(tint == -6);
        assert(comparisonImage == PencilPhoto && imageSelector.selectedSegment == PencilPhoto);
        nextImage();
        assert(comparisonImage == ColorChart && imageSelector.selectedSegment == ColorChart);
        imageSelector.selectedSegment = WhiteField;
        [actions imageChanged:imageSelector];
        assert(comparisonImage == WhiteField);
        nextImage();
        assert(comparisonImage == PencilPhoto && [choice isEqual:@"after"]);
        assert([mode isEqual:@"result"]);
        assert([choice isEqual:@"after"] && [saveButton.title isEqual:@"保存自动校色"]);
        press(@"gray");
        assert([saveButton.title isEqual:@"保存灰阶"]);
        press(@"original");
        assert([saveButton.title isEqual:@"保存原颜色"]);
        press(@"paper");
        assert([saveButton.title isEqual:@"保存纸白调整"]);
        press(@"after");
        assert([saveButton.title isEqual:@"保存自动校色"]);
        if (argc == 4) {
            pic = [[NSImage alloc] initWithContentsOfFile:@(argv[1])];
            msg = @"独立色卡误差 · 越低越好";
            sub = @"纸白  4.21     自动校色  4.92";
            scores = @{@"original" : @5.21, @"paper" : @4.98, @"gray" : @4.21, @"after" : @4.92};
            msg = @"独立色卡误差 · 越低越好";
            sub = @"切换配置对比，保存当前选项";
            choice = @"gray";
            setupControls();
            detail = @"实测推荐  灰阶";
            renderWindow(v, @(argv[3]));
            NSRect oldWindow = p.frame, oldBoard = v.board;
            press(@"expand");
            assert(expanded && NSContainsRect(v.bounds, controls.frame));
            assert(NSContainsRect(v.bounds, zoomControls.frame));
            assert([choice isEqual:@"gray"]);
            renderWindow(v, [@(argv[3]) stringByAppendingString:@".full.png"]);
            press(@"expand");
            assert(NSEqualRects(oldWindow, p.frame) && NSEqualRects(oldBoard, v.board));
        }
        samePaper = YES;
        setupControls();
        if (argc == 4)
            renderWindow(v, [@(argv[3]) stringByAppendingString:@".three.png"]);
        press(@"gray");
        assert([saveButton.title isEqual:@"保存灰阶"]);
        press(@"paper");
        assert([saveButton.title isEqual:@"保存原颜色"]);
        press(@"restart");
        assert([mode isEqual:@"white"] && !warm && !tint && level == baseline);
        return 0;
    }
}
