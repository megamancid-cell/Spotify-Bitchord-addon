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
#import <CoreMedia/CoreMedia.h>
#import <MediaPlayer/MediaPlayer.h>
#import <Security/Security.h>
#import <CommonCrypto/CommonDigest.h>
#import <objc/runtime.h>
#import <objc/message.h>

static NSString *const kBCKeychainService = @"com.local.spotifyglass.bitchordaddon";
static NSString *const kBCKeychainAccount = @"configured_addon_manifests";
static NSString *const kBCUserAgent = @"BitChordAddonCompanion/1.0 (iOS)";
static NSString *const kBCAutoResolveKey = @"bc_auto_resolve_enabled"; // Default: NO
static NSString *const kBCShowSourceBadgeKey = @"bc_show_source_badge"; // Default: YES
static NSString *const kBCLosslessFirstKey = @"bc_lossless_first"; // Default: NO
static NSString *const kBCPreferredQualityKey = @"bc_preferred_quality"; // 0=Lossless, 1=High, 2=Data Saver
static NSString *const kBCDisabledAddonsKey = @"bc_disabled_addons";

#pragma mark - Settings Helper

static BOOL BCIsAutoResolveEnabled(void) {
    return [[NSUserDefaults standardUserDefaults] boolForKey:kBCAutoResolveKey];
}

static void BCSetAutoResolveEnabled(BOOL enabled) {
    [[NSUserDefaults standardUserDefaults] setBool:enabled forKey:kBCAutoResolveKey];
}

static BOOL BCIsShowSourceBadgeEnabled(void) {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    if ([ud objectForKey:kBCShowSourceBadgeKey] == nil) {
        return YES;
    }
    return [ud boolForKey:kBCShowSourceBadgeKey];
}

static void BCSetShowSourceBadgeEnabled(BOOL enabled) {
    [[NSUserDefaults standardUserDefaults] setBool:enabled forKey:kBCShowSourceBadgeKey];
}

static BOOL BCIsLosslessFirstEnabled(void) {
    return [[NSUserDefaults standardUserDefaults] boolForKey:kBCLosslessFirstKey];
}

static void BCSetLosslessFirstEnabled(BOOL enabled) {
    [[NSUserDefaults standardUserDefaults] setBool:enabled forKey:kBCLosslessFirstKey];
}

static NSString *const kBCCrossfadeEnabledKey = @"bc_crossfade_enabled";

static BOOL BCIsCrossfadeEnabled(void) {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    if ([ud objectForKey:kBCCrossfadeEnabledKey] == nil) {
        return YES; // Default ON for smooth AutoMix-style blends
    }
    return [ud boolForKey:kBCCrossfadeEnabledKey];
}

static void BCSetCrossfadeEnabled(BOOL enabled) {
    [[NSUserDefaults standardUserDefaults] setBool:enabled forKey:kBCCrossfadeEnabledKey];
}

static NSInteger BCPreferredQuality(void) {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    if ([ud objectForKey:kBCPreferredQualityKey] == nil) {
        return 0; // Default: Lossless
    }
    NSInteger val = [ud integerForKey:kBCPreferredQualityKey];
    return (val >= 0 && val <= 2) ? val : 0;
}

static void BCSetPreferredQuality(NSInteger quality) {
    NSInteger clamped = (quality >= 0 && quality <= 2) ? quality : 0;
    [[NSUserDefaults standardUserDefaults] setInteger:clamped forKey:kBCPreferredQualityKey];
}

static BOOL BCIsAddonEnabled(NSString *manifestURL) {
    if (manifestURL.length == 0) return NO;
    NSArray *disabled = [[NSUserDefaults standardUserDefaults] arrayForKey:kBCDisabledAddonsKey];
    return ![disabled containsObject:manifestURL];
}

static void BCSetAddonEnabled(NSString *manifestURL, BOOL enabled) {
    if (manifestURL.length == 0) return;
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSMutableArray *disabled = [[ud arrayForKey:kBCDisabledAddonsKey] mutableCopy] ?: [NSMutableArray array];
    if (enabled) {
        [disabled removeObject:manifestURL];
    } else if (![disabled containsObject:manifestURL]) {
        [disabled addObject:manifestURL];
    }
    [ud setObject:[disabled copy] forKey:kBCDisabledAddonsKey];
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
@property (nonatomic, copy) NSString *artworkURL;
@property (nonatomic, copy) NSString *formatLabel;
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
- (void)saveManifestURLs:(NSArray<NSString *> *)urls;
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

#pragma mark - Lightweight Audio Disk Cache (250 MB cap)

static const unsigned long long kBCMaxCacheBytes = 250ULL * 1024ULL * 1024ULL;

@interface BCCacheManager : NSObject
+ (instancetype)shared;
- (nullable NSURL *)cachedFileURLForStreamURL:(NSURL *)streamURL;
- (void)cacheStreamURLInBackground:(NSURL *)streamURL;
- (unsigned long long)totalCacheSizeBytes;
- (NSString *)formattedCacheSize;
- (void)clearCache;
@end

@implementation BCCacheManager {
    NSString *_cacheDir;
    dispatch_queue_t _ioQueue;
    NSMutableSet<NSString *> *_inFlightKeys;
}

+ (instancetype)shared {
    static BCCacheManager *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[BCCacheManager alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        NSArray<NSString *> *paths = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
        _cacheDir = [paths.firstObject stringByAppendingPathComponent:@"BitChordAddonCache"];
        [[NSFileManager defaultManager] createDirectoryAtPath:_cacheDir withIntermediateDirectories:YES attributes:nil error:nil];
        if (![[NSUserDefaults standardUserDefaults] boolForKey:@"bc_cache_v5_migrated"]) {
            [[NSFileManager defaultManager] removeItemAtPath:_cacheDir error:nil];
            [[NSFileManager defaultManager] createDirectoryAtPath:_cacheDir withIntermediateDirectories:YES attributes:nil error:nil];
            [[NSUserDefaults standardUserDefaults] setBool:YES forKey:@"bc_cache_v5_migrated"];
        }
        _ioQueue = dispatch_queue_create("com.local.bitchordaddon.cache", DISPATCH_QUEUE_SERIAL);
        _inFlightKeys = [NSMutableSet set];
    }
    return self;
}

- (NSString *)cacheKeyForURL:(NSURL *)url {
    const char *str = url.absoluteString.UTF8String;
    if (!str) return nil;
    unsigned char hash[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(str, (CC_LONG)strlen(str), hash);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        [hex appendFormat:@"%02x", hash[i]];
    }
    NSString *ext = url.pathExtension.lowercaseString;
    NSSet<NSString *> *audioExts = [NSSet setWithObjects:@"flac", @"m4a", @"mp4", @"alac", @"mp3", @"wav", @"aiff", @"ogg", @"opus", nil];
    if (ext.length > 0 && [audioExts containsObject:ext]) {
        return [hex stringByAppendingPathExtension:ext];
    }
    // AVPlayer rejects local file:// URLs with unknown extensions like ".audio"; default to .flac for extensionless lossless CDNs.
    return [hex stringByAppendingPathExtension:@"flac"];
}

- (nullable NSURL *)cachedFileURLForStreamURL:(NSURL *)streamURL {
    if (!streamURL || streamURL.isFileURL) return streamURL;
    NSString *ext = streamURL.pathExtension.lowercaseString;
    if ([ext isEqualToString:@"m3u8"] || [streamURL.absoluteString.lowercaseString containsString:@"m3u8"]) return nil;
    NSString *key = [self cacheKeyForURL:streamURL];
    if (!key) return nil;
    NSString *path = [_cacheDir stringByAppendingPathComponent:key];
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
    if (attrs && [attrs fileSize] > 65536) {
        // Touch modification date so LRU pruning keeps frequently replayed tracks
        [[NSFileManager defaultManager] setAttributes:@{NSFileModificationDate: [NSDate date]} ofItemAtPath:path error:nil];
        return [NSURL fileURLWithPath:path];
    }
    return nil;
}

- (void)cacheStreamURLInBackground:(NSURL *)streamURL {
    if (!streamURL || streamURL.isFileURL) return;
    NSString *ext = streamURL.pathExtension.lowercaseString;
    if ([ext isEqualToString:@"m3u8"] || [streamURL.absoluteString.lowercaseString containsString:@"m3u8"]) return;
    NSString *key = [self cacheKeyForURL:streamURL];
    if (!key) return;
    NSString *destPath = [_cacheDir stringByAppendingPathComponent:key];

    dispatch_async(_ioQueue, ^{
        if ([[NSFileManager defaultManager] fileExistsAtPath:destPath]) return;
        if ([_inFlightKeys containsObject:key]) return;
        [_inFlightKeys addObject:key];

        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.timeoutIntervalForRequest = 10.0;
        cfg.timeoutIntervalForResource = 60.0;
        NSURLSession *dlSession = [NSURLSession sessionWithConfiguration:cfg];
        [[dlSession downloadTaskWithURL:streamURL completionHandler:^(NSURL *tempURL, NSURLResponse *resp, NSError *err) {
            [dlSession finishTasksAndInvalidate];
            NSHTTPURLResponse *http = (NSHTTPURLResponse *)resp;
            BOOL moved = NO;
            NSString *ctRaw = http.allHeaderFields[@"Content-Type"] ?: resp.MIMEType ?: @"";
            NSString *ct = [ctRaw lowercaseString];
            BOOL badMime = ([ct hasPrefix:@"text/"] || [ct containsString:@"json"] || [ct containsString:@"xml"] || [ct containsString:@"html"]);
            if (!err && tempURL && !badMime && !(http && (http.statusCode < 200 || http.statusCode >= 300))) {
                NSFileManager *fm = [NSFileManager defaultManager];
                NSDictionary *attrs = [fm attributesOfItemAtPath:tempURL.path error:nil];
                if (attrs && [attrs fileSize] > 65536 && [attrs fileSize] <= kBCMaxCacheBytes) {
                    NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:tempURL.path];
                    NSData *head = [fh readDataOfLength:4];
                    [fh closeFile];
                    const unsigned char *b = (const unsigned char *)head.bytes;
                    BOOL looksText = (head.length > 0 && (b[0] == '<' || b[0] == '{' || b[0] == '['));
                    if (!looksText) {
                        [fm removeItemAtPath:destPath error:nil];
                        moved = [fm moveItemAtPath:tempURL.path toPath:destPath error:nil];
                    }
                }
            }
            dispatch_async(self->_ioQueue, ^{
                [self->_inFlightKeys removeObject:key];
                if (moved) {
                    [self pruneCacheIfNeeded];
                }
            });
        }] resume];
    });
}

- (void)pruneCacheIfNeeded {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *names = [fm contentsOfDirectoryAtPath:_cacheDir error:nil];
    if (names.count == 0) return;
    NSMutableArray<NSDictionary *> *entries = [NSMutableArray array];
    unsigned long long total = 0;
    for (NSString *n in names) {
        NSString *p = [_cacheDir stringByAppendingPathComponent:n];
        NSDictionary *a = [fm attributesOfItemAtPath:p error:nil];
        if (!a) continue;
        unsigned long long sz = [a fileSize];
        NSDate *dt = a[NSFileModificationDate] ?: [NSDate distantPast];
        total += sz;
        [entries addObject:@{@"path": p, @"size": @(sz), @"date": dt}];
    }
    if (total <= kBCMaxCacheBytes) return;
    [entries sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"date"] compare:b[@"date"]];
    }];
    for (NSDictionary *e in entries) {
        if (total <= kBCMaxCacheBytes) break;
        [fm removeItemAtPath:e[@"path"] error:nil];
        total -= [e[@"size"] unsignedLongLongValue];
    }
}

- (unsigned long long)totalCacheSizeBytes {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *names = [fm contentsOfDirectoryAtPath:_cacheDir error:nil];
    unsigned long long total = 0;
    for (NSString *n in names) {
        NSDictionary *a = [fm attributesOfItemAtPath:[_cacheDir stringByAppendingPathComponent:n] error:nil];
        total += [a fileSize];
    }
    return total;
}

- (NSString *)formattedCacheSize {
    unsigned long long bytes = [self totalCacheSizeBytes];
    if (bytes == 0) return @"Empty";
    return [NSByteCountFormatter stringFromByteCount:(long long)bytes countStyle:NSByteCountFormatterCountStyleFile];
}

- (void)clearCache {
    dispatch_async(_ioQueue, ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        NSArray<NSString *> *names = [fm contentsOfDirectoryAtPath:self->_cacheDir error:nil];
        for (NSString *n in names) {
            [fm removeItemAtPath:[self->_cacheDir stringByAppendingPathComponent:n] error:nil];
        }
    });
}

@end

#pragma mark - BitChord HTTP Addon Client

@interface BCClient : NSObject
+ (instancetype)shared;
+ (nullable NSString *)normalizeManifestURL:(NSString *)rawInput baseURLOut:(NSString * _Nullable * _Nullable)baseURLOut;
- (void)fetchManifest:(NSString *)rawURL completion:(void (^)(BCAddon * _Nullable addon, NSError * _Nullable error))completion;
- (void)fetchManifest:(NSString *)rawURL bypassCache:(BOOL)bypassCache completion:(void (^)(BCAddon * _Nullable addon, NSError * _Nullable error))completion;
- (void)prewarmEnabledAddons;
- (void)searchAddon:(BCAddon *)addon query:(NSString *)query completion:(void (^)(NSArray<BCTrack *> *tracks, NSError * _Nullable error))completion;
- (void)resolveStreamForTrack:(BCTrack *)track completion:(void (^)(NSURL * _Nullable streamURL, NSError * _Nullable error))completion;
@end

@implementation BCClient {
    NSURLSession *_session;
    NSMutableDictionary<NSString *, NSDictionary *> *_manifestCache;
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
        config.timeoutIntervalForRequest = 3.5;
        config.timeoutIntervalForResource = 12.0;
        config.waitsForConnectivity = NO;
        config.HTTPMaximumConnectionsPerHost = 6;
        config.HTTPAdditionalHeaders = @{
            @"User-Agent": kBCUserAgent,
            @"Accept": @"application/json"
        };
        _session = [NSURLSession sessionWithConfiguration:config];
        _manifestCache = [NSMutableDictionary dictionary];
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
    [self performJSONGET:url retriesLeft:1 completion:completion];
}

- (void)performJSONGET:(NSURL *)url retriesLeft:(NSInteger)retriesLeft completion:(void (^)(id _Nullable json, NSError * _Nullable error))completion {
    NSURLSessionDataTask *task = [_session dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (error) {
            if (retriesLeft > 0 && (error.code == NSURLErrorTimedOut || error.code == NSURLErrorNetworkConnectionLost)) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self performJSONGET:url retriesLeft:retriesLeft - 1 completion:completion];
                });
                return;
            }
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
    [self fetchManifest:rawURL bypassCache:NO completion:completion];
}

- (void)fetchManifest:(NSString *)rawURL bypassCache:(BOOL)bypassCache completion:(void (^)(BCAddon * _Nullable, NSError * _Nullable))completion {
    NSString *baseURL = nil;
    NSString *manifestURLString = [BCClient normalizeManifestURL:rawURL baseURLOut:&baseURL];
    if (!manifestURLString || !baseURL) {
        completion(nil, [self errorWithCode:400 message:@"Enter a valid HTTPS addon or /manifest.json URL."]);
        return;
    }

    if (!bypassCache) {
        NSDictionary *cached = _manifestCache[manifestURLString];
        if (cached) {
            NSTimeInterval ts = [cached[@"ts"] doubleValue];
            BCAddon *addon = cached[@"addon"];
            // Reuse cached manifest for 5 minutes to skip an extra HTTP round-trip on every track change.
            if (addon && ([[NSDate date] timeIntervalSince1970] - ts) < 300.0) {
                completion(addon, nil);
                return;
            }
        }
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
        self->_manifestCache[manifestURLString] = @{
            @"addon": addon,
            @"ts": @([[NSDate date] timeIntervalSince1970])
        };
        completion(addon, nil);
    }];
}

- (void)prewarmEnabledAddons {
    if (!BCIsAutoResolveEnabled()) return;
    NSArray<NSString *> *urls = [[BCAddonStore shared] savedManifestURLs];
    for (NSString *u in urls) {
        if (!BCIsAddonEnabled(u)) continue;
        [self fetchManifest:u bypassCache:NO completion:^(BCAddon *addon, NSError *error) {
            // Keep TCP/TLS and manifest cache warm right at app launch.
        }];
    }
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
            for (NSString *artKey in @[@"artwork", @"artworkUrl", @"artwork_url", @"cover", @"coverUrl", @"poster", @"image", @"thumbnail"]) {
                if ([d[artKey] isKindOfClass:[NSString class]] && [d[artKey] length] > 0) {
                    t.artworkURL = d[artKey];
                    break;
                }
            }
            for (NSString *fmtKey in @[@"format", @"codec", @"mimeType", @"mime_type", @"quality", @"container"]) {
                if ([d[fmtKey] isKindOfClass:[NSString class]] && [d[fmtKey] length] > 0) {
                    t.formatLabel = [d[fmtKey] uppercaseString];
                    break;
                }
            }
            if (t.trackID.length > 0 || t.directStreamURL.length > 0) {
                [tracks addObject:t];
            }
        }
        completion(tracks, nil);
    }];
}

static NSString *BCDetectFormatLabel(NSURL *streamURL, NSDictionary * _Nullable meta) {
    if ([meta isKindOfClass:[NSDictionary class]]) {
        for (NSString *key in @[@"format", @"codec", @"mimeType", @"mime_type", @"quality", @"container"]) {
            id v = meta[key];
            if ([v isKindOfClass:[NSString class]] && [(NSString *)v length] > 0) {
                NSString *low = [(NSString *)v lowercaseString];
                if ([low containsString:@"flac"]) return @"FLAC";
                if ([low containsString:@"alac"]) return @"ALAC";
                if ([low containsString:@"wav"]) return @"WAV";
                if ([low containsString:@"aiff"]) return @"AIFF";
                if ([low containsString:@"opus"]) return @"OPUS";
                if ([low containsString:@"ogg"] || [low containsString:@"vorbis"]) return @"OGG";
                if ([low containsString:@"mp3"] || [low containsString:@"mpeg"]) return @"MP3";
                if ([low containsString:@"aac"] || [low containsString:@"mp4"] || [low containsString:@"m4a"]) return @"AAC";
                if ([low containsString:@"m3u8"] || [low containsString:@"hls"]) return @"HLS";
                if ([(NSString *)v length] <= 10) return [(NSString *)v uppercaseString];
            }
        }
    }
    if (streamURL) {
        NSString *ext = streamURL.pathExtension.lowercaseString;
        NSString *full = streamURL.absoluteString.lowercaseString;
        if ([ext isEqualToString:@"flac"] || [full containsString:@".flac"]) return @"FLAC";
        if ([ext isEqualToString:@"alac"] || [full containsString:@".alac"]) return @"ALAC";
        if ([ext isEqualToString:@"wav"]  || [full containsString:@".wav"])  return @"WAV";
        if ([ext isEqualToString:@"aiff"] || [ext isEqualToString:@"aif"])   return @"AIFF";
        if ([ext isEqualToString:@"opus"] || [full containsString:@".opus"]) return @"OPUS";
        if ([ext isEqualToString:@"ogg"]  || [full containsString:@".ogg"])  return @"OGG";
        if ([ext isEqualToString:@"mp3"]  || [full containsString:@".mp3"])  return @"MP3";
        if ([ext isEqualToString:@"m4a"])  return @"M4A";
        if ([ext isEqualToString:@"aac"]  || [full containsString:@".aac"])  return @"AAC";
        if ([ext isEqualToString:@"m3u8"] || [full containsString:@"m3u8"])  return @"HLS";
    }
    return nil;
}

