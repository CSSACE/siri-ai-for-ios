#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <rootless.h>
#import <spawn.h>
#import <sys/wait.h>
#import <unistd.h>
#import <fcntl.h>
#import <notify.h>
#import <stdarg.h>
#import <objc/runtime.h>
#import <objc/message.h>

extern char **environ;

static void siriAIDebugLog(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *m = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [NSDate date], m];
    NSLog(@"[SiriAI] %@", m);
    NSString *logPath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"siriai-debug.log"];
    FILE *f = fopen(logPath.UTF8String, "a");
    if (f) { fputs(line.UTF8String, f); fclose(f); }
}

#define kPrefsSuite @"com.terenceethan33.siriai"
#define kPrefsChangedNotification "com.terenceethan33.siriai/prefsChanged"
#define kReloadPrefsNotification "com.terenceethan33.siriai/ReloadPrefs"
#define kModelsDir @"/var/mobile/Library/Application Support/SiriAI/models"
#define kWhisperPath ROOT_PATH_NS(@"/usr/bin/siriai-whisper-cli")
#define kWhisperModelName @"ggml-tiny.en-q5_1.bin"
#define kSiriWavPath @"/tmp/siriai-siri-mic.wav"
#define kSiriWhisperOutPath "/tmp/siriai-siri-whisper.txt"
#define kSiriAIBoxTag 933015

@interface AFRequestInfo : NSObject
@property (nonatomic, copy) NSString *text;
@end

@interface SASSpeechRecognized : NSObject
@property (nonatomic, strong) id recognition;
- (NSString *)af_bestTextInterpretation;
@end

@interface SAUIUserUtteranceView : UIView
@property (nonatomic, copy) NSString *text;
@end

@interface SAUIAssistantUtteranceView : UIView
@property (nonatomic, copy) NSString *text;
@property (nonatomic, copy) NSString *speakableText;
@end

@interface SAUIAddViews : NSObject
@property (nonatomic, copy) NSArray *views;
@end

// Siri uses this object for spoken output that is not represented by an
// SAUIAssistantUtteranceView.  Declaring it lets the filter suppress duplicate
// native speech without relying on a private header.
@interface SAUISayIt : NSObject
@property (nonatomic, copy) NSString *text;
@property (nonatomic, copy) NSString *speakableText;
@end

@interface AFUISiriCompactViewController : UIViewController
@end

@interface AFUISiriViewController : UIViewController
@end

@interface SiriSharedUICompactConversationView : UIView
@end

@interface SiriSharedUICompactAdditionalContentView : UIView
@end

@interface SiriSharedUICompactUserUtteranceView : UIView
@end

@interface SiriSharedUICompactServerUtteranceView : UIView
@end

@interface SiriUIContentPlatterView : UIView
@end

static BOOL gEnabled = NO;
static BOOL gAlwaysUseGemini = YES;
static BOOL gUseClassicSiri = NO;
static BOOL gAllowCellularData = YES;
static BOOL gSpeakResponse = YES;
static BOOL gUseLocalAI = NO;
// Prevent Apple's request from being started after SiriAI has accepted speech.
// This remains a preference so the stock Siri path is always recoverable.
static BOOL gTakeoverNativeSiri = YES;
static NSString *gProvider = @"gemini";
static NSString *gAPIKey = @"";
static NSString *gOpenAIAPIKey = @"";
static NSString *gDeepSeekAPIKey = @"";
static NSString *gModel = @"gemini-3.5-flash-lite";
static NSString *gChatGPTModel = @"gpt-4.1-mini";
static NSString *gDeepSeekModel = @"deepseek-chat";
static NSString *gDSHServerUrl = @"http://100.78.38.27:8799/v1/chat/completions";
static NSString *gDSHToken = @"";
static NSString *gLocalServerUrl = @"http://127.0.0.1:8080/v1/chat/completions";
static NSString *gLocalModel = @"qwen2.5-0.5b-instruct-q4_k_m.gguf";
static NSString *gThinkingLevel = @"low";
static NSString *gVoiceId = @"";
static NSString *gSystemPrompt = @"You are SiriAI. Answer concisely in 1 to 3 clear sentences suitable for voice playback.";

static AVSpeechSynthesizer *gSynthesizer = nil;
static AVAudioRecorder *gSiriRecorder = nil;
static BOOL gSiriRecording = NO;
static BOOL gWeOwnAudio = NO;
static NSString *gLastHandledQuery = nil;
static NSDate *gLastHandledDate = nil;
static NSUInteger gActiveQueryId = 0;
static __weak UIViewController *gActiveSiriVC = nil;
static NSString *gPendingQuery = nil;
static NSString *gPendingReply = nil;

static NSString *formatStopCodeForError(NSError *error, BOOL isLocal) {
    if (!error) return isLocal ? @"SIRIAI_SERVER_ERROR_LOCAL_AI" : @"SIRIAI_SERVER_ERROR";
    if ([error.domain isEqualToString:NSURLErrorDomain]) {
        switch (error.code) {
            case NSURLErrorTimedOut:
                return isLocal ? @"SIRIAI_LOCAL_TIMEOUT" : @"SIRIAI_TIMEOUT";
            case NSURLErrorBadURL:
            case NSURLErrorUnsupportedURL:
                return isLocal ? @"SIRIAI_LOCAL_BAD_URL" : @"SIRIAI_BAD_MODEL";
            case NSURLErrorCannotConnectToHost:
                return isLocal ? @"SIRIAI_LOCAL_OFFLINE" : @"SIRIAI_NO_INTERNET";
            case NSURLErrorNotConnectedToInternet:
            case NSURLErrorNetworkConnectionLost:
            case NSURLErrorCannotFindHost:
            case NSURLErrorDNSLookupFailed:
            case NSURLErrorDataNotAllowed:
                return isLocal ? @"SIRIAI_LOCAL_OFFLINE" : @"SIRIAI_NO_INTERNET";
            default:
                break;
        }
    }
    return isLocal ? @"SIRIAI_SERVER_ERROR_LOCAL_AI" : @"SIRIAI_SERVER_ERROR";
}

static NSString *formatStopCodeForHTTP(NSInteger statusCode, BOOL isLocal) {
    if (isLocal) {
        if (statusCode == 404) return @"SIRIAI_LOCAL_MODEL_MISSING";
        if (statusCode == 429 || statusCode == 503) return @"SIRIAI_LOCAL_ENGINE_BUSY";
        return @"SIRIAI_SERVER_ERROR_LOCAL_AI";
    }
    if (statusCode == 401 || statusCode == 403) return @"SIRIAI_INVALID_KEY";
    if (statusCode == 404) return @"SIRIAI_BAD_MODEL";
    if (statusCode == 429) return @"SIRIAI_RATE_LIMIT";
    return @"SIRIAI_SERVER_ERROR";
}

