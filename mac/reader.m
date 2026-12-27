// Reads the app in front: its buttons, fields and words, each with a short name like "e12".
//
// Names are only good until the next read. What a password field holds is never read.
#import "shared.h"
#include <stdatomic.h>

#define MOST_ITEMS 260
#define MOST_DEPTH 45
#define TIME_LIMIT 1.2
#define ANSWER_TIME 0.4   // seconds one app gets to answer one question

static NSMutableDictionary<NSString *, NSDictionary *> *named; // guarded by @synchronized(lock_object())
static NSArray *password_fields;                               // the same guard
static NSRunningApplication *last_app;                         // the same guard

static id lock_object(void) {
    static id o;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ o = [NSObject new]; named = [NSMutableDictionary dictionary]; });
    return o;
}

#pragma mark - The app in front

// While Rakta's own Settings window is in front, this is the last other app.
NSRunningApplication *rk_target_app(void) {
    NSRunningApplication *front = NSWorkspace.sharedWorkspace.frontmostApplication;
    @synchronized(lock_object()) {
        if (front && front.processIdentifier != getpid()) last_app = front;
        return last_app;
    }
}

static void prepare_pages(NSRunningApplication *app);

// Remembers the person's app from the start, so opening Settings does not lose it.
void rk_follow_front_app(void) {
    (void)rk_target_app();
    [NSWorkspace.sharedWorkspace.notificationCenter addObserverForName:NSWorkspaceDidActivateApplicationNotification object:nil
        queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) { prepare_pages(rk_target_app()); }];
}

#pragma mark - One element

// The time limit set here holds for every element in Rakta, not only this one.
AXUIElementRef rk_copy_whole_mac(void) {
    AXUIElementRef all = AXUIElementCreateSystemWide();
    AXUIElementSetMessagingTimeout(all, ANSWER_TIME);
    return all;
}
AXUIElementRef rk_copy_app(pid_t pid) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ CFRelease(rk_copy_whole_mac()); });
    AXUIElementRef app = AXUIElementCreateApplication(pid);
    AXUIElementSetMessagingTimeout(app, ANSWER_TIME);
    return app;
}

id rk_ax(AXUIElementRef e, CFStringRef name) {
    if (!e) return nil;
    CFTypeRef v = NULL;
    return AXUIElementCopyAttributeValue(e, name, &v) == kAXErrorSuccess ? CFBridgingRelease(v) : nil;
}

// In a batch, a missing attribute comes back as an error value.
static BOOL is_missing(id v) {
    if (v == NSNull.null) return YES;
    return CFGetTypeID((__bridge CFTypeRef)v) == AXValueGetTypeID()
        && AXValueGetType((__bridge AXValueRef)v) == kAXValueTypeAXError;
}

// Everything Rakta wants to know about an element, in one question to the app. The value is
// not here: it is only read once it is clear that this is not a password.
static NSDictionary<NSString *, id> *look_at(AXUIElementRef e) {
    static NSArray *wanted;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        wanted = @[ (id)kAXRoleAttribute, (id)kAXSubroleAttribute, (id)kAXPositionAttribute, (id)kAXSizeAttribute,
                    (id)kAXTitleAttribute, (id)kAXDescriptionAttribute, (id)kAXTitleUIElementAttribute,
                    (id)kAXPlaceholderValueAttribute, (id)kAXHelpAttribute, (id)kAXEnabledAttribute,
                    (id)kAXFocusedAttribute, (id)kAXVisibleChildrenAttribute, (id)kAXChildrenAttribute ];
    });
    CFArrayRef got = NULL;
    if (AXUIElementCopyMultipleAttributeValues(e, (__bridge CFArrayRef)wanted, 0, &got) != kAXErrorSuccess || !got) return @{};
    NSArray *values = CFBridgingRelease(got);
    NSMutableDictionary *seen = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < MIN(values.count, wanted.count); i++)
        if (!is_missing(values[i])) seen[wanted[i]] = values[i];
    return seen;
}
static NSString *text_in(NSDictionary *seen, CFStringRef name) { return rk_text(seen, (__bridge NSString *)name); }

