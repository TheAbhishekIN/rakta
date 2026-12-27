// The live screen. macOS sends a frame whenever something changes; only the newest is kept,
// in memory, and nothing is written to disk. Rakta's own windows are left out, and password
// managers and password fields are blacked out before a picture is used.
#import "shared.h"
#import <CoreImage/CoreImage.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>

#define LONGEST_SIDE 1366.0

@interface RKScreen : NSObject <SCStreamOutput, SCStreamDelegate>
@end

static RKScreen *output;
static dispatch_queue_t frames;
static NSLock *lock;                 // guards the next five
static SCStream *stream;
static CVPixelBufferRef newest, held;
static CGRect area, held_area;       // the display, in global points
static BOOL wanted, starting, told_lost; // main thread only, like the next two
static double retry_after = 1;
static uint64_t retry_number;

static void watch_frame(CVPixelBufferRef pixels, CGRect shown);
static void forget_frames(void);
static void lost(NSString *why, BOOL by_person);

static void ready(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        output = [RKScreen new];
        frames = dispatch_queue_create("rakta.screen", DISPATCH_QUEUE_SERIAL);
        lock = [NSLock new];
    });
}

// Changes the current stream. The old picture goes with the old stream.
static void set_stream(SCStream *s, CGRect shown) {
    [lock lock];
    CVPixelBufferRef old = newest;
    newest = NULL;
    stream = s;
    area = shown;
    [lock unlock];
    CVPixelBufferRelease(old);
    dispatch_async(frames, ^{ forget_frames(); });
}
static BOOL is_current(SCStream *s) {
    [lock lock];
    BOOL same = s && s == stream;
    [lock unlock];
    return same;
}

@implementation RKScreen
- (void)stream:(SCStream *)s didOutputSampleBuffer:(CMSampleBufferRef)sample ofType:(SCStreamOutputType)type {
    if (type != SCStreamOutputTypeScreen) return;
    NSArray *info = (__bridge NSArray *)CMSampleBufferGetSampleAttachmentsArray(sample, false);
    if ([info.firstObject[SCStreamFrameInfoStatus] integerValue] != SCFrameStatusComplete) return;
    CVPixelBufferRef pixels = CMSampleBufferGetImageBuffer(sample);
    if (!pixels) return;
    [lock lock];
    BOOL current = s == stream; // a stream that was replaced can still send a late frame
    CVPixelBufferRef old = NULL;
    if (current) { old = newest; newest = CVPixelBufferRetain(pixels); }
    CGRect shown = area;
    [lock unlock];
    CVPixelBufferRelease(old);
    if (current) watch_frame(pixels, shown);
}
- (void)stream:(SCStream *)s didStopWithError:(NSError *)error {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (is_current(s)) lost(error.localizedDescription, error.code == SCStreamErrorUserStopped);
    });
}
@end

#pragma mark - Starting, stopping, starting again

static SCDisplay *display_with_pointer(SCShareableContent *content) {
    CGEventRef e = CGEventCreate(NULL);
    CGPoint p = CGEventGetLocation(e);
    CFRelease(e);
    for (SCDisplay *d in content.displays) if (CGRectContainsPoint(d.frame, p)) return d;
    return content.displays.firstObject;
}

