// BitChordAddon.m
// Zero-dependency companion dylib adding BitChord HTTP addon support wired directly
// to spotifyglass.dylib's in-app mini-player (SGRMiniPlayer) and SGNowPlayingStore.
//
// Build for iOS arm64:
//   clang -dynamiclib -arch arm64 \
//     -isysroot $(xcrun --sdk iphoneos --show-sdk-path) \
//     -miphoneos-version-min=15.0 -fobjc-arc \
//     -framework Foundation -framework UIKit -framework AVFoundation -framework MediaPlayer -framework Security \
//     -install_name @rpath/BitChordAddon.dylib \
//     BitChordAddon.m -o BitChordAddon.dylib

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <MediaPlayer/MediaPlayer.h>
#import <Security/Security.h>
#import <objc/runtime.h>
#import <objc/message.h>

static NSString *const kBCKeychainService = @"com.local.spotifyglass.bitchordaddon";
static NSString *const kBCKeychainAccount = @"configured_addon_manifests";
static NSString *const kBCUserAgent = @"BitChordAddonCompanion/1.0 (iOS)";
static NSString *const kBCAutoResolveKey = @"bc_auto_resolve_enabled"; // Default: NO

#pragma mark - Settings Helper

static BOOL BCIsAutoResolveEnabled(void) {
    return [[NSUserDefaults standardUserDefaults] boolForKey:kBCAutoResolveKey];
}

static void BCSetAutoResolveEnabled(BOOL enabled) {
    [[NSUserDefaults standardUserDefaults] setBool:enabled forKey:kBCAutoResolveKey];
}

#pragma mark - Models

@interface BCAddon : NSObject
@property (nonatomic, copy) NSString *addonID;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *version;
@property (nonatomic, copy) NSString *baseURLString;     // Preserves path-secret prefixes, no trailing slash
@property (nonatomic, copy) NSString *manifestURLString; // Full /manifest.json URL
@property (nonatomic, copy) NSArray<NSString *> *resources;
@property (nonatomic, assign) BOOL enabled;
@end

@implementation BCAddon
@end

@interface BCTrack : NSObject
@property (nonatomic, copy) NSString *trackID;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *artist;
@property (nonatomic, copy) NSString *album;
@property (nonatomic, copy) NSString *directStreamURL;
@property (nonatomic, strong) BCAddon *addon;
@end

@implementation BCTrack
@end

#pragma mark - Keychain Store

@interface BCAddonStore : NSObject
+ (instancetype)shared;
- (NSArray<NSString *> *)savedManifestURLs;
- (void)addManifestURL:(NSString *)urlString;
- (void)removeManifestURL:(NSString *)urlString;
@end

@implementation BCAddonStore

+ (instancetype)shared {
    static BCAddonStore *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[BCAddonStore alloc] init];
    });
    return instance;
}

- (NSDictionary *)baseQuery {
    return @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: kBCKeychainService,
        (__bridge id)kSecAttrAccount: kBCKeychainAccount
    };
}

- (NSArray<NSString *> *)savedManifestURLs {
    NSMutableDictionary *query = [[self baseQuery] mutableCopy];
    query[(__bridge id)kSecReturnData] = @YES;
    query[(__bridge id)kSecMatchLimit] = (__bridge id)kSecMatchLimitOne;

    CFTypeRef result = NULL;
    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
    if (status != errSecSuccess || !result) {
        return @[];
    }
    NSData *data = (__bridge_transfer NSData *)result;
    id decoded = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [decoded isKindOfClass:[NSArray class]] ? decoded : @[];
}

- (void)saveManifestURLs:(NSArray<NSString *> *)urls {
    NSData *data = [NSJSONSerialization dataWithJSONObject:urls options:0 error:nil];
    if (!data) return;

    NSDictionary *query = [self baseQuery];
    SecItemDelete((__bridge CFDictionaryRef)query);

    NSMutableDictionary *item = [query mutableCopy];
    item[(__bridge id)kSecValueData] = data;
    item[(__bridge id)kSecAttrAccessible] = (__bridge id)kSecAttrAccessibleAfterFirstUnlock;
    SecItemAdd((__bridge CFDictionaryRef)item, NULL);
}

- (void)addManifestURL:(NSString *)urlString {
    if (urlString.length == 0) return;
    NSMutableArray *urls = [[self savedManifestURLs] mutableCopy];
    if (![urls containsObject:urlString]) {
        [urls addObject:urlString];
        [self saveManifestURLs:urls];
    }
}

- (void)removeManifestURL:(NSString *)urlString {
    NSMutableArray *urls = [[self savedManifestURLs] mutableCopy];
    [urls removeObject:urlString];
    [self saveManifestURLs:urls];
}

@end

#pragma mark - BitChord HTTP Addon Client

