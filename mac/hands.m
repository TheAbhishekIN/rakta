// Rakta's hands: clicks, keys, scrolling, menus and opening apps.
//
// Each action first tries the app's own accessibility action, which leaves the person's mouse
// alone. Only when that is not possible does it use the real mouse and keyboard.
// Every action answers nil when it worked, or one sentence that says what went wrong.
// rk_stop_hands ends whatever is running, right away.
#import "shared.h"
#import <Carbon/Carbon.h>
#import <IOKit/hidsystem/ev_keymap.h>
#include <stdatomic.h>

static NSString *const STOPPED = @"stopped";
static NSString *const PASSWORD = @"That is a password field. The person has to type it.";
static NSString *const UNSURE = @"The app did not answer in time, so this may not have worked. Look at the screen before trying again.";

static dispatch_queue_t hands;
static _Atomic uint64_t turn;             // goes up on every stop
static _Atomic uint64_t speed = 4000;     // points per second
static _Atomic int held_button;           // 0 none, 1 left, 2 right
// macOS throws away normal clicks and keys, without a word, while the person allows Rakta only
// for some apps. Then they go straight to the app instead. 0 when the normal way works.
static pid_t straight_to;
static CGWindowID straight_window;
static const char *way = "";              // how the last step was done, for the log

static void let_go_at_exit(void);
static void ready(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        hands = dispatch_queue_create("rakta.hands", DISPATCH_QUEUE_SERIAL);
        atexit(let_go_at_exit);
    });
}
void rk_stop_hands(void) { atomic_fetch_add(&turn, 1); }
void rk_set_pointer_speed(uint64_t s) { atomic_store(&speed, s < 300 ? 300 : s); }

// One action: when it began, and the app it is meant for.
typedef struct { uint64_t turn; pid_t app; } Go;
static BOOL stopped(Go g) { return atomic_load(&turn) != g.turn; }
static BOOL rest(Go g, double seconds) {
    CFAbsoluteTime end = CFAbsoluteTimeGetCurrent() + seconds;
    while (!stopped(g) && CFAbsoluteTimeGetCurrent() < end) usleep(4000);
    return !stopped(g);
}

#pragma mark - The app in front

static pid_t front_app(void) { return NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier; }

static BOOL wait_for_front(Go g, pid_t app, double seconds) {
    CFAbsoluteTime end = CFAbsoluteTimeGetCurrent() + seconds;
    while (front_app() != app) {
        if (stopped(g) || CFAbsoluteTimeGetCurrent() > end) return NO;
        usleep(20000);
    }
    return YES;
}

// While Rakta's Settings window is in front, keys would go to Rakta. Hands the Mac back first.
static NSString *give_back_front(Go g) {
    __block BOOL mine = NO;
    dispatch_sync(dispatch_get_main_queue(), ^{
        mine = NSApp.active;
        NSRunningApplication *app = mine ? [NSRunningApplication runningApplicationWithProcessIdentifier:g.app] : nil;
        if (!app) return;
        if (@available(macOS 14.0, *)) [NSApp yieldActivationToApplication:app];
        [app activateWithOptions:0];
    });
    if (!mine || !g.app || wait_for_front(g, g.app, 1)) return nil;
    return stopped(g) ? STOPPED : @"The app could not be brought to the front.";
}

#pragma mark - The mouse

static void post(CGEventRef e) {
    if (!e) return;
    CGEventSetIntegerValueField(e, kCGEventSourceUserData, RK_OWN_EVENT);
    if (straight_to) CGEventPostToPid(straight_to, e); else CGEventPost(kCGHIDEventTap, e);
    CFRelease(e);
}
static CGPoint pointer(void) {
    CGEventRef e = CGEventCreate(NULL);
    CGPoint p = CGEventGetLocation(e);
    CFRelease(e);
    return p;
}
static void mouse(CGEventType type, CGPoint p, CGMouseButton b, int count) {
    CGEventRef e = CGEventCreateMouseEvent(NULL, type, p, b);
    if (!e) return;
    CGEventSetIntegerValueField(e, kCGMouseEventClickState, count);
    if (straight_to && straight_window) {
        CGEventSetIntegerValueField(e, kCGMouseEventWindowUnderMousePointer, straight_window);
        CGEventSetIntegerValueField(e, kCGMouseEventWindowUnderMousePointerThatCanHandleThisEvent, straight_window);
    }
    post(e);
}
static void hold(CGPoint p, BOOL right, int count) {
    atomic_store(&held_button, right ? 2 : 1);
    mouse(right ? kCGEventRightMouseDown : kCGEventLeftMouseDown, p, right ? kCGMouseButtonRight : kCGMouseButtonLeft, count);
}
static void let_go(CGPoint p, int count) {
    int b = atomic_exchange(&held_button, 0);
    if (b) mouse(b == 2 ? kCGEventRightMouseUp : kCGEventLeftMouseUp, p, b == 2 ? kCGMouseButtonRight : kCGMouseButtonLeft, count);
}
// Quitting in the middle of a drag must not leave the button down.
static void let_go_at_exit(void) { let_go(pointer(), 1); }

static CGWindowID window_at(CGPoint p, pid_t app);

static BOOL glide(Go g, CGPoint to, CGEventType type) {
    if (straight_to) { // the pointer itself stays where it is
        straight_window = window_at(to, straight_to);
        mouse(type, to, kCGMouseButtonLeft, 0);
        return rest(g, 0.03);
    }
    CGPoint from = pointer();
    double far = hypot(to.x - from.x, to.y - from.y);
    int steps = (int)MAX(1, MIN(90, far / atomic_load(&speed) * 120));
    for (int i = 1; i <= steps; i++) {
        double t = (double)i / steps;
        t = t * t * (3 - 2 * t);
        mouse(type, CGPointMake(from.x + (to.x - from.x) * t, from.y + (to.y - from.y) * t), kCGMouseButtonLeft, 0);
        if (!rest(g, 1.0 / 120)) return NO;
    }
    return YES;
}

static NSString *click(Go g, CGPoint p, BOOL right, int count) {
    if (!glide(g, p, kCGEventMouseMoved) || !rest(g, 0.05)) return STOPPED; // some buttons only appear under the mouse
    CGPoint here = pointer();
    if (!straight_to && hypot(here.x - p.x, here.y - p.y) > 6) return @"The mouse did not get there, so nothing was clicked.";
    way = "mouse";
    for (int i = 1; i <= count; i++) {
        hold(p, right, i);
        usleep(40000);
        let_go(p, i);
        if (!rest(g, 0.03)) return STOPPED;
    }
    return nil;
}

// A drag that is stopped half way goes back to where it began, so nothing is dropped by accident.
static NSString *drag(Go g, CGPoint a, CGPoint b) {
    if (!glide(g, a, kCGEventMouseMoved)) return STOPPED;
    hold(a, NO, 1);
    BOOL ok = rest(g, 0.08) && glide(g, b, kCGEventLeftMouseDragged) && rest(g, 0.08);
    if (!ok) {
        CGPoint here = pointer();
        for (int i = 1; i <= 4; i++) {
            mouse(kCGEventLeftMouseDragged, CGPointMake(here.x + (a.x - here.x) * i / 4, here.y + (a.y - here.y) * i / 4), kCGMouseButtonLeft, 0);
            usleep(8000);
        }
    }
    let_go(ok ? b : a, 1);
    return ok ? nil : STOPPED;
}

static NSString *scroll(Go g, CGPoint at, BOOL has_place, int lines, int across) {
    if (has_place && !glide(g, at, kCGEventMouseMoved)) return STOPPED;
    int steps = MAX(1, MAX(abs(lines), abs(across)));
    for (int i = 0; i < steps; i++) {
        int dy = i < abs(lines) ? (lines > 0 ? -40 : 40) : 0, dx = i < abs(across) ? (across > 0 ? -40 : 40) : 0;
        CGEventRef e = CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitPixel, 2, dy, dx);
        if (e && straight_to && has_place) CGEventSetLocation(e, at);
        post(e);
        if (!rest(g, 0.008)) return STOPPED;
    }
    return nil;
}

// Rakta's own windows are not in its picture, so a click could land on one by accident.
// While it acts, they let the mouse through. Actions are counted, so the end of one cannot
// bring the windows back in the middle of the next. Main thread only.
static int acting;
static NSMutableSet<NSWindow *> *aside;

static void step_aside(void) {
    dispatch_sync(dispatch_get_main_queue(), ^{
        if (!aside) aside = [NSMutableSet set];
        acting++;
        for (NSWindow *w in NSApp.windows) {
            BOOL ours = w.visible && w.title.length && ![w.title hasPrefix:@"Item-"]; // "Item-0" is the menu bar icon
            if (!ours || w.ignoresMouseEvents) continue;
            w.ignoresMouseEvents = YES;
            [aside addObject:w];
        }
    });
}
static void step_back(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (--acting > 0) return;
        for (NSWindow *w in aside) w.ignoresMouseEvents = NO;
        [aside removeAllObjects];
    });
}

