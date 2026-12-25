/*
 * TBWoolGuard v1.0 - 淘宝(TB) TrollStore 保守羊毛任务插件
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
#import "TBWoolTasks_JS.h"

#define TBWT_PRE @"tbwt_"
#define TBWG_VER @"TBWoolTasks v1.7 (iOS14.4) [按页完成换页+风控熔断+日志降噪]"

/* 前置声明：供 UI 回调在定义前调用，避免 clang 隐式声明错误 */
static void TBWGAdminJS(NSString *js);
static void TBWGPumpOnce(BOOL manual);
static void TBWGRegisterWeb(WKWebView *w);

#pragma mark - Store

@interface TBWGStore : NSObject
+ (BOOL)flag:(NSString *)key def:(BOOL)def;
+ (void)setFlag:(NSString *)key val:(BOOL)val;
+ (NSInteger)num:(NSString *)key def:(NSInteger)def;
+ (void)setNum:(NSString *)key val:(NSInteger)val;
+ (NSString *)logPath;
+ (void)log:(NSString *)line;
+ (void)clearLog;
+ (NSDictionary *)config;
+ (void)applyDrain:(NSDictionary *)d;
+ (NSDictionary *)loadState;
+ (void)saveState:(NSDictionary *)d;
+ (NSString *)statusText;
@end

static NSTimeInterval tbwgWdLastLog = 0; /* watchdog 日志 10 分钟最多 1 条，防多 WebView 交替 0/1 刷屏 */

@implementation TBWGStore

