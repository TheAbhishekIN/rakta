// The menu bar icon and the global shortcut.
#import "shared.h"
#import <Carbon/Carbon.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <ServiceManagement/ServiceManagement.h>

@interface RKMenu : NSObject
@end
@implementation RKMenu
- (void)pick:(NSMenuItem *)item { rk_post(@{ @"kind": @"menu", @"text": item.representedObject }); }
- (void)quit:(NSAppleEventDescriptor *)event reply:(NSAppleEventDescriptor *)reply {
    dispatch_async(dispatch_get_main_queue(), ^{ rk_quit(); }); // after the answer has gone out
}
@end

static NSStatusItem *item;
static RKMenu *target;
static EventHotKeyRef shortcut;
static CFAbsoluteTime pressed_at;
static void watch_dragging(void);

static void add(NSMenu *menu, NSString *title, NSString *what, NSString *key) {
    NSMenuItem *m = [menu addItemWithTitle:title action:@selector(pick:) keyEquivalent:key];
    m.target = target;
    m.representedObject = what;
}

void rk_menubar_start(void) {
    if (item) return;
    rk_follow_front_app();
    watch_dragging();
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    target = [RKMenu new];
    // Blood's windows do not end the app when macOS asks: the Dock's Quit, or logging out.
    [NSAppleEventManager.sharedAppleEventManager setEventHandler:target andSelector:@selector(quit:reply:)
                                                   forEventClass:kCoreEventClass andEventID:kAEQuitApplication];
    item = [NSStatusBar.systemStatusBar statusItemWithLength:NSSquareStatusItemLength];
    NSMenu *menu = [NSMenu new];
    add(menu, @"Talk to Rakta", @"listen", @"");
    add(menu, @"Show or hide the bar", @"bar", @"");
    add(menu, @"Stop", @"stop", @"");
    [menu addItem:NSMenuItem.separatorItem];
    add(menu, @"Settings…", @"settings", @",");
    add(menu, @"Quit Rakta", @"quit", @"q");
    item.menu = menu;
    rk_menubar_state((const uint8_t *)"idle", 4);
}

void rk_menubar_state(const uint8_t *state, size_t len) {
    NSDictionary *pictures = @{ @"idle": @"drop", @"listening": @"waveform", @"working": @"drop.fill", @"asking": @"exclamationmark.bubble" };
    NSString *name = pictures[rk_string(state, len)] ?: @"drop";
    static NSString *shown;
    if ([name isEqualToString:shown]) return; // redrawing the icon is surprisingly costly
    shown = name;
    NSImage *image = [NSImage imageWithSystemSymbolName:name accessibilityDescription:@"Rakta"];
    image.template = YES;
    item.button.image = image;
}

static OSStatus on_shortcut(EventHandlerCallRef next, EventRef e, void *unused) {
    EventHotKeyID which;
    GetEventParameter(e, kEventParamDirectObject, typeEventHotKeyID, NULL, sizeof which, NULL, &which);
    if (which.signature != 'Rkta') return eventNotHandledErr;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (GetEventKind(e) == kEventHotKeyPressed) {
        pressed_at = now;
        CFAbsoluteTime mine = now;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            if (pressed_at == mine) rk_post(@{ @"kind": @"shortcut", @"text": @"hold" });
        });
    } else {
        rk_post(@{ @"kind": @"shortcut", @"text": now - pressed_at < 0.3 ? @"tap" : @"let_go" });
        pressed_at = 0;
    }
    return noErr;
}

// 0: Control-Shift-Space, 1: Option-Space, 2: Control-Option-R
uint64_t rk_set_shortcut(uint64_t choice) {
    static BOOL installed;
    if (!installed) {
        EventTypeSpec kinds[] = { { kEventClassKeyboard, kEventHotKeyPressed }, { kEventClassKeyboard, kEventHotKeyReleased } };
        InstallApplicationEventHandler(on_shortcut, 2, kinds, NULL, NULL);
        installed = YES;
    }
    if (shortcut) { UnregisterEventHotKey(shortcut); shortcut = NULL; }
    UInt32 keys[] = { kVK_Space, kVK_Space, kVK_ANSI_R };
    UInt32 mods[] = { controlKey | shiftKey, optionKey, controlKey | optionKey };
    if (choice > 2) choice = 0;
    EventHotKeyID mine = { 'Rkta', 1 };
    return RegisterEventHotKey(keys[choice], mods[choice], mine, GetApplicationEventTarget(), 0, &shortcut) == noErr;
}

