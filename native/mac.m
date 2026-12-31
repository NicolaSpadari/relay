// What Blood's window toolkit does not offer on the Mac: right clicks, dropped files, the window's
// place on screen, and hiding instead of quitting when the window is closed.
#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#import <UserNotifications/UserNotifications.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <stdatomic.h>
#include <stdint.h>
#include <time.h>

enum { EV_RIGHT = 1, EV_DROP = 2, EV_DRAG_IN = 3, EV_DRAG_OUT = 4, EV_SETTINGS = 5, EV_ABOUT = 6 };

static NSMutableArray<NSDictionary *> *g_events; // main thread only
static _Atomic uint64_t g_woken; // when the window was last woken
static __weak NSWindow *g_window;
static atomic_bool g_denied;
static atomic_bool g_allowed;
static NSString *g_hint, *g_next_hint, *g_peek, *g_next_peek;

static void wake_window(void) {
    @autoreleasepool {
        atomic_store(&g_woken, clock_gettime_nsec_np(CLOCK_UPTIME_RAW));
        [NSApp postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined location:NSZeroPoint modifierFlags:0 timestamp:0
                                        windowNumber:0 context:nil subtype:0 data1:0 data2:0] atStart:NO];
    }
}

static _Atomic uint64_t g_due; // when the next wake is planned, or 0

static void wake_if_due(uint64_t due) {
    if (atomic_compare_exchange_strong(&g_due, &due, 0)) wake_window();
}

// Lets the window loop run once, at most `ms` from now. News that arrives in a burst shares one
// wake, because every wake that finds news costs a redraw. Safe from any thread.
void relay_mac_wake(uint32_t ms) {
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint64_t want = now + ms * NSEC_PER_MSEC, next_frame = atomic_load(&g_woken) + 16 * NSEC_PER_MSEC;
    if (want < next_frame) want = next_frame;
    uint64_t due = atomic_load(&g_due);
    while (due == 0 || want < due) {
        if (!atomic_compare_exchange_weak(&g_due, &due, want)) continue;
        if (want <= now) wake_if_due(want);
        else dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(want - now)), dispatch_get_main_queue(), ^{ wake_if_due(want); });
        return;
    }
}

static void push(int kind, NSView *view, NSPoint in_window, NSArray<NSString *> *paths) {
    NSPoint p = [view convertPoint:in_window fromView:nil];
    double y = view.isFlipped ? p.y : view.bounds.size.height - p.y;
    if (g_events.count > 64) [g_events removeObjectAtIndex:0];
    [g_events addObject:@{@"k": @(kind), @"x": @(p.x), @"y": @(y), @"p": paths ?: @[]}];
    wake_window();
}

static void right_down(NSView *self, SEL _cmd, NSEvent *e) {
    (void)_cmd;
    push(EV_RIGHT, self, e.locationInWindow, nil);
}