+ (NSUserDefaults *)defs { return [NSUserDefaults standardUserDefaults]; }
+ (NSString *)k:(NSString *)key { return [TBWT_PRE stringByAppendingString:key]; }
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
  return [dir stringByAppendingPathComponent:@"tbwool.log"];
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
    NSLog(@"[TBWoolGuard] log err %@", e);
  }
  [lock unlock];
}
+ (void)clearLog {
  [[NSData data] writeToFile:[self logPath] atomically:YES];
  [self log:@"logs cleared"];
}
+ (NSDictionary *)config {
  return @{
    @"enabled": @([self flag:@"enabled" def:NO]),
    @"sign":    @([self flag:@"sign" def:YES]),
    @"browse":  @([self flag:@"browse" def:NO]),
    @"feed":    @([self flag:@"feed" def:YES]),
    @"reward":  @([self flag:@"reward" def:NO]),
    @"interval":@([self num:@"interval" def:35]),
    @"dailyCap":@([self num:@"dailyCap" def:30]),
    @"typeCap": @([self num:@"typeCap" def:8]),
    @"autoOpen":@([self flag:@"autoOpen" def:YES])
  };
}
+ (void)applyDrain:(NSDictionary *)d {
  if (![d isKindOfClass:[NSDictionary class]]) return;
  NSArray *lines = d[@"log"];
  if ([lines isKindOfClass:[NSArray class]]) {
    for (id l in lines) {
      if ([l isKindOfClass:[NSString class]]) {
        if ([l hasPrefix:@"TBWG_RISK|"]) {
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
    NSTimeInterval t = [[NSDate date] timeIntervalSince1970];
    if (t - tbwgWdLastLog >= 600) {
      tbwgWdLastLog = t;
      [self log:@"WATCHDOG idle: no observed net resp (diagnostic only, tick keeps running)"];
    }
  }
  /* 熔断只置位不复位，防旧 WebView 的 autoStop=0 回调覆盖新状态；复位走手动清冷却/跨日 */
  NSNumber *as = d[@"autoStop"];
  if ([as isKindOfClass:[NSNumber class]] && [as boolValue]) [self setFlag:@"autoStop" val:YES];
  /* v1.7 页面完成信号：由原生比对 URL 后消费并清零，避免旧 WebView 回调误触发换页 */
  NSNumber *pd = d[@"autoPageDone"];
  if ([pd isKindOfClass:[NSNumber class]] && [pd boolValue]) {
    [self setFlag:@"autoPageDone" val:YES];
    NSString *pu = d[@"autoPageUrl"];
    if ([pu isKindOfClass:[NSString class]] && [pu length]) {
      [[self defs] setObject:pu forKey:[self k:@"autoPageUrl"]];
      [[self defs] synchronize];
    }
  }
  /* 实时任务状态供悬浮窗显示：正在完成 / 最近完成 / 待完成数量 / 跳过数量 */
  NSString *cur = d[@"current"];
  if ([cur isKindOfClass:[NSString class]]) {
    if (cur.length > 0) [[self defs] setObject:cur forKey:[self k:@"current"]];
    else [[self defs] removeObjectForKey:[self k:@"current"]];
  }
  NSString *last = d[@"last"];
  if ([last isKindOfClass:[NSString class]]) [[self defs] setObject:last forKey:[self k:@"last"]];
  NSNumber *pend = d[@"pending"];
  if ([pend isKindOfClass:[NSNumber class]]) [self setNum:@"pending" val:[pend integerValue]];
  NSNumber *skip = d[@"skip"];
  if ([skip isKindOfClass:[NSNumber class]]) [self setNum:@"skip" val:[skip integerValue]];
  NSDictionary *ban = d[@"sceneBan"];
  if ([ban isKindOfClass:[NSDictionary class]]) [[self defs] setObject:ban forKey:[self k:@"sceneBan"]];
  NSString *cr = d[@"coolReason"];
  if ([cr isKindOfClass:[NSString class]] && cr.length > 0) {
    [[self defs] setObject:cr forKey:[self k:@"coolReason"]];
  }
  [[self defs] synchronize];
}
/* v1.5 跨 WebView 状态持久化：仅接受最新注入 JS 实例的状态，防止旧 WebView 回调覆盖新状态 */
+ (NSDictionary *)loadState {
  NSDictionary *d = [[self defs] objectForKey:[self k:@"state"]];
  return [d isKindOfClass:[NSDictionary class]] ? d : nil;
}
+ (void)saveState:(NSDictionary *)d {
  if (![d isKindOfClass:[NSDictionary class]]) return;
  NSNumber *b = d[@"booted"];
  NSDictionary *old = [self loadState];
  NSNumber *ob = old[@"booted"];
  if (ob && b && [b longLongValue] < [ob longLongValue]) return;
  [[self defs] setObject:d forKey:[self k:@"state"]];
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

@interface TBWGWindow : UIWindow
@end
@implementation TBWGWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
  UIView *hit = [super hitTest:point withEvent:event];
  if (hit == self.rootViewController.view || hit == self) return nil;
  return hit;
}
@end

#pragma mark - Float UI

@interface TBWGFloatView : UIView
@property (nonatomic, strong) UIView *collapsed;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UIView *panelWrap;      // 独立加到 window，非按钮子视图
@property (nonatomic, strong) UIView *backdrop;       // 展开时全屏透明遮罩，点任意处即关闭
@property (nonatomic, strong) UIScrollView *panel;
@property (nonatomic, strong) UIScrollView *settingsPanel;  /* 点「设置」才出现的任务开关二级页 */
@property (nonatomic, strong) UILabel *detailLabel;
@property (nonatomic, strong) UILabel *currentLabel;        /* 正在完成的任务 */
@property (nonatomic, strong) UILabel *pendingLabel;        /* 待完成任务数量 */
@property (nonatomic, strong) UILabel *skipLabel;           /* 跳过任务数量 */
@property (nonatomic, assign) BOOL expanded;
@property (nonatomic, assign) BOOL settingsShown;
@property (nonatomic, assign) CGPoint dragStart;
- (void)buildPanel;
- (void)buildSettingsPanel;
- (void)showSettings:(BOOL)on;
- (UIView *)panelHost;
- (void)positionPanel;
- (void)closePanel;
- (void)onPanelPan:(UIPanGestureRecognizer *)g;
@end

static TBWGWindow *tbwgWindow = nil;
static TBWGFloatView *tbwgFloat = nil;

static void TBWGRefreshConfig(void);

@implementation TBWGFloatView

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
  self.statusLabel.text = @"TB";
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
  UIWindow *win = tbwgWindow ?: [UIApplication sharedApplication].keyWindow;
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
  title.text = [NSString stringWithFormat:@"%@  |  安全优先", TBWG_VER];
  title.textColor = [UIColor colorWithRed:0.42 green:0.90 blue:0.68 alpha:1.0];
  title.font = [UIFont boldSystemFontOfSize:12];
  [self.panel addSubview:title]; y += 28;

  /* 打开即显示：正在完成的任务 / 待完成任务数量 / 跳过任务数量 */
  UIView *card = [[UIView alloc] initWithFrame:CGRectMake(12, y, w - 24, 76)];
  card.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.07];
  card.layer.cornerRadius = 8;
  [self.panel addSubview:card];
  self.currentLabel = [[UILabel alloc] initWithFrame:CGRectMake(20, y + 6, w - 40, 22)];
  self.pendingLabel = [[UILabel alloc] initWithFrame:CGRectMake(20, y + 30, w - 40, 20)];
  self.skipLabel = [[UILabel alloc] initWithFrame:CGRectMake(20, y + 52, w - 40, 20)];
  for (UILabel *l in @[self.currentLabel, self.pendingLabel, self.skipLabel]) {
    l.textColor = [UIColor whiteColor];
    l.font = [UIFont systemFontOfSize:11];
    l.numberOfLines = 1;
    l.adjustsFontSizeToFitWidth = YES;
    l.minimumScaleFactor = 0.7;
    [self.panel addSubview:l];
  }
  self.currentLabel.textColor = [UIColor colorWithRed:0.42 green:0.90 blue:0.68 alpha:1.0];
  y += 84;

  /* 参照 AntForestPort：总开关是唯一例外的常驻开关；任务级开关全部收进「设置」二级页 */
  UILabel *mainLabel = [[UILabel alloc] initWithFrame:CGRectMake(14, y, w - 90, 28)];
  mainLabel.text = @"总开关（默认关）";
  mainLabel.textColor = [UIColor whiteColor];
  mainLabel.font = [UIFont boldSystemFontOfSize:12];
  [self.panel addSubview:mainLabel];
  UISwitch *mainSw = [[UISwitch alloc] initWithFrame:CGRectMake(w - 68, y, 51, 31)];
  mainSw.on = [TBWGStore flag:@"enabled" def:NO];
  objc_setAssociatedObject(mainSw, "tbwg_key", @"enabled", OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  [mainSw addTarget:self action:@selector(onSwitch:) forControlEvents:UIControlEventValueChanged];
  [self.panel addSubview:mainSw];
  y += 38;

  self.detailLabel = [[UILabel alloc] initWithFrame:CGRectMake(14, y, w - 28, 56)];
  self.detailLabel.textColor = [UIColor lightGrayColor];
  self.detailLabel.font = [UIFont systemFontOfSize:11];
  self.detailLabel.numberOfLines = 3;
  [self.panel addSubview:self.detailLabel]; y += 62;

  NSArray *btns = @[@"设置", @"手动触发一次", @"清除风控冷却", @"清空日志", @"收起"];
  NSArray *tags = @[@704, @700, @701, @702, @703];
  CGFloat bw = (w - 36) / 2;
  for (int i = 0; i < btns.count; i++) {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.frame = CGRectMake(14 + (i % 2) * (bw + 8), y + (i / 2) * 38, bw, 32);
    [b setTitle:btns[i] forState:UIControlStateNormal];
    [b setTitleColor:[UIColor colorWithRed:0.42 green:0.90 blue:0.68 alpha:1.0] forState:UIControlStateNormal];
    b.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.10];
    b.layer.cornerRadius = 8;
    b.tag = [tags[i] integerValue];
    [b addTarget:self action:@selector(onButton:) forControlEvents:UIControlEventTouchUpInside];
    [self.panel addSubview:b];
  }
  y += 122;
  self.panel.contentSize = CGSizeMake(w, y + 10);
  [self.panelWrap addSubview:self.panel];
  [self buildSettingsPanel];
  [self.panelWrap addSubview:handle];
  [host addSubview:self.panelWrap];
  [self positionPanel];
}
/* 点「设置」才展开的任务独立开关页（AntForestPort「功能设置」风格） */
- (void)buildSettingsPanel {
  CGFloat w = 290, h = 430;
  self.settingsPanel = [[UIScrollView alloc] initWithFrame:CGRectMake(0, 26, w, h - 26)];
  self.settingsPanel.backgroundColor = [UIColor clearColor];
  self.settingsPanel.hidden = YES;
  CGFloat y = 12;
  UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(14, y, w - 28, 22)];
  title.text = @"功能设置 · 任务独立开关";
  title.textColor = [UIColor colorWithRed:0.42 green:0.90 blue:0.68 alpha:1.0];
  title.font = [UIFont boldSystemFontOfSize:13];
  [self.settingsPanel addSubview:title]; y += 24;
  UILabel *tip = [[UILabel alloc] initWithFrame:CGRectMake(14, y, w - 28, 18)];
  tip.text = @"总开关在主面板；关闭的任务 0 请求";
  tip.textColor = [UIColor lightGrayColor];
  tip.font = [UIFont systemFontOfSize:10];
  [self.settingsPanel addSubview:tip]; y += 26;

  NSArray *items = @[
    @{@"key": @"sign",   @"label": @"签到 / 打卡",      @"desc": @"每日签到与打卡（低风险）"},
    @{@"key": @"feed",   @"label": @"收饲料 / 领饲料",  @"desc": @"农场饲料收取（L1 降权即停）"},
    @{@"key": @"browse", @"label": @"浏览 / 逛逛",      @"desc": @"浏览类任务（默认关）"},
    @{@"key": @"reward", @"label": @"普通可领奖励",     @"desc": @"普通领奖，不含福气/抢兑"},
    @{@"key": @"autoOpen", @"label": @"打开TB自动依次完成任务页", @"desc": @"本页完成后才换页，熔断即停"}
  ];
  for (NSDictionary *it in items) {
    UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(14, y, w - 90, 18)];
    l.text = it[@"label"];
    l.textColor = [UIColor whiteColor];
    l.font = [UIFont boldSystemFontOfSize:12];
    [self.settingsPanel addSubview:l];
    UILabel *d = [[UILabel alloc] initWithFrame:CGRectMake(14, y + 18, w - 90, 16)];
    d.text = it[@"desc"];
    d.textColor = [UIColor lightGrayColor];
    d.font = [UIFont systemFontOfSize:10];
    [self.settingsPanel addSubview:d];
    UISwitch *sw = [[UISwitch alloc] initWithFrame:CGRectMake(w - 68, y + 5, 51, 31)];
    BOOL defOn = [it[@"key"] isEqualToString:@"sign"] || [it[@"key"] isEqualToString:@"feed"] || [it[@"key"] isEqualToString:@"autoOpen"];
    sw.on = [TBWGStore flag:it[@"key"] def:defOn];
    objc_setAssociatedObject(sw, "tbwg_key", it[@"key"], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [sw addTarget:self action:@selector(onSwitch:) forControlEvents:UIControlEventValueChanged];
    [self.settingsPanel addSubview:sw];
    y += 44;
  }
  y += 4;
  for (int i = 0; i < 2; i++) {
    BOOL isInterval = (i == 0);
    NSString *key = isInterval ? @"interval" : @"dailyCap";
    NSInteger def = isInterval ? 35 : 30;
    NSInteger lo = isInterval ? 20 : 5;
    NSInteger hi = isInterval ? 120 : 60;
    UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(14, y, w - 28, 20)];
    l.text = [NSString stringWithFormat:@"%@: %ld（%ld-%ld）",
              isInterval ? @"最小间隔(秒)" : @"每日上限(次)",
              (long)[TBWGStore num:key def:def], (long)lo, (long)hi];
    l.textColor = [UIColor whiteColor];
    l.font = [UIFont systemFontOfSize:11];
    l.tag = 900 + i;
    [self.settingsPanel addSubview:l];
    UISlider *sl = [[UISlider alloc] initWithFrame:CGRectMake(14, y + 22, w - 28, 24)];
    sl.minimumValue = lo; sl.maximumValue = hi;
    sl.value = [TBWGStore num:key def:def];
    sl.tag = 800 + i;
    objc_setAssociatedObject(sl, "tbwg_key", key, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [sl addTarget:self action:@selector(onSlider:) forControlEvents:UIControlEventValueChanged];
    [self.settingsPanel addSubview:sl];
    y += 52;
  }
  UIButton *back = [UIButton buttonWithType:UIButtonTypeSystem];
  back.frame = CGRectMake(14, y + 6, w - 28, 32);
  [back setTitle:@"返回主面板" forState:UIControlStateNormal];
  [back setTitleColor:[UIColor colorWithRed:0.42 green:0.90 blue:0.68 alpha:1.0] forState:UIControlStateNormal];
  back.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.10];
  back.layer.cornerRadius = 8;
  back.tag = 705;
  [back addTarget:self action:@selector(onButton:) forControlEvents:UIControlEventTouchUpInside];
  [self.settingsPanel addSubview:back];
  y += 48;
  self.settingsPanel.contentSize = CGSizeMake(w, y + 10);
  [self.panelWrap addSubview:self.settingsPanel];
}
- (void)showSettings:(BOOL)on {
  self.settingsShown = on;
  self.panel.hidden = on;
  self.settingsPanel.hidden = !on;
  [self refresh];
}
- (void)refresh {
  self.statusLabel.text = @"TB";
  NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
  NSString *cur = [ud objectForKey:[NSString stringWithFormat:@"%@current", TBWT_PRE]];
  NSString *last = [ud objectForKey:[NSString stringWithFormat:@"%@last", TBWT_PRE]];
  NSInteger pending = [TBWGStore num:@"pending" def:0];
  NSInteger skip = [TBWGStore num:@"skip" def:0];
  self.currentLabel.text = (cur.length > 0)
      ? [NSString stringWithFormat:@"正在完成：%@", cur]
      : (last.length > 0 ? [NSString stringWithFormat:@"空闲 · 最近：%@", last] : @"正在完成：空闲");
  self.pendingLabel.text = [NSString stringWithFormat:@"待完成任务：%ld 项", (long)pending];
  self.skipLabel.text = [NSString stringWithFormat:@"跳过任务：%ld 项", (long)skip];
  NSDictionary *st = [ud objectForKey:[NSString stringWithFormat:@"%@stats", TBWT_PRE]];
  NSInteger cool = [TBWGStore num:@"coolUntil" def:0];
  NSInteger left = cool > (NSInteger)[[NSDate date] timeIntervalSince1970]
      ? (cool - (NSInteger)[[NSDate date] timeIntervalSince1970]) / 60 : 0;
  NSString *reason = [[NSUserDefaults standardUserDefaults] objectForKey:[NSString stringWithFormat:@"%@coolReason", TBWT_PRE]];
  NSInteger ok = [st[@"success"] integerValue];
  NSInteger fails = [st[@"fail"] integerValue];
  NSInteger bans = [[[NSUserDefaults standardUserDefaults] objectForKey:[NSString stringWithFormat:@"%@sceneBan", TBWT_PRE]] count];
  NSString *base = [NSString stringWithFormat:@"%@\n确认成功 %ld 未确认 %ld 场景黑名单 %ld",
                    [TBWGStore statusText], (long)ok, (long)fails, (long)bans];
  if ([TBWGStore flag:@"punishLock" def:NO]) {
    self.detailLabel.text = [NSString stringWithFormat:@"账号级功能限制(L3)已锁：%@\n静默24-72h，仅人工确认后解锁，勿硬刷", reason ?: @"PUNISH"];
  } else if (left > 0) {
    self.detailLabel.text = [NSString stringWithFormat:@"风控冷却 %ld 分钟：%@\n%@", (long)left, reason ?: @"安全策略", base];
  } else {
    self.detailLabel.text = base;
  }
  UIColor *border = [TBWGStore flag:@"enabled" def:NO]
      ? [UIColor colorWithRed:0.30 green:0.85 blue:0.55 alpha:0.9]
      : [UIColor colorWithRed:0.60 green:0.62 blue:0.66 alpha:0.7];
  self.collapsed.layer.borderColor = border.CGColor;
}
- (void)closePanel {
  self.expanded = NO;
  [self showSettings:NO];
  self.panelWrap.hidden = YES;
  self.backdrop.hidden = YES;
  [self refresh];
}
- (void)onTap {
  if (self.expanded) { [self closePanel]; return; }
  self.expanded = YES;
  [self showSettings:NO];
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
    [ud setDouble:(double)x forKey:[NSString stringWithFormat:@"%@btnX", TBWT_PRE]];
    [ud setDouble:(double)y forKey:[NSString stringWithFormat:@"%@btnY", TBWT_PRE]];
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
  NSString *key = objc_getAssociatedObject(sw, "tbwg_key");
  if (!key) return;
  [TBWGStore setFlag:key val:sw.on];
  [TBWGStore log:[NSString stringWithFormat:@"SET %@=%d", key, sw.on]];
  TBWGRefreshConfig();
  [self refresh];
}
- (void)onSlider:(UISlider *)sl {
  NSString *key = objc_getAssociatedObject(sl, "tbwg_key");
  if (!key) return;
  [TBWGStore setNum:key val:(NSInteger)sl.value];
  for (UIView *v in self.settingsPanel.subviews) {
    if ([v isKindOfClass:[UILabel class]] && v.tag == 900 + sl.tag - 800) {
      ((UILabel *)v).text = [NSString stringWithFormat:@"%@: %ld",
          [key isEqualToString:@"interval"] ? @"最小间隔(秒)" : @"每日上限(次)", (long)sl.value];
    }
  }
  TBWGRefreshConfig();
}
- (void)onButton:(UIButton *)b {
  if (b.tag == 700) {
    TBWGRefreshConfig();
    TBWGPumpOnce(YES);
  } else if (b.tag == 701) {
    [TBWGStore setNum:@"coolUntil" val:0];
    [TBWGStore setFlag:@"punishLock" val:NO];
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    [d removeObjectForKey:[NSString stringWithFormat:@"%@coolReason", TBWT_PRE]];
    [d removeObjectForKey:[NSString stringWithFormat:@"%@sceneBan", TBWT_PRE]];
    [d removeObjectForKey:[NSString stringWithFormat:@"%@riskLevel", TBWT_PRE]];
    [d removeObjectForKey:[NSString stringWithFormat:@"%@autoStop", TBWT_PRE]];
    [d removeObjectForKey:[NSString stringWithFormat:@"%@autoPageDone", TBWT_PRE]];
    [d removeObjectForKey:[NSString stringWithFormat:@"%@autoPageUrl", TBWT_PRE]];
    [d synchronize];
    [TBWGStore log:@"COOLDOWN / L3 LOCK / AUTO_STOP cleared by user (confirm 24-72h rest first)"];
    TBWGAdminJS(@"window.__tbwtClearCooldown&&window.__tbwtClearCooldown()");
    [self refresh];
  } else if (b.tag == 702) {
    [TBWGStore clearLog];
  } else if (b.tag == 703) {
    [self closePanel];
  } else if (b.tag == 704) {
    [self showSettings:YES];
  } else if (b.tag == 705) {
    [self showSettings:NO];
  }
}
@end

