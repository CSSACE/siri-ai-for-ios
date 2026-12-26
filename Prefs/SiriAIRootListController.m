#import "SiriAIRootListController.h"
#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <spawn.h>
#import <notify.h>

extern char **environ;

#define kPrefsSuite @"com.terenceethan33.siriai"
#define kPrefsChangedNotification "com.terenceethan33.siriai/prefsChanged"
#define kModelsDir @"/var/mobile/Library/Application Support/SiriAI/models"
#define kLlamaPath @"/usr/bin/siriai-llama-server"
#define kWhisperPath @"/usr/bin/siriai-whisper-cli"

// -----------------------------------------------------------------------------
// Helpers & Stop Codes
// -----------------------------------------------------------------------------

static NSString *siriAIStopCodeForError(NSError *error, BOOL isLocal) {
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

static NSString *siriAIStopCodeForHTTP(NSInteger statusCode, BOOL isLocal) {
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

static NSString *siriAINormalizeLocalURL(NSString *rawUrl) {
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

static void siriAIRunCmd(const char *path, char *const argv[]) {
    pid_t pid;
    if (posix_spawn(&pid, path, NULL, NULL, argv, environ) == 0) {
        int status = 0;
        waitpid(pid, &status, 0);
    }
}

static NSString *siriAIFormatBytes(unsigned long long bytes) {
    return [NSByteCountFormatter stringFromByteCount:(long long)bytes countStyle:NSByteCountFormatterCountStyleFile];
}

// -----------------------------------------------------------------------------
// Info Text View Controller (Tips & Stop Codes)
// -----------------------------------------------------------------------------

@interface SiriAIInfoViewController : UIViewController
@property (nonatomic, copy) NSString *pageTitle;
@property (nonatomic, copy) NSString *bodyText;
@end

@implementation SiriAIInfoViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = self.pageTitle;
    self.view.backgroundColor = [UIColor systemBackgroundColor];

    UITextView *textView = [[UITextView alloc] initWithFrame:CGRectZero];
    textView.translatesAutoresizingMaskIntoConstraints = NO;
    textView.editable = NO;
    textView.selectable = YES;
    textView.font = [UIFont systemFontOfSize:15.0];
    textView.textColor = [UIColor labelColor];
    textView.text = self.bodyText;
    textView.textContainerInset = UIEdgeInsetsMake(16, 16, 24, 16);

    [self.view addSubview:textView];
    [NSLayoutConstraint activateConstraints:@[
        [textView.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [textView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [textView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [textView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor]
    ]];
}

@end

// -----------------------------------------------------------------------------
// Files Installed Controller (Engines + Swipe-to-Delete Models)
// -----------------------------------------------------------------------------

@interface SiriAIFilesViewController : UITableViewController
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *engines;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *models;
@end

@implementation SiriAIFilesViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Files Installed";
    [self reloadFiles];
}

- (void)reloadFiles {
    NSFileManager *fm = [NSFileManager defaultManager];
    self.engines = [NSMutableArray array];
    self.models = [NSMutableArray array];

    NSArray *engineEntries = @[
        @{ @"name": @"siriai-llama-server", @"path": kLlamaPath },
        @{ @"name": @"siriai-whisper-cli", @"path": kWhisperPath }
    ];
    for (NSDictionary *entry in engineEntries) {
        NSString *p = entry[@"path"];
        BOOL exists = [fm fileExistsAtPath:p];
        NSString *sizeStr = @"Not installed";
        if (exists) {
            NSDictionary *attrs = [fm attributesOfItemAtPath:p error:nil];
            unsigned long long size = [attrs fileSize];
            sizeStr = siriAIFormatBytes(size);
        }
        [self.engines addObject:@{ @"name": entry[@"name"], @"detail": sizeStr, @"path": p }];
    }

    NSArray *files = [fm contentsOfDirectoryAtPath:kModelsDir error:nil];
    for (NSString *file in files) {
        if ([file hasPrefix:@"."]) continue;
        NSString *fullPath = [kModelsDir stringByAppendingPathComponent:file];
        BOOL isDir = NO;
        if ([fm fileExistsAtPath:fullPath isDirectory:&isDir] && !isDir) {
            NSDictionary *attrs = [fm attributesOfItemAtPath:fullPath error:nil];
            unsigned long long size = [attrs fileSize];
            [self.models addObject:@{ @"name": file, @"detail": siriAIFormatBytes(size), @"path": fullPath }];
        }
    }
    [self.tableView reloadData];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 2;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return section == 0 ? @"Bundled Engines" : @"Downloaded Models (Swipe to Delete)";
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return self.engines.count;
    return self.models.count > 0 ? self.models.count : 1;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"FileCell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:@"FileCell"];
    }
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    if (indexPath.section == 0) {
        NSDictionary *item = self.engines[indexPath.row];
        cell.textLabel.text = item[@"name"];
        cell.detailTextLabel.text = item[@"detail"];
        cell.textLabel.textColor = [UIColor labelColor];
    } else if (self.models.count == 0) {
        cell.textLabel.text = @"No models downloaded yet";
        cell.detailTextLabel.text = @"";
        cell.textLabel.textColor = [UIColor secondaryLabelColor];
    } else {
        NSDictionary *item = self.models[indexPath.row];
        cell.textLabel.text = item[@"name"];
        cell.detailTextLabel.text = item[@"detail"];
        cell.textLabel.textColor = [UIColor labelColor];
    }
    return cell;
}

- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath {
    return (indexPath.section == 1 && self.models.count > 0);
}

- (void)tableView:(UITableView *)tableView commitEditingStyle:(UITableViewCellEditingStyle)editingStyle forRowAtIndexPath:(NSIndexPath *)indexPath {
    if (editingStyle == UITableViewCellEditingStyleDelete && indexPath.section == 1 && indexPath.row < self.models.count) {
        NSString *path = self.models[indexPath.row][@"path"];
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
        [self reloadFiles];
    }
}

@end

// -----------------------------------------------------------------------------
// Orb + Chat View Controller (with SIRIAI_* Stop Codes)
// -----------------------------------------------------------------------------

@interface SiriAIChatViewController : UIViewController <UITextFieldDelegate>
@property (nonatomic, strong) UILabel *replyLabel;
@property (nonatomic, strong) UITextField *inputField;
@property (nonatomic, strong) UIView *orbView;
@property (nonatomic, strong) UIButton *sendButton;
@end

@implementation SiriAIChatViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"SiriAI";
    self.view.backgroundColor = [UIColor clearColor];

    UIBlurEffect *blur = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterial];
    UIVisualEffectView *bg = [[UIVisualEffectView alloc] initWithEffect:blur];
    bg.frame = self.view.bounds;
    bg.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:bg];

    self.orbView = [[UIView alloc] initWithFrame:CGRectZero];
    self.orbView.translatesAutoresizingMaskIntoConstraints = NO;
    self.orbView.layer.cornerRadius = 45.0;
    self.orbView.backgroundColor = [UIColor systemIndigoColor];
    [self.view addSubview:self.orbView];

    [UIView animateWithDuration:1.2 delay:0 options:UIViewAnimationOptionRepeat | UIViewAnimationOptionAutoreverse | UIViewAnimationOptionAllowUserInteraction animations:^{
        self.orbView.transform = CGAffineTransformMakeScale(1.12, 1.12);
        self.orbView.alpha = 0.8;
    } completion:nil];

    UIScrollView *scroll = [[UIScrollView alloc] initWithFrame:CGRectZero];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.layer.cornerRadius = 18.0;
    scroll.backgroundColor = [[UIColor secondarySystemBackgroundColor] colorWithAlphaComponent:0.65];
    [self.view addSubview:scroll];

    self.replyLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.replyLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.replyLabel.numberOfLines = 0;
    self.replyLabel.font = [UIFont systemFontOfSize:16.0 weight:UIFontWeightMedium];
    self.replyLabel.textColor = [UIColor labelColor];
    self.replyLabel.text = @"Ask SiriAI anything...";
    [scroll addSubview:self.replyLabel];

    self.inputField = [[UITextField alloc] initWithFrame:CGRectZero];
    self.inputField.translatesAutoresizingMaskIntoConstraints = NO;
    self.inputField.placeholder = @"Message SiriAI...";
    self.inputField.borderStyle = UITextBorderStyleRoundedRect;
    self.inputField.returnKeyType = UIReturnKeySend;
    self.inputField.delegate = self;
    [self.view addSubview:self.inputField];

    self.sendButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.sendButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.sendButton setTitle:@"Send" forState:UIControlStateNormal];
    self.sendButton.titleLabel.font = [UIFont boldSystemFontOfSize:16.0];
    [self.sendButton addTarget:self action:@selector(sendTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.sendButton];

    [NSLayoutConstraint activateConstraints:@[
        [self.orbView.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:28.0],
        [self.orbView.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [self.orbView.widthAnchor constraintEqualToConstant:90.0],
        [self.orbView.heightAnchor constraintEqualToConstant:90.0],

        [scroll.topAnchor constraintEqualToAnchor:self.orbView.bottomAnchor constant:24.0],
        [scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:16.0],
        [scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-16.0],
        [scroll.bottomAnchor constraintEqualToAnchor:self.inputField.topAnchor constant:-16.0],

        [self.replyLabel.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:14.0],
        [self.replyLabel.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-14.0],
        [self.replyLabel.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor constant:14.0],
        [self.replyLabel.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor constant:-14.0],
        [self.replyLabel.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor constant:-28.0],

        [self.inputField.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:16.0],
        [self.inputField.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-16.0],
        [self.inputField.heightAnchor constraintEqualToConstant:40.0],

        [self.sendButton.leadingAnchor constraintEqualToAnchor:self.inputField.trailingAnchor constant:10.0],
        [self.sendButton.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-16.0],
        [self.sendButton.centerYAnchor constraintEqualToAnchor:self.inputField.centerYAnchor],
        [self.sendButton.widthAnchor constraintEqualToConstant:52.0]
    ]];
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [self sendTapped];
    return YES;
}

- (void)sendTapped {
    NSString *prompt = [self.inputField.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (prompt.length == 0) return;
    self.inputField.text = @"";
    [self.inputField resignFirstResponder];
    self.replyLabel.text = @"Thinking...";

    CFPreferencesAppSynchronize((__bridge CFStringRef)kPrefsSuite);
    NSUserDefaults *prefs = [[NSUserDefaults alloc] initWithSuiteName:kPrefsSuite];

    id cellularVal = [prefs objectForKey:@"allowCellularData"];
    BOOL allowCellular = cellularVal ? [cellularVal boolValue] : YES;

    BOOL useLocalAI = [prefs boolForKey:@"useLocalAI"];
    NSString *provider = [[prefs stringForKey:@"provider"] lowercaseString] ?: @"gemini";
    if ([provider isEqualToString:@"openai"]) provider = @"chatgpt";

    NSString *sysPrompt = [prefs stringForKey:@"systemPrompt"];
    if (sysPrompt.length == 0) sysPrompt = @"You are SiriAI. Answer concisely.";

    BOOL isLocal = (useLocalAI || [provider isEqualToString:@"local"]);
    NSMutableURLRequest *request = nil;

    if (isLocal) {
        NSString *urlStr = siriAINormalizeLocalURL([prefs stringForKey:@"localServerUrl"]);
        NSURL *url = [NSURL URLWithString:urlStr];
        if (!url) {
            self.replyLabel.text = @"SIRIAI_LOCAL_BAD_URL — Invalid Local Server URL.";
            return;
        }
        request = [NSMutableURLRequest requestWithURL:url];
        request.HTTPMethod = @"POST";
        request.timeoutInterval = 120.0;
        request.allowsCellularAccess = YES;
        [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];

        NSDictionary *body = @{
            @"model": [prefs stringForKey:@"localModel"] ?: @"local-model",
            @"max_tokens": @80,
            @"messages": @[ @{ @"role": @"user", @"content": prompt } ]
        };
        request.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    } else if ([provider isEqualToString:@"chatgpt"]) {
        NSString *apiKey = [[prefs stringForKey:@"openaiApiKey"] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"";
        if (apiKey.length == 0) {
            self.replyLabel.text = @"SIRIAI_NO_API_KEY — Please paste your paid OpenAI API key in Settings → SiriAI.";
            return;
        }
        NSString *model = [prefs stringForKey:@"chatgptModel"] ?: @"gpt-4.1-mini";
        request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://api.openai.com/v1/chat/completions"]];
        request.HTTPMethod = @"POST";
        request.timeoutInterval = 90.0;
        request.allowsCellularAccess = allowCellular;
        [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        [request setValue:[NSString stringWithFormat:@"Bearer %@", apiKey] forHTTPHeaderField:@"Authorization"];

        NSDictionary *body = @{
            @"model": model,
            @"messages": @[
                @{ @"role": @"system", @"content": sysPrompt },
                @{ @"role": @"user", @"content": prompt }
            ]
        };
        request.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    } else {
        NSString *apiKey = [[prefs stringForKey:@"apiKey"] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"";
        if (apiKey.length == 0) {
            self.replyLabel.text = @"SIRIAI_NO_API_KEY — Please paste your Gemini API key in Settings → SiriAI.";
            return;
        }
        NSString *model = [prefs stringForKey:@"model"] ?: @"gemini-3.5-flash-lite";
        NSString *think = [[prefs stringForKey:@"thinkingLevel"] lowercaseString] ?: @"low";
        BOOL isG4 = [[model lowercaseString] hasPrefix:@"gemini-4"];
        NSString *thinkLevel = [think isEqualToString:@"off"] ? (isG4 ? @"LOW" : @"MINIMAL") :
                               [think isEqualToString:@"medium"] ? @"MEDIUM" :
                               [think isEqualToString:@"high"] ? @"HIGH" : @"LOW";

        NSString *urlStr = [NSString stringWithFormat:@"https://generativelanguage.googleapis.com/v1beta/models/%@:generateContent", model];
        request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlStr]];
        request.HTTPMethod = @"POST";
        request.timeoutInterval = 90.0;
        request.allowsCellularAccess = allowCellular;
        [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        [request setValue:apiKey forHTTPHeaderField:@"x-goog-api-key"];

        NSDictionary *body = @{
            @"systemInstruction": @{ @"parts": @[@{ @"text": sysPrompt }] },
            @"generationConfig": @{ @"thinkingConfig": @{ @"thinkingLevel": thinkLevel } },
            @"contents": @[ @{ @"role": @"user", @"parts": @[@{ @"text": prompt }] } ]
        };
        request.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    }

    [[[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (error) {
                NSString *code = siriAIStopCodeForError(error, isLocal);
                NSString *hint = isLocal ? @" Tap Start Local Server and wait 5–10s." : @"";
                self.replyLabel.text = [NSString stringWithFormat:@"%@ — %@%@", code, error.localizedDescription, hint];
                return;
            }
            NSHTTPURLResponse *httpResp = [response isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)response : nil;
            NSError *parseErr = nil;
            NSDictionary *json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:&parseErr] : nil;
            if (parseErr || ![json isKindOfClass:[NSDictionary class]]) {
                NSString *code = isLocal ? @"SIRIAI_LOCAL_BAD_JSON" : siriAIStopCodeForHTTP(httpResp.statusCode, NO);
                self.replyLabel.text = [NSString stringWithFormat:@"%@ — HTTP %ld unreadable response.", code, (long)httpResp.statusCode];
                return;
            }
            NSDictionary *apiError = json[@"error"];
            if ([apiError isKindOfClass:[NSDictionary class]]) {
                NSString *code = siriAIStopCodeForHTTP(httpResp.statusCode, isLocal);
                NSString *msg = apiError[@"message"] ?: @"Unknown error";
                self.replyLabel.text = [NSString stringWithFormat:@"%@ — %@ (HTTP %ld)", code, msg, (long)httpResp.statusCode];
                return;
            }

            NSString *reply = nil;
            if ([provider isEqualToString:@"gemini"] && !isLocal) {
                NSArray *parts = json[@"candidates"][0][@"content"][@"parts"];
                NSMutableString *buf = [NSMutableString string];
                for (NSDictionary *p in parts) {
                    if ([p[@"text"] isKindOfClass:[NSString class]]) [buf appendString:p[@"text"]];
                }
                reply = [buf stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            } else {
                NSString *c = json[@"choices"][0][@"message"][@"content"];
                reply = [c isKindOfClass:[NSString class]] ? [c stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] : @"";
            }

            if (reply.length == 0) {
                NSString *code = isLocal ? @"SIRIAI_LOCAL_EMPTY_REPLY" : @"SIRIAI_SERVER_ERROR";
                reply = [NSString stringWithFormat:@"%@ — HTTP %ld returned an empty response.", code, (long)httpResp.statusCode];
            }
            self.replyLabel.text = reply;
        });
    }] resume];
}

@end

// -----------------------------------------------------------------------------
// Root List Controller
// -----------------------------------------------------------------------------

@implementation SiriAIRootListController

- (NSArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
    }
    return _specifiers;
}

- (void)openSiriAIChat {
    SiriAIChatViewController *vc = [[SiriAIChatViewController alloc] init];
    [self.navigationController pushViewController:vc animated:YES];
}

- (void)openFilesInstalled {
    SiriAIFilesViewController *vc = [[SiriAIFilesViewController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    [self.navigationController pushViewController:vc animated:YES];
}

- (void)openTips {
    SiriAIInfoViewController *vc = [[SiriAIInfoViewController alloc] init];
    vc.pageTitle = @"Tips & Features";
    vc.bodyText =
        @"FEATURES & HOW TO ENABLE\n\n"
        @"• Gemini (Default)\n"
        @"  Pick Gemini under AI Provider, paste your API key in Gemini API Key, choose any Gemini 3.x or 4.x model, and tap Apply & Respring.\n\n"
        @"• ChatGPT (Paid) (beta)\n"
        @"  Pick ChatGPT (beta) under AI Provider, paste your paid OpenAI API key (sk-...), choose a model, and tap Apply & Respring.\n\n"
        @"• Local AI (Offline, llama.cpp)\n"
        @"  Turn ON Use Local AI (beta) or pick Local AI. Make sure the Local Server URL uses http:// (not https://): http://127.0.0.1:8080/v1/chat/completions. Wait 5–10 seconds after starting the local server on A10 devices.\n\n"
        @"• Open SiriAI (Orb + Chat)\n"
        @"  Tap Open SiriAI (Orb + Chat) right here in Settings to test online or offline with the frosted glass orb.\n\n"
        @"• Use Classic Siri\n"
        @"  Turn ON Use Classic Siri anytime to get normal Apple Siri back without uninstalling.\n\n"
        @"• Allow Cellular Data\n"
        @"  Leave ON so Gemini and ChatGPT work on both Wi-Fi and mobile data.\n\n"
        @"• Files Installed\n"
        @"  Check bundled engines (siriai-llama-server, siriai-whisper-cli) and downloaded models. Swipe left on any model to delete it.";
    [self.navigationController pushViewController:vc animated:YES];
}

- (void)openStopCodes {
    SiriAIInfoViewController *vc = [[SiriAIInfoViewController alloc] init];
    vc.pageTitle = @"Stop Codes";
    vc.bodyText =
        @"ONLINE STOP CODES (GEMINI / CHATGPT)\n\n"
        @"• SIRIAI_NO_API_KEY\n  API key is empty. Paste your Gemini or OpenAI key in Settings.\n\n"
        @"• SIRIAI_INVALID_KEY\n  HTTP 401 / 403. Wrong, expired, or blocked API key.\n\n"
        @"• SIRIAI_BAD_MODEL\n  HTTP 404 or blocked model (< Gemini 3.x). Pick a supported model.\n\n"
        @"• SIRIAI_RATE_LIMIT\n  HTTP 429. Quota hit or too many requests. Wait a minute or switch model.\n\n"
        @"• SIRIAI_SERVER_ERROR\n  HTTP 500–503. Google or OpenAI server issue. Try again soon.\n\n"
        @"• SIRIAI_NO_INTERNET\n  Offline, DNS failed, or cellular blocked. Check Wi-Fi or turn ON Allow Cellular Data.\n\n"
        @"LOCAL AI STOP CODES (LLAMA.CPP)\n\n"
        @"• SIRIAI_SERVER_ERROR_LOCAL_AI\n  Local server crashed or returned HTTP 500–502. Restart the local server.\n\n"
        @"• SIRIAI_LOCAL_OFFLINE\n  Could not reach 127.0.0.1:8080. Start the local server and wait 5–10s.\n\n"
        @"• SIRIAI_LOCAL_TIMEOUT\n  Local AI took too long on A10. Try a smaller .gguf model.\n\n"
        @"• SIRIAI_LOCAL_BAD_URL\n  Invalid Local Server URL. Use http://127.0.0.1:8080/v1/chat/completions.\n\n"
        @"• SIRIAI_LOCAL_MODEL_MISSING\n  HTTP 404 from local server. No .gguf loaded or wrong path.\n\n"
        @"• SIRIAI_LOCAL_ENGINE_BUSY\n  HTTP 429 / 503. Model is still loading — wait 5–10s.\n\n"
        @"• SIRIAI_LOCAL_BAD_JSON\n  Local server returned unreadable non-JSON output.\n\n"
        @"• SIRIAI_LOCAL_EMPTY_REPLY\n  HTTP 200 with blank output text.";
    [self.navigationController pushViewController:vc animated:YES];
}

- (void)respring {
    notify_post(kPrefsChangedNotification);
    char *killArgs[] = { "killall", "-9", "siriai-llama-server", NULL };
    siriAIRunCmd("/usr/bin/killall", killArgs);
    char *sbArgs[] = { "sbreload", NULL };
    siriAIRunCmd("/usr/bin/sbreload", sbArgs);
}

@end
