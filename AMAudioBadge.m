// AMAudioBadge.m
// Zero-dependency companion dylib adding an Apple Music-style Lossless / Hi-Res Lossless
// pill badge (with SF Symbol waveform icon and tap-for-details sheet) wired into
// spotifyglass.dylib's SGRMiniPlayer and SGRootPage Settings.
//
// Reads BitChordAddon's BCPlaybackEngine dynamically via NSClassFromString (no linking required).
//
// Build for iOS arm64:
//   clang -dynamiclib -arch arm64 \
//     -isysroot $(xcrun --sdk iphoneos --show-sdk-path) \
//     -miphoneos-version-min=15.0 -fobjc-arc \
//     -framework Foundation -framework UIKit -framework CoreGraphics \
//     -install_name @rpath/AMAudioBadge.dylib \
//     AMAudioBadge.m -o AMAudioBadge.dylib

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <objc/runtime.h>
#import <objc/message.h>

static NSString *const kAMBadgeEnabledKey   = @"am_audio_badge_enabled";    // Default: YES
static NSString *const kAMBadgeShowLossyKey = @"am_audio_badge_show_lossy"; // Default: NO
static NSString *const kAMBadgeStyleKey     = @"am_audio_badge_style";      // 0=Compact, 1=Icon, 2=With Source
static NSString *const kAMBadgePositionKey  = @"am_audio_badge_position";   // 0=Bottom Center, 1=Top Left, 2=Top Right

#pragma mark - Settings Helpers

static BOOL AMBadgeEnabled(void) {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    return [ud objectForKey:kAMBadgeEnabledKey] == nil ? YES : [ud boolForKey:kAMBadgeEnabledKey];
}

static void AMSetBadgeEnabled(BOOL v) {
    [[NSUserDefaults standardUserDefaults] setBool:v forKey:kAMBadgeEnabledKey];
}

static BOOL AMShowLossy(void) {
    return [[NSUserDefaults standardUserDefaults] boolForKey:kAMBadgeShowLossyKey];
}

static void AMSetShowLossy(BOOL v) {
    [[NSUserDefaults standardUserDefaults] setBool:v forKey:kAMBadgeShowLossyKey];
}

static NSInteger AMBadgeStyle(void) {
    NSInteger v = [[NSUserDefaults standardUserDefaults] integerForKey:kAMBadgeStyleKey];
    return (v >= 0 && v <= 2) ? v : 0;
}

static void AMSetBadgeStyle(NSInteger v) {
    [[NSUserDefaults standardUserDefaults] setInteger:(v >= 0 && v <= 2) ? v : 0 forKey:kAMBadgeStyleKey];
}

static NSInteger AMBadgePosition(void) {
    NSInteger v = [[NSUserDefaults standardUserDefaults] integerForKey:kAMBadgePositionKey];
    return (v >= 0 && v <= 2) ? v : 0;
}

static void AMSetBadgePosition(NSInteger v) {
    [[NSUserDefaults standardUserDefaults] setInteger:(v >= 0 && v <= 2) ? v : 0 forKey:kAMBadgePositionKey];
}

#pragma mark - Dynamic BitChord State Reader (Zero Coupling)

@interface AMAudioState : NSObject
@property (nonatomic, assign) BOOL addonActive;
@property (nonatomic, assign) BOOL fromCache;
@property (nonatomic, assign) BOOL isLossless;
@property (nonatomic, assign) BOOL isHiRes;
@property (nonatomic, copy) NSString *format;
@property (nonatomic, copy) NSString *tierTitle;
@property (nonatomic, copy) NSString *sourceName;
@property (nonatomic, copy) NSString *trackTitle;
@property (nonatomic, copy) NSString *hostName;
@end

@implementation AMAudioState
@end

