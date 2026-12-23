// TBFuqiRedeem — 福气抢兑点击插件（iOS 14.4, TrollStore）
// 只在真机 WebView 内点击福气兑换页的「兑换」按钮，请求由页面 JS 发出自带 baxia 参数。
// 独立符号/存储前缀，与任务插件 TBWoolTasks 互不冲突；默认全关，需要抢才开。
#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import <objc/runtime.h>
#import "TBFuqiRedeem_JS.h"

#define TBFQ_PRE @"tbfq_"
#define TBFQ_VER @"TBFuqiRedeem v1.1 (iOS14.4) [CFG桥接修复]"

#pragma mark - Store

@interface TBFQStore : NSObject
+ (NSUserDefaults *)defs;
+ (NSString *)k:(NSString *)key;
+ (BOOL)flag:(NSString *)key def:(BOOL)def;
+ (void)setFlag:(NSString *)key val:(BOOL)val;
+ (NSInteger)num:(NSString *)key def:(NSInteger)def;
+ (void)setNum:(NSString *)key val:(NSInteger)val;
+ (NSString *)logPath;
+ (void)log:(NSString *)line;
+ (void)clearLog;
+ (NSDictionary *)config;
+ (NSString *)statusText;
@end

@implementation TBFQStore
+ (NSUserDefaults *)defs { return [NSUserDefaults standardUserDefaults]; }
+ (NSString *)k:(NSString *)key { return [TBFQ_PRE stringByAppendingString:key]; }
+ (BOOL)flag:(NSString *)key def:(BOOL)def {
  id v = [[self defs] objectForKey:[self k:key]];
  return v ? [v boolValue] : def;
}
+ (void)setFlag:(NSString *)key val:(BOOL)val {
  [[self defs] setBool:val forKey:[self k:key]];
  [[self defs] synchronize];
}
+ (NSInteger)num:(NSString *)key def:(NSInteger)def {
  id v = [[self defs] objectForKey:[self k:key]];
  return v ? [v integerValue] : def;
}
+ (void)setNum:(NSString *)key val:(NSInteger)val {
  [[self defs] setInteger:val forKey:[self k:key]];
  [[self defs] synchronize];
}
+ (NSString *)logPath {
  NSArray *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
  NSString *dir = paths.count ? paths[0] : NSTemporaryDirectory();
  return [dir stringByAppendingPathComponent:@"tbfuqi.log"];
}
+ (void)log:(NSString *)line {
  @try {
    NSString *p = [self logPath];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:p]) [fm createFileAtPath:p contents:nil attributes:nil];
    NSFileHandle *h = [NSFileHandle fileHandleForWritingAtPath:p];
    if (!h) return;
    [h seekToEndOfFile];
    NSDateFormatter *f = [[NSDateFormatter alloc] init];
    f.dateFormat = @"HH:mm:ss";
    NSString *ts = [NSString stringWithFormat:@"[%@] %@\n", [f stringFromDate:[NSDate date]], line];
    [h writeData:[ts dataUsingEncoding:NSUTF8StringEncoding]];
    [h closeFile];
    NSDictionary *at = [fm attributesOfItemAtPath:p error:nil];
    if ([[at objectForKey:NSFileSize] unsignedLongLongValue] > 512 * 1024) {
      [@"" writeToFile:p atomically:YES encoding:NSUTF8StringEncoding error:nil];
      [self log:@"logs truncated"];
    }
  } @catch (NSException *e) {}
}
+ (void)clearLog { [@"" writeToFile:[self logPath] atomically:YES encoding:NSUTF8StringEncoding error:nil]; }
+ (NSDictionary *)config {
  return @{
    @"enabled": @([self flag:@"enabled" def:NO]),
    @"capture": @([self flag:@"capture" def:NO]),
    @"gap":     @([self num:@"gap" def:8]),
    @"t5":   @([self flag:@"t5" def:YES]),
    @"t10":  @([self flag:@"t10" def:YES]),
    @"t100": @([self flag:@"t100" def:YES])
  };
}
+ (NSString *)statusText {
  NSDictionary *st = [[self defs] objectForKey:[self k:@"stats"]];
  NSInteger click = [st[@"click"] integerValue];
  NSInteger win = [st[@"win"] integerValue];
  NSInteger level = [st[@"level"] integerValue];
  NSInteger lock = [st[@"lock"] integerValue];
  return [NSString stringWithFormat:@"%@ EN=%d clk=%ld win=%ld L%ld%@",
          lock ? @"LOCK" : @"OK", [self flag:@"enabled" def:NO],
          (long)click, (long)win, (long)level, lock ? @" 需人工解锁" : @""];
}
@end