- (void)resolveStreamForTrack:(BCTrack *)track completion:(void (^)(NSURL * _Nullable, NSError * _Nullable))completion {
    if (track.directStreamURL.length > 0) {
        NSURL *u = [NSURL URLWithString:track.directStreamURL];
        if (u) {
            if (track.formatLabel.length == 0) {
                track.formatLabel = BCDetectFormatLabel(u, nil);
            }
            completion(u, nil);
            return;
        }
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
                NSInteger pref = BCPreferredQuality();
                NSDictionary *bestDict = nil;
                NSInteger bestScore = NSIntegerMin;
                for (id candidate in json[@"streams"]) {
                    if (![candidate isKindOfClass:[NSDictionary class]]) continue;
                    NSDictionary *cd = (NSDictionary *)candidate;
                    NSString *cu = [cd[@"url"] isKindOfClass:[NSString class]] ? cd[@"url"] : nil;
                    if (cu.length == 0) continue;
                    NSString *cuLow = cu.lowercaseString;
                    NSString *fmt = BCDetectFormatLabel([NSURL URLWithString:cu], cd) ?: @"";
                    // AVPlayer on iOS cannot play MPEG-DASH (.mpd) manifests natively.
                    if ([fmt isEqualToString:@"DASH"] || [fmt isEqualToString:@"MPD"] ||
                        [cuLow containsString:@".mpd"] || [cuLow containsString:@"format=dash"]) {
                        continue;
                    }
                    BOOL isLossless = ([fmt isEqualToString:@"FLAC"] || [fmt isEqualToString:@"ALAC"] ||
                                       [fmt isEqualToString:@"WAV"] || [fmt isEqualToString:@"AIFF"]);
                    NSInteger bitrate = [cd[@"bitrate"] respondsToSelector:@selector(integerValue)] ? [cd[@"bitrate"] integerValue] : 0;
                    NSInteger score = 0;
                    if (pref == 0) { // Lossless
                        score = (isLossless ? 1000 : 0) + bitrate;
                    } else if (pref == 1) { // High (256-320 kbps lossy preferred)
                        score = (!isLossless ? 500 : 100);
                        if (bitrate >= 192 && bitrate <= 384) score += 400;
                        else if (bitrate > 0 && bitrate < 192) score += 100;
                    } else { // Data Saver (lowest non-zero bitrate / opus / aac)
                        score = (!isLossless ? 500 : 0);
                        if ([fmt isEqualToString:@"OPUS"] || [fmt isEqualToString:@"AAC"]) score += 200;
                        score += (bitrate > 0 ? (1000 - MIN(bitrate, 1000)) : 50);
                    }
                    if (score > bestScore) {
                        bestScore = score;
                        bestDict = cd;
                    }
                }
                if (bestDict && [bestDict[@"url"] isKindOfClass:[NSString class]]) {
                    mediaURL = bestDict[@"url"];
                    NSString *pickedFmt = BCDetectFormatLabel([NSURL URLWithString:mediaURL], bestDict);
                    if (pickedFmt.length > 0) track.formatLabel = pickedFmt;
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
        NSURL *resolved = [NSURL URLWithString:mediaURL];
        NSDictionary *meta = [json isKindOfClass:[NSDictionary class]] ? (NSDictionary *)json : nil;
        if (meta && [meta[@"streams"] isKindOfClass:[NSArray class]]) {
            NSDictionary *first = [meta[@"streams"] firstObject];
            if ([first isKindOfClass:[NSDictionary class]]) meta = first;
        }
        NSString *detected = BCDetectFormatLabel(resolved, meta);
        if (detected.length > 0) {
            track.formatLabel = detected;
        } else if (track.formatLabel.length == 0) {
            track.formatLabel = BCDetectFormatLabel(resolved, nil);
        }
        NSString *resLow = resolved.absoluteString.lowercaseString ?: @"";
        NSString *fmtUp = track.formatLabel.uppercaseString ?: @"";
        if ([fmtUp isEqualToString:@"DASH"] || [fmtUp isEqualToString:@"MPD"] ||
            [resLow containsString:@".mpd"] || [resLow containsString:@"format=dash"]) {
            completion(nil, [self errorWithCode:415 message:@"DASH (.mpd) is not playable by AVPlayer."]);
            return;
        }
        completion(resolved, nil);
    }];
}

@end

#pragma mark - Background Playback Engine (No Modal Pop-Up)

static __weak id gBCActiveMiniPlayer = nil;
static __weak id gBCActiveLiveCommands = nil;
static BOOL gBCSpotifyNativeIsPaused = NO;
static IMP gBCOrigShowPaused = NULL;
static IMP gBCOrigRunCommand = NULL;
static IMP gBCOrigLiveSetPaused = NULL;
static IMP gBCOrigNowPlayingPaused = NULL;
static IMP gBCOrigSetNowPlayingInfo = NULL;
static IMP gBCOrigSetPlaybackState = NULL;
static BOOL gBCAllowNowPlayingWrite = NO;
static BOOL gBCLastSpotifyExplicit = NO;
static id gBCLastSpotifyArtwork = nil;
static NSString *gBCLastNativePauseKey = nil;
static NSTimeInterval gBCLastNativePauseAt = 0;
static NSUInteger gBCWatchdogGen = 0;
static IMP gBCOrigMiniDidMove = NULL;
static IMP gBCOrigMiniStateChanged = NULL;
static NSString *const kBCLastDebugStepKey = @"bc_last_debug_step";
static void BCPreresolveUpcomingFromState(id state);
static NSString *gBCLastResolvedKey = nil;
static NSMutableDictionary<NSString *, NSDictionary *> *gBCPreresolvedByKey = nil;
static NSMutableDictionary<NSString *, NSNumber *> *gBCFailedResolveUntilByKey = nil;
static NSString *gBCLastMiniFallbackPauseKey = nil;
static NSString *gBCTransitionExpectedKey = nil;
static NSString *gBCTransitionOutgoingKey = nil;
static NSTimeInterval gBCTransitionGuardUntil = 0.0;
static NSTimeInterval gBCAutoEndAdvanceUntil = 0.0;
static double gBCLastLyricsClockPos = -10.0;
static NSTimeInterval gBCLastLyricsClockAt = 0.0;
static BOOL gBCInSyntheticStatePush = NO;
static id BCLiveCommandsInstance(void);

static NSMutableArray<NSString *> *gBCLogLines = nil;
static dispatch_queue_t gBCLogQueue = nil;
static NSString *BCLogFilePath(void) {
    static NSString *p = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject ?: NSTemporaryDirectory();
        p = [caches stringByAppendingPathComponent:@"BitChordLog.txt"];
    });
    return p;
}

static void BCLogEnsureInit(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gBCLogQueue = dispatch_queue_create("com.bitchord.log", DISPATCH_QUEUE_SERIAL);
        gBCLogLines = [NSMutableArray array];
        NSString *existing = [NSString stringWithContentsOfFile:BCLogFilePath() encoding:NSUTF8StringEncoding error:nil];
        if (existing.length > 0) {
            NSArray<NSString *> *parts = [existing componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
            for (NSString *line in parts) {
                if (line.length > 0) [gBCLogLines addObject:line];
            }
            if (gBCLogLines.count > 150) {
                [gBCLogLines removeObjectsInRange:NSMakeRange(0, gBCLogLines.count - 150)];
            }
        }
    });
}

static void BCLogEvent(NSString *msg) {
    if (msg.length == 0) return;
    BCLogEnsureInit();
    static NSDateFormatter *fmt = nil;
    static dispatch_once_t fmtOnce;
    dispatch_once(&fmtOnce, ^{
        fmt = [[NSDateFormatter alloc] init];
        fmt.dateFormat = @"HH:mm:ss.SSS";
    });
    NSString *ts = [fmt stringFromDate:[NSDate date]];
    NSString *line = [NSString stringWithFormat:@"[%@] %@", ts, msg];
    NSLog(@"[BitChordAddon] %@", line);
    dispatch_async(gBCLogQueue, ^{
        [gBCLogLines addObject:line];
        if (gBCLogLines.count > 150) {
            [gBCLogLines removeObjectsInRange:NSMakeRange(0, gBCLogLines.count - 150)];
        }
        NSString *joined = [gBCLogLines componentsJoinedByString:@"\n"];
        [joined writeToFile:BCLogFilePath() atomically:YES encoding:NSUTF8StringEncoding error:nil];
    });
}

static NSString *BCLogReadAll(void) {
    BCLogEnsureInit();
    __block NSString *out = nil;
    dispatch_sync(gBCLogQueue, ^{
        out = gBCLogLines.count > 0 ? [gBCLogLines componentsJoinedByString:@"\n"] : @"(No events logged yet)";
    });
    return out;
}

static void BCLogClear(void) {
    BCLogEnsureInit();
    dispatch_async(gBCLogQueue, ^{
        [gBCLogLines removeAllObjects];
        [[NSFileManager defaultManager] removeItemAtPath:BCLogFilePath() error:nil];
    });
}

static void BCDebugStep(NSString *step) {
    if (!step) return;
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setObject:step forKey:kBCLastDebugStepKey];
    BCLogEvent(step);
}

static NSString *BCLastDebugStep(void) {
    return [[NSUserDefaults standardUserDefaults] stringForKey:kBCLastDebugStepKey] ?: @"(none)";
}

static IMP gBCOrigShowChanged = NULL;
static IMP gBCOrigStoreExpectPos = NULL;

@interface BCPlaybackEngine : NSObject
@property (nonatomic, strong, readonly) AVPlayer *player;
@property (nonatomic, strong, readonly, nullable) BCTrack *activeTrack;
@property (nonatomic, assign, readonly) BOOL isAddonActive;
@property (nonatomic, assign, readonly) BOOL isPaused;
@property (nonatomic, strong, readonly, nullable) NSURL *lastStreamURL;
@property (nonatomic, assign, readonly) BOOL lastPlayedFromCache;
@property (nonatomic, copy, nullable) NSString *lastFallbackReason;
+ (instancetype)shared;
- (void)playTrack:(BCTrack *)track streamURL:(NSURL *)streamURL;
- (void)togglePlayPause;
- (void)setPaused:(BOOL)paused;
- (void)stop;
- (void)pauseSpotifyNativeIfNeeded;
- (void)resumeSpotifyNativeIfNeeded;
- (double)currentElapsedSeconds;
- (void)seekToSeconds:(double)seconds;
- (NSDictionary<NSString *, NSString *> *)currentAudioDetails;
- (void)syncMiniPlayerUI;
- (void)updateSystemNowPlayingInfo;
@end

@implementation BCPlaybackEngine {
    UIImage *_cachedArtwork;
    NSString *_cachedArtworkURL;
    id _timeObserver;
    BOOL _remoteCommandsInstalled;
    id _failObserver;
    id _endObserver;
    BOOL _sessionObserversInstalled;
    BOOL _spotifyNativePaused;
    double _pendingSeekTarget;
    NSTimeInterval _pendingSeekAt;
    NSUInteger _seekGen;
    AVPlayer *_fadeOutPlayer;
    NSTimer *_crossfadeTimer;
    NSUInteger _crossfadeStartedForGen;
}

+ (instancetype)shared {
    static BCPlaybackEngine *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[BCPlaybackEngine alloc] init];
    });
    return instance;
}

- (void)installRemoteCommandsIfNeeded {
    if (_remoteCommandsInstalled) return;
    _remoteCommandsInstalled = YES;
    MPRemoteCommandCenter *cc = [MPRemoteCommandCenter sharedCommandCenter];

    __weak typeof(self) weakSelf = self;
    [cc.playCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *event) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s || !s.isAddonActive) return MPRemoteCommandHandlerStatusCommandFailed;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (s.isAddonActive) [s setPaused:NO];
        });
        return MPRemoteCommandHandlerStatusSuccess;
    }];
    [cc.pauseCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *event) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s || !s.isAddonActive) return MPRemoteCommandHandlerStatusCommandFailed;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (s.isAddonActive) [s setPaused:YES];
        });
        return MPRemoteCommandHandlerStatusSuccess;
    }];
    [cc.togglePlayPauseCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *event) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s || !s.isAddonActive) return MPRemoteCommandHandlerStatusCommandFailed;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (s.isAddonActive) [s togglePlayPause];
        });
        return MPRemoteCommandHandlerStatusSuccess;
    }];
    [cc.changePlaybackPositionCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *event) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s || !s.isAddonActive || !s.player) return MPRemoteCommandHandlerStatusCommandFailed;
        MPChangePlaybackPositionCommandEvent *posEvent = (MPChangePlaybackPositionCommandEvent *)event;
        double targetSec = posEvent.positionTime;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (s.isAddonActive) [s seekToSeconds:targetSec];
        });
        return MPRemoteCommandHandlerStatusSuccess;
    }];
    [cc.nextTrackCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *event) {
        __strong typeof(weakSelf) s = weakSelf;
        id mini = gBCActiveMiniPlayer;
        if (!s || !mini || !gBCOrigRunCommand) return MPRemoteCommandHandlerStatusCommandFailed;
        [s stop];
        ((BOOL (*)(id, SEL, NSInteger, NSInteger, void (^)(void)))gBCOrigRunCommand)(
            mini, NSSelectorFromString(@"runCommand:direction:orElse:"), 0, 1, ^{});
        return MPRemoteCommandHandlerStatusSuccess;
    }];
    [cc.previousTrackCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *event) {
        __strong typeof(weakSelf) s = weakSelf;
        id mini = gBCActiveMiniPlayer;
        if (!s || !mini || !gBCOrigRunCommand) return MPRemoteCommandHandlerStatusCommandFailed;
        [s stop];
        ((BOOL (*)(id, SEL, NSInteger, NSInteger, void (^)(void)))gBCOrigRunCommand)(
            mini, NSSelectorFromString(@"runCommand:direction:orElse:"), 0, -1, ^{});
        return MPRemoteCommandHandlerStatusSuccess;
    }];
}

- (void)setRemoteCommandsEnabled:(BOOL)enabled {
    MPRemoteCommandCenter *cc = [MPRemoteCommandCenter sharedCommandCenter];
    cc.playCommand.enabled = enabled;
    cc.pauseCommand.enabled = enabled;
    cc.togglePlayPauseCommand.enabled = enabled;
    cc.changePlaybackPositionCommand.enabled = enabled;
    cc.nextTrackCommand.enabled = enabled;
    cc.previousTrackCommand.enabled = enabled;
}

static NSString *BCSpotifyCurrentArtworkURLString(void) {
    Class storeCls = NSClassFromString(@"SGNowPlayingStore");
    if (!storeCls || ![storeCls respondsToSelector:@selector(shared)]) return nil;
    id store = ((id (*)(id, SEL))objc_msgSend)(storeCls, @selector(shared));
    SEL nowSel = NSSelectorFromString(@"now");
    if (!store || ![store respondsToSelector:nowSel]) return nil;
    id now = ((id (*)(id, SEL))objc_msgSend)(store, nowSel);
    SEL trackSel = NSSelectorFromString(@"track");
    if (!now || ![now respondsToSelector:trackSel]) return nil;
    id spTrack = ((id (*)(id, SEL))objc_msgSend)(now, trackSel);
    SEL imgSel = NSSelectorFromString(@"imageURL");
    if (!spTrack || ![spTrack respondsToSelector:imgSel]) return nil;
    id imgVal = ((id (*)(id, SEL))objc_msgSend)(spTrack, imgSel);
    if ([imgVal isKindOfClass:[NSURL class]]) return ((NSURL *)imgVal).absoluteString;
    if ([imgVal isKindOfClass:[NSString class]]) return (NSString *)imgVal;
    return nil;
}

- (void)fetchArtworkIfNeededForTrack:(BCTrack *)track {
    NSString *artURLString = track.artworkURL;
    if (artURLString.length == 0) {
        artURLString = BCSpotifyCurrentArtworkURLString();
    }
    if (artURLString.length == 0) {
        _cachedArtwork = nil;
        _cachedArtworkURL = nil;
        return;
    }
    if ([_cachedArtworkURL isEqualToString:artURLString] && _cachedArtwork) {
        return;
    }
    _cachedArtwork = nil;
    _cachedArtworkURL = artURLString;
    NSURL *url = [NSURL URLWithString:artURLString];
    if (!url) return;

    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.timeoutIntervalForRequest = 6.0;
    NSURLSession *artSession = [NSURLSession sessionWithConfiguration:cfg];
    __weak typeof(self) weakSelf = self;
    [[artSession dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        [artSession finishTasksAndInvalidate];
        if (err || !data) return;
        UIImage *img = [UIImage imageWithData:data];
        if (!img) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) s = weakSelf;
            if (!s || !s.isAddonActive || ![s->_cachedArtworkURL isEqualToString:artURLString]) return;
            s->_cachedArtwork = img;
            [s updateSystemNowPlayingInfo];
        });
    }] resume];
}

- (void)installAudioSessionObserversIfNeeded {
    if (_sessionObserversInstalled) return;
    _sessionObserversInstalled = YES;
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    __weak typeof(self) weakSelf = self;

    [nc addObserverForName:AVAudioSessionInterruptionNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *note) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s || !s.isAddonActive) return;
        NSUInteger type = [note.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue];
        if (type == AVAudioSessionInterruptionTypeBegan) {
            [s setPaused:YES];
        } else if (type == AVAudioSessionInterruptionTypeEnded) {
            NSUInteger opts = [note.userInfo[AVAudioSessionInterruptionOptionKey] unsignedIntegerValue];
            if (opts & AVAudioSessionInterruptionOptionShouldResume) {
                [s setPaused:NO];
            }
        }
    }];

    [nc addObserverForName:AVAudioSessionRouteChangeNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *note) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s || !s.isAddonActive || s.isPaused) return;
        NSUInteger reason = [note.userInfo[AVAudioSessionRouteChangeReasonKey] unsignedIntegerValue];
        if (reason == AVAudioSessionRouteChangeReasonOldDeviceUnavailable) {
            // Headphones/Bluetooth disconnected: pause cleanly and sync mini-player + Lock Screen.
            [s setPaused:YES];
        }
    }];
}

static void BCNudgeSpotifyClock(double seconds, BOOL force) {
    if (!isfinite(seconds) || seconds < 0.0) return;
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    if (!force && (now - gBCLastLyricsClockAt) < 0.9 && fabs(seconds - gBCLastLyricsClockPos) < 1.2) {
        return;
    }
    Class storeCls = NSClassFromString(@"SGNowPlayingStore");
    if (!storeCls || ![storeCls respondsToSelector:@selector(shared)]) return;
    id store = ((id (*)(id, SEL))objc_msgSend)(storeCls, @selector(shared));
    if (!store) return;
    SEL expectSel = NSSelectorFromString(@"expectPosition:");
    if (gBCOrigStoreExpectPos) {
        @try {
            ((void (*)(id, SEL, double))gBCOrigStoreExpectPos)(store, expectSel, seconds);
            gBCLastLyricsClockPos = seconds;
            gBCLastLyricsClockAt = now;
        } @catch (NSException *ex) {}
    } else if ([store respondsToSelector:expectSel]) {
        @try {
            ((void (*)(id, SEL, double))objc_msgSend)(store, expectSel, seconds);
            gBCLastLyricsClockPos = seconds;
            gBCLastLyricsClockAt = now;
        } @catch (NSException *ex) {}
    }
}

static void BCTellStoreJumpSoon(void) {
    Class storeCls = NSClassFromString(@"SGNowPlayingStore");
    if (!storeCls || ![storeCls respondsToSelector:@selector(shared)]) return;
    id store = ((id (*)(id, SEL))objc_msgSend)(storeCls, @selector(shared));
    SEL sel = NSSelectorFromString(@"tellJumpSoon");
    if (store && [store respondsToSelector:sel]) {
        @try {
            ((void (*)(id, SEL))objc_msgSend)(store, sel);
        } @catch (NSException *ex) {}
    }
}