#pragma mark - Pressing without the mouse

typedef enum { PRESSED, NOT_SURE, CANNOT } Press;

static BOOL menu_is_open(pid_t pid) {
    AXUIElementRef app = rk_copy_app(pid);
    id children = rk_ax(app, kAXChildrenAttribute);
    CFRelease(app);
    if (![children isKindOfClass:NSArray.class]) return NO;
    for (id c in children) if ([rk_ax((__bridge AXUIElementRef)c, kAXRoleAttribute) isEqual:@"AXMenu"]) return YES;
    return NO;
}

// An app that does not answer may still have done it, so pressing again with the mouse is not safe.
static Press perform(Go g, AXUIElementRef e, CFStringRef action) {
    AXUIElementSetMessagingTimeout(e, 2);
    AXError err = AXUIElementPerformAction(e, action);
    way = "accessibility";
    if (err == kAXErrorSuccess) return PRESSED;
    if (err != kAXErrorCannotComplete) return CANNOT;
    return menu_is_open(g.app) ? PRESSED : NOT_SURE; // apps stay silent while their menu is open
}

// Who owns the window on top at this place. `windows` runs from front to back.
static pid_t owner_at(NSArray<NSDictionary *> *windows, CGPoint p, pid_t me) {
    int pointer_layer = CGWindowLevelForKey(kCGCursorWindowLevelKey);
    for (NSDictionary *w in windows) {
        CGRect f;
        if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)w[(id)kCGWindowBounds], &f) || !CGRectContainsPoint(f, p)) continue;
        pid_t owner = [w[(id)kCGWindowOwnerPID] intValue];
        // The Dock keeps an invisible window over the whole display.
        if ([w[(id)kCGWindowOwnerName] isEqual:@"Dock"] && f.size.width > 600 && f.size.height > 600) continue;
        if (owner == me || [w[(id)kCGWindowLayer] intValue] >= pointer_layer || [w[(id)kCGWindowAlpha] doubleValue] <= 0) continue;
        return owner;
    }
    return 0;
}

static CGWindowID window_at(CGPoint p, pid_t app) {
    for (NSDictionary *w in CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID))) {
        CGRect f;
        if ([w[(id)kCGWindowOwnerPID] intValue] == app && [w[(id)kCGWindowAlpha] doubleValue] > 0
            && CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)w[(id)kCGWindowBounds], &f) && CGRectContainsPoint(f, p))
            return [w[(id)kCGWindowNumber] unsignedIntValue];
    }
    return 0;
}

// The target app's element at a place, but only when that app is really what is seen there.
static AXUIElementRef copy_element_at(Go g, CGPoint p) CF_RETURNS_RETAINED {
    NSArray *windows = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID));
    if (!g.app || owner_at(windows, p, getpid()) != g.app) return NULL;
    AXUIElementRef app = rk_copy_app(g.app), found = NULL;
    if (AXUIElementCopyElementAtPosition(app, p.x, p.y, &found) != kAXErrorSuccess) found = NULL;
    CFRelease(app);
    CGRect f;
    if (found && rk_element_frame(found, &f) && CGRectContainsPoint(f, p)) return found;
    if (found) CFRelease(found);
    return NULL;
}

// Text, pictures and drawing areas care where exactly they are clicked. These do not.
static BOOL is_pressable(id role) {
    return [@[ @"AXButton", @"AXMenuButton", @"AXPopUpButton", @"AXCheckBox", @"AXRadioButton", @"AXLink", @"AXTab",
               @"AXMenuItem", @"AXMenuBarItem", @"AXDisclosureTriangle" ] containsObject:role ?: @""];
}

static BOOL can_do(AXUIElementRef e, CFStringRef action) {
    CFArrayRef names = NULL;
    if (AXUIElementCopyActionNames(e, &names) != kAXErrorSuccess || !names) return NO;
    return [(__bridge_transfer NSArray *)names containsObject:(__bridge NSString *)action];
}

static BOOL on_page(AXUIElementRef e) {
    id here = (__bridge id)e;
    for (int up = 0; here && up < 100; up++) { // pages nest deep
        id role = rk_ax((__bridge AXUIElementRef)here, kAXRoleAttribute);
        if ([role isEqual:@"AXWebArea"]) return YES;
        if (!role || [role isEqual:@"AXWindow"]) return NO;
        here = rk_ax((__bridge AXUIElementRef)here, kAXParentAttribute);
    }
    return NO;
}

static BOOL is_field(id role) { return [@[ @"AXTextField", @"AXTextArea", @"AXSearchField", @"AXComboBox" ] containsObject:role ?: @""]; }

static id pressable_around(AXUIElementRef e, int steps) {
    id here = (__bridge id)e;
    for (int up = 0; here && up < steps; up++) {
        if (is_pressable(rk_ax((__bridge AXUIElementRef)here, kAXRoleAttribute)) && can_do((__bridge AXUIElementRef)here, kAXPressAction)) return here;
        here = rk_ax((__bridge AXUIElementRef)here, kAXParentAttribute);
    }
    return nil;
}

// A heading or a card around the link: the link inside it, at the place to click.
static id pressable_inside(AXUIElementRef e, CGPoint p) {
    NSMutableArray *look = [NSMutableArray arrayWithObject:(__bridge id)e];
    for (NSUInteger i = 0; i < look.count && i < 60; i++) {
        AXUIElementRef one = (__bridge AXUIElementRef)look[i];
        CGRect f;
        if (!rk_element_frame(one, &f) || !CGRectContainsPoint(f, p)) continue;
        if (i && is_pressable(rk_ax(one, kAXRoleAttribute)) && can_do(one, kAXPressAction)) return look[i];
        id children = rk_ax(one, kAXChildrenAttribute);
        if ([children isKindOfClass:NSArray.class]) [look addObjectsFromArray:children];
    }
    return nil;
}

// The words or the picture inside a button say yes to a press and then do nothing. So this looks
// for the button that is meant, and answers nil when a press would mean nothing.
static id button_for(AXUIElementRef e, CGPoint p) {
    if (is_field(rk_ax(e, kAXRoleAttribute))) return nil;
    BOOL page = on_page(e);
    id found = page ? pressable_around(e, 8) ?: pressable_inside(e, p) : nil;
    if (found) return found;
    // On a web page anything with a click handler can be pressed, and it can lie further out.
    id here = (__bridge id)e;
    for (int up = 0; here && up < (page ? 8 : 5); up++) {
        id role = rk_ax((__bridge AXUIElementRef)here, kAXRoleAttribute);
        if ([@[ @"AXWindow", @"AXWebArea", @"AXTextField", @"AXTextArea", @"AXComboBox" ] containsObject:role ?: @"AXWindow"]) break;
        if (!page && [@[ @"AXRow", @"AXCell" ] containsObject:role]) break;
        if ((page || is_pressable(role)) && can_do((__bridge AXUIElementRef)here, kAXPressAction)) return here;
        if (is_pressable(role)) break;
        here = rk_ax((__bridge AXUIElementRef)here, kAXParentAttribute);
    }
    return nil;
}

// Where a link leads, when it is a web address.
static NSString *address_of(id button) {
    if (!button || ![rk_ax((__bridge AXUIElementRef)button, kAXRoleAttribute) isEqual:@"AXLink"]) return nil;
    id url = rk_ax((__bridge AXUIElementRef)button, kAXURLAttribute);
    if (![url isKindOfClass:NSURL.class] || ![@[ @"http", @"https" ] containsObject:[url scheme].lowercaseString ?: @""]) return nil;
    return [url absoluteString];
}

// Scrolls the element into its window when it is outside, and answers where to click it.
static CGPoint into_view(Go g, AXUIElementRef e, CGPoint p) {
    id window = rk_ax(e, kAXWindowAttribute);
    CGRect w, f;
    if (!window || !rk_element_frame((__bridge AXUIElementRef)window, &w) || CGRectContainsPoint(CGRectInset(w, 2, 2), p)) return p;
    if (AXUIElementPerformAction(e, CFSTR("AXScrollToVisible")) == kAXErrorSuccess) rest(g, 0.15);
    if (!rk_element_frame(e, &f)) return p;
    CGRect seen = CGRectIntersection(f, w);
    return CGRectIsEmpty(seen) ? p : CGPointMake(CGRectGetMidX(seen), CGRectGetMidY(seen));
}

static BOOL take_keyboard(AXUIElementRef e) {
    if (AXUIElementSetAttributeValue(e, kAXFocusedAttribute, kCFBooleanTrue) != kAXErrorSuccess) return NO;
    id on = rk_ax(e, kAXFocusedAttribute);
    return [on isKindOfClass:NSNumber.class] && [on boolValue];
}

static NSString *open_thing(Go g, NSDictionary *a);