static NSString *normalizeModelId(NSString *rawModel) {
    if (!rawModel || rawModel.length == 0) return @"gemini-3.5-flash-lite";
    NSString *trimmed = [[rawModel stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] lowercaseString];
    NSDictionary *map = @{
        @"gemini-4-carbon": @"gemini-4-carbon",
        @"gemini-4-neon": @"gemini-4-neon",
        @"gemini-4-hydrogen": @"gemini-4-hydrogen",
        @"gemini-helium": @"gemini-helium",
        @"gemini-3.8-flash": @"gemini-3.8-flash",
        @"gemini-3.7-flash": @"gemini-3.8-flash",
        @"gemini-3.6-flash": @"gemini-3.6-flash",
        @"gemini-3.5-flash": @"gemini-3.6-flash",
        @"gemini-3.5-flash-lite": @"gemini-3.5-flash-lite",
        @"gemini-3.1-pro": @"gemini-3.1-pro-preview",
        @"gemini-3.1-pro-preview": @"gemini-3.1-pro-preview",
        @"gemini-3.1-flash-lite": @"gemini-3.1-flash-lite",
        @"gemini-3.1-flash-lite-preview": @"gemini-3.1-flash-lite"
    };
    return map[trimmed] ?: trimmed;
}

static NSString *normalizeLocalURL(NSString *rawUrl) {
    NSString *u = rawUrl ? [rawUrl stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] : @"";
    if (u.length == 0) return @"http://127.0.0.1:8080/v1/chat/completions";
    if ([u hasPrefix:@"https://127.0.0.1"] || [u hasPrefix:@"https://localhost"]) {
        u = [@"http://" stringByAppendingString:[u substringFromIndex:8]];
    }
    if (![u hasPrefix:@"http://"] && ![u hasPrefix:@"https://"]) {
        u = [@"http://" stringByAppendingString:u];
    }
    return u;
}

static BOOL isModelBlocked(NSString *modelId) {
    if (!modelId || modelId.length == 0) return YES;
    NSString *lower = [modelId lowercaseString];
    if ([lower isEqualToString:@"gemini-helium"]) return NO;
    NSRegularExpression *regex = [NSRegularExpression regularExpressionWithPattern:@"^gemini-([0-9]+)(?:\\.([0-9]+))?" options:0 error:nil];
    NSTextCheckingResult *match = [regex firstMatchInString:lower options:0 range:NSMakeRange(0, lower.length)];
    if (!match) return YES;
    return ([[lower substringWithRange:[match rangeAtIndex:1]] integerValue] < 3);
}

static NSString *resolvedGeminiThinkingLevel(NSString *modelId, NSString *prefLevel) {
    NSString *lvl = [prefLevel lowercaseString] ?: @"low";
    BOOL isGemini4 = [[modelId lowercaseString] hasPrefix:@"gemini-4"];
    if ([lvl isEqualToString:@"off"]) return isGemini4 ? @"LOW" : @"MINIMAL";
    if ([lvl isEqualToString:@"medium"]) return @"MEDIUM";
    if ([lvl isEqualToString:@"high"]) return @"HIGH";
    return @"LOW";
}