#pragma mark - WebView hook
@interface TBFQStore (Find)
+ (WKWebView *)findWebViewIn:(UIView *)v;
@end

static void TBInjectJS(WKWebView *w) {
  if (!w || ![w isKindOfClass:[WKWebView class]]) return;
  /* 已注入过的 webview 不重复注入，避免 didMoveToWindow 反复触发 */
  NSNumber *done = objc_getAssociatedObject(w, "tbfq_injected");
  if (done && done.boolValue) return;
  @try {
    [w evaluateJavaScript:TBFQ_JS completionHandler:^(id r, NSError *e) {
      if (e) {
        NSString *em = e.localizedDescription ?: @"";
        /* WKWebView已失效=页面销毁时的正常现象，忽略不刷屏 */
        if ([em rangeOfString:@"失效"].location == NSNotFound &&
            [em rangeOfString:@"dealloc"].location == NSNotFound) {
          [TBFQStore log:[NSString stringWithFormat:@"inject err %@", em]];
        }
      } else {
        objc_setAssociatedObject(w, "tbfq_injected", @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
      }
    }];
  } @catch (NSException *e) {}
}
static NSString *gLastCfgJson = nil;
static void TBRefreshConfig(void) {
  NSData *data = [NSJSONSerialization dataWithJSONObject:[TBFQStore config] options:0 error:nil];
  if (!data) return;
  NSString *json = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
  /* 必须传 JS 字符串字面量(JS 侧契约是 JSON.parse)。
     旧版直接插对象字面量 -> JSON.parse 收到 "[object Object]" -> CFG err 刷屏且配置不生效。 */
  NSString *esc = [[[json stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"]
                     stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""]
                     stringByReplacingOccurrencesOfString:@"\n" withString:@"\\n"];
  esc = [esc stringByReplacingOccurrencesOfString:@"\r" withString:@"\\r"];
  NSString *js = [NSString stringWithFormat:@"window.__tbfqSetConfig&&window.__tbfqSetConfig(\"%@\")", esc];
  @try {
    for (UIWindow *win in [UIApplication sharedApplication].windows) {
      for (UIView *v in win.subviews) {
        WKWebView *wv = [TBFQStore findWebViewIn:v];
        if (wv) [wv evaluateJavaScript:js completionHandler:nil];
      }
    }
  } @catch (NSException *e) {}
  /* 日志节流：配置没变就不重复打，避免 didMoveToWindow 频繁触发刷屏 */
  if (![json isEqualToString:gLastCfgJson]) {
    gLastCfgJson = json;
    [TBFQStore log:[NSString stringWithFormat:@"CFG %@", json]];
  }
}

@implementation TBFQStore (Find)
+ (WKWebView *)findWebViewIn:(UIView *)v {
  if ([v isKindOfClass:[WKWebView class]]) return (WKWebView *)v;
  for (UIView *s in v.subviews) {
    WKWebView *r = [self findWebViewIn:s];
    if (r) return r;
  }
  return nil;
}
@end

#pragma mark - Swizzle WKWebView didMoveToWindow

static IMP gOrigDidMove = NULL;
static void TBDidMove(id self, SEL _cmd) {
  if (gOrigDidMove) ((void (*)(id, SEL))gOrigDidMove)(self, _cmd);
  TBInjectJS((WKWebView *)self);
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
    TBRefreshConfig();
  });
}

#pragma mark - Floating panel (总开关 + 各档独立开关)

