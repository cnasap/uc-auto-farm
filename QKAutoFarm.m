// QKAutoFarm - 夸克芭芭农场 直调插件（iOS 14.4 / TrollStore 注入）
// 原理：Hook WKWebView 注入 JS -> 在 H5 上下文内用 window.ucapi 拿 ut / 签名(spam.sign)
//       直接调用 farm-server.quark.cn 的接口：
//       1) /home 读状态  2) /watering 直接把当天施肥次数用完（免签）
//       3) /task/querySignIn + /task/triggerSignIn 签到
//       4) /task/queryTaskList -> 未完成任务 triggerTask(complete) -> triggerTask(award) 领肥料
//       5) /task/drawCustomTaskAward(TOMORROW_GIFT) 领肥料
//       6) 需要访问页面的任务：自动跳转任务 url，等 14 秒自动回农场，再重试 complete
//       7) 悬浮窗：农开/农关 开关 + 列表面板（阶段/施肥数/肥料/任务进度列表）+ 重跑
// 日志：<App沙盒>/Documents/qk_autofarm.log
// v1.0  2026-12-19 首版
// v1.1  修 kps 获取(account.getUserInfo) + 回调式 ucapi
// v1.2  补 isHttps:false + UT/SIGN 诊断日志
// v2.1  v2.0基础上：浇水加速(0.8s节拍/800-1250ms间隔)、运行时常亮，日志更密
// v2.2  加 BOOT/HB 心跳诊断日志（查是否 tick 在跑）；visit 跳过农场内部子任务；
// v2.3  BOOT/HB 打印真实 location.href + title；isFarm 兜底放宽(解码URL/正则 baba farm)
// v2.4  修 tick 前置 isFarm 拦截导致 doBoot 不执行；在夸克首页(m.quark.cn)自动跳转农场页；任务页浏览期间不跳转
// v3.7  TASK_NOT_FOUND 的任务 id 写入 localStorage(qkcoin_dead_day/qkcoin_dead_ids)，当天后续每次跑直接跳过，不再每个 not found 任务白等 2.6 秒\n// v3.6  金币队列过滤加强：名字含 砸蛋/金蛋 一律剔除，且只保留 state=0(未完成) 或 1(待领奖) 的任务(跳过 state=7 今日已完成，之前白打了好几个 state=7 的 trigger)\n// v3.5  修“待领奖任务被 rep cap 挡住不领奖”的 bug：state=1 的任务改用 C.awarded 单独记录，不再走 C.rep 上限；统计本轮领到的金币(C.gain，prizes 里 win 的 amount 累加)并在 COIN DONE 输出
// v3.4  金币任务调度优化：去掉所有“砸蛋”类任务(只给抽奖机会、dayTimes target=100，浪费预算)；队列排序 待领奖(state1)优先 → 名字含金币/现金/提现/签到 → 其余；名字含金币的任务重复上限16次、其他10次；TASK_NOT_FOUND 记入 dead 不再重试；单次进页预算80次 trigger
// v3.3  修农场->金币不跳转：去掉 qkaf_jumped 每日一次限制，改为每次页面加载只跳一次(A.jumpAt)；农场页 boot 时若今日已完成直接进 done 阶段3秒后跳福利中心；补 case done
// v3.2  金币任务执行 v0：通过 webpack require 拿 1623.createTaskApi()，调 fetchTaskModule() dump 任务模块+任务清单(COIN TMOD/COIN tasks)，然后逐个用 api.trigger({taskId,phase:complete/award,target,entry})(H5 原版签名+baxia) 触发，记录 COIN TRIG 返回的 state/dayTimes/prizes；重复型任务按 dayTimes 循环(上限9次/任务)
// v3.1  金币探针改进：用 webpack require 的 r.m(模块工厂表) 而非 r.c 枚举，按工厂源码含 welfare/v5|vault|signin|task_action 过滤后 require 并列出导出名+标签(TRIGGER/SIGNIN/VAULT/RESOURCE/HOME/TASK_ACTION)；H5F URL 日志加长到 620 字符
// v3.0  融合探针：农场跑完自动跳福利中心(金币任务页)，该页上嗅探 welfare/diamond/coral 全部请求并 dump webpack 模块里含 welfare/v5 的导出函数(COIN exports 行，供 v3.1 调 H5 自身模块)；广告/视频等带 dayTimes 的任务统一循环 complete 直到 target(上限15次/任务)
// v2.8  广告任务(quark_motivational_video)按 dayTimes.progress<target 自动循环 complete(上限12次/任务)；只有 curTask.state===1 的才进领奖队列(之前把已领/可重复领的都塞进去，导致领奖把广告任务打回未完成)；DRAWGIFT 改调 H5 模块 7802.Ue(kps,TOMORROW_GIFT)；自动跳回农场只限 m.quark.cn/quark.cn 等主域，不再抢用户正在看的福利中心页；localStorage 单实例锁防多 WebView 并发跑两套
// v2.7  不再自己拼签名：通过页面 webpackChunk runtime 拿到 H5 的 require，调用 H5 自己的 7547(sign.A)/7417(Ve取ut)/5228(http.A.post) 发 triggerSignIn / triggerTask（URL参数uc_param_str+fve与H5一致），失败时才回退自签
// v2.6  原生pump跳过about:blank空WebView(降噪)；visit回农场用 window.name 跨域携带回跳时间(修外链任务页回不来)；签到失败时自动点击H5页面“签到”按钮走H5原生流程并嗅探其请求
// v2.5  请求体按H5源码补 salt + 去掉多余字段；URL 加 fve；新增 H5 自身 XHR/fetch 请求嗅探(H5X/H5F)与 MYBODY 日志；UTRAW 全量日志；任务失败自动进任务页(visit)；悬浮开关+任务列表面板+重跑

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import <objc/runtime.h>
#include <sys/socket.h>
#include <sys/select.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>

static NSString *QKLogPath(void) {
    static NSString *p = nil; static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *doc = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        p = [doc stringByAppendingPathComponent:@"qk_autofarm.log"];
    });
    return p;
}
static void QKLog(NSString *msg) {
    NSString *line = [NSString stringWithFormat:@"%@ %@\n", [NSDate date], msg];
    const char *path = [QKLogPath() UTF8String];
    FILE *f = fopen(path, "a+");
    if (f) {
        fseek(f, 0, SEEK_END);
        long sz = ftell(f);
        if (sz > 8L*1024*1024) {
            long keep = 3L*1024*1024;
            fseek(f, sz - keep, SEEK_SET);
            char *buf = (char *)malloc((size_t)keep + 1);
            size_t rd = buf ? fread(buf, 1, (size_t)keep, f) : 0;
            fclose(f); f = NULL;
            if (buf && rd > 0) {
                size_t st = 0;
                while (st < rd && buf[st] != '\n') st++;
                if (st < rd) st++;
                FILE *w = fopen(path, "w");
                if (w) {
                    if (rd > st) fwrite(buf + st, 1, rd - st, w);
                    NSString *mk = [NSString stringWithFormat:@"%@ === LOG capped (>8MB): kept last 3MB, older lines dropped ===\n", [NSDate date]];
                    fwrite([mk UTF8String], 1, [mk lengthOfBytesUsingEncoding:NSUTF8StringEncoding], w);
                    fclose(w);
                }
            }
            if (buf) free(buf);
            f = fopen(path, "a+");
        }
        if (f) { fwrite([line UTF8String], 1, [line lengthOfBytesUsingEncoding:NSUTF8StringEncoding], f); fclose(f); }
    }
    NSLog(@"[QKAutoFarm] %@", msg);
}

// === 调试日志自动回传：增量 TCP 推送到电脑 192.168.3.200:18082 ===
static long long qkRelayOff = 0;
static dispatch_source_t qkRelayTimer = nil;
static void qkRelaySync(void) {
    @autoreleasepool {
        FILE *f = fopen([QKLogPath() UTF8String], "rb");
        if (!f) return;
        fseek(f, 0, SEEK_END);
        long sz = ftell(f);
        if (sz < qkRelayOff) qkRelayOff = 0;
        if (sz <= qkRelayOff) { fclose(f); return; }
        long from = qkRelayOff;
        long maxChunk = 256L*1024;
        if (sz - from > maxChunk) from = sz - maxChunk;
        fseek(f, from, SEEK_SET);
        size_t want = (size_t)(sz - from);
        char *buf = (char *)malloc(want + 8);
        if (!buf) { fclose(f); return; }
        size_t rd = fread(buf, 1, want, f);
        fclose(f);
        if (rd == 0) { free(buf); return; }
        int fd = socket(AF_INET, SOCK_STREAM, 0);
        if (fd < 0) { free(buf); return; }
        int flags = fcntl(fd, F_GETFL, 0);
        fcntl(fd, F_SETFL, flags | O_NONBLOCK);
        struct sockaddr_in sa;
        memset(&sa, 0, sizeof(sa));
        sa.sin_family = AF_INET;
        sa.sin_port = htons(18082);
        sa.sin_addr.s_addr = inet_addr("192.168.3.200");
        int cr = connect(fd, (struct sockaddr *)&sa, sizeof(sa));
        BOOL ok = (cr == 0);
        if (!ok && errno == EINPROGRESS) {
            fd_set wf; FD_ZERO(&wf); FD_SET(fd, &wf);
            struct timeval ct = {2, 0};
            if (select(fd + 1, NULL, &wf, NULL, &ct) > 0) {
                int soerr = 0; socklen_t sl = sizeof(soerr);
                getsockopt(fd, SOL_SOCKET, SO_ERROR, &soerr, &sl);
                ok = (soerr == 0);
            }
        }
        if (ok) {
            fcntl(fd, F_SETFL, flags);
            struct timeval stv = {2, 0};
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &stv, sizeof(stv));
            size_t sent = 0;
            while (sent < rd) {
                ssize_t n = send(fd, buf + sent, rd - sent, 0);
                if (n <= 0) { ok = NO; break; }
                sent += (size_t)n;
            }
        }
        close(fd);
        free(buf);
        if (ok) qkRelayOff = (long long)(from + (long)rd);
    }
}
static void qkRelayStart(void) {
    if (qkRelayTimer) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSDictionary *at = [fm attributesOfItemAtPath:QKLogPath() error:nil];
    qkRelayOff = at ? [[at objectForKey:NSFileSize] longLongValue] : 0;
    dispatch_queue_t q = dispatch_queue_create("qkaf.logrelay", DISPATCH_QUEUE_SERIAL);
    qkRelayTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
    dispatch_source_set_timer(qkRelayTimer, dispatch_time(DISPATCH_TIME_NOW, 4ull*NSEC_PER_SEC), 6ull*NSEC_PER_SEC, 1ull*NSEC_PER_SEC);
    dispatch_source_set_event_handler(qkRelayTimer, ^{ qkRelaySync(); });
    dispatch_resume(qkRelayTimer);
}

static NSHashTable *qkWebViews = nil;
static IMP qkOrigInitFrameConfig = NULL;
static IMP qkOrigInitConfig = NULL;

#pragma mark - 悬浮窗 UI

static UIWindow *qkFloatWin = nil;
static UIWindow *qkPanelWin = nil;
static UIButton *qkFloatBtn = nil;
static UITextView *qkPanelText = nil;
static BOOL qkafEnabled = YES;
static BOOL qkPanelShown = NO;
static NSString *qkLastPanelText = @"";

@interface QKFloatCtl : NSObject
+ (instancetype)shared;
- (void)refreshBtn;
- (void)refreshPanel;
@end

