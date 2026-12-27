// Streams a model's answer line by line.
//
// Blood sends the request without secrets. This file adds the API key from the Keychain and
// swaps PICTURE_MARK for the held screen picture, so neither ever passes through Blood.
#import "shared.h"

static NSString *const PICTURE_MARK = @"RAKTA_SCREEN_PICTURE";

@interface RKCall : NSObject <NSURLSessionDataDelegate>
@property uint64_t number;
@property NSMutableData *rest;
@property NSURLSessionDataTask *task;
@end

static NSURLSession *session;
static NSMutableDictionary<NSNumber *, RKCall *> *calls; // main thread only
static NSOperationQueue *work;

// Opens a connection early and ignores the answer.
@interface RKWarmUp : NSObject <NSURLSessionDataDelegate>
@end
@implementation RKWarmUp
- (void)URLSession:(NSURLSession *)s task:(NSURLSessionTask *)t willPerformHTTPRedirection:(NSHTTPURLResponse *)r
        newRequest:(NSURLRequest *)q completionHandler:(void (^)(NSURLRequest *))done {
    done(nil);
}
@end

@implementation RKCall
- (void)line:(NSData *)d {
    NSString *s = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
    if (s.length) rk_post(@{ @"kind": @"http_line", @"id": @(self.number), @"text": s });
}
- (void)take:(NSData *)data {
    [self.rest appendData:data];
    const char *p = self.rest.bytes;
    size_t start = 0, n = self.rest.length;
    for (size_t i = 0; i < n; i++) {
        if (p[i] != '\n') continue;
        size_t end = (i > start && p[i - 1] == '\r') ? i - 1 : i;
        [self line:[self.rest subdataWithRange:NSMakeRange(start, end - start)]];
        start = i + 1;
    }
    [self.rest replaceBytesInRange:NSMakeRange(0, start) withBytes:NULL length:0];
}
- (void)URLSession:(NSURLSession *)s dataTask:(NSURLSessionDataTask *)t didReceiveData:(NSData *)data {
    [self take:data];
}
// A redirect could carry the key to another host, so none are followed.
- (void)URLSession:(NSURLSession *)s task:(NSURLSessionTask *)t willPerformHTTPRedirection:(NSHTTPURLResponse *)r
        newRequest:(NSURLRequest *)q completionHandler:(void (^)(NSURLRequest *))done {
    done(nil);
}
- (void)URLSession:(NSURLSession *)s task:(NSURLSessionTask *)t didCompleteWithError:(NSError *)error {
    if (self.rest.length) [self line:self.rest];
    NSInteger status = [t.response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)t.response).statusCode : 0;
    if (error.code != NSURLErrorCancelled) {
        rk_post(@{ @"kind": @"http_done", @"id": @(self.number), @"status": @(status),
                   @"text": error.localizedDescription ?: @"" });
    }
    NSNumber *key = @(self.number);
    dispatch_async(dispatch_get_main_queue(), ^{ [calls removeObjectForKey:key]; });
}
@end

static void refuse(uint64_t number, NSString *why) {
    rk_post(@{ @"kind": @"http_done", @"id": @(number), @"status": @0, @"text": why });
}

static BOOL allowed(NSURL *url) {
    if ([url.scheme isEqualToString:@"https"]) return url.host.length > 0;
    return [url.scheme isEqualToString:@"http"] && [@[ @"localhost", @"127.0.0.1", @"::1" ] containsObject:url.host ?: @""];
}

static void ready(void) {
    if (session) return;
    NSURLSessionConfiguration *c = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    c.timeoutIntervalForRequest = 90;
    c.HTTPCookieAcceptPolicy = NSHTTPCookieAcceptPolicyNever;
    work = [NSOperationQueue new];
    work.maxConcurrentOperationCount = 1;
    session = [NSURLSession sessionWithConfiguration:c delegate:nil delegateQueue:work];
    calls = [NSMutableDictionary dictionary];
}

// Only the site's front door is asked for: no key, no path, nothing about the person.
static NSURLRequest *warm_up_request(NSString *address) {
    NSURLComponents *from = [NSURLComponents componentsWithString:address];
    if (![from.scheme.lowercaseString isEqualToString:@"https"] || from.host.length == 0) return nil;
    NSURLComponents *door = [NSURLComponents new];
    door.scheme = @"https";
    door.host = from.host;
    door.port = from.port;
    door.path = @"/";
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:door.URL];
    r.HTTPMethod = @"HEAD";
    r.timeoutInterval = 5;
    return r;
}

// Connects to the provider while the person is still talking, so the real request starts sooner.
void rk_http_warm(const uint8_t *url, size_t len) {
    ready();
    NSURLRequest *r = warm_up_request(rk_string(url, len));
    if (!r) return;
    NSURLSessionDataTask *task = [session dataTaskWithRequest:r];
    task.delegate = [RKWarmUp new];
    [task resume];
}

// Request: {url, method, key_from, key_header, key_prefix, headers: {..}, body}
void rk_http_send(uint64_t number, const uint8_t *json, size_t len) {
    ready();
    NSDictionary *q = rk_object(json, len);
    NSURL *url = [NSURL URLWithString:rk_text(q, @"url") ?: @""];
    if (!allowed(url)) return refuse(number, @"The address must start with https:// (http:// works only for this Mac).");

    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:url];
    r.HTTPMethod = rk_text(q, @"method") ?: @"POST";
    NSDictionary *headers = [q[@"headers"] isKindOfClass:NSDictionary.class] ? q[@"headers"] : @{};
    for (NSString *name in headers) [r setValue:rk_text(headers, name) forHTTPHeaderField:name];

    NSString *slot = rk_text(q, @"key_from");
    if (slot.length) {
        NSString *key = rk_key_for(slot);
        if (!key) return refuse(number, @"No API key is saved for this provider. Add one in Settings.");
        NSString *value = [rk_text(q, @"key_prefix") ?: @"" stringByAppendingString:key];
        [r setValue:value forHTTPHeaderField:rk_text(q, @"key_header") ?: @"Authorization"];
    }

    // The picture is taken now. A newer one may be held by the time this is sent.
    NSString *body = rk_text(q, @"body") ?: @"";
    CVPixelBufferRef picture = NULL;
    if ([body containsString:PICTURE_MARK]) {
        picture = rk_copy_held_picture();
        if (!picture) return refuse(number, @"The screen picture was not ready.");
    }

    RKCall *call = [RKCall new];
    call.number = number;
    call.rest = [NSMutableData data];
    calls[@(number)] = call;
    [work addOperationWithBlock:^{
        NSString *full = body;
        if (picture) {
            NSString *jpeg = rk_picture_base64(picture);
            CVPixelBufferRelease(picture);
            full = jpeg ? [body stringByReplacingOccurrencesOfString:PICTURE_MARK withString:jpeg] : nil;
        }
        if (full.length) r.HTTPBody = [full dataUsingEncoding:NSUTF8StringEncoding];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (calls[@(number)] != call) return; // cancelled while the picture was being made
            if (!full) {
                [calls removeObjectForKey:@(number)];
                return refuse(number, @"The screen picture could not be made.");
            }
            call.task = [session dataTaskWithRequest:r];
            call.task.delegate = call;
            [call.task resume];
        });
    }];
}

void rk_http_cancel(uint64_t number) {
    RKCall *call = calls[@(number)];
    [calls removeObjectForKey:@(number)];
    [call.task cancel];
}
