/* GACPoints.dylib - 广汽传祺每日签到 + 积分任务 (iOS 14.4 arm64, TrollStore)
 * 复用 TBWoolSplit 的验证骨架: WKWebView swizzle + 视图树兜底扫描 + 2s pump + drain
 * JS 引擎见 gac_points_engine.js / GACPoints_JS.h
 * 日志: App 沙盒 Documents/gacpoints.log
 * 保号铁律: 真机 WebView 内请求, 不模拟埋点/不绕滑块/不抽奖发帖, 遇风控停24h
 */
/*
 * GACPoints v1.0 - 淘宝(TB) TrollStore 保守羊毛任务插件
 * 参考 AntForestPort v3.3.2 的「独立开关 + 安全白名单 + 风控冷却 + 统计面板」架构
 * 与 UCAutoFarm 的「纯 ObjC + WKWebView swizzle + 悬浮窗」无依赖注入方式
 *
 * 安全原则（硬编码，不可通过开关放宽）：
 *   - 不伪造请求/签名/UA/设备指纹/步数，不 hook 安全 SDK
 *   - JS 侧只读响应观察 + 单轮最多 1 次可见按钮点击
 *   - 命中风控/会话失效立即熔断冷却（软 30min / 硬 24h）
 *   - 福气抢兑、CZJ 话费券、支付/借贷/拉人助力全部排除
 */
#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import <objc/runtime.h>
#import "GACPoints_JS.h"

#define GACP_PRE @"gacp_"
#define GACP_VER @"GACPoints v1.1 (iOS14.4) 广汽传祺 [CFG桥接修复]"

/* 前置声明：供 UI 回调在定义前调用，避免 clang 隐式声明错误 */
static void GACPAdminJS(NSString *js);
static void GACPPumpOnce(BOOL manual);
static void GACPRegisterWeb(WKWebView *w);

#pragma mark - Store

@interface GACPStore : NSObject
+ (BOOL)flag:(NSString *)key def:(BOOL)def;
+ (void)setFlag:(NSString *)key val:(BOOL)val;
+ (NSInteger)num:(NSString *)key def:(NSInteger)def;
+ (void)setNum:(NSString *)key val:(NSInteger)val;
+ (NSString *)logPath;
+ (void)log:(NSString *)line;
+ (void)clearLog;
+ (NSDictionary *)config;
+ (void)applyDrain:(NSDictionary *)d;
+ (NSString *)statusText;
@end

@implementation GACPStore

+ (NSUserDefaults *)defs { return [NSUserDefaults standardUserDefaults]; }
+ (NSString *)k:(NSString *)key { return [GACP_PRE stringByAppendingString:key]; }
+ (BOOL)flag:(NSString *)key def:(BOOL)def {
  NSUserDefaults *d = [self defs];
  NSString *k = [self k:key];
  if ([d objectForKey:k] == nil) return def;
  return [d boolForKey:k];
}
+ (void)setFlag:(NSString *)key val:(BOOL)val {
  [[self defs] setBool:val forKey:[self k:key]];
  [[self defs] synchronize];
}
+ (NSInteger)num:(NSString *)key def:(NSInteger)def {
  NSUserDefaults *d = [self defs];
  NSString *k = [self k:key];
  if ([d objectForKey:k] == nil) return def;
  return [d integerForKey:k];
}
+ (void)setNum:(NSString *)key val:(NSInteger)val {
  [[self defs] setInteger:val forKey:[self k:key]];
  [[self defs] synchronize];
}
+ (NSString *)logPath {
  /* 与 TBFuqiRedeem 一致写 Documents（可从文件App/Filza导出），不要用 tmp：tmp 不暴露且会被系统清理 */
  NSArray *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
  NSString *dir = paths.count ? paths[0] : NSTemporaryDirectory();
  return [dir stringByAppendingPathComponent:@"gacpoints.log"];
}
+ (void)log:(NSString *)line {
  static NSLock *lock = nil;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ lock = [[NSLock alloc] init]; });
  [lock lock];
  @try {
    NSDateFormatter *f = [[NSDateFormatter alloc] init];
    [f setDateFormat:@"HH:mm:ss"];
    NSString *s = [NSString stringWithFormat:@"[%@] %@\n", [f stringFromDate:[NSDate date]], line];
    NSString *p = [self logPath];
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:p];
    if (!fh) {
      [[NSData data] writeToFile:p atomically:YES];
      fh = [NSFileHandle fileHandleForWritingAtPath:p];
    }
    if (fh) {
      unsigned long long sz = [fh seekToEndOfFile];
      if (sz > 512 * 1024) {
        [fh truncateFileAtOffset:0];
      } else {
        [fh seekToEndOfFile];
      }
      [fh writeData:[s dataUsingEncoding:NSUTF8StringEncoding]];
      [fh closeFile];
    }
  } @catch (NSException *e) {
    NSLog(@"[GACPoints] log err %@", e);
  }
  [lock unlock];
}
+ (void)clearLog {
  [[NSData data] writeToFile:[self logPath] atomically:YES];
  [self log:@"logs cleared"];
}
+ (NSDictionary *)config {
  return @{
    @"enabled":    @([self flag:@"enabled" def:YES]),
    @"sign":       @([self flag:@"sign" def:YES]),
    @"dailyTryCap":@([self num:@"dailyTryCap" def:2]),
    @"interval":   @(8)
  };
}
+ (void)applyDrain:(NSDictionary *)d {
  if (![d isKindOfClass:[NSDictionary class]]) return;
  NSArray *lines = d[@"log"];
  if ([lines isKindOfClass:[NSArray class]]) {
    for (id l in lines) {
      if ([l isKindOfClass:[NSString class]]) {
        if ([l hasPrefix:@"GACP_RISK|"]) {
          [self log:l];
          [self setNum:@"riskLast" val:(NSInteger)[[NSDate date] timeIntervalSince1970]];
        } else {
          [self log:[@"JS>> " stringByAppendingString:l]];
        }
      }
    }
  }
  NSDictionary *st = d[@"stats"];
  if ([st isKindOfClass:[NSDictionary class]]) {
    NSString *day = st[@"date"];
    if (day) [[self defs] setObject:day forKey:[self k:@"statsDate"]];
    [[self defs] setObject:st forKey:[self k:@"stats"]];
    [[self defs] synchronize];
  }
  NSNumber *cu = d[@"coolUntil"];
  if ([cu isKindOfClass:[NSNumber class]]) {
    [self setNum:@"coolUntil" val:[cu longLongValue]];
  }
  NSNumber *lv = d[@"level"];
  if ([lv isKindOfClass:[NSNumber class]]) [self setNum:@"riskLevel" val:[lv integerValue]];
  NSNumber *pl = d[@"punishLock"];
  if ([pl isKindOfClass:[NSNumber class]]) [self setFlag:@"punishLock" val:[pl boolValue]];
  NSNumber *sq = d[@"serverQuota"];
  if ([sq isKindOfClass:[NSNumber class]]) [self setNum:@"serverQuota" val:[sq integerValue]];
  NSNumber *wd = d[@"watchdog"];
  if ([wd isKindOfClass:[NSNumber class]] && [wd boolValue]) {
    [self log:@"WATCHDOG stop: inject paused, use manual trigger to resume"];
  }
  NSDictionary *ban = d[@"sceneBan"];
  if ([ban isKindOfClass:[NSDictionary class]]) [[self defs] setObject:ban forKey:[self k:@"sceneBan"]];
  NSString *cr = d[@"coolReason"];
  if ([cr isKindOfClass:[NSString class]] && cr.length > 0) {
    [[self defs] setObject:cr forKey:[self k:@"coolReason"]];
  }
  [[self defs] synchronize];
}
+ (NSString *)statusText {
  NSDictionary *st = [[self defs] objectForKey:[self k:@"stats"]];
  NSInteger attempt = [st[@"attempt"] integerValue];
  NSInteger feed = [st[@"feedToday"] integerValue];
  NSInteger l1 = [st[@"l1"] integerValue];
  NSInteger l2 = [st[@"l2"] integerValue];
  NSInteger l3 = [st[@"l3"] integerValue];
  NSInteger cap = [self num:@"dailyCap" def:30];
  NSInteger cool = [self num:@"coolUntil" def:0];
  NSInteger left = cool > (NSInteger)[[NSDate date] timeIntervalSince1970]
      ? (cool - (NSInteger)[[NSDate date] timeIntervalSince1970]) / 60 : 0;
  BOOL lock = [self flag:@"punishLock" def:NO];
  NSInteger sq = [self num:@"serverQuota" def:-1];
  if (sq >= 0) cap = MIN(cap, sq);
  return [NSString stringWithFormat:@"%@ EN=%d %ld/%ld%@ 饲料+%ld L%ld/%ld/%ld 冷却%ldm%@",
          lock ? @"LOCK" : @"OK", [self flag:@"enabled" def:NO],
          (long)attempt, (long)cap, sq >= 0 ? @"(服务端额度)" : @"", (long)feed,
          (long)l1, (long)l2, (long)l3, (long)left, lock ? @" 需人工解锁" : @""];
}
@end