static NSString *firstNonEmptyString(NSDictionary *prefs, NSArray<NSString *> *keys) {
    for (NSString *k in keys) {
        id v = [prefs objectForKey:k];
        if ([v isKindOfClass:[NSString class]]) {
            NSString *t = [(NSString *)v stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (t.length > 0) return t;
        }
    }
    return @"";
}

static NSDictionary *siriAILoadPrefsDictionary(void) {
    NSArray *paths = @[
        [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Preferences/com.terenceethan33.siriai.plist"],
        @"/var/mobile/Library/Preferences/com.terenceethan33.siriai.plist",
        @"/var/jb/var/mobile/Library/Preferences/com.terenceethan33.siriai.plist"
    ];
    for (NSString *path in paths) {
        NSData *data = [NSData dataWithContentsOfFile:path];
        siriAIDebugLog(@"prefsFile %@ data.length=%lu", path, (unsigned long)data.length);
        if (data.length > 0) {
            id p = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:NULL error:nil];
            if ([p isKindOfClass:[NSDictionary class]] && [p count] > 0) return p;
        }
    }
    CFStringRef suite = CFSTR("com.terenceethan33.siriai");
    CFArrayRef keys = CFPreferencesCopyKeyList(suite, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    if (keys) {
        CFIndex n = CFArrayGetCount(keys);
        NSDictionary *d = (__bridge_transfer NSDictionary *)CFPreferencesCopyMultiple(keys, suite, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
        CFRelease(keys);
        siriAIDebugLog(@"CFPreferences keys=%ld count=%lu", (long)n, (unsigned long)d.count);
        if (d.count > 0) return d;
    }
    return @{};
}

static void loadPreferences(void) {
    NSDictionary *prefs = siriAILoadPrefsDictionary();
    id enabledVal = [prefs objectForKey:@"enabled"];
    gEnabled = enabledVal ? [enabledVal boolValue] : NO;
    siriAIDebugLog(@"loadPreferences enabled=%d keys=%lu", gEnabled, (unsigned long)prefs.count);
    id alwaysVal = [prefs objectForKey:@"alwaysUseGemini"] ?: [prefs objectForKey:@"alwaysAskGemini"];
    gAlwaysUseGemini = alwaysVal ? [alwaysVal boolValue] : YES;
    id classicVal = [prefs objectForKey:@"useClassicSiri"];
    gUseClassicSiri = classicVal ? [classicVal boolValue] : NO;
    id takeoverVal = [prefs objectForKey:@"takeoverNativeSiri"];
    gTakeoverNativeSiri = takeoverVal ? [takeoverVal boolValue] : YES;
    id cellularVal = [prefs objectForKey:@"allowCellularData"];
    gAllowCellularData = cellularVal ? [cellularVal boolValue] : YES;
    id speakVal = [prefs objectForKey:@"speakResponse"];
    gSpeakResponse = speakVal ? [speakVal boolValue] : YES;
    id localVal = [prefs objectForKey:@"useLocalAI"];
    gUseLocalAI = localVal ? [localVal boolValue] : NO;

    NSString *prov = [firstNonEmptyString(prefs, @[@"provider"]) lowercaseString];
    if ([prov isEqualToString:@"openai"]) prov = @"chatgpt";
    gProvider = (prov.length > 0) ? prov : @"gemini";
    gAPIKey = firstNonEmptyString(prefs, @[@"apiKey", @"geminiApiKey"]);
    gOpenAIAPIKey = firstNonEmptyString(prefs, @[@"openaiApiKey", @"chatgptApiKey"]);
    gDeepSeekAPIKey = firstNonEmptyString(prefs, @[@"deepseekApiKey", @"deepSeekApiKey"]);
    gModel = normalizeModelId(firstNonEmptyString(prefs, @[@"model", @"geminiModel"]));
    NSString *gptModel = firstNonEmptyString(prefs, @[@"chatgptModel", @"openaiModel"]);
    gChatGPTModel = (gptModel.length > 0) ? gptModel : @"gpt-4.1-mini";
    NSString *dsModel = firstNonEmptyString(prefs, @[@"deepseekModel", @"deepSeekModel"]);
    gDeepSeekModel = (dsModel.length > 0) ? dsModel : @"deepseek-chat";
NSString *dshUrl = firstNonEmptyString(prefs, @[@"dshServerUrl", @"dshUrl", @"dshURL"]);
if (dshUrl.length > 0) gDSHServerUrl = dshUrl;
gDSHToken = firstNonEmptyString(prefs, @[@"dshToken", @"dshApiKey"]);
    gLocalServerUrl = normalizeLocalURL(firstNonEmptyString(prefs, @[@"localServerUrl", @"localURL"]));
    NSString *lModel = firstNonEmptyString(prefs, @[@"localModel"]);
    gLocalModel = (lModel.length > 0) ? lModel : @"qwen2.5-0.5b-instruct-q4_k_m.gguf";
    NSString *think = firstNonEmptyString(prefs, @[@"thinkingLevel", @"geminiThinking"]);
    gThinkingLevel = (think.length > 0) ? think : @"low";
    gVoiceId = firstNonEmptyString(prefs, @[@"voiceId"]);
    NSString *sysPrompt = firstNonEmptyString(prefs, @[@"systemPrompt"]);
    if (sysPrompt.length > 0) gSystemPrompt = sysPrompt;
    siriAIDebugLog(@"loadPreferences provider=%@ enabled=%d deepseekKeyLen=%lu", gProvider, gEnabled, (unsigned long)gDeepSeekAPIKey.length);
}

static void prefsChangedCallback(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    loadPreferences();
}

static void __attribute__((unused)) releaseAudioSession(void) {
    if (!gWeOwnAudio) return;
    gWeOwnAudio = NO;
    [[AVAudioSession sharedInstance] setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:nil];
}

static void *gSpeechDelegate = NULL;

static void siriAIListenAfterSpeaking(void) {
    UIViewController *vc = gActiveSiriVC;
    if (!vc) { siriAIDebugLog(@"[followup] no active Siri VC"); return; }
    @try {
        BOOL active = NO, sent = NO, las = NO;
        @try { active = [[vc valueForKey:@"requestActive"] boolValue]; } @catch (id e) {}
        @try { sent = [[vc valueForKey:@"startRequestAceCommandSent"] boolValue]; } @catch (id e) {}
        @try { las = [[vc valueForKey:@"listenAfterSpeakingForRequestFinished"] boolValue]; } @catch (id e) {}
        siriAIDebugLog(@"[followup] state active=%d sent=%d las=%d", active, sent, las);
        if (sent) {
            @try { [vc setValue:@NO forKey:@"startRequestAceCommandSent"]; siriAIDebugLog(@"[followup] cleared startRequestAceCommandSent"); } @catch (id e) { siriAIDebugLog(@"[followup] clear sent failed %@", e); }
        }
        SEL sel = NSSelectorFromString(@"_startListenAfterSpeaking");
        if ([vc respondsToSelector:sel]) {
            releaseAudioSession();
            ((void (*)(id, SEL))objc_msgSend)(vc, sel);
            siriAIDebugLog(@"[followup] called _startListenAfterSpeaking");
        } else {
            siriAIDebugLog(@"[followup] _startListenAfterSpeaking not found on %@", NSStringFromClass([vc class]));
        }
    } @catch (id e) { siriAIDebugLog(@"[followup] exception %@", e); }
}

@interface SiriAISpeechDelegate : NSObject <AVSpeechSynthesizerDelegate>
@end
@implementation SiriAISpeechDelegate
- (void)speechSynthesizer:(AVSpeechSynthesizer *)synthesizer didFinishSpeechUtterance:(AVSpeechUtterance *)utterance {
    NSString *t = utterance.speechString ?: @"";
    NSString *trim = [t stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    BOOL isQuestion = [trim hasSuffix:@"？"] || [trim hasSuffix:@"?"];
    siriAIDebugLog(@"[followup] speech finished len=%lu question=%d", (unsigned long)trim.length, isQuestion);
    if (!isQuestion) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        siriAIListenAfterSpeaking();
    });
}
@end

static void speakTextIfEnabled(NSString *text) {
    if (!gSpeakResponse || text.length == 0) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!gSynthesizer) {
            gSynthesizer = [[AVSpeechSynthesizer alloc] init];
            if (!gSpeechDelegate) gSpeechDelegate = (__bridge_retained void *)[[SiriAISpeechDelegate alloc] init];
            gSynthesizer.delegate = (__bridge id)gSpeechDelegate;
        }
        if (gSynthesizer.isSpeaking) [gSynthesizer stopSpeakingAtBoundary:AVSpeechBoundaryImmediate];
        AVAudioSession *session = [AVAudioSession sharedInstance];
        [session setCategory:AVAudioSessionCategoryPlayback withOptions:AVAudioSessionCategoryOptionDuckOthers error:nil];
        [session setActive:YES error:nil];
        gWeOwnAudio = YES;
        AVSpeechUtterance *utterance = [AVSpeechUtterance speechUtteranceWithString:text];
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate;
        if ([gVoiceId isEqualToString:@"preset:voice1"]) { utterance.pitchMultiplier = 1.15; utterance.rate *= 1.03; }
        else if ([gVoiceId isEqualToString:@"preset:voice2"]) { utterance.pitchMultiplier = 0.85; utterance.rate *= 0.96; }
        else if ([gVoiceId isEqualToString:@"preset:voice3"]) { utterance.pitchMultiplier = 1.0; utterance.rate *= 1.12; }
        else if (gVoiceId.length > 0) {
            AVSpeechSynthesisVoice *v = [AVSpeechSynthesisVoice voiceWithIdentifier:gVoiceId];
            if (v) utterance.voice = v;
        }
        [gSynthesizer speakUtterance:utterance];
    });
}

static NSString *siriAIRunAndCapture(const char *path, const char *const argv[], const char *outPath) {
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, outPath, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);

    pid_t pid = 0;
    int rc = posix_spawn(&pid, path, &actions, NULL, (char *const *)argv, environ);
    posix_spawn_file_actions_destroy(&actions);
    if (rc == 0 && pid > 0) {
        int status = 0;
        waitpid(pid, &status, 0);
    }
    NSString *raw = [NSString stringWithContentsOfFile:[NSString stringWithUTF8String:outPath] encoding:NSUTF8StringEncoding error:nil];
    return raw ? [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] : @"";
}

static UIView *findFullScreenSiriWindow(void) {
    if (gActiveSiriVC && gActiveSiriVC.view.window) {
        UIWindow *w = gActiveSiriVC.view.window;
        if (w.bounds.size.width >= 300.0 && w.bounds.size.height >= 400.0) return w;
    }
    UIWindow *best = nil;
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                NSString *cls = NSStringFromClass([w class]);
                if ([cls containsString:@"StatusBar"] || [cls containsString:@"Keyboard"]) continue;
                if (!w.hidden && w.alpha > 0.0 && w.bounds.size.width >= 300.0 && w.bounds.size.height >= 400.0) {
                    if (!best || w.windowLevel >= best.windowLevel) best = w;
                }
            }
        }
    }
    return best;
}

static void __attribute__((unused)) removeSiriAIBottomBox(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        gPendingQuery = nil;
        gPendingReply = nil;
        if (gActiveSiriVC && gActiveSiriVC.view.window) {
            [[gActiveSiriVC.view.window viewWithTag:kSiriAIBoxTag] removeFromSuperview];
        }
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]]) {
                for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                    [[w viewWithTag:kSiriAIBoxTag] removeFromSuperview];
                }
            }
        }
    });
}

static void dispatchAIQuery(NSString *query);
static void showSiriAIBottomBox(NSString *queryText, NSString *replyText);

