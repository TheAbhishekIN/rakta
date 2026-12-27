// The queue between macOS and Blood. Anything may post; Blood reads on the main thread.
#import "shared.h"
#include <fcntl.h>
#include <unistd.h>

static NSMutableArray<NSData *> *queue;
static NSLock *lock;
static int pipe_ends[2] = { -1, -1 };

static void setup(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = [NSMutableArray array];
        lock = [NSLock new];
        if (pipe(pipe_ends) == 0) {
            for (int i = 0; i < 2; i++) {
                fcntl(pipe_ends[i], F_SETFL, fcntl(pipe_ends[i], F_GETFL) | O_NONBLOCK);
                fcntl(pipe_ends[i], F_SETFD, FD_CLOEXEC);
            }
        }
    });
}

int32_t rk_wake_fd(void) {
    setup();
    return pipe_ends[0];
}

// Endless numbers and broken text cannot be written as JSON, and macOS throws on the first.
static NSData *json_of(NSDictionary *value) {
    if (![NSJSONSerialization isValidJSONObject:value]) return nil;
    return [NSJSONSerialization dataWithJSONObject:value options:0 error:nil];
}

// An event that cannot be written still arrives, without its details, so Blood never waits forever.
void rk_post(NSDictionary *event) {
    setup();
    NSData *json = json_of(event) ?: json_of(@{ @"kind": event[@"kind"] ?: @"", @"id": event[@"id"] ?: @0 });
    if (!json) return;
    [lock lock];
    [queue addObject:json];
    [lock unlock];
    (void)write(pipe_ends[1], "!", 1);
}

// Returns the size of the next event, or 0 when there is none. The event is only taken off
// the queue when it fits, so Blood can come back with a bigger buffer.
uint64_t rk_next_event(uint8_t *out, size_t cap) {
    setup();
    [lock lock];
    NSData *next = queue.firstObject;
    if (!next) {
        char sink[64];
        while (read(pipe_ends[0], sink, sizeof sink) > 0) {}
    } else if (next.length <= cap) {
        memcpy(out, next.bytes, next.length);
        [queue removeObjectAtIndex:0];
    }
    [lock unlock];
    return next ? next.length : 0;
}

uint64_t rk_copy_json(NSDictionary *value, uint8_t *out, size_t cap) {
    NSData *json = json_of(value);
    if (!json || json.length > cap) return 0;
    memcpy(out, json.bytes, json.length);
    return json.length;
}