@interface BCClient : NSObject
+ (instancetype)shared;
+ (nullable NSString *)normalizeManifestURL:(NSString *)rawInput baseURLOut:(NSString * _Nullable * _Nullable)baseURLOut;
- (void)fetchManifest:(NSString *)rawURL completion:(void (^)(BCAddon * _Nullable addon, NSError * _Nullable error))completion;
- (void)searchAddon:(BCAddon *)addon query:(NSString *)query completion:(void (^)(NSArray<BCTrack *> *tracks, NSError * _Nullable error))completion;
- (void)resolveStreamForTrack:(BCTrack *)track completion:(void (^)(NSURL * _Nullable streamURL, NSError * _Nullable error))completion;
@end

@implementation BCClient {
    NSURLSession *_session;
}

+ (instancetype)shared {
    static BCClient *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[BCClient alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        NSURLSessionConfiguration *config = [NSURLSessionConfiguration defaultSessionConfiguration];
        config.timeoutIntervalForRequest = 12.0;
        config.HTTPAdditionalHeaders = @{
            @"User-Agent": kBCUserAgent,
            @"Accept": @"application/json"
        };
        _session = [NSURLSession sessionWithConfiguration:config];
    }
    return self;
}

+ (NSString *)normalizeManifestURL:(NSString *)rawInput baseURLOut:(NSString * _Nullable *)baseURLOut {
    NSString *trimmed = [rawInput stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0) return nil;

    NSURL *url = [NSURL URLWithString:trimmed];
    if (!url || !url.scheme || !url.host) return nil;

    NSString *scheme = url.scheme.lowercaseString;
    BOOL isLocal = ([url.host.lowercaseString isEqualToString:@"localhost"] || [url.host isEqualToString:@"127.0.0.1"]);
    if (![scheme isEqualToString:@"https"] && !(isLocal && [scheme isEqualToString:@"http"])) {
        return nil;
    }

    NSString *absolute = trimmed;
    while ([absolute hasSuffix:@"/"]) {
        absolute = [absolute substringToIndex:absolute.length - 1];
    }

    NSString *base;
    NSString *manifest;
    if ([absolute.lowercaseString hasSuffix:@"/manifest.json"]) {
        manifest = absolute;
        base = [absolute substringToIndex:absolute.length - @"/manifest.json".length];
    } else {
        base = absolute;
        manifest = [absolute stringByAppendingString:@"/manifest.json"];
    }

    if (baseURLOut) *baseURLOut = base;
    return manifest;
}

- (NSError *)errorWithCode:(NSInteger)code message:(NSString *)message {
    return [NSError errorWithDomain:@"BCClientError"
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @"Unknown error"}];
}

- (void)performJSONGET:(NSURL *)url completion:(void (^)(id _Nullable json, NSError * _Nullable error))completion {
    NSURLSessionDataTask *task = [_session dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (error) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, error); });
            return;
        }
        NSHTTPURLResponse *http = (NSHTTPURLResponse *)response;
        if (http.statusCode == 401 || http.statusCode == 403) {
            NSError *authErr = [self errorWithCode:http.statusCode
                                           message:@"Server rejected request (HTTP 401/403). If this addon enforces BitChord Addon Auth v1, set it to Off/Log-only."];
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, authErr); });
            return;
        }
        if (http.statusCode < 200 || http.statusCode >= 300 || !data) {
            NSError *statusErr = [self errorWithCode:http.statusCode
                                             message:[NSString stringWithFormat:@"HTTP %ld from addon.", (long)http.statusCode]];
            dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, statusErr); });
            return;
        }
        NSError *jsonErr = nil;
        id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:&jsonErr];
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(json, jsonErr);
        });
    }];
    [task resume];
}

- (void)fetchManifest:(NSString *)rawURL completion:(void (^)(BCAddon * _Nullable, NSError * _Nullable))completion {
    NSString *baseURL = nil;
    NSString *manifestURLString = [BCClient normalizeManifestURL:rawURL baseURLOut:&baseURL];
    if (!manifestURLString || !baseURL) {
        completion(nil, [self errorWithCode:400 message:@"Enter a valid HTTPS addon or /manifest.json URL."]);
        return;
    }

    [self performJSONGET:[NSURL URLWithString:manifestURLString] completion:^(id json, NSError *error) {
        if (error) { completion(nil, error); return; }
        if (![json isKindOfClass:[NSDictionary class]]) {
            completion(nil, [self errorWithCode:422 message:@"Manifest response is not a JSON object."]);
            return;
        }
        NSDictionary *dict = json;
        NSString *addonID = [dict[@"id"] isKindOfClass:[NSString class]] ? dict[@"id"] : nil;
        if (addonID.length == 0) {
            completion(nil, [self errorWithCode:422 message:@"Manifest is missing a required non-empty 'id' field."]);
            return;
        }
        BCAddon *addon = [[BCAddon alloc] init];
        addon.addonID = addonID;
        addon.name = [dict[@"name"] isKindOfClass:[NSString class]] ? dict[@"name"] : addonID;
        addon.version = [dict[@"version"] isKindOfClass:[NSString class]] ? dict[@"version"] : @"1.0";
        addon.baseURLString = baseURL;
        addon.manifestURLString = manifestURLString;
        addon.resources = [dict[@"resources"] isKindOfClass:[NSArray class]] ? dict[@"resources"] : @[];
        addon.enabled = YES;
        completion(addon, nil);
    }];
}

