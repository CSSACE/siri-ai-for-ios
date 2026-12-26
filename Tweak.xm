#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <notify.h>

#define kPrefsSuite @"com.terenceethan33.siriai"
#define kPrefsChangedNotification "com.terenceethan33.siriai/prefsChanged"
#define kReloadPrefsNotification "com.terenceethan33.siriai/ReloadPrefs"
#define kSiriAIBoxTag 933015

@interface AFRequestInfo : NSObject
@property (nonatomic, copy) NSString *text;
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

@interface SiriUIContentPlatterView : UIView
@end

// -----------------------------------------------------------------------------
// State & Preferences
// -----------------------------------------------------------------------------

static BOOL gEnabled = YES;
static BOOL gAlwaysUseGemini = YES;
static BOOL gUseClassicSiri = NO;
static BOOL gAllowCellularData = YES;
static BOOL gSpeakResponse = YES;
static BOOL gUseLocalAI = NO;
static NSString *gProvider = @"gemini";
static NSString *gAPIKey = @"";
static NSString *gOpenAIAPIKey = @"";
static NSString *gModel = @"gemini-3.5-flash-lite";
static NSString *gChatGPTModel = @"gpt-4.1-mini";
static NSString *gLocalServerUrl = @"http://127.0.0.1:8080/v1/chat/completions";
static NSString *gLocalModel = @"gemma-3-1b-it-Q4_K_M.gguf";
static NSString *gThinkingLevel = @"low";
static NSString *gVoiceId = @"";
static NSString *gSystemPrompt = @"You are SiriAI. Answer concisely in 1 to 3 clear sentences suitable for voice playback.";

static AVSpeechSynthesizer *gSynthesizer = nil;
static NSString *gLastHandledQuery = nil;
static NSDate *gLastHandledDate = nil;
static NSUInteger gActiveQueryId = 0;
static __weak UIViewController *gActiveSiriVC = nil;

