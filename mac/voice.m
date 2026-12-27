// Microphone to text, on this Mac. Sound is never saved, and it only goes to Apple's online
// service if the person turns that on.
#import "shared.h"
#import <AVFoundation/AVFoundation.h>
#import <Speech/Speech.h>

#define PAUSE_ENDS_SPEECH 0.9

static AVAudioEngine *engine;
static SFSpeechRecognizer *recognizer;
static SFSpeechAudioBufferRecognitionRequest *request;
static SFSpeechRecognitionTask *task;
static NSString *words;
static BOOL listening, online;
static uint64_t sentence;            // goes up whenever a new sentence begins
static CFAbsoluteTime last_level;
static CFAbsoluteTime last_sound;    // when the person was last loud enough to be talking
static float room;                   // how loud the room is when nobody talks
static int troubles;                 // errors in a row
static dispatch_source_t pause_timer;

static void problem(NSString *s) { rk_post(@{ @"kind": @"voice_problem", @"text": s }); }

static void begin_sentence(void);
static void close_mic(void);

static void end_sentence(void) {
    if (pause_timer) { dispatch_source_cancel(pause_timer); pause_timer = nil; }
    NSString *said = words;
    words = nil;
    sentence++;
    [request endAudio];
    [task cancel];
    request = nil;
    task = nil;
    if (said.length) rk_post(@{ @"kind": @"heard", @"text": said, @"final": @YES });
}

static CFAbsoluteTime last_word;

static void wait_for_pause(void) {
    if (pause_timer) dispatch_source_cancel(pause_timer);
    pause_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(pause_timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(PAUSE_ENDS_SPEECH * NSEC_PER_SEC)), DISPATCH_TIME_FOREVER, 0);
    dispatch_source_set_event_handler(pause_timer, ^{
        // The words stand still, but the person is still making sounds. Give them a little longer.
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (now - last_sound < 0.35 && now - last_word < 2.5) return wait_for_pause();
        end_sentence();
        if (listening) begin_sentence();
    });
    dispatch_resume(pause_timer);
}

static void begin_sentence(void) {
    SFSpeechAudioBufferRecognitionRequest *r = [SFSpeechAudioBufferRecognitionRequest new];
    r.shouldReportPartialResults = YES;
    r.requiresOnDeviceRecognition = !online;
    r.addsPunctuation = YES;
    request = r;
    uint64_t mine = ++sentence;
    task = [recognizer recognitionTaskWithRequest:r resultHandler:^(SFSpeechRecognitionResult *result, NSError *error) {
        NSString *s = result.bestTranscription.formattedString;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (mine != sentence) return;
            if (s.length && ![s isEqualToString:words]) {
                words = s;
                last_word = CFAbsoluteTimeGetCurrent();
                troubles = 0;
                rk_post(@{ @"kind": @"heard", @"text": s, @"final": @NO });
                wait_for_pause();
            }
            if (error && !words.length && ++troubles > 8) {
                troubles = 0;
                rk_listen_stop();
                return problem(@"Speech recognition keeps failing. Try again, or check the language in Settings.");
            }
            if (error || result.isFinal) { // long silences end a request; start a fresh one
                end_sentence();
                if (listening) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                    if (listening && !request) begin_sentence();
                });
            }
        });
    }];
}

void rk_listen_start(const uint8_t *locale, size_t len, uint64_t allow_online, uint64_t cancel_echo) {
    if (listening) return;
    if (SFSpeechRecognizer.authorizationStatus != SFSpeechRecognizerAuthorizationStatusAuthorized ||
        [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] != AVAuthorizationStatusAuthorized)
        return problem(@"Allow the microphone and speech recognition in Settings to talk to Rakta.");
    NSString *name = rk_string(locale, len);
    recognizer = [[SFSpeechRecognizer alloc] initWithLocale:name.length ? [NSLocale localeWithLocaleIdentifier:name] : NSLocale.currentLocale];
    online = allow_online != 0;
    if (!recognizer.available) return problem(@"Speech recognition is not available for this language right now.");
    if (!online && !recognizer.supportsOnDeviceRecognition)
        return problem(@"This Mac cannot recognize this language offline. Pick another language, or allow Apple's online speech in Settings.");

    engine = [AVAudioEngine new];
    AVAudioInputNode *mic = engine.inputNode;
    if (cancel_echo) [mic setVoiceProcessingEnabled:YES error:nil]; // so Rakta does not hear itself talk
    AVAudioFormat *format = [mic outputFormatForBus:0];
    if (format.sampleRate == 0) { engine = nil; return problem(@"No microphone was found."); }
    AVAudioFormat *one = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:format.sampleRate channels:1];
    [mic installTapOnBus:0 bufferSize:1024 format:format block:^(AVAudioPCMBuffer *b, AVAudioTime *when) {
        AVAudioPCMBuffer *use = b;
        if (format.channelCount > 1 && b.floatChannelData) { // echo cancelling can hand back extra channels
            use = [[AVAudioPCMBuffer alloc] initWithPCMFormat:one frameCapacity:b.frameLength];
            use.frameLength = b.frameLength;
            memcpy(use.floatChannelData[0], b.floatChannelData[0], b.frameLength * sizeof(float));
        }
        float loud = 0;
        for (AVAudioFrameCount i = 0; use.floatChannelData && i < use.frameLength; i += 8) loud = MAX(loud, fabsf(use.floatChannelData[0][i]));
        dispatch_async(dispatch_get_main_queue(), ^{
            [request appendAudioPCMBuffer:use];
            CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
            // The room's own noise is learned slowly upward and quickly downward.
            room = loud < room ? loud : room + (loud - room) * 0.01f;
            if (loud > 0.02f && loud > room * 4) last_sound = now;
            if (listening && now - last_level > 0.08) { last_level = now; rk_post(@{ @"kind": @"level", @"level": @(loud) }); }
        });
    }];
    NSError *e = nil;
    [engine prepare];
    if (![engine startAndReturnError:&e]) { [mic removeTapOnBus:0]; engine = nil; return problem(e.localizedDescription ?: @"The microphone could not start."); }
    listening = YES;
    troubles = 0;
    room = 0.01f;
    // Plugging in headphones stops the engine. Start again with the new microphone.
    static id watching;
    if (watching) [NSNotificationCenter.defaultCenter removeObserver:watching];
    NSData *same_locale = [NSData dataWithBytes:locale length:len];
    watching = [NSNotificationCenter.defaultCenter addObserverForName:AVAudioEngineConfigurationChangeNotification object:engine queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
        if (!listening) return;
        close_mic();
        end_sentence();
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ rk_listen_start(same_locale.bytes, same_locale.length, allow_online, cancel_echo); });
    }];
    begin_sentence();
    rk_post(@{ @"kind": @"listening" });
}

static void close_mic(void) {
    listening = NO;
    // Stop first: removing the tap from a running engine can crash.
    [engine stop];
    [engine.inputNode removeTapOnBus:0];
    engine = nil;
}

// Stops listening and hands over what was said so far.
void rk_listen_finish(void) {
    if (!listening) return;
    close_mic();
    // Give the last words a moment to arrive.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ if (!listening) end_sentence(); });
}

// Stops listening and forgets what was said.
void rk_listen_stop(void) {
    if (listening) close_mic();
    words = nil;
    end_sentence();
}