@interface TBFQPanel : UIView
@property (nonatomic, strong) UILabel *status;
@property (nonatomic, strong) UIView *expanded;   // 独立加到 window，非子视图
@property (nonatomic, strong) UIView *backdrop;   // 展开时全屏遮罩，点任意处关闭
@property (nonatomic, assign) BOOL isOpen;
- (void)closePanel;
@end
@implementation TBFQPanel
- (instancetype)initWithFrame:(CGRect)f {
  if (self = [super initWithFrame:f]) {
    /* 与 TBWoolTasks 一致：46x46 半透明小圆按钮，不遮挡页面 */
    CGFloat d = 46;
    self.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.78];
    self.layer.cornerRadius = d / 2;
    self.layer.borderWidth = 1.5;
    self.layer.borderColor = [UIColor whiteColor].CGColor;
    self.userInteractionEnabled = YES;
    _status = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, d, d)];
    _status.text = @"福";
    _status.textColor = [UIColor whiteColor];
    _status.font = [UIFont boldSystemFontOfSize:16];
    _status.textAlignment = NSTextAlignmentCenter;
    _status.userInteractionEnabled = NO;
    [self addSubview:_status];
    self.frame = CGRectMake(f.origin.x, f.origin.y, d, d);
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onTapTitle)];
    [self addGestureRecognizer:tap];
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPan:)];
    [self addGestureRecognizer:pan];
    _isOpen = NO;
  }
  return self;
}
/* 拖动小圆按钮，展开面板跟随；松手贴边吸附并记住位置 */
- (void)onPan:(UIPanGestureRecognizer *)g {
  CGPoint p = [g translationInView:self.superview];
  CGPoint c = self.center;
  c.x += p.x; c.y += p.y;
  CGFloat r = self.bounds.size.width / 2;
  CGSize scr = [UIScreen mainScreen].bounds.size;
  c.x = MAX(r + 4, MIN(scr.width - r - 4, c.x));
  c.y = MAX(r + 40, MIN(scr.height - r - 40, c.y));
  self.center = c;
  if (self.expanded) {
    CGPoint ec = self.expanded.center;
    ec.x += p.x; ec.y += p.y;
    self.expanded.center = ec;
  }
  [g setTranslation:CGPointZero inView:self.superview];
  if (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled) {
    CGFloat x = (self.center.x < scr.width / 2) ? r + 4 : scr.width - r - 4;
    CGFloat y = self.center.y;
    [UIView animateWithDuration:0.18 animations:^{ self.center = CGPointMake(x, y); }];
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setDouble:(double)x forKey:[TBFQStore k:@"btnX"]];
    [ud setDouble:(double)y forKey:[TBFQStore k:@"btnY"]];
    [ud synchronize];
  }
}
- (void)closePanel {
  self.isOpen = NO;
  [self.expanded removeFromSuperview];
  self.expanded = nil;
  [self.backdrop removeFromSuperview];
  self.backdrop = nil;
  [self refresh];
}
- (void)onTapTitle {
  if (self.isOpen) { [self closePanel]; return; }
  self.isOpen = YES;
  [self buildPanel];
  [self refresh];
}
- (void)buildPanel {
  CGFloat w = 190, hh = 254;
  /* 面板挂 window，不嵌进 46x46 小按钮；贴左向右展开、贴右向左展开 */
  UIWindow *win = self.window ?: [UIApplication sharedApplication].keyWindow;
  UIView *host = win.rootViewController.view ?: win;
  CGRect base = [self convertRect:self.bounds toView:host];
  CGFloat x = (base.origin.x + base.size.width / 2 < host.bounds.size.width / 2)
      ? CGRectGetMaxX(base) + 6 : base.origin.x - w - 6;
  x = MAX(6, MIN(host.bounds.size.width - w - 6, x));
  CGFloat y = base.origin.y;
  y = MAX(6, MIN(host.bounds.size.height - hh - 6, y));
  UIView *p = [[UIView alloc] initWithFrame:CGRectMake(x, y, w, hh)];
  p.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.82];
  p.layer.cornerRadius = 10;
  p.layer.borderWidth = 0.5;
  p.layer.borderColor = [UIColor whiteColor].CGColor;
  /* 点面板外任意处关闭 */
  self.backdrop = [[UIView alloc] initWithFrame:host.bounds];
  self.backdrop.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.12];
  UITapGestureRecognizer *btap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(closePanel)];
  [self.backdrop addGestureRecognizer:btap];
  [host addSubview:self.backdrop];
  UIView *handle = [[UIView alloc] initWithFrame:CGRectMake(0, 0, w, 26)];
  handle.backgroundColor = [UIColor clearColor];
  UILabel *grip = [[UILabel alloc] initWithFrame:CGRectMake(0, 2, w - 40, 20)];
  grip.text = @"≡  拖动此处移动";
  grip.textAlignment = NSTextAlignmentCenter;
  grip.textColor = [UIColor lightGrayColor];
  grip.font = [UIFont systemFontOfSize:10];
  [handle addSubview:grip];
  UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
  close.frame = CGRectMake(w - 38, 0, 34, 26);
  [close setTitle:@"×" forState:UIControlStateNormal];
  [close setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
  close.titleLabel.font = [UIFont boldSystemFontOfSize:20];
  [close addTarget:self action:@selector(closePanel) forControlEvents:UIControlEventTouchUpInside];
  [handle addSubview:close];
  UIPanGestureRecognizer *ppan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPanelPan:)];
  [handle addGestureRecognizer:ppan];
  [p addSubview:handle];
  NSArray *items = @[
    @{@"key": @"enabled", @"label": @"总开关（抢兑启停）"},
    @{@"key": @"capture", @"label": @"票据回传(阳光/农场)"},
    @{@"key": @"t100", @"label": @"100 元档"},
    @{@"key": @"t10",  @"label": @"10 元档"},
    @{@"key": @"t5",   @"label": @"5 元档"},
  ];
  CGFloat yy = 32;
  for (NSDictionary *it in items) {
    UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(10, yy, w - 74, 26)];
    l.text = it[@"label"];
    l.textColor = [UIColor whiteColor];
    l.font = [UIFont systemFontOfSize:12];
    [p addSubview:l];
    UISwitch *sw = [[UISwitch alloc] initWithFrame:CGRectMake(w - 62, yy, 51, 26)];
    BOOL def = [it[@"key"] isEqualToString:@"t5"] || [it[@"key"] isEqualToString:@"t10"] || [it[@"key"] isEqualToString:@"t100"];
    sw.on = [TBFQStore flag:it[@"key"] def:def];
    sw.tag = [it[@"key"] hash] & 0xFFFF;
    objc_setAssociatedObject(sw, "tbfq_key", it[@"key"], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [sw addTarget:self action:@selector(onSwitch:) forControlEvents:UIControlEventValueChanged];
    [p addSubview:sw];
    yy += 32;
  }
  UILabel *tip = [[UILabel alloc] initWithFrame:CGRectMake(10, yy + 2, w - 20, 48)];
  tip.text = [NSString stringWithFormat:@"%@\n每账号每档每天仅抢1次,成功即停\n需要抢才开总开关,不用就关", [TBFQStore statusText]];
  tip.textColor = [UIColor lightGrayColor];
  tip.font = [UIFont systemFontOfSize:10];
  tip.numberOfLines = 3;
  [p addSubview:tip];
  [host addSubview:p];
  [host bringSubviewToFront:p];
  if (self.superview == host) [host bringSubviewToFront:self];
  self.expanded = p;
}
- (void)onPanelPan:(UIPanGestureRecognizer *)g {
  UIView *panel = self.expanded;
  if (!panel) return;
  CGPoint p = [g translationInView:panel.superview];
  CGPoint c = panel.center;
  c.x += p.x; c.y += p.y;
  panel.center = c;
  /* 小圆按钮跟随面板 */
  CGPoint tc = self.center;
  tc.x += p.x; tc.y += p.y;
  self.center = tc;
  [g setTranslation:CGPointZero inView:panel.superview];
}
- (void)onSwitch:(UISwitch *)sw {
  NSString *key = objc_getAssociatedObject(sw, "tbfq_key");
  if (!key) return;
  [TBFQStore setFlag:key val:sw.on];
  [TBFQStore log:[NSString stringWithFormat:@"SET %@=%d", key, sw.on]];
  TBRefreshConfig();
  [self refresh];
}
- (void)refresh {
  self.status.text = @"福";
  BOOL en = [TBFQStore flag:@"enabled" def:NO];
  self.layer.borderColor = en ? [UIColor colorWithRed:0.95 green:0.3 blue:0.3 alpha:0.9].CGColor
                              : [UIColor whiteColor].CGColor;
  self.status.textColor = en ? [UIColor colorWithRed:1.0 green:0.72 blue:0.72 alpha:1.0] : [UIColor whiteColor];
}
@end