static NSString *formatStopCodeForError(NSError *error, BOOL isLocal) {
    if (!error) return isLocal ? @"SIRIAI_SERVER_ERROR_LOCAL_AI" : @"SIRIAI_SERVER_ERROR";
    if ([error.domain isEqualToString:NSURLErrorDomain]) {
        switch (error.code) {
            case NSURLErrorTimedOut:
                return isLocal ? @"SIRIAI_LOCAL_TIMEOUT" : @"SIRIAI_SERVER_ERROR";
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

    NSDictionary *geminiLibraryMap = @{
        @"gemini-4-carbon": @"gemini-4-carbon",
        @"gemini-4-neon": @"gemini-4-neon",
        @"gemini-4-hydrogen": @"gemini-4-hydrogen",
        @"gemini-3.8-flash": @"gemini-3.8-flash",
        @"gemini-3.7-flash": @"gemini-3.7-flash",
        @"gemini-3.6-flash": @"gemini-3.6-flash",
        @"gemini-3.5-flash": @"gemini-3.5-flash",
        @"gemini-3.5-flash-lite": @"gemini-3.5-flash-lite",
        @"gemini-3.1-pro": @"gemini-3.1-pro-preview",
        @"gemini-3.1-pro-preview": @"gemini-3.1-pro-preview",
        @"gemini-3.1-flash-lite": @"gemini-3.1-flash-lite-preview",
        @"gemini-3.1-flash-lite-preview": @"gemini-3.1-flash-lite-preview"
    };

    NSString *mapped = geminiLibraryMap[trimmed];
    return mapped ? mapped : trimmed;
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

    NSRegularExpression *regex = [NSRegularExpression regularExpressionWithPattern:@"^gemini-([0-9]+)(?:\\.([0-9]+))?" options:0 error:nil];
    NSTextCheckingResult *match = [regex firstMatchInString:lower options:0 range:NSMakeRange(0, lower.length)];
    if (!match) return YES;

    NSInteger major = [[lower substringWithRange:[match rangeAtIndex:1]] integerValue];
    return (major < 3);
}

static NSString *resolvedGeminiThinkingLevel(NSString *modelId, NSString *prefLevel) {
    NSString *lvl = [prefLevel lowercaseString] ?: @"low";
    BOOL isGemini4 = [[modelId lowercaseString] hasPrefix:@"gemini-4"];
    if ([lvl isEqualToString:@"off"]) {
        return isGemini4 ? @"LOW" : @"MINIMAL";
    }
    if ([lvl isEqualToString:@"medium"]) return @"MEDIUM";
    if ([lvl isEqualToString:@"high"]) return @"HIGH";
    return @"LOW";
}

static NSString *firstNonEmptyString(NSUserDefaults *prefs, NSArray<NSString *> *keys) {
    for (NSString *k in keys) {
        id v = [prefs objectForKey:k];
        if ([v isKindOfClass:[NSString class]]) {
            NSString *t = [(NSString *)v stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (t.length > 0) return t;
        }
    }
    return @"";
}

static void loadPreferences(void) {
    CFPreferencesAppSynchronize((__bridge CFStringRef)kPrefsSuite);
    NSUserDefaults *prefs = [[NSUserDefaults alloc] initWithSuiteName:kPrefsSuite];

    id enabledVal = [prefs objectForKey:@"enabled"];
    gEnabled = enabledVal ? [enabledVal boolValue] : YES;

    id alwaysVal = [prefs objectForKey:@"alwaysUseGemini"];
    if (!alwaysVal) alwaysVal = [prefs objectForKey:@"alwaysAskGemini"];
    gAlwaysUseGemini = alwaysVal ? [alwaysVal boolValue] : YES;

    id classicVal = [prefs objectForKey:@"useClassicSiri"];
    gUseClassicSiri = classicVal ? [classicVal boolValue] : NO;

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

    NSString *model = firstNonEmptyString(prefs, @[@"model", @"geminiModel"]);
    gModel = normalizeModelId(model);

    NSString *gptModel = firstNonEmptyString(prefs, @[@"chatgptModel", @"openaiModel"]);
    gChatGPTModel = (gptModel.length > 0) ? gptModel : @"gpt-4.1-mini";

    NSString *localUrl = firstNonEmptyString(prefs, @[@"localServerUrl", @"localURL"]);
    gLocalServerUrl = normalizeLocalURL(localUrl);

    NSString *lModel = firstNonEmptyString(prefs, @[@"localModel"]);
    gLocalModel = (lModel.length > 0) ? lModel : @"gemma-3-1b-it-Q4_K_M.gguf";

    NSString *think = firstNonEmptyString(prefs, @[@"thinkingLevel", @"geminiThinking"]);
    gThinkingLevel = (think.length > 0) ? think : @"low";

    gVoiceId = firstNonEmptyString(prefs, @[@"voiceId"]);

    NSString *sysPrompt = firstNonEmptyString(prefs, @[@"systemPrompt"]);
    if (sysPrompt.length > 0) {
        gSystemPrompt = sysPrompt;
    }
}

static void prefsChangedCallback(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    loadPreferences();
}

// -----------------------------------------------------------------------------
// Speech (releases audio session safely so Hey Siri stays working)
// -----------------------------------------------------------------------------

static void releaseAudioSession(void) {
    AVAudioSession *session = [AVAudioSession sharedInstance];
    [session setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:nil];
}

static void speakTextIfEnabled(NSString *text) {
    if (!gSpeakResponse || text.length == 0) return;

    dispatch_async(dispatch_get_main_queue(), ^{
        if (!gSynthesizer) {
            gSynthesizer = [[AVSpeechSynthesizer alloc] init];
        }
        if (gSynthesizer.isSpeaking) {
            [gSynthesizer stopSpeakingAtBoundary:AVSpeechBoundaryImmediate];
        }
        AVAudioSession *session = [AVAudioSession sharedInstance];
        [session setCategory:AVAudioSessionCategoryPlayback withOptions:AVAudioSessionCategoryOptionDuckOthers error:nil];
        [session setActive:YES error:nil];

        AVSpeechUtterance *utterance = [AVSpeechUtterance speechUtteranceWithString:text];
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate;

        if ([gVoiceId isEqualToString:@"preset:voice1"]) {
            utterance.pitchMultiplier = 1.15;
            utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 1.03;
        } else if ([gVoiceId isEqualToString:@"preset:voice2"]) {
            utterance.pitchMultiplier = 0.85;
            utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 0.96;
        } else if ([gVoiceId isEqualToString:@"preset:voice3"]) {
            utterance.pitchMultiplier = 1.0;
            utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 1.12;
        } else if (gVoiceId.length > 0) {
            AVSpeechSynthesisVoice *customVoice = [AVSpeechSynthesisVoice voiceWithIdentifier:gVoiceId];
            if (customVoice) {
                utterance.voice = customVoice;
            }
        }

        [gSynthesizer speakUtterance:utterance];
    });
}

// -----------------------------------------------------------------------------
// Single Frosted Bottom Box UI
// -----------------------------------------------------------------------------

static UIView *findHostViewForSiriBox(void) {
    if (gActiveSiriVC && gActiveSiriVC.view.window) {
        return gActiveSiriVC.view;
    }
    UIWindow *bestWindow = nil;
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            for (UIWindow *window in ((UIWindowScene *)scene).windows) {
                if (!window.hidden && window.alpha > 0.0) {
                    if (!bestWindow || window.windowLevel >= bestWindow.windowLevel) {
                        bestWindow = window;
                    }
                }
            }
        }
    }
    return bestWindow;
}

static void removeSiriAIBottomBox(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gActiveSiriVC && gActiveSiriVC.view) {
            [[gActiveSiriVC.view viewWithTag:kSiriAIBoxTag] removeFromSuperview];
        }
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]]) {
                for (UIWindow *window in ((UIWindowScene *)scene).windows) {
                    [[window viewWithTag:kSiriAIBoxTag] removeFromSuperview];
                }
            }
        }
    });
}

