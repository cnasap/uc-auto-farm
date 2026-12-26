/* JDTasks.dylib - 京东农场集肥料/施肥 + 京豆任务 + 话费任务 (iOS 14.4 arm64, TrollStore)
 * 参照 AntForestPort-v3.3.3 设置面板: 每项任务独立开关, 默认仅开低风险京豆签到/任务
 * 复用 TBWoolSplit 验证骨架: WKWebView swizzle + 视图树兜底扫描 + 2s pump + drain
 * JS 引擎见 jd_tasks_engine.js / JDTasks_JS.h
 * 日志: App 沙盒 Documents/jdtasks.log
 * 保号铁律: 真机WebView内执行, 不伪造浏览/点击埋点, 不抢兑/下单/评价, 风控即停24h
 */
/*
 * JDTasks v1.0 - 淘宝(TB) TrollStore 保守羊毛任务插件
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
#import "JDTasks_JS.h"

#define JDTS_PRE @"jdts_"
#define JDTS_VER @"JDTasks v1.8 (iOS14.4) 京东保号任务 [新东东农场集水滴/浇水+真实签名模板]"

/* 前置声明：供 UI 回调在定义前调用，避免 clang 隐式声明错误 */
static void JDTSAdminJS(NSString *js);
static void JDTSPumpOnce(BOOL manual);
static void JDTSRegisterWeb(WKWebView *w);

#pragma mark - Store

@interface JDTSStore : NSObject
+ (BOOL)flag:(NSString *)key def:(BOOL)def;
+ (void)setFlag:(NSString *)key val:(BOOL)val;
+ (NSInteger)num:(NSString *)key def:(NSInteger)def;
+ (void)setNum:(NSString *)key val:(NSInteger)val;
+ (NSString *)logPath;
+ (void)log:(NSString *)line;
+ (void)clearLog;
+ (NSDictionary *)config;
+ (void)migrateV14;
+ (void)applyDrain:(NSDictionary *)d;
+ (NSString *)statusText;
@end

@implementation JDTSStore

+ (NSUserDefaults *)defs { return [NSUserDefaults standardUserDefaults]; }
+ (NSString *)k:(NSString *)key { return [JDTS_PRE stringByAppendingString:key]; }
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
  return [dir stringByAppendingPathComponent:@"jdtasks.log"];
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
    NSLog(@"[JDTasks] log err %@", e);
  }
  [lock unlock];
}
+ (void)clearLog {
  [[NSData data] writeToFile:[self logPath] atomically:YES];
  [self log:@"logs cleared"];
}
+ (NSDictionary *)config {
  return @{
    @"enabled":     @([self flag:@"enabled" def:NO]),
    @"beanSign":    @([self flag:@"beanSign" def:YES]),
    @"beanTasks":   @([self flag:@"beanTasks" def:YES]),
    @"farmCollect": @([self flag:@"farmCollect" def:YES]),
    @"farmWater":   @([self flag:@"farmWater" def:YES]),
    @"phoneBill":   @([self flag:@"phoneBill" def:NO]),
    @"interval":    @([self num:@"interval" def:8]),
    @"dailyCap":    @([self num:@"dailyCap" def:2]),
    @"typeCap":     @(10)
  };
}
/* v1.4 一次性迁移：清掉 v1.2 遗留的 1440m 硬冷却(S109 高峰不算黑号),
   否则升级后界面仍显示 1200+ 分钟冷却、且旧 reason 误导判断。 */
