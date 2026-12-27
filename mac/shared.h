// Helpers shared by the files in this folder. Blood never sees these.
#pragma once
#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreVideo/CoreVideo.h>
#include "rakta_mac.h"

// Marks the clicks and keys Rakta sends, so takeover.m can tell them from the person's.
#define RK_OWN_EVENT 0x52414B5441LL

static inline NSString *rk_string(const uint8_t *p, size_t n) {
    if (!p || n == 0) return @"";
    return [[NSString alloc] initWithBytes:p length:n encoding:NSUTF8StringEncoding] ?: @"";
}
static inline NSDictionary *rk_object(const uint8_t *p, size_t n) {
    if (!p || n == 0) return nil;
    id v = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:p length:n] options:0 error:nil];
    return [v isKindOfClass:NSDictionary.class] ? v : nil;
}
static inline NSString *rk_text(NSDictionary *d, NSString *k) {
    id v = d[k];
    return [v isKindOfClass:NSString.class] ? v : nil;
}
static inline NSNumber *rk_number(NSDictionary *d, NSString *k) {
    id v = d[k];
    return [v isKindOfClass:NSNumber.class] ? v : nil;
}

void rk_post(NSDictionary *event);                                  // events.m
uint64_t rk_copy_json(NSDictionary *value, uint8_t *out, size_t cap); // events.m
NSString *rk_key_for(NSString *provider);                           // keychain.m

// permissions.m
BOOL rk_may_control(NSRunningApplication *app);                     // since macOS 27.3 the person can allow single apps

// screen.m
CVPixelBufferRef rk_copy_held_picture(void) CF_RETURNS_RETAINED;    // the picture held right now
NSString *rk_picture_base64(CVPixelBufferRef picture);              // as a JPEG
BOOL rk_frame_to_point(double x, double y, CGPoint *out);
void rk_screen_step_begins(void);                                   // hands.m says so before each step

// reader.m
void rk_follow_front_app(void);
void rk_share_pages(BOOL on);                                       // asks browsers to describe their pages
NSRunningApplication *rk_target_app(void);
AXUIElementRef rk_copy_app(pid_t pid) CF_RETURNS_RETAINED;          // gives up on apps that hang
AXUIElementRef rk_copy_whole_mac(void) CF_RETURNS_RETAINED;
id rk_ax(AXUIElementRef element, CFStringRef name);                 // one attribute, or nil
AXUIElementRef rk_copy_element(NSString *ref, NSString **problem) CF_RETURNS_RETAINED; // only if it is still the same item
BOOL rk_element_frame(AXUIElementRef element, CGRect *out);
BOOL rk_element_is_password(AXUIElementRef element);
NSArray<NSValue *> *rk_password_frames(void);                       // password fields seen in the last reading
