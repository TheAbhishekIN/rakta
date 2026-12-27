// The person always wins. This notices their own mouse and keys, and Esc pressed twice.
// It never keeps or passes on which keys were pressed.
#import "shared.h"
#import <Carbon/Carbon.h>

static CFMachPortRef tap;
static CGVector moved;                       // how far the person moved the mouse lately
static CFAbsoluteTime moving_since, last_escape, last_told;

static void told(NSString *kind) {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if ([kind isEqualToString:@"took_over"]) {
        if (now - last_told < 0.25) return;
        last_told = now;
    }
    rk_post(@{ @"kind": kind });
}

// Adds up the person's own movements. Rakta moves the pointer too, so where the pointer is says
// nothing. A bump of the desk stays under 12 points.
static BOOL really_moved(double dx, double dy, CFAbsoluteTime now) {
    if (now - moving_since > 0.4) { moved = CGVectorMake(0, 0); moving_since = now; }
    moved.dx += dx;
    moved.dy += dy;
    if (hypot(moved.dx, moved.dy) <= 12) return NO;
    moving_since = 0;
    return YES;
}

// A trackpad keeps scrolling after the fingers left it. Only fingers count.
static BOOL really_scrolled(CGEventRef e) {
    if (CGEventGetIntegerValueField(e, kCGScrollWheelEventMomentumPhase) != 0) return NO;
    return CGEventGetIntegerValueField(e, kCGScrollWheelEventPointDeltaAxis1) != 0
        || CGEventGetIntegerValueField(e, kCGScrollWheelEventPointDeltaAxis2) != 0;
}

// Typing into Rakta's Settings or its key box is not taking over. The bar has no text field.
static BOOL typing_into_settings(void) {
    NSWindow *w = NSApp.active ? NSApp.keyWindow : nil;
    return w && ![w.title isEqualToString:@"Rakta"];
}

static CGEventRef saw(CGEventTapProxy proxy, CGEventType type, CGEventRef e, void *unused) {
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        if (tap) CGEventTapEnable(tap, true);
        return e;
    }
    if (CGEventGetIntegerValueField(e, kCGEventSourceUserData) == RK_OWN_EVENT) return e;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (type == kCGEventKeyDown) {
        if (CGEventGetIntegerValueField(e, kCGKeyboardEventKeycode) == kVK_Escape) {
            if (CGEventGetIntegerValueField(e, kCGKeyboardEventAutorepeat)) return e;
            if (now - last_escape < 0.6) { rk_stop_hands(); last_escape = 0; told(@"stop"); }
            else last_escape = now;
            return e;
        }
        if (!typing_into_settings()) told(@"took_over");
        return e;
    }
    if (type == kCGEventMouseMoved || type == kCGEventLeftMouseDragged) {
        if (really_moved(CGEventGetIntegerValueField(e, kCGMouseEventDeltaX), CGEventGetIntegerValueField(e, kCGMouseEventDeltaY), now)) told(@"took_over");
        return e;
    }
    if (type == kCGEventScrollWheel && !really_scrolled(e)) return e;
    told(@"took_over");
    return e;
}

uint64_t rk_watch_person(void) {
    if (tap && CFMachPortIsValid(tap)) {
        if (!CGEventTapIsEnabled(tap)) CGEventTapEnable(tap, true); // macOS switches it off now and then
        if (CGEventTapIsEnabled(tap)) return 1;
    }
    if (tap) { CFMachPortInvalidate(tap); CFRelease(tap); tap = NULL; }
    CGEventMask mask = CGEventMaskBit(kCGEventMouseMoved) | CGEventMaskBit(kCGEventLeftMouseDown)
        | CGEventMaskBit(kCGEventLeftMouseDragged) | CGEventMaskBit(kCGEventRightMouseDown)
        | CGEventMaskBit(kCGEventScrollWheel) | CGEventMaskBit(kCGEventKeyDown);
    tap = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap, kCGEventTapOptionListenOnly, mask, saw, NULL);
    if (!tap) return 0;
    CFRunLoopSourceRef s = CFMachPortCreateRunLoopSource(NULL, tap, 0);
    CFRunLoopAddSource(CFRunLoopGetMain(), s, kCFRunLoopCommonModes);
    CFRelease(s);
    return 1;
}