- (void)searchAddon:(BCAddon *)addon query:(NSString *)query completion:(void (^)(NSArray<BCTrack *> *, NSError * _Nullable))completion {
    NSString *encoded = [query stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLQueryAllowedCharacterSet]];
    NSString *urlString = [NSString stringWithFormat:@"%@/search?q=%@", addon.baseURLString, encoded ?: @""];
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) {
        completion(@[], [self errorWithCode:400 message:@"Invalid search URL."]);
        return;
    }

    [self performJSONGET:url completion:^(id json, NSError *error) {
        if (error) { completion(@[], error); return; }

        NSArray *rawItems = nil;
        if ([json isKindOfClass:[NSArray class]]) {
            rawItems = json;
        } else if ([json isKindOfClass:[NSDictionary class]]) {
            for (NSString *key in @[@"tracks", @"results", @"items", @"data"]) {
                if ([json[key] isKindOfClass:[NSArray class]]) {
                    rawItems = json[key];
                    break;
                }
            }
        }
        if (!rawItems) { completion(@[], nil); return; }

        NSMutableArray<BCTrack *> *tracks = [NSMutableArray array];
        for (id obj in rawItems) {
            if (![obj isKindOfClass:[NSDictionary class]]) continue;
            NSDictionary *d = obj;
            BCTrack *t = [[BCTrack alloc] init];
            t.addon = addon;
            id rawID = d[@"id"] ?: d[@"trackId"];
            t.trackID = rawID ? [NSString stringWithFormat:@"%@", rawID] : @"";
            t.title = [d[@"title"] isKindOfClass:[NSString class]] ? d[@"title"] :
                      ([d[@"name"] isKindOfClass:[NSString class]] ? d[@"name"] : @"Untitled");
            t.artist = [d[@"artist"] isKindOfClass:[NSString class]] ? d[@"artist"] :
                       ([d[@"artists"] isKindOfClass:[NSArray class]] ? [d[@"artists"] componentsJoinedByString:@", "] : @"");
            t.album = [d[@"album"] isKindOfClass:[NSString class]] ? d[@"album"] : @"";
            if ([d[@"url"] isKindOfClass:[NSString class]]) {
                t.directStreamURL = d[@"url"];
            }
            if (t.trackID.length > 0 || t.directStreamURL.length > 0) {
                [tracks addObject:t];
            }
        }
        completion(tracks, nil);
    }];
}

- (void)resolveStreamForTrack:(BCTrack *)track completion:(void (^)(NSURL * _Nullable, NSError * _Nullable))completion {
    if (track.directStreamURL.length > 0) {
        NSURL *u = [NSURL URLWithString:track.directStreamURL];
        if (u) { completion(u, nil); return; }
    }
    NSString *encodedID = [track.trackID stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLPathAllowedCharacterSet]];
    NSString *urlString = [NSString stringWithFormat:@"%@/stream/%@", track.addon.baseURLString, encodedID ?: @""];
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) {
        completion(nil, [self errorWithCode:400 message:@"Invalid stream endpoint URL."]);
        return;
    }

    [self performJSONGET:url completion:^(id json, NSError *error) {
        if (error) { completion(nil, error); return; }
        NSString *mediaURL = nil;
        if ([json isKindOfClass:[NSDictionary class]]) {
            for (NSString *key in @[@"url", @"streamUrl", @"stream_url", @"audioUrl"]) {
                if ([json[key] isKindOfClass:[NSString class]]) {
                    mediaURL = json[key];
                    break;
                }
            }
            if (!mediaURL && [json[@"streams"] isKindOfClass:[NSArray class]]) {
                NSDictionary *first = [json[@"streams"] firstObject];
                if ([first isKindOfClass:[NSDictionary class]] && [first[@"url"] isKindOfClass:[NSString class]]) {
                    mediaURL = first[@"url"];
                }
            }
        }
        if (mediaURL.length == 0) {
            completion(nil, [self errorWithCode:404 message:@"Addon did not return a playable stream URL."]);
            return;
        }
        if ([mediaURL hasPrefix:@"/"]) {
            mediaURL = [track.addon.baseURLString stringByAppendingString:mediaURL];
        }
        completion([NSURL URLWithString:mediaURL], nil);
    }];
}

@end

