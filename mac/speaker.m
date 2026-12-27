// Spoken replies, using the voices already on the Mac.
#import "shared.h"
#import <AVFoundation/AVFoundation.h>

@interface RKSpeaker : NSObject <AVSpeechSynthesizerDelegate>
@end
@implementation RKSpeaker
- (void)speechSynthesizer:(AVSpeechSynthesizer *)s didFinishSpeechUtterance:(AVSpeechUtterance *)u {
    if (!s.speaking) rk_post(@{ @"kind": @"spoke" });
}
@end

static AVSpeechSynthesizer *mouth;
static RKSpeaker *watcher;

void rk_speak(const uint8_t *text, size_t len) {
    if (!mouth) {
        mouth = [AVSpeechSynthesizer new];
        watcher = [RKSpeaker new];
        mouth.delegate = watcher;
    }
    [mouth speakUtterance:[AVSpeechUtterance speechUtteranceWithString:rk_string(text, len)]];
}
void rk_speak_stop(void) { [mouth stopSpeakingAtBoundary:AVSpeechBoundaryImmediate]; }