- (void)advanceToNextTrackFromEnd {
    gBCAutoEndAdvanceUntil = [[NSDate date] timeIntervalSince1970] + 5.0;
    [self stop];
    id live = BCLiveCommandsInstance();
    SEL nextSel = NSSelectorFromString(@"next");
    if (live && [live respondsToSelector:nextSel]) {
        @try {
            BCDebugStep(@"17_end_live_next");
            BCTellStoreJumpSoon();
            ((void (*)(id, SEL))objc_msgSend)(live, nextSel);
            // Ensure playback resumes if native Spotify was explicitly paused for the finished track.
            SEL setPausedSel = NSSelectorFromString(@"setPaused:");
            if (gBCOrigLiveSetPaused) {
                ((void (*)(id, SEL, BOOL))gBCOrigLiveSetPaused)(live, setPausedSel, NO);
            } else if ([live respondsToSelector:setPausedSel]) {
                ((void (*)(id, SEL, BOOL))objc_msgSend)(live, setPausedSel, NO);
            }
            NSString *finishedKey = [gBCLastResolvedKey copy];
            // If Spotify hasn't started playing after a beat and no addon stream took over, retry unpause once.
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if ([BCPlaybackEngine shared].isAddonActive) return;
                if (!BCSpotifyStoreReportsPaused()) return;
                id l2 = BCLiveCommandsInstance();
                if (!l2) return;
                SEL sp = NSSelectorFromString(@"setPaused:");
                if (gBCOrigLiveSetPaused) {
                    @try { ((void (*)(id, SEL, BOOL))gBCOrigLiveSetPaused)(l2, sp, NO); } @catch (NSException *ex) {}
                } else if ([l2 respondsToSelector:sp]) {
                    @try { ((void (*)(id, SEL, BOOL))objc_msgSend)(l2, sp, NO); } @catch (NSException *ex) {}
                }
            });
            // If the track key STILL hasn't changed after 0.65s, live next didn't advance — fall back to mini-player skip.
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.65 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if ([BCPlaybackEngine shared].isAddonActive) return;
                BOOL unchanged = (finishedKey.length > 0 && [gBCLastResolvedKey isEqualToString:finishedKey]);
                if (!unchanged) return;
                id miniFallback = gBCActiveMiniPlayer;
                if (miniFallback && gBCOrigRunCommand) {
                    BCDebugStep(@"17_end_fallback_mini_next");
                    @try {
                        ((BOOL (*)(id, SEL, NSInteger, NSInteger, void (^)(void)))gBCOrigRunCommand)(
                            miniFallback, NSSelectorFromString(@"runCommand:direction:orElse:"), 0, 1, ^{});
                    } @catch (NSException *ex) {}
                }
            });
            return;
        } @catch (NSException *ex) {
            NSLog(@"[BitChordAddon] advanceToNextTrackFromEnd live exception: %@", ex);
        }
    }
    id mini = gBCActiveMiniPlayer;
    if (mini && gBCOrigRunCommand) {
        BCDebugStep(@"17_end_mini_next");
        ((BOOL (*)(id, SEL, NSInteger, NSInteger, void (^)(void)))gBCOrigRunCommand)(
            mini, NSSelectorFromString(@"runCommand:direction:orElse:"), 0, 1, ^{});
    }
}

- (void)cancelCrossfade {
    if (_crossfadeTimer) {
        [_crossfadeTimer invalidate];
        _crossfadeTimer = nil;
    }
    if (_fadeOutPlayer) {
        @try {
            [_fadeOutPlayer pause];
            [_fadeOutPlayer replaceCurrentItemWithPlayerItem:nil];
        } @catch (NSException *ex) {}
        _fadeOutPlayer = nil;
    }
    if (_player && _player.volume < 0.99f) {
        _player.volume = 1.0f;
    }
}

- (void)startEqualPowerCrossfadeWithDuration:(NSTimeInterval)duration {
    if (_crossfadeTimer) {
        [_crossfadeTimer invalidate];
        _crossfadeTimer = nil;
    }
    const NSInteger steps = 20;
    const NSTimeInterval stepInterval = duration / (double)steps;
    __block NSInteger step = 0;
    __weak typeof(self) weakSelf = self;
    _crossfadeTimer = [NSTimer scheduledTimerWithTimeInterval:stepInterval repeats:YES block:^(NSTimer *timer) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s || !s.isAddonActive) {
            [timer invalidate];
            return;
        }
        step++;
        float t = (float)MIN(step, steps) / (float)steps;
        float outVol = cosf(t * (float)M_PI_2);
        float inVol  = sinf(t * (float)M_PI_2);
        if (s->_fadeOutPlayer) s->_fadeOutPlayer.volume = outVol;
        if (s->_player) s->_player.volume = inVol;
        if (step >= steps) {
            [timer invalidate];
            s->_crossfadeTimer = nil;
            if (s->_fadeOutPlayer) {
                @try {
                    [s->_fadeOutPlayer pause];
                    [s->_fadeOutPlayer replaceCurrentItemWithPlayerItem:nil];
                } @catch (NSException *ex) {}
                s->_fadeOutPlayer = nil;
            }
            if (s->_player) s->_player.volume = 1.0f;
        }
    }];
}

- (void)checkAutoMixCrossfadeIfNeeded {
    if (!BCIsCrossfadeEnabled() || !_isAddonActive || _isPaused || !_player) return;
    if (_crossfadeStartedForGen == gBCWatchdogGen) return;
    AVPlayerItem *item = _player.currentItem;
    if (!item || item.status != AVPlayerItemStatusReadyToPlay) return;
    double dur = CMTIME_IS_NUMERIC(item.duration) ? CMTimeGetSeconds(item.duration) : 0.0;
    double cur = CMTIME_IS_NUMERIC(item.currentTime) ? CMTimeGetSeconds(item.currentTime) : 0.0;
    if (!isfinite(dur) || !isfinite(cur) || dur < 20.0) return;
    double remaining = dur - cur;
    if (remaining > 12.0 || remaining < 0.4) return;

    Class storeCls = NSClassFromString(@"SGNowPlayingStore");
    if (!storeCls || ![storeCls respondsToSelector:@selector(shared)]) return;
    id store = ((id (*)(id, SEL))objc_msgSend)(storeCls, @selector(shared));
    if (!store || ![store respondsToSelector:NSSelectorFromString(@"now")]) return;
    id now = ((id (*)(id, SEL))objc_msgSend)(store, NSSelectorFromString(@"now"));
    if (!now || ![now respondsToSelector:NSSelectorFromString(@"ahead")]) return;
    id aheadObj = ((id (*)(id, SEL))objc_msgSend)(now, NSSelectorFromString(@"ahead"));
    if (![aheadObj isKindOfClass:[NSArray class]]) return;
    id nextSP = [(NSArray *)aheadObj firstObject];
    if (!nextSP) return;
    id (*msgObj)(id, SEL) = (id (*)(id, SEL))objc_msgSend;
    NSString *uri = [nextSP respondsToSelector:@selector(uri)] ? msgObj(nextSP, @selector(uri)) : nil;
    NSString *title = [nextSP respondsToSelector:@selector(title)] ? msgObj(nextSP, @selector(title)) : nil;
    NSString *artist = [nextSP respondsToSelector:NSSelectorFromString(@"artistLine")] ? msgObj(nextSP, NSSelectorFromString(@"artistLine")) : nil;
    if (![title isKindOfClass:[NSString class]] || title.length == 0) return;
    NSString *safeArtist = [artist isKindOfClass:[NSString class]] ? artist : @"";
    NSString *nextKey = ([uri isKindOfClass:[NSString class]] && uri.length > 0)
        ? uri
        : [NSString stringWithFormat:@"%@|%@", title, safeArtist];

    NSDictionary *ready = gBCPreresolvedByKey[nextKey];
    if (!ready) {
        // Still have time: make sure upcoming track pre-resolve is kicked off.
        if (remaining > 5.5) {
            BCPreresolveUpcomingFromState(now);
        }
        return;
    }
    if (remaining > 5.5) return;

    BCTrack *nextTrack = ready[@"track"];
    NSURL *nextURL = ready[@"url"];
    if (!nextTrack || !nextURL) return;

    // Guard against trailing show:changed: notifications bouncing back to the outgoing track.
    gBCTransitionOutgoingKey = [gBCLastResolvedKey copy];
    gBCTransitionExpectedKey = [nextKey copy];
    gBCTransitionGuardUntil = [[NSDate date] timeIntervalSince1970] + 12.0;
    gBCLastResolvedKey = [nextKey copy];
    BCDebugStep([NSString stringWithFormat:@"18_automix_crossfade:%@", nextTrack.title ?: @"?"]);

    // Hand off outgoing AVPlayer to _fadeOutPlayer and start incoming lossless stream at 0.0 volume.
    [self cancelCrossfade];
    _fadeOutPlayer = _player;
    _player = nil;

    // Advance Spotify's native UI (playTrack: below pauses native audio cleanly afterward).
    id live = BCLiveCommandsInstance();
    if (live && [live respondsToSelector:NSSelectorFromString(@"next")]) {
        @try {
            BCTellStoreJumpSoon();
            ((void (*)(id, SEL))objc_msgSend)(live, NSSelectorFromString(@"next"));
        } @catch (NSException *ex) {}
    }

    [self playTrack:nextTrack streamURL:nextURL];
    // Record the NEW track's watchdog generation so we don't double-trigger or re-trigger mid-fade.
    _crossfadeStartedForGen = gBCWatchdogGen;
    BCNudgeSpotifyClock(0.0, YES);
    if (_player) {
        _player.volume = 0.0f;
    }
    [self startEqualPowerCrossfadeWithDuration:MIN(5.0, MAX(2.0, remaining))];
    NSString *expectedURI = [gBCTransitionExpectedKey copy];
    NSString *outgoingURI = [gBCTransitionOutgoingKey copy];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (![BCPlaybackEngine shared].isAddonActive) return;
        if (!expectedURI || ![gBCLastResolvedKey isEqualToString:expectedURI]) return;
        Class stCls = NSClassFromString(@"SGNowPlayingStore");
        if (!stCls || ![stCls respondsToSelector:@selector(shared)]) return;
        id st = ((id (*)(id, SEL))objc_msgSend)(stCls, @selector(shared));
        id n = (st && [st respondsToSelector:NSSelectorFromString(@"now")]) ? ((id (*)(id, SEL))objc_msgSend)(st, NSSelectorFromString(@"now")) : nil;
        id trk = (n && [n respondsToSelector:NSSelectorFromString(@"track")]) ? ((id (*)(id, SEL))objc_msgSend)(n, NSSelectorFromString(@"track")) : nil;
        NSString *curURI = (trk && [trk respondsToSelector:@selector(uri)]) ? ((id (*)(id, SEL))objc_msgSend)(trk, @selector(uri)) : nil;
        if (curURI.length > 0 && outgoingURI.length > 0 && [curURI isEqualToString:outgoingURI]) {
            BCDebugStep(@"18c_xfade_retry_mini_next");
            id miniRetry = gBCActiveMiniPlayer;
            if (miniRetry && gBCOrigRunCommand) {
                @try {
                    ((BOOL (*)(id, SEL, NSInteger, NSInteger, void (^)(void)))gBCOrigRunCommand)(
                        miniRetry, NSSelectorFromString(@"runCommand:direction:orElse:"), 0, 1, ^{});
                } @catch (NSException *ex) {}
            }
        }
    });
}

- (void)installTimeAndFailureObserversForItem:(AVPlayerItem *)item {
    if (_timeObserver && _player) {
        @try {
            [_player removeTimeObserver:_timeObserver];
        } @catch (NSException *ex) {
            NSLog(@"[BitChordAddon] removeTimeObserver exception: %@", ex);
        }
        _timeObserver = nil;
    }
    if (_failObserver) {
        [[NSNotificationCenter defaultCenter] removeObserver:_failObserver];
        _failObserver = nil;
    }
    if (_endObserver) {
        [[NSNotificationCenter defaultCenter] removeObserver:_endObserver];
        _endObserver = nil;
    }
    __weak typeof(self) weakSelf = self;
    _timeObserver = [_player addPeriodicTimeObserverForInterval:CMTimeMakeWithSeconds(0.5, 600)
                                                          queue:dispatch_get_main_queue()
                                                     usingBlock:^(CMTime time) {
        __strong typeof(weakSelf) s = weakSelf;
        if (s && s.isAddonActive) {
            if (!s.isPaused && CMTIME_IS_NUMERIC(time)) {
                double sec = CMTimeGetSeconds(time);
                if (isfinite(sec) && sec >= 0.0) {
                    BCNudgeSpotifyClock(sec, NO);
                }
            }
            if (@available(iOS 13.0, *)) {
                MPNowPlayingInfoCenter *npc = [MPNowPlayingInfoCenter defaultCenter];
                MPNowPlayingPlaybackState want = s.isPaused ? MPNowPlayingPlaybackStatePaused : MPNowPlayingPlaybackStatePlaying;
                if (npc.playbackState != want) {
                    gBCAllowNowPlayingWrite = YES;
                    npc.playbackState = want;
                    gBCAllowNowPlayingWrite = NO;
                }
            }
            [s syncMiniPlayerUI];
            [s checkAutoMixCrossfadeIfNeeded];
        }
    }];
    _failObserver = [[NSNotificationCenter defaultCenter]
        addObserverForName:AVPlayerItemFailedToPlayToEndTimeNotification
                    object:item
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *note) {
        __strong typeof(weakSelf) s = weakSelf;
        if (s && s.isAddonActive) {
            // Stream failed mid-start: cleanly fall back instead of hanging.
            [s stop];
        }
    }];
    _endObserver = [[NSNotificationCenter defaultCenter]
        addObserverForName:AVPlayerItemDidPlayToEndTimeNotification
                    object:item
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *note) {
        __strong typeof(weakSelf) s = weakSelf;
        if (s && s.isAddonActive) {
            [s advanceToNextTrackFromEnd];
        }
    }];
}

static BOOL BCSpotifyStoreReportsPaused(void) {
    Class storeCls = NSClassFromString(@"SGNowPlayingStore");
    if (!storeCls) return gBCSpotifyNativeIsPaused;
    SEL sharedSel = NSSelectorFromString(@"shared");
    if (![storeCls respondsToSelector:sharedSel]) return gBCSpotifyNativeIsPaused;
    id store = ((id (*)(id, SEL))objc_msgSend)(storeCls, sharedSel);
    SEL nowSel = NSSelectorFromString(@"now");
    if (!store || ![store respondsToSelector:nowSel]) return gBCSpotifyNativeIsPaused;
    id now = ((id (*)(id, SEL))objc_msgSend)(store, nowSel);
    SEL pausedSel = NSSelectorFromString(@"paused");
    if (!now || ![now respondsToSelector:pausedSel]) return gBCSpotifyNativeIsPaused;
    if (gBCOrigNowPlayingPaused) {
        return ((BOOL (*)(id, SEL))gBCOrigNowPlayingPaused)(now, pausedSel);
    }
    return ((BOOL (*)(id, SEL))objc_msgSend)(now, pausedSel);
}

static id BCLiveCommandsInstance(void) {
    id live = gBCActiveLiveCommands;
    if (live) return live;
    Class cls = NSClassFromString(@"SGRPlayerLiveCommands");
    if (!cls) return nil;
    @try {
        id inst = [[cls alloc] init];
        if (inst && [inst respondsToSelector:NSSelectorFromString(@"setPaused:")]) {
            gBCActiveLiveCommands = inst;
            return inst;
        }
    } @catch (NSException *ex) {
        NSLog(@"[BitChordAddon] SGRPlayerLiveCommands init exception: %@", ex);
    }
    return nil;
}

- (void)pauseSpotifyNativeIfNeeded {
    _spotifyNativePaused = YES;
    if (gBCLastResolvedKey) {
        gBCLastNativePauseKey = [gBCLastResolvedKey copy];
        gBCLastNativePauseAt = [[NSDate date] timeIntervalSince1970];
    }
    BCDebugStep(@"04a_pause_spotify_start");
    id live = BCLiveCommandsInstance();
    SEL setPausedSel = NSSelectorFromString(@"setPaused:");
    if (live && gBCOrigLiveSetPaused) {
        @try {
            // Explicit pause (never a blind toggle) so both streams cannot play at the same time.
            ((void (*)(id, SEL, BOOL))gBCOrigLiveSetPaused)(live, setPausedSel, YES);
            BCDebugStep(@"04b_pause_live_done");
            // Keep native pause quiet — do not blind-toggle SGRMiniPlayer (it flickers Play/Pause while addon plays).
            return;
        } @catch (NSException *ex) {
            BCDebugStep([NSString stringWithFormat:@"04a_live_pause_ex:%@", ex.name]);
            NSLog(@"[BitChordAddon] pauseSpotifyNativeIfNeeded live exception: %@", ex);
        }
    }
    if (live && [live respondsToSelector:setPausedSel]) {
        @try {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(live, setPausedSel, YES);
            BCDebugStep(@"04b_pause_live_direct_done");
            return;
        } @catch (NSException *ex) {
            BCDebugStep([NSString stringWithFormat:@"04a_live_direct_ex:%@", ex.name]);
        }
    }
    // Fallback only if SGRPlayerLiveCommands is unavailable.
    id mini = gBCActiveMiniPlayer;
    if (!mini || !gBCOrigRunCommand || BCSpotifyStoreReportsPaused()) {
        BCDebugStep(live ? @"04_pause_fb_skip_live" : @"04_pause_fb_skip_nolive");
        return;
    }
    @try {
        ((BOOL (*)(id, SEL, NSInteger, NSInteger, void (^)(void)))gBCOrigRunCommand)(
            mini, NSSelectorFromString(@"runCommand:direction:orElse:"), 0, 0, ^{});
    } @catch (NSException *ex) {
        BCDebugStep([NSString stringWithFormat:@"04a_pause_ex:%@", ex.name]);
        NSLog(@"[BitChordAddon] pauseSpotifyNativeIfNeeded exception: %@", ex);
    }
    BCDebugStep(live ? @"04b_pause_fb_live_err" : @"04b_pause_fb_nolive");
}

- (void)resumeSpotifyNativeIfNeeded {
    _spotifyNativePaused = NO;
    _pendingSeekAt = 0;
    _pendingSeekTarget = 0;
    id live = BCLiveCommandsInstance();
    SEL setPausedSel = NSSelectorFromString(@"setPaused:");
    if (live && gBCOrigLiveSetPaused) {
        @try {
            ((void (*)(id, SEL, BOOL))gBCOrigLiveSetPaused)(live, setPausedSel, NO);
            return;
        } @catch (NSException *ex) {
            NSLog(@"[BitChordAddon] resumeSpotifyNativeIfNeeded live exception: %@", ex);
        }
    }
    if (live && [live respondsToSelector:setPausedSel]) {
        @try {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(live, setPausedSel, NO);
            return;
        } @catch (NSException *ex) {}
    }
    id mini = gBCActiveMiniPlayer;
    if (!mini || !gBCOrigRunCommand) return;
    if (!BCSpotifyStoreReportsPaused()) return;
    @try {
        ((BOOL (*)(id, SEL, NSInteger, NSInteger, void (^)(void)))gBCOrigRunCommand)(
            mini, NSSelectorFromString(@"runCommand:direction:orElse:"), 0, 0, ^{});
    } @catch (NSException *ex) {
        NSLog(@"[BitChordAddon] resumeSpotifyNativeIfNeeded exception: %@", ex);
    }
}

- (double)currentElapsedSeconds {
    // Hold the requested seek target briefly so SGRPlayerScrubber doesn't snap back to 0:00 while HTTP FLAC seeks.
    if (_pendingSeekAt > 0 && ([[NSDate date] timeIntervalSince1970] - _pendingSeekAt) < 1.2) {
        return _pendingSeekTarget;
    }
    AVPlayerItem *item = _player.currentItem;
    if (item && CMTIME_IS_NUMERIC(item.currentTime)) {
        double sec = CMTimeGetSeconds(item.currentTime);
        if (sec >= 0 && isfinite(sec)) return sec;
    }
    return 0.0;
}

- (void)seekToSeconds:(double)seconds {
    if (!_isAddonActive || !_player || !isfinite(seconds) || seconds < 0) return;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self seekToSeconds:seconds];
        });
        return;
    }
    _pendingSeekTarget = seconds;
    _pendingSeekAt = [[NSDate date] timeIntervalSince1970];
    NSUInteger mySeekGen = ++_seekGen;
    __weak typeof(self) weakSelf = self;
    // Coalesce rapid drag ticks into one clean HTTP range request so AVPlayer doesn't choke and go silent.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.12 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) s = weakSelf;
        if (!s || !s.isAddonActive || !s.player || s->_seekGen != mySeekGen) return;
        AVPlayerItem *item = s.player.currentItem;
        if (item) {
            @try { [item cancelPendingSeeks]; } @catch (NSException *ex) {}
        }
        CMTime target = CMTimeMakeWithSeconds(seconds, 600);
        // Wider tolerance for uncached HTTP FLAC avoids stalling on mid-frame seeks.
        double tolSec = s->_lastPlayedFromCache ? 0.25 : 1.0;
        CMTime tol = CMTimeMakeWithSeconds(tolSec, 600);
        [s.player seekToTime:target toleranceBefore:tol toleranceAfter:tol completionHandler:^(BOOL finished) {
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) ss = weakSelf;
                if (!ss || !ss.isAddonActive || ss->_seekGen != mySeekGen) return;
                if (finished) {
                    ss->_pendingSeekAt = 0;
                    // Explicitly resume playback after seek so HTTP FLAC doesn't stall silent at rate 0.
                    if (!ss.isPaused && ss.player) {
                        [ss.player play];
                    }
                }
                BCNudgeSpotifyClock(seconds, YES);
                [ss updateSystemNowPlayingInfo];
            });
        }];
    });
}