// The bar goes where the person puts it, and it never takes the keyboard from the app in front.
static NSRect stay_there(id self, SEL _cmd, NSRect wanted, NSScreen *screen) { return wanted; }
static BOOL may_take_keys(NSWindow *self, SEL _cmd) { return !self.ignoresMouseEvents && ![self.title isEqualToString:@"Rakta"]; }

static NSWindow *bar_window(void) {
    for (NSWindow *w in NSApp.windows) if ([w.title isEqualToString:@"Rakta"]) return w;
    return nil;
}

// Slides the bar to its place. `top` counts up from the bottom of the main display.
void rk_place_bar(double left, double top) {
    NSWindow *w = bar_window();
    if (!w) return;
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *c) {
        c.duration = 0.22;
        c.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
        [w.animator setFrame:NSMakeRect(left, top - w.frame.size.height, w.frame.size.width, w.frame.size.height) display:YES];
    }];
}

// The bar can be dragged by any part of it. A press that does not move stays a normal click.
static void watch_dragging(void) {
    static NSPoint grabbed;
    static BOOL pressed, dragging;
    [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskLeftMouseDown | NSEventMaskLeftMouseDragged | NSEventMaskLeftMouseUp handler:^NSEvent *(NSEvent *e) {
        NSWindow *w = bar_window();
        NSPoint mouse = NSEvent.mouseLocation;
        if (e.type == NSEventTypeLeftMouseDown) {
            pressed = w && e.window == w;
            dragging = NO;
            grabbed = NSMakePoint(mouse.x - w.frame.origin.x, mouse.y - w.frame.origin.y);
            return e;
        }
        if (!pressed || !w) return e;
        if (e.type == NSEventTypeLeftMouseDragged) {
            NSPoint to = NSMakePoint(mouse.x - grabbed.x, mouse.y - grabbed.y);
            if (!dragging && hypot(to.x - w.frame.origin.x, to.y - w.frame.origin.y) < 4) return e;
            if (!dragging) {
                dragging = YES;
                // Ends the press far outside every button, so letting go does not click one.
                [NSApp postEvent:[NSEvent mouseEventWithType:NSEventTypeLeftMouseUp location:NSMakePoint(-5000, -5000) modifierFlags:0 timestamp:e.timestamp
                    windowNumber:w.windowNumber context:nil eventNumber:e.eventNumber clickCount:1 pressure:0] atStart:YES];
            }
            [w setFrameOrigin:to];
            return nil;
        }
        if (dragging && e.locationInWindow.x < -4000) return e; // the end we made above
        pressed = NO;
        if (!dragging) return e;
        dragging = NO;
        NSRect room = (w.screen ?: NSScreen.mainScreen).visibleFrame, f = w.frame;
        f.origin.x = MIN(MAX(f.origin.x, NSMinX(room) + 6), NSMaxX(room) - f.size.width - 6);
        CGFloat top = MIN(MAX(NSMaxY(f), NSMinY(room) + 60), NSMaxY(room) - 6);
        rk_post(@{ @"kind": @"bar_moved", @"left": @(f.origin.x), @"top": @(top) });
        return nil;
    }];
}

// Keeps the bar above other windows and on every desktop.
void rk_raise_bar(void) {
    for (NSWindow *w in NSApp.windows) {
        if (![w.title isEqualToString:@"Rakta"]) continue;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            class_replaceMethod(w.class, @selector(constrainFrameRect:toScreen:), (IMP)stay_there, "{CGRect={CGPoint=dd}{CGSize=dd}}@:{CGRect={CGPoint=dd}{CGSize=dd}}@");
            class_replaceMethod(w.class, @selector(canBecomeKeyWindow), (IMP)may_take_keys, "B@:");
        });
        w.level = NSStatusWindowLevel + 1;
        w.hasShadow = NO;
        w.opaque = NO;
        w.backgroundColor = NSColor.clearColor;
        w.contentView.layer.opaque = NO;
        w.movable = NO;
        w.collectionBehavior |= NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;
    }
}
void rk_show_self(void) { [NSApp activateIgnoringOtherApps:YES]; }
void rk_quit(void) {
    rk_log_clean_end();
    exit(0);
}

void rk_copy_text(const uint8_t *text, size_t len) {
    [NSPasteboard.generalPasteboard clearContents];
    [NSPasteboard.generalPasteboard setString:rk_string(text, len) forType:NSPasteboardTypeString];
}

uint64_t rk_open_at_login(uint64_t choice) {
    SMAppService *me = SMAppService.mainAppService;
    if (choice == 1) [me registerAndReturnError:nil];
    if (choice == 0) [me unregisterAndReturnError:nil];
    return me.status == SMAppServiceStatusEnabled;
}
