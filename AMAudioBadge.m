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

    NSString *msg = [NSString stringWithFormat:@"%@\n\nTrack: %@\nCodec: %@\nSource: %@\nDelivery: %@\nHost: %@",
                     note, st.trackTitle ?: @"Unknown", fmt, src, delivery, host];

    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:st.tierTitle ?: @"Audio Quality"
                                                                   message:msg
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Done" style:UIAlertActionStyleDefault handler:nil]];
    [AMTopViewController() presentViewController:sheet animated:YES completion:nil];
}
@end

static void AMApplyPillConstraints(UIView *mini, AMLosslessPillView *pill) {
    if (gAMPillConstraints.count > 0) {
        [NSLayoutConstraint deactivateConstraints:gAMPillConstraints];
    }
    NSInteger pos = AMBadgePosition();
    if (pos == 1) { // Top Left
        gAMPillConstraints = @[
            [pill.topAnchor constraintEqualToAnchor:mini.topAnchor constant:4.0],
            [pill.leadingAnchor constraintEqualToAnchor:mini.leadingAnchor constant:10.0]
        ];
    } else if (pos == 2) { // Top Right
        gAMPillConstraints = @[
            [pill.topAnchor constraintEqualToAnchor:mini.topAnchor constant:4.0],
            [pill.trailingAnchor constraintEqualToAnchor:mini.trailingAnchor constant:-10.0]
        ];
    } else { // Bottom Center (Apple Music style)
        gAMPillConstraints = @[
            [pill.bottomAnchor constraintEqualToAnchor:mini.bottomAnchor constant:-3.0],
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
    pill.hidden = NO;
    [mini bringSubviewToFront:pill];
}

static void AMStartPollTimerIfNeeded(void) {
    if (gAMPollTimer) return;
    gAMPollTimer = [NSTimer scheduledTimerWithTimeInterval:1.5 repeats:YES block:^(NSTimer * _Nonnull timer) {
        AMRefreshBadge();
    }];
}

#pragma mark - SGRMiniPlayer Hooks

static IMP gAMOrigMiniDidMove = NULL;
static IMP gAMOrigMiniStateChanged = NULL;

static void AMHook_miniDidMoveToWindow(id self, SEL _cmd) {
    if (gAMOrigMiniDidMove) {
        ((void (*)(id, SEL))gAMOrigMiniDidMove)(self, _cmd);
    }
    if ([self isKindOfClass:[UIView class]]) {
        gAMMiniPlayerView = (UIView *)self;
        AMStartPollTimerIfNeeded();
        AMRefreshBadge();
    }
}

static void AMHook_miniPlayerStateDidChange(id self, SEL _cmd, id state) {
    if (gAMOrigMiniStateChanged) {
        ((void (*)(id, SEL, id))gAMOrigMiniStateChanged)(self, _cmd, state);
    }
    if ([self isKindOfClass:[UIView class]]) {
        gAMMiniPlayerView = (UIView *)self;
        AMRefreshBadge();
    }
}

static void AMInstallMiniPlayerHooks(void) {
    static BOOL installed = NO;
    if (installed) return;
    Class miniCls = NSClassFromString(@"SGRMiniPlayer");
    if (!miniCls) return;

    Method mMove = class_getInstanceMethod(miniCls, NSSelectorFromString(@"didMoveToWindow"));
    if (mMove) {
        gAMOrigMiniDidMove = method_getImplementation(mMove);
        method_setImplementation(mMove, (IMP)AMHook_miniDidMoveToWindow);
    }
    Method mState = class_getInstanceMethod(miniCls, NSSelectorFromString(@"playerStateDidChange:"));
    if (mState) {
        gAMOrigMiniStateChanged = method_getImplementation(mState);
        method_setImplementation(mState, (IMP)AMHook_miniPlayerStateDidChange);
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

#pragma mark - Retrine Settings Integration (SGRootPage / SGModPage)

static IMP gAMOrigRootViewDidLoad = NULL;
static IMP gAMOrigModRebuild = NULL;

static void AMSetObjProp(id obj, NSString *selName, id val) {
    SEL sel = NSSelectorFromString(selName);
    if (obj && [obj respondsToSelector:sel]) {
        ((void (*)(id, SEL, id))objc_msgSend)(obj, sel, val);
    }
}

static void AMSetBoolProp(id obj, NSString *selName, BOOL val) {
    SEL sel = NSSelectorFromString(selName);
    if (obj && [obj respondsToSelector:sel]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(obj, sel, val);
    }
}

static Ivar AMFindIvar(id obj, const char *name) {
    Ivar iv = class_getInstanceVariable([obj class], name);
    if (!iv) {
        Class modPageCls = NSClassFromString(@"SGModPage");
        if (modPageCls) iv = class_getInstanceVariable(modPageCls, name);
    }
    return iv;
}

static void AMInjectSettingsRow(UIViewController *rootPage) {
    if (!rootPage) return;
    Class rootCls = NSClassFromString(@"SGRootPage");
    if (rootCls && ![rootPage isKindOfClass:rootCls]) return;

    Class sectionCls = NSClassFromString(@"SGModSection");
    Class rowCls = NSClassFromString(@"SGModRow");
    if (!sectionCls || !rowCls) return;

    Ivar sectionsIvar = AMFindIvar(rootPage, "_sections");
    if (!sectionsIvar) return;
    Ivar shownIvar = AMFindIvar(rootPage, "_shown");

    id rawSections = object_getIvar(rootPage, sectionsIvar);
    NSArray *existing = [rawSections isKindOfClass:[NSArray class]] ? (NSArray *)rawSections : @[];

    __weak UIViewController *weakRoot = rootPage;

    id row = [[rowCls alloc] init];
    AMSetObjProp(row, @"setTitle:", @"Lossless Badge");
    AMSetObjProp(row, @"setSubtitle:", @"Apple Music-style audio quality pill");
    AMSetObjProp(row, @"setSymbol:", @"waveform");
    AMSetObjProp(row, @"setKeywords:", @"lossless hires apple music badge flac alac");
    AMSetBoolProp(row, @"setShows:", YES);

    NSString *(^valueBlock)(void) = ^NSString *{
        return AMBadgeEnabled() ? @"On" : @"Off";
    };
    AMSetObjProp(row, @"setValue:", valueBlock);

    void (^actionBlock)(void) = ^{
        UIViewController *strongRoot = weakRoot;
        if (!strongRoot) return;
        AMAudioBadgeSettingsVC *vc = [[AMAudioBadgeSettingsVC alloc] initWithStyle:UITableViewStyleInsetGrouped];
        if (strongRoot.navigationController) {
            [strongRoot.navigationController pushViewController:vc animated:YES];
        } else {
            UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
            [strongRoot presentViewController:nav animated:YES completion:nil];
        }
    };
    AMSetObjProp(row, @"setAction:", actionBlock);

    SEL titleSel = NSSelectorFromString(@"title");
    SEL rowsSel = NSSelectorFromString(@"rows");
    NSMutableArray *updated = [existing mutableCopy];
    BOOL inserted = NO;

    for (id sec in updated) {
        if ([sec respondsToSelector:titleSel] && [sec respondsToSelector:rowsSel]) {
            id secTitle = ((id (*)(id, SEL))objc_msgSend)(sec, titleSel);
            if ([secTitle isKindOfClass:[NSString class]] && [secTitle isEqualToString:@"Addons"]) {
                NSArray *curRows = ((id (*)(id, SEL))objc_msgSend)(sec, rowsSel) ?: @[];
                for (id r in curRows) {
                    if ([r respondsToSelector:titleSel]) {
                        id rt = ((id (*)(id, SEL))objc_msgSend)(r, titleSel);
                        if ([rt isKindOfClass:[NSString class]] && [rt isEqualToString:@"Lossless Badge"]) {
                            return;
                        }
                    }
                }
                NSMutableArray *newRows = [curRows mutableCopy];
                [newRows addObject:row];
                AMSetObjProp(sec, @"setRows:", [newRows copy]);
                inserted = YES;
                break;
            }
        }
    }

    if (!inserted) {
        id section = [[sectionCls alloc] init];
        AMSetObjProp(section, @"setTitle:", @"Addons");
        AMSetObjProp(section, @"setRows:", @[row]);
        AMSetObjProp(section, @"setFooter:", @"Manage companion addons and audio badges.");
        [updated addObject:section];
    }

    NSArray *finalSections = [updated copy];
    object_setIvar(rootPage, sectionsIvar, finalSections);

    // Recompute _shown using SGModPage's own -rowsToShow (never blindly push an SGModSection into _shown!).
    if (shownIvar) {
        SEL rowsToShowSel = NSSelectorFromString(@"rowsToShow");
        if ([rootPage respondsToSelector:rowsToShowSel]) {
            id computed = ((id (*)(id, SEL))objc_msgSend)(rootPage, rowsToShowSel);
            if ([computed isKindOfClass:[NSArray class]]) {
                object_setIvar(rootPage, shownIvar, computed);
            }
        } else {
            id rawShown = object_getIvar(rootPage, shownIvar);
            if ([rawShown isKindOfClass:[NSArray class]]) {
                NSArray *curShown = (NSArray *)rawShown;
                id first = curShown.firstObject;
                id addonsSec = nil;
                for (id sec in finalSections) {
                    if ([sec respondsToSelector:titleSel]) {
                        id secTitle = ((id (*)(id, SEL))objc_msgSend)(sec, titleSel);
                        if ([secTitle isKindOfClass:[NSString class]] && [secTitle isEqualToString:@"Addons"]) {
                            addonsSec = sec;
                            break;
                        }
                    }
                }
                if (addonsSec) {
                    if (first && [first isKindOfClass:sectionCls] && ![curShown containsObject:addonsSec]) {
                        NSMutableArray *shownCopy = [curShown mutableCopy];
                        [shownCopy addObject:addonsSec];
                        object_setIvar(rootPage, shownIvar, [shownCopy copy]);
                    } else if (first && [first isKindOfClass:[NSArray class]]) {
                        NSArray *addonRows = [addonsSec respondsToSelector:rowsSel]
                            ? (((id (*)(id, SEL))objc_msgSend)(addonsSec, rowsSel) ?: @[])
                            : @[];
                        NSMutableArray *shownCopy = [curShown mutableCopy];
                        if (shownCopy.count < finalSections.count) {
                            [shownCopy addObject:addonRows];
                        } else {
                            shownCopy[shownCopy.count - 1] = addonRows;
                        }
                        object_setIvar(rootPage, shownIvar, [shownCopy copy]);
                    }
                }
            }
        }
    }

    // Reload asynchronously so we never re-enter UITableView layout/viewDidLoad mid-update.
    __weak UIViewController *weakPage = rootPage;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *page = weakPage;
        if (!page || !page.isViewLoaded) return;
        if ([page respondsToSelector:@selector(tableView)]) {
            UITableView *tv = ((UITableView *(*)(id, SEL))objc_msgSend)(page, @selector(tableView));
            if ([tv isKindOfClass:[UITableView class]] && tv.window != nil) {
                [tv reloadData];
            }
        }
    });
}

static void AMHook_rootViewDidLoad(id self, SEL _cmd) {
    if (gAMOrigRootViewDidLoad) {
        ((void (*)(id, SEL))gAMOrigRootViewDidLoad)(self, _cmd);
    }
    AMInjectSettingsRow((UIViewController *)self);
}

static void AMHook_modRebuild(id self, SEL _cmd) {
    if (gAMOrigModRebuild) {
        ((void (*)(id, SEL))gAMOrigModRebuild)(self, _cmd);
    }
    Class rootCls = NSClassFromString(@"SGRootPage");
    if (rootCls && [self isKindOfClass:rootCls]) {
        AMInjectSettingsRow((UIViewController *)self);
    }
}

static void AMInstallSettingsHook(void) {
    static BOOL installedRoot = NO;
    static BOOL installedRebuild = NO;

    Class rootCls = NSClassFromString(@"SGRootPage");
    if (rootCls && !installedRoot) {
        Method m = class_getInstanceMethod(rootCls, @selector(viewDidLoad));
        if (m) {
            gAMOrigRootViewDidLoad = method_getImplementation(m);
            method_setImplementation(m, (IMP)AMHook_rootViewDidLoad);
            installedRoot = YES;
        }
    }
    Class modCls = NSClassFromString(@"SGModPage");
    if (modCls && !installedRebuild) {
        SEL rebuildSel = NSSelectorFromString(@"rebuild");
        Method m = class_getInstanceMethod(modCls, rebuildSel);
        if (m) {
            gAMOrigModRebuild = method_getImplementation(m);
            method_setImplementation(m, (IMP)AMHook_modRebuild);
            installedRebuild = YES;
        }
    }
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