static id AMSafeObjCall(id obj, NSString *selName) {
    if (!obj) return nil;
    SEL sel = NSSelectorFromString(selName);
    if (![obj respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(obj, sel);
}

static BOOL AMSafeBoolCall(id obj, NSString *selName) {
    if (!obj) return NO;
    SEL sel = NSSelectorFromString(selName);
    if (![obj respondsToSelector:sel]) return NO;
    return ((BOOL (*)(id, SEL))objc_msgSend)(obj, sel);
}

static AMAudioState *AMCurrentAudioState(void) {
    AMAudioState *st = [[AMAudioState alloc] init];
    Class engineCls = NSClassFromString(@"BCPlaybackEngine");
    if (!engineCls) return st;

    id engine = AMSafeObjCall(engineCls, @"shared");
    if (!engine || !AMSafeBoolCall(engine, @"isAddonActive")) {
        return st;
    }

    st.addonActive = YES;
    st.fromCache = AMSafeBoolCall(engine, @"lastPlayedFromCache");

    id streamURL = AMSafeObjCall(engine, @"lastStreamURL");
    if ([streamURL isKindOfClass:[NSURL class]]) {
        st.hostName = ((NSURL *)streamURL).host ?: @"";
    }

    id track = AMSafeObjCall(engine, @"activeTrack");
    if (track) {
        id titleObj = AMSafeObjCall(track, @"title");
        if ([titleObj isKindOfClass:[NSString class]]) st.trackTitle = titleObj;

        id fmtObj = AMSafeObjCall(track, @"formatLabel");
        if ([fmtObj isKindOfClass:[NSString class]]) st.format = [(NSString *)fmtObj uppercaseString];

        id addonObj = AMSafeObjCall(track, @"addon");
        if (addonObj) {
            id nameObj = AMSafeObjCall(addonObj, @"name");
            if ([nameObj isKindOfClass:[NSString class]]) st.sourceName = nameObj;
        }
    }

    NSString *fmt = st.format ?: @"";
    if ([fmt isEqualToString:@"ALAC"] || [fmt isEqualToString:@"WAV"] || [fmt isEqualToString:@"AIFF"]) {
        st.isLossless = YES;
        st.isHiRes = YES;
        st.tierTitle = @"Hi-Res Lossless";
    } else if ([fmt isEqualToString:@"FLAC"]) {
        st.isLossless = YES;
        st.isHiRes = NO;
        st.tierTitle = @"Lossless";
    } else if (fmt.length > 0) {
        st.isLossless = NO;
        st.isHiRes = NO;
        st.tierTitle = fmt;
    } else {
        st.tierTitle = @"Addon Audio";
    }
    return st;
}

#pragma mark - Apple Music-Style Lossless Pill View

@interface AMLosslessPillView : UIControl
@property (nonatomic, strong) UIVisualEffectView *blurView;
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UILabel *label;
@property (nonatomic, strong) UIStackView *stack;
- (void)applyState:(AMAudioState *)state style:(NSInteger)style;
@end

@implementation AMLosslessPillView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.layer.cornerRadius = 9.0;
        self.layer.masksToBounds = YES;
        self.layer.borderWidth = 0.6;
        self.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.22].CGColor;
        self.translatesAutoresizingMaskIntoConstraints = NO;

        UIBlurEffect *blur = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark];
        _blurView = [[UIVisualEffectView alloc] initWithEffect:blur];
        _blurView.userInteractionEnabled = NO;
        _blurView.translatesAutoresizingMaskIntoConstraints = NO;
        [self addSubview:_blurView];

        UIImageSymbolConfiguration *symCfg = [UIImageSymbolConfiguration configurationWithPointSize:9.0 weight:UIImageSymbolWeightSemibold];
        _iconView = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"waveform" withConfiguration:symCfg]];
        _iconView.contentMode = UIViewContentModeScaleAspectFit;
        _iconView.tintColor = [UIColor colorWithWhite:0.96 alpha:1.0];
        _iconView.userInteractionEnabled = NO;

        _label = [[UILabel alloc] init];
        _label.font = [UIFont systemFontOfSize:9.5 weight:UIFontWeightSemibold];
        _label.textColor = [UIColor colorWithWhite:0.96 alpha:1.0];
        _label.text = @"Lossless";
        _label.userInteractionEnabled = NO;

        _stack = [[UIStackView alloc] initWithArrangedSubviews:@[_iconView, _label]];
        _stack.axis = UILayoutConstraintAxisHorizontal;
        _stack.alignment = UIStackViewAlignmentCenter;
        _stack.spacing = 3.5;
        _stack.userInteractionEnabled = NO;
        _stack.translatesAutoresizingMaskIntoConstraints = NO;
        [self addSubview:_stack];

        [NSLayoutConstraint activateConstraints:@[
            [_blurView.topAnchor constraintEqualToAnchor:self.topAnchor],
            [_blurView.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
            [_blurView.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
            [_blurView.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],

            [_stack.topAnchor constraintEqualToAnchor:self.topAnchor constant:2.5],
            [_stack.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-2.5],
            [_stack.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:7.0],
            [_stack.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-7.0],

            [self.heightAnchor constraintEqualToConstant:18.0]
        ]];
    }
    return self;
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    [UIView animateWithDuration:0.12 animations:^{
        self.alpha = highlighted ? 0.65 : 1.0;
        self.transform = highlighted ? CGAffineTransformMakeScale(0.95, 0.95) : CGAffineTransformIdentity;
    }];
}