#pragma mark - Window (仅命中悬浮窗区域，不拦截淘宝操作)

@interface GACPWindow : UIWindow
@end
@implementation GACPWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
  UIView *hit = [super hitTest:point withEvent:event];
  if (hit == self.rootViewController.view || hit == self) return nil;
  return hit;
}
@end

#pragma mark - Float UI

@interface GACPFloatView : UIView
@property (nonatomic, strong) UIView *collapsed;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UIView *panelWrap;      // 独立加到 window，非按钮子视图
@property (nonatomic, strong) UIView *backdrop;       // 展开时全屏透明遮罩，点任意处即关闭
@property (nonatomic, strong) UIScrollView *panel;
@property (nonatomic, strong) UILabel *detailLabel;
@property (nonatomic, assign) BOOL expanded;
@property (nonatomic, assign) CGPoint dragStart;
- (void)buildPanel;
- (UIView *)panelHost;
- (void)positionPanel;
- (void)closePanel;
- (void)onPanelPan:(UIPanGestureRecognizer *)g;
@end

static GACPWindow *gacpWindow = nil;
static GACPFloatView *gacpFloat = nil;

static void GACPRefreshConfig(void);

@implementation GACPFloatView

- (instancetype)initWithFrame:(CGRect)frame {
  self = [super initWithFrame:frame];
  if (self) {
    self.backgroundColor = [UIColor clearColor];
    self.clipsToBounds = NO;
    [self buildCollapsed];
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPan:)];
    [self.collapsed addGestureRecognizer:pan];
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onTap)];
    [self.collapsed addGestureRecognizer:tap];
    [self refresh];
  }
  return self;
}
/* AntForestPort 风格：46x46 半透明小圆按钮，不遮挡页面；可拖、贴边吸附、位置持久化 */
- (void)buildCollapsed {
  CGFloat d = 46;
  self.collapsed = [[UIView alloc] initWithFrame:CGRectMake(0, 0, d, d)];
  self.collapsed.backgroundColor = [[UIColor colorWithRed:0.10 green:0.12 blue:0.16 alpha:1.0] colorWithAlphaComponent:0.82];
  self.collapsed.layer.cornerRadius = d / 2;
  self.collapsed.layer.borderWidth = 1.5;
  self.collapsed.layer.borderColor = [UIColor colorWithRed:0.60 green:0.62 blue:0.66 alpha:0.7].CGColor;
  self.statusLabel = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, d, d)];
  self.statusLabel.text = @"祺";
  self.statusLabel.textColor = [UIColor whiteColor];
  self.statusLabel.font = [UIFont boldSystemFontOfSize:14];
  self.statusLabel.textAlignment = NSTextAlignmentCenter;
  self.statusLabel.userInteractionEnabled = NO;
  [self.collapsed addSubview:self.statusLabel];
  [self addSubview:self.collapsed];
  self.frame = CGRectMake(self.frame.origin.x, self.frame.origin.y, d, d);
}
/* 面板容器挂在 window 的 rootView 上，46x46 小按钮绝不能把 290x430 的面板塞进去 */
- (UIView *)panelHost {
  UIWindow *win = gacpWindow ?: [UIApplication sharedApplication].keyWindow;
  return win.rootViewController.view ?: win;
}
- (void)positionPanel {
  if (!self.panelWrap) return;
  UIView *host = [self panelHost];
  CGRect base = [self convertRect:self.bounds toView:host];
  CGSize sz = self.panelWrap.frame.size;
  CGFloat sw = host.bounds.size.width;
  /* 贴左→面板在右侧展开，贴右→面板在左侧展开，避免挡住小按钮 */
  CGFloat x = (base.origin.x + base.size.width / 2 < sw / 2)
      ? CGRectGetMaxX(base) + 6 : base.origin.x - sz.width - 6;
  x = MAX(6, MIN(sw - sz.width - 6, x));
  CGFloat y = base.origin.y;
  y = MAX(6, MIN(host.bounds.size.height - sz.height - 6, y));
  self.panelWrap.frame = CGRectMake(x, y, sz.width, sz.height);
}
- (void)buildPanel {
  CGFloat w = 290, h = 430;
  UIView *host = [self panelHost];
  self.panelWrap = [[UIView alloc] initWithFrame:CGRectMake(0, 0, w, h)];
  self.panelWrap.hidden = YES;
  self.panelWrap.backgroundColor = [[UIColor colorWithRed:0.10 green:0.12 blue:0.16 alpha:1.0] colorWithAlphaComponent:0.96];
  self.panelWrap.layer.cornerRadius = 14;
  self.panelWrap.layer.borderWidth = 1;
  self.panelWrap.layer.borderColor = [UIColor colorWithRed:0.30 green:0.72 blue:0.52 alpha:0.7].CGColor;
  self.panelWrap.clipsToBounds = YES;
  /* 展开时铺一层极淡遮罩：点面板外任意处即关闭，不用再找收起按钮 */
  self.backdrop = [[UIView alloc] initWithFrame:host.bounds];
  self.backdrop.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.12];
  self.backdrop.hidden = YES;
  UITapGestureRecognizer *btap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(closePanel)];
  [self.backdrop addGestureRecognizer:btap];
  [host addSubview:self.backdrop];
  UIView *handle = [[UIView alloc] initWithFrame:CGRectMake(0, 0, w, 26)];
  handle.backgroundColor = [UIColor clearColor];
  UILabel *grip = [[UILabel alloc] initWithFrame:CGRectMake(0, 2, w, 20)];
  grip.text = @"≡  拖动此处移动";
  grip.textAlignment = NSTextAlignmentCenter;
  grip.textColor = [UIColor colorWithRed:0.42 green:0.90 blue:0.68 alpha:1.0];
  grip.font = [UIFont systemFontOfSize:10];
  [handle addSubview:grip];
  UIPanGestureRecognizer *ppan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPanelPan:)];
  [handle addGestureRecognizer:ppan];
  UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
  close.frame = CGRectMake(w - 38, 0, 34, 26);
  [close setTitle:@"×" forState:UIControlStateNormal];
  [close setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
  close.titleLabel.font = [UIFont boldSystemFontOfSize:20];
  [close addTarget:self action:@selector(closePanel) forControlEvents:UIControlEventTouchUpInside];
  [handle addSubview:close];
  self.panel = [[UIScrollView alloc] initWithFrame:CGRectMake(0, 26, w, h - 26)];
  self.panel.backgroundColor = [UIColor clearColor];

  CGFloat y = 12;
  UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(14, y, w - 28, 24)];
  title.text = [NSString stringWithFormat:@"%@  |  保号优先", GACP_VER];
  title.textColor = [UIColor colorWithRed:0.42 green:0.90 blue:0.68 alpha:1.0];
  title.font = [UIFont boldSystemFontOfSize:13];
  [self.panel addSubview:title]; y += 30;

  self.detailLabel = [[UILabel alloc] initWithFrame:CGRectMake(14, y, w - 28, 56)];
  self.detailLabel.textColor = [UIColor lightGrayColor];
  self.detailLabel.font = [UIFont systemFontOfSize:11];
  self.detailLabel.numberOfLines = 3;
  [self.panel addSubview:self.detailLabel]; y += 62;

  NSArray *items = @[
    @{@"key": @"enabled", @"label": @"总开关(默认开,关=全停)"},
    @{@"key": @"sign",    @"label": @"每日静默签到"}
  ];
  for (NSDictionary *it in items) {
    UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(14, y, w - 90, 28)];
    l.text = it[@"label"];
    l.textColor = [UIColor whiteColor];
    l.font = [UIFont systemFontOfSize:12];
    [self.panel addSubview:l];
    UISwitch *sw = [[UISwitch alloc] initWithFrame:CGRectMake(w - 68, y, 51, 31)];
    sw.on = [GACPStore flag:it[@"key"] def:YES];
    sw.tag = [it[@"key"] hash] & 0xFFFF;
    objc_setAssociatedObject(sw, "gacp_key", it[@"key"], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [sw addTarget:self action:@selector(onSwitch:) forControlEvents:UIControlEventValueChanged];
    [self.panel addSubview:sw];
    y += 36;
  }
  y += 6;
  {
    NSString *key = @"dailyTryCap";
    NSInteger def = 2, lo = 1, hi = 5;
    UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(14, y, w - 28, 20)];
    l.text = [NSString stringWithFormat:@"每日尝试上限: %ld（%ld-%ld,防黑号）",
              (long)[GACPStore num:key def:def], (long)lo, (long)hi];
    l.textColor = [UIColor whiteColor];
    l.font = [UIFont systemFontOfSize:11];
    l.tag = 900;
    [self.panel addSubview:l];
    UISlider *sl = [[UISlider alloc] initWithFrame:CGRectMake(14, y + 22, w - 28, 24)];
    sl.minimumValue = lo; sl.maximumValue = hi;
    sl.value = [GACPStore num:key def:def];
    sl.tag = 800;
    objc_setAssociatedObject(sl, "gacp_key", key, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [sl addTarget:self action:@selector(onSlider:) forControlEvents:UIControlEventValueChanged];
    [self.panel addSubview:sl];
    y += 52;
  }

  NSArray *btns = @[@"手动触发一次", @"清除风控冷却", @"清空日志", @"收起"];
  CGFloat bw = (w - 36) / 2;
  for (int i = 0; i < btns.count; i++) {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.frame = CGRectMake(14 + (i % 2) * (bw + 8), y + (i / 2) * 38, bw, 32);
    [b setTitle:btns[i] forState:UIControlStateNormal];
    [b setTitleColor:[UIColor colorWithRed:0.42 green:0.90 blue:0.68 alpha:1.0] forState:UIControlStateNormal];
    b.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.10];
    b.layer.cornerRadius = 8;
    b.tag = 700 + i;
    [b addTarget:self action:@selector(onButton:) forControlEvents:UIControlEventTouchUpInside];
    [self.panel addSubview:b];
  }
  y += 84;
  self.panel.contentSize = CGSizeMake(w, y + 10);
  [self.panelWrap addSubview:self.panel];
  [self.panelWrap addSubview:handle];
  [host addSubview:self.panelWrap];
  [self positionPanel];
}
- (void)refresh {
  self.statusLabel.text = @"祺";
  NSDictionary *st = [[NSUserDefaults standardUserDefaults] objectForKey:[NSString stringWithFormat:@"%@stats", GACP_PRE]];
  NSInteger cool = [GACPStore num:@"coolUntil" def:0];
  NSInteger left = cool > (NSInteger)[[NSDate date] timeIntervalSince1970]
      ? (cool - (NSInteger)[[NSDate date] timeIntervalSince1970]) / 60 : 0;
  NSString *reason = [[NSUserDefaults standardUserDefaults] objectForKey:[NSString stringWithFormat:@"%@coolReason", GACP_PRE]];
  NSInteger ok = [st[@"success"] integerValue];
  NSInteger fails = [st[@"fail"] integerValue];
  NSInteger bans = [[[NSUserDefaults standardUserDefaults] objectForKey:[NSString stringWithFormat:@"%@sceneBan", GACP_PRE]] count];
  NSString *base = [NSString stringWithFormat:@"%@\n成功 %ld 失败 %ld 风控记录 %ld",
                    [GACPStore statusText], (long)ok, (long)fails, (long)bans];
  if ([GACPStore flag:@"punishLock" def:NO]) {
    self.detailLabel.text = [NSString stringWithFormat:@"账号级功能限制(L3)已锁：%@\n静默24-72h，仅人工确认后解锁，勿硬刷", reason ?: @"PUNISH"];
  } else if (left > 0) {
    self.detailLabel.text = [NSString stringWithFormat:@"风控冷却 %ld 分钟：%@\n%@", (long)left, reason ?: @"安全策略", base];
  } else {
    self.detailLabel.text = base;
  }
  UIColor *border = [GACPStore flag:@"enabled" def:NO]
      ? [UIColor colorWithRed:0.30 green:0.85 blue:0.55 alpha:0.9]
      : [UIColor colorWithRed:0.60 green:0.62 blue:0.66 alpha:0.7];
  self.collapsed.layer.borderColor = border.CGColor;
}
- (void)closePanel {
  self.expanded = NO;
  self.panelWrap.hidden = YES;
  self.backdrop.hidden = YES;
  [self refresh];
}
- (void)onTap {
  if (self.expanded) { [self closePanel]; return; }
  self.expanded = YES;
  [self positionPanel];
  self.panelWrap.hidden = NO;
  self.backdrop.hidden = NO;
  UIView *host = [self panelHost];
  [host bringSubviewToFront:self.panelWrap];
  [host bringSubviewToFront:self];
  [self refresh];
}
- (void)onPan:(UIPanGestureRecognizer *)g {
  /* 展开状态同样允许拖动，否则悬浮窗等于被钉死 */
  CGPoint p = [g translationInView:self.superview];
  CGPoint c = self.center;
  c.x += p.x; c.y += p.y;
  CGFloat r = self.bounds.size.width / 2;
  CGSize scr = [UIScreen mainScreen].bounds.size;
  c.x = MAX(r + 4, MIN(scr.width - r - 4, c.x));
  c.y = MAX(r + 40, MIN(scr.height - r - 40, c.y));
  self.center = c;
  if (self.panelWrap && !self.panelWrap.hidden) {
    CGPoint wc = self.panelWrap.center;
    wc.x += p.x; wc.y += p.y;
    self.panelWrap.center = wc;
  }
  [g setTranslation:CGPointMake(0, 0) inView:self.superview];
  if (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled) {
    CGFloat x = (self.center.x < scr.width / 2) ? r + 4 : scr.width - r - 4;
    CGFloat y = self.center.y;
    [UIView animateWithDuration:0.18 animations:^{ self.center = CGPointMake(x, y); }];
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setDouble:(double)x forKey:[NSString stringWithFormat:@"%@btnX", GACP_PRE]];
    [ud setDouble:(double)y forKey:[NSString stringWithFormat:@"%@btnY", GACP_PRE]];
    [ud synchronize];
    if (self.expanded) {
      dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.22 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self positionPanel];
      });
    }
  }
}
- (void)onPanelPan:(UIPanGestureRecognizer *)g {
  CGPoint p = [g translationInView:g.view.superview];
  CGPoint wc = self.panelWrap.center;
  wc.x += p.x; wc.y += p.y;
  self.panelWrap.center = wc;
  CGPoint c = self.center;
  c.x += p.x; c.y += p.y;
  self.center = c;
  [g setTranslation:CGPointMake(0, 0) inView:g.view.superview];
}
- (void)onSwitch:(UISwitch *)sw {
  NSString *key = objc_getAssociatedObject(sw, "gacp_key");
  if (!key) return;
  [GACPStore setFlag:key val:sw.on];
  if ([key isEqualToString:@"enabled"] && !sw.on) {
    [GACPStore log:@"SET enabled=0 -> 已停止所有动作(静默签到/抓token/JS注入/网络请求)"];
  } else {
    [GACPStore log:[NSString stringWithFormat:@"SET %@=%d", key, sw.on]];
  }
  GACPRefreshConfig();
  [self refresh];
}
- (void)onSlider:(UISlider *)sl {
  NSString *key = objc_getAssociatedObject(sl, "gacp_key");
  if (!key) return;
  [GACPStore setNum:key val:(NSInteger)sl.value];
  for (UIView *v in self.panel.subviews) {
    if ([v isKindOfClass:[UILabel class]] && v.tag == 900 + sl.tag - 800) {
      ((UILabel *)v).text = [NSString stringWithFormat:@"每日尝试上限: %ld（1-5,防黑号）", (long)sl.value];
    }
  }
  GACPRefreshConfig();
}
- (void)onButton:(UIButton *)b {
  if (b.tag == 700) {
    if (![GACPStore flag:@"enabled" def:YES]) {
      [GACPStore log:@"MANUAL blocked: 总开关已关, 不执行任何动作"];
      return;
    }
    GACPRefreshConfig();
    GACPPumpOnce(YES);
  } else if (b.tag == 701) {
    [GACPStore setNum:@"coolUntil" val:0];
    [GACPStore setFlag:@"punishLock" val:NO];
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    [d removeObjectForKey:[NSString stringWithFormat:@"%@coolReason", GACP_PRE]];
    [d removeObjectForKey:[NSString stringWithFormat:@"%@sceneBan", GACP_PRE]];
    [d removeObjectForKey:[NSString stringWithFormat:@"%@riskLevel", GACP_PRE]];
    [d synchronize];
    [GACPStore log:@"COOLDOWN / L3 LOCK cleared by user (confirm 24-72h rest first)"];
    GACPAdminJS(@"window.__gacpClearCooldown&&window.__gacpClearCooldown()");
    [self refresh];
  } else if (b.tag == 702) {
    [GACPStore clearLog];
  } else if (b.tag == 703) {
    [self closePanel];
  }
}
@end