// `again`: pressing it changed nothing the last time. The mouse is next, but when macOS drops
// Rakta's mouse, a link can still be opened by its address.
static NSString *click_element(Go g, AXUIElementRef e, CGPoint p, BOOL right, int count, BOOL again) {
    Press done = CANNOT;
    id button = right ? nil : button_for(e, p);
    fprintf(stderr, "click on %s, presses %s%s%s\n", [rk_ax(e, kAXRoleAttribute) UTF8String] ?: "?",
            [rk_ax((__bridge AXUIElementRef)button, kAXRoleAttribute) UTF8String] ?: "nothing", again ? ", again" : "", straight_to ? ", no mouse" : "");
    if (straight_to && again && address_of(button)) { way = "address"; return open_thing(g, @{ @"url": address_of(button) }); }
    if ((count == 1 && !again) || straight_to) {
        if (right && can_do(e, kAXShowMenuAction)) done = perform(g, e, kAXShowMenuAction);
        else if (button) done = perform(g, (__bridge AXUIElementRef)button, kAXPressAction);
        else if (!right && is_field(rk_ax(e, kAXRoleAttribute)) && take_keyboard(e)) { way = "accessibility"; done = PRESSED; }
    }
    if (stopped(g)) return STOPPED;
    return done == PRESSED ? nil : done == NOT_SURE ? UNSURE : click(g, into_view(g, e, p), right, count);
}

static NSString *click_place(Go g, CGPoint p, BOOL right, int count, BOOL again) {
    AXUIElementRef e = copy_element_at(g, p);
    if (!e) { fprintf(stderr, "click on a place with no item\n"); return click(g, p, right, count); }
    NSString *problem = click_element(g, e, p, right, count, again);
    CFRelease(e);
    return problem;
}

static id menu_entry(id menu, NSString *want) {
    NSMutableArray *look = [NSMutableArray arrayWithObject:menu];
    while (look.count) {
        id children = rk_ax((__bridge AXUIElementRef)look.firstObject, kAXChildrenAttribute);
        [look removeObjectAtIndex:0];
        for (id c in [children isKindOfClass:NSArray.class] ? children : @[]) {
            if ([rk_ax((__bridge AXUIElementRef)c, kAXRoleAttribute) isEqual:@"AXMenu"]) { [look addObject:c]; continue; }
            NSString *title = rk_ax((__bridge AXUIElementRef)c, kAXTitleAttribute);
            if ([title isKindOfClass:NSString.class] && [title caseInsensitiveCompare:want] == NSOrderedSame) return c;
        }
    }
    return nil;
}

static NSString *choose_menu(Go g, NSArray *path) {
    if (!g.app || path.count == 0) return @"There is no app in front.";
    AXUIElementRef app = rk_copy_app(g.app);
    id here = rk_ax(app, kAXMenuBarAttribute);
    CFRelease(app);
    if (!here) return @"This app has no menus.";
    for (id step in path) {
        if (stopped(g)) return STOPPED;
        NSString *want = [[step description] stringByReplacingOccurrencesOfString:@"..." withString:@"…"];
        here = menu_entry(here, want);
        if (!here) return [NSString stringWithFormat:@"The menu has no “%@”.", want];
    }
    id on = rk_ax((__bridge AXUIElementRef)here, kAXEnabledAttribute);
    if (![on isKindOfClass:NSNumber.class] || ![on boolValue]) return @"That menu item is turned off right now.";
    Press done = perform(g, (__bridge AXUIElementRef)here, kAXPressAction);
    return done == PRESSED ? nil : done == NOT_SURE ? UNSURE : @"The menu item could not be chosen.";
}

// The same shortcut in the app's menus. Choosing it there works when macOS drops keys.
static id menu_with_key(Go g, CGEventFlags flags, NSString *last, NSNumber *code) {
    AXUIElementRef app = rk_copy_app(g.app);
    id bar = rk_ax(app, kAXMenuBarAttribute);
    CFRelease(app);
    int want = (flags & kCGEventFlagMaskShift ? 1 : 0) | (flags & kCGEventFlagMaskAlternate ? 2 : 0)
             | (flags & kCGEventFlagMaskControl ? 4 : 0) | (flags & kCGEventFlagMaskCommand ? 0 : 8);
    NSArray *ask = @[ @"AXMenuItemCmdChar", @"AXMenuItemCmdModifiers", @"AXMenuItemCmdVirtualKey", (id)kAXChildrenAttribute ];
    NSMutableArray *look = [NSMutableArray arrayWithObjects:bar, nil];
    CFAbsoluteTime end = CFAbsoluteTimeGetCurrent() + 0.8;
    for (NSUInteger i = 0; i < look.count && i < 900 && CFAbsoluteTimeGetCurrent() < end && !stopped(g); i++) {
        CFArrayRef got = NULL;
        AXUIElementRef e = (__bridge AXUIElementRef)look[i];
        if (AXUIElementCopyMultipleAttributeValues(e, (__bridge CFArrayRef)ask, 0, &got) != kAXErrorSuccess || !got) continue;
        NSArray *v = CFBridgingRelease(got);
        if ([v[3] isKindOfClass:NSArray.class]) [look addObjectsFromArray:v[3]];
        if (![v[1] isKindOfClass:NSNumber.class] || [v[1] intValue] != want) continue;
        NSString *letter = [v[0] isKindOfClass:NSString.class] ? v[0] : @"";
        BOOL same = code ? [v[2] isKindOfClass:NSNumber.class] && [v[2] isEqual:code] : [letter caseInsensitiveCompare:last] == NSOrderedSame;
        if (same) return look[i];
    }
    return nil;
}
// NO when no menu has it.
static BOOL press_in_menu(Go g, CGEventFlags flags, NSString *last, NSNumber *code, NSString **problem) {
    id item = menu_with_key(g, flags, last, code);
    if (!item && [last isEqualToString:@"="]) item = menu_with_key(g, flags, @"+", nil); // zooming in
    if (!item) return NO;
    id on = rk_ax((__bridge AXUIElementRef)item, kAXEnabledAttribute);
    if ([on isKindOfClass:NSNumber.class] && ![on boolValue]) { *problem = @"That shortcut is turned off right now."; return YES; }
    Press done = perform(g, (__bridge AXUIElementRef)item, kAXPressAction);
    way = "menu";
    *problem = done == PRESSED ? nil : done == NOT_SURE ? UNSURE : @"The shortcut could not be chosen.";
    return done != CANNOT;
}

#pragma mark - Scrolling without the mouse

static CGPoint middle_of_window(Go g) {
    AXUIElementRef app = rk_copy_app(g.app);
    id w = rk_ax(app, kAXFocusedWindowAttribute);
    CFRelease(app);
    CGRect f = CGRectZero;
    if (w) rk_element_frame((__bridge AXUIElementRef)w, &f);
    return CGPointMake(CGRectGetMidX(f), CGRectGetMidY(f));
}

// Moves the scroll bar. NO when this area has none that can be moved.
static BOOL move_scroll_bar(AXUIElementRef area, double down) {
    id bar = rk_ax(area, kAXVerticalScrollBarAttribute), children = rk_ax(area, kAXChildrenAttribute);
    Boolean can = false;
    CGRect seen, f;
    if (!bar || AXUIElementIsAttributeSettable((__bridge AXUIElementRef)bar, kAXValueAttribute, &can) != kAXErrorSuccess || !can) return NO;
    id value = rk_ax((__bridge AXUIElementRef)bar, kAXValueAttribute);
    if (![value isKindOfClass:NSNumber.class] || !rk_element_frame(area, &seen)) return NO;
    double tallest = 0;
    for (id c in [children isKindOfClass:NSArray.class] ? children : @[])
        if (![c isEqual:bar] && rk_element_frame((__bridge AXUIElementRef)c, &f)) tallest = MAX(tallest, f.size.height);
    double hidden = tallest - seen.size.height;
    if (hidden <= 1) return NO;
    double to = MIN(1, MAX(0, [value doubleValue] + down / hidden));
    return AXUIElementSetAttributeValue((__bridge AXUIElementRef)bar, kAXValueAttribute, (__bridge CFTypeRef)@(to)) == kAXErrorSuccess;
}

typedef enum { NOT_MOVED, MOVED, AT_THE_END } Moved;

// All the words on a page, from top to bottom, in one question to the browser.
static NSArray *words_on(id page, BOOL seen_only) {
    NSDictionary *want = @{ @"AXSearchKey": @"AXStaticTextSearchKey", @"AXDirection": @"AXDirectionNext",
                            @"AXResultsLimit": @3000, @"AXVisibleOnly": @(seen_only) };
    CFTypeRef found = NULL;
    AXUIElementSetMessagingTimeout((__bridge AXUIElementRef)page, 1.5);
    if (AXUIElementCopyParameterizedAttributeValue((__bridge AXUIElementRef)page, CFSTR("AXUIElementsForSearchPredicate"),
                                                   (__bridge CFTypeRef)want, &found) != kAXErrorSuccess) return @[];
    id list = CFBridgingRelease(found);
    return [list isKindOfClass:NSArray.class] ? list : @[];
}

