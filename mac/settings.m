// Keeps the person's settings in the standard macOS preferences.
#import "shared.h"

static NSString *const NAME = @"settings";

uint64_t rk_settings_read(uint8_t *out, size_t cap) {
    NSData *d = [[NSUserDefaults.standardUserDefaults stringForKey:NAME] dataUsingEncoding:NSUTF8StringEncoding];
    if (!d || d.length > cap) return 0;
    memcpy(out, d.bytes, d.length);
    return d.length;
}

void rk_settings_save(const uint8_t *json, size_t len) {
    [NSUserDefaults.standardUserDefaults setObject:rk_string(json, len) forKey:NAME];
}
