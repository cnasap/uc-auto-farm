// UCAutoFarm - 夸克芭芭农场 直调插件（iOS 14.4 / TrollStore 注入）
// 原理：Hook WKWebView 注入 JS -> 在 H5 上下文内用 window.ucapi 拿 ut / 签名(spam.sign)
//       直接调用 farm-server.quark.cn 的接口：
//       1) /home 读状态  2) /watering 直接把当天施肥次数用完（免签）
//       3) /task/querySignIn + /task/triggerSignIn 签到
//       4) /task/queryTaskList -> 未完成任务 triggerTask(complete) -> triggerTask(award) 领肥料
//       5) /task/drawCustomTaskAward(TOMORROW_GIFT) 领肥料
//       6) 需要访问页面的任务：自动跳转任务 url，等 14 秒自动回农场，再重试 complete
//       7) 悬浮窗：农开/农关 开关 + 列表面板（阶段/施肥数/肥料/任务进度列表）+ 重跑
// 日志：<App沙盒>/Documents/uc_autofarm.log
// v1.0  2026-12-19 首版
// v1.1  修 kps 获取(account.getUserInfo) + 回调式 ucapi
// v1.2  补 isHttps:false + UT/SIGN 诊断日志
// v2.1  v2.0基础上：浇水加速(0.8s节拍/800-1250ms间隔)、运行时常亮，日志更密
// v2.2  加 BOOT/HB 心跳诊断日志（查是否 tick 在跑）；visit 跳过农场内部子任务；
// v2.3  BOOT/HB 打印真实 location.href + title；isFarm 兜底放宽(解码URL/正则 baba farm)
// v2.4  修 tick 前置 isFarm 拦截导致 doBoot 不执行；在夸克首页(m.quark.cn)自动跳转农场页；任务页浏览期间不跳转
// v3.49  TASK_NOT_FOUND 的任务 id 写入 localStorage(qkcoin_dead_day/qkcoin_dead_ids)，当天后续每次跑直接跳过，不再每个 not found 任务白等 2.6 秒\n// v3.49  金币队列过滤加强：名字含 砸蛋/金蛋 一律剔除，且只保留 state=0(未完成) 或 1(待领奖) 的任务(跳过 state=7 今日已完成，之前白打了好几个 state=7 的 trigger)\n// v3.49  修“待领奖任务被 rep cap 挡住不领奖”的 bug：state=1 的任务改用 C.awarded 单独记录，不再走 C.rep 上限；统计本轮领到的金币(C.gain，prizes 里 win 的 amount 累加)并在 COIN DONE 输出
// v3.49  金币任务调度优化：去掉所有“砸蛋”类任务(只给抽奖机会、dayTimes target=100，浪费预算)；队列排序 待领奖(state1)优先 → 名字含金币/现金/提现/签到 → 其余；名字含金币的任务重复上限16次、其他10次；TASK_NOT_FOUND 记入 dead 不再重试；单次进页预算80次 trigger
// v3.49  修农场->金币不跳转：去掉 qkaf_jumped 每日一次限制，改为每次页面加载只跳一次(A.jumpAt)；农场页 boot 时若今日已完成直接进 done 阶段3秒后跳福利中心；补 case done
// v3.49  金币任务执行 v0：通过 webpack require 拿 1623.createTaskApi()，调 fetchTaskModule() dump 任务模块+任务清单(COIN TMOD/COIN tasks)，然后逐个用 api.trigger({taskId,phase:complete/award,target,entry})(H5 原版签名+baxia) 触发，记录 COIN TRIG 返回的 state/dayTimes/prizes；重复型任务按 dayTimes 循环(上限9次/任务)
// v3.1  金币探针改进：用 webpack require 的 r.m(模块工厂表) 而非 r.c 枚举，按工厂源码含 welfare/v5|vault|signin|task_action 过滤后 require 并列出导出名+标签(TRIGGER/SIGNIN/VAULT/RESOURCE/HOME/TASK_ACTION)；H5F URL 日志加长到 620 字符
// v3.49  融合探针：农场跑完自动跳福利中心(金币任务页)，该页上嗅探 welfare/diamond/coral 全部请求并 dump webpack 模块里含 welfare/v5 的导出函数(COIN exports 行，供 v3.1 调 H5 自身模块)；广告/视频等带 dayTimes 的任务统一循环 complete 直到 target(上限15次/任务)
// v2.8  广告任务(quark_motivational_video)按 dayTimes.progress<target 自动循环 complete(上限12次/任务)；只有 curTask.state===1 的才进领奖队列(之前把已领/可重复领的都塞进去，导致领奖把广告任务打回未完成)；DRAWGIFT 改调 H5 模块 7802.Ue(kps,TOMORROW_GIFT)；自动跳回农场只限 m.quark.cn/quark.cn 等主域，不再抢用户正在看的福利中心页；localStorage 单实例锁防多 WebView 并发跑两套
// v2.7  不再自己拼签名：通过页面 webpackChunk runtime 拿到 H5 的 require，调用 H5 自己的 7547(sign.A)/7417(Ve取ut)/5228(http.A.post) 发 triggerSignIn / triggerTask（URL参数uc_param_str+fve与H5一致），失败时才回退自签
// v2.6  原生pump跳过about:blank空WebView(降噪)；visit回农场用 window.name 跨域携带回跳时间(修外链任务页回不来)；签到失败时自动点击H5页面“签到”按钮走H5原生流程并嗅探其请求
// v2.5  请求体按H5源码补 salt + 去掉多余字段；URL 加 fve；新增 H5 自身 XHR/fetch 请求嗅探(H5X/H5F)与 MYBODY 日志；UTRAW 全量日志；任务失败自动进任务页(visit)；悬浮开关+任务列表面板+重跑

#import <Foundation/Foundation.h>
#define UCAF_VER @"v4.55"
#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <sys/socket.h>
#include <sys/select.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>
#include <strings.h>

static NSString *QKLogPath(void) {
    static NSString *p = nil; static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *doc = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        p = [doc stringByAppendingPathComponent:@"uc_autofarm.log"];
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
    NSLog(@"[UCAutoFarm] %@", msg);
}

// === 调试日志自动回传：增量 TCP 推送到电脑 192.168.3.200:18081 ===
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
        sa.sin_port = htons(18081);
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

#pragma mark - Sign bridge (spam.sign via ucapi, HTTP :18090)

static NSString *qkJsQuote(NSString *s) {
    NSData *d = [NSJSONSerialization dataWithJSONObject:@[s ? s : @""] options:0 error:nil];
    NSString *j = d ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : nil;
    if (j.length >= 2) return [j substringWithRange:NSMakeRange(1, j.length - 2)];
    return @"\"\"";
}

static long qkHdrCL(const char *h) {
    const char *p = strstr(h, "\r\n\r\n");
    const char *q = h;
    while (q && q < p) {
        if (strncasecmp(q, "content-length:", 15) == 0) return atol(q + 15);
        q = strstr(q, "\r\n");
        if (q) q += 2;
    }
    return 0;
}

static NSString *qkSignDbg = @"";
static NSString *qkSignOne(NSString *text, NSString *salt) {
    __block NSString *out = @"";
    __block NSString *dbg = @"";
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_main_queue(), ^{
        NSMutableArray *order = [NSMutableArray array];
        for (WKWebView *wv in [qkWebViews allObjects]) { if (wv.window && !wv.hidden) [order addObject:wv]; }
        for (WKWebView *wv in [qkWebViews allObjects]) { if (![order containsObject:wv]) [order addObject:wv]; }
        dbg = [NSString stringWithFormat:@"wvs=%lu", (unsigned long)order.count];
        if (!order.count) { dispatch_semaphore_signal(sem); return; }
        __block NSUInteger idx = 0;
        __block void (^tryNext)(void);
        tryNext = ^{
            if (idx >= order.count) { dispatch_semaphore_signal(sem); return; }
            WKWebView *wv = order[idx];
            NSString *tag = [NSString stringWithFormat:@"__qkSignRes%lu", (unsigned long)idx];
            idx++;
            NSString *jsProbe = [NSString stringWithFormat:@"(function(){try{window.%@='';return (window.ucapi&&window.ucapi.invoke)?'1':'0';}catch(e){return '0';}})()", tag];
            NSString *js = [NSString stringWithFormat:@"(function(){try{window.%@='';}catch(e){}try{window.ucapi.invoke('spam.sign',{text:%@,salt:%@,success:function(r){try{window.%@=(typeof r==='string')?r:JSON.stringify(r);}catch(e){window.%@='';}},fail:function(e){window.%@='FAIL';}});}catch(e){window.%@='EXP';}return 1;})()", tag, qkJsQuote(text), qkJsQuote(salt), tag, tag, tag, tag];
            [wv evaluateJavaScript:jsProbe completionHandler:^(id r, NSError *e) {
                if (![r isKindOfClass:[NSString class]] || ![r isEqualToString:@"1"]) { tryNext(); return; }
                [wv evaluateJavaScript:js completionHandler:nil];
                __block int tries = 0;
                __block dispatch_source_t tt = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
                dispatch_source_set_timer(tt, dispatch_time(DISPATCH_TIME_NOW, 60ull * NSEC_PER_MSEC), 60ull * NSEC_PER_MSEC, 20ull * NSEC_PER_MSEC);
                dispatch_source_set_event_handler(tt, ^{
                    tries++;
                    [wv evaluateJavaScript:[NSString stringWithFormat:@"(window.%@||'')", tag] completionHandler:^(id rr, NSError *ee) {
                        NSString *sv = [rr isKindOfClass:[NSString class]] ? rr : @"";
                        if (sv.length || tries > 50) {
                            dispatch_source_cancel(tt);
                            if (sv.length && ![sv isEqualToString:@"FAIL"] && ![sv isEqualToString:@"EXP"]) { out = sv; dbg = [dbg stringByAppendingString:@" ok"]; dispatch_semaphore_signal(sem); }
                            else { tryNext(); }
                        }
                    }];
                });
                dispatch_resume(tt);
            }];
        };
        tryNext();
    });
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 9ull * NSEC_PER_SEC));
    qkSignDbg = dbg ? dbg : @"";
    if (!out.length || [out isEqualToString:@"FAIL"] || [out isEqualToString:@"EXP"]) return @"";
    NSString *jsres = out;
    if ([jsres hasPrefix:@"\""]) return jsres;
    NSData *jd = [jsres dataUsingEncoding:NSUTF8StringEncoding];
    id j = jd ? [NSJSONSerialization JSONObjectWithData:jd options:0 error:nil] : nil;
    if ([j isKindOfClass:[NSDictionary class]]) { id ot = [(NSDictionary *)j objectForKey:@"output_text"]; if ([ot isKindOfClass:[NSString class]]) return ot; }
    if ([j isKindOfClass:[NSString class]]) return j;
    return @"";
}

static void qkSignServe(int c) {
    char buf[262144];
    ssize_t n = 0; char *hend = NULL;
    struct timeval tv = { 5, 0 };
    setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    while (n < (ssize_t)sizeof(buf) - 1) {
        ssize_t r = recv(c, buf + n, sizeof(buf) - 1 - n, 0);
        if (r <= 0) break;
        n += r; buf[n] = 0;
        hend = strstr(buf, "\r\n\r\n");
        if (hend) {
            long cl = qkHdrCL(buf);
            long have = n - (long)(hend + 4 - buf);
            if (have >= cl) break;
        }
    }
    NSString *sign = @"";
    if (hend) {
        long cl = qkHdrCL(buf);
        char *body = hend + 4;
        long have = n - (long)(body - buf);
        if (cl > 0 && have > cl) have = cl;
        NSData *bd = [NSData dataWithBytes:body length:(NSUInteger)(have > 0 ? have : 0)];
        id j = bd.length ? [NSJSONSerialization JSONObjectWithData:bd options:0 error:nil] : nil;
        if ([j isKindOfClass:[NSDictionary class]]) {
            NSString *text = [(NSDictionary *)j objectForKey:@"text"];
            NSString *salt = [(NSDictionary *)j objectForKey:@"salt"];
            if (![salt isKindOfClass:[NSString class]] || !salt.length) salt = @"sy5th908xb9bmgiz2ssy0cykzezkq1jf";
            if ([text isKindOfClass:[NSString class]] && text.length) sign = qkSignOne(text, salt);
        }
    }
    NSString *json = [NSString stringWithFormat:@"{\"sign\":%@}", qkJsQuote(sign)];
    NSData *rd = [json dataUsingEncoding:NSUTF8StringEncoding];
    char hdr[256];
    int hl = snprintf(hdr, sizeof(hdr), "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: %lu\r\nConnection: close\r\n\r\n", (unsigned long)rd.length);
    send(c, hdr, (size_t)hl, 0);
    send(c, rd.bytes, rd.length, 0);
    close(c);
    QKLog([NSString stringWithFormat:@"SIGNBRIDGE sign len=%lu ok=%d dbg=%@", (unsigned long)sign.length, sign.length ? 1 : 0, qkSignDbg]);
}

static void qkSignStart(void) {
    static int started = 0;
    if (started) return;
    started = 1;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        int sfd = socket(AF_INET, SOCK_STREAM, 0);
        if (sfd < 0) { QKLog(@"SIGNBRIDGE socket fail"); return; }
        int one = 1;
        setsockopt(sfd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
        struct sockaddr_in a; memset(&a, 0, sizeof(a));
        a.sin_family = AF_INET; a.sin_port = htons(18090); a.sin_addr.s_addr = htonl(INADDR_ANY);
        if (bind(sfd, (struct sockaddr *)&a, sizeof(a)) < 0) { QKLog(@"SIGNBRIDGE bind :18090 fail (port busy?)"); close(sfd); return; }
        listen(sfd, 16);
        QKLog(@"SIGNBRIDGE listen :18090 POST /sign {text,salt}");
        for (;;) {
            int c = accept(sfd, NULL, NULL);
            if (c < 0) { usleep(200000); continue; }
            qkSignServe(c);
        }
    });
}


#pragma mark - 悬浮窗 UI

static UIWindow *qkFloatWin = nil;
static UIWindow *qkPanelWin = nil;
static UIButton *qkFloatBtn = nil;
static UIButton *qkFloatBtn2 = nil;
static UITextView *qkPanelText = nil;
static BOOL qkafEnabled = YES;
static BOOL qkafFarm = YES;
static BOOL qkafCoin = YES;
static int qkafFarmWant = -1;   /* v4.50 page-reported farm switch, -1 unknown */
static BOOL qkPanelShown = NO;
static NSString *qkLastPushKey = nil;
static int qkGotReport = 0;
static NSMutableDictionary *qkUrlMem = nil;
static WKWebView *qkActiveWv = nil;   /* v4.52 本次启动是否已收到业务域真实开关 */
static BOOL qkSwDirty = NO;   /* v4.50: 只在用户点原生按钮时推开关，启动不再覆盖页面持久化状态 */
static int qkJsEn = 1;
static NSString *qkLastPanelText = @"";

static UIViewController *QKTopVCAnyWindow(UIWindow **outWin);