static void showSiriAIBottomBox(NSString *queryText, NSString *replyText) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIView *hostView = findHostViewForSiriBox();
        if (!hostView) return;

        [[hostView viewWithTag:kSiriAIBoxTag] removeFromSuperview];

        UIBlurEffect *blur = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterial];
        UIVisualEffectView *box = [[UIVisualEffectView alloc] initWithEffect:blur];
        box.tag = kSiriAIBoxTag;
        box.translatesAutoresizingMaskIntoConstraints = NO;
        box.layer.cornerRadius = 22.0;
        box.layer.masksToBounds = YES;
        box.alpha = 0.0;

        UIStackView *stack = [[UIStackView alloc] init];
        stack.axis = UILayoutConstraintAxisVertical;
        stack.spacing = 6.0;
        stack.translatesAutoresizingMaskIntoConstraints = NO;

        if (queryText.length > 0) {
            UILabel *queryLabel = [[UILabel alloc] init];
            queryLabel.text = queryText;
            queryLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightMedium];
            queryLabel.textColor = [UIColor systemBlueColor];
            queryLabel.numberOfLines = 2;
            [stack addArrangedSubview:queryLabel];
        }

        UIScrollView *scrollView = [[UIScrollView alloc] init];
        scrollView.translatesAutoresizingMaskIntoConstraints = NO;
        scrollView.showsVerticalScrollIndicator = YES;

        UILabel *replyLabel = [[UILabel alloc] init];
        replyLabel.translatesAutoresizingMaskIntoConstraints = NO;
        replyLabel.text = replyText;
        replyLabel.font = [UIFont systemFontOfSize:16.0 weight:UIFontWeightSemibold];
        replyLabel.textColor = [UIColor labelColor];
        replyLabel.numberOfLines = 0;

        [scrollView addSubview:replyLabel];
        [NSLayoutConstraint activateConstraints:@[
            [replyLabel.topAnchor constraintEqualToAnchor:scrollView.contentLayoutGuide.topAnchor],
            [replyLabel.bottomAnchor constraintEqualToAnchor:scrollView.contentLayoutGuide.bottomAnchor],
            [replyLabel.leadingAnchor constraintEqualToAnchor:scrollView.contentLayoutGuide.leadingAnchor],
            [replyLabel.trailingAnchor constraintEqualToAnchor:scrollView.contentLayoutGuide.trailingAnchor],
            [replyLabel.widthAnchor constraintEqualToAnchor:scrollView.frameLayoutGuide.widthAnchor]
        ]];

        NSLayoutConstraint *heightConstraint = [scrollView.heightAnchor constraintEqualToAnchor:replyLabel.heightAnchor];
        heightConstraint.priority = UILayoutPriorityDefaultHigh;
        NSLayoutConstraint *maxHeightConstraint = [scrollView.heightAnchor constraintLessThanOrEqualToConstant:220.0];
        [NSLayoutConstraint activateConstraints:@[heightConstraint, maxHeightConstraint]];

        [stack addArrangedSubview:scrollView];

        [box.contentView addSubview:stack];
        [NSLayoutConstraint activateConstraints:@[
            [stack.topAnchor constraintEqualToAnchor:box.contentView.topAnchor constant:14.0],
            [stack.bottomAnchor constraintEqualToAnchor:box.contentView.bottomAnchor constant:-14.0],
            [stack.leadingAnchor constraintEqualToAnchor:box.contentView.leadingAnchor constant:16.0],
            [stack.trailingAnchor constraintEqualToAnchor:box.contentView.trailingAnchor constant:-16.0]
        ]];

        [hostView addSubview:box];
        [hostView bringSubviewToFront:box];
        [NSLayoutConstraint activateConstraints:@[
            [box.leadingAnchor constraintEqualToAnchor:hostView.leadingAnchor constant:16.0],
            [box.trailingAnchor constraintEqualToAnchor:hostView.trailingAnchor constant:-16.0],
            [box.bottomAnchor constraintEqualToAnchor:hostView.safeAreaLayoutGuide.bottomAnchor constant:-96.0]
        ]];

        [UIView animateWithDuration:0.22 animations:^{
            box.alpha = 1.0;
        }];
    });
}