+ (void)migrateV14 {
  /* v1.8: 一次性打开新东东农场集水滴/浇水开关(不影响用户后续手动切换) */
  if (![self flag:@"v18FarmOn" def:NO]) {
    [self setFlag:@"v18FarmOn" val:YES];
    [self setFlag:@"farmCollect" val:YES];
    [self setFlag:@"farmWater" val:YES];
    [[self defs] removeObjectForKey:[self k:@"farmFert"]];
    [[self defs] synchronize];
    [self log:@"MIGRATE v1.8: 启用农场集水滴/农场浇水(移除旧施肥开关)"];
  }
  if ([self flag:@"v14Migrated" def:NO]) return;
  [self setFlag:@"v14Migrated" val:YES];
  NSInteger cool = [self num:@"coolUntil" def:0];
  NSInteger left = cool - (NSInteger)[[NSDate date] timeIntervalSince1970];
  if (left > 120 * 60) {
    [self setNum:@"coolUntil" val:0];
    [self setFlag:@"punishLock" val:NO];
    [[self defs] removeObjectForKey:[self k:@"coolReason"]];
    [[self defs] synchronize];
    [self log:[NSString stringWithFormat:@"MIGRATE v1.4: 清除旧版残留硬冷却 %ld 分钟(改用 S109 60m 软冷却)", (long)(left / 60)]];
  }
}
+ (void)applyDrain:(NSDictionary *)d {
  if (![d isKindOfClass:[NSDictionary class]]) return;
  NSArray *lines = d[@"log"];
  if ([lines isKindOfClass:[NSArray class]]) {
    for (id l in lines) {
      if ([l isKindOfClass:[NSString class]]) {
        if ([l hasPrefix:@"JDTS_RISK|"]) {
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
  NSArray *rows = d[@"rows"];
  if ([rows isKindOfClass:[NSArray class]]) {
    [[self defs] setObject:rows forKey:[self k:@"rows"]];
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
  NSInteger cap = [self num:@"dailyCap" def:2];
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

@interface JDTSWindow : UIWindow
@end
@implementation JDTSWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
  UIView *hit = [super hitTest:point withEvent:event];
  if (hit == self.rootViewController.view || hit == self) return nil;
  return hit;
}
@end

#pragma mark - Float UI

@interface JDTSFloatView : UIView
@property (nonatomic, strong) UIView *collapsed;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UIView *panelWrap;      // 独立加到 window，非按钮子视图
@property (nonatomic, strong) UIView *backdrop;       // 展开时全屏透明遮罩，点任意处即关闭
@property (nonatomic, strong) UIScrollView *panel;
@property (nonatomic, strong) UIView *mainView;       // v1.4: 主界面(总开关+任务列表+进度)
@property (nonatomic, strong) UIView *settingsView;   // v1.4: 设置子面板(任务开关+参数+操作)
@property (nonatomic, strong) UILabel *progressLabel;
@property (nonatomic, strong) NSMutableArray *taskRows; // v1.4: 每项任务状态标签
@property (nonatomic, strong) UILabel *detailLabel;
@property (nonatomic, assign) BOOL expanded;
@property (nonatomic, assign) CGPoint dragStart;
- (void)buildPanel;
- (UIView *)panelHost;
- (void)positionPanel;
- (void)closePanel;
- (void)onPanelPan:(UIPanGestureRecognizer *)g;
@end

static JDTSWindow *jdtsWindow = nil;
static JDTSFloatView *jdtsFloat = nil;

static void JDTSRefreshConfig(void);

@implementation JDTSFloatView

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
  self.statusLabel.text = @"JD";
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
  UIWindow *win = jdtsWindow ?: [UIApplication sharedApplication].keyWindow;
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

  /* v1.4: 主界面(总开关+任务列表+进度) 与 设置子面板(任务开关/参数/操作) 分离 */
  self.mainView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, w, 300)];
  [self.panel addSubview:self.mainView];
  self.settingsView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, w, 300)];
  self.settingsView.hidden = YES;
  [self.panel addSubview:self.settingsView];
  self.taskRows = [NSMutableArray array];

  /* ===== 主界面 ===== */
  CGFloat y = 10;
  UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(14, y, w - 28, 22)];
  title.text = JDTS_VER;
  title.textColor = [UIColor colorWithRed:0.42 green:0.90 blue:0.68 alpha:1.0];
  title.font = [UIFont boldSystemFontOfSize:12];
  [self.mainView addSubview:title]; y += 28;

  UILabel *el = [[UILabel alloc] initWithFrame:CGRectMake(14, y, w - 90, 28)];
  el.text = @"总开关(关=全停)";
  el.textColor = [UIColor whiteColor];
  el.font = [UIFont boldSystemFontOfSize:13];
  [self.mainView addSubview:el];
  UISwitch *master = [[UISwitch alloc] initWithFrame:CGRectMake(w - 68, y, 51, 31)];
  master.on = [JDTSStore flag:@"enabled" def:NO];
  objc_setAssociatedObject(master, "jdts_key", @"enabled", OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  [master addTarget:self action:@selector(onSwitch:) forControlEvents:UIControlEventValueChanged];
  [self.mainView addSubview:master];
  y += 38;

  self.progressLabel = [[UILabel alloc] initWithFrame:CGRectMake(14, y, w - 28, 38)];
  self.progressLabel.textColor = [UIColor colorWithRed:0.72 green:0.94 blue:0.80 alpha:1.0];
  self.progressLabel.font = [UIFont systemFontOfSize:12];
  self.progressLabel.numberOfLines = 2;
  [self.mainView addSubview:self.progressLabel]; y += 44;

  UIView *sep = [[UIView alloc] initWithFrame:CGRectMake(14, y, w - 28, 1)];
  sep.backgroundColor = [UIColor colorWithRed:0.30 green:0.34 blue:0.38 alpha:1.0];
  [self.mainView addSubview:sep]; y += 8;

  NSArray *tasks = @[
    @{@"key": @"beanSign",    @"name": @"京豆每日签到"},
    @{@"key": @"beanTasks",   @"name": @"京豆任务扫描"},
    @{@"key": @"farmCollect", @"name": @"农场集水滴"},
    @{@"key": @"farmWater",   @"name": @"农场浇水"},
    @{@"key": @"phoneBill",   @"name": @"话费任务"}
  ];
  for (NSDictionary *t in tasks) {
    UILabel *nl = [[UILabel alloc] initWithFrame:CGRectMake(14, y, 140, 28)];
    nl.text = t[@"name"];
    nl.textColor = [UIColor whiteColor];
    nl.font = [UIFont systemFontOfSize:12];
    [self.mainView addSubview:nl];
    UILabel *sl = [[UILabel alloc] initWithFrame:CGRectMake(154, y, w - 168, 28)];
    sl.text = @"○ 未完成";
    sl.textAlignment = NSTextAlignmentRight;
    sl.font = [UIFont systemFontOfSize:11];
    objc_setAssociatedObject(sl, "jdts_key", t[@"key"], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [self.mainView addSubview:sl];
    [self.taskRows addObject:sl];
    y += 32;
  }
  y += 4;
  self.detailLabel = [[UILabel alloc] initWithFrame:CGRectMake(14, y, w - 28, 46)];
  self.detailLabel.textColor = [UIColor lightGrayColor];
  self.detailLabel.font = [UIFont systemFontOfSize:10];
  self.detailLabel.numberOfLines = 3;
  [self.mainView addSubview:self.detailLabel]; y += 52;

  UIButton *gear = [UIButton buttonWithType:UIButtonTypeSystem];
  gear.frame = CGRectMake(14, y, w - 28, 32);
  [gear setTitle:@"⚙ 设置（任务开关 / 参数 / 操作）" forState:UIControlStateNormal];
  [gear setTitleColor:[UIColor colorWithRed:0.42 green:0.90 blue:0.68 alpha:1.0] forState:UIControlStateNormal];
  gear.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.10];
  gear.layer.cornerRadius = 8;
  gear.tag = 710;
  [gear addTarget:self action:@selector(onButton:) forControlEvents:UIControlEventTouchUpInside];
  [self.mainView addSubview:gear];
  y += 40;
  self.mainView.frame = CGRectMake(0, 0, w, y + 4);

  /* ===== 设置子面板 ===== */
  CGFloat sy = 10;
  UILabel *stitle = [[UILabel alloc] initWithFrame:CGRectMake(14, sy, 170, 24)];
  stitle.text = @"任务控制与参数（设置）";
  stitle.textColor = [UIColor colorWithRed:0.42 green:0.90 blue:0.68 alpha:1.0];
  stitle.font = [UIFont boldSystemFontOfSize:13];
  [self.settingsView addSubview:stitle];
  UIButton *back = [UIButton buttonWithType:UIButtonTypeSystem];
  back.frame = CGRectMake(w - 92, sy, 78, 26);
  [back setTitle:@"← 返回" forState:UIControlStateNormal];
  [back setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
  back.titleLabel.font = [UIFont systemFontOfSize:12];
  back.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.10];
  back.layer.cornerRadius = 6;
  back.tag = 711;
  [back addTarget:self action:@selector(onButton:) forControlEvents:UIControlEventTouchUpInside];
  [self.settingsView addSubview:back];
  sy += 34;

  NSArray *items = @[
    @{@"key": @"beanSign",    @"label": @"京豆每日签到"},
    @{@"key": @"beanTasks",   @"label": @"京豆任务扫描"},
    @{@"key": @"farmCollect", @"label": @"农场集水滴"},
    @{@"key": @"farmWater",   @"label": @"农场浇水"},
    @{@"key": @"phoneBill",   @"label": @"话费任务(默认关)"}
  ];
  for (NSDictionary *it in items) {
    UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(14, sy, w - 90, 28)];
    l.text = it[@"label"];
    l.textColor = [UIColor whiteColor];
    l.font = [UIFont systemFontOfSize:12];
    [self.settingsView addSubview:l];
    UISwitch *sw = [[UISwitch alloc] initWithFrame:CGRectMake(w - 68, sy, 51, 31)];
    sw.on = [JDTSStore flag:it[@"key"] def:[it[@"key"] isEqualToString:@"beanSign"] || [it[@"key"] isEqualToString:@"beanTasks"]];
    objc_setAssociatedObject(sw, "jdts_key", it[@"key"], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [sw addTarget:self action:@selector(onSwitch:) forControlEvents:UIControlEventValueChanged];
    [self.settingsView addSubview:sw];
    sy += 36;
  }
  sy += 4;
  for (int i = 0; i < 2; i++) {
    BOOL isInterval = (i == 0);
    NSString *key = isInterval ? @"interval" : @"dailyCap";
    NSInteger def = isInterval ? 8 : 2;
    NSInteger lo = isInterval ? 6 : 1;
    NSInteger hi = isInterval ? 60 : 5;
    UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(14, sy, w - 28, 20)];
    l.text = [NSString stringWithFormat:@"%@: %ld（%ld-%ld）",
              isInterval ? @"请求间隔(秒)" : @"每日尝试上限(次)",
              (long)[JDTSStore num:key def:def], (long)lo, (long)hi];
    l.textColor = [UIColor whiteColor];
    l.font = [UIFont systemFontOfSize:11];
    l.tag = 900 + i;
    [self.settingsView addSubview:l];
    UISlider *sl = [[UISlider alloc] initWithFrame:CGRectMake(14, sy + 22, w - 28, 24)];
    sl.minimumValue = lo; sl.maximumValue = hi;
    sl.value = [JDTSStore num:key def:def];
    sl.tag = 800 + i;
    objc_setAssociatedObject(sl, "jdts_key", key, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [sl addTarget:self action:@selector(onSlider:) forControlEvents:UIControlEventValueChanged];
    [self.settingsView addSubview:sl];
    sy += 52;
  }

  NSArray *btns = @[@"手动触发一次", @"清除风控冷却", @"清空日志", @"收起面板"];
  CGFloat bw = (w - 36) / 2;
  for (int i = 0; i < btns.count; i++) {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.frame = CGRectMake(14 + (i % 2) * (bw + 8), sy + (i / 2) * 38, bw, 32);
    [b setTitle:btns[i] forState:UIControlStateNormal];
    [b setTitleColor:[UIColor colorWithRed:0.42 green:0.90 blue:0.68 alpha:1.0] forState:UIControlStateNormal];
    b.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.10];
    b.layer.cornerRadius = 8;
    b.tag = 700 + i;
    [b addTarget:self action:@selector(onButton:) forControlEvents:UIControlEventTouchUpInside];
    [self.settingsView addSubview:b];
  }
  sy += 84;
  self.settingsView.frame = CGRectMake(0, 0, w, sy + 6);
  self.panel.contentSize = CGSizeMake(w, self.mainView.frame.size.height + 10);
  [self.panelWrap addSubview:self.panel];
  [self.panelWrap addSubview:handle];
  [host addSubview:self.panelWrap];
  [self positionPanel];
}
- (void)showMain:(BOOL)main {
  self.mainView.hidden = !main;
  self.settingsView.hidden = main;
  self.panel.contentSize = CGSizeMake(self.panel.frame.size.width,
      (main ? self.mainView.frame.size.height : self.settingsView.frame.size.height) + 10);
  [self.panel setContentOffset:CGPointZero animated:NO];
  [self refresh];
}
- (void)refresh {
  self.statusLabel.text = @"JD";
  NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
  id stRaw = [ud objectForKey:[NSString stringWithFormat:@"%@stats", JDTS_PRE]];
  NSDictionary *st = [stRaw isKindOfClass:[NSDictionary class]] ? stRaw : nil;
  id rowsRaw = [ud objectForKey:[NSString stringWithFormat:@"%@rows", JDTS_PRE]];
  NSArray *rows = [rowsRaw isKindOfClass:[NSArray class]] ? rowsRaw : nil;
  NSInteger cool = [JDTSStore num:@"coolUntil" def:0];
  NSInteger now = (NSInteger)[[NSDate date] timeIntervalSince1970];
  NSInteger left = cool > now ? (cool - now) / 60 : 0;
  NSString *reason = [ud objectForKey:[NSString stringWithFormat:@"%@coolReason", JDTS_PRE]];
  NSInteger done = [st[@"done"] integerValue];
  NSInteger pend = [st[@"pending"] integerValue];
  NSInteger skip = [st[@"skipped"] integerValue];
  NSInteger ok = [st[@"success"] integerValue];
  NSInteger fails = [st[@"fail"] integerValue];
  self.progressLabel.text = [NSString stringWithFormat:
      @"已完成 %ld｜未完成 %ld｜跳过 %ld\n执行 %ld 次｜成功 %ld 未确认 %ld｜冷却 %ldm",
      (long)done, (long)pend, (long)skip, (long)[st[@"attempt"] integerValue],
      (long)ok, (long)fails, (long)left];

  id byStateRaw = st[@"byState"];
  NSDictionary *byState = [byStateRaw isKindOfClass:[NSDictionary class]] ? byStateRaw : nil;
  for (UILabel *l in self.taskRows) {
    NSString *key = objc_getAssociatedObject(l, "jdts_key");
    NSString *state = byState[key] ?: @"pending";
    NSString *note = @"";
    for (NSDictionary *r in rows) {
      if ([r isKindOfClass:[NSDictionary class]] && [r[@"key"] isEqualToString:key]) {
        note = r[@"note"] ?: @""; break;
      }
    }
    if ([state isEqualToString:@"done"]) {
      l.text = note.length ? [@"✓ " stringByAppendingString:note] : @"✓ 已完成";
      l.textColor = [UIColor colorWithRed:0.40 green:0.90 blue:0.60 alpha:1.0];
    } else if ([state isEqualToString:@"skip"]) {
      l.text = note.length ? [@"↷ " stringByAppendingString:note] : @"↷ 跳过";
      l.textColor = [UIColor lightGrayColor];
    } else if ([state isEqualToString:@"cool"]) {
      l.text = @"⛔ 风控冷却";
      l.textColor = [UIColor colorWithRed:0.95 green:0.48 blue:0.42 alpha:1.0];
    } else if ([state isEqualToString:@"off"]) {
      l.text = @"— 未启用";
      l.textColor = [UIColor colorWithRed:0.55 green:0.58 blue:0.62 alpha:1.0];
    } else {
      l.text = @"○ 未完成";
      l.textColor = [UIColor colorWithRed:0.98 green:0.82 blue:0.42 alpha:1.0];
    }
  }
  NSString *base = [NSString stringWithFormat:@"%@", [JDTSStore statusText]];
  if ([JDTSStore flag:@"punishLock" def:NO]) {
    self.detailLabel.text = [NSString stringWithFormat:@"账号级功能限制(L3)已锁：%@\n静默24-72h，仅人工确认后解锁", reason ?: @"PUNISH"];
  } else if (left > 0) {
    self.detailLabel.text = [NSString stringWithFormat:@"风控冷却 %ld 分钟：%@\n%@", (long)left, reason ?: @"安全策略", base];
  } else {
    self.detailLabel.text = base;
  }
  /* 两个视图的开关状态同步。
     v1.5 修复：initWithFrame 阶段 buildPanel 尚未执行，mainView/settingsView 均为 nil，
     ObjC 数组字面量 @[nil, nil] 会直接抛 NSInvalidArgumentException 导致京东闪退。 */
  NSMutableArray *hosts = [NSMutableArray array];
  if (self.mainView) [hosts addObject:self.mainView];
  if (self.settingsView) [hosts addObject:self.settingsView];
  for (UIView *hv in hosts) {
    for (UIView *v in hv.subviews) {
      if ([v isKindOfClass:[UISwitch class]]) {
        NSString *k = objc_getAssociatedObject(v, "jdts_key");
        if (k) {
          BOOL d = [k isEqualToString:@"beanSign"] || [k isEqualToString:@"beanTasks"] ||
                   [k isEqualToString:@"farmCollect"] || [k isEqualToString:@"farmWater"];
          ((UISwitch *)v).on = [JDTSStore flag:k def:d];
        }
      }
    }
  }
  UIColor *border = [JDTSStore flag:@"enabled" def:NO]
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
    [ud setDouble:(double)x forKey:[NSString stringWithFormat:@"%@btnX", JDTS_PRE]];
    [ud setDouble:(double)y forKey:[NSString stringWithFormat:@"%@btnY", JDTS_PRE]];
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
  NSString *key = objc_getAssociatedObject(sw, "jdts_key");
  if (!key) return;
  [JDTSStore setFlag:key val:sw.on];
  if ([key isEqualToString:@"enabled"] && !sw.on) {
    [JDTSStore log:@"SET enabled=0 -> 已停止所有动作(0请求)"];
  } else {
    [JDTSStore log:[NSString stringWithFormat:@"SET %@=%d", key, sw.on]];
  }
  JDTSRefreshConfig();
  [self refresh];
}
- (void)onSlider:(UISlider *)sl {
  NSString *key = objc_getAssociatedObject(sl, "jdts_key");
  if (!key) return;
  [JDTSStore setNum:key val:(NSInteger)sl.value];
  for (UIView *v in self.settingsView.subviews) {
    if ([v isKindOfClass:[UILabel class]] && v.tag == 900 + sl.tag - 800) {
      ((UILabel *)v).text = [NSString stringWithFormat:@"%@: %ld",
          [key isEqualToString:@"interval"] ? @"请求间隔(秒)" : @"每日尝试上限(次)", (long)sl.value];
    }
  }
  JDTSRefreshConfig();
}
- (void)onButton:(UIButton *)b {
  if (b.tag == 700) {
    if (![JDTSStore flag:@"enabled" def:NO]) {
      [JDTSStore log:@"MANUAL blocked: 总开关已关, 不执行任何动作"];
      return;
    }
    JDTSRefreshConfig();
    JDTSPumpOnce(YES);
  } else if (b.tag == 701) {
    [JDTSStore setNum:@"coolUntil" val:0];
    [JDTSStore setFlag:@"punishLock" val:NO];
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    [d removeObjectForKey:[NSString stringWithFormat:@"%@coolReason", JDTS_PRE]];
    [d removeObjectForKey:[NSString stringWithFormat:@"%@sceneBan", JDTS_PRE]];
    [d removeObjectForKey:[NSString stringWithFormat:@"%@riskLevel", JDTS_PRE]];
    [d synchronize];
    [JDTSStore log:@"COOLDOWN / L3 LOCK cleared by user (confirm 24-72h rest first)"];
    JDTSAdminJS(@"window.__jdtsClearCooldown&&window.__jdtsClearCooldown()");
    [self refresh];
  } else if (b.tag == 702) {
    [JDTSStore clearLog];
  } else if (b.tag == 703) {
    [self closePanel];
  } else if (b.tag == 710) {
    [self showMain:NO];   /* 进入设置子面板 */
  } else if (b.tag == 711) {
    [self showMain:YES];  /* 返回主界面 */
  }
}
@end