@interface QKFloatCtl : NSObject
+ (instancetype)shared;
- (void)refreshBtn;
- (void)refreshPanel;
- (void)onSettings;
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
    NSString *js = [NSString stringWithFormat:@"window.__qkafSetSwitch&&window.__qkafSetSwitch(%d,%d)", qkafFarm ? 1 : 0, qkafCoin ? 1 : 0];
    [self evalAll:js];
}
- (void)refreshBtn {
    if (!qkFloatBtn) return;
    [qkFloatBtn setTitle:(qkafFarm ? @"肥开" : @"肥关") forState:UIControlStateNormal];
    qkFloatBtn.backgroundColor = qkafFarm ? [UIColor colorWithRed:0.08 green:0.62 blue:0.28 alpha:0.95] : [UIColor colorWithWhite:0.5 alpha:0.9];
    if (qkFloatBtn2) {
        [qkFloatBtn2 setTitle:(qkafCoin ? @"元开" : @"元关") forState:UIControlStateNormal];
        qkFloatBtn2.backgroundColor = qkafCoin ? [UIColor colorWithRed:0.9 green:0.45 blue:0.1 alpha:0.95] : [UIColor colorWithWhite:0.5 alpha:0.9];
    }
}
- (void)onTap {
    qkafFarm = !qkafFarm;
    qkafFarmWant = qkafFarm;
    [[NSUserDefaults standardUserDefaults] setBool:qkafFarm forKey:@"qkaf_en_farm"];
    [[NSUserDefaults standardUserDefaults] synchronize];
    qkSwDirty = YES;
    qkafEnabled = qkafFarm || qkafCoin;
    QKLog([NSString stringWithFormat:@"FLOAT toggle farm=%d coin=%d", qkafFarm, qkafCoin]);
    [self refreshBtn];
    [self pushEnabled];
    [UIApplication sharedApplication].idleTimerDisabled = qkafEnabled;
}
- (void)onTap2 {
    qkafCoin = !qkafCoin;
    qkafFarmWant = qkafFarm;
    [[NSUserDefaults standardUserDefaults] setBool:qkafCoin forKey:@"qkaf_en_coin"];
    [[NSUserDefaults standardUserDefaults] synchronize];
    qkSwDirty = YES;
    qkafEnabled = qkafFarm || qkafCoin;
    QKLog([NSString stringWithFormat:@"FLOAT toggle farm=%d coin=%d", qkafFarm, qkafCoin]);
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
- (WKWebView *)bestWV {
    UIWindow *kw = nil;
    for (UIWindow *w in [UIApplication sharedApplication].windows) { if (w.isKeyWindow && w.windowLevel < 50) { kw = w; break; } }
    if (!kw) { for (UIWindow *w in [UIApplication sharedApplication].windows) { if (w.windowLevel < 50) { kw = w; break; } } }
    WKWebView *best = nil;
    if (kw) {
        for (WKWebView *wv in [qkWebViews allObjects]) {
            if (!wv.window || wv.hidden || wv.window != kw) continue;
            CGPoint c = [wv convertPoint:CGPointMake(wv.bounds.size.width/2.0, wv.bounds.size.height/2.0) toView:kw];
            UIView *hit = [kw hitTest:c withEvent:nil];
            if (hit && [hit isDescendantOfView:wv]) { best = wv; break; }
        }
    }
    if (!best) { for (WKWebView *wv in [qkWebViews allObjects]) { if (wv.window && !wv.hidden && wv.window == kw) { best = wv; break; } } }
    return best;
}
- (void)setLS:(NSString *)k v:(NSString *)v {
    [self evalAll:[NSString stringWithFormat:@"try{localStorage.setItem('%@','%@')}catch(e){}", k, v]];
}
- (void)reSettings {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [self onSettings]; });
}
- (void)onSettings {
    WKWebView *wv = [self bestWV];
    if (!wv) { QKLog(@"SET no webview"); return; }
    NSString *q = @"(function(){try{var ts=(A.allTasks||[]).map(function(t){return {id:String(t.id),n:String(t.name||'').slice(0,10)};});return JSON.stringify({farm:(window.__qkafFarm!==0),coin:(window.__qkafCoin!==0),wdf:lsGet('ucaf_wd_farm','1')==='1',wdc:lsGet('ucaf_wd_coin','1')==='1',full:lsGet('ucaf_full','0')==='1',tasks:ts,off:taskOffList()});}catch(e){return '';}})()";
    [wv evaluateJavaScript:q completionHandler:^(id r, NSError *e) {
        NSDictionary *d = nil;
        if ([r isKindOfClass:[NSString class]] && [(NSString *)r length] > 2) {
            id o = [NSJSONSerialization JSONObjectWithData:[(NSString *)r dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
            if ([o isKindOfClass:[NSDictionary class]]) d = o;
        }
        dispatch_async(dispatch_get_main_queue(), ^{ [self presentSettings:d]; });
    }];
}
- (void)presentSettings:(NSDictionary *)d {
    UIViewController *top = QKTopVCAnyWindow(nil);
    if (!top || top.presentedViewController) return;
    BOOL farm = d ? [[d objectForKey:@"farm"] boolValue] : qkafFarm;
    BOOL coin = d ? [[d objectForKey:@"coin"] boolValue] : qkafCoin;
    BOOL wdf  = d ? [[d objectForKey:@"wdf"] boolValue] : YES;
    BOOL wdc  = d ? [[d objectForKey:@"wdc"] boolValue] : YES;
    BOOL full = d ? [[d objectForKey:@"full"] boolValue] : NO;
    NSString *msg = [NSString stringWithFormat:@"农场 %@  元宝 %@\n提现·农场 %@  提现·元宝 %@\n跑满日上限 %@",
                     farm?@"开":@"关", coin?@"开":@"关", wdf?@"开":@"关", wdc?@"开":@"关", full?@"开":@"关"];
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"UCAutoFarm 设置" message:msg preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) ws = self;
    [ac addAction:[UIAlertAction actionWithTitle:(farm?@"关农场":@"开农场") style:UIAlertActionStyleDefault handler:^(UIAlertAction *a){ [ws onTap]; [ws reSettings]; }]];
    [ac addAction:[UIAlertAction actionWithTitle:(coin?@"关元宝":@"开元宝") style:UIAlertActionStyleDefault handler:^(UIAlertAction *a){ [ws onTap2]; [ws reSettings]; }]];
    [ac addAction:[UIAlertAction actionWithTitle:(wdf?@"关提现·农场":@"开提现·农场") style:UIAlertActionStyleDefault handler:^(UIAlertAction *a){ [ws setLS:@"ucaf_wd_farm" v:(wdf?@"0":@"1")]; [ws reSettings]; }]];
    [ac addAction:[UIAlertAction actionWithTitle:(wdc?@"关提现·元宝":@"开提现·元宝") style:UIAlertActionStyleDefault handler:^(UIAlertAction *a){ [ws setLS:@"ucaf_wd_coin" v:(wdc?@"0":@"1")]; [ws reSettings]; }]];
    [ac addAction:[UIAlertAction actionWithTitle:(full?@"关跑满":@"开跑满") style:UIAlertActionStyleDefault handler:^(UIAlertAction *a){ [ws setLS:@"ucaf_full" v:(full?@"0":@"1")]; [ws reSettings]; }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"任务开关" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a){ [ws presentTasks:d]; }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"关闭" style:UIAlertActionStyleCancel handler:nil]];
    [top presentViewController:ac animated:YES completion:nil];
    QKLog([NSString stringWithFormat:@"SET panel farm=%d coin=%d full=%d", farm, coin, full]);
}
- (void)presentTasks:(NSDictionary *)d {
    UIViewController *top = QKTopVCAnyWindow(nil);
    if (!top || top.presentedViewController) return;
    NSArray *ts = [d objectForKey:@"tasks"];
    NSDictionary *off = [d objectForKey:@"off"];
    if (![ts isKindOfClass:[NSArray class]] || !ts.count) { QKLog(@"SET no task list yet"); return; }
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"任务开关（点一下切换）" message:nil preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) ws = self;
    NSUInteger n = MIN(ts.count, 22);
    for (NSUInteger i = 0; i < n; i++) {
        NSDictionary *t = [ts objectAtIndex:i];
        NSString *tid = [t objectForKey:@"id"];
        NSString *nm = [t objectForKey:@"n"];
        BOOL isOff = off && [[off objectForKey:tid] boolValue];
        NSString *title = [NSString stringWithFormat:@"%@ %@", isOff?@"✗":@"✓", nm];
        [ac addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault handler:^(UIAlertAction *a){
            BOOL nowOff = !isOff;
            [ws setLS:@"ucaf_taskoff" v:@""];
            NSString *js = [NSString stringWithFormat:@"try{var o=taskOffList();if(%d){o['%@']=1;}else{delete o['%@'];}localStorage.setItem('ucaf_taskoff',JSON.stringify(o));}catch(e){}", nowOff?1:0, tid, tid];
            [ws evalAll:js];
            QKLog([NSString stringWithFormat:@"SET task %@ -> %@", tid, nowOff?@"OFF":@"ON"]);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [ws presentTasks:d]; });
        }]];
    }
    [ac addAction:[UIAlertAction actionWithTitle:@"关闭" style:UIAlertActionStyleCancel handler:nil]];
    [top presentViewController:ac animated:YES completion:nil];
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
    return;   /* v4.16 no native float: 只保留页面内「控」 */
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
    w.frame = CGRectMake(sb.size.width - bw - 6, sb.size.height * 0.24, bw, bw * 2 + 36);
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

    UIButton *btn2 = [UIButton buttonWithType:UIButtonTypeCustom];
    btn2.frame = CGRectMake(0, bw + 2, bw, bw);
    btn2.layer.cornerRadius = bw / 2.0;
    btn2.layer.masksToBounds = YES;
    btn2.titleLabel.font = [UIFont boldSystemFontOfSize:14];
    [btn2 setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    [btn2 addTarget:[QKFloatCtl shared] action:@selector(onTap2) forControlEvents:UIControlEventTouchUpInside];
    [btn2 addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:[QKFloatCtl shared] action:@selector(onPan:)]];
    [vc.view addSubview:btn2];

    UIButton *lb = [UIButton buttonWithType:UIButtonTypeCustom];
    lb.frame = CGRectMake(4, bw * 2 + 6, bw - 8, 28);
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
    qkFloatBtn2 = btn2;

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
    tv.text = [NSString stringWithFormat:@"UC极速版 · 农场/元宝 %@：进入农场或福利中心页面后自动开始", UCAF_VER];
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

    UIButton *st = [UIButton buttonWithType:UIButtonTypeCustom];
    st.frame = CGRectMake(pwW - 8 - 64 - 72, pwH - 36, 68, 28);
    st.layer.cornerRadius = 6; st.layer.masksToBounds = YES;
    st.backgroundColor = [UIColor colorWithRed:0.9 green:0.45 blue:0.1 alpha:0.95];
    st.titleLabel.font = [UIFont systemFontOfSize:12];
    [st setTitle:@"设置" forState:UIControlStateNormal];
    [st setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    [st addTarget:[QKFloatCtl shared] action:@selector(onSettings) forControlEvents:UIControlEventTouchUpInside];
    [pv addSubview:st];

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
    @"function P(s){try{s=String(s);if(/^H5DUMP|^H5MAP|use strict|[{}]|function\\s*\\(|=>|===|\\.concat\\(/.test(s)){try{console.log('[qkaf] '+s);}catch(e2){}return;}window.__qkafLog.push(String(s));if(window.__qkafLog.length>400){window.__qkafLog.shift();}window.__qkafUiLog=window.__qkafUiLog||[];window.__qkafUiLog.push(String(s));if(window.__qkafUiLog.length>140){window.__qkafUiLog.shift();}}catch(e){}}\n"
    @"(function(){try{\n"
    @"var of=window.fetch;\n"
    @"if(of&&!window.__qkafFetchHook){window.__qkafFetchHook=1;\n"
    @"function __qkLogUrl(u){try{u=String(u||'');if(/query_share|queryShareInfoList|queryGatherInfo|queryPetInfo|queryCardInfo|resourceExposure|\\/cms\\?|queryAssetGatherInfo|queryByMultiResource|querySignIn|queryTaskList|queryPet|queryCard|wechat\\/v1/.test(u)){return false;}return /farm-server|farm\\.uc\\.cn|welfare|walfare|task_action|diamond|coral|rewards_center|broccoli/.test(u);}catch(e){return false;}}\n"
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
    @"try{if(__qkLogUrl(this.__qkafU)){var _u=String(this.__qkafU||'').replace(/^https?:\\/\\/[^\\/]+/,'');var _pk=(String(this.__qkafM||'GET')+' '+_u.split('?')[0]);window.__qkafXseen=window.__qkafXseen||{};var _last=window.__qkafXseen[_pk]||0;if(Date.now()-_last>25000){window.__qkafXseen[_pk]=Date.now();var x=this;P('H5X '+String(this.__qkafM||'')+' '+_u.slice(0,520)+' body='+String(b||'').slice(0,420));x.addEventListener('load',function(){try{P('H5X_RESP '+String(x.responseText||'').slice(0,1200));try{if(window.__qkafRiskObs)window.__qkafRiskObs('net:'+x.__qkafU,String(x.responseText||''));}catch(e){}}catch(e){}});}}}catch(e){}\n"
    @"return oSend.apply(this,arguments);};\n"
    @"}\n"
    @"}catch(e){}})();\n"
    @"var APP='uc_baba_farm_task';\n"
    @"var HOST='https://farm.uc.cn';\n"
    @"var SALT='sy5th908xb9bmgiz2ssy0cykzezkq1jf';\n"
    @"var WALLET_URL='https://broccoli.uc.cn/apps/Y3PLALKZ8/routes/farm-wallet?uc_param_str=dsdnfrpfbivesscpgimibtbmnijblauputogpintnwktprchmtkp&uc_biz_str=S%3Acustom%7CC%3Afull_screen%7COPT%3AIMMERSIVE%401&webCompassApp=true&compass_params=name%3Aucfarmwallet';\n"
    @"var FARM_URL='https://broccoli.uc.cn/apps/ucfarm/routes/farm?uc_param_str=dnfrpfbivesscpgimibtbmnijblauputogpintnwktprchmtkp&entry=main_site';\n"
    @"var COIN_URL='https://b.quark.cn/apps/qk_rewards_center/routes/home?uc_param_str=dnfrpfbivesscpgimibtbmnijblauputogpintnwktprchmtkp&uc_biz_str=OPT%3ABACK_BTN_STYLE%400%7COPT%3ATOOLBAR_STYLE%400%7COPT%3AW_PAGE_REFRESH%400%7COPT%3ASAREA%400%7COPT%3AIMMERSIVE%401%7COPT%3ANIGHT_MODE_MASK%400%7COPT%3AW_ENTER_ANI%401%7COPT%3Aqk_long_clk%400';\n"
    @"var VER='v4.55';var A={busy:0,busyAt:0,phase:'boot',tick:0,left:-1,happy:-1,cost:-1,waterOk:0,waterFail:0,signOk:0,signFail:0,claimOk:0,claimFail:0,compOk:0,compFail:0,last:0,todo:[],claim:[],allTasks:[],uiTasks:[],uiMsg:'',tCur:0,cCur:0,kpsSrc:'',kpsLogged:0,diagDone:0,sigLogged:0,utVarLogged:-1,signVar:0,visitBusy:0,bootLogged:0};\n"
    @"A.adCnt={};A.adProg={};\n"
    @"A.coin={boot:0,done:0,step:0,last:0,start:0,busy:0,busyAt:0,tasks:[],ti:0,rep:{},api:null};\n"
    @"A.t0=Date.now();A.phaseAt=Date.now();A.waterTarget=A.waterTarget||2;A.waterThisRound=0;A.waterAll=0;\n"
    @"function fmtDur(ms){var x=Math.max(0,Math.round(ms/1000));var h=Math.floor(x/3600),m=Math.floor((x%3600)/60),q=x%60;return (h?h+'时':'')+(m?m+'分':'')+q+'秒';}\n"
    @"window.__qkafA=A;\n"
    @"try{A.signVar=parseInt(localStorage.getItem('ucaf_utvar')||'0',10)||0;}catch(e){A.signVar=0;}\n"
    @"function ucK(k){try{if(window.__ucacc&&String(k).indexOf('ucaf_')===0&&k!=='ucaf_off'&&k!=='ucaf_acc_cur'){return k+'@'+window.__ucacc;}}catch(e){}return k;}\n"
    @"function lsGet(k,d){try{var v=localStorage.getItem(ucK(k));return v===null?d:v;}catch(e){return d;}}\n"
    @"function lsSet(k,v){try{localStorage.setItem(ucK(k),String(v));}catch(e){}}\n"
    @"function lsDel(k){try{localStorage.removeItem(ucK(k));}catch(e){}}\n"
    @"\n"
    @"var RISK_E_CODE=/SECURITY|RISK|OPERATE_LIMIT|LIMIT_EXCEEDED|ACCESS_DENIED|DENY|FORBID|BLOCK|ABNORMAL|UNUSUAL|VERIFY|CAPTCHA|AUTH|LOGIN|WATERING_TIMES_LIMIT|PROTECT/i;\n"
    @"var RISK_E_MSG=/操作存在异常|操作异常|账号异常|账户异常|存在异常|访问被拒绝|拒绝访问|代理|验证码|安全验证|身份验证|限制访问|禁止访问|操作过于频繁|过于频繁|操作频繁/;\n"
    @"var RISK_I_CODE=/IN_COOL|COOLING|TOO_FAST|TOO_MANY|BUSY|FREQ|RATE|LIMIT_COOLING/i;\n"
    @"var RISK_I_MSG=/请稍后再试|稍后再试|请稍后|稍候再试|稍微休息|冷却中|稍后再来|太快/;\n"
    @"var RISK_IGN_CODE=/^(NOT_BEGIN|ACT_END|TASK_NOT_FOUND|WateringTimeLimitError|ALREADY.*|REPEAT.*|COMPLETED|SIGN.*)$/i;\n"
    @"function riskState(){var o=null;try{o=JSON.parse(lsGet('ucaf_risk','{}')||'{}');}catch(e){}if(!o||typeof o!=='object'){o={};}var td=todayStr();if(o.d!==td){o.d=td;o.strike=0;o.first=0;o.log=[];}if(!o.cool||typeof o.cool!=='object'){o.cool={farm:0,coin:0,all:0};}if(!o.log){o.log=[];}return o;}\n"
    @"function riskSave(o){try{lsSet('ucaf_risk',JSON.stringify(o));}catch(e){}}\n"
    @"function riskScope(where){var w=String(where||'');if(/^farm|farm\\/|ucfarm/i.test(w)){return 'farm';}if(/coin|coral|uclite|walfare|welfare|c2|COINDOM/i.test(w)){return 'coin';}return 'all';}\n"
    @"function riskClassify(code,msg,unusual,httpStatus){code=String(code||'');msg=String(msg||'');if(/NEED_LOGIN|need.?login/i.test(code)){return '';}msg=String(msg||'');if(unusual){return 'explicit';}if(code&&RISK_IGN_CODE.test(code)){return '';}if(RISK_E_CODE.test(code)||RISK_E_MSG.test(msg)||httpStatus===403||httpStatus===429){return 'explicit';}if(RISK_I_CODE.test(code)||RISK_I_MSG.test(msg)){return 'implicit';}return '';}\n"
    @"function riskCtx(){var a=0;try{a=adTs().length;}catch(e){}try{return 'ad10m='+a+' comp='+(A.compOk||0)+' claim='+(A.claimOk||0)+' acc='+(window.__ucacc||'?');}catch(e){return '';}}\n"
    @"function riskHit(scope,where,code,msg,lvl){try{if(String(where||'').indexOf('net:')===0){return;}scope=scope||riskScope(where);var s=riskState();var now=Date.now();var key=String(scope)+'|'+String(where)+'|'+String(code);if(s._k===key&&now-(s._kt||0)<8000){return;}s._k=key;s._kt=now;s.strike=(s.strike||0)+1;if(!s.first){s.first=now;}var dur=0;if(lvl==='explicit'){if(s.strike>=3){dur=86400000;}else if(s.strike===2){dur=7200000;}}if(dur>1800000){dur=1800000;}else{if(s.strike>=5){dur=7200000;}else if(s.strike>=4){dur=3600000;}else if(s.strike>=3){dur=1800000;}}var until=0;if(dur){until=now+dur;s.cool[scope]=Math.max(Number(s.cool[scope]||0),until);s.reason=lvl+' '+String(where).slice(0,24)+' '+String(code||'').slice(0,18);}var ts=new Date(now).toTimeString().slice(0,8);var rec={t:ts,lvl:lvl,scope:scope,where:String(where).slice(0,48),code:String(code||'').slice(0,24),msg:String(msg||'').replace(/\\s+/g,' ').slice(0,40),strike:s.strike,coolMin:Math.round(dur/60000),ctx:riskCtx()};s.log.push(rec);if(s.log.length>40){s.log.shift();}riskSave(s);P('RISK '+lvl+' strike='+s.strike+' scope='+scope+' at='+String(where).slice(0,56)+' code='+String(code||'')+' msg='+String(msg||'').slice(0,28)+(dur?(' -> COOL '+Math.round(dur/60000)+'min until '+new Date(until).toTimeString().slice(0,8)):' -> retry')+' ctx['+rec.ctx+']');var rk='ucaf_rlog_'+todayStr();var ll=lsGet(rk,'');lsSet(rk,(ll?ll+'\\n':'')+ts+'|'+lvl+'|'+scope+'|'+rec.where+'|'+rec.code+'|'+rec.msg+'|strike'+s.strike+'|'+(dur?('cool'+rec.coolMin+'m'):'retry')+'|'+rec.ctx);}catch(e){}}\n"
    @"function riskCheck(scope,where,code,msg,unusual,httpStatus){try{var lvl=riskClassify(code,msg,unusual,httpStatus);if(lvl){riskHit(scope,where,code,msg,lvl);}return lvl;}catch(e){return '';}}\n"
    @"window.__qkafRiskObs=function(where,text){try{if(!text){return;}var s=String(text);if(s.length>40000){s=s.slice(0,40000);}var un=s.indexOf('\"accountUnusual\":true')>=0;if(s.indexOf('\"success\":false')<0&&!un){return;}var mc=/\"code\"\\s*:\\s*\"([^\"]+)\"/.exec(s);var mm=/\"msg\"\\s*:\\s*\"([^\"]*)\"/.exec(s);var code=mc?mc[1]:'';var msg=mm?mm[1]:'';riskCheck(riskScope(where),String(where).slice(0,60),code,msg,un);}catch(e){}};\n"
    @"function riskCoolLeft(scope){try{var s=riskState();var now=Date.now();var u=Math.max(Number(s.cool.all||0),Number(s.cool[scope]||0));return Math.max(0,u-now);}catch(e){return 0;}}\n"
    @"function riskUI(){try{var s=riskState();var tot=Math.max(riskCoolLeft('farm'),riskCoolLeft('coin'));if(tot>0){return '冷却中 剩'+fmtDur(tot)+' ['+String(s.reason||'').slice(0,22)+']';}return '正常(今日strike='+(s.strike||0)+')';}catch(e){return '?';}}\n"
    @"function adTs(){try{var a=JSON.parse(lsGet('ucaf_adts','[]')||'[]');var now=Date.now();if(!(a instanceof Array)){return [];}return a.filter(function(x){return now-x<600000;});}catch(e){return [];}}\n"
    @"function adPaceAllow(tag){try{var a=adTs();var now=Date.now();var limit=5;try{if(new Date().getHours()<6){limit=2;}}catch(e){}if(a.length>=limit){if(!adPaceAllow._t||now-adPaceAllow._t>300000){adPaceAllow._t=now;P('ADPACE hold '+tag+' '+a.length+'/'+limit+' in 10min');}return false;}var last=a.length?a[a.length-1]:0;var gap=30000+Math.floor(Math.random()*15000);if(last&&now-last<gap){return false;}return true;}catch(e){return true;}}\n"
    @"function adPaceMark(){try{var a=JSON.parse(lsGet('ucaf_adts','[]')||'[]');var now=Date.now();if(!(a instanceof Array)){a=[];}a=a.filter(function(x){return now-x<600000;});a.push(now);lsSet('ucaf_adts',JSON.stringify(a));}catch(e){}}\n"
    @"function ucAccInit(k){try{if(!k){try{k=getKps();}catch(e){}}if(!k){try{k=ucCoinKps();}catch(e){}}if(!k){return;}if(window.__ucacc&&window.__ucacck===k){return;}var h=0;for(var i=0;i<k.length;i++){h=(h*31+k.charCodeAt(i))>>>0;}var acc=('00000000'+h.toString(16)).slice(-8)+'_'+k.length;var cur=localStorage.getItem('ucaf_acc_cur');if(cur!==acc){var del=[];var KEEP={ucaf_off:1,ucaf_off_farm:1,ucaf_off_coin:1,ucaf_taskoff:1,ucaf_speed:1,ucaf_full:1,ucaf_tryext:1,ucaf_ui_pos:1,ucaf_btn_pos:1,ucaf_acc_cur:1,ucaf_ver_bl:1};for(var j=0;j<localStorage.length;j++){var kk=String(localStorage.key(j));if(kk.indexOf('ucaf_')===0&&!KEEP[kk]){del.push(kk);}}for(var m=0;m<del.length;m++){try{localStorage.removeItem(del[m]);}catch(e){}}localStorage.setItem('ucaf_acc_cur',acc);window.__ucacc=acc;window.__ucacck=k;if(cur){try{A.phase='boot';A.doneLogged=0;A.fadOff=0;A.cdomOff=0;A.skipIds={};A.claimed={};A.todo=[];A.claim=[];A.tCur=0;A.cCur=0;A.cycle=0;A.rounds=0;A.waterTarget=2;A.waterAll=0;A.waterThisRound=0;A.farmGain=0;A.lastGain=0;A.lastWork=0;A.compOk=0;A.claimOk=0;A.claimFail=0;A.compFail=0;A.adProg={};A.adCnt={};A.noProg={};A.noProgPrev={};A.skipped=[];A._late=[];A.uiTasks=[];A.allTasks=[];A.wdDiag=0;A.ucwdDiag=0;A.dboot=0;ucCoin2Run=0;if(A.coin){A.coin.boot=0;A.coin.done=0;A.coin.step=0;A.coin.last=0;A.coin.busy=0;A.coin.tasks=[];A.coin.ti=0;}window.__ucaccSwitch=1;}catch(e){}P('UCACCOUNT switched '+cur+' -> '+acc+' reset '+del.length+' records -> reload');setTimeout(function(){try{location.reload();}catch(e){}},1800);}else{P('UCACCOUNT init '+acc);}}else{window.__ucacc=acc;window.__ucacck=k;}}catch(e){}}\n"
    @"function gotK(kind){return 'ucaf_g'+kind+'_'+todayStr();}\n"
    @"function gotAdd(kind,n){try{n=Math.round(Number(n)||0);if(!n){return 0;}var k=gotK(kind);var v=(Number(lsGet(k,'0'))||0)+n;lsSet(k,String(v));return v;}catch(e){return 0;}}\n"
    @"function gotGet(kind){try{return Number(lsGet(gotK(kind),'0'))||0;}catch(e){return 0;}}\n"
    @"function prizeFert(pl){try{var n=0;for(var i=0;i<(pl||[]).length;i++){var p=pl[i]||{};var ri=p.rewardItem||p;var nm=String(ri.name||'');if(ri.amount&&(/肥料|fert/i.test(nm)||ri.mark==='point')){n+=Number(ri.amount)||0;}}return n;}catch(e){return 0;}}\n"
    @"function prizeCoin(pl){try{var n=0;for(var i=0;i<(pl||[]).length;i++){var p=pl[i]||{};var ri=p.rewardItem||p;var nm=String(ri.name||'');if(ri.amount&&/元宝|金币|coin|yuanbao/i.test(nm)){n+=Number(ri.amount)||0;}}return n;}catch(e){return 0;}}\n"
    @"function todayStr(){var d=new Date();return d.getFullYear()+'-'+(d.getMonth()+1)+'-'+d.getDate();}\n"
    @"function awdEmptyKey(){return 'ucaf_awdempty_'+todayStr();}\n"
    @"function awdEmptyMap(){try{var s=lsGet(awdEmptyKey(),'')||'';var o={};if(s){var a=s.split(',');for(var i=0;i<a.length;i++){if(a[i]){o[a[i]]=1;}}}return o;}catch(e){return {};}}\n"
    @"function awdEmptyHas(id){try{return !!awdEmptyMap()[String(id)];}catch(e){return false;}}\n"
    @"function awdEmptyAdd(id){try{var o=awdEmptyMap();if(o[String(id)]){return;}o[String(id)]=1;var a=[];for(var k in o){a.push(k);}lsSet(awdEmptyKey(),a.join(','));}catch(e){}}\n"
    @"function isFarm(){try{var h=location.href||'';try{h=decodeURIComponent(h);}catch(e2){}if(h.indexOf('quark_baba_farm')>=0||h.indexOf('ucfarm')>=0||h.indexOf('broccoli.uc.cn')>=0||h.indexOf('farm.uc.cn')>=0||h.indexOf('Jk2h5O9PP')>=0||h.indexOf('farm-server.quark.cn')>=0||/baba[_\\\\-]?farm/i.test(h)){return true;}return false;}catch(e){return false;}}\n"
    @"function srch(){try{var h=location.href||'';var i=h.indexOf('?');if(i<0){return '';}var s=h.slice(i);var j=s.indexOf('#');if(j>=0){s=s.slice(0,j);}return s;}catch(e){return '';}}\n"
    @"function qget(k){try{var q=new URLSearchParams(srch());return q.get(k)||'';}catch(e){return '';}}\n"
    @"function uuid(){try{if(window.crypto&&window.crypto.randomUUID){return window.crypto.randomUUID();}}catch(e){}return 'xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx'.replace(/[xy]/g,function(c){var r=Math.random()*16|0;var v=c==='x'?r:(r&0x3|0x8);return v.toString(16);});}\n"
    @"var _kps='';\n"
    @"function getKps(){try{if(_kps){return _kps;}var k=qget('kps_wg')||qget('kps');if(k){_kps=k;A.kpsSrc='url';return k;}\n"
    @"try{var gs=window.appState&&window.appState.global_state;var ui=gs&&gs.user_info;if(ui&&ui.kps_wg){_kps=ui.kps_wg;A.kpsSrc='appState';return _kps;}}catch(e){}\n"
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
    @"_uiPending=inv('account.getUserInfo',{vCode:+new Date()}).then(function(r){var o=norm(r);if(o&&(o.kps_wg||o.loginStatus!==undefined)){_ui=o;}return _ui;}).catch(function(e){P('GETUSERINFO_ERR '+String(e).slice(0,80));return null;});\n"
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
    @"function nextPhase(np){var nw=Date.now();try{P('PHASE '+A.phase+' took '+fmtDur(nw-(A.phaseAt||nw))+' (total '+fmtDur(nw-(A.t0||nw))+')');}catch(e){}A.phaseAt=nw;A.phase=np;A.last=0;P('PHASE -> '+np);}\n"
    @"function nameBack(){try{var nm=window.name||'';if(nm.indexOf('__qkaf|')!==0){return null;}var pp=nm.split('|');var ts=parseInt(pp[1],10)||0;var u=pp.slice(2).join('|');if(!ts){return null;}if(Date.now()>=ts){window.name='';return {due:true,ts:ts,url:u};}return {due:false,ts:ts,url:u};}catch(e){return null;}}\n"
    @"function hasNameBack(){var nb=nameBack();return !!(nb&&nb.ts>0);}\n"
    @"function checkBack(){try{\n"
    @"var nb=nameBack();\n"
    @"if(nb&&nb.ts>0){if(nb.due){P('VISIT back(win) -> farm');location.href=nb.url||FARM_URL;return true;}return true;}\n"
    @"var ba=parseInt(lsGet('ucaf_back_at','0'),10);\n"
    @"if(ba>0){if(Date.now()>=ba){var bu=lsGet('ucaf_back_url','');lsDel('ucaf_back_at');lsDel('ucaf_back_url');P('VISIT back -> farm');if(bu){location.href=bu;}else{history.back();}}return true;}\n"
    @"}catch(e){}return false;}\n"
    @"var _inst=String(Math.random()).slice(2,8)+'-'+Date.now();\n"
    @"function lockOk(){try{var v=lsGet('ucaf_lock','');var pp=String(v).split('|');var id=pp[0],ts=parseInt(pp[1],10)||0;if(!id||id===_inst||Date.now()-ts>6000){lsSet('ucaf_lock',_inst+'|'+Date.now());return true;}return false;}catch(e){return true;}}\n"
    @"var _wpReq=null;\n"
    @"function getWp(){if(_wpReq){return _wpReq;}try{var arr=null;for(var k in window){if(k.indexOf('webpackChunk')===0){arr=window[k];break;}}if(arr&&arr.push){try{arr.push([['__qkafwp'],{},function(r){window.__qkafWpReq=r;}]);}catch(e){}if(window.__qkafWpReq){_wpReq=window.__qkafWpReq;P('WP ok');return _wpReq;}}}catch(e){P('WP err '+String(e).slice(0,60));}return null;}\n"
    @"var _h5cache={};var _h5miss={};function h5scan(tag){try{var r=getWp();if(!r||!r.m){return null;}var ks=Object.keys(r.m);for(var i=0;i<ks.length;i++){var k=ks[i],src='';try{src=String(r.m[k]);}catch(e){continue;}if(src.indexOf(tag)>=0){try{var m=r(k);if(m){var ek='';try{ek=Object.keys(m).join(',');}catch(e){}P('H5SCAN '+tag+' -> '+k+' ex=['+ek+']');return m;}}catch(e){}}}P('H5SCAN '+tag+' notfound n='+ks.length);}catch(e){}return null;}function h5dump(){return;try{var r=getWp();if(!r||!r.m){return;}var ks=Object.keys(r.m);var hits=0;for(var i=0;i<ks.length;i++){var k=ks[i],src='';try{src=String(r.m[k]);}catch(e){continue;}var tags=['spam.sign','getUserInfo','ucParam','uc_param_str','withCredentials','requestId'];for(var j=0;j<tags.length;j++){var tg=tags[j];var at=src.indexOf(tg);if(at>=0){hits++;if(hits<=24){var ex='';try{var mm=r(k);ex=mm?Object.keys(mm).join(','):'';}catch(e){}P('H5DUMP k='+k+' tag='+tg+' ex=['+ex+'] src='+src.slice(Math.max(0,at-50),at+70).replace(/\\s+/g,' '));}break;}}}try{var kk=['17417','16854','46084'];for(var q=0;q<kk.length;q++){var kq=kk[q];if(r.m[kq]){var sq=String(r.m[kq]);P('H5MAP '+kq+' '+sq.slice(0,700).replace(/\\s+/g,' '));}}}catch(e){}P('H5DUMP total='+hits+' mods='+ks.length);}catch(e){P('H5DUMP err '+String(e).slice(0,80));}}function h5mod(id){try{var r=getWp();if(!r){return null;}if(_h5miss[id]){return null;}if(id===7547&&!window.__qkafDumped){window.__qkafDumped=1;h5dump();}var m=null;try{m=r(id);}catch(e0){_h5miss[id]=1;}if(m){return m;}if(_h5cache[id]){return _h5cache[id];}var t=null;if(id===7417){t=h5scan('getUserInfo');if(!t){t=h5scan('uc_param_str');}}else if(id===7547){t=h5scan('spam.sign');if(!t){t=h5scan('jt');}}else if(id===5228){t=h5scan('.post=');if(!t){t=h5scan('XMLHttpRequest');}}if(t){_h5cache[id]=t;}return t;}catch(e){P('H5MOD '+id+' err '+String(e).slice(0,60));return null;}}\n"
    @"function h5ut(uc){var fu=qget('ut')||'';if(!fu){try{var m=/[?&]ut=([^&#]+)/.exec(location.href||'');if(m){fu=decodeURIComponent(m[1]);}}catch(e){}}try{if(uc&&typeof uc.Ve==='function'){return Promise.resolve(uc.Ve({params:'ut'})).then(function(d){var u='';try{u=decodeURIComponent((d&&d.ut)||'');}catch(e){u=(d&&d.ut)||'';}return u||fu;},function(e){P('h5ut Ve fail '+String(e).slice(0,60)+' useURL');return fu;});}}catch(e){P('h5ut ex '+String(e).slice(0,60));}P('h5ut fallback url len='+fu.length);return Promise.resolve(fu);}\n"
    @"\n"
    @"function ucGetUt(){return new Promise(function(resolve){var done=false;function fin(u){u=String(u||'');if(u&&u.length>20){window.__qkafUt=u;}else if(window.__qkafUt){u=window.__qkafUt;}if(!done){done=true;resolve(String(u||''));}}\n"
    @"/* v3.90: 优先走原生 biz.ucparams（金币侧已稳定返回 48 字符 ut） */\n"
    @"try{\n"
    @"  getUtFor(A.signVar||0).then(function(u){P('UCUT src=ucparams len='+String(u||'').length);if(u&&u.length>20){fin(u);}else{fallback();}},function(e){P('UCUT ucparams fail');fallback();});\n"
    @"}catch(e){fallback();}\n"
    @"function fallback(){\n"
    @"var fu='';try{fu=qget('ut')||'';}catch(e){}\n"
    @"if(!fu){try{var mm=/[?&]ut=([^&#]+)/.exec(location.href||'');if(mm){fu=decodeURIComponent(mm[1]);}}catch(e){}}\n"
    @"function grab(x){var u='';try{if(typeof x==='string'){u=x;}else if(x&&typeof x.ut==='string'){u=x.ut;}else if(x&&x.data&&typeof x.data.ut==='string'){u=x.data.ut;}else if(x&&x.data&&typeof x.data==='string'){u=x.data;}}catch(e){}return u;}\n"
    @"var tried=false;\n"
    @"try{var r=getWp();if(r){var cands=[];\n"
    @"try{var m0=r(93661);if(m0){cands.push(m0);}}catch(e){}\n"
    @"if(!cands.length){try{var s1=h5scan('getAppUtRes');if(s1){cands.push(s1);}}catch(e){}}\n"
    @"for(var i=0;i<cands.length;i++){var c=cands[i],app=null;\n"
    @"try{app=(c&&c.default&&c.default.app)||(c&&c.app)||null;}catch(e){}\n"
    @"if(app&&typeof app.getAppUtRes==='function'){tried=true;\n"
    @"(function(ap){Promise.resolve(ap.getAppUtRes()).then(function(x){var u=grab(x);P('UCUT src=app len='+u.length);fin(u||fu);},function(e){P('UCUT app fail');fin(fu);});})(app);\n"
    @"break;}}}}catch(e){P('UCUT ex '+String(e).slice(0,50));}\n"
    @"if(tried){return;}\n"
    @"P('UCUT url len='+fu.length);fin(fu);}\n"
    @"});}\n"
    @"function ucSign(text){return new Promise(function(resolve){try{var r=getWp();var m=r&&r(17417);if(m&&typeof m.jt==='function'){Promise.resolve(m.jt({text:text,salt:SALT})).then(function(x){var sg='';if(typeof x==='string'){sg=x;}else if(x&&typeof x.sign==='string'){sg=x.sign;}else if(x&&x.data&&typeof x.data.sign==='string'){sg=x.data.sign;}else if(x&&typeof x.output_text==='string'){sg=x.output_text;}resolve(sg);},function(e){P('UCSIGN err '+String(e).slice(0,60));resolve('');});return;}P('UCSIGN no jt');}catch(e){P('UCSIGN ex '+String(e).slice(0,60));}resolve('');});}\n"
    @"var UCPQ='uc_param_str=dsdnfrpfbivesscpgimibtbmnijblauputogpintnwktprchmtkp';\n"
    @"function ucPostQ(path,body,qs){try{var u=HOST+path+'?__t='+Date.now()+'&appId='+APP+'&kps='+encodeURIComponent(getKps())+'&requestId='+encodeURIComponent(body.requestId||'')+'&fve=2.12.1&'+UCPQ+(qs?'&'+qs:'');return fetch(u,{method:'POST',credentials:'include',headers:{'Content-Type':'application/json'},body:JSON.stringify(body)}).then(function(r){return r.json();});}catch(e){return Promise.reject(e);}}\n"
    @"function ucPost(path,body){try{return fetch(HOST+path,{method:'POST',credentials:'include',headers:{'Content-Type':'application/json'},body:JSON.stringify(body)}).then(function(r){return r.json();});}catch(e){return Promise.reject(e);}}\n"
    @"function ucRawUt(){return ucGetUt();}\n"
    @"function ucInvSign(text){return new Promise(function(resolve){try{if(typeof inv!=='function'){resolve('');return;}Promise.resolve(inv('spam.sign',{text:text,salt:SALT})).then(function(r){var o=norm(r);var sg=(o&&o.output_text)||'';P('UCSIGN ut'+(o&&o.ut?'':'')+' textLen='+text.length+' sgLen='+String(sg).length);try{window.__qkafSmp=(window.__qkafSmp||0)+1;if(sg&&window.__qkafSmp<=40){P('SIGNSMP text='+String(text).slice(0,240)+' sg='+sg);}}catch(e){}resolve(sg);},function(e){P('UCSIGN inv err '+String(e).slice(0,60));resolve('');});}catch(e){P('UCSIGN inv ex '+String(e).slice(0,60));resolve('');}});}\n"
    @"h5Signin=function(){return ucRawUt().then(function(ut){var kps=getKps(),rid=uuid();var text=kps+ut+APP+rid;P('UCSIGNIN utLen='+ut.length+' textLen='+text.length);return ucInvSign(text).then(function(sign){P('UCSIGNIN signLen='+String(sign||'').length);if(!sign){return null;}var body={kps:kps,appId:APP,requestId:rid,sign:sign};return ucPostQ('/task/triggerSignIn',body).then(function(j){if(j&&j.success===false){P('UCSIGNIN RESP code='+j.code);return {ok:false,code:j.code,j:j};}P('UCSIGNIN RESP OK');return {ok:true,j:j};},function(e){return {ok:false,code:'ERR',j:e};});});}).catch(function(e){P('UCSIGNIN_ERR '+String((e&&e.message)||e).slice(0,100));return null;});};\n"
    @"h5Trig=function(t,type){if(window.__qkafSignBad>=4){return Promise.resolve(null);}return ucRawUt().then(function(ut){var kps=getKps(),rid=uuid();var text=kps+ut+APP+t.id+type+rid;P('UCTRIG id='+t.id+' type='+type+' utLen='+ut.length+' textLen='+text.length);return ucInvSign(text).then(function(sign){if(!sign){return null;}var body={kps:kps,appId:APP,taskId:t.id,type:type,requestId:rid,sign:sign,useUtCompleteTask:false};return ucPostQ('/task/triggerTask',body).then(function(j){if(j&&j.success===false){P('UCTRIG RESP code='+j.code+' id='+t.id);window.__qkafSignBad=(window.__qkafSignBad||0)+1;return {ok:false,code:j.code,j:j};}P('UCTRIG RESP OK id='+t.id);return {ok:true,j:j};},function(e){return {ok:false,code:'ERR',j:e};});});}).catch(function(e){P('UCTRIG_ERR '+String((e&&e.message)||e).slice(0,100));return null;});};\n"
    @"function ucDumpJt(){try{var r=getWp();if(!r||!r.m){return;}var ks=Object.keys(r.m);var n=0;for(var i=0;i<ks.length&&n<8;i++){var src='';try{src=String(r.m[ks[i]]);}catch(e){continue;}var idx=src.indexOf('.jt)(');if(idx<0){idx=src.indexOf('jt)({');}if(idx>=0){n++;P('JTCALL k='+ks[i]+' '+src.slice(Math.max(0,idx-220),idx+140).replace(/\\s+/g,' '));}}P('JTCALL total='+n);}catch(e){P('JTCALL err '+String(e).slice(0,60));}}\n"
    @"function ucDumpApi(){try{var r=getWp();if(!r||!r.m){return;}var ks=Object.keys(r.m);for(var i=0;i<ks.length;i++){var src='';try{src=String(r.m[ks[i]]);}catch(e){continue;}var a=src.indexOf('triggerSignIn'),b=src.indexOf('triggerTask');if(a>=0||b>=0){var c=a>=0?a:b;P('UCAPI k='+ks[i]+' len='+src.length+' at='+c+' '+src.slice(Math.max(0,c-1600),c+1200).replace(/\\s+/g,' '));if(b>=0&&a>=0&&b-a>2000){P('UCAPI2 k='+ks[i]+' '+src.slice(Math.max(0,b-1600),b+1200).replace(/\\s+/g,' '));}}}}catch(e){P('UCAPI err '+String(e).slice(0,60));}}\n"
    @"function h5Signin(){\n"
    @"var uc=h5mod(7417),sg=h5mod(7547),http=h5mod(5228);\n"
    @"if(!uc||!sg){P('H5SIGNIN no modules');return Promise.resolve(null);} var postFn=function(u,b){if(http&&http.A&&typeof http.A.post==='function'){return http.A.post(u,b,{headers:{'Content-Type':'application/json'}});}return fetch(u,{method:'POST',credentials:'include',headers:{'Content-Type':'application/json'},body:b}).then(function(r){return r.json();});};\n"
    @"return h5ut(uc).then(function(ut){var kps=getKps(),rid=uuid();var pp={appId:APP,kps:kps,ut:ut,requestId:rid};\n"
    @"return (function(){var fn=(typeof sg.A==='function')?sg.A:(typeof sg.jt==='function'?sg.jt:null);P('SIGNFN '+(fn?'ok':'none'));return fn?Promise.resolve(fn('kps,ut,appId,requestId',pp)):null;})().then(function(sign){\n"
    @"P('H5SIGNIN signLen='+String(sign||'').length+' utLen='+ut.length);\n"
    @"if(!sign){return null;}\n"
    @"var body={kps:kps,appId:APP,requestId:rid,sign:sign};\n"
    @"return Promise.resolve(postFn(HOST+'/task/triggerSignIn',JSON.stringify(body))).then(function(j){return {ok:true,j:j};},function(e){return {ok:false,code:(e&&e.code)||'ERR',j:e};});\n"
    @"});}).catch(function(e){P('H5SIGNIN_ERR '+String((e&&e.message)||e).slice(0,80));return null;});\n"
    @"}\n"
    @"function h5Trig(t,type){\n"
    @"var uc=h5mod(7417),sg=h5mod(7547),http=h5mod(5228);\n"
    @"if(!uc||!sg){return Promise.resolve(null);} var postFn=function(u,b){if(http&&http.A&&typeof http.A.post==='function'){return http.A.post(u,b,{headers:{'Content-Type':'application/json'}});}return fetch(u,{method:'POST',credentials:'include',headers:{'Content-Type':'application/json'},body:b}).then(function(r){return r.json();});};\n"
    @"return h5ut(uc).then(function(ut){var kps=getKps(),rid=uuid();\n"
    @"var fields='kps,ut,appId,taskId,type,requestId';var vv={kps:kps,ut:ut,appId:APP,taskId:t.id,type:type,requestId:rid};\n"
    @"return (function(){var fn=(typeof sg.A==='function')?sg.A:(typeof sg.jt==='function'?sg.jt:null);P('TRIGFN '+(fn?'ok':'none'));return fn?Promise.resolve(fn(fields,vv)):null;})().then(function(sign){\n"
    @"if(!sign){return null;}\n"
    @"var body={kps:kps,appId:APP,taskId:t.id,type:type,requestId:rid,sign:sign,useUtCompleteTask:false,ext:'preExtraTaskRealNum:0'};\n"
    @"return Promise.resolve(postFn(HOST+'/task/triggerTask',JSON.stringify(body))).then(function(j){return {ok:true,code:'',j:j};},function(e){return {ok:false,code:(e&&e.code)||'ERR',j:e};});\n"
    @"});}).catch(function(e){P('H5TRIG_ERR '+String((e&&e.message)||e).slice(0,80));return null;});\n"
    @"}\n"
    @"function isCoin(){try{var h=location.href||'';var t=document.title||'';if(h.indexOf('qk_rewards_center')>=0||h.indexOf('iCPmif9IC')>=0||h.indexOf('quark_welfare_center')>=0){return true;}if(h.indexOf('quark.cn')<0&&/welfare|walfare|yuanbao|jifen|元宝/.test(h+t)&&/uc\\.cn/.test(h)){return true;}return false;}catch(e){return false;}}\n"
    @"function coinScanTasks(root,out,seen){try{if(!root||typeof root!=='object'){return;}if(Object.prototype.toString.call(root)==='[object Array]'){for(var i=0;i<root.length;i++){coinScanTasks(root[i],out,seen);}return;}if(root.id!==undefined&&root.event&&root.name&&('state' in root)){var k=String(root.id);if(!seen[k]){seen[k]=1;out.push(root);}return;}for(var kk in root){try{coinScanTasks(root[kk],out,seen);}catch(e){}}}catch(e){}}\n"
    @"\n"
    @"function ucCoinTasks(root,out,seen){try{if(!root||typeof root!=='object'){return;}if(root.taskList&&root.taskList.length){for(var i=0;i<root.taskList.length;i++){var t=root.taskList[i];if(t&&t.id&&!seen[t.id]){seen[t.id]=1;out.push(t);}}}for(var k in root){try{ucCoinTasks(root[k],out,seen);}catch(e){}}}catch(e){}}\n"
    @"function ucCoinKps(){try{var pe=performance.getEntriesByType('resource')||[];for(var i=pe.length-1;i>=0;i--){var nm=String(pe[i].name||'');if(nm.indexOf('/uclite/')>=0){var m=/[?&]kps=([^&]+)/.exec(nm);if(m&&m[1]&&m[1].length>20){return decodeURIComponent(m[1]);}}}}catch(e){}try{return getKps();}catch(e){return '';}}\n"
    @"function ucHookNet(){try{if(window.__ucafHook){return;}window.__ucafHook=1;var of=window.fetch;if(of){window.fetch=function(u,o){try{var us=String((u&&u.url)||u||'');if(o&&o.body&&/uclite|coral2/.test(us)){P('UCREQ F '+String(o.method||'GET')+' '+us.slice(0,260)+' body='+String(o.body).slice(0,1500));}}catch(e){}return of.apply(this,arguments);};}var xo=XMLHttpRequest.prototype.open,xs=XMLHttpRequest.prototype.send;XMLHttpRequest.prototype.open=function(m,u){this.__m=m;this.__u=String(u||'');return xo.apply(this,arguments);};XMLHttpRequest.prototype.send=function(b){try{if(b&&/uclite|coral2/.test(this.__u||'')){P('UCREQ X '+this.__m+' '+String(this.__u).slice(0,260)+' body='+String(b).slice(0,1500));}}catch(e){}return xs.apply(this,arguments);};}catch(e){P('HOOK err '+String(e).slice(0,60));}}\n"
    @"function ucDumpCoinWp(){try{var r=getWp();if(!r||!r.m){P('COINWP no wp');return;}var hit=0;for(var k in r.m){try{var src=String(r.m[k]);var i=src.indexOf('uclite/trigger');if(i<0){i=src.indexOf('/trigger');}if(i>=0&&hit<3){hit++;P('COINWP m'+k+' len='+src.length+' :: '+src.slice(Math.max(0,i-260),i+520).replace(/\\s+/g,' '));}}catch(e){}}P('COINWP hit='+hit);}catch(e){P('COINWP err '+String(e).slice(0,80));}}\n"
    @"function ucCoinUt(){return inv('biz.ucparams',{params:'ut'}).then(function(r){var u='';if(typeof r==='string'){u=r;}else if(r&&r.ut){u=r.ut;}try{u=decodeURIComponent(u);}catch(e){}try{if(window.ucapi&&ucapi.pluginAjax){}}catch(e){}return u||ucRawUt();}).catch(function(){return ucRawUt();});}\n"
    @"function ucCoin2Trig(t,kps,ut){var rid=uuid();kps=ucCoinKps()||kps;var appId='_dft_uclite_piggy';var MC='8ee46ec7f90543a290e8667c02c0ecb2';var text=ut+String(t.id)+'complete'+'1'+rid;P('COIN2 signTxtLen='+text.length);return ucInvSign(text).then(function(sg){var body={kps:kps,appId:appId,moduleCode:MC,useUtCompleteTask:false,publishId:t.publishId,fve:'3.9.118',tid:t.id,type:'complete',value:1,requestId:rid,sign:sg,salt:SALT};P('COIN2 trigBody tid='+t.id+' publishId='+t.publishId+' mc='+MC);var u='https://coral2.uc.cn/uclite/trigger?__t='+Date.now()+'&appId='+appId+'&kps='+encodeURIComponent(kps)+'&requestId='+rid+'&fve=3.9.118&'+UCPQ;return fetch(u,{method:'POST',credentials:'include',headers:{'Content-Type':'application/json'},body:JSON.stringify(body)}).then(function(r){return r.text();}).then(function(tx){var j=null;try{j=JSON.parse(tx);}catch(e){}P('COIN2 TRIG id='+t.id+' -> '+(j?(j.code+' '+j.success):String(tx).slice(0,160))+' prizes='+JSON.stringify((j&&j.data&&(j.data.prizes||(j.data.curTask&&j.data.curTask.prizes)))||[]).slice(0,80));try{var _tk='ucaf_c2tried_'+todayStr();var _tv=lsGet(_tk,'');if(('_'+_tv+',').indexOf(','+String(t.id)+',')<0){lsSet(_tk,_tv?(_tv+','+t.id):String(t.id));}}catch(e9){}try{if(j&&j.success){var _pz=(j.data&&(j.data.prizes||(j.data.curTask&&j.data.curTask.prizes)))||[];if(!_pz.length){var _k='ucaf_c2dead_'+todayStr();var _v=lsGet(_k,'');if(('_v'+',').indexOf(String(t.id)+',')<0){lsSet(_k,_v?(_v+','+t.id):String(t.id));}P('COIN2 no-reward id='+t.id+' -> skip today');}}}catch(e2){}if(A.c2ui){A.c2ui.msg='TRIG '+t.id+' -> '+(j?(j.code+' '+j.success):'bad');}if(!j||!j.success){try{riskCheck('coin','coin/c2trigger:'+t.id,(j&&j.code)||'',(j&&j.msg)||'');}catch(e8){}P('COIN2 STOP: non-OK resp -> cooldown 10min (risk guard)');try{lsSet('ucaf_c2_cool',String(Date.now()+600000));}catch(e){}}return j;});});}\n"
    @"function ucCoin2Claim(tids,kps,ut){var rid=uuid();kps=ucCoinKps()||kps;var appId='_dft_uclite_piggy';var MC='8ee46ec7f90543a290e8667c02c0ecb2';return ucRawUt().then(function(raw){var cs=[ut];if(raw&&raw!==ut){cs.push(raw);}if(ut){try{var e=encodeURIComponent(ut);if(e!==ut){cs.push(e);}}catch(e){}}var i=0;function step(){if(i>=cs.length){P('COIN2 CLAIM all variants invalid tids='+tids.join(','));A.c2ApiDead=1;try{if(!A.c2DomN||Date.now()-A.c2DomN>3000){A.c2DomN=Date.now();P('COIN2 接口签名被拒 -> 改走页面 DOM 领取');ucCoinDomClaim();}}catch(e){}return null;}var vi=i++;var text=appId+MC+kps+cs[vi]+rid;return ucInvSign(text).then(function(sg){var body={appId:appId,moduleCode:MC,kps:kps,tids:tids,requestId:rid,salt:SALT,sign:sg,fve:'3.9.118',publishList:[],ext:''};return fetch('https://coral2.uc.cn/uclite/batchDrawReward',{method:'POST',credentials:'include',headers:{'Content-Type':'application/json'},body:JSON.stringify(body)}).then(function(r){return r.text();}).then(function(tx){var j=null;try{j=JSON.parse(tx);}catch(e){}P('COIN2 CLAIM v'+(vi+1)+' tids='+tids.join(',')+' -> '+(j?(j.code+' '+j.success+' succ='+JSON.stringify(j.succTids||null)):String(tx).slice(0,160)));if(j&&j.success){return j;}return step();});});}return step();});}\n"
    @"var ucCoin2Run=0;\n"
    @"function ucCoinDomScan(){try{var rows=[],els=document.querySelectorAll('body *');for(var i=0;i<els.length;i++){var el=els[i];if(el.children.length>1){continue;}var tx=(el.innerText||el.textContent||'').trim();if(tx==='去完成'){var p=el.parentElement;for(var k=0;k<4&&p;k++){var pt=(p.innerText||'').replace(/\\s+/g,' ').trim();if(pt.length>8){rows.push(pt.slice(0,60));break;}p=p.parentElement;}}}var uniq=[],seen={};for(var i=0;i<rows.length;i++){if(!seen[rows[i]]){seen[rows[i]]=1;uniq.push(rows[i]);}}P('COIN2 DOM rows n='+uniq.length+' :: '+uniq.slice(0,15).join(' || '));A.c2dom=uniq.slice(0,15);}catch(e){P('COIN2 DOM scan err '+e);}}\n"
    @"function ucCoin2Dur(t,kps,ut){var rid=uuid();kps=ucCoinKps()||kps;var appId='_dft_uclite_piggy';var txt=String(kps)+decodeURIComponent(String(ut||''))+String(t.id)+rid;P('COIN2D signTxtLen='+txt.length);return ucInvSign(txt).then(function(sg){var body={appId:appId,kps:kps,tid:t.id,requestId:rid,sign:sg};var u='https://coral2.uc.cn/uclite/rewardDurationTask?__t='+Date.now()+'&appId='+appId+'&kps='+encodeURIComponent(kps)+'&requestId='+rid+'&fve=3.9.118&'+UCPQ;return fetch(u,{method:'POST',credentials:'include',headers:{'Content-Type':'application/json'},body:JSON.stringify(body)}).then(function(r){return r.text();}).then(function(tx){var j=null;try{j=JSON.parse(tx);}catch(e){}var _pz=(j&&j.data&&(j.data.prizes||(j.data.curTask&&j.data.curTask.prizes)))||[];var _st=j&&j.data&&j.data.state!==undefined?j.data.state:'?';P('COIN2D id='+t.id+' -> '+(j?(j.code+' '+j.success+' state='+_st):'nonjson')+' prizes='+JSON.stringify(_pz).slice(0,120)+' raw='+String(tx).slice(0,200));try{var _tk='ucaf_c2tried_'+todayStr();var _tv=lsGet(_tk,'');if(('_'+_tv+',').indexOf(','+String(t.id)+',')<0){lsSet(_tk,_tv?(_tv+','+t.id):String(t.id));}}catch(e1){}var won=false;try{for(var z=0;z<_pz.length;z++){if(_pz[z]&&_pz[z].win&&(_pz[z].amount||0)>0){won=true;gotAdd('c',_pz[z].amount||0);}}}catch(e2){}if(!won){try{var _k='ucaf_c2dead_'+todayStr();var _v=lsGet(_k,'');if(('_v'+',').indexOf(String(t.id)+',')<0){lsSet(_k,_v?(_v+','+t.id):String(t.id));}}catch(e3){}}return j;});});}\n"
    @"function ucCoin2(){if(window.__qkafCoin===0){P('COIN2 stopped by switch');return;}if(ucCoin2Run>=500){P('COIN2 cap reached stop');return;}var cl=0;try{cl=Number(lsGet('ucaf_c2_cool','0'))||0;}catch(e){}if(Date.now()<cl){P('COIN2 cooling until '+new Date(cl).toTimeString().slice(0,8));setTimeout(function(){try{ucCoin2();}catch(e){}},30000);return;}var lk=0;try{lk=Number(lsGet('ucaf_c2_lock','0'))||0;}catch(e){}if(Date.now()-lk<7000){setTimeout(function(){try{ucCoin2();}catch(e){}},7000);return;}try{lsSet('ucaf_c2_lock',String(Date.now()));}catch(e){}A.coin2Last=Date.now();ucCoin2Run++;var dc=0;try{dc=Number(lsGet('ucaf_c2_cnt_'+todayStr(),'0'))||0;}catch(e){}if(dc>=240){P('COIN2 daily cap 240 reached -> stop');return;}try{lsSet('ucaf_c2_cnt_'+todayStr(),String(dc+1));}catch(e){}return ucCoinUt().then(function(ut){P('COIN2 run#'+ucCoin2Run+' ut='+String(ut||'').length);var r0=uuid();var url='https://coral2.uc.cn/uclite/queryByMultiResource?__t='+Date.now()+'&entry=&evSub=uclite_fuli_index&codes=uc_piggy_limit_time%2Cuc_piggy_task_nest%2Cuc_piggy_high_value&kps='+encodeURIComponent(ucCoinKps())+'&appId=_dft_uclite_piggy&fve=3.9.118&apiVersion=2&requestId='+r0;return fetch(url,{credentials:'include'}).then(function(r){return r.text();}).then(function(tx){var jj=null;try{jj=JSON.parse(tx);}catch(e){P('COIN2 list not-json len='+String(tx).length);return null;}return jj;}).then(function(j){if(!j||!j.success){try{riskCheck('coin','coin/c2list',(j&&j.code)||'',(j&&j.msg)||'');}catch(e8){}P('COIN2 list fail '+(j?j.code:String(j)));var _lc=String(j&&j.code||'');if(/NEED_LOGIN/.test(_lc)){A.c2NF=(A.c2NF||0)+1;if(A.c2NF>=3){A.c2NF=0;try{lsSet('ucaf_c2_cool',String(Date.now()+15*60000));}catch(e){}P('COIN2 NEED_LOGIN x3 -> cool 15min');return 'done';}}else{A.c2NF=0;}return 'again';}var arr=[],seen={};ucCoinTasks(j.data,arr,seen);var vids=[],vskip=0;for(var i=0;i<arr.length;i++){var x=arr[i];if(/video_ad/.test(String(x.event||''))){vskip++;}}var ss=[];for(var i=0;i<arr.length;i++){var x=arr[i];ss.push(x.id+':'+String(x.name||'').slice(0,10)+':s'+x.state+':'+(x.progress||0)+'/'+(x.target||0)+':'+String(x.event||'').slice(0,12));}P('COIN2 tasks n='+arr.length+' vid='+vids.length+' vskip='+vskip+' :: '+ss.join(' | '));A.c2ui={n:arr.length,vid:vids.length,list:ss,ts:Date.now(),todo:0,ok:0,msg:''};var todo=[],claim=[],vdur=[];var _c2sk={};try{var _d2=lsGet('ucaf_c2tried_'+todayStr(),'');if(_d2){_d2.split(',').forEach(function(v){if(v){_c2sk[v]=1;}});}}catch(e){}for(var i=0;i<arr.length;i++){var v=arr[i];var _ev=String(v.event||''),_nm=String(v.name||'');if(taskOffed(v.id)){continue;}if(/video_ad/i.test(_ev)){if(!taskOffed(v.id)&&vdur.length<4){vdur.push(v);}continue;}if(/minigame|游戏/i.test(_ev+_nm)){continue;}if(_c2sk[String(v.id)]){continue;}var st=Number(v.state);if(st===2||v.needReceive){claim.push(v);}else if(st===0||st===1){var tg=(v.dayTimes&&v.dayTimes.target)||v.target||40;var pg=(v.dayTimes&&v.dayTimes.progress)||v.progress||0;if(pg<tg&&todo.length<10){todo.push(v);}}}P('COIN2 可试 '+todo.length+' 个(非视频/非游戏) 待领 '+claim.length+' 个');if(claim.length&&Date.now()-(A.c2ClaimT||0)>60000){A.c2ClaimT=Date.now();var tids=claim.map(function(x){return x.id;});P('COIN2 claimList tids='+tids.join(','));return ucCoin2Claim(tids,'',ut).then(function(){return 'again';});}if(claim.length){return 'wait';}if(A.c2ui){A.c2ui.todo=todo.length;A.c2ui.msg='vid='+vids.length+' todo='+todo.length+' claim='+claim.length;}if(!todo.length&&vdur.length){var v0=vdur[0];P('COIN2 时长任务试跑 id='+v0.id+' '+String(v0.name||'').slice(0,10)+' prog='+((v0.dayTimes&&v0.dayTimes.progress)||v0.progress||0)+'/'+((v0.dayTimes&&v0.dayTimes.target)||v0.target||0));A.c2ui&&(A.c2ui.msg='DUR '+v0.id);return ucCoin2Dur(v0,'',ut).then(function(){return 'again';});}if(!todo.length){P('COIN2 silent: no direct-able tasks (video skipped='+vskip+')');if(A.c2ui){A.c2ui.msg='SILENT vskip='+vskip;}return 'done';}var _dl={};try{var _dd=lsGet('ucaf_c2dead_'+todayStr(),'');if(_dd){_dd.split(',').forEach(function(v){if(v){_dl[v]=1;}});}}catch(e){}var _n0=todo.length;todo=todo.filter(function(x){return !_dl[String(x.id)];});if(todo.length<_n0){P('COIN2 dead filtered '+( _n0-todo.length)+' left='+todo.length);}if(!todo.length){P('COIN2 silent: all tasks dead/empty reward -> stop');if(A.c2ui){A.c2ui.msg='ALL DEAD';}return 'done';}todo.sort(function(x,y){return ((x.dayTimes&&x.dayTimes.progress)||0)-((y.dayTimes&&y.dayTimes.progress)||0);});var t=todo[0];P('COIN2 trigger task id='+t.id+' '+String(t.name||'').slice(0,10)+' prog='+((t.dayTimes&&t.dayTimes.progress)||t.progress||0)+'/'+((t.dayTimes&&t.dayTimes.target)||t.target||0));return ucCoin2Trig(t,'',ut).then(function(){return new Promise(function(res){setTimeout(res,(A.c2Pause||0)?(60000+Math.floor(Math.random()*60000)):(14000+Math.floor(Math.random()*16000)));});}).then(function(){A.c2N=(A.c2N||0)+1;A.c2Pause=(A.c2N%9===0);if(A.c2Pause){P('COIN2 rest break after '+A.c2N+' triggers');}return 'again';});});}).then(function(nx){if(nx==='done'){P('COIN2 finished, stop');try{ucWalletWithdraw();}catch(e){}return;}setTimeout(function(){try{ucCoin2();}catch(e){}},nx==='again'?8000:20000);}).catch(function(e){P('COIN2 err '+String((e&&e.message)||e).slice(0,100));if(ucCoin2Run<500){setTimeout(function(){try{ucCoin2();}catch(e){}},20000);}});}\n"
    @"function coinApi(){var r=getWp();if(!r){return null;}try{var t=r(1623);if(t&&typeof t.createTaskApi==='function'){return t.createTaskApi();}}catch(e){P('COIN api err '+String(e).slice(0,60));}return null;}\n"
    @"function coinCash(){try{if(lsGet('ucaf_cv_day','')===todayStr()){return;}lsSet('ucaf_cv_day',todayStr());var r=getWp();if(!r){P('CASH no wp');return;}var reqNo='ucaf-'+Date.now()+'-'+Math.floor(Math.random()*1e6);var run=function(){try{var m=r(261);if(m&&typeof m.LS==='function'){P('CASH convert start reqNo='+reqNo);Promise.resolve(m.LS({reqNo:reqNo})).then(function(x){P('CASH convert OK '+JSON.stringify(x||{}).slice(0,300));},function(e){P('CASH convert ERR '+String((e&&e.message)||JSON.stringify(e||{})).slice(0,200));});}else{P('CASH no LS');}}catch(e){P('CASH err '+String(e).slice(0,120));}};try{if(typeof r.e==='function'){Promise.resolve(r.e(520)).then(run,function(e){P('CASH chunk err '+String(e).slice(0,100));});}else{run();}}catch(e){P('CASH load err '+String(e).slice(0,100));}}catch(e){}} function doCoin(){try{ucHookNet();}catch(e){}try{if(/HtDu_n2ei|a4to5fr49tbb/.test(String(location.href||''))){if(!A.ucwdAt||Date.now()-A.ucwdAt>15000){A.ucwdAt=Date.now();ucWalletWithdraw();}}}catch(e){}\n"
    @"var C=A.coin;\n"
    @"if(!C.boot){C.boot=1;C.start=Date.now();C.tasks=[];C.ti=0;C.rep={};try{lsSet('ucaf_wfurl',String(location.href||'').split('#')[0]);}catch(e){}P('COIN BOOT url='+String(location.href||'').slice(0,120)+' title='+String((typeof document!=='undefined'&&document.title)||'').slice(0,24));}\n"
    @"if(C.done){return;}\n"
    @"if(Date.now()-C.start<6000){return;}\n"
    @"if(C.busy){if(Date.now()-C.busyAt>45000){C.busy=0;P('COIN watchdog reset');}else{return;}}\n"
    @"var wait=Date.now()-(C.last||0);\n"
    @"if(wait<(C.step?2600:0)){return;}\n"
    @"C.last=Date.now();\n"
    @"if(!C.api){C.api=coinApi();if(!C.api){C.done=1;P('COIN skip: UC元宝页无 createTaskApi，切到 uclite 直调探测');try{ucCoinDomScan();}catch(e){}ucCoin2();return;}\n"
    @"try{var svcM=h5mod(2832);var sv=svcM&&(svcM.default||svcM);var svc=sv&&sv.service;if(svc){var sc={};for(var kk in svc){if(typeof svc[kk]!=='object'){sc[kk]=svc[kk];}}P('COIN svc '+JSON.stringify(sc).slice(0,700));}}catch(e){}}\n"
    @"if(C.step===0){C.busy=1;C.busyAt=Date.now();\n"
    @"Promise.resolve(C.api.fetchTaskModule()).then(function(tm){C.busy=0;C.step=1;var arr=[];coinScanTasks(tm,arr,{});\n"
    @"P('COIN TMOD '+JSON.stringify(tm).slice(0,2600));\n"
    @"P('COIN tasks n='+arr.length+' :: '+arr.map(function(t){return t.id+':'+String(t.name||'').slice(0,10)+':s'+t.state+':'+(t.target||0)+':'+(t.taskType||'');}).slice(0,40).join(' | '));\n"
    @"var dl={};try{if(lsGet('qkcoin_dead_day','')===todayStr()){var da=lsGet('qkcoin_dead_ids','');if(da){da.split(',').forEach(function(v){if(v){dl[v]=1;}});}}}catch(e){}\n"
    @"var HD={};\n"
    @"arr=arr.filter(function(t){if(HD[String(t.id)]||dl[String(t.id)]||String(t.id)==='4801959'){return false;}if(t.event==='quark_click_event'&&/小游戏/.test(String(t.name||''))&&t.dayTimes&&(t.dayTimes.target||0)>30){return false;}var nm=String(t.name||'');if(/砸蛋|金蛋/.test(nm)&&(t.target||1)>10){return false;}var vd=(t.event==='quark_motivational_video'&&t.dayTimes&&(t.dayTimes.target||0)>0&&(t.dayTimes.progress||0)<t.dayTimes.target);if(t.state!==0&&t.state!==1&&!vd){return false;}return true;});arr.sort(function(x,y){var sx=x.state===1?0:1,sy=y.state===1?0:1;if(sx!==sy){return sx-sy;}var px=/金币|现金|提现|签到/.test(String(x.name||''))?0:1,py=/金币|现金|提现|签到/.test(String(y.name||''))?0:1;return px-py;});C.tasks=arr;C.ti=0;P('COIN queue n='+arr.length+' :: '+arr.slice(0,20).map(function(t){return t.id+':'+String(t.name||'').slice(0,12)+':s'+t.state+':'+(t.target||0)+':'+(t.taskType||'');}).join(' | '));},function(e){C.busy=0;C.step=1;try{riskCheck('coin','coin/fetchTaskModule',(e&&e.code)||'',(e&&e.message)||'');}catch(e8){}P('COIN fetchTaskModule ERR '+String((e&&e.message)||e||JSON.stringify(e)).slice(0,200));});\n"
    @"return;}\n"
    @"if(C.step!==1){return;}\n"
    @"if(C.ti>=C.tasks.length){C.done=1;C.msg='DONE 本轮结束';P('COIN DONE gain='+(C.gain||0)+' budget='+(C.budget||0));coinCash();return;}\n"
    @"var t=C.tasks[C.ti];\n"
    @"if(C.dead&&C.dead[t.id]){C.ti++;return;}\n"
    @"if(t.state===2||t.state===3){var vd2=(t.event==='quark_motivational_video'&&t.dayTimes&&(t.dayTimes.target||0)>0&&(t.dayTimes.progress||0)<t.dayTimes.target);if(!vd2){C.ti++;return;}}if(/砸蛋|金蛋/.test(String(t.name||''))&&(C.rep[t.id]||0)>=1){P('COIN skip egg done id='+t.id);C.ti++;return;}\n"
    @"if(t.event==='store'){C.ti++;return;}\n"
    @"if((C.budget||0)>=80){C.done=1;P('COIN budget reached gain='+(C.gain||0));return;}\n"
    @"if(t.taskType&&t.taskType!=='everydayTimes'&&t.taskType!=='everyday'&&t.taskType!=='newUser'&&t.taskType!=='period'&&t.state!==1){P('COIN skip id='+t.id+' type='+t.taskType+' s='+t.state);C.ti++;return;}\n"
    @"C.awarded=C.awarded||{};\n"
    @"var payload={taskId:t.id,phase:'complete',target:t.target||1,entry:t.entry||''};if(t.publishId){payload.publishId=t.publishId;}if(String(t.id)==='1786461'){payload.entry='common';payload.publishId=11318;}if(t.awardType){payload.awardType=t.awardType;}\n"
    @"if(t.state===1){if(C.awarded[t.id]){C.ti++;return;}C.awarded[t.id]=1;payload.phase='award';C.awardMode=1;}else{var cap=/金币/.test(String(t.name||''))?16:10;if((C.rep[t.id]||0)>=cap){P('COIN rep cap id='+t.id);C.ti++;return;}C.awardMode=0;}\n"
    @"C.rep[t.id]=(C.rep[t.id]||0)+1;C.budget=(C.budget||0)+1;C.busy=1;C.busyAt=Date.now();\n"
    @"Promise.resolve(C.api.trigger(payload,{})).then(function(res){C.busy=0;\n"
    @"var st=res&&res.state!==undefined?res.state:(res&&res.task?res.task.state:'?');\n"
    @"var tk=res&&res.task||{};var pr=tk.prizes||(res&&res.prizes)||[];\n"
    @"if(pr&&pr.length){try{for(var z=0;z<pr.length;z++){if(pr[z]&&pr[z].win){C.gain=(C.gain||0)+(pr[z].amount||0);gotAdd('c',pr[z].amount||0);}}}catch(e){}}\n"
    @"C.msg=payload.phase+' ok '+String(t.name||'').slice(0,12)+' state='+st;P('COIN TRIG '+payload.phase+' ok id='+t.id+' '+String(t.name||'').slice(0,12)+' -> state='+st+(tk.dayTimes?' day='+tk.dayTimes.progress+'/'+tk.dayTimes.target:'')+' prizes='+JSON.stringify(pr||[]).slice(0,120)+' raw='+JSON.stringify(res||{}).slice(0,220));\n"
    @"if(C.awardMode){C.awardMode=0;var rc=C.rep[t.id]||0;var paid=false;try{for(var pz2=0;pz2<(pr||[]).length;pz2++){var pzz=pr[pz2];if(pzz&&pzz.win&&(pzz.amount||0)>0&&(pzz.rewardType==='currency'||/coin/i.test(String(pzz.mark||''))))paid=true;}}catch(e3){}if(tk.dayTimes&&tk.dayTimes.target>=2&&tk.dayTimes.target<=30&&tk.dayTimes.progress<tk.dayTimes.target&&rc<64){C.rep[t.id]=rc+1;t.state=0;if(C.awarded){C.awarded[t.id]=0;}P('COIN requeue id='+t.id+' '+tk.dayTimes.progress+'/'+tk.dayTimes.target+' rc='+(rc+1));}else{C.ti++;}}\n"
    @"else if(tk.state===1){t.state=1;}\n"
    @"else if(tk.dayTimes&&tk.dayTimes.progress>0&&tk.dayTimes.progress<tk.dayTimes.target){P('COIN repeat id='+t.id+' '+tk.dayTimes.progress+'/'+tk.dayTimes.target);}\n"
    @"else{C.ti++;}\n"
    @"},function(e){C.busy=0;try{riskCheck('coin','coin/trigger:'+t.id,(e&&e.code)||'',(e&&e.message)||'');}catch(e8){}C.ti++;var code=(e&&e.code)||'';if(code==='TASK_NOT_FOUND'){C.dead=C.dead||{};C.dead[t.id]=1;try{lsSet('qkcoin_dead_day',todayStr());lsSet('qkcoin_dead_ids',Object.keys(C.dead).join(','));}catch(e2){}C.last=0;}P('COIN TRIG ERR id='+t.id+' '+String((e&&e.message)||JSON.stringify(e)).slice(0,180));});\n"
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
    @"\n"
    @"/* v4.10: 任务级开关 / 提现开关 */\n"
    @"function taskOffList(){try{return JSON.parse(lsGet('ucaf_taskoff','{}')||'{}')||{};}catch(e){return {};}}\n"
    @"function taskOffed(id){try{var o=taskOffList();return !!o[String(id)];}catch(e){return false;}}\n"
    @"function taskOffSet(id,off){try{if(off){A.todo=(A.todo||[]).filter(function(t){return String(t.id)!==String(id);});A.claim=(A.claim||[]).filter(function(t){return String(t.id)!==String(id);});A.busy=0;P('SWITCH task off id='+id+' -> 该任务所有动作立即停止');}var o=taskOffList();if(off){o[String(id)]=1;}else{delete o[String(id)];}lsSet('ucaf_taskoff',JSON.stringify(o));P('SWITCH task '+(off?'OFF':'ON')+' id='+id);}catch(e){}}\n"
    @"function wdOn(which){try{return lsGet('ucaf_wd_'+which,'1')==='1';}catch(e){return true;}}\n"
    @"function wdSet(which,on){try{lsSet('ucaf_wd_'+which,on?'1':'0');P('SWITCH withdraw '+which+'='+(on?'1':'0'));}catch(e){}}\n"
    @"function farmOn(){try{if(!/broccoli\\.uc\\.cn/.test(String(location.hostname||''))){return window.__qkafFarm!==0;}var v=lsGet('ucaf_off_farm','');if(v==='1'){return false;}if(v==='0'){return true;}var mem=(window.__qkafFarm===0);if(mem&&!A.swLog){A.swLog=1;P('开关核对 农场: 持久无记录 内存关 -> 以内存为准');}return !mem;}catch(e){return true;}}\n"
    @"function coinOn(){try{if(!/broccoli\\.uc\\.cn/.test(String(location.hostname||''))){return window.__qkafCoin!==0;}var v=lsGet('ucaf_off_coin','');if(v==='1'){return false;}if(v==='0'){return true;}var mem=(window.__qkafCoin===0);if(mem&&!A.swLog2){A.swLog2=1;P('开关核对 元宝: 持久无记录 内存关 -> 以内存为准');}return !mem;}catch(e){return true;}}\n"
    @"function fullOn(){try{return lsGet('ucaf_full','0')==='1';}catch(e){return false;}}\n"
    @"function speedOf(){try{var v=Number(lsGet('ucaf_speed','0'));return (v===1||v===2)?v:0;}catch(e){return 0;}}\n"
    @"function speedName(){var v=speedOf();return v===2?'极速':(v===1?'标准':'保守');}\n"
    @"function speedSet(v){try{v=Number(v)||0;if(v<0){v=0;}if(v>2){v=2;}lsSet('ucaf_speed',String(v));P('SWITCH speed='+v+'('+speedName()+')');}catch(e){}}\n"
    @"function speedGap(){var v=speedOf();return v===2?(800+Math.round(Math.random()*520)):(v===1?(2600+Math.round(Math.random()*1200)):(5200+Math.round(Math.random()*2200)));}\n"
    @"function speedGapMs(){var v=speedOf();return v===2?1.05:(v===1?3.2:6.3);}\n"
    @"function speedBatch(){var v=speedOf();return v===2?60:(v===1?150:60);}\n"
    @"function tryExtOn(){try{return lsGet('ucaf_tryext','0')==='1';}catch(e){return false;}}\n"
    @"function tryExtSet(on){try{lsSet('ucaf_tryext',on?'1':'0');P('SWITCH tryext='+(on?'1':'0'));}catch(e){}}\n"
    @"function fullSet(on){try{lsSet('ucaf_full',on?'1':'0');P('SWITCH full='+(on?'1':'0'));}catch(e){}}\n"
    @"function ucSeqNav(){try{var h=String(location.href||'');if(/vctranscode|qhtmlext|domparser|about:blank/i.test(h)){return false;}if(window.__qkafEnabled===0||lsGet('ucaf_off','0')==='1'){if(!ucSeqNav._off||Date.now()-ucSeqNav._off>600000){ucSeqNav._off=Date.now();P('SEQ skip: switch off');}return false;}if(!farmOn()&&!coinOn()){if(!ucSeqNav._off2||Date.now()-ucSeqNav._off2>600000){ucSeqNav._off2=Date.now();P('SEQ skip: 农场和元宝都关着，不跳任何页');}return false;}if(!/broccoli\\.uc\\.cn/.test(String(location.hostname||''))&&window.__nativeSW!==1){if(!ucSeqNav._nw||Date.now()-ucSeqNav._nw>600000){ucSeqNav._nw=Date.now();P('SEQ wait native switch (非农场域, 等原生下发开关)');}return false;}if(isFarm()||isCoin()){return false;}var mine=/homepage\\.ucweb\\.iphone|ucweb\\.iphone|pages\\.uc\\.cn\\/r\\/svlayer/.test(h);if(!mine){if(!ucSeqNav._t||Date.now()-ucSeqNav._t>600000){ucSeqNav._t=Date.now();P('SEQ check mine=false url='+h.slice(0,60));}return false;}var SK='ucaf_seq_'+todayStr();var sq={};try{sq=JSON.parse(lsGet(SK,'{}')||'{}')||{};}catch(e){sq={};}if(sq.jump&&Date.now()-sq.jump<20000){return true;}if(sq.farm>=1&&sq.coin>=1&&(!sq.jump||Date.now()-sq.jump>600000)){P('SEQ reset: 上次已完成超过10分钟, 新一轮 farm->coin');sq={};}if(!farmOn()){sq.farm=1;lsSet(SK,JSON.stringify(sq));}else if(!(sq.farm>=1)){sq.farm=1;sq.jump=Date.now();lsSet(SK,JSON.stringify(sq));P('SEQ -> farm');setTimeout(function(){if(window.__qkafEnabled===0){return;}try{location.href=FARM_URL;}catch(e){}},150);return true;}if(!coinOn()){sq.coin=1;lsSet(SK,JSON.stringify(sq));if(!ucSeqNav._co||Date.now()-ucSeqNav._co>600000){ucSeqNav._co=Date.now();P('SEQ coin switch off -> no walfare jump');}return true;}\n"
    @"if(!(sq.coin>=1)){sq.coin=1;sq.jump=Date.now();lsSet(SK,JSON.stringify(sq));P('SEQ -> walfare');setTimeout(function(){if(window.__qkafEnabled===0){return;}try{location.href='https://broccoli.uc.cn/apps/NKFx5XAhx/routes/walfare?webCompassApp=true&compass_params=name:uclitewelfarenew&uc_param_str=dnfrpfbivesscpgimibtbmnijblauputogpintnwktprchmtkp';}catch(e){}},150);return true;}if(sq.fix&&Date.now()-sq.fix<60000){return false;}if((sq.fixN||0)>=3){return false;}sq.fix=Date.now();sq.fixN=(sq.fixN||0)+1;if(!farmOn()){return false;}sq.farm=0;sq.jump=Date.now();lsSet(SK,JSON.stringify(sq));P('HOME no-jump detect: 停在主页未进任务页 -> force farm (fix '+sq.fixN+'/3)');setTimeout(function(){if(window.__qkafEnabled===0){return;}try{location.href=FARM_URL;}catch(e){}},150);return true;}catch(e){P('SEQ err '+String(e).slice(0,120));return false;}}\n"
    @"function ucWdTap(el){try{var ev=['pointerdown','touchstart','mousedown','pointerup','touchend','mouseup','click'];for(var i=0;i<ev.length;i++){try{var t=ev[i],o;if(t.indexOf('touch')===0){o=new TouchEvent(t,{bubbles:true,cancelable:true});}else if(t.indexOf('pointer')===0){o=new PointerEvent(t,{bubbles:true,cancelable:true});}else{o=new MouseEvent(t,{bubbles:true,cancelable:true});}el.dispatchEvent(o);}catch(e){}}try{el.click();}catch(e){}}catch(e){}}\n"
    @"function ucWdOk(){try{var t=String(document.body.innerText||'');return /提现成功|申请成功|已提交|已申请|预计.{0,6}到账|审核中|兑换成功|已兑换/.test(t);}catch(e){return false;}}\n"
    @"function ucWdAmt(){try{var els=document.querySelectorAll('button,a,div,span,p,li');for(var i=0;i<els.length&&i<2000;i++){var e=els[i];if(e.children&&e.children.length>1){continue;}var t=String(e.innerText||e.textContent||'').replace(/\\s+/g,'');if(/^(0\\.1元|0\\.10元|0\\.3元|0\\.30元)(\\D{0,6})$/.test(t)){ucWdTap(e);P('UCWD amt pick \"'+t+'\"');return true;}}}catch(e){}return false;}\n"
    @"function ucWalletWithdraw(){try{if(!wdOn('coin')){return;}if(window.__qkafCoin===0){return;}if(riskCoolLeft('coin')>0){P('UCWD skip: risk cooling');return;}var d=todayStr();var WURL='https://broccoli.uc.cn/zyxc/HtDu_n2ei/routes/a4to5fr49tbb?entry=txwx';var onw=/HtDu_n2ei|a4to5fr49tbb/.test(String(location.href||''));if(lsGet('ucaf_ucwd_'+d,'0')==='1'){return;}if(A.ucwdBusy&&Date.now()-A.ucwdBusy<12000){return;}A.ucwdBusy=Date.now();var els=document.querySelectorAll('button,a,div,span,p');var c=[],ce=[];for(var i=0;i<els.length&&i<3000;i++){var el=els[i];if(el.children&&el.children.length>1){continue;}var t=String(el.innerText||el.textContent||'').replace(/\\s+/g,'');if(!t||t.length>12){continue;}if(!/提现|兑换/.test(t)){continue;}if(/记录|规则|明细|说明|任务|额度|已提现|门槛|帮助|客服|失败|成功|进度|去完成/.test(t)){continue;}if(c.indexOf(t)<0){c.push(t);ce.push(el);}}\n"
    @"if(!ce.length){if(!A.ucwdDiag||Date.now()-A.ucwdDiag>60000){A.ucwdDiag=Date.now();var dd=[];var e2=document.querySelectorAll('button,a,div,span,p');for(var i=0;i<e2.length&&i<3000;i++){var x=e2[i];if(x.children&&x.children.length>1){continue;}var tx=String(x.innerText||x.textContent||'').replace(/\\s+/g,'');if(tx&&tx.length<=16&&/提现|余额|现金|红包|元/.test(tx)){dd.push(tx);if(dd.length>=12){break;}}}P('UCWD no button diag :: '+dd.join(' | '));}if(!onw){P('UCWD go wallet page');location.href=WURL;}return;}\n"
    @"P('UCWD candidates :: '+c.slice(0,8).join(' | '));var pick=0;for(var q=0;q<c.length;q++){if(/^(立即提现|全部提现|去提现|提现|立即兑换)$/.test(c[q])){pick=q;break;}}\n"
    @"P('UCWD click \"'+c[pick]+'\"');ucWdAmt();ucWdTap(ce[pick]);\n"
    @"var confRe=/^(确认提现|立即提现|全部提现|去提现|提现到支付宝|提现到微信|支付宝|确认|确定|立即领取|开心收下|提现)$/;\n"
    @"var step=function(tag){try{var e3=document.querySelectorAll('button,a,div,span,p');for(var k=0;k<e3.length&&k<3000;k++){var y=e3[k];if(y.children&&y.children.length>1){continue;}var ty=String(y.innerText||y.textContent||'').replace(/\\s+/g,'');if(ty&&confRe.test(ty)){P('UCWD '+tag+' \"'+ty+'\"');ucWdTap(y);return true;}}}catch(e){}P('UCWD no '+tag);return false;};\n"
    @"setTimeout(function(){step('confirm');},2300);setTimeout(function(){step('confirm2');},5000);\n"
    @"setTimeout(function(){var ok=ucWdOk();var pv=String(document.body.innerText||'').replace(/\\s+/g,' ').slice(0,200);P('UCWD result ok='+ok+' text='+pv);if(ok){try{lsSet('ucaf_ucwd_'+d,'1');}catch(e){}}A.ucwdBusy=0;},9000);\n"
    @"}catch(e){P('UCWD err '+String(e).slice(0,80));}}\n"
    @"function ucFarmWithdraw(){try{if(!wdOn('farm')){return;}if(window.__qkafFarm===0){return;}if(riskCoolLeft('farm')>0){return;}var d=todayStr();if(lsGet('ucaf_wd_'+d,'0')==='1'){return;}var _wn=Number(lsGet('ucaf_wd_n_'+d,'0'))||0;if(_wn>=2){if(!A.wdCapLog){A.wdCapLog=1;P('UCFWD cap 2/day -> stop (n='+_wn+')');}return;}var _wat=Number(lsGet('ucaf_wd_at','0'))||0;if(Date.now()-_wat<1800000){return;}\n"
    @"try{lsSet('ucaf_wd_n_'+d,String(_wn+1));lsSet('ucaf_wd_at',String(Date.now()));lsSet('ucaf_wf_at',String(Date.now()));}catch(e){}\n"
    @"P('UCFWD 打开提现页（钱包页内自动选金额/支付宝/确认）');location.href=WALLET_URL;return;\n"
    @"var els=document.querySelectorAll('button,a,div,span,p');var c=[],ce=[];for(var i=0;i<els.length&&i<3000;i++){var el=els[i];if(el.children&&el.children.length>1){continue;}var t=String(el.innerText||el.textContent||'').replace(/\\s+/g,'');if(!t||t.length>12){continue;}if(!/提现/.test(t)){continue;}if(/记录|规则|明细|说明|任务|额度|已提现|正在/.test(t)){continue;}if(c.indexOf(t)<0){c.push(t);ce.push(el);}}\n"
    @"if(!ce.length){if(!A.wdDiag){A.wdDiag=1;var dd=[];var e2=document.querySelectorAll('button,a,div,span,p');for(var i=0;i<e2.length&&i<3000;i++){var x=e2[i];if(x.children&&x.children.length>1){continue;}var tx=String(x.innerText||x.textContent||'').replace(/\\s+/g,'');if(tx&&tx.length<=18&&/提现|红包|现金|兑换/.test(tx)){dd.push(tx);if(dd.length>=12){break;}}}P('UCFWD no button diag :: '+dd.join(' | '));}return;}\n"
    @"P('UCFWD candidates :: '+c.slice(0,8).join(' | '));var pick=0;for(var q=0;q<c.length;q++){if(/^(立即提现|全部提现|去提现|提现|立即兑换)$/.test(c[q])){pick=q;break;}}\n"
    @"var hit=ce[pick];try{lsSet('ucaf_wd_n_'+d,String(_wn+1));lsSet('ucaf_wd_at',String(Date.now()));lsSet('ucaf_wf_at',String(Date.now()));}catch(e){}P('UCFWD click \"'+c[pick]+'\" #'+(_wn+1)+'/2');ucWdAmt();ucWdTap(hit);\n"
    @"var confRe=/^(确认提现|确认兑换|确认|确定|立即提现|全部提现|去提现|提现到支付宝|提现到微信|支付宝提现|支付宝|换成支付宝|同意.{0,6}|立即领取|开心收下|提现|完成)$/;\n"
    @"var step=function(tag){try{var e3=document.querySelectorAll('button,a,div,span,p,li,i');for(var k=0;k<e3.length&&k<4000;k++){var y=e3[k];var ty=String(y.innerText||y.textContent||'').replace(/\\s+/g,'');if(!ty||ty.length>10||!confRe.test(ty)){continue;}var leaf=1;if(y.children&&y.children.length){for(var c2=0;c2<y.children.length;c2++){var ct2=String(y.children[c2].innerText||'').replace(/\\s+/g,'');if(ct2&&confRe.test(ct2)){leaf=0;break;}}}if(!leaf){continue;}var rc=y.getBoundingClientRect?y.getBoundingClientRect():null;if(!rc||rc.width<6||rc.height<6){continue;}P('UCFWD '+tag+' \"'+ty+'\" @'+Math.round(rc.left)+','+Math.round(rc.top));ucWdTap(y);return true;}}catch(e){}P('UCFWD no '+tag);return false;};\n"
    @"setTimeout(function(){step('sel支付宝');},1500);setTimeout(function(){step('confirm');},2600);setTimeout(function(){step('confirm2');},4200);setTimeout(function(){step('confirm3');},6000);setTimeout(function(){step('confirm4');},8200);\n"
    @"setTimeout(function(){var ok=ucWdOk();var pv=String(document.body.innerText||'').replace(/\\s+/g,' ').slice(0,160);P('UCFWD result ui='+ok+' text='+pv);var st=Number(lsGet('ucaf_wd_at','0'))||0;req('GET','/aggregation/wallet?req_services='+encodeURIComponent('[{\"module\":\"diamond\",\"key\":\"uc-farm-wallet\"}]')).then(function(r){var done=0,amt=0;try{var ws=(r.j&&r.j.data&&r.j.data[0]&&r.j.data[0].data&&r.j.data[0].data.flowList)||[];for(var i=0;i<ws.length;i++){var w=ws[i];if(Number(w.createTime||0)>=st-8000){done=1;amt=w.amount;break;}}}catch(e){}P('UCFWD 核对: '+(done?('提现已提交 +'+amt+'分'):'流水里没看到新记录'));if(done||ok){try{lsSet('ucaf_wd_'+d,'1');}catch(e){}}}).catch(function(){P('UCFWD 核对失败(网络)');});},10000);\n"
    @"}catch(e){P('UCFWD err '+String(e).slice(0,80));}}\n"
    @"function isUcWallet(){try{var h=String(location.href||'');return /farm-wallet|Y3PLALKZ8/i.test(h)&&!/ucfarm\\/routes\\/farm/i.test(h);}catch(e){return false;}}\n"
    @"/* v4.38 农场提现改成“两段式”：农场页只负责点进钱包页，真正的选金额/支付宝/确认在钱包页里跑 */\n"
    @"function ucFarmWalletStep(){try{\n"
    @" if(window.__qkafFarm===0){return;}\n"
    @" if(!wdOn('farm')){if(!A.wfOffLog){A.wfOffLog=1;P('UCWF 提现开关关 -> 不做');}return;}\n"
    @" var d=todayStr();\n"
    @" if(!A.wfStart){var _s=Number(lsGet('ucaf_wf_at','0'))||0;A.wfStart=_s||Date.now();}\n"
    @" if(lsGet('ucaf_wd_'+d,'0')==='1'){if(!A.wfDoneLog){A.wfDoneLog=1;P('UCWF 今日已提现 -> 留在元宝页');}return;}\n"
    @" var txt=String(document.body.innerText||'').replace(/\\s+/g,' ');\n"
    @" if(/提现成功|申请成功|已提交申请|已申请提现|预计.{0,6}到账/.test(txt)){P('UCWF 页面显示已提交 -> 核对流水');ucFarmWdVerify();return;}\n"
    @" var els=document.querySelectorAll('button,a,div,span,p,li,i');\n"
    @" var want=null,wantRc=null,wantTag='';\n"
    @" function pick(re,nm){if(want){return;}for(var i=0;i<els.length&&i<4000;i++){var e=els[i];if(e.children&&e.children.length>1){continue;}var t=String(e.innerText||e.textContent||'').replace(/\\s+/g,'');if(!t||t.length>14||!re.test(t)){continue;}var rc=e.getBoundingClientRect?e.getBoundingClientRect():null;if(!rc||rc.width<6||rc.height<6){continue;}want=e;wantRc=rc;wantTag=t;return;}}\n"
    @" pick(/^(确认提现|确认兑换|确定|确认|立即提现|提现到支付宝|支付宝提现|换成支付宝|同意并提现|完成|开心收下|继续提现)$/,'confirm');\n"
    @" if(!want){pick(/^(支付宝|提现到支付宝)$/,'alipay');}\n"
    @" if(!want){var bestV=-1,bestE=null,bestT='';for(var i2=0;i2<els.length&&i2<4000;i2++){var e2=els[i2];if(e2.children&&e2.children.length>1){continue;}var t2=String(e2.innerText||e2.textContent||'').replace(/\\s+/g,'');var m2=t2.match(/^(\\d+(?:\\.\\d+)?)元$/);if(!m2){continue;}var rc2=e2.getBoundingClientRect?e2.getBoundingClientRect():null;if(!rc2||rc2.width<6||rc2.height<6){continue;}var v2=parseFloat(m2[1]);if(v2>bestV){bestV=v2;bestE=e2;bestT=t2;}}if(bestE){want=bestE;wantTag=bestT;}}\n"
    @" if(!want){pick(/^(提现|去提现|立即提现|提现到支付宝)$/,'entry');}\n"
    @" if(!want){\n"
    @"   A.wfMiss=(A.wfMiss||0)+1;\n"
    @"   if(A.wfMiss>=3){if(!A.wfNoBtnLog){A.wfNoBtnLog=1;P('UCWF 钱包页找不到提现按钮(可能已无余额) -> 回农场');}lsSet('ucaf_wd_'+d,'1');setTimeout(function(){try{location.href=FARM_URL;}catch(e){}},2000);}\n"
    @"   return;\n"
    @" }\n"
    @" A.wfMiss=0;\n"
    @" if(Date.now()-(A.wfAt||0)<2200){return;}\n"
    @" A.wfAt=Date.now();\n"
    @" A.wfN=(A.wfN||0)+1;\n"
    @" if(A.wfN>18){P('UCWF 点击次数到上限 -> 回农场核对');ucFarmWdVerify();return;}\n"
    @" P('UCWF 点击 '+wantTag+' ('+wantTag.length+'字) 第'+A.wfN+'次');\n"
    @" if(!A.wfStart){A.wfStart=Date.now();}\n"
    @" try{var ev=['pointerdown','touchstart','mousedown','pointerup','touchend','mouseup','click'];for(var q=0;q<ev.length;q++){var ty=ev[q],o;try{if(ty.indexOf('touch')===0){o=new TouchEvent(ty,{bubbles:true,cancelable:true});}else if(ty.indexOf('pointer')===0){o=new PointerEvent(ty,{bubbles:true,cancelable:true,pointerType:'touch'});}else{o=new MouseEvent(ty,{bubbles:true,cancelable:true});}}catch(e1){continue;}try{want.dispatchEvent(o);}catch(e2){}}}catch(e3){}\n"
    @"}catch(e){P('UCWF outer err '+String(e).slice(0,60));}}\n"
    @"function ucFarmWdVerify(){try{\n"
    @" var d=todayStr();var st=Number(A.wfStart||0)||(Date.now()-120000);\n"
    @" req('GET','/aggregation/wallet?req_services='+encodeURIComponent('[{\"module\":\"diamond\",\"key\":\"uc-farm-wallet\"}]')).then(function(r){\n"
    @"  var done=0,amt=0;try{var ws=(r.j&&r.j.data&&r.j.data[0]&&r.j.data[0].data&&r.j.data[0].data.flowList)||[];for(var i=0;i<ws.length;i++){var w=ws[i];if(Number(w.createTime||0)>=st-15000){done=1;amt=w.amount;break;}}}catch(e){}\n"
    @"  P('UCWF 核对: '+(done?('提现已提交 +'+amt+'分'):'流水里没看到新记录'));\n"
    @"  if(done){try{lsSet('ucaf_wd_'+d,'1');}catch(e){}setTimeout(function(){try{location.href=FARM_URL;}catch(e){}},2500);}\n"
    @" }).catch(function(){P('UCWF 核对失败(网络)');});\n"
    @"}catch(e){}}\n"
    @"function doBoot(){ucAccInit();\n"
    @"if(ucSeqNav()){return;}\n"
    @"if(isCoin()){A.phase='coin';if(!coinOn()){A.uiMsg='元宝开关已关';P('COIN switch off -> skip coin');return;}try{var SK3='ucaf_seq_'+todayStr();var sq3={};try{sq3=JSON.parse(lsGet(SK3,'{}')||'{}');}catch(e){}sq3=sq3||{};if(false&&!sq3.farm){sq3.farm=0;lsSet(SK3,JSON.stringify(sq3));P('SEQ coin visited, farm pending -> back to farm');location.href=FARM_URL;return;}P('SEQ walfare: stay on coin (no bounce to farm)');}catch(e){}P('COIN page -> switch coin probe');return;}\n"
    @"if(isFarm()&&window.__qkafFarm===0){A.phase='done';A.uiMsg='农场开关已关';if(!coinOn()){A.phase='done';A.uiMsg='两个开关都关';P('FARM switch off + coin off -> do nothing');return;}\n"
    @"P('FARM switch off -> skip farm, go coin');try{lsSet('ucaf_seq_'+todayStr(),JSON.stringify({farm:1,coin:1,wf:1,wfj:Date.now()}));}catch(e){}if(window.__qkafCoin!==0){setTimeout(function(){try{location.href='https://broccoli.uc.cn/apps/NKFx5XAhx/routes/walfare?webCompassApp=true&compass_params=name:uclitewelfarenew&uc_param_str=dnfrpfbivesscpgimibtbmnijblauputogpintnwktprchmtkp';}catch(e){}},1500);}return;}\n"
    @"if(isFarm()&&lsGet('ucaf_done_day','')===todayStr()+'|'+VER){A.phase='done';try{var SK4='ucaf_seq_'+todayStr();var sq4={};try{sq4=JSON.parse(lsGet(SK4,'{}')||'{}');}catch(e){}sq4=sq4||{};if(sq4.wf&&Date.now()-(sq4.wfj||0)<30000){return;}sq4.wf=1;sq4.wfj=Date.now();sq4.farm=1;sq4.coin=1;sq4.jump=Date.now();lsSet(SK4,JSON.stringify(sq4));try{if(riskCoolLeft('coin')>0){if(!A.doneStayLog){A.doneStayLog=1;P('FARM already done; coin cooling -> stay farm');}return;}var _wfj=Number(lsGet('ucaf_wfjump_at','0'))||0;if(Date.now()-_wfj<120000){if(!A.doneStayLog2||Date.now()-A.doneStayLog2>30000){A.doneStayLog2=Date.now();P('FARM done; jump cooldown -> stay farm');}return;}lsSet('ucaf_wfjump_at',String(Date.now()));}catch(e){}if(!coinOn()){if(!A.coinOffStay||Date.now()-A.coinOffStay>60000){A.coinOffStay=Date.now();P('FARM done; coin switch off -> stay farm (no walfare jump) v409');}return;}\n"
    @"P('FARM already done today -> auto jump walfare');setTimeout(function(){if(window.__qkafEnabled===0){return;}try{location.href='https://broccoli.uc.cn/apps/NKFx5XAhx/routes/walfare?webCompassApp=true&compass_params=name:uclitewelfarenew&uc_param_str=dnfrpfbivesscpgimibtbmnijblauputogpintnwktprchmtkp';}catch(e){}},1500);}catch(e){P('FARM already done today -> auto coin');}return;}\n"
    @"if(!A.bootLogged){A.bootLogged=1;P('BOOT url='+String(location.href||'').slice(0,150)+' title='+String((typeof document!=='undefined'&&document.title)||'').slice(0,24)+' farm='+isFarm()+' doneDay='+lsGet('ucaf_done_day',''));}\n"
    @"if(!isFarm()){\n"
    @"if(parseInt(lsGet('ucaf_back_at','0'),10)>0||hasNameBack()){A.uiMsg='任务页浏览中…';return;}\n"
    @"var hh='';try{hh=String(location.href||'');}catch(e){}\n"
    @"var hst='';try{hst=String(location.host||'');}catch(e){}\n"
    @"if((hst==='m.quark.cn'||hst==='quark.cn'||hst==='www.quark.cn'||hst==='so.quark.cn')&&lsGet('ucaf_done_day','')!==todayStr()+'|'+VER){\n"
    @"var ra=parseInt(lsGet('ucaf_redir_at','0'),10)||0;\n"
    @"if(Date.now()-ra>45000){lsSet('ucaf_redir_at',String(Date.now()));P('REDIRECT -> farm from '+hh.slice(0,70));A.uiMsg='自动进入农场…';location.href=FARM_URL;return;}\n"
    @"}\n"
    @"A.uiMsg='不在农场页(等待自动进入)';\n"
    @"return;\n"
    @"}\n"
    @"if(lsGet('ucaf_done_day','')===todayStr()+'|'+VER){A.phase='done';A.uiMsg='今日已完成(点重跑可重来)';return;}\n"
    @"var k=getKps();\n"
    @"if(k){if(!A.kpsLogged){A.kpsLogged=1;P('KPS ok len='+k.length+' src='+(A.kpsSrc||'?')+' url='+String(location.href).slice(0,160));}nextPhase('home');return;}\n"
    @"if(!A.diagDone){A.diagDone=1;P('DIAG ucapi='+(typeof window.ucapi)+' invoke='+(window.ucapi?typeof window.ucapi.invoke:'-')+' rs='+((typeof document!=='undefined'&&document.readyState)?document.readyState:'-')+' title='+String((typeof document!=='undefined'&&document.title)||'').slice(0,30));}\n"
    @"if(_uiPending){return;}\n"
    @"fetchUserInfo().then(function(o){if(o&&o.kps_wg){_kps=o.kps_wg;A.kpsSrc='account.getUserInfo';P('KPS from account.getUserInfo len='+_kps.length+' loginStatus='+(o.loginStatus===undefined?'?':o.loginStatus));}else if(A.tick%6===0){P('BOOT wait kps (getUserInfo null)');}});\n"
    @"}\n"
    @"function statGet(){var o={};try{o=JSON.parse(lsGet('ucaf_stat_'+todayStr(),'{}')||'{}')||{};}catch(e){o={};}return o;}\n"
    @"function statSave(o){try{lsSet('ucaf_stat_'+todayStr(),JSON.stringify(o));}catch(e){}}\n"
    @"function doHome(){A.busy=1;A.busyAt=Date.now();\n"
    @"req('GET','/home',null,{entry:'navi'}).then(function(r){A.busy=0;var j=r.json;if(j&&j.data&&j.data.gameInfo){var acc=j.data.gameInfo.accountInfo||{};A.left=(typeof acc.wateringLeftTimes==='number')?acc.wateringLeftTimes:-1;A.happy=(typeof acc.happyPoint==='number')?acc.happyPoint:-1;A.cost=(typeof acc.wateringCost==='number')?acc.wateringCost:-1;var _st=statGet();_st.fertBal=A.happy;_st.left=A.left;if(!(_st.fertPeak>=A.happy))_st.fertPeak=A.happy;_st.veryLast=Date.now();statSave(_st);P('HOME '+short(r)+' left='+A.left+' happy='+A.happy+' cost='+A.cost);A.uiMsg='剩余施肥'+A.left+' 肥料'+A.happy;try{var ad=(j.data.activityData)||{};var gs=[];['newUserGift','tomorrowGift','multiOpenGift'].forEach(function(k){var g=ad[k];if(!g||!g.curTask){return;}var ct=g.curTask;var ready=(String(g.status||'')==='CAN_RECEIVE')||(Number(ct.state)===2&&!g.todayReceived);gs.push({id:ct.id,name:String(ct.name||k),group:k,status:String(g.status||''),state:Number(ct.state||0),ready:!!ready});});A.gifts=gs;A.giftI=0;P('GIFTS '+gs.map(function(x){return x.id+':'+x.name.slice(0,10)+'['+x.status+(x.ready?'/可领':'')+']';}).join(' | '));}catch(e){P('GIFTS parse err '+String(e).slice(0,60));}nextPhase('water');}\n"
    @"else{P('HOME FAIL '+short(r));nextPhase('signin');}});}\n"
    @"\n"
    @"/* v4.12: 控制台面板（AntForestPort 风格：状态页=总开关/当前任务/日志/奖励，设置页=各任务与提现/跑满开关） */\n"
    @"var QUI={tab:0,open:0,sig:'',at:0};\n"
    @"function quiNow(){var nm='';try{var t=A.todo&&A.todo[A.tCur],c=A.claim&&A.claim[A.cCur];\n"
    @" if(A.phase==='complete'&&t){nm='正在做: '+String(t.name||'').slice(0,16);}\n"
    @" else if(A.phase==='award'&&c){nm='正在领: '+String(c.name||'').slice(0,16);}\n"
    @" else if(A.phase==='water'){nm='正在施肥';}\n"
    @" else if(A.phase==='tasklist'){nm='正在拉任务列表';}\n"
    @" else if(A.phase==='gift'){var gg=(A.gifts||[])[A.giftI||0];nm='正在领礼包: '+(gg?String(gg.name||'').slice(0,12):'');}\n"
    @" else if(A.phase==='signin'){nm='正在签到';}\n"
    @" else if(A.phase==='home'){nm='正在刷新农场数据';}\n"
    @" else if(A.phase==='visit'){nm='正在浏览任务页';}\n"
    @" else if(A.phase==='done'){nm='本轮已结束';}\n"
    @" else{nm='阶段: '+A.phase;}}catch(e){}\n"
    @" return nm;}\n"
    @"function quiReward(){var st={};try{st=statGet();}catch(e){}\n"
    @" var f=(st.fertGain||0)+(A.farmGain||0),w=(st.water||0)+(A.waterOk||0),c=(st.comp||0)+(A.compOk||0);\n"
    @" return '肥料 +'+f+'  任务 '+c+'  施肥 '+w;}\n"
    @"var QDR={on:0,sx:0,sy:0,ox:0,oy:0,x:0,y:0};\n"
    @"var QBT={on:0,sx:0,sy:0,ox:0,oy:0,lx:0,ly:0,moved:0};\n"
    @"function quiDragStart(e){try{var tg=e.target||null;if(tg&&tg.id==='qkuiX'){return;}if(tg&&tg.closest){var nx=tg.closest('#qkuiX');if(nx){return;}}var el=document.getElementById('qkui');if(!el){return;}var t=e.touches?e.touches[0]:e;var r=el.getBoundingClientRect();QDR.on=1;QDR.sx=t.clientX;QDR.sy=t.clientY;QDR.ox=r.left;QDR.oy=r.top;QDR.x=r.left;QDR.y=r.top;if(e.cancelable){e.preventDefault();}}catch(e2){}}\n"
    @"function quiDragMove(e){if(!QDR.on){return;}try{var el=document.getElementById('qkui');if(!el){return;}var t=e.touches?e.touches[0]:e;var x=QDR.ox+(t.clientX-QDR.sx),y=QDR.oy+(t.clientY-QDR.sy);var W=window.innerWidth||375,H=window.innerHeight||667;x=Math.max(0,Math.min(x,W-70));y=Math.max(0,Math.min(y,H-80));el.style.left=x+'px';el.style.top=y+'px';el.style.bottom='auto';QDR.x=x;QDR.y=y;if(e.cancelable){e.preventDefault();}}catch(e2){}}\n"
    @"function quiDragEnd(e){if(!QDR.on){return;}QDR.on=0;try{lsSet('ucaf_ui_pos',JSON.stringify({x:Math.round(QDR.x),y:Math.round(QDR.y)}));}catch(e2){}}\n"
    @"function quiCur(){try{var t=A.todo&&A.todo[A.tCur];return (A.phase==='complete'&&t)?t:null;}catch(e){return null;}}\n"
    @"function quiRw(t){try{var r=(t&&t.rewardItems&&t.rewardItems[0])||null;if(!r){return '';}return ' +'+(r.amount||0)+String(r.name||'肥料').slice(0,6);}catch(e){return '';}}\n"
    @"function quiProg(t){try{var d=t.dayTimes||{};return (d.progress||t.progress||0)+'/'+(d.target||t.target||0);}catch(e){return '-';}}\n"
    @"function taskDone(t){try{if(!t){return false;}var s=Number(t.state);if(s===2||s===7){return true;}var p=Number(t.progress||0),g=Number(t.target||0);if(g>0&&p>=g){return true;}var d=t.dayTimes||{};var dp=Number(d.progress||0),dg=Number(d.target||0);if(dg>0&&dp>=dg){return true;}return false;}catch(e){return false;}}\n"
    @"function quiDone(){var n=0,tot=0;try{var a=A.allTasks||[];tot=a.length;for(var i=0;i<a.length;i++){if(taskDone(a[i])){n++;}}}catch(e){}if(!tot){var s=snapGet();if(s){return s.n+'/'+s.t;}}return n+'/'+tot;}\n"
    @"function snapSave(vs){try{var n=0;for(var i=0;i<vs.length;i++){if(taskDone(vs[i])){n++;}}lsSet('ucaf_tsnap',JSON.stringify({d:todayStr(),n:n,t:vs.length}));}catch(e){}}\n"
    @"function snapGet(){try{var o=JSON.parse(lsGet('ucaf_tsnap','{}')||'{}');if(o&&o.d===todayStr()&&o.t){return o;}}catch(e){}return null;}\n"
    @"function quiETA(){\n"
    @" var leftN=0,passes=0;A.needManual=0;A.pendLeft=0;try{\n"
    @"  var a=A.allTasks||[];\n"
    @"  for(var i=0;i<a.length;i++){var t=a[i];if(!t){continue;}if(taskDone(t)){continue;}A.pendLeft=(A.pendLeft||0)+1;\n"
    @"   if(A.skipIds&&A.skipIds[t.id]){continue;}\n"
    @"   if(A.dead&&A.dead[t.id]){continue;}\n"
    @"   if(taskOffed(t.id)){continue;}\n"
    @"   var ev=String(t.event||''),nm=String(t.name||'');\n"
    @"   if(/call_app|open_app|browser_open|link_jump|uclink/i.test(ev)){A.needManual=(A.needManual||0)+1;continue;}\n"
    @"   if(/video|reward|incent|native|minigame|ad_huichuan|search_read_click/i.test(ev)){A.needManual=(A.needManual||0)+1;continue;}\n"
    @"   if(/去支付宝|淘宝|美团|快手|七猫|饿了么|飞猪|YY|点淘|头条|百度|小米|oppo|携程|拼多多|京东|抖音|唯品会|去哪儿|菜鸟|大众点评/.test(nm)){continue;}\n"
    @"   leftN++;\n"
    @"   var d=t.dayTimes||{};var p=d.progress||0,g=d.target||0;\n"
    @"   if(g>p&&g<=600){passes+=(g-p);}else{passes+=1;}\n"
    @"  }\n"
    @" }catch(e){}\n"
    @" var sec=passes*speedGapMs()+Math.floor(passes/Math.max(1,speedBatch()))*(speedOf()===0?90:3);\n"
    @" if(!leftN){return '全部跑完';}\n"
    @" var mm=Math.floor(sec/60),ss=Math.round(sec%60);\n"
    @" return (mm>0?(mm+'分'+ss+'秒'):(ss+'秒'))+'  (可自动 '+leftN+' 个 / '+passes+' 次)';\n"
    @"}\n"
    @"function quiNice(s){try{s=String(s||'');\n"
    @" if(/^(H5F|H5X|H5F_RESP|SIGNSMP|UCUT|UCTRIG|UCSIGN|UTRAW|UT |TRIG |KPS |DIAG |SIGNHUNT|ADSKIP|T0\\[|TASKS |MYBODY|BL reset|JS installed|UCAutoFarm v|SEQ |HB |SILENT)/.test(s)){return '';}\n"
    @" if(/took \\d|total \\d|\\u9636\\u6bb5\\u2192|^[A-Za-z0-9_\\-\\[\\]{}():,\\.\\/=+ ]+$/.test(s)){return '';}\n"
    @" if(!/[\\u4e00-\\u9fa5]/.test(s)){return '';}\n"
    @" s=s.replace(/^COMPLETE ok id=\\d+ /,'完成 ').replace(/^COMPLETE fail id=\\d+ /,'失败 ')\n"
    @"    .replace(/ id=\\d+/g,'').replace(/ state=\\d+/g,'').replace(/day=/g,'').replace(/utLen=\\d+ textLen=\\d+/g,'')\n"
    @"    .replace(/^PHASE -> /,'阶段→').replace(/^PHASE /,'')\n"
    @"    .replace(/^AWARD ok /,'领奖 ').replace(/^AWARD empty /,'领奖为空 ').replace(/^AWARD finished /,'领奖结束 ')\n"
    @"    .replace(/^WATER ok #/,'施肥 #').replace(/^WATER skip: /,'跳过施肥: ').replace(/^WATER DONE /,'施肥结束 ')\n"
    @"    .replace(/^SKIP low /,'跳过 ').replace(/^SKIP minigame /,'跳过小游戏 ').replace(/^SKIP no-progress /,'跳过无进展 ')\n"
    @"    .replace(/^SIGNIN /,'签到 ').replace(/^HOME /,'农场数据 ')\n"
    @"    .replace(/^SWITCH /,'开关 ').replace(/^STAT /,'统计 ').replace(/^ALL DONE /,'全部完成 ')\n"
    @"    .replace(/^COMPLETE finished /,'任务结束 ').replace(/^AD repeat /,'继续做 ').replace(/^RISK /,'风控 ');\n"
    @" s=s.replace(/\\s+/g,' ').trim();if(s.length>50){s=s.slice(0,50);}\n"
    @" return s;}catch(e){return '';}}\n"
    @"function quiEl(){var e=document.getElementById('qkui');if(!e){e=document.createElement('div');e.id='qkui';document.body.appendChild(e);}return e;}\n"
    @"function quiHide(){var e=document.getElementById('qkui');if(e){e.style.display='none';}var b=document.getElementById('qkuibtn');if(b){b.style.display='block';}QUI.open=0;}\n"
    @"function quiToggleTask(id){var off=taskOffed(id);taskOffSet(id,!off);QUI.sig='';quiPaint(true);}\n"
    @"function quiToggleWd(w){wdSet(w,!wdOn(w));QUI.sig='';quiPaint(true);}\n"
    @"function quiToggleFull(){fullSet(!fullOn());QUI.sig='';quiPaint(true);}\n"
    @"function quiMaster(){var on=(window.__qkafEnabled!==0);window.__qkafSetSwitch(on?0:1,on?0:1);P('UI master -> '+(on?'OFF':'ON'));QUI.sig='';quiPaint(true);}\n"
    @"function quiSub(which){var f=(window.__qkafFarm!==0),c=(window.__qkafCoin!==0);if(which==='farm'){f=!f;}else{c=!c;}window.__qkafSetSwitch(f,c);QUI.sig='';quiPaint(true);}\n"
    @"function quiBtn(txt,on,fn,flex){var bg=on?'#1c7c46':'#4a4a4a';return '<span onclick=\"'+fn+'\" style=\"'+(flex?'flex:1;':'')+'text-align:center;padding:6px 4px;border-radius:8px;cursor:pointer;background:'+bg+';color:#fff;font-size:12px\">'+txt+'</span>';}\n"
    @"function quiPaint(force){\n"
    @" var e=quiEl();\n"
    @" if(!QUI.open){e.style.display='none';return;}\n"
    @" e.style.display='block';\n"
    @" var sig=JSON.stringify([QUI.tab,A.phase,A.tCur,A.cCur,A.uiMsg,(window.__qkafEnabled),(window.__qkafFarm),(window.__qkafCoin),fullOn(),tryExtOn(),speedOf(),(window.__qkafUiLog||[]).length,wdOn('farm'),wdOn('coin'),(A.allTasks||[]).length]);\n"
    @" if(!force&&sig===QUI.sig){return;}\n"
    @" QUI.sig=sig;\n"
    @" var h='';\n"
    @" h+='<div id=\"qkuihead\" style=\"display:flex;align-items:center;justify-content:space-between;margin-bottom:6px;touch-action:none;cursor:move\">';\n"
    @" h+='<b style=\"font-size:13px;color:#fff\">UC极速版·农场 '+VER+'</b>';\n"
    @" h+='<span id=\"qkuiX\" ontouchstart=\"event.stopPropagation();\" ontouchend=\"event.stopPropagation();__qkQuiHide();\" onclick=\"__qkQuiHide()\" onpointerdown=\"event.stopPropagation()\" style=\"display:inline-flex;align-items:center;justify-content:center;width:44px;height:36px;margin:-9px -9px -9px 0;border-radius:10px;background:#3a3a3a;color:#fff;font-size:24px;line-height:1;cursor:pointer;-webkit-tap-highlight-color:transparent\">×</span></div>';\n"
    @" h+='<div style=\"display:flex;gap:6px;margin-bottom:8px\">';\n"
    @" h+='<span onclick=\"__qkQuiTab(0)\" style=\"flex:1;text-align:center;padding:4px;border-radius:7px;cursor:pointer;background:'+(QUI.tab===0?'#2b6cf6':'#2c2c2c')+'\">状态</span>';\n"
    @" h+='<span onclick=\"__qkQuiTab(1)\" style=\"flex:1;text-align:center;padding:4px;border-radius:7px;cursor:pointer;background:'+(QUI.tab===1?'#2b6cf6':'#2c2c2c')+'\">设置</span></div>';\n"
    @" if(QUI.tab===0){\n"
    @"   var f0=(window.__qkafFarm!==0),c0=(window.__qkafCoin!==0);\n"
    @"   h+='<div style=\"display:flex;gap:7px;margin-bottom:8px\">';\n"
    @"   h+='<div onclick=\"__qkQuiSub(\\'farm\\')\" style=\"flex:1;text-align:center;padding:11px 0;border-radius:9px;cursor:pointer;background:'+(f0?'#1c7c46':'#4a4a4a')+';font-size:15px;font-weight:600;color:#fff\">农场 '+(f0?'开':'关')+'</div>';\n"
    @"   h+='<div onclick=\"__qkQuiSub(\\'coin\\')\" style=\"flex:1;text-align:center;padding:11px 0;border-radius:9px;cursor:pointer;background:'+(c0?'#1c7c46':'#4a4a4a')+';font-size:15px;font-weight:600;color:#fff\">元宝 '+(c0?'开':'关')+'</div>';\n"
    @"   h+='</div>';\n"
    @"   var _t=quiCur();\n"
    @"   h+='<div style=\"color:#9ad;margin-bottom:2px\">当前任务: '+(_t?(String(_t.name||'').slice(0,18)+'  '+quiProg(_t)):quiNow())+'</div>';\n"
    @"   h+='<div style=\"color:#fc9;margin-bottom:2px\">完成后奖励: '+(_t?(quiRw(_t)||'—'):'—')+'   本轮用时 '+fmtDur(Date.now()-(A.t0||Date.now()))+'</div>';\n"
    @"   h+='<div style=\"color:#7f8;margin-bottom:2px\">任务进度: '+quiDone()+'（已完成/总数）</div>';\n"
    @"   var _eta=quiETA();h+='<div style=\"color:#c9f;margin-bottom:2px\">预计还需: '+_eta+(A.needManual?('  ·  需手动 '+(A.needManual)+' 个(视频/广告/外部App)'):'')+'</div>';\n"
    @"   h+='<div style=\"color:#7f8;margin-bottom:2px\">今日获得: 肥料 +'+gotGet('f')+'  ·  元宝 +'+gotGet('c')+'  ·  完成任务 '+gotGet('t')+' 个</div>';\n"
    @"   var _emc=Object.keys(awdEmptyMap()).length;\n"
    @"   if(_emc){h+='<div style=\"color:#999;margin-bottom:2px\">回传型待手动: '+_emc+' 个（领奖为空，今日已封不重试）</div>';}\n"
    @"   h+='<div style=\"color:#7f8;margin-bottom:5px\">本次已做: 任务 '+(A.compOk||0)+'  领奖 +'+((A.farmGain||0))+'  剩余施肥 '+(A.left>=0?A.left:'-')+'</div>';\n"
    @"   h+='<div style=\"color:#888;margin-bottom:2px\">实时日志（最新在最上面）</div>';\n"
    @"   var raw=window.__qkafUiLog||[],lines=[];\n"
    @"   for(var z=raw.length-1;z>=0&&lines.length<14;z--){var qq=quiNice(raw[z]);if(qq){lines.push(qq);}}\n"
    @"   h+='<div id=\"__qkafLogBox\" style=\"background:#000;border-radius:7px;padding:5px;height:132px;overflow:auto;color:#9d9;font:10px/1.45 -apple-system;white-space:pre-wrap\">';\n"
    @"   for(var i=0;i<lines.length;i++){h+=String(lines[i]).replace(/[<>&]/g,'')+'\\n';}\n"
    @"   if(!lines.length){h+='<span style=\"color:#666\">等待任务日志…</span>';}\n"
    @"   h+='</div>';\n"
    @"   setTimeout(function(){try{var b=document.getElementById('__qkafLogBox');if(b){b.scrollTop=0;}}catch(e){}},0);\n"
    @" }else{\n"
    @"   h+='<div style=\"display:flex;gap:6px;margin-bottom:6px\">'+quiBtn('提现·农场 '+(wdOn('farm')?'开':'关'),wdOn('farm'),\"__qkQuiWd('farm')\",1)+quiBtn('提现·元宝 '+(wdOn('coin')?'开':'关'),wdOn('coin'),\"__qkQuiWd('coin')\",1)+'</div>';\n"
    @"   h+='<div style=\"display:flex;gap:6px;margin-bottom:8px\">'+quiBtn('跑满日上限 '+(fullOn()?'开':'关'),fullOn(),\"__qkQuiFull()\",1)+'<span style=\"flex:1;color:#777;font-size:10px;padding:4px\">开=打到当日上限(慢速3-5s)</span></div>';\n"
    @"   h+='<div style=\"display:flex;gap:6px;margin-bottom:8px\">'+quiBtn('速度 '+speedName(),speedOf()>0,\"__qkQuiSpeed()\",1)+'<span style=\"flex:1;color:#777;font-size:10px;padding:4px\">保守≈6s/次(稳) 标准≈3s 极速≈1s(险)</span></div>';\n"
    @"   h+='<div style=\"display:flex;gap:6px;margin-bottom:8px\">'+quiBtn('试外部任务 '+(tryExtOn()?'开':'关'),tryExtOn(),\"__qkQuiExt()\",1)+'<span style=\"flex:1;color:#777;font-size:10px;padding:4px\">开=去淘宝/支付宝/美团类各静默试1次</span></div>';\n"
    @"   h+='<div style=\"display:flex;gap:6px;margin-bottom:8px\">'+quiBtn('重跑今日',0,\"__qkQuiRerun()\",1)+'<span style=\"flex:1;color:#777;font-size:10px;padding:4px\">清当日完成标记，从头再跑</span></div>';\n"
    @"   h+='<div style=\"color:#888;margin:2px 0 4px\">任务开关（点一下关/开）</div>';\n"
    @"   var ts=(A.allTasks||[]).slice(0,40);\n"
    @"   for(var k=0;k<ts.length;k++){var tk=ts[k];var off=taskOffed(tk.id);\n"
    @"     h+='<div onclick=\"__qkQuiTask('+tk.id+')\" style=\"display:flex;justify-content:space-between;padding:4px;border-bottom:1px solid #2c2c2c;cursor:pointer\">';\n"
    @"     h+='<span style=\"color:'+(off?'#777':'#ddd')+';max-width:150px;overflow:hidden;white-space:nowrap\">'+String(tk.name||'').slice(0,12)+'</span>';\n"
    @"     h+='<span style=\"color:'+(off?'#f66':'#5f5')+'\">'+(off?'关':'开')+'</span></div>';}\n"
    @"   if(!ts.length){h+='<div style=\"color:#777\">暂无任务列表</div>';}\n"
    @" }\n"
    @" e.innerHTML=h;\n"
    @" e.style.cssText='position:fixed;left:6px;bottom:66px;width:246px;max-height:64vh;overflow:auto;background:rgba(16,16,16,.96);color:#eee;font:12px/1.6 -apple-system,sans-serif;border-radius:12px;padding:9px;z-index:2147483000;box-shadow:0 3px 14px rgba(0,0,0,.6)';\n"
    @" try{var _pz=JSON.parse(lsGet('ucaf_ui_pos','null'));if(_pz&&typeof _pz.x==='number'){e.style.left=_pz.x+'px';e.style.top=_pz.y+'px';e.style.bottom='auto';QDR.x=_pz.x;QDR.y=_pz.y;}}catch(e2){}\n"
    @" var _hd=document.getElementById('qkuihead');if(_hd&&!_hd.__qkDrag){_hd.__qkDrag=1;_hd.addEventListener('touchstart',quiDragStart,{passive:false});_hd.addEventListener('mousedown',quiDragStart,false);}\n"
    @"}\n"
    @"function quiInit(){try{\n"
    @" if(window.__qkQuiInit){return;}window.__qkQuiInit=1;\n"
    @" document.addEventListener('touchmove',quiDragMove,{passive:false});\n"
    @" document.addEventListener('touchend',quiDragEnd,false);\n"
    @" document.addEventListener('mousemove',quiDragMove,false);\n"
    @" document.addEventListener('mouseup',quiDragEnd,false);\n"
    @" window.__qkQuiHide=quiHide;\n"
    @" window.__qkQuiTab=function(t){QUI.tab=t;QUI.sig='';quiPaint(true);};\n"
    @" window.__qkQuiTask=quiToggleTask;\n"
    @" window.__qkQuiWd=quiToggleWd;\n"
    @" window.__qkQuiFull=quiToggleFull;\n"
    @" window.__qkQuiExt=function(){tryExtSet(!tryExtOn());QUI.sig='';quiPaint(true);};\n"
    @" window.__qkQuiSpeed=function(){speedSet((speedOf()+1)%3);QUI.sig='';quiPaint(true);};\n"
    @" window.__qkQuiRerun=function(){try{window.__qkafReset&&window.__qkafReset();}catch(e){}QUI.sig='';quiPaint(true);};\n"
    @" window.__qkQuiMaster=quiMaster;\n"
    @" window.__qkQuiSub=quiSub;\n"
    @" var b=document.getElementById('qkuibtn');\n"
    @" if(!b){b=document.createElement('div');b.id='qkuibtn';b.innerHTML='控';b.style.cssText='position:fixed;left:8px;bottom:70px;width:52px;height:52px;border-radius:26px;background:rgba(43,108,246,.94);color:#fff;font:600 20px/52px -apple-system;text-align:center;z-index:2147483000;box-shadow:0 3px 10px rgba(0,0,0,.5)';b.onclick=function(){if(QBT.moved){QBT.moved=0;return;}QUI.open=1;b.style.display='none';QUI.sig='';quiPaint(true);};\n"
    @" try{var _bp=JSON.parse(lsGet('ucaf_btn_pos','null')||'null');if(_bp&&typeof _bp.x==='number'&&typeof _bp.y==='number'){b.style.left=_bp.x+'px';b.style.top=_bp.y+'px';b.style.bottom='auto';}}catch(e){}\n"
    @" b.addEventListener('touchstart',function(e){var t=e.touches?e.touches[0]:e;var r=b.getBoundingClientRect();QBT.on=1;QBT.sx=t.clientX;QBT.sy=t.clientY;QBT.ox=r.left;QBT.oy=r.top;QBT.lx=r.left;QBT.ly=r.top;QBT.moved=0;},{passive:true});\n"
    @" b.addEventListener('touchmove',function(e){if(!QBT.on){return;}var t=e.touches?e.touches[0]:e;var dx=t.clientX-QBT.sx,dy=t.clientY-QBT.sy;if(Math.abs(dx)+Math.abs(dy)>8){QBT.moved=1;}if(!QBT.moved&&Math.abs(dx)+Math.abs(dy)<8){return;}var W=window.innerWidth||375,H=window.innerHeight||667;var x=Math.max(0,Math.min(QBT.ox+dx,W-56)),y=Math.max(0,Math.min(QBT.oy+dy,H-90));b.style.left=x+'px';b.style.top=y+'px';b.style.bottom='auto';QBT.lx=x;QBT.ly=y;if(e.cancelable){e.preventDefault();}},{passive:false});\n"
    @" b.addEventListener('touchend',function(){if(!QBT.on){return;}QBT.on=0;if(QBT.moved){try{lsSet('ucaf_btn_pos',JSON.stringify({x:QBT.lx,y:QBT.ly}));P('BTN moved to '+Math.round(QBT.lx)+','+Math.round(QBT.ly));}catch(e){}return;}QBT.moved=0;QUI.open=1;b.style.display='none';QUI.sig='';quiPaint(true);},false);\n"
    @" document.body.appendChild(b);}\n"
    @" b.style.display='block';\n"
    @"}catch(e){}}\n"
    @"function doWater(){if(!farmOn()){P('SWITCH farm off -> water skipped');nextPhase('signin');return;}try{if(lsGet('ucaf_fertdone_'+todayStr(),'')==='1'&&lsGet('ucaf_fert2_'+todayStr(),'')!=='1'){lsDel('ucaf_fertdone_'+todayStr());P('WATER fertdone from old version cleared (允许重新施肥)');}}catch(e){}try{if(lsGet('ucaf_fertdone_'+todayStr(),'')==='1'){P('WATER skip: 今日施肥领奖已完成，不再重复施肥');nextPhase('signin');return;}}catch(e){}if(Date.now()-A.last<700+Math.random()*500){return;}\n"
    @"var _wc=Number(lsGet('qkwcnt_'+todayStr(),'0'))||0;\n"
    @"if(lsGet('qkfertzero_'+todayStr(),'')==='1'){if(!A.wzLog||Date.now()-A.wzLog>600000){A.wzLog=Date.now();P('WATER skip: 今日已确认领不到肥料，不再施肥');}nextPhase('signin');return;}\n"
    @"if(_wc+ (A.waterAll||0) >= (window.__qkafWaterCap||30)){P('WATER skip: 今日施肥已达上限 '+(window.__qkafWaterCap||30)+' (今日已计 '+_wc+' 本轮 '+A.waterAll+')');nextPhase('signin');return;}\n"
    @"if(A.left<=0){P('WATER DONE left=0 ok='+A.waterOk+' batch='+A.waterThisRound+'/'+A.waterTarget+' -> signin');nextPhase('signin');return;}\n"
    @"if(A.happy>=0&&A.cost>0&&A.happy<A.cost){P('WATER DONE no fert happy='+A.happy+' cost='+A.cost+' -> signin');nextPhase('signin');return;}\n"
    @"if(A.waterThisRound>=A.waterTarget){P('WATER batch done '+A.waterThisRound+'/'+A.waterTarget+' total='+A.waterAll+' -> signin/tasklist');nextPhase('signin');return;}\n"
    @"if(A.waterAll+(Number(lsGet('qkwcnt_'+todayStr(),'0'))||0)>=30){P('WATER DONE cap30 total='+A.waterAll+' today='+((Number(lsGet('qkwcnt_'+todayStr(),'0'))||0)+A.waterAll));nextPhase('signin');return;}\n"
    @"A.busy=1;A.busyAt=Date.now();A.last=Date.now();\n"
    @"req('POST','/watering',{appId:APP,kps:getKps(),requestId:uuid(),waterTimes:1},null).then(function(r){A.busy=0;var j=r.json;\n"
    @"if(j&&j.success){A.waterOk++;A.waterAll++;A.waterThisRound++;A.left--;if(A.cost>0){A.happy-=A.cost;}P('WATER ok #'+A.waterAll+' batch='+A.waterThisRound+'/'+A.waterTarget+' left='+A.left+' happy='+A.happy);try{lsSet('qkwcnt_'+todayStr(),String((Number(lsGet('qkwcnt_'+todayStr(),'0'))||0)+1));}catch(e){}}\n"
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
    @"function ucSkipLow(t){try{if(!t){return false;}var ev=String(t.event||'');var nm=String(t.name||'');var url=String(t.url||'https://');var why='';if(/call_app|open_app|browser_open|link_jump/.test(ev)){why='需跳App/外部页('+ev+')';}else if(/video_ad|baba_farm_video|video/i.test(ev)){var _vn=(A.vidTry&&A.vidTry[t.id])||0;if(_vn>=2){why='视频类静默失败'+_vn+'次('+ev+')';}}else if(/^uclink:/i.test(url)){why='uclink跳转';}else if(/alipays|snssdk|kwai|meituan|dianping|ele\\.me|jd\\.com|pinduoduo|taobao|tmall|\\.1688\\.com/i.test(url)){why='跳外部App';}else if(/去支付宝|支付宝|美团|快手|七猫|饿了么|飞猪|YY|淘宝|点淘|大众点评|菜鸟|头条|百度|猫耳|小米|oppo|携程|拼多多|京东|抖音|唯品会|去哪儿/i.test(nm)){why='外部App任务';}if(why){var _ext=/外部|跳App|call_app|uclink/i.test(why);if(_ext&&tryExtOn()&&!(A.extDone&&A.extDone[t.id])){try{if(A.skipIds){A.skipIds[t.id]=0;}}catch(e){A.skipIds={};}A.extMark=A.extMark||{};if(!A.extMark[t.id]){A.extMark[t.id]=1;P('EXT try id='+t.id+' '+nm.slice(0,14)+' ('+why+')');}return false;}A.skipIds=A.skipIds||{};if(!A.skipIds[t.id]){A.skipIds[t.id]=1;A.skipped=A.skipped||[];A.skipped.push({n:nm.slice(0,12),id:t.id,why:why});P('SKIP low id='+t.id+' '+nm.slice(0,14)+' ('+why+')');}return true;}}catch(e){}return false;}\n"
    @"function ucSkipMini(t){try{if(t&&(t.id==4802776||/minigame/i.test(String(t.event||'')))){if(String(t.id)!=='4802776'&&tryExtOn()&&!(A.extDone&&A.extDone[t.id])){A.extMark=A.extMark||{};if(!A.extMark[t.id]){A.extMark[t.id]=1;P('EXT try minigame id='+t.id+' '+String(t.name||'').slice(0,14));}return false;}A.skipIds=A.skipIds||{};if(!A.skipIds[t.id]){A.skipIds[t.id]=1;A.skipped=A.skipped||[];A.skipped.push({n:String(t.name||'').slice(0,14),id:t.id,why:'小游戏组跳过'});P('SKIP minigame id='+t.id+' '+String(t.name||'').slice(0,14)+' (斗地主组跳过)');}return true;}}catch(e){}return false;}\n"
    @"function doGift(){\n"
    @"try{\n"
    @"if(!farmOn()){P('SWITCH farm off -> gift skipped');nextPhase('tasklist');return;}\n"
    @"var list=(A.gifts||[]).filter(function(g){return g.ready&&!(A.giftDone&&A.giftDone[g.id]);});\n"
    @"if(!list.length){P('GIFT none ready');nextPhase('tasklist');return;}\n"
    @"if((A.giftI||0)>=list.length){P('GIFT done n='+list.length+' -> tasklist');nextPhase('tasklist');return;}\n"
    @"var g=list[A.giftI||0];\n"
    @"if(Date.now()-(A.last||0)<600){A.progT=setTimeout(doGift,400);return;}\n"
    @"A.last=Date.now();A.busy=1;A.busyAt=Date.now();\n"
    @"trigH5({id:g.id,name:g.name},'complete').then(function(res){\n"
    @" if(!res){A.busy=0;P('GIFT H5 模块不可用 -> 跳过礼包');nextPhase('tasklist');return;}\n"
    @" var j=res.j||{};var ok=!!j.success;\n"
    @" if(ok){A.busy=0;A.giftDone=A.giftDone||{};A.giftDone[g.id]=1;var pl=(j.data&&j.data.prizes)||[];var pf=prizeFert(pl);if(pf){gotAdd('f',pf);}gotAdd('t',1);\n"
    @"  P('GIFT ok id='+g.id+' '+String(g.name||'').slice(0,12)+' +'+(pf||0)+' 肥料');A.giftI=(A.giftI||0)+1;A.progT=setTimeout(doGift,1200);return;}\n"
    @" P('GIFT complete fail id='+g.id+' code='+(j.code||'')+' -> 试 award');\n"
    @" trigH5({id:g.id,name:g.name},'award').then(function(r2){A.busy=0;\n"
    @"  var j2=(r2&&r2.j)||{};var ok2=!!j2.success;\n"
    @"  if(ok2){A.giftDone=A.giftDone||{};A.giftDone[g.id]=1;var pl2=(j2.data&&j2.data.prizes)||[];var pf2=prizeFert(pl2);if(pf2){gotAdd('f',pf2);}gotAdd('t',1);P('GIFT award ok id='+g.id+' +'+(pf2||0)+' 肥料');}\n"
    @"  else{P('GIFT fail id='+g.id+' code='+(j2.code||''));A.giftDone=A.giftDone||{};A.giftDone[g.id]=1;}\n"
    @"  A.giftI=(A.giftI||0)+1;A.progT=setTimeout(doGift,1200);\n"
    @" }).catch(function(e){A.busy=0;P('GIFT award err '+String(e).slice(0,60));A.giftI=(A.giftI||0)+1;A.progT=setTimeout(doGift,1200);});\n"
    @"}).catch(function(e){A.busy=0;P('GIFT err '+String(e).slice(0,60));nextPhase('tasklist');});\n"
    @"}catch(e){A.busy=0;P('GIFT outer err '+String(e).slice(0,60));nextPhase('tasklist');}\n"
    @"}\n"
    @"function doTasklist(){if(farmOn()&&!A.giftTried&&((A.gifts||[]).some(function(g){return g.ready&&!(A.giftDone&&A.giftDone[g.id]);}))){A.giftTried=1;P('PHASE skip -> gift 礼包');nextPhase('gift');return;}if(farmOn()&&!A.progTried){A.progTried=1;P('PHASE skip -> prog fast lane');nextPhase('prog');return;}if(!farmOn()){A.busy=0;P('SWITCH farm off -> tasklist skipped');nextPhase('award');return;}A.busy=1;A.busyAt=Date.now();\n"
    @"req('GET','/task/queryTaskList',null,null).then(function(r){A.busy=0;var j=r.json;var vs=(j&&j.data&&j.data.values)||[];\n"
    @"if(!vs.length){P('TASKS empty '+short(r));nextPhase('done');return;}\n"
    @"var todo=[],claim=[],vdur=[];var st={};var ui=[];\n"
    @"for(var i=0;i<vs.length;i++){var t=vs[i];var s=String(t.state);st[s]=(st[s]||0)+1;\n"
    @"ui.push({n:String(t.name||''),s:t.state,p:t.progress,t:t.target});if(ucSkipMini(t)){continue;}if(Number(t.state)===0&&ucSkipLow(t)){continue;}\n"
    @"if(t.state===1){if(!(A.skipIds&&A.skipIds[t.id])&&!(A.claimed&&A.claimed[t.id])&&!taskOffed(t.id)&&!awdEmptyHas(t.id))claim.push(t);}\n"
    @"else if(t.state===0){if(t.event!=='store'&&!(A.skipIds&&A.skipIds[t.id])&&!taskOffed(t.id)){if(/progressive/i.test(String(t.event||''))||(t.dayTimes&&t.dayTimes.target>=100)){A._late=(A._late||[]);A._late.push(t);}else{todo.push(t);}}}}if(A._late&&A._late.length){todo=todo.concat(A._late);A._late=[];}\n"
    @"var ss=[];for(var k in st){ss.push(k+':'+st[k]);}\n"
    @"P('TASKS n='+vs.length+' states='+ss.join(',')+' todo='+todo.length+' claim='+claim.length+' round='+(A.cycle||0)+' skipped='+((A.skipped&&A.skipped.length)||0));\n"
    @"if(todo.length===0&&claim.length===0){P('TASKS no more todo/claim, skipped='+JSON.stringify((A.skipped||[]).map(function(x){return x.n;})).slice(0,180));var un=[];for(var ui2=0;ui2<vs.length;ui2++){var tv=vs[ui2];if(taskDone(tv)){continue;}if(Number(tv.state)===1){continue;}un.push(tv.id+':'+String(tv.name||'').slice(0,16)+':s'+tv.state+':'+String(tv.event||'').slice(0,18)+':'+(tv.progress||0)+'/'+(tv.target||0));}P('TASKS unfinished :: '+un.slice(0,20).join(' | '));P('任务扫描完成: 共'+vs.length+'个，已完成'+((function(){var n=0;for(var z2=0;z2<vs.length;z2++){if(taskDone(vs[z2])){n++;}}return n;})())+'个，真正未完成'+(un.length)+'个');}\n"
    @"A.allTasks=vs;A.uiTasks=ui;snapSave(vs);\n"
    @"for(var q=0;q<todo.length&&q<40;q++){P('T0['+q+'] id='+todo[q].id+' ev='+todo[q].event+' '+String(todo[q].name||'').slice(0,18)+' p='+todo[q].progress+'/'+todo[q].target);}\n"
    @"for(var q2=0;q2<claim.length;q2++){setClaimable(claim[q2]);}\n"
    @"A.todo=todo;A.tCur=0;A.cCur=0;nextPhase('complete');});}\n"
    @"\n"
    @"function doProg(){\n"
    @"A.todo=(A.todo||[]).filter(function(t){return !taskOffed(t.id);});if(!A.todo.length){A.busy=0;P('SWITCH 任务全被关闭 -> skip prog');nextPhase('tasklist');return;}\n"
    @"if(!farmOn()){A.busy=0;P('SWITCH farm off -> prog skipped');nextPhase('tasklist');return;}\n"
    @"if(A.progDone){nextPhase('tasklist');return;}\n"
    @"if(Date.now()-(A.last||0)<700){A.progT=setTimeout(doProg,400);return;}\n"
    @"A.last=Date.now();A.busy=1;A.busyAt=Date.now();\n"
    @"req('GET','/task/queryTaskList',null,null).then(function(r){A.busy=0;\n"
    @"var vs=(r.json&&r.json.data&&r.json.data.values)||[];\n"
    @"if(!vs.length){P('PROG list empty -> tasklist');A.progDone=1;nextPhase('tasklist');return;}\n"
    @"var todo=[];\n"
    @"for(var i=0;i<vs.length;i++){var t=vs[i];if(Number(t.state)!==0){continue;}\n"
    @" if(/call_app|open_app|browser_open|link_jump|uclink|novel|book|read|^link$/i.test(String(t.event||''))){continue;}\n"
    @" if(A.dead&&A.dead[t.id]){continue;}\n"
    @" if(taskOffed(t.id)){continue;}\n"
    @" var d0=t.dayTimes||{};var p0=Number(d0.progress||t.progress||0),g0=Number(d0.target||t.target||0);\n"
    @" if(!(g0>p0)){continue;}\n"
    @" todo.push(t);\n"
    @" if(/video|ad_|browse/i.test(String(t.event||''))){P('PROG incl 视频/广告 id='+t.id+' '+String(t.name||'').slice(0,12)+' '+p0+'/'+g0+' ev='+String(t.event||''));}}\n"
    @"if(!todo.length){P('PROG none left -> tasklist');A.progDone=1;nextPhase('tasklist');return;}\n"
    @"A.progTodo=todo;A.progI=0;A.progCnt={};A.progN=0;A.progGot=0;A.progNoRw={};\n"
    @"var ds=todo.map(function(x){var d1=x.dayTimes||{};return x.id+':'+String(x.name||'').slice(0,8)+' '+(d1.progress||0)+'/'+(d1.target||0);});\n"
    @"P('PROG start n='+todo.length+' :: '+ds.join(' | '));\n"
    @"A.progT=setTimeout(progStep,600);}).catch(function(e){A.busy=0;P('PROG list err '+String(e).slice(0,80));nextPhase('tasklist');});\n"
    @"}\n"
    @"function progStep(){\n"
    @"try{\n"
    @"if(A.phase!=='prog'){A.progT=0;return;}\n"
    @"if(!farmOn()||A.progDone){nextPhase('tasklist');return;}\n"
    @"if(riskCoolLeft('farm')>0){P('PROG risk cooling -> tasklist');nextPhase('tasklist');return;}\n"
    @"if(A.busy&&Date.now()-(A.busyAt||0)>40000){A.busy=0;P('PROG busy reset');}\n"
    @"var t=(A.progTodo||[])[A.progI||0];\n"
    @"if(!t){P('PROG all done n='+A.progN+' rewarded='+A.progGot+' -> tasklist');A.progDone=1;nextPhase('tasklist');return;}\n"
    @"A.progCnt=A.progCnt||{};\n"
    @"if((A.progCnt[t.id]||0)>=520){P('PROG cap id='+t.id);A.progI=(A.progI||0)+1;A.progT=setTimeout(progStep,200);return;}\n"
    @"A.busy=1;A.busyAt=Date.now();A.progN=(A.progN||0)+1;\n"
    @"trigH5(t,'complete').then(function(res){A.busy=0;\n"
    @"if(!res){A.h5Miss=(A.h5Miss||0)+1;P('PROG H5 模块不可用 x'+A.h5Miss+' id='+t.id);\n"
    @" if(A.h5Miss>=2){A.h5Miss=0;A.progDone=1;if(!needH5Reload('prog')){nextPhase('tasklist');}return;}\n"
    @" A.progT=setTimeout(progStep,4000);return;}\n"
    @"A.h5Miss=0;\n"
    @"var j=res.j,cur=j&&j.data&&j.data.curTask,nx=j&&j.data&&j.data.nextTask;\n"
    @"var pl=(j&&j.data&&j.data.prizes)||[];\n"
    @"if(!res.ok){\n"
    @" if(/SIGN/i.test(String(res.code||''))){A.sigSw=(A.sigSw||0)+1;\n"
    @"   if(!needH5Reload('sign')){P('SIGN_INVALID 且刷页被节流 -> 转 tasklist');A.busy=0;nextPhase('tasklist');return;}\n"
    @"   try{for(var _uk in utCache){utCache[_uk]='';}}catch(e){}A.signVar=((A.signVar||0)+1)%4;try{lsSet('ucaf_utvar',String(A.signVar));}catch(e){}\n"
    @"   P('PROG SIGN_INVALID -> ut v'+A.signVar+' 重试 ('+A.sigSw+'/3)');\n"
    @"   if(A.sigSw>=3){P('PROG 签名连续失败 -> 停止 prog，转 tasklist');A.sigSw=0;A.busy=0;nextPhase('tasklist');return;}\n"
    @"   A.busy=0;A.progT=setTimeout(progStep,1200);return;}\n"
    @" A.sigSw=0;\n"
    @" if(riskClassify&&riskClassify(res.code,'',false)){try{riskCheck('farm','prog/'+t.id,res.code,'',false);}catch(e){}\n"
    @"   var _sp=speedOf();if(_sp>0){speedSet(_sp-1);}P('RISK prog id='+t.id+' code='+res.code+' -> 降档到 '+speedName()+' 并停 prog');A.busy=0;nextPhase('tasklist');return;}\n"
    @" A.progFail=(A.progFail||0)+1;\n"
    @" if(A.progFail>=3){P('PROG fail x'+A.progFail+' last='+res.code+' -> tasklist');A.busy=0;nextPhase('tasklist');return;}\n"
    @" P('PROG fail id='+t.id+' code='+res.code);A.busy=0;A.progT=setTimeout(progStep,1500);return;}\n"
    @"A.progFail=0;A.progCnt[t.id]=(A.progCnt[t.id]||0)+1;\n"
    @"var d2=cur&&cur.dayTimes?cur.dayTimes:{};var pr=Number(d2.progress||0),tg=Number(d2.target||0);\n"
    @"var rw='';try{if(nx&&nx.rewardItems&&nx.rewardItems[0]){rw=' +'+nx.rewardItems[0].amount+String(nx.rewardItems[0].name||'').slice(0,4);}}catch(e0){}\n"
    @"if(pl.length){A.progGot=(A.progGot||0)+1;var _pf=prizeFert(pl);if(_pf){gotAdd('f',_pf);}var _pc=prizeCoin(pl);if(_pc){gotAdd('c',_pc);}gotAdd('t',1);}\n"
    @"A.progNoRw=A.progNoRw||{};\n"
    @"if(!pl.length&&!rw){A.progNoRw[t.id]=(A.progNoRw[t.id]||0)+1;\n"
    @" if(A.progNoRw[t.id]>=3){A.dead=A.dead||{};A.dead[t.id]=1;P('DEAD no-reward id='+t.id+' '+String(t.name||'').slice(0,12)+' -> skip today');A.progI=(A.progI||0)+1;A.progT=setTimeout(progStep,300);return;}}\n"
    @"else{A.progNoRw[t.id]=0;}\n"
    @"P('PROG '+t.id+' '+String(t.name||'').slice(0,10)+' '+pr+'/'+tg+rw);\n"
    @"if(tg>0&&pr>=tg){P('PROG done id='+t.id+' '+pr+'/'+tg);A.progI=(A.progI||0)+1;}\n"
    @"if(A.progN%50===0){P('PROG pause 3s after '+A.progN+' (anti-risk)');A.progT=setTimeout(progStep,3000+Math.round(Math.random()*2000));return;}\n"
    @"if(A.progN%speedBatch()===0){var _wc=speedOf()===0?(60000+Math.round(Math.random()*60000)):3000;P('PROG batch rest '+Math.round(_wc/1000)+'s @speed='+speedName());A.progT=setTimeout(progStep,_wc);return;}\n"
    @"A.progT=setTimeout(progStep,speedGap());}).catch(function(e){A.busy=0;P('PROG err '+String(e).slice(0,80));setTimeout(progStep,2000);});\n"
    @"}catch(e){A.busy=0;P('PROG outer err '+String(e).slice(0,80));nextPhase('tasklist');}\n"
    @"}\n"
    @"function ownTrig(t,type){\n"
    @"return getUtFor(A.signVar).then(function(ut){var rid=uuid();var txt=getKps()+ut+APP+t.id+type+rid;\n"
    @"return signText(txt).then(function(sg){if(!sg){return {ok:false,code:'NO_SIGN',j:null};}\n"
    @"return req('POST','/task/triggerTask',{kps:getKps(),appId:APP,taskId:t.id,type:type,requestId:rid,salt:SALT,sign:sg},null).then(function(r){return {ok:!!(r.json&&r.json.success),code:(r.json&&r.json.code)||'',j:r.json,raw:r};});});});\n"
    @"}\n"
    @"function trigH5(t,type){\n"
    @"return h5Trig(t,type).then(function(res){\n"
    @" if(!res){return null;}\n"
    @" var j=res.j||null;var ok=!!(j&&j.success);\n"
    @" return {ok:ok,code:(j&&j.code)||'',j:j,raw:{status:200,json:j,raw:''}};\n"
    @"}).catch(function(e){P('TRIGH5 err '+String((e&&e.message)||e).slice(0,60));return null;});\n"
    @"}\n"
    @"function needH5Reload(tag){\n"
    @" try{var last=Number(lsGet('ucaf_h5reload','0'))||0;if(Date.now()-last<180000){P('H5RELOAD skip (3min throttle) tag='+tag);return false;}\n"
    @" lsSet('ucaf_h5reload',String(Date.now()));}catch(e){}\n"
    @" P('H5RELOAD 签名模块不可用 -> 刷新页面重取 tag='+tag);\n"
    @" setTimeout(function(){try{location.reload();}catch(e){}},2500);\n"
    @" return true;\n"
    @"}\n"
    @"function trig(t,type){\n"
    @"return h5Trig(t,type).then(function(res){\n"
    @"if(res){if(!A.h5Used){A.h5Used=1;P('TRIG via H5 module (first)');}return {ok:!!res.ok,code:res.code||'',j:res.j,raw:{status:200,json:res.j,raw:''}};}\n"
    @"P('TRIG H5 unavailable -> own sign');\n"
    @"return ownTrig(t,type);\n"
    @"});}\n"
    @"function doComplete(){if(A.tCur>=A.todo.length){P('COMPLETE finished ok='+A.compOk+' fail='+A.compFail);nextPhase('award');return;}\n"
    @"var dl=(/progressive/i.test(String((A.todo[A.tCur]||{}).event||''))?750+Math.random()*600:(A.adActive?1400+Math.random()*900:(700+Math.random()*500)));if(A.compOk>0&&A.compOk%25===0&&Date.now()-A.last<dl){} if(Date.now()-A.last<dl){return;}\n"
    @"var t=A.todo[A.tCur];A.last=Date.now();A.busy=1;A.busyAt=Date.now();\n"
    @"trig(t,'complete').then(function(res){A.busy=0;var j=res.j;var cur=j&&j.data&&j.data.curTask;\n"
    @"if(res.ok){A.compOk++;A.tCur++;if(fullOn()){A.last=Date.now()+400+Math.random()*400;}if(A.compOk%50===0){A.last=Date.now()+2500+Math.random()*2000;P('PACING pause 2.5-4.5s after '+A.compOk+' tasks (anti-risk)');}\n"
    @"var st=cur?cur.state:'?';var _nx=j&&j.data&&j.data.nextTask;var _rw='';try{if(_nx&&_nx.rewardItems&&_nx.rewardItems[0]){_rw=' +'+_nx.rewardItems[0].amount+String(_nx.rewardItems[0].name||'').slice(0,4);}}catch(e0){}P('COMPLETE ok id='+t.id+' '+String(t.name||'').slice(0,14)+' state='+st+(cur&&cur.dayTimes?' day='+cur.dayTimes.progress+'/'+cur.dayTimes.target:'')+_rw);var _pl=(j&&j.data&&j.data.prizes)||[];if(_pl.length){var _pf2=prizeFert(_pl);if(_pf2){gotAdd('f',_pf2);}var _pc2=prizeCoin(_pl);if(_pc2){gotAdd('c',_pc2);}gotAdd('t',1);}\n"
    @"var _hasRw=!!(_pl.length||_rw);A.noRw=A.noRw||{};if(_hasRw){A.noRw[t.id]=0;}else{A.noRw[t.id]=(A.noRw[t.id]||0)+1;if(A.noRw[t.id]>=3){A.skipIds=A.skipIds||{};A.skipIds[t.id]=1;A.dead=A.dead||{};A.dead[t.id]=1;A.skipped=A.skipped||[];A.skipped.push({n:String(t.name||'').slice(0,14),id:t.id,why:'连3次零奖励'});P('DEAD no-reward id='+t.id+' '+String(t.name||'').slice(0,14)+' -> skip today (saves '+(cur&&cur.dayTimes?((cur.dayTimes.target||0)-(cur.dayTimes.progress||0)):0)+' calls)');}}\n"
    @"var _pr=cur&&cur.dayTimes?cur.dayTimes.progress:((cur&&cur.progress)||0);var _tg=cur&&cur.dayTimes?cur.dayTimes.target:((cur&&cur.target)||0);var _st=cur?cur.state:-1;var _same=(!cur)||(_st===0&&_pr<=0)||(_st===0&&A.noProgPrev&&A.noProgPrev[t.id]===_pr);A.noProgPrev=A.noProgPrev||{};if(_same){A.noProg=A.noProg||{};A.noProg[t.id]=(A.noProg[t.id]||0)+1;}else{A.noProgPrev[t.id]=_pr;A.noProg[t.id]=0;}if(_same&&A.noProg[t.id]>=2){A.skipIds=A.skipIds||{};A.skipIds[t.id]=1;A.skipped=A.skipped||[];A.skipped.push({n:String(t.name||'').slice(0,14),id:t.id,why:'no-progress/需真实操作'});P('SKIP no-progress id='+t.id+' '+String(t.name||'').slice(0,14));}if(cur&&(cur.state===3||(cur.state===0&&!(cur.dayTimes&&cur.dayTimes.progress>0)))){A.skipIds=A.skipIds||{};A.skipIds[t.id]=1;A.skipped=A.skipped||[];A.skipped.push({n:String(t.name||'').slice(0,14),id:t.id,why:'state'+cur.state});P('COMPLETE no-repeat -> skip id='+t.id+' state='+cur.state);}\n"
    @"if(cur&&cur.state===1){setClaimable(t);}\n"
    @"if(cur&&cur.dayTimes&&cur.dayTimes.target>0){var last=A.adProg[t.id]||0;var pr=cur.dayTimes.progress||0;A.adCnt[t.id]=(A.adCnt[t.id]||0)+1;A.adActive=/video|ad_|browse|reward/i.test(String(t.event||''))||/广告|视频/.test(String(t.name||''));var _isP=/progressive/i.test(String(t.event||''));A.progTry=A.progTry||{};var _cap=_isP?((fullOn()||_rw)?520:8):(fullOn()?400:60);if(pr>last&&pr<cur.dayTimes.target&&Number(cur.state)!==2&&A.adCnt[t.id]<_cap){A.adProg[t.id]=pr;A.todo.push(t);P('AD repeat id='+t.id+' '+String(t.name||'').slice(0,12)+' '+pr+'/'+cur.dayTimes.target+' (queued)');}else if(Number(cur.state)===2&&pr<cur.dayTimes.target){A.adProg[t.id]=pr;A.skipIds=A.skipIds||{};A.skipIds[t.id]=1;A.skipped=A.skipped||[];A.skipped.push({n:String(t.name||'').slice(0,14),id:t.id,why:'今日已领 '+pr+'/'+cur.dayTimes.target});P('AD done-today id='+t.id+' '+String(t.name||'').slice(0,12)+' state=2(今日已领) '+pr+'/'+cur.dayTimes.target+' -> skip');}else{A.adProg[t.id]=pr;if(_isP&&pr<cur.dayTimes.target){A.skipIds=A.skipIds||{};A.skipIds[t.id]=1;A.skipped=A.skipped||[];A.skipped.push({n:String(t.name||'').slice(0,14),id:t.id,why:'长期累计任务 '+pr+'/'+cur.dayTimes.target+' 本轮试 '+_cap+' 次后跳过'});P('AD skip-long id='+t.id+' '+pr+'/'+cur.dayTimes.target+' (长期任务,本轮跳过)');}else{P('AD stop id='+t.id+' pr='+pr+'/'+cur.dayTimes.target+' cnt='+(A.adCnt[t.id]||0));}}}}\n"
    @"else if(res.code.indexOf('SIGN')>=0&&A.signVar<3){A.signVar++;lsSet('ucaf_utvar',String(A.signVar));P('SIGN_INVALID -> switch ut variant '+A.signVar+' (retry same task)');}\n"
    @"else{try{if(/video/i.test(String(t.event||''))){A.vidTry=A.vidTry||{};A.vidTry[t.id]=(A.vidTry[t.id]||0)+1;}}catch(e9){}try{riskCheck('farm','farm/complete:'+t.id,res.code,(res.j&&res.j.msg)||'');}catch(e8){}A.compFail++;A.tCur++;if(A.extMark&&A.extMark[t.id]){A.extDone=A.extDone||{};A.extDone[t.id]=1;A.skipIds=A.skipIds||{};A.skipIds[t.id]=1;A.skipped=A.skipped||[];A.skipped.push({n:String(t.name||'').slice(0,14),id:t.id,why:'外部任务静默失败 '+res.code});P('EXT fail id='+t.id+' '+String(t.name||'').slice(0,12)+' code='+res.code+' -> skip today');}A.skipIds=A.skipIds||{};A.skipIds[t.id]=1;A.skipped=A.skipped||[];A.skipped.push({n:String(t.name||'').slice(0,14),id:t.id,why:res.code});P('COMPLETE fail id='+t.id+' '+String(t.name||'').slice(0,14)+' code='+res.code+' '+short(res.raw));}});}\n"
    @"function doAward(){A.claim=(A.claim||[]).filter(function(t){return !taskOffed(t.id);});if(A.cCur>=A.claim.length){P('AWARD finished ok='+A.claimOk+' fail='+A.claimFail+' waterRound='+(A.cycle||0)+' taskRound='+(A.rounds||0));var g2=(A.farmGain||0);var lg=A.lastGain||0;var work=(A.compOk||0)+(A.claimOk||0);if((A.cycle||0)<8&&g2>lg){A.lastGain=g2;A.cycle=(A.cycle||0)+1;A.waterTarget=(A.waterTarget||2)+1;A.waterThisRound=0;P('AWARD got fert +'+(g2-lg)+' total='+g2+' -> next water batch target='+A.waterTarget+' round='+A.cycle);nextPhase('home');return;}if((A.rounds||0)<(fullOn()?80:3)&&work>(A.lastWork||0)){A.lastWork=work;A.rounds=(A.rounds||0)+1;P('AWARD refresh tasklist round='+A.rounds+' (no new fert)');nextPhase('tasklist');return;}if((A.left||0)>0&&(A.waterAll||0)<30&&(A.cycle||0)<12){A.cycle=(A.cycle||0)+1;A.waterTarget=(A.waterTarget||2)+1;if(A.waterTarget>8){A.waterTarget=8;}A.waterThisRound=0;P('AWARD no-claim but continue water: target='+A.waterTarget+' total='+A.waterAll+'/30 left='+A.left+' round='+A.cycle);nextPhase('home');return;}try{lsSet('ucaf_fertdone_'+todayStr(),'1');lsSet('ucaf_fert2_'+todayStr(),'1');}catch(e){}try{lsSet('qkfertzero_'+todayStr(),'1');}catch(e){}\n"
    @"P('AWARD stop loop: no more fert to claim (waterAll='+A.waterAll+' left='+A.left+')');nextPhase('vidfarm');return;}\n"
    @"if(Date.now()-A.last<1800+Math.random()*1500){return;}\n"
    @"var t=A.claim[A.cCur];A.last=Date.now();A.busy=1;A.busyAt=Date.now();\n"
    @"trig(t,'award').then(function(res){A.busy=0;var j=res.j;\n"
    @"if(res.ok){A.cCur++;var pz='';var pl=[];try{pl=(j&&j.data&&j.data.prizes)||[];for(var pi=0;pi<pl.length;pi++){var ri=pl[pi]&&pl[pi].rewardItem;if(ri&&ri.amount){A.farmGain=(A.farmGain||0)+ri.amount;if(ri.mark==='point'||/肥料|fert/i.test(String(ri.name||''))){gotAdd('f',ri.amount);}}}pz=JSON.stringify(pl).slice(0,140);}catch(e){}if(pl.length){A.claimOk++;A.claimed=A.claimed||{};A.claimed[t.id]=1;P('AWARD ok id='+t.id+' '+String(t.name||'').slice(0,14)+' prizes='+pz);}else{A.claimEmpty=(A.claimEmpty||0)+1;A.skipIds=A.skipIds||{};A.skipIds[t.id]=1;awdEmptyAdd(t.id);A.skipped=A.skipped||[];A.skipped.push({n:String(t.name||'').slice(0,14),id:t.id,why:'award empty'});\n"
    @"       var _em=Object.keys(awdEmptyMap()).length;P('AWARD 领奖为空 id='+t.id+' '+String(t.name||'').slice(0,14)+' -> 今日不再重试(共'+_em+'个回传型任务需手动)');}}\n"
    @"else if(res.code.indexOf('SIGN')>=0&&A.signVar<3){A.signVar++;lsSet('ucaf_utvar',String(A.signVar));P('SIGN_INVALID(award) -> switch ut variant '+A.signVar);}\n"
    @"else{try{riskCheck('farm','farm/award:'+t.id,res.code,(res.j&&res.j.msg)||'');}catch(e8){}A.claimFail++;A.cCur++;A.skipIds=A.skipIds||{};A.skipIds[t.id]=1;A.skipped=A.skipped||[];A.skipped.push({n:String(t.name||'').slice(0,14),id:t.id,why:'award '+res.code});P('AWARD fail id='+t.id+' '+String(t.name||'').slice(0,14)+' code='+res.code+' '+short(res.raw));}});}\n"
    @"function doVidFarm(){if(1){try{var _vt=[];var _l=(A.allTasks||[]);for(var _i=0;_i<_l.length;_i++){var _t=_l[_i];if((_t.state===0||_t.state==='0')&&/video|ad_|reward|incent|native/i.test(String(_t.event||''))){_vt.push(String(_t.name||'').slice(0,10));}}if(_vt.length){P('广告/视频任务还剩 '+_vt.length+' 个，插件不再自动点广告（会反复弹窗）；要拿奖励请手动完成: '+_vt.slice(0,6).join('/'));}}catch(e){}if(!A.silentLog){A.silentLog=1;P('SILENT mode: 不再点广告，视频任务走接口直调');}nextPhase('done');return;}try{\n"
    @"  /* v3.96 农场看视频/看广告任务专用阶段：反复点任务行或「看广告领奖」气泡，最多 14 次 */\n"
    @"  if(window.__qkafEnabled===0){return;}\n"
    @"  if(window.__qkafFarm===0){P('VIDFARM skip: farm switch off');nextPhase('drawgift');return;}\n"
    @"  if(riskCoolLeft('farm')>0){P('VIDFARM skip: farm risk cooling');nextPhase('drawgift');return;}\n"
    @"  var day=todayStr(),n=Number(lsGet('ucaf_vf_n_'+day,'0'))||0;\n"
    @"  if(n>=14){P('VIDFARM cap 14 -> done (n='+n+')');nextPhase('drawgift');return;}\n"
    @"  if(A.vfNext&&Date.now()<A.vfNext){return;}\n"
    @"  var rows=[];\n"
    @"  try{rows=farmRowPick();}catch(e){rows=[];}\n"
    @"  var bubb=0;\n"
    @"  try{\n"
    @"    var els=document.querySelectorAll('div,span,p,a,button');\n"
    @"    for(var i=0;i<els.length&&i<2500;i++){\n"
    @"      var e0=els[i];\n"
    @"      if(e0.children&&e0.children.length>4){continue;}\n"
    @"      var tx0=String(e0.innerText||e0.textContent||'').replace(/\\s+/g,'');\n"
    @"      if(tx0&&tx0.length<26&&/看广告领奖|看视频领|看广告赚|看视频赚肥料/.test(tx0)){bubb++;if(bubb>=2){break;}}\n"
    @"    }\n"
    @"  }catch(e){}\n"
    @"  if(!rows.length&&!bubb){\n"
    @"    A.vfMiss=(A.vfMiss||0)+1;\n"
    @"    if(A.vfMiss>=3){P('VIDFARM no candidates x'+A.vfMiss+' -> done');nextPhase('drawgift');return;}\n"
    @"    A.vfNext=Date.now()+15000;return;\n"
    @"  }\n"
    @"  A.vfMiss=0;\n"
    @"  lsSet('ucaf_vf_n_'+day,String(n+1));\n"
    @"  A.vfNext=Date.now()+24000+Math.floor(Math.random()*8000);\n"
    @"  var prog='';\n"
    @"  try{if(rows.length){prog=rows[0][2];}}catch(e){}\n"
    @"  P('VIDFARM try #'+(n+1)+'/14 rows='+rows.length+' bubb='+bubb+' ['+prog.slice(0,26)+']');\n"
    @"  try{farmAdStep();}catch(e){}\n"
    @"  setTimeout(function(){try{\n"
    @"    if(window.__qkafEnabled===0){return;}\n"
    @"    var tx=String(document.body.innerText||'').replace(/\\s+/g,' ');\n"
    @"    var adOn=/(^|[^a-z])广告[^a-z]|跳过|残忍离开|观看视频/.test(tx)&&tx.length<900;\n"
    @"    if(adOn){P('VIDFARM ad opened');return;}\n"
    @"    var bs=document.querySelectorAll('div,span,a,button'),got=0;\n"
    @"    for(var i=0;i<bs.length&&i<3000;i++){\n"
    @"      var t=String(bs[i].innerText||bs[i].textContent||'').replace(/\\s+/g,'');\n"
    @"      if(t==='立即领取'||t==='领取'||t==='开始观看'||t==='去观看'||t==='观看视频'||t==='点击领取'){\n"
    @"        try{ucAdFire(bs[i]);}catch(e){}got++;if(got>=2){break;}\n"
    @"      }\n"
    @"    }\n"
    @"    if(got){P('VIDFARM overlay claim x'+got);}else{\n"
    @"      A.vfNoAd=(A.vfNoAd||0)+1;\n"
    @"      if(A.vfNoAd>=4&&!A.vfNoAdLog){A.vfNoAdLog=1;P('VIDFARM noad x'+A.vfNoAd+' body='+tx.slice(0,70));}\n"
    @"    }\n"
    @"  }catch(e){}},3500);\n"
    @"}catch(e){P('VIDFARM err '+String(e).slice(0,80));}}\n"
    @"function doDrawGift(){A.busy=1;A.busyAt=Date.now();var tt='TOMORROW_GIFT';\n"
    @"ucRawUt().then(function(ut){var rid=uuid();var txt=getKps()+ut+APP+rid+tt;return ucInvSign(txt).then(function(sg){if(!sg){return {ok:false,code:'NO_SIGN'};}var body={kps:getKps(),appId:APP,requestId:rid,taskType:tt,salt:SALT,sign:sg};return ucPostQ('/task/drawCustomTaskAward',body).then(function(j){return {ok:!!(j&&j.success),code:(j&&j.code)||'',j:j};});});}).then(function(res){A.busy=0;if(res.ok){P('DRAWGIFT ok '+(res.j?JSON.stringify(res.j).slice(0,160):''));}else if(res.code==='NOT_BEGIN'){P('DRAWGIFT skip: 明日礼包今日已领/未开始(NOT_BEGIN)');}else{P('DRAWGIFT fail '+res.code+' '+(res.j?JSON.stringify(res.j).slice(0,160):''));}nextPhase('visit');}).catch(function(e){A.busy=0;P('DRAWGIFT err '+String(e).slice(0,80));nextPhase('visit');});\n"
    @"}\n"
    @"function visitable(t){if(!t||!t.url){return false;}var u=String(t.url);if(u.indexOf('quark_baba_farm')>=0){return false;}return u.indexOf('http://')===0||u.indexOf('https://')===0;}\n"
    @"function getVisited(){var o=null;try{o=JSON.parse(lsGet('ucaf_visited','null'));}catch(e){}if(!o||o.day!==todayStr()||!o.ids){o={day:todayStr(),ids:[]};}return o;}\n"
    @"function saveVisited(o){lsSet('ucaf_visited',JSON.stringify(o));}\n"
    @"function doVisit(){\n"
    @"if(A.busy){return;}\n"
    @"var v=getVisited();\n"
    @"if(v.ids.length>=6){P('VISIT daily cap 6 reached');nextPhase('done');return;}\n"
    @"for(var i=0;i<A.allTasks.length;i++){var t=A.allTasks[i];if(t.state!==0){continue;}if(!visitable(t)){continue;}if(ucSkipMini(t)||ucSkipLow(t)){continue;}if(/z\\.toutiao|toutiao\\.com|snssdk|taobao\\.com|tmall\\.com|pinduoduo|jd\\.com|1688\\.com|weibo\\.|alipay|meituan|dianping|ele\\.me|kwai|douyin/i.test(String(t.url||''))){continue;}if(v.ids.indexOf(String(t.id))>=0){continue;}\n"
    @"v.ids.push(String(t.id));saveVisited(v);\n"
    @"A.busy=1;A.busyAt=Date.now();\n"
    @"lsSet('ucaf_back_at',String(Date.now()+14000));lsSet('ucaf_back_url',location.href);\n"
    @"try{window.name='__qkaf|'+(Date.now()+14000)+'|'+location.href;}catch(e){}\n"
    @"P('VISIT #'+v.ids.length+' id='+t.id+' '+String(t.name||'').slice(0,16)+' url='+String(t.url).slice(0,100));\n"
    @"location.href=t.url;return;}\n"
    @"P('VISIT none left');\n"
    @"nextPhase('done');\n"
    @"}\n"
    @"function doDone(){try{farmAdStep();}catch(e){}try{if(isFarm()){setTimeout(function(){try{ucFarmWithdraw();}catch(e){}},2000);}}catch(e){}if(A.uiMsg!=='今日已完成'){A.uiMsg='今日已完成';}lsSet('ucaf_done_day',todayStr()+'|'+VER);\n"
    @"if(!A.doneLogged){A.doneLogged=1;var _ds=statGet();_ds.fertGain=(_ds.fertGain||0)+(A.farmGain||0);_ds.water=(_ds.water||0)+(A.waterOk||0);_ds.comp=(_ds.comp||0)+(A.compOk||0);_ds.claim=(_ds.claim||0)+(A.claimOk||0);_ds.runs=(_ds.runs||0)+1;statSave(_ds);P('STAT 今日统计: 施肥 '+_ds.water+' 次 | 领肥料 +'+_ds.fertGain+' | 完成任务 '+_ds.comp+' | 领奖 '+_ds.claim+' | 肥料余额 '+(_ds.fertBal||'-')+' | 剩余施肥 '+(_ds.left||'-'));var ttt=Date.now()-(A.t0||Date.now());P('ALL DONE waterOk='+A.waterOk+' compOk='+A.compOk+'/'+A.compFail+' claimOk='+A.claimOk+'/'+A.claimFail+' totalTime='+fmtDur(ttt)+' ('+Math.round(ttt/1000)+'s)');}\n"
    @"if(!A.jumpAt){A.jumpAt=Date.now();try{var SK2='ucaf_seq_'+todayStr();var sq2={};try{sq2=JSON.parse(lsGet(SK2,'{}')||'{}');}catch(e){}sq2=sq2||{};if(!sq2.wf||Date.now()-(sq2.wfj||0)>20000){sq2.farm=1;sq2.coin=1;sq2.wf=1;sq2.wfj=Date.now();sq2.jump=Date.now();lsSet(SK2,JSON.stringify(sq2));if(!coinOn()){P('SEQ farm done -> coin switch off, stay');return;}var _jn=0;try{_jn=Number(lsGet('ucaf_jn_'+todayStr(),'0'))||0;}catch(e){}if(_jn>=3){P('SEQ 今日农场/元宝已互跳'+_jn+'次 -> 停在本页不再跳');return;}try{lsSet('ucaf_jn_'+todayStr(),String(_jn+1));}catch(e){}P('SEQ farm done -> open walfare in 3s (第'+(_jn+1)+'次)');setTimeout(function(){if(window.__qkafEnabled===0){return;}try{location.href='https://broccoli.uc.cn/apps/NKFx5XAhx/routes/walfare?webCompassApp=true&compass_params=name:uclitewelfarenew&uc_param_str=dnfrpfbivesscpgimibtbmnijblauputogpintnwktprchmtkp';}catch(e){}},3000);}}catch(e){}}}\n"
    @"window.__qkafSetSwitch=function(f,c){f=f?1:0;c=c?1:0;window.__nativeSW=1;if(/broccoli\\.uc\\.cn/.test(String(location.hostname||''))){window.__qkafSW=1;try{lsSet('ucaf_off_farm',f?'0':'1');lsSet('ucaf_off_coin',c?'0':'1');}catch(e){}}var was=window.__qkafEnabled;window.__qkafFarm=f;window.__qkafCoin=c;window.__qkafEnabled=(f||c)?1:0;if(window.__qkafEnabled===0){A.busy=0;}if(was!==window.__qkafEnabled||window.__swLastF!==f||window.__swLastC!==c){window.__swLastF=f;window.__swLastC=c;P('SWITCH farm='+(f?'on':'off')+' coin='+(c?'on':'off'));}};window.__qkafSetEnabled=function(v){v=v?1:0;window.__qkafSetSwitch(v,v);};\n"
    @"window.__qkafReset=function(){P('RESET');A.phase='boot';A.tick=0;A.busy=0;A.tCur=0;A.cCur=0;A.todo=[];A.claim=[];A.allTasks=[];A.uiTasks=[];A.uiMsg='';A.waterOk=0;A.compOk=0;A.compFail=0;A.claimOk=0;A.claimFail=0;A.waterFail=0;lsDel('ucaf_done_day');lsDel('ucaf_visited');};\n"
    @"window.__qkafRiskReset=function(){try{var s=riskState();s.cool={farm:0,coin:0,all:0};s.strike=0;s.reason='';riskSave(s);A.rcJumpAt=0;P('RISK manual reset (cool cleared)');}catch(e){}};\n"
    @"window.__qkafUI=function(){try{\n"
    @"if(isCoin()){\n"
    @"var C=A.coin||{};var en=(window.__qkafEnabled===0?'[关]':'[开]');\n"
    @"var cs='UC极速版·元宝 '+VER+' '+en+'\\n';\n"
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
    @"if(A.c2ui){cs+='-- UCLITE直调 -- n='+A.c2ui.n+' vid='+A.c2ui.vid+' todo='+A.c2ui.todo+'\\n';cs+='最近: '+String(A.c2ui.msg||'').slice(0,46)+'\\n';}if(A.c2dom&&A.c2dom.length){for(var di=0;di<A.c2dom.length&&di<6;di++){cs+='  · '+String(A.c2dom[di]).slice(0,34)+'\\n';}}else if(A.c2dom&&A.c2dom.length){cs+='-- 页面任务行 -- '+A.c2dom.length+'\\n';}\n"
    @"if(!ct.length&&!A.c2ui){cs+='(尚未获取任务列表)\\n';}\n"
    @"if(C.msg){cs+='最近: '+String(C.msg).slice(0,40)+'\\n';}\n"
    @"return cs;\n"
    @"}\n"
    @"if(!isFarm()){return '';}\n"
    @"var ph={boot:'启动检测',home:'读取农场',water:'施肥',signin:'签到',tasklist:'获取任务',complete:'做任务',award:'领取奖励',drawgift:'明日礼包',visit:'浏览任务',done:'今日完成',coin:'金币任务'};\n"
    @"var s='UC极速版·农场 '+VER+' 肥'+(window.__qkafFarm===0?'关':'开')+'/元'+(window.__qkafCoin===0?'关':'开')+'\\n';\n"
    @"s+='风控: '+riskUI()+'\\n';\n"
    @"s+='阶段: '+(ph[A.phase]||A.phase)+'  轮次: '+(A.cycle||0)+'\\n';\n"
    @"s+='已用时间: '+fmtDur(Date.now()-(A.t0||Date.now()))+'  当前阶段耗时: '+fmtDur(Date.now()-(A.phaseAt||Date.now()))+'\\n';\n"
    @"s+='剩余施肥次数: '+(A.left<0?'-':A.left)+'  肥料: '+(A.happy<0?'-':A.happy)+'\\n';\n"
    @"s+='本轮施肥成功: '+A.waterOk+' 次  已领肥料: '+(A.farmGain||0)+'\\n';\n"
    @"s+='任务完成 '+A.compOk+'/失败 '+A.compFail+'  领奖 '+A.claimOk+'/失败 '+A.claimFail+'\\n';var _ds2=statGet();s+='今日: 施肥 '+(_ds2.water||0)+' 次  领肥料 +'+(_ds2.fertGain||0)+'  任务 '+(_ds2.comp||0)+'  领奖 '+(_ds2.claim||0)+'\\n';\n"
    @"s+='-- 农场任务列表 --\\n';\n"
    @"for(var i=0;i<A.uiTasks.length&&i<30;i++){var t=A.uiTasks[i];var st=t.s===0?'未完成':(t.s===1?'待领奖':(t.s===2?'已领取':(t.s===7?'已结束':('S'+t.s))));s+=(i+1)+'. ['+st+'] '+String(t.n).slice(0,12)+' '+t.p+'/'+t.t+'\\n';}\n"
    @"if(!A.uiTasks.length){s+='(尚未获取任务列表)\\n';}\n"
    @"if(A.skipped&&A.skipped.length){s+='-- 已跳过任务 '+A.skipped.length+' 个 --\\n';for(var si=0;si<A.skipped.length&&si<8;si++){s+='- '+A.skipped[si].n+' ('+A.skipped[si].why+')\\n';}}\n"
    @"return s;\n"
    @"}catch(e){return 'UI ERR '+e;}};\n"
    @"function domClickBtn(kw){try{var els=document.querySelectorAll('div,span,button,a,p');var BADJ=/下载|安装|体验|浏览\\d*秒|前往|打开|注册|预约|试玩/;for(var i=0;i<els.length;i++){var e=els[i];var tx=(e.innerText||e.textContent||'').replace(/\\s+/g,' ').trim();if(tx==='去完成'&&e.children.length<=1){var p=e.parentElement;for(var k=0;k<4&&p;k++){var pt=(p.innerText||'').replace(/\\s+/g,' ');if(BADJ.test(pt)){break;}if(pt.indexOf(kw)>=0){try{if(e.scrollIntoView)e.scrollIntoView({block:'center'});}catch(x){}try{e.click();}catch(x){}return true;}p=p.parentElement;}}}}catch(e){}return false;}\n"
    @"/* v4.53 元宝领奖走 DOM：接口签名被拒时，直接点页面自己的“领取”按钮，用页面自身请求拿奖 */\n"
    @"function ucCoinDomClaim(){try{\n"
    @" if(window.__qkafCoin===0){return false;}\n"
    @" if(riskCoolLeft('coin')>0){return false;}\n"
    @" var nx=Number(lsGet('ucaf_cdc_next','0'))||0;if(Date.now()<nx){return false;}\n"
    @" var day=todayStr();var ck='ucaf_cdc_'+day;var cnt=Number(lsGet(ck,'0'))||0;if(cnt>=30){if(!A.cdcCap){A.cdcCap=1;P('COINDC cap 30/day reached');}return false;}\n"
    @" var bl={};try{bl=JSON.parse(lsGet('ucaf_cdcbl_'+day,'{}')||'{}');}catch(e){bl={};}\n"
    @" var els=document.querySelectorAll('div,span,button,a,p');var best=null,bestName='';\n"
    @" for(var i=0;i<els.length&&i<3000;i++){\n"
    @"  var e=els[i];if(e.children&&e.children.length>3){continue;}\n"
    @"  var tx=String(e.innerText||e.textContent||'').replace(/\\s+/g,'');\n"
    @"  if(tx.length>14){continue;}\n"
    @"  if(!/领取/.test(tx)){continue;}\n"
    @"  if(/已领取|明日|已领完/.test(tx)){continue;}\n"
    @"  if(!/^(领取|立即领取|去领取|领取奖励|待领取|领取\\+?\\d*|\\+?\\d*元宝|立即领取\\+?\\d*)/.test(tx)){continue;}\n"
    @"  var row=e,dep=0,ok=0,name='';\n"
    @"  while(row&&dep++<6){\n"
    @"   var rt=String(row.innerText||'').replace(/\\s+/g,'');\n"
    @"   if(/已领取|已完成|明日可领|去完成|下载|安装|去淘宝|支付宝|美团|京东|拼多多|番茄|玩游戏/.test(rt)){ok=-1;break;}\n"
    @"   if(rt.length>6&&rt.length<80){ok=1;name=rt;}\n"
    @"   if(ok===1){break;}\n"
    @"   row=row.parentElement;\n"
    @"  }\n"
    @"  if(ok!==1||!row){continue;}\n"
    @"  var nm=(name.match(/^[\\u4e00-\\u9fa5A-Za-z0-9·]{2,18}/)||[''])[0];\n"
    @"  if(nm&&bl[nm]){continue;}\n"
    @"  best=e;bestName=nm||name.slice(0,16);break;\n"
    @" }\n"
    @" if(!best){\n"
    @"  var day0=todayStr();\n"
    @"  if(lsGet('ucaf_cdcinv_'+day0,'')!=='1'){\n"
    @"    lsSet('ucaf_cdcinv_'+day0,'1');\n"
    @"    var inv=[],seen={},els2=document.querySelectorAll('div,span,button,a,p');\n"
    @"    for(var z=0;z<els2.length&&z<3000&&inv.length<10;z++){\n"
    @"      var e2=els2[z];if(e2.children&&e2.children.length>2){continue;}\n"
    @"      var t3=String(e2.innerText||e2.textContent||'').replace(/\\s+/g,'');\n"
    @"      if(!t3||t3.length>10||seen[t3]){continue;}\n"
    @"      if(!/领取|领取奖励|领取\\d|\\d+元宝|去完成|已完成/.test(t3)){continue;}\n"
    @"      seen[t3]=1;inv.push(t3);\n"
    @"    }\n"
    @"    P('COINDC 按钮清单: '+(inv.join(' | ')||'(空)'));\n"
    @"  }\n"
    @"  if(!A.cdcNone){A.cdcNone=1;P('COINDC 没有可点的领取按钮');}\n"
    @"  return false;}\n"
    @" A.cdcNone=0;\n"
    @" try{if(best.scrollIntoView){best.scrollIntoView({block:'center'});}}catch(x){}\n"
    @" try{best.click();}catch(x){}\n"
    @" try{var ev=['pointerdown','touchstart','mousedown','pointerup','touchend','mouseup','click'];for(var q=0;q<ev.length;q++){var t=ev[q],o;if(t.indexOf('touch')===0){o=new TouchEvent(t,{bubbles:true,cancelable:true});}else if(t.indexOf('pointer')===0){o=new PointerEvent(t,{bubbles:true,cancelable:true});}else{o=new MouseEvent(t,{bubbles:true,cancelable:true});}best.dispatchEvent(o);}}catch(x){}\n"
    @" lsSet(ck,String(cnt+1));\n"
    @" lsSet('ucaf_cdc_next',String(Date.now()+6000+Math.floor(Math.random()*4000)));\n"
    @" P('COINDC 点领取 ['+bestName+'] #'+(cnt+1)+'/30');\n"
    @" var _nm=bestName;\n"
    @" setTimeout(function(){try{\n"
    @"   if(!isCoin()){return;}\n"
    @"   var rows=document.querySelectorAll('div,span,p');\n"
    @"   var still=0;\n"
    @"   for(var i=0;i<rows.length&&i<3000;i++){var t2=String(rows[i].innerText||'').replace(/\\s+/g,'');if(t2&&t2.indexOf(_nm)>=0&&/领取/.test(t2)&&!/已领取/.test(t2)){still=1;break;}}\n"
    @"   if(!still){P('COINDC ok 已领取 ['+_nm+']');}\n"
    @"   else{var b2={};try{b2=JSON.parse(lsGet('ucaf_cdcbl_'+day,'{}')||'{}');}catch(e){b2={};}\n"
    @"     b2[_nm]=(b2[_nm]||0)+1;lsSet('ucaf_cdcbl_'+day,JSON.stringify(b2));\n"
    @"     if(b2[_nm]>=3){P('COINDC 3次没变化 -> 今日跳过 ['+_nm+']');}}\n"
    @" }catch(e){}},3500);\n"
    @" return true;\n"
    @"}catch(e){P('COINDC err '+String(e).slice(0,80));return false;}}\n"
    @"function ucCoinDomStep(){try{if(window.__qkafCoin===0){return;}if(riskCoolLeft('coin')>0){return;}if(!adPaceAllow('coin')){return;}var nx=Number(lsGet('ucaf_cdom_next','0'))||0;if(Date.now()<nx){return;}var day=todayStr();var ck='ucaf_cdom_'+day;var cnt=Number(lsGet(ck,'0'))||0;if(cnt>=80){if(!A.cdomCap){A.cdomCap=1;P('COINDOM cap 80 reached');}return;}var bl={};try{bl=JSON.parse(lsGet('ucaf_noearn_'+day,'{}')||'{}');}catch(e){bl={};}var kws=['看视频轻松赚元宝','看视频赚元宝'];var hit='';for(var i=0;i<kws.length&&!hit;i++){if(bl[kws[i]]){continue;}if(domClickBtn(kws[i])){hit=kws[i];}}if(!hit){if(bl[kws[0]]&&bl[kws[1]]&&!A.noearnLogged){A.noearnLogged=1;P('COINDOM all video tasks blacklisted(no reward) today, stop clicking');}return;}adPaceMark();lsSet(ck,String(cnt+1));lsSet('ucaf_cdom_next',String(Date.now()+26000+Math.floor(Math.random()*12000)));P('COINDOM video click ['+hit+'] #'+(cnt+1)+'/80 url='+String(location.href||'').slice(0,80));setTimeout(function(){try{var tx10=String(document.body.innerText||'').replace(/\\s+/g,' ');var m11=tx10.match(/看视频[^ ]{0,12}?\\(?(\\d+)\\/(\\d+)\\)?/);var pv=m11?Number(m11[1]):-1;P('COINDOM after 7s row :: '+(m11?m11[0]:tx10.slice(0,60)));if(pv>=0){var st={};try{st=JSON.parse(lsGet('ucaf_prog_'+day,'{}')||'{}');}catch(e){st={};}var o=st[hit]||{p:-1,n:0};if(o.p===pv){o.n=(o.n||0)+1;}else{o.n=0;}o.p=pv;st[hit]=o;lsSet('ucaf_prog_'+day,JSON.stringify(st));if(o.n>=3&&!bl[hit]){bl[hit]=1;lsSet('ucaf_noearn_'+day,JSON.stringify(bl));P('COINDOM NOEARN stuck at '+pv+'/'+(m11?m11[2]:'?')+' x'+(o.n+1)+' -> blacklist ['+hit+']');}}}catch(e){}},7000);setTimeout(function(){try{if(window.__qkafEnabled===0){return;}if(!isCoin()){var wf=lsGet('ucaf_wfurl','')||'https://broccoli.uc.cn/apps/NKFx5XAhx/routes/walfare?webCompassApp=true&compass_params=name:uclitewelfarenew';P('COINDOM return to walfare from '+String(location.href||'').slice(0,60));location.href=wf;}}catch(e){}},8000);}catch(e){P('COINDOM err '+String(e).slice(0,80));}}\n"
    @"function farmRowPick(){\n"
    @"  /* v3.94: 农场任务抽屉 task-list-comp 里的视频任务行（看视频得巨额肥料(0/3) 等），返回 [名称, 按钮元素, 行文本, 行元素] */\n"
    @"  try{\n"
    @"    var keys=/^(看视频|浏览广告|点击任意广告|看广告)/;\n"
    @"    var bad=/去淘宝|淘宝|支付宝|美团|头条|快手|拼多多|番茄|百度|飞猪|京东|玩游戏|闪购|签到|蚂蚁森林|快影/;\n"
    @"    var out=[],all=document.querySelectorAll('div,span,p,a,button');\n"
    @"    for(var i=0;i<all.length&&i<3000;i++){\n"
    @"      var e=all[i];\n"
    @"      if(e.children&&e.children.length>4){continue;}\n"
    @"      var tx=String(e.innerText||e.textContent||'').replace(/\\s+/g,'');\n"
    @"      if(!tx||tx.length>30){continue;}\n"
    @"      if(!keys.test(tx)){continue;}\n"
    @"      if(bad.test(tx)){continue;}\n"
    @"      var m=tx.match(/\\((\\d+)\\/(\\d+)\\)/);\n"
    @"      if(m&&Number(m[1])>=Number(m[2])){continue;}\n"
    @"      var row=e,dep=0,ok=0;\n"
    @"      while(row&&dep++<6){\n"
    @"        var rt=String(row.innerText||'').replace(/\\s+/g,'');\n"
    @"        if(bad.test(rt)){ok=-1;break;}\n"
    @"        if(/\\d+\\/\\d+/.test(rt)){ok=1;break;}\n"
    @"        row=row.parentElement;\n"
    @"      }\n"
    @"      if(ok!==1||!row){continue;}\n"
    @"      var btn=null,bs=row.querySelectorAll('div,span,button,a,p');\n"
    @"      for(var k=0;k<bs.length;k++){\n"
    @"        var bt=String(bs[k].innerText||bs[k].textContent||'').replace(/\\s+/g,'');\n"
    @"        if(bt==='去完成'||bt==='立即完成'||bt==='去看看'||bt==='去做任务'||bt==='立即做'||bt==='去领取'||bt==='领取'){btn=bs[k];break;}\n"
    @"      }\n"
    @"      out.push([tx, btn||row, String(row.innerText||'').replace(/\\s+/g,'').slice(0,40), row, btn?1:0]);\n"
    @"      if(out.length>=4){break;}\n"
    @"    }\n"
    @"    return out;\n"
    @"  }catch(e){return [];}\n"
    @"}\n"
    @"function farmAdStep(){if(1){return;}try{\n"
    @"if(window.__qkafFarm===0){return;}\n"
    @"if(riskCoolLeft('farm')>0){if(!A.fadGateLog||Date.now()-A.fadGateLog>60000){A.fadGateLog=Date.now();P('FARMAD gate: farm risk cooling');}return;}\n"
    @"if(!adPaceAllow('farm')){return;}\n"
    @"var nx=Number(lsGet('ucaf_fad_next','0'))||0;\n"
    @"if(Date.now()<nx){return;}\n"
    @"var day=todayStr();var ck='ucaf_fad_'+day;var st={};\n"
    @"try{st=JSON.parse(lsGet(ck,'{}')||'{}');}catch(e){st={};}\n"
    @"var picked=null;\n"
    @"/* A) 首页右侧视频气泡：如「看视频(0/10)」「看视频 +800」 */\n"
    @"var w=window.innerWidth||375;\n"
    @"var els=document.querySelectorAll('div,span,p,a,button');\n"
    @"var candA=[],candB=[],samples=[];\n"
    @"for(var i=0;i<els.length&&i<2500;i++){\n"
    @"  var e=els[i];\n"
    @"  if(e.children&&e.children.length>3){continue;}\n"
    @"  var tx=String(e.innerText||e.textContent||'').replace(/\\s+/g,'');\n"
    @"  if(!tx||tx.length>26){continue;}\n"
    @"  if(samples.length<8&&tx.length<=12){samples.push(tx);}\n"
    @"  if(/^(看视频|看广告|点击广告)/.test(tx)&&/\\(\\d+\\/\\d+\\)/.test(tx)){candA.push([tx,e]);}\n"
    @"  else if(/看视频得巨额肥料|看视频得大额肥料|浏览广告赚肥料|点击任意广告得肥料/.test(tx)){candB.push([tx,e]);}\n"
    @"}\n"
    @"function score(it){\n"
    @"  try{var r=it[1].getBoundingClientRect();if(r.width<10||r.height<10){return -1;}\n"
    @"    var s=r.left;\n"
    @"    if(/\\(\\d+\\/\\d+\\)/.test(it[0])){var m=it[0].match(/\\((\\d+)\\/(\\d+)\\)/);if(m&&Number(m[1])>=Number(m[2])){return -1;}}\n"
    @"    return s+(r.top<600?200:0);\n"
    @"  }catch(e){return -1;}\n"
    @"}\n"
    @"var all=candA.concat(candB).map(function(it){return [score(it),it];}).filter(function(x){return x[0]>=0;});\n"
    @"all.sort(function(a,b){return b[0]-a[0];});\n"
    @"if(all.length){picked=all[0][1];}\n"
    @"/* v3.99 优先：任务抽屉里的视频任务行「去完成」按钮 → 行右侧 → 气泡；每轮换一个，别老砸第一个 */\n"
    @"var rows=farmRowPick();\n"
    @"if(rows.length){\n"
    @"  if(!A.fadRowLog||Date.now()-A.fadRowLog>120000){A.fadRowLog=Date.now();P('FARMAD rows n='+rows.length+' ['+rows.map(function(r){return r[2];}).join(' / ').slice(0,110)+']');}\n"
    @"  var withBtn=rows.filter(function(r){return r[4]===1;});\n"
    @"  var noBtn=rows.filter(function(r){return r[4]!==1;});\n"
    @"  var orb=withBtn.concat(noBtn);\n"
    @"  var ri=Number(st.r||0);\n"
    @"  var rr=orb[ri%orb.length];\n"
    @"  st.r=(ri+1)%Math.max(1,orb.length);\n"
    @"  lsSet(ck,JSON.stringify(st));\n"
    @"  picked=[rr[0],rr[1]];\n"
    @"  A.fadHasBtn=rr[4]===1;\n"
    @"  P('FARMAD pick #'+(ri%orb.length)+'/'+orb.length+' hasBtn='+(rr[4]===1)+' ['+String(rr[0]).slice(0,22)+']');\n"
    @"} else { A.fadHasBtn=0; }\n"
    @"if(!picked){var key='b';if(Number(st[key]||0)<40){st[key]=Number(st[key]||0)+1;lsSet(ck,JSON.stringify(st));if(!A.fadNoBtnLog||Date.now()-A.fadNoBtnLog>60000){A.fadNoBtnLog=Date.now();P('FARMAD nobtn candA='+candA.length+' candB='+candB.length+' sample=['+samples.join('|').slice(0,90)+'] url='+String(location.href||'').slice(0,60));}}return;}\n"
    @"try{ucAdFire(picked[1]);}catch(e){}\n"
    @"try{if(picked[1].click)picked[1].click();}catch(e){}\n"
    @"st.c=Number(st.c||0)+1;lsSet(ck,JSON.stringify(st));\n"
    @"adPaceMark();\n"
    @"lsSet('ucaf_fad_next',String(Date.now()+12000+Math.floor(Math.random()*6000)));\n"
    @"lsSet('ucaf_farmurl',String(FARM_URL));\n"
    @"try{if(picked[1].scrollIntoView)picked[1].scrollIntoView({block:'center'});}catch(e){}\n"
    @"P('FARMAD click ['+String(picked[0]).slice(0,20)+'] #'+st.c+' @'+Math.round(picked[1].getBoundingClientRect().left)+','+Math.round(picked[1].getBoundingClientRect().top));\n"
    @"try{\n"
    @"  /* v4.00: 气泡/进度文字本身不可点，向上找到真正可点的容器（宽>=150 高>=50）再取其中心 */\n"
    @"  var tgt=picked[1];\n"
    @"  if(A.fadHasBtn!==1){\n"
    @"    var up=tgt,dep2=0;\n"
    @"    while(up&&dep2++<5){var ur=up.getBoundingClientRect();if(ur.width>=150&&ur.height>=45&&ur.height<400){break;}up=up.parentElement;}\n"
    @"    if(up&&up.getBoundingClientRect().width>=150){tgt=up;}\n"
    @"  }\n"
    @"  var pr=tgt.getBoundingClientRect();\n"
    @"  var pcx,pcy;\n"
    @"  if(A.fadHasBtn===1){pcx=Math.round(pr.left+pr.width/2);pcy=Math.round(pr.top+pr.height/2);}\n"
    @"  else{pcx=Math.round(pr.left+pr.width/2);pcy=Math.round(pr.top+pr.height*0.62);}\n"
    @"  P('FARMAD target '+Math.round(pr.left)+','+Math.round(pr.top)+' '+Math.round(pr.width)+'x'+Math.round(pr.height)+' tap '+pcx+','+pcy);\n"
    @"  var pe=document.elementFromPoint(pcx,pcy);\n"
    @"  var pdesc='null';\n"
    @"  if(pe){pdesc=pe.tagName+'.'+String(pe.className||'').slice(0,24)+'\"'+String(pe.innerText||'').replace(/\\s+/g,'').slice(0,10)+'\"'+(String(pe.tagName).toUpperCase()==='IFRAME'?' IFRAME':'')+(String(pe.tagName).toUpperCase()==='CANVAS'?' CANVAS':'');}\n"
    @"  P('FARMAD probe '+pcx+','+pcy+' -> '+pdesc+' | src='+picked[1].tagName+'.'+String(picked[1].className||'').slice(0,24)+' touchCtor='+(typeof Touch));\n"
    @"  A.fadLast={x:pcx,y:pcy,t:Date.now(),n:0};\n"
    @"  /* v3.99：合成事件对 rax 无效，第一枪直接用原生 HID 点（坐标已换算到窗口坐标） */\n"
    @"  try{if(ucNativeTap(pcx,pcy)){P('FARMAD native tap '+pcx+','+pcy+' #0 (immediate)');}}catch(e){}\n"
    @"}catch(e){}\n"
    @"setTimeout(function(){try{\n"
    @" if(window.__qkafEnabled===0){return;}\n"
    @" var tx4=String(document.body.innerText||'').replace(/\\s+/g,' ');\n"
    @" var adOn=/(^|[^a-z])广告[^a-z]|跳过|残忍离开|观看视频/.test(tx4)&&tx4.length<800;\n"
    @" if(!adOn){A.fadNoAd=(A.fadNoAd||0)+1;\n"
    @"  try{var L=A.fadLast;if(L&&L.n<2&&Date.now()-L.t>3000){L.n=(L.n||0)+1;L.t=Date.now();if(ucNativeTap(L.x,L.y)){P('FARMAD native tap '+L.x+','+L.y+' #'+L.n);}}}catch(e){}if(!A.fadNoAdLog||Date.now()-A.fadNoAdLog>20000){A.fadNoAdLog=Date.now();P('FARMAD noad x'+A.fadNoAd+' (点击未打开广告) body='+tx4.slice(0,50));}}else{A.fadNoAd=0;}\n"
    @" if(!isFarm()){if(!farmOn()){if(coinOn()){P('FARMAD farm off -> go walfare');location.href='https://broccoli.uc.cn/apps/NKFx5XAhx/routes/walfare?webCompassApp=true&compass_params=name:uclitewelfarenew&uc_param_str=dnfrpfbivesscpgimibtbmnijblauputogpintnwktprchmtkp';}return;}var fu=lsGet('ucaf_farmurl','')||FARM_URL;P('FARMAD return to farm');location.href=fu;}\n"
    @"}catch(e){}},4000);\n"
    @"}catch(e){P('FARMAD err '+String(e).slice(0,80));}}\n"
    @"function ucNativeTap(x,y){\n"
    @"  /* v3.98: 走原生 IOHIDEvent 点击（JS 合成事件 isTrusted=false，rax 气泡不认） */\n"
    @"  try{\n"
    @"    var mh=window.webkit&&window.webkit.messageHandlers&&window.webkit.messageHandlers.ucaftap;\n"
    @"    if(!mh){return false;}\n"
    @"    mh.postMessage({x:Math.round(x),y:Math.round(y)});\n"
    @"    return true;\n"
    @"  }catch(e){return false;}\n"
    @"}\n"
    @"function ucMkTouch(tg,x,y){\n"
    @"  try{\n"
    @"    if(typeof Touch==='function'){\n"
    @"      var d={identifier:1,target:tg,clientX:x,clientY:y,screenX:x,screenY:y,pageX:x+(window.scrollX||0),pageY:y+(window.scrollY||0),radiusX:1,radiusY:1,force:1};\n"
    @"      try{return new Touch(d);}catch(e0){}\n"
    @"      try{\n"
    @"        var t=Object.create(Touch.prototype);\n"
    @"        for(var k in d){try{Object.defineProperty(t,k,{value:d[k],enumerable:true});}catch(e1){}}\n"
    @"        if(t&&typeof t.clientX==='number'){return t;}\n"
    @"      }catch(e2){}\n"
    @"    }\n"
    @"  }catch(e){}\n"
    @"  return null;\n"
    @"}\n"
    @"function ucFireSeq(el,x,y){\n"
    @"  try{\n"
    @"    if(!el){return;}\n"
    @"    var seq=[['touchstart',1],['pointerdown',0],['mousedown',0],['touchend',1],['pointerup',0],['mouseup',0],['click',0]];\n"
    @"    for(var i=0;i<seq.length;i++){\n"
    @"      var nm=seq[i][0],isT=seq[i][1]===1,o=null;\n"
    @"      try{\n"
    @"        if(isT){\n"
    @"          var tt=ucMkTouch(el,x,y),tl=tt?[tt]:[];\n"
    @"          var end=(nm==='touchend');\n"
    @"          o=new TouchEvent(nm,{bubbles:true,cancelable:true,touches:(end?[]:tl),targetTouches:(end?[]:tl),changedTouches:tl});\n"
    @"        }else if(nm.indexOf('pointer')===0){\n"
    @"          o=new PointerEvent(nm,{bubbles:true,cancelable:true,clientX:x,clientY:y,pointerId:1,pointerType:'touch',isPrimary:true});\n"
    @"        }else{\n"
    @"          o=new MouseEvent(nm,{bubbles:true,cancelable:true,clientX:x,clientY:y,screenX:x,screenY:y,view:window,button:0});\n"
    @"        }\n"
    @"      }catch(e){o=null;}\n"
    @"      if(o){try{el.dispatchEvent(o);}catch(e){}}\n"
    @"    }\n"
    @"  }catch(e){}\n"
    @"}\n"
    @"function ucAdFire(el){\n"
    @"  try{\n"
    @"    if(!el){return;}\n"
    @"    var r=el.getBoundingClientRect?el.getBoundingClientRect():null;\n"
    @"    if(!r||r.width<2||r.height<2){try{el.click();}catch(e0){}return;}\n"
    @"    var cx=r.left+r.width/2, cy=r.top+r.height/2;\n"
    @"    /* v3.93: 触摸对象用 Object.create(Touch.prototype)，iOS 14 无 new Touch() 构造器，\n"
    @"       旧代码 touches 恒为空数组，rax 页面的 onPress 收不到触摸 -> 点击等于没点 */\n"
    @"    ucFireSeq(el,cx,cy);\n"
    @"    var p=el.parentElement,up=0;\n"
    @"    while(p&&up++<3){ucFireSeq(p,cx,cy);p=p.parentElement;}\n"
    @"    try{el.click();}catch(e3){}\n"
    @"    try{\n"
    @"      var top=document.elementFromPoint(cx,cy);\n"
    @"      if(top&&top!==el){ucFireSeq(top,cx,cy);}\n"
    @"    }catch(e4){}\n"
    @"    /* 农场是 canvas 渲染：把同一坐标再投给覆盖该点的 canvas */\n"
    @"    try{\n"
    @"      var cvs=document.querySelectorAll('canvas');\n"
    @"      for(var i=0;i<cvs.length;i++){\n"
    @"        var c=cvs[i],cr=c.getBoundingClientRect();\n"
    @"        if(cx<cr.left||cx>cr.right||cy<cr.top||cy>cr.bottom){continue;}\n"
    @"        ucFireSeq(c,cx,cy);\n"
    @"        break;\n"
    @"      }\n"
    @"    }catch(e5){}\n"
    @"  }catch(e){}\n"
    @"}\n"
    @"function ucAdHit(el){\n"
    @"  try{\n"
    @"    ucAdFire(el);\n"
    @"    var r=el.getBoundingClientRect?el.getBoundingClientRect():null;\n"
    @"    if(r&&r.width>2&&r.height>2){\n"
    @"      var cx=r.left+r.width/2, cy=r.top+r.height/2;\n"
    @"      var t=document.elementFromPoint(cx,cy);\n"
    @"      if(t&&t!==el){try{ucAdFire(t);}catch(e){}}\n"
    @"      var top=document.elementFromPoint(cx+1,cy+1);\n"
    @"      if(top&&top!==el&&top!==t){try{ucAdFire(top);}catch(e){}}\n"
    @"    }\n"
    @"    return true;\n"
    @"  }catch(e){return false;}\n"
    @"}\n"
    @"function ucAdGeoTry(){try{\n"
    @"if(!/pglstatp|pangolin|endcard|ad-pattern|vctranscode|qhtmlext/i.test(String(location.href||''))){return false;}\n"
    @"if(ucAdGeoTry._t&&Date.now()-ucAdGeoTry._t<6000){return false;}\n"
    @"if(ucAdGeoTry._u!==String(location.href||'')){ucAdGeoTry._u=String(location.href||'');ucAdGeoTry._f=0;ucAdGeoTry._t0=Date.now();}\n"
    @"if(ucAdGeoTry._t0&&Date.now()-ucAdGeoTry._t0<6000){return false;}\n"
    @"var w=window.innerWidth||375,h=window.innerHeight||667;\n"
    @"var pts=[[w-24,28],[w-40,44],[w-56,56],[w-72,66],[w-96,72],[w-34,80],[w-120,60],[w*0.5,h-46],[w*0.5,h-70],[w-30,h*0.5]];\n"
    @"var clicks=0,dbg=[];\n"
    @"for(var i=0;i<pts.length;i++){\n"
    @"  var x=Math.round(pts[i][0]),y=Math.round(pts[i][1]);\n"
    @"  var el=document.elementFromPoint(x,y);\n"
    @"  if(!el||el===document.body||el===document.documentElement){continue;}\n"
    @"  var hint='';try{hint=String(el.className||'')+' '+String(el.id||'')+' '+String(el.innerText||el.textContent||'');}catch(e){}\n"
    @"  if(i<3){dbg.push(x+','+y+':'+(el.tagName||'')+'.'+String(el.className||'').slice(0,18)+'\"'+String(el.innerText||'').replace(/\\s+/g,'').slice(0,8)+'\"');}\n"
    @"  if(/skip|close|跳过|关闭|残忍|cancel/i.test(hint)){\n"
    @"    ucAdHit(el);clicks++;\n"
    @"    if(!ucAdGeoTry._l||Date.now()-ucAdGeoTry._l>8000){ucAdGeoTry._l=Date.now();P('ADSKIP geo hit '+x+','+y+' '+String(hint).replace(/\\s+/g,' ').slice(0,40));}\n"
    @"  } else if(/^\\s*$/.test(String(hint).replace(/\\s+/g,''))){\n"
    @"    /* v3.91: 无文字无类名的小块（纯图/伪元素 skip 按钮）——广告已停留 >6s 时强制点右上角小块 */\n"
    @"    try{\n"
    @"      var rr=el.getBoundingClientRect();\n"
    @"      var small=(rr.width>=18&&rr.width<=170&&rr.height>=14&&rr.height<=70);\n"
    @"      var corner=(rr.left>w-180&&rr.top<130)||(rr.top>h-110&&Math.abs(rr.left+rr.width/2-w/2)<160);\n"
    @"      if(small&&corner&&(ucAdGeoTry._f||0)<6){\n"
    @"        ucAdGeoTry._f=(ucAdGeoTry._f||0)+1;\n"
    @"        ucAdHit(el);clicks++;\n"
    @"        if(!ucAdGeoTry._fl||Date.now()-ucAdGeoTry._fl>6000){ucAdGeoTry._fl=Date.now();P('ADSKIP geo force '+x+','+y+' '+Math.round(rr.width)+'x'+Math.round(rr.height)+' #'+(ucAdGeoTry._f));}\n"
    @"      }\n"
    @"    }catch(e){}\n"
    @"  }\n"
    @"}\n"
    @"ucAdGeoTry._t=Date.now();\n"
    @"if(!ucAdGeoTry._d||Date.now()-ucAdGeoTry._d>20000){ucAdGeoTry._d=Date.now();P('ADSKIP geo probe '+dbg.join(' | '));}\n"
    @"return clicks>0;}catch(e){return false;}}\n"
    @"function ucAdPageSkip(){try{if(!window.__qkafNavGuard){window.__qkafNavGuard=1;try{window.open=function(){return null;};}catch(e0){}\n"
    @"try{document.addEventListener('click',function(ev){try{var t=ev.target;var a=(t&&t.closest)?t.closest('a'):null;var hh=a?(a.getAttribute('href')||''):'';if(/vctranscode|webreader|qhtmlext/i.test(hh)){ev.preventDefault();ev.stopPropagation();P('ADSKIP navblock '+String(hh).slice(0,40));}}catch(e1){}},true);}catch(e0){}}\n"
    @"var h=String(location.href||'');if(ucAdPageSkip._u!==h){ucAdPageSkip._u=h;ucAdPageSkip._t0=Date.now();}var _onMs=Date.now()-(ucAdPageSkip._t0||Date.now());\n"
    @"var ad=/ad[sx]?\\.|tanx|pangolin|pglstatp|endcard|snssdk|e\\.qq\\.com|gdt|kuaishou|sigmob|mintegral|applovin|doubleclick|googleads|adsystem|vctranscode|qhtmlext|ad-pattern/i.test(h);\n"
    @"var bx=document.body?String(document.body.innerText||''):'';\n"
    @"if(!ad){if(/残忍离开|跳转后还需停留|立即获奖|继续体验/.test(bx)&&bx.length<600){ad=true;}else if(/跳过/.test(bx)&&/广告/.test(bx)&&bx.length<200){ad=true;}}\n"
    @"if(!ad){return false;}\n"
    @"var all=document.querySelectorAll('button,a,div,span,p,img,i,section,em,b');\n"
    @"var best=null,bp=0,bestRect=null;\n"
    @"for(var i=0;i<all.length&&i<4000;i++){\n"
    @"  var el=all[i];\n"
    @"  var tx=String(el.innerText||el.textContent||'').replace(/\\s+/g,'');\n"
    @"  if(!tx){continue;}\n"
    @"  var pri=0;\n"
    @"  if(/继续体验|查看详情|立即领取|点击查看|了解更多|下载并安装|立即下载|打开应用/.test(tx)){continue;}\n"
    @"  if(tx.length<=12){\n"
    @"    if(/残忍离开|残忍退出|直接退出/.test(tx)) pri=6;\n"
    @"    else if(/^返回$/.test(tx)&&/vctranscode|webreader|novel|book|qhtmlext/i.test(h)) pri=5;\n"
    @"    else if(/坚持退出|立即退出|确定退出|确认退出/.test(tx)) pri=5;\n"
    @"    else if(/跳过/.test(tx)) pri=4;\n"
    @"    else if(/^[×xX✕✖]$/.test(tx)||/关闭广告/.test(tx)) pri=3;\n"
    @"    else if(/^关闭$/.test(tx)) pri=2;\n"
    @"  } else if(tx.length<=30 && /跳过/.test(tx)) { pri=2; }\n"
    @"  if(pri>bp){\n"
    @"    /* 只取叶子：内部还有子元素含同样文字时让子元素胜出 */\n"
    @"    var leaf=true;\n"
    @"    if(el.children&&el.children.length){\n"
    @"      for(var c=0;c<el.children.length;c++){\n"
    @"        var ct=String(el.children[c].innerText||'').replace(/\\s+/g,'');\n"
    @"        if(ct&&/跳过|残忍离开|关闭/.test(ct)){leaf=false;break;}\n"
    @"      }\n"
    @"    }\n"
    @"    if(leaf!==false||pri>=5){bp=pri;best=el;}\n"
    @"  }\n"
    @"}\n"
    @"var _bt=String(best?best.innerText||best.textContent||'':'').replace(/\\s+/g,'');\n"
    @"if(_bt==='返回'){ucAdPageSkip._bk=(ucAdPageSkip._bk||0)+1;if(ucAdPageSkip._bk>3){best=null;}}var _isClose=/残忍离开|残忍退出|直接退出|坚持退出|立即退出|确认退出|关闭/.test(_bt);var _cd=/\\d+\\s*[sS秒]|倒计时|还需停留|立即领奖|去体验/.test(bx);if(!_isClose&&_cd&&_onMs<4000){if(!ucAdPageSkip._w||Date.now()-ucAdPageSkip._w>10000){ucAdPageSkip._w=Date.now();P('ADSKIP web wait countdown '+Math.round(_onMs/1000)+'s/'+String(bx.replace(/\\s+/g,' ').match(/\\d+\\s*(s|秒)/)||'?')+' url='+h.slice(0,50));}return false;}if(best){ucAdHit(best);\n"
    @"  if(!ucAdPageSkip._t||Date.now()-ucAdPageSkip._t>2000){\n"
    @"    ucAdPageSkip._t=Date.now();\n"
    @"    P('ADSKIP web click \"'+String(best.innerText||best.textContent||'').replace(/\\s+/g,'').slice(0,8)+'\" pri='+bp+' n='+all.length+' url='+h.slice(0,60));\n"
    @"  }\n"
    @"  return true;\n"
    @"}\n"
    @"if(!ucAdPageSkip._bh||Date.now()-ucAdPageSkip._bh>9000){ucAdPageSkip._bh=Date.now();\n"
    @"if(history.length>1){try{P(\"ADSKIP web history back len=\"+history.length+\" url=\"+h.slice(0,50));history.back();return true;}catch(e6){}}}\n"
    @"var _land=/vctranscode|webreader|qhtmlext|novel|book/i.test(h)||/上一章|章节目录|加入书架/.test(bx);\n"
    @"if(_land&&_onMs>12000){\n"
    @"  var _back='';\n"
    @"  /* v4.55 农场关时绝不回农场：只开元宝就回元宝，两个都关就只关掉落地页 */\n"
    @"  if(!farmOn()&&coinOn()){_back='https://broccoli.uc.cn/apps/NKFx5XAhx/routes/walfare?webCompassApp=true&compass_params=name:uclitewelfarenew&uc_param_str=dnfrpfbivesscpgimibtbmnijblauputogpintnwktprchmtkp';}\n"
    @"  if(!_back){try{_back=lsGet('ucaf_farmurl','');}catch(e){}}\n"
    @"  if(!_back){_back='https://broccoli.uc.cn/apps/ucfarm/routes/farm?uc_param_str=dnfrpfbivesscpgimibtbmnijblauputogpintnwktprchmtkp&entry=main_site';}\n"
    @"  try{window.close();}catch(e7){}\n"
    @"  if(!farmOn()&&!coinOn()){if(!ucAdPageSkip._escAll||Date.now()-ucAdPageSkip._escAll>30000){ucAdPageSkip._escAll=Date.now();P('ADSKIP 两个开关都关 -> 只关落地页, 不跳转');}return true;}\n"
    @"  if(!ucAdPageSkip._esc||Date.now()-ucAdPageSkip._esc>8000){ucAdPageSkip._esc=Date.now();\n"
    @"    P('ADSKIP landing escape -> '+String(_back).slice(0,70));\n"
    @"    try{location.replace(_back);}catch(e){try{location.href=_back;}catch(e2){}}\n"
    @"  }\n"
    @"  return true;\n"
    @"}\n"
    @"/* v3.90: 无文字按钮时按几何位置找（穿山甲 skip 常在右上角、可能是纯图/伪元素） */\n"
    @"var geo=ucAdGeoTry();\n"
    @"if(geo){return true;}\n"
    @"if(!ucAdPageSkip._nb||Date.now()-ucAdPageSkip._nb>30000){ucAdPageSkip._nb=Date.now();P('ADSKIP web nobtn n='+all.length+' len='+bx.length+' head='+bx.replace(/\\s+/g,' ').slice(0,70)+' url='+h.slice(0,60));}\n"
    @"return false;}catch(e){try{P('ADSKIP web err '+e);}catch(e5){}return false;}}\n"
    @"/* v4.06: sign 猎手 —— 抓页面脚本里生成 sign 的代码，供青龙侧复现 */\n"
    @"var __qkSH={cap:0};\n"
    @"function __qkSHLog(t){try{P(t);}catch(e){}}\n"
    @"function __qkSHScan(name,src){\n"
    @"  try{\n"
    @"    var idx=-1,n=0;\n"
    @"    while(n<2&&__qkSH.cap<5){\n"
    @"      idx=src.indexOf('03e9',idx+1);\n"
    @"      if(idx<0){break;}\n"
    @"      __qkSH.cap++;n++;\n"
    @"      __qkSHLog('SIGNHUNT hit '+name+' @'+idx+' :: '+src.slice(Math.max(0,idx-900),idx+900).replace(/\\s+/g,' '));\n"
    @"    }\n"
    @"    if(n===0&&__qkSH.cap<5){\n"
    @"      var m=/(sign|signs|__sign)\\s*[:=]\\s*function|function\\s+\\w*[sS]ign/.exec(src);\n"
    @"      if(m){__qkSH.cap++;__qkSHLog('SIGNHUNT sgn '+name+' :: '+src.slice(Math.max(0,m.index-800),m.index+800).replace(/\\s+/g,' '));}\n"
    @"    }\n"
    @"  }catch(e){}\n"
    @"}\n"
    @"function qkSignHunt(){\n"
    @"  try{\n"
    @"    if(qkSignHunt._n){return;}qkSignHunt._n=1;\n"
    @"    var i,ss=document.scripts||[],urls=[];\n"
    @"    for(i=0;i<ss.length;i++){\n"
    @"      if(ss[i].src){urls.push(ss[i].src);}\n"
    @"      else{try{var tx=ss[i].textContent||'';if(tx.indexOf('03e9')>=0){__qkSHScan('inline#'+i,tx);}}catch(e){}}\n"
    @"    }\n"
    @"    __qkSHLog('SIGNHUNT start scripts='+urls.length+' inline='+(ss.length-urls.length));\n"
    @"    for(i=0;i<urls.length&&i<10;i++){\n"
    @"      (function(u){\n"
    @"        try{\n"
    @"          fetch(u,{credentials:'include'}).then(function(r){return r.text();}).then(function(t){\n"
    @"            __qkSHLog('SIGNHUNT get '+u.split('/').pop().slice(0,40)+' len='+t.length);\n"
    @"            __qkSHScan(u.split('/').pop().slice(0,40),t);\n"
    @"          })['catch'](function(e){__qkSHLog('SIGNHUNT err '+u.split('/').pop().slice(0,30)+' '+e);});\n"
    @"        }catch(e){}\n"
    @"      })(urls[i]);\n"
    @"    }\n"
    @"  }catch(e){__qkSHLog('SIGNHUNT fatal '+e);}\n"
    @"}\n"
    @"\n"
    @"window.__qkSigCalls=window.__qkSigCalls||0;\n"
    @"function qkHookOne(sg,tag){\n"
    @"try{\n"
    @" if(!sg||typeof sg!=='object'){return false;}\n"
    @" if(sg.__qkHooked){return false;}\n"
    @" var fn=(typeof sg.A==='function')?sg.A:((typeof sg.jt==='function')?sg.jt:null);\n"
    @" if(typeof fn!=='function'){return false;}\n"
    @" var wraps=function(){\n"
    @"  var a=arguments;\n"
    @"  try{\n"
    @"   var fields=a[0],vals=a[1];\n"
    @"   var fs=(typeof fields==='string')?fields:JSON.stringify(fields);\n"
    @"   var vs='';try{vs=JSON.stringify(vals).slice(0,600);}catch(e){vs='?';}\n"
    @"   window.__qkSigCalls=(window.__qkSigCalls||0)+1;\n"
    @"   P('SIGNCALL#'+window.__qkSigCalls+' fields='+fs);\n"
    @"   P('SIGNCALL#'+window.__qkSigCalls+' vals='+vs);\n"
    @"   try{if(fs&&fs.indexOf('totalAmount')>=0){lsSet('ucaf_wd_fields',fs);P('WDFIELDS 记住提现加签字段='+fs);}}catch(e){}\n"
    @"  }catch(e){}\n"
    @"  var r=fn.apply(sg,a);\n"
    @"  return r;\n"
    @" };\n"
    @" if(typeof sg.A==='function'){sg.A=wraps;}else{sg.jt=wraps;}\n"
    @" sg.__qkHooked=1;\n"
    @" P('SIGNCALL hook@'+tag+' url='+String(location.href||'').slice(0,46));\n"
    @" return true;\n"
    @"}catch(e){return false;}\n"
    @"}\n"
    @"function qkHookSign(){\n"
    @"var n=0;\n"
    @"try{if(qkHookOne(h5mod(7547),'7547')){n++;}}catch(e){}\n"
    @"try{\n"
    @" if((A.hookScans||0)>=2){return n>0;}\n"
    @" A.hookScans=(A.hookScans||0)+1;\n"
    @" for(var i=7000;i<7620;i++){\n"
    @"  if(_h5miss[i]){continue;}\n"
    @"  var ob=null;try{ob=h5mod(i);}catch(e){ob=null;}\n"
    @"  if(!ob||typeof ob!=='object'||ob.__qkHooked){continue;}\n"
    @"  var fa=(typeof ob.A==='function')?ob.A:null;\n"
    @"  var fj=(typeof ob.jt==='function')?ob.jt:null;\n"
    @"  if(!fa&&!fj){continue;}\n"
    @"  var src='';try{src=String(fa||fj);}catch(e){src='';}\n"
    @"  if(src.length>25&&/(sign|salt|t,|ut)/i.test(src)){if(qkHookOne(ob,'m'+i)){n++;}}\n"
    @" }\n"
    @"}catch(e){}\n"
    @"return n>0;\n"
    @"}\n"
    @"\n"
    @"function riskUiScan(){try{if(!isFarm()){return;}var d=document.body?String(document.body.innerText||''):'';if(!d){return;}var m=d.match(/[^\\\\n]{0,20}(账号异常|行为异常|违规|封禁|冻结|限制参与|处罚)[^\\\\n]{0,30}/g);if(!m){return;}m=m.filter(function(x){return x.indexOf('url=')<0&&x.indexOf('] #')<0&&x.length<60;});if(!m.length){return;}var key=m[0].slice(0,60);if(A.riskUiKey===key){return;}A.riskUiKey=key;P('RISKUI 平台提示: '+key);}catch(e){}}\n"
    @"window.__qkafTick=function(){try{riskUiScan();}catch(e){}try{A.tick++;if(window.__qkAdGate===1){var _gd=Date.now()-(window.__qkAdGateAt||0);if(_gd<200000){if(!A.gateLog||Date.now()-A.gateLog>15000){A.gateLog=Date.now();P('ADGATE ad on screen -> pause all actions '+Math.round(_gd/1000)+'s');}return;}}if(window.__qkafEnabled===0){return;}try{if(ucAdPageSkip()){return;}}catch(e){}\n"
    @"if(isUcWallet()){try{ucFarmWalletStep();}catch(e){P('UCWF err '+String(e).slice(0,60));}return;}\n"
    @"if(!A.signHunt&&A.tick>30){A.signHunt=1;qkSignHunt();}\n"
    @"if(A.tick%3===0){try{qkHookSign();}catch(e){}}\n"
    @"if(!QUI.at||Date.now()-QUI.at>1000){QUI.at=Date.now();try{quiInit();quiPaint(false);}catch(e){}}\n"
    @"if(A.tick%240===0&&!A.busy&&isFarm()){P('HB phase='+A.phase+' tick='+A.tick+' en='+(window.__qkafEnabled===0?'0':'1')+' left='+A.left+' url='+String(location.href||'').slice(0,70));}\n"
    @"if(!isCoin()&&checkBack()){return;}\n"
    @"if(isCoin()&&!coinOn()&&window.__qkafFarm!==0){if(!A.coinBackAt||Date.now()-A.coinBackAt>60000){A.coinBackAt=Date.now();P('COIN off -> leave coin page, back to farm');setTimeout(function(){try{location.href=FARM_URL;}catch(e){}},1200);}return;}\n"
    @"if(isCoin()&&A.coin&&A.coin.done){try{ucCoinDomStep();}catch(e){}return;}\n"
    @"if(isCoin()&&A.c2ApiDead){try{ucCoinDomClaim();}catch(e){}}\n"
    @"try{if(isCoin()){var rcC=riskCoolLeft('coin');if(rcC>0){if(!A.riskCoolLog||Date.now()-A.riskCoolLog>30000){A.riskCoolLog=Date.now();P('RISK coin cooling left '+Math.round(rcC/60000)+'min -> skip coin');}A.uiMsg='风控冷却 剩'+Math.round(rcC/60000)+'分';return;}}else if(isFarm()){var rcF=riskCoolLeft('farm');if(rcF>0&&A.phase!=='done'){if(!A.riskCoolLog||Date.now()-A.riskCoolLog>30000){A.riskCoolLog=Date.now();P('RISK farm cooling left '+Math.round(rcF/60000)+'min -> skip farm');}A.uiMsg='风控冷却 剩'+Math.round(rcF/60000)+'分';if(window.__qkafCoin!==0&&riskCoolLeft('coin')<=0&&(!A.rcJumpAt||Date.now()-A.rcJumpAt>300000)){A.rcJumpAt=Date.now();P('RISK farm cooling -> go coin (not cross-block)');setTimeout(function(){try{location.href='https://broccoli.uc.cn/apps/NKFx5XAhx/routes/walfare?webCompassApp=true&compass_params=name:uclitewelfarenew&uc_param_str=dnfrpfbivesscpgimibtbmnijblauputogpintnwktprchmtkp';}catch(e){}},1500);}return;}}}catch(e){}\n"
    @"/* v3.95: 农场开关关闭时，农场侧任何动作都不做（之前开关只管部分流程） */\n"
    @"if(!farmOn()&&isFarm()&&!isCoin()){if(!A.offFarmLog||Date.now()-A.offFarmLog>60000){A.offFarmLog=Date.now();P('SWITCH farm=0 -> farm actions stopped');}return;}\n"
    @"if(isFarm()&&A.phase!=='done'&&!isCoin()&&!lockOk()){A.uiMsg='另一窗口运行中';return;}\n"
    @"if(A.busy){var bd=Date.now()-A.busyAt;if(bd>110000){A.busy=0;P('WD 110s stuck -> reload');try{setTimeout(function(){location.reload();},400);}catch(e){}return;}if(bd>75000){A.busy=0;A.phase='boot';A.phaseAt=Date.now();P('WD 75s reset phase -> boot');return;}if(bd>30000){A.busy=0;P('WD 30s busy reset');}else{return;}}\n"
    @"switch(A.phase){\n"
    @"case 'boot':doBoot();break;\n"
    @"case 'home':doHome();try{farmAdStep();}catch(e){}break;\n"
    @"case 'water':doWater();break;\n"
    @"case 'signin':doSignin();break;\n"
    @"case 'tasklist':doTasklist();break;\n"
    @"case 'gift':doGift();break;\n"
    @"case 'prog':doProg();break;\n"
    @"case 'complete':doComplete();break;\n"
    @"case 'award':doAward();break;\n"
    @"case 'vidfarm':doVidFarm();break;\n"
    @"case 'drawgift':doDrawGift();break;\n"
    @"case 'visit':doVisit();break;\n"
    @"case 'coin':doCoin();break;\n"
    @"case 'done':doDone();try{farmAdStep();}catch(e){}break;\n"
    @"default:break;}\n"
    @"}catch(e){P('tickErr '+String(e).slice(0,160));}};\n"
    @"try{if(/broccoli\\.uc\\.cn/.test(String(location.hostname||''))){window.__qkafFarm=(lsGet('ucaf_off_farm','0')==='1')?0:1;window.__qkafCoin=(lsGet('ucaf_off_coin','0')==='1')?0:1;window.__qkafSW=1;}else if(window.__nativeSW!==1){window.__qkafFarm=0;window.__qkafCoin=0;}window.__qkafEnabled=(window.__qkafFarm||window.__qkafCoin)?1:0;}catch(e){}try{if(/vctranscode|qhtmlext|domparser|about:blank/i.test(String(location.href||''))){window.__qkafEnabled=0;window.__qkafFarm=0;window.__qkafCoin=0;}}catch(e){}try{if(lsGet('ucaf_off','0')==='1'){window.__qkafEnabled=0;window.__qkafFarm=0;window.__qkafCoin=0;P('SWITCH off persisted -> stay disabled');}}catch(e){}try{\n"
    @" var _blv=lsGet('ucaf_ver_bl','');\n"
    @" if(_blv!==VER){var _d=todayStr();\n"
    @"  lsDel('ucaf_noearn_'+_d);lsDel('ucaf_cdom_'+_d);lsDel('ucaf_fad_'+_d);lsDel('ucaf_c2dead_'+_d);\n"
    @"  lsDel('ucaf_fad_next');lsDel('ucaf_cdom_next');lsDel('ucaf_c2_cool');lsDel('ucaf_c2tried_'+_d);try{var _rs=JSON.parse(lsGet('ucaf_risk','{}')||'{}');if(_rs&&_rs.cool){_rs.cool={farm:0,coin:0,all:0};_rs.strike=0;_rs.reason='';lsSet('ucaf_risk',JSON.stringify(_rs));P('RISK 冷却随版本重置已清空');}}catch(e){}\n"
    @"  lsSet('ucaf_ver_bl',VER);P('BL reset (new version '+VER+')');\n"
    @" }\n"
    @"}catch(e){}\n"
    @"P('UCAutoFarm '+VER+' JS installed');\n"
    @"})();\n"
    @"\n"
        ];
    });
    return js;
}