static void start_stream(SCShareableContent *content, SCDisplay *d) {
    NSMutableArray *mine = [NSMutableArray array];
    for (SCRunningApplication *a in content.applications) if (a.processID == getpid()) [mine addObject:a];
    SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:d excludingApplications:mine exceptingWindows:@[]];
    SCStreamConfiguration *c = [SCStreamConfiguration new];
    double shrink = MIN(1.0, LONGEST_SIDE / MAX(d.frame.size.width, d.frame.size.height));
    c.width = (size_t)(d.frame.size.width * shrink);
    c.height = (size_t)(d.frame.size.height * shrink);
    c.minimumFrameInterval = CMTimeMake(1, 12);
    c.queueDepth = 5;
    c.showsCursor = YES;
    c.pixelFormat = kCVPixelFormatType_32BGRA;
    SCStream *s = [[SCStream alloc] initWithFilter:filter configuration:c delegate:output];
    NSError *bad = nil;
    if (![s addStreamOutput:output type:SCStreamOutputTypeScreen sampleHandlerQueue:frames error:&bad])
        return lost(bad.localizedDescription, NO);
    set_stream(s, d.frame);
    [s startCaptureWithCompletionHandler:^(NSError *e) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!is_current(s)) return;
            if (e) return lost(e.localizedDescription, e.code == SCStreamErrorUserStopped);
            retry_after = 1;
            told_lost = NO;
            rk_post(@{ @"kind": @"screen_ready" });
        });
    }];
}

static void begin(void) {
    if (!wanted || starting || stream) return;
    starting = YES;
    retry_number++; // a retry that is still waiting is no longer needed
    [SCShareableContent getShareableContentExcludingDesktopWindows:NO onScreenWindowsOnly:YES
                                                 completionHandler:^(SCShareableContent *content, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            starting = NO;
            if (!wanted || stream) return;
            SCDisplay *d = content ? display_with_pointer(content) : nil;
            if (d) start_stream(content, d);
            else lost(error.localizedDescription ?: @"No screen was found.", NO);
        });
    }];
}

// Tries again after 1, 2, 4 and so on up to 30 seconds. Without permission it only waits,
// because asking macOS again could show its question again.
static void try_again_later(void) {
    uint64_t number = ++retry_number;
    double wait = retry_after;
    retry_after = MIN(30, retry_after * 2);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wait * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (number != retry_number || !wanted || stream) return;
        if (CGPreflightScreenCaptureAccess()) begin(); else try_again_later();
    });
}

// The stream ended or never began. Blood hears it once, not at every new try.
static void lost(NSString *why, BOOL by_person) {
    set_stream(nil, CGRectZero);
    if (!wanted) return;
    if (!told_lost || by_person) rk_post(@{ @"kind": @"screen_lost", @"text": why ?: @"" });
    told_lost = YES;
    if (by_person) wanted = NO; // they pressed Stop in the menu bar, so it stays off
    else try_again_later();
}

// Sleep and the lock screen often end the stream.
static void watch_for_wake(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void (^woke)(NSNotification *) = ^(NSNotification *n) {
            retry_after = 1;
            begin();
        };
        NSNotificationCenter *mac = NSWorkspace.sharedWorkspace.notificationCenter;
        for (NSString *name in @[ NSWorkspaceDidWakeNotification, NSWorkspaceScreensDidWakeNotification, NSWorkspaceSessionDidBecomeActiveNotification ])
            [mac addObserverForName:name object:nil queue:NSOperationQueue.mainQueue usingBlock:woke];
        [NSDistributedNotificationCenter.defaultCenter addObserverForName:@"com.apple.screenIsUnlocked" object:nil
            queue:NSOperationQueue.mainQueue usingBlock:woke];
    });
}

void rk_screen_start(void) {
    ready();
    watch_for_wake();
    wanted = YES;
    begin();
    rk_share_pages(YES);
}

void rk_screen_stop(void) {
    ready();
    rk_share_pages(NO);
    wanted = NO;
    told_lost = NO;
    retry_after = 1;
    [stream stopCaptureWithCompletionHandler:nil];
    set_stream(nil, CGRectZero);
    [lock lock];
    CVPixelBufferRelease(held);
    held = NULL;
    [lock unlock];
}

#pragma mark - Blacking out secrets