#pragma mark - WebView hooks & pump

static NSHashTable *gacpWebs = nil;
static NSTimeInterval gacpLastDiag = 0;   /* 诊断日志限频 */
static NSTimeInterval gacpLastDrainWarn = 0;
static NSTimeInterval gacpLastInjectLog = 0;

/* 视图树兜底扫描：部分 TB 容器用 WKWebView 子类/非标准初始化，
   init swizzle 抓不到，直接从 window 树里找出来注册。 */
static void GACPScanView(UIView *v) {
  if (!v) return;
  if ([v isKindOfClass:[WKWebView class]]) GACPRegisterWeb((WKWebView *)v);
  for (UIView *s in v.subviews) GACPScanView(s);
}
static void GACPScanWebs(void) {
  @try {
    for (UIWindow *w in [UIApplication sharedApplication].windows) GACPScanView(w);
    if (@available(iOS 13.0, *)) {
      for (UIScene *sc in [UIApplication sharedApplication].connectedScenes) {
        if ([sc isKindOfClass:[UIWindowScene class]]) {
          for (UIWindow *w in ((UIWindowScene *)sc).windows) GACPScanView(w);
        }
      }
    }
  } @catch (NSException *e) {}
}
static void GACPDiag(NSString *line) {
  NSTimeInterval t = [[NSDate date] timeIntervalSince1970];
  if (t - gacpLastDiag < 30) return;   /* 最多 30s 一条，不刷屏 */
  gacpLastDiag = t;
  [GACPStore log:line];
}
static void GACPDrainWarn(NSString *why) {
  NSTimeInterval t = [[NSDate date] timeIntervalSince1970];
  if (t - gacpLastDrainWarn < 30) return;
  gacpLastDrainWarn = t;
  [GACPStore log:[@"DRAIN none: " stringByAppendingString:why]];
}