@implementation QKFloatCtl
+ (instancetype)shared {
    static QKFloatCtl *c = nil; static dispatch_once_t o;
    dispatch_once(&o, ^{ c = [QKFloatCtl new]; });
    return c;
}
- (void)evalAll:(NSString *)js {
    for (WKWebView *wv in [qkWebViews allObjects]) {
        [wv evaluateJavaScript:js completionHandler:nil];
    }
}
- (void)pushEnabled {
    NSString *js = [NSString stringWithFormat:@"window.__qkafSetEnabled&&window.__qkafSetEnabled(%d)", qkafEnabled ? 1 : 0];
    [self evalAll:js];
}
- (void)refreshBtn {
    if (!qkFloatBtn) return;
    [qkFloatBtn setTitle:(qkafEnabled ? @"农开" : @"农关") forState:UIControlStateNormal];
    qkFloatBtn.backgroundColor = qkafEnabled ? [UIColor colorWithRed:0.08 green:0.62 blue:0.28 alpha:0.95] : [UIColor colorWithWhite:0.5 alpha:0.9];
}
- (void)onTap {
    qkafEnabled = !qkafEnabled;
    [[NSUserDefaults standardUserDefaults] setBool:qkafEnabled forKey:@"qkaf_enabled"];
    [[NSUserDefaults standardUserDefaults] synchronize];
    QKLog([NSString stringWithFormat:@"FLOAT toggle enabled=%d", qkafEnabled]);
    [self refreshBtn];
    [self pushEnabled];
    [UIApplication sharedApplication].idleTimerDisabled = qkafEnabled;
}
- (void)onList {
    qkPanelShown = !qkPanelShown;
    if (qkPanelWin) qkPanelWin.hidden = !qkPanelShown;
    if (qkPanelShown) [self refreshPanel];
}
- (void)onClose {
    qkPanelShown = NO;
    if (qkPanelWin) qkPanelWin.hidden = YES;
}
- (void)onRerun {
    QKLog(@"FLOAT rerun tapped");
    [self pushEnabled];
    [self evalAll:@"window.__qkafReset&&window.__qkafReset()"];
    [self refreshPanel];
}
- (void)onPan:(UIPanGestureRecognizer *)g {
    if (!qkFloatWin) return;
    CGPoint t = [g translationInView:nil];
    CGRect f = qkFloatWin.frame;
    f.origin.x += t.x; f.origin.y += t.y;
    qkFloatWin.frame = f;
    [g setTranslation:CGPointMake(0, 0) inView:nil];
}
- (void)refreshPanel {
    if (!qkPanelShown || !qkPanelText) return;
    static NSTimeInterval lastTs = 0; NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (now - lastTs < 1.5) return; lastTs = now;
    UIWindow *kw = nil;
    for (UIWindow *w in [UIApplication sharedApplication].windows) { if (w.isKeyWindow && w.windowLevel < 50) { kw = w; break; } }
    if (!kw) { for (UIWindow *w in [UIApplication sharedApplication].windows) { if (w.windowLevel < 50) { kw = w; break; } } }
    WKWebView *best = nil;
    if (kw) {
        for (WKWebView *wv in [qkWebViews allObjects]) {
            if (!wv.window || wv.hidden) continue;
            if (wv.window != kw) continue;
            CGPoint c = [wv convertPoint:CGPointMake(wv.bounds.size.width/2.0, wv.bounds.size.height/2.0) toView:kw];
            UIView *hit = [kw hitTest:c withEvent:nil];
            if (hit && [hit isDescendantOfView:wv]) { best = wv; break; }
        }
    }
    if (!best) { for (WKWebView *wv in [qkWebViews allObjects]) { if (wv.window && !wv.hidden && wv.window == kw) { best = wv; break; } } }
    if (!best) return;
    [best evaluateJavaScript:@"(window.__qkafUI?window.__qkafUI():'')" completionHandler:^(id r, NSError *e) {
        if ([r isKindOfClass:[NSString class]] && [(NSString *)r length] > 10 && ![r isEqualToString:qkLastPanelText]) {
            qkLastPanelText = [r copy];
            CGPoint off = qkPanelText.contentOffset;
            qkPanelText.text = r;
            if (off.y + qkPanelText.bounds.size.height < qkPanelText.contentSize.height) { qkPanelText.contentOffset = off; }
        }
    }];
}
@end