static void siriAIOfflineMicTapped(void) {
    if (gSiriRecording) {
        gSiriRecording = NO;
        [gSiriRecorder stop];
        gSiriRecorder = nil;
        showSiriAIBottomBox(@"Offline Voice", @"Transcribing with whisper.cpp...");
        NSString *whisperModel = [kModelsDir stringByAppendingPathComponent:kWhisperModelName];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            const char *args[] = {
                "siriai-whisper-cli",
                "-m", [whisperModel fileSystemRepresentation],
                "-t", "2",
                "-f", [kSiriWavPath fileSystemRepresentation],
                "-np", "-nt",
                NULL
            };
            NSString *transcript = siriAIRunAndCapture([kWhisperPath fileSystemRepresentation], args, kSiriWhisperOutPath);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (transcript.length == 0) {
                    showSiriAIBottomBox(@"Offline Voice", @"Whisper heard nothing. Tap Offline Mic and speak closer, or tap Type.");
                    return;
                }
                gLastHandledQuery = nil;
                dispatchAIQuery(transcript);
            });
        });
        return;
    }

    NSString *whisperModel = [kModelsDir stringByAppendingPathComponent:kWhisperModelName];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm isExecutableFileAtPath:kWhisperPath] || ![fm fileExistsAtPath:whisperModel]) {
        showSiriAIBottomBox(@"Offline Siri", @"Download Offline Voice for Siri (32 MB) in Settings → SiriAI first, or tap Type.");
        return;
    }

    AVAudioSessionRecordPermission perm = [[AVAudioSession sharedInstance] recordPermission];
    BOOL hasUsageDesc = ([[NSBundle mainBundle] objectForInfoDictionaryKey:@"NSMicrophoneUsageDescription"] != nil);
    if (perm == AVAudioSessionRecordPermissionDenied || (perm == AVAudioSessionRecordPermissionUndetermined && !hasUsageDesc)) {
        showSiriAIBottomBox(@"Offline Siri", @"Mic unavailable in this view. Tap Type to ask Local AI offline.");
        return;
    }

    AVAudioSession *session = [AVAudioSession sharedInstance];
    [session setCategory:AVAudioSessionCategoryPlayAndRecord error:nil];
    [session setActive:YES error:nil];
    gWeOwnAudio = YES;

    NSDictionary *settings = @{
        AVFormatIDKey: @(kAudioFormatLinearPCM),
        AVSampleRateKey: @16000.0,
        AVNumberOfChannelsKey: @1,
        AVLinearPCMBitDepthKey: @16,
        AVLinearPCMIsBigEndianKey: @NO,
        AVLinearPCMIsFloatKey: @NO
    };
    NSError *err = nil;
    gSiriRecorder = [[AVAudioRecorder alloc] initWithURL:[NSURL fileURLWithPath:kSiriWavPath] settings:settings error:&err];
    if (err || ![gSiriRecorder record]) {
        showSiriAIBottomBox(@"Offline Siri", @"Could not access mic while Siri is listening. Tap Type to ask offline.");
        return;
    }
    gSiriRecording = YES;
    showSiriAIBottomBox(@"Listening Offline...", @"Speak now, then tap Stop & Ask.");
}

static void siriAIOfflineTypeTapped(void) {
    UIViewController *presenter = gActiveSiriVC;
    if (!presenter) return;
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"Ask SiriAI" message:nil preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"Type your question...";
    }];
    [ac addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [ac addAction:[UIAlertAction actionWithTitle:@"Ask" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSString *txt = [ac.textFields.firstObject.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (txt.length > 0) {
            gLastHandledQuery = nil;
            dispatchAIQuery(txt);
        }
    }]];
    [presenter presentViewController:ac animated:YES completion:nil];
}

static void showSiriAIBottomBox(NSString *queryText, NSString *replyText) {
    dispatch_async(dispatch_get_main_queue(), ^{
        loadPreferences();
        gPendingQuery = [queryText copy];
        gPendingReply = [replyText copy];
        UIView *hostView = findFullScreenSiriWindow();
        if (!hostView) return;
        [[hostView viewWithTag:kSiriAIBoxTag] removeFromSuperview];

        UIVisualEffectView *box = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterial]];
        box.tag = kSiriAIBoxTag;
        box.translatesAutoresizingMaskIntoConstraints = NO;
        box.layer.cornerRadius = 22.0;
        box.layer.masksToBounds = YES;
        box.alpha = 0.0;

        UIStackView *stack = [[UIStackView alloc] init];
        stack.axis = UILayoutConstraintAxisVertical;
        stack.spacing = 8.0;
        stack.translatesAutoresizingMaskIntoConstraints = NO;

        if (queryText.length > 0) {
            UILabel *q = [[UILabel alloc] init];
            q.text = queryText;
            q.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightMedium];
            q.textColor = [UIColor systemBlueColor];
            q.numberOfLines = 2;
            [stack addArrangedSubview:q];
        }

        UIScrollView *sv = [[UIScrollView alloc] init];
        sv.translatesAutoresizingMaskIntoConstraints = NO;

        UILabel *r = [[UILabel alloc] init];
        r.translatesAutoresizingMaskIntoConstraints = NO;
        r.text = replyText;
        r.font = [UIFont systemFontOfSize:16.0 weight:UIFontWeightSemibold];
        r.textColor = [UIColor labelColor];
        r.numberOfLines = 0;
        [sv addSubview:r];

        [NSLayoutConstraint activateConstraints:@[
            [r.topAnchor constraintEqualToAnchor:sv.contentLayoutGuide.topAnchor],
            [r.bottomAnchor constraintEqualToAnchor:sv.contentLayoutGuide.bottomAnchor],
            [r.leadingAnchor constraintEqualToAnchor:sv.contentLayoutGuide.leadingAnchor],
            [r.trailingAnchor constraintEqualToAnchor:sv.contentLayoutGuide.trailingAnchor],
            [r.widthAnchor constraintEqualToAnchor:sv.frameLayoutGuide.widthAnchor]
        ]];
        NSLayoutConstraint *hc = [sv.heightAnchor constraintEqualToAnchor:r.heightAnchor];
        hc.priority = UILayoutPriorityDefaultHigh;
        [NSLayoutConstraint activateConstraints:@[hc, [sv.heightAnchor constraintLessThanOrEqualToConstant:200.0]]];
        [stack addArrangedSubview:sv];

        BOOL showOfflineControls = (gUseLocalAI || [gProvider isEqualToString:@"local"] || [replyText containsString:@"SIRIAI_NO_INTERNET"] || gSiriRecording);
        if (showOfflineControls) {
            UIStackView *btnRow = [[UIStackView alloc] init];
            btnRow.axis = UILayoutConstraintAxisHorizontal;
            btnRow.spacing = 10.0;
            btnRow.distribution = UIStackViewDistributionFillEqually;

            UIButton *micBtn = [UIButton buttonWithType:UIButtonTypeSystem];
            [micBtn setTitle:(gSiriRecording ? @"Stop & Ask" : @"Offline Mic") forState:UIControlStateNormal];
            micBtn.titleLabel.font = [UIFont boldSystemFontOfSize:14.0];
            micBtn.backgroundColor = gSiriRecording ? [[UIColor systemRedColor] colorWithAlphaComponent:0.2] : [[UIColor systemIndigoColor] colorWithAlphaComponent:0.16];
            micBtn.layer.cornerRadius = 10.0;
            [micBtn addAction:[UIAction actionWithHandler:^(__kindof UIAction *a) { siriAIOfflineMicTapped(); }] forControlEvents:UIControlEventTouchUpInside];

            UIButton *typeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
            [typeBtn setTitle:@"Type" forState:UIControlStateNormal];
            typeBtn.titleLabel.font = [UIFont boldSystemFontOfSize:14.0];
            typeBtn.backgroundColor = [[UIColor systemBlueColor] colorWithAlphaComponent:0.16];
            typeBtn.layer.cornerRadius = 10.0;
            [typeBtn addAction:[UIAction actionWithHandler:^(__kindof UIAction *a) { siriAIOfflineTypeTapped(); }] forControlEvents:UIControlEventTouchUpInside];

            [btnRow addArrangedSubview:micBtn];
            [btnRow addArrangedSubview:typeBtn];
            [btnRow.heightAnchor constraintEqualToConstant:34.0].active = YES;
            [stack addArrangedSubview:btnRow];
        }

        [box.contentView addSubview:stack];
        [NSLayoutConstraint activateConstraints:@[
            [stack.topAnchor constraintEqualToAnchor:box.contentView.topAnchor constant:14.0],
            [stack.bottomAnchor constraintEqualToAnchor:box.contentView.bottomAnchor constant:-14.0],
            [stack.leadingAnchor constraintEqualToAnchor:box.contentView.leadingAnchor constant:16.0],
            [stack.trailingAnchor constraintEqualToAnchor:box.contentView.trailingAnchor constant:-16.0]
        ]];

        [hostView addSubview:box];
        [hostView bringSubviewToFront:box];

        CGFloat targetWidth = MIN(hostView.bounds.size.width - 32.0, 500.0);
        [NSLayoutConstraint activateConstraints:@[
            [box.centerXAnchor constraintEqualToAnchor:hostView.centerXAnchor],
            [box.widthAnchor constraintEqualToConstant:targetWidth],
            [box.bottomAnchor constraintEqualToAnchor:hostView.safeAreaLayoutGuide.bottomAnchor constant:-96.0]
        ]];
        [UIView animateWithDuration:0.18 animations:^{ box.alpha = 1.0; }];
    });
}