// -----------------------------------------------------------------------------
// AI Clients (Gemini, ChatGPT, Local AI with SIRIAI_* Stop Codes)
// -----------------------------------------------------------------------------

static void queryGeminiWithPrompt(NSString *prompt, void (^completion)(NSString * _Nullable reply, NSError * _Nullable error)) {
    if (isModelBlocked(gModel)) {
        if (completion) {
            completion([NSString stringWithFormat:@"SIRIAI_BAD_MODEL — Blocked model: %@. Select Gemini 3.x or 4.x in Settings → SiriAI.", gModel], nil);
        }
        return;
    }

    if (gAPIKey.length == 0) {
        if (completion) {
            completion(@"SIRIAI_NO_API_KEY — Please paste your Gemini API key in Settings → SiriAI.", nil);
        }
        return;
    }

    NSString *urlString = [NSString stringWithFormat:@"https://generativelanguage.googleapis.com/v1beta/models/%@:generateContent", gModel];
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) {
        if (completion) completion(@"SIRIAI_BAD_MODEL — Invalid Gemini model name in Settings.", nil);
        return;
    }

    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.HTTPMethod = @"POST";
    request.timeoutInterval = 90.0;
    request.allowsCellularAccess = gAllowCellularData;
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [request setValue:gAPIKey forHTTPHeaderField:@"x-goog-api-key"];

    NSString *thinkLevel = resolvedGeminiThinkingLevel(gModel, gThinkingLevel);
    NSDictionary *body = @{
        @"systemInstruction": @{
            @"parts": @[@{ @"text": gSystemPrompt }]
        },
        @"generationConfig": @{
            @"thinkingConfig": @{
                @"thinkingLevel": thinkLevel
            }
        },
        @"contents": @[
            @{
                @"role": @"user",
                @"parts": @[@{ @"text": prompt ?: @"" }]
            }
        ]
    };

    NSError *jsonError = nil;
    NSData *bodyData = [NSJSONSerialization dataWithJSONObject:body options:0 error:&jsonError];
    if (jsonError || !bodyData) {
        if (completion) completion(@"SIRIAI_SERVER_ERROR — Could not build Gemini request.", jsonError);
        return;
    }
    request.HTTPBody = bodyData;

    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (error) {
            NSString *code = formatStopCodeForError(error, NO);
            if (completion) completion([NSString stringWithFormat:@"%@ — %@", code, error.localizedDescription], error);
            return;
        }

        NSHTTPURLResponse *httpResp = [response isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)response : nil;
        NSError *parseError = nil;
        NSDictionary *json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:&parseError] : nil;
        if (parseError || ![json isKindOfClass:[NSDictionary class]]) {
            NSString *code = formatStopCodeForHTTP(httpResp.statusCode, NO);
            if (completion) completion([NSString stringWithFormat:@"%@ — HTTP %ld unreadable response.", code, (long)httpResp.statusCode], parseError);
            return;
        }

        NSDictionary *apiError = json[@"error"];
        if ([apiError isKindOfClass:[NSDictionary class]]) {
            NSString *msg = apiError[@"message"] ?: @"Unknown API error";
            NSString *code = formatStopCodeForHTTP(httpResp.statusCode, NO);
            if (completion) completion([NSString stringWithFormat:@"%@ — %@ (HTTP %ld)", code, msg, (long)httpResp.statusCode], nil);
            return;
        }

        NSArray *candidates = json[@"candidates"];
        NSDictionary *firstCandidate = [candidates firstObject];
        NSDictionary *content = firstCandidate[@"content"];
        NSArray *parts = content[@"parts"];
        NSMutableString *fullText = [NSMutableString string];
        for (NSDictionary *part in parts) {
            NSString *t = part[@"text"];
            if ([t isKindOfClass:[NSString class]]) {
                [fullText appendString:t];
            }
        }

        NSString *result = [fullText stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (result.length == 0) result = @"SIRIAI_SERVER_ERROR — Gemini returned an empty response.";
        if (completion) completion(result, nil);
    }];
    [task resume];
}