#pragma mark - WebView hooks & pump

static NSHashTable *jdtsWebs = nil;
static NSMutableSet *jdtsDeadWebs = nil;  /* v1.6: 已失效 WKWebView 指针, 防 ScanWebs 反复重新注册 */
static NSTimeInterval jdtsLastDiag = 0;   /* 诊断日志限频 */
static NSTimeInterval jdtsLastDrainWarn = 0;
static NSTimeInterval jdtsLastInjectLog = 0;
static NSTimeInterval jdtsLastWebDeadLog = 0;

/* v1.6: WebContent 进程终止后 WKWebView 永远无法 evaluateJavaScript,
   识别致命错误并从注册表移除, 其余瞬时错误只限频记录, 不再每 2s 刷屏重复注入。 */
static BOOL JDTSWebErrIsFatal(NSString *em) {
  if (!em) return NO;
  for (NSString *kw in @[@"网页内容过程已终止", @"失效", @"dealloc", @"Invalidated",
                          @"terminated", @"终止", @"WKError"]) {
    if ([em rangeOfString:kw options:NSCaseInsensitiveSearch].location != NSNotFound) return YES;
  }
  return NO;
}
static BOOL JDTSIsDeadWeb(WKWebView *w) {
  if (!w || !jdtsDeadWebs) return NO;
  return [jdtsDeadWebs containsObject:[NSValue valueWithPointer:(__bridge const void *)w]];
}
static void JDTSDeadWeb(WKWebView *w, NSString *why) {
  if (!w) return;
  if (!jdtsDeadWebs) jdtsDeadWebs = [NSMutableSet set];
  [jdtsDeadWebs addObject:[NSValue valueWithPointer:(__bridge const void *)w]];
  @synchronized (jdtsWebs) { [jdtsWebs removeObject:w]; }
  NSTimeInterval t = [[NSDate date] timeIntervalSince1970];
  if (t - jdtsLastWebDeadLog >= 30) {
    jdtsLastWebDeadLog = t;
    [JDTSStore log:[NSString stringWithFormat:@"WEB_DEAD|%@", why ?: @"?"]];
  }
}