// Chrome cuts the frame of everything off at the edge of the window, so what lies further down
// looks like a thin line there. Only the place of its first letter is the true one.
static BOOL true_frame(id words, CGRect *out) {
    CFRange first = { 0, 1 };
    AXValueRef range = AXValueCreate(kAXValueTypeCFRange, &first);
    CFTypeRef v = NULL;
    AXError bad = AXUIElementCopyParameterizedAttributeValue((__bridge AXUIElementRef)words, kAXBoundsForRangeParameterizedAttribute, range, &v);
    CFRelease(range);
    id value = bad == kAXErrorSuccess ? CFBridgingRelease(v) : nil;
    return value && CFGetTypeID((__bridge CFTypeRef)value) == AXValueGetTypeID()
        && AXValueGetValue((__bridge AXValueRef)value, kAXValueTypeCGRect, out) && out->size.width > 0 && out->size.height > 0;
}

// A web page has no scroll bar to move. But it brings anything on it into view when asked, to the
// middle of the window. So this finds the words that lie as far away as the page should move.
static Moved scroll_page(Go g, id page, CGRect seen, CGPoint at, double down) {
    CFAbsoluteTime began = CFAbsoluteTimeGetCurrent();
    NSArray *all = words_on(page, NO), *now = words_on(page, YES);
    NSUInteger last = now.count ? [all indexOfObject:now.lastObject] : 0;
    if (last == NSNotFound) last = 0;
    double line = CGRectGetMidY(seen) + down;
    int placed = 0, beside = 0;
    NSMutableArray<NSDictionary *> *there = [NSMutableArray array], *edge = [NSMutableArray array];
    for (NSUInteger n = 0; n < all.count && CFAbsoluteTimeGetCurrent() - began < 1.0 && !stopped(g); n++) {
        // From what is on the screen onwards, in the direction of the scroll.
        id words = all[down > 0 ? (last + n) % all.count : (last + all.count - n) % all.count];
        CGRect f;
        BOOL true_place = true_frame(words, &f);
        if (!true_place && (placed || !rk_element_frame((__bridge AXUIElementRef)words, &f))) continue;
        // Words far to the side may belong to a list that scrolls by itself.
        if (fabs(CGRectGetMidX(f) - at.x) > seen.size.width * 0.42) { beside++; continue; }
        if (true_place) {
            placed++;
            if (down > 0 ? CGRectGetMinY(f) >= CGRectGetMaxY(seen) : CGRectGetMaxY(f) <= CGRectGetMinY(seen))
                [there addObject:@{ @"words": words, @"far": @(fabs(CGRectGetMidY(f) - line)), @"y": @(CGRectGetMidY(f)) }];
        } else if (f.size.height < 2 && (down > 0 ? CGRectGetMaxY(f) > CGRectGetMaxY(seen) - 3 : CGRectGetMinY(f) < CGRectGetMinY(seen) + 3)) {
            [edge addObject:words]; // somewhere further on, but not how far
        }
    }
    if (!placed && edge.count) {
        // Without true places, count: as many words fit in a window further on as in this one.
        double windows = MAX(0, fabs(down) / seen.size.height - 0.5), guess = MIN(windows * MAX(1, (double)now.count), edge.count - 1.0);
        for (NSUInteger n = 0; n < edge.count; n++) [there addObject:@{ @"words": edge[n], @"far": @(fabs(n - guess)) }];
    }
    [there sortUsingDescriptors:@[ [NSSortDescriptor sortDescriptorWithKey:@"far" ascending:YES] ]];
    Moved done = placed && !there.count ? AT_THE_END : NOT_MOVED;
    for (NSUInteger i = 0; i < there.count && i < 4 && done == NOT_MOVED && !stopped(g); i++) {
        id words = there[i][@"words"];
        NSNumber *y = there[i][@"y"];
        AXUIElementPerformAction((__bridge AXUIElementRef)words, CFSTR("AXScrollToVisible"));
        for (int t = 0; t < 10 && done == NOT_MOVED; t++) {
            usleep(50000);
            CGRect f;
            if (y ? true_frame(words, &f) && fabs(CGRectGetMidY(f) - y.doubleValue) > 2
                  : rk_element_frame((__bridge AXUIElementRef)words, &f) && f.size.height > 2) done = MOVED;
        }
    }
    fprintf(stderr, "scroll %.0f: %lu words, %d placed, %d beside, %lu further, %s, %.0f ms\n", down, (unsigned long)all.count, placed, beside, (unsigned long)there.count,
            done == MOVED ? "moved" : done == AT_THE_END ? "at the end" : "not moved", (CFAbsoluteTimeGetCurrent() - began) * 1000);
    return done;
}

// The page in the app's window, when nothing was found under the mouse.
static id page_in_front(Go g) {
    AXUIElementRef app = rk_copy_app(g.app);
    id window = rk_ax(app, kAXFocusedWindowAttribute) ?: rk_ax(app, kAXMainWindowAttribute);
    CFRelease(app);
    NSMutableArray *look = [NSMutableArray arrayWithObjects:window, nil];
    for (NSUInteger i = 0; i < look.count && i < 300; i++) {
        AXUIElementRef e = (__bridge AXUIElementRef)look[i];
        if ([rk_ax(e, kAXRoleAttribute) isEqual:@"AXWebArea"]) return look[i];
        id children = rk_ax(e, kAXChildrenAttribute);
        if ([children isKindOfClass:NSArray.class]) [look addObjectsFromArray:children];
    }
    return nil;
}

static Moved scroll_this_page(Go g, id page, CGPoint at, double down) {
    CGRect all, window;
    id w = rk_ax((__bridge AXUIElementRef)page, kAXWindowAttribute);
    if (!w || !rk_element_frame((__bridge AXUIElementRef)page, &all) || !rk_element_frame((__bridge AXUIElementRef)w, &window)) return NOT_MOVED;
    CGRect seen = CGRectIntersection(all, window);
    return CGRectIsEmpty(seen) ? NOT_MOVED : scroll_page(g, page, seen, at, down);
}

// From an element up: a scroll bar first, then the page around it.
static Moved scroll_from(Go g, id start, CGPoint at, double down) {
    id here = start, page = nil;
    for (int up = 0; here && up < 100; up++) {
        AXUIElementRef one = (__bridge AXUIElementRef)here;
        NSString *role = rk_ax(one, kAXRoleAttribute);
        if (!role || [role isEqual:@"AXWindow"]) break;
        if ([role isEqual:@"AXScrollArea"] && move_scroll_bar(one, down)) return MOVED;
        if ([role isEqual:@"AXWebArea"]) page = here; // the outermost one
        here = rk_ax(one, kAXParentAttribute);
    }
    if (!page) page = page_in_front(g);
    return page ? scroll_this_page(g, page, at, down) : NOT_MOVED;
}

// NO when there is no way without the mouse. `problem` is set when there was nowhere left to go.
static BOOL scroll_quietly(Go g, CGPoint at, double down, NSString **problem) {
    Moved done = scroll_from(g, CFBridgingRelease(copy_element_at(g, at)), at, down);
    if (stopped(g)) { *problem = STOPPED; return YES; }
    if (done == AT_THE_END) *problem = down > 0 ? @"The page is already at the bottom." : @"The page is already at the top.";
    if (done != NOT_MOVED) way = "accessibility";
    return done != NOT_MOVED;
}

#pragma mark - The keyboard

static AXUIElementRef copy_focus(pid_t pid) CF_RETURNS_RETAINED {
    AXUIElementRef from[] = { pid ? rk_copy_app(pid) : NULL, rk_copy_whole_mac() };
    CFTypeRef focus = NULL;
    for (int i = 0; i < 2; i++) {
        if (!from[i]) continue;
        if (!focus && AXUIElementCopyAttributeValue(from[i], kAXFocusedUIElementAttribute, &focus) != kAXErrorSuccess) focus = NULL;
        CFRelease(from[i]);
    }
    return (AXUIElementRef)focus;
}

// macOS's secure input can be on for another app, such as a terminal. So it only counts when
// the field with the keyboard cannot be seen.
static BOOL typing_a_password(Go g) {
    AXUIElementRef focus = copy_focus(g.app);
    if (!focus) return IsSecureEventInputEnabled();
    BOOL secret = rk_element_is_password(focus);
    CFRelease(focus);
    return secret;
}

static void key(CGKeyCode code, CGEventFlags flags) {
    way = "key";
    for (int down = 1; down >= 0; down--) {
        CGEventRef e = CGEventCreateKeyboardEvent(NULL, code, down);
        if (e) CGEventSetFlags(e, flags);
        UniChar letter = code == kVK_Return ? '\r' : code == kVK_Tab ? '\t' : 0;
        if (e && letter && !flags && straight_to) CGEventKeyboardSetUnicodeString(e, 1, &letter); // browsers look for it
        post(e);
        usleep(6000);
    }
}
static void type_piece(NSString *s) {
    NSMutableData *letters = [NSMutableData dataWithLength:s.length * sizeof(UniChar)];
    [s getCharacters:letters.mutableBytes range:NSMakeRange(0, s.length)];
    for (int down = 1; down >= 0; down--) {
        CGEventRef e = CGEventCreateKeyboardEvent(NULL, 0, down);
        if (!e) return;
        CGEventSetFlags(e, 0);
        CGEventKeyboardSetUnicodeString(e, s.length, letters.bytes);
        post(e);
    }
    usleep(9000);
}