#pragma mark - Background Playback Engine (No Modal Pop-Up)

static __weak id gBCActiveMiniPlayer = nil;
static IMP gBCOrigShowPaused = NULL;
static IMP gBCOrigRunCommand = NULL;
static IMP gBCOrigMiniDidMove = NULL;
static IMP gBCOrigMiniStateChanged = NULL;
static IMP gBCOrigShowChanged = NULL;

@interface BCPlaybackEngine : NSObject
@property (nonatomic, strong, readonly) AVPlayer *player;
@property (nonatomic, strong, readonly, nullable) BCTrack *activeTrack;
@property (nonatomic, assign, readonly) BOOL isAddonActive;
@property (nonatomic, assign, readonly) BOOL isPaused;
+ (instancetype)shared;
- (void)playTrack:(BCTrack *)track streamURL:(NSURL *)streamURL;
- (void)togglePlayPause;
- (void)setPaused:(BOOL)paused;
- (void)stop;
- (void)syncMiniPlayerUI;
@end

@implementation BCPlaybackEngine

+ (instancetype)shared {
    static BCPlaybackEngine *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[BCPlaybackEngine alloc] init];
    });
    return instance;
}

- (void)playTrack:(BCTrack *)track streamURL:(NSURL *)streamURL {
    if (!track || !streamURL) return;

    [[AVAudioSession sharedInstance] setCategory:AVAudioSessionCategoryPlayback error:nil];
    [[AVAudioSession sharedInstance] setActive:YES error:nil];

    if (!_player) {
        _player = [AVPlayer playerWithURL:streamURL];
    } else {
        [_player replaceCurrentItemWithPlayerItem:[AVPlayerItem playerItemWithURL:streamURL]];
    }

    _activeTrack = track;
    _isAddonActive = YES;
    _isPaused = NO;
    [_player play];

    [self updateSystemNowPlayingInfo];
    [self syncMiniPlayerUI];
}

- (void)togglePlayPause {
    [self setPaused:!_isPaused];
}

- (void)setPaused:(BOOL)paused {
    if (!_isAddonActive || !_player) return;
    _isPaused = paused;
    if (paused) {
        [_player pause];
    } else {
        [_player play];
    }
    [self updateSystemNowPlayingInfo];
    [self syncMiniPlayerUI];
}

- (void)stop {
    [_player pause];
    [_player replaceCurrentItemWithPlayerItem:nil];
    _activeTrack = nil;
    _isAddonActive = NO;
    _isPaused = YES;
}

- (void)updateSystemNowPlayingInfo {
    if (!_activeTrack) return;
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    info[MPMediaItemPropertyTitle] = _activeTrack.title ?: @"Unknown";
    if (_activeTrack.artist.length > 0) info[MPMediaItemPropertyArtist] = _activeTrack.artist;
    if (_activeTrack.album.length > 0) info[MPMediaItemPropertyAlbumTitle] = _activeTrack.album;
    info[MPNowPlayingInfoPropertyPlaybackRate] = _isPaused ? @0.0 : @1.0;
    [MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo = info;
}

- (void)syncMiniPlayerUI {
    id mini = gBCActiveMiniPlayer;
    if (!mini || !_isAddonActive) return;

    // Update play/pause state using spotifyglass's original SGRMiniPlayer -showPaused:
    if (gBCOrigShowPaused) {
        ((void (*)(id, SEL, BOOL))gBCOrigShowPaused)(mini, NSSelectorFromString(@"showPaused:"), _isPaused);
    }

    // Update track title in the in-app mini-player if SGNowPlayingTrack is available
    Class trackCls = NSClassFromString(@"SGNowPlayingTrack");
    SEL showTitleSel = NSSelectorFromString(@"showTitleOf:");
    if (trackCls && [mini respondsToSelector:showTitleSel]) {
        SEL initSel = NSSelectorFromString(@"initWithURI:uid:title:artists:albumName:albumURI:imageURL:explicitMark:");
        id allocated = [trackCls alloc];
        if ([allocated respondsToSelector:initSel]) {
            NSString *uri = [NSString stringWithFormat:@"bitchord:%@", _activeTrack.trackID ?: @""];
            NSArray *artists = _activeTrack.artist.length > 0 ? @[_activeTrack.artist] : @[];
            id (*msgInit)(id, SEL, id, id, id, id, id, id, id, BOOL) = (id (*)(id, SEL, id, id, id, id, id, id, id, BOOL))objc_msgSend;
            id sgTrack = msgInit(allocated, initSel, uri, _activeTrack.trackID ?: @"", _activeTrack.title ?: @"", artists, _activeTrack.album ?: @"", @"", @"", NO);
            if (sgTrack) {
                ((void (*)(id, SEL, id))objc_msgSend)(mini, showTitleSel, sgTrack);
            }
        }
    }
}

@end

#pragma mark - Window Helpers

static UIWindow *BCActiveWindow(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (scene.activationState == UISceneActivationStateForegroundActive &&
            [scene isKindOfClass:[UIWindowScene class]]) {
            UIWindowScene *ws = (UIWindowScene *)scene;
            for (UIWindow *w in ws.windows) {
                if (w.isKeyWindow) return w;
            }
            return ws.windows.firstObject;
        }
    }
    return nil;
}