#pragma mark - v3.98 原生触摸注入（合成 JS 事件 isTrusted=false，农场气泡不认）

#include <dlfcn.h>
#include <mach/mach_time.h>

typedef void *QKHidEv;
static QKHidEv (*qkHidHand)(CFAllocatorRef, uint64_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, double, double, double, double, double, Boolean, Boolean, uint32_t);
static QKHidEv (*qkHidFinger)(CFAllocatorRef, uint64_t, uint32_t, uint32_t, uint32_t, double, double, Boolean, Boolean, uint32_t);
static void (*qkHidAppend)(QKHidEv, QKHidEv);
static int qkHidLoaded = -1;
static void QKHidInit(void) {
    if (qkHidLoaded >= 0) return;
    qkHidLoaded = 0;
    void *h = NULL;
    @try { h = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY); } @catch (NSException *e) {}
    if (!h) { QKLog(@"[TAP] IOKit dlopen failed"); return; }
    qkHidHand = (QKHidEv (*)(CFAllocatorRef, uint64_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, double, double, double, double, double, Boolean, Boolean, uint32_t))dlsym(h, "IOHIDEventCreateDigitizerEvent");
    qkHidFinger = (QKHidEv (*)(CFAllocatorRef, uint64_t, uint32_t, uint32_t, uint32_t, double, double, Boolean, Boolean, uint32_t))dlsym(h, "IOHIDEventCreateDigitizerFingerEvent");
    qkHidAppend = (void (*)(QKHidEv, QKHidEv))dlsym(h, "IOHIDEventAppendEvent");
    if (qkHidHand && qkHidAppend) qkHidLoaded = 1;
    QKLog([NSString stringWithFormat:@"[TAP] IOKit %@ hand=%d finger=%d", qkHidLoaded ? @"ok" : @"no", qkHidHand != NULL, qkHidFinger != NULL]);
}
static BOOL QKHidTap(CGFloat x, CGFloat y) {
    QKHidInit();
    if (!qkHidLoaded) return NO;
    BOOL done = NO;
    @try {
        uint64_t ts = mach_absolute_time();
        QKHidEv hand = qkHidHand(kCFAllocatorDefault, ts, 3, 0, 1, 3, 0, x, y, 0, 0, 0, 1, 1, 0);
        if (hand) {
            if (qkHidFinger) {
                QKHidEv fing = qkHidFinger(kCFAllocatorDefault, ts, 0, 2, 3, 0, 0, 1, 1, 0);
                if (fing) qkHidAppend(hand, fing);
            }
            id app = [UIApplication sharedApplication];
            SEL s = NSSelectorFromString(@"_enqueueHIDEvent:");
            if ([app respondsToSelector:s]) {
                ((void (*)(id, SEL, QKHidEv))objc_msgSend)(app, s, hand);
                done = YES;
            }
            CFRelease(hand);
        }
    } @catch (NSException *e) { QKLog([NSString stringWithFormat:@"[TAP] err %@", e.name]); }
    if (!done) QKLog(@"[TAP] _enqueueHIDEvent unavailable");
    QKLog([NSString stringWithFormat:@"[TAP] native tap %.0f,%.0f ok=%d", x, y, done]);
    return done;
}