/* 视图树兜底扫描：部分 TB 容器用 WKWebView 子类/非标准初始化，
   init swizzle 抓不到，直接从 window 树里找出来注册。 */
static void JDTSScanView(UIView *v) {
  if (!v) return;
  if ([v isKindOfClass:[WKWebView class]]) JDTSRegisterWeb((WKWebView *)v);
  for (UIView *s in v.subviews) JDTSScanView(s);
}
static void JDTSScanWebs(void) {
  @try {
    for (UIWindow *w in [UIApplication sharedApplication].windows) JDTSScanView(w);
    if (@available(iOS 13.0, *)) {
      for (UIScene *sc in [UIApplication sharedApplication].connectedScenes) {
        if ([sc isKindOfClass:[UIWindowScene class]]) {
          for (UIWindow *w in ((UIWindowScene *)sc).windows) JDTSScanView(w);
        }
      }
    }
  } @catch (NSException *e) {}
}
static void JDTSDiag(NSString *line) {
  NSTimeInterval t = [[NSDate date] timeIntervalSince1970];
  if (t - jdtsLastDiag < 30) return;   /* 最多 30s 一条，不刷屏 */
  jdtsLastDiag = t;
  [JDTSStore log:line];
}
static void JDTSDrainWarn(NSString *why) {
  NSTimeInterval t = [[NSDate date] timeIntervalSince1970];
  if (t - jdtsLastDrainWarn < 30) return;
  jdtsLastDrainWarn = t;
  [JDTSStore log:[@"DRAIN none: " stringByAppendingString:why]];
}