#pragma mark - WebView hooks & pump

static NSHashTable *tbwgWebs = nil;
static NSTimeInterval tbwgLastDiag = 0;   /* 诊断日志限频 */
static NSTimeInterval tbwgLastDrainWarn = 0;
static NSTimeInterval tbwgLastInjectLog = 0;

/* 视图树兜底扫描：部分 TB 容器用 WKWebView 子类/非标准初始化，
   init swizzle 抓不到，直接从 window 树里找出来注册。 */
static void TBWGScanView(UIView *v) {
  if (!v) return;
  if ([v isKindOfClass:[WKWebView class]]) TBWGRegisterWeb((WKWebView *)v);
  for (UIView *s in v.subviews) TBWGScanView(s);
}
static void TBWGScanWebs(void) {
  @try {
    for (UIWindow *w in [UIApplication sharedApplication].windows) TBWGScanView(w);
    if (@available(iOS 13.0, *)) {
      for (UIScene *sc in [UIApplication sharedApplication].connectedScenes) {
        if ([sc isKindOfClass:[UIWindowScene class]]) {
          for (UIWindow *w in ((UIWindowScene *)sc).windows) TBWGScanView(w);
        }
      }
    }
  } @catch (NSException *e) {}
}
static void TBWGDiag(NSString *line) {
  NSTimeInterval t = [[NSDate date] timeIntervalSince1970];
  if (t - tbwgLastDiag < 30) return;   /* 最多 30s 一条，不刷屏 */
  tbwgLastDiag = t;
  [TBWGStore log:line];
}
static void TBWGDrainWarn(NSString *why) {
  NSTimeInterval t = [[NSDate date] timeIntervalSince1970];
  if (t - tbwgLastDrainWarn < 30) return;
  tbwgLastDrainWarn = t;
  [TBWGStore log:[@"DRAIN none: " stringByAppendingString:why]];
}