static __weak WKWebView *qkTapWV = nil;
@interface QKTapBridge : NSObject <WKScriptMessageHandler> @end
@implementation QKTapBridge
- (void)userContentController:(WKUserContentController *)c didReceiveScriptMessage:(WKScriptMessage *)m {
    @try {
        NSDictionary *b = m.body;
        if ([b isKindOfClass:[NSDictionary class]]) {
            double x = [[b valueForKey:@"x"] doubleValue];
            double y = [[b valueForKey:@"y"] doubleValue];
            if (x > 0 || y > 0) {
                /* v3.99：JS 给的是 webview 内的 CSS 像素，HID 要的是窗口坐标，必须换算 */
                CGFloat tx = (CGFloat)x, ty = (CGFloat)y;
                WKWebView *wv = qkTapWV;
                if (wv) {
                    CGFloat z = wv.scrollView.zoomScale; if (z <= 0.01) z = 1.0;
                    CGPoint wp = [wv convertPoint:CGPointMake((CGFloat)x * z, (CGFloat)y * z) toView:nil];
                    tx = wp.x; ty = wp.y;
                    QKLog([NSString stringWithFormat:@"[TAP] map js %.0f,%.0f -> win %.0f,%.0f (frame %.0f,%.0f z=%.2f)", x, y, tx, ty, wv.frame.origin.x, wv.frame.origin.y, z]);
                } else {
                    QKLog(@"[TAP] no webview ref, use raw coords");
                }
                QKHidTap(tx, ty);
            }
        }
    } @catch (NSException *e) {}
}
@end
static QKTapBridge *qkTapBridge(void) { static QKTapBridge *b = nil; static dispatch_once_t once; dispatch_once(&once, ^{ b = [QKTapBridge new]; }); return b; }