static void JDTSEnsureWindow(void) {
  if (jdtsWindow) return;
  [JDTSStore migrateV14];
  @try {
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
    jdtsWindow = [[JDTSWindow alloc] initWithWindowScene:scene];
  } else {
    jdtsWindow = [[JDTSWindow alloc] initWithFrame:b];
  }
  jdtsWindow.frame = b;
  jdtsWindow.windowLevel = UIWindowLevelAlert + 1;
  jdtsWindow.backgroundColor = [UIColor clearColor];
  jdtsWindow.clipsToBounds = NO;
  UIViewController *vc = [[UIViewController alloc] init];
  vc.view.backgroundColor = [UIColor clearColor];
  jdtsWindow.rootViewController = vc;
  NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
  CGFloat cx = [ud doubleForKey:[NSString stringWithFormat:@"%@btnX", JDTS_PRE]];
  CGFloat cy = [ud doubleForKey:[NSString stringWithFormat:@"%@btnY", JDTS_PRE]];
  if (cx <= 0) cx = b.size.width - 23 - 10;
  if (cy <= 0) cy = 160;
  jdtsFloat = [[JDTSFloatView alloc] initWithFrame:CGRectMake(cx - 23, cy - 23, 46, 46)];
  [vc.view addSubview:jdtsFloat];
  [jdtsFloat buildPanel];   /* 加入视图层级后才能正确换算面板坐标 */
  jdtsWindow.hidden = NO;
  [JDTSStore log:[NSString stringWithFormat:@"%@ loaded | enabled=%d | log=%@", JDTS_VER, [JDTSStore flag:@"enabled" def:NO], [JDTSStore logPath]]];
  [JDTSStore log:@"hooks installed (WKWebView swizzle + 2s pump + float UI)"];
  } @catch (NSException *e) {
    /* v1.5 兜底：UI 初始化异常只记日志，绝不杀宿主 App */
    [JDTSStore log:[NSString stringWithFormat:@"UI_INIT_ERR %@: %@", e.name ?: @"?", e.reason ?: @"?"]];
    jdtsFloat = nil;
    jdtsWindow = nil;
  }
}