- (void)applyState:(AMAudioState *)state style:(NSInteger)style {
    UIColor *tint = state.isHiRes
        ? [UIColor colorWithRed:0.98 green:0.84 blue:0.45 alpha:1.0]
        : (state.isLossless
           ? [UIColor colorWithWhite:0.96 alpha:1.0]
           : [UIColor colorWithWhite:0.82 alpha:0.95]);

    _iconView.tintColor = tint;
    _label.textColor = tint;
    self.layer.borderColor = [tint colorWithAlphaComponent:state.isHiRes ? 0.55 : 0.25].CGColor;

    if (style == 1) { // Icon only
        _label.hidden = YES;
    } else {
        _label.hidden = NO;
        if (style == 2 && state.sourceName.length > 0) {
            NSString *src = state.sourceName.length > 10
                ? [NSString stringWithFormat:@"%@…", [state.sourceName substringToIndex:10]]
                : state.sourceName;
            _label.text = [NSString stringWithFormat:@"%@ · %@", state.tierTitle ?: @"Audio", src];
        } else {
            _label.text = state.tierTitle ?: @"Lossless";
        }
    }
}

@end

#pragma mark - Mini-Player Attachment & Details Sheet

static __weak UIView *gAMMiniPlayerView = nil;
static __weak AMLosslessPillView *gAMPill = nil;
static NSArray<NSLayoutConstraint *> *gAMPillConstraints = nil;
static NSTimer *gAMPollTimer = nil;

static UIViewController *AMTopViewController(void) {
    UIWindow *win = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (scene.activationState == UISceneActivationStateForegroundActive &&
            [scene isKindOfClass:[UIWindowScene class]]) {
            UIWindowScene *ws = (UIWindowScene *)scene;
            for (UIWindow *w in ws.windows) {
                if (w.isKeyWindow) { win = w; break; }
            }
            if (!win) win = ws.windows.firstObject;
            break;
        }
    }
    UIViewController *top = win.rootViewController;
    while (top.presentedViewController) top = top.presentedViewController;
    return top;
}

@interface AMPillActionTarget : NSObject
+ (void)pillTapped;
@end

@implementation AMPillActionTarget
+ (void)pillTapped {
    AMAudioState *st = AMCurrentAudioState();
    if (!st.addonActive) return;

    NSString *delivery = st.fromCache ? @"Local Disk Cache" : @"Live Stream";
    NSString *fmt = st.format.length > 0 ? st.format : @"Unknown";
    NSString *src = st.sourceName.length > 0 ? st.sourceName : @"BitChord Addon";
    NSString *host = st.hostName.length > 0 ? st.hostName : @"—";
    NSString *note = st.isHiRes
        ? @"Hi-Res uncompressed or lossless container."
        : (st.isLossless
           ? @"Bit-accurate lossless audio stream."
           : @"Lossy compressed audio stream.");

    NSDictionary *details = nil;
    Class engineCls = NSClassFromString(@"BCPlaybackEngine");
    if (engineCls) {
        id engine = AMSafeObjCall(engineCls, @"shared");
        id d = AMSafeObjCall(engine, @"currentAudioDetails");
        if ([d isKindOfClass:[NSDictionary class]]) {
            details = (NSDictionary *)d;
        }
    }

    NSString *msg = nil;
    if (details) {
        msg = [NSString stringWithFormat:
               @"%@\n\nTrack: %@\nFile / Container: %@\nCodec: %@\nBitrate: %@\nSample Rate: %@\nBit Depth: %@\nChannels: %@\nDuration: %@\n\nSource: %@\nDelivery: %@\nHost: %@",
               note,
               st.trackTitle ?: @"Unknown",
               details[@"container"] ?: fmt,
               details[@"codec"] ?: fmt,
               details[@"bitrate"] ?: @"—",
               details[@"sampleRate"] ?: @"—",
               details[@"bitDepth"] ?: @"—",
               details[@"channels"] ?: @"—",
               details[@"duration"] ?: @"—",
               src,
               delivery,
               host];
    } else {
        msg = [NSString stringWithFormat:@"%@\n\nTrack: %@\nCodec: %@\nSource: %@\nDelivery: %@\nHost: %@",
               note, st.trackTitle ?: @"Unknown", fmt, src, delivery, host];
    }

    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:st.tierTitle ?: @"Audio Quality"
                                                                   message:msg
                                                            preferredStyle:UIAlertControllerStyleAlert];
    __weak UIAlertController *weakSheet = sheet;
    NSTimer *liveTimer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *timer) {
        UIAlertController *strongSheet = weakSheet;
        if (!strongSheet || !strongSheet.presentingViewController) {
            [timer invalidate];
            return;
        }
        AMAudioState *live = AMCurrentAudioState();
        if (!live.addonActive) return;
        NSString *liveDel = live.fromCache ? @"Local Disk Cache" : @"Live Stream";
        NSString *liveFmt = live.format.length > 0 ? live.format : @"Unknown";
        NSString *liveSrc = live.sourceName.length > 0 ? live.sourceName : @"BitChord Addon";
        NSString *liveHost = live.hostName.length > 0 ? live.hostName : @"—";
        NSString *liveNote = live.isHiRes
            ? @"Hi-Res uncompressed or lossless container."
            : (live.isLossless ? @"Bit-accurate lossless audio stream." : @"Lossy compressed audio stream.");
        Class cls = NSClassFromString(@"BCPlaybackEngine");
        id d = cls ? AMSafeObjCall(AMSafeObjCall(cls, @"shared"), @"currentAudioDetails") : nil;
        if ([d isKindOfClass:[NSDictionary class]]) {
            NSDictionary *ld = (NSDictionary *)d;
            strongSheet.message = [NSString stringWithFormat:
                @"%@\n\nTrack: %@\nFile / Container: %@\nCodec: %@\nBitrate: %@\nSample Rate: %@\nBit Depth: %@\nChannels: %@\nDuration: %@\n\nSource: %@\nDelivery: %@\nHost: %@",
                liveNote, live.trackTitle ?: @"Unknown", ld[@"container"] ?: liveFmt, ld[@"codec"] ?: liveFmt,
                ld[@"bitrate"] ?: @"—", ld[@"sampleRate"] ?: @"—", ld[@"bitDepth"] ?: @"—",
                ld[@"channels"] ?: @"—", ld[@"duration"] ?: @"—", liveSrc, liveDel, liveHost];
        }
    }];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Done" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [liveTimer invalidate];
    }]];
    [AMTopViewController() presentViewController:sheet animated:YES completion:nil];
}
@end