static NSString *QKInjectJS(void);
static void QKAttach(id obj) {
    if (!obj) return;
    if ([obj isKindOfClass:[WKWebView class]]) {
        WKWebView *wv = (WKWebView *)obj;
        if (!qkWebViews) qkWebViews = [NSHashTable weakObjectsHashTable];
        BOOL isNew = ![qkWebViews containsObject:obj];
        [qkWebViews addObject:obj];
        qkTapWV = wv;
        if (isNew) {
            /* v3.90: 用 UserScript 注入到所有 frame（含跨域 iframe），广告按钮常在外层 iframe 里 */
            @try {
                WKUserContentController *ucc = wv.configuration.userContentController;
                if (ucc) {
                    BOOL has = NO;
                    for (WKUserScript *us in ucc.userScripts) { if ([us.source rangeOfString:@"__qkafInstalled"].location != NSNotFound) { has = YES; break; } }
                    if (!has) {
                        WKUserScript *us = [[WKUserScript alloc] initWithSource:QKInjectJS()
                                                                   injectionTime:WKUserScriptInjectionTimeAtDocumentEnd
                                                                forMainFrameOnly:NO];
                        [ucc addUserScript:us];
                        @try { [ucc addScriptMessageHandler:(id)qkTapBridge() name:@"ucaftap"]; } @catch (NSException *ex2) { QKLog([NSString stringWithFormat:@"attach tapbridge err %@", ex2.name]); }
                        QKLog([NSString stringWithFormat:@"attach WKWebView %p (%@) +userscript(all-frames)", obj, NSStringFromClass([obj class])]);
                    } else {
                        QKLog([NSString stringWithFormat:@"attach WKWebView %p (%@)", obj, NSStringFromClass([obj class])]);
                    }
                }
            } @catch (NSException *ex) { QKLog([NSString stringWithFormat:@"attach userscript err %@", ex.name]); }
        }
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


// ===== v3.66 ADSKIP: 视频/激励广告秒过（AVPlayer 加速 + 广告视图自动点跳过） =====
static IMP qkOrigAVSetRate = NULL;
static NSTimeInterval qkAdSkipLogAt = 0;
static int qkAdSkipCnt = 0;
static NSTimeInterval qkAdVideoAt = 0;
#ifndef QK_AV_SPEED
#define QK_AV_SPEED 0
#endif
static BOOL QKAdVideoRecent(void) { return qkAdVideoAt > 0 && ([[NSDate date] timeIntervalSince1970] - qkAdVideoAt) < 90; }
static BOOL QKClassLooksLikeAd(NSString *cn) {
    if (!cn.length) return NO;
    if ([cn hasPrefix:@"QK"] || [cn hasPrefix:@"UI"] || [cn hasPrefix:@"_UI"] || [cn hasPrefix:@"WK"] || [cn hasPrefix:@"AV"] || [cn hasPrefix:@"Web"] || [cn hasPrefix:@"NS"] || [cn hasPrefix:@"_NS"]) return NO;
    static NSArray *keys = nil; static dispatch_once_t once;
    dispatch_once(&once, ^{ keys = @[@"GDT",@"Ad",@"AD",@"CSJ",@"BUAd",@"Pangle",@"Sigmob",@"MBridge",@"Mintegral",@"AppLovin",@"Reward",@"Splash",@"Interstitial",@"KSAd",@"KSFull",@"KSVideo"]; });
    for (NSString *k in keys) { if ([cn rangeOfString:k].location != NSNotFound) return YES; }
    return NO;
}
static BOOL QKViewInAdContext(UIView *v) {
    int d = 0; UIResponder *cur = v;
    while (cur && d++ < 24) {
        if (QKClassLooksLikeAd(NSStringFromClass([cur class]))) return YES;
        cur = cur.nextResponder;
    }
    return NO;
}
static BOOL QKHasWebViewIn(UIView *v) {
    if ([v isKindOfClass:[WKWebView class]]) return YES;
    if (v.subviews.count == 0) return NO;
    NSMutableArray *st = [NSMutableArray arrayWithObject:v];
    int g = 0;
    while (st.count && g++ < 400) {
        UIView *x = [st lastObject]; [st removeLastObject];
        if ([x isKindOfClass:[WKWebView class]]) return YES;
        for (UIView *c in x.subviews) [st addObject:c];
    }
    return NO;
}
static UIViewController *QKDeepTopVC(UIViewController *vc, int depth) {
    if (!vc || depth > 12) return vc;
    UIViewController *last = vc;
    while (last.presentedViewController) last = last.presentedViewController;
    if (last != vc) return QKDeepTopVC(last, depth + 1);
    if ([vc isKindOfClass:[UINavigationController class]]) {
        UINavigationController *n = (UINavigationController *)vc;
        if (n.viewControllers.count) return QKDeepTopVC(n.viewControllers.lastObject, depth + 1);
    }
    if ([vc isKindOfClass:[UITabBarController class]]) {
        UITabBarController *t = (UITabBarController *)vc;
        if (t.selectedViewController) return QKDeepTopVC(t.selectedViewController, depth + 1);
    }
    for (UIViewController *c in vc.childViewControllers) {
        if (c.view.window && !c.view.hidden) { UIViewController *r = QKDeepTopVC(c, depth + 1); if (r) return r; }
    }
    return vc;
}
static UIViewController *QKTopVCAnyWindow(UIWindow **outWin) {
    UIViewController *best = nil; UIWindow *bw = nil;
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        if (!w.rootViewController || w.hidden || w.alpha < 0.05) continue;
        if (w.bounds.size.width < 50) continue;
        NSString *wcn = NSStringFromClass([w class]);
        if (qkFloatWin && w == qkFloatWin) continue;
        if ([wcn containsString:@"Keyboard"] || [wcn containsString:@"TextEffects"] || [wcn containsString:@"InputWindow"] || [wcn containsString:@"Shim"] || [wcn containsString:@"StatusBar"]) continue;
        UIViewController *t = QKDeepTopVC(w.rootViewController, 0);
        if (!t) continue;
        NSString *tcn = NSStringFromClass([t class]);
        if ([tcn containsString:@"Keyboard"] || [tcn containsString:@"InputWindow"] || [tcn containsString:@"Shim"]) continue;
        CGSize ss2 = [UIScreen mainScreen].bounds.size;
        BOOL full = (w.bounds.size.width >= ss2.width - 20 && w.bounds.size.height >= ss2.height - 20);
        if (!best || full) { best = t; bw = w; if (full) break; }
    }
    if (outWin) *outWin = bw;
    return best;
}
static BOOL QKClassLooksLikeAd(NSString *cls);
static BOOL QKAdContextActive(void) {
    if (![NSThread isMainThread]) return NO;
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        if (!w || w.hidden || w.alpha < 0.05 || w.bounds.size.width < 50) continue;
        NSMutableArray *stack = [NSMutableArray arrayWithObject:w];
        int guard = 0;
        while (stack.count && guard++ < 1200) {
            UIView *v = [stack lastObject]; [stack removeLastObject];
            if (QKClassLooksLikeAd(NSStringFromClass([v class]))) return YES;
            for (UIView *s in v.subviews) [stack addObject:s];
        }
    }
    return NO;
}
static void qkAVSetRate(id self, SEL _cmd, float rate) {
    if (qkOrigAVSetRate) {
        if (qkafEnabled && rate > 0.01f && rate < 8.0f && QKAdContextActive()) {
            if (([[NSDate date] timeIntervalSince1970] - qkAdSkipLogAt > 3)) { qkAdSkipLogAt = [[NSDate date] timeIntervalSince1970]; QKLog([NSString stringWithFormat:@"[ADSKIP] AVPlayer setRate %.2f -> %.2f (cnt=%d)", rate, rate, ++qkAdSkipCnt]); }
            rate = 12.0f;   /* v3.97: 32x -> 12x */
            if (QK_AV_SPEED <= 0) { rate = 1.0f; }   /* v4.03: 默认不加速，加速会被SDK判失败无奖励 */
            qkAdVideoAt = [[NSDate date] timeIntervalSince1970];
        }
        ((void (*)(id, SEL, float))qkOrigAVSetRate)(self, _cmd, rate);
    }
}
static NSString *QKViewText(UIView *v) {
    if ([v isKindOfClass:[UIButton class]]) {
        NSString *t = [(UIButton *)v currentTitle];
        if (!t.length) t = ((UIButton *)v).titleLabel.text;
        if (t.length) return t;
    }
    if ([v isKindOfClass:[UILabel class]]) { UILabel *lb = (UILabel *)v; NSString *t = lb.text; if (!t.length) t = lb.attributedText.string; if (t.length) return t; }
    if ([v respondsToSelector:@selector(attributedTitleForState:)]) { NSAttributedString *at = [(UIButton *)v attributedTitleForState:UIControlStateNormal]; if (at.string.length) return at.string; }
    NSString *al = v.accessibilityLabel;
    if (al.length) return al;
    if (v.subviews.count > 0 && v.subviews.count <= 3) {
        NSMutableString *ms = [NSMutableString string];
        for (UIView *c in v.subviews) {
            if ([c isKindOfClass:[UILabel class]]) { NSString *t = ((UILabel *)c).text; if (t.length) [ms appendString:t]; }
            else if ([c isKindOfClass:[UIButton class]]) { NSString *t = [(UIButton *)c currentTitle]; if (t.length) [ms appendString:t]; }
            if (ms.length > 12) break;
        }
        if (ms.length) return ms;
    }
    return nil;
}
static void QKFireGestureOn(UIView *v) {
    @try {
        for (UIGestureRecognizer *gr in v.gestureRecognizers) {
            if (![gr isKindOfClass:[UITapGestureRecognizer class]]) continue;
            NSArray *ts = [gr valueForKey:@"_targets"];
            for (id t in ts) {
                id target = [t valueForKey:@"_target"];
                NSValue *av = [t valueForKey:@"_action"];
                SEL sel = (SEL)[av pointerValue];
                if (target && sel) ((void (*)(id, SEL, id))objc_msgSend)(target, sel, gr);
            }
        }
    } @catch (NSException *e) {}
}
static void QKTapView(UIView *v) {
    /* v4.01: 广告页的「跳过 / 残忍离开」只认真实触摸，先投 HID，再走控件事件兜底 */
    @try {
        if (v && v.window && v.window.bounds.size.width > 20 && !v.hidden && v.alpha > 0.05) {
            UIWindow *vw = v.window;
            CGRect wr = [v convertRect:v.bounds toView:vw];
            CGFloat tx = wr.origin.x + wr.size.width / 2.0, ty = wr.origin.y + wr.size.height / 2.0;
            CGFloat sx = tx + vw.frame.origin.x, sy = ty + vw.frame.origin.y;
            if (sx > 1 && sy > 1) {
                QKHidTap(sx, sy);
                QKLog([NSString stringWithFormat:@"[ADSKIP] hid tap %.0f,%.0f %@ win=%@ lv=%.0f f=%.0f,%.0f %.0fx%.0f", sx, sy, NSStringFromClass([v class]), NSStringFromClass([vw class]), (double)vw.windowLevel, vw.frame.origin.x, vw.frame.origin.y, vw.frame.size.width, vw.frame.size.height]);
            }
        }
    } @catch (NSException *e) {}
    if ([v isKindOfClass:[UIControl class]]) {
        [(UIControl *)v sendActionsForControlEvents:UIControlEventTouchUpInside];
        [(UIControl *)v sendActionsForControlEvents:UIControlEventTouchUpOutside];
    }
    QKFireGestureOn(v);
    UIView *sp = v.superview;
    int up = 0;
    while (sp && up++ < 6) {
        if (sp.gestureRecognizers.count) QKFireGestureOn(sp);
        if ([sp isKindOfClass:[UIControl class]]) { [(UIControl *)sp sendActionsForControlEvents:UIControlEventTouchUpInside]; [(UIControl *)sp sendActionsForControlEvents:UIControlEventTouchUpOutside]; }
        sp = sp.superview;
    }
    @try { if ([v.superview respondsToSelector:@selector(accessibilityActivate)]) { BOOL (*fn2)(id, SEL) = (BOOL (*)(id, SEL))objc_msgSend; fn2(v.superview, @selector(accessibilityActivate)); } } @catch (NSException *e) {}
    @try { if ([v respondsToSelector:@selector(accessibilityActivate)]) { BOOL (*fn)(id, SEL) = (BOOL (*)(id, SEL))objc_msgSend; fn(v, @selector(accessibilityActivate)); } } @catch (NSException *e) {}
}