// The next piece to send: one new line, one tab, or up to 16 units of text. A letter with its
// accents, or an emoji, is never cut in two.
static NSRange next_piece(NSString *s, NSUInteger from) {
    NSCharacterSet *alone = [NSCharacterSet characterSetWithCharactersInString:@"\n\t"];
    NSUInteger end = from;
    while (end < s.length) {
        if ([alone characterIsMember:[s characterAtIndex:end]]) { if (end == from) end++; break; }
        NSUInteger next = NSMaxRange([s rangeOfComposedCharacterSequenceAtIndex:end]);
        if (end > from && next - from > 16) break;
        end = next;
    }
    return NSMakeRange(from, end - from);
}
static NSString *with_plain_lines(NSString *s) {
    return [[s stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"] stringByReplacingOccurrencesOfString:@"\r" withString:@"\n"];
}

// What the field with the keyboard holds, or nil when it does not say.
static NSString *focused_text(Go g) {
    AXUIElementRef focus = copy_focus(g.app);
    if (!focus) return nil;
    id v = rk_element_is_password(focus) ? nil : rk_ax(focus, kAXValueAttribute);
    CFRelease(focus);
    return [v isKindOfClass:NSString.class] ? v : nil;
}

// Return and Tab can empty the field or leave it, so then there is nothing to compare.
static BOOL text_arrived(Go g, NSString *s, NSString *before) {
    if (!before || s.length == 0 || [s containsString:@"\n"] || [s containsString:@"\t"]) return YES;
    for (int i = 0; i < 10; i++) {
        NSString *now = focused_text(g);
        if (!now || ![now isEqualToString:before] || [now containsString:s]) return YES;
        if (!rest(g, 0.04)) return YES;
    }
    return NO;
}

// Puts the text at the cursor in one go. NO when the field did not take it.
static BOOL insert_text(Go g, NSString *s, NSString *before) {
    if (!before || s.length == 0 || [s containsString:@"\n"] || [s containsString:@"\t"]) return NO;
    AXUIElementRef focus = copy_focus(g.app);
    if (!focus) return NO;
    Boolean can = false;
    BOOL sent = is_field(rk_ax(focus, kAXRoleAttribute))
        && AXUIElementIsAttributeSettable(focus, kAXSelectedTextAttribute, &can) == kAXErrorSuccess && can
        && AXUIElementSetAttributeValue(focus, kAXSelectedTextAttribute, (__bridge CFStringRef)s) == kAXErrorSuccess;
    CFRelease(focus);
    for (int i = 0; sent && i < 8; i++) {
        NSString *now = focused_text(g);
        if (now && ![now isEqualToString:before] && [now containsString:s]) return YES;
        if (!rest(g, 0.03)) return YES;
    }
    return NO;
}

#pragma mark - Return

// A field, or the box around it, can take Return as an action of its own, without a key.
static BOOL confirm_field(AXUIElementRef focus) {
    id here = (__bridge id)focus;
    for (int up = 0; here && up < 3; up++) {
        if (up && !is_field(rk_ax((__bridge AXUIElementRef)here, kAXRoleAttribute))) return NO;
        if (can_do((__bridge AXUIElementRef)here, kAXConfirmAction))
            return AXUIElementPerformAction((__bridge AXUIElementRef)here, kAXConfirmAction) == kAXErrorSuccess;
        here = rk_ax((__bridge AXUIElementRef)here, kAXParentAttribute);
    }
    return NO;
}

// The Search button beside a field on a web page.
static id search_button(AXUIElementRef field) {
    id around = rk_ax(field, kAXParentAttribute);
    for (int up = 0; around && up < 6; up++) {
        if ([rk_ax((__bridge AXUIElementRef)around, kAXRoleAttribute) isEqual:@"AXWebArea"]) return nil;
        NSMutableArray *look = [NSMutableArray arrayWithObject:around];
        for (NSUInteger i = 0; i < look.count && i < 60; i++) {
            AXUIElementRef e = (__bridge AXUIElementRef)look[i];
            id children = rk_ax(e, kAXChildrenAttribute);
            if ([children isKindOfClass:NSArray.class]) [look addObjectsFromArray:children];
            if (![rk_ax(e, kAXRoleAttribute) isEqual:@"AXButton"]) continue;
            for (NSString *part in @[ (id)kAXTitleAttribute, (id)kAXDescriptionAttribute ]) {
                NSString *name = rk_ax(e, (__bridge CFStringRef)part);
                if (![name isKindOfClass:NSString.class]) continue;
                name = [name.lowercaseString stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
                // "Search with your voice" and "Clear search" are something else.
                if ([@[ @"search", @"google search", @"submit search", @"submit search query", @"search button", @"go" ] containsObject:name]) return look[i];
            }
        }
        around = rk_ax((__bridge AXUIElementRef)around, kAXParentAttribute);
    }
    return nil;
}

static BOOL is_browser(pid_t pid) {
    NSURL *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid].bundleURL.URLByStandardizingPath;
    for (NSURL *u in [NSWorkspace.sharedWorkspace URLsForApplicationsToOpenURL:[NSURL URLWithString:@"https://example.com"]])
        if ([u.URLByStandardizingPath isEqual:app]) return YES;
    return NO;
}

// The page takes the keyboard when a browser goes to an address, so the bar loses it.
static BOOL left_the_bar(Go g, AXUIElementRef bar, NSString *before, double seconds) {
    CFAbsoluteTime end = CFAbsoluteTimeGetCurrent() + seconds;
    do {
        AXUIElementRef now = copy_focus(g.app);
        BOOL left = !now || !CFEqual(now, bar) || ![rk_ax(now, kAXValueAttribute) isEqual:before];
        if (now) CFRelease(now);
        if (left) return YES;
    } while (rest(g, 0.04) && CFAbsoluteTimeGetCurrent() < end);
    return stopped(g);
}

static NSString *press_return(Go g) {
    AXUIElementRef focus = copy_focus(g.app);
    id value = focus && is_field(rk_ax(focus, kAXRoleAttribute)) && !rk_element_is_password(focus) ? rk_ax(focus, kAXValueAttribute) : nil;
    NSString *before = [value isKindOfClass:NSString.class] ? value : nil;
    BOOL page = focus && on_page(focus), bar = before.length && !page && is_browser(g.app), done = NO;
    if (straight_to && value) {
        id button = page ? search_button(focus) : nil;
        done = button ? perform(g, (__bridge AXUIElementRef)button, kAXPressAction) == PRESSED : confirm_field(focus);
        if (done) way = button ? "search button" : "accessibility";
    }
    // Only the address bar can be checked, so only there is a second try safe.
    if (bar && done) done = left_the_bar(g, focus, before, 0.4);
    if (!done) key(kVK_Return, 0);
    BOOL worked = !bar || done || left_the_bar(g, focus, before, 0.5);
    if (focus) CFRelease(focus);
    if (worked) return nil;
    BOOL address = ![before containsString:@" "] && [before containsString:@"."];
    return address ? open_thing(g, @{ @"url": before }) : @"Return did nothing in the address bar. Use open with the full web address instead.";
}

// Selects everything in the field, so that new text replaces it.
static BOOL select_all(Go g) {
    AXUIElementRef focus = copy_focus(g.app);
    NSString *text = focused_text(g);
    CFRange all = CFRangeMake(0, text.length), now = { 0, 0 };
    AXValueRef v = AXValueCreate(kAXValueCFRangeType, &all);
    BOOL ok = focus && text && AXUIElementSetAttributeValue(focus, kAXSelectedTextRangeAttribute, v) == kAXErrorSuccess;
    id seen = ok ? rk_ax(focus, kAXSelectedTextRangeAttribute) : nil;
    ok = seen && AXValueGetValue((__bridge AXValueRef)seen, kAXValueCFRangeType, &now) && now.location == 0 && now.length == all.length;
    CFRelease(v);
    if (focus) CFRelease(focus);
    return ok;
}

static NSString *type_text(Go g, NSString *text) {
    way = "typing";
    if (typing_a_password(g)) return PASSWORD;
    NSString *s = with_plain_lines(text), *before = focused_text(g);
    if (straight_to && s.length > 1 && [s hasSuffix:@"\n"]) {
        NSString *bad = type_text(g, [s substringToIndex:s.length - 1]);
        return bad ?: rest(g, 0.05) ? press_return(g) : STOPPED;
    }
    if (straight_to && insert_text(g, s, before)) { way = "accessibility"; return nil; }
    for (NSUInteger i = 0; i < s.length;) {
        if (stopped(g)) return STOPPED;
        if (g.app && front_app() != g.app)
            return [NSString stringWithFormat:@"Another app came to the front, so typing stopped after %lu of %lu characters.", i, s.length];
        NSRange part = next_piece(s, i);
        NSString *piece = [s substringWithRange:part];
        BOOL line = [piece isEqualToString:@"\n"], tab = [piece isEqualToString:@"\t"];
        if (line || tab) {
            key(line ? kVK_Return : kVK_Tab, 0);
            if (!rest(g, 0.03)) return STOPPED;
            if (typing_a_password(g)) return PASSWORD; // the keyboard may have moved on to one
        } else type_piece(piece);
        i = NSMaxRange(part);
    }
    return text_arrived(g, s, before) ? nil : @"The field did not change, so the text may not have arrived. Look at the screen before typing again.";
}

#pragma mark - Shortcuts

#define SHIFTED 0x100 // added to a key code when the character needs Shift

// Which key makes which character on a layout, with the given keys held (Carbon's names).
static void add_layer(NSMutableDictionary *keys, NSData *layout, UInt32 held, int mark) {
    for (int code = 0; layout && code < 95; code++) {
        if (code > 50 && code < 93) continue; // the number pad and keys without a character
        UInt32 dead = 0;
        UniChar out[4];
        UniCharCount n = 0;
        OSStatus bad = UCKeyTranslate(layout.bytes, code, kUCKeyActionDown, held >> 8, LMGetKbdType(), kUCKeyTranslateNoDeadKeysMask, &dead, 4, &n, out);
        if (bad || n != 1 || out[0] <= ' ' || out[0] == 0x7F) continue;
        NSString *c = [NSString stringWithCharacters:out length:1];
        if (!keys[c]) keys[c] = @(code | mark);
    }
}
static NSDictionary<NSString *, NSNumber *> *keys_of(NSData *layout, BOOL with_command) {
    NSMutableDictionary *keys = [NSMutableDictionary dictionary];
    if (with_command) add_layer(keys, layout, cmdKey, 0); // some layouts change while Command is held
    add_layer(keys, layout, 0, 0);
    add_layer(keys, layout, shiftKey, SHIFTED);
    return keys;
}

static NSData *layout_data(TISInputSourceRef s) {
    CFDataRef d = s ? TISGetInputSourceProperty(s, kTISPropertyUnicodeKeyLayoutData) : NULL;
    return [(__bridge NSData *)d copy];
}
// The person's own layout first. A layout without Latin letters, such as Russian, is filled up
// from the Latin one macOS uses beside it. Made again when the person changes the layout.
static NSDictionary<NSString *, NSNumber *> *key_map(BOOL with_command, NSDictionary **own) {
    static NSString *made_for;
    static NSDictionary *maps[2], *owns[2];
    __block NSData *mine, *latin;
    __block NSString *name;
    dispatch_sync(dispatch_get_main_queue(), ^{ // these calls only work on the main thread
        TISInputSourceRef a = TISCopyCurrentKeyboardLayoutInputSource(), b = TISCopyCurrentASCIICapableKeyboardLayoutInputSource();
        mine = layout_data(a);
        latin = layout_data(b);
        name = [NSString stringWithFormat:@"%@ %@", a ? (__bridge id)TISGetInputSourceProperty(a, kTISPropertyInputSourceID) : nil,
                                                    b ? (__bridge id)TISGetInputSourceProperty(b, kTISPropertyInputSourceID) : nil];
        if (a) CFRelease(a);
        if (b) CFRelease(b);
    });
    if (![made_for isEqualToString:name]) {
        for (int i = 0; i < 2; i++) {
            owns[i] = keys_of(mine, i);
            NSMutableDictionary *all = [keys_of(latin, i) mutableCopy];
            [all addEntriesFromDictionary:owns[i]];
            maps[i] = all;
        }
        made_for = name;
    }
    *own = owns[with_command];
    return maps[with_command];
}

static NSDictionary<NSString *, NSNumber *> *named_keys(void) {
    static NSDictionary *d;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        d = @{ @"return": @(kVK_Return), @"enter": @(kVK_Return), @"tab": @(kVK_Tab), @"space": @(kVK_Space),
               @"delete": @(kVK_Delete), @"backspace": @(kVK_Delete), @"forwarddelete": @(kVK_ForwardDelete),
               @"escape": @(kVK_Escape), @"esc": @(kVK_Escape), @"left": @(kVK_LeftArrow), @"right": @(kVK_RightArrow),
               @"up": @(kVK_UpArrow), @"down": @(kVK_DownArrow), @"home": @(kVK_Home), @"end": @(kVK_End),
               @"pageup": @(kVK_PageUp), @"pagedown": @(kVK_PageDown), @"f1": @(kVK_F1), @"f2": @(kVK_F2), @"f3": @(kVK_F3),
               @"f4": @(kVK_F4), @"f5": @(kVK_F5), @"f6": @(kVK_F6), @"f7": @(kVK_F7), @"f8": @(kVK_F8), @"f9": @(kVK_F9),
               @"f10": @(kVK_F10), @"f11": @(kVK_F11), @"f12": @(kVK_F12) };
    });
    return d;
}