static void JDTSRegisterWeb(WKWebView *w) {
  if (!w || !jdtsWebs || JDTSIsDeadWeb(w)) return;
  @synchronized (jdtsWebs) { [jdtsWebs addObject:w]; }
}

static void JDTSAdminJS(NSString *js) {
  if (!js) return;
  dispatch_async(dispatch_get_main_queue(), ^{
    if (!jdtsWebs) return;
    NSArray *arr;
    @synchronized (jdtsWebs) { arr = [jdtsWebs allObjects]; }
    for (WKWebView *w in arr) {
      @try { [w evaluateJavaScript:js completionHandler:nil]; } @catch (NSException *e) {}
    }
  });
}

static void JDTSRefreshConfig(void) {
  NSError *err = nil;
  NSData *data = [NSJSONSerialization dataWithJSONObject:[JDTSStore config] options:0 error:&err];
  if (err || !data) return;
  NSString *json = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
  /* 必须传 JS 字符串字面量(JS 侧契约是 JSON.parse)。
     旧版直接插对象字面量 -> JSON.parse 收到 "[object Object]" -> CFG err 刷屏且配置不生效。 */
  NSString *esc = [[[json stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"]
                     stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""]
                     stringByReplacingOccurrencesOfString:@"\n" withString:@"\\n"];
  esc = [esc stringByReplacingOccurrencesOfString:@"\r" withString:@"\\r"];
  NSString *js = [NSString stringWithFormat:@"window.__jdtsSetConfig&&window.__jdtsSetConfig(\"%@\")", esc];
  JDTSAdminJS(js);
}

static void JDTSDrain(void) {
  if (!jdtsWebs) return;
  NSArray *arr;
  @synchronized (jdtsWebs) { arr = [jdtsWebs allObjects]; }
  for (WKWebView *w in arr) {
    @try {
      [w evaluateJavaScript:@"window.__jdtsDrain?window.__jdtsDrain():''" completionHandler:^(id ret, NSError *err) {
        if (err) {
          NSString *em = err.localizedDescription ?: @"?";
          if (JDTSWebErrIsFatal(em)) JDTSDeadWeb(w, em);
          else JDTSDrainWarn([NSString stringWithFormat:@"evaluate err %@", em]);
          return;
        }
        /* 非 jd.com 或未注入 JS 的 WebView 会返回 ''，属正常现象，不再误报「非JSON字符串」。 */
        NSString *s = [ret isKindOfClass:[NSString class]] ? (NSString *)ret : nil;
        if (!s || [s length] < 4) return;
        NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding];
        NSDictionary *obj = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
        if (![obj isKindOfClass:[NSDictionary class]]) {
          JDTSDrainWarn(@"drain 返回非JSON内容");
          return;
        }
        [JDTSStore applyDrain:obj];
        if (jdtsFloat) [jdtsFloat performSelectorOnMainThread:@selector(refresh) withObject:nil waitUntilDone:NO];
      }];
    } @catch (NSException *e) {}
  }
}