static BOOL unpack(id v, AXValueType type, void *out) {
    if (!v || CFGetTypeID((__bridge CFTypeRef)v) != AXValueGetTypeID()) return NO;
    return AXValueGetType((__bridge AXValueRef)v) == type && AXValueGetValue((__bridge AXValueRef)v, type, out);
}
static BOOL frame_from(id position, id size, CGRect *out) {
    CGRect f;
    if (!unpack(position, kAXValueTypeCGPoint, &f.origin) || !unpack(size, kAXValueTypeCGSize, &f.size)) return NO;
    if (!isfinite(f.origin.x) || !isfinite(f.origin.y) || !isfinite(f.size.width) || !isfinite(f.size.height)) return NO;
    *out = f;
    return YES;
}
static BOOL frame_in(NSDictionary *seen, CGRect *out) {
    return frame_from(seen[(id)kAXPositionAttribute], seen[(id)kAXSizeAttribute], out);
}
BOOL rk_element_frame(AXUIElementRef e, CGRect *out) {
    return frame_from(rk_ax(e, kAXPositionAttribute), rk_ax(e, kAXSizeAttribute), out);
}

// Some apps say it in the role, most in the subrole.
static BOOL is_password(id role, id subrole) {
    NSString *secure = (__bridge NSString *)kAXSecureTextFieldSubrole;
    return [secure isEqual:role] || [secure isEqual:subrole];
}
BOOL rk_element_is_password(AXUIElementRef e) {
    return is_password(rk_ax(e, kAXRoleAttribute), rk_ax(e, kAXSubroleAttribute));
}

#pragma mark - Names

// Invisible characters make two names that look the same differ. The joiners inside emoji and
// some scripts (200C, 200D) stay, because words need them.
static NSString *without_invisible(NSString *s) {
    static NSCharacterSet *invisible;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableCharacterSet *c = [NSMutableCharacterSet characterSetWithRange:NSMakeRange(0x200B, 1)];
        [c addCharactersInRange:NSMakeRange(0x200E, 2)];  // direction marks
        [c addCharactersInRange:NSMakeRange(0x202A, 5)];
        [c addCharactersInRange:NSMakeRange(0x2060, 1)];
        [c addCharactersInRange:NSMakeRange(0x2066, 4)];
        [c addCharactersInRange:NSMakeRange(0xFEFF, 1)];
        invisible = c;
    });
    if ([s rangeOfCharacterFromSet:invisible].location == NSNotFound) return s;
    return [[s componentsSeparatedByCharactersInSet:invisible] componentsJoinedByString:@""];
}
static NSString *shortened(NSString *s, NSUInteger most) {
    s = [[without_invisible(s) componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet] componentsJoinedByString:@" "];
    s = [s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    if (s.length <= most) return s;
    NSRange r = [s rangeOfComposedCharacterSequenceAtIndex:most];
    return [[s substringToIndex:r.location] stringByAppendingString:@"…"];
}

static NSDictionary<NSString *, NSString *> *plain_roles(void) {
    static NSDictionary *d;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        d = @{ @"AXButton": @"button", @"AXMenuButton": @"menu button", @"AXPopUpButton": @"menu button",
               @"AXTextField": @"field", @"AXSecureTextField": @"field", @"AXTextArea": @"field", @"AXComboBox": @"field",
               @"AXSearchField": @"field", @"AXCheckBox": @"checkbox", @"AXRadioButton": @"choice", @"AXLink": @"link",
               @"AXSlider": @"slider", @"AXMenuItem": @"menu item", @"AXMenuBarItem": @"menu",
               @"AXDisclosureTriangle": @"button", @"AXStaticText": @"text", @"AXHeading": @"heading",
               @"AXImage": @"image", @"AXCell": @"cell", @"AXTab": @"tab", @"AXIncrementor": @"stepper" };
    });
    return d;
}
static BOOL is_words(NSString *role) { return [@[ @"AXStaticText", @"AXHeading" ] containsObject:role]; }