static BOOL is_password_manager(NSString *bundle) {
    static NSArray *known;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        known = @[ @"com.apple.passwords", @"com.apple.keychainaccess", @"com.apple.securityagent", @"com.1password.",
                   @"com.agilebits.", @"com.bitwarden.", @"com.lastpass.", @"com.dashlane.", @"org.keepassxc.", @"com.callpod.",
                   @"com.keepersecurity.", @"me.proton.pass", @"in.sinew.enpass", @"com.nordpass.", @"com.nordsec.nordpass",
                   @"com.markmcguill.strongbox", @"com.roboform." ];
    });
    for (NSString *start in known) if ([bundle.lowercaseString hasPrefix:start]) return YES;
    return NO;
}

// What is left of `a` once `b` covers part of it: up to four pieces.
static NSArray<NSValue *> *uncovered(CGRect a, CGRect b) {
    CGRect both = CGRectIntersection(a, b);
    if (CGRectIsEmpty(both)) return @[ [NSValue valueWithRect:a] ];
    CGRect pieces[] = {
        CGRectMake(CGRectGetMinX(a), CGRectGetMinY(a), a.size.width, CGRectGetMinY(both) - CGRectGetMinY(a)),
        CGRectMake(CGRectGetMinX(a), CGRectGetMaxY(both), a.size.width, CGRectGetMaxY(a) - CGRectGetMaxY(both)),
        CGRectMake(CGRectGetMinX(a), CGRectGetMinY(both), CGRectGetMinX(both) - CGRectGetMinX(a), both.size.height),
        CGRectMake(CGRectGetMaxX(both), CGRectGetMinY(both), CGRectGetMaxX(a) - CGRectGetMaxX(both), both.size.height),
    };
    NSMutableArray *left = [NSMutableArray array];
    for (int i = 0; i < 4; i++) if (!CGRectIsEmpty(pieces[i])) [left addObject:[NSValue valueWithRect:pieces[i]]];
    return left;
}

// The parts of password managers' windows that can be seen. `windows` runs from front to back.
// Only normal solid windows count as cover; anything above those may be see-through.
static NSArray<NSValue *> *manager_frames(NSArray<NSDictionary *> *windows, NSString *(^bundle_of)(pid_t)) {
    NSMutableArray *found = [NSMutableArray array], *cover = [NSMutableArray array];
    for (NSDictionary *w in windows) {
        CGRect f;
        if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)w[(id)kCGWindowBounds], &f)) continue;
        if (is_password_manager(bundle_of([w[(id)kCGWindowOwnerPID] intValue]))) {
            NSArray *parts = @[ [NSValue valueWithRect:f] ];
            for (NSValue *c in cover) {
                NSMutableArray *left = [NSMutableArray array];
                for (NSValue *part in parts) [left addObjectsFromArray:uncovered(part.rectValue, c.rectValue)];
                parts = left;
            }
            [found addObjectsFromArray:parts];
        } else if ([w[(id)kCGWindowLayer] intValue] == 0 && [w[(id)kCGWindowAlpha] doubleValue] >= 1) [cover addObject:[NSValue valueWithRect:f]];
    }
    return found;
}

static NSArray<NSValue *> *secret_frames(void) {
    CFArrayRef all = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID);
    NSArray *others = [(NSArray *)CFBridgingRelease(all) filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSDictionary *w, id unused) {
        return [w[(id)kCGWindowOwnerPID] intValue] != getpid(); // Rakta is not in the picture
    }]];
    NSArray *managers = manager_frames(others, ^(pid_t pid) {
        return [NSRunningApplication runningApplicationWithProcessIdentifier:pid].bundleIdentifier ?: @"";
    });
    return [managers arrayByAddingObjectsFromArray:rk_password_frames()];
}