static void JDTSPumpOnce(BOOL manual) {
  if (![JDTSStore flag:@"enabled" def:NO]) return;   /* 总开关关: 停止所有动作 */
  if (!jdtsWebs) return;
  JDTSScanWebs();
  JDTSRefreshConfig();
  NSArray *arr;
  @synchronized (jdtsWebs) { arr = [jdtsWebs allObjects]; }
  if (!manual) JDTSDiag([NSString stringWithFormat:@"PUMP webs=%ld", (long)arr.count]);
  for (WKWebView *w in arr) {
    @try {
      [w evaluateJavaScript:@"window.__jdtsInstalled?1:0" completionHandler:^(id ret, NSError *err) {
        if (err) {
          /* v1.6: WebContent 已终止时立即熔断, 不再每 2s 重复注入刷屏 */
          NSString *em = err.localizedDescription ?: @"?";
          if (JDTSWebErrIsFatal(em)) JDTSDeadWeb(w, em);
          else JDTSDiag([NSString stringWithFormat:@"WEB_ERR|%@", em]);
          return;
        }
        if (![ret respondsToSelector:@selector(boolValue)] || ![ret boolValue]) {
          @try { [w evaluateJavaScript:JDTS_JS completionHandler:^(id r2, NSError *e2) {
            if (e2) {
              NSString *em = e2.localizedDescription ?: @"?";
              if (JDTSWebErrIsFatal(em)) JDTSDeadWeb(w, em);
              else JDTSDiag([NSString stringWithFormat:@"WEB_ERR|%@", em]);
            } else {
              NSTimeInterval it = [[NSDate date] timeIntervalSince1970];
              if (it - jdtsLastInjectLog >= 30) {
                jdtsLastInjectLog = it;
                [JDTSStore log:@"JS injected (evaluate ok)"];
              }
              JDTSRefreshConfig();
              if (manual) {
                @try { [w evaluateJavaScript:@"window.__jdtsManual&&window.__jdtsManual()" completionHandler:nil]; } @catch (NSException *e3) {}
              }
            }
          }]; } @catch (NSException *e) {}
        } else if (manual) {
          @try { [w evaluateJavaScript:@"window.__jdtsManual&&window.__jdtsManual()" completionHandler:nil]; } @catch (NSException *e) {}
        }
      }];
    } @catch (NSException *e) {}
  }
  if (!manual) JDTSDrain();
}