// The name people see, and what the element holds. A password is never read.
static NSString *name_of(AXUIElementRef e, NSDictionary *seen, NSString **holds) {
    NSString *role = text_in(seen, kAXRoleAttribute);
    BOOL secret = is_password(role, text_in(seen, kAXSubroleAttribute));
    id v = secret ? nil : rk_ax(e, kAXValueAttribute);
    NSString *value = [v isKindOfClass:NSString.class] ? v : [v isKindOfClass:NSNumber.class] ? [v stringValue] : @"";
    NSString *name = text_in(seen, kAXTitleAttribute);
    if (!name.length) name = text_in(seen, kAXDescriptionAttribute);
    if (!name.length) {
        id label = seen[(id)kAXTitleUIElementAttribute];
        id words = label ? rk_ax((__bridge AXUIElementRef)label, kAXValueAttribute) : nil;
        if ([words isKindOfClass:NSString.class]) name = words;
    }
    if (!name.length) name = text_in(seen, kAXPlaceholderValueAttribute);
    if (!name.length) name = text_in(seen, kAXHelpAttribute);
    if (!name.length && is_words(role)) { name = value; value = @""; }
    if (holds) *holds = value;
    return name ?: @"";
}

#pragma mark - The walk

// Where in the app the walk is. Menus and dialogs lie on top, so they are listed first.
typedef enum { IN_WINDOW, IN_MENU, IN_DIALOG } Layer;

@interface RKReading : NSObject
@property NSMutableArray *on_top, *below;
@property NSMutableDictionary *names;
@property NSMutableArray *passwords;
@property NSMutableString *dialog_text;
@property CFAbsoluteTime end;
@property int count;
@property BOOL cut, saw_page, empty_page;
@property CGRect visible; // what lies outside is skipped; empty means take everything
@end
@implementation RKReading
@end

static RKReading *new_reading(void) {
    RKReading *r = [RKReading new];
    r.on_top = [NSMutableArray array];
    r.below = [NSMutableArray array];
    r.names = [NSMutableDictionary dictionary];
    r.passwords = [NSMutableArray array];
    r.dialog_text = [NSMutableString string];
    r.end = CFAbsoluteTimeGetCurrent() + TIME_LIMIT;
    return r;
}

static Layer layer_of(NSString *role, NSString *subrole, Layer now) {
    if (now == IN_DIALOG) return now;
    if ([role isEqualToString:@"AXSheet"]) return IN_DIALOG;
    if ([@[ @"AXDialog", @"AXSystemDialog", @"AXApplicationDialog", @"AXApplicationAlertDialog" ] containsObject:subrole ?: @""]) return IN_DIALOG;
    if ([@[ @"AXPopover", @"AXMenu" ] containsObject:role ?: @""]) return IN_MENU;
    return now;
}

// Adds one element to the list. Answers its name, or nil when it was left out.
static NSString *add_item(RKReading *r, AXUIElementRef e, NSDictionary *seen, CGRect f, Layer layer, NSString *parent) {
    NSString *role = text_in(seen, kAXRoleAttribute), *plain = plain_roles()[role ?: @""];
    if (!plain || f.size.width < 3 || f.size.height < 3) return nil;
    NSString *holds = @"", *full = name_of(e, seen, &holds), *name = shortened(full, 120);
    holds = shortened(holds, 160);
    BOOL words = is_words(role), secret = is_password(role, text_in(seen, kAXSubroleAttribute));
    if (words && layer == IN_DIALOG && r.dialog_text.length < 300 && name.length) [r.dialog_text appendFormat:@"%@ ", full];
    if (words && [name isEqualToString:parent ?: @""]) return nil;
    if (!name.length && !holds.length && (words || [@[ @"image", @"cell" ] containsObject:plain])) return nil;

    r.count++;
    NSString *ref = [NSString stringWithFormat:@"e%d", r.count];
    r.names[ref] = @{ @"element": (__bridge id)e, @"role": role, @"name": name, @"frame": [NSValue valueWithRect:f] };
    if (secret) [r.passwords addObject:(__bridge id)e];
    NSNumber *on = rk_number(seen, (id)kAXEnabledAttribute), *focus = rk_number(seen, (id)kAXFocusedAttribute);
    [layer == IN_WINDOW ? r.below : r.on_top addObject:@{
        @"ref": ref, @"role": secret ? @"password field" : plain, @"name": name, @"value": holds,
        @"off": @((bool)(on && !on.boolValue)), @"focused": @((bool)focus.boolValue), @"dialog": @((bool)(layer != IN_WINDOW)),
        @"x": @(round(f.origin.x)), @"y": @(round(f.origin.y)), @"w": @(round(f.size.width)), @"h": @(round(f.size.height)) }];
    return name;
}