static UIView *QKFindTextButton(NSArray *want) {
    if (![NSThread isMainThread]) return nil;
    for (UIWindow *w in [[UIApplication sharedApplication].windows reverseObjectEnumerator]) {
        if (!w || w.hidden || w.alpha < 0.05 || w.bounds.size.width < 50) continue;
        NSMutableArray *st = [NSMutableArray arrayWithObject:w];
        int g = 0;
        while (st.count && g++ < 1500) {
            UIView *v = [st lastObject]; [st removeLastObject];
            for (UIView *c in v.subviews) [st addObject:c];
            if (v.hidden || v.alpha < 0.05) continue;
            NSString *raw = QKViewText(v);
            if (!raw.length || raw.length > 16) continue;
            NSString *t = [[raw stringByReplacingOccurrencesOfString:@" " withString:@""] stringByReplacingOccurrencesOfString:@"\n" withString:@""];
            for (NSString *k in want) { if ([t containsString:k]) return v; }
        }
    }
    return nil;
}
static void QKAdHardClose(void) {
    NSArray *wins = [UIApplication sharedApplication].windows;
    NSMutableArray *wd = [NSMutableArray array];
    for (UIWindow *w in wins) { if (w.hidden) continue; [wd addObject:[NSString stringWithFormat:@"%@ %.0fx%.0f", NSStringFromClass([w class]), w.bounds.size.width, w.bounds.size.height]]; }
    /* 1) 广告落地网页：直接 goBack 回上一页 */
    NSMutableArray *stk = [NSMutableArray array];
    for (UIWindow *w in wins) { if (!w.hidden && w.alpha >= 0.05) [stk addObject:w]; }
    WKWebView *hitWv = nil; NSString *hitU = nil;
    int g = 0;
    while (stk.count && g++ < 4000) {
        UIView *v = [stk lastObject]; [stk removeLastObject];
        for (UIView *c in v.subviews) [stk addObject:c];
        if (![v isKindOfClass:[WKWebView class]]) continue;
        WKWebView *wv = (WKWebView *)v;
        NSString *u = @"";
        @try { u = [wv.URL absoluteString] ?: @""; } @catch (NSException *e) {}
        BOOL adUrl = [u containsString:@"vctranscode"] || [u containsString:@"qhtmlext"] || [u containsString:@"pangolin"] || [u containsString:@"pglstatp"] || [u containsString:@"endcard"] || [u containsString:@"toutiao"] || [u containsString:@"tanx"] || [u containsString:@"gdt"] || [u containsString:@"sigmob"] || [u containsString:@"mintegral"];
        if (adUrl && [wv canGoBack]) { hitWv = wv; hitU = u; break; }
    }
    if (hitWv) {
        if ([hitWv canGoBack]) {
            [hitWv goBack];
            QKLog([NSString stringWithFormat:@"[ADSKIP] hardclose goBack %@ | wins=%@", [hitU substringToIndex:MIN((NSUInteger)64, hitU.length)], [wd componentsJoinedByString:@","]]);
            return;
        }
        /* 广告落地页没有历史：把它所在的整层容器隐藏（保留主页面 webview） */
        UIView *holdW = nil; UIView *curW = hitWv; int upW = 0;
        while (curW && upW++ < 12) {
            UIView *sup = curW.superview;
            if (!sup) break;
            if ([sup isKindOfClass:[UIWindow class]]) break;
            int wvCnt = 0;
            NSMutableArray *st2 = [NSMutableArray arrayWithObject:sup];
            int g2 = 0;
            while (st2.count && g2++ < 600) {
                UIView *x = [st2 lastObject]; [st2 removeLastObject];
                if ([x isKindOfClass:[WKWebView class]]) wvCnt++;
                for (UIView *c in x.subviews) [st2 addObject:c];
            }
            if (wvCnt > 1) break;
            if (sup.subviews.count < 1) break;
            holdW = sup;
            curW = sup;
        }
        if (holdW) {
            holdW.hidden = YES;
            QKLog([NSString stringWithFormat:@"[ADSKIP] hardclose hide adweb %@ %.0fx%.0f %@", NSStringFromClass([holdW class]), holdW.frame.size.width, holdW.frame.size.height, [hitU substringToIndex:MIN((NSUInteger)48, hitU.length)]]);
            return;
        }
        QKLog([NSString stringWithFormat:@"[ADSKIP] hardclose adweb no-back-nocontainer %@", [hitU substringToIndex:MIN((NSUInteger)56, hitU.length)]]);
    }
    /* 2) 广告 SDK 的缩小尺寸悬浮窗口：直接隐藏（不碰全屏主窗口、悬浮开关窗、键盘窗） */
    CGSize ss = [UIScreen mainScreen].bounds.size;
    for (UIWindow *w in wins) {
        if (!w || w.hidden || w.alpha < 0.05) continue;
        if (w == qkFloatWin) continue;
        NSString *cn = NSStringFromClass([w class]);
        if ([cn containsString:@"TextEffects"] || [cn containsString:@"Keyboard"] || [cn containsString:@"StatusBar"]) continue;
        if (w.bounds.size.width < 60 || w.bounds.size.height < 60) continue;
        if (w.bounds.size.width >= ss.width - 20 && w.bounds.size.height >= ss.height - 20) continue;
        if (QKHasWebViewIn(w)) continue;
        w.hidden = YES;
        QKLog([NSString stringWithFormat:@"[ADSKIP] hardclose hide win %@ %.0fx%.0f", cn, w.bounds.size.width, w.bounds.size.height]);
        return;
    }
    /* 3a) UC 单页容器（WCPSinglePage 等）：沿 VC 链调关闭方法 -> 摘除 -> 隐藏 view */
    UIViewController *tv0 = QKTopVCAnyWindow(nil);
    if (tv0) {
        NSString *c0 = NSStringFromClass([tv0 class]);
        BOOL isWcp = ([c0 containsString:@"WCP"] || [c0 containsString:@"SinglePage"] || [c0 containsString:@"Reader"] || [c0 containsString:@"Article"]);
        if (isWcp) {
            NSArray *sels = @[@"close", @"closePage", @"closeAction:", @"closeAction", @"backAction:", @"onClose", @"closeSelf", @"dismissPage", @"popPage", @"closeSinglePage", @"closeCurrentPage", @"popViewControllerAnimated:", @"popToRootViewControllerAnimated:"];
            UIViewController *vc = tv0; int lv = 0;
            while (vc && lv++ < 5) {
                NSString *cn2 = NSStringFromClass([vc class]);
                for (NSString *sn in sels) {
                    SEL sl = NSSelectorFromString(sn);
                    if (![vc respondsToSelector:sl]) continue;
                    @try {
                        if ([sn hasSuffix:@":"] && [sn containsString:@"Animated"]) { ((void (*)(id, SEL, BOOL))objc_msgSend)(vc, sl, NO); }
                        else if ([sn hasSuffix:@":"]) { ((void (*)(id, SEL, id))objc_msgSend)(vc, sl, nil); }
                        else { ((void (*)(id, SEL))objc_msgSend)(vc, sl); }
                        QKLog([NSString stringWithFormat:@"[ADSKIP] hardclose call %@ on %@", sn, cn2]);
                        return;
                    } @catch (NSException *ex) { QKLog([NSString stringWithFormat:@"[ADSKIP] hardclose %@ on %@ threw %@", sn, cn2, ex.name]); }
                }
                vc = vc.parentViewController;
            }
            /* 摘除 + 隐藏：把单页从容器上摘下来（等效关闭） */
            UIView *pv = tv0.view;
            @try {
                [tv0 willMoveToParentViewController:nil];
                [pv removeFromSuperview];
                [tv0 removeFromParentViewController];
                QKLog([NSString stringWithFormat:@"[ADSKIP] hardclose detach %@", c0]);
                return;
            } @catch (NSException *ex) { QKLog([NSString stringWithFormat:@"[ADSKIP] hardclose detach threw %@", ex.name]); }
            pv.hidden = YES;
            QKLog([NSString stringWithFormat:@"[ADSKIP] hardclose hide vcview %@", c0]);
            return;
        }
    }
    /* 3b) dismiss / pop 最上层 VC（不碰首页/主容器，避免把 App 自己踢出去） */
    UIViewController *tv = tv0;
    if (tv) {
        NSString *cnb = NSStringFromClass([tv class]);
        if ([cnb containsString:@"Home"] || [cnb containsString:@"Main"] || [cnb containsString:@"TabBar"] || [cnb containsString:@"Root"] || [cnb containsString:@"Left"]) {
            QKLog([NSString stringWithFormat:@"[ADSKIP] hardclose skip-mainvc %@", cnb]);
            return;
        }
        if (tv.presentingViewController && !tv.isBeingDismissed) {
            QKLog([NSString stringWithFormat:@"[ADSKIP] hardclose dismiss %@", NSStringFromClass([tv class])]);
            [tv dismissViewControllerAnimated:NO completion:nil];
            return;
        }
        UINavigationController *nv = tv.navigationController;
        if (nv && nv.viewControllers.count > 1) {
            QKLog([NSString stringWithFormat:@"[ADSKIP] hardclose pop %@ nav=%d", NSStringFromClass([tv class]), (int)nv.viewControllers.count]);
            [nv popViewControllerAnimated:NO];
            return;
        }
    }
    UIViewController *tv3 = QKTopVCAnyWindow(nil);
    QKLog([NSString stringWithFormat:@"[ADSKIP] hardclose none wins=%@ topvc=%@", [wd componentsJoinedByString:@","], tv3 ? NSStringFromClass([tv3 class]) : @"nil"]);
}
static void QKTrySkipAd(void) {
    /* v4.35: 用户明确要求移除广告自动点击（会反复弹窗、还会导致暂无广告填充） */
    return;
    if (!qkafEnabled) return;
    if (![NSThread isMainThread]) return;
    static NSTimeInterval qkAdOnAt = 0;
    NSTimeInterval qkNowS = [[NSDate date] timeIntervalSince1970];
    BOOL qkAdOn = QKAdContextActive();
    if (qkAdOn) { if (!qkAdOnAt) { qkAdOnAt = qkNowS; QKLog(@"[ADSKIP] ad context on, 1.5s 后开始找跳过"); } }
    else { qkAdOnAt = 0; }
    static BOOL qkGateSet = NO;
    if (qkAdOn != qkGateSet) {
        qkGateSet = qkAdOn;
        WKWebView *gw = qkTapWV;
        if (gw) { @try { [gw evaluateJavaScript:[NSString stringWithFormat:@"window.__qkAdGate=%d;window.__qkAdGateAt=Date.now();", qkAdOn ? 1 : 0] completionHandler:nil]; } @catch (NSException *e) {} }
        QKLog([NSString stringWithFormat:@"[ADSKIP] gate -> %d", qkAdOn ? 1 : 0]);
    }
    if (qkAdOn && qkNowS - qkAdOnAt < 1.5) return;
    static NSTimeInterval qkAdHardAt = 0;
    if (qkAdOn) {
        if (!qkAdHardAt) qkAdHardAt = qkNowS;
        if (qkNowS - qkAdHardAt > 45) {
            if (QKAdVideoRecent()) {
                if (!qkAdSkipLogAt || qkNowS - qkAdSkipLogAt > 10) { qkAdSkipLogAt = qkNowS; QKLog(@"[ADSKIP] video recent -> hold hardclose"); }
                qkAdHardAt = qkNowS;
            } else { qkAdHardAt = qkNowS; QKAdHardClose(); return; }
        }
    } else { qkAdHardAt = 0; }
    NSArray *wins = [UIApplication sharedApplication].windows;
    if (!wins.count) return;
    UIView *bestSkip = nil; NSString *bestSkipTxt = nil; UIView *bestSkipWin = nil;
    UIView *bestClose = nil; NSString *bestCloseTxt = nil; UIView *bestCloseWin = nil;
    UIView *bestClaim = nil; NSString *bestClaimTxt = nil; UIView *bestClaimWin = nil;
    UIView *bestCorner = nil; UIView *bestCornerWin = nil; NSString *bestCornerDesc = nil; CGFloat bestCornerArea = 1e9;
    NSMutableArray *dump = [NSMutableArray array];
    NSMutableArray *winDump = [NSMutableArray array];
    for (NSInteger wi = (NSInteger)wins.count - 1; wi >= 0; wi--) {
        UIWindow *kw = wins[wi];
        if (!kw || kw.hidden || kw.alpha < 0.05 || kw.bounds.size.width < 50 || kw.bounds.size.height < 50) continue;
        if (winDump.count < 6) [winDump addObject:[NSString stringWithFormat:@"%@|%.0fx%.0f", NSStringFromClass([kw class]), kw.bounds.size.width, kw.bounds.size.height]];
        NSMutableArray *stack = [NSMutableArray arrayWithObject:kw];
        int guard = 0;
        while (stack.count && guard++ < 1800) {
            UIView *v = [stack lastObject]; [stack removeLastObject];
            for (UIView *sv in v.subviews) [stack addObject:sv];
            if (v.hidden || v.alpha < 0.05 || v.window != kw) continue;
            if (!QKViewInAdContext(v)) continue;
            NSString *raw = QKViewText(v);
            if (dump.count < 16 && v.subviews.count == 0) {
                NSString *dt = raw;
                if (dt.length && dt.length < 20) [dump addObject:[NSString stringWithFormat:@"%@|\"%@\"|%.0f,%.0f", NSStringFromClass([v class]), dt, v.frame.origin.x, v.frame.origin.y]];
            }
            CGRect wr = [v convertRect:v.bounds toView:kw];
            BOOL badTxt = raw.length && ([raw containsString:@"反馈"] || [raw containsString:@"举报"] || [raw containsString:@"广告"] || [raw containsString:@"下载"] || [raw containsString:@"安装"] || [raw containsString:@"去完成"] || [raw containsString:@"查看详情"] || [raw containsString:@"立即"] || [raw containsString:@"体验"] || [raw containsString:@"打开"] || [raw containsString:@"领取"]);
            if (!badTxt && v.userInteractionEnabled && wr.size.width >= 18 && wr.size.width <= 110 && wr.size.height >= 16 && wr.size.height <= 90 && wr.size.width * wr.size.height >= 200 && wr.origin.y < 90 && wr.origin.x > kw.bounds.size.width * 0.80 && wr.origin.x + wr.size.width <= kw.bounds.size.width + 12) {
                BOOL clicky = [v isKindOfClass:[UIControl class]] || v.gestureRecognizers.count > 0 || (v.accessibilityTraits & UIAccessibilityTraitButton) || v.accessibilityLabel.length > 0;
                if (clicky && wr.size.width * wr.size.height < bestCornerArea) {
                    bestCornerArea = wr.size.width * wr.size.height; bestCorner = v; bestCornerWin = kw;
                    bestCornerDesc = [NSString stringWithFormat:@"%@ \"%@\" %.0f,%.0f %.0fx%.0f", NSStringFromClass([v class]), raw ? raw : @"", wr.origin.x, wr.origin.y, wr.size.width, wr.size.height];
                }
            }
            if (!raw.length) continue;
            NSString *txt = [[[raw stringByReplacingOccurrencesOfString:@" " withString:@""] stringByReplacingOccurrencesOfString:@"\n" withString:@""] stringByReplacingOccurrencesOfString:@"\t" withString:@""];
            if (!txt.length || txt.length > 24) continue;
            /* v4.03: 三段式 —— 跳过 -> 继续领取 -> 残忍离开 */
            /* v4.05: 广告 CTA（继续体验/下载/安装…）绝不能点，点了就跳落地页，奖励作废 */
            BOOL isCta = [txt containsString:@"体验"] || [txt containsString:@"下载"] || [txt containsString:@"安装"] || [txt containsString:@"浏览"] || [txt containsString:@"前往"] || [txt containsString:@"打开"] || [txt containsString:@"查看详情"] || [txt containsString:@"了解"];
            if (isCta) continue;
            BOOL isSkip = [txt containsString:@"跳过"] || [txt containsString:@"Skip"] || [txt containsString:@"SKIP"];
            BOOL isClaim = [txt containsString:@"继续领取"] || [txt containsString:@"继续观看"] || [txt containsString:@"继续收看"] || [txt containsString:@"继续播放"] || [txt containsString:@"领取奖励"] || [txt containsString:@"开心收下"] || [txt containsString:@"奖励已到账"] || [txt containsString:@"知道了"];
            BOOL isExit = [txt containsString:@"残忍离开"] || [txt containsString:@"残忍退出"] || [txt containsString:@"坚持退出"] || [txt containsString:@"直接退出"] || [txt containsString:@"放弃奖励"] || [txt containsString:@"确认退出"] || [txt containsString:@"立即退出"] || [txt containsString:@"关闭"] || [txt isEqualToString:@"退出"] || [txt isEqualToString:@"收起"] || [txt isEqualToString:@"×"] || [txt isEqualToString:@"X"];
            if (isSkip) { if (!bestSkip) { bestSkip = v; bestSkipTxt = txt; bestSkipWin = kw; } }
            else if (isClaim) { if (!bestClaim) { bestClaim = v; bestClaimTxt = txt; bestClaimWin = kw; } }
            else if (isExit && (qkAdOn || QKAdVideoRecent())) { if (!bestClose) { bestClose = v; bestCloseTxt = txt; bestCloseWin = kw; } }
        }
    }
    /* v4.33 一次广告只走一遍：跳过 -> 继续领取 -> 残忍离开；广告窗关了奖励弹窗仍继续处理 */
    static NSTimeInterval qkStepAt = 0;
    static int qkStepSeq = 0;
    static BOOL qkSkipHit = NO;
    static BOOL qkAdDone = NO;
    static NSTimeInterval qkAdSessAt = 0;
    NSTimeInterval qkT2 = [[NSDate date] timeIntervalSince1970];
    BOOL qkSess = qkAdOn || QKAdVideoRecent();
    if (!qkSess) { qkAdDone = NO; qkSkipHit = NO; qkStepSeq = 0; qkAdSessAt = 0; }
    if (qkSess && !qkAdSessAt) { qkAdSessAt = qkT2; QKLog(@"[ADSKIP] 广告开始 跳过->继续领取->残忍离开"); }
    if (qkSess && qkAdSessAt && qkT2 - qkAdSessAt > 180) { qkAdSessAt = qkT2; qkAdDone = NO; qkSkipHit = NO; qkStepSeq = 0; }
    UIView *pick = nil; NSString *pickTxt = nil; int pickKind = 0; /* 1=skip 2=claim 3=exit */
    if (qkSess && qkAdDone) {
        static NSTimeInterval qkDoneLogAt = 0;
        if (!qkDoneLogAt || qkT2 - qkDoneLogAt > 10) { qkDoneLogAt = qkT2; QKLog(@"[ADSKIP] 本次已点完三步 -> 停手"); }
        return;
    }
    if (qkSess && !qkAdDone) {
        if (!qkSkipHit && bestSkip && qkAdOnAt > 0 && qkT2 - qkAdOnAt >= 1.0) { pick = bestSkip; pickTxt = bestSkipTxt; pickKind = 1; }
        else if (bestClaim) { pick = bestClaim; pickTxt = bestClaimTxt; pickKind = 2; }
        else if (qkSkipHit && bestClose && qkT2 - qkStepAt >= 1.5) { pick = bestClose; pickTxt = bestCloseTxt; pickKind = 3; }
        else if (!qkSkipHit && bestClose && qkAdOnAt > 0 && qkT2 - qkAdOnAt >= 4) { pick = bestClose; pickTxt = bestCloseTxt; pickKind = 3; }
    }
    if (pick && qkT2 - qkStepAt < 1.5) return;
    if (pick) {
        qkStepAt = qkT2;
        qkStepSeq++;
        UIView *tp = pick; int up4 = 0;
        while (tp && up4++ < 5 && ![tp isKindOfClass:[UIControl class]]) tp = tp.superview;
        if (!tp || ![tp isKindOfClass:[UIControl class]]) tp = pick;
        QKLog([NSString stringWithFormat:@"[ADSKIP] tap#%d %@ \"%@\" -> %@", qkStepSeq, (pickKind == 1 ? @"跳过" : (pickKind == 2 ? @"继续领取" : @"残忍离开")), pickTxt, NSStringFromClass([tp class])]);
        if (pickKind == 1) { qkSkipHit = YES; }
        else if (pickKind == 3) { qkAdDone = YES; QKLog(@"[ADSKIP] 已点残忍离开 -> 本次广告结束"); }
        if (qkStepSeq > 6) { qkAdDone = YES; QKLog(@"[ADSKIP] 步数超限 -> 本次广告停手"); }
        QKTapView(tp);
        return;
    }
    
if (0) {
        /* v4.03: 旧的多段兜底逻辑已由上面的阶梯取代 */
    } else if (bestCorner) {
        QKTapView(bestCorner);
        if (!qkAdSkipLogAt || [[NSDate date] timeIntervalSince1970] - qkAdSkipLogAt > 3) { qkAdSkipLogAt = [[NSDate date] timeIntervalSince1970]; QKLog([NSString stringWithFormat:@"[ADSKIP] corner tap %@", bestCornerDesc]); }
    } else if (dump.count) {
        static NSTimeInterval lastDump = 0;
        static NSTimeInterval stuckAt = 0;
        NSTimeInterval nowT = [[NSDate date] timeIntervalSince1970];
        if (!stuckAt) stuckAt = nowT;
        if (nowT - lastDump > 20) {
            lastDump = nowT;
            UIViewController *tv = QKTopVCAnyWindow(nil);
            NSString *vcChain = tv ? NSStringFromClass([tv class]) : @"nil";
            if (tv.parentViewController) vcChain = [NSString stringWithFormat:@"%@<-%@", vcChain, NSStringFromClass([tv.parentViewController class])];
            QKLog([NSString stringWithFormat:@"[ADSKIP] no-btn dump(wins=%d topvc=%@ %@): %@", (int)wins.count, vcChain, [winDump componentsJoinedByString:@","], [dump componentsJoinedByString:@" ; "]]);
        }
        if (nowT - stuckAt > 8) {
            stuckAt = nowT;
            /* --- v3.76: 激励任务墙（去完成/完成得）——原生遮罩，直接隐藏 --- */
            NSMutableArray *wallRows = [NSMutableArray array];
            for (UIWindow *w in [UIApplication sharedApplication].windows) {
                if (w.hidden || w.alpha < 0.05 || w.bounds.size.width < 50) continue;
                NSMutableArray *st2 = [NSMutableArray arrayWithObject:w];
                int g2 = 0;
                while (st2.count && g2++ < 1500) {
                    UIView *x = [st2 lastObject]; [st2 removeLastObject];
                    for (UIView *c in x.subviews) [st2 addObject:c];
                    if (x.hidden || x.alpha < 0.05) continue;
                    NSString *tx = QKViewText(x);
                    if (!tx.length) continue;
                    if ([tx containsString:@"去完成"] || [tx containsString:@"完成得"] || [tx containsString:@"下载并安装"] || [tx containsString:@"立即下载"]) {
                        if (wallRows.count < 40) [wallRows addObject:x];
                    }
                }
            }
            if (wallRows.count >= 2) {
                UIViewController *wtv = QKTopVCAnyWindow(nil);
                NSString *wtc = wtv ? NSStringFromClass([wtv class]) : @"";
                if ([wtc containsString:@"WCP"] || [wtc containsString:@"SinglePage"] || QKAdContextActive()) {
                    /* 广告/单页上下文里不动列表，避免误伤 */
                } else {
                UIView *anc = wallRows.firstObject;
                for (UIView *r2 in wallRows) {
                    UIView *a = anc;
                    NSMutableSet *chain = [NSMutableSet set];
                    while (a) { [chain addObject:[NSValue valueWithNonretainedObject:a]]; a = a.superview; }
                    UIView *b = r2;
                    while (b && ![chain containsObject:[NSValue valueWithNonretainedObject:b]]) b = b.superview;
                    if (b) anc = b;
                }
                UIView *hold = nil; UIView *cur2 = anc;
                int up2 = 0;
                while (cur2 && up2++ < 20) {
                    if (![cur2 isKindOfClass:[UIWindow class]] && !QKHasWebViewIn(cur2)) hold = cur2;
                    cur2 = cur2.superview;
                }
                if (hold && hold != (UIView *)hold.window) {
                    CGRect hf = hold.frame;
                    hold.hidden = YES;
                    if (qkAdSkipLogAt == 0 || nowT - qkAdSkipLogAt > 1) { qkAdSkipLogAt = nowT; }
                    QKLog([NSString stringWithFormat:@"[ADSKIP] wall hide %@ rows=%d %.0fx%.0f", NSStringFromClass([hold class]), (int)wallRows.count, hf.size.width, hf.size.height]);
                    return;
                }
                QKLog([NSString stringWithFormat:@"[ADSKIP] wall found rows=%d but no hidable ancestor(anc=%@)", (int)wallRows.count, anc ? NSStringFromClass([anc class]) : @"nil"]);
                }
            }
            UIViewController *target = nil;
            UIWindow *twin = nil;
            UIViewController *deep = QKTopVCAnyWindow(&twin);
            if (deep) {
                UIViewController *p = deep;
                while (p.presentedViewController) p = p.presentedViewController;
                if (p.presentingViewController) target = p;
                else if (p.parentViewController && p != p.parentViewController) target = p;
            }
            NSString *tcn = target ? NSStringFromClass([target class]) : @"";
            if (target && ([tcn containsString:@"Home"] || [tcn containsString:@"Main"] || [tcn containsString:@"TabBar"] || [tcn containsString:@"Left"])) { target = nil; }
            if (target && QKAdVideoRecent()) {
                if (qkAdSkipLogAt == 0 || nowT - qkAdSkipLogAt > 10) { qkAdSkipLogAt = nowT; QKLog([NSString stringWithFormat:@"[ADSKIP] video recent -> hold fallback (%@)", tcn]); }
                target = nil;
            }
            if (target && ([tcn containsString:@"WCP"] || [tcn containsString:@"SinglePage"] || [tcn containsString:@"Container"] || [tcn containsString:@"Navigation"])) {
                if (qkAdSkipLogAt == 0 || nowT - qkAdSkipLogAt > 15) { qkAdSkipLogAt = nowT; QKLog([NSString stringWithFormat:@"[ADSKIP] fallback skip normal container %@", tcn]); }
                target = nil;
            }
            if (target) {
                [target dismissViewControllerAnimated:NO completion:nil];
                if (target.navigationController && target.navigationController.viewControllers.count > 1) [target.navigationController popViewControllerAnimated:NO];
                QKLog([NSString stringWithFormat:@"[ADSKIP] fallback dismiss %@ (parent=%@ nav=%d)", NSStringFromClass([target class]), target.parentViewController ? NSStringFromClass([target.parentViewController class]) : @"nil", (int)(target.navigationController ? target.navigationController.viewControllers.count : 0)]);
            } else {
                UIWindow *mw = [UIApplication sharedApplication].windows.firstObject;
                UINavigationController *nc = mw.rootViewController.navigationController;
                if (nc && nc.viewControllers.count > 1) { [nc popViewControllerAnimated:NO]; QKLog(@"[ADSKIP] fallback nav pop"); }
                else {
                    for (UIWindow *w in [UIApplication sharedApplication].windows) {
                        UIViewController *r = w.rootViewController;
                        UINavigationController *n2 = r.navigationController;
                        if (!w.hidden && n2 && n2.viewControllers.count > 1) { [n2 popViewControllerAnimated:NO]; QKLog(@"[ADSKIP] fallback nav pop2"); break; }
                    }
                }
            }
        }
    }
}