static void TBWGEnsureWindow(void) {
  if (tbwgWindow) return;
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
    tbwgWindow = [[TBWGWindow alloc] initWithWindowScene:scene];
  } else {
    tbwgWindow = [[TBWGWindow alloc] initWithFrame:b];
  }
  tbwgWindow.frame = b;
  tbwgWindow.windowLevel = UIWindowLevelAlert + 1;
  tbwgWindow.backgroundColor = [UIColor clearColor];
  tbwgWindow.clipsToBounds = NO;
  UIViewController *vc = [[UIViewController alloc] init];
  vc.view.backgroundColor = [UIColor clearColor];
  tbwgWindow.rootViewController = vc;
  NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
  CGFloat cx = [ud doubleForKey:[NSString stringWithFormat:@"%@btnX", TBWT_PRE]];
  CGFloat cy = [ud doubleForKey:[NSString stringWithFormat:@"%@btnY", TBWT_PRE]];
  if (cx <= 0) cx = b.size.width - 23 - 10;
  if (cy <= 0) cy = 160;
  tbwgFloat = [[TBWGFloatView alloc] initWithFrame:CGRectMake(cx - 23, cy - 23, 46, 46)];
  [vc.view addSubview:tbwgFloat];
  [tbwgFloat buildPanel];   /* 加入视图层级后才能正确换算面板坐标 */
  tbwgWindow.hidden = NO;
  [TBWGStore log:[NSString stringWithFormat:@"%@ loaded | enabled=%d | log=%@", TBWG_VER, [TBWGStore flag:@"enabled" def:NO], [TBWGStore logPath]]];
  [TBWGStore log:@"hooks installed (WKWebView swizzle + 2s pump + float UI)"];
}