// A copy of the frame with the given places, in global points, painted black.
static CVPixelBufferRef copy_blacked_out(CVPixelBufferRef from, CGRect shown, NSArray<NSValue *> *places) CF_RETURNS_RETAINED {
    size_t w = CVPixelBufferGetWidth(from), h = CVPixelBufferGetHeight(from);
    CVPixelBufferRef to = NULL;
    if (CVPixelBufferCreate(NULL, w, h, kCVPixelFormatType_32BGRA, NULL, &to) != kCVReturnSuccess) return NULL;
    CVPixelBufferLockBaseAddress(from, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferLockBaseAddress(to, 0);
    const uint8_t *in = CVPixelBufferGetBaseAddress(from);
    uint8_t *out = CVPixelBufferGetBaseAddress(to);
    size_t in_row = CVPixelBufferGetBytesPerRow(from), out_row = CVPixelBufferGetBytesPerRow(to);
    for (size_t y = 0; y < h; y++) memcpy(out + y * out_row, in + y * in_row, w * 4);
    for (NSValue *v in places) {
        CGRect p = v.rectValue;
        p = CGRectMake((p.origin.x - shown.origin.x) / shown.size.width * w, (p.origin.y - shown.origin.y) / shown.size.height * h,
                       p.size.width / shown.size.width * w, p.size.height / shown.size.height * h);
        p = CGRectIntersection(CGRectIntegral(p), CGRectMake(0, 0, w, h));
        if (CGRectIsEmpty(p)) continue;
        for (size_t y = CGRectGetMinY(p); y < CGRectGetMaxY(p); y++) {
            static const uint8_t black[4] = { 0, 0, 0, 255 };
            memset_pattern4(out + y * out_row + (size_t)p.origin.x * 4, black, (size_t)p.size.width * 4);
        }
    }
    CVPixelBufferUnlockBaseAddress(to, 0);
    CVPixelBufferUnlockBaseAddress(from, kCVPixelBufferLock_ReadOnly);
    return to;
}

#pragma mark - The picture for the model

// Freezes the newest frame for the next request. Answers its size and the part of the
// desktop it shows, or nothing if there is none yet.
uint64_t rk_screen_hold_frame(uint8_t *out, size_t cap) {
    ready();
    [lock lock];
    CVPixelBufferRef frame = newest ? CVPixelBufferRetain(newest) : NULL;
    CGRect a = area;
    [lock unlock];
    if (!frame) return 0;
    NSArray *secrets = secret_frames();
    if (secrets.count) {
        CVPixelBufferRef safe = copy_blacked_out(frame, a, secrets);
        CVPixelBufferRelease(frame);
        if (!safe) return 0; // no picture is better than one that shows a password
        frame = safe;
    }
    size_t w = CVPixelBufferGetWidth(frame), h = CVPixelBufferGetHeight(frame);
    [lock lock];
    CVPixelBufferRef old = held;
    held = frame;
    held_area = a;
    [lock unlock];
    CVPixelBufferRelease(old);
    return rk_copy_json(@{ @"w": @(w), @"h": @(h), @"x": @(a.origin.x), @"y": @(a.origin.y),
                           @"wide": @(a.size.width), @"high": @(a.size.height),
                           @"bottom": @(CGDisplayBounds(CGMainDisplayID()).size.height - CGRectGetMaxY(a)) }, out, cap);
}

CVPixelBufferRef rk_copy_held_picture(void) {
    ready();
    [lock lock];
    CVPixelBufferRef frame = held ? CVPixelBufferRetain(held) : NULL;
    [lock unlock];
    return frame;
}

NSString *rk_picture_base64(CVPixelBufferRef frame) {
    static CIContext *context;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ context = [CIContext context]; });
    CGColorSpaceRef rgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    NSData *jpeg = [context JPEGRepresentationOfImage:[CIImage imageWithCVPixelBuffer:frame] colorSpace:rgb
        options:@{ (__bridge id)kCGImageDestinationLossyCompressionQuality: @0.62 }];
    CGColorSpaceRelease(rgb);
    return [jpeg base64EncodedStringWithOptions:0];
}

