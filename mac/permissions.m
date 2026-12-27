// What macOS currently allows, and the way to ask for more.
#import "shared.h"
#import <AVFoundation/AVFoundation.h>
#import <Speech/Speech.h>

// AXIsProcessTrusted also says yes when only some other app is allowed, so ask about this one.
static BOOL trusted_for(NSString *target, BOOL prompt) {
    NSMutableDictionary *ask = [NSMutableDictionary dictionary];
    if (prompt) ask[(__bridge NSString *)kAXTrustedCheckOptionPrompt] = @YES;
    if (@available(macOS 27.3, *)) if (target.length) ask[(__bridge NSString *)kAXTrustedCheckOptionTargetBundleIdentifier] = target;
    return AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)ask);
}

BOOL rk_may_control(NSRunningApplication *app) { return trusted_for(app.bundleIdentifier, NO); }

static BOOL may_control_every_app(void) {
    if (@available(macOS 27.3, *)) return trusted_for((__bridge NSString *)kAXTrustedCheckTargetAllApplications, NO);
    return AXIsProcessTrusted();
}

uint64_t rk_permissions(uint8_t *out, size_t cap) {
    BOOL mic = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] == AVAuthorizationStatusAuthorized;
    BOOL speech = SFSpeechRecognizer.authorizationStatus == SFSpeechRecognizerAuthorizationStatusAuthorized;
    return rk_copy_json(@{
        @"screen": @((bool)CGPreflightScreenCaptureAccess()),
        @"control": @((bool)AXIsProcessTrusted()),
        @"every_app": @((bool)(may_control_every_app() && CGPreflightPostEventAccess())),
        @"notice": @((bool)CGPreflightListenEventAccess()),
        @"microphone": @((bool)mic),
        @"speech": @((bool)speech),
    }, out, cap);
}

static void open_pane(NSString *pane) {
    NSString *url = [@"x-apple.systempreferences:com.apple.preference.security?" stringByAppendingString:pane];
    [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:url]];
}

// macOS stays silent about an app the person once said no to. Then only its Settings page helps.
static BOOL question_is_open(void) {
    for (NSDictionary *w in CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID)))
        if ([w[(id)kCGWindowOwnerName] isEqual:@"universalAccessAuthWarn"]) return YES;
    return NO;
}
static void open_pane_unless_asked(NSString *target) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1200 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (!question_is_open() && !trusted_for(target, NO)) open_pane(@"Privacy_Accessibility");
    });
}

static void changed(void) { rk_post(@{ @"kind": @"permissions" }); }

void rk_ask_permission(const uint8_t *name_bytes, size_t len) {
    NSString *name = rk_string(name_bytes, len);
    if ([name isEqualToString:@"screen"]) {
        if (!CGRequestScreenCaptureAccess()) open_pane(@"Privacy_ScreenCapture");
    } else if ([name isEqualToString:@"control"]) {
        CGRequestPostEventAccess(); // macOS lists an app only after it has asked
        // Allowed for some apps already: macOS has the switch for all of them on this page.
        if (AXIsProcessTrusted() || !trusted_for(nil, YES)) open_pane(@"Privacy_Accessibility");
    } else if ([name hasPrefix:@"control:"]) { // one app, by its bundle id. macOS shows its own question.
        NSString *target = [name substringFromIndex:8];
        if (!trusted_for(target, YES)) open_pane_unless_asked(target);
    } else if ([name isEqualToString:@"notice"]) {
        if (!CGRequestListenEventAccess()) open_pane(@"Privacy_ListenEvent");
    } else if ([name isEqualToString:@"microphone"]) {
        if ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] == AVAuthorizationStatusNotDetermined) {
            [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL ok) { changed(); }];
        } else open_pane(@"Privacy_Microphone");
    } else if ([name isEqualToString:@"speech"]) {
        if (SFSpeechRecognizer.authorizationStatus == SFSpeechRecognizerAuthorizationStatusNotDetermined) {
            [SFSpeechRecognizer requestAuthorization:^(SFSpeechRecognizerAuthorizationStatus s) { changed(); }];
        } else open_pane(@"Privacy_SpeechRecognition");
    }
}