static UIViewController *BCTopViewController(void) {
    UIWindow *win = BCActiveWindow();
    UIViewController *top = win.rootViewController;
    while (top.presentedViewController) {
        top = top.presentedViewController;
    }
    return top;
}

static void BCUpdatePillIndicator(void);

#pragma mark - SGRMiniPlayer Hooks (Verified Signatures)

// - (void)didMoveToWindow  [v16@0:8]
static void BCHook_miniDidMoveToWindow(id self, SEL _cmd) {
    if (gBCOrigMiniDidMove) {
        ((void (*)(id, SEL))gBCOrigMiniDidMove)(self, _cmd);
    }
    gBCActiveMiniPlayer = self;
    if ([BCPlaybackEngine shared].isAddonActive) {
        [[BCPlaybackEngine shared] syncMiniPlayerUI];
    }
}

// - (void)playerStateDidChange:(id)state  [v24@0:8@16]
static void BCHook_miniPlayerStateDidChange(id self, SEL _cmd, id state) {
    gBCActiveMiniPlayer = self;
    if (gBCOrigMiniStateChanged) {
        ((void (*)(id, SEL, id))gBCOrigMiniStateChanged)(self, _cmd, state);
    }
    if ([BCPlaybackEngine shared].isAddonActive) {
        [[BCPlaybackEngine shared] syncMiniPlayerUI];
    }
}

// - (void)showPaused:(BOOL)paused  [v20@0:8B16]
static void BCHook_miniShowPaused(id self, SEL _cmd, BOOL paused) {
    gBCActiveMiniPlayer = self;
    BOOL effectivePaused = [BCPlaybackEngine shared].isAddonActive
        ? [BCPlaybackEngine shared].isPaused
        : paused;
    if (gBCOrigShowPaused) {
        ((void (*)(id, SEL, BOOL))gBCOrigShowPaused)(self, _cmd, effectivePaused);
    }
}

// - (BOOL)runCommand:(NSInteger)cmd direction:(NSInteger)dir orElse:(void (^)(void))orElse  [B40@0:8q16q24@?32]
static BOOL BCHook_miniRunCommand(id self, SEL _cmd, NSInteger cmd, NSInteger dir, void (^orElse)(void)) {
    gBCActiveMiniPlayer = self;
    BCPlaybackEngine *engine = [BCPlaybackEngine shared];
    if (engine.isAddonActive) {
        // Intercept primary toggle command (dir == 0 in SGRMiniPlayer controls) for addon playback.
        // For directional skips (dir != 0), stop the addon stream and let Spotify handle the skip.
        if (dir == 0) {
            [engine togglePlayPause];
            return YES;
        } else {
            [engine stop];
        }
    }
    if (gBCOrigRunCommand) {
        return ((BOOL (*)(id, SEL, NSInteger, NSInteger, void (^)(void)))gBCOrigRunCommand)(self, _cmd, cmd, dir, orElse);
    }
    if (orElse) orElse();
    return NO;
}

#pragma mark - Auto-Resolver (Hooks SGNowPlayingStore -show:changed:)

static NSString *gBCLastResolvedKey = nil;

static void BCAutoResolveTrackAtIndex(NSArray<NSString *> *manifestURLs, NSUInteger idx, NSString *trackKey, NSString *query) {
    if (!BCIsAutoResolveEnabled() || idx >= manifestURLs.count) return;
    if (![gBCLastResolvedKey isEqualToString:trackKey]) return;

    [[BCClient shared] fetchManifest:manifestURLs[idx] completion:^(BCAddon *addon, NSError *err) {
        if (!addon || !BCIsAutoResolveEnabled() || ![gBCLastResolvedKey isEqualToString:trackKey]) {
            BCAutoResolveTrackAtIndex(manifestURLs, idx + 1, trackKey, query);
            return;
        }
        [[BCClient shared] searchAddon:addon query:query completion:^(NSArray<BCTrack *> *tracks, NSError *searchErr) {
            if (!BCIsAutoResolveEnabled() || ![gBCLastResolvedKey isEqualToString:trackKey]) return;
            BCTrack *match = tracks.firstObject;
            if (!match) {
                BCAutoResolveTrackAtIndex(manifestURLs, idx + 1, trackKey, query);
                return;
            }
            [[BCClient shared] resolveStreamForTrack:match completion:^(NSURL *streamURL, NSError *streamErr) {
                if (!streamURL || !BCIsAutoResolveEnabled() || ![gBCLastResolvedKey isEqualToString:trackKey]) return;
                // Play directly in the background AVPlayer wired to SGRMiniPlayer (no pop-up sheet).
                [[BCPlaybackEngine shared] playTrack:match streamURL:streamURL];
            }];
        }];
    }];
}