static void QKEnsureFloatWindow(void) {
    if (qkFloatWin) return;
    UIWindowScene *scene = nil;
    if (@available(iOS 13.0, *)) {
        for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
            if (![s isKindOfClass:[UIWindowScene class]]) continue;
            if (s.activationState == UISceneActivationStateForegroundActive) { scene = (UIWindowScene *)s; break; }
            if (!scene) scene = (UIWindowScene *)s;
        }
    }
    if (!scene) return;
    CGRect sb = scene.screen.bounds;
    CGFloat bw = 54.0;
    UIWindow *w = [[UIWindow alloc] initWithWindowScene:scene];
    w.frame = CGRectMake(sb.size.width - bw - 6, sb.size.height * 0.30, bw, bw + 32);
    w.windowLevel = UIWindowLevelAlert + 1;
    w.backgroundColor = [UIColor clearColor];
    UIViewController *vc = [UIViewController new];
    vc.view.backgroundColor = [UIColor clearColor];
    w.rootViewController = vc;

    UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
    btn.frame = CGRectMake(0, 0, bw, bw);
    btn.layer.cornerRadius = bw / 2.0;
    btn.layer.masksToBounds = YES;
    btn.titleLabel.font = [UIFont boldSystemFontOfSize:14];
    [btn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    [btn addTarget:[QKFloatCtl shared] action:@selector(onTap) forControlEvents:UIControlEventTouchUpInside];
    [btn addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:[QKFloatCtl shared] action:@selector(onPan:)]];
    [vc.view addSubview:btn];

    UIButton *lb = [UIButton buttonWithType:UIButtonTypeCustom];
    lb.frame = CGRectMake(4, bw + 2, bw - 8, 28);
    lb.layer.cornerRadius = 6;
    lb.layer.masksToBounds = YES;
    lb.backgroundColor = [UIColor colorWithWhite:0.1 alpha:0.85];
    lb.titleLabel.font = [UIFont systemFontOfSize:12];
    [lb setTitle:@"列表" forState:UIControlStateNormal];
    [lb setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    [lb addTarget:[QKFloatCtl shared] action:@selector(onList) forControlEvents:UIControlEventTouchUpInside];
    [vc.view addSubview:lb];
    w.hidden = NO;
    qkFloatWin = w;
    qkFloatBtn = btn;

    UIWindow *pw = [[UIWindow alloc] initWithWindowScene:scene];
    CGFloat pwW = MIN(310.0, sb.size.width - 12);
    CGFloat pwH = MIN(440.0, sb.size.height - 120);
    pw.frame = CGRectMake(sb.size.width - pwW - 6, 72, pwW, pwH);
    pw.windowLevel = UIWindowLevelAlert + 2;
    pw.backgroundColor = [UIColor clearColor];
    UIViewController *pvc = [UIViewController new];
    pw.rootViewController = pvc;
    UIView *pv = pvc.view;
    pv.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.92];
    pv.layer.cornerRadius = 10;
    pv.layer.masksToBounds = YES;

    UITextView *tv = [[UITextView alloc] initWithFrame:CGRectMake(6, 6, pwW - 12, pwH - 44)];
    tv.backgroundColor = [UIColor clearColor];
    tv.textColor = [UIColor whiteColor];
    tv.font = [UIFont systemFontOfSize:11];
    tv.editable = NO;
    tv.text = @"夸克农场 v2.0：进入芭芭农场页面后自动开始";
    [pv addSubview:tv];
    qkPanelText = tv;

    UIButton *rr = [UIButton buttonWithType:UIButtonTypeCustom];
    rr.frame = CGRectMake(8, pwH - 36, 76, 28);
    rr.layer.cornerRadius = 6; rr.layer.masksToBounds = YES;
    rr.backgroundColor = [UIColor colorWithRed:0.16 green:0.5 blue:0.9 alpha:0.95];
    rr.titleLabel.font = [UIFont systemFontOfSize:12];
    [rr setTitle:@"重跑" forState:UIControlStateNormal];
    [rr setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    [rr addTarget:[QKFloatCtl shared] action:@selector(onRerun) forControlEvents:UIControlEventTouchUpInside];
    [pv addSubview:rr];

    UIButton *cl = [UIButton buttonWithType:UIButtonTypeCustom];
    cl.frame = CGRectMake(pwW - 8 - 64, pwH - 36, 64, 28);
    cl.layer.cornerRadius = 6; cl.layer.masksToBounds = YES;
    cl.backgroundColor = [UIColor colorWithWhite:0.3 alpha:0.95];
    cl.titleLabel.font = [UIFont systemFontOfSize:12];
    [cl setTitle:@"收起" forState:UIControlStateNormal];
    [cl setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    [cl addTarget:[QKFloatCtl shared] action:@selector(onClose) forControlEvents:UIControlEventTouchUpInside];
    [pv addSubview:cl];

    pw.hidden = YES;
    qkPanelWin = pw;
    [[QKFloatCtl shared] refreshBtn];
    [UIApplication sharedApplication].idleTimerDisabled = qkafEnabled;
    QKLog(@"floating UI created");
}

#pragma mark - JS 注入

static NSString *QKInjectJS(void) {
    static NSString *js = nil; static dispatch_once_t once;
    dispatch_once(&once, ^{
        js = [@"" stringByAppendingString:
    @"(function(){\n"
    @"if(window.__qkafInstalled){return;}window.__qkafInstalled=1;\n"
    @"window.__qkafLog=[];\n"
    @"function P(s){try{window.__qkafLog.push(String(s));if(window.__qkafLog.length>400){window.__qkafLog.shift();}}catch(e){}}\n"
    @"(function(){try{\n"
    @"var of=window.fetch;\n"
    @"if(of&&!window.__qkafFetchHook){window.__qkafFetchHook=1;\n"
    @"function __qkLogUrl(u){try{return /farm-server|welfare|task_action|diamond|coral|rewards_center/.test(String(u||''));}catch(e){return false;}}\n"
    @"window.fetch=function(input,init){\n"
    @"var url='';try{url=(typeof input==='string')?input:((input&&input.url)||'');}catch(e){}\n"
    @"var body='';try{body=(init&&init.body)?String(init.body):'';}catch(e){}\n"
    @"var mine=window.__qkafMineFlag?1:0;window.__qkafMineFlag=0;\n"
    @"var p=of.apply(this,arguments);\n"
    @"try{if(!mine&&__qkLogUrl(url)){P('H5F '+String((init&&init.method)||'GET')+' '+url.replace(/^https?:\\/\\/[^\\/]+/,'').slice(0,620)+' body='+body.slice(0,520));p.then(function(r){try{r.clone().text().then(function(t){P('H5F_RESP '+String(t).slice(0,6000));try{if(window.__qkafRiskObs)window.__qkafRiskObs('net:'+url,String(t));}catch(e){}});}catch(e){}});}}catch(e){}\n"
    @"return p;};\n"
    @"}\n"
    @"var oOpen=XMLHttpRequest.prototype.open,oSend=XMLHttpRequest.prototype.send;\n"
    @"if(!window.__qkafXhrHook){window.__qkafXhrHook=1;\n"
    @"XMLHttpRequest.prototype.open=function(m,u){try{this.__qkafM=m;this.__qkafU=String(u||'');}catch(e){}return oOpen.apply(this,arguments);};\n"
    @"XMLHttpRequest.prototype.send=function(b){\n"
    @"try{if(__qkLogUrl(this.__qkafU)){var x=this;P('H5X '+String(this.__qkafM||'')+' '+String(this.__qkafU).replace(/^https?:\\/\\/[^\\/]+/,'').slice(0,620)+' body='+String(b||'').slice(0,520));x.addEventListener('load',function(){try{P('H5X_RESP '+String(x.responseText||'').slice(0,6000));try{if(window.__qkafRiskObs)window.__qkafRiskObs('net:'+x.__qkafU,String(x.responseText||''));}catch(e){}}catch(e){}});}}catch(e){}\n"
    @"return oSend.apply(this,arguments);};\n"
    @"}\n"
    @"}catch(e){}})();\n"
    @"var APP='quark_baba_farm_task';\n"
    @"var HOST='https://farm-server.quark.cn';\n"
    @"var SALT='sy5th908xb9bmgiz2ssy0cykzezkq1jf';\n"
    @"var FARM_URL='https://b.quark.cn/apps/quark_baba_farm/routes/index?uc_param_str=dnfrpfbivessbtbmnilauputogpintnwmtsvcppcprsnnnchmicckp';\n"
    @"var COIN_URL='https://b.quark.cn/apps/qk_rewards_center/routes/home?uc_param_str=dnfrpfbivesscpgimibtbmnijblauputogpintnwktprchmtkp&uc_biz_str=OPT%3ABACK_BTN_STYLE%400%7COPT%3ATOOLBAR_STYLE%400%7COPT%3AW_PAGE_REFRESH%400%7COPT%3ASAREA%400%7COPT%3AIMMERSIVE%401%7COPT%3ANIGHT_MODE_MASK%400%7COPT%3AW_ENTER_ANI%401%7COPT%3Aqk_long_clk%400';\n"
    @"var VER='v6.15';var A={busy:0,busyAt:0,phase:'boot',tick:0,left:-1,happy:-1,cost:-1,waterOk:0,waterTarget:2,waterThisRound:0,waterAll:0,cycle:0,lastGain:0,rounds:0,lastWork:0,claimEmpty:0,farmGain:0,waterFail:0,signOk:0,signFail:0,claimOk:0,claimFail:0,compOk:0,compFail:0,last:0,todo:[],claim:[],allTasks:[],uiTasks:[],uiMsg:'',tCur:0,cCur:0,kpsSrc:'',kpsLogged:0,diagDone:0,sigLogged:0,utVarLogged:-1,signVar:0,visitBusy:0,bootLogged:0};\n"
    @"A.adCnt={};A.adProg={};\n"
    @"A.coin={boot:0,done:0,step:0,last:0,start:0,busy:0,busyAt:0,tasks:[],ti:0,rep:{},api:null};\n"
    @"window.__qkafA=A;\n"
    @"try{A.signVar=parseInt(localStorage.getItem('qkaf_utvar')||'0',10)||0;}catch(e){A.signVar=0;}\n"
    @"function qkK(k){try{if(window.__qkacc&&k!=='qkaf_acc_cur'&&/^qk(af|coin)_/.test(String(k))){return k+'@'+window.__qkacc;}}catch(e){}return k;}\n"
    @"function lsGet(k,d){try{var v=localStorage.getItem(qkK(k));return v===null?d:v;}catch(e){return d;}}\n"
    @"function lsSet(k,v){try{localStorage.setItem(qkK(k),String(v));}catch(e){}}\n"
    @"function lsDel(k){try{localStorage.removeItem(qkK(k));}catch(e){}}\n"
    @"\n"
    @"var RISK_E_CODE=/SECURITY|RISK|OPERATE_LIMIT|LIMIT_EXCEEDED|ACCESS_DENIED|DENY|FORBID|BLOCK|ABNORMAL|UNUSUAL|VERIFY|CAPTCHA|AUTH|LOGIN|WATERING_TIMES_LIMIT|PROTECT/i;\n"
    @"var RISK_E_MSG=/操作存在异常|操作异常|账号异常|账户异常|存在异常|访问被拒绝|拒绝访问|代理|验证码|安全验证|身份验证|限制访问|禁止访问|操作过于频繁|过于频繁|操作频繁/;\n"
    @"var RISK_I_CODE=/IN_COOL|COOLING|TOO_FAST|TOO_MANY|BUSY|FREQ|RATE|LIMIT_COOLING/i;\n"
    @"var RISK_I_MSG=/请稍后再试|稍后再试|请稍后|稍候再试|稍微休息|冷却中|稍后再来|太快/;\n"
    @"var RISK_IGN_CODE=/^(NOT_BEGIN|ACT_END|TASK_NOT_FOUND|WateringTimeLimitError|ALREADY.*|REPEAT.*|COMPLETED|SIGN.*)$/i;\n"
    @"function riskState(){var o=null;try{o=JSON.parse(lsGet('qkaf_risk','{}')||'{}');}catch(e){}if(!o||typeof o!=='object'){o={};}var td=todayStr();if(o.d!==td){o.d=td;o.strike=0;o.first=0;o.log=[];}if(!o.cool||typeof o.cool!=='object'){o.cool={farm:0,coin:0,all:0};}if(!o.log){o.log=[];}return o;}\n"
    @"function riskSave(o){try{lsSet('qkaf_risk',JSON.stringify(o));}catch(e){}}\n"
    @"function riskScope(where){var w=String(where||'');if(/^farm|farm\\/|ucfarm/i.test(w)){return 'farm';}if(/coin|coral|uclite|walfare|welfare|c2|COINDOM/i.test(w)){return 'coin';}return 'all';}\n"
    @"function riskClassify(code,msg,unusual,httpStatus){code=String(code||'');msg=String(msg||'');if(unusual){return 'explicit';}if(code&&RISK_IGN_CODE.test(code)){return '';}if(RISK_E_CODE.test(code)||RISK_E_MSG.test(msg)||httpStatus===403||httpStatus===429){return 'explicit';}if(RISK_I_CODE.test(code)||RISK_I_MSG.test(msg)){return 'implicit';}return '';}\n"
    @"function riskCtx(){try{return 'comp='+(A.compOk||0)+' claim='+(A.claimOk||0)+' coinGain='+((A.coin&&A.coin.gain)||0)+' acc='+(window.__qkacc||'?');}catch(e){return '';}}\n"
    @"function riskHit(scope,where,code,msg,lvl){try{scope=scope||riskScope(where);var s=riskState();var now=Date.now();var key=String(scope)+'|'+String(where)+'|'+String(code);if(s._k===key&&now-(s._kt||0)<8000){return;}s._k=key;s._kt=now;s.strike=(s.strike||0)+1;if(!s.first){s.first=now;}var dur=0;if(lvl==='explicit'){if(s.strike>=3){dur=86400000;}else if(s.strike===2){dur=7200000;}}else{if(s.strike>=5){dur=7200000;}else if(s.strike>=4){dur=3600000;}else if(s.strike>=3){dur=1800000;}}var until=0;if(dur){until=now+dur;s.cool[scope]=Math.max(Number(s.cool[scope]||0),until);s.reason=lvl+' '+String(where).slice(0,24)+' '+String(code||'').slice(0,18);}var ts=new Date(now).toTimeString().slice(0,8);var rec={t:ts,lvl:lvl,scope:scope,where:String(where).slice(0,48),code:String(code||'').slice(0,24),msg:String(msg||'').replace(/\\s+/g,' ').slice(0,40),strike:s.strike,coolMin:Math.round(dur/60000),ctx:riskCtx()};s.log.push(rec);if(s.log.length>40){s.log.shift();}riskSave(s);P('RISK '+lvl+' strike='+s.strike+' scope='+scope+' at='+String(where).slice(0,56)+' code='+String(code||'')+' msg='+String(msg||'').slice(0,28)+(dur?(' -> COOL '+Math.round(dur/60000)+'min until '+new Date(until).toTimeString().slice(0,8)):' -> retry')+' ctx['+rec.ctx+']');var rk='qkaf_rlog_'+todayStr();var ll=lsGet(rk,'');lsSet(rk,(ll?ll+'\\n':'')+ts+'|'+lvl+'|'+scope+'|'+rec.where+'|'+rec.code+'|'+rec.msg+'|strike'+s.strike+'|'+(dur?('cool'+rec.coolMin+'m'):'retry')+'|'+rec.ctx);}catch(e){}}\n"
    @"function riskCheck(scope,where,code,msg,unusual,httpStatus){try{var lvl=riskClassify(code,msg,unusual,httpStatus);if(lvl){riskHit(scope,where,code,msg,lvl);}return lvl;}catch(e){return '';}}\n"
    @"window.__qkafRiskObs=function(where,text){try{if(!text){return;}var s=String(text);if(s.length>40000){s=s.slice(0,40000);}var un=s.indexOf('\"accountUnusual\":true')>=0;if(s.indexOf('\"success\":false')<0&&!un){return;}var mc=/\"code\"\\s*:\\s*\"([^\"]+)\"/.exec(s);var mm=/\"msg\"\\s*:\\s*\"([^\"]*)\"/.exec(s);var code=mc?mc[1]:'';var msg=mm?mm[1]:'';riskCheck(riskScope(where),String(where).slice(0,60),code,msg,un);}catch(e){}};\n"
    @"function riskCoolLeft(scope){try{var s=riskState();var now=Date.now();var u=Math.max(Number(s.cool.all||0),Number(s.cool[scope]||0));return Math.max(0,u-now);}catch(e){return 0;}}\n"
    @"function riskUI(){try{var s=riskState();var tot=Math.max(riskCoolLeft('farm'),riskCoolLeft('coin'));if(tot>0){return '冷却中 剩'+fmtDur(tot)+' ['+String(s.reason||'').slice(0,22)+']';}return '正常(今日strike='+(s.strike||0)+')';}catch(e){return '?';}}\n"
    @"function fmtDur(ms){var x=Math.max(0,Math.round(ms/1000));var m=Math.floor(x/60),q=x%60;return (m?m+'分':'')+q+'秒';}\n"
    @"function qkAccInit(k){try{k=k||_kps||qget('kps_wg')||qget('kps')||'';if(!k){try{var gs=window.appState&&window.appState.global_state;var ui=gs&&gs.user_info;if(ui&&ui.kps_wg){k=ui.kps_wg;}}catch(e){}}if(!k){return;}var h=0;for(var i=0;i<k.length;i++){h=(h*31+k.charCodeAt(i))>>>0;}var acc=('00000000'+h.toString(16)).slice(-8)+'_'+k.length;var cur=localStorage.getItem('qkaf_acc_cur');if(cur===acc){window.__qkacc=acc;return;}var del=[];for(var j=0;j<localStorage.length;j++){var kk=localStorage.key(j);if(/^qk(af|coin)_/.test(String(kk))&&kk!=='qkaf_acc_cur'){del.push(kk);}}for(var m=0;m<del.length;m++){try{localStorage.removeItem(del[m]);}catch(e){}}window.__qkacc=acc;localStorage.setItem('qkaf_acc_cur',acc);if(cur&&cur!==acc){A.phase='boot';A.doneLogged=0;A.jumpAt=0;A.c2N=0;P('ACCOUNT switched '+cur+' -> '+acc+' reset '+del.length+' records');}else{P('ACCOUNT init '+acc);}}catch(e){}}\n"
    @"function todayStr(){var d=new Date();return d.getFullYear()+'-'+(d.getMonth()+1)+'-'+d.getDate();}\n"
    @"function isFarm(){try{var h=location.href||'';try{h=decodeURIComponent(h);}catch(e2){}if(h.indexOf('quark_baba_farm')>=0||h.indexOf('ucfarm')>=0||h.indexOf('Jk2h5O9PP')>=0||h.indexOf('farm-server.quark.cn')>=0||/baba[_\\\\-]?farm/i.test(h)){return true;}return false;}catch(e){return false;}}\n"
    @"function srch(){try{var h=location.href||'';var i=h.indexOf('?');if(i<0){return '';}var s=h.slice(i);var j=s.indexOf('#');if(j>=0){s=s.slice(0,j);}return s;}catch(e){return '';}}\n"
    @"function qget(k){try{var q=new URLSearchParams(srch());return q.get(k)||'';}catch(e){return '';}}\n"
    @"function uuid(){try{if(window.crypto&&window.crypto.randomUUID){return window.crypto.randomUUID();}}catch(e){}return 'xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx'.replace(/[xy]/g,function(c){var r=Math.random()*16|0;var v=c==='x'?r:(r&0x3|0x8);return v.toString(16);});}\n"
    @"var _kps='';\n"
    @"function getKps(){try{if(_kps){return _kps;}var k=qget('kps_wg')||qget('kps');if(k){_kps=k;A.kpsSrc='url';return k;}\n"
    @"try{var gs=window.appState&&window.appState.global_state;var ui=gs&&gs.user_info;if(ui&&ui.kps_wg){_kps=ui.kps_wg;A.kpsSrc='appState';return _kps;}}catch(e){}try{qkAccInit(_kps);}catch(e){}\n"
    @"return '';}catch(e){return '';}}\n"
    @"function norm(x){if(typeof x==='string'){try{return JSON.parse(x);}catch(e){}}return x;}\n"
    @"function inv(name,params){return new Promise(function(resolve,reject){\n"
    @"if(!window.ucapi||typeof window.ucapi.invoke!=='function'){reject('NO_UCAPI');return;}\n"
    @"var done=false;var o={};try{for(var k in (params||{})){if(Object.prototype.hasOwnProperty.call(params,k)){o[k]=params[k];}}}catch(e){}\n"
    @"o.success=function(r){if(!done){done=true;resolve(r);}};\n"
    @"o.fail=function(e){if(!done){done=true;reject(e);}};\n"
    @"setTimeout(function(){if(!done){done=true;reject('UCAPI_TIMEOUT');}},8000);\n"
    @"var ret;try{ret=window.ucapi.invoke(name,o);}catch(e){if(!done){done=true;reject(e);}return;}\n"
    @"if(ret&&typeof ret.then==='function'){ret.then(function(r){if(!done){done=true;resolve(r);}},function(e){if(!done){done=true;reject(e);}});}\n"
    @"else if(ret!==undefined&&ret!==null){if(!done){done=true;resolve(ret);}}\n"
    @"});}\n"
    @"var _ui=null,_uiPending=0;\n"
    @"function fetchUserInfo(){\n"
    @"if(_ui){return Promise.resolve(_ui);}\n"
    @"if(!window.ucapi){return Promise.resolve(null);}\n"
    @"if(_uiPending){return _uiPending;}\n"
    @"_uiPending=inv('account.getUserInfo',{vCode:+new Date()}).then(function(r){var o=norm(r);if(o&&(o.kps_wg||o.loginStatus!==undefined)){_ui=o;if(o.kps_wg){_kps=o.kps_wg;qkAccInit(_kps);}}return _ui;}).catch(function(e){P('GETUSERINFO_ERR '+String(e).slice(0,80));return null;});\n"
    @"return _uiPending;\n"
    @"}\n"
    @"var utCache={};\n"
    @"function getUtFor(idx){\n"
    @"if(utCache[idx]!==undefined){return Promise.resolve(utCache[idx]);}\n"
    @"var pr;\n"
    @"if(idx===0){pr=inv('biz.ucparams',{params:'ut',isHttps:false});}\n"
    @"else if(idx===1){pr=inv('biz.ucparams',{params:'ut'});}\n"
    @"else if(idx===2){pr=inv('biz.ucparams',{params:'ut',isHttps:true});}\n"
    @"else{pr=inv('biz.ucparams',{params:'ut',isHttps:false});}\n"
    @"return pr.then(function(r){var o=norm(r);var raw=(o&&o.ut)||'';var u;\n"
    @"if(idx===3){u=raw;}else{try{u=decodeURIComponent(raw);}catch(e){u=raw;}}\n"
    @"utCache[idx]=u;\n"
    @"if(!A.utRawLogged){A.utRawLogged=1;P('UTRAW '+JSON.stringify(o).slice(0,320));}\n"
    @"if(A.utVarLogged!==idx){A.utVarLogged=idx;P('UT v'+idx+' rawLen='+raw.length+' len='+String(u).length+' head='+String(u).slice(0,6)+' keys='+(o&&typeof o==='object'?Object.keys(o).join(','):typeof o));}\n"
    @"return u;\n"
    @"}).catch(function(e){P('UT_ERR v'+idx+' '+String(e).slice(0,60));utCache[idx]='';return '';});\n"
    @"}\n"
    @"function signText(text){return inv('spam.sign',{text:text,salt:SALT}).then(function(r){var o=norm(r);var s=(o&&o.output_text)||'';if(!A.sigLogged){A.sigLogged=1;P('SIGN1 textLen='+text.length+' outLen='+s.length+' outHead='+String(s).slice(0,10)+' keys='+(o&&typeof o==='object'?Object.keys(o).join(','):typeof o));}if(s){A.signOk++;}else{A.signFail++;}return s;}).catch(function(e){P('SIGN_ERR '+String(e).slice(0,80));return '';});}\n"
    @"function qs(extra){var arr=['__t='+Date.now(),'appId='+APP,'kps='+encodeURIComponent(getKps()),'requestId='+uuid(),'fve=2.12.1'];\n"
    @"try{var q=new URLSearchParams(srch());var ks=['uc_param_str','ds','dn','fr','pf','bi','ve','ss','bt','bm','ni','la','up','ut','og','pi','nt','nw','pr','mt','pc','sv','ch'];\n"
    @"for(var i=0;i<ks.length;i++){var v=q.get(ks[i]);if(v){arr.push(ks[i]+'='+encodeURIComponent(v));}}}catch(e){}\n"
    @"if(extra){for(var k in extra){if(Object.prototype.hasOwnProperty.call(extra,k)&&extra[k]!==undefined&&extra[k]!==null){arr.push(k+'='+encodeURIComponent(extra[k]));}}}\n"
    @"return arr.join('&');}\n"
    @"function req(method,path,body,extra){try{if(body&&method==='POST'){A.postCnt=(A.postCnt||0)+1;if(A.postCnt<=4||(body.sign&&A.postCnt%15===0)){P('MYBODY '+path+' '+JSON.stringify(body).slice(0,420));}}}catch(e){}var opt={method:method,credentials:'include',headers:{'Content-Type':'application/json','Accept':'*/*'}};if(body!==null&&typeof body!=='undefined'){opt.body=JSON.stringify(body);}\n"
    @"var url=HOST+path+'?'+qs(extra);\n"
    @"try{window.__qkafMineFlag=1;setTimeout(function(){try{window.__qkafMineFlag=0;}catch(e){}},60);}catch(e){}\n"
    @"return fetch(url,opt).then(function(r){return r.text().then(function(t){var j=null;try{j=JSON.parse(t);}catch(e){}return {status:r.status,json:j,raw:t};});}).catch(function(e){return {status:0,json:null,raw:String(e)};});}\n"
    @"function short(r){if(!r){return 'null';}var j=r.json;if(j){return 'st='+r.status+' ok='+j.success+' code='+(j.code||'')+' msg='+((j.msg||'')+'').slice(0,60);}return 'st='+r.status+' '+String(r.raw||'').slice(0,100);}\n"
    @"function setClaimable(t){for(var i=0;i<A.claim.length;i++){if(A.claim[i].id===t.id){return;}}A.claim.push(t);}\n"
    @"function nextPhase(np){A.phase=np;A.last=0;P('PHASE -> '+np);}\n"
    @"function nameBack(){try{var nm=window.name||'';if(nm.indexOf('__qkaf|')!==0){return null;}var pp=nm.split('|');var ts=parseInt(pp[1],10)||0;var u=pp.slice(2).join('|');if(!ts){return null;}if(Date.now()>=ts){window.name='';return {due:true,ts:ts,url:u};}return {due:false,ts:ts,url:u};}catch(e){return null;}}\n"
    @"function hasNameBack(){var nb=nameBack();return !!(nb&&nb.ts>0);}\n"
    @"function checkBack(){try{\n"
    @"var nb=nameBack();\n"
    @"if(nb&&nb.ts>0){if(nb.due){P('VISIT back(win) -> farm');location.href=nb.url||FARM_URL;return true;}return true;}\n"
    @"var ba=parseInt(lsGet('qkaf_back_at','0'),10);\n"
    @"if(ba>0){if(Date.now()>=ba){var bu=lsGet('qkaf_back_url','');lsDel('qkaf_back_at');lsDel('qkaf_back_url');P('VISIT back -> farm');if(bu){location.href=bu;}else{history.back();}}return true;}\n"
    @"}catch(e){}return false;}\n"
    @"var _inst=String(Math.random()).slice(2,8)+'-'+Date.now();\n"
    @"function lockOk(){try{var v=lsGet('qkaf_lock','');var pp=String(v).split('|');var id=pp[0],ts=parseInt(pp[1],10)||0;if(!id||id===_inst||Date.now()-ts>6000){lsSet('qkaf_lock',_inst+'|'+Date.now());return true;}return false;}catch(e){return true;}}\n"
    @"var _wpReq=null;\n"
    @"function getWp(){if(_wpReq){return _wpReq;}try{var arr=null;for(var k in window){if(k.indexOf('webpackChunk')===0){arr=window[k];break;}}if(arr&&arr.push){try{arr.push([['__qkafwp'],{},function(r){window.__qkafWpReq=r;}]);}catch(e){}if(window.__qkafWpReq){_wpReq=window.__qkafWpReq;P('WP ok');return _wpReq;}}}catch(e){P('WP err '+String(e).slice(0,60));}return null;}\n"
    @"function h5mod(id){try{var r=getWp();if(!r){return null;}return r(id);}catch(e){P('H5MOD '+id+' err '+String(e).slice(0,60));return null;}}\n"
    @"function h5ut(uc){return Promise.resolve(uc.Ve({params:'ut'})).then(function(d){var u='';try{u=decodeURIComponent((d&&d.ut)||'');}catch(e){u=(d&&d.ut)||'';}return u;});}\n"
    @"function h5Signin(){\n"
    @"var uc=h5mod(7417),sg=h5mod(7547),http=h5mod(5228);\n"
    @"if(!uc||!sg||!http){P('H5SIGNIN no modules');return Promise.resolve(null);}\n"
    @"return h5ut(uc).then(function(ut){var kps=getKps(),rid=uuid();var pp={appId:APP,kps:kps,ut:ut,requestId:rid};\n"
    @"return Promise.resolve(sg.A('kps,ut,appId,requestId',pp)).then(function(sign){\n"
    @"P('H5SIGNIN signLen='+String(sign||'').length+' utLen='+ut.length);\n"
    @"if(!sign){return null;}\n"
    @"var body={kps:kps,appId:APP,requestId:rid,sign:sign};\n"
    @"return Promise.resolve(http.A.post(HOST+'/task/triggerSignIn',JSON.stringify(body),{headers:{'Content-Type':'application/json'}})).then(function(j){return {ok:true,j:j};},function(e){return {ok:false,code:(e&&e.code)||'ERR',j:e};});\n"
    @"});}).catch(function(e){P('H5SIGNIN_ERR '+String((e&&e.message)||e).slice(0,80));return null;});\n"
    @"}\n"
    @"function h5Trig(t,type){\n"
    @"var uc=h5mod(7417),sg=h5mod(7547),http=h5mod(5228);\n"
    @"if(!uc||!sg||!http){return Promise.resolve(null);}\n"
    @"return h5ut(uc).then(function(ut){var kps=getKps(),rid=uuid();\n"
    @"var fields='kps,ut,appId,taskId,type,requestId';var vv={kps:kps,ut:ut,appId:APP,taskId:t.id,type:type,requestId:rid};\n"
    @"return Promise.resolve(sg.A(fields,vv)).then(function(sign){\n"
    @"if(!sign){return null;}\n"
    @"var body={kps:kps,appId:APP,taskId:t.id,type:type,requestId:rid,salt:SALT,sign:sign};\n"
    @"return Promise.resolve(http.A.post(HOST+'/task/triggerTask',JSON.stringify(body),{headers:{'Content-Type':'application/json'}})).then(function(j){return {ok:true,code:'',j:j};},function(e){return {ok:false,code:(e&&e.code)||'ERR',j:e};});\n"
    @"});}).catch(function(e){P('H5TRIG_ERR '+String((e&&e.message)||e).slice(0,80));return null;});\n"
    @"}\n"
    @"function isCoin(){try{var h=location.href||'';return h.indexOf('qk_rewards_center')>=0||h.indexOf('iCPmif9IC')>=0||h.indexOf('quark_welfare_center')>=0;}catch(e){return false;}}\n"
    @"function coinScanTasks(root,out,seen){try{if(!root||typeof root!=='object'){return;}if(Object.prototype.toString.call(root)==='[object Array]'){for(var i=0;i<root.length;i++){coinScanTasks(root[i],out,seen);}return;}if(root.id!==undefined&&root.event&&root.name&&('state' in root)){var k=String(root.id);if(!seen[k]){seen[k]=1;out.push(root);}return;}for(var kk in root){try{coinScanTasks(root[kk],out,seen);}catch(e){}}}catch(e){}}\n"
    @"function coinApi(){var r=getWp();if(!r){return null;}try{var t=r(1623);if(t&&typeof t.createTaskApi==='function'){return t.createTaskApi();}}catch(e){P('COIN api err '+String(e).slice(0,60));}return null;}\n"
    @"function coinCash(){try{if(lsGet('qkaf_cv_day','')===todayStr()){return;}lsSet('qkaf_cv_day',todayStr());var r=getWp();if(!r){P('CASH no wp');return;}var reqNo='qkaf-'+Date.now()+'-'+Math.floor(Math.random()*1e6);var run=function(){try{var m=r(261);if(m&&typeof m.LS==='function'){P('CASH convert start reqNo='+reqNo);Promise.resolve(m.LS({reqNo:reqNo})).then(function(x){P('CASH convert OK '+JSON.stringify(x||{}).slice(0,300));},function(e){P('CASH convert ERR '+String((e&&e.message)||JSON.stringify(e||{})).slice(0,200));});}else{P('CASH no LS');}}catch(e){P('CASH err '+String(e).slice(0,120));}};try{if(typeof r.e==='function'){Promise.resolve(r.e(520)).then(run,function(e){P('CASH chunk err '+String(e).slice(0,100));});}else{run();}}catch(e){P('CASH load err '+String(e).slice(0,100));}}catch(e){}} function clickSigninRow(){try{\n"
    @"var out=[];var els=document.querySelectorAll('div,span,p,a,button');\n"
    @"for(var i=0;i<els.length&&i<4000;i++){var el=els[i];if(el.children&&el.children.length>0){continue;}var t=String(el.innerText||el.textContent||'').replace(/\\s+/g,'');if(!t||t.length>14||t.indexOf('签到')<0){continue;}if(/携程|移动|淘宝|点评|菜鸟|已签到|连续签到|签到有礼|签到配置/.test(t)){continue;}out.push(t+'['+el.tagName+']');\n"
    @"var node=el;var hit=null;\n"
    @"for(var up=0;up<6&&node;up++){node=node.parentElement;if(!node){break;}var bs=node.querySelectorAll('button,a,span,div');for(var j=0;j<bs.length;j++){var b=bs[j];if(b===el){continue;}if(b.children&&b.children.length>1){continue;}var bt=String(b.innerText||b.textContent||'').replace(/\\s+/g,'');if(/^(去完成|去签到|立即签到|立即完成|去领取|签到|点击签到)$/.test(bt)){hit=b;break;}}if(hit){break;}}\n"
    @"if(hit){var ht=String(hit.innerText||'').replace(/\\s+/g,'');P('SIGNROW text=\"'+t+'\" btn=\"'+ht+'\"/'+hit.tagName);if(/明日|已签到|已领取/.test(t)){return '';}try{hit.click();}catch(e2){}setTimeout(function(){try{var c2=clickByText(['立即领取','立即签到','确认','好的','知道了','开心收下'],['签到有礼','邀请']);if(c2){P('SIGNROW modal click ['+c2+']');}var still=false;var e2s=document.querySelectorAll('div,span,p,a,button');for(var q=0;q<e2s.length&&q<4000;q++){var z=e2s[q];if(z.children&&z.children.length>0){continue;}var zt=String(z.innerText||z.textContent||'').replace(/\\s+/g,'');if(zt.indexOf('完成今日签到')>=0){var pp=z.parentElement;for(var u=0;u<5&&pp;u++){var bt2=pp.querySelector('button,a');if(bt2&&/去完成|去签到/.test(String(bt2.innerText||''))){still=true;break;}pp=pp.parentElement;}break;}}P('SIGNROW after 3.5s stillTodo='+still);}catch(e3){}},3500);return ht;}\n"
    @"}\n"
    @"P('COIN signinCand2 n='+out.length+' :: '+out.slice(0,15).join(' | '));\n"
    @"var ct=clickByText(['完成今日签到','立即签到','去签到','每日签到','签到'],['携程','移动','淘宝','点评','菜鸟','已签到','连续签到','签到有礼','签到配置']);if(ct){P('SIGNROW fallback text=\"'+ct+'\"');return ct;}\n"
    @"}catch(e){P('clickSigninRow err '+String(e).slice(0,80));}return '';}\n"
    @"function autoWithdraw(){try{\n"
    @"if(lsGet('qkcoin_wd_day','')===todayStr()){return;}\n"
    @"if(riskCoolLeft('coin')>0){P('WITHDRAW skip: risk cooling');return;}\n"
    @"var lwt=Number(lsGet('qkcoin_wd_at','0'))||0;if(lwt&&Date.now()-lwt<600000){P('WITHDRAW gap hold '+Math.round((Date.now()-lwt)/1000)+'s');return;}\n"
    @"var exactRe=/^(立即提现|全部提现|立即兑换|去提现|提现|立即兑换现金|兑换|确认提现|确认兑换|提现到支付宝|提现到微信|确认|确定|立即领取|开心收下)$/;\n"
    @"var wdOk=function(tag){lsSet('qkcoin_wd_day',todayStr());lsSet('qkcoin_wd_at',String(Date.now()));P('WITHDRAW STEP '+tag);};\n"
    @"var wdFail=function(why){lsSet('qkcoin_wd_at',String(Date.now()));P('WITHDRAW FAIL '+why+' (will retry after 10min)');};\n"
    @"function findExact(){var els=document.querySelectorAll('button,a,div,span,p,[class*=btn],[class*=Btn]');var out=[];for(var i=0;i<els.length&&i<4000;i++){var el=els[i];if(el.children&&el.children.length>1){continue;}var t=String(el.innerText||el.textContent||'').replace(/\\s+/g,'');if(!t||t.length>10){continue;}if(!exactRe.test(t)){continue;}out.push([t,el]);}return out;}\n"
    @"function clickEntryCash(){var els=document.querySelectorAll('button,a,div,span,p');for(var i=0;i<els.length&&i<4000;i++){var el=els[i];if(el.children&&el.children.length>1){continue;}var t=String(el.innerText||el.textContent||'').replace(/\\s+/g,'');if(/我的现金/.test(t)&&t.length<=14){P('WITHDRAW click entry \"'+t+'\"');try{el.click();}catch(e){}return true;}}return false;}\n"
    @"var step=0;\n"
    @"function probe(){\n"
    @" try{\n"
    @"  step++;\n"
    @"  var list=findExact();\n"
    @"  var names=list.map(function(x){return x[0];});\n"
    @"  P('WITHDRAW probe#'+step+' exact='+names.slice(0,8).join('|'));\n"
    @"  if(!list.length){\n"
    @"    if(step<=2&&clickEntryCash()){setTimeout(probe,2600);return;}\n"
    @"    if(step===1){try{P('WITHDRAW page text='+String(document.body.innerText||'').replace(/\\s+/g,' ').slice(0,200));}catch(e){}}\n"
    @"    wdFail('no button step='+step);return;\n"
    @"  }\n"
    @"  var pick=0;for(var q=0;q<list.length;q++){if(/^(立即提现|全部提现|去提现|提现|立即兑换|兑换)$/.test(list[q][0])){pick=q;break;}}\n"
    @"  var txt=list[pick][0],el=list[pick][1];\n"
    @"  P('WITHDRAW click \"'+txt+'\"');\n"
    @"  try{el.click();}catch(e){}\n"
    @"  var stepped=0;\n"
    @"  var after=function(){\n"
    @"    try{\n"
    @"      var l2=findExact();var n2=l2.map(function(x){return x[0];});\n"
    @"      if(l2.length&&stepped<2){\n"
    @"        var hit2=null;for(var z=0;z<l2.length;z++){if(/^(确认提现|确认兑换|提现到支付宝|提现到微信|确认|确定|立即提现|立即兑换|全部提现|去提现|立即领取|开心收下)$/.test(l2[z][0])){hit2=l2[z];break;}}\n"
    @"        if(hit2){P('WITHDRAW confirm \"'+hit2[0]+'\"');try{hit2[1].click();}catch(e){}stepped++;wdOk('confirm '+hit2[0]);setTimeout(after,2600);return;}\n"
    @"      }\n"
    @"      if(stepped>0){try{P('WITHDRAW text after='+String(document.body.innerText||'').replace(/\\s+/g,' ').slice(0,180));}catch(e){}return;}\n"
    @"      try{P('WITHDRAW no confirm text='+String(document.body.innerText||'').replace(/\\s+/g,' ').slice(0,200));}catch(e){}\n"
    @"      wdFail('no confirm after \"'+txt+'\"');\n"
    @"    }catch(e){wdFail('after err');}\n"
    @"  };\n"
    @"  setTimeout(after,2400);\n"
    @" }catch(e){wdFail('probe err '+String(e).slice(0,60));}\n"
    @"}\n"
    @"setTimeout(probe,300);\n"
    @"}catch(e){P('WITHDRAW err '+String(e).slice(0,80));}}\n"
    @"\n"
    @"function markNoReward(id){try{var nr=lsGet('qkcoin_noreward','');var a=nr?nr.split(','):[];if(a.indexOf(String(id))<0){a.push(String(id));lsSet('qkcoin_noreward',a.join(','));P('COIN noreward blacklist +'+id+' total='+a.length);}}catch(e){}}\n"
    @"function doCoin(){\n"
    @"var C=A.coin;\n"
    @"if(riskCoolLeft('coin')>0){if(!A.riskCoolLog||Date.now()-A.riskCoolLog>30000){A.riskCoolLog=Date.now();P('RISK coin cooling left '+Math.round(riskCoolLeft('coin')/60000)+'min -> skip coin');}A.uiMsg='风控冷却';return;}\n"
    @"if(!C.boot){C.boot=1;C.start=Date.now();C.tasks=[];C.ti=0;C.rep={};P('COIN BOOT url='+String(location.href||'').slice(0,120)+' title='+String((typeof document!=='undefined'&&document.title)||'').slice(0,24));}\n"
    @"if(C.done){return;}\n"
    @"if(Date.now()-C.start<6000){return;}\n"
    @"if(C.busy){if(Date.now()-C.busyAt>45000){C.busy=0;P('COIN watchdog reset');}else{return;}}\n"
    @"var wait=Date.now()-(C.last||0);\n"
    @"if(wait<(C.step?2600:0)){return;}\n"
    @"C.last=Date.now();\n"
    @"if(!C.api){C.api=coinApi();if(!C.api){P('COIN no createTaskApi');return;}\n"
    @"try{var svcM=h5mod(2832);var sv=svcM&&(svcM.default||svcM);var svc=sv&&sv.service;if(svc){var sc={};for(var kk in svc){if(typeof svc[kk]!=='object'){sc[kk]=svc[kk];}}P('COIN svc '+JSON.stringify(sc).slice(0,700));}}catch(e){}}\n"
    @"if(C.step===0){if(!C.qdSign){C.qdSign=1;try{var done0=clickSigninRow();if(done0){P('COIN click signin row btn \"'+done0+'\"');C.last=Date.now();return;}}catch(e0){P('signinRow err '+String(e0).slice(0,60));}}\n"
    @"C.busy=1;C.busyAt=Date.now();\n"
    @"Promise.resolve(C.api.fetchTaskModule()).then(function(tm){C.busy=0;C.step=1;var arr=[];coinScanTasks(tm,arr,{});\n"
    @"P('COIN TMOD '+JSON.stringify(tm).slice(0,2600));\n"
    @"P('COIN tasks n='+arr.length+' :: '+arr.map(function(t){return t.id+':'+String(t.name||'').slice(0,10)+':s'+t.state+':'+(t.target||0)+':'+(t.taskType||'');}).slice(0,40).join(' | '));\n"
    @"var dl={};try{if(lsGet('qkcoin_dead_day','')===todayStr()){var da=lsGet('qkcoin_dead_ids','');if(da){da.split(',').forEach(function(v){if(v){dl[v]=1;}});}}}catch(e){}try{var nra=lsGet('qkcoin_noreward','');if(nra){nra.split(',').forEach(function(v){if(v){dl[v]=1;}});}}catch(enr){}dl['1787982']=0;\n"
    @"var HD={};\n"
    @"arr=arr.filter(function(t){if(HD[String(t.id)]||dl[String(t.id)]||String(t.id)==='4801959'){return false;}if(t.event==='quark_click_event'&&/小游戏/.test(String(t.name||''))&&t.dayTimes&&(t.dayTimes.target||0)>30){return false;}var nm=String(t.name||'');var dtg=(t.dayTimes&&t.dayTimes.target)||0;if(/砸蛋|金蛋/.test(nm)&&(dtg>10||(t.target||1)>10)){return false;}if(t.event==='quark_link_event'){return false;}if(/砸蛋|金蛋/.test(nm)&&/小游戏/.test(nm)){return false;}if(/券包|滴滴|抽奖|下单|拼团|邀好友|宝箱|搜索|浏览任务|听书|看直播/.test(nm)){return false;}var vd=(t.event==='quark_motivational_video'&&t.dayTimes&&(t.dayTimes.target||0)>0&&(t.dayTimes.progress||0)<t.dayTimes.target);if(t.state!==0&&t.state!==1&&!vd){return false;}return true;});arr.sort(function(x,y){var sx=x.state===1?0:1,sy=y.state===1?0:1;if(sx!==sy){return sx-sy;}var px=/金币|现金|提现|签到/.test(String(x.name||''))?0:1,py=/金币|现金|提现|签到/.test(String(y.name||''))?0:1;return px-py;});C.tasks=arr;C.ti=0;P('COIN queue n='+arr.length+' :: '+arr.slice(0,20).map(function(t){return t.id+':'+String(t.name||'').slice(0,12)+':s'+t.state+':'+(t.target||0)+':'+(t.taskType||'');}).join(' | '));},function(e){C.busy=0;C.step=1;try{riskCheck('coin','coin/fetchTaskModule',(e&&e.code)||'',(e&&e.message)||'');}catch(e8){}P('COIN fetchTaskModule ERR '+String((e&&e.message)||e||JSON.stringify(e)).slice(0,200));});\n"
    @"return;}\n"
    @"if(C.step!==1){return;}if(C.cool&&Date.now()<C.cool){return;}\n"
    @"if(C.ti>=C.tasks.length){C.done=1;C.msg='DONE 本轮结束';P('COIN tasks exhausted n='+C.tasks.length+' gain='+(C.gain||0));P('COIN DONE gain='+(C.gain||0)+' budget='+(C.budget||0));coinCash();autoWithdraw();return;}\n"
    @"var t=C.tasks[C.ti];\n"
    @"if(C.dead&&C.dead[t.id]){C.ti++;return;}\n"
    @"if(t.state===2||t.state===3){var vd2=(t.event==='quark_motivational_video'&&t.dayTimes&&(t.dayTimes.target||0)>0&&(t.dayTimes.progress||0)<t.dayTimes.target);if(!vd2){C.ti++;return;}}if(/砸蛋|金蛋/.test(String(t.name||''))&&(C.rep[t.id]||0)>=1){P('COIN skip egg done id='+t.id);C.ti++;return;}\n"
    @"if(t.event==='store'){C.ti++;return;}\n"
    @"if((C.budget||0)>=80){C.done=1;P('COIN budget reached gain='+(C.gain||0));coinCash();autoWithdraw();return;}\n"
    @"if(t.taskType&&t.taskType!=='everydayTimes'&&t.taskType!=='everyday'&&t.taskType!=='newUser'&&t.taskType!=='period'&&t.state!==1){P('COIN skip id='+t.id+' type='+t.taskType+' s='+t.state);C.ti++;return;}\n"
    @"C.awarded=C.awarded||{};\n"
    @"var payload={taskId:t.id,phase:'complete',target:t.target||1,entry:t.entry||''};if(t.publishId){payload.publishId=t.publishId;}if(String(t.id)==='1786461'){payload.entry='common';payload.publishId=11318;}if(t.awardType){payload.awardType=t.awardType;}\n"
    @"if(t.state===1){if(C.awarded[t.id]){C.ti++;return;}C.awarded[t.id]=1;payload.phase='award';C.awardMode=1;}else{var cap=/金币/.test(String(t.name||''))?16:10;if((C.rep[t.id]||0)>=cap){P('COIN rep cap id='+t.id);C.ti++;return;}C.awardMode=0;}\n"
    @"C.rep[t.id]=(C.rep[t.id]||0)+1;C.budget=(C.budget||0)+1;C.busy=1;C.busyAt=Date.now();\n"
    @"Promise.resolve(C.api.trigger(payload,{})).then(function(res){C.busy=0;C.coolN=0;\n"
    @"var st=res&&res.state!==undefined?res.state:(res&&res.task?res.task.state:'?');\n"
    @"var tk=res&&res.task||{};var pr=tk.prizes||(res&&res.prizes)||[];\n"
    @"if(pr&&pr.length){try{for(var z=0;z<pr.length;z++){if(pr[z]&&pr[z].win){C.gain=(C.gain||0)+(pr[z].amount||0);}}}catch(e){}}\n"
    @"C.msg=payload.phase+' ok '+String(t.name||'').slice(0,12)+' state='+st;P('COIN TRIG '+payload.phase+' ok id='+t.id+' '+String(t.name||'').slice(0,12)+' -> state='+st+(tk.dayTimes?' day='+tk.dayTimes.progress+'/'+tk.dayTimes.target:'')+' prizes='+JSON.stringify(pr||[]).slice(0,120)+' raw='+JSON.stringify(res||{}).slice(0,220));\n"
    @"if(C.awardMode){C.awardMode=0;var rc=C.rep[t.id]||0;var paid=false;try{for(var pz2=0;pz2<(pr||[]).length;pz2++){var pzz=pr[pz2];if(pzz&&pzz.win&&(pzz.amount||0)>0&&(pzz.rewardType==='currency'||/coin/i.test(String(pzz.mark||''))))paid=true;}}catch(e3){}if(!paid&&(!pr||pr.length===0)&&!(tk.dayTimes&&tk.dayTimes.progress<tk.dayTimes.target)){C.dead=C.dead||{};C.dead[t.id]=1;try{lsSet('qkcoin_dead_day',todayStr());lsSet('qkcoin_dead_ids',Object.keys(C.dead).join(','));}catch(e4){}markNoReward(t.id);P('COIN dead id='+t.id+' 空奖励不再做(永久跳过)');C.ti++;}else if(tk.dayTimes&&tk.dayTimes.target>=2&&tk.dayTimes.target<=30&&tk.dayTimes.progress<tk.dayTimes.target&&rc<(/金币/.test(String(t.name||''))?16:10)){C.rep[t.id]=rc+1;t.state=0;if(C.awarded){C.awarded[t.id]=0;}P('COIN requeue id='+t.id+' '+tk.dayTimes.progress+'/'+tk.dayTimes.target+' rc='+(rc+1));}else{if(!paid&&(!pr||pr.length===0)&&/券|红包|现金/.test(String(t.name||''))){C.dead=C.dead||{};C.dead[t.id]=1;try{lsSet('qkcoin_dead_day',todayStr());lsSet('qkcoin_dead_ids',Object.keys(C.dead).join(','));}catch(e5){}markNoReward(t.id);}C.ti++;}}\n"
    @"else if(tk.state===1){t.state=1;}\n"
    @"else if(tk.dayTimes&&tk.dayTimes.progress>0&&tk.dayTimes.progress<tk.dayTimes.target){P('COIN repeat id='+t.id+' '+tk.dayTimes.progress+'/'+tk.dayTimes.target);}\n"
    @"else{C.ti++;}\n"
    @"},function(e){C.busy=0;try{riskCheck('coin','coin/trigger:'+t.id,(e&&e.code)||'',(e&&e.message)||'');}catch(e8){}var code=(e&&e.code)||'';if(code==='IN_COLLING'||code==='IN_COOLING'){C.coolN=(C.coolN||0)+1;if(C.coolN>=2){P('COIN skip cool task id='+t.id+' '+String(t.name||'').slice(0,12)+' (IN_COLLING x2)');C.coolN=0;C.dead=C.dead||{};C.dead[t.id]=1;C.ti++;return;}C.cool=Date.now()+90000;P('COIN cooldown 90s (IN_COLLING) id='+t.id+' n='+C.coolN);return;}C.ti++;if(code==='TASK_NOT_FOUND'){C.dead=C.dead||{};C.dead[t.id]=1;try{lsSet('qkcoin_dead_day',todayStr());lsSet('qkcoin_dead_ids',Object.keys(C.dead).join(','));}catch(e2){}C.last=0;}P('COIN TRIG ERR id='+t.id+' '+String((e&&e.message)||JSON.stringify(e)).slice(0,180));});\n"
    @"}\n"
    @"function clickByText(words,skipWords){try{\n"
    @"var els=document.querySelectorAll('button,a,div,span,p');var i,w,sk;\n"
    @"for(i=0;i<els.length&&i<3000;i++){var el=els[i];\n"
    @"if(el.__qkafClicked){continue;}\n"
    @"if(el.children&&el.children.length>2){continue;}\n"
    @"var t=String(el.innerText||el.textContent||'').replace(/\\s+/g,'');\n"
    @"if(!t||t.length>10){continue;}\n"
    @"var ok=false;for(w=0;w<words.length;w++){if(t.indexOf(words[w])>=0){ok=true;break;}}\n"
    @"if(!ok){continue;}\n"
    @"if(skipWords){var bad=false;for(sk=0;sk<skipWords.length;sk++){if(t.indexOf(skipWords[sk])>=0){bad=true;break;}}if(bad){continue;}}\n"
    @"el.__qkafClicked=1;try{el.click();}catch(e){}\n"
    @"P('CLICK \"'+t+'\"');return t;\n"
    @"}}catch(e){}return '';}\n"
    @"function doBoot(){\n"
    @"qkAccInit();\n"
    @"if(isCoin()){A.phase='coin';P('COIN page -> switch coin probe');return;}\n"
    @"if(isFarm()&&lsGet('qkaf_done_day','')===todayStr()+'|'+VER){A.phase='done';P('FARM already done today -> auto coin');return;}\n"
    @"if(!A.bootLogged){A.bootLogged=1;P('BOOT url='+String(location.href||'').slice(0,150)+' title='+String((typeof document!=='undefined'&&document.title)||'').slice(0,24)+' farm='+isFarm()+' doneDay='+lsGet('qkaf_done_day',''));}\n"
    @"if(!isFarm()){\n"
    @"if(parseInt(lsGet('qkaf_back_at','0'),10)>0||hasNameBack()){A.uiMsg='任务页浏览中…';return;}\n"
    @"var hh='';try{hh=String(location.href||'');}catch(e){}\n"
    @"var hst='';try{hst=String(location.host||'');}catch(e){}\n"
    @"if((hst==='m.quark.cn'||hst==='quark.cn'||hst==='www.quark.cn'||hst==='so.quark.cn')&&lsGet('qkaf_done_day','')!==todayStr()+'|'+VER){\n"
    @"var ra=parseInt(lsGet('qkaf_redir_at','0'),10)||0;\n"
    @"if(Date.now()-ra>45000){lsSet('qkaf_redir_at',String(Date.now()));P('REDIRECT -> farm from '+hh.slice(0,70));A.uiMsg='自动进入农场…';location.href=FARM_URL;return;}\n"
    @"}\n"
    @"A.uiMsg='不在农场页(等待自动进入)';\n"
    @"return;\n"
    @"}\n"
    @"if(lsGet('qkaf_done_day','')===todayStr()+'|'+VER){A.phase='done';A.uiMsg='今日已完成(点重跑可重来)';return;}\n"
    @"var k=getKps();\n"
    @"if(k){qkAccInit(k);if(!A.kpsLogged){A.kpsLogged=1;P('KPS ok len='+k.length+' src='+(A.kpsSrc||'?')+' url='+String(location.href).slice(0,160));}nextPhase('home');return;}\n"
    @"if(!A.diagDone){A.diagDone=1;P('DIAG ucapi='+(typeof window.ucapi)+' invoke='+(window.ucapi?typeof window.ucapi.invoke:'-')+' rs='+((typeof document!=='undefined'&&document.readyState)?document.readyState:'-')+' title='+String((typeof document!=='undefined'&&document.title)||'').slice(0,30));}\n"
    @"if(_uiPending){return;}\n"
    @"fetchUserInfo().then(function(o){if(o&&o.kps_wg){_kps=o.kps_wg;A.kpsSrc='account.getUserInfo';P('KPS from account.getUserInfo len='+_kps.length+' loginStatus='+(o.loginStatus===undefined?'?':o.loginStatus));}else if(A.tick%6===0){P('BOOT wait kps (getUserInfo null)');}});\n"
    @"}\n"
    @"function doHome(){A.busy=1;A.busyAt=Date.now();\n"
    @"req('GET','/home',null,{entry:'navi'}).then(function(r){A.busy=0;var j=r.json;if(j&&j.data&&j.data.gameInfo){var acc=j.data.gameInfo.accountInfo||{};A.left=(typeof acc.wateringLeftTimes==='number')?acc.wateringLeftTimes:-1;A.happy=(typeof acc.happyPoint==='number')?acc.happyPoint:-1;A.cost=(typeof acc.wateringCost==='number')?acc.wateringCost:-1;P('HOME '+short(r)+' left='+A.left+' happy='+A.happy+' cost='+A.cost);A.uiMsg='剩余施肥'+A.left+' 肥料'+A.happy;nextPhase('water');}\n"
    @"else{P('HOME FAIL '+short(r));nextPhase('signin');}});}\n"
    @"function doWater(){try{if(lsGet('qkaf_fertdone_'+todayStr(),'')==='1'){P('WATER skip: 今日施肥领奖已完成');nextPhase('signin');return;}}catch(e){}\n"
    @"if(Date.now()-A.last<800+Math.random()*450){return;}\n"
    @"if(A.left<=0){P('WATER DONE left=0 ok='+A.waterOk+' -> signin');nextPhase('signin');return;}\n"
    @"if(A.happy>=0&&A.cost>0&&A.happy<A.cost){P('WATER DONE no fert happy='+A.happy+' cost='+A.cost+' ok='+A.waterOk);nextPhase('signin');return;}\n"
    @"if((A.waterThisRound||0)>=(A.waterTarget||2)){P('WATER batch done '+(A.waterThisRound||0)+'/'+(A.waterTarget||2)+' total='+(A.waterAll||0)+' -> signin/tasklist');nextPhase('signin');return;}\n"
    @"if((A.waterAll||0)>=30){P('WATER DONE cap 30 total='+A.waterAll);nextPhase('signin');return;}\n"
    @"A.busy=1;A.busyAt=Date.now();A.last=Date.now();\n"
    @"req('POST','/watering',{appId:APP,kps:getKps(),requestId:uuid(),waterTimes:1},null).then(function(r){A.busy=0;var j=r.json;\n"
    @"if(j&&j.success){A.waterOk++;A.waterAll=(A.waterAll||0)+1;A.waterThisRound=(A.waterThisRound||0)+1;A.left--;if(A.cost>0){A.happy-=A.cost;}P('WATER ok #'+A.waterAll+' batch='+A.waterThisRound+'/'+(A.waterTarget||2)+' left='+A.left+' happy='+A.happy);}\n"
    @"else{try{riskCheck('farm','farm/watering',(j&&j.code)||'',(j&&j.msg)||'');}catch(e8){}A.waterFail++;P('WATER FAIL '+short(r)+' waterOk='+A.waterOk);nextPhase('signin');}});}\n"
    @"function doSignin(){A.busy=1;A.busyAt=Date.now();\n"
    @"req('GET','/task/querySignIn',null,null).then(function(r){A.busy=0;var j=r.json;var d=j&&j.data;\n"
    @"if(d&&d.todayCompleted){P('SIGNIN already todayCompleted total='+d.totalCompletedDay);nextPhase('tasklist');return;}\n"
    @"P('SIGNIN query '+short(r));\n"
    @"getUtFor(A.signVar).then(function(ut){var rid=uuid();var txt=getKps()+ut+APP+rid;\n"
    @"signText(txt).then(function(sg){if(!sg){P('SIGNIN no sign (skip)');nextPhase('tasklist');return;}\n"
    @"req('POST','/task/triggerSignIn',{kps:getKps(),appId:APP,requestId:rid,sign:sg},null).then(function(r2){P('SIGNIN trigger '+short(r2));\n"
    @"if(r2.json&&r2.json.success){nextPhase('tasklist');return;}\n"
    @"A.busy=1;A.busyAt=Date.now();P('SIGNIN -> try H5 native module');\n"
    @"h5Signin().then(function(res){if(res){P('SIGNIN H5 '+(res.ok?'ok':'fail '+res.code+' '+JSON.stringify(res.j||{}).slice(0,140)));}A.busy=0;nextPhase('tasklist');});});});});});}\n"
    @"function doTasklist(){A.busy=1;A.busyAt=Date.now();\n"
    @"req('GET','/task/queryTaskList',null,null).then(function(r){A.busy=0;var j=r.json;var vs=(j&&j.data&&j.data.values)||[];\n"
    @"if(!vs.length){P('TASKS empty '+short(r));nextPhase('done');return;}\n"
    @"var todo=[],claim=[];var st={};var ui=[];\n"
    @"for(var i=0;i<vs.length;i++){var t=vs[i];var s=String(t.state);st[s]=(st[s]||0)+1;\n"
    @"ui.push({n:String(t.name||''),s:t.state,p:t.progress,t:t.target});\n"
    @"if(t.state===1){if(!(A.skipIds&&A.skipIds[t.id]))claim.push(t);}\n"
    @"else if(t.state===0){if(t.event!=='store'&&!(A.skipIds&&A.skipIds[t.id]))todo.push(t);}}\n"
    @"var ss=[];for(var k in st){ss.push(k+':'+st[k]);}\n"
    @"P('TASKS n='+vs.length+' states='+ss.join(',')+' todo='+todo.length+' claim='+claim.length+' round='+(A.cycle||0)+' skipped='+((A.skipped&&A.skipped.length)||0));\n"
    @"if(todo.length===0&&claim.length===0){P('TASKS no more todo/claim, skipped='+JSON.stringify((A.skipped||[]).map(function(x){return x.n;})).slice(0,180));}\n"
    @"A.allTasks=vs;A.uiTasks=ui;\n"
    @"for(var q=0;q<todo.length&&q<40;q++){P('T0['+q+'] id='+todo[q].id+' ev='+todo[q].event+' '+String(todo[q].name||'').slice(0,18)+' p='+todo[q].progress+'/'+todo[q].target);}\n"
    @"for(var q2=0;q2<claim.length;q2++){setClaimable(claim[q2]);}\n"
    @"A.todo=todo;A.claim=[];for(var q3=0;q3<claim.length;q3++){setClaimable(claim[q3]);}A.tCur=0;A.cCur=0;nextPhase('complete');});}\n"
    @"function ownTrig(t,type){\n"
    @"return getUtFor(A.signVar).then(function(ut){var rid=uuid();var txt=getKps()+ut+APP+t.id+type+rid;\n"
    @"return signText(txt).then(function(sg){if(!sg){return {ok:false,code:'NO_SIGN',j:null};}\n"
    @"return req('POST','/task/triggerTask',{kps:getKps(),appId:APP,taskId:t.id,type:type,requestId:rid,salt:SALT,sign:sg},null).then(function(r){return {ok:!!(r.json&&r.json.success),code:(r.json&&r.json.code)||'',j:r.json,raw:r};});});});\n"
    @"}\n"
    @"function trig(t,type){\n"
    @"return h5Trig(t,type).then(function(res){\n"
    @"if(res){if(!A.h5Used){A.h5Used=1;P('TRIG via H5 module (first)');}return {ok:!!res.ok,code:res.code||'',j:res.j,raw:{status:200,json:res.j,raw:''}};}\n"
    @"P('TRIG H5 unavailable -> own sign');\n"
    @"return ownTrig(t,type);\n"
    @"});}\n"
    @"function doComplete(){if(A.tCur>=A.todo.length){P('COMPLETE finished ok='+A.compOk+' fail='+A.compFail);nextPhase('award');return;}\n"
    @"if(Date.now()-A.last<2200+Math.random()*1800){return;}\n"
    @"try{var lk=Number(lsGet('qkaf_trig_lock','0'))||0;if(Date.now()-lk<1800){return;}}catch(e){}\n"
    @"var t=A.todo[A.tCur];A.last=Date.now();A.busy=1;A.busyAt=Date.now();try{lsSet('qkaf_trig_lock',String(Date.now()));}catch(e){}\n"
    @"trig(t,'complete').then(function(res){A.busy=0;var j=res.j;var cur=j&&j.data&&j.data.curTask;\n"
    @"if(res.ok){A.compOk++;A.tCur++;\n"
    @"var st=cur?cur.state:'?';P('COMPLETE ok id='+t.id+' '+String(t.name||'').slice(0,14)+' state='+st+(cur&&cur.dayTimes?' day='+cur.dayTimes.progress+'/'+cur.dayTimes.target:''));if(cur&&(cur.state===3||(cur.state===0&&!(cur.dayTimes&&cur.dayTimes.progress>0)))){A.skipIds=A.skipIds||{};A.skipIds[t.id]=1;A.skipped=A.skipped||[];A.skipped.push({n:String(t.name||'').slice(0,14),id:t.id,why:'state'+cur.state});P('COMPLETE no-repeat -> skip id='+t.id+' state='+cur.state);}\n"
    @"if(cur&&cur.state===1){setClaimable(t);}\n"
    @"if(cur&&cur.dayTimes&&cur.dayTimes.target>0){var last=A.adProg[t.id]||0;var pr=cur.dayTimes.progress||0;A.adCnt[t.id]=(A.adCnt[t.id]||0)+1;if(pr>last&&pr<cur.dayTimes.target&&A.adCnt[t.id]<15){A.adProg[t.id]=pr;A.todo.push(t);P('AD repeat id='+t.id+' '+String(t.name||'').slice(0,12)+' '+pr+'/'+cur.dayTimes.target+' (queued)');}else{A.adProg[t.id]=pr;P('AD stop id='+t.id+' pr='+pr+'/'+cur.dayTimes.target+' cnt='+(A.adCnt[t.id]||0));}}}\n"
    @"else if(res.code.indexOf('SIGN')>=0&&A.signVar<3){A.signVar++;lsSet('qkaf_utvar',String(A.signVar));P('SIGN_INVALID -> switch ut variant '+A.signVar+' (retry same task)');}\n"
    @"else if(/LOCK|TIMEOUT|BUSY|并发|RATE/i.test(res.code)&&((A.retryCnt=A.retryCnt||{})[t.id]||0)<3){A.retryCnt[t.id]=(A.retryCnt[t.id]||0)+1;A.tCur++;A.todo.push(t);P('COMPLETE retry id='+t.id+' '+String(t.name||'').slice(0,14)+' code='+res.code+' try='+A.retryCnt[t.id]);}\n"
    @"else{try{riskCheck('farm','farm/complete:'+t.id,res.code,(res.j&&res.j.msg)||'');}catch(e8){}A.compFail++;A.tCur++;A.skipIds=A.skipIds||{};A.skipIds[t.id]=1;A.skipped=A.skipped||[];A.skipped.push({n:String(t.name||'').slice(0,14),id:t.id,why:res.code});P('COMPLETE fail id='+t.id+' '+String(t.name||'').slice(0,14)+' code='+res.code+' '+short(res.raw));}});}\n"
    @"function doAward(){if(A.cCur>=A.claim.length){P('AWARD finished ok='+A.claimOk+' fail='+A.claimFail+' empty='+(A.claimEmpty||0)+' waterRound='+(A.cycle||0)+' taskRound='+(A.rounds||0));var g2=(A.farmGain||0);var lg=A.lastGain||0;var work=(A.compOk||0)+(A.claimOk||0)+(A.claimEmpty||0);if((A.cycle||0)<12&&g2>lg){A.lastGain=g2;A.cycle=(A.cycle||0)+1;A.waterTarget=(A.waterTarget||2)+1;if(A.waterTarget>8){A.waterTarget=8;}A.waterThisRound=0;P('AWARD got fert +'+(g2-lg)+' -> next water batch target='+A.waterTarget+' round='+A.cycle);nextPhase('home');return;}if((A.rounds||0)<12&&work>(A.lastWork||0)){A.lastWork=work;A.rounds=(A.rounds||0)+1;P('AWARD refresh tasklist round='+A.rounds+' (no new fert)');nextPhase('tasklist');return;}if((A.left||0)>0&&(A.waterAll||0)<30&&(A.cycle||0)<12){A.cycle=(A.cycle||0)+1;A.waterTarget=(A.waterTarget||2)+1;if(A.waterTarget>8){A.waterTarget=8;}A.waterThisRound=0;P('AWARD no-claim but continue water: target='+A.waterTarget+' total='+A.waterAll+'/30 left='+A.left+' round='+A.cycle);nextPhase('home');return;}try{lsSet('qkaf_fertdone_'+todayStr(),'1');}catch(e){}P('AWARD stop loop: no more fert to claim (waterAll='+A.waterAll+' left='+A.left+')');nextPhase('drawgift');return;}\n"
    @"\n"
    @"if(Date.now()-A.last<1800+Math.random()*1500){return;}\n"
    @"var t=A.claim[A.cCur];if(A.skipIds&&A.skipIds[t.id]){A.cCur++;return;}\n"
    @"try{var lk2=Number(lsGet('qkaf_trig_lock','0'))||0;if(Date.now()-lk2<1800){return;}}catch(e){}\n"
    @"A.last=Date.now();A.busy=1;A.busyAt=Date.now();try{lsSet('qkaf_trig_lock',String(Date.now()));}catch(e){}\n"
    @"trig(t,'award').then(function(res){A.busy=0;var j=res.j;\n"
    @"if(res.ok){A.cCur++;var pz='';var pl=[];try{pl=(j&&j.data&&j.data.prizes)||[];for(var pi=0;pi<pl.length;pi++){var ri=pl[pi]&&pl[pi].rewardItem;if(ri&&ri.amount){A.farmGain=(A.farmGain||0)+ri.amount;}}pz=JSON.stringify(pl).slice(0,140);}catch(e){}if(pl.length){A.claimOk++;P('AWARD ok id='+t.id+' '+String(t.name||'').slice(0,14)+' prizes='+pz);}else{A.claimEmpty=(A.claimEmpty||0)+1;A.skipIds=A.skipIds||{};A.skipIds[t.id]=1;A.skipped=A.skipped||[];A.skipped.push({n:String(t.name||'').slice(0,14),id:t.id,why:'award empty'});P('AWARD empty id='+t.id+' '+String(t.name||'').slice(0,14)+' prizes=[] -> skip');}}\n"
    @"else if(res.code.indexOf('SIGN')>=0&&A.signVar<3){A.signVar++;lsSet('qkaf_utvar',String(A.signVar));P('SIGN_INVALID(award) -> switch ut variant '+A.signVar);}\n"
    @"else if(/LOCK|TIMEOUT|BUSY|并发|RATE/i.test(res.code)&&((A.retryCnt=A.retryCnt||{})[t.id]||0)<3){A.retryCnt[t.id]=(A.retryCnt[t.id]||0)+1;A.cCur++;A.claim.push(t);P('AWARD retry id='+t.id+' '+String(t.name||'').slice(0,14)+' code='+res.code+' try='+A.retryCnt[t.id]);}\n"
    @"else{try{riskCheck('farm','farm/award:'+t.id,res.code,(res.j&&res.j.msg)||'');}catch(e8){}A.claimFail++;A.cCur++;A.skipIds=A.skipIds||{};A.skipIds[t.id]=1;A.skipped=A.skipped||[];A.skipped.push({n:String(t.name||'').slice(0,14),id:t.id,why:'award '+res.code});P('AWARD fail id='+t.id+' '+String(t.name||'').slice(0,14)+' code='+res.code+' '+short(res.raw));}});}\n"
    @"function doDrawGift(){A.busy=1;A.busyAt=Date.now();var tt='TOMORROW_GIFT';\n"
    @"var m=h5mod(7802);\n"
    @"if(m&&typeof m.Ue==='function'){\n"
    @"Promise.resolve(m.Ue(getKps(),tt)).then(function(j){A.busy=0;P('DRAWGIFT(H5) '+(j&&j.success?'ok':'fail code='+(j&&j.code||''))+' data='+JSON.stringify((j&&j.data)||{}).slice(0,120));nextPhase('visit');},function(e){A.busy=0;P('DRAWGIFT(H5) fail '+(e&&e.code||'')+' '+JSON.stringify(e||{}).slice(0,120));nextPhase('visit');});\n"
    @"return;}\n"
    @"var rid=uuid();\n"
    @"getUtFor(A.signVar).then(function(ut){var txt=getKps()+ut+APP+rid+tt;return signText(txt).then(function(sg){if(!sg){return {ok:false,code:'NO_SIGN'};}return req('POST','/task/drawCustomTaskAward',{kps:getKps(),appId:APP,requestId:rid,taskType:tt,salt:SALT,sign:sg},null).then(function(r){return {ok:!!(r.json&&r.json.success),code:(r.json&&r.json.code)||'',raw:r};});});}).then(function(res){A.busy=0;P('DRAWGIFT '+(res.ok?'ok':'fail '+res.code+' '+short(res.raw))+' '+(res.raw&&res.raw.json&&res.raw.json.data?JSON.stringify(res.raw.json.data).slice(0,100):''));nextPhase('visit');});\n"
    @"}\n"
    @"function visitable(t){if(!t||!t.url){return false;}var u=String(t.url);if(u.indexOf('quark_baba_farm')>=0){return false;}return u.indexOf('http://')===0||u.indexOf('https://')===0;}\n"
    @"function getVisited(){var o=null;try{o=JSON.parse(lsGet('qkaf_visited','null'));}catch(e){}if(!o||o.day!==todayStr()||!o.ids){o={day:todayStr(),ids:[]};}return o;}\n"
    @"function saveVisited(o){lsSet('qkaf_visited',JSON.stringify(o));}\n"
    @"function doVisit(){\n"
    @"if(A.busy){return;}\n"
    @"var v=getVisited();\n"
    @"if(v.ids.length>=6){P('VISIT daily cap 6 reached');nextPhase('done');return;}\n"
    @"for(var i=0;i<A.allTasks.length;i++){var t=A.allTasks[i];if(t.state!==0){continue;}if(!visitable(t)){continue;}if(v.ids.indexOf(String(t.id))>=0){continue;}\n"
    @"v.ids.push(String(t.id));saveVisited(v);\n"
    @"A.busy=1;A.busyAt=Date.now();\n"
    @"lsSet('qkaf_back_at',String(Date.now()+14000));lsSet('qkaf_back_url',location.href);\n"
    @"try{window.name='__qkaf|'+(Date.now()+14000)+'|'+location.href;}catch(e){}\n"
    @"P('VISIT #'+v.ids.length+' id='+t.id+' '+String(t.name||'').slice(0,16)+' url='+String(t.url).slice(0,100));\n"
    @"location.href=t.url;return;}\n"
    @"P('VISIT none left');\n"
    @"nextPhase('done');\n"
    @"}\n"
    @"function doDone(){if(A.uiMsg!=='今日已完成'){A.uiMsg='今日已完成';}lsSet('qkaf_done_day',todayStr()+'|'+VER);\n"
    @"if(!A.doneLogged){A.doneLogged=1;P('ALL DONE waterOk='+A.waterOk+' compOk='+A.compOk+'/'+A.compFail+' claimOk='+A.claimOk+'/'+A.claimFail);}\n"
    @"if(!A.jumpAt&&lsGet('qkaf_jump_coin','1')!=='0'){A.jumpAt=Date.now();var lj=Number(lsGet('qkaf_jump_at','0'))||0;if(Date.now()-lj<300000){if(!A.jumpSkipLogged){A.jumpSkipLogged=1;P('FARM done -> jump COIN throttled (last ' + Math.round((Date.now()-lj)/1000) + 's ago)');}}else{try{lsSet('qkaf_jump_at',String(Date.now()));}catch(e){}P('FARM done -> jump COIN page in 3s');setTimeout(function(){try{location.href=COIN_URL;}catch(e){}},3000);}}}\n"
    @"window.__qkafSetEnabled=function(v){v=v?1:0;if(window.__qkafEnabled===v){return;}window.__qkafEnabled=v;P('EN='+v);};\n"
    @"window.__qkafReset=function(){P('RESET');A.phase='boot';A.tick=0;A.busy=0;A.tCur=0;A.cCur=0;A.todo=[];A.claim=[];A.allTasks=[];A.uiTasks=[];A.uiMsg='';A.waterOk=0;A.compOk=0;A.compFail=0;A.claimOk=0;A.claimFail=0;A.waterFail=0;lsDel('qkaf_done_day');lsDel('qkaf_visited');};\n"
    @"window.__qkafRiskReset=function(){try{var s=riskState();s.cool={farm:0,coin:0,all:0};s.strike=0;s.reason='';riskSave(s);A.rcJumpAt=0;P('RISK manual reset (cool cleared)');}catch(e){}};\n"
    @"window.__qkafUI=function(){try{\n"
    @"if(isCoin()){\n"
    @"var C=A.coin||{};var en=(window.__qkafEnabled===0?'[关]':'[开]');\n"
    @"var cs='夸克金币 v6.15 '+en+'\\n';\n"
    @"cs+='风控: '+riskUI()+'\\n';\n"
    @"cs+='状态: '+(C.done?'本轮完成':(C.step>=1?'运行中':'初始化'))+' 进度: '+((C.tasks&&C.tasks.length)?(Math.min(C.ti||0,C.tasks.length)+'/'+C.tasks.length):'-')+'\\n';\n"
    @"cs+='本轮已领: +'+(C.gain||0)+' 金币 次数: '+(C.budget||0)+'\\n';\n"
    @"if(C.boot){cs+='开始: '+new Date(C.start).toTimeString().slice(0,8)+'\\n';}\n"
    @"var cur=C.tasks&&C.tasks[C.ti];\n"
    @"cs+='当前: '+(cur?(String(cur.name||'').slice(0,16)+' #'+cur.id):'-')+'\\n';\n"
    @"cs+='-- 金币任务队列 --\\n';\n"
    @"var ct=C.tasks||[];\n"
    @"for(var i2=0;i2<ct.length&&i2<30;i2++){var t2=ct[i2];var st2=t2.state===0?'未完成':(t2.state===1?'待领奖':(t2.state===2?'已领取':(t2.state===3?'已完成':'S'+t2.state)));\n"
    @"var mk2=i2<(C.ti||0)?'[ok]':(i2===(C.ti||0)?'>>':'  ');\n"
    @"var dt2=t2.dayTimes?('  进度'+t2.dayTimes.progress+'/'+t2.dayTimes.target):'';\n"
    @"cs+=mk2+(i2+1)+'. ['+st2+'] '+String(t2.name||'').slice(0,16)+' #'+t2.id+dt2+'\\n';}\n"
    @"if(!ct.length){cs+='(尚未获取任务列表)\\n';}\n"
    @"if(C.msg){cs+='最近: '+String(C.msg).slice(0,40)+'\\n';}\n"
    @"return cs;\n"
    @"}\n"
    @"if(!isFarm()){return '';}\n"
    @"var ph={boot:'启动检测',home:'读取农场',water:'施肥',signin:'签到',tasklist:'获取任务',complete:'做任务',award:'领取奖励',drawgift:'明日礼包',visit:'浏览任务',done:'今日完成',coin:'金币任务'};\n"
    @"var s='夸克农场 v6.15 '+(window.__qkafEnabled===0?'[关]':'[开]')+'\\n';\n"
    @"s+='风控: '+riskUI()+'\\n';\n"
    @"s+='阶段: '+(ph[A.phase]||A.phase)+'  轮次: '+(A.cycle||0)+'\\n';\n"
    @"s+='剩余施肥次数: '+(A.left<0?'-':A.left)+'  肥料: '+(A.happy<0?'-':A.happy)+'\\n';\n"
    @"s+='本轮施肥成功: '+A.waterOk+' 次  已领肥料: '+(A.farmGain||0)+'\\n';\n"
    @"s+='任务完成 '+A.compOk+'/失败 '+A.compFail+'  领奖 '+A.claimOk+'/失败 '+A.claimFail+'\\n';\n"
    @"s+='-- 农场任务列表 --\\n';\n"
    @"for(var i=0;i<A.uiTasks.length&&i<30;i++){var t=A.uiTasks[i];var st=t.s===0?'未完成':(t.s===1?'待领奖':(t.s===2?'已领取':(t.s===7?'已结束':('S'+t.s))));s+=(i+1)+'. ['+st+'] '+String(t.n).slice(0,12)+' '+t.p+'/'+t.t+'\\n';}\n"
    @"if(!A.uiTasks.length){s+='(尚未获取任务列表)\\n';}\n"
    @"if(A.skipped&&A.skipped.length){s+='-- 已跳过任务 '+A.skipped.length+' 个 --\\n';for(var si=0;si<A.skipped.length&&si<8;si++){s+='- '+A.skipped[si].n+' ('+A.skipped[si].why+')\\n';}}\n"
    @"return s;\n"
    @"}catch(e){return 'UI ERR '+e;}};\n"
    @"window.__qkafTick=function(){try{A.tick++;\n"
    @"if(!A.busy&&isFarm()&&((A.phase!=='done'&&A.tick%12===0)||A.tick%120===0)){P('HB phase='+A.phase+' tick='+A.tick+' en='+(window.__qkafEnabled===0?'0':'1')+' left='+A.left+' url='+String(location.href||'').slice(0,70));}\n"
    @"if(checkBack()){return;}\n"
    @"if(window.__qkafEnabled===0){return;}\n"
    @"if(isCoin()&&A.coin&&A.coin.done){return;}\n"
    @"try{if(isCoin()){var rcC=riskCoolLeft('coin');if(rcC>0){if(!A.riskCoolLog||Date.now()-A.riskCoolLog>30000){A.riskCoolLog=Date.now();P('RISK coin cooling left '+Math.round(rcC/60000)+'min -> skip coin');}A.uiMsg='风控冷却 剩'+Math.round(rcC/60000)+'分';if(riskCoolLeft('farm')<=0&&lsGet('qkaf_done_day','')!==todayStr()+'|'+VER&&(!A.rcJumpAt||Date.now()-A.rcJumpAt>300000)){A.rcJumpAt=Date.now();P('RISK coin cooling -> go farm (not cross-block)');location.href=FARM_URL;}return;}}else if(isFarm()){var rcF=riskCoolLeft('farm');if(rcF>0&&A.phase!=='done'){if(!A.riskCoolLog||Date.now()-A.riskCoolLog>30000){A.riskCoolLog=Date.now();P('RISK farm cooling left '+Math.round(rcF/60000)+'min -> skip farm');}A.uiMsg='风控冷却 剩'+Math.round(rcF/60000)+'分';if(riskCoolLeft('coin')<=0&&(!A.rcJumpAt||Date.now()-A.rcJumpAt>300000)){A.rcJumpAt=Date.now();P('RISK farm cooling -> go coin (not cross-block)');setTimeout(function(){try{location.href=COIN_URL;}catch(e){}},1500);}return;}}}catch(e){}\n"
    @"if((isFarm()||isCoin())&&!(isFarm()&&A.phase==='done')&&!lockOk()){A.uiMsg='另一窗口运行中';return;}\n"
    @"if(A.busy){var bd=Date.now()-A.busyAt;if(bd>110000){A.busy=0;P('WD 110s stuck -> reload');try{setTimeout(function(){location.reload();},400);}catch(e){}return;}if(bd>75000){A.busy=0;A.phase='boot';P('WD 75s reset phase -> boot');return;}if(bd>30000){A.busy=0;P('WD 30s busy reset');}else{return;}}\n"
    @"switch(A.phase){\n"
    @"case 'boot':doBoot();break;\n"
    @"case 'home':doHome();break;\n"
    @"case 'water':doWater();break;\n"
    @"case 'signin':doSignin();break;\n"
    @"case 'tasklist':doTasklist();break;\n"
    @"case 'complete':doComplete();break;\n"
    @"case 'award':doAward();break;\n"
    @"case 'drawgift':doDrawGift();break;\n"
    @"case 'visit':doVisit();break;\n"
    @"case 'coin':doCoin();break;\n"
    @"case 'done':doDone();break;\n"
    @"default:break;}\n"
    @"}catch(e){P('tickErr '+String(e).slice(0,160));}};\n"
    @"P('QKAutoFarm v6.15 JS installed');\n"
    @"})();\n"
        ];
    });
    return js;
}

static void QKAttach(id obj) {
    if (!obj) return;
    if ([obj isKindOfClass:[WKWebView class]]) {
        if (!qkWebViews) qkWebViews = [NSHashTable weakObjectsHashTable];
        [qkWebViews addObject:obj];
        QKLog([NSString stringWithFormat:@"attach WKWebView %p (%@)", obj, NSStringFromClass([obj class])]);
    }
}

static void QKScanForWebViews(void) {
    if (!qkWebViews) qkWebViews = [NSHashTable weakObjectsHashTable];
    NSMutableArray *stack = [NSMutableArray array];
    for (UIWindow *w in [UIApplication sharedApplication].windows) [stack addObject:w];
    int guard = 0;
    while (stack.count && guard++ < 4000) {
        UIView *v = [stack lastObject]; [stack removeLastObject];
        if ([v isKindOfClass:[WKWebView class]]) [qkWebViews addObject:(id)v];
        for (UIView *s in v.subviews) [stack addObject:s];
    }
}

static void QKPump(void) {
    NSArray *wvs = [qkWebViews allObjects];
    if (!wvs.count) return;
    for (WKWebView *wv in wvs) {
        @try {
            [wv evaluateJavaScript:@"(function(){try{return (window.__qkafInstalled?1:0)+'|'+String(location.href||'')}catch(e){return '0|'}})()"
                 completionHandler:^(id result, NSError *err) {
                if (![result isKindOfClass:[NSString class]]) return;
                NSArray *parts = [(NSString *)result componentsSeparatedByString:@"|"];
                NSString *inst = parts.count ? parts[0] : @"0";
                NSString *curUrl = parts.count > 1 ? parts[1] : @"";
                if (![curUrl hasPrefix:@"http"]) return;
                if (![inst isEqualToString:@"1"]) {
                    [wv evaluateJavaScript:QKInjectJS() completionHandler:^(id r2, NSError *e2) {
                        if (e2) QKLog([NSString stringWithFormat:@"inject err %@", e2.localizedDescription]);
                    }];
                    return;
                }
                [wv evaluateJavaScript:@"try{window.__qkafTick&&window.__qkafTick()}catch(e){}" completionHandler:nil];
                [wv evaluateJavaScript:[NSString stringWithFormat:@"try{window.__qkafSetEnabled&&window.__qkafSetEnabled(%d)}catch(e){}", qkafEnabled ? 1 : 0] completionHandler:nil];
                [wv evaluateJavaScript:@"(function(){try{var l=(window.__qkafLog&&window.__qkafLog.length)?window.__qkafLog.join('\\n'):'';window.__qkafLog=[];return l;}catch(e){return '';}})()"
                     completionHandler:^(id logres, NSError *le) {
                    if ([logres isKindOfClass:[NSString class]] && [(NSString *)logres length] > 0) {
                        for (NSString *ln in [(NSString *)logres componentsSeparatedByString:@"\n"]) {
                            if (ln.length) QKLog([@"JS>> " stringByAppendingString:ln]);
                        }
                    }
                }];
            }];
        } @catch (NSException *ex) {
            QKLog([NSString stringWithFormat:@"pump ex %@", ex]);
        }
    }
}

__attribute__((constructor)) static void QKAutoFarmInit(void) {
    qkWebViews = [NSHashTable weakObjectsHashTable];
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    if ([ud objectForKey:@"qkaf_enabled"] == nil) qkafEnabled = YES;
    else qkafEnabled = [ud boolForKey:@"qkaf_enabled"];
    QKLog([NSString stringWithFormat:@"=== QKAutoFarm v6.15 loaded | enabled=%d ===", qkafEnabled]);
    qkRelayStart();

    Class wk = [WKWebView class];
    Method m1 = class_getInstanceMethod(wk, @selector(initWithFrame:configuration:));
    if (m1 && !qkOrigInitFrameConfig) {
        qkOrigInitFrameConfig = method_getImplementation(m1);
        method_setImplementation(m1, imp_implementationWithBlock(^id(id self, CGRect frame, id config) {
            id obj = ((id (*)(id, SEL, CGRect, id))qkOrigInitFrameConfig)(self, @selector(initWithFrame:configuration:), frame, config);
            QKAttach(obj);
            return obj;
        }));
    }
    Method m2 = class_getInstanceMethod(wk, @selector(initWithConfiguration:));
    if (m2 && !qkOrigInitConfig) {
        qkOrigInitConfig = method_getImplementation(m2);
        method_setImplementation(m2, imp_implementationWithBlock(^id(id self, id config) {
            id obj = ((id (*)(id, SEL, id))qkOrigInitConfig)(self, @selector(initWithConfiguration:), config);
            QKAttach(obj);
            return obj;
        }));
    }

    static NSTimer *timer = nil;
    if (!timer) {
        timer = [NSTimer timerWithTimeInterval:0.8 repeats:YES block:^(NSTimer *tm) { QKPump(); }];
        [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
    }
    static NSTimer *scanTimer = nil;
    if (!scanTimer) {
        scanTimer = [NSTimer timerWithTimeInterval:3.0 repeats:YES block:^(NSTimer *tm) { QKScanForWebViews(); }];
        [[NSRunLoop mainRunLoop] addTimer:scanTimer forMode:NSRunLoopCommonModes];
    }
    static NSTimer *uiTimer = nil;
    if (!uiTimer) {
        uiTimer = [NSTimer timerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *tm) {
            QKEnsureFloatWindow();
            [[QKFloatCtl shared] refreshPanel];
        }];
        [[NSRunLoop mainRunLoop] addTimer:uiTimer forMode:NSRunLoopCommonModes];
    }
    QKLog(@"=== hooks installed (WKWebView swizzle + 1.5s pump + float UI) ===");
}