- (void)playTrack:(BCTrack *)track streamURL:(NSURL *)streamURL {
    if (!track || !streamURL) return;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self playTrack:track streamURL:streamURL];
        });
        return;
    }

    BCDebugStep([NSString stringWithFormat:@"03_play:%@ (%@) from %@", track.title ?: @"?", track.formatLabel ?: @"?", track.addon.name ?: @"?"]);
    [self pauseSpotifyNativeIfNeeded];

    BCDebugStep(@"05_audioSession_start");
    @try {
        [[AVAudioSession sharedInstance] setCategory:AVAudioSessionCategoryPlayback error:nil];
        [[AVAudioSession sharedInstance] setActive:YES error:nil];
    } @catch (NSException *ex) {
        BCDebugStep([NSString stringWithFormat:@"05_audioSession_ex:%@", ex.name]);
    }
    BCDebugStep(@"06_cache_lookup");

    NSURL *cachedURL = [[BCCacheManager shared] cachedFileURLForStreamURL:streamURL];
    NSURL *playbackURL = cachedURL ?: streamURL;
    _lastStreamURL = streamURL;
    _lastPlayedFromCache = (cachedURL != nil);
    BCLogEvent([NSString stringWithFormat:@"cache=%@ url=%@", _lastPlayedFromCache ? @"HIT" : @"MISS", streamURL.host ?: @"?"]);
    // Cache only AFTER AVPlayer verifies the stream decodes cleanly (inside the 6s watchdog pass).
    BCDebugStep(@"07_avplayer_item");
    AVPlayerItem *item = [AVPlayerItem playerItemWithURL:playbackURL];
    if (@available(iOS 10.0, *)) {
        item.preferredForwardBufferDuration = _lastPlayedFromCache ? 0.5 : 1.2;
    }
    if (!_player) {
        _player = [AVPlayer playerWithPlayerItem:item];
        if (@available(iOS 10.0, *)) {
            _player.automaticallyWaitsToMinimizeStalling = YES;
        }
    } else {
        [_player replaceCurrentItemWithPlayerItem:item];
    }

    // Capture Spotify's real native position BEFORE setting _isAddonActive = YES
    // (otherwise our own SGNowPlayingStore -position hook returns 0.0).
    double initialHandoffPos = 0.0;
    if (!BCIsLosslessFirstEnabled()) {
        Class storeCls = NSClassFromString(@"SGNowPlayingStore");
        if (storeCls && [storeCls respondsToSelector:@selector(shared)]) {
            id store = ((id (*)(id, SEL))objc_msgSend)(storeCls, @selector(shared));
            SEL posSel = NSSelectorFromString(@"position");
            if (store && [store respondsToSelector:posSel]) {
                double spPos = ((double (*)(id, SEL))objc_msgSend)(store, posSel);
                if (spPos > 1.5 && spPos < 15.0 && isfinite(spPos)) {
                    initialHandoffPos = spPos;
                }
            }
        }
    }

    _activeTrack = track;
    _isAddonActive = YES;
    _isPaused = NO;
    _pendingSeekTarget = 0;
    _pendingSeekAt = 0;
    BCDebugStep(@"08_observers");
    [self installAudioSessionObserversIfNeeded];
    BCDebugStep(@"09_remote_cmds");
    @try {
        [self installRemoteCommandsIfNeeded];
        [self setRemoteCommandsEnabled:YES];
    } @catch (NSException *ex) {
        BCDebugStep([NSString stringWithFormat:@"09_remote_ex:%@", ex.name]);
    }
    BCDebugStep(@"10_time_obs");
    [self installTimeAndFailureObserversForItem:item];
    BCDebugStep(@"11_artwork");
    [self fetchArtworkIfNeededForTrack:track];
    BCDebugStep(@"12_avplayer_play");
    if (@available(iOS 10.0, *)) {
        [_player playImmediatelyAtRate:1.0f];
    } else {
        [_player play];
    }

    // Apply handoff seek only once the AVPlayerItem reaches readyToPlay so progressive HTTP FLAC
    // doesn't ignore the seek and snap back to 0:01.
    if (initialHandoffPos > 1.5) {
        _pendingSeekTarget = initialHandoffPos;
        _pendingSeekAt = [[NSDate date] timeIntervalSince1970];
        NSUInteger seekGen = gBCWatchdogGen + 1;
        __weak typeof(self) weakSeekSelf = self;
        __block void (^tryHandoffSeek)(NSInteger) = nil;
        __block __weak void (^weakTrySeek)(NSInteger) = nil;
        tryHandoffSeek = ^(NSInteger attemptsLeft) {
            __strong typeof(weakSeekSelf) s = weakSeekSelf;
            if (!s || !s.isAddonActive || gBCWatchdogGen != seekGen) return;
            AVPlayerItem *cur = s.player.currentItem;
            if (cur && cur.status == AVPlayerItemStatusReadyToPlay) {
                CMTime tol = CMTimeMakeWithSeconds(0.5, 600);
                [s.player seekToTime:CMTimeMakeWithSeconds(initialHandoffPos, 600)
                     toleranceBefore:tol
                      toleranceAfter:tol
                   completionHandler:^(BOOL finished) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        __strong typeof(weakSeekSelf) ss = weakSeekSelf;
                        if (!ss || gBCWatchdogGen != seekGen) return;
                        ss->_pendingSeekAt = 0;
                        [ss updateSystemNowPlayingInfo];
                    });
                }];
                return;
            }
            if (attemptsLeft > 0) {
                void (^nextBlock)(NSInteger) = weakTrySeek;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    if (nextBlock) nextBlock(attemptsLeft - 1);
                });
            } else {
                s->_pendingSeekAt = 0;
            }
        };
        weakTrySeek = tryHandoffSeek;
        tryHandoffSeek(15);
    }

    // Startup stall watchdog: if the stream hangs at 0:00 or fails to become ready in 6s,
    // delete a corrupt local cache file (if used) and cleanly fall back to native Spotify.
    NSUInteger myGen = ++gBCWatchdogGen;
    NSString *watchedKey = [gBCLastResolvedKey copy];
    NSURL *watchedPlaybackURL = playbackURL;
    NSURL *watchedOriginalURL = streamURL;
    BOOL watchedFromCache = _lastPlayedFromCache;
    BCTrack *watchedTrack = track;
    __weak typeof(self) weakWatchSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(9.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakWatchSelf) s = weakWatchSelf;
        if (!s || !s.isAddonActive || s.isPaused || gBCWatchdogGen != myGen) return;
        AVPlayerItem *cur = s.player.currentItem;
        if (!cur) return;
        double curSec = CMTIME_IS_NUMERIC(cur.currentTime) ? CMTimeGetSeconds(cur.currentTime) : 0.0;
        BOOL failed = (cur.status == AVPlayerItemStatusFailed);
        BOOL stuck = (cur.status != AVPlayerItemStatusReadyToPlay && curSec < 0.05);
        if (failed || stuck) {
            BCDebugStep(failed ? @"16_watchdog_failed_fb" : @"16_watchdog_stuck_fb");
            NSError *dbgErr = cur.error;
            if (dbgErr) {
                BCLogEvent([NSString stringWithFormat:@"averr(%ld): %@", (long)dbgErr.code, dbgErr.localizedDescription ?: @"?"]);
            }
            if (watchedKey && gBCPreresolvedByKey) {
                // Evict stale/expired CDN URLs (e.g. -1008 resource unavailable) so next attempt fetches a fresh one.
                [gBCPreresolvedByKey removeObjectForKey:watchedKey];
            }
            if (watchedFromCache && watchedPlaybackURL.isFileURL) {
                [[NSFileManager defaultManager] removeItemAtURL:watchedPlaybackURL error:nil];
                // Bad local cache file: retry the live HTTP stream once before falling back to Spotify.
                if (watchedOriginalURL && !watchedOriginalURL.isFileURL && watchedTrack) {
                    s.lastFallbackReason = @"Cleared corrupt cache; retrying live";
                    [s playTrack:watchedTrack streamURL:watchedOriginalURL];
                    return;
                }
            }
            NSError *itemErr = cur.error;
            s.lastFallbackReason = failed ? (itemErr.localizedDescription ?: @"Stream failed to decode") : @"Stream timed out buffering";
            [s stop];
            [s resumeSpotifyNativeIfNeeded];
            return;
        }
        // Refresh Lock Screen / Control Center once decoded duration & elapsed time are known.
        [s updateSystemNowPlayingInfo];
        // Stream verified decoding cleanly — safe to cache to disk now for instant replays.
        if (!watchedFromCache && watchedOriginalURL && !watchedOriginalURL.isFileURL) {
            [[BCCacheManager shared] cacheStreamURLInBackground:watchedOriginalURL];
        }
    });

    BCDebugStep(@"13_now_playing_info");
    [self updateSystemNowPlayingInfo];
    BCDebugStep(@"14_sync_mini_ui");
    [self syncMiniPlayerUI];
    BCPushEffectivePausedToUI(NO);
    BCDebugStep(@"15_playTrack_done");
}

- (void)togglePlayPause {
    [self setPaused:!_isPaused];
}

static void BCPushEffectivePausedToUI(BOOL paused) {
    // Update MiniPlayer directly
    id mini = gBCActiveMiniPlayer;
    if (mini && gBCOrigShowPaused) {
        @try {
            ((void (*)(id, SEL, BOOL))gBCOrigShowPaused)(mini, NSSelectorFromString(@"showPaused:"), paused);
        } @catch (NSException *ex) {}
    }
    // Notify SGNowPlayingStore so Main Player transport button flips Play/Pause immediately.
    Class storeCls = NSClassFromString(@"SGNowPlayingStore");
    if (!storeCls || ![storeCls respondsToSelector:@selector(shared)]) return;
    id store = ((id (*)(id, SEL))objc_msgSend)(storeCls, @selector(shared));
    if (!store) return;
    gBCInSyntheticStatePush = YES;
    @try {
        SEL expectPausedSel = NSSelectorFromString(@"expectPaused:");
        if ([store respondsToSelector:expectPausedSel]) {
            ((BOOL (*)(id, SEL, BOOL))objc_msgSend)(store, expectPausedSel, paused);
        }
        SEL nowSel = NSSelectorFromString(@"now");
        id now = [store respondsToSelector:nowSel] ? ((id (*)(id, SEL))objc_msgSend)(store, nowSel) : nil;
        if (now && gBCOrigShowChanged) {
            ((void (*)(id, SEL, id, NSUInteger))gBCOrigShowChanged)(store, NSSelectorFromString(@"show:changed:"), now, (NSUInteger)0xFFFF);
        }
    } @catch (NSException *ex) {}
    gBCInSyntheticStatePush = NO;
}

- (void)setPaused:(BOOL)paused {
    if (!_isAddonActive || !_player) return;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self setPaused:paused];
        });
        return;
    }
    _isPaused = paused;
    if (paused) {
        [_player pause];
    } else {
        // Re-ensure audio session is active in case Spotify's native pause deactivated it (fixes Lock Screen Play stopping).
        @try {
            [[AVAudioSession sharedInstance] setCategory:AVAudioSessionCategoryPlayback error:nil];
            [[AVAudioSession sharedInstance] setActive:YES error:nil];
        } @catch (NSException *ex) {}
        [_player play];
    }
    BCNudgeSpotifyClock([self currentElapsedSeconds], YES);
    [self updateSystemNowPlayingInfo];
    [self syncMiniPlayerUI];
    BCPushEffectivePausedToUI(paused);
}

static const NSInteger kBCMiniBadgeTag = 0x42434247; // 'BCBG'
static __weak UIView *gBCActiveScrubber = nil;
static IMP gBCOrigScrubberDidMove = NULL;
static IMP gBCOrigScrubberLayout = NULL;

static void BCUpdateMiniPlayerBadge(id miniObj, BOOL show, NSString *addonName, NSString *formatLabel) {
    // Always keep any old mini-player badge hidden — badge belongs on the full-screen player.
    if ([miniObj isKindOfClass:[UIView class]]) {
        UIView *oldMini = [(UIView *)miniObj viewWithTag:kBCMiniBadgeTag];
        if (oldMini) oldMini.hidden = YES;
    }

    UIView *scrubber = gBCActiveScrubber;
    if (![scrubber isKindOfClass:[UIView class]]) return;

    // Defer to AMAudioBadge's frosted Lossless pill if that companion dylib is loaded so badges never overlap.
    BOOL hasAMBadge = (NSClassFromString(@"AMLosslessPillView") != nil);
    UILabel *badge = (UILabel *)[scrubber viewWithTag:kBCMiniBadgeTag];
    if (!show || hasAMBadge) {
        if (badge) badge.hidden = YES;
        return;
    }
    if (!badge) {
        badge = [[UILabel alloc] init];
        badge.tag = kBCMiniBadgeTag;
        badge.font = [UIFont systemFontOfSize:10.0 weight:UIFontWeightSemibold];
        badge.textColor = [UIColor colorWithRed:0.18 green:0.90 blue:0.50 alpha:1.0];
        badge.backgroundColor = [UIColor colorWithWhite:0.12 alpha:0.85];
        badge.textAlignment = NSTextAlignmentCenter;
        badge.layer.cornerRadius = 8.0;
        badge.layer.masksToBounds = YES;
        badge.layer.borderColor = [UIColor colorWithRed:0.18 green:0.90 blue:0.50 alpha:0.5].CGColor;
        badge.layer.borderWidth = 0.75;
        badge.userInteractionEnabled = NO;
        badge.translatesAutoresizingMaskIntoConstraints = NO;
        [scrubber addSubview:badge];
        [NSLayoutConstraint activateConstraints:@[
            [badge.centerXAnchor constraintEqualToAnchor:scrubber.centerXAnchor],
            [badge.bottomAnchor constraintEqualToAnchor:scrubber.bottomAnchor constant:-1.0],
            [badge.heightAnchor constraintEqualToConstant:16.0]
        ]];
    }
    NSString *shortName = addonName.length > 10 ? [NSString stringWithFormat:@"%@…", [addonName substringToIndex:10]] : (addonName ?: @"");
    NSString *label = @"  BC  ";
    if (shortName.length > 0 && formatLabel.length > 0) {
        label = [NSString stringWithFormat:@"  BC · %@ · %@  ", shortName, formatLabel];
    } else if (shortName.length > 0) {
        label = [NSString stringWithFormat:@"  BC · %@  ", shortName];
    } else if (formatLabel.length > 0) {
        label = [NSString stringWithFormat:@"  BC · %@  ", formatLabel];
    }
    if (![badge.text isEqualToString:label]) {
        badge.text = label;
    }
    if (badge.hidden) {
        badge.hidden = NO;
    }
    if (scrubber.subviews.lastObject != badge) {
        [scrubber bringSubviewToFront:badge];
    }
}

- (void)stop {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self stop];
        });
        return;
    }
    gBCWatchdogGen++;
    [self cancelCrossfade];
    if (_timeObserver && _player) {
        @try {
            [_player removeTimeObserver:_timeObserver];
        } @catch (NSException *ex) {
            NSLog(@"[BitChordAddon] removeTimeObserver exception: %@", ex);
        }
        _timeObserver = nil;
    }
    if (_failObserver) {
        @try {
            [[NSNotificationCenter defaultCenter] removeObserver:_failObserver];
        } @catch (NSException *ex) {}
        _failObserver = nil;
    }
    if (_endObserver) {
        @try {
            [[NSNotificationCenter defaultCenter] removeObserver:_endObserver];
        } @catch (NSException *ex) {}
        _endObserver = nil;
    }
    @try {
        [_player pause];
        [_player replaceCurrentItemWithPlayerItem:nil];
    } @catch (NSException *ex) {
        NSLog(@"[BitChordAddon] stop player exception: %@", ex);
    }
    _activeTrack = nil;
    _cachedArtwork = nil;
    _cachedArtworkURL = nil;
    gBCLastSpotifyExplicit = NO;
    gBCLastSpotifyArtwork = nil;
    _isAddonActive = NO;
    _isPaused = YES;
    _spotifyNativePaused = NO;
    _pendingSeekAt = 0;
    _pendingSeekTarget = 0;
    if (_remoteCommandsInstalled) {
        @try {
            [self setRemoteCommandsEnabled:NO];
        } @catch (NSException *ex) {}
    }
    BCUpdateMiniPlayerBadge(gBCActiveMiniPlayer, NO, nil, nil);
    gBCAllowNowPlayingWrite = YES;
    [MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo = nil;
    gBCAllowNowPlayingWrite = NO;
}

- (void)updateSystemNowPlayingInfo {
    if (!_activeTrack) return;
    BOOL showBadge = BCIsShowSourceBadgeEnabled();
    NSString *addonName = _activeTrack.addon.name.length > 0 ? _activeTrack.addon.name : @"BitChord";

    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    info[MPMediaItemPropertyTitle] = _activeTrack.title ?: @"Unknown";
    if (_activeTrack.artist.length > 0) {
        info[MPMediaItemPropertyArtist] = _activeTrack.artist;
    }

    NSString *fmt = _activeTrack.formatLabel;
    NSString *badgeTag = fmt.length > 0 ? [NSString stringWithFormat:@"%@ · %@", addonName, fmt] : addonName;
    if (showBadge) {
        if (_activeTrack.album.length > 0) {
            info[MPMediaItemPropertyAlbumTitle] = [NSString stringWithFormat:@"%@ · %@", _activeTrack.album, badgeTag];
        } else {
            info[MPMediaItemPropertyAlbumTitle] = [NSString stringWithFormat:@"Via %@", badgeTag];
        }
    } else if (_activeTrack.album.length > 0) {
        info[MPMediaItemPropertyAlbumTitle] = _activeTrack.album;
    }

    if (_cachedArtwork && _cachedArtwork.size.width > 0 && _cachedArtwork.size.height > 0) {
        UIImage *artImg = _cachedArtwork;
        info[MPMediaItemPropertyArtwork] = [[MPMediaItemArtwork alloc]
            initWithBoundsSize:artImg.size
            requestHandler:^UIImage *(CGSize size) {
                return artImg;
            }];
    } else if (gBCLastSpotifyArtwork) {
        info[MPMediaItemPropertyArtwork] = gBCLastSpotifyArtwork;
    }

    // Preserve Spotify's [E] explicit badge on the Lock Screen & Control Center.
    BOOL isExplicit = gBCLastSpotifyExplicit;
    if (!isExplicit) {
        Class storeCls = NSClassFromString(@"SGNowPlayingStore");
        if (storeCls && [storeCls respondsToSelector:@selector(shared)]) {
            id store = ((id (*)(id, SEL))objc_msgSend)(storeCls, @selector(shared));
            id now = (store && [store respondsToSelector:NSSelectorFromString(@"now")])
                ? ((id (*)(id, SEL))objc_msgSend)(store, NSSelectorFromString(@"now")) : nil;
            id spTrack = (now && [now respondsToSelector:NSSelectorFromString(@"track")])
                ? ((id (*)(id, SEL))objc_msgSend)(now, NSSelectorFromString(@"track")) : nil;
            SEL expSel = NSSelectorFromString(@"explicitMark");
            if (spTrack && [spTrack respondsToSelector:expSel]) {
                isExplicit = ((BOOL (*)(id, SEL))objc_msgSend)(spTrack, expSel);
            }
        }
    }
    if (isExplicit) {
        info[MPMediaItemPropertyIsExplicit] = @YES;
    }

    AVPlayerItem *item = _player.currentItem;
    if (item) {
        CMTime dur = item.duration;
        if (CMTIME_IS_NUMERIC(dur)) {
            double durSec = CMTimeGetSeconds(dur);
            if (durSec > 0 && isfinite(durSec)) {
                info[MPMediaItemPropertyPlaybackDuration] = @(durSec);
            }
        }
        CMTime cur = item.currentTime;
        if (CMTIME_IS_NUMERIC(cur)) {
            double curSec = CMTimeGetSeconds(cur);
            if (curSec >= 0 && isfinite(curSec)) {
                info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = @(curSec);
            }
        }
    }

    info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = @1.0;
    info[MPNowPlayingInfoPropertyPlaybackRate] = _isPaused ? @0.0 : @1.0;
    gBCAllowNowPlayingWrite = YES;
    MPNowPlayingInfoCenter *npCenter = [MPNowPlayingInfoCenter defaultCenter];
    npCenter.nowPlayingInfo = info;
    if (@available(iOS 13.0, *)) {
        npCenter.playbackState = _isPaused ? MPNowPlayingPlaybackStatePaused : MPNowPlayingPlaybackStatePlaying;
    }
    gBCAllowNowPlayingWrite = NO;
}