// Splits "cmd+shift+z" into the held keys and the last one. Answers NO when it makes no sense.
static BOOL read_combo(NSString *combo, CGEventFlags *flags, NSString **last) {
    NSDictionary *held = @{ @"cmd": @(kCGEventFlagMaskCommand), @"command": @(kCGEventFlagMaskCommand), @"meta": @(kCGEventFlagMaskCommand),
                            @"shift": @(kCGEventFlagMaskShift), @"alt": @(kCGEventFlagMaskAlternate), @"option": @(kCGEventFlagMaskAlternate),
                            @"opt": @(kCGEventFlagMaskAlternate), @"ctrl": @(kCGEventFlagMaskControl), @"control": @(kCGEventFlagMaskControl) };
    NSString *plain = [combo.lowercaseString stringByReplacingOccurrencesOfString:@" " withString:@""];
    *flags = 0;
    *last = nil;
    if ([plain isEqualToString:@"+"] || [plain hasSuffix:@"++"]) { // the last key is the plus itself
        *last = @"+";
        plain = [plain substringToIndex:plain.length - (plain.length > 1 ? 2 : 1)];
    }
    for (NSString *part in plain.length ? [plain componentsSeparatedByString:@"+"] : @[]) {
        if (held[part]) *flags |= [held[part] unsignedLongLongValue];
        else if (*last || part.length == 0) return NO;
        else *last = part;
    }
    return *last != nil;
}

// These lock the Mac, log the person out or close their apps by force.
static BOOL is_forbidden(CGEventFlags flags, NSString *last) {
    CGEventFlags cmd = kCGEventFlagMaskCommand, shift = kCGEventFlagMaskShift, opt = kCGEventFlagMaskAlternate, ctrl = kCGEventFlagMaskControl;
    if ([last isEqualToString:@"q"]) return flags == (ctrl | cmd) || flags == (cmd | shift) || flags == (cmd | opt | shift);
    if ([@[ @"esc", @"escape" ] containsObject:last]) return flags == (cmd | opt) || flags == (cmd | opt | shift);
    return NO;
}

// The play, volume and mute keys. macOS sends them to whatever plays, so no app has to be in front.
static NSNumber *media_key(NSString *name) {
    return @{ @"playpause": @(NX_KEYTYPE_PLAY), @"nexttrack": @(NX_KEYTYPE_NEXT), @"previoustrack": @(NX_KEYTYPE_PREVIOUS),
                        @"volumeup": @(NX_KEYTYPE_SOUND_UP), @"volumedown": @(NX_KEYTYPE_SOUND_DOWN), @"mute": @(NX_KEYTYPE_MUTE) }[[name.lowercaseString stringByReplacingOccurrencesOfString:@" " withString:@""]];
}
static void press_media(NSNumber *code) {
    for (int up = 0; up < 2; up++) {
        NSInteger state = up ? 0xB : 0xA;
        NSEvent *e = [NSEvent otherEventWithType:NSEventTypeSystemDefined location:NSZeroPoint modifierFlags:state << 8 timestamp:0 windowNumber:0 context:nil
                                         subtype:8 data1:(code.integerValue << 16) | (state << 8) data2:-1];
        CGEventRef c = e.CGEvent;
        CGEventSetIntegerValueField(c, kCGEventSourceUserData, RK_OWN_EVENT);
        CGEventPost(kCGHIDEventTap, c);
    }
}