static void GACPEnsureWindow(void) {
  if (gacpWindow) return;
  CGRect b = [UIScreen mainScreen].bounds;
  UIWindowScene *scene = nil;
  if (@available(iOS 13.0, *)) {
    for (UIScene *sc in [UIApplication sharedApplication].connectedScenes) {
      if ([sc isKindOfClass:[UIWindowScene class]] && sc.activationState == UISceneActivationStateForegroundActive) {
        scene = (UIWindowScene *)sc; break;
      }
    }
  }
  if (scene) {
    gacpWindow = [[GACPWindow alloc] initWithWindowScene:scene];
  } else {
    gacpWindow = [[GACPWindow alloc] initWithFrame:b];
  }
  gacpWindow.frame = b;
  gacpWindow.windowLevel = UIWindowLevelAlert + 1;
  gacpWindow.backgroundColor = [UIColor clearColor];
  gacpWindow.clipsToBounds = NO;
  UIViewController *vc = [[UIViewController alloc] init];
  vc.view.backgroundColor = [UIColor clearColor];
  gacpWindow.rootViewController = vc;
  NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
  CGFloat cx = [ud doubleForKey:[NSString stringWithFormat:@"%@btnX", GACP_PRE]];
  CGFloat cy = [ud doubleForKey:[NSString stringWithFormat:@"%@btnY", GACP_PRE]];
  if (cx <= 0) cx = b.size.width - 23 - 10;
  if (cy <= 0) cy = 160;
  gacpFloat = [[GACPFloatView alloc] initWithFrame:CGRectMake(cx - 23, cy - 23, 46, 46)];
  [vc.view addSubview:gacpFloat];
  [gacpFloat buildPanel];   /* 加入视图层级后才能正确换算面板坐标 */
  gacpWindow.hidden = NO;
  [GACPStore log:[NSString stringWithFormat:@"%@ loaded | enabled=%d | log=%@", GACP_VER, [GACPStore flag:@"enabled" def:YES], [GACPStore logPath]]];
  [GACPStore log:@"hooks installed (WKWebView swizzle + 2s pump + silent sign on launch + float UI)"];
}