#pragma mark - Swizzles

@interface WKWebView (JDTasks)
- (instancetype)jdts_initWithFrame:(CGRect)frame;
- (instancetype)jdts_initWithFrame:(CGRect)frame configuration:(WKWebViewConfiguration *)cfg;
- (instancetype)jdts_initWithCoder:(NSCoder *)coder;
- (void)jdts_evaluateJavaScript:(NSString *)js completionHandler:(void (^)(id, NSError *))completionHandler;
@end

@implementation WKWebView (JDTasks)
- (instancetype)jdts_initWithFrame:(CGRect)frame {
  id obj = [self jdts_initWithFrame:frame];
  JDTSRegisterWeb(self);
  return obj;
}
- (instancetype)jdts_initWithFrame:(CGRect)frame configuration:(WKWebViewConfiguration *)cfg {
  id obj = [self jdts_initWithFrame:frame configuration:cfg];
  JDTSRegisterWeb(self);
  return obj;
}
- (instancetype)jdts_initWithCoder:(NSCoder *)coder {
  id obj = [self jdts_initWithCoder:coder];
  JDTSRegisterWeb(self);
  return obj;
}
- (void)jdts_evaluateJavaScript:(NSString *)js completionHandler:(void (^)(id, NSError *))completionHandler {
  [self jdts_evaluateJavaScript:js completionHandler:completionHandler];
  if ([js isKindOfClass:[NSString class]] && [js length] < 4000) {
    JDTSRegisterWeb(self);
  }
}
@end

static void jdts_swizzle(Class cls, SEL orig, SEL alt) {
  Method a = class_getInstanceMethod(cls, orig);
  Method b = class_getInstanceMethod(cls, alt);
  if (!a || !b) return;
  if (class_addMethod(cls, orig, method_getImplementation(b), method_getTypeEncoding(b))) {
    class_replaceMethod(cls, alt, method_getImplementation(a), method_getTypeEncoding(a));
  } else {
    method_exchangeImplementations(a, b);
  }
}

__attribute__((constructor)) static void jdts_init(void) {
  @autoreleasepool {
    jdtsWebs = [NSHashTable weakObjectsHashTable];
    jdtsDeadWebs = [NSMutableSet set];
    dispatch_async(dispatch_get_main_queue(), ^{
      JDTSEnsureWindow();
      jdts_swizzle([WKWebView class], @selector(initWithFrame:), @selector(jdts_initWithFrame:));
      jdts_swizzle([WKWebView class], @selector(initWithFrame:configuration:), @selector(jdts_initWithFrame:configuration:));
      jdts_swizzle([WKWebView class], @selector(initWithCoder:), @selector(jdts_initWithCoder:));
      jdts_swizzle([WKWebView class], @selector(evaluateJavaScript:completionHandler:), @selector(jdts_evaluateJavaScript:completionHandler:));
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
        if (foreground) JDTSPumpOnce(NO);
      }];
      [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
        object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
          JDTSRefreshConfig();
          /* v1.2: 回前台立即推进一次 pump，不等 2s 定时器；JS 侧 tick 仍受
             interval + 随机抖动 / dailyCap / 冷却 / 风控熔断门控，不放松风控。 */
          [JDTSStore log:@"ACTIVE -> immediate pump"];
          JDTSPumpOnce(NO);
        }];
    });
  }
}