static TBFQPanel *fqFloat;

/* 把 JS 侧的点击/兑换/风控日志与统计回传 tbfuqi.log；缺了它日志只会看到 CFG */
static void TBDrain(void) {
  @try {
    for (UIWindow *win in [UIApplication sharedApplication].windows) {
      for (UIView *v in win.subviews) {
        WKWebView *wv = [TBFQStore findWebViewIn:v];
        if (!wv) continue;
        [wv evaluateJavaScript:@"window.__tbfqDrain?window.__tbfqDrain():''" completionHandler:^(id ret, NSError *e) {
          if (e || ![ret isKindOfClass:[NSString class]] || [ret length] < 4) return;
          NSDictionary *o = [NSJSONSerialization JSONObjectWithData:[ret dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
          if (![o isKindOfClass:[NSDictionary class]]) return;
          NSArray *lines = o[@"log"];
          if ([lines isKindOfClass:[NSArray class]]) {
            for (id l in lines) if ([l isKindOfClass:[NSString class]]) {
              [TBFQStore log:[@"JS>> " stringByAppendingString:l]];
            }
          }
          NSDictionary *st = o[@"stats"];
          NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
          if ([st isKindOfClass:[NSDictionary class]]) [ud setObject:st forKey:[TBFQStore k:@"stats"]];
          NSString *ui = o[@"ui"];
          if ([ui isKindOfClass:[NSString class]]) [ud setObject:ui forKey:[TBFQStore k:@"ui"]];
          dispatch_async(dispatch_get_main_queue(), ^{ [fqFloat refresh]; });
        }];
      }
    }
  } @catch (NSException *e) {}
}

#pragma mark - Plugin entry

static void TBFQInstall(void) __attribute__((constructor));
static void TBFQInstall(void) {
  Method m = class_getInstanceMethod([WKWebView class], @selector(didMoveToWindow));
  if (m) {
    gOrigDidMove = method_getImplementation(m);
    method_setImplementation(m, imp_implementationWithBlock(^(id self) {
      if (gOrigDidMove) ((void (*)(id, SEL))gOrigDidMove)(self, @selector(didMoveToWindow));
      TBInjectJS((WKWebView *)self);
      dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        TBRefreshConfig();
      });
    }));
  }
  [TBFQStore log:[NSString stringWithFormat:@"%@ loaded | enabled=%d",
                  TBFQ_VER, [TBFQStore flag:@"enabled" def:NO]]];
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
    UIWindow *win = [UIApplication sharedApplication].keyWindow;
    if (!win) return;
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    CGFloat cx = [ud doubleForKey:[TBFQStore k:@"btnX"]];
    CGFloat cy = [ud doubleForKey:[TBFQStore k:@"btnY"]];
    if (cx <= 0) cx = win.bounds.size.width - 23 - 10;
    if (cy <= 0) cy = 220;
    fqFloat = [[TBFQPanel alloc] initWithFrame:CGRectMake(cx - 23, cy - 23, 46, 46)];
    [win addSubview:fqFloat];
    [fqFloat refresh];
    [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:YES block:^(NSTimer *t) {
      [fqFloat refresh];
      TBDrain();
    }];
  });
}