static NSArray<NSString *> *file_paths(id<NSDraggingInfo> info) {
    NSArray<NSURL *> *urls = [info.draggingPasteboard readObjectsForClasses:@[NSURL.class]
                                                                    options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    NSMutableArray *out = [NSMutableArray array];
    for (NSURL *u in urls) {
        BOOL dir = NO;
        if (u.path && [NSFileManager.defaultManager fileExistsAtPath:u.path isDirectory:&dir] && !dir) [out addObject:u.path];
    }
    return out;
}

static NSDragOperation drag_in(NSView *self, SEL _cmd, id<NSDraggingInfo> info) {
    (void)_cmd;
    if (file_paths(info).count == 0) return NSDragOperationNone;
    push(EV_DRAG_IN, self, info.draggingLocation, nil);
    return NSDragOperationCopy;
}

static void drag_out(NSView *self, SEL _cmd, id<NSDraggingInfo> info) {
    (void)_cmd;
    push(EV_DRAG_OUT, self, info ? info.draggingLocation : NSZeroPoint, nil);
}

static BOOL drop(NSView *self, SEL _cmd, id<NSDraggingInfo> info) {
    (void)_cmd;
    NSArray *paths = file_paths(info);
    push(paths.count ? EV_DROP : EV_DRAG_OUT, self, info.draggingLocation, paths);
    return paths.count > 0;
}

// Closing hides the app, so notifications keep coming. Command+Q still quits.
static BOOL should_close(id self, SEL _cmd, NSWindow *w) {
    (void)self; (void)_cmd; (void)w;
    [NSApp hide:nil];
    return NO;
}

@interface RelayMenu : NSObject
@end
@implementation RelayMenu
- (void)choose:(NSMenuItem *)item {
    [g_events addObject:@{@"k": @(item.tag), @"x": @0, @"y": @0, @"p": @[]}];
    wake_window();
}
@end

// Our items at the top of the app's own menu.
static void add_menu(void) {
    static RelayMenu *owner;
    NSMenu *menu = [NSApp.mainMenu itemAtIndex:0].submenu;
    if (owner || !menu) return;
    owner = [RelayMenu new];
    NSMenuItem *about = [[NSMenuItem alloc] initWithTitle:@"About Relay" action:@selector(choose:) keyEquivalent:@""];
    NSMenuItem *settings = [[NSMenuItem alloc] initWithTitle:@"Settings…" action:@selector(choose:) keyEquivalent:@","];
    about.tag = EV_ABOUT;
    settings.tag = EV_SETTINGS;
    about.target = settings.target = owner;
    NSArray *items = @[about, NSMenuItem.separatorItem, settings, NSMenuItem.separatorItem];
    for (NSUInteger i = 0; i < items.count; i++) [menu insertItem:items[i] atIndex:(NSInteger)i];
}

int32_t relay_mac_dark(void) {
    @autoreleasepool {
        // The app's own appearance may be set by hand, so this asks for the one of the Mac.
        return [[NSUserDefaults.standardUserDefaults stringForKey:@"AppleInterfaceStyle"] isEqualToString:@"Dark"] ? 1 : 0;
    }
}

void relay_mac_sound(void) { @autoreleasepool { [[NSSound soundNamed:@"Ping"] play]; } }

uint64_t relay_mac_version(uint8_t *out, size_t cap) {
    @autoreleasepool {
        NSData *d = [NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"] dataUsingEncoding:NSUTF8StringEncoding];
        if (d.length > cap) return 0;
        [d getBytes:out length:d.length];
        return d.length;
    }
}

void relay_mac_about(const uint8_t *version, size_t version_len, const uint8_t *about, size_t about_len) {
    @autoreleasepool {
        NSString *said = [[NSString alloc] initWithBytes:version length:version_len encoding:NSUTF8StringEncoding];
        NSString *words = [[NSString alloc] initWithBytes:about length:about_len encoding:NSUTF8StringEncoding];
        [NSApp activateIgnoringOtherApps:YES];
        [NSApp orderFrontStandardAboutPanelWithOptions:@{
            NSAboutPanelOptionApplicationName: @"Relay",
            NSAboutPanelOptionApplicationVersion: said,
            NSAboutPanelOptionVersion: @"",
            NSAboutPanelOptionCredits: [[NSAttributedString alloc] initWithString:words attributes:@{NSFontAttributeName: [NSFont systemFontOfSize:11], NSForegroundColorAttributeName: NSColor.secondaryLabelColor}],
        }];
    }
}

void relay_mac_icon(uint32_t side, uint8_t *out, size_t cap) {
    @autoreleasepool {
        if (cap < (size_t)side * side * 4) return;
        NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:side pixelsHigh:side bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:side * 4 bitsPerPixel:32];
        NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
        [NSApp.applicationIconImage drawInRect:NSMakeRect(0, 0, side, side)];
        [NSGraphicsContext.currentContext flushGraphics];
        for (size_t i = 0; i < (size_t)side * side; i++) {
            const uint8_t *p = rep.bitmapData + i * 4;
            for (int c = 0; c < 3; c++) out[i * 4 + c] = p[3] ? (uint8_t)MIN(255, p[c] * 255 / p[3]) : 0;
            out[i * 4 + 3] = p[3];
        }
    }
}

static NSView *drawing_view(NSView *v) {
    if ([NSStringFromClass(v.class) isEqualToString:@"UiMetalView"]) return v;
    for (NSView *s in v.subviews) { NSView *hit = drawing_view(s); if (hit) return hit; }
    return nil;
}

static void read_permission(void) {
    [UNUserNotificationCenter.currentNotificationCenter getNotificationSettingsWithCompletionHandler:^(UNNotificationSettings *s) {
        BOOL allowed = s.authorizationStatus == UNAuthorizationStatusAuthorized || s.authorizationStatus == UNAuthorizationStatusProvisional;
        atomic_store(&g_denied, s.authorizationStatus == UNAuthorizationStatusDenied);
        atomic_store(&g_allowed, allowed);
        relay_mac_wake(0);
    }];
}

// macOS keeps the notifications of the app in front to itself unless its delegate asks for them, and the toolkit's does
// not. Relay already leaves out what is on screen. Added before the delegate is in use, because macOS looks only then.
static void present(id self, SEL _cmd, UNUserNotificationCenter *center, UNNotification *note, void (^done)(UNNotificationPresentationOptions)) {
    (void)self; (void)_cmd; (void)center; (void)note;
    done(UNNotificationPresentationOptionBanner | UNNotificationPresentationOptionList);
}

__attribute__((constructor)) static void show_in_front(void) {
    Class c = objc_getClass("BloodDesktopNotifDelegate");
    if (c) class_addMethod(c, @selector(userNotificationCenter:willPresentNotification:withCompletionHandler:), (IMP)present, "v@:@@@?");
}

// Returns 1 once the window is found and set up. Call from the main thread after it opens.
int32_t relay_mac_attach(void) {
    @autoreleasepool {
        if (g_window) return 1;
        for (NSWindow *w in NSApp.windows) {
            NSView *view = w.contentView ? drawing_view(w.contentView) : nil;
            if (!view) continue;
            g_events = [NSMutableArray array];
            g_window = w;
            add_menu();
            Class c = view.class;
            class_replaceMethod(c, @selector(rightMouseDown:), (IMP)right_down, "v@:@");
            class_replaceMethod(c, @selector(draggingEntered:), (IMP)drag_in, "Q@:@");
            class_replaceMethod(c, @selector(draggingExited:), (IMP)drag_out, "v@:@");
            class_replaceMethod(c, @selector(performDragOperation:), (IMP)drop, "c@:@");
            // Two full-size buffers are enough; the toolkit asks for three.
            if ([view.layer isKindOfClass:CAMetalLayer.class]) ((CAMetalLayer *)view.layer).maximumDrawableCount = 2;
            [NSNotificationCenter.defaultCenter addObserverForName:NSWindowDidChangeOcclusionStateNotification object:w queue:nil
                                                        usingBlock:^(NSNotification *n) { (void)n; relay_mac_wake(0); }];
            [view registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
            if (w.delegate) class_replaceMethod([(NSObject *)w.delegate class], @selector(windowShouldClose:), (IMP)should_close, "c@:@");
            if (NSBundle.mainBundle.bundleIdentifier) {
                // Asked at once: the first message would otherwise be lost to the question, and the Dock shows no number without it.
                [UNUserNotificationCenter.currentNotificationCenter requestAuthorizationWithOptions:UNAuthorizationOptionAlert | UNAuthorizationOptionBadge | UNAuthorizationOptionSound
                                                                                  completionHandler:^(BOOL granted, NSError *error) { (void)granted; (void)error; read_permission(); }];
                // It can change in System Settings while the app runs.
                [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationDidBecomeActiveNotification object:nil queue:nil
                                                            usingBlock:^(NSNotification *n) { (void)n; read_permission(); }];
            }
            return 1;
        }
        return 0;
    }
}

NSView *relay_mac_canvas(void) { return g_window.contentView ? drawing_view(g_window.contentView) : nil; }

// Takes the oldest event. Paths are separated by newlines. Returns its kind, or 0 for none.
int32_t relay_mac_next(double *x, double *y, uint8_t *buf, size_t cap, uint64_t *len) {
    @autoreleasepool {
        *len = 0;
        NSDictionary *e = g_events.firstObject;
        if (!e) return 0;
        [g_events removeObjectAtIndex:0];
        *x = [e[@"x"] doubleValue];
        *y = [e[@"y"] doubleValue];
        NSData *d = [[(NSArray *)e[@"p"] componentsJoinedByString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
        if (d.length <= cap) { memcpy(buf, d.bytes, d.length); *len = d.length; }
        return [e[@"k"] intValue];
    }
}

static NSString *screen_id(NSScreen *s) {
    CFUUIDRef u = CGDisplayCreateUUIDFromDisplayID([s.deviceDescription[@"NSScreenNumber"] unsignedIntValue]);
    if (!u) return @"";
    NSString *out = CFBridgingRelease(CFUUIDCreateString(NULL, u));
    CFRelease(u);
    return out;
}

// Where the window is, relative to its display. Returns the length of the display's id, or 0.
int32_t relay_mac_frame(double *x, double *y, double *w, double *h, uint8_t *buf, size_t cap) {
    @autoreleasepool {
        NSWindow *win = g_window;
        if (!win.screen || (win.styleMask & NSWindowStyleMaskFullScreen)) return 0;
        NSData *d = [screen_id(win.screen) dataUsingEncoding:NSUTF8StringEncoding];
        if (d.length == 0 || d.length > cap) return 0;
        NSRect f = win.frame, s = win.screen.frame;
        *x = f.origin.x - s.origin.x; *y = f.origin.y - s.origin.y; *w = f.size.width; *h = f.size.height;
        memcpy(buf, d.bytes, d.length);
        return (int32_t)d.length;
    }
}

// Where to open the window so it is back in its old place. Returns 0 when its display is gone or
// that place is off screen.
int32_t relay_mac_origin(double *x, double *y, double h, const uint8_t *display, size_t len) {
    @autoreleasepool {
        NSString *want = [[NSString alloc] initWithBytes:display length:len encoding:NSUTF8StringEncoding];
        for (NSScreen *s in NSScreen.screens) {
            if (![screen_id(s) isEqualToString:want]) continue;
            NSPoint at = NSMakePoint(s.frame.origin.x + *x, s.frame.origin.y + *y);
            // The title bar has to stay reachable.
            if (!NSPointInRect(NSMakePoint(at.x + 60, at.y + h - 20), s.frame)) return 0;
            *x = at.x; *y = at.y;
            return 1;
        }
        return 0;
    }
}

// 0 while the window is hidden or completely covered, when drawing it would be wasted.
int32_t relay_mac_visible(void) {
    NSWindow *w = g_window;
    return !w || (w.occlusionState & NSWindowOcclusionStateVisible) ? 1 : 0;
}

static int32_t g_pointing, g_next_pointing;
void relay_mac_point(int32_t on) { g_next_pointing = on; }
void relay_mac_drawn(void) { g_pointing = g_next_pointing; g_hint = g_next_hint; g_peek = g_next_peek; }
int32_t relay_mac_pointing(void) { return g_pointing; }

int32_t relay_mac_notifications_allowed(void) { return atomic_load(&g_allowed) ? 1 : 0; }

void relay_mac_hint(const uint8_t *s, size_t n) { g_next_hint = n ? [[NSString alloc] initWithBytes:s length:n encoding:NSUTF8StringEncoding] : nil; }

void relay_mac_peek(const uint8_t *s, size_t n) { g_next_peek = n ? [[NSString alloc] initWithBytes:s length:n encoding:NSUTF8StringEncoding] : nil; }

// Who the last drawing found under the pointer, and where that is.
uint64_t relay_mac_peeked(uint8_t *out, size_t cap, double *x, double *y) {
    @autoreleasepool {
        NSData *d = [g_peek dataUsingEncoding:NSUTF8StringEncoding];
        if (!d || d.length > cap) return 0;
        NSPoint p = g_window.mouseLocationOutsideOfEventStream;
        *x = p.x; *y = g_window.contentView.bounds.size.height - p.y;
        memcpy(out, d.bytes, d.length);
        return d.length;
    }
}

// The Mac's own tooltip: it is never cut by the edges of what it belongs to.
void relay_mac_show_hint(void) {
    @autoreleasepool {
        static dispatch_once_t once;
        dispatch_once(&once, ^{ [NSUserDefaults.standardUserDefaults registerDefaults:@{@"NSInitialToolTipDelay": @250}]; });
        NSView *view = g_window ? drawing_view(g_window.contentView) : nil;
        if (view && view.toolTip != g_hint && ![view.toolTip isEqualToString:g_hint]) view.toolTip = g_hint;
    }
}

// The caret, over the drawing: the system fades it by itself. Whole for half a second after each call, then out and in
// every half second.
void relay_mac_caret(double x, double y, double w, double h, int32_t dark) {
    @autoreleasepool {
        static CALayer *caret;
        NSView *root = g_window.contentView;
        if (!root.layer) return;
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        if (!caret) {
            caret = [CALayer layer];
            caret.zPosition = 999;
            [root.layer addSublayer:caret];
        }
        [caret removeAnimationForKey:@"fade"];
        caret.hidden = w <= 0;
        if (w > 0) {
            // Between two pixels it would be a blur.
            double px = g_window.backingScaleFactor;
            x = floor(x * px) / px; w = round(w * px) / px;
            y = round(y * px) / px;
            caret.frame = CGRectMake(x, root.layer.geometryFlipped || root.isFlipped ? y : root.bounds.size.height - y - h, w, h);
            caret.backgroundColor = [NSColor colorWithSRGBRed:dark ? 0.925 : 0.11 green:dark ? 0.925 : 0.11 blue:dark ? 0.945 : 0.13 alpha:1].CGColor;
            double fade = NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion ? 0.001 : 0.2;
            CAMediaTimingFunction *ease = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut], *flat = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear];
            CAKeyframeAnimation *go = [CAKeyframeAnimation animationWithKeyPath:@"opacity"];
            go.values = @[@1, @0, @0, @1, @1];
            go.keyTimes = @[@0, @(fade), @0.5, @(0.5 + fade), @1];
            go.timingFunctions = @[ease, flat, ease, flat];
            go.duration = 1;
            go.repeatCount = HUGE_VALF;
            go.removedOnCompletion = NO;
            go.beginTime = CACurrentMediaTime() + 0.5;
            [caret addAnimation:go forKey:@"fade"];
        }
        [CATransaction commit];
    }
}

int32_t relay_mac_notifications_denied(void) { return atomic_load(&g_denied) ? 1 : 0; }

void relay_mac_activate(void) { [NSApp activateIgnoringOtherApps:YES]; [g_window makeKeyAndOrderFront:nil]; }

// Test only: drops a file on the window the way AppKit would.
@interface RelayDrop : NSObject
@property NSPasteboard *draggingPasteboard;
@property NSPoint draggingLocation;
@end
@implementation RelayDrop
@end

void relay_mac_test_drop(double x, double y, const uint8_t *path, size_t len) {
    @autoreleasepool {
        id v = drawing_view(g_window.contentView);
        RelayDrop *d = [RelayDrop new];
        d.draggingPasteboard = [NSPasteboard pasteboardWithUniqueName];
        d.draggingLocation = NSMakePoint(x, ((NSView *)v).bounds.size.height - y);
        NSString *p = [[NSString alloc] initWithBytes:path length:len encoding:NSUTF8StringEncoding];
        [d.draggingPasteboard writeObjects:@[[NSURL fileURLWithPath:p]]];
        if ([v draggingEntered:(id)d] != NSDragOperationNone) [v performDragOperation:(id)d];
        [d.draggingPasteboard releaseGlobally];
    }
}

// Test only: a real right click, sent through AppKit.
void relay_mac_test_right(double x, double y) {
    @autoreleasepool {
        NSWindow *w = g_window;
        NSView *v = drawing_view(w.contentView);
        for (int i = 0; i < 2; i++)
            [NSApp postEvent:[NSEvent mouseEventWithType:i ? NSEventTypeRightMouseUp : NSEventTypeRightMouseDown
                                                location:NSMakePoint(x, v.bounds.size.height - y) modifierFlags:0
                                               timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:w.windowNumber
                                                 context:nil eventNumber:0 clickCount:1 pressure:1] atStart:NO];
    }
}

// The file of the system's italic opens at the size of titles, thin and tight, and its weight can't be chosen. The system's
// own descriptors follow the size and the weight, so the toolkit gets those for the two names `main.blood` asks for.
CFArrayRef CTFontManagerCreateFontDescriptorsFromURL(CFURLRef url) {
    static CFArrayRef (*real)(CFURLRef);
    if (!real) real = (CFArrayRef (*)(CFURLRef))dlsym(RTLD_NEXT, "CTFontManagerCreateFontDescriptorsFromURL");
    NSString *name = ((__bridge NSURL *)url).path;
    BOOL bold = [name isEqualToString:@"/system/bold-italic"];
    if (bold || [name isEqualToString:@"/system/italic"]) {
        NSFont *plain = [NSFont systemFontOfSize:14 weight:bold ? NSFontWeightBold : NSFontWeightRegular];
        NSFontDescriptor *italic = [plain.fontDescriptor fontDescriptorWithSymbolicTraits:NSFontDescriptorTraitItalic | (bold ? NSFontDescriptorTraitBold : 0)];
        return italic ? CFBridgingRetain(@[italic]) : NULL;
    }
    return real ? real(url) : NULL;
}