static void queryOpenAICompatible(NSURL *url, NSString *apiKey, NSString *model, NSString *prompt, NSString *label, BOOL isLocal, void (^completion)(NSString * _Nullable reply, NSError * _Nullable error)) {
    if (!url) {
        NSString *code = isLocal ? @"SIRIAI_LOCAL_BAD_URL" : @"SIRIAI_BAD_MODEL";
        if (completion) completion([NSString stringWithFormat:@"%@ — Invalid %@ server URL.", code, label], nil);
        return;
    }

    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.HTTPMethod = @"POST";
    request.timeoutInterval = isLocal ? 120.0 : 90.0;
    request.allowsCellularAccess = isLocal ? YES : gAllowCellularData;
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    if (apiKey.length > 0) {
        [request setValue:[NSString stringWithFormat:@"Bearer %@", apiKey] forHTTPHeaderField:@"Authorization"];
    }

    NSDictionary *body = nil;
    if (isLocal) {
        // No "system" role for Gemma 3 compatibility + lower max_tokens for A10 speed
        body = @{
            @"model": model ?: @"local-model",
            @"max_tokens": @80,
            @"messages": @[
                @{ @"role": @"user", @"content": prompt ?: @"" }
            ]
        };
    } else {
        body = @{
            @"model": model ?: @"gpt-4.1-mini",
            @"messages": @[
                @{ @"role": @"system", @"content": gSystemPrompt },
                @{ @"role": @"user", @"content": prompt ?: @"" }
            ]
        };
    }

    NSError *jsonError = nil;
    NSData *bodyData = [NSJSONSerialization dataWithJSONObject:body options:0 error:&jsonError];
    if (jsonError || !bodyData) {
        NSString *code = isLocal ? @"SIRIAI_SERVER_ERROR_LOCAL_AI" : @"SIRIAI_SERVER_ERROR";
        if (completion) completion([NSString stringWithFormat:@"%@ — Could not build %@ request.", code, label], jsonError);
        return;
    }
    request.HTTPBody = bodyData;

    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (error) {
            NSString *code = formatStopCodeForError(error, isLocal);
            NSString *hint = isLocal ? @" Tap Start Local Server and wait 5–10s." : @"";
            if (completion) completion([NSString stringWithFormat:@"%@ — %@%@", code, error.localizedDescription, hint], error);
            return;
        }

        NSHTTPURLResponse *httpResp = [response isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)response : nil;
        NSError *parseError = nil;
        NSDictionary *json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:&parseError] : nil;
        if (parseError || ![json isKindOfClass:[NSDictionary class]]) {
            NSString *code = isLocal ? @"SIRIAI_LOCAL_BAD_JSON" : formatStopCodeForHTTP(httpResp.statusCode, NO);
            NSString *raw = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"";
            if (completion) completion([NSString stringWithFormat:@"%@ — HTTP %ld: %@", code, (long)httpResp.statusCode, raw.length > 0 ? raw : @"Unreadable response."], parseError);
            return;
        }

        NSDictionary *apiError = json[@"error"];
        if ([apiError isKindOfClass:[NSDictionary class]]) {
            NSString *msg = apiError[@"message"] ?: @"Unknown API error";
            NSString *code = formatStopCodeForHTTP(httpResp.statusCode, isLocal);
            if (completion) completion([NSString stringWithFormat:@"%@ — %@ (HTTP %ld)", code, msg, (long)httpResp.statusCode], nil);
            return;
        }

        NSArray *choices = json[@"choices"];
        NSDictionary *firstChoice = [choices firstObject];
        NSDictionary *message = firstChoice[@"message"];
        NSString *content = message[@"content"];
        NSString *result = [content isKindOfClass:[NSString class]]
            ? [content stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]
            : @"";
        if (result.length == 0) {
            NSString *code = isLocal ? @"SIRIAI_LOCAL_EMPTY_REPLY" : @"SIRIAI_SERVER_ERROR";
            result = [NSString stringWithFormat:@"%@ — %@ HTTP %ld returned an empty response.", code, label, (long)httpResp.statusCode];
        }
        if (completion) completion(result, nil);
    }];
    [task resume];
}