static void GACPRegisterWeb(WKWebView *w) {
  if (!w || !gacpWebs) return;
  @synchronized (gacpWebs) { [gacpWebs addObject:w]; }
}

#pragma mark - 静默签到核心 (ObjC 侧, 打开 APP 即自动执行)

static NSTimeInterval gacpLastAuthCap = 0;
static NSTimeInterval gacpLastSignTry = 0;
static NSTimeInterval gacpLastWaitLog = 0;
static BOOL gacpSignBusy = NO;

static NSString *GACPDateStr(void) {
  NSDateFormatter *f = [[NSDateFormatter alloc] init];
  f.dateFormat = @"yyyy-MM-dd";
  [f setTimeZone:[NSTimeZone localTimeZone]];
  return [f stringFromDate:[NSDate date]];
}
static NSString *GACPToken(void) {
  return [[NSUserDefaults standardUserDefaults] stringForKey:[NSString stringWithFormat:@"%@token", GACP_PRE]] ?: @"";
}
static NSString *GACPDeviceId(void) {
  NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
  NSString *k = [NSString stringWithFormat:@"%@deviceId", GACP_PRE];
  NSString *d = [ud stringForKey:k];
  if (!d || d.length < 12) {
    NSMutableString *s = [NSMutableString string];
    const char *cs = "abcdef0123456789";
    for (int i = 0; i < 20; i++) [s appendFormat:@"%c", cs[arc4random_uniform(16)]];
    d = s;
    [ud setObject:d forKey:k];
    [ud synchronize];
  }
  return d;
}
static NSString *GACPUA(void) {
  return [[NSUserDefaults standardUserDefaults] stringForKey:[NSString stringWithFormat:@"%@ua", GACP_PRE]] ?:
    @"Mozilla/5.0 (iPhone; CPU iPhone OS 14_4 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148";
}
static BOOL GACPCooled(void) {
  NSInteger until = [GACPStore num:@"coolUntil" def:0];
  return until > (NSInteger)[[NSDate date] timeIntervalSince1970];
}
static void GACPCool(NSInteger minutes, NSString *reason) {
  NSInteger until = (NSInteger)[[NSDate date] timeIntervalSince1970] + minutes * 60;
  [GACPStore setNum:@"coolUntil" val:until];
  [GACPStore setNum:@"riskLevel" val:1];
  [[NSUserDefaults standardUserDefaults] setObject:reason ?: @"risk"
                                            forKey:[NSString stringWithFormat:@"%@coolReason", GACP_PRE]];
  [[NSUserDefaults standardUserDefaults] synchronize];
  [GACPStore log:[NSString stringWithFormat:@"SILENT RISK|%@ -> 冷却 %ld 分钟", reason ?: @"risk", (long)minutes]];
}