static void BCAutoResolveTrack(NSString *trackKey, NSString *title, NSString *artist) {
    if (!BCIsAutoResolveEnabled()) return;
    NSArray<NSString *> *manifestURLs = [[BCAddonStore shared] savedManifestURLs];
    if (manifestURLs.count == 0) return;

    NSString *query = artist.length > 0 ? [NSString stringWithFormat:@"%@ %@", title, artist] : title;
    if (query.length == 0) return;

    BCAutoResolveTrackAtIndex(manifestURLs, 0, trackKey, query);
}

static void BCHandleNowPlayingState(id state) {
    // Hard gate: zero work and zero network requests unless toggled ON.
    if (!BCIsAutoResolveEnabled() || !state) return;

    SEL pausedSel = NSSelectorFromString(@"paused");
    if ([state respondsToSelector:pausedSel]) {
        BOOL (*msgPaused)(id, SEL) = (BOOL (*)(id, SEL))objc_msgSend;
        if (msgPaused(state, pausedSel)) return;
    }

    SEL trackSel = NSSelectorFromString(@"track");
    if (![state respondsToSelector:trackSel]) return;
    id (*msgTrack)(id, SEL) = (id (*)(id, SEL))objc_msgSend;
    id track = msgTrack(state, trackSel);
    if (!track) return;

    NSString *uri = nil;
    NSString *title = nil;
    NSString *artist = nil;

    SEL uriSel = NSSelectorFromString(@"uri");
    SEL titleSel = NSSelectorFromString(@"title");
    SEL artistLineSel = NSSelectorFromString(@"artistLine");
    SEL artistsSel = NSSelectorFromString(@"artists");

    id (*msgObj)(id, SEL) = (id (*)(id, SEL))objc_msgSend;
    if ([track respondsToSelector:uriSel]) {
        id v = msgObj(track, uriSel);
        if ([v isKindOfClass:[NSString class]]) uri = v;
    }
    if ([track respondsToSelector:titleSel]) {
        id v = msgObj(track, titleSel);
        if ([v isKindOfClass:[NSString class]]) title = v;
    }
    if ([track respondsToSelector:artistLineSel]) {
        id v = msgObj(track, artistLineSel);
        if ([v isKindOfClass:[NSString class]]) artist = v;
    } else if ([track respondsToSelector:artistsSel]) {
        id v = msgObj(track, artistsSel);
        if ([v isKindOfClass:[NSArray class]]) artist = [(NSArray *)v componentsJoinedByString:@", "];
    }

    if (title.length == 0) return;

    NSString *key = uri.length > 0 ? uri : [NSString stringWithFormat:@"%@|%@", title, artist ?: @""];
    if ([gBCLastResolvedKey isEqualToString:key]) return;
    gBCLastResolvedKey = [key copy];

    BCAutoResolveTrack(key, title, artist ?: @"");
}

static void BCHook_showChanged(id self, SEL _cmd, id state, NSUInteger mask) {
    if (gBCOrigShowChanged) {
        ((void (*)(id, SEL, id, NSUInteger))gBCOrigShowChanged)(self, _cmd, state, mask);
    }
    if (!BCIsAutoResolveEnabled()) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        BCHandleNowPlayingState(state);
    });
}

static void BCInstallHooks(void) {
    static BOOL installed = NO;
    if (installed) return;

    // 1. Hook SGNowPlayingStore -show:changed:
    Class storeClass = NSClassFromString(@"SGNowPlayingStore");
    if (storeClass) {
        Method m = class_getInstanceMethod(storeClass, NSSelectorFromString(@"show:changed:"));
        if (m) {
            gBCOrigShowChanged = method_getImplementation(m);
            method_setImplementation(m, (IMP)BCHook_showChanged);
        }
    }

    // 2. Hook SGRMiniPlayer to wire background AVPlayer into the in-app mini-player
    Class miniClass = NSClassFromString(@"SGRMiniPlayer");
    if (miniClass) {
        Method mMove = class_getInstanceMethod(miniClass, NSSelectorFromString(@"didMoveToWindow"));
        if (mMove) {
            gBCOrigMiniDidMove = method_getImplementation(mMove);
            method_setImplementation(mMove, (IMP)BCHook_miniDidMoveToWindow);
        }
        Method mState = class_getInstanceMethod(miniClass, NSSelectorFromString(@"playerStateDidChange:"));
        if (mState) {
            gBCOrigMiniStateChanged = method_getImplementation(mState);
            method_setImplementation(mState, (IMP)BCHook_miniPlayerStateDidChange);
        }
        Method mPaused = class_getInstanceMethod(miniClass, NSSelectorFromString(@"showPaused:"));
        if (mPaused) {
            gBCOrigShowPaused = method_getImplementation(mPaused);
            method_setImplementation(mPaused, (IMP)BCHook_miniShowPaused);
        }
        Method mCmd = class_getInstanceMethod(miniClass, NSSelectorFromString(@"runCommand:direction:orElse:"));
        if (mCmd) {
            gBCOrigRunCommand = method_getImplementation(mCmd);
            method_setImplementation(mCmd, (IMP)BCHook_miniRunCommand);
        }
    }

    installed = YES;
}