static NSString *press(Go g, NSString *combo) {
    CGEventFlags flags;
    NSString *last;
    NSString *unknown = [NSString stringWithFormat:@"There is no key called “%@”.", combo];
    if (!read_combo(combo, &flags, &last)) return unknown;
    if (is_forbidden(flags, last)) return @"That shortcut locks the Mac, logs out or force quits, so Rakta does not press it.";
    BOOL command = flags & kCGEventFlagMaskCommand, writes = !(flags & (kCGEventFlagMaskCommand | kCGEventFlagMaskControl));
    BOOL letter = !named_keys()[last], pastes = command && [last isEqualToString:@"v"];
    if (((writes && (letter || [last isEqualToString:@"space"])) || pastes) && typing_a_password(g)) return PASSWORD;
    if (!letter && !flags && named_keys()[last].intValue == kVK_Return) return press_return(g);
    NSString *problem = nil;
    BOOL held = flags & (kCGEventFlagMaskCommand | kCGEventFlagMaskControl);
    if (straight_to && held && press_in_menu(g, flags, last, named_keys()[last], &problem)) return problem;
    if (straight_to && !letter) {
        AXUIElementRef focus = copy_focus(g.app);
        BOOL writing = focus && is_field(rk_ax(focus, kAXRoleAttribute));
        if (focus) CFRelease(focus);
        BOOL far = flags == kCGEventFlagMaskCommand;
        double down = [last isEqualToString:@"pagedown"] ? 600 : [last isEqualToString:@"pageup"] ? -600
            : [last isEqualToString:@"end"] || (far && [last isEqualToString:@"down"]) ? 1e6 : [last isEqualToString:@"home"] || (far && [last isEqualToString:@"up"]) ? -1e6 : 0;
        if (down && !writing && scroll_quietly(g, middle_of_window(g), down, &problem)) return problem;
    }
    if (!letter) { key(named_keys()[last].unsignedShortValue, flags); return nil; }

    NSDictionary *own;
    NSNumber *found = key_map(command, &own)[last];
    // Without Command or Control the key writes, so it has to be a character this layout has.
    if (writes && !own[last]) {
        if (last.length != [last rangeOfComposedCharacterSequenceAtIndex:0].length) return unknown;
        type_piece(flags & kCGEventFlagMaskShift ? last.uppercaseString : last);
        return nil;
    }
    if (!found) return unknown;
    if (found.intValue & SHIFTED) flags |= kCGEventFlagMaskShift;
    key((CGKeyCode)(found.intValue & 0xFF), flags);
    return nil;
}

#pragma mark - Opening apps, folders and web pages

// Lower case, only letters and digits, one space between words. WhatsApp's name on disk begins
// with an invisible character, for example.
static NSString *tidy(NSString *name) {
    if ([name.lowercaseString hasSuffix:@".app"]) name = [name substringToIndex:name.length - 4];
    name = [name stringByFoldingWithOptions:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch | NSWidthInsensitiveSearch locale:nil];
    NSArray *visible = [name componentsSeparatedByCharactersInSet:NSCharacterSet.controlCharacterSet]; // this set holds invisible ones too
    NSArray *words = [[visible componentsJoinedByString:@""] componentsSeparatedByCharactersInSet:NSCharacterSet.alphanumericCharacterSet.invertedSet];
    return [[words filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"length > 0"]] componentsJoinedByString:@" "];
}

// An app that can be opened: {url, shown, names}. Its name on disk is the first of its names.
static NSDictionary *app_at(NSURL *url, NSString *also) {
    NSString *file = url.lastPathComponent.stringByDeletingPathExtension;
    NSString *local = [NSFileManager.defaultManager displayNameAtPath:url.path];
    NSMutableOrderedSet *names = [NSMutableOrderedSet orderedSet];
    for (NSString *n in @[ file ?: @"", local ?: @"", also ?: @"" ]) if (tidy(n).length) [names addObject:tidy(n)];
    return @{ @"url": url, @"shown": file ?: @"", @"names": names.array };
}

static void add_folder(NSMutableArray *apps, NSString *folder, BOOL look_inside) {
    for (NSString *file in [NSFileManager.defaultManager contentsOfDirectoryAtPath:folder error:nil]) {
        NSString *path = [folder stringByAppendingPathComponent:file];
        BOOL is_folder = NO;
        if ([file.pathExtension isEqualToString:@"app"]) [apps addObject:app_at([NSURL fileURLWithPath:path], nil)];
        else if (look_inside && ![file hasPrefix:@"."] && [NSFileManager.defaultManager fileExistsAtPath:path isDirectory:&is_folder] && is_folder)
            add_folder(apps, path, NO);
    }
}
static NSArray<NSDictionary *> *all_apps(void) {
    NSMutableArray *apps = [NSMutableArray array];
    for (NSRunningApplication *r in NSWorkspace.sharedWorkspace.runningApplications)
        if (r.bundleURL && r.activationPolicy == NSApplicationActivationPolicyRegular) [apps addObject:app_at(r.bundleURL, r.localizedName)];
    add_folder(apps, @"/Applications", YES);
    add_folder(apps, [NSHomeDirectory() stringByAppendingPathComponent:@"Applications"], YES);
    add_folder(apps, @"/System/Applications", YES);
    add_folder(apps, @"/System/Library/CoreServices/Applications", NO);
    [apps addObject:app_at([NSURL fileURLWithPath:@"/System/Library/CoreServices/Finder.app"], nil)];
    return apps;
}

// What people say, and what the app is called.
static NSString *also_called(NSString *name) {
    static NSDictionary *d;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        d = @{ @"chrome": @"google chrome", @"edge": @"microsoft edge", @"brave": @"brave browser",
               @"vscode": @"visual studio code", @"vs code": @"visual studio code", @"code": @"visual studio code",
               @"word": @"microsoft word", @"excel": @"microsoft excel", @"powerpoint": @"microsoft powerpoint",
               @"outlook": @"microsoft outlook", @"teams": @"microsoft teams", @"zoom": @"zoom us", @"iterm2": @"iterm",
               @"settings": @"system settings", @"preferences": @"system settings", @"system preferences": @"system settings" };
    });
    return d[name];
}

static NSURL *app_named(NSString *exact, NSArray<NSDictionary *> *apps) {
    for (NSDictionary *a in apps) if ([[a[@"names"] firstObject] isEqualToString:exact]) return a[@"url"];
    for (NSDictionary *a in apps) if ([a[@"names"] containsObject:exact]) return a[@"url"];
    return nil;
}

// The exact name wins, then what people call it, then a name with these words in it. When
// several apps have the words, none is opened and the answer names them.
static NSURL *pick_app(NSString *asked, NSArray<NSDictionary *> *apps, NSString **problem) {
    NSString *want = tidy(asked), *alias = also_called(want);
    *problem = [NSString stringWithFormat:@"No app called “%@” was found.", asked];
    if (want.length == 0) return nil;
    NSURL *url = app_named(want, apps) ?: (alias ? app_named(alias, apps) : nil);
    if (url) return url;
    NSMutableDictionary<NSString *, NSDictionary *> *found = [NSMutableDictionary dictionary]; // one per name on disk
    NSString *words = [NSString stringWithFormat:@" %@ ", want];
    for (NSDictionary *a in apps)
        for (NSString *name in a[@"names"])
            if ([[NSString stringWithFormat:@" %@ ", name] containsString:words] && !found[a[@"shown"]]) found[a[@"shown"]] = a;
    if (found.count == 1) return found.allValues.firstObject[@"url"];
    if (found.count > 1) {
        NSArray *names = [found.allKeys sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
        *problem = [NSString stringWithFormat:@"Several apps match “%@”: %@. Say which one.", asked, [names componentsJoinedByString:@", "]];
    }
    return nil;
}

static NSURL *folder_named(NSString *asked) {
    NSString *want = tidy(asked);
    if ([want hasSuffix:@" folder"]) want = [want substringToIndex:want.length - 7];
    NSNumber *which = @{ @"downloads": @(NSDownloadsDirectory), @"documents": @(NSDocumentDirectory), @"desktop": @(NSDesktopDirectory) }[want];
    return which ? [NSFileManager.defaultManager URLsForDirectory:which.unsignedIntegerValue inDomains:NSUserDomainMask].firstObject : nil;
}

// Opens it and waits until the app is really in front, so the next step does not hit the old one.
static NSString *open_and_wait(Go g, NSURL *url, NSString *shown) {
    __block NSRunningApplication *app;
    __block BOOL failed = NO;
    dispatch_semaphore_t answered = dispatch_semaphore_create(0);
    void (^done)(NSRunningApplication *, NSError *) = ^(NSRunningApplication *r, NSError *e) {
        app = r;
        failed = e != nil;
        dispatch_semaphore_signal(answered);
    };
    NSWorkspaceOpenConfiguration *c = [NSWorkspaceOpenConfiguration configuration];
    if ([url.pathExtension isEqualToString:@"app"]) [NSWorkspace.sharedWorkspace openApplicationAtURL:url configuration:c completionHandler:done];
    else {
        // A page opens in the browser the person is already using.
        NSURL *here = !url.isFileURL && is_browser(g.app) ? [NSRunningApplication runningApplicationWithProcessIdentifier:g.app].bundleURL : nil;
        if (here) [NSWorkspace.sharedWorkspace openURLs:@[ url ] withApplicationAtURL:here configuration:c completionHandler:done];
        else [NSWorkspace.sharedWorkspace openURL:url configuration:c completionHandler:done];
    }

    CFAbsoluteTime end = CFAbsoluteTimeGetCurrent() + 15;
    while (dispatch_semaphore_wait(answered, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_MSEC))) {
        if (stopped(g)) return STOPPED;
        if (CFAbsoluteTimeGetCurrent() > end) return [NSString stringWithFormat:@"%@ is taking long to open.", shown];
    }
    if (failed) return [NSString stringWithFormat:@"%@ could not be opened.", shown];
    if (!app || app.activationPolicy != NSApplicationActivationPolicyRegular) return nil; // menu bar apps never come to the front
    if (wait_for_front(g, app.processIdentifier, 0.6)) return nil;
    [app activateWithOptions:0];
    if (wait_for_front(g, app.processIdentifier, 1.4)) return nil;
    return stopped(g) ? STOPPED : [NSString stringWithFormat:@"%@ is open but not in front yet. Look at the screen again.", shown];
}