static void TBWGRegisterWeb(WKWebView *w) {
  if (!w || !tbwgWebs) return;
  @synchronized (tbwgWebs) { [tbwgWebs addObject:w]; }
}

static void TBWGAdminJS(NSString *js) {
  if (!js) return;
  dispatch_async(dispatch_get_main_queue(), ^{
    if (!tbwgWebs) return;
    NSArray *arr;
    @synchronized (tbwgWebs) { arr = [tbwgWebs allObjects]; }
    for (WKWebView *w in arr) {
      @try { [w evaluateJavaScript:js completionHandler:nil]; } @catch (NSException *e) {}
    }
  });
}

static void TBWGRefreshConfig(void) {
  NSError *err = nil;
  NSData *data = [NSJSONSerialization dataWithJSONObject:[TBWGStore config] options:0 error:&err];
  if (err || !data) return;
  NSString *json = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
  /* 必须传 JS 字符串字面量(JS 侧契约是 JSON.parse)。
     旧版直接插对象字面量 -> JSON.parse 收到 "[object Object]" -> CFG err 刷屏且配置不生效。 */
  NSString *esc = [[[json stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"]
                     stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""]
                     stringByReplacingOccurrencesOfString:@"\n" withString:@"\\n"];
  esc = [esc stringByReplacingOccurrencesOfString:@"\r" withString:@"\\r"];
  NSString *js = [NSString stringWithFormat:@"window.__tbwtSetConfig&&window.__tbwtSetConfig(\"%@\")", esc];
  TBWGAdminJS(js);
}

/* v1.5 新 WebView 注入 JS 后写回上次状态（attempt/seenToday/lastAct/冷却/场景黑名单），
   避免跳转型页面重建 WKWebView 后状态归零、重复点击或自动节奏断档 */
static void TBWGRestoreState(void) {
  NSDictionary *st = [TBWGStore loadState];
  if (!st) return;
  NSError *err = nil;
  NSData *data = [NSJSONSerialization dataWithJSONObject:st options:0 error:&err];
  if (err || !data) return;
  NSString *json = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
  NSString *esc = [[[json stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"]
                     stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""]
                     stringByReplacingOccurrencesOfString:@"\n" withString:@"\\n"];
  esc = [esc stringByReplacingOccurrencesOfString:@"\r" withString:@"\\r"];
  NSString *js = [NSString stringWithFormat:@"window.__tbwtRestoreState&&window.__tbwtRestoreState(\"%@\")", esc];
  TBWGAdminJS(js);
}

static void TBWGDrain(void) {
  if (!tbwgWebs) return;
  NSArray *arr;
  @synchronized (tbwgWebs) { arr = [tbwgWebs allObjects]; }
  for (WKWebView *w in arr) {
    @try {
      [w evaluateJavaScript:@"window.__tbwtDrain?window.__tbwtDrain():''" completionHandler:^(id ret, NSError *err) {
        if (err) {
          TBWGDrainWarn([NSString stringWithFormat:@"evaluate err %@", err.localizedDescription ?: @"?"]);
          return;
        }
        /* 未注入 JS 的 WebView 返回空串 ''，属正常现象，不再误报「非JSON字符串」。 */
        NSString *s = [ret isKindOfClass:[NSString class]] ? (NSString *)ret : nil;
        if (!s || [s length] < 4) return;
        NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding];
        NSDictionary *obj = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
        if (![obj isKindOfClass:[NSDictionary class]]) {
          TBWGDrainWarn(@"drain 返回非JSON内容");
          return;
        }
        [TBWGStore applyDrain:obj];
        [TBWGStore saveState:obj];   /* v1.5 持久化完整状态，供跳转重建 WebView 后恢复 */
        if (tbwgFloat) [tbwgFloat performSelectorOnMainThread:@selector(refresh) withObject:nil waitUntilDone:NO];
      }];
    } @catch (NSException *e) {}
  }
}

/* v1.7：打开 TB 自动依次静默完成任务页（事件驱动，不按固定时间切换）。
   队列 = 签到页 -> 农场页；仅当 JS 连续 6s 判定当前页无可点任务(autoPageDone + URL 匹配)，
   才等待 6s 结算后切下一页；任务多的页自然停留久，任务少的页完成后即切。
   每天每页最多进 1 次；命中熔断/冷却/L3/每日上限即停；单页 >10min 无完成信号则停止不强制跳转。 */
static NSArray *TBWGAutoPages(void) {
  return @[
    @"https://pages-fast.m.taobao.com/wow/z/vip/hbqd5/qd",
    @"https://pages-fast.m.taobao.com/wow/z/hdwk/farm-ssr/tmfarm"
  ];
}
static NSTimeInterval tbwgAutoFirstAt = 0;
static NSTimeInterval tbwgAutoWaitUntil = 0;  /* 收到本页完成信号后的结算等待 */
static NSTimeInterval tbwgAutoEnterAt = 0;    /* 进入当前页的时间，用于 >10min 兜底停 */
static void TBWGAutoOpen(void) {
  NSArray *pages = TBWGAutoPages();
  if (![TBWGStore flag:@"enabled" def:NO]) return;
  if (![TBWGStore flag:@"autoOpen" def:YES]) return;
  if ([TBWGStore flag:@"autoStop" def:NO]) return;
  if ([TBWGStore flag:@"punishLock" def:NO]) return;
  NSTimeInterval t = [[NSDate date] timeIntervalSince1970];
  if ([TBWGStore num:@"coolUntil" def:0] > (NSInteger)t) return;
  NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
  NSDateFormatter *f = [[NSDateFormatter alloc] init];
  f.dateFormat = @"yyyy-MM-dd";
  NSString *day = [f stringFromDate:[NSDate date]];
  NSString *dayKey = [NSString stringWithFormat:@"%@autoDay", TBWT_PRE];
  NSString *stageKey = [NSString stringWithFormat:@"%@autoStage", TBWT_PRE];
  NSString *doneKey = [NSString stringWithFormat:@"%@autoPageDone", TBWT_PRE];
  NSString *doneUrlKey = [NSString stringWithFormat:@"%@autoPageUrl", TBWT_PRE];
  if (![[ud stringForKey:dayKey] isEqualToString:day]) {
    [ud setObject:day forKey:dayKey];
    [ud setInteger:0 forKey:stageKey];
    [ud removeObjectForKey:doneKey];
    [ud removeObjectForKey:doneUrlKey];
    [ud synchronize];
    tbwgAutoFirstAt = t + 6.0;
    tbwgAutoWaitUntil = 0;
    tbwgAutoEnterAt = 0;
    [TBWGStore log:[NSString stringWithFormat:@"AUTO armed (daily reset, %lu pages)", (unsigned long)pages.count]];
  }
  int stage = (int)[ud integerForKey:stageKey];
  if (stage > (int)pages.count) return;
  if (stage > 0 && tbwgAutoEnterAt == 0) tbwgAutoEnterAt = t; /* 重启恢复：视为刚进入当前页 */
  NSString *curTarget = stage > 0 && stage <= (int)pages.count ? pages[stage - 1] : nil;
  BOOL done = [ud boolForKey:doneKey];
  NSString *doneUrl = [ud stringForKey:doneUrlKey];
  BOOL pageDone = done && curTarget && [doneUrl isEqualToString:curTarget];
  /* 最后一页也完成 -> 记录全部完成，不再换页 */
  if (stage == (int)pages.count) {
    if (pageDone) {
      [ud setInteger:stage + 1 forKey:stageKey];
      [ud removeObjectForKey:doneKey]; [ud removeObjectForKey:doneUrlKey]; [ud synchronize];
      [TBWGStore log:@"AUTO all pages done (no further switch)"];
    }
    return;
  }
  /* 当前页已完成：首次收到信号时设 6s 结算等待，再切下一页 */
  if (stage > 0 && pageDone && tbwgAutoWaitUntil == 0) {
    tbwgAutoWaitUntil = t + 6.0;
    [ud removeObjectForKey:doneKey]; [ud removeObjectForKey:doneUrlKey]; [ud synchronize];
    [TBWGStore log:[NSString stringWithFormat:@"AUTO page done %@ -> next in 6s", curTarget]];
  }
  /* 兜底防卡死：单页超过 10 分钟仍无完成信号，停并记日志，不强制抢切 */
  if (stage > 0 && tbwgAutoEnterAt > 0 && t - tbwgAutoEnterAt > 600) {
    [TBWGStore setFlag:@"autoStop" val:YES];
    [TBWGStore log:[NSString stringWithFormat:@"AUTO stop: page stuck >10min %@", curTarget]];
    return;
  }
  /* 首次进入等 6s；后续必须已收到本页完成信号且 6s 结算等待到期 */
  if (stage == 0) { if (t < tbwgAutoFirstAt) return; }
  else { if (tbwgAutoWaitUntil == 0 || t < tbwgAutoWaitUntil) return; }
  NSDictionary *stats = [ud objectForKey:[NSString stringWithFormat:@"%@stats", TBWT_PRE]];
  NSInteger attempt = [stats[@"attempt"] integerValue];
  if (attempt >= [TBWGStore num:@"dailyCap" def:30]) {
    [TBWGStore log:@"AUTO skip: daily cap reached"];
    return;
  }
  NSArray *arr;
  @synchronized (tbwgWebs) { arr = [tbwgWebs allObjects]; }
  if (!arr.count) return;
  NSString *url = pages[stage];
  WKWebView *w = nil;
  for (WKWebView *cand in arr) {
    NSString *cur = cand.URL.absoluteString ?: @"";
    if ([cur rangeOfString:@"main.m.taobao.com"].location != NSNotFound ||
        [cur rangeOfString:@"precreate"].location != NSNotFound) { w = cand; break; }
  }
  if (!w) w = arr.firstObject;
  NSString *js = [NSString stringWithFormat:
    @"(function(){var u='%@';if(location.href.indexOf(u.split('?')[0])<0){location.href=u;return 1;}return 0;})()", url];
  @try { [w evaluateJavaScript:js completionHandler:nil]; } @catch (NSException *e) { return; }
  [ud setInteger:stage + 1 forKey:stageKey];
  [ud removeObjectForKey:doneKey]; [ud removeObjectForKey:doneUrlKey]; [ud synchronize];
  tbwgAutoEnterAt = t;
  tbwgAutoWaitUntil = 0;
  [TBWGStore log:[NSString stringWithFormat:@"AUTO open %d/%lu %@", stage + 1, (unsigned long)pages.count, url]];
}

static void TBWGPumpOnce(BOOL manual) {
  if (!tbwgWebs) return;
  TBWGScanWebs();
  TBWGRefreshConfig();
  if (!manual) TBWGAutoOpen();
  NSArray *arr;
  @synchronized (tbwgWebs) { arr = [tbwgWebs allObjects]; }
  if (!manual) TBWGDiag([NSString stringWithFormat:@"PUMP webs=%ld", (long)arr.count]);
  for (WKWebView *w in arr) {
    @try {
      [w evaluateJavaScript:@"window.__tbwtInstalled?1:0" completionHandler:^(id ret, NSError *err) {
        if (err || ![ret respondsToSelector:@selector(boolValue)] || ![ret boolValue]) {
          @try { [w evaluateJavaScript:TBWT_JS completionHandler:^(id r2, NSError *e2) {
            if (e2) {
              NSString *em = e2.localizedDescription ?: @"";
              /* WKWebView已失效 = 页面销毁时的正常现象，忽略不刷屏 */
              if ([em rangeOfString:@"失效"].location == NSNotFound &&
                  [em rangeOfString:@"dealloc"].location == NSNotFound) {
                [TBWGStore log:[NSString stringWithFormat:@"inject err %@", em]];
              }
            } else {
              NSTimeInterval it = [[NSDate date] timeIntervalSince1970];
              if (it - tbwgLastInjectLog >= 30) {
                tbwgLastInjectLog = it;
                [TBWGStore log:@"JS injected (evaluate ok)"];
              }
              TBWGRefreshConfig();
              TBWGRestoreState();
              if (manual) {
                @try { [w evaluateJavaScript:@"window.__tbwtManual&&window.__tbwtManual()" completionHandler:nil]; } @catch (NSException *e3) {}
              }
            }
          }]; } @catch (NSException *e) {}
        } else if (manual) {
          @try { [w evaluateJavaScript:@"window.__tbwtManual&&window.__tbwtManual()" completionHandler:nil]; } @catch (NSException *e) {}
        }
      }];
    } @catch (NSException *e) {}
  }
  if (!manual) TBWGDrain();
}

#pragma mark - Swizzles

@interface WKWebView (TBWoolGuard)
- (instancetype)tbwg_initWithFrame:(CGRect)frame;
- (instancetype)tbwg_initWithFrame:(CGRect)frame configuration:(WKWebViewConfiguration *)cfg;
- (instancetype)tbwg_initWithCoder:(NSCoder *)coder;
- (void)tbwg_evaluateJavaScript:(NSString *)js completionHandler:(void (^)(id, NSError *))completionHandler;
@end

@implementation WKWebView (TBWoolGuard)
- (instancetype)tbwg_initWithFrame:(CGRect)frame {
  id obj = [self tbwg_initWithFrame:frame];
  TBWGRegisterWeb(self);
  return obj;
}
- (instancetype)tbwg_initWithFrame:(CGRect)frame configuration:(WKWebViewConfiguration *)cfg {
  id obj = [self tbwg_initWithFrame:frame configuration:cfg];
  TBWGRegisterWeb(self);
  return obj;
}
- (instancetype)tbwg_initWithCoder:(NSCoder *)coder {
  id obj = [self tbwg_initWithCoder:coder];
  TBWGRegisterWeb(self);
  return obj;
}
- (void)tbwg_evaluateJavaScript:(NSString *)js completionHandler:(void (^)(id, NSError *))completionHandler {
  [self tbwg_evaluateJavaScript:js completionHandler:completionHandler];
  if ([js isKindOfClass:[NSString class]] && [js length] < 4000) {
    TBWGRegisterWeb(self);
  }
}
@end

static void tbwg_swizzle(Class cls, SEL orig, SEL alt) {
  Method a = class_getInstanceMethod(cls, orig);
  Method b = class_getInstanceMethod(cls, alt);
  if (!a || !b) return;
  if (class_addMethod(cls, orig, method_getImplementation(b), method_getTypeEncoding(b))) {
    class_replaceMethod(cls, alt, method_getImplementation(a), method_getTypeEncoding(a));
  } else {
    method_exchangeImplementations(a, b);
  }
}

__attribute__((constructor)) static void tbwg_init(void) {
  @autoreleasepool {
    tbwgWebs = [NSHashTable weakObjectsHashTable];
    dispatch_async(dispatch_get_main_queue(), ^{
      TBWGEnsureWindow();
      tbwg_swizzle([WKWebView class], @selector(initWithFrame:), @selector(tbwg_initWithFrame:));
      tbwg_swizzle([WKWebView class], @selector(initWithFrame:configuration:), @selector(tbwg_initWithFrame:configuration:));
      tbwg_swizzle([WKWebView class], @selector(initWithCoder:), @selector(tbwg_initWithCoder:));
      tbwg_swizzle([WKWebView class], @selector(evaluateJavaScript:completionHandler:), @selector(tbwg_evaluateJavaScript:completionHandler:));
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
        if (foreground) TBWGPumpOnce(NO);
      }];
      [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
        object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
          TBWGRefreshConfig();
        }];
    });
  }
}