- (void)syncMiniPlayerUI {
    id mini = gBCActiveMiniPlayer;
    if (!mini) return;

    if (!_isAddonActive) {
        BCUpdateMiniPlayerBadge(mini, NO, nil, nil);
        return;
    }

    // Update play/pause state using spotifyglass's original SGRMiniPlayer -showPaused:
    if (gBCOrigShowPaused) {
        ((void (*)(id, SEL, BOOL))gBCOrigShowPaused)(mini, NSSelectorFromString(@"showPaused:"), _isPaused);
    }

    // Toggleable compact in-player source badge (does not intercept touches)
    BCUpdateMiniPlayerBadge(mini, BCIsShowSourceBadgeEnabled(), _activeTrack.addon.name, _activeTrack.formatLabel);

    // Note: Do NOT pass SGNowPlayingTrack to SGRMiniPlayer -showTitleOf:.
    // SGRMiniPlayer's _shownTrack is SPTPlayerTrack *, so passing SGNowPlayingTrack *
    // throws an unrecognized-selector crash ~1s into playback. Spotify's mini-player
    // already displays the matching track title, artist, and artwork during auto-resolve.
}

static NSString *BCFormatNameForAudioID(UInt32 formatID) {
    switch (formatID) {
        case kAudioFormatFLAC:           return @"FLAC";
        case kAudioFormatAppleLossless:  return @"ALAC";
        case kAudioFormatLinearPCM:      return @"PCM";
        case kAudioFormatMPEG4AAC:       return @"AAC";
        case kAudioFormatMPEG4AAC_HE:    return @"HE-AAC";
        case kAudioFormatMPEG4AAC_HE_V2: return @"HE-AAC v2";
        case kAudioFormatMPEGLayer3:     return @"MP3";
        case kAudioFormatOpus:           return @"Opus";
        case kAudioFormatAC3:            return @"AC-3 (Dolby Digital)";
        case kAudioFormatEnhancedAC3:    return @"E-AC-3 (Dolby Digital Plus)";
        default: {
            if (formatID == 0) return @"Unknown";
            char cc[5] = {
                (char)((formatID >> 24) & 0xFF),
                (char)((formatID >> 16) & 0xFF),
                (char)((formatID >> 8) & 0xFF),
                (char)(formatID & 0xFF),
                0
            };
            NSString *s = [[NSString stringWithUTF8String:cc] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            return s.length > 0 ? s : @"Unknown";
        }
    }
}

static NSString *BCBitDepthFromASBD(const AudioStreamBasicDescription *asbd) {
    if (!asbd) return @"—";
    if (asbd->mBitsPerChannel > 0) {
        return [NSString stringWithFormat:@"%u-bit", (unsigned int)asbd->mBitsPerChannel];
    }
    if (asbd->mFormatID == kAudioFormatAppleLossless || asbd->mFormatID == kAudioFormatFLAC) {
        switch (asbd->mFormatFlags) {
            case 1: return @"16-bit";
            case 2: return @"20-bit";
            case 3: return @"24-bit";
            case 4: return @"32-bit";
            default: break;
        }
    }
    return @"—";
}

- (NSDictionary<NSString *, NSString *> *)currentAudioDetails {
    NSMutableDictionary<NSString *, NSString *> *info = [NSMutableDictionary dictionary];
    AVPlayerItem *item = _player.currentItem;
    AVAsset *asset = item.asset;

    NSString *codec = nil;
    NSString *sampleRate = nil;
    NSString *bitDepth = nil;
    NSString *channels = nil;
    NSString *bitrate = nil;
    NSString *durationStr = nil;

    // 1. Inspect audio track format description (ASBD) from CoreMedia (only when already loaded to avoid main-thread stalls/crashes during rapid skipping)
    if (asset && item.status == AVPlayerItemStatusReadyToPlay) {
        @try {
            if ([asset statusOfValueForKey:@"tracks" error:nil] == AVKeyValueStatusLoaded) {
                NSArray<AVAssetTrack *> *tracks = [asset tracksWithMediaType:AVMediaTypeAudio];
                AVAssetTrack *audioTrack = tracks.firstObject;
                if (audioTrack && audioTrack.formatDescriptions.count > 0) {
                    CMFormatDescriptionRef fmtDesc = (__bridge CMFormatDescriptionRef)audioTrack.formatDescriptions.firstObject;
                    if (fmtDesc) {
                        const AudioStreamBasicDescription *asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmtDesc);
                        if (asbd) {
                            codec = BCFormatNameForAudioID(asbd->mFormatID);
                            if (asbd->mSampleRate > 0) {
                                double khz = asbd->mSampleRate / 1000.0;
                                if (fabs(khz - round(khz)) < 0.01) {
                                    sampleRate = [NSString stringWithFormat:@"%.0f kHz", khz];
                                } else {
                                    sampleRate = [NSString stringWithFormat:@"%.1f kHz", khz];
                                }
                            }
                            NSString *bd = BCBitDepthFromASBD(asbd);
                            if (![bd isEqualToString:@"—"]) bitDepth = bd;
                            if (asbd->mChannelsPerFrame == 1) channels = @"Mono (1 ch)";
                            else if (asbd->mChannelsPerFrame == 2) channels = @"Stereo (2 ch)";
                            else if (asbd->mChannelsPerFrame > 0) channels = [NSString stringWithFormat:@"%u ch", (unsigned int)asbd->mChannelsPerFrame];
                        }
                    }
                    if (audioTrack.estimatedDataRate > 0) {
                        bitrate = [NSString stringWithFormat:@"%.0f kbps", audioTrack.estimatedDataRate / 1000.0];
                    }
                }
            }
        } @catch (NSException *ex) {
            NSLog(@"[BitChordAddon] currentAudioDetails exception: %@", ex);
        }
    }

    // 2. Fall back to AVPlayerItemAccessLog for live streaming bitrate (prefer indicatedBitrate;
    //    observedBitrate measures burst TCP download speed and can show 40,000+ kbps on fast connections).
    if (!bitrate && item.accessLog.events.count > 0) {
        AVPlayerItemAccessLogEvent *ev = item.accessLog.events.lastObject;
        double bps = ev.indicatedBitrate;
        if (bps > 0 && isfinite(bps) && bps < 10000000.0) {
            bitrate = [NSString stringWithFormat:@"%.0f kbps", bps / 1000.0];
        } else if (ev.indicatedAverageBitrate > 0 && isfinite(ev.indicatedAverageBitrate) && ev.indicatedAverageBitrate < 10000000.0) {
            bitrate = [NSString stringWithFormat:@"%.0f kbps", ev.indicatedAverageBitrate / 1000.0];
        }
    }

    // 3. Duration + fallback average bitrate for local cached files
    double durSec = 0;
    if (item && CMTIME_IS_NUMERIC(item.duration)) {
        durSec = CMTimeGetSeconds(item.duration);
        if (durSec > 0 && isfinite(durSec)) {
            int mins = (int)(durSec / 60.0);
            int secs = (int)fmod(durSec, 60.0);
            durationStr = [NSString stringWithFormat:@"%d:%02d", mins, secs];
        }
    }
    if (!bitrate && _lastPlayedFromCache && durSec > 1.0 && _lastStreamURL) {
        NSURL *cached = [[BCCacheManager shared] cachedFileURLForStreamURL:_lastStreamURL];
        if (cached) {
            NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:cached.path error:nil];
            unsigned long long sz = [attrs fileSize];
            if (sz > 0) {
                double kbps = ((double)sz * 8.0) / durSec / 1000.0;
                bitrate = [NSString stringWithFormat:@"%.0f kbps (avg)", kbps];
            }
        }
    }

    // 4. Container / file type
    NSString *ext = _lastStreamURL.pathExtension.uppercaseString;
    if (ext.length == 0 || ext.length > 5) {
        ext = _activeTrack.formatLabel.length > 0 ? _activeTrack.formatLabel : @"—";
    }
    info[@"container"]   = ext ?: @"—";
    info[@"codec"]       = codec ?: (_activeTrack.formatLabel.length > 0 ? _activeTrack.formatLabel : @"—");
    info[@"sampleRate"]  = sampleRate ?: @"—";
    info[@"bitDepth"]    = bitDepth ?: @"—";
    info[@"channels"]    = channels ?: @"—";
    if (!bitrate && sampleRate && bitDepth && channels) {
        double srHz = 0;
        if ([sampleRate containsString:@"kHz"]) srHz = [sampleRate doubleValue] * 1000.0;
        int bits = [bitDepth intValue];
        int ch = [channels containsString:@"Mono"] ? 1 : 2;
        if (srHz > 0 && bits > 0 && ch > 0) {
            double pcmKbps = (srHz * bits * ch) / 1000.0;
            if ([codec isEqualToString:@"FLAC"] || [codec isEqualToString:@"ALAC"]) {
                // Typical lossless compression ratio (~60–70% of raw PCM bitrate).
                bitrate = [NSString stringWithFormat:@"~%.0f kbps (%@ est.)", pcmKbps * 0.65, codec];
            } else if ([codec isEqualToString:@"PCM"]) {
                bitrate = [NSString stringWithFormat:@"%.0f kbps (PCM)", pcmKbps];
            }
        }
    }
    info[@"bitrate"]     = bitrate ?: @"Live Stream";
    info[@"duration"]    = durationStr ?: @"—";
    return info;
}

@end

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
    gBCSpotifyNativeIsPaused = paused;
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

// - (void)setPaused:(BOOL)paused  [v20@0:8B16]
static void BCHook_liveSetPaused(id self, SEL _cmd, BOOL paused) {
    gBCActiveLiveCommands = self;
    BCPlaybackEngine *engine = [BCPlaybackEngine shared];
    if (engine.isAddonActive) {
        [engine setPaused:paused];
        // Keep native Spotify explicitly paused only if it isn't already paused (avoids re-triggering session/remote side effects).
        if (gBCOrigLiveSetPaused && !BCSpotifyStoreReportsPaused()) {
            ((void (*)(id, SEL, BOOL))gBCOrigLiveSetPaused)(self, _cmd, YES);
        }
        return;
    }
    if (gBCOrigLiveSetPaused) {
        ((void (*)(id, SEL, BOOL))gBCOrigLiveSetPaused)(self, _cmd, paused);
    }
}

#pragma mark - Auto-Resolver (Hooks SGNowPlayingStore -show:changed:)

// (gBCLastResolvedKey & gBCPreresolvedByKey declared near top)
static NSMutableSet<NSString *> *gBCPreresolveInFlight = nil;
static BOOL gBCLosslessFirstPausedForKey = NO;

