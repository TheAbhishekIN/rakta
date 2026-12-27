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
    for (int up = 0; here && up < 40; up++) {
        id role = rk_ax((__bridge AXUIElementRef)here, kAXRoleAttribute);
        if ([role isEqual:@"AXWebArea"]) return YES;
        if (!role || [role isEqual:@"AXWindow"]) return NO;
        here = rk_ax((__bridge AXUIElementRef)here, kAXParentAttribute);
    }
    return NO;
}

// The words or the picture inside a button say yes to a press and then do nothing. So this
// looks for the button around them, and answers nil when a press would mean nothing.
static id button_around(AXUIElementRef e) {
    // On a web page everything with a click handler can be pressed, and it can lie further out.
    BOOL page = on_page(e);
    id here = (__bridge id)e;
    for (int up = 0; here && up < (page ? 8 : 5); up++) {
        id role = rk_ax((__bridge AXUIElementRef)here, kAXRoleAttribute);
        if ([@[ @"AXWindow", @"AXWebArea", @"AXTextField", @"AXTextArea", @"AXComboBox" ] containsObject:role ?: @"AXWindow"]) return nil;
        if (!page && [@[ @"AXRow", @"AXCell" ] containsObject:role]) return nil;
        if ((page || is_pressable(role)) && can_do((__bridge AXUIElementRef)here, kAXPressAction)) return here;
        if (is_pressable(role)) return nil;
        here = rk_ax((__bridge AXUIElementRef)here, kAXParentAttribute);
    }
    return nil;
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

static BOOL is_field(id role) { return [@[ @"AXTextField", @"AXTextArea", @"AXSearchField", @"AXComboBox" ] containsObject:role ?: @""]; }
static BOOL take_keyboard(AXUIElementRef e) {
    if (AXUIElementSetAttributeValue(e, kAXFocusedAttribute, kCFBooleanTrue) != kAXErrorSuccess) return NO;
    id on = rk_ax(e, kAXFocusedAttribute);
    return [on isKindOfClass:NSNumber.class] && [on boolValue];
}

static NSString *click_place(Go g, CGPoint p, BOOL right, int count, BOOL by_mouse) {
    AXUIElementRef e = !right && count == 1 && !by_mouse ? copy_element_at(g, p) : NULL;
    id button = e ? button_around(e) : nil;
    Press done = button ? perform(g, (__bridge AXUIElementRef)button, kAXPressAction) : CANNOT;
    if (e) CFRelease(e);
    if (stopped(g)) return STOPPED;
    return done == PRESSED ? nil : done == NOT_SURE ? UNSURE : click(g, p, right, count);
}

// `by_mouse`: pressing it changed nothing the last time.
static NSString *click_element(Go g, AXUIElementRef e, CGPoint p, BOOL right, int count, BOOL by_mouse) {
    Press done = CANNOT;
    if (count == 1 && !by_mouse) {
        id button = right ? nil : button_around(e);
        if (right && can_do(e, kAXShowMenuAction)) done = perform(g, e, kAXShowMenuAction);
        else if (button) done = perform(g, (__bridge AXUIElementRef)button, kAXPressAction);
        else if (!right && is_field(rk_ax(e, kAXRoleAttribute)) && take_keyboard(e)) done = PRESSED;
    }
    if (stopped(g)) return STOPPED;
    return done == PRESSED ? nil : done == NOT_SURE ? UNSURE : click(g, into_view(g, e, p), right, count);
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
    BOOL bar = before.length && !on_page(focus) && is_browser(g.app), done = straight_to && value && confirm_field(focus);
    // Only the address bar can be checked, so only there is a second try safe.
    if (bar && done) done = left_the_bar(g, focus, before, 0.4);
    if (!done) key(kVK_Return, 0);
    BOOL worked = !bar || done || left_the_bar(g, focus, before, 0.5);
    if (focus) CFRelease(focus);
    return worked ? nil : @"Return did nothing in the address bar. Use open with the full web address instead.";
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
    if (typing_a_password(g)) return PASSWORD;
    NSString *s = with_plain_lines(text), *before = focused_text(g);
    if (straight_to && s.length > 1 && [s hasSuffix:@"\n"]) {
        NSString *bad = type_text(g, [s substringToIndex:s.length - 1]);
        return bad ?: rest(g, 0.05) ? press_return(g) : STOPPED;
    }
    if (straight_to && insert_text(g, s, before)) return nil;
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
    else [NSWorkspace.sharedWorkspace openURL:url configuration:c completionHandler:done];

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
    return bad ?: scroll(g, p, somewhere, rk_number(a, @"down").intValue, rk_number(a, @"right").intValue);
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
        NSString *problem = run(g, a, app);
        if (problem == LOCKED || problem == NEEDS_ALL) {
            BOOL all = problem == NEEDS_ALL;
            rk_post(@{ @"kind": @"locked", @"id": @(number), @"app": all ? @"" : app.localizedName ?: @"this app",
                       @"bundle": all ? @"" : app.bundleIdentifier ?: @"" });
            return;
        }
        rk_post(@{ @"kind": @"acted", @"id": @(number), @"ok": @((bool)(problem == nil)), @"text": problem ?: @"" });
    });
}