// Turns a place in a picture of w by h into a place on the screen, never past its last pixel.
static BOOL map_to_screen(double x, double y, double w, double h, CGRect a, CGPoint *point) {
    if (!isfinite(x) || !isfinite(y) || x < 0 || y < 0 || x > w || y > h) return NO;
    x = MIN(x, w - 1);
    y = MIN(y, h - 1);
    *point = CGPointMake(a.origin.x + x / w * a.size.width, a.origin.y + y / h * a.size.height);
    return YES;
}
BOOL rk_frame_to_point(double x, double y, CGPoint *point) {
    ready();
    [lock lock];
    double w = held ? CVPixelBufferGetWidth(held) : 0, h = held ? CVPixelBufferGetHeight(held) : 0;
    CGRect a = held_area;
    [lock unlock];
    return w > 0 && h > 0 && map_to_screen(x, y, w, h, a, point);
}

#pragma mark - Did anything change?

// Every second pixel's brightness is compared. The picture is split into tiles of 32 by 32
// pixels, and a tile really changed when what differs in it is more than 4 pixels wide and high.
// That leaves out a blinking text cursor. Everything here runs on the `frames` queue.
#define STEP 2
#define TILE 16        // samples along a tile
#define NOISE 14       // smaller differences in brightness do not count

static int across, down;                    // samples in a frame
static NSData *latest, *at_step;            // brightness now, and when the last step began
static NSMutableData *followed;             // brightness, updated only where it really differs
static NSMutableData *busy;                 // one byte per tile: moved by itself before the step
static NSMutableData *idle_first, *idle_last; // per tile, when it changed while Rakta did nothing
static CGPoint pointer_now, pointer_at_step; // in samples
static BOOL idle = YES, changed;
static int waiting;
static CFAbsoluteTime idle_since, step_time, last_change, pointer_moved;

static int tiles_in(int samples) { return (samples + TILE - 1) / TILE; }
static int tile_count(void) { return tiles_in(across) * tiles_in(down); }

static void forget_frames(void) {
    latest = at_step = nil;
    followed = busy = idle_first = idle_last = nil;
    across = down = 0;
    changed = NO;
    idle = YES;
}

static NSData *brightness(CVPixelBufferRef pixels, int *wide, int *high) {
    int w = (int)CVPixelBufferGetWidth(pixels) / STEP, h = (int)CVPixelBufferGetHeight(pixels) / STEP;
    NSMutableData *d = [NSMutableData dataWithLength:(NSUInteger)w * h];
    uint8_t *out = d.mutableBytes;
    CVPixelBufferLockBaseAddress(pixels, kCVPixelBufferLock_ReadOnly);
    const uint8_t *in = CVPixelBufferGetBaseAddress(pixels);
    size_t row = CVPixelBufferGetBytesPerRow(pixels);
    for (int y = 0; y < h; y++) {
        const uint8_t *p = in + (size_t)y * STEP * row;
        for (int x = 0; x < w; x++, p += 4 * STEP) *out++ = (p[0] * 29 + p[1] * 150 + p[2] * 77) >> 8;
    }
    CVPixelBufferUnlockBaseAddress(pixels, kCVPixelBufferLock_ReadOnly);
    *wide = w;
    *high = h;
    return d;
}

// The mouse pointer is in the picture, and moving it is not a change. It hangs below and to
// the right of the place it points at.
static BOOL under_pointer(int x, int y, CGPoint p) {
    return x >= p.x - 2 && x <= p.x + 8 && y >= p.y - 2 && y <= p.y + 12;
}