#pragma mark - UI (Addons, Settings Toggle & Search Sheet)

@interface BCAddonsViewController : UITableViewController <UISearchBarDelegate>
@end

@implementation BCAddonsViewController {
    NSMutableArray<BCAddon *> *_addons;
    NSMutableArray<BCTrack *> *_results;
    UISearchBar *_searchBar;
    BOOL _showingSearch;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"BitChord Addons";
    _addons = [NSMutableArray array];
    _results = [NSMutableArray array];

    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemClose target:self action:@selector(closeTapped)];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemAdd target:self action:@selector(addAddonTapped)];

    _searchBar = [[UISearchBar alloc] init];
    _searchBar.placeholder = @"Search configured addons...";
    _searchBar.delegate = self;
    _searchBar.showsCancelButton = YES;
    self.tableView.tableHeaderView = _searchBar;
    [_searchBar sizeToFit];

    [self reloadSavedAddons];
}

- (void)closeTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)autoResolveToggled:(UISwitch *)sender {
    BCSetAutoResolveEnabled(sender.isOn);
    if (!sender.isOn) {
        gBCLastResolvedKey = nil;
    }
    BCUpdatePillIndicator();
}

- (void)reloadSavedAddons {
    [_addons removeAllObjects];
    NSArray<NSString *> *urls = [[BCAddonStore shared] savedManifestURLs];
    for (NSString *u in urls) {
        [[BCClient shared] fetchManifest:u completion:^(BCAddon *addon, NSError *error) {
            if (addon) {
                [_addons addObject:addon];
                if (!_showingSearch) [self.tableView reloadData];
            }
        }];
    }
    [self.tableView reloadData];
}