static NSArray *children_in(NSDictionary *seen) {
    NSArray *c = seen[(id)kAXVisibleChildrenAttribute];
    if (![c isKindOfClass:NSArray.class] || c.count == 0) c = seen[(id)kAXChildrenAttribute];
    return [c isKindOfClass:NSArray.class] ? c : @[];
}

static void walk(RKReading *r, AXUIElementRef e, int depth, Layer layer, NSString *parent) {
    if (r.count >= MOST_ITEMS || depth > MOST_DEPTH || CFAbsoluteTimeGetCurrent() > r.end) { r.cut = YES; return; }
    NSDictionary *seen = look_at(e);
    NSString *role = text_in(seen, kAXRoleAttribute);
    CGRect f = CGRectZero, outer = r.visible;
    BOOL placed = frame_in(seen, &f);
    Layer mine = layer_of(role, text_in(seen, kAXSubroleAttribute), layer);
    if (mine != layer) r.visible = placed ? f : CGRectZero; // it may reach outside its window
    else if (placed && f.size.width > 0 && !CGRectIsEmpty(outer) && !CGRectIntersectsRect(f, outer)) return;

    NSArray *children = children_in(seen);
    if ([role isEqualToString:@"AXWebArea"]) {
        r.saw_page = YES;
        if (children.count == 0) r.empty_page = YES;
    }
    NSString *name = (placed ? add_item(r, e, seen, f, mine, parent) : nil) ?: parent;
    for (id c in children) walk(r, (__bridge AXUIElementRef)c, depth + 1, mine, name);
    r.visible = outer;
}

static void walk_top(RKReading *r, id e, Layer layer) {
    CGRect f = CGRectZero;
    if (layer != IN_MENU) rk_element_frame((__bridge AXUIElementRef)e, &f);
    r.visible = f;
    walk(r, (__bridge AXUIElementRef)e, 0, layer, nil);
}

#pragma mark - A whole app

static BOOL has_role(id e, NSString *role) { return [rk_ax((__bridge AXUIElementRef)e, kAXRoleAttribute) isEqual:role]; }
static NSArray *list(AXUIElementRef e, CFStringRef name) {
    id v = rk_ax(e, name);
    return [v isKindOfClass:NSArray.class] ? v : @[];
}

static void walk_open_menus(RKReading *r, AXUIElementRef app) {
    for (id c in list(app, kAXChildrenAttribute)) if (has_role(c, @"AXMenu")) walk_top(r, c, IN_MENU);
    id bar = rk_ax(app, kAXMenuBarAttribute);
    for (id m in bar ? list((__bridge AXUIElementRef)bar, kAXChildrenAttribute) : @[]) {
        id open = rk_ax((__bridge AXUIElementRef)m, kAXSelectedAttribute);
        if ([open isKindOfClass:NSNumber.class] && [open boolValue]) walk_top(r, m, IN_MENU);
    }
}

static BOOL is_modal(id window) {
    id v = rk_ax((__bridge AXUIElementRef)window, kAXModalAttribute);
    return [v isKindOfClass:NSNumber.class] && [v boolValue];
}

// Menus first, then whatever waits for an answer, then the window itself.
static RKReading *read_once(AXUIElementRef app, id front, id main) {
    RKReading *r = new_reading();
    walk_open_menus(r, app);
    for (id w in list(app, kAXWindowsAttribute)) if (is_modal(w) && ![w isEqual:front]) walk_top(r, w, IN_DIALOG);
    if (!front) return r;
    // Sheets go before the rest, or a long window could use up all the room.
    NSMutableArray *sheets = [NSMutableArray array];
    for (id c in list((__bridge AXUIElementRef)front, kAXChildrenAttribute)) if (has_role(c, @"AXSheet")) [sheets addObject:c];
    for (id s in sheets) walk_top(r, s, IN_DIALOG);
    if (sheets.count == 0) walk_top(r, front, is_modal(front) ? IN_DIALOG : IN_WINDOW);
    else {
        // The window under a sheet does not answer to clicks, but its words can still matter.
        CGRect f = CGRectZero;
        rk_element_frame((__bridge AXUIElementRef)front, &f);
        r.visible = f;
        for (id c in list((__bridge AXUIElementRef)front, kAXChildrenAttribute))
            if (![sheets containsObject:c]) walk(r, (__bridge AXUIElementRef)c, 1, IN_WINDOW, nil);
    }
    if (main && ![main isEqual:front]) walk_top(r, main, IN_WINDOW);
    return r;
}