static void queryAIWithPrompt(NSString *prompt, void (^completion)(NSString * _Nullable reply, NSError * _Nullable error)) {
    loadPreferences();

    if (gUseLocalAI || [gProvider isEqualToString:@"local"]) {
        NSString *urlStr = normalizeLocalURL(gLocalServerUrl);
        queryOpenAICompatible([NSURL URLWithString:urlStr], @"", gLocalModel, prompt, @"Local AI (beta)", YES, completion);
        return;
    }

    if ([gProvider isEqualToString:@"chatgpt"]) {
        if (gOpenAIAPIKey.length == 0) {
            if (completion) completion(@"SIRIAI_NO_API_KEY — Please paste your paid OpenAI API key in Settings → SiriAI.", nil);
            return;
        }
        queryOpenAICompatible([NSURL URLWithString:@"https://api.openai.com/v1/chat/completions"], gOpenAIAPIKey, gChatGPTModel, prompt, @"ChatGPT (beta)", NO, completion);
        return;
    }

    queryGeminiWithPrompt(prompt, completion);
}

static BOOL shouldHandleQuery(NSString *query) {
    loadPreferences();
    if (!gEnabled || !gAlwaysUseGemini || gUseClassicSiri) return NO;
    if (!query || query.length == 0) return NO;

    if (gLastHandledQuery && [gLastHandledQuery isEqualToString:query] && gLastHandledDate) {
        if ([[NSDate date] timeIntervalSinceDate:gLastHandledDate] < 3.0) {
            return NO;
        }
    }
    gLastHandledQuery = [query copy];
    gLastHandledDate = [NSDate date];
    return YES;
}

