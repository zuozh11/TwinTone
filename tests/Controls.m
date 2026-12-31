#define main twintoneMain
#import "native/TwinTone.m"
#undef main
static void press(NSString *key) {
    for (NSControl *v in [controls.subviews arrayByAddingObjectsFromArray:zoomControls.subviews])
        if ([v.identifier isEqual:key]) {
            [actions press:(NSButton *)v];
            return;
        }
    abort();
}
int main() {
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
        mode = @"white";
        setupControls();
        brightness.doubleValue = .723;
        [actions change:brightness];
        assert(level == .723);
        press(@"level/reset");
        assert(level == baseline);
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
        press(@"confirm");
        assert([mode isEqual:@"result"]);
        press(@"restart");
        assert([mode isEqual:@"white"] && !warm && !tint && level == baseline);
        return 0;
    }
}