static void AMApplyPillConstraints(UIView *mini, AMLosslessPillView *pill) {
    if (gAMPillConstraints.count > 0) {
        [NSLayoutConstraint deactivateConstraints:gAMPillConstraints];
    }
    NSInteger pos = AMBadgePosition();
    if (pos == 1) { // Left (above/beside elapsed)
        gAMPillConstraints = @[
            [pill.bottomAnchor constraintEqualToAnchor:mini.bottomAnchor constant:2.0],
            [pill.leadingAnchor constraintEqualToAnchor:mini.leadingAnchor constant:46.0]
        ];
    } else if (pos == 2) { // Right (beside remaining)
        gAMPillConstraints = @[
            [pill.bottomAnchor constraintEqualToAnchor:mini.bottomAnchor constant:2.0],
            [pill.trailingAnchor constraintEqualToAnchor:mini.trailingAnchor constant:-46.0]
        ];
    } else { // Bottom Center (Apple Music style, right between elapsed & remaining timestamps)
        gAMPillConstraints = @[
            [pill.bottomAnchor constraintEqualToAnchor:mini.bottomAnchor constant:2.0],
            [pill.centerXAnchor constraintEqualToAnchor:mini.centerXAnchor]
        ];
    }
    [NSLayoutConstraint activateConstraints:gAMPillConstraints];
}

static void AMRefreshBadge(void) {
    UIView *mini = gAMMiniPlayerView;
    if (!mini) return;

    if (!AMBadgeEnabled()) {
        gAMPill.hidden = YES;
        return;
    }

    AMAudioState *st = AMCurrentAudioState();
    BOOL shouldShow = st.addonActive && (st.isLossless || AMShowLossy());
    if (!shouldShow) {
        gAMPill.hidden = YES;
        return;
    }

    AMLosslessPillView *pill = gAMPill;
    if (!pill || pill.superview != mini) {
        [pill removeFromSuperview];
        pill = [[AMLosslessPillView alloc] initWithFrame:CGRectZero];
        [pill addTarget:[AMPillActionTarget class] action:@selector(pillTapped) forControlEvents:UIControlEventTouchUpInside];
        [mini addSubview:pill];
        gAMPill = pill;
        AMApplyPillConstraints(mini, pill);
    }

    [pill applyState:st style:AMBadgeStyle()];
    if (pill.hidden) {
        pill.hidden = NO;
    }
    if (mini.subviews.lastObject != pill) {
        [mini bringSubviewToFront:pill];
    }
}

static void AMStartPollTimerIfNeeded(void) {
    if (gAMPollTimer) return;
    gAMPollTimer = [NSTimer scheduledTimerWithTimeInterval:1.5 repeats:YES block:^(NSTimer * _Nonnull timer) {
        AMRefreshBadge();
    }];
}

#pragma mark - Full-Screen Player (SGRPlayerScrubber) Hooks

static IMP gAMOrigScrubberDidMove = NULL;
static IMP gAMOrigScrubberLayout = NULL;
static IMP gAMOrigScrubberHitTest = NULL;