static void queryGeminiWithPrompt(NSString *prompt, void (^completion)(NSString * _Nullable reply, NSError * _Nullable error)) {
    if (isModelBlocked(gModel)) {
        if (completion) completion([NSString stringWithFormat:@"SIRIAI_BAD_MODEL — Blocked model: %@. Select Gemini 3.x or 4.x in Settings → SiriAI.", gModel], nil);
        return;
    }
    if (gAPIKey.length == 0) {
        if (completion) completion(@"SIRIAI_NO_API_KEY — Please paste your Gemini API key in Settings → SiriAI.", nil);
        return;
    }
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"https://generativelanguage.googleapis.com/v1beta/models/%@:generateContent", gModel]];
    if (!url) { if (completion) completion(@"SIRIAI_BAD_MODEL — Invalid Gemini model name in Settings.", nil); return; }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = @"POST";
    req.timeoutInterval = 60.0;
    req.allowsCellularAccess = gAllowCellularData;
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [req setValue:gAPIKey forHTTPHeaderField:@"x-goog-api-key"];
    NSDictionary *body = @{
        @"systemInstruction": @{ @"parts": @[@{ @"text": gSystemPrompt }] },
        @"generationConfig": @{ @"thinkingConfig": @{ @"thinkingLevel": resolvedGeminiThinkingLevel(gModel, gThinkingLevel) } },
        @"contents": @[ @{ @"role": @"user", @"parts": @[@{ @"text": prompt ?: @"" }] } ]
    };
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        if (err) { if (completion) completion([NSString stringWithFormat:@"%@ — %@", formatStopCodeForError(err, NO), err.localizedDescription], err); return; }
        NSHTTPURLResponse *hr = [resp isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)resp : nil;
        NSError *pe = nil;
        NSDictionary *json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:&pe] : nil;
        if (pe || ![json isKindOfClass:[NSDictionary class]]) {
            if (completion) completion([NSString stringWithFormat:@"%@ — HTTP %ld unreadable response.", formatStopCodeForHTTP(hr.statusCode, NO), (long)hr.statusCode], pe);
            return;
        }
        NSDictionary *ae = json[@"error"];
        if ([ae isKindOfClass:[NSDictionary class]]) {
            if (completion) completion([NSString stringWithFormat:@"%@ — %@ (HTTP %ld)", formatStopCodeForHTTP(hr.statusCode, NO), ae[@"message"] ?: @"Unknown error", (long)hr.statusCode], nil);
            return;
        }
        NSMutableString *buf = [NSMutableString string];
        for (NSDictionary *p in json[@"candidates"][0][@"content"][@"parts"]) {
            if ([p[@"text"] isKindOfClass:[NSString class]]) [buf appendString:p[@"text"]];
        }
        NSString *res = [buf stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (res.length == 0) res = @"SIRIAI_SERVER_ERROR — Gemini returned an empty response.";
        if (completion) completion(res, nil);
    }] resume];
}

static void queryOpenAICompatible(NSURL *url, NSString *apiKey, NSString *model, NSString *prompt, NSString *label, BOOL isLocal, void (^completion)(NSString * _Nullable reply, NSError * _Nullable error)) {
    if (!url) { if (completion) completion([NSString stringWithFormat:@"%@ — Invalid %@ server URL.", isLocal ? @"SIRIAI_LOCAL_BAD_URL" : @"SIRIAI_BAD_MODEL", label], nil); return; }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = @"POST";
    req.timeoutInterval = isLocal ? 300.0 : 60.0;
    req.allowsCellularAccess = isLocal ? YES : gAllowCellularData;
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    if (apiKey.length > 0) [req setValue:[NSString stringWithFormat:@"Bearer %@", apiKey] forHTTPHeaderField:@"Authorization"];
    NSDictionary *body = isLocal
        ? @{ @"model": model ?: @"local-model", @"max_tokens": @80, @"messages": @[ @{ @"role": @"user", @"content": prompt ?: @"" } ] }
        : @{ @"model": model ?: @"gpt-4.1-mini", @"messages": @[ @{ @"role": @"system", @"content": gSystemPrompt }, @{ @"role": @"user", @"content": prompt ?: @"" } ] };
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        if (err) {
            NSString *hint = isLocal ? @" Open Settings → SiriAI → Tap Start Local Server and wait 5–10s." : @"";
            if (completion) completion([NSString stringWithFormat:@"%@ — %@%@", formatStopCodeForError(err, isLocal), err.localizedDescription, hint], err);
            return;
        }
        NSHTTPURLResponse *hr = [resp isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)resp : nil;
        NSError *pe = nil;
        NSDictionary *json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:&pe] : nil;
        if (pe || ![json isKindOfClass:[NSDictionary class]]) {
            NSString *code = isLocal ? @"SIRIAI_LOCAL_BAD_JSON" : formatStopCodeForHTTP(hr.statusCode, NO);
            if (completion) completion([NSString stringWithFormat:@"%@ — HTTP %ld unreadable response.", code, (long)hr.statusCode], pe);
            return;
        }
        NSDictionary *ae = json[@"error"];
        if ([ae isKindOfClass:[NSDictionary class]]) {
            if (completion) completion([NSString stringWithFormat:@"%@ — %@ (HTTP %ld)", formatStopCodeForHTTP(hr.statusCode, isLocal), ae[@"message"] ?: @"Unknown error", (long)hr.statusCode], nil);
            return;
        }
        NSString *c = json[@"choices"][0][@"message"][@"content"];
        NSString *res = [c isKindOfClass:[NSString class]] ? [c stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] : @"";
        if (res.length == 0) res = [NSString stringWithFormat:@"%@ — %@ HTTP %ld returned an empty response.", isLocal ? @"SIRIAI_LOCAL_EMPTY_REPLY" : @"SIRIAI_SERVER_ERROR", label, (long)hr.statusCode];
        if (completion) completion(res, nil);
    }] resume];
}