static NSString *open_thing(Go g, NSDictionary *a) {
    NSString *address = rk_text(a, @"url"), *name = rk_text(a, @"app") ?: @"";
    if (address.length) {
        NSURL *url = [NSURL URLWithString:[address containsString:@"://"] ? address : [@"https://" stringByAppendingString:address]];
        if (![@[ @"http", @"https" ] containsObject:url.scheme.lowercaseString ?: @""]) return @"Only web addresses can be opened.";
        return open_and_wait(g, url, @"The address");
    }
    NSURL *folder = folder_named(name);
    if (folder) return open_and_wait(g, folder, @"The folder");
    NSString *problem;
    NSURL *app = pick_app(name, all_apps(), &problem);
    return app ? open_and_wait(g, app, app.lastPathComponent.stringByDeletingPathExtension) : problem;
}

#pragma mark - One action

// Finds where an action should happen: {ref}, or {x, y} in the picture. With `e`, the caller
// gets the element too and has to release it.
static NSString *place(NSDictionary *a, NSString *rk, NSString *xk, NSString *yk, CGPoint *p, AXUIElementRef *e) {
    NSString *ref = rk_text(a, rk), *problem = nil;
    if (ref.length) {
        AXUIElementRef found = rk_copy_element(ref, &problem);
        if (!found) return problem;
        CGRect f;
        BOOL placed = rk_element_frame(found, &f);
        if (placed) *p = CGPointMake(CGRectGetMidX(f), CGRectGetMidY(f));
        if (placed && e) *e = found; else CFRelease(found);
        return placed ? nil : @"That item is gone. Look at the screen again.";
    }
    NSNumber *x = rk_number(a, xk), *y = rk_number(a, yk);
    if (!x || !y) return @"The action did not say where.";
    return rk_frame_to_point(x.doubleValue, y.doubleValue, p) ? nil : @"That place is outside the picture.";
}

static NSString *do_click(Go g, NSDictionary *a) {
    CGPoint p = CGPointZero;
    AXUIElementRef e = NULL;
    NSString *bad = place(a, @"ref", @"x", @"y", &p, &e);
    if (bad) return bad;
    int count = MAX(1, MIN(3, rk_number(a, @"count").intValue));
    BOOL right = [rk_text(a, @"button") isEqualToString:@"right"];
    BOOL by_mouse = rk_number(a, @"by_mouse").boolValue;
    if (!e) return click_place(g, p, right, count, by_mouse);
    NSString *problem = click_element(g, e, p, right, count, by_mouse);
    CFRelease(e);
    return problem;
}

// Puts the keyboard in the right field, when the action names one.
static NSString *focus_field(Go g, NSDictionary *a) {
    BOOL by_ref = rk_text(a, @"ref").length > 0;
    if (!by_ref && !rk_number(a, @"x")) return nil;
    CGPoint p = CGPointZero;
    AXUIElementRef e = NULL;
    NSString *bad = place(a, @"ref", @"x", @"y", &p, &e);
    if (bad) return bad;
    if (!e) e = copy_element_at(g, p);
    BOOL secret = e && rk_element_is_password(e);
    BOOL focused = by_ref && !secret && AXUIElementSetAttributeValue(e, kAXFocusedAttribute, kCFBooleanTrue) == kAXErrorSuccess;
    if (e) CFRelease(e);
    if (secret) return PASSWORD;
    if (!focused) { bad = click(g, p, NO, 1); if (bad) return bad; }
    return rest(g, 0.06) ? nil : STOPPED;
}

static NSString *do_type(Go g, NSDictionary *a) {
    NSString *bad = focus_field(g, a), *text = rk_text(a, @"text") ?: @"";
    if (bad) return bad;
    if (rk_number(a, @"replace").boolValue) {
        if (typing_a_password(g)) return PASSWORD;
        bad = straight_to && select_all(g) ? nil : press(g, @"cmd+a");
        if (bad) return bad;
        if (text.length == 0) return press(g, @"delete");
    }
    return type_text(g, text);
}

static NSString *do_scroll(Go g, NSDictionary *a) {
    CGPoint p = CGPointZero;
    BOOL somewhere = rk_text(a, @"ref").length || rk_number(a, @"x");
    NSString *bad = somewhere ? place(a, @"ref", @"x", @"y", &p, NULL) : nil;
    int down = rk_number(a, @"down").intValue;
    if (bad) return bad;
    if (straight_to && down && scroll_quietly(g, somewhere ? p : middle_of_window(g), down * 40.0, &bad)) return bad;
    way = "mouse";
    bad = scroll(g, p, somewhere, down, rk_number(a, @"right").intValue);
    // macOS drops the mouse wheel here, so "done" would not be true.
    return bad ?: straight_to ? @"This could not be scrolled. macOS lets Rakta control only some apps, and drops its mouse wheel." : nil;
}

static NSString *do_drag(Go g, NSDictionary *a) {
    CGPoint from = CGPointZero, to = CGPointZero;
    NSString *bad = place(a, @"ref", @"x", @"y", &from, NULL) ?: place(a, @"to_ref", @"to_x", @"to_y", &to, NULL);
    return bad ?: drag(g, from, to);
}

// The play and volume keys belong to the whole Mac, not to one app.
static NSString *const NEEDS_ALL = @"macOS lets Rakta control only some apps, so it cannot press the play and volume keys.";
static NSString *const LOCKED = @"macOS has not allowed Rakta to control this app yet.";

static NSString *run(Go g, NSDictionary *a, NSRunningApplication *app) {
    NSString *what = rk_text(a, @"do") ?: @"";
    if (stopped(g)) return STOPPED;
    if ([what isEqualToString:@"open"]) return open_thing(g, a);
    if ([what isEqualToString:@"wait"]) return rest(g, MIN(10.0, rk_number(a, @"ms").doubleValue / 1000)) ? nil : STOPPED;
    if (!AXIsProcessTrusted()) return @"macOS has not allowed Rakta to control apps yet.";
    NSNumber *media = [what isEqualToString:@"press"] ? media_key(rk_text(a, @"keys") ?: @"") : nil;
    BOOL free_hands = CGPreflightPostEventAccess();
    straight_to = free_hands ? 0 : g.app;
    if (media && !free_hands) return NEEDS_ALL;
    if (media) { press_media(media); return nil; }
    if (app && !rk_may_control(app)) return LOCKED;
    NSString *bad = give_back_front(g);
    if (bad) return bad;
    if ([what isEqualToString:@"press"]) return press(g, rk_text(a, @"keys") ?: @"");
    if ([what isEqualToString:@"menu"]) return choose_menu(g, [a[@"path"] isKindOfClass:NSArray.class] ? a[@"path"] : @[]);

    NSString *(*with_mouse)(Go, NSDictionary *) = [what isEqualToString:@"click"] ? do_click : [what isEqualToString:@"type"] ? do_type
        : [what isEqualToString:@"scroll"] ? do_scroll : [what isEqualToString:@"drag"] ? do_drag : NULL;
    if (!with_mouse) return [NSString stringWithFormat:@"Rakta does not know how to “%@”.", what];
    step_aside();
    NSString *problem = with_mouse(g, a);
    step_back();
    return problem;
}

void rk_act(uint64_t number, const uint8_t *json, size_t len) {
    ready();
    NSDictionary *a = rk_object(json, len);
    uint64_t now = atomic_load(&turn);
    dispatch_async(hands, ^{
        NSRunningApplication *app = rk_target_app();
        Go g = { now, app.processIdentifier };
        rk_screen_step_begins();
        way = "-";
        NSString *problem = run(g, a, app);
        // The kind of step and how it went. Never what was typed or pressed.
        fprintf(stderr, "step %s by %s: %s\n", rk_text(a, @"do").UTF8String ?: "?", way, !problem ? "ok" : problem == STOPPED ? "stopped" : problem == LOCKED ? "not allowed" : "did not work");
        if (problem == LOCKED || problem == NEEDS_ALL) {
            BOOL all = problem == NEEDS_ALL;
            rk_post(@{ @"kind": @"locked", @"id": @(number), @"app": all ? @"" : app.localizedName ?: @"this app",
                       @"bundle": all ? @"" : app.bundleIdentifier ?: @"" });
            return;
        }
        rk_post(@{ @"kind": @"acted", @"id": @(number), @"ok": @((bool)(problem == nil)), @"text": problem ?: @"" });
    });
}