static void dispatchAIQuery(NSString *query) {
    if (!shouldHandleQuery(query)) return;

    removeSiriAIBottomBox();
    gActiveQueryId++;
    NSUInteger queryId = gActiveQueryId;

    queryAIWithPrompt(query, ^(NSString *reply, NSError *error) {
        if (queryId != gActiveQueryId || !reply) return;
        speakTextIfEnabled(reply);
        showSiriAIBottomBox(query, reply);
    });
}

static NSString *extractTextFromSpeechPhrases(NSArray *phrases) {
    if (![phrases isKindOfClass:[NSArray class]] || phrases.count == 0) return nil;
    NSMutableArray *parts = [NSMutableArray array];
    for (id phrase in phrases) {
        id best = nil;
        if ([phrase respondsToSelector:@selector(bestInterpretation)]) {
            best = [phrase valueForKey:@"bestInterpretation"];
        } else if ([phrase respondsToSelector:@selector(interpretations)]) {
            NSArray *interps = [phrase valueForKey:@"interpretations"];
            best = [interps firstObject];
        }
        if ([best respondsToSelector:@selector(text)]) {
            NSString *t = [best valueForKey:@"text"];
            if ([t isKindOfClass:[NSString class]] && t.length > 0) {
                [parts addObject:t];
                continue;
            }
        }
        if ([best respondsToSelector:@selector(tokens)]) {
            NSArray *tokens = [best valueForKey:@"tokens"];
            NSMutableArray *tokenStrings = [NSMutableArray array];
            for (id tok in tokens) {
                if ([tok respondsToSelector:@selector(text)]) {
                    NSString *tt = [tok valueForKey:@"text"];
                    if ([tt isKindOfClass:[NSString class]] && tt.length > 0) {
                        [tokenStrings addObject:tt];
                    }
                }
            }
            if (tokenStrings.count > 0) {
                [parts addObject:[tokenStrings componentsJoinedByString:@" "]];
            }
        }
    }
    NSString *joined = [[parts componentsJoinedByString:@" "] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return joined.length > 0 ? joined : nil;
}

// -----------------------------------------------------------------------------
// Siri Hooks (iOS 15.0 - 16.x Compact & Classic Siri)
// -----------------------------------------------------------------------------

%group SiriAIHooks

%hook AFUISiriCompactViewController

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    gActiveSiriVC = self;
}

- (void)viewWillDisappear:(BOOL)animated {
    %orig;
    gActiveQueryId++;
    removeSiriAIBottomBox();
    if (gSynthesizer && gSynthesizer.isSpeaking) {
        [gSynthesizer stopSpeakingAtBoundary:AVSpeechBoundaryImmediate];
    }
    releaseAudioSession();
}

- (void)siriSession:(id)session didRecognizeSpeechPhrases:(NSArray *)phrases correctionIdentifier:(id)identifier {
    %orig;
    NSString *text = extractTextFromSpeechPhrases(phrases);
    if (text) dispatchAIQuery(text);
}

%end

%hook AFUISiriViewController

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    gActiveSiriVC = self;
}

- (void)viewWillDisappear:(BOOL)animated {
    %orig;
    gActiveQueryId++;
    removeSiriAIBottomBox();
    if (gSynthesizer && gSynthesizer.isSpeaking) {
        [gSynthesizer stopSpeakingAtBoundary:AVSpeechBoundaryImmediate];
    }
    releaseAudioSession();
}