- (void)addAddonTapped {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Add BitChord Addon"
                                                                   message:@"Paste the addon root or /manifest.json URL (HTTPS)."
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"https://example.com/secret/manifest.json";
        tf.keyboardType = UIKeyboardTypeURL;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Add" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSString *input = alert.textFields.firstObject.text ?: @"";
        [[BCClient shared] fetchManifest:input completion:^(BCAddon *addon, NSError *error) {
            if (error || !addon) {
                [self showError:error.localizedDescription ?: @"Could not load manifest."];
                return;
            }
            [[BCAddonStore shared] addManifestURL:addon.manifestURLString];
            [_addons addObject:addon];
            [self.tableView reloadData];
        }];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)showError:(NSString *)message {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"BitChord Addon"
                                                               message:message
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

#pragma mark UISearchBarDelegate

- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar {
    [searchBar resignFirstResponder];
    NSString *q = searchBar.text ?: @"";
    if (q.length == 0) return;
    _showingSearch = YES;
    [_results removeAllObjects];
    [self.tableView reloadData];

    if (_addons.count == 0) {
        [self showError:@"Add at least one BitChord addon first."];
        return;
    }

    for (BCAddon *addon in _addons) {
        [[BCClient shared] searchAddon:addon query:q completion:^(NSArray<BCTrack *> *tracks, NSError *error) {
            if (error) {
                [self showError:[NSString stringWithFormat:@"%@: %@", addon.name, error.localizedDescription]];
                return;
            }
            [_results addObjectsFromArray:tracks];
            [self.tableView reloadData];
        }];
    }
}

- (void)searchBarCancelButtonClicked:(UISearchBar *)searchBar {
    searchBar.text = @"";
    [searchBar resignFirstResponder];
    _showingSearch = NO;
    [self.tableView reloadData];
}

#pragma mark UITableViewDataSource / Delegate

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return _showingSearch ? 1 : 2;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (_showingSearch) return _results.count;
    if (section == 0) return [BCPlaybackEngine shared].isAddonActive ? 2 : 1;
    return _addons.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (_showingSearch) return @"Search Results";
    return section == 0 ? @"In-App Playback" : @"Configured Addons";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (!_showingSearch && section == 0) {
        return @"When off, zero addon requests are made. When on, track changes from SGNowPlayingStore play directly through the background player wired to SGRMiniPlayer.";
    }
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (!_showingSearch && indexPath.section == 0) {
        if (indexPath.row == 0) {
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            cell.textLabel.text = @"Check addons on track change";
            UISwitch *toggle = [[UISwitch alloc] init];
            toggle.on = BCIsAutoResolveEnabled();
            [toggle addTarget:self action:@selector(autoResolveToggled:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = toggle;
            return cell;
        } else {
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
            cell.textLabel.text = @"Stop Addon Playback";
            cell.textLabel.textColor = [UIColor systemRedColor];
            return cell;
        }
    }

    static NSString *cellID = @"BCCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:cellID];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:cellID];
    }
    if (_showingSearch) {
        BCTrack *t = _results[indexPath.row];
        cell.textLabel.text = t.title;
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ — %@", t.artist, t.addon.name];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    } else {
        BCAddon *a = _addons[indexPath.row];
        cell.textLabel.text = a.name;
        cell.detailTextLabel.text = [NSString stringWithFormat:@"v%@ • %@", a.version, a.addonID];
        cell.accessoryType = UITableViewCellAccessoryNone;
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (!_showingSearch && indexPath.section == 0 && indexPath.row == 1) {
        [[BCPlaybackEngine shared] stop];
        [tableView reloadSections:[NSIndexSet indexSetWithIndex:0] withRowAnimation:UITableViewRowAnimationAutomatic];
        return;
    }
    if (!_showingSearch) return;

    BCTrack *track = _results[indexPath.row];
    [[BCClient shared] resolveStreamForTrack:track completion:^(NSURL *streamURL, NSError *error) {
        if (error || !streamURL) {
            [self showError:error.localizedDescription ?: @"Could not resolve stream URL."];
            return;
        }
        [[BCPlaybackEngine shared] playTrack:track streamURL:streamURL];
        [self dismissViewControllerAnimated:YES completion:nil];
    }];
}

- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath {
    return !_showingSearch && indexPath.section == 1;
}

- (void)tableView:(UITableView *)tableView commitEditingStyle:(UITableViewCellEditingStyle)editingStyle forRowAtIndexPath:(NSIndexPath *)indexPath {
    if (!_showingSearch && indexPath.section == 1 && editingStyle == UITableViewCellEditingStyleDelete) {
        BCAddon *addon = _addons[indexPath.row];
        [[BCAddonStore shared] removeManifestURL:addon.manifestURLString];
        [_addons removeObjectAtIndex:indexPath.row];
        [tableView deleteRowsAtIndexPaths:@[indexPath] withRowAnimation:UITableViewRowAnimationAutomatic];
    }
}

@end

#pragma mark - Floating Entry Pill & Bootstrap

static UIButton *gBCPillButton = nil;

static void BCUpdatePillIndicator(void) {
    if (!gBCPillButton) return;
    UIColor *border = BCIsAutoResolveEnabled()
        ? [UIColor colorWithRed:0.18 green:0.84 blue:0.45 alpha:0.95]
        : [UIColor colorWithWhite:1.0 alpha:0.25];
    gBCPillButton.layer.borderColor = border.CGColor;
    gBCPillButton.layer.borderWidth = BCIsAutoResolveEnabled() ? 2.0 : 1.0;
}

static void BCPresentAddons(void) {
    UIViewController *top = BCTopViewController();
    if (!top || ([top isKindOfClass:[UINavigationController class]] &&
        [((UINavigationController *)top).topViewController isKindOfClass:[BCAddonsViewController class]])) {
        return;
    }
    BCAddonsViewController *vc = [[BCAddonsViewController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    [top presentViewController:nav animated:YES completion:nil];
}

@interface BCPillHandler : NSObject
+ (void)pillTapped;
@end

@implementation BCPillHandler
+ (void)pillTapped {
    BCPresentAddons();
}
@end

static void BCInstallFloatingPill(void) {
    UIWindow *win = BCActiveWindow();
    if (!win || gBCPillButton) return;

    UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
    btn.frame = CGRectMake(win.bounds.size.width - 58, 120, 44, 44);
    btn.layer.cornerRadius = 22;
    btn.backgroundColor = [UIColor colorWithWhite:0.1 alpha:0.75];
    [btn setTitle:@"BC" forState:UIControlStateNormal];
    [btn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    btn.titleLabel.font = [UIFont boldSystemFontOfSize:13];
    btn.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleBottomMargin;
    [btn addTarget:[BCPillHandler class] action:@selector(pillTapped) forControlEvents:UIControlEventTouchUpInside];

    [win addSubview:btn];
    gBCPillButton = btn;
    BCUpdatePillIndicator();
}

__attribute__((constructor))
static void BitChordAddonInit(void) {
    [[NSNotificationCenter defaultCenter]
        addObserverForName:UIApplicationDidBecomeActiveNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *note) {
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        BCInstallFloatingPill();
                        BCInstallHooks();
                    });
                }];
}