static void queryAIWithPrompt(NSString *prompt, void (^completion)(NSString * _Nullable reply, NSError * _Nullable error)) {
    loadPreferences();
    if (gUseLocalAI || [gProvider isEqualToString:@"local"]) {
        queryOpenAICompatible([NSURL URLWithString:normalizeLocalURL(gLocalServerUrl)], @"", gLocalModel, prompt, @"Local AI (beta)", YES, completion);
        return;
    }
    if ([gProvider isEqualToString:@"chatgpt"]) {
        if (gOpenAIAPIKey.length == 0) { if (completion) completion(@"SIRIAI_NO_API_KEY — Please paste your paid OpenAI API key in Settings → SiriAI.", nil); return; }
        queryOpenAICompatible([NSURL URLWithString:@"https://api.openai.com/v1/chat/completions"], gOpenAIAPIKey, gChatGPTModel, prompt, @"ChatGPT (beta)", NO, completion);
        return;
    }
    if ([gProvider isEqualToString:@"deepseek"]) {
        if (gDeepSeekAPIKey.length == 0) { if (completion) completion(@"SIRIAI_NO_API_KEY — Please paste your DeepSeek API key in Settings → SiriAI.", nil); return; }
        queryOpenAICompatible([NSURL URLWithString:@"https://api.deepseek.com/v1/chat/completions"], gDeepSeekAPIKey, gDeepSeekModel, prompt, @"DeepSeek", NO, completion);
        return;
    }
    if ([gProvider isEqualToString:@"dsh"]) {
        if (gDSHToken.length == 0) { if (completion) completion(@"SIRIAI_NO_API_KEY — Please paste your DSH token in Settings → SiriAI.", nil); return; }
        queryOpenAICompatible([NSURL URLWithString:gDSHServerUrl], gDSHToken, gDeepSeekModel, prompt, @"DSH", YES, completion);
        return;
    }
    queryGeminiWithPrompt(prompt, completion);
}

static BOOL shouldHandleQuery(NSString *query) {
    loadPreferences();
    if (!gEnabled || !gAlwaysUseGemini || gUseClassicSiri || !query || query.length == 0) return NO;
    NSString *trimmed = [query stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0 || [trimmed isEqualToString:@"..."] || [trimmed isEqualToString:@"…"]) return NO;
    if (gLastHandledQuery && [gLastHandledQuery isEqualToString:trimmed] && gLastHandledDate && [[NSDate date] timeIntervalSinceDate:gLastHandledDate] < 3.0) return NO;
    gLastHandledQuery = [trimmed copy];
    gLastHandledDate = [NSDate date];
    return YES;
}