static NSString *BCCleanTitleForSearch(NSString *rawTitle) {
    if (rawTitle.length == 0) return @"";
    NSString *s = [rawTitle copy];
    // Strip parenthetical/bracketed feat., with, explicit, remaster tags
    NSArray<NSString *> *patterns = @[
        @"\\s*[\\(\\[](?:feat\\.?|ft\\.?|with\\s+|explicit|clean|bonus(?:\\s+track)?|deluxe|remaster(?:ed)?|radio\\s+edit|album\\s+version)[^)\\]]*[\\)\\]]",
        @"\\s*-\\s*(?:from\\s+[\"']?.*|remaster(?:ed)?.*|single\\s+version|radio\\s+edit|bonus\\s+track|explicit|clean)$",
    ];
    for (NSString *pat in patterns) {
        NSRegularExpression *rx = [NSRegularExpression regularExpressionWithPattern:pat options:NSRegularExpressionCaseInsensitive error:nil];
        if (rx) {
            s = [rx stringByReplacingMatchesInString:s options:0 range:NSMakeRange(0, s.length) withTemplate:@""];
        }
    }
    s = [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return s.length > 0 ? s : rawTitle;
}

static NSString *BCPrimaryArtistForSearch(NSString *rawArtist) {
    if (rawArtist.length == 0) return @"";
    NSString *s = [rawArtist copy];
    for (NSString *sep in @[ @",", @"&", @" feat.", @" ft.", @" x ", @" X " ]) {
        NSRange r = [s rangeOfString:sep options:NSCaseInsensitiveSearch];
        if (r.location != NSNotFound && r.location > 0) {
            s = [s substringToIndex:r.location];
        }
    }
    return [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

static NSString *BCNormalizeForMatch(NSString *s) {
    if (s.length == 0) return @"";
    NSString *low = [s.lowercaseString stringByFoldingWithOptions:NSDiacriticInsensitiveSearch locale:[NSLocale currentLocale]];
    NSMutableString *out = [NSMutableString stringWithCapacity:low.length];
    NSCharacterSet *alnum = [NSCharacterSet alphanumericCharacterSet];
    BOOL lastSpace = YES;
    for (NSUInteger i = 0; i < low.length; i++) {
        unichar c = [low characterAtIndex:i];
        if ([alnum characterIsMember:c]) {
            [out appendFormat:@"%C", c];
            lastSpace = NO;
        } else if (!lastSpace) {
            [out appendString:@" "];
            lastSpace = YES;
        }
    }
    return [out stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
}

static NSString *BCBuildSearchQuery(NSString *rawTitle, NSString *rawArtist) {
    NSString *t = BCCleanTitleForSearch(rawTitle);
    NSString *a = BCPrimaryArtistForSearch(rawArtist);
    if (a.length > 0) return [NSString stringWithFormat:@"%@ %@", t, a];
    return t;
}

static BCTrack *BCBestMatchingTrack(NSArray<BCTrack *> *tracks, NSString *rawTitle, NSString *rawArtist) {
    if (tracks.count == 0) return nil;

    NSString *wantTitle = BCNormalizeForMatch(BCCleanTitleForSearch(rawTitle));
    NSString *wantArtist = BCNormalizeForMatch(BCPrimaryArtistForSearch(rawArtist));
    NSString *rawTitleLow = rawTitle.lowercaseString ?: @"";

    NSArray<NSString *> *badTokens = @[
        @"instrumental", @"karaoke", @"slowed", @"reverb", @"sped up",
        @"nightcore", @"8d", @"acapella", @"tribute", @"cover", @"live", @"remix"
    ];

    BCTrack *best = nil;
    NSInteger bestScore = NSIntegerMin;
    for (BCTrack *cand in tracks) {
        NSString *ct = BCNormalizeForMatch(cand.title ?: @"");
        NSString *cc = BCNormalizeForMatch(BCCleanTitleForSearch(cand.title ?: @""));
        NSString *ca = BCNormalizeForMatch(cand.artist ?: @"");
        NSString *candLow = (cand.title ?: @"").lowercaseString;

        if (ct.length == 0 && cc.length == 0) continue;

        NSInteger score = 0;
        BOOL titleMatched = NO;
        if (wantTitle.length > 0) {
            if ([ct isEqualToString:wantTitle] || [cc isEqualToString:wantTitle]) {
                score += 100;
                titleMatched = YES;
            } else if (wantTitle.length >= 3 && [ct containsString:wantTitle]) {
                score += 65;
                titleMatched = YES;
            } else if (cc.length >= 3 && [wantTitle containsString:cc]) {
                score += 55;
                titleMatched = YES;
            } else {
                // Reject completely unrelated titles (prevents e.g. "Thodi Der" matching "Half & Half").
                score -= 100;
            }
        }
        BOOL artistMismatch = NO;
        if (wantArtist.length > 0 && ca.length > 0) {
            if ([ca isEqualToString:wantArtist] ||
                (wantArtist.length >= 3 && [ca containsString:wantArtist]) ||
                (ca.length >= 3 && [wantArtist containsString:ca])) {
                score += 80;
            } else {
                score -= 70;
                artistMismatch = YES;
            }
        }
        // Require a real title match; reject if artist clearly disagrees unless title matched with high confidence.
        if (!titleMatched || (artistMismatch && score < 80)) {
            continue;
        }
        NSString *fmt = (cand.formatLabel ?: @"").uppercaseString;
        if ([fmt containsString:@"FLAC"] || [fmt containsString:@"ALAC"] ||
            [fmt containsString:@"WAV"] || [fmt containsString:@"AIFF"]) {
            score += 20;
        }
        for (NSString *tok in badTokens) {
            if ([candLow containsString:tok] && ![rawTitleLow containsString:tok]) {
                score -= 80;
            }
        }
        if (score > bestScore) {
            bestScore = score;
            best = cand;
        }
    }
    // Only accept candidates that genuinely match (minimum bar 85); otherwise skip to the next addon or native Spotify.
    if (best && bestScore >= 85) {
        return best;
    }
    NSString *scoreStr = (bestScore == NSIntegerMin) ? @"none" : [NSString stringWithFormat:@"%ld", (long)bestScore];
    BCLogEvent([NSString stringWithFormat:@"match_reject:%@ (count=%lu best=%@)", rawTitle ?: @"?", (unsigned long)tracks.count, scoreStr]);
    return nil;
}

static void BCPreresolveEnsureMaps(void) {
    if (!gBCPreresolvedByKey) gBCPreresolvedByKey = [NSMutableDictionary dictionary];
    if (!gBCPreresolveInFlight) gBCPreresolveInFlight = [NSMutableSet set];
}

static void BCPreresolveTrackAtIndex(NSArray<NSString *> *manifestURLs, NSUInteger idx, NSString *trackKey, NSString *title, NSString *artist, NSString *query) {
    if (!BCIsAutoResolveEnabled() || idx >= manifestURLs.count) {
        [gBCPreresolveInFlight removeObject:trackKey];
        return;
    }
    NSString *urlStr = manifestURLs[idx];
    if (!BCIsAddonEnabled(urlStr)) {
        BCPreresolveTrackAtIndex(manifestURLs, idx + 1, trackKey, title, artist, query);
        return;
    }
    [[BCClient shared] fetchManifest:urlStr completion:^(BCAddon *addon, NSError *err) {
        if (!addon || !BCIsAutoResolveEnabled()) {
            BCPreresolveTrackAtIndex(manifestURLs, idx + 1, trackKey, title, artist, query);
            return;
        }
        [[BCClient shared] searchAddon:addon query:query completion:^(NSArray<BCTrack *> *tracks, NSError *searchErr) {
            BCTrack *match = BCBestMatchingTrack(tracks, title, artist);
            if (!match) {
                BCPreresolveTrackAtIndex(manifestURLs, idx + 1, trackKey, title, artist, query);
                return;
            }
            [[BCClient shared] resolveStreamForTrack:match completion:^(NSURL *streamURL, NSError *streamErr) {
                if (!streamURL || streamErr) {
                    BCPreresolveTrackAtIndex(manifestURLs, idx + 1, trackKey, title, artist, query);
                    return;
                }
                BCPreresolveEnsureMaps();
                if (gBCPreresolvedByKey.count > 24) {
                    [gBCPreresolvedByKey removeAllObjects];
                }
                gBCPreresolvedByKey[trackKey] = @{@"track": match, @"url": streamURL, @"ts": @([[NSDate date] timeIntervalSince1970])};
                [gBCPreresolveInFlight removeObject:trackKey];
                // Keep pre-resolve metadata/URL only — do not download a second 40 MB FLAC
                // while the current track is streaming (prevents buffering and unplayed cache entries).
            }];
        }];
    }];
}

static void BCPreresolveUpcomingFromState(id state) {
    if (!BCIsAutoResolveEnabled() || !state) return;
    SEL aheadSel = NSSelectorFromString(@"ahead");
    if (![state respondsToSelector:aheadSel]) return;
    id aheadObj = ((id (*)(id, SEL))objc_msgSend)(state, aheadSel);
    if (![aheadObj isKindOfClass:[NSArray class]]) return;
    NSArray *ahead = (NSArray *)aheadObj;
    if (ahead.count == 0) return;

    NSArray<NSString *> *urls = [[BCAddonStore shared] savedManifestURLs];
    if (urls.count == 0) return;
    BCPreresolveEnsureMaps();
    id (*msgObj)(id, SEL) = (id (*)(id, SEL))objc_msgSend;
    NSUInteger limit = MIN(ahead.count, 3);
    for (NSUInteger i = 0; i < limit; i++) {
        id nextTrack = ahead[i];
        if (!nextTrack) continue;
        NSString *uri = [nextTrack respondsToSelector:@selector(uri)] ? msgObj(nextTrack, @selector(uri)) : nil;
        NSString *title = [nextTrack respondsToSelector:@selector(title)] ? msgObj(nextTrack, @selector(title)) : nil;
        NSString *artist = [nextTrack respondsToSelector:NSSelectorFromString(@"artistLine")] ? msgObj(nextTrack, NSSelectorFromString(@"artistLine")) : nil;
        if (![title isKindOfClass:[NSString class]] || title.length == 0) continue;
        NSString *safeArtist = [artist isKindOfClass:[NSString class]] ? artist : @"";
        NSString *key = ([uri isKindOfClass:[NSString class]] && uri.length > 0)
            ? uri
            : [NSString stringWithFormat:@"%@|%@", title, safeArtist];
        if (gBCPreresolvedByKey[key] || [gBCPreresolveInFlight containsObject:key]) continue;
        [gBCPreresolveInFlight addObject:key];
        NSString *query = BCBuildSearchQuery(title, safeArtist);
        BCPreresolveTrackAtIndex(urls, 0, key, title, safeArtist, query);
    }
}

static void BCAutoResolveTrackAtIndex(NSArray<NSString *> *manifestURLs, NSUInteger idx, NSString *trackKey, NSString *title, NSString *artist, NSString *query) {
    if (!BCIsAutoResolveEnabled()) return;
    if (![gBCLastResolvedKey isEqualToString:trackKey]) return;
    if (idx == 0 && gBCFailedResolveUntilByKey && trackKey.length > 0) {
        NSNumber *until = gBCFailedResolveUntilByKey[trackKey];
        if (until && [[NSDate date] timeIntervalSince1970] < [until doubleValue]) {
            BCLogEvent([NSString stringWithFormat:@"02_neg_cache_skip:%@", title ?: @"?"]);
            if (gBCLosslessFirstPausedForKey) {
                gBCLosslessFirstPausedForKey = NO;
                [[BCPlaybackEngine shared] resumeSpotifyNativeIfNeeded];
            }
            return;
        }
    }
    if (idx >= manifestURLs.count) {
        if (!gBCFailedResolveUntilByKey) gBCFailedResolveUntilByKey = [NSMutableDictionary dictionary];
        if (trackKey.length > 0) {
            gBCFailedResolveUntilByKey[trackKey] = @([[NSDate date] timeIntervalSince1970] + 120.0);
        }
        BCLogEvent([NSString stringWithFormat:@"02_all_addons_failed:%@", title ?: @"?"]);
        // No addon matched or all timed out: if Lossless-first paused Spotify, resume native playback cleanly.
        if (gBCLosslessFirstPausedForKey) {
            gBCLosslessFirstPausedForKey = NO;
            [[BCPlaybackEngine shared] resumeSpotifyNativeIfNeeded];
        }
        return;
    }

    NSString *urlStr = manifestURLs[idx];
    if (!BCIsAddonEnabled(urlStr)) {
        BCAutoResolveTrackAtIndex(manifestURLs, idx + 1, trackKey, title, artist, query);
        return;
    }

    [[BCClient shared] fetchManifest:urlStr completion:^(BCAddon *addon, NSError *err) {
        if (!addon || !BCIsAutoResolveEnabled() || ![gBCLastResolvedKey isEqualToString:trackKey]) {
            if (err) {
                NSString *h = [NSURL URLWithString:urlStr].host ?: urlStr;
                [BCPlaybackEngine shared].lastFallbackReason = [NSString stringWithFormat:@"Manifest %@: %@", h, err.localizedDescription];
                BCLogEvent([NSString stringWithFormat:@"02_err_manifest:%@ (%ld)", h, (long)err.code]);
            }
            BCAutoResolveTrackAtIndex(manifestURLs, idx + 1, trackKey, title, artist, query);
            return;
        }
        [[BCClient shared] searchAddon:addon query:query completion:^(NSArray<BCTrack *> *tracks, NSError *searchErr) {
            if (!BCIsAutoResolveEnabled() || ![gBCLastResolvedKey isEqualToString:trackKey]) return;
            BCTrack *match = BCBestMatchingTrack(tracks, title, artist);
            if (!match) {
                [BCPlaybackEngine shared].lastFallbackReason = searchErr
                    ? [NSString stringWithFormat:@"Search %@: %@", addon.name, searchErr.localizedDescription]
                    : [NSString stringWithFormat:@"No match on %@", addon.name];
                BCLogEvent([NSString stringWithFormat:@"02_err_search:%@ (n=%lu err=%ld)", addon.name ?: @"?", (unsigned long)tracks.count, (long)(searchErr ? searchErr.code : 0)]);
                BCAutoResolveTrackAtIndex(manifestURLs, idx + 1, trackKey, title, artist, query);
                return;
            }
            [[BCClient shared] resolveStreamForTrack:match completion:^(NSURL *streamURL, NSError *streamErr) {
                if (!BCIsAutoResolveEnabled() || ![gBCLastResolvedKey isEqualToString:trackKey]) return;
                if (!streamURL || streamErr) {
                    [BCPlaybackEngine shared].lastFallbackReason = streamErr
                        ? [NSString stringWithFormat:@"Stream %@: %@", addon.name, streamErr.localizedDescription]
                        : [NSString stringWithFormat:@"Empty stream URL from %@", addon.name];
                    BCLogEvent([NSString stringWithFormat:@"02_err_stream:%@ (err=%ld)", addon.name ?: @"?", (long)(streamErr ? streamErr.code : 0)]);
                    // Timeout, 401/403, or dead stream: fall back to the next addon (or Spotify if none remain).
                    BCAutoResolveTrackAtIndex(manifestURLs, idx + 1, trackKey, title, artist, query);
                    return;
                }
                if (idx == 0) {
                    [BCPlaybackEngine shared].lastFallbackReason = nil;
                }
                gBCLosslessFirstPausedForKey = NO;
                BCPreresolveEnsureMaps();
                if (gBCPreresolvedByKey.count > 24) {
                    [gBCPreresolvedByKey removeAllObjects];
                }
                gBCPreresolvedByKey[trackKey] = @{@"track": match, @"url": streamURL, @"ts": @([[NSDate date] timeIntervalSince1970])};
                BCDebugStep([NSString stringWithFormat:@"02_resolved:%@", match.formatLabel ?: @"audio"]);
                // Play directly in the background AVPlayer wired to SGRMiniPlayer (no pop-up sheet).
                [[BCPlaybackEngine shared] playTrack:match streamURL:streamURL];
            }];
        }];
    }];
}

static void BCAutoResolveTrack(NSString *trackKey, NSString *title, NSString *artist) {
    if (!BCIsAutoResolveEnabled()) return;
    BCPreresolveEnsureMaps();
    NSDictionary *ready = gBCPreresolvedByKey[trackKey];
    if (ready) {
        BCTrack *readyTrack = ready[@"track"];
        NSURL *readyURL = ready[@"url"];
        NSTimeInterval savedAt = [ready[@"ts"] doubleValue];
        NSTimeInterval nowTS = [[NSDate date] timeIntervalSince1970];
        if (savedAt > 0 && (nowTS - savedAt) > 600.0) {
            [gBCPreresolvedByKey removeObjectForKey:trackKey];
        } else if (readyTrack && readyURL) {
            gBCLosslessFirstPausedForKey = NO;
            BCDebugStep(@"02_preresolved_hit");
            [[BCPlaybackEngine shared] playTrack:readyTrack streamURL:readyURL];
            return;
        }
    }

    NSArray<NSString *> *manifestURLs = [[BCAddonStore shared] savedManifestURLs];
    if (manifestURLs.count == 0) return;

    NSString *query = BCBuildSearchQuery(title, artist);
    if (query.length == 0) return;

    if (BCIsLosslessFirstEnabled()) {
        gBCLosslessFirstPausedForKey = YES;
        [[BCPlaybackEngine shared] pauseSpotifyNativeIfNeeded];
    } else {
        gBCLosslessFirstPausedForKey = NO;
    }

    BCAutoResolveTrackAtIndex(manifestURLs, 0, trackKey, title, artist ?: @"", query);
}

static void BCHandleNowPlayingState(id state) {
    // Hard gate: zero work and zero network requests unless toggled ON.
    if (!BCIsAutoResolveEnabled() || !state) return;

    // Always read Spotify's REAL native paused state (bypassing our SGNowPlaying -paused hook).
    SEL pausedSel = NSSelectorFromString(@"paused");
    BOOL stateIsPaused = NO;
    if ([state respondsToSelector:pausedSel]) {
        if (gBCOrigNowPlayingPaused) {
            stateIsPaused = ((BOOL (*)(id, SEL))gBCOrigNowPlayingPaused)(state, pausedSel);
        } else {
            stateIsPaused = ((BOOL (*)(id, SEL))objc_msgSend)(state, pausedSel);
        }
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
    NSTimeInterval nowStateTS = [[NSDate date] timeIntervalSince1970];
    BOOL inCrossfadeGuard = (nowStateTS < gBCTransitionGuardUntil && gBCTransitionOutgoingKey.length > 0);
    if (inCrossfadeGuard) {
        if ([key isEqualToString:gBCTransitionOutgoingKey]) {
            // Ignore trailing bounce back to the outgoing track during crossfade handoff.
            BCDebugStep(@"18b_xfade_bounce_blocked");
            return;
        }
        if (gBCTransitionExpectedKey.length > 0 && ![key isEqualToString:gBCTransitionExpectedKey]) {
            // User intentionally skipped to a third track — clear guard and follow them.
            gBCTransitionGuardUntil = 0.0;
            gBCTransitionExpectedKey = nil;
            gBCTransitionOutgoingKey = nil;
        }
    }

    BOOL trackChanged = ![gBCLastResolvedKey isEqualToString:key];

    if (!trackChanged) {
        // Same track: if addon is actively playing and native Spotify started too, pause native.
        BCPlaybackEngine *engine = [BCPlaybackEngine shared];
        BOOL cooledDown = (![gBCLastNativePauseKey isEqualToString:key] || (nowStateTS - gBCLastNativePauseAt) > 15.0);
        if (engine.isAddonActive && !engine.isPaused && !stateIsPaused && !BCSpotifyStoreReportsPaused() && cooledDown) {
            gBCLastNativePauseKey = [key copy];
            gBCLastNativePauseAt = nowStateTS;
            [engine pauseSpotifyNativeIfNeeded];
        }
        return;
    }

    // Track CHANGED: ALWAYS stop the previous addon track immediately, even if native Spotify is paused!
    // This prevents the previous song's Lossless pill/title/audio from lingering over the new track.
    gBCLastResolvedKey = [key copy];
    gBCLosslessFirstPausedForKey = NO;
    if ([BCPlaybackEngine shared].isAddonActive) {
        [[BCPlaybackEngine shared] stop];
    }

    BOOL fromAutoEnd = (nowStateTS < gBCAutoEndAdvanceUntil);
    if (fromAutoEnd) {
        gBCAutoEndAdvanceUntil = 0.0;
    }
    // Only skip resolving if native Spotify is paused AND neither Lossless-first nor an end-of-track auto-advance is active.
    if (stateIsPaused && !BCIsLosslessFirstEnabled() && !fromAutoEnd) {
        return;
    }

    BCDebugStep([NSString stringWithFormat:@"01_resolve:%@ - %@", title ?: @"?", artist ?: @""]);
    BCAutoResolveTrack(key, title, artist ?: @"");
    BCPreresolveUpcomingFromState(state);
}

static IMP gBCOrigStorePosition = NULL;
static IMP gBCOrigStoreRate = NULL;

static BOOL BCHook_nowPlayingPaused(id self, SEL _cmd) {
    BCPlaybackEngine *engine = [BCPlaybackEngine shared];
    if (engine.isAddonActive) {
        return engine.isPaused;
    }
    if (gBCOrigNowPlayingPaused) {
        return ((BOOL (*)(id, SEL))gBCOrigNowPlayingPaused)(self, _cmd);
    }
    return NO;
}

static double BCHook_storePosition(id self, SEL _cmd) {
    BCPlaybackEngine *engine = [BCPlaybackEngine shared];
    if (engine.isAddonActive) {
        return [engine currentElapsedSeconds];
    }
    if (gBCOrigStorePosition) {
        return ((double (*)(id, SEL))gBCOrigStorePosition)(self, _cmd);
    }
    return 0.0;
}

static double BCHook_storeRate(id self, SEL _cmd) {
    BCPlaybackEngine *engine = [BCPlaybackEngine shared];
    if (engine.isAddonActive) {
        return engine.isPaused ? 0.0 : 1.0;
    }
    if (gBCOrigStoreRate) {
        return ((double (*)(id, SEL))gBCOrigStoreRate)(self, _cmd);
    }
    return 0.0;
}

static void BCHook_storeExpectPosition(id self, SEL _cmd, double pos) {
    BCPlaybackEngine *engine = [BCPlaybackEngine shared];
    if (engine.isAddonActive) {
        [engine seekToSeconds:pos];
        return;
    }
    if (gBCOrigStoreExpectPos) {
        ((void (*)(id, SEL, double))gBCOrigStoreExpectPos)(self, _cmd, pos);
    }
}

static void BCHook_showChanged(id self, SEL _cmd, id state, NSUInteger mask) {
    if (gBCOrigShowChanged) {
        ((void (*)(id, SEL, id, NSUInteger))gBCOrigShowChanged)(self, _cmd, state, mask);
    }
    if (gBCInSyntheticStatePush || !BCIsAutoResolveEnabled()) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        BCHandleNowPlayingState(state);
    });
}

static void BCHook_scrubberDidMoveToWindow(id self, SEL _cmd) {
    if (gBCOrigScrubberDidMove) {
        ((void (*)(id, SEL))gBCOrigScrubberDidMove)(self, _cmd);
    }
    if ([self isKindOfClass:[UIView class]]) {
        gBCActiveScrubber = (UIView *)self;
        BCPlaybackEngine *engine = [BCPlaybackEngine shared];
        BCUpdateMiniPlayerBadge(gBCActiveMiniPlayer, engine.isAddonActive && BCIsShowSourceBadgeEnabled(), engine.activeTrack.addon.name, engine.activeTrack.formatLabel);
    }
}

static void BCHook_scrubberLayoutSubviews(id self, SEL _cmd) {
    if (gBCOrigScrubberLayout) {
        ((void (*)(id, SEL))gBCOrigScrubberLayout)(self, _cmd);
    }
    if ([self isKindOfClass:[UIView class]]) {
        gBCActiveScrubber = (UIView *)self;
        BCPlaybackEngine *engine = [BCPlaybackEngine shared];
        BCUpdateMiniPlayerBadge(gBCActiveMiniPlayer, engine.isAddonActive && BCIsShowSourceBadgeEnabled(), engine.activeTrack.addon.name, engine.activeTrack.formatLabel);
    }
}

static void BCHook_setNowPlayingInfo(id self, SEL _cmd, NSDictionary<NSString *, id> *info) {
    // Capture Spotify's native explicit flag & artwork even when blocking its stale 0:01/paused writes.
    if ([info isKindOfClass:[NSDictionary class]]) {
        id expVal = info[MPMediaItemPropertyIsExplicit];
        if ([expVal respondsToSelector:@selector(boolValue)]) {
            gBCLastSpotifyExplicit = [expVal boolValue];
        }
        id artVal = info[MPMediaItemPropertyArtwork];
        if (artVal) {
            gBCLastSpotifyArtwork = artVal;
        }
    }
    // While an addon stream is active, block Spotify's native writes (0:01 / paused)
    // so the Lock Screen and Control Center don't flicker back and forth.
    if ([BCPlaybackEngine shared].isAddonActive && !gBCAllowNowPlayingWrite) {
        return;
    }
    if (gBCOrigSetNowPlayingInfo) {
        ((void (*)(id, SEL, id))gBCOrigSetNowPlayingInfo)(self, _cmd, info);
    }
}

static void BCHook_setPlaybackState(id self, SEL _cmd, MPNowPlayingPlaybackState state) {
    // While an addon stream is active, block Spotify's native playbackState writes
    // so Lock Screen & Control Center never flip Playing -> Paused -> Playing.
    if ([BCPlaybackEngine shared].isAddonActive && !gBCAllowNowPlayingWrite) {
        return;
    }
    if (gBCOrigSetPlaybackState) {
        ((void (*)(id, SEL, MPNowPlayingPlaybackState))gBCOrigSetPlaybackState)(self, _cmd, state);
    }
}

static IMP gBCOrigClockPosition = NULL;
static IMP gBCOrigClockRate = NULL;
static IMP gBCOrigAutoMixStateChanged = NULL;

static double BCHook_clockPosition(id self, SEL _cmd) {
    BCPlaybackEngine *engine = [BCPlaybackEngine shared];
    if (engine.isAddonActive) {
        return [engine currentElapsedSeconds];
    }
    if (gBCOrigClockPosition) {
        return ((double (*)(id, SEL))gBCOrigClockPosition)(self, _cmd);
    }
    return 0.0;
}

static double BCHook_clockRate(id self, SEL _cmd) {
    BCPlaybackEngine *engine = [BCPlaybackEngine shared];
    if (engine.isAddonActive) {
        return engine.isPaused ? 0.0 : 1.0;
    }
    if (gBCOrigClockRate) {
        return ((double (*)(id, SEL))gBCOrigClockRate)(self, _cmd);
    }
    return 0.0;
}

static void BCHook_autoMixStateChanged(id self, SEL _cmd, id state) {
    // Prevent Retrine's built-in AutoMix crossfade from fighting BitChordAddon's dual-AVPlayer crossfade.
    if ([BCPlaybackEngine shared].isAddonActive && BCIsCrossfadeEnabled()) {
        return;
    }
    if (gBCOrigAutoMixStateChanged) {
        ((void (*)(id, SEL, id))gBCOrigAutoMixStateChanged)(self, _cmd, state);
    }
}

static void BCInstallHooks(void) {
    static BOOL installed = NO;
    if (installed) return;

    // 1. Hook SGNowPlayingStore -show:changed:, -position, -rate, -expectPosition:
    Class storeClass = NSClassFromString(@"SGNowPlayingStore");
    if (storeClass) {
        Method m = class_getInstanceMethod(storeClass, NSSelectorFromString(@"show:changed:"));
        if (m) {
            gBCOrigShowChanged = method_getImplementation(m);
            method_setImplementation(m, (IMP)BCHook_showChanged);
        }
        Method mPos = class_getInstanceMethod(storeClass, NSSelectorFromString(@"position"));
        if (mPos) {
            gBCOrigStorePosition = method_getImplementation(mPos);
            method_setImplementation(mPos, (IMP)BCHook_storePosition);
        }
        Method mRate = class_getInstanceMethod(storeClass, NSSelectorFromString(@"rate"));
        if (mRate) {
            gBCOrigStoreRate = method_getImplementation(mRate);
            method_setImplementation(mRate, (IMP)BCHook_storeRate);
        }
        Method mSeek = class_getInstanceMethod(storeClass, NSSelectorFromString(@"expectPosition:"));
        if (mSeek) {
            gBCOrigStoreExpectPos = method_getImplementation(mSeek);
            method_setImplementation(mSeek, (IMP)BCHook_storeExpectPosition);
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

    // 2b. Hook SGRPlayerLiveCommands -setPaused: for explicit native pause/resume (no blind toggle)
    Class liveCmdClass = NSClassFromString(@"SGRPlayerLiveCommands");
    if (liveCmdClass) {
        Method mLivePaused = class_getInstanceMethod(liveCmdClass, NSSelectorFromString(@"setPaused:"));
        if (mLivePaused) {
            gBCOrigLiveSetPaused = method_getImplementation(mLivePaused);
            method_setImplementation(mLivePaused, (IMP)BCHook_liveSetPaused);
        }
    }

    // 2b-2. Hook SGNowPlayingClock -position/-rate so synced lyrics & scrubber follow AVPlayer directly.
    Class clockClass = NSClassFromString(@"SGNowPlayingClock");
    if (clockClass) {
        Method mCPos = class_getInstanceMethod(clockClass, NSSelectorFromString(@"position"));
        if (mCPos) {
            gBCOrigClockPosition = method_getImplementation(mCPos);
            method_setImplementation(mCPos, (IMP)BCHook_clockPosition);
        }
        Method mCRate = class_getInstanceMethod(clockClass, NSSelectorFromString(@"rate"));
        if (mCRate) {
            gBCOrigClockRate = method_getImplementation(mCRate);
            method_setImplementation(mCRate, (IMP)BCHook_clockRate);
        }
    }

    // 2b-3. Hook SGAutoMixCrossfade -playerStateDidChange: so Retrine AutoMix doesn't fight our crossfade.
    Class amxClass = NSClassFromString(@"SGAutoMixCrossfade");
    if (amxClass) {
        Method mAMX = class_getInstanceMethod(amxClass, NSSelectorFromString(@"playerStateDidChange:"));
        if (mAMX) {
            gBCOrigAutoMixStateChanged = method_getImplementation(mAMX);
            method_setImplementation(mAMX, (IMP)BCHook_autoMixStateChanged);
        }
    }

    // 2c. Hook SGNowPlaying -paused so full-screen transport shows Pause (||) while addon audio plays
    Class nowPlayingClass = NSClassFromString(@"SGNowPlaying");
    if (nowPlayingClass) {
        Method mNPPaused = class_getInstanceMethod(nowPlayingClass, NSSelectorFromString(@"paused"));
        if (mNPPaused) {
            gBCOrigNowPlayingPaused = method_getImplementation(mNPPaused);
            method_setImplementation(mNPPaused, (IMP)BCHook_nowPlayingPaused);
        }
    }

    // 2d. Hook MPNowPlayingInfoCenter -setNowPlayingInfo: so native Spotify doesn't overwrite
    // the Lock Screen / Control Center back to 0:01 paused while an addon stream is playing.
    Class npCenterClass = [MPNowPlayingInfoCenter class];
    if (npCenterClass) {
        Method mSetInfo = class_getInstanceMethod(npCenterClass, @selector(setNowPlayingInfo:));
        if (mSetInfo) {
            gBCOrigSetNowPlayingInfo = method_getImplementation(mSetInfo);
            method_setImplementation(mSetInfo, (IMP)BCHook_setNowPlayingInfo);
        }
        if (@available(iOS 13.0, *)) {
            Method mSetState = class_getInstanceMethod(npCenterClass, @selector(setPlaybackState:));
            if (mSetState) {
                gBCOrigSetPlaybackState = method_getImplementation(mSetState);
                method_setImplementation(mSetState, (IMP)BCHook_setPlaybackState);
            }
        }
    }

    // 3. Hook SGRPlayerScrubber so the source badge renders on the full-screen player (not the mini-player)
    Class scrubberClass = NSClassFromString(@"SGRPlayerScrubber");
    if (scrubberClass) {
        Method mScMove = class_getInstanceMethod(scrubberClass, @selector(didMoveToWindow));
        if (mScMove) {
            gBCOrigScrubberDidMove = method_getImplementation(mScMove);
            method_setImplementation(mScMove, (IMP)BCHook_scrubberDidMoveToWindow);
        }
        Method mScLayout = class_getInstanceMethod(scrubberClass, @selector(layoutSubviews));
        if (mScLayout) {
            gBCOrigScrubberLayout = method_getImplementation(mScLayout);
            method_setImplementation(mScLayout, (IMP)BCHook_scrubberLayoutSubviews);
        }
    }

    installed = YES;
}

#pragma mark - UI (Addons, Settings Toggle & Search Sheet)

@interface BCAddonsViewController : UITableViewController <UISearchBarDelegate>
@end

@implementation BCAddonsViewController {
    NSMutableArray<NSString *> *_manifestURLs;
    NSMutableDictionary<NSString *, BCAddon *> *_addonsByURL;
    NSMutableDictionary<NSString *, NSDictionary *> *_healthByURL; // @{@"status": @"ok"|"auth"|"err", @"ms": @123, @"code": @401}
    NSArray<BCTrack *> *_results;
    UISearchBar *_searchBar;
    BOOL _showingSearch;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"BitChord Addons";
    _manifestURLs = [NSMutableArray array];
    _addonsByURL = [NSMutableDictionary dictionary];
    _healthByURL = [NSMutableDictionary dictionary];
    _results = @[];

    if (!self.navigationController || self.navigationController.viewControllers.firstObject == self) {
        self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
            initWithBarButtonSystemItem:UIBarButtonSystemItemClose target:self action:@selector(closeTapped)];
    }
    UIBarButtonItem *addBtn = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemAdd target:self action:@selector(addAddonTapped)];
    UIBarButtonItem *editBtn = [[UIBarButtonItem alloc]
        initWithTitle:@"Edit" style:UIBarButtonItemStylePlain target:self action:@selector(toggleReorderTapped:)];
    self.navigationItem.rightBarButtonItems = @[addBtn, editBtn];

    _searchBar = [[UISearchBar alloc] init];
    _searchBar.placeholder = @"Search configured addons...";
    _searchBar.delegate = self;
    _searchBar.showsCancelButton = YES;
    self.tableView.tableHeaderView = _searchBar;
    [_searchBar sizeToFit];

    UIRefreshControl *rc = [[UIRefreshControl alloc] init];
    [rc addTarget:self action:@selector(reloadSavedAddons) forControlEvents:UIControlEventValueChanged];
    self.refreshControl = rc;

    [self reloadSavedAddons];
}

- (void)toggleReorderTapped:(UIBarButtonItem *)sender {
    BOOL nextEditing = !self.tableView.isEditing;
    [self.tableView setEditing:nextEditing animated:YES];
    sender.title = nextEditing ? @"Done" : @"Edit";
    sender.style = nextEditing ? UIBarButtonItemStyleDone : UIBarButtonItemStylePlain;
}

- (void)closeTapped {
    if (self.navigationController && self.navigationController.viewControllers.count > 1) {
        [self.navigationController popViewControllerAnimated:YES];
    } else if (self.navigationController) {
        [self.navigationController dismissViewControllerAnimated:YES completion:nil];
    } else {
        [self dismissViewControllerAnimated:YES completion:nil];
    }
}

- (void)autoResolveToggled:(UISwitch *)sender {
    BCSetAutoResolveEnabled(sender.isOn);
    if (!sender.isOn) {
        gBCLastResolvedKey = nil;
    }
}

- (void)sourceBadgeToggled:(UISwitch *)sender {
    BCSetShowSourceBadgeEnabled(sender.isOn);
    [[BCPlaybackEngine shared] updateSystemNowPlayingInfo];
    [[BCPlaybackEngine shared] syncMiniPlayerUI];
}

- (void)losslessFirstToggled:(UISwitch *)sender {
    BCSetLosslessFirstEnabled(sender.isOn);
}

- (void)crossfadeToggled:(UISwitch *)sender {
    BCSetCrossfadeEnabled(sender.isOn);
}

- (void)qualityChanged:(UISegmentedControl *)sender {
    BCSetPreferredQuality(sender.selectedSegmentIndex);
}

- (void)reloadSavedAddons {
    [_manifestURLs setArray:[[BCAddonStore shared] savedManifestURLs]];
    [_healthByURL removeAllObjects];
    [self.tableView reloadData];

    NSArray<NSString *> *urlsCopy = [_manifestURLs copy];
    if (urlsCopy.count == 0) {
        [self.refreshControl endRefreshing];
        return;
    }
    __block NSInteger remaining = (NSInteger)urlsCopy.count;
    for (NSString *u in urlsCopy) {
        CFTimeInterval start = CFAbsoluteTimeGetCurrent();
        [[BCClient shared] fetchManifest:u completion:^(BCAddon *addon, NSError *error) {
            NSInteger ms = (NSInteger)llround((CFAbsoluteTimeGetCurrent() - start) * 1000.0);
            if (addon) {
                self->_addonsByURL[u] = addon;
                self->_healthByURL[u] = @{@"status": @"ok", @"ms": @(ms)};
            } else if (error && (error.code == 401 || error.code == 403)) {
                self->_healthByURL[u] = @{@"status": @"auth", @"code": @(error.code), @"ms": @(ms)};
            } else {
                self->_healthByURL[u] = @{@"status": @"err", @"code": @(error ? error.code : 0), @"ms": @(ms)};
            }
            remaining--;
            if (remaining <= 0) {
                [self.refreshControl endRefreshing];
            }
            if (!self->_showingSearch) {
                [self.tableView reloadData];
            }
        }];
    }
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
            [self reloadSavedAddons];
        }];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)showError:(NSString *)msg {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"BitChord Addon"
                                                                   message:msg
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark UISearchBarDelegate

- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar {
    [searchBar resignFirstResponder];
    NSString *query = [searchBar.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (query.length == 0) return;
    if (_manifestURLs.count == 0) {
        [self showError:@"Add a BitChord addon first using the + button."];
        return;
    }

    _showingSearch = YES;
    NSMutableArray<BCTrack *> *allResults = [NSMutableArray array];
    _results = @[];
    [self.tableView reloadData];

    for (NSString *u in _manifestURLs) {
        if (!BCIsAddonEnabled(u)) continue;
        BCAddon *addon = _addonsByURL[u];
        if (!addon) continue;
        [[BCClient shared] searchAddon:addon query:query completion:^(NSArray<BCTrack *> *tracks, NSError *error) {
            if (error) {
                [self showError:[NSString stringWithFormat:@"%@: %@", addon.name, error.localizedDescription]];
                return;
            }
            [allResults addObjectsFromArray:tracks];
            self->_results = [allResults copy];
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
    // Section 0: 0=Auto-resolve, 1=Source badge, 2=Lossless-first, 3=Quality, 4=Clear Cache, (5=Stream Info, 6=Stop Addon Playback)
    if (section == 0) return [BCPlaybackEngine shared].isAddonActive ? 9 : 7;
    return _manifestURLs.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (_showingSearch) return @"Search Results";
    return section == 0 ? @"In-App Playback" : @"Configured Addons (Top = First)";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (!_showingSearch && section == 0) {
        return [NSString stringWithFormat:@"Last playback step: %@\nWhen off, zero addon requests are made. Show source badge displays the active addon and format on the full-screen player and Lock Screen.", BCLastDebugStep()];
    }
    if (!_showingSearch && section == 1) {
        return @"Tap an addon to enable/disable it. Pull down to refresh health dots. Tap Edit to reorder priority.";
    }
    return nil;
}

- (UIView *)healthDotWithColor:(UIColor *)color {
    UIView *dot = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 10, 10)];
    dot.backgroundColor = color;
    dot.layer.cornerRadius = 5.0;
    return dot;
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
        } else if (indexPath.row == 1) {
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            cell.textLabel.text = @"Show source badge";
            UISwitch *toggle = [[UISwitch alloc] init];
            toggle.on = BCIsShowSourceBadgeEnabled();
            [toggle addTarget:self action:@selector(sourceBadgeToggled:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = toggle;
            return cell;
        } else if (indexPath.row == 2) {
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            cell.textLabel.text = @"Lossless-first mode";
            UISwitch *toggle = [[UISwitch alloc] init];
            toggle.on = BCIsLosslessFirstEnabled();
            [toggle addTarget:self action:@selector(losslessFirstToggled:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = toggle;
            return cell;
        } else if (indexPath.row == 3) {
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            cell.textLabel.text = @"Crossfade (AutoMix)";
            UISwitch *toggle = [[UISwitch alloc] init];
            toggle.on = BCIsCrossfadeEnabled();
            [toggle addTarget:self action:@selector(crossfadeToggled:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = toggle;
            return cell;
        } else if (indexPath.row == 4) {
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            cell.textLabel.text = @"Quality";
            UISegmentedControl *seg = [[UISegmentedControl alloc] initWithItems:@[@"Lossless", @"High", @"Data"]];
            seg.selectedSegmentIndex = BCPreferredQuality();
            [seg addTarget:self action:@selector(qualityChanged:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = seg;
            return cell;
        } else if (indexPath.row == 5) {
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
            cell.textLabel.text = @"Clear Audio Cache";
            cell.detailTextLabel.text = [[BCCacheManager shared] formattedCacheSize];
            return cell;
        } else if (indexPath.row == 6) {
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
            cell.textLabel.text = @"Playback Log";
            cell.detailTextLabel.text = @"View / Copy";
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            return cell;
        } else if (indexPath.row == 7) {
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
            BCPlaybackEngine *engine = [BCPlaybackEngine shared];
            cell.textLabel.text = @"Stream Info";
            cell.detailTextLabel.text = engine.lastPlayedFromCache ? @"Disk Cache" : @"Live Stream";
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            return cell;
        } else {
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
            BCTrack *active = [BCPlaybackEngine shared].activeTrack;
            cell.textLabel.text = @"Stop Addon Playback";
            cell.textLabel.textColor = [UIColor systemRedColor];
            if (active.title.length > 0) {
                NSString *srcName = active.addon.name.length > 0 ? active.addon.name : @"BitChord";
                NSString *fmt = active.formatLabel.length > 0 ? [NSString stringWithFormat:@" · %@", active.formatLabel] : @"";
                cell.detailTextLabel.text = [NSString stringWithFormat:@"Playing %@ · %@%@", active.title, srcName, fmt];
            }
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
        cell.accessoryView = nil;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    } else {
        if (indexPath.row >= (NSInteger)_manifestURLs.count) return cell;
        NSString *u = _manifestURLs[indexPath.row];
        BCAddon *a = _addonsByURL[u];
        NSDictionary *h = _healthByURL[u];
        BOOL enabled = BCIsAddonEnabled(u);
        cell.textLabel.text = a ? a.name : ([NSURL URLWithString:u].host ?: u);
        cell.textLabel.textColor = enabled ? [UIColor labelColor] : [UIColor secondaryLabelColor];
        if (!enabled) {
            cell.detailTextLabel.text = @"Disabled (tap to enable)";
            cell.accessoryView = [self healthDotWithColor:[UIColor systemGrayColor]];
        } else if (h) {
            NSString *status = h[@"status"];
            NSInteger ms = [h[@"ms"] integerValue];
            if ([status isEqualToString:@"ok"]) {
                cell.detailTextLabel.text = [NSString stringWithFormat:@"v%@ • %ld ms", a.version ?: @"?", (long)ms];
                cell.accessoryView = [self healthDotWithColor:[UIColor systemGreenColor]];
            } else if ([status isEqualToString:@"auth"]) {
                cell.detailTextLabel.text = [NSString stringWithFormat:@"HTTP %@ • Set Auth v1 Off/Log-only", h[@"code"]];
                cell.accessoryView = [self healthDotWithColor:[UIColor systemOrangeColor]];
            } else {
                cell.detailTextLabel.text = [NSString stringWithFormat:@"Offline / Error (%ld ms)", (long)ms];
                cell.accessoryView = [self healthDotWithColor:[UIColor systemRedColor]];
            }
        } else {
            cell.detailTextLabel.text = @"Checking…";
            cell.accessoryView = [self healthDotWithColor:[UIColor systemGrayColor]];
        }
        cell.accessoryType = UITableViewCellAccessoryNone;
        cell.editingAccessoryView = nil;
        cell.showsReorderControl = YES;
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (!_showingSearch && indexPath.section == 0 && indexPath.row == 5) {
        [[BCCacheManager shared] clearCache];
        __weak UITableView *weakTV = tableView;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            UITableView *tv = weakTV;
            if (tv && tv.window && [tv numberOfSections] > indexPath.section && [tv numberOfRowsInSection:indexPath.section] > indexPath.row) {
                [tv reloadRowsAtIndexPaths:@[indexPath] withRowAnimation:UITableViewRowAnimationAutomatic];
            }
        });
        return;
    }
    if (!_showingSearch && indexPath.section == 0 && indexPath.row == 6) {
        NSString *logText = BCLogReadAll();
        UIAlertController *logVC = [UIAlertController alertControllerWithTitle:@"Playback Log"
                                                                       message:logText
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [logVC addAction:[UIAlertAction actionWithTitle:@"Copy All" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            [UIPasteboard generalPasteboard].string = logText;
        }]];
        [logVC addAction:[UIAlertAction actionWithTitle:@"Clear Log" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
            BCLogClear();
        }]];
        [logVC addAction:[UIAlertAction actionWithTitle:@"Done" style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:logVC animated:YES completion:nil];
        return;
    }
    if (!_showingSearch && indexPath.section == 0 && indexPath.row == 7) {
        NSString *(^buildMsg)(void) = ^NSString * {
            BCPlaybackEngine *engine = [BCPlaybackEngine shared];
            BCTrack *t = engine.activeTrack;
            NSString *host = engine.lastStreamURL.host ?: @"(none)";
            NSString *source = engine.lastPlayedFromCache ? @"Local Disk Cache" : @"Live Stream";
            NSString *fmt = t.formatLabel.length > 0 ? t.formatLabel : @"Unknown";
            NSString *fallback = engine.lastFallbackReason.length > 0 ? engine.lastFallbackReason : @"None";
            NSDictionary<NSString *, NSString *> *d = [engine currentAudioDetails];
            return [NSString stringWithFormat:
                    @"Track: %@\nAddon: %@\n\nFile / Container: %@\nCodec: %@\nBitrate: %@\nSample Rate: %@\nBit Depth: %@\nChannels: %@\nDuration: %@\n\nDelivery: %@\nHost: %@\nLast fallback: %@",
                    t.title ?: @"Unknown",
                    t.addon.name ?: @"BitChord",
                    d[@"container"] ?: fmt,
                    d[@"codec"] ?: fmt,
                    d[@"bitrate"] ?: @"—",
                    d[@"sampleRate"] ?: @"—",
                    d[@"bitDepth"] ?: @"—",
                    d[@"channels"] ?: @"—",
                    d[@"duration"] ?: @"—",
                    source,
                    host,
                    fallback];
        };
        UIAlertController *info = [UIAlertController alertControllerWithTitle:@"Stream Info"
                                                                      message:buildMsg()
                                                               preferredStyle:UIAlertControllerStyleAlert];
        __weak UIAlertController *weakInfo = info;
        NSTimer *liveTimer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *timer) {
            UIAlertController *strongInfo = weakInfo;
            if (!strongInfo || !strongInfo.presentingViewController) {
                [timer invalidate];
                return;
            }
            strongInfo.message = buildMsg();
        }];
        [info addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            [liveTimer invalidate];
        }]];
        [self presentViewController:info animated:YES completion:nil];
        return;
    }
    if (!_showingSearch && indexPath.section == 0 && indexPath.row == 8) {
        [[BCPlaybackEngine shared] stop];
        [tableView reloadSections:[NSIndexSet indexSetWithIndex:0] withRowAnimation:UITableViewRowAnimationAutomatic];
        return;
    }
    if (!_showingSearch && indexPath.section == 1 && !tableView.isEditing) {
        if (indexPath.row < 0 || indexPath.row >= (NSInteger)_manifestURLs.count) return;
        NSString *u = _manifestURLs[indexPath.row];
        BCSetAddonEnabled(u, !BCIsAddonEnabled(u));
        if ([tableView numberOfSections] > 1 && [tableView numberOfRowsInSection:1] > indexPath.row) {
            [tableView reloadRowsAtIndexPaths:@[indexPath] withRowAnimation:UITableViewRowAnimationAutomatic];
        } else {
            [tableView reloadData];
        }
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
        if (self.navigationController && self.navigationController.viewControllers.firstObject != self) {
            [self.navigationController popViewControllerAnimated:YES];
        } else {
            [self dismissViewControllerAnimated:YES completion:nil];
        }
    }];
}

- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath {
    return !_showingSearch && indexPath.section == 1;
}

- (BOOL)tableView:(UITableView *)tableView canMoveRowAtIndexPath:(NSIndexPath *)indexPath {
    return !_showingSearch && indexPath.section == 1;
}

- (UITableViewCellEditingStyle)tableView:(UITableView *)tableView editingStyleForRowAtIndexPath:(NSIndexPath *)indexPath {
    return (!_showingSearch && indexPath.section == 1) ? UITableViewCellEditingStyleDelete : UITableViewCellEditingStyleNone;
}

- (BOOL)tableView:(UITableView *)tableView shouldIndentWhileEditingRowAtIndexPath:(NSIndexPath *)indexPath {
    return (!_showingSearch && indexPath.section == 1);
}

- (NSIndexPath *)tableView:(UITableView *)tableView targetIndexPathForMoveFromRowAtIndexPath:(NSIndexPath *)sourceIndexPath toProposedIndexPath:(NSIndexPath *)proposedDestinationIndexPath {
    // Keep dragged addon rows strictly inside section 1 (Configured Addons).
    if (proposedDestinationIndexPath.section != 1) {
        NSInteger row = proposedDestinationIndexPath.section < 1 ? 0 : MAX(0, (NSInteger)_manifestURLs.count - 1);
        return [NSIndexPath indexPathForRow:row inSection:1];
    }
    return proposedDestinationIndexPath;
}

- (void)tableView:(UITableView *)tableView moveRowAtIndexPath:(NSIndexPath *)sourceIndexPath toIndexPath:(NSIndexPath *)destinationIndexPath {
    if (_showingSearch || sourceIndexPath.section != 1 || destinationIndexPath.section != 1) return;
    if (sourceIndexPath.row == destinationIndexPath.row) return;
    if (sourceIndexPath.row >= (NSInteger)_manifestURLs.count || destinationIndexPath.row >= (NSInteger)_manifestURLs.count) return;
    NSString *moved = _manifestURLs[sourceIndexPath.row];
    [_manifestURLs removeObjectAtIndex:sourceIndexPath.row];
    [_manifestURLs insertObject:moved atIndex:destinationIndexPath.row];
    [[BCAddonStore shared] saveManifestURLs:[_manifestURLs copy]];
}

- (void)tableView:(UITableView *)tableView commitEditingStyle:(UITableViewCellEditingStyle)editingStyle forRowAtIndexPath:(NSIndexPath *)indexPath {
    if (editingStyle == UITableViewCellEditingStyleDelete && !_showingSearch && indexPath.section == 1) {
        if (indexPath.row < 0 || indexPath.row >= (NSInteger)_manifestURLs.count) return;
        NSString *u = _manifestURLs[indexPath.row];
        [[BCAddonStore shared] removeManifestURL:u];
        [_manifestURLs removeObjectAtIndex:indexPath.row];
        [_addonsByURL removeObjectForKey:u];
        [_healthByURL removeObjectForKey:u];
        [tableView deleteRowsAtIndexPaths:@[indexPath] withRowAnimation:UITableViewRowAnimationAutomatic];
    }
}

@end

#pragma mark - Retrine Settings Integration (SGRootPage DataSource/Delegate)

static IMP gBCOrigNumSections = NULL;
static IMP gBCOrigNumRows = NULL;
static IMP gBCOrigHeaderHeight = NULL;
static IMP gBCOrigHeaderView = NULL;
static IMP gBCOrigFooterHeight = NULL;
static IMP gBCOrigRowHeight = NULL;
static IMP gBCOrigCellForRow = NULL;
static IMP gBCOrigDidSelect = NULL;
static IMP gBCOrigDidHighlight = NULL;
static IMP gBCOrigRowAt = NULL;
static IMP gBCOrigRoundTop = NULL;
static IMP gBCOrigHidesSection = NULL;
static IMP gBCOrigContextMenu = NULL;
static IMP gBCOrigRoundVisible = NULL;

static BOOL BCIsRootPage(id obj) {
    Class rootCls = NSClassFromString(@"SGRootPage");
    return rootCls && [obj isKindOfClass:rootCls];
}

static NSInteger BCOrigSectionCount(id self, UITableView *tv) {
    if (!gBCOrigNumSections) return 0;
    return ((NSInteger (*)(id, SEL, id))gBCOrigNumSections)(self, @selector(numberOfSectionsInTableView:), tv);
}

static BOOL BCIsMySection(id self, UITableView *tv, NSInteger sec) {
    if (!BCIsRootPage(self)) return NO;
    return sec == BCOrigSectionCount(self, tv);
}

static NSInteger BCHook_numSections(id self, SEL _cmd, UITableView *tv) {
    NSInteger base = BCOrigSectionCount(self, tv);
    return BCIsRootPage(self) ? base + 1 : base;
}

static NSInteger BCHook_numRows(id self, SEL _cmd, UITableView *tv, NSInteger sec) {
    if (BCIsMySection(self, tv, sec)) return 1;
    if (gBCOrigNumRows) {
        return ((NSInteger (*)(id, SEL, id, NSInteger))gBCOrigNumRows)(self, _cmd, tv, sec);
    }
    return 0;
}

static CGFloat BCHook_headerHeight(id self, SEL _cmd, UITableView *tv, NSInteger sec) {
    if (BCIsMySection(self, tv, sec)) return 32.0;
    if (gBCOrigHeaderHeight) {
        return ((CGFloat (*)(id, SEL, id, NSInteger))gBCOrigHeaderHeight)(self, _cmd, tv, sec);
    }
    return 0.0;
}

static UIView *BCHook_headerView(id self, SEL _cmd, UITableView *tv, NSInteger sec) {
    if (BCIsMySection(self, tv, sec)) {
        UIView *wrap = [[UIView alloc] initWithFrame:CGRectMake(0, 0, tv.bounds.size.width, 32.0)];
        UILabel *lbl = [[UILabel alloc] initWithFrame:CGRectMake(28.0, 10.0, tv.bounds.size.width - 56.0, 18.0)];
        lbl.text = @"BITCHORD";
        lbl.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightMedium];
        lbl.textColor = [UIColor colorWithWhite:0.62 alpha:1.0];
        lbl.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        [wrap addSubview:lbl];
        return wrap;
    }
    if (gBCOrigHeaderView) {
        return ((UIView *(*)(id, SEL, id, NSInteger))gBCOrigHeaderView)(self, _cmd, tv, sec);
    }
    return nil;
}

static CGFloat BCHook_footerHeight(id self, SEL _cmd, UITableView *tv, NSInteger sec) {
    if (BCIsMySection(self, tv, sec)) return 14.0;
    if (gBCOrigFooterHeight) {
        return ((CGFloat (*)(id, SEL, id, NSInteger))gBCOrigFooterHeight)(self, _cmd, tv, sec);
    }
    return 0.0;
}

static CGFloat BCHook_rowHeight(id self, SEL _cmd, UITableView *tv, NSIndexPath *ip) {
    if (BCIsMySection(self, tv, ip.section)) return 62.0;
    if (gBCOrigRowHeight) {
        return ((CGFloat (*)(id, SEL, id, id))gBCOrigRowHeight)(self, _cmd, tv, ip);
    }
    return UITableViewAutomaticDimension;
}

static UITableViewCell *BCHook_cellForRow(id self, SEL _cmd, UITableView *tv, NSIndexPath *ip) {
    if (BCIsMySection(self, tv, ip.section)) {
        static NSString *cid = @"BCSettingsCardCell";
        UITableViewCell *cell = [tv dequeueReusableCellWithIdentifier:cid];
        if (!cell) {
            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:cid];
            cell.backgroundColor = [UIColor clearColor];
            cell.contentView.backgroundColor = [UIColor clearColor];
            cell.selectionStyle = UITableViewCellSelectionStyleNone;

            UIView *card = [[UIView alloc] init];
            card.tag = 101;
            card.backgroundColor = [UIColor colorWithWhite:0.11 alpha:0.95];
            card.layer.cornerRadius = 26.0;
            card.layer.borderWidth = 0.0;
            card.translatesAutoresizingMaskIntoConstraints = NO;
            [cell.contentView addSubview:card];

            UIView *iconBox = [[UIView alloc] init];
            iconBox.backgroundColor = [UIColor colorWithRed:0.35 green:0.34 blue:0.84 alpha:1.0];
            iconBox.layer.cornerRadius = 9.0;
            iconBox.translatesAutoresizingMaskIntoConstraints = NO;
            [card addSubview:iconBox];

            UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:15.0 weight:UIImageSymbolWeightSemibold];
            UIImageView *iv = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"puzzlepiece.extension" withConfiguration:cfg]];
            iv.tintColor = [UIColor whiteColor];
            iv.contentMode = UIViewContentModeScaleAspectFit;
            iv.translatesAutoresizingMaskIntoConstraints = NO;
            [iconBox addSubview:iv];

            UILabel *titleLbl = [[UILabel alloc] init];
            titleLbl.tag = 102;
            titleLbl.text = @"BitChord Addons";
            titleLbl.font = [UIFont systemFontOfSize:16.0 weight:UIFontWeightSemibold];
            titleLbl.textColor = [UIColor whiteColor];
            titleLbl.translatesAutoresizingMaskIntoConstraints = NO;
            [card addSubview:titleLbl];

            UILabel *subLbl = [[UILabel alloc] init];
            subLbl.tag = 103;
            subLbl.text = @"HTTP addons & auto-resolve";
            subLbl.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightRegular];
            subLbl.textColor = [UIColor colorWithWhite:0.65 alpha:1.0];
            subLbl.translatesAutoresizingMaskIntoConstraints = NO;
            [card addSubview:subLbl];

            UILabel *valLbl = [[UILabel alloc] init];
            valLbl.tag = 104;
            valLbl.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightRegular];
            valLbl.textColor = [UIColor colorWithWhite:0.55 alpha:1.0];
            valLbl.translatesAutoresizingMaskIntoConstraints = NO;
            [card addSubview:valLbl];

            UIImageSymbolConfiguration *chevCfg = [UIImageSymbolConfiguration configurationWithPointSize:13.0 weight:UIImageSymbolWeightSemibold];
            UIImageView *chev = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"chevron.right" withConfiguration:chevCfg]];
            chev.tintColor = [UIColor colorWithWhite:0.55 alpha:1.0];
            chev.translatesAutoresizingMaskIntoConstraints = NO;
            [card addSubview:chev];

            [NSLayoutConstraint activateConstraints:@[
                [card.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:0.0],
                [card.bottomAnchor constraintEqualToAnchor:cell.contentView.bottomAnchor constant:0.0],
                [card.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:0.0],
                [card.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:0.0],

                [iconBox.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16.0],
                [iconBox.centerYAnchor constraintEqualToAnchor:card.centerYAnchor],
                [iconBox.widthAnchor constraintEqualToConstant:30.0],
                [iconBox.heightAnchor constraintEqualToConstant:30.0],

                [iv.centerXAnchor constraintEqualToAnchor:iconBox.centerXAnchor],
                [iv.centerYAnchor constraintEqualToAnchor:iconBox.centerYAnchor],

                [titleLbl.leadingAnchor constraintEqualToAnchor:iconBox.trailingAnchor constant:14.0],
                [titleLbl.topAnchor constraintEqualToAnchor:card.topAnchor constant:11.0],
                [titleLbl.trailingAnchor constraintLessThanOrEqualToAnchor:valLbl.leadingAnchor constant:-8.0],

                [subLbl.leadingAnchor constraintEqualToAnchor:titleLbl.leadingAnchor],
                [subLbl.topAnchor constraintEqualToAnchor:titleLbl.bottomAnchor constant:1.0],
                [subLbl.trailingAnchor constraintLessThanOrEqualToAnchor:valLbl.leadingAnchor constant:-8.0],

                [chev.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16.0],
                [chev.centerYAnchor constraintEqualToAnchor:card.centerYAnchor],

                [valLbl.trailingAnchor constraintEqualToAnchor:chev.leadingAnchor constant:-8.0],
                [valLbl.centerYAnchor constraintEqualToAnchor:card.centerYAnchor]
            ]];
        }
        UILabel *valLbl = (UILabel *)[cell.contentView viewWithTag:104];
        if (valLbl) {
            BCPlaybackEngine *engine = [BCPlaybackEngine shared];
            if (engine.isAddonActive && engine.activeTrack.addon.name.length > 0) {
                NSString *fmt = engine.activeTrack.formatLabel;
                valLbl.text = fmt.length > 0 ? [NSString stringWithFormat:@"%@ · %@", engine.activeTrack.addon.name, fmt] : engine.activeTrack.addon.name;
            } else {
                valLbl.text = BCIsAutoResolveEnabled() ? @"On" : @"Off";
            }
        }
        return cell;
    }
    if (gBCOrigCellForRow) {
        return ((UITableViewCell *(*)(id, SEL, id, id))gBCOrigCellForRow)(self, _cmd, tv, ip);
    }
    return [[UITableViewCell alloc] init];
}

