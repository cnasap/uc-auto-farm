#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import <objc/runtime.h>

/*
 * UCAutoFarm v1.1 - TrollFools 可直接注入（不依赖 Substrate/ElleKit）
 * 目标：UC 浏览器 iOS 芭芭农场（H5，跑在 WKWebView，域名 farm.uc.cn / broccoli.uc.cn）
 * 原理：hook WKWebView 初始化，在 init 之前把 JS 写进 configuration，让页面加载即注入；
 *       JS 定时扫描按钮，自动点"看广告/领取"，并把页面可点击元素文本 dump 到日志供 v2 精确定位。
 *
 * v1.1 修复（相对 v1）：
 *   1) WKUserScript 必须在 [WKWebView init...] 之前加入 configuration —— v1 在 init 之后加，
 *      WKWebView 已 copy 过 config，脚本不生效，只能靠 3s fallback 兜底。
 *   2) dump 只在农场页面输出，避免广告/第三方 WebView 刷屏日志。
 *   3) 日志打印实际 WKWebView 类名，判断是否命中自研内核。
 *   4) 用关联对象标记 config，避免同一 config 被复用时重复注入。
 *
 * 说明：sign 由 H5 运行时生成，本插件只做自动点击，不伪造领奖包、不秒过广告时长。
 */

static NSString *UCLogPath(void) {
    static NSString *p = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *doc = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        p = [doc stringByAppendingPathComponent:@"uc_autofarm.log"];
    });
    return p;
}

static void UCLog(NSString *msg) {
    NSString *line = [NSString stringWithFormat:@"%@ %@\n", [NSDate date], msg];
    const char *path = [UCLogPath() UTF8String];
    FILE *f = fopen(path, "a+");
    if (f) {
        fwrite([line UTF8String], 1, [line lengthOfBytesUsingEncoding:NSUTF8StringEncoding], f);
        fclose(f);
    }
    NSLog(@"[UCAutoFarm] %@", msg);
}

static void UCResetLog(void) {
    const char *path = [UCLogPath() UTF8String];
    fclose(fopen(path, "w"));
}

/* 注入到 WKWebView 的 JS：扫描 + 自动点击 + 记录 DOM */
static NSString *UCInjectJS(void) {
    return @"(function(){"
    "if(window.__ucafInstalled){return;}window.__ucafInstalled=true;"
    "window.__ucafLog=[];"
    "function P(s){window.__ucafLog.push(s);if(window.__ucafLog.length>300)window.__ucafLog.shift();}"
    "function isFarm(){var h=location.href||'';return h.indexOf('farm.uc.cn')>=0||h.indexOf('broccoli.uc.cn')>=0;}"
    "var KW=['看广告','看视频','去领取','领取','赚肥料','领肥料','立即领取','免费领','去完成','收肥料','收获'];"
    "var EX=['已领取','已看完','明日','已完成','已获得','已收取'];"
    "function cands(){var out=[];var els=document.querySelectorAll('button,a,div[role=button],[class*=btn],[class*=button],[class*=task],[class*=receive],[class*=claim]');"
    "for(var i=0;i<els.length;i++){var e=els[i];var t=(e.innerText||e.textContent||'').replace(/\\s+/g,' ').trim();"
    "if(!t||t.length>30||t.length<2)continue;out.push({e:e,t:t});}return out;}"
    "window.__ucafDump=function(){if(!isFarm())return '';var a=['URL='+(location.href||''),'TITLE='+(document.title||''),'READY='+document.readyState];"
    "var cs=cands();for(var i=0;i<cs.length&&i<100;i++)a.push('EL['+i+']='+cs[i].t);return a.join('\\n');};"
    "window.__ucafTick=function(){try{if(!isFarm())return;var cs=cands();"
    "for(var i=0;i<cs.length;i++){var t=cs[i].t;var hit=false;for(var k=0;k<KW.length;k++){if(t.indexOf(KW[k])>=0){hit=true;break;}}"
    "if(!hit)continue;var skip=false;for(var k=0;k<EX.length;k++){if(t.indexOf(EX[k])>=0){skip=true;break;}}"
    "if(skip)continue;P('CLICK '+t+' @'+new Date().toISOString());try{cs[i].e.click();}catch(ex){P('clickErr '+ex);}break;}"
    "}catch(e){P('tickErr '+e);}};"
    "setInterval(window.__ucafTick,2500);"
    "P('INSTALLED '+location.href);"
    "})();";
}