static NSString *siriAINormalizeQuery(NSString *query) {
    if (![query isKindOfClass:[NSString class]]) return @"";
    NSString *t = [query stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSArray<NSString *> *prefixes = @[@"嘿Siri", @"嘿 Siri", @"HeySiri", @"Hey Siri", @"嗨Siri", @"嗨 Siri", @"HiSiri", @"Hi Siri"];
    for (NSString *p in prefixes) {
        if (t.length >= p.length && [[t substringToIndex:p.length] compare:p options:NSCaseInsensitiveSearch] == NSOrderedSame) {
            t = [t substringFromIndex:p.length];
            break;
        }
    }
    NSCharacterSet *lead = [[NSCharacterSet whitespaceAndNewlineCharacterSet] mutableCopy];
    [(NSMutableCharacterSet *)lead addCharactersInString:@"，,。.:：、!！?？"];
    return [t stringByTrimmingCharactersInSet:lead];
}

static BOOL siriAIIsMediaQuery(NSString *query) {
    NSString *q = [siriAINormalizeQuery(query) lowercaseString];
    NSArray *words = @[@"放首歌", @"播放", @"唱首歌", @"音乐", @"歌曲", @"song", @"play music", @"play a song"];
    for (NSString *w in words) if ([q containsString:[w lowercaseString]]) return YES;
    return NO;
}

static void dispatchAIQuery(NSString *query) {
    NSString *q = siriAINormalizeQuery(query);
    if (!shouldHandleQuery(q)) return;
    gActiveQueryId++;
    NSUInteger qid = gActiveQueryId;
    showSiriAIBottomBox(q, @"收到，我想一下，稍等…");
    speakTextIfEnabled(@"收到，我想一下，稍等…");
    queryAIWithPrompt(q, ^(NSString *reply, NSError *error) {
        if (qid != gActiveQueryId || !reply) return;
        speakTextIfEnabled(reply);
        showSiriAIBottomBox(q, reply);
    });
}

static NSString * __attribute__((unused)) extractAnyTextFromView(UIView *view) {
    if (!view) return nil;
    NSString *raw = nil;
    if ([view isKindOfClass:[UILabel class]]) {
        raw = ((UILabel *)view).text;
    } else if ([view isKindOfClass:[UITextView class]]) {
        raw = ((UITextView *)view).text;
    } else if ([view respondsToSelector:@selector(text)]) {
        id val = [view valueForKey:@"text"];
        if ([val isKindOfClass:[NSString class]]) raw = val;
    } else if ([view respondsToSelector:@selector(attributedText)]) {
        id val = [view valueForKey:@"attributedText"];
        if ([val isKindOfClass:[NSAttributedString class]]) raw = [(NSAttributedString *)val string];
    }
    if (raw) {
        NSString *t = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (t.length > 0 && ![t isEqualToString:@"..."] && ![t isEqualToString:@"…"]) return t;
    }
    for (UIView *sub in view.subviews) {
        NSString *found = extractAnyTextFromView(sub);
        if (found.length > 0) return found;
    }
    return nil;
}

static NSString *extractTextFromSpeechPhrases(NSArray *phrases) {
    if (![phrases isKindOfClass:[NSArray class]] || phrases.count == 0) return nil;
    NSMutableArray *parts = [NSMutableArray array];
    for (id phrase in phrases) {
        id best = [phrase respondsToSelector:@selector(bestInterpretation)] ? [phrase valueForKey:@"bestInterpretation"] :
                  ([phrase respondsToSelector:@selector(interpretations)] ? [[phrase valueForKey:@"interpretations"] firstObject] : nil);
        if ([best respondsToSelector:@selector(text)]) {
            NSString *t = [best valueForKey:@"text"];
            if ([t isKindOfClass:[NSString class]] && t.length > 0) { [parts addObject:t]; continue; }
        }
        if ([best respondsToSelector:@selector(tokens)]) {
            NSMutableArray *ts = [NSMutableArray array];
            for (id tok in [best valueForKey:@"tokens"]) {
                if ([tok respondsToSelector:@selector(text)]) {
                    NSString *tt = [tok valueForKey:@"text"];
                    if ([tt isKindOfClass:[NSString class]] && tt.length > 0) [ts addObject:tt];
                }
            }
            if (ts.count > 0) [parts addObject:[ts componentsJoinedByString:@" "]];
        }
    }
    NSString *joined = [[parts componentsJoinedByString:@" "] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return joined.length > 0 ? joined : nil;
}

#pragma mark - v9 Type-to-Siri diagnostics

static void SAIDumpMethods(const char *clsName, NSArray<NSString *> *keywords) {
    Class c = objc_getClass(clsName);
    if (!c) { siriAIDebugLog(@"[dump] %s NOT FOUND", clsName); return; }
    unsigned n = 0;
    Method *ms = class_copyMethodList(c, &n);
    for (unsigned i = 0; i < n; i++) {
        NSString *s = NSStringFromSelector(method_getName(ms[i]));
        for (NSString *k in keywords) {
            if ([s rangeOfString:k options:NSCaseInsensitiveSearch].location != NSNotFound) {
                siriAIDebugLog(@"[dump] -[%s %@]", clsName, s);
                break;
            }
        }
    }
    free(ms);
}

static IMP gOrigReturnKeyImp = NULL;

static void SAIHookReturnKey(id self, SEL _cmd, id textView) {
    NSString *text = nil;
    @try {
        if ([textView respondsToSelector:@selector(text)]) text = [textView valueForKey:@"text"];
        else text = [textView valueForKey:@"text"];
    } @catch (id e) {}
    siriAIDebugLog(@"[ReturnKey] cls=%@ text=%@", NSStringFromClass([self class]), text);
    if (gOrigReturnKeyImp) ((void (*)(id, SEL, id))gOrigReturnKeyImp)(self, _cmd, textView);
}

static void SAIHookEditableDelegates(void) {
    Protocol *p = objc_getProtocol("SREditableTextViewDelegate");
    if (!p) { siriAIDebugLog(@"SREditableTextViewDelegate protocol not found"); return; }
    SEL sel = @selector(editableTextViewTextDidReceiveReturnKey:);
    unsigned n = 0;
    Class *all = objc_copyClassList(&n);
    int hooked = 0;
    for (unsigned i = 0; i < n; i++) {
        Class c = all[i];
        if (!class_conformsToProtocol(c, p)) continue;
        unsigned m = 0;
        Method *ms = class_copyMethodList(c, &m);
        BOOL own = NO;
        for (unsigned j = 0; j < m; j++) if (sel_isEqual(method_getName(ms[j]), sel)) { own = YES; break; }
        free(ms);
        if (own) {
            Method meth = class_getInstanceMethod(c, sel);
            if (meth) {
                IMP prev = method_setImplementation(meth, (IMP)SAIHookReturnKey);
                if (!gOrigReturnKeyImp) gOrigReturnKeyImp = prev;
                siriAIDebugLog(@"hooked ReturnKey on %s", class_getName(c));
                hooked++;
            }
        }
    }
    free(all);
    siriAIDebugLog(@"SAIHookEditableDelegates done hooked=%d", hooked);
}

static IMP gOrigAFStartInfo = NULL;
static IMP gOrigAFStartText = NULL;

static void SAIAFStartRequestWithInfo(id self, SEL _cmd, id info) {
    id t = nil;
    @try { t = [info valueForKey:@"text"]; } @catch (id e) {}
    siriAIDebugLog(@"[AFConnection startRequestWithInfo] text=%@ info=%@", t, info);
    if (!siriAIIsMediaQuery(t) && gTakeoverNativeSiri && gEnabled && gAlwaysUseGemini && !gUseClassicSiri &&
        [t isKindOfClass:[NSString class]] && gLastHandledQuery.length > 0 &&
        [siriAINormalizeQuery(t) isEqualToString:gLastHandledQuery] &&
        gLastHandledDate && [[NSDate date] timeIntervalSinceDate:gLastHandledDate] < 8.0) {
        siriAIDebugLog(@"[takeover] blocked AFConnection startRequestWithInfo");
        return;
    }
    if (gOrigAFStartInfo) ((void (*)(id, SEL, id))gOrigAFStartInfo)(self, _cmd, info);
}

static void SAIAFStartRequestWithText(id self, SEL _cmd, id text) {
    siriAIDebugLog(@"[AFConnection startRequestWithText] %@", text);
    if (!siriAIIsMediaQuery(text) && gTakeoverNativeSiri && gEnabled && gAlwaysUseGemini && !gUseClassicSiri &&
        [text isKindOfClass:[NSString class]] && gLastHandledQuery.length > 0 &&
        [siriAINormalizeQuery(text) isEqualToString:gLastHandledQuery] &&
        gLastHandledDate && [[NSDate date] timeIntervalSinceDate:gLastHandledDate] < 8.0) {
        siriAIDebugLog(@"[takeover] blocked AFConnection startRequestWithText");
        return;
    }
    if (gOrigAFStartText) ((void (*)(id, SEL, id))gOrigAFStartText)(self, _cmd, text);
}

static void SAIHookAFConnection(void) {
    Class c = objc_getClass("AFConnection");
    if (!c) { siriAIDebugLog(@"AFConnection not found"); return; }
    Method m1 = class_getInstanceMethod(c, sel_registerName("startRequestWithInfo:"));
    if (m1) {
        gOrigAFStartInfo = method_setImplementation(m1, (IMP)SAIAFStartRequestWithInfo);
        siriAIDebugLog(@"hooked AFConnection startRequestWithInfo:");
    }
    Method m2 = class_getInstanceMethod(c, sel_registerName("startRequestWithText:"));
    if (m2) {
        gOrigAFStartText = method_setImplementation(m2, (IMP)SAIAFStartRequestWithText);
        siriAIDebugLog(@"hooked AFConnection startRequestWithText:");
    }
}

static UIView *SAIFindViewByClass(UIView *v, Class cls) {
    if (!v) return nil;
    if (cls && [v isKindOfClass:cls]) return v;
    for (UIView *s in v.subviews) {
        UIView *f = SAIFindViewByClass(s, cls);
        if (f) return f;
    }
    return nil;
}

static void SAIRunSelftest(void) {
    Class c = NSClassFromString(@"SREditableTextView");
    siriAIDebugLog(@"[selftest] SREditableTextView=%@", c ? NSStringFromClass(c) : @"nil");
    if (!c) return;
    UIApplication *app = [UIApplication sharedApplication];
    UIView *found = nil;
    for (UIWindow *w in app.windows) { found = SAIFindViewByClass(w, c); if (found) break; }
    if (!found) { siriAIDebugLog(@"[selftest] no editable view found"); return; }
    NSString *cur = nil; id del = nil;
    @try { cur = [found valueForKey:@"text"]; } @catch (id e) {}
    @try { del = [found valueForKey:@"delegate"]; } @catch (id e) {}
    siriAIDebugLog(@"[selftest] found view=%@ responder=%d text=%@ delegate=%@", NSStringFromClass([found class]), [found isFirstResponder], cur, del ? NSStringFromClass([del class]) : @"nil");
    @try { [found setValue:@"现在几点" forKey:@"text"]; } @catch (id e) { siriAIDebugLog(@"[selftest] setValue failed %@", e); }
    if (del && [del respondsToSelector:@selector(editableTextViewTextDidReceiveReturnKey:)]) {
        [(id)del performSelector:@selector(editableTextViewTextDidReceiveReturnKey:) withObject:found];
        siriAIDebugLog(@"[selftest] invoked ReturnKey on delegate");
    }
}

%group SiriAIHooks
%hook SRSiriViewController
- (void)viewWillAppear:(BOOL)animated {
    %orig;
    siriAIDebugLog(@"SRSiriViewController viewWillAppear");
    @try {
        id selfId = (id)self;
        id del = [selfId respondsToSelector:@selector(delegate)] ? [selfId valueForKey:@"delegate"] : nil;
        siriAIDebugLog(@"SRSiriViewController delegate=%@", del ? NSStringFromClass([del class]) : @"nil");
    } @catch (id e) {}
    gActiveSiriVC = (UIViewController *)self;
    loadPreferences();
    if (gPendingReply.length > 0) {
        showSiriAIBottomBox(gPendingQuery, gPendingReply);
    } else if (gEnabled && gAlwaysUseGemini && !gUseClassicSiri && (gUseLocalAI || [gProvider isEqualToString:@"local"])) {
        showSiriAIBottomBox(@"Local AI (Offline)", @"Speak normally if online, or tap Offline Mic / Type below.");
    }
}
- (void)viewDidDisappear:(BOOL)animated {
    %orig;
    gActiveQueryId++;
    if (gSiriRecording) { gSiriRecording = NO; [gSiriRecorder stop]; gSiriRecorder = nil; }
    removeSiriAIBottomBox();
    if (gSynthesizer && gSynthesizer.isSpeaking) [gSynthesizer stopSpeakingAtBoundary:AVSpeechBoundaryImmediate];
    releaseAudioSession();
}
- (void)siriSessionDidReceiveSpeechRecognizedCommand:(id)command {
    siriAIDebugLog(@"didReceiveSpeechRecognizedCommand cmd=%@", NSStringFromClass([command class]));
    NSString *t = nil;
    if ([command respondsToSelector:@selector(af_bestTextInterpretation)]) {
        id tt = [command valueForKey:@"af_bestTextInterpretation"];
        if ([tt isKindOfClass:[NSString class]]) t = tt;
    }
    if (t.length == 0 && [command respondsToSelector:@selector(recognition)]) {
        id rec = [command valueForKey:@"recognition"];
        if ([rec respondsToSelector:@selector(phrases)]) t = extractTextFromSpeechPhrases([rec valueForKey:@"phrases"]);
    }
    siriAIDebugLog(@"didReceiveSpeechRecognizedCommand text=%@", t);
    if ([t isKindOfClass:[NSString class]] && t.length > 0) {
        loadPreferences();
        if (siriAIIsMediaQuery(t) || !(gTakeoverNativeSiri && gEnabled && gAlwaysUseGemini && !gUseClassicSiri)) {
            %orig;
        }
        dispatchAIQuery(t);
    } else {
        %orig;
    }
}
- (void)siriSessionWillStartRequestWithOptions:(id)options completion:(id)completion {
    id t = nil;
    @try { t = [options valueForKey:@"text"]; } @catch (id e) {}
    siriAIDebugLog(@"[WillStart] text=%@ options=%@", t, options);
    loadPreferences();
    if (!siriAIIsMediaQuery(gLastHandledQuery) && gTakeoverNativeSiri && gEnabled && gAlwaysUseGemini && !gUseClassicSiri &&
        gLastHandledDate && [[NSDate date] timeIntervalSinceDate:gLastHandledDate] < 20.0) {
        siriAIDebugLog(@"[takeover] blocked siriSessionWillStartRequestWithOptions");
        return;
    }
    %orig;
}
%end

%hook SASSpeechRecognized
- (void)setRecognition:(id)recognition {
    %orig;
    siriAIDebugLog(@"SASSpeechRecognized setRecognition cls=%@", NSStringFromClass([recognition class]));
    if ([self respondsToSelector:@selector(af_bestTextInterpretation)]) {
        NSString *t = [self valueForKey:@"af_bestTextInterpretation"];
        if ([t isKindOfClass:[NSString class]] && t.length > 0) dispatchAIQuery(t);
    }
    if ([recognition respondsToSelector:@selector(phrases)]) {
        NSString *t = extractTextFromSpeechPhrases([recognition valueForKey:@"phrases"]);
        if (t) dispatchAIQuery(t);
    }
}
%end

%hook SAUIAddViews
- (void)setViews:(NSArray *)views {
    siriAIDebugLog(@"SAUIAddViews setViews n=%lu enabled=%d", (unsigned long)views.count, gEnabled);
    if (gEnabled && gAlwaysUseGemini && !gUseClassicSiri && [views isKindOfClass:[NSArray class]]) {
        NSMutableArray *filtered = [NSMutableArray array];
        for (id item in views) {
            if ([item isKindOfClass:NSClassFromString(@"SAUIUserUtteranceView")] && [item respondsToSelector:@selector(text)]) {
                NSString *ut = [item valueForKey:@"text"];
                if ([ut isKindOfClass:[NSString class]] && ut.length > 0) dispatchAIQuery(ut);
            } else if ([item isKindOfClass:NSClassFromString(@"SAUIAssistantUtteranceView")]) {
                [item setValue:@"" forKey:@"text"];
                [item setValue:@"" forKey:@"speakableText"];
                [filtered addObject:item];
            } else if ([item isKindOfClass:NSClassFromString(@"SAUISayIt")]) {
                if ([item respondsToSelector:@selector(setText:)]) [item setValue:@"" forKey:@"text"];
                if ([item respondsToSelector:@selector(setSpeakableText:)]) [item setValue:@"" forKey:@"speakableText"];
                [filtered addObject:item];
            }
        }
        %orig(filtered);
        return;
    }
    %orig;
}
%end
%end

%ctor {
    siriAIDebugLog(@"ctor start");
    loadPreferences();
    siriAIDebugLog(@"ctor after loadPreferences enabled=%d", gEnabled);
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL, prefsChangedCallback, CFSTR(kPrefsChangedNotification), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL, prefsChangedCallback, CFSTR(kReloadPrefsNotification), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    %init(SiriAIHooks);
    NSArray *kw = @[@"Text", @"Request", @"Return", @"Utterance"];
    SAIDumpMethods("SRSiriViewController", kw);
    SAIDumpMethods("AFUISiriSession", kw);
    SAIDumpMethods("AFConnection", kw);
    SAIDumpMethods("SREditableTextView", kw);
    SAIHookEditableDelegates();
    SAIHookAFConnection();
    static int saiSelftestToken = 0;
    notify_register_dispatch("com.siriai.selftest", &saiSelftestToken, dispatch_get_main_queue(), ^(int t) {
        siriAIDebugLog(@"[selftest] notification received");
        SAIRunSelftest();
    });
    siriAIDebugLog(@"ctor hooks initialized");
}