- (void)siriSession:(id)session didRecognizeSpeechPhrases:(NSArray *)phrases correctionIdentifier:(id)identifier {
    %orig;
    NSString *text = extractTextFromSpeechPhrases(phrases);
    if (text) dispatchAIQuery(text);
}

%end

%hook AFUISiriSession

- (void)speechRecognized:(id)speech {
    %orig;
    if ([speech respondsToSelector:@selector(phrases)]) {
        NSArray *phrases = [speech valueForKey:@"phrases"];
        NSString *text = extractTextFromSpeechPhrases(phrases);
        if (text) dispatchAIQuery(text);
    }
}

%end

%hook AFRequestInfo

- (void)setText:(NSString *)text {
    %orig;
    dispatchAIQuery(text);
}

%end

%hook SAUIUserUtteranceView

- (void)setText:(NSString *)text {
    %orig;
    dispatchAIQuery(text);
}

%end

%hook SAUIAssistantUtteranceView

- (void)setText:(NSString *)text {
    if (gEnabled && gAlwaysUseGemini && !gUseClassicSiri) {
        %orig(@"");
        return;
    }
    %orig;
}

- (void)setSpeakableText:(NSString *)speakableText {
    if (gEnabled && gAlwaysUseGemini && !gUseClassicSiri) {
        %orig(@"");
        return;
    }
    %orig;
}

%end

%hook SAUIAddViews

- (void)setViews:(NSArray *)views {
    if (gEnabled && gAlwaysUseGemini && !gUseClassicSiri && [views isKindOfClass:[NSArray class]]) {
        NSMutableArray *filtered = [NSMutableArray array];
        for (id item in views) {
            if ([item isKindOfClass:NSClassFromString(@"SAUIUserUtteranceView")]) {
                if ([item respondsToSelector:@selector(text)]) {
                    NSString *userText = [item valueForKey:@"text"];
                    if ([userText isKindOfClass:[NSString class]] && userText.length > 0) {
                        dispatchAIQuery(userText);
                    }
                }
            } else if ([item isKindOfClass:NSClassFromString(@"SAUIAssistantUtteranceView")]) {
                [item setValue:@"" forKey:@"text"];
                [item setValue:@"" forKey:@"speakableText"];
                [filtered addObject:item];
            }
        }
        %orig(filtered);
        return;
    }
    %orig;
}

%end

%hook SiriSharedUICompactConversationView

- (void)layoutSubviews {
    %orig;
    if (gEnabled && gAlwaysUseGemini && !gUseClassicSiri) {
        self.hidden = YES;
    }
}

%end

%hook SiriSharedUICompactAdditionalContentView

- (void)layoutSubviews {
    %orig;
    if (gEnabled && gAlwaysUseGemini && !gUseClassicSiri) {
        self.hidden = YES;
    }
}

%end

%hook SiriSharedUICompactUserUtteranceView

- (void)layoutSubviews {
    %orig;
    if (gEnabled && gAlwaysUseGemini && !gUseClassicSiri) {
        self.hidden = YES;
    }
}

%end

%hook SiriUIContentPlatterView

- (void)layoutSubviews {
    %orig;
    if (gEnabled && gAlwaysUseGemini && !gUseClassicSiri) {
        self.hidden = YES;
    }
}

%end

%end

%ctor {
    loadPreferences();
    CFNotificationCenterAddObserver(
        CFNotificationCenterGetDarwinNotifyCenter(),
        NULL,
        prefsChangedCallback,
        CFSTR(kPrefsChangedNotification),
        NULL,
        CFNotificationSuspensionBehaviorDeliverImmediately
    );
    CFNotificationCenterAddObserver(
        CFNotificationCenterGetDarwinNotifyCenter(),
        NULL,
        prefsChangedCallback,
        CFSTR(kReloadPrefsNotification),
        NULL,
        CFNotificationSuspensionBehaviorDeliverImmediately
    );
    %init(SiriAIHooks);
}