// Chrome, Electron and similar apps only describe their pages when asked to, each kind with its
// own word. Chrome does not know Electron's word, and says nothing about it.
static CFStringRef word_for_pages(NSURL *bundle) {
    NSString *folder = [bundle.path stringByAppendingPathComponent:@"Contents/Frameworks"];
    BOOL (^has)(NSString *) = ^BOOL(NSString *name) {
        return [NSFileManager.defaultManager fileExistsAtPath:[folder stringByAppendingPathComponent:[name stringByAppendingString:@" Framework.framework"]]];
    };
    if (!folder) return NULL;
    if (has(@"Electron")) return CFSTR("AXManualAccessibility");
    NSString *own = bundle.lastPathComponent.stringByDeletingPathExtension;
    BOOL arc = [NSFileManager.defaultManager fileExistsAtPath:[folder stringByAppendingPathComponent:@"ArcCore.framework"]];
    return arc || has(@"Chromium") || has(@"Chromium Embedded") || has(own ?: @"-") ? CFSTR("AXEnhancedUserInterface") : NULL;
}

static NSMutableDictionary<NSNumber *, NSNumber *> *asked_at; // app: when. Reader queue only.
static _Atomic bool sharing;

static dispatch_queue_t reader(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("rakta.reader", DISPATCH_QUEUE_SERIAL);
        asked_at = [NSMutableDictionary dictionary];
    });
    return q;
}

// Seconds since this app was asked, asking it now if that has not happened yet.
static double ask_for_pages(NSRunningApplication *which, CFStringRef word, BOOL again) {
    NSNumber *pid = @(which.processIdentifier), *when = asked_at[pid];
    double now = CFAbsoluteTimeGetCurrent();
    if (when && !(again && now - when.doubleValue > 8)) return now - when.doubleValue;
    AXUIElementRef app = rk_copy_app(which.processIdentifier);
    AXError bad = AXUIElementSetAttributeValue(app, word, kCFBooleanTrue);
    CFRelease(app);
    fprintf(stderr, "asked %s to describe its pages: %d\n", which.bundleIdentifier.UTF8String ?: "?", bad);
    asked_at[pid] = @(now);
    return 0;
}

// Chrome needs about two seconds to get ready, so it is asked as soon as it comes to the front.
static void prepare_pages(NSRunningApplication *app) {
    if (!atomic_load(&sharing) || !app) return;
    dispatch_async(reader(), ^{
        CFStringRef word = word_for_pages(app.bundleURL);
        if (word && rk_may_control(app)) ask_for_pages(app, word, NO);
    });
}

// Describing pages costs a browser some work, so it ends when the bar closes.
void rk_share_pages(BOOL on) {
    atomic_store(&sharing, on);
    if (on) { prepare_pages(rk_target_app()); return; }
    dispatch_block_t end = dispatch_block_create(0, ^{
        for (NSNumber *pid in asked_at) {
            CFStringRef word = word_for_pages([NSRunningApplication runningApplicationWithProcessIdentifier:pid.intValue].bundleURL);
            if (!word) continue;
            AXUIElementRef app = rk_copy_app(pid.intValue);
            AXUIElementSetAttributeValue(app, word, kCFBooleanFalse);
            CFRelease(app);
        }
        [asked_at removeAllObjects];
    });
    dispatch_async(reader(), end);
    dispatch_block_wait(end, dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC)); // Rakta may be about to quit
}

