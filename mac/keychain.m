// API keys: typed into a native password box and kept in the login Keychain.
#import "shared.h"
#import <Security/Security.h>

static NSMutableDictionary *entry(NSString *provider) {
    return [@{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: @"app.rakta.keys",
        (__bridge id)kSecAttrAccount: provider,
    } mutableCopy];
}

// Used by network.m only.
NSString *rk_key_for(NSString *provider) {
    NSMutableDictionary *q = entry(provider);
    q[(__bridge id)kSecReturnData] = @YES;
    CFTypeRef found = NULL;
    if (SecItemCopyMatching((__bridge CFDictionaryRef)q, &found) != errSecSuccess || !found) return nil;
    return [[NSString alloc] initWithData:CFBridgingRelease(found) encoding:NSUTF8StringEncoding];
}

uint64_t rk_has_key(const uint8_t *provider, size_t len) {
    return SecItemCopyMatching((__bridge CFDictionaryRef)entry(rk_string(provider, len)), NULL) == errSecSuccess;
}

void rk_delete_key(const uint8_t *provider, size_t len) {
    SecItemDelete((__bridge CFDictionaryRef)entry(rk_string(provider, len)));
    rk_post(@{ @"kind": @"keys" });
}

static BOOL save(NSString *provider, NSString *key) {
    NSData *data = [key dataUsingEncoding:NSUTF8StringEncoding];
    NSDictionary *change = @{ (__bridge id)kSecValueData: data };
    OSStatus s = SecItemUpdate((__bridge CFDictionaryRef)entry(provider), (__bridge CFDictionaryRef)change);
    if (s == errSecItemNotFound) {
        NSMutableDictionary *add = entry(provider);
        add[(__bridge id)kSecValueData] = data;
        add[(__bridge id)kSecAttrLabel] = [@"Rakta key: " stringByAppendingString:provider];
        s = SecItemAdd((__bridge CFDictionaryRef)add, NULL);
    }
    return s == errSecSuccess;
}

// Rakta has no Edit menu, so the usual shortcuts have to be wired up by hand.
@interface RKKeyField : NSSecureTextField
@end
@implementation RKKeyField
- (BOOL)performKeyEquivalent:(NSEvent *)e {
    NSEventModifierFlags held = e.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask & ~NSEventModifierFlagCapsLock;
    NSString *letter = e.characters.lowercaseString;
    if (held == NSEventModifierFlagCommand) {
        if ([letter isEqualToString:@"v"]) return [NSApp sendAction:@selector(paste:) to:nil from:self];
        if ([letter isEqualToString:@"a"]) return [NSApp sendAction:@selector(selectAll:) to:nil from:self];
    }
    return [super performKeyEquivalent:e];
}
@end

static void show_key_box(NSString *provider, NSString *title) {
    NSAlert *box = [NSAlert new];
    box.messageText = [NSString stringWithFormat:@"Add your %@ API key", title];
    box.informativeText = @"Rakta keeps it in your Mac's Keychain and sends it only to this provider.";
    [box addButtonWithTitle:@"Save key"];
    [box addButtonWithTitle:@"Cancel"];
    RKKeyField *field = [[RKKeyField alloc] initWithFrame:NSMakeRect(0, 0, 320, 24)];
    field.placeholderString = @"Paste your key";
    box.accessoryView = field;
    [NSApp activateIgnoringOtherApps:YES];
    box.window.level = NSModalPanelWindowLevel;
    box.window.initialFirstResponder = field;
    if ([box runModal] != NSAlertFirstButtonReturn) return;
    NSString *key = [field.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    field.stringValue = @"";
    if (key.length == 0) return;
    if (save(provider, key)) rk_post(@{ @"kind": @"keys", @"saved": provider });
    else rk_post(@{ @"kind": @"problem", @"text": @"The key could not be saved to your Keychain." });
}

// The box waits for the person. Waiting inside a main-queue block would hold up everything else
// on that queue, so it runs from the run loop instead.
void rk_ask_for_key(const uint8_t *p, size_t pn, const uint8_t *t, size_t tn) {
    static BOOL showing;
    NSString *provider = rk_string(p, pn), *title = rk_string(t, tn);
    CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopDefaultMode, ^{
        if (showing) return;
        showing = YES;
        show_key_box(provider, title);
        showing = NO;
    });
    CFRunLoopWakeUp(CFRunLoopGetMain());
}