static void AMHook_scrubberDidMoveToWindow(id self, SEL _cmd) {
    if (gAMOrigScrubberDidMove) {
        ((void (*)(id, SEL))gAMOrigScrubberDidMove)(self, _cmd);
    }
    if ([self isKindOfClass:[UIView class]]) {
        gAMMiniPlayerView = (UIView *)self;
        AMStartPollTimerIfNeeded();
        AMRefreshBadge();
    }
}

static void AMHook_scrubberLayoutSubviews(id self, SEL _cmd) {
    if (gAMOrigScrubberLayout) {
        ((void (*)(id, SEL))gAMOrigScrubberLayout)(self, _cmd);
    }
    if ([self isKindOfClass:[UIView class]]) {
        gAMMiniPlayerView = (UIView *)self;
        AMRefreshBadge();
    }
}

static UIView *AMHook_scrubberHitTest(id self, SEL _cmd, CGPoint pt, UIEvent *event) {
    AMLosslessPillView *pill = gAMPill;
    if (pill && !pill.hidden && pill.superview == self && [self isKindOfClass:[UIView class]]) {
        CGPoint pPt = [pill convertPoint:pt fromView:(UIView *)self];
        if (CGRectContainsPoint(CGRectInset(pill.bounds, -6, -6), pPt)) {
            return pill;
        }
    }
    if (gAMOrigScrubberHitTest) {
        return ((UIView *(*)(id, SEL, CGPoint, UIEvent *))gAMOrigScrubberHitTest)(self, _cmd, pt, event);
    }
    return nil;
}

static void AMInstallMiniPlayerHooks(void) {
    static BOOL installed = NO;
    if (installed) return;
    Class scrubberCls = NSClassFromString(@"SGRPlayerScrubber");
    if (!scrubberCls) return;

    Method mMove = class_getInstanceMethod(scrubberCls, NSSelectorFromString(@"didMoveToWindow"));
    if (mMove) {
        gAMOrigScrubberDidMove = method_getImplementation(mMove);
        method_setImplementation(mMove, (IMP)AMHook_scrubberDidMoveToWindow);
    }
    Method mLayout = class_getInstanceMethod(scrubberCls, NSSelectorFromString(@"layoutSubviews"));
    if (mLayout) {
        gAMOrigScrubberLayout = method_getImplementation(mLayout);
        method_setImplementation(mLayout, (IMP)AMHook_scrubberLayoutSubviews);
    }
    Method mHit = class_getInstanceMethod(scrubberCls, @selector(hitTest:withEvent:));
    if (mHit) {
        gAMOrigScrubberHitTest = method_getImplementation(mHit);
        method_setImplementation(mHit, (IMP)AMHook_scrubberHitTest);
    }
    installed = YES;
}

#pragma mark - Settings Page

@interface AMAudioBadgeSettingsVC : UITableViewController
@end

@implementation AMAudioBadgeSettingsVC {
    AMLosslessPillView *_previewPill;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Lossless Badge";

    UIView *header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, self.view.bounds.size.width, 64)];
    _previewPill = [[AMLosslessPillView alloc] initWithFrame:CGRectZero];
    [header addSubview:_previewPill];
    [NSLayoutConstraint activateConstraints:@[
        [_previewPill.centerXAnchor constraintEqualToAnchor:header.centerXAnchor],
        [_previewPill.centerYAnchor constraintEqualToAnchor:header.centerYAnchor]
    ]];
    self.tableView.tableHeaderView = header;
    [self refreshPreview];
}

- (void)refreshPreview {
    AMAudioState *sample = [[AMAudioState alloc] init];
    sample.addonActive = YES;
    sample.isLossless = YES;
    sample.isHiRes = NO;
    sample.format = @"FLAC";
    sample.tierTitle = @"Lossless";
    sample.sourceName = @"BitChord";
    [_previewPill applyState:sample style:AMBadgeStyle()];
}

- (void)enabledChanged:(UISwitch *)s {
    AMSetBadgeEnabled(s.isOn);
    AMRefreshBadge();
}

- (void)lossyChanged:(UISwitch *)s {
    AMSetShowLossy(s.isOn);
    AMRefreshBadge();
}

- (void)styleChanged:(UISegmentedControl *)seg {
    AMSetBadgeStyle(seg.selectedSegmentIndex);
    [self refreshPreview];
    AMRefreshBadge();
}