// Looks at one square of samples. Adds the tiles at both ends of what differs in it.
static BOOL square_differs(const uint8_t *a, const uint8_t *b, int wide, CGRect square, const uint8_t *skip,
                           CGPoint p, CGPoint q, void (^hit)(int tile)) {
    int from_x = CGRectGetMinX(square), to_x = CGRectGetMaxX(square), from_y = CGRectGetMinY(square), to_y = CGRectGetMaxY(square);
    int columns = tiles_in(wide), left = INT_MAX, right = -1, top = INT_MAX, bottom = -1;
    for (int y = from_y; y < to_y; y++) {
        const uint8_t *ra = a + y * wide, *rb = b + y * wide;
        if (memcmp(ra + from_x, rb + from_x, to_x - from_x) == 0) continue;
        for (int x = from_x; x < to_x; x++) {
            if (abs(ra[x] - rb[x]) <= NOISE || under_pointer(x, y, p) || under_pointer(x, y, q)) continue;
            if (skip && skip[y / TILE * columns + x / TILE]) continue;
            left = MIN(left, x); right = MAX(right, x);
            top = MIN(top, y); bottom = MAX(bottom, y);
        }
    }
    if (right < 0 || (right - left + 1) * STEP <= 4 || (bottom - top + 1) * STEP <= 4) return NO;
    if (hit) { hit(top / TILE * columns + left / TILE); hit(bottom / TILE * columns + right / TILE); }
    return YES;
}

// Whether two frames really differ. `skip` marks tiles to leave out and may be NULL. A second
// pass is moved by half a tile, so a small thing on the edge of two tiles is still seen whole.
static BOOL really_differ(const uint8_t *a, const uint8_t *b, int wide, int high, const uint8_t *skip,
                          CGPoint p, CGPoint q, void (^hit)(int tile)) {
    BOOL any = NO;
    for (int shift = 0; shift <= TILE / 2; shift += TILE / 2)
        for (int y = -shift; y < high; y += TILE) for (int x = -shift; x < wide; x += TILE) {
            CGRect square = CGRectIntersection(CGRectMake(x, y, TILE, TILE), CGRectMake(0, 0, wide, high));
            if (square_differs(a, b, wide, square, skip, p, q, hit)) any = YES;
        }
    return any;
}

static CGPoint pointer_in(CGRect shown) {
    CGEventRef e = CGEventCreate(NULL);
    CGPoint p = CGEventGetLocation(e);
    CFRelease(e);
    if (CGRectIsEmpty(shown)) return CGPointMake(-100, -100);
    return CGPointMake((p.x - shown.origin.x) / shown.size.width * across, (p.y - shown.origin.y) / shown.size.height * down);
}
static void follow_pointer(CGRect shown, CFAbsoluteTime now) {
    CGPoint p = pointer_in(shown);
    if (hypot(p.x - pointer_now.x, p.y - pointer_now.y) > 0.5) pointer_moved = now;
    pointer_now = p;
}

static void begin_idle(CFAbsoluteTime now) {
    idle = YES;
    idle_since = now;
    idle_first = [NSMutableData dataWithLength:tile_count() * sizeof(double)];
    idle_last = [NSMutableData dataWithLength:tile_count() * sizeof(double)];
}

static void watch_frame(CVPixelBufferRef pixels, CGRect shown) {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    int w = 0, h = 0;
    NSData *light = brightness(pixels, &w, &h);
    if (!followed || w != across || h != down) {
        forget_frames();
        across = w;
        down = h;
        latest = light;
        followed = [light mutableCopy];
        busy = [NSMutableData dataWithLength:tile_count()];
        pointer_now = pointer_in(shown);
        last_change = now;
        begin_idle(now);
        return;
    }
    if (!idle && waiting == 0 && now - step_time > 5) begin_idle(now); // nobody asked about that step
    CGPoint before = pointer_now;
    follow_pointer(shown, now);
    double *first = idle_first.mutableBytes, *last = idle_last.mutableBytes;
    const uint8_t *skip = busy.bytes;
    __block BOOL real = NO;
    really_differ(followed.bytes, light.bytes, across, down, NULL, before, pointer_now, ^(int tile) {
        if (idle) { if (first[tile] == 0) first[tile] = now; last[tile] = now; }
        if (!skip[tile]) real = YES;
    });
    if (real) last_change = now;
    // Slow fades add up, because small differences are not taken over.
    uint8_t *f = followed.mutableBytes;
    const uint8_t *l = light.bytes;
    for (int i = 0; i < across * down; i++) if (abs(f[i] - l[i]) > NOISE) f[i] = l[i];
    latest = light;
}