/* 从任意 gacmotor.com WebView 抓真机 accessToken / UA; 不依赖页面路由 */
static void GACPCaptureAuth(void) {
  if (![GACPStore flag:@"enabled" def:YES]) return;   /* 总开关关: 0 动作 */
  /* 今日已完成签到: 不再抓 token/UA, 0 动作 */
  if ([[[NSUserDefaults standardUserDefaults] stringForKey:
        [NSString stringWithFormat:@"%@signDate", GACP_PRE]] isEqualToString:GACPDateStr()]) return;
  NSTimeInterval t = [[NSDate date] timeIntervalSince1970];
  if (t - gacpLastAuthCap < 8) return;
  gacpLastAuthCap = t;
  if (!gacpWebs) return;
  NSArray *arr;
  @synchronized (gacpWebs) { arr = [gacpWebs allObjects]; }
  NSString *js = @"(function(){var t='';"
    "var ks=['accessToken','apptoken','token','GAC_ACCESS_TOKEN','gac_accessToken','gacmotor_at'];"
    "for(var i=0;i<ks.length;i++){try{var v=localStorage.getItem(ks[i]);if(v&&v.length>20){t=v;break;}}catch(e){}}"
    "if(!t){try{var m=document.cookie.match(/(?:accessToken|apptoken|token)=([^;]+)/i);"
    "if(m&&m[1].length>20)t=decodeURIComponent(m[1]);}catch(e){}}"
    "if(!t&&window.__gacpToken)t=window.__gacpToken;"
    "return JSON.stringify({t:t,ua:navigator.userAgent||'',host:location.hostname||''});})()";
  for (WKWebView *w in arr) {
    NSString *url = w.URL.absoluteString ?: @"";
    if ([url rangeOfString:@"gacmotor.com" options:NSCaseInsensitiveSearch].location == NSNotFound) continue;
    @try {
      [w evaluateJavaScript:js completionHandler:^(id ret, NSError *err) {
        if (err || ![ret isKindOfClass:[NSString class]]) return;
        NSData *d = [(NSString *)ret dataUsingEncoding:NSUTF8StringEncoding];
        NSDictionary *j = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
        if (![j isKindOfClass:[NSDictionary class]]) return;
        NSString *tk = j[@"t"];
        NSString *ua = j[@"ua"];
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        BOOL changed = NO;
        if ([tk isKindOfClass:[NSString class]] && tk.length > 20 &&
            ![tk isEqualToString:[ud stringForKey:[NSString stringWithFormat:@"%@token", GACP_PRE]]]) {
          [ud setObject:tk forKey:[NSString stringWithFormat:@"%@token", GACP_PRE]];
          [GACPStore log:@"AUTH token captured from WebView (真机)"];
          changed = YES;
        }
        if ([ua isKindOfClass:[NSString class]] && ua.length > 30 &&
            ![ua isEqualToString:[ud stringForKey:[NSString stringWithFormat:@"%@ua", GACP_PRE]]]) {
          [ud setObject:ua forKey:[NSString stringWithFormat:@"%@ua", GACP_PRE]];
          changed = YES;
        }
        if (changed) [ud synchronize];
      }];
    } @catch (NSException *e) {}
  }
}

static void GACPRequest(NSString *method, NSString *path, NSDictionary *body,
                        void (^cb)(NSDictionary *j)) {
  NSString *tk = GACPToken();
  NSString *url = [@"https://next.gacmotor.com/app" stringByAppendingString:path];
  NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]
                                                    cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                timeoutInterval:15];
  req.HTTPMethod = method;
  req.HTTPBody = body ? [NSJSONSerialization dataWithJSONObject:body options:0 error:nil] : nil;
  [req setValue:tk forHTTPHeaderField:@"apptoken"];
  [req setValue:tk forHTTPHeaderField:@"token"];
  [req setValue:@"6.2.4" forHTTPHeaderField:@"version"];
  [req setValue:@"6.0.14" forHTTPHeaderField:@"terminalVersion"];
  [req setValue:@"H5" forHTTPHeaderField:@"terminal"];
  [req setValue:@"iOS" forHTTPHeaderField:@"platformNo"];
  [req setValue:GACPDeviceId() forHTTPHeaderField:@"deviceId"];
  [req setValue:@"" forHTTPHeaderField:@"dealerapptoken"];
  [req setValue:@"" forHTTPHeaderField:@"x-app-header"];
  [req setValue:@"*/*" forHTTPHeaderField:@"Accept"];
  [req setValue:@"zh-CN,zh-Hans;q=0.9" forHTTPHeaderField:@"Accept-Language"];
  [req setValue:GACPUA() forHTTPHeaderField:@"User-Agent"];
  [req setValue:@"https://next.gacmotor.com/app/h5/welfare/mission-center/index?isAuto=true"
forHTTPHeaderField:@"Referer"];
  if (body) [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
  [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
    NSDictionary *j = nil;
    if (data) {
      id o = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
      if ([o isKindOfClass:[NSDictionary class]]) j = o;
    }
    if (!j) j = @{@"resultCode": err ? @"NET" : @"PARSE"};
    dispatch_async(dispatch_get_main_queue(), ^{ cb(j); });
  }] resume];
}

/* 打开 APP 静默签到: signStatus -> getRiskLevelCommon -> submitHc -> 复查
 * 防黑号: 每天最多尝试 dailyTryCap 次(默认2), 达到后当日 0 请求; 失败即冷却 */