- (void)positionChanged:(UISegmentedControl *)seg {
    AMSetBadgePosition(seg.selectedSegmentIndex);
    if (gAMMiniPlayerView && gAMPill) {
        AMApplyPillConstraints(gAMMiniPlayerView, gAMPill);
    }
    AMRefreshBadge();
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 1;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return 4;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return @"Displays an Apple Music-style Lossless or Hi-Res Lossless pill on SGRMiniPlayer while BitChordAddon plays lossless audio. Tap the pill on the player for codec and delivery details.";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;

    if (indexPath.row == 0) {
        cell.textLabel.text = @"Enable Lossless Badge";
        UISwitch *sw = [[UISwitch alloc] init];
        sw.on = AMBadgeEnabled();
        [sw addTarget:self action:@selector(enabledChanged:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = sw;
    } else if (indexPath.row == 1) {
        cell.textLabel.text = @"Show Lossy Formats";
        UISwitch *sw = [[UISwitch alloc] init];
        sw.on = AMShowLossy();
        [sw addTarget:self action:@selector(lossyChanged:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = sw;
    } else if (indexPath.row == 2) {
        cell.textLabel.text = @"Style";
        UISegmentedControl *seg = [[UISegmentedControl alloc] initWithItems:@[@"Compact", @"Icon", @"Source"]];
        seg.selectedSegmentIndex = AMBadgeStyle();
        [seg addTarget:self action:@selector(styleChanged:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = seg;
    } else {
        cell.textLabel.text = @"Position";
        UISegmentedControl *seg = [[UISegmentedControl alloc] initWithItems:@[@"Bottom", @"Left", @"Right"]];
        seg.selectedSegmentIndex = AMBadgePosition();
        [seg addTarget:self action:@selector(positionChanged:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = seg;
    }
    return cell;
}

@end

#pragma mark - Retrine Settings Integration (SGRootPage DataSource/Delegate)

static IMP gAMOrigNumSections = NULL;
static IMP gAMOrigNumRows = NULL;
static IMP gAMOrigHeaderHeight = NULL;
static IMP gAMOrigHeaderView = NULL;
static IMP gAMOrigFooterHeight = NULL;
static IMP gAMOrigRowHeight = NULL;
static IMP gAMOrigCellForRow = NULL;
static IMP gAMOrigDidSelect = NULL;
static IMP gAMOrigDidHighlight = NULL;
static IMP gAMOrigRowAt = NULL;
static IMP gAMOrigRoundTop = NULL;
static IMP gAMOrigHidesSection = NULL;
static IMP gAMOrigContextMenu = NULL;
static IMP gAMOrigRoundVisible = NULL;

static BOOL AMIsRootPage(id obj) {
    Class rootCls = NSClassFromString(@"SGRootPage");
    return rootCls && [obj isKindOfClass:rootCls];
}

static NSInteger AMOrigSectionCount(id self, UITableView *tv) {
    if (!gAMOrigNumSections) return 0;
    return ((NSInteger (*)(id, SEL, id))gAMOrigNumSections)(self, @selector(numberOfSectionsInTableView:), tv);
}

static BOOL AMIsMySection(id self, UITableView *tv, NSInteger sec) {
    if (!AMIsRootPage(self)) return NO;
    return sec == AMOrigSectionCount(self, tv);
}

static NSInteger AMHook_numSections(id self, SEL _cmd, UITableView *tv) {
    NSInteger base = AMOrigSectionCount(self, tv);
    return AMIsRootPage(self) ? base + 1 : base;
}

static NSInteger AMHook_numRows(id self, SEL _cmd, UITableView *tv, NSInteger sec) {
    if (AMIsMySection(self, tv, sec)) return 1;
    if (gAMOrigNumRows) {
        return ((NSInteger (*)(id, SEL, id, NSInteger))gAMOrigNumRows)(self, _cmd, tv, sec);
    }
    return 0;
}

static CGFloat AMHook_headerHeight(id self, SEL _cmd, UITableView *tv, NSInteger sec) {
    if (AMIsMySection(self, tv, sec)) return 32.0;
    if (gAMOrigHeaderHeight) {
        return ((CGFloat (*)(id, SEL, id, NSInteger))gAMOrigHeaderHeight)(self, _cmd, tv, sec);
    }
    return 0.0;
}

static UIView *AMHook_headerView(id self, SEL _cmd, UITableView *tv, NSInteger sec) {
    if (AMIsMySection(self, tv, sec)) {
        UIView *wrap = [[UIView alloc] initWithFrame:CGRectMake(0, 0, tv.bounds.size.width, 32.0)];
        UILabel *lbl = [[UILabel alloc] initWithFrame:CGRectMake(28.0, 10.0, tv.bounds.size.width - 56.0, 18.0)];
        lbl.text = @"AUDIO BADGE";
        lbl.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightMedium];
        lbl.textColor = [UIColor colorWithWhite:0.62 alpha:1.0];
        lbl.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        [wrap addSubview:lbl];
        return wrap;
    }
    if (gAMOrigHeaderView) {
        return ((UIView *(*)(id, SEL, id, NSInteger))gAMOrigHeaderView)(self, _cmd, tv, sec);
    }
    return nil;
}

static CGFloat AMHook_footerHeight(id self, SEL _cmd, UITableView *tv, NSInteger sec) {
    if (AMIsMySection(self, tv, sec)) return 14.0;
    if (gAMOrigFooterHeight) {
        return ((CGFloat (*)(id, SEL, id, NSInteger))gAMOrigFooterHeight)(self, _cmd, tv, sec);
    }
    return 0.0;
}

static CGFloat AMHook_rowHeight(id self, SEL _cmd, UITableView *tv, NSIndexPath *ip) {
    if (AMIsMySection(self, tv, ip.section)) return 62.0;
    if (gAMOrigRowHeight) {
        return ((CGFloat (*)(id, SEL, id, id))gAMOrigRowHeight)(self, _cmd, tv, ip);
    }
    return UITableViewAutomaticDimension;
}

static UITableViewCell *AMHook_cellForRow(id self, SEL _cmd, UITableView *tv, NSIndexPath *ip) {
    if (AMIsMySection(self, tv, ip.section)) {
        static NSString *cid = @"AMSettingsCardCell";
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
            iconBox.backgroundColor = [UIColor colorWithRed:0.18 green:0.78 blue:0.45 alpha:1.0];
            iconBox.layer.cornerRadius = 9.0;
            iconBox.translatesAutoresizingMaskIntoConstraints = NO;
            [card addSubview:iconBox];

            UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:15.0 weight:UIImageSymbolWeightSemibold];
            UIImageView *iv = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"waveform" withConfiguration:cfg]];
            iv.tintColor = [UIColor whiteColor];
            iv.contentMode = UIViewContentModeScaleAspectFit;
            iv.translatesAutoresizingMaskIntoConstraints = NO;
            [iconBox addSubview:iv];

            UILabel *titleLbl = [[UILabel alloc] init];
            titleLbl.tag = 102;
            titleLbl.text = @"Lossless Badge";
            titleLbl.font = [UIFont systemFontOfSize:16.0 weight:UIFontWeightSemibold];
            titleLbl.textColor = [UIColor whiteColor];
            titleLbl.translatesAutoresizingMaskIntoConstraints = NO;
            [card addSubview:titleLbl];

            UILabel *subLbl = [[UILabel alloc] init];
            subLbl.tag = 103;
            subLbl.text = @"Apple Music-style audio quality pill";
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
            valLbl.text = AMBadgeEnabled() ? @"On" : @"Off";
        }
        return cell;
    }
    if (gAMOrigCellForRow) {
        return ((UITableViewCell *(*)(id, SEL, id, id))gAMOrigCellForRow)(self, _cmd, tv, ip);
    }
    return [[UITableViewCell alloc] init];
}

static void AMHook_didSelect(id self, SEL _cmd, UITableView *tv, NSIndexPath *ip) {
    if (AMIsMySection(self, tv, ip.section)) {
        [tv deselectRowAtIndexPath:ip animated:YES];
        UIViewController *vcSelf = (UIViewController *)self;
        AMAudioBadgeSettingsVC *dest = [[AMAudioBadgeSettingsVC alloc] initWithStyle:UITableViewStyleInsetGrouped];
        if (vcSelf.navigationController) {
            [vcSelf.navigationController pushViewController:dest animated:YES];
        } else {
            UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:dest];
            [vcSelf presentViewController:nav animated:YES completion:nil];
        }
        return;
    }
    if (gAMOrigDidSelect) {
        ((void (*)(id, SEL, id, id))gAMOrigDidSelect)(self, _cmd, tv, ip);
    }
}

static void AMHook_didHighlight(id self, SEL _cmd, UITableView *tv, NSIndexPath *ip) {
    if (AMIsMySection(self, tv, ip.section)) return;
    if (gAMOrigDidHighlight) {
        ((void (*)(id, SEL, id, id))gAMOrigDidHighlight)(self, _cmd, tv, ip);
    }
}

static id AMHook_rowAt(id self, SEL _cmd, NSIndexPath *ip) {
    if (AMIsRootPage(self) && ip && [self respondsToSelector:@selector(tableView)]) {
        UITableView *tv = ((UITableView *(*)(id, SEL))objc_msgSend)(self, @selector(tableView));
        if (AMIsMySection(self, tv, ip.section)) return nil;
    }
    if (gAMOrigRowAt) {
        return ((id (*)(id, SEL, id))gAMOrigRowAt)(self, _cmd, ip);
    }
    return nil;
}

static void AMHook_roundTop(id self, SEL _cmd, id cell, NSIndexPath *ip) {
    if (AMIsRootPage(self) && ip && [self respondsToSelector:@selector(tableView)]) {
        UITableView *tv = ((UITableView *(*)(id, SEL))objc_msgSend)(self, @selector(tableView));
        if (AMIsMySection(self, tv, ip.section)) return;
    }
    if (gAMOrigRoundTop) {
        ((void (*)(id, SEL, id, id))gAMOrigRoundTop)(self, _cmd, cell, ip);
    }
}

static BOOL AMHook_hidesSection(id self, SEL _cmd, NSInteger sec) {
    if (AMIsRootPage(self) && [self respondsToSelector:@selector(tableView)]) {
        UITableView *tv = ((UITableView *(*)(id, SEL))objc_msgSend)(self, @selector(tableView));
        if (AMIsMySection(self, tv, sec)) return NO;
    }
    if (gAMOrigHidesSection) {
        return ((BOOL (*)(id, SEL, NSInteger))gAMOrigHidesSection)(self, _cmd, sec);
    }
    return NO;
}

static id AMHook_contextMenu(id self, SEL _cmd, UITableView *tv, NSIndexPath *ip, CGPoint pt) {
    if (AMIsMySection(self, tv, ip.section)) return nil;
    if (gAMOrigContextMenu) {
        return ((id (*)(id, SEL, id, id, CGPoint))gAMOrigContextMenu)(self, _cmd, tv, ip, pt);
    }
    return nil;
}

static void AMHook_roundVisible(id self, SEL _cmd) {
    if (!gAMOrigRoundVisible) return;
    if (AMIsRootPage(self)) {
        @try {
            ((void (*)(id, SEL))gAMOrigRoundVisible)(self, _cmd);
        } @catch (NSException *ex) {
            // Ignore out-of-bounds _shown lookup for appended companion dylib sections.
        }
        return;
    }
    ((void (*)(id, SEL))gAMOrigRoundVisible)(self, _cmd);
}

static IMP AMReplaceMethod(Class cls, SEL sel, IMP newIMP) {
    if (!cls) return NULL;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return NULL;
    IMP orig = method_getImplementation(m);
    method_setImplementation(m, newIMP);
    return orig;
}

static void AMInstallSettingsHook(void) {
    static BOOL installed = NO;
    if (installed) return;

    Class modCls = NSClassFromString(@"SGModPage");
    Class rootCls = NSClassFromString(@"SGRootPage");
    if (!modCls || !rootCls) return;

    gAMOrigNumSections   = AMReplaceMethod(modCls,  @selector(numberOfSectionsInTableView:), (IMP)AMHook_numSections);
    gAMOrigNumRows       = AMReplaceMethod(modCls,  @selector(tableView:numberOfRowsInSection:), (IMP)AMHook_numRows);
    gAMOrigHeaderHeight  = AMReplaceMethod(modCls,  @selector(tableView:heightForHeaderInSection:), (IMP)AMHook_headerHeight);
    gAMOrigHeaderView    = AMReplaceMethod(modCls,  @selector(tableView:viewForHeaderInSection:), (IMP)AMHook_headerView);
    gAMOrigFooterHeight  = AMReplaceMethod(modCls,  @selector(tableView:heightForFooterInSection:), (IMP)AMHook_footerHeight);
    gAMOrigRowHeight     = AMReplaceMethod(modCls,  @selector(tableView:heightForRowAtIndexPath:), (IMP)AMHook_rowHeight);
    gAMOrigCellForRow    = AMReplaceMethod(modCls,  @selector(tableView:cellForRowAtIndexPath:), (IMP)AMHook_cellForRow);
    gAMOrigDidHighlight  = AMReplaceMethod(modCls,  @selector(tableView:didHighlightRowAtIndexPath:), (IMP)AMHook_didHighlight);
    gAMOrigDidSelect     = AMReplaceMethod(rootCls, @selector(tableView:didSelectRowAtIndexPath:), (IMP)AMHook_didSelect);
    gAMOrigRowAt         = AMReplaceMethod(modCls,  NSSelectorFromString(@"rowAt:"), (IMP)AMHook_rowAt);
    gAMOrigRoundTop      = AMReplaceMethod(modCls,  NSSelectorFromString(@"roundTopOf:at:"), (IMP)AMHook_roundTop);
    gAMOrigHidesSection  = AMReplaceMethod(modCls,  NSSelectorFromString(@"hidesSection:"), (IMP)AMHook_hidesSection);
    gAMOrigContextMenu   = AMReplaceMethod(modCls,  @selector(tableView:contextMenuConfigurationForRowAtIndexPath:point:), (IMP)AMHook_contextMenu);
    gAMOrigRoundVisible  = AMReplaceMethod(modCls,  NSSelectorFromString(@"roundVisibleCards"), (IMP)AMHook_roundVisible);

    installed = YES;
}

__attribute__((constructor))
static void AMTweakInit(void) {
    void (^installAll)(NSNotification *) = ^(NSNotification *note) {
        AMInstallMiniPlayerHooks();
        AMInstallSettingsHook();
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