static void BCHook_didSelect(id self, SEL _cmd, UITableView *tv, NSIndexPath *ip) {
    if (BCIsMySection(self, tv, ip.section)) {
        [tv deselectRowAtIndexPath:ip animated:YES];
        UIViewController *vcSelf = (UIViewController *)self;
        BCAddonsViewController *dest = [[BCAddonsViewController alloc] initWithStyle:UITableViewStyleInsetGrouped];
        if (vcSelf.navigationController) {
            [vcSelf.navigationController pushViewController:dest animated:YES];
        } else {
            UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:dest];
            [vcSelf presentViewController:nav animated:YES completion:nil];
        }
        return;
    }
    if (gBCOrigDidSelect) {
        ((void (*)(id, SEL, id, id))gBCOrigDidSelect)(self, _cmd, tv, ip);
    }
}

static void BCHook_didHighlight(id self, SEL _cmd, UITableView *tv, NSIndexPath *ip) {
    if (BCIsMySection(self, tv, ip.section)) return;
    if (gBCOrigDidHighlight) {
        ((void (*)(id, SEL, id, id))gBCOrigDidHighlight)(self, _cmd, tv, ip);
    }
}

static id BCHook_rowAt(id self, SEL _cmd, NSIndexPath *ip) {
    if (BCIsRootPage(self) && ip && [self respondsToSelector:@selector(tableView)]) {
        UITableView *tv = ((UITableView *(*)(id, SEL))objc_msgSend)(self, @selector(tableView));
        if (BCIsMySection(self, tv, ip.section)) return nil;
    }
    if (gBCOrigRowAt) {
        return ((id (*)(id, SEL, id))gBCOrigRowAt)(self, _cmd, ip);
    }
    return nil;
}