static void GACPSilentSign(void) {
  if (![GACPStore flag:@"enabled" def:YES]) return;     /* 总开关关=停全部 */
  if (![GACPStore flag:@"sign" def:YES]) return;
  if (gacpSignBusy || GACPCooled()) return;
  NSTimeInterval t = [[NSDate date] timeIntervalSince1970];
  if (t - gacpLastSignTry < 300) return;                 /* 5分钟内不重复尝试 */
  NSString *tk = GACPToken();
  if (tk.length < 20) {                                  /* 未登录/拿不到token: 静默等待, 不刷屏 */
    if (t - gacpLastWaitLog >= 1800) {
      gacpLastWaitLog = t;
      [GACPStore log:@"SILENT waiting: 无真机登录态(token缺失), 0 请求"];
    }
    return;
  }
  NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
  NSString *today = GACPDateStr();
  if ([[ud stringForKey:[NSString stringWithFormat:@"%@signDate", GACP_PRE]] isEqualToString:today]) {
    if (t - gacpLastWaitLog >= 3600) {
      gacpLastWaitLog = t;
      [GACPStore log:@"SILENT 今日已完成并记录, 后续 0 请求"];
    }
    return;
  }
  /* 每日尝试次数闸门: 无论打开 APP 多少次, 当天最多发 dailyTryCap 次签到链 */
  NSInteger cap = [GACPStore num:@"dailyTryCap" def:2];
  if (cap < 1) cap = 1;
  if (cap > 5) cap = 5;
  NSString *tryKey = [NSString stringWithFormat:@"%@tryDate", GACP_PRE];
  NSString *cntKey = [NSString stringWithFormat:@"%@tryCount", GACP_PRE];
  NSInteger tried = 0;
  if ([[ud stringForKey:tryKey] isEqualToString:today]) {
    tried = [ud integerForKey:cntKey];
  } else {
    tried = 0;
    [ud setObject:today forKey:tryKey];
  }
  if (tried >= cap) {
    if (t - gacpLastWaitLog >= 1800) {
      gacpLastWaitLog = t;
      [GACPStore log:[NSString stringWithFormat:@"SILENT 今日已尝试 %ld/%ld 次上限, 停止(防黑号)", (long)tried, (long)cap]];
    }
    return;
  }
  tried++;
  [ud setInteger:tried forKey:cntKey];
  [ud synchronize];
  gacpSignBusy = YES;
  gacpLastSignTry = t;
  [GACPStore log:[NSString stringWithFormat:@"SILENT 开始静默签到检查 (今日第%ld/%ld次)", (long)tried, (long)cap]];

  GACPRequest(@"GET", @"/app-api/sign/signStatus", nil, ^(NSDictionary *j) {
    NSString *code = [NSString stringWithFormat:@"%@", j[@"resultCode"] ?: @""];
    NSString *msg = [NSString stringWithFormat:@"%@", j[@"resultMsg"] ?: @""];
    if (![code isEqualToString:@"0"]) {
      gacpSignBusy = NO;
      if ([code isEqualToString:@"E4000022"] || [code isEqualToString:@"E4000021"] ||
          [msg rangeOfString:@"登录"].location != NSNotFound) {
        [ud removeObjectForKey:[NSString stringWithFormat:@"%@token", GACP_PRE]];
        [ud synchronize];
        [GACPStore log:@"SILENT token 失效, 已清除等待真机重新登录"];
      } else if ([msg rangeOfString:@"RGV587"].location != NSNotFound ||
                 [msg rangeOfString:@"挤爆"].location != NSNotFound) {
        GACPCool(240, @"signStatus 风控");
      } else {
        [GACPStore log:[NSString stringWithFormat:@"SILENT signStatus 异常 %@ %@ -> 冷却60分", code, msg]];
        GACPCool(60, @"signStatus 异常");
      }
      return;
    }
    if ([j[@"data"] isKindOfClass:[NSNumber class]] && [j[@"data"] boolValue]) {
      [ud setObject:today forKey:[NSString stringWithFormat:@"%@signDate", GACP_PRE]];
      [ud synchronize];
      gacpSignBusy = NO;
      [GACPStore log:@"SILENT 查状态=今日已签到 (服务端去重), 已记录, 后续 0 请求"];
      return;
    }
    GACPRequest(@"GET", @"/app-api/common/hcRiskControl/getRiskLevelCommon?eventId=signIn", nil, ^(NSDictionary *rj) {
      NSDictionary *rd = [rj[@"data"] isKindOfClass:[NSDictionary class]] ? rj[@"data"] : @{};
      NSString *lv = [NSString stringWithFormat:@"%@", rd[@"riskLevel"] ?: @""];
      NSString *reqid = [NSString stringWithFormat:@"%@", rd[@"requestId"] ?: @""];
      NSString *capt = [NSString stringWithFormat:@"%@", rd[@"captchaId"] ?: @""];
      if (![[NSString stringWithFormat:@"%@", rj[@"resultCode"] ?: @""] isEqualToString:@"0"] || reqid.length < 4) {
        gacpSignBusy = NO;
        [GACPStore log:@"SILENT 风控接口异常, 跳过本次 -> 冷却60分"];
        GACPCool(60, @"风控接口异常");
        return;
      }
      if ([lv isEqualToString:@"highRiskLevel"] || [lv isEqualToString:@"mediumRiskLevel"]) {
        gacpSignBusy = NO;
        GACPCool(1440, [NSString stringWithFormat:@"签到命中 %@ (不绕滑块)", lv]);
        return;
      }
      GACPRequest(@"POST", @"/app-api/sign/submitHc",
                  @{@"captchaId": capt, @"lastReq": reqid}, ^(NSDictionary *sj) {
        NSDictionary *sd = [sj[@"data"] isKindOfClass:[NSDictionary class]] ? sj[@"data"] : nil;
        NSString *scode = [NSString stringWithFormat:@"%@", sj[@"resultCode"] ?: @""];
        if (![scode isEqualToString:@"0"]) {
          gacpSignBusy = NO;
          NSString *sm = [NSString stringWithFormat:@"%@", sj[@"resultMsg"] ?: @""];
          if ([sm rangeOfString:@"RGV587" options:NSCaseInsensitiveSearch].location != NSNotFound ||
              [sm rangeOfString:@"挤爆" options:NSCaseInsensitiveSearch].location != NSNotFound ||
              [sm rangeOfString:@"captcha" options:NSCaseInsensitiveSearch].location != NSNotFound) {
            GACPCool(1440, @"submitHc 风控");
          } else {
            GACPCool(60, @"submitHc 失败");
          }
          [GACPStore log:[NSString stringWithFormat:@"SILENT submitHc 失败 %@ %@", scode, sm]];
          return;
        }
        GACPRequest(@"GET", @"/app-api/sign/signStatus", nil, ^(NSDictionary *v) {
          gacpSignBusy = NO;
          BOOL ok = [v[@"data"] isKindOfClass:[NSNumber class]] && [v[@"data"] boolValue];
          if (ok) {
            [ud setObject:today forKey:[NSString stringWithFormat:@"%@signDate", GACP_PRE]];
            [ud synchronize];
            [GACPStore log:[NSString stringWithFormat:@"SILENT 签到OK 连续%@天 奖励+%@G豆 (真机WebView环境), 已记录, 后续 0 请求",
                            sd[@"dayCount"] ?: @"?", sd[@"operationValue"] ?: @"?"]];
          } else {
            [GACPStore log:@"SILENT submitHc 返回0但复查未签到 -> 冷却60分"];
            GACPCool(60, @"签到未生效");
          }
        });
      });
    });
  });
}

static void GACPAdminJS(NSString *js) {
  if (!js) return;
  dispatch_async(dispatch_get_main_queue(), ^{
    if (!gacpWebs) return;
    NSArray *arr;
    @synchronized (gacpWebs) { arr = [gacpWebs allObjects]; }
    for (WKWebView *w in arr) {
      @try { [w evaluateJavaScript:js completionHandler:nil]; } @catch (NSException *e) {}
    }
  });
}

static void GACPRefreshConfig(void) {
  NSError *err = nil;
  NSData *data = [NSJSONSerialization dataWithJSONObject:[GACPStore config] options:0 error:&err];
  if (err || !data) return;
  NSString *json = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
  /* 必须传 JS 字符串字面量(JS 侧契约是 JSON.parse)。
     旧版直接插对象字面量 -> JSON.parse 收到 "[object Object]" -> CFG err 刷屏且配置不生效。 */
  NSString *esc = [[[json stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"]
                     stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""]
                     stringByReplacingOccurrencesOfString:@"\n" withString:@"\\n"];
  esc = [esc stringByReplacingOccurrencesOfString:@"\r" withString:@"\\r"];
  NSString *js = [NSString stringWithFormat:@"window.__gacpSetConfig&&window.__gacpSetConfig(\"%@\")", esc];
  GACPAdminJS(js);
}

static void GACPDrain(void) {
  if (![GACPStore flag:@"enabled" def:YES]) return;
  if (!gacpWebs) return;
  NSArray *arr;
  @synchronized (gacpWebs) { arr = [gacpWebs allObjects]; }
  for (WKWebView *w in arr) {
    @try {
      [w evaluateJavaScript:@"window.__gacpDrain?window.__gacpDrain():''" completionHandler:^(id ret, NSError *err) {
        if (err) {
          GACPDrainWarn([NSString stringWithFormat:@"evaluate err %@", err.localizedDescription ?: @"?"]);
          return;
        }
        /* 未注入 JS 的 WebView 返回空串 ''，属正常现象，不再误报「非JSON字符串」。 */
        NSString *s = [ret isKindOfClass:[NSString class]] ? (NSString *)ret : nil;
        if (!s || [s length] < 4) return;
        NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding];
        NSDictionary *obj = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
        if (![obj isKindOfClass:[NSDictionary class]]) {
          GACPDrainWarn(@"drain 返回非JSON内容");
          return;
        }
        [GACPStore applyDrain:obj];
        if (gacpFloat) [gacpFloat performSelectorOnMainThread:@selector(refresh) withObject:nil waitUntilDone:NO];
      }];
    } @catch (NSException *e) {}
  }
}