static NSHashTable *allWebViews = nil;
static IMP origInitFrameConfig = NULL;
static IMP origInitConfig = NULL;
static char kUCConfigInjected;

/* 关键：在 init 之前把脚本写进 config，WKWebView 才会 copy 到自己的配置里 */
static void injectScriptIntoConfig(WKWebViewConfiguration *config) {
    if (!config) return;
    if (objc_getAssociatedObject(config, &kUCConfigInjected)) return;
    objc_setAssociatedObject(config, &kUCConfigInjected, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    WKUserScript *us = [[WKUserScript alloc] initWithSource:UCInjectJS()
                                              injectionTime:WKUserScriptInjectionTimeAtDocumentEnd
                                           forMainFrameOnly:NO];
    [config.userContentController addUserScript:us];
    UCLog(@"userScript added to configuration (pre-init)");
}

static void attachWebView(id obj) {
    if (![obj isKindOfClass:[WKWebView class]]) return;
    [allWebViews addObject:obj];
    UCLog([NSString stringWithFormat:@"attached WKWebView class=%@", NSStringFromClass([obj class])]);
}

static void startTimer(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), 3 * NSEC_PER_SEC, 0);
        dispatch_source_set_event_handler(t, ^{
            for (WKWebView *wv in [allWebViews allObjects]) {
                [wv evaluateJavaScript:@"window.__ucafInstalled?1:0" completionHandler:^(id r, NSError *e) {
                    if (![r boolValue]) {
                        [wv evaluateJavaScript:UCInjectJS() completionHandler:nil];
                        UCLog(@"fallback inject JS");
                    }
                }];
                [wv evaluateJavaScript:@"window.__ucafLog&&window.__ucafLog.length?window.__ucafLog.join('\\n'):''" completionHandler:^(id result, NSError *err) {
                    if ([result isKindOfClass:[NSString class]] && [result length] > 0) {
                        UCLog([NSString stringWithFormat:@"JS>> %@", result]);
                    }
                }];
                [wv evaluateJavaScript:@"window.__ucafDump?window.__ucafDump():''" completionHandler:^(id result, NSError *err) {
                    static NSString *lastDump = nil;
                    if ([result isKindOfClass:[NSString class]] && [result length] > 0 && ![result isEqualToString:lastDump]) {
                        lastDump = result;
                        UCLog([NSString stringWithFormat:@"DOM>> %@", result]);
                    }
                }];
            }
        });
        dispatch_resume(t);
    });
}

__attribute__((constructor)) static void UCAutoFarmInit(void) {
    allWebViews = [NSHashTable weakObjectsHashTable];
    UCResetLog();
    UCLog(@"=== UCAutoFarm v1.1 loaded ===");

    Class wk = [WKWebView class];

    Method m1 = class_getInstanceMethod(wk, @selector(initWithFrame:configuration:));
    if (m1) {
        origInitFrameConfig = method_getImplementation(m1);
        method_setImplementation(m1, imp_implementationWithBlock(^id(id self, CGRect frame, id config) {
            injectScriptIntoConfig(config);
            id obj = ((id (*)(id, SEL, CGRect, id))origInitFrameConfig)(self, @selector(initWithFrame:configuration:), frame, config);
            attachWebView(obj);
            return obj;
        }));
        UCLog(@"swizzled initWithFrame:configuration:");
    }

    Method m2 = class_getInstanceMethod(wk, @selector(initWithConfiguration:));
    if (m2) {
        origInitConfig = method_getImplementation(m2);
        method_setImplementation(m2, imp_implementationWithBlock(^id(id self, id config) {
            injectScriptIntoConfig(config);
            id obj = ((id (*)(id, SEL, id))origInitConfig)(self, @selector(initWithConfiguration:), config);
            attachWebView(obj);
            return obj;
        }));
        UCLog(@"swizzled initWithConfiguration:");
    }

    startTimer();
    UCLog(@"=== hooks installed, open UC farm page now ===");
}