static NSTimeInterval qkLastFarmAt = 0;
static NSTimeInterval qkAutoOpenAt = 0;
static NSTimeInterval qkOffFarmAt = 0;
static int qkAutoOpenN = 0;

/* v4.12: 打开 App 停在首页时，自动把主 WebView 打开到农场页，确保静默任务能直接开跑 */
/* v4.37: 判定改为“看得见的那个主 WebView 是否在农场页”，后台仍有农场页不再算数；
   并识别 1688/淘宝的 punish、x5secdata 验证页，5 秒后就往回拉 */
static void QKAutoFarmOpen(void) {
    if (!qkafEnabled || !qkafFarm) return;
    if (!qkafFarm || !qkGotReport) return;   /* v4.52 only when page-confirmed farm switch is on */
    if (qkJsEn == 0) return;   /* 面板里已关闭，不再自动打开 */
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    if (now - qkAutoOpenAt < 15.0) return;
    UIViewController *tv = QKTopVCAnyWindow(nil);
    NSString *cn = tv ? NSStringFromClass([tv class]) : @"";
    if (!cn.length) return;
    if ([cn rangeOfString:@"Keyboard" options:NSCaseInsensitiveSearch].location != NSNotFound) return;
    if ([cn rangeOfString:@"Video" options:NSCaseInsensitiveSearch].location != NSNotFound) return;
    if (QKAdContextActive()) return;
    WKWebView *best = nil; CGFloat bestA = 0;
    for (WKWebView *wv in [qkWebViews allObjects]) {
        if (!wv.window || wv.hidden) continue;
        if (wv.bounds.size.width < 100 || wv.bounds.size.height < 100) continue;
        CGFloat a = wv.bounds.size.width * wv.bounds.size.height;
        if (a > bestA) { bestA = a; best = wv; }
    }
    if (!best) return;
    NSString *u = best.URL.absoluteString ?: @"";
    if ([u rangeOfString:@"ucfarm/routes/farm"].location != NSNotFound) {
        qkLastFarmAt = now; qkOffFarmAt = 0; qkAutoOpenN = 0; return;
    }
    BOOL onUcHome = (u.length == 0 || [u rangeOfString:@"homepage.ucweb"].location != NSNotFound);
        if (qkLastFarmAt <= 0 && !onUcHome) return;   /* v4.44: 在UC首页(刚开App)也允许拉进农场，其余页面不抢 */
    BOOL risky = ([u rangeOfString:@"punish"].location != NSNotFound
                  || [u rangeOfString:@"x5secdata"].location != NSNotFound
                  || [u rangeOfString:@"captcha"].location != NSNotFound
                  || [u rangeOfString:@"/verify"].location != NSNotFound);
    if (qkOffFarmAt <= 0) qkOffFarmAt = now;
    NSTimeInterval wait = onUcHome ? 3.0 : (risky ? 5.0 : 12.0);
    if (now - qkOffFarmAt < wait) return;
    if (qkAutoOpenN >= 12) return;
    qkAutoOpenAt = now;
    qkAutoOpenN++;
    if (risky) QKLog([NSString stringWithFormat:@"AUTOOPEN 检测到验证/风控页(第%d次) -> 拉回农场页", qkAutoOpenN]);
    NSString *fu = @"https://broccoli.uc.cn/apps/ucfarm/routes/farm?uc_param_str=dnfrpfbivesscpgimibtbmnijblauputogpintnwktprchmtkp&entry=main_site";
    QKLog([NSString stringWithFormat:@"AUTOOPEN farm #%d top=%@ from=%@", qkAutoOpenN, cn, (u.length > 70 ? [u substringToIndex:70] : u)]);
    NSURLRequest *rq = [NSURLRequest requestWithURL:[NSURL URLWithString:fu]];
    dispatch_async(dispatch_get_main_queue(), ^{ [best loadRequest:rq]; });
}
static void QKPump(void) {
    NSArray *wvs = [qkWebViews allObjects];
    if (!wvs.count) return;
    for (WKWebView *wv in wvs) {
        @try {
            [wv evaluateJavaScript:@"(function(){try{return (window.__qkafInstalled?1:0)+'|'+String(location.href||'')+'|'+((window.__qkafEnabled===0)?0:1)+'|'+(window.__qkafSW?((window.__qkafFarm===0)?0:1):'x')+'|'+(window.__qkafSW?((window.__qkafCoin===0)?0:1):'x')}catch(e){return '0||1'}})()"
                 completionHandler:^(id result, NSError *err) {
                if (![result isKindOfClass:[NSString class]]) return;
                NSArray *parts = [(NSString *)result componentsSeparatedByString:@"|"];
                NSString *inst = parts.count ? parts[0] : @"0";
                NSString *curUrl = parts.count > 1 ? parts[1] : @"";
                if (parts.count > 2) { qkJsEn = [[parts objectAtIndex:2] intValue]; }
                if (parts.count > 4) { NSString *fs = [parts objectAtIndex:3]; NSString *cs = [parts objectAtIndex:4]; BOOL onFarmHost = ([curUrl rangeOfString:@"broccoli.uc.cn"].location != NSNotFound); if (!qkUrlMem) { qkUrlMem = [NSMutableDictionary dictionary]; } NSString *wkey = [NSString stringWithFormat:@"%p", wv]; NSString *lastUrl = [qkUrlMem objectForKey:wkey]; if (![curUrl isEqualToString:(lastUrl ? lastUrl : @"")]) { [qkUrlMem setObject:curUrl forKey:wkey]; if (wv.window != nil) { qkActiveWv = wv; } } BOOL isActive = (qkActiveWv == nil || qkActiveWv == wv); if (![fs isEqualToString:@"x"] && onFarmHost && (isActive || [fs intValue] == 0)) {   /* v4.53 关优先: 任一页报关即采纳; 报开只认当前活动页 */ int nf = [fs intValue], nc = [cs intValue]; if (nf != (qkafFarm ? 1 : 0) || nc != (qkafCoin ? 1 : 0)) { QKLog([NSString stringWithFormat:@"SWITCHADOPT 页面为准 farm=%d->%d coin=%d->%d", qkafFarm ? 1 : 0, nf, qkafCoin ? 1 : 0, nc]); } qkafFarm = nf; qkafCoin = nc; qkGotReport = 1; qkafCoin = [cs intValue]; qkafFarmWant = qkafFarm; qkafEnabled = qkafFarm || qkafCoin; { NSUserDefaults *ud2 = [NSUserDefaults standardUserDefaults]; [ud2 setBool:qkafFarm forKey:@"qkaf_en_farm"]; [ud2 setBool:qkafCoin forKey:@"qkaf_en_coin"]; [ud2 synchronize]; } } }
                if ([curUrl rangeOfString:@"ucfarm/routes/farm"].location != NSNotFound) { qkLastFarmAt = [[NSDate date] timeIntervalSince1970]; qkAutoOpenN = 0; }
                if (![curUrl hasPrefix:@"http"]) return;
                /* v4.52: 只在非业务域(首页等)下发开关；业务域 broccoli 以页面自身持久化值为准，原生不得覆盖 */ if ([curUrl rangeOfString:@"broccoli.uc.cn"].location == NSNotFound && (qkGotReport || !qkafFarm)) { NSString *pk = [NSString stringWithFormat:@"%@|%d|%d", curUrl, qkafFarm ? 1 : 0, qkafCoin ? 1 : 0]; if (qkLastPushKey == nil || ![pk isEqualToString:qkLastPushKey]) { qkLastPushKey = pk; [wv evaluateJavaScript:[NSString stringWithFormat:@"try{window.__qkafSetSwitch&&window.__qkafSetSwitch(%d,%d)}catch(e){}", qkafFarm ? 1 : 0, qkafCoin ? 1 : 0] completionHandler:nil]; } }
                if (!qkafEnabled) {
                    if ([inst isEqualToString:@"1"]) [wv evaluateJavaScript:@"try{window.__qkafLog&&(window.__qkafLog=[])}catch(e){}" completionHandler:nil];
                    return;
                }
                if (![inst isEqualToString:@"1"]) {
                    [wv evaluateJavaScript:QKInjectJS() completionHandler:^(id r2, NSError *e2) {
                        if (e2) QKLog([NSString stringWithFormat:@"inject err %@", e2.localizedDescription]);
                        /* v4.48: 不再用原生内存值覆盖页面开关（会把手动关闭又打开），开关以页面 localStorage 为准，下面 pump 回读 */
                    }];
                    return;
                }
                [wv evaluateJavaScript:@"try{window.__qkafTick&&window.__qkafTick()}catch(e){}" completionHandler:nil];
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

__attribute__((constructor)) static void UCAutoFarmInit(void) {
    qkWebViews = [NSHashTable weakObjectsHashTable];
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    if ([ud objectForKey:@"qkaf_en_farm"] == nil) qkafFarm = YES;
    else qkafFarm = [ud boolForKey:@"qkaf_en_farm"];
    if ([ud objectForKey:@"qkaf_en_coin"] == nil) qkafCoin = YES;
    else qkafCoin = [ud boolForKey:@"qkaf_en_coin"];
    qkafEnabled = qkafFarm || qkafCoin;
    QKLog([NSString stringWithFormat:@"=== UCAutoFarm %@ loaded | farm=%d coin=%d ===", UCAF_VER, qkafFarm, qkafCoin]);
    qkRelayStart();
    qkSignStart();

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
        timer = [NSTimer timerWithTimeInterval:0.8 repeats:YES block:^(NSTimer *tm) { QKPump(); QKAutoFarmOpen(); }];
        [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
    }
    static NSTimer *scanTimer = nil;
    if (!scanTimer) {
        scanTimer = [NSTimer timerWithTimeInterval:3.0 repeats:YES block:^(NSTimer *tm) { QKScanForWebViews(); }];
        [[NSRunLoop mainRunLoop] addTimer:scanTimer forMode:NSRunLoopCommonModes];
    }
    Class avp = NSClassFromString(@"AVPlayer");
    if (avp) {
        Method ms = class_getInstanceMethod(avp, @selector(setRate:));
        if (ms && !qkOrigAVSetRate) qkOrigAVSetRate = method_setImplementation(ms, (IMP)qkAVSetRate);
    }
    static NSTimer *adTimer = nil;
    if (!adTimer) {
        adTimer = [NSTimer timerWithTimeInterval:0.7 repeats:YES block:^(NSTimer *tm) { QKTrySkipAd(); }];
        [[NSRunLoop mainRunLoop] addTimer:adTimer forMode:NSRunLoopCommonModes];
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

// nudge 20261226231349
// nudge 20261227000035