static void GACPPumpOnce(BOOL manual) {
  if (![GACPStore flag:@"enabled" def:YES]) return;   /* 总开关关: 全部停止, 不抓token/不注入/不请求 */
  /* 今日已签到并记录: 后续打开 APP 0 请求、0 JS 注入 */
  if ([[[NSUserDefaults standardUserDefaults] stringForKey:
        [NSString stringWithFormat:@"%@signDate", GACP_PRE]] isEqualToString:GACPDateStr()]) return;
  if (!gacpWebs) return;
  GACPCaptureAuth();
  GACPSilentSign();
  GACPScanWebs();
  GACPRefreshConfig();
  NSArray *arr;
  @synchronized (gacpWebs) { arr = [gacpWebs allObjects]; }
  if (!manual) GACPDiag([NSString stringWithFormat:@"PUMP webs=%ld", (long)arr.count]);
  for (WKWebView *w in arr) {
    @try {
      [w evaluateJavaScript:@"window.__gacpInstalled?1:0" completionHandler:^(id ret, NSError *err) {
        if (err || ![ret respondsToSelector:@selector(boolValue)] || ![ret boolValue]) {
          @try { [w evaluateJavaScript:GACP_JS completionHandler:^(id r2, NSError *e2) {
            if (e2) {
              NSString *em = e2.localizedDescription ?: @"";
              /* WKWebView已失效 = 页面销毁时的正常现象，忽略不刷屏 */
              if ([em rangeOfString:@"失效"].location == NSNotFound &&
                  [em rangeOfString:@"dealloc"].location == NSNotFound) {
                [GACPStore log:[NSString stringWithFormat:@"inject err %@", em]];
              }
            } else {
              NSTimeInterval it = [[NSDate date] timeIntervalSince1970];
              if (it - gacpLastInjectLog >= 30) {
                gacpLastInjectLog = it;
                [GACPStore log:@"JS injected (evaluate ok)"];
              }
              GACPRefreshConfig();
              if (manual) {
                @try { [w evaluateJavaScript:@"window.__gacpManual&&window.__gacpManual()" completionHandler:nil]; } @catch (NSException *e3) {}
              }
            }
          }]; } @catch (NSException *e) {}
        } else if (manual) {
          @try { [w evaluateJavaScript:@"window.__gacpManual&&window.__gacpManual()" completionHandler:nil]; } @catch (NSException *e) {}
        }
      }];
    } @catch (NSException *e) {}
  }
  if (!manual) GACPDrain();
}

#pragma mark - Swizzles

@interface WKWebView (GACPoints)
- (instancetype)gacp_initWithFrame:(CGRect)frame;
- (instancetype)gacp_initWithFrame:(CGRect)frame configuration:(WKWebViewConfiguration *)cfg;
- (instancetype)gacp_initWithCoder:(NSCoder *)coder;
- (void)gacp_evaluateJavaScript:(NSString *)js completionHandler:(void (^)(id, NSError *))completionHandler;
@end

@implementation WKWebView (GACPoints)
- (instancetype)gacp_initWithFrame:(CGRect)frame {
  id obj = [self gacp_initWithFrame:frame];
  GACPRegisterWeb(self);
  return obj;
}
- (instancetype)gacp_initWithFrame:(CGRect)frame configuration:(WKWebViewConfiguration *)cfg {
  id obj = [self gacp_initWithFrame:frame configuration:cfg];
  GACPRegisterWeb(self);
  return obj;
}
- (instancetype)gacp_initWithCoder:(NSCoder *)coder {
  id obj = [self gacp_initWithCoder:coder];
  GACPRegisterWeb(self);
  return obj;
}
- (void)gacp_evaluateJavaScript:(NSString *)js completionHandler:(void (^)(id, NSError *))completionHandler {
  [self gacp_evaluateJavaScript:js completionHandler:completionHandler];
  if ([js isKindOfClass:[NSString class]] && [js length] < 4000) {
    GACPRegisterWeb(self);
  }
}
@end

static void gacp_swizzle(Class cls, SEL orig, SEL alt) {
  Method a = class_getInstanceMethod(cls, orig);
  Method b = class_getInstanceMethod(cls, alt);
  if (!a || !b) return;
  if (class_addMethod(cls, orig, method_getImplementation(b), method_getTypeEncoding(b))) {
    class_replaceMethod(cls, alt, method_getImplementation(a), method_getTypeEncoding(a));
  } else {
    method_exchangeImplementations(a, b);
  }
}

__attribute__((constructor)) static void gacp_init(void) {
  @autoreleasepool {
    gacpWebs = [NSHashTable weakObjectsHashTable];
    dispatch_async(dispatch_get_main_queue(), ^{
      GACPEnsureWindow();
      gacp_swizzle([WKWebView class], @selector(initWithFrame:), @selector(gacp_initWithFrame:));
      gacp_swizzle([WKWebView class], @selector(initWithFrame:configuration:), @selector(gacp_initWithFrame:configuration:));
      gacp_swizzle([WKWebView class], @selector(initWithCoder:), @selector(gacp_initWithCoder:));
      gacp_swizzle([WKWebView class], @selector(evaluateJavaScript:completionHandler:), @selector(gacp_evaluateJavaScript:completionHandler:));
      [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:YES block:^(NSTimer *t) {
        BOOL foreground = NO;
        if (@available(iOS 13.0, *)) {
          for (UIScene *sc in [UIApplication sharedApplication].connectedScenes) {
            if ([sc isKindOfClass:[UIWindowScene class]] &&
                sc.activationState == UISceneActivationStateForegroundActive) {
              foreground = YES; break;
            }
          }
        } else {
          foreground = [UIApplication sharedApplication].applicationState == UIApplicationStateActive;
        }
        if (foreground) GACPPumpOnce(NO);
      }];
      /* 打开/切回 APP 即静默签到(无需点任何开关); 今日已完成时 0 动作 */
      dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        GACPPumpOnce(NO);
        GACPSilentSign();
      });
      [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
        object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
          if (![GACPStore flag:@"enabled" def:YES]) return;
          if ([[[NSUserDefaults standardUserDefaults] stringForKey:
                [NSString stringWithFormat:@"%@signDate", GACP_PRE]] isEqualToString:GACPDateStr()]) return;
          GACPRefreshConfig();
          dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            GACPPumpOnce(NO);
            GACPSilentSign();
          });
        }];
    });
  }
}