// A tile moves by itself when it changed more than once while Rakta did nothing, and lately:
// a video, a spinner, a clock with seconds.
static void find_busy_tiles(uint8_t *out, const double *first, const double *last, int count, CFAbsoluteTime now) {
    int total = 0;
    for (int i = 0; i < count; i++) total += out[i] = first[i] > 0 && last[i] - first[i] >= 0.3 && now - last[i] <= 1.1;
    if (total * 2 > count) memset(out, 0, count); // with most of the screen moving, leaving it out would hide everything
}

void rk_screen_step_begins(void) {
    ready();
    dispatch_async(frames, ^{
        if (!latest) return;
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        // Right after another step there was no time to watch, so what was known still holds.
        if (idle && now - idle_since > 0.4) find_busy_tiles(busy.mutableBytes, idle_first.bytes, idle_last.bytes, tile_count(), now);
        idle = NO;
        changed = NO;
        step_time = now;
        last_change = 0;
        at_step = latest;
        pointer_at_step = pointer_now;
    });
}

// Compares the screen now with the screen when the step began.
static BOOL changed_since_step(CFAbsoluteTime now) {
    if (changed) return YES;
    [lock lock];
    CGRect shown = area;
    [lock unlock];
    follow_pointer(shown, now);
    if (now - pointer_moved < 0.12) return NO; // the frame may still show it somewhere else
    changed = really_differ(at_step.bytes, latest.bytes, across, down, busy.bytes, pointer_at_step, pointer_now, NULL);
    if (changed && last_change == 0) last_change = now;
    return changed;
}

// Answers "screen_quiet" once something changed and then nothing did for quiet_ms. It waits up
// to 1.5 seconds for the first change, and never longer than limit_ms in all.
void rk_screen_wait_quiet(uint64_t number, uint64_t quiet_ms, uint64_t limit_ms) {
    ready();
    CFAbsoluteTime began = CFAbsoluteTimeGetCurrent();
    double quiet = quiet_ms / 1000.0, limit = limit_ms / 1000.0, first_change = MIN(1.5, limit);
    dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, frames);
    dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_MSEC), 30 * NSEC_PER_MSEC, 5 * NSEC_PER_MSEC);
    dispatch_async(frames, ^{ waiting++; });
    dispatch_source_set_event_handler(t, ^{
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        double waited = now - began;
        BOOL known = at_step && latest, yes = known ? changed_since_step(now) : YES; // unknown must not read as "nothing happened"
        BOOL done = !known ? waited >= quiet : yes ? now - last_change >= quiet : waited >= first_change;
        if (!done && waited < limit) return;
        dispatch_source_cancel(t);
        waiting--;
        if (known && waiting == 0) begin_idle(now);
        rk_post(@{ @"kind": @"screen_quiet", @"id": @(number), @"changed": @((bool)yes) });
    });
    dispatch_resume(t);
}

// Someone can ask macOS for less movement, in its Accessibility settings.
uint64_t rk_wants_less_motion(void) { return NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion ? 1 : 0; }

// The display the overlay should cover: the one with the pointer.
uint64_t rk_display(uint8_t *out, size_t cap) {
    NSPoint m = NSEvent.mouseLocation;
    NSScreen *s = NSScreen.mainScreen;
    for (NSScreen *c in NSScreen.screens) if (NSPointInRect(m, c.frame)) s = c;
    double top = NSMaxY(NSScreen.screens.firstObject.frame);
    return rk_copy_json(@{ @"w": @(s.frame.size.width), @"h": @(s.frame.size.height),
                           @"x": @(s.frame.origin.x), @"y": @(top - NSMaxY(s.frame)),
                           @"wide": @(s.frame.size.width), @"high": @(s.frame.size.height),
                           @"bottom": @(s.frame.origin.y), @"menu_bar": @(MAX(s.safeAreaInsets.top, NSMaxY(s.frame) - NSMaxY(s.visibleFrame))) }, out, cap);
}