static void BCHook_roundTop(id self, SEL _cmd, id cell, NSIndexPath *ip) {
    if (BCIsRootPage(self) && ip && [self respondsToSelector:@selector(tableView)]) {
        UITableView *tv = ((UITableView *(*)(id, SEL))objc_msgSend)(self, @selector(tableView));
        if (BCIsMySection(self, tv, ip.section)) return;
    }
    if (gBCOrigRoundTop) {
        ((void (*)(id, SEL, id, id))gBCOrigRoundTop)(self, _cmd, cell, ip);
    }
}

static BOOL BCHook_hidesSection(id self, SEL _cmd, NSInteger sec) {
    if (BCIsRootPage(self) && [self respondsToSelector:@selector(tableView)]) {
        UITableView *tv = ((UITableView *(*)(id, SEL))objc_msgSend)(self, @selector(tableView));
        if (BCIsMySection(self, tv, sec)) return NO;
    }
    if (gBCOrigHidesSection) {
        return ((BOOL (*)(id, SEL, NSInteger))gBCOrigHidesSection)(self, _cmd, sec);
    }
    return NO;
}

static id BCHook_contextMenu(id self, SEL _cmd, UITableView *tv, NSIndexPath *ip, CGPoint pt) {
    if (BCIsMySection(self, tv, ip.section)) return nil;
    if (gBCOrigContextMenu) {
        return ((id (*)(id, SEL, id, id, CGPoint))gBCOrigContextMenu)(self, _cmd, tv, ip, pt);
    }
    return nil;
}

static void BCHook_roundVisible(id self, SEL _cmd) {
    if (!gBCOrigRoundVisible) return;
    if (BCIsRootPage(self)) {
        @try {
            ((void (*)(id, SEL))gBCOrigRoundVisible)(self, _cmd);
        } @catch (NSException *ex) {
            // Ignore out-of-bounds _shown lookup for appended companion dylib sections.
        }
        return;
    }
    ((void (*)(id, SEL))gBCOrigRoundVisible)(self, _cmd);
}

static IMP BCReplaceMethod(Class cls, SEL sel, IMP newIMP) {
    if (!cls) return NULL;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return NULL;
    IMP orig = method_getImplementation(m);
    method_setImplementation(m, newIMP);
    return orig;
}

static void BCInstallSettingsHook(void) {
    static BOOL installed = NO;
    if (installed) return;

    Class modCls = NSClassFromString(@"SGModPage");
    Class rootCls = NSClassFromString(@"SGRootPage");
    if (!modCls || !rootCls) return;

    gBCOrigNumSections   = BCReplaceMethod(modCls,  @selector(numberOfSectionsInTableView:), (IMP)BCHook_numSections);
    gBCOrigNumRows       = BCReplaceMethod(modCls,  @selector(tableView:numberOfRowsInSection:), (IMP)BCHook_numRows);
    gBCOrigHeaderHeight  = BCReplaceMethod(modCls,  @selector(tableView:heightForHeaderInSection:), (IMP)BCHook_headerHeight);
    gBCOrigHeaderView    = BCReplaceMethod(modCls,  @selector(tableView:viewForHeaderInSection:), (IMP)BCHook_headerView);
    gBCOrigFooterHeight  = BCReplaceMethod(modCls,  @selector(tableView:heightForFooterInSection:), (IMP)BCHook_footerHeight);
    gBCOrigRowHeight     = BCReplaceMethod(modCls,  @selector(tableView:heightForRowAtIndexPath:), (IMP)BCHook_rowHeight);
    gBCOrigCellForRow    = BCReplaceMethod(modCls,  @selector(tableView:cellForRowAtIndexPath:), (IMP)BCHook_cellForRow);
    gBCOrigDidHighlight  = BCReplaceMethod(modCls,  @selector(tableView:didHighlightRowAtIndexPath:), (IMP)BCHook_didHighlight);
    gBCOrigDidSelect     = BCReplaceMethod(rootCls, @selector(tableView:didSelectRowAtIndexPath:), (IMP)BCHook_didSelect);
    gBCOrigRowAt         = BCReplaceMethod(modCls,  NSSelectorFromString(@"rowAt:"), (IMP)BCHook_rowAt);
    gBCOrigRoundTop      = BCReplaceMethod(modCls,  NSSelectorFromString(@"roundTopOf:at:"), (IMP)BCHook_roundTop);
    gBCOrigHidesSection  = BCReplaceMethod(modCls,  NSSelectorFromString(@"hidesSection:"), (IMP)BCHook_hidesSection);
    gBCOrigContextMenu   = BCReplaceMethod(modCls,  @selector(tableView:contextMenuConfigurationForRowAtIndexPath:point:), (IMP)BCHook_contextMenu);
    gBCOrigRoundVisible  = BCReplaceMethod(modCls,  NSSelectorFromString(@"roundVisibleCards"), (IMP)BCHook_roundVisible);

    installed = YES;
}

__attribute__((constructor))
static void BCTweakInit(void) {
    void (^installAll)(NSNotification *) = ^(NSNotification *note) {
        BCInstallHooks();
        BCInstallSettingsHook();
        [[BCClient shared] prewarmEnabledAddons];
    };
    [[NSNotificationCenter defaultCenter]
        addObserverForName:UIApplicationDidFinishLaunchingNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:installAll];
    [[NSNotificationCenter defaultCenter]
        addObserverForName:UIApplicationDidBecomeActiveNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:installAll];
    dispatch_async(dispatch_get_main_queue(), ^{
        installAll(nil);
    });
}