static RKReading *read_app(NSRunningApplication *which, NSString **title, BOOL *blocked) {
    AXUIElementRef app = rk_copy_app(which.processIdentifier);
    CFAbsoluteTime began = CFAbsoluteTimeGetCurrent();
    CFStringRef word = rk_may_control(which) ? word_for_pages(which.bundleURL) : NULL;
    double asked = word ? ask_for_pages(which, word, NO) : 0;
    CFTypeRef found = NULL;
    *blocked = AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute, &found) == kAXErrorAPIDisabled || !rk_may_control(which);
    id front = CFBridgingRelease(found), main = rk_ax(app, kAXMainWindowAttribute);
    if (!front) front = main;
    for (id w in @[ front ?: NSNull.null, main ?: NSNull.null ]) {
        if (*title || w == NSNull.null) continue;
        id t = rk_ax((__bridge AXUIElementRef)w, kAXTitleAttribute);
        if ([t isKindOfClass:NSString.class] && [t length]) *title = t;
    }
    RKReading *r = read_once(app, front, main);
    // The page may need a moment before it describes itself.
    if (word && !r.saw_page && front && asked > 8) asked = ask_for_pages(which, word, YES); // something switched it off
    double wait = asked < 4 ? 4 - asked : 0.3;
    while (word && front && (r.empty_page || !r.saw_page) && CFAbsoluteTimeGetCurrent() - began < wait) {
        usleep(80000);
        r = read_once(app, front, main);
    }
    // What was seen, never what it says.
    fprintf(stderr, "read %s: %d items, page %s, cut %s, %.0f ms\n", which.bundleIdentifier.UTF8String ?: "?", r.count,
            !word ? "-" : r.empty_page ? "empty" : r.saw_page ? "yes" : "no", r.cut ? "yes" : "no", (CFAbsoluteTimeGetCurrent() - began) * 1000);
    CFRelease(app);
    return r;
}

void rk_read_app(uint64_t number) {
    NSRunningApplication *app = rk_target_app();
    dispatch_async(reader(), ^{
        NSString *title = nil;
        BOOL blocked = NO;
        RKReading *r = app ? read_app(app, &title, &blocked) : new_reading();
        @synchronized(lock_object()) { named = r.names; password_fields = r.passwords; }
        rk_post(@{ @"kind": @"app_read", @"id": @(number), @"app": app.localizedName ?: @"",
                   @"bundle": app.bundleIdentifier ?: @"", @"window": shortened(title ?: @"", 160),
                   @"items": [r.on_top arrayByAddingObjectsFromArray:r.below], @"dialog_text": shortened(r.dialog_text, 300),
                   @"cut": @((bool)r.cut), @"blocked": @((bool)blocked) });
    });
}

#pragma mark - Finding an item again

// Lists reuse their rows, so the same element can turn into another item. Moving is fine for an
// item with a name. An item without one is only known by its place.
static BOOL is_same_item(NSDictionary *was, NSString *role, NSString *name, CGRect f) {
    if (![was[@"role"] isEqual:role] || ![was[@"name"] isEqual:name]) return NO;
    CGRect old = [was[@"frame"] rectValue];
    return name.length || (fabs(old.origin.x - f.origin.x) <= 4 && fabs(old.origin.y - f.origin.y) <= 4);
}

AXUIElementRef rk_copy_element(NSString *ref, NSString **problem) {
    NSDictionary *was;
    @synchronized(lock_object()) { was = named[ref ?: @""]; }
    *problem = @"That item is gone. Look at the screen again.";
    if (!was) return NULL;
    AXUIElementRef e = (__bridge AXUIElementRef)was[@"element"];
    NSDictionary *seen = look_at(e);
    CGRect f;
    if (!frame_in(seen, &f)) return NULL;
    if (!is_same_item(was, text_in(seen, kAXRoleAttribute), shortened(name_of(e, seen, NULL), 120), f)) {
        *problem = @"The item changed. Look at the screen again.";
        return NULL;
    }
    *problem = nil;
    return (AXUIElementRef)CFRetain(e);
}

// Called on the main thread before a picture is kept, so apps get very little time to answer.
NSArray<NSValue *> *rk_password_frames(void) {
    NSArray *fields;
    @synchronized(lock_object()) { fields = password_fields; }
    NSMutableArray *frames = [NSMutableArray array];
    for (id field in [fields subarrayWithRange:NSMakeRange(0, MIN(fields.count, 4))]) {
        AXUIElementRef e = (__bridge AXUIElementRef)field;
        AXUIElementSetMessagingTimeout(e, 0.05);
        CGRect f;
        if (rk_element_frame(e, &f)) [frames addObject:[NSValue valueWithRect:f]];
    }
    return frames;
}
