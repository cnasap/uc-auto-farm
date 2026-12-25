#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <mach/mach_time.h>
#import <unistd.h>

// v5.2：IOKit 触摸路由所需的私有方法声明（避免 objc_msgSend 强转在新 SDK + ARC 下报错）
@interface UIApplication (UCIOKitRoute)
- (void)_enqueueHIDEvent:(id)event;
@end
@interface UIWindow (UCIOKitRoute)
- (unsigned)_contextId;
@end

/*
 * UCAutoFarm v2 - 自动集肥料（巨魔/TrollFools 直注，无 Substrate 依赖）
 * ============================================================================
 * v5.8（2026-12-19）：【真实完成判定】v5.7 日志实证：45 次 TASK pick / 34 个不同 key，
 *   广告确实起来了（跳过19/残忍离开18/×18 次），页面发出 1 次 `POST /task/triggerTask type=complete`
 *   且 `看广告领奖 0/10 -> 1/10`；但 `ROUND DONE` 42 次里绝大多数是原生跳过时间戳误判的假完成
 *   （`ucNotifyNativeSkip` 一点「残忍离开」就推 __ucafNativeSkip，JS 直接判完成）。
 *   另有 13 次「暂无广告填充，请先做其它任务」。本版：
 *   ① 完成只认「页面自己发的 triggerTask complete 成功」或「进度数字 sig 变化」，不再认跳过时间戳；
 *   ② 原生跳过改推 __ucafAdClosed，仅把 watching 拉回 idle 继续轮换，不虚报 ROUND；
 *   ③ 倒计时跳过按钮（9s|跳过…）只在最后 1 秒或「已获得奖励」时点，避免放弃奖励；
 *   ④ 检测到无广告填充立刻标记当前任务冷却并切下一个；
 *   ⑤ tkey 网格 20→30 合并同一按钮的父子文本碎片；dump 加 COMP 完成计数。
 * v5.7（2026-12-19）：【全量广告/视频任务轮换】v5.6 日志实证：/task/queryTaskList 返回 78 个任务
 *   （states=0:75,7:1,8:2），但 cands() 的 class 选择器在「看广告领奖」面板里只剩 5 项，
 *   状态机 10 秒超时后反复点同样 2 个（+700 看视频 (5/10) / 500 看广告领奖），
 *   NET 里一次 /task/triggerTask 都没有 → 75 个任务全没做。
 *   本版：① 收紧 isFarm（助力分享页不再跑农场状态机，消除多 webview 互相干扰）；
 *   ② cands() 改全 DOM 可见元素扫描（144 → 面板内每个真实按钮都能进候选）；
 *   ③ 点页面自己的「不同意」正常关闭授权引导层（不是隐藏 DOM）；
 *   ④ 按 key 全任务轮换 + 分级冷却，逐一点完所有广告/视频任务，杜绝死循环重复点；
 *   ⑤ H5 <video> playbackRate=16 自动播放（只加速不 seek，避免 SDK 不认）；
 *   ⑥ _hclick 补齐 React 合成事件字段，直接调业务 onClick。
 * v5.6（2026-12-19）：【关闭无效主动领奖】v5.5 日志实证主动 claim（TASK claim try）发的
 *   `type=award` 请求 kps 空、无 sign → `INVALID_PARAM 请求sign参数不能为空`，发不了奖还白发请求惹风控。
 *   关闭该 3 次主动 claim，只保留诊断日志；真正到账靠「看视频→广告结束→页面自己发 complete」。
 *   v5.5 已验证：助力链接进农场页、PAGE READY、CLICK[ad]、广告 x600 秒过、ROUND DONE 全部正常。
 * v5.5（2026-12-19）：【改用 UC 农场助力分享链接】用户提供真正的助力链接
 *   `broccoli.uc.cn/apps/rdQllWtH2/routes/wgu3f05dw22o?...&inviteCode=Q1452399577&entry=farmbbzhong`。
 *   该链接靠 sspi/ssmi/inviteCode 免登录（无 sign_wg/kps_wg，不会过期弹登录）——正是手动进不弹框的原因。
 *   内置 URL 与示例 ucaf_url.txt 都换成它；UCIsFarmURL 扩展认 farmbbzhong/rdQllWtH2/inviteCode，
 *   使助力链接被识别为农场任务页、进 scene=1 并跑任务循环。
 * v5.4（2026-12-19）：【导航目标改为 UC 农场任务页】v5.3 日志实证 URL 导航成功进任务页
 *   并跑通 ROUND 1/2/3（十几版来首次闭环），但进的是元宝页(walfare)。用户要求按农场任务页(ucfarm)做。
 *   把内置兜底 URL 从元宝换成农场种子；ucaf_url.txt/剪贴板仍优先（放新鲜的农场 URL 覆盖）。
 *   农场残缺种子会弹「同意并登录」引导层，但 v5.3 证明该层不挡任务循环。
 * v5.3（2026-12-19）：【动态任务页 URL 导航】UIKit 合成/直接调 action/IOKit 系统触摸三条自动点击路
 *   全试过且失败（IOKit 符号与派发全成功但页面仍不切，根因：TrollStore 注入的普通 App 无
 *   platform-application entitlement，系统丢弃注入事件）。用户要求改走 URL 导航。
 *   新增 UCCurrentTaskURL：优先读 Documents/ucaf_url.txt（Filza 可随时改，无需重装），
 *   其次剪贴板，最后内置完整 URL（base64）。ucAutoOpenTaskPage 不在任务页时把该 URL
 *   loadRequest 到可见的 UC 主 webview（首页/about:blank），30s 冷却防反复。
 * v5.2（2026-12-19）：【IOKit 系统级真触摸，最终方案】v5.1 日志 `system _touchesEvent has 0 touches`
 *   ——自建 UIEvent 与系统 _touchesEvent 在 iOS14 上 allTouches 恒为 0，UIKit 合成事件此路彻底不通；
 *   `CTRL ACTIONS fired` 说明 target-action 调了也不切页（UC 自定义 tab 只认 isTrusted=true 的真触摸）。
 *   改用 IOKit 系统级触摸注入（依据 Ryu0118/TouchSimulator-iOS14，iOS14 实测可用）：
 *   dlsym 加载 IOHIDEvent* 系列符号（免私有头），父事件 Hand + 子事件 Finger，坐标归一化 0~1，
 *   BKSHIDEventSetDigitizerInfo 路由 keyWindow contextId + _enqueueHIDEvent: + DispatchEvent，
 *   senderID=0xDEFACEDBEEFFECE5。ucSyntheticTapOn / ucSyntheticTapAtWindowPoint 优先用它。
 * v5.1（2026-12-19）：【系统 event 构造真触摸】v5.0 日志 `NATIVE EVENT build FAILED: allTouches=0`——
 *   `[UIEvent new]` 自建事件在 iOS14 即使用私有 _setTouches: + object_setIvar 仍写不进 touches；
 *   且 `NATIVE CTRL ACTIONS fired` 说明 target-action 被调用了却仍不切页。改用系统维护的
 *   `[[UIApplication sharedApplication] _touchesEvent]`（内部 _touches 是合法 NSMutableSet，
 *   系统 touch 事件都复用它），往里 addObject 后 sendEvent，走真正的 hitTest 响应链。
 *   新增 ucGetIvarDeep 读 ivar；保留自建兜底 + v5.0 严格判定。
 * v5.0（2026-12-19）：【修复空事件根因】v4.9 日志三条 `NATIVE KVC unavailable UIEvent._type/_touches/_window`
 *   铁证：iOS14 的 UIEvent 不支持 KVC 设这些 key，sendEvent 发出的是【空事件】(allTouches=0)，
 *   UC tab 收不到任何触摸 → 每 26s 点「我的」但页面始终首页；且 real=1 是假成功(没抛异常就 return YES)，
 *   挡住了真正可能有效的 ucTapControlActions。
 *   ① 新增 ucSetIvarDeep(object_setIvar 沿继承链) + ucMakeTouchEvent：私有 _setTouches:/_setWindow: 优先，
 *      ivar(_touches/_touchesListView/_window) 兜底，构造后验证 allTouches>0，为 0 返回 nil。
 *   ② ucSyntheticTapOn/ucSyntheticTapAtWindowPoint 改用 ucMakeTouchEvent，事件构造失败绝不返回 YES。
 *   ③ 点击链保持 real→ucTapControlActions→手势→a11y→sendActions，但 real 现在是真的了。
 * v4.9（2026-12-19）：【真实触摸上场 + 「我的」页状态机 + 通用入口发现】
 *   v4.8 日志：`NATIVE OPEN MINE TAB '我的' class=UCToolBarNormalBusinessButton ok=1 mode=0`
 *   每 16 秒出现一次，但 `NATIVE TEXTS [56]` 始终是首页频道标签、`WEBVIEW URLS` 始终
 *   homepage.ucweb.iphone → **sendActionsForControlEvents 触发了 action 却没切页**，不是找不到入口。
 *   且 v4.8 修好的 UIEvent KVC 使真触摸可用，但 `ok=1` 就 return，ucSyntheticTapOn 一次都没调用过。
 *   ① 点击链重排：ucSyntheticTapOn 真实触摸优先，成功即停（避免 tab 被点两次 toggle 回首页）；
 *      失败才依次 ucTapControlActions(遍历所有事件的所有 target-action) / 手势 / a11y / sendActions。
 *   ② ucKVCSet 对不合规 key 打一次性诊断 `NATIVE KVC unavailable UIEvent._xxx`，确认 event 是否完整。
 *   ③ ucDumpNativeTexts 改扫所有可见 window、上限 120、带 ==W<n>== 标记（v4.8 只扫 keyWindow）。
 *   ④ 新增 ucTapTaskEntryInView 关键词正则通用入口发现 + ucMinePageEvidence 判定「我的」页；
 *      onMine 时绝不点「我的」tab（防 toggle），只扫入口；tab 冷却 25s、坐标兜底 30s。
 * v4.8（2026-12-19）：【修两个底层真 bug + 按用户线索改走「我的」tab】
 *   用户线索：「农场和金币任务页面在我的页面里面」→ 入口根本不在首页快捷入口里。
 *   v4.7 日志：`DOM>> HOME=1 ... CAND=0`（首页 webview 无任何 cands 元素），
 *   `JS>> HOME entry not found cand=0`，且每 12s 刷
 *   `NATIVE OPEN FARM ENTRY '(null)' class=UIWindow ok=0`。
 *   ① 严重回归：v4.7 把 ucTapTextInView 放宽成包含匹配后，t=nil → trim=nil，
 *      给 nil 发 rangeOfString: 返回 {0,0}，0!=NSNotFound 恒真 → 每个无文字视图(含 UIWindow)
 *      都判命中、立刻 return YES 阻断子视图遍历 → 原生入口永远扫不到。改两遍扫描(精确优先+包含兜底)+trim.length 判空。
 *   ② 真触摸通道从未生效：日志 `UIEvent setValue:forUndefinedKey: _type` 证明 iOS14 UIEvent 无 _type ivar，
 *      旧代码整体 @try 第一句就抛，_touches/_window 全没执行。改 ucKVCSet 逐项容错；
 *      UIEventTypeTouches=0 即默认 type，跳过无影响。ucSyntheticTapOn / ucSyntheticTapAtWindowPoint 同修。
 *   ③ 入口链：ucAutoOpenTaskPage 先扫任务入口词(芭芭农场/金币任务/领金币/…)，
 *      没有则精确点「我的」tab，再没有才坐标兜底点底部最右 tab；仍绝不 loadRequest 写死 URL。
 *   ④ 新增 ucDumpNativeTexts（10s 节流+内容去重）打 `NATIVE TEXTS [...]`，按真实控件树文案定位，不再猜。
 *   ⑤ H5 层 isEntryPage() 覆盖「我的」页、匹配词加金币/元宝/任务；首页 dump 节流到每 10 tick。
 * v4.7（2026-12-19）：【恢复自动跳任务页，且沿用 v4.6 的正确进入方式】
 *   v4.6 删掉坏 URL 导航后，日志显示插件一直停在首页 homepage.ucweb.iphone：
 *   `AUTO OPEN: waiting for 芭芭农场 homepage entry` 反复出现，但原生控件树一次都没命中
 *   （NATIVE OPEN FARM ENTRY 零次），同时 JS 在首页 webview 有 cand=15 → 首页是 UCWKWebView 的 H5，
 *   「芭芭农场」快捷入口在 DOM 里，不在 UIKit 控件树。
 *   修复：① JS 新增 isHome()/homeEntry()，在首页 DOM 找最小面积的「芭芭农场/农场/集肥料/…」元素，
 *   12 秒冷却点击；② doClick 已把坐标入队 __ucafTapQ，ucDrainTapQueue 放开首页 webview，
 *   由 ucSyntheticTapAtWindowPoint 发真实 UIEvent（isTrusted=true）→ UC 自己按正常页面栈跳转，
 *   URL 带当次会话鉴权参数，不会触发「同意并登录」；③ __ucafDump 对首页输出 H[i]= 候选文本便于定位；
 *   ④ ucTapTextInView 放宽为包含匹配+20字上限作兜底，等待日志改为不再误报。
 *   仍然绝不 loadRequest 任何写死种子 URL，也绝不隐藏弹窗。
 * v4.6（2026-12-19）：【根因修复，不再治标】
 *   用户指出「不找底层原因而是隐藏弹窗」思路不对：手动从链接/首页图标进任务页不会弹同意并登录。
 *   根因 = 插件用写死种子 URL kUCFarmSeed 做 loadRequest（日志 09:59:05 "AUTO OPEN ... fallback"），
 *   绕过 UC 页面栈/URL 签名；种子只有固定 ds/dn/fr/pf/bi，缺当次 ut/sign_wg/kps_wg/pc/mt，
 *   服务端据 1.har 判 hasAuthorized=false → H5 弹「同意并登录/绑定淘宝」。
 *   连带 ucLearnTaskURLs 学到的"新鲜 URL"其实就是这个坏种子（ROT learned FARM url 晚于 fallback）。
 *   修复：① ucAutoOpenTaskPage 删掉种子 loadRequest 兜底，找不到首页图标就等待重试；
 *   ② ucNavToTask 只用本次自学习完整 URL，无则不导航；③ 删除 killDialog/隐藏弹窗整套逻辑，
 *   只留一次性诊断 AUTH GUIDE PRESENT；④ 保留 v4.5 的 watching 超时与真实触摸补点。
 * v4.5（2026-12-19）：
 *   - 修复 watching 永久卡死：超时判定从被 UC 冻结的 JS setInterval 挪到原生 NSTimer 驱动的 __ucafTick 内。
 *     v4.4 日志：17:59:21 点了一次 CLICK[ad] 后 PHASE=watching 卡 52 秒、无任何 watch-timeout reset。
 *   - 修复「合成事件点不动」：doClick 把目标 CSS 坐标+viewport 入队，原生 pump 取回后用真实
 *     UITouch/UIEvent（isTrusted=true）补点（ucDrainTapQueue / ucSyntheticTapAtWindowPoint）。
 *   - killDialog 加 btn-fallback：条件不命中时直接隐藏按钮及 2 层祖先，终结连续 DIALOG kill miss。
 * v4.4（2026-12-19）：
 *   - 进任务页先等 DOM 加载稳定（loggedInEvidence>=2 且候选稳定），再执行任务；不再一进页就狂点登录。
 *   - 依据抓包 1.har：服务端已返回已登录用户态、hasAuthorized=false 触发绑定引导层；
 *     「同意并登录」一律 DOM 隐藏、绝不点击（点它会触发登录失败）。
 *   - 禁止跳转外部 APP：原生 hook UIApplication openURL + H5 拦截 a/location 自定义 scheme；
 *     受悬浮开关控制（开=拦截，关=放行）。
 * 底座：UCAutoFarm v1.1（WKWebView pre-init JS 注入 + 状态机）
 * 合并来源：
 *   [1] goodbyeads（CydiaSubstrate 去广告版）—— 移植其核心 hook 到原生 runtime：
 *       -hook AVPlayer setRate:  → 视频广告强制高倍速（秒过时长）
 *       -hook NSURL URLWithString: → 拦截广告域名（白名单放行 farm.uc.cn 发奖 API）
 *   [2] AntForestPort v3.3.2 —— 借鉴其自动点击状态机思路（点广告→跳过→返回→领取→循环）
 *
 * 目标 H5：UC 芭芭农场 farm.uc.cn / broccoli.uc.cn，视频广告判定在客户端（用户实测
 *          goodbyeads 注入 UC 可秒过且领奖），故秒过+自动点击链路成立。
 *
 * 重要：只自动点击与秒过时长，不伪造 sign、不伪造服务端回调。
 *       服务端 sign 由 H5 运行时生成；本插件让"看广告→领奖"全流程无人值守。
 */

#pragma mark - 日志

static NSString *UCLogPath(void) {
    static NSString *p = nil; static dispatch_once_t once;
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
    if (f) { fwrite([line UTF8String], 1, [line lengthOfBytesUsingEncoding:NSUTF8StringEncoding], f); fclose(f); }
    NSLog(@"[UCAutoFarm] %@", msg);
}
static void UCResetLog(void) { fclose(fopen([UCLogPath() UTF8String], "w")); }

#pragma mark - v5.3：动态任务页 URL（文件 / 剪贴板 / 内置兜底）

// v5.4：内置兜底 URL = UC 农场任务页（用户要求按农场任务页做，不是元宝页）。
// 注意：这是残缺种子（缺 sign_wg/kps_wg），可能弹「同意并登录」引导层，但 v5.3 日志证明
// 引导层不挡任务循环（ROUND 1/2/3 照常完成）。真正新鲜 URL 请放 ucaf_url.txt 覆盖。
static NSString *UCBuiltinTaskURL(void) {
    return @"https://broccoli.uc.cn/apps/rdQllWtH2/routes/wgu3f05dw22o?uc_param_str=ds&sspi=motr0ca5x0xm&ssmi=s9njy04wsz7t&inviteCode=Q1452399577&source=uc&entry=farmbbzhong";
}
// URL 文件位置：UC Documents/ucaf_url.txt（和日志同目录，Filza 可直接放/改）
static NSString *UCURLFilePath(void) {
    NSString *doc = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    return [doc stringByAppendingPathComponent:@"ucaf_url.txt"];
}
// 读取当前任务页 URL：优先文件（用户 Filza 放的最新 URL），其次剪贴板，最后内置兜底。
// 每次调用都重新读文件（轻量），这样用户改文件后无需重装/重启即可生效。
static NSString *UCCurrentTaskURL(void) {
    // ① 文件
    NSString *path = UCURLFilePath();
    NSString *txt = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (txt) {
        txt = [txt stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if ([txt hasPrefix:@"http://"] || [txt hasPrefix:@"https://"]) return txt;
    }
    // ② 剪贴板
    NSString *pb = [UIPasteboard generalPasteboard].string;
    if (pb) {
        pb = [pb stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if ([pb hasPrefix:@"http://"] || [pb hasPrefix:@"https://"]) return pb;
    }
    // ③ 内置兜底
    return UCBuiltinTaskURL();
}


#pragma mark - 配置（可在下方常量调整）

// v2.8：按 goodbyeads 二进制反汇编实测还原——它的 setRate: hook 是
// `fmul s0, s0, #600.0`（0x44160000），把原始 rate 乘 600，不是我们之前猜的固定 20。
// 这才是"装上它能过大部分广告、不装过不了"的根因：20 倍对 15~30s 广告仍太慢。
static float const kUCFastMultiplier = 600.0f;
// 兼容旧引用（日志/ getter 用）：实际速率由 multiplier 决定
static float const kUCFastRate = 600.0f;
// v2.8：goodbyeads 没有伪造完成通知；seek+补通知反而可能让 SDK 不认，默认关。
static BOOL const kUCForceFinish = NO;
// 【排查结论 2026-12-18】goodbyeads 的 NSURL 广告域名拦截会把广告请求也拦掉
// → 广告 SDK 拿不到广告 → 页面显示「无广告填充」→ 做不了任务。
// 所以 v2 默认关掉域名拦截（只保留 AVPlayer 秒过：不拦请求、只加速播放）。
// 改成 YES 可恢复拦截，但大概率又会「无广告填充」，不推荐。
static BOOL const kUCBlockAdDomain = NO;
// 总闸（悬浮开关控制）：关 → 秒过/拦截/JS点击/原生点击全部停；值持久化在 NSUserDefaults
static BOOL ucafEnabled = YES;
// 广告域名黑名单（子串匹配）。只拦这些，绝不碰 farm.uc.cn / broccoli.uc.cn 业务域。
static NSArray<NSString *> *UCAdDomains(void) {
    return @[@"coral-task.uc.cn", @"ad.uc.cn", @"ads.uc.cn", @"union.uc.cn",
             @"pangolin", @"csj", @"gdt.qq.com", @"qzs.qq.com", @"e.qq.com",
             @"admaster", @"miaozhen", @"adu.uc.cn", @"track.uc.cn"];
}
// 业务白名单（命中这些直接放行，优先级高于黑名单）
static NSArray<NSString *> *UCBizDomains(void) {
    return @[@"farm.uc.cn", @"broccoli.uc.cn", @"m.uc.cn", @"h5api.m.taobao.com", @"tbapi.uc.cn"];
}

#pragma mark - 模块1：AVPlayer 秒过视频广告（移植 goodbyeads，改原生 runtime）

// ===== 任务场景门控（v2.2）=====
// 只有在「农场页 / 元宝任务页」WKWebView 处于激活态时，秒过广告/原生点击/JS 才工作。
// 没进对应页面 → 全部动作停 → 不会误点 UC 普通网页、不会给正常视频加速。
static BOOL ucSceneActive = NO;
static NSTimeInterval ucLastSceneSeen = 0;   // 最后一次看到任务页的时间（离开后给 60 秒缓冲让广告流程走完）
static NSHashTable *allWebViews = nil;       // 前置声明（实体定义在模块3，构造函数时已初始化）
static void ucRotationTick(void);            // 前置声明（实体在模块6，pump 中调用）
static BOOL ucTapTextInView(UIView *v, NSString *target, NSString *tag);  // 实体在模块6
static void ucDumpNativeTexts(void);                                      // v4.8 控件树诊断
// v3.5：只认屏幕上真正可见的 webview。UC 会预加载大量 about:blank / CSJ 广告 webview，
// v3.4 的自动跳转就打在其中一个不可见 webview 上：日志出现 SCENE -> ACTIVE、
// DOM 也 dump 出来了，但屏幕始终停在首页 —— 用户看到「打开 APP 无反应」。
static BOOL UCWebViewVisible(WKWebView *wv) {
    if (!wv || wv.hidden || wv.alpha < 0.01) return NO;
    if (![wv isKindOfClass:[WKWebView class]]) return NO;
    UIWindow *win = wv.window;
    if (!win || win.hidden || win.alpha < 0.01) return NO;
    CGRect r = [wv convertRect:wv.bounds toView:win];   // 过滤零尺寸 / 屏外预加载 webview
    if (r.size.width < 100 || r.size.height < 100) return NO;
    CGRect b = win.bounds;   // 手写相交判断，避免链接 CoreGraphics（iOS14 依赖越少越好）
    CGFloat rx1 = r.origin.x + r.size.width, ry1 = r.origin.y + r.size.height;
    CGFloat bx1 = b.origin.x + b.size.width,  by1 = b.origin.y + b.size.height;
    return rx1 > b.origin.x && r.origin.x < bx1 && ry1 > b.origin.y && r.origin.y < by1;
}

// 强域：农场/元宝任务页本身——看到即激活场景
static BOOL UCIsTaskURL(NSString *url) {
    if (!url) return NO;
    return [url rangeOfString:@"farm.uc.cn"].location != NSNotFound
        || [url rangeOfString:@"broccoli.uc.cn"].location != NSNotFound
        || [url rangeOfString:@"ucfarm"].location != NSNotFound
        || [url rangeOfString:@"yuanbao"].location != NSNotFound
        || [url rangeOfString:@"welfare"].location != NSNotFound
        || [url rangeOfString:@"walfare"].location != NSNotFound   // UC 自己拼错的元宝路由
        || [url rangeOfString:@"NKFx5XAhx"].location != NSNotFound
        || [url rangeOfString:@"task"].location != NSNotFound
        || [url rangeOfString:@"hongbao"].location != NSNotFound
        || [url rangeOfString:@"宝箱"].location != NSNotFound;
}
// 广告域：穿山甲落地页——只在场景已激活时用于续期，绝不单独激活（防止 UC 信息流广告误触发）
static BOOL UCIsAdSceneURL(NSString *url) {
    if (!url) return NO;
    return [url rangeOfString:@"csj"].location != NSNotFound
        || [url rangeOfString:@"pangolin"].location != NSNotFound
        || [url rangeOfString:@"coral-task"].location != NSNotFound;
}

// 由 JS pump（每 2 秒）刷新：见到任务页 → 激活；仅见广告页且场景已激活 → 续期；否则 60 秒后失活
static void ucRefreshSceneActive(void) {
    BOOL seenTask = NO, seenAd = NO;
    for (WKWebView *wv in [allWebViews allObjects]) {
        if (!UCWebViewVisible(wv)) continue;   // v3.5：不可见的预加载 webview 不能激活场景
        NSString *url = wv.URL.absoluteString;
        if (UCIsTaskURL(url)) { seenTask = YES; break; }
        if (UCIsAdSceneURL(url)) seenAd = YES;
    }
    BOOL seen = seenTask || (seenAd && ucSceneActive);
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if (seen) {
        if (!ucSceneActive) UCLog(@"SCENE -> ACTIVE (task page visible)");
        ucSceneActive = YES;
        ucLastSceneSeen = now;
    } else if (ucSceneActive && now - ucLastSceneSeen > 60.0) {
        ucSceneActive = NO;
        UCLog(@"SCENE -> IDLE (left task page >60s, all actions paused)");
    }
}

static IMP origSetRate = NULL;
static IMP origRate = NULL;
static NSMutableSet *fastPlayers = nil;  // 已被加速的 player（指针字符串）

// v2.5 增强：把广告视频 seek 到结尾 + 主动发播放完成通知（goodyeads 没有这招）
// 穿山甲/优量汇多靠 AVPlayerItemDidPlayToEndTimeNotification 判定"看完了"，
// 单纯 setRate 加速不保证触发该通知；主动补发可让客户端判定成立。
static void ucForceFinishPlayer(AVPlayer *player) {
    if (!player) return;
    AVPlayerItem *item = player.currentItem;
    if (!item) return;
    NSTimeInterval dur = CMTimeGetSeconds(item.duration);
    if (isnan(dur) || dur <= 0) return;
    // seek 到结束前 0.1 秒，让播放器自然走到头触发 didPlayToEnd
    CMTime target = CMTimeMakeWithSeconds(MAX(0, dur - 0.1), 600);
    [player seekToTime:target toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero];
    // 兜底：主动补发通知（部分 SDK 监听的是 item 级通知）
    [[NSNotificationCenter defaultCenter]
        postNotificationName:AVPlayerItemDidPlayToEndTimeNotification object:item];
    UCLog([NSString stringWithFormat:@"AVPlayer force-finish seek=%.1f/%.1f notif=posted",
           CMTimeGetSeconds(target), dur]);
}

static BOOL UCIsFastPlayer(AVPlayer *p) {
    if (!p) return NO;
    NSString *key = [NSString stringWithFormat:@"%p", p];
    @synchronized (fastPlayers) { return [fastPlayers containsObject:key]; }
}
static void UCMarkFastPlayer(AVPlayer *p) {
    if (!p) return;
    NSString *key = [NSString stringWithFormat:@"%p", p];
    @synchronized (fastPlayers) { [fastPlayers addObject:key]; }
}

static void installAVPlayerHook(void) {
    Class cls = [AVPlayer class];
    Method ms = class_getInstanceMethod(cls, @selector(setRate:));
    if (ms && !origSetRate) {
        origSetRate = method_getImplementation(ms);
        method_setImplementation(ms, imp_implementationWithBlock(^(AVPlayer *self, float rate) {
            // v2.8：完全对齐 goodbyeads——不再要求 ucSceneActive（我们日志证明场景门控从没激活，
            // 导致 AVPlayer hook 从未生效）。只受总闸 ucafEnabled 控制。
            // goodbyeads 是 rate * 600，不是固定 20：1x→600x，15~30s 广告毫秒级真实推进。
            if (rate > 0.0f && ucafEnabled) {
                float fast = rate * kUCFastMultiplier;
                if (fast > kUCFastRate) fast = kUCFastRate;  // 上限保护
                if (!UCIsFastPlayer(self)) {
                    UCMarkFastPlayer(self);
                    UCLog([NSString stringWithFormat:@"AVPlayer goodbyeads-mode: %.2f -> %.2f (x%.0f)", rate, fast, kUCFastMultiplier]);
                    // v2.8：默认不 seek、不补发完成通知，保持与 goodbyeads 一致。
                    // 如后续发现个别广告需要，可把 kUCForceFinish 改 YES 恢复。
                    if (kUCForceFinish) {
                        __weak AVPlayer *wself = self;
                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                                       dispatch_get_main_queue(), ^{
                            ucForceFinishPlayer(wself);
                        });
                    }
                }
                rate = fast;
            }
            ((void (*)(id, SEL, float))origSetRate)(self, @selector(setRate:), rate);
        }));
        UCLog(@"swizzled AVPlayer setRate:");
    }
    // rate getter：对已加速 player 回报高倍速（部分 H5/SDK 读 rate 判断进度）
    Method mr = class_getInstanceMethod(cls, @selector(rate));
    if (mr && !origRate) {
        origRate = method_getImplementation(mr);
        method_setImplementation(mr, imp_implementationWithBlock(^float(AVPlayer *self) {
            // v2.8：去掉 ucSceneActive 门控，与 setRate 一致（goodbyeads 全局生效）
            if (ucafEnabled && UCIsFastPlayer(self)) return kUCFastRate;
            return ((float (*)(id, SEL))origRate)(self, @selector(rate));
        }));
        UCLog(@"swizzled AVPlayer rate");
    }
}

#pragma mark - 模块2：NSURL 广告域名拦截（移植 goodbyeads，白名单保护发奖 API）

static IMP origURLWithString = NULL;
static void installNSURLHook(void) {
    if (!kUCBlockAdDomain) return;
    Method m = class_getClassMethod([NSURL class], @selector(URLWithString:));
    if (m && !origURLWithString) {
        origURLWithString = method_getImplementation(m);
        method_setImplementation(m, imp_implementationWithBlock(^id(id self, NSString *s) {
            if (!ucafEnabled) return ((id (*)(id, SEL, id))origURLWithString)(self, @selector(URLWithString:), s);
            if ([s isKindOfClass:[NSString class]]) {
                for (NSString *biz in UCBizDomains()) {
                    if ([s rangeOfString:biz].location != NSNotFound) {
                        return ((id (*)(id, SEL, id))origURLWithString)(self, @selector(URLWithString:), s);
                    }
                }
                for (NSString *ad in UCAdDomains()) {
                    if ([s rangeOfString:ad].location != NSNotFound) {
                        UCLog([NSString stringWithFormat:@"BLOCK ad URL: %@", [s substringToIndex:MIN((NSUInteger)90, s.length)]]);
                        // 返回 1x1 透明图，避免加载失败影响 H5 流程
                        return ((id (*)(id, SEL, id))origURLWithString)(self, @selector(URLWithString:), @"data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7");
                    }
                }
            }
            return ((id (*)(id, SEL, id))origURLWithString)(self, @selector(URLWithString:), s);
        }));
        UCLog(@"swizzled NSURL +URLWithString: (ad domains blocked, biz whitelisted)");
    }
}

#pragma mark - 模块2b：禁止跳转其他 APP（v4.4，受悬浮开关控制）

// 用户要求：任务进行中（开关开）禁止 UC 跳到淘宝/支付宝等外部 APP；开关关闭则完全放行。
// 判定：只拦非 http(s) 的 custom scheme（taobao:// alipays:// weixin:// openapp.jdmobile:// 等），
// 放行 http/https（页面内导航）、系统能力(mailto/tel/sms)、以及 UC 自身 scheme。
static BOOL UCShouldBlockExternalJump(NSURL *url) {
    if (!ucafEnabled) return NO;                       // 开关关闭 → 取消控制，全部放行
    if (!url) return NO;
    NSString *scheme = [[url scheme] lowercaseString];
    if (!scheme.length) return NO;
    if ([scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"]) return NO;
    NSArray *allow = @[@"mailto", @"tel", @"sms", @"data", @"about", @"file",
                       @"ucweb", @"ucbrowser", @"ubrowser", @"uc"];
    for (NSString *a in allow) if ([scheme isEqualToString:a]) return NO;
    NSString *full = [url absoluteString] ?: @"";
    UCLog([NSString stringWithFormat:@"BLOCK external app jump scheme=%@ url=%@", scheme, [full substringToIndex:MIN((NSUInteger)120, full.length)]]);
    return YES;
}

static IMP origOpenURLOptions = NULL;
static IMP origOpenURL = NULL;
static void installOpenURLHook(void) {
    // iOS 10+ 主路径：openURL:options:completionHandler:
    Method m1 = class_getInstanceMethod([UIApplication class], @selector(openURL:options:completionHandler:));
    if (m1 && !origOpenURLOptions) {
        origOpenURLOptions = method_getImplementation(m1);
        method_setImplementation(m1, imp_implementationWithBlock(^BOOL(id self, NSURL *url, NSDictionary *opts, id completion) {
            if (UCShouldBlockExternalJump(url)) {
                if (completion) { void (^cb)(BOOL) = (void (^)(BOOL))completion; cb(NO); }
                return NO;
            }
            return ((BOOL (*)(id, SEL, NSURL *, NSDictionary *, id))origOpenURLOptions)(self, @selector(openURL:options:completionHandler:), url, opts, completion);
        }));
    }
    // 旧路径兜底：openURL:
    Method m2 = class_getInstanceMethod([UIApplication class], @selector(openURL:));
    if (m2 && !origOpenURL) {
        origOpenURL = method_getImplementation(m2);
        method_setImplementation(m2, imp_implementationWithBlock(^BOOL(id self, NSURL *url) {
            if (UCShouldBlockExternalJump(url)) return NO;
            return ((BOOL (*)(id, SEL, NSURL *))origOpenURL)(self, @selector(openURL:), url);
        }));
    }
    UCLog(@"swizzled UIApplication openURL (block external app jump while enabled)");
}

#pragma mark - 模块3：WKWebView JS 注入 + 自动点击状态机（v1.1 底座 + AntForestPort 思路）

static NSString *UCInjectJS(void) {
    return @"(function(){"
    "if(window.__ucafInstalled){return;}window.__ucafInstalled=true;"
    "if(typeof window.__ucafEnabled==='undefined')window.__ucafEnabled=1;"
    "if(typeof window.__ucafScene==='undefined')window.__ucafScene=0;"
    "window.__ucafLog=[];window.__ucafPhase='idle';window.__ucafRound=0;window.__ucafClicked={};window.__ucafNoMore=0;"
    // v4.4：页面就绪门控 + 引导层隐藏状态（进任务页先等加载完成，绝不因绑定引导层点登录）
    "window.__ucafPageReady=0;window.__ucafStable=0;window.__ucafLastCand=-1;window.__ucafWaitTicks=0;window.__ucafLoggedIn=0;"
    // v2.9：广告返回完成判定所需状态（原生跳过时间戳 + 进入广告时的任务计数快照）
    "window.__ucafNativeSkip=0;window.__ucafAdSig='';"
    // v3.0：任务轮换——按「任务行」去重，依次点每个任务，不再死盯第一个「去完成」
    "window.__ucafTaskKeys={};window.__ucafTaskCursor=0;window.__ucafTaskLast=0;"
    "function P(s){window.__ucafLog.push(s);if(window.__ucafLog.length>400)window.__ucafLog.shift();}"
    // v2.1：芭芭农场 + 看广告集元宝 两类任务页都认
    // 农场：farm.uc.cn / broccoli.uc.cn；元宝任务中心：URL 含 task/welfare/yuanbao/猪猪 等关键词
    // v6.0：助力分享页(rdQllWtH2/inviteCode/helpPlant)不是任务页，必须排除。
    // v5.9 日志 ROUND 1 DONE 打在 rdQllWtH2（CAND=3「权限/隐私/功能」）——助力页也在跑状态机并假完成。
    "function isFarm(){var h=location.href||'';"
    "if(/rdQllWtH2|inviteCode|helpPlant|wgu3f05|shared_pop/.test(h))return false;"
    "return h.indexOf('farm.uc.cn')>=0||h.indexOf('ucfarm')>=0||h.indexOf('NKFx5XAhx')>=0||h.indexOf('walfare')>=0"
    "||(h.indexOf('broccoli.uc.cn')>=0&&/ucfarm|routes\\/farm|farmbbzhong|\\/task/.test(h))"
    "||/[?&/]task|welfare|yuanbao|pig|hongbao|宝箱|福利/.test(h);}"
    // v4.7：UC 首页是 UCWKWebView 的 H5（homepage.ucweb.iphone），「芭芭农场」快捷入口在 DOM 里，
    // 原生控件树扫不到（v4.6 日志一直 AUTO OPEN: waiting，cand=15 却没有任何 NATIVE OPEN FARM ENTRY）。
    // 由 JS 找到首页入口并点击，UC 自己按正常页面栈跳转（带当次鉴权参数）→ 不弹「同意并登录」。
    "function isHome(){var h=location.href||'';return h.indexOf('homepage.ucweb.iphone')>=0||/ucweb\\.iphone/.test(h);}"
    // v4.8：入口在「我的」页里（用户实证），若该页是 H5 也要能点；排除任务页本身避免乱点。
    "function isEntryPage(){if(isFarm())return false;if(isHome())return true;"
    "var h=location.href||'';return /[?&\\/](my|mine|user|personal|me|ucenter)[?&\\/=]|uc\\.cn\\/(my|mine|user)/.test(h);}"
    "function homeEntry(){var els=document.querySelectorAll('a,div,span,li,button,p,img');var best=null,ba=1e9;"
    "for(var i=0;i<els.length;i++){var e=els[i];"
    "var t=(e.innerText||e.textContent||e.getAttribute('alt')||e.getAttribute('aria-label')||'').replace(/\\s+/g,' ').trim();"
    "if(!t||t.length>16)continue;"
    "if(!/芭芭农场|农场|集肥料|领肥料|赚肥料|UC农场|领元宝|集元宝|芭芭|金币任务|金币|元宝|赚金币|领金币|做任务/.test(t))continue;"
    "var r=e.getBoundingClientRect();if(r.width<24||r.height<24)continue;"
    "var st=window.getComputedStyle?window.getComputedStyle(e):null;"
    "if(st&&(st.display==='none'||st.visibility==='hidden'||parseFloat(st.opacity||'1')<0.05))continue;"
    "var a=r.width*r.height;if(a<ba){ba=a;best={e:e,t:t};}}"
    "return best;}"
    // 广告入口：看广告得肥料 + UC看广告集元宝（去完成/开宝箱/限时浏览）
    "var AD=['看广告','看视频','巨额肥料','去观看','看广告得','广告得肥料','领肥料看视频',"
    "'去完成','去领取','开宝箱','开启宝箱','看广告集元宝','限时浏览','去浏览','看广告领奖',"
    "'点击任意广告','领肥料','领元宝','得肥料','得元宝','看视频得','浏览得','去逛','逛一逛',"
    "'头条极速版','小组件访问','立即查看','去查看','看视频领','看广告领'];"
    // 跳过/关闭：广告页跳过按钮（截图文案 + 元宝广告的右上角×）
    // 图1「跳过」→ 图2「残忍离开」→ 图3 任务完成发 800 肥料
    "var SKIP=['跳过','残忍离开','关闭广告','skip','Skip','×','✕','✖','返回农场','我知道了'];"
    // v5.7：授权引导层用页面自己的「不同意」正常关闭（不是隐藏 DOM）。日志里它一直挡在面板上。
    "var GUIDE=['不同意','暂不登录','取消授权','以后再说','暂不','不用了'];"
    // 领取：广告播完后的领奖按钮（含元宝）
    "var CLAIM=['领取','收取','收肥料','收获','开心收下','立即领取','领奖励','领取肥料','领元宝','收取元宝'];"
    "var EX=['已领取','已看完','明日','已完成','已获得','已收取','已达上限','已领','补贴','去参与','下载','安装','去UC','片库','短剧','小说'];"
    // v5.7：全 DOM 扫描——UC 农场「看广告领奖」面板用的是自定义 div/span，没有 btn/task class，
    // 旧 class 选择器只捞到 5 项（其中还有 2 项是大容器），75 个真实任务按钮全漏。
    "function cands(){var out=[];var els=document.querySelectorAll('body *');if(els.length>1600)els=Array.prototype.slice.call(els,0,1600);"
    "var W=window.innerWidth||375,H=window.innerHeight||700;"
    "for(var i=0;i<els.length;i++){var e=els[i];"
    "var tag=e.tagName||'';if(/^(SCRIPT|STYLE|IFRAME|NOSCRIPT|SVG|PATH|CANVAS|INPUT|TEXTAREA|BR|HR|META|LINK|IMG)$/.test(tag))continue;"
    "var t=(e.innerText||e.textContent||'').replace(/\\s+/g,' ').trim();"
    "if(!t||t.length>48||t.length<1)continue;"
    // 叶子优先：子元素文本与自身完全相同 → 是容器，跳过（避免点整个任务列表大 div）
    "if(e.children&&e.children.length){var dup=false;for(var c=0;c<e.children.length;c++){var ct=(e.children[c].innerText||e.children[c].textContent||'').replace(/\\s+/g,' ').trim();if(ct===t){dup=true;break;}}if(dup)continue;}"
    "var skipEl=false,p=e;for(var j=0;j<6&&p;j++){if(p.getAttribute&&p.getAttribute('data-ucaf-killed')){skipEl=true;break;}p=p.parentElement;}"
    "if(skipEl)continue;"
    "var st=window.getComputedStyle?window.getComputedStyle(e):null;"
    "if(st&&(st.display==='none'||st.visibility==='hidden'||parseFloat(st.opacity||'1')<0.05))continue;"
    "var r=e.getBoundingClientRect();if(r.width<18||r.height<14)continue;"
    "if(r.right<0||r.bottom<0||r.left>W+4||r.top>H+4)continue;"
    "out.push({e:e,t:t,x:r.left+r.width/2,y:r.top+r.height/2});}return out;}"
    // v5.7：任务 key = 去数字后的文案 + 网格坐标，保证面板里每个按钮都是独立任务
    // v6.0：碎片防护——去掉数字后没有中文动作词（看/领/逛/开/浏览/完成）的一律不认，
    // 避免「今天」「第4天」「明天领肥料」「去完成」这种日历/按钮碎片被当成独立任务。
    "function tkey(c){var t=c.t.replace(/\\d+\\/\\d+/g,'').replace(/\\+\\d+/g,'').replace(/\\d{3,}/g,'').replace(/\\s+/g,'').slice(0,24);"
    "if(!/[\\u4e00-\\u9fa5]/.test(t)||/^\\d+$/.test(t))return '';if(!/看|领|逛|开|浏览|完成|访|玩|视频|广告|肥料|元宝|红包/.test(t))return '';"
    // v6.0b：签到日历/纯按钮碎片黑名单——这些词不含任务动作，v5.9 日志里它们占了 TASK pick 的一半。
    "if(/明天领肥料|今天|昨天|已领|已领取|去完成|去访问|去查看|下次|每天|签到|连续|第[一二三四五六七八九十]天|最多|恭喜|邀请|助力|去看看|规则|历史记录|奖励明细/.test(t))return '';"
    "return t+'@'+Math.round(c.x/30)+','+Math.round(c.y/30);}"
    // v5.9：比较广告前后所有 x/y 进度，任一同分母的分子变大 = 任务真的前进了一格。
    // 页面切换导致 x/10 出现或消失不算（A 或 B 为空时返回 false）。
    "window.__ucafProgGrow=function(a,b){var A=(a||'').match(/\\d+\\/\\d+/g)||[],B=(b||'').match(/\\d+\\/\\d+/g)||[];"
    "if(!A.length||!B.length)return false;for(var i=0;i<B.length;i++){var m=B[i].split('/'),bn=parseInt(m[0],10);"
    "for(var j=0;j<A.length;j++){var n=A[j].split('/');if(n[1]===m[1]&&parseInt(n[0],10)<bn)return true;}}return false;};"
    // v5.7b：常驻但点不掉的按钮（授权层/×/领取）不能一直占着 tick，点 3 次后冷却 60 秒
    "function _cool(k,ms){if(!window.__ucafAct)window.__ucafAct={};var r=window.__ucafAct[k]||{t:0,n:0};var now=Date.now();"
    "if(now-r.t>120000)r.n=0;if(r.n>=3&&now-r.t<60000)return 0;if(now-r.t<ms)return 0;"
    "window.__ucafAct[k]={t:now,n:r.n+1};return 1;}"
    // v3.0：从「去完成」按钮往上找任务行标题，作为去重的 task key。
    // DOM 里每个任务有 2 个重复「去完成」+ 1 个长父节点；用 rowKey 才能一个任务只算一次。
    "function rowKey(e){var n=e,best='';"
    // v3.4：黑名命中时继续往上找真正的任务行，不再直接 return ''。
    // 旧版被「500 看广告领奖 0/10 600 逛蚂蚁庄园 600 头条极速版」这种横向容器误杀，导致农场 TASKS=0。
    "for(var i=0;i<7&&n;i++){var t=(n.innerText||n.textContent||'').replace(/\\s+/g,' ').trim();"
    "if(t.length>8&&t.length<120&&(/\\d+\\/\\d+/.test(t)||/\\+\\d+/.test(t))){"
    "if(/已领|已核销|待核销|已完成|邀人助力|10\\/10|短剧|小说|下载|安装|斗地主|头条|支付宝|美团|桌面组件|千问|去已有|人加购|体验|跳转|打开|访问|逛|淘宝|商品|搜索|客户端|APP|app|去UC|片库|补贴|去参与/.test(t)){n=n.parentElement;continue;}"
    "best=t;break;}n=n.parentElement;}"
    "return best||(e.innerText||e.textContent||'').trim();}"
    "function match(t,arr){for(var k=0;k<arr.length;k++){if(t.indexOf(arr[k])>=0)return true;}return false;}"
    "function excluded(t){return match(t,EX);}"
    // v3.6：UC 农场 H5 的授权弹窗/任务按钮只认真实 touch，e.click() 无效（日志点 12 次 TASKS 仍 0）。
    // 先派发合成 touchstart/touchend 再兜底 click，覆盖 React/Vue 绑 touch 的按钮。
    // v4.1：iOS WKWebView 不支持 `new Touch({...})` 构造函数（抛 Illegal constructor），
    // 之前 touch 派发整段被 catch 吞掉，只剩 e.click()，UC 协议弹窗不认 → 点不掉。
    // 改用 iOS Safari 支持的 document.createTouch() + 手写 TouchEvent（用 createEvent 初始化）。
    // v4.2 修复：旧 initTouchEvent 只传 15 参且第14位(touches)传了数字 0 → WebKit 要求 TouchList，抛异常 → touch 全失败。
    // 方案1(优先)：new TouchEvent(...) 构造器，touches 收数组（iOS14 支持 TouchEvent 构造器，但 Touch 构造器不支持→用 createTouch）。
    // 方案2(兜底)：createEvent + 正确 16 参 initTouchEvent + createTouchList。
    "function fireTouch(e,x,y,type){try{var doc=e.ownerDocument||document;"
    "var tt=doc.createTouch?doc.createTouch(window,e,1,x,y,x,y):null;"
    "if(!tt){P('touchErr noTouch');return 0;}"
    "var ev=null,ok=0;"
    "try{ev=new TouchEvent(type,{touches:[tt],targetTouches:[tt],changedTouches:[tt],bubbles:true,cancelable:true});"
    "e.dispatchEvent(ev);ok=1;}catch(_e1){P('touchErrCtor '+_e1);}"
    "if(!ok){try{ev=doc.createEvent('TouchEvent');"
    "var tl=doc.createTouchList?doc.createTouchList(tt):[tt];"
    "if(ev.initTouchEvent){ev.initTouchEvent(type,true,true,window,0,x,y,x,y,false,false,false,false,tl,tl,tl);"
    "e.dispatchEvent(ev);ok=1;}}catch(_e2){P('touchErrInit '+_e2);}}"
    "return ok;}catch(_e){P('touchErr '+_e);return 0;}}"
    "function doClick(e,t,phase){try{var nw=Date.now();if(window.__ucafClicked[t]&&nw-window.__ucafClicked[t]<8000)return;window.__ucafClicked[t]=nw;"
    "var r=e.getBoundingClientRect(),x=r.left+r.width/2,y=r.top+r.height/2;"
    // v5.0/v5.7：直接调框架挂的 onClick 业务函数（AntForestPort 式，绕开 isTrusted=false）
    "if(window.__ucafUseHclick!==0){try{if(typeof _hclick==='function'&&_hclick(e,x,y)){P('CLICK['+phase+'] '+t+' via=handler');return;}}catch(_he){}}"
    // v4.5：合成事件 isTrusted=false，UC H5 任务按钮不认（v4.4 日志 CLICK[ad] touch=1/1 后广告没真正起）。
    // 把 CSS 坐标+viewport 尺寸入队，由主线程 NSTimer 的 pump 取回后用真实 UIEvent 补点。
    "if(!window.__ucafTapQ)window.__ucafTapQ=[];"
    "if(r.width>0&&r.height>0&&x>=0&&y>=0){window.__ucafTapQ.push([Math.round(x),Math.round(y),window.innerWidth||0,window.innerHeight||0,String(t).slice(0,24)]);"
    "if(window.__ucafTapQ.length>8)window.__ucafTapQ.shift();}"
    "var t1=fireTouch(e,x,y,'touchstart',1);var t2=fireTouch(e,x,y,'touchend',0);"
    "e.click();P('CLICK['+phase+'] '+t+' touch='+t1+'/'+t2+' q='+(window.__ucafTapQ||[]).length);}catch(ex){P('clickErr '+ex);}}"
    // v4.4：已登录判定——用服务端下发的用户态 DOM 证据判断，不看「同意并登录」弹窗。
    // 依据 1.har：farm.uc.cn/home 返回 data.userInfo(avatar/inviteCode/hasSubscribed=true/
    // ucFarmHasAuth=true/firstLogin=false)，同时 hasAuthorized=false → H5 据此弹「同意并登录」绑定引导层。
    // 即「实际已登录但引导层仍弹」。证据：头像图、邀请码、任务进度 x/y、肥料数、已登录态文案。
    "function loggedInEvidence(){var b=document.body?(document.body.innerText||''):'';"
    "var imgs=document.querySelectorAll('img');var av=0;"
    "for(var i=0;i<imgs.length;i++){var s=(imgs[i].src||'');if(/avatar|getAvatar|userIdStrV2|alicdn\\.com\\/avatar/.test(s)){av=1;break;}}"
    "var prog=/\\d+\\s*\\/\\s*\\d+/.test(b);"  // 任务进度 6/10 这类，说明任务列表已渲染
    "var tasks=/看视频|看广告|待兑|去完成|领肥料|领元宝|肥料/.test(b);"
    "var ev=(av?1:0)+(prog?1:0)+(tasks?1:0);"
    "if(ev>=2)window.__ucafLoggedIn=1;"
    "return ev;}"
    // v4.6：killDialog / 隐藏弹窗整套逻辑已删除——用户明确指出「不找底层原因而是隐藏」思路不对。
    // 弹窗是入口 URL 缺会话鉴权造成的，根因在原生侧 ucAutoOpenTaskPage / ucNavToTask 已修。
    // 状态机：依次 点广告入口 → （AVPlayer秒过）→ 点跳过/返回 → 点领取 → 下一轮
    // v2.1：跳过/关闭按钮不受 isFarm 门控（穿山甲广告页在 csj/其他域，H5 跳过按钮也必须能点）
    // v3.8 关键修复：旧版 `if(!window.__ucafScene)return` 把 tick 全挡住了——UC 每次进广告都重建
    // webview/JS 上下文，原生 gate 推送的 scene=1 没同步进新上下文，导致 tick 一直 return，
    // 于是登录弹窗点不掉、TASKS 恒 0、从不自动点任务。改为：enabled 明确===0 才停（undefined 放行），
    // scene 门控直接删除（农场页由 isFarm() 判断，广告页跳过靠原生扫描，不依赖 scene 标志）。
    "window.__ucafTick=function(){try{window.__ucafTickN=(window.__ucafTickN||0)+1;"
    "if(window.__ucafEnabled===0)return;"
    // v5.7：助力分享页 / 广告落地页 / qhtmlext 等 webview 不再跑农场状态机（v5.6 日志里
    // 3~4 个 JS 实例同时 TICK 互相干扰），只保留广告页的 H5 跳过按钮扫描。
    "var _farm=isFarm(),_entry=isEntryPage();"
    "if(!_farm&&!_entry){var cs0=cands();for(var s0=0;s0<cs0.length;s0++){"
    "if(cs0[s0].t.length<=12&&match(cs0[s0].t,SKIP)&&Date.now()-(window.__ucafSkipLast||0)>2500){"
    "window.__ucafSkipLast=Date.now();doClick(cs0[s0].e,cs0[s0].t,'skip');break;}}return;}"
    "var cs=cands();"
    // v4.7：首页自动进任务页——点 H5 里的「芭芭农场」快捷入口，让 UC 走自己的页面栈/URL 签名。
    // 不再用写死种子 URL loadRequest（那是 v4.6 修掉的弹窗根因），也不依赖原生控件树找文字。
    // 12 秒冷却，避免连点；找不到时每 10 tick 打一次诊断（配合 DOM>> HOME 候选文本定位）。
    "if(isEntryPage()&&Date.now()-(window.__ucafHomeLast||0)>12000){var he=homeEntry();"
    "if(he){window.__ucafHomeLast=Date.now();doClick(he.e,he.t,'home');P('ENTRY CLICK '+he.t);return;}"
    "else if(window.__ucafTickN%10===0)P('entry not found cand='+cands().length+' url='+location.href.slice(0,80));}"
    // v4.5 核心修复：watching 超时改为「原生 NSTimer 驱动的 tick 内判定」。
    // v4.4 把它挂在 JS setInterval 上，但 UC 冻结了任务页 WKWebView 的 JS timer（v3.9 同源问题）：
    // 日志里 PHASE=watching 卡了 52 秒，一次 watch-timeout reset 都没有 → 状态机永久停摆。
    "if(window.__ucafPhase==='watching'&&window.__ucafWatchStart&&Date.now()-window.__ucafWatchStart>14000){"
    "var _fk=window.__ucafCurKey||'';if(_fk&&window.__ucafTried&&window.__ucafTried[_fk])window.__ucafTried[_fk].n=Math.max(2,window.__ucafTried[_fk].n);"
    "P('WATCH TIMEOUT (native tick) -> idle'+(_fk?' key='+_fk.slice(0,20):''));window.__ucafPhase='idle';window.__ucafWatchStart=0;"
    "window.__ucafAdClosed=0;window.__ucafAdSig='';}"
    "if(window.__ucafTickN%5===0){P('TICK n='+window.__ucafTickN+' phase='+window.__ucafPhase+' cand='+cs.length+' tried='+(window.__ucafTaskTriedCount||0)+' en='+window.__ucafEnabled+' sc='+window.__ucafScene);}"
    "if(document.body&&/没有更多|没有更多的视频|明日再来|已领完|已做完/.test(document.body.innerText||''))window.__ucafNoMore=1;"
    // v5.7：H5 广告面板里的 <video> 自动高倍速播放（只加速不 seek，避免广告 SDK 不认完成）
    "if(window.__ucafTickN%3===0){try{var vs=document.querySelectorAll('video');for(var vi=0;vi<vs.length&&vi<8;vi++){var v=vs[vi];try{v.muted=true;if(v.playbackRate<8)v.playbackRate=16;if(v.paused&&v.play)v.play().catch(function(){});"
    "P('VIDEO rate='+v.playbackRate+' t='+(v.currentTime||0).toFixed(1)+'/'+(v.duration||0).toFixed(1));}catch(_v){}}}catch(_ve){}}"
    // v2.9 关键修复：广告原生跳过后回到任务页 = 本轮完成。
    // 旧状态机只认 CLAIM 按钮，但 UC 这个页面是「看视频计数自动 +1」，没有领取按钮，
    // 于是 phase 永远停在 watching，30 秒才超时，且轮转器把 watching 当进展→永不切页。
    "var body=document.body?(document.body.innerText||''):'';"
    "var sig=(body.match(/\\d+\\/\\d+/g)||[]).join(',');"
    // v5.8：广告无填充（日志 13 次「暂无广告填充，请先做其它任务」）→ 立刻冷却当前任务并换下一个，
    // 不再耗 14 秒 watching 超时。
    "if(window.__ucafPhase==='watching'&&/暂无广告填充|暂无广告|广告加载失败|没有更多广告|请稍后再试/.test(body)){"
    "if(window.__ucafCurKey&&window.__ucafTried&&window.__ucafTried[window.__ucafCurKey])window.__ucafTried[window.__ucafCurKey].n=Math.max(2,window.__ucafTried[window.__ucafCurKey].n);"
    "window.__ucafPhase='idle';window.__ucafWatchStart=0;window.__ucafAdClosed=0;P('AD NO FILL -> switch task');}"
    "if(window.__ucafPhase==='watching'&&isFarm()){"
    "var done=false;"
    // v5.8：完成只认两个硬证据——页面自己发的 complete 请求成功、或进度数字真的变了。
    "if((window.__ucafCompleteN||0)>(window.__ucafCompleteSeen||0)){done=true;window.__ucafCompleteSeen=window.__ucafCompleteN;}"
    // v5.9：sig 变化只在「进度分子真的变大」时才算完成；页面切换导致 x/10 出现/消失不算。
    // v6.0：移除 ProgGrow 判完成——不同任务的 x/y 混在同一 body，页面切换/广告落地页都会误判增长，
    // v5.9 日志 ROUND 17 次但 COMPLETE confirmed=0、triggerTask=0 即铁证。完成只认页面自己发的 complete 200。
    // "else if(window.__ucafAdSig&&window.__ucafProgGrow(window.__ucafAdSig,sig))done=true;"
    // v5.9：残忍离开后进度没涨 → 重进同一任务（用户机制：跳过→残忍离开→再进广告循环），
    // 不是换下一个任务。清掉该任务的冷却，让下一 tick 立刻重刷它，直到进度增长或到上限。
    "if(done){window.__ucafRound++;window.__ucafPhase='idle';window.__ucafAdClosed=0;window.__ucafAdSig='';window.__ucafWatchStart=0;"
    "P('ROUND '+window.__ucafRound+' DONE (task complete)');return;}}"
    // v6.0：REENTER SAME 提到 watching 块之外，且不再要求 __ucafWatchStart。
    // v5.9 里它在 watching 块内，假完成先把 phase 置 idle → 永远进不去（日志 REENTER SAME=0）。
    // 原生点「跳过」推 __ucafAdClosed 后，无论 phase 是什么，都立刻重刷同一任务（用户机制：跳过→残忍离开→再进广告）。
    // v6.1：窗口 1.2s -> 30s。pump 2s 一次，且 __ucafAdClosed 被推给 20+ webview 各自消费，
    // v6.0 日志 farm 页那次因时序错过 → REENTER SAME=0。放宽到 30s 保证下次 pump 必命中；
    // 消费后立即清 __ucafAdClosed，不会重复重进。
    "if(window.__ucafAdClosed&&Date.now()-window.__ucafAdClosed>800&&Date.now()-window.__ucafAdClosed<30000&&window.__ucafCurKey){"
    "var rk=window.__ucafCurKey;window.__ucafPhase='idle';window.__ucafWatchStart=0;window.__ucafAdClosed=0;window.__ucafTaskLast=0;"
    "if(!window.__ucafReenter)window.__ucafReenter={};var rn=window.__ucafReenter[rk]||0;"
    "if(rn>=3){window.__ucafReenter[rk]=0;if(window.__ucafTried&&window.__ucafTried[rk])window.__ucafTried[rk].n=3;"
    "P('AD CLOSED -> SWITCH (reenter limit '+rn+') '+String(rk||'').slice(0,20));}"
    "else{window.__ucafReenter[rk]=rn+1;if(window.__ucafTried&&window.__ucafTried[rk]){window.__ucafTried[rk].t=0;window.__ucafTried[rk].n=0;}"
    "P('AD CLOSED -> REENTER SAME ('+(rn+1)+') '+String(rk||'').slice(0,20));return;}}"
    // v4.4：页面就绪门控——进任务页先等 DOM 加载稳定，加载完成前不执行任何点击（含登录）。
    // 用户诉求：先进去等待加载，加载完成后再执行任务，而不是一进页面就一直弹登录。
    // 就绪条件：已登录证据>=2 且候选连续稳定>=2 次；或兜底等待>15 tick(30s)强制就绪。
    "if(isFarm()&&window.__ucafPhase!=='watching'){var _n=cs.length;"
    "if(_n===window.__ucafLastCand){window.__ucafStable++;}else{window.__ucafStable=0;window.__ucafLastCand=_n;}"
    "window.__ucafWaitTicks++;var _ev=loggedInEvidence();"
    "if(!window.__ucafPageReady){"
    "if((_ev>=2&&window.__ucafStable>=2)||window.__ucafWaitTicks>15){window.__ucafPageReady=1;P('PAGE READY ev='+_ev+' stable='+window.__ucafStable+' wait='+window.__ucafWaitTicks);}"
    "else{if(window.__ucafTickN%5===0)P('WAIT load ev='+_ev+' cand='+_n+' stable='+window.__ucafStable+' wait='+window.__ucafWaitTicks);return;}}}"
    // v4.6 根因修复：删掉 v4.4/v4.5 的「隐藏绑定引导层」整套逻辑（用户明确指出思路不对）。
    // 弹窗不该出现——它是插件用写死种子 URL 绕过 UC 页面栈导致会话鉴权缺失的产物。
    // 这里只做一次性诊断：若仍出现「同意并登录」，说明进入方式/URL 还有问题，打日志供定位，
    // 既不隐藏也不点击（点它会触发登录失败，v4.3 日志实证）。
    "if(isFarm()&&!window.__ucafAuthWarn){for(var li=0;li<cs.length;li++){var lt=cs[li].t;"
    "if(/同意并登录|同意授权|授权并登录|一键绑定|绑定淘宝/.test(lt)&&lt.length<=10){"
    "window.__ucafAuthWarn=1;P('AUTH GUIDE PRESENT (bad entry URL/session, NOT hidden)');break;}}}"
    // v3.0：领取 > 跳过/返回 > 任务列表（按任务行去重后轮流点）
    "var claim=null,skip=null,guide=null,ads=[],seen={};"
    "for(var i=0;i<cs.length;i++){var t=cs[i].t;if(excluded(t))continue;"
    "if(!guide&&t.length<=10&&match(t,GUIDE))guide=cs[i];"
    "else if(!claim&&t.length<=8&&match(t,CLAIM)){if(isFarm())claim=cs[i];}"
    "else if(!skip&&t.length<=12&&match(t,SKIP))skip=cs[i];"
    // v6.0：删掉 /\d+\/\d+/ 与 /\+\d{2,}/ 两个正则——它们把「+700」「1/10」「+500」「第4天」等
    // 签到日历/数字碎片全变成任务候选（v5.9 日志 23 次 TASK pick 过半是碎片）。只认 match(t,AD) 完整任务行。
    "else if(isFarm()&&match(t,AD)){var k=tkey(cs[i]);if(k&&!seen[k]){seen[k]=1;ads.push({e:cs[i].e,t:t,k:k,x:cs[i].x,y:cs[i].y});}}}"
    // v5.7：点页面自己的「不同意」关闭授权引导层（正常 UI 交互，不是隐藏 DOM）
    "if(guide&&_cool('guide:'+guide.t,6000)){window.__ucafGuideLast=Date.now();P('GUIDE CLOSE '+guide.t);doClick(guide.e,guide.t,'guide');return;}"
    "if(skip&&_cool('skip:'+skip.t,2500)){window.__ucafSkipLast=Date.now();doClick(skip.e,skip.t,'skip');return;}"
    "if(claim&&_cool('claim:'+claim.t,8000)){window.__ucafPhase='claim';doClick(claim.e,claim.t,'claim');window.__ucafRound++;P('ROUND '+window.__ucafRound+' DONE');return;}"
    "window.__ucafTaskCount=ads.length;"
    // v5.7：全任务轮换——优先未点过 / 最久未点的 key；失败过 2 次的任务冷却 120 秒，杜绝 10 秒死循环重复点
    "if(ads.length&&window.__ucafPhase!=='watching'&&Date.now()-window.__ucafTaskLast>2500){"
    "if(!window.__ucafTried)window.__ucafTried={};var now=Date.now(),best=null,bestT=1e13;"
    "for(var a=0;a<ads.length;a++){var k2=ads[a].k;var rec=window.__ucafTried[k2]||{t:0,n:0};"
    // v5.9：完成判定收紧后允许同一任务快速重刷（残忍离开→再进广告循环）
    "var cool=rec.n>=3?30000:(rec.n>=2?8000:2500);"
    "if(now-rec.t<cool)continue;if(rec.t<bestT){bestT=rec.t;best=ads[a];}}"
    "if(!best){window.__ucafTaskLast=now-1500;if(window.__ucafTickN%5===0)P('TASK all cooling n='+ads.length);}"
    "else{var rec2=window.__ucafTried[best.k]||{t:0,n:0};window.__ucafTried[best.k]={t:now,n:Math.min(rec2.n+1,3)};"
    "window.__ucafTaskTriedCount=Object.keys(window.__ucafTried).length;window.__ucafTaskLast=now;window.__ucafCurKey=best.k;"
    "window.__ucafPhase='watching';window.__ucafAdClosed=0;window.__ucafWatchStart=now;"
    "window.__ucafAdSig=(body.match(/\\d+\\/\\d+/g)||[]).join(',');"
    "P('TASK pick '+best.t.slice(0,30)+' key='+best.k+' tried='+window.__ucafTaskTriedCount+'/'+ads.length);"
    "doClick(best.e,best.t,'ad');return;}}"
    // v5.0：API 直调施肥（不等 UI），页面就绪后由 tick 驱动，每次 1 发
    "if(isFarm()&&window.__ucafPageReady&&window.__ucafEnabled!==0){try{window.__ucafApiTick&&window.__ucafApiTick();"
    "if(!window.__ucafTaskTried&&window.__ucafTickN>window.__ucafWaitTicks+3){window.__ucafTaskTried=1;window.__ucafTaskProbe&&window.__ucafTaskProbe();}}catch(e){P('apiTickErr '+String(e).slice(0,80));}}"
    "}catch(e){P('tickErr '+e);}};"
    // v4.4：H5 层禁止跳转外部 APP（开关开时才拦）。拦两类：①捕获阶段拦 <a href=自定义scheme>；
    // ②hook location.assign/replace 与 iframe.src 赋值。只拦非 http(s)/非白名单的 custom scheme。
    "function isExternalScheme(u){try{if(!u)return false;var m=String(u).match(/^([a-zA-Z][a-zA-Z0-9+.-]*):/);if(!m)return false;"
    "var s=m[1].toLowerCase();if(s==='http'||s==='https')return false;"
    "if(/^(mailto|tel|sms|data|about|file|javascript|ucweb|ucbrowser|ubrowser|uc)$/.test(s))return false;"
    "return true;}catch(e){return false;}}"
    "document.addEventListener('click',function(e){try{if(window.__ucafEnabled===0)return;var a=e.target;"
    "while(a&&a.tagName&&a.tagName!=='A')a=a.parentElement;"
    "if(a&&a.getAttribute){var h=a.getAttribute('href')||'';if(isExternalScheme(h)){e.preventDefault();e.stopPropagation();P('BLOCK a-jump '+h.slice(0,60));}}}catch(_e){}},true);"
    "try{var _la=location.assign;location.assign=function(u){if(window.__ucafEnabled!==0&&isExternalScheme(u)){P('BLOCK assign '+String(u).slice(0,60));return;}return _la.apply(location,arguments);};"
    "var _lr=location.replace;location.replace=function(u){if(window.__ucafEnabled!==0&&isExternalScheme(u)){P('BLOCK replace '+String(u).slice(0,60));return;}return _lr.apply(location,arguments);};}catch(_e){}"
    "P('external-jump guard installed');"
    // v2.9：兜底从 30s 缩到 10s；正常路径由原生跳过通知/计数变化秒级完成
    "setInterval(function(){if(window.__ucafPhase==='watching'){P('watch-timeout reset');window.__ucafPhase='idle';}},10000);"
    "setInterval(window.__ucafTick,2000);"
    // dump：把当前页所有按钮文本导出（供用户回传精确 selector；只在农场页）
    // v4.7：首页也 dump 候选文本（H[i]=），万一入口文案猜不中，下轮日志可精确定位。
    "window.__ucafDump=function(){if(!isFarm()&&!isHome())return '';"
    // v4.8：首页 dump 每 10 tick 才出一次（v4.7 因 TICKN 每 tick 变化，去重失效、每 2 秒刷一屏）
    "if(isHome()&&(window.__ucafTickN||0)%10!==0)return '';"
    "var cs=cands();var a=['HOME='+(isHome()?1:0),'URL='+(location.href||''),'PHASE='+window.__ucafPhase,'ROUND='+window.__ucafRound,'NOMORE='+window.__ucafNoMore,'TASKS='+(window.__ucafTaskCount||0),'CUR='+window.__ucafTaskCursor,'EN='+window.__ucafEnabled,'SC='+window.__ucafScene,'TICKN='+(window.__ucafTickN||0),'CAND='+cs.length,'TRIED='+(window.__ucafTaskTriedCount||0),'COMP='+(window.__ucafCompleteN||0),'CURKEY='+String(window.__ucafCurKey||'').slice(0,20)];"
    "for(var i=0;i<cs.length&&i<200;i++)a.push((isHome()?'H['+i+']':'EL['+i+']')+'='+cs[i].t);return a.join('\\n');};"
    // ===== v5.0：AntForestPort 式「API 直调」模块 =====
    // 思路：不依赖合成点击，直接用页面同源 fetch 调 farm.uc.cn 接口（kps 取自页面 URL 的 kps_wg）。
    "window.__ucafApi={busy:0,done:0,stop:'',left:-1,happy:-1,cost:-1,homeDone:0,waterOk:0,waterFail:0,dayN:0,lastT:0,taskTried:0};"
    "function _q(){try{return new URLSearchParams(location.search);}catch(e){return null;}}"
    "function _kps(){var q=_q();return q?(q.get('kps_wg')||q.get('kps')||''):'';}"
    "function _uuid(){try{if(window.crypto&&crypto.randomUUID)return crypto.randomUUID();}catch(e){}"
    "return 'xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx'.replace(/[xy]/g,function(c){var r=Math.random()*16|0;var v=c==='x'?r:(r&0x3|0x8);return v.toString(16);});}"
    "function _common(){var q=_q(),o={};var ks=['uc_param_str','ds','dn','fr','pf','bi','ve','ss','mi','bt','bm','ni','la','up','ut','og','pi','nt','nw','pr','mt','pc'];"
    "for(var i=0;i<ks.length;i++){var v=q&&q.get(ks[i]);if(v)o[ks[i]]=v;}"
    "if(!o.fr)o.fr='iphone';if(!o.pf)o.pf='44';if(!o.bi)o.bi='997';if(!o.bt)o.bt='UC';if(!o.bm)o.bm='WWW';return o;}"
    "function _apiUrl(path){var c=_common();var p=['__t='+Date.now(),'entry=main_site','requestId='+_uuid(),'appId=uc_baba_farm_task','fve=1.6.101','kps='+encodeURIComponent(_kps())];"
    "for(var k in c){if(c.hasOwnProperty(k))p.push(k+'='+encodeURIComponent(c[k]));}"
    "return 'https://farm.uc.cn'+path+'?'+p.join('&');}"
    "function _api(method,path,body,cb){if(!window.fetch){cb&&cb('NO_FETCH',null);return;}"
    "var opt={method:method,credentials:'include',headers:{'Content-Type':'application/json','Accept':'*/*'}};"
    "if(body!=null)opt.body=JSON.stringify(body);"
    "window.fetch(_apiUrl(path),opt).then(function(r){return r.text().then(function(t){var j=null;try{j=JSON.parse(t);}catch(e){}"
    "P('API '+method+' '+path+' -> '+r.status+' '+(j?(j.success+'/'+(j.code||'')+'/'+(j.msg||'')):String(t).slice(0,140)));"
    "cb&&cb(null,j||t);});}).catch(function(e){P('API '+method+' '+path+' ERR '+String(e).slice(0,120));cb&&cb(String(e),null);});}"
    "window.__ucafApiTick=function(){var A=window.__ucafApi;if(A.busy||A.done||A.stop)return;"
    "var today=new Date().toDateString();var sv={d:today,n:0};"
    "try{var raw=localStorage.getItem('ucaf_water_day');if(raw){var o=JSON.parse(raw);if(o&&o.d===today)sv=o;}}catch(e){}"
    "A.dayN=sv.n||0;"
    "if(A.dayN>=200){A.done=1;P('WATER skip: today already '+A.dayN);return;}"
    "if(!_kps()){A.stop='NO_KPS';P('WATER stop: no kps in url');return;}"
    "if(!A.homeDone){A.busy=1;_api('GET','/home',null,function(err,j){A.busy=0;"
    "if(j&&j.data){var acc=((j.data.gameInfo||{}).accountInfo)||{};A.left=(typeof acc.wateringLeftTimes==='number')?acc.wateringLeftTimes:-1;A.happy=(typeof acc.happyPoint==='number')?acc.happyPoint:-1;A.cost=(typeof acc.wateringCost==='number')?acc.wateringCost:-1;A.homeDone=1;"
    "P('WATER home left='+A.left+' happy='+A.happy+' cost='+A.cost);}"
    "else{A.stop='HOME_FAIL '+((j&&j.code)||err||'');P('WATER stop: /home failed '+A.stop);}});return;}"
    "if(A.left===0){A.stop='NO_TIMES';P('WATER stop: wateringLeftTimes=0');return;}"
    "if(A.happy>=0&&A.cost>0&&A.happy<A.cost){A.stop='NO_FERT';P('WATER stop: happyPoint '+A.happy+' < cost '+A.cost);return;}"
    "if(Date.now()-A.lastT<1400+Math.random()*1400)return;"
    "A.busy=1;A.lastT=Date.now();"
    "_api('POST','/watering',{kps:_kps(),appId:'uc_baba_farm_task',requestId:_uuid()},function(err,j){A.busy=0;"
    "if(j&&j.success){A.waterOk++;A.dayN++;try{localStorage.setItem('ucaf_water_day',JSON.stringify({d:today,n:A.dayN}));}catch(e){}"
    "var acc=null;try{acc=((j.data||{}).gameInfo||{}).accountInfo||null;}catch(e){}"
    "if(acc&&typeof acc.wateringLeftTimes==='number')A.left=acc.wateringLeftTimes;else if(A.left>0)A.left--;"
    "if(acc&&typeof acc.happyPoint==='number')A.happy=acc.happyPoint;else if(A.happy>=0&&A.cost>0)A.happy-=A.cost;"
    "if(acc&&typeof acc.wateringCost==='number')A.cost=acc.wateringCost;"
    "P('WATER ok #'+A.waterOk+' today='+A.dayN+' left='+A.left+' happy='+A.happy);}"
    "else{var code=(j&&j.code)||'';A.waterFail++;A.stop='WATER_FAIL '+code+' '+((j&&j.msg)||err||'');P('WATER stop after ok='+A.waterOk+' fail='+A.waterFail+' :: '+A.stop);}"
    "});};"
    // 任务列表直查 + 领取/完成尝试（需要 sign，先打日志确认接口返回）
    "window.__ucafTaskProbe=function(){var A=window.__ucafApi;if(A.taskBusy)return;A.taskBusy=1;"
    "_api('GET','/task/queryTaskList',null,function(err,j){A.taskBusy=0;if(!j||!j.data){P('TASKS probe fail '+(err||''));return;}"
    "var vs=j.data.values||[];var st={};var pend=[];for(var i=0;i<vs.length;i++){var s=String(vs[i].state);st[s]=(st[s]||0)+1;"
    "if(vs[i].state===7||vs[i].state===2||vs[i].needReceive===true&&vs[i].state>=2)pend.push(vs[i]);}"
    "var ss=[];for(var k in st)ss.push(k+':'+st[k]);"
    "P('TASKS n='+vs.length+' states='+ss.join(',')+' claimable='+pend.length);"
    // v5.6：关闭主动 claim。v5.5 日志实证 type=award 请求 kps 空/无 sign → INVALID_PARAM，
    // 发不了奖还白发请求惹风控。真正的到账靠「看视频→广告结束→页面自己发 complete」链路。
    "for(var q=0;q<pend.length&&q<3;q++){var t=pend[q];P('TASK claimable(idle) id='+t.id+' st='+t.state+' '+String(t.name||'').slice(0,20)+' [no auto-claim: needs page sign]');}"
    "});};"
    // v5.0：框架事件处理器直调（React/Rax props 上的 onClick），绕开 isTrusted=false 的限制
    // v5.7：补齐 React 合成事件常用字段，业务 handler 里取 e.clientX / e.touches 不会 undefined 抛错
    "function _hev(n,cx,cy){return {type:'click',stopPropagation:function(){},preventDefault:function(){},"
    "target:n,currentTarget:n,nativeEvent:{},clientX:cx||0,clientY:cy||0,pageX:cx||0,pageY:cy||0,"
    "screenX:cx||0,screenY:cy||0,touches:[],changedTouches:[],targetTouches:[],button:0,buttons:0,"
    "detail:1,bubbles:true,cancelable:true,timeStamp:Date.now(),isTrusted:false};}"
    "function _hclick(e,cx,cy){try{var n=e;for(var d=0;d<5&&n;d++,n=n.parentElement){var ks=Object.keys(n);for(var i=0;i<ks.length;i++){var k=ks[i];"
    "if(k.indexOf('__reactProps$')===0||k.indexOf('__reactEventHandlers$')===0){var p=n[k];if(p&&typeof p.onClick==='function'){P('HCLICK reactProps '+String(e.innerText||'').slice(0,20));p.onClick(_hev(n,cx,cy));return 1;}}"
    "else if(k.indexOf('__reactInternalInstance$')===0||k.indexOf('__reactFiber$')===0){var f=n[k];var mp=f&&f.memoizedProps;if(mp&&typeof mp.onClick==='function'){P('HCLICK reactFiber '+String(e.innerText||'').slice(0,20));mp.onClick(_hev(n,cx,cy));return 1;}"
    // v6.1：parentFiber 向上找 3 层常点到容器/上一个任务的 onClick（v6.0 日志 13 次 parentFiber 仅 0 次真实完成，
    // 6 次 reactFiber 有 1 次真实完成）。收紧为只找 1 层，且要求父节点文案与当前元素一致，避免点错任务。
    "if(f&&f.return){var pp=f.return.memoizedProps;var pt=String(f.return.stateNode&&f.return.stateNode.innerText||'').replace(/\\s+/g,'').slice(0,12);"
    "var et=String(e.innerText||'').replace(/\\s+/g,'').slice(0,12);"
    "if(pp&&typeof pp.onClick==='function'&&pt&&pt===et){P('HCLICK parentFiber '+et);pp.onClick(_hev(n,cx,cy));return 1;}}}"
    "else if(k.indexOf('__rax')===0){var rp=n[k];if(rp&&typeof rp.onClick==='function'){P('HCLICK rax');rp.onClick(_hev(n,cx,cy));return 1;}}"
    "}}return 0;}catch(ex){P('hclickErr '+String(ex).slice(0,120));return 0;}}"
    // v5.0：通用网络探针（记录所有 farm.uc.cn 接口调用与返回，供下一版精确直调）
    "try{var _open=XMLHttpRequest.prototype.open,_send=XMLHttpRequest.prototype.send;"
    "XMLHttpRequest.prototype.open=function(m,u){try{this.__u=String(u||'');this.__m=m;}catch(e){}return _open.apply(this,arguments);};"
    "XMLHttpRequest.prototype.send=function(b){try{var u=this.__u||'';var hit=(u.indexOf('farm.uc.cn')>=0||u.indexOf('triggerTask')>=0);"
    "if(hit){if(window.__ucafNetN===undefined)window.__ucafNetN=0;var path=u.replace(/^https?:\\/\\/[^/]+/,'').split('?')[0];"
    "if(window.__ucafNetN<100){window.__ucafNetN++;P('NET xhr '+this.__m+' '+path+' body='+String(b||'').slice(0,260));}"
    "var _x=this;_x.addEventListener('load',function(){if(window.__ucafNetN<100){window.__ucafNetN++;var tt='';try{tt=String(_x.responseText||'').slice(0,200);}catch(e){}P('NET xhr <- '+path+' '+_x.status+' '+tt);"
    "try{if(path.indexOf('triggerTask')>=0&&String(b||'').indexOf('\\\"type\\\":\\\"complete\\\"')>=0&&_x.status===200"
    "&&tt.indexOf('\\\"success\\\":false')<0){window.__ucafCompleteN=(window.__ucafCompleteN||0)+1;P('TASK COMPLETE confirmed n='+window.__ucafCompleteN);}}catch(_cc){}"
    "}});}}catch(e){}"
    "return _send.apply(this,arguments);};"
    "if(window.fetch){var _f=window.fetch;window.fetch=function(u,o){try{var us=String((u&&u.url)||u||'');"
    "if(us.indexOf('farm.uc.cn')>=0||us.indexOf('triggerTask')>=0){if(window.__ucafNetN===undefined)window.__ucafNetN=0;var p2=us.replace(/^https?:\\/\\/[^/]+/,'').split('?')[0];"
    "if(window.__ucafNetN<100){window.__ucafNetN++;P('NET fetch '+((o&&o.method)||'GET')+' '+p2+' body='+String((o&&o.body)||'').slice(0,260));}"
    "var pr=_f.apply(this,arguments);try{pr.then(function(r){try{r.clone().text().then(function(tx){if(window.__ucafNetN<100){window.__ucafNetN++;P('NET fetch <- '+p2+' '+r.status+' '+String(tx).slice(0,200));}});}catch(e){}});}catch(e){}return pr;}}catch(e){}"
    "return _f.apply(this,arguments);};}"
    "P('NET logger installed');}catch(e){P('netlogErr '+e);}"
    // v5.0：window 桥/框架线索（找 UC 的 js bridge / sign 通道）
    "try{var _wk=[];for(var _k in window){try{if(/uc|web|bridge|jsb|sign|windvane|prompt|ali|sg|security|message/i.test(_k)&&_k.indexOf('__ucaf')<0)_wk.push(_k);}catch(e){}}"
    "P('WINKEYS '+_wk.join(',').slice(0,500));}catch(e){}"
    "try{if(window.webkit&&window.webkit.messageHandlers){try{P('MSGHANDLERS '+Object.keys(window.webkit.messageHandlers).join(','));}catch(e){P('mhErr '+e);}}}catch(e){}"
    "P('INSTALLED v6.3 '+location.href);"
    "})();";
}

#pragma mark - 模块4：原生 UIKit 点击器（广告叠层的「跳过」「残忍离开」——截图确认）

static NSArray<NSString *> *UCNativeKeywords(void) {
    // 用户截图实证：图1「跳过」→ 图2「残忍离开」→ 发800肥料
    // 补充穿山甲/常见广告 SDK 的跳过按钮变体文案
    // 注意：不加「关闭」「×」等泛化词——原生层遍历所有窗口，会误点 UC 任意弹窗的关闭钮
    // v3.5：按用户要求补「X 返回」类文案（×/✕/✖/返回农场/我知道了）。
    // 仍不放「关闭」这种泛化词，避免误点 UC 任意弹窗；原生层只在任务场景激活时扫描。
    return @[@"跳过", @"残忍离开", @"跳过广告", @"关闭广告", @"不看了", @"放弃奖励",
             @"×", @"✕", @"✖", @"返回农场", @"我知道了"];
}
static NSString *ucNativeLabelText(UIView *v) {
    if ([v isKindOfClass:[UILabel class]]) {
        UILabel *l = (UILabel *)v;
        NSString *t = l.text;
        if (!t.length) t = l.attributedText.string;   // 穿山甲常用富文本
        if (!t.length) t = l.accessibilityLabel;      // 无文字时用无障碍标签
        return t;
    }
    if ([v isKindOfClass:[UIButton class]]) {
        UIButton *b = (UIButton *)v;
        NSString *t = [b titleForState:UIControlStateNormal];
        if (!t.length) t = [b attributedTitleForState:UIControlStateNormal].string;
        if (!t.length) t = b.titleLabel.text;
        if (!t.length) t = b.accessibilityLabel;
        return t;
    }
    // 任意自定义 view 的无障碍标签（穿山甲绘制型跳过按钮的兜底）
    NSString *al = v.accessibilityLabel;
    if (al.length) return al;
    return nil;
}
// v2.9：原生点到「跳过/残忍离开」后通知页面 JS —— 本轮广告已返回，任务计数会自动 +1。
// v3.4：时间戳同时保存在原生侧，每次 pump 重新推给页面，避免广告页切换导致 JS 上下文重置丢标记。
static NSTimeInterval ucLastNativeSkipAt = 0;
// v6.3：当前广告弹层首次出现时刻（用于观察期，防「秒跳过」让 x600 来不及播完）
static NSTimeInterval ucAdOverlayStartAt = 0;
static void ucNotifyNativeSkip(NSString *txt) {
    // v5.8：「残忍离开」是放弃奖励确认，不能当成「广告看完返回」；只认「跳过」类按钮。
    if ([txt rangeOfString:@"跳过"].location == NSNotFound) return;
    ucLastNativeSkipAt = [NSDate date].timeIntervalSince1970;
    for (WKWebView *wv in [allWebViews allObjects]) {
        [wv evaluateJavaScript:@"window.__ucafAdClosed=Date.now();" completionHandler:nil];
    }
    UCLog(@"NATIVE AD CLOSED notified to JS");
}
// v4.8：逐项 KVC，避免单个不合规 key 抛异常就中断整个合成触摸。
// 日志实证：`[<UIEvent ...> setValue:forUndefinedKey:]: not key value coding-compliant for _type`
// ——iOS14 的 UIEvent 没有 _type ivar，旧代码整体 @try 里第一句就抛，后面的 _touches/_window
// 全部没执行，ucSyntheticTapOn / ucSyntheticTapAtWindowPoint 从未真正投递过任何触摸。
// UIEventTypeTouches == 0，UIEvent 默认 type 就是 0，故该 key 失败也不影响。
// ============ v5.2：IOKit 系统级真触摸（isTrusted=true，UC 自定义 tab 只认这个）============
// v5.0/v5.1 日志铁证：UIKit 层合成事件（自建 UIEvent / 系统 _touchesEvent）在 iOS14 上
// allTouches 恒为 0，target-action 直接调也不切页 → 必须走 IOKit 系统级触摸注入。
// 依据 Ryu0118/TouchSimulator-iOS14（iOS14 实测可用），用 dlsym 动态加载，无需私有头文件。
typedef CFTypeRef UCHIDEventRef;
typedef CFTypeRef UCHIDClientRef;
typedef uint32_t UCHIDEventField;
typedef uint32_t UCHIDDigitizerEventMask;
typedef uint32_t UCHIDDigitizerTransducerType;
typedef uint32_t UCIOOptionBits;
#if __LP64__
typedef double UCHIDFloat;
#else
typedef float UCHIDFloat;
#endif

#define UC_kIOHIDDigitizerTransducerTypeHand 0x23u
#define UC_kIOHIDDigitizerTransducerTypeFinger 0x22u
#define UC_kIOHIDDigitizerEventRange 0x00000001u
#define UC_kIOHIDDigitizerEventTouch 0x00000002u
#define UC_kIOHIDDigitizerEventPosition 0x00000004u
#define UC_kIOHIDEventTypeDigitizer 11
// IOHIDEventFieldBase(type) = type << 16；digitizer 字段偏移见 IOHIDEventTypes.h
#define UC_FLD(n) ((UC_kIOHIDEventTypeDigitizer << 16) + (n))
#define UC_kTiltX           UC_FLD(13)
#define UC_kTiltY           UC_FLD(14)
#define UC_kAltitude        UC_FLD(15)
#define UC_kMajorRadius     UC_FLD(20)
#define UC_kMinorRadius     UC_FLD(21)
#define UC_kIsDisplayInteg  UC_FLD(25)
#define UC_kIsBuiltIn       (0u << 16) + 4u
#define UC_kDigitizerSenderID 0xDEFACEDBEEFFECE5ULL

// 函数指针类型（iOS14 真机 arm64，IOHIDFloat=double）
typedef UCHIDEventRef (*UC_CreateDigitizerEvent)(CFAllocatorRef, uint64_t, UCHIDDigitizerTransducerType,
    uint32_t, uint32_t, uint32_t, uint32_t, UCHIDFloat, UCHIDFloat, UCHIDFloat, UCHIDFloat, UCHIDFloat,
    Boolean, Boolean, UCIOOptionBits);
typedef UCHIDEventRef (*UC_CreateFingerEvent)(CFAllocatorRef, uint64_t, uint32_t, uint32_t, uint32_t,
    UCHIDFloat, UCHIDFloat, UCHIDFloat, UCHIDFloat, UCHIDFloat, Boolean, Boolean, UCIOOptionBits);
typedef void (*UC_AppendEvent)(UCHIDEventRef, UCHIDEventRef);
typedef void (*UC_SetInt)(UCHIDEventRef, UCHIDEventField, int);
typedef void (*UC_SetFloat)(UCHIDEventRef, UCHIDEventField, UCHIDFloat);
typedef void (*UC_SetSenderID)(UCHIDEventRef, uint64_t);
typedef UCHIDClientRef (*UC_ClientCreate)(CFAllocatorRef);
typedef void (*UC_DispatchEvent)(UCHIDClientRef, UCHIDEventRef);
typedef void (*UC_BKSHIDSetDigitizerInfo)(UCHIDEventRef, uint32_t, uint8_t, uint8_t, CFStringRef, CFTimeInterval, float);

// 单次 IOKit 触摸：type 1=DOWN 2=UP；x/y 为归一化 0~1 坐标。返回值表示是否成功派发。
static BOOL ucIOKitTouch(int type, CGFloat nx, CGFloat ny) {
    static void *io = NULL, *bks = NULL;
    static UC_CreateDigitizerEvent fCreate = NULL;
    static UC_CreateFingerEvent fFinger = NULL;
    static UC_AppendEvent fAppend = NULL;
    static UC_SetInt fSetInt = NULL;
    static UC_SetFloat fSetFloat = NULL;
    static UC_SetSenderID fSetSender = NULL;
    static UC_ClientCreate fClientCreate = NULL;
    static UC_DispatchEvent fDispatch = NULL;
    static UC_BKSHIDSetDigitizerInfo fDigitizerInfo = NULL;
    static UCHIDClientRef client = NULL;
    static BOOL loaded = NO;
    if (!loaded) {
        io = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW);
        if (!io) io = dlopen("/usr/lib/libIOKit.dylib", RTLD_NOW);
        if (io) {
            fCreate       = (UC_CreateDigitizerEvent)dlsym(io, "IOHIDEventCreateDigitizerEvent");
            fFinger       = (UC_CreateFingerEvent)dlsym(io, "IOHIDEventCreateDigitizerFingerEvent");
            fAppend       = (UC_AppendEvent)dlsym(io, "IOHIDEventAppendEvent");
            fSetInt       = (UC_SetInt)dlsym(io, "IOHIDEventSetIntegerValue");
            fSetFloat     = (UC_SetFloat)dlsym(io, "IOHIDEventSetFloatValue");
            fSetSender    = (UC_SetSenderID)dlsym(io, "IOHIDEventSetSenderID");
            fClientCreate = (UC_ClientCreate)dlsym(io, "IOHIDEventSystemClientCreate");
            fDispatch     = (UC_DispatchEvent)dlsym(io, "IOHIDEventSystemClientDispatchEvent");
        }
        bks = dlopen("/System/Library/PrivateFrameworks/BackBoardServices.framework/BackBoardServices", RTLD_NOW);
        if (bks) fDigitizerInfo = (UC_BKSHIDSetDigitizerInfo)dlsym(bks, "BKSHIDEventSetDigitizerInfo");
        loaded = YES;
        static BOOL logged = NO;
        if (!logged) {
            logged = YES;
            UCLog([NSString stringWithFormat:@"IOKIT dlopen io=%d bks=%d syms=%d/%d/%d/%d/%d/%d/%d/%d info=%d",
                   io!=NULL, bks!=NULL, fCreate!=NULL, fFinger!=NULL, fAppend!=NULL, fSetInt!=NULL,
                   fSetFloat!=NULL, fSetSender!=NULL, fClientCreate!=NULL, fDispatch!=NULL, fDigitizerInfo!=NULL]);
        }
    }
    if (!fCreate || !fFinger || !fAppend || !fClientCreate || !fDispatch) return NO;
    if (!client) client = fClientCreate(kCFAllocatorDefault);

    // 父事件（Hand），每次触摸新建；系统 touch 事件复用这个结构
    UCHIDEventRef parent = fCreate(kCFAllocatorDefault, mach_absolute_time(),
        UC_kIOHIDDigitizerTransducerTypeHand, 0, 0, UC_kIOHIDDigitizerEventTouch, 0,
        0, 0, 0, 0, 0, 0, 1, 0);
    if (!parent) return NO;
    if (fSetInt) fSetInt(parent, UC_kIsDisplayInteg, 1);

    uint32_t isTouch = (type == 2) ? 0 : 1;   // UP=0, DOWN=1
    uint32_t mask = UC_kIOHIDDigitizerEventTouch | UC_kIOHIDDigitizerEventRange;  // 0x3
    UCHIDEventRef child = fFinger(kCFAllocatorDefault, mach_absolute_time(),
        1, 3, mask, (UCHIDFloat)nx, (UCHIDFloat)ny, 0.0, 0.0, 0.0, isTouch, isTouch, 0);
    if (!child) { CFRelease(parent); return NO; }
    if (fSetFloat) { fSetFloat(child, UC_kMajorRadius, 0.04); fSetFloat(child, UC_kMinorRadius, 0.04); }
    fAppend(parent, child);
    CFRelease(child);

    // Ryu0118 已验证写法：TiltX 塞 Hand 类型值、TiltY=1、Altitude=1
    if (fSetInt) {
        fSetInt(parent, UC_kTiltX, UC_kIOHIDDigitizerTransducerTypeHand);
        fSetInt(parent, UC_kTiltY, 1);
        fSetInt(parent, UC_kAltitude, 1);
    }

    // 路由到 keyWindow contextId（App 内具体窗口收到）
    UIWindow *kw = nil;
    for (UIWindow *w in [UIApplication sharedApplication].windows) if (w.isKeyWindow) { kw = w; break; }
    UIApplication *app = [UIApplication sharedApplication];
    if (kw && fDigitizerInfo) {
        unsigned cid = 0;
        @try { cid = [kw _contextId]; } @catch (NSException *e) {}
        fDigitizerInfo(parent, (uint32_t)cid, 0, 0, NULL, 0, 0);
    }
    if ([app respondsToSelector:@selector(_enqueueHIDEvent:)]) {
        @try { [app _enqueueHIDEvent:(__bridge id)parent]; } @catch (NSException *e) {}
    }
    if (fSetSender) fSetSender(parent, UC_kDigitizerSenderID);
    fDispatch(client, parent);
    CFRelease(parent);
    return YES;
}

// 完整一次点击：DOWN → (短暂间隔) → UP，坐标从 window 点换算成屏幕归一化 0~1
static BOOL ucIOKitTapAtPoint(CGPoint wp) {
    CGRect sb = [UIScreen mainScreen].bounds;
    if (sb.size.width <= 0 || sb.size.height <= 0) return NO;
    CGFloat nx = wp.x / sb.size.width;
    CGFloat ny = wp.y / sb.size.height;
    if (nx < 0 || ny < 0 || nx > 1 || ny > 1) return NO;
    BOOL down = ucIOKitTouch(1, nx, ny);
    usleep(40000);   // 40ms 间隔，模拟真实按下时长
    BOOL up = ucIOKitTouch(2, nx, ny);
    static BOOL logged = NO;
    if (!logged) { logged = YES; UCLog([NSString stringWithFormat:@"IOKIT tap down=%d up=%d at=(%.3f,%.3f)", down, up, nx, ny]); }
    return down && up;
}

static void ucKVCSet(id obj, id val, NSString *key) {
    @try { [obj setValue:val forKey:key]; }
    @catch (NSException *e) {
        // v4.9：把不合规的 key 打出来（一次性），才能判断 UIEvent 的 _touches 是否真的设上去了。
        static NSMutableSet *seen = nil;
        if (!seen) seen = [NSMutableSet set];
        NSString *tag = [NSString stringWithFormat:@"%@.%@", NSStringFromClass([obj class]), key];
        if (![seen containsObject:tag]) {
            [seen addObject:tag];
            UCLog([NSString stringWithFormat:@"NATIVE KVC unavailable %@", tag]);
        }
    }
}

// v5.0：iOS14 上 UIEvent 不支持 KVC 设 _touches/_window/_type（v4.9 日志三条 KVC unavailable 铁证），
// 导致 sendEvent 发出的是【空事件】——UC tab 收不到任何触摸。改为直接写 ivar 绕过 KVC 合规检查。
// 用 object_setIvar 需沿继承链找 ivar（class_getInstanceVariable 只查本类）。
static BOOL ucSetIvarDeep(id obj, NSString *name, id val) {
    Class cls = object_getClass(obj);
    while (cls) {
        Ivar iv = class_getInstanceVariable(cls, [name UTF8String]);
        if (iv) { object_setIvar(obj, iv, val); return YES; }
        cls = class_getSuperclass(cls);
    }
    return NO;
}
// v5.1：沿继承链读 ivar（配套 ucMakeTouchEvent 取系统 event 的可变 touches 容器）
static id ucGetIvarDeep(id obj, NSString *name) {
    Class cls = object_getClass(obj);
    while (cls) {
        Ivar iv = class_getInstanceVariable(cls, [name UTF8String]);
        if (iv) return object_getIvar(obj, iv);
        cls = class_getSuperclass(cls);
    }
    return nil;
}

// v5.1：构造真正带 touches 的 UIEvent。
// v5.0 日志铁证：`[UIEvent new]` 自建事件即使用私有 _setTouches: + object_setIvar 仍 allTouches=0
// （iOS14 上自建 UIEvent 的 touches 内部容器未初始化，写不进去）。正确做法是用系统维护的
// `[[UIApplication sharedApplication] _touchesEvent]`：它内部的 _touches 是合法的 NSMutableSet，
// 系统 touch 事件都复用它。往里 addObject 后再 sendEvent，才能被 hitTest 视图响应链收到。
static UIEvent *ucMakeTouchEvent(UITouch *touch, UIWindow *win) {
    NSSet *touches = [NSSet setWithObject:touch];
    UIApplication *app = [UIApplication sharedApplication];

    // 首选：系统 _touchesEvent（内部结构完整）
    UIEvent *ev = nil;
    if ([app respondsToSelector:@selector(_touchesEvent)]) {
        @try {
            ev = ((UIEvent *(*)(id, SEL))objc_msgSend)(app, @selector(_touchesEvent));
        } @catch (NSException *e) { ev = nil; }
    }
    if (ev) {
        // 系统 event 的 _touches 是 NSMutableSet，直接加；先清掉系统残留 touch 避免串扰
        NSMutableSet *ms = (NSMutableSet *)ucGetIvarDeep(ev, @"_touches");
        if (![ms isKindOfClass:[NSMutableSet class]]) ms = (NSMutableSet *)ucGetIvarDeep(ev, @"_touchesListView");
        if ([ms isKindOfClass:[NSMutableSet class]]) {
            [ms removeAllObjects];
            [ms addObject:touch];
        } else {
            // 少数系统版本拿不到可变容器，退回私有 setter / ivar 写
            if ([ev respondsToSelector:@selector(_setTouches:)]) {
                @try { ((void (*)(id, SEL, id))objc_msgSend)(ev, @selector(_setTouches:), touches); } @catch (NSException *e) {}
            }
            if ([[ev allTouches] count] == 0) ucSetIvarDeep(ev, @"_touches", touches);
        }
        ucSetIvarDeep(ev, @"_window", win);
        if ([[ev allTouches] count] > 0) {
            static BOOL logged = NO;
            if (!logged) { logged = YES; UCLog([NSString stringWithFormat:@"NATIVE EVENT via system _touchesEvent touches=%lu", (unsigned long)[[ev allTouches] count]]); }
            return ev;
        }
        UCLog(@"NATIVE EVENT system _touchesEvent has 0 touches, fallback to new");
    } else {
        UCLog(@"NATIVE EVENT no _touchesEvent selector, fallback to new");
    }

    // 兜底：自建（v5.0 逻辑，多半仍失败，但保留不亏）
    ev = [UIEvent new];
    if (!ev) return nil;
    if ([ev respondsToSelector:@selector(_setTouches:)]) {
        @try { ((void (*)(id, SEL, id))objc_msgSend)(ev, @selector(_setTouches:), touches); } @catch (NSException *e) {}
    }
    ucSetIvarDeep(ev, @"_touches", touches);
    ucSetIvarDeep(ev, @"_window", win);
    NSUInteger n = [[ev allTouches] count];
    if (n == 0) {
        static BOOL warned = NO;
        if (!warned) { warned = YES; UCLog(@"NATIVE EVENT build FAILED: allTouches=0 (empty event)"); }
        return nil;
    }
    return ev;
}
// v4.9：遍历 UIControl 所有控制事件的所有 target-action 并逐个调用。
// UC 自定义 tab 按钮 UCToolBarNormalBusinessButton 的 action 可能绑在 TouchDown/ValueChanged，
// 只发 UIControlEventTouchUpInside 会「ok=1 但页面不切」（v4.8 日志实证）。
static BOOL ucTapControlActions(UIView *v) {
    if (![v isKindOfClass:[UIControl class]]) return NO;
    UIControl *c = (UIControl *)v;
    BOOL any = NO;
    UIControlEvents evs[] = {UIControlEventTouchDown, UIControlEventTouchUpInside,
                             UIControlEventValueChanged, UIControlEventTouchUpOutside};
    for (int i = 0; i < 4; i++) {
        for (id tgt in c.allTargets) {
            NSArray *acts = [c actionsForTarget:tgt forControlEvent:evs[i]];
            for (NSString *selStr in acts) {
                SEL sel = NSSelectorFromString(selStr);
                if (!sel || ![tgt respondsToSelector:sel]) continue;
                @try {
                    // action 常见两种签名：(sender) / (sender, event)
                    NSUInteger nargs = [[tgt methodSignatureForSelector:sel] numberOfArguments];
                    if (nargs >= 4) ((void (*)(id, SEL, id, id))objc_msgSend)(tgt, sel, c, nil);
                    else            ((void (*)(id, SEL, id))objc_msgSend)(tgt, sel, c);
                    any = YES;
                } @catch (NSException *e) {}
            }
        }
    }
    if (any) UCLog([NSString stringWithFormat:@"NATIVE CTRL ACTIONS fired class=%@", NSStringFromClass([v class])]);
    return any;
}
// v3.6：合成真实触摸事件——唯一能点动非 UIControl 元素的方式。
// 日志实证：「残忍离开」是纯 UILabel(a11y=0)、首页「芭芭农场」是 UCHomeFameSiteElement(ok=0)，
// sendActionsForControlEvents 只对 UIControl 有效、accessibilityActivate 对它们返回 NO。
// 这里构造 UITouch/UIEvent 并直接投递 touchesBegan/touchesEnded 给目标 view，模拟真机手指点击。
static BOOL ucSyntheticTapOn(UIView *v) {
    @try {
        UIWindow *win = v.window ?: [UIApplication sharedApplication].keyWindow;
        if (!win || !v) return NO;
        CGRect rr = [v convertRect:v.bounds toView:win];
        CGPoint wp = CGPointMake(rr.origin.x + rr.size.width / 2.0, rr.origin.y + rr.size.height / 2.0);
        if (wp.x < 0 || wp.y < 0 || wp.x > win.bounds.size.width || wp.y > win.bounds.size.height) return NO;
        // 走系统命中测试：hitTest 找到真正该响应的 view（手势/代理都在这一层），再 sendEvent 分发
        UIView *hit = [win hitTest:wp withEvent:nil] ?: v;
        // v5.2：优先 IOKit 系统级真触摸（isTrusted=true）——UIKit 合成事件在 iOS14 全失效，
        // 只有系统级触摸能让 UC 自定义 tab(UCToolBarNormalBusinessButton) 真正切页。
        if (ucIOKitTapAtPoint(wp)) {
            UCLog([NSString stringWithFormat:@"NATIVE SYNTH-TAP IOKIT hit=%@ at=(%.0f,%.0f)",
                   NSStringFromClass([hit class]), wp.x, wp.y]);
            return YES;
        }
        NSNumber *ts = @([[NSDate date] timeIntervalSinceReferenceDate]);
        UITouch *t = [UITouch new];
        ucKVCSet(t, win, @"_window");
        ucKVCSet(t, hit, @"_view");
        ucKVCSet(t, [NSValue valueWithCGPoint:wp], @"_locationInWindow");
        ucKVCSet(t, [NSValue valueWithCGPoint:wp], @"_previousLocationInWindow");
        // v3.8：iOS14 的 UITouch 没有 _locationInView 这个 KVC key，直接移除（系统从上面两个推导）。
        ucKVCSet(t, @(1), @"_tapCount");
        ucKVCSet(t, @(UITouchTypeDirect), @"_type");
        ucKVCSet(t, @(UITouchPhaseBegan), @"_phase");
        ucKVCSet(t, ts, @"_timestamp");
        // v5.0：用 object_setIvar 构造真正带 touches 的事件；n==0（空事件）直接返回 NO，
        // 让调用方走 ucTapControlActions 兜底，不再用假 real=1 挡路。
        UIEvent *ev = ucMakeTouchEvent(t, win);
        if (!ev) return NO;
        [[UIApplication sharedApplication] sendEvent:ev];
        ucKVCSet(t, @(UITouchPhaseEnded), @"_phase");
        [[UIApplication sharedApplication] sendEvent:ev];
        UCLog([NSString stringWithFormat:@"NATIVE SYNTH-TAP hit=%@ at=(%.0f,%.0f) touches=%lu",
               NSStringFromClass([hit class]), wp.x, wp.y, (unsigned long)[[ev allTouches] count]]);
        return YES;
    } @catch (NSException *e) {
        UCLog([NSString stringWithFormat:@"NATIVE SYNTH-TAP err=%@", e.reason ?: @"?"]);
        return NO;
    }
}
static void ucFireTap(UIView *v, NSString *txt) {
    UIView *cur = v;
    // v2.9：8 层扩大到 16 层，「残忍离开」UILabel 的祖先 UIControl 可能在更上层
    for (int i = 0; i < 16 && cur; i++) {
        if ([cur isKindOfClass:[UIControl class]]) {
            [(UIControl *)cur sendActionsForControlEvents:UIControlEventTouchUpInside];
            UCLog([NSString stringWithFormat:@"NATIVE TAP ctrl=%@ text=%@", NSStringFromClass([cur class]), txt]);
            ucNotifyNativeSkip(txt);
            return;
        }
        cur = cur.superview;
    }
    BOOL ok = [v accessibilityActivate];
    // v3.6：a11y 失败就用合成真实触摸（残忍离开这类纯 UILabel 唯一能点动的方式）
    if (!ok) ok = ucSyntheticTapOn(v);
    UCLog([NSString stringWithFormat:@"NATIVE a11y=%d class=%@ text=%@", ok, NSStringFromClass([v class]), txt]);
    ucNotifyNativeSkip(txt);
}
static NSMutableDictionary *ucLastNat = nil;  // text -> last click ts

// v4.5：按「屏幕坐标」投递真实 UITouch/UIEvent（isTrusted=true），补 JS 合成事件点不动的坑。
// 与 ucSyntheticTapOn 相同原理，但目标是 window 坐标系里的一个点，用 hitTest 找真正响应者。
static void ucSyntheticTapAtWindowPoint(CGPoint wp, NSString *tag) {
    @try {
        UIWindow *win = [UIApplication sharedApplication].keyWindow;
        if (!win) return;
        if (wp.x < 0 || wp.y < 0 || wp.x > win.bounds.size.width || wp.y > win.bounds.size.height) return;
        UIView *hit = [win hitTest:wp withEvent:nil];
        if (!hit) return;
        NSString *ckey = [NSString stringWithFormat:@"pt:%.0f,%.0f", wp.x, wp.y];
        double now = [NSDate date].timeIntervalSince1970;
        double last = [ucLastNat[ckey] doubleValue];
        if (now - last < 4.0) return;                 // 同坐标 4 秒冷却，防连点
        ucLastNat[ckey] = @(now);
        // v5.2：补点通道也走 IOKit 系统级真触摸（H5 合成事件 isTrusted=false 点不动）
        if (ucIOKitTapAtPoint(wp)) {
            UCLog([NSString stringWithFormat:@"NATIVE REALTAP IOKIT hit=%@ at=(%.0f,%.0f) tag=%@",
                   NSStringFromClass([hit class]), wp.x, wp.y, tag ?: @""]);
            return;
        }
        NSNumber *ts = @([[NSDate date] timeIntervalSinceReferenceDate]);
        UITouch *t = [UITouch new];
        ucKVCSet(t, win, @"_window");
        ucKVCSet(t, hit, @"_view");
        ucKVCSet(t, [NSValue valueWithCGPoint:wp], @"_locationInWindow");
        ucKVCSet(t, [NSValue valueWithCGPoint:wp], @"_previousLocationInWindow");
        ucKVCSet(t, @(1), @"_tapCount");
        ucKVCSet(t, @(UITouchTypeDirect), @"_type");
        ucKVCSet(t, @(UITouchPhaseBegan), @"_phase");
        ucKVCSet(t, ts, @"_timestamp");
        UIEvent *ev = ucMakeTouchEvent(t, win);
        if (!ev) {
            UCLog([NSString stringWithFormat:@"NATIVE REALTAP event-fail tag=%@", tag ?: @""]);
            return;
        }
        [[UIApplication sharedApplication] sendEvent:ev];
        ucKVCSet(t, @(UITouchPhaseEnded), @"_phase");
        [[UIApplication sharedApplication] sendEvent:ev];
        UCLog([NSString stringWithFormat:@"NATIVE REALTAP hit=%@ at=(%.0f,%.0f) tag=%@ touches=%lu",
               NSStringFromClass([hit class]), wp.x, wp.y, tag ?: @"", (unsigned long)[[ev allTouches] count]]);
    } @catch (NSException *e) {
        UCLog([NSString stringWithFormat:@"NATIVE REALTAP err=%@", e.reason ?: @"?"]);
    }
}

// v4.5：pump 每 2 秒把任务页 JS 入队的 CSS 坐标取回，换算成屏幕点后补一次真实点击。
// CSS 坐标 → WKWebView bounds(点) → window 坐标；只在可见的任务页 webview 上做，避免误点广告页。
static void ucDrainTapQueue(WKWebView *wv) {
    if (!ucafEnabled || !UCWebViewVisible(wv)) return;
    NSString *u = wv.URL.absoluteString ?: @"";
    // v4.7：首页 H5 入口点击也要走真实 UIEvent（同 isTrusted=false 问题），故放开首页 webview。
    // 任务页仍要求 ucSceneActive，广告页/无关 webview 一律不 drain，避免误点。
    BOOL isTask = UCIsTaskURL(u);
    BOOL isHome = [u rangeOfString:@"ucweb.iphone"].location != NSNotFound
               || [u rangeOfString:@"uc.cn/my"].location != NSNotFound
               || [u rangeOfString:@"uc.cn/mine"].location != NSNotFound;
    if (!isTask && !isHome) return;
    if (isTask && !ucSceneActive) return;
    [wv evaluateJavaScript:@"(function(){var q=window.__ucafTapQ||[];window.__ucafTapQ=[];return JSON.stringify(q);})()"
          completionHandler:^(id r, NSError *e) {
        if (![r isKindOfClass:[NSString class]] || [r length] < 3) return;
        NSData *d = [r dataUsingEncoding:NSUTF8StringEncoding];
        NSArray *q = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
        if (![q isKindOfClass:[NSArray class]]) return;
        CGFloat bw = wv.bounds.size.width, bh = wv.bounds.size.height;
        for (NSArray *it in q) {
            if (![it isKindOfClass:[NSArray class]] || [it count] < 4) continue;
            CGFloat cx = [it[0] doubleValue], cy = [it[1] doubleValue];
            CGFloat vw = [it[2] doubleValue], vh = [it[3] doubleValue];
            if (vw <= 0 || vh <= 0 || bw <= 0 || bh <= 0) continue;
            // CSS px → WKWebView 点坐标（viewport 与 bounds 比例）
            CGPoint p = CGPointMake(cx * bw / vw, cy * bh / vh);
            CGPoint wp = [wv convertPoint:p toView:nil];   // nil = window 坐标
            NSString *tag = ([it count] > 4 && [it[4] isKindOfClass:[NSString class]]) ? it[4] : @"";
            ucSyntheticTapAtWindowPoint(wp, tag);
        }
    }];
}

static BOOL ucScanNative(UIView *v, NSString *txt) {
    if (!v || v.hidden || v.alpha < 0.01) return NO;
    NSString *t = ucNativeLabelText(v);
    if (t.length >= 1 && t.length <= 20) {   // v3.5：放宽到 1 字，才能命中「×/✕/✖」
        NSString *trim = [t stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        // v5.8：倒计时跳过（"9s | 跳过"…）只在最后 1 秒点，提前跳过 = 放弃奖励。
        // 必须在 kw 循环之前判断——否则 trim 里的「跳过」会被裸关键词命中而绕过倒计时。
        // 日志实证 18 次「残忍离开」只换来 1 次 complete，多数轮次毁在提前跳过上。
        static NSRegularExpression *ucCdRe = nil;
        if (!ucCdRe) ucCdRe = [NSRegularExpression regularExpressionWithPattern:@"([0-9]{1,2})s?\\s*[|]\\s*跳过"
                                                                             options:0 error:nil];
        NSTextCheckingResult *cm = [ucCdRe firstMatchInString:trim options:0 range:NSMakeRange(0, trim.length)];
        if (cm && cm.numberOfRanges > 1) {
            NSInteger sec = [[trim substringWithRange:[cm rangeAtIndex:1]] integerValue];
            if (sec > 1) return NO;   // 父级 for(sub) 会继续遍历其它控件，等倒计时走完
        }
        for (NSString *kw in UCNativeKeywords()) {
            if ([trim isEqualToString:kw] || [trim rangeOfString:kw].location != NSNotFound) {
                NSString *ckey = trim;   // 用完整文本做冷却 key（「54s|跳过」与「跳过」互不屏蔽）
                double now = [NSDate date].timeIntervalSince1970;
                double last = [ucLastNat[ckey] doubleValue];
                if (now - last < 3.0) return NO;   // 防连点
                ucLastNat[ckey] = @(now);
                UCLog([NSString stringWithFormat:@"NATIVE FOUND '%@' class=%@", trim, NSStringFromClass([v class])]);
                ucFireTap(v, trim);
                return YES;
            }
        }
    }
    for (UIView *sub in v.subviews) {
        if (ucScanNative(sub, txt)) return YES;
    }
    return NO;
}
// v2.1 诊断：周期性 dump 屏幕上文字控件，供定位穿山甲真实按钮（限频）
static void ucCollectLabels(UIView *v, NSMutableArray<NSString *> *out, NSInteger *pcount) {
    if (!v || *pcount >= 60) return;
    if (v.hidden || v.alpha < 0.01) return;
    NSString *t = ucNativeLabelText(v);
    if (t.length && t.length <= 24) {
        [out addObject:[NSString stringWithFormat:@"%@='%@'", NSStringFromClass([v class]), t]];
    }
    for (UIView *sub in v.subviews) ucCollectLabels(sub, out, pcount);
}
static void ucDumpNativeTree(void) {
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    NSInteger cnt = 0;
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        if (w.hidden) continue;
        ucCollectLabels(w, out, &cnt);
    }
    if (out.count) {
        UCLog([NSString stringWithFormat:@"NATIVE DUMP (%lu): %@", (unsigned long)out.count,
               [out componentsJoinedByString:@" | "]]);
    }
}

// v3.2：看到「该网站请求打开其它APP」弹窗时主动点「拒绝」，从源头禁止跳到外部 App。
static BOOL ucTapButtonText(UIView *v, NSString *target) {
    if (!v || v.hidden || v.alpha < 0.01) return NO;
    if ([v isKindOfClass:[UIButton class]]) {
        NSString *t = [((UIButton *)v) titleForState:UIControlStateNormal];
        if (!t.length) t = ((UIButton *)v).accessibilityLabel;
        if ([t isEqualToString:target]) {
            [(UIControl *)v sendActionsForControlEvents:UIControlEventTouchUpInside];
            UCLog([NSString stringWithFormat:@"NATIVE DECLINE OPEN APP (%@)", target]);
            return YES;
        }
    }
    for (UIView *sub in v.subviews) if (ucTapButtonText(sub, target)) return YES;
    return NO;
}
static BOOL ucDeclineOpenApp(void) {
    NSMutableArray *labels = [NSMutableArray array];
    NSInteger cnt = 0;
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        if (w.hidden) continue;
        ucCollectLabels(w, labels, &cnt);
    }
    BOOL ask = NO;
    for (NSString *s in labels) {
        if ([s rangeOfString:@"该网站请求打开其它APP"].location != NSNotFound ||
            [s rangeOfString:@"请求打开其它APP"].location != NSNotFound) { ask = YES; break; }
    }
    if (!ask) return NO;
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        if (w.hidden) continue;
        if (ucTapButtonText(w, @"拒绝")) return YES;
        if (ucTapButtonText(w, @"取消")) return YES;
        // v3.5：UC 弹窗按钮常是 UILabel / 自定义 view，不是 UIButton
        if (ucTapTextInView(w, @"拒绝", @"DECLINE OPEN APP")) return YES;
        if (ucTapTextInView(w, @"取消", @"DECLINE OPEN APP")) return YES;
    }
    return NO;
}
// v5.9：广告弹层（跳过/残忍离开/退出将失去奖励/继续体验）存在时返回 YES。
// 此时 ucAutoOpenTaskPage 的坐标兜底点右下角会打断广告页 → 掉到助力页，必须禁止。
// v6.3：判断一个控件文案是否为广告「跳过」按钮（精确，避免误伤普通页面）
static BOOL trimIsSkip(NSString *s) {
    if (!s) return NO;
    NSString *t = [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([t isEqualToString:@"跳过"] || [t isEqualToString:@"跳过广告"] ||
        [t rangeOfString:@"s|跳过"].location != NSNotFound ||
        [t rangeOfString:@"秒|跳过"].location != NSNotFound) return YES;
    return NO;
}
static BOOL ucAdOverlayPresent(void) {
    NSMutableArray *labels = [NSMutableArray array];
    NSInteger cnt = 0;
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        if (w.hidden) continue;
        ucCollectLabels(w, labels, &cnt);
    }
    for (NSString *s in labels) {
        if ([s rangeOfString:@"残忍离开"].location != NSNotFound ||
            [s rangeOfString:@"退出将失去奖励"].location != NSNotFound ||
            [s rangeOfString:@"再看几秒就能领"].location != NSNotFound ||
            [s rangeOfString:@"继续体验"].location != NSNotFound ||
            [s rangeOfString:@"查看详情"].location != NSNotFound ||   // v6.3：落地页广告
            trimIsSkip(s)) return YES;                                // v6.3：跳过按钮本身
    }
    return NO;
}
// v3.1：外部 App 体验页（斗地主/头条/千问等）也有「跳过」，但点了会丢奖励。
// 这些页面有「下载中 / 体验15秒得 / 去已有N人加购」特征，命中时暂停原生跳过扫描。
static BOOL ucHoldNativeSkip(void) {
    NSMutableArray *labels = [NSMutableArray array];
    NSInteger cnt = 0;
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        if (w.hidden) continue;
        ucCollectLabels(w, labels, &cnt);
    }
    for (NSString *s in labels) {
        if ([s rangeOfString:@"下载中"].location != NSNotFound ||
            [s rangeOfString:@"体验15秒得"].location != NSNotFound ||
            [s rangeOfString:@"人加购"].location != NSNotFound) return YES;
    }
    return NO;
}
static void ucNativeTimerTick(void) {
    if (!ucafEnabled || !ucSceneActive) return;   // 只在任务场景内点原生按钮
    if (ucHoldNativeSkip()) return;               // v3.1：外部体验页不点跳过
    // v6.3 观察期：广告弹层刚出现的前 6 秒不点「跳过」——日志实证 15 轮都在弹出同一秒
    // 就点跳过（CLICK 与 跳过 同为 13:27:32），x600 刚 setRate 还没播完就被放弃，complete=0。
    // 给视频/SDK 6 秒完成窗口；期间照常记录弹层起点，超时后回到用户的跳过循环。
    BOOL adVis = ucAdOverlayPresent();
    double nowT = [NSDate date].timeIntervalSince1970;
    if (adVis) {
        if (ucAdOverlayStartAt <= 0) { ucAdOverlayStartAt = nowT; UCLog(@"AD OBSERVE start (hold skip 6s for x600)"); }
        if (nowT - ucAdOverlayStartAt < 6.0) return;
    } else {
        ucAdOverlayStartAt = 0;
    }
    static NSInteger dumpCounter = 0;
    NSArray<UIWindow *> *wins = [UIApplication sharedApplication].windows;
    for (UIWindow *w in wins) {
        if (ucScanNative(w, @"")) break;
    }
    // 每 8 次（≈8秒）dump 一次控件树，便于定位穿山甲真实按钮
    if (++dumpCounter % 8 == 0) ucDumpNativeTree();
}

static IMP origInitFrameConfig = NULL;
static IMP origInitConfig = NULL;
static char kUCConfigInjected;

static void injectScriptIntoConfig(WKWebViewConfiguration *config) {
    if (!config || objc_getAssociatedObject(config, &kUCConfigInjected)) return;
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
static void ucPumpWebViewsOnce(void) {
    ucDumpNativeTexts();      // v4.8：控件树文本诊断（内部 10s 节流 + 内容去重）
    ucDeclineOpenApp();       // v3.5：不受场景门控，任何页面出现「请求打开其它APP」都自动取消
    ucRefreshSceneActive();   // v2.2：先刷新任务场景（决定秒过/点击是否允许）
    ucRotationTick();         // v2.3：跨任务轮转调度（农场↔元宝）
    // v2.7 诊断：把当前所有 webview 的 URL 打出来（变化时、限频），定位“任务页没被识别”的问题
    static NSString *lastURLDump = nil;
    static NSTimeInterval lastURLDumpT = 0;
    NSMutableArray *urlParts = [NSMutableArray array];
    NSArray *wvs0 = [allWebViews allObjects];
    for (NSUInteger i = 0; i < [wvs0 count] && i < 12; i++) {
        WKWebView *w0 = wvs0[i];
        NSString *u0 = w0.URL.absoluteString ?: @"(nil)";
        if (u0.length > 110) u0 = [u0 substringToIndex:110];
        [urlParts addObject:[NSString stringWithFormat:@"%@%@:%@", UCWebViewVisible(w0) ? @"*" : @"-",
                             NSStringFromClass([w0 class]), u0]];
    }
    NSString *urlDump = [urlParts componentsJoinedByString:@" | "];
    NSTimeInterval nowDump = [NSDate date].timeIntervalSince1970;
    if (urlDump.length && ![urlDump isEqualToString:lastURLDump] && nowDump - lastURLDumpT > 3.0) {
        lastURLDump = urlDump; lastURLDumpT = nowDump;
        UCLog([NSString stringWithFormat:@"WEBVIEW URLS [%lu] scene=%d en=%d :: %@",
               (unsigned long)[wvs0 count], ucSceneActive ? 1 : 0, ucafEnabled ? 1 : 0, urlDump]);
    }
    for (WKWebView *wv in [allWebViews allObjects]) {
        [wv evaluateJavaScript:@"window.__ucafInstalled?1:0" completionHandler:^(id r, NSError *e) {
            if (![r boolValue]) { [wv evaluateJavaScript:UCInjectJS() completionHandler:nil]; UCLog(@"fallback inject JS"); }
        }];
        // v5.8：不再每 2 秒推旧的 adClosed 时间戳（会把刚点开的广告误判成「已关闭」而打断观看）；
        // __ucafAdClosed 只在原生真正点到「跳过」时由 ucNotifyNativeSkip 推 Date.now()。
        // v3.9 关键修复：UC 会冻结农场页 WKWebView 的 JS setInterval（v3.8 日志 TICKN 恒 1，
        // 但另一个 qhtmlext webview 的 tick 在跑 cand=16），所以页面自己的 timer 点不了任务。
        // 这里由不受冻结的主线程 NSTimer 每 2s 主动调用 window.__ucafTick() 驱动状态机。
        NSString *gate = [NSString stringWithFormat:@"window.__ucafEnabled=%d;window.__ucafScene=%d;try{if(window.__ucafTick)window.__ucafTick();}catch(e){}",
                          ucafEnabled ? 1 : 0, ucSceneActive ? 1 : 0];
        [wv evaluateJavaScript:gate completionHandler:nil];
        // v2.9：读完即清空，避免同一条 CLICK 每 2 秒重复打一遍（之前日志刷屏 203 次其实是重复输出）
        [wv evaluateJavaScript:@"(function(){var l=window.__ucafLog&&window.__ucafLog.length?window.__ucafLog.join('\\n'):'';window.__ucafLog=[];return l;})()" completionHandler:^(id result, NSError *err) {
            if ([result isKindOfClass:[NSString class]] && [result length]>0) UCLog([NSString stringWithFormat:@"JS>> %@", result]);
        }];
        [wv evaluateJavaScript:@"window.__ucafDump?window.__ucafDump():''" completionHandler:^(id result, NSError *err) {
            static NSString *lastDump = nil;
            if ([result isKindOfClass:[NSString class]] && [result length]>0 && ![result isEqualToString:lastDump]) {
                lastDump = result; UCLog([NSString stringWithFormat:@"DOM>> %@", result]);
            }
        }];
        ucDrainTapQueue(wv);   // v4.5：把 JS 入队的坐标用真实触摸补点
    }
}
// v2.1：GCD dispatch_source 定时器在本注入环境不触发（真机日志证实），改 NSTimer + CommonModes
static void startTimer(void) {
    static NSTimer *t = nil;
    if (t) return;
    t = [NSTimer timerWithTimeInterval:2.0 repeats:YES block:^(NSTimer *tm){
        if (ucafEnabled) ucPumpWebViewsOnce();
    }];
    [[NSRunLoop mainRunLoop] addTimer:t forMode:NSRunLoopCommonModes];
    UCLog(@"NSTimer webview pump started (2s)");
}

#pragma mark - 模块5：悬浮开关（可拖动小圆钮，点一下切换 自动/手动）

static UIWindow *ucFloatWin = nil;
static UIButton *ucFloatBtn = nil;
static id ucFloatCtl = nil;

static void ucToggleEnabled(void);

@interface UCFloatCtl : NSObject
@end
@implementation UCFloatCtl
- (void)onTap { ucToggleEnabled(); }
- (void)onPan:(UIPanGestureRecognizer *)g {
    UIView *host = g.view.window;
    if (!host) return;
    CGPoint t = [g translationInView:nil];
    host.center = CGPointMake(host.center.x + t.x, host.center.y + t.y);
    [g setTranslation:CGPointMake(0, 0) inView:nil];
}
@end

static void ucRefreshFloatBtn(void) {
    void (^blk)(void) = ^{
        if (!ucFloatBtn) return;
        UIColor *c = ucafEnabled ? [UIColor colorWithRed:0.09 green:0.66 blue:0.31 alpha:0.92]
                                 : [UIColor colorWithRed:0.45 green:0.45 blue:0.50 alpha:0.92];
        [ucFloatBtn setBackgroundColor:c];
        // v2.7：按钮文字改成“点击后的动作”，不再写当前状态。
        // 旧版开着显示「开」，用户以为要点它启动，结果一点反而关掉（真机日志 TOGGLE -> OFF）。
        [ucFloatBtn setTitle:(ucafEnabled ? @"停" : @"开") forState:UIControlStateNormal];
        [ucFloatBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        [ucFloatBtn setAccessibilityLabel:(ucafEnabled ? @"点击停止自动任务" : @"点击开始自动任务")];
    };
    if ([NSThread isMainThread]) blk(); else dispatch_async(dispatch_get_main_queue(), blk);
}

static void ucToggleEnabled(void) {
    ucafEnabled = !ucafEnabled;
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setBool:ucafEnabled forKey:@"ucaf_enabled"];
    [ud synchronize];
    UCLog([NSString stringWithFormat:@"TOGGLE -> %@", ucafEnabled ? @"ON" : @"OFF"]);
    ucRefreshFloatBtn();
    NSString *gate = [NSString stringWithFormat:@"window.__ucafEnabled=%d;window.__ucafScene=%d;",
                      ucafEnabled ? 1 : 0, ucSceneActive ? 1 : 0];
    for (WKWebView *wv in [allWebViews allObjects]) {
        [wv evaluateJavaScript:gate completionHandler:nil];
    }
}

static void ucEnsureFloatWindow(void) {
    if (ucFloatWin) return;
    if (@available(iOS 13.0, *)) {
        UIWindowScene *scene = nil;
        NSUInteger sceneCount = 0;
        for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
            if (![s isKindOfClass:[UIWindowScene class]]) continue;
            sceneCount++;
            if (s.activationState == UISceneActivationStateForegroundActive) { scene = (UIWindowScene *)s; break; }
            if (!scene) scene = (UIWindowScene *)s;
        }
        if (!scene) {
            // v2.1 诊断：每秒限打一次，避免刷屏；让用户回传时能看到卡在 scene 这一步
            static NSTimeInterval lastNoSceneLog = 0;
            NSTimeInterval now = [NSDate date].timeIntervalSince1970;
            if (now - lastNoSceneLog > 5.0) {
                lastNoSceneLog = now;
                UCLog([NSString stringWithFormat:@"float WAIT scene: connectedScenes=%lu windowScenes=%lu",
                       (unsigned long)[UIApplication sharedApplication].connectedScenes.count, (unsigned long)sceneCount]);
            }
            return;
        }
        CGFloat sz = 56;
        CGRect sb = scene.screen.bounds;
        UIWindow *w = [[UIWindow alloc] initWithWindowScene:scene];
        w.frame = CGRectMake(sb.size.width - sz - 4, sb.size.height * 0.30, sz, sz);
        w.windowLevel = UIWindowLevelAlert + 1;
        w.backgroundColor = [UIColor clearColor];
        UIViewController *vc = [UIViewController new];
        vc.view.backgroundColor = [UIColor clearColor];
        w.rootViewController = vc;

        UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
        btn.frame = CGRectMake(0, 0, sz, sz);
        btn.layer.cornerRadius = sz / 2.0;
        btn.layer.masksToBounds = YES;
        btn.titleLabel.font = [UIFont boldSystemFontOfSize:15];
        if (!ucFloatCtl) ucFloatCtl = [UCFloatCtl new];
        [btn addTarget:ucFloatCtl action:@selector(onTap) forControlEvents:UIControlEventTouchUpInside];
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:ucFloatCtl action:@selector(onPan:)];
        [btn addGestureRecognizer:pan];
        [vc.view addSubview:btn];
        w.hidden = NO;

        ucFloatWin = w; ucFloatBtn = btn;
        ucRefreshFloatBtn();
        UCLog(@"floating toggle created");
    }
}

#pragma mark - 模块6：跨任务轮转调度器（v2.3：农场↔元宝来回刷到都做完）

// v4.6：删除全部写死种子 URL 常量（kUCFarmSeed / kUCYuanbaoSeed）。
// 它们是弹「同意并登录」的根因：固定 ds/dn/fr/pf/bi、缺当次 ut/sign_wg/kps_wg/pc/mt，
// 且用 loadRequest 硬塞会绕过 UC 页面栈与 URL 签名，服务端判 hasAuthorized=false。
// 现在只用「本次会话可见页面自学习到的完整 URL」或 UC 首页「芭芭农场」正常入口。

static NSString *ucLearnedFarmNorm = nil;   // 归一化农场 URL（稳定标识，防动态参数刷屏）
static NSString *ucLearnedFarmFull = nil;    // 完整农场 URL（导航用，含新鲜参数）
static NSString *ucLearnedYuanbaoNorm = nil;
static NSString *ucLearnedYuanbaoFull = nil;
static NSTimeInterval ucLastProgress = 0;
static NSInteger ucLastRound = -1;
static BOOL ucHadProgress = NO;
static BOOL ucFarmEmpty = NO;
static BOOL ucYuanbaoEmpty = NO;
static BOOL ucRotStopped = NO;
static BOOL ucRotPaused = NO;               // 连续无进展 → 暂停自动轮转（防死循环横跳）
static BOOL ucRotBusy = NO;                 // 防异步回调交错污染状态
static NSTimeInterval ucRotBusySince = 0;    // busy 起始时间（回调丢失时兜底解锁）
static NSTimeInterval ucLastNav = 0;        // 上次导航时间
static NSString *ucLastNavTag = nil;        // 上次导航目标
static NSInteger ucNavFails = 0;            // 连续无进展切页次数
static NSTimeInterval const kUCIdleSwitch = 90.0;  // 空闲阈值（覆盖浏览时长任务的 N 秒）
static NSTimeInterval const kUCNavCooldown = 30.0; // 同一目标导航冷却，防反复 loadRequest
// v3.5：打开 APP 后自动从首页跳进农场（用户要求：打开APP→自动进任务页→自动看广告→跳过/残忍离开→循环）
static NSTimeInterval ucAutoOpenAt = 0;
static NSInteger ucAutoOpenTries = 0;

static BOOL UCIsFarmURL(NSString *u) {
    return u && ([u rangeOfString:@"ucfarm"].location != NSNotFound
              || [u rangeOfString:@"routes/farm"].location != NSNotFound
              // v5.5：UC 农场助力分享链接（rdQllWtH2/wgu3f05dw22o/farmbbzhong/inviteCode）
              || [u rangeOfString:@"farmbbzhong"].location != NSNotFound
              || [u rangeOfString:@"rdQllWtH2"].location != NSNotFound
              || [u rangeOfString:@"inviteCode"].location != NSNotFound);
}
static BOOL UCIsYuanbaoURL(NSString *u) {
    return u && ([u rangeOfString:@"walfare"].location != NSNotFound
              || [u rangeOfString:@"NKFx5XAhx"].location != NSNotFound);
}
// 归一化 URL：去 query/hash，只留 scheme://host/path —— 稳定识别任务页，防动态参数刷屏
static NSString *ucNormURL(NSString *u) {
    if (!u) return @"";
    NSRange h = [u rangeOfString:@"#"];
    if (h.location != NSNotFound) u = [u substringToIndex:h.location];
    NSRange q = [u rangeOfString:@"?"];
    if (q.location != NSNotFound) u = [u substringToIndex:q.location];
    return u;
}
// 找到当前在任务页的 webview，并回报在哪个任务（0农场 1元宝 -1无）
static WKWebView *ucTaskWebView(NSInteger *whereOut) {
    for (WKWebView *wv in [allWebViews allObjects])
        if (UCWebViewVisible(wv) && UCIsFarmURL(wv.URL.absoluteString)) { if (whereOut) *whereOut = 0; return wv; }
    for (WKWebView *wv in [allWebViews allObjects])
        if (UCWebViewVisible(wv) && UCIsYuanbaoURL(wv.URL.absoluteString)) { if (whereOut) *whereOut = 1; return wv; }
    if (whereOut) *whereOut = -1;
    return nil;
}
// 自学习两个入口 URL（归一化去重，避免 wf_container 等动态参数导致 119 次刷屏）
static void ucLearnTaskURLs(void) {
    for (WKWebView *wv in [allWebViews allObjects]) {
        if (!UCWebViewVisible(wv)) continue;   // v3.5：只学习可见页面的 URL
        NSString *u = wv.URL.absoluteString;
        NSString *norm = ucNormURL(u);
        if (UCIsFarmURL(u)) {
            if (![norm isEqualToString:ucLearnedFarmNorm]) {
                ucLearnedFarmNorm = norm; ucLearnedFarmFull = u;
                UCLog(@"ROT learned FARM url");
            }
        } else if (UCIsYuanbaoURL(u)) {
            if (![norm isEqualToString:ucLearnedYuanbaoNorm]) {
                ucLearnedYuanbaoNorm = norm; ucLearnedYuanbaoFull = u;
                UCLog(@"ROT learned YUANBAO url");
            }
        }
    }
}
// 用当前任务 webview 导航到另一任务（带冷却，防反复 loadRequest 导致页面空白）
static void ucNavToTask(NSString *tag) {
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if ([tag isEqualToString:ucLastNavTag] && now - ucLastNav < kUCNavCooldown) return;
    NSInteger where = -1;
    WKWebView *wv = ucTaskWebView(&where);
    if (!wv) { UCLog(@"ROT nav skip: no task webview"); return; }
    // v4.6：只用「本次会话自学习到的完整 URL」，绝不用写死种子种子兜底（同样会缺当次鉴权参数弹绑定框）
    NSString *url = [tag isEqualToString:@"FARM"] ? ucLearnedFarmFull : ucLearnedYuanbaoFull;
    if (!url.length) { UCLog([NSString stringWithFormat:@"ROT nav skip %@: no learned fresh URL", tag]); return; }
    [wv loadRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:url]]];
    ucLastNav = now;
    ucLastNavTag = tag;
    ucLastProgress = now;
    ucLastRound = -1;
    ucHadProgress = NO;
    UCLog([NSString stringWithFormat:@"ROT -> %@ : %@", tag, [url substringToIndex:MIN((NSUInteger)90, url.length)]]);
}
// v3.5：原生控件树里找指定文本的 view 并真正触发点击（首页「芭芭农场」快捷入口）。
// 三级兜底：祖先 UIControl → UITapGestureRecognizer 的 target/action → accessibilityActivate。
static BOOL ucFireGestureOn(UIView *v) {
    UIView *cur = v;
    for (int i = 0; i < 10 && cur; i++) {
        NSArray *gs = cur.gestureRecognizers;
        for (UIGestureRecognizer *g in gs) {
            if (![g isKindOfClass:[UITapGestureRecognizer class]]) continue;
            @try {
                NSArray *targets = [g valueForKey:@"_targets"];
                for (id tr in targets) {
                    id target = [tr valueForKey:@"_target"];
                    SEL action = (SEL)[[tr valueForKey:@"_action"] pointerValue];
                    if (target && action && [target respondsToSelector:action]) {
                        ((void (*)(id, SEL, id))objc_msgSend)(target, action, g);
                        return YES;
                    }
                }
            } @catch (NSException *e) {}
        }
        cur = cur.superview;
    }
    return NO;
}
// v4.8：原生控件树文本快照。之前全靠猜入口文案，日志里看不到「我的」页到底有哪些可点元素；
// 每 10 秒打一次、内容变化才输出，便于按真实文案定位入口。
static void ucCollectNativeTexts(UIView *v, NSMutableArray *out, int depth) {
    if (!v || v.hidden || v.alpha < 0.01 || out.count >= 120 || depth > 24) return;
    NSString *t = ucNativeLabelText(v);
    if (t.length <= 30) {
        NSString *trim = [t stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (trim.length) [out addObject:[NSString stringWithFormat:@"%@(%@)", trim, NSStringFromClass([v class])]];
    }
    for (UIView *s in v.subviews) ucCollectNativeTexts(s, out, depth + 1);
}
static void ucDumpNativeTexts(void) {
    static NSTimeInterval last = 0;
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if (now - last < 10.0) return;
    last = now;
    // v4.9：扫所有可见 window（v4.8 只扫 keyWindow，「我的」页若在另一个 window 完全看不到）
    NSMutableArray *a = [NSMutableArray array];
    int wi = 0;
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        if (w.hidden) continue;
        [a addObject:[NSString stringWithFormat:@"==W%d %@==", wi++, NSStringFromClass([w class])]];
        ucCollectNativeTexts(w, a, 0);
    }
    if (!a.count) return;
    NSString *snap = [a componentsJoinedByString:@" , "];
    static NSString *prev = nil;
    if ([snap isEqualToString:prev]) return;
    prev = snap;
    UCLog([NSString stringWithFormat:@"NATIVE TEXTS [%lu] %@", (unsigned long)a.count, snap]);
}
// v4.8：两遍扫描（mode 0 精确相等优先，mode 1 包含匹配兜底），避免「我的」精确项被
// 「我的收藏」之类长文案抢先命中。同时修复 v4.7 引入的严重回归：t 为 nil 时 trim=nil，
// 给 nil 发 rangeOfString: 返回 {0,0}，0 != NSNotFound 恒真 → 每个无文字视图(含 UIWindow)都被
// 判为命中，ucTapTextInView 立刻 return YES 阻断子视图遍历，日志刷 `NATIVE OPEN FARM ENTRY '(null)' class=UIWindow ok=0`。
static BOOL ucTapTextInViewMode(UIView *v, NSString *target, NSString *tag, int mode) {
    if (!v || v.hidden || v.alpha < 0.01 || !target.length) return NO;
    NSString *t = ucNativeLabelText(v);
    if (t.length <= 20) {
        NSString *trim = [t stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        BOOL hit = NO;
        if (trim.length) hit = (mode == 0) ? [trim isEqualToString:target]
                                           : ([trim rangeOfString:target].location != NSNotFound);
        if (hit) {
            // v4.9 点击链重排：真实触摸优先（v4.8 修好 UIEvent KVC 后首次真正启用）。
            // v4.8 日志 `NATIVE OPEN MINE TAB '我的' class=UCToolBarNormalBusinessButton ok=1`
            // 但控件树始终是首页 → sendActionsForControlEvents 触发了 action 却没切页，不能再当首选。
            // 真触摸成功就不再补其它方式，避免 tab 被点两次 toggle 回首页。
            BOOL real = ucSyntheticTapOn(v);
            BOOL ok = real;
            if (!ok) ok = ucTapControlActions(v);      // 遍历所有事件的所有 target-action
            if (!ok) ok = ucFireGestureOn(v);
            if (!ok) ok = [v accessibilityActivate];
            if (!ok) {
                UIView *cur = v;
                for (int i = 0; i < 16 && cur; i++) {
                    if ([cur isKindOfClass:[UIControl class]]) {
                        [(UIControl *)cur sendActionsForControlEvents:UIControlEventTouchUpInside];
                        ok = YES; break;
                    }
                    cur = cur.superview;
                }
            }
            UCLog([NSString stringWithFormat:@"NATIVE %@ '%@' class=%@ ok=%d real=%d mode=%d",
                   tag, trim, NSStringFromClass([v class]), ok, real, mode]);
            return YES;   // 命中即返回，避免同名父/子控件被重复点
        }
    }
    for (UIView *sub in v.subviews) if (ucTapTextInViewMode(sub, target, tag, mode)) return YES;
    return NO;
}
static BOOL ucTapTextInView(UIView *v, NSString *target, NSString *tag) {
    return ucTapTextInViewMode(v, target, tag, 0) || ucTapTextInViewMode(v, target, tag, 1);
}
// v3.5：打开 APP 后自动跳任务页 —— 原生点击首页「芭芭农场」入口，让 UC 走自己的正常页面栈。
// v3.3/v3.4 的 loadRequest 命中了不可见的预加载 webview（日志有 SCENE -> ACTIVE 和 DOM dump，
// 但屏幕仍是首页），所以用户看到「打开 APP 无反应」。现在改为真正点首页图标。
static NSTimeInterval ucLastHomeTap = 0;
static NSTimeInterval ucLastMineTap = 0;
// v4.8：用户明确「农场和金币任务页面在我的页面里面」→ 入口不在首页，先点底部「我的」tab，
// 再在「我的」页里找任务入口。文案按真实控件树 NATIVE TEXTS 日志可继续扩充。
static NSArray<NSString *> *UCTaskEntryWords(void) {
    return @[@"芭芭农场", @"金币任务", @"金币中心", @"领金币", @"赚金币",
             @"集元宝", @"领元宝", @"农场", @"金币"];
}
// v4.9：不依赖固定文案表的通用入口发现。用户说入口在「我的」页，但真实文案未知，
// 用关键词正则扫整个控件树，命中可见的短文本就点（同样优先真实触摸）。
static NSArray<NSString *> *UCTaskEntryPatterns(void) {
    return @[@"芭芭农场", @"农场", @"金币", @"元宝", @"任务", @"领肥料",
             @"集肥料", @"做任务", @"签到领", @"领现金", @"赚金币"];
}
static BOOL ucTapTaskEntryInView(UIView *v, NSString *tag) {
    if (!v || v.hidden || v.alpha < 0.01) return NO;
    NSString *t = ucNativeLabelText(v);
    if (t.length <= 16) {
        NSString *trim = [t stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (trim.length) {
            for (NSString *p in UCTaskEntryPatterns()) {
                if ([trim rangeOfString:p].location == NSNotFound) continue;
                BOOL real = ucSyntheticTapOn(v);
                BOOL ok = real;
                if (!ok) ok = ucTapControlActions(v);
                if (!ok) ok = ucFireGestureOn(v);
                if (!ok) ok = [v accessibilityActivate];
                UCLog([NSString stringWithFormat:@"NATIVE %@ '%@' class=%@ ok=%d real=%d",
                       tag, trim, NSStringFromClass([v class]), ok, real]);
                return YES;
            }
        }
    }
    for (UIView *s in v.subviews) if (ucTapTaskEntryInView(s, tag)) return YES;
    return NO;
}
// v4.9：判断当前是否已在「我的」页。v4.8 每 16 秒重复点一次「我的」tab，若真触摸生效
// 会把页面在首页/我的之间来回 toggle；已在我的页时必须停止点 tab，只扫任务入口。
static NSInteger ucMinePageEvidence(void) {
    NSMutableArray *a = [NSMutableArray array];
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        if (w.hidden) continue;
        ucCollectNativeTexts(w, a, 0);
    }
    NSArray *feats = @[@"金币", @"签到", @"任务", @"收藏", @"历史", @"下载",
                       @"我的资产", @"会员", @"积分", @"书城", @"钱包", @"权益"];
    NSInteger n = 0;
    for (NSString *s in a) {
        for (NSString *f in feats) {
            if ([s rangeOfString:f].location != NSNotFound) { n++; break; }
        }
    }
    return n;
}
static NSTimeInterval ucLastURLNav = 0;   // v5.3：URL 导航冷却

static BOOL ucAutoOpenTaskPage(void) {
    // v5.9：广告弹层里禁止自动导航（尤其坐标兜底点右下角会打断「跳过→残忍离开→再进广告」循环）
    if (ucafEnabled && ucAdOverlayPresent()) return NO;
    if (!ucafEnabled || ucRotStopped) return NO;
    BOOL needResume = ucRotPaused;
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if (ucAutoOpenAt == 0) ucAutoOpenAt = now + 4.0;   // 等首页渲染出快捷入口
    if (now < ucAutoOpenAt) return NO;
    if (now - ucLastHomeTap < 12.0) return NO;         // 点击冷却，留时间给 UC 开页

    // v5.3：URL 导航为主路径——用户明确要求用提供的任务页 URL 直接进。
    // 不在任务页时，取动态 URL（文件/剪贴板/内置）在可见的 UC 主 webview 上 loadRequest。
    // 冷却 30 秒防止反复 loadRequest；成功后 ucTaskWebView 会命中，后续不再进这里。
    if (ucTaskWebView(NULL) == nil && now - ucLastURLNav > 30.0) {
        NSString *url = UCCurrentTaskURL();
        if (url.length) {
            for (WKWebView *wv in [allWebViews allObjects]) {
                if (!UCWebViewVisible(wv)) continue;
                NSString *cur = wv.URL.absoluteString ?: @"";
                // 只替换首页/空白页，避免覆盖正在加载的其它业务页
                if ([cur rangeOfString:@"homepage.ucweb.iphone"].location != NSNotFound ||
                    [cur rangeOfString:@"about:blank"].location != NSNotFound) {
                    [wv loadRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:url]]];
                    ucLastURLNav = now; ucLastProgress = now; ucLastHomeTap = now;
                    if (needResume) { ucRotPaused = NO; }
                    UCLog([NSString stringWithFormat:@"AUTO OPEN via URL (len=%lu) -> %@",
                           (unsigned long)url.length, [url substringToIndex:MIN((NSUInteger)100, url.length)]]);
                    return YES;
                }
            }
        }
    }
    // v4.9：先判是否已在「我的」页（控件树特征词 >=2），在则绝不点 tab，避免来回 toggle。
    NSInteger ev = ucMinePageEvidence();
    BOOL onMine = ev >= 2;
    if ((int)now % 10 < 2) UCLog([NSString stringWithFormat:@"AUTO OPEN: mineEvidence=%ld onMine=%d", (long)ev, onMine]);
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        if (w.hidden) continue;
        // ① 任务入口固定词表（精确优先 + 包含兜底）
        for (NSString *word in UCTaskEntryWords()) {
            if (ucTapTextInView(w, word, @"OPEN TASK ENTRY")) {
                ucLastHomeTap = now; ucAutoOpenTries++; ucLastProgress = now;
                if (needResume) { ucRotPaused = NO; UCLog(@"ROT RESUME after re-entering task page"); }
                return YES;
            }
        }
        // ② 在「我的」页时用关键词正则做通用入口发现（真实文案未知也能命中）
        if (onMine && ucTapTaskEntryInView(w, @"OPEN TASK ENTRY (pattern)")) {
            ucLastHomeTap = now; ucAutoOpenTries++; ucLastProgress = now;
            return YES;
        }
        // ③ 不在「我的」页 → 精确点底部「我的」tab，冷却拉长到 25 秒防 toggle
        if (!onMine && now - ucLastMineTap > 25.0 &&
            ucTapTextInViewMode(w, @"我的", @"OPEN MINE TAB", 0)) {
            ucLastMineTap = now; ucLastProgress = now;
            UCLog(@"AUTO OPEN: tapped 我的 tab, waiting for 我的 page");
            return YES;
        }
    }
    // ④ 控件树里连「我的」都扫不到 → 坐标兜底点底部最右 tab（30 秒冷却）
    if (!onMine && now - ucLastMineTap > 30.0) {
        UIWindow *win = [UIApplication sharedApplication].keyWindow;
        if (win) {
            CGFloat bottom = win.safeAreaInsets.bottom;
            CGPoint p = CGPointMake(win.bounds.size.width * 0.90,
                                    win.bounds.size.height - bottom - 25.0);
            ucSyntheticTapAtWindowPoint(p, @"MINE TAB FALLBACK");
            ucLastMineTap = now;
        }
    }
    // v4.6 根因修复：彻底删掉「用写死种子 URL loadRequest」的兜底。
    // 证据（v4.4/v4.5 日志）：09:59:05 `AUTO OPEN farm page (visible main webview fallback)`
    // 把 kUCFarmSeed 硬塞进 loadRequest，绕过 UC 自己的页面栈/URL 签名机制；
    // 该种子只有固定的 ds/dn/fr/pf/bi，缺当次会话的 ut/sign_wg/kps_wg/pc/mt，
    // 服务端据 1.har 判 hasAuthorized=false → H5 弹「同意并登录/绑定淘宝」。
    // 用户实测：手动从链接/首页图标进任务页不会弹这个框 → 差异就在进入方式与 URL，不在页面。
    // 因此找不到首页图标时宁可等待重试（下次 pump 再点），绝不制造一次错误的导航。
    // v4.7：原生控件树找不到标签属正常（首页是 H5），入口点击由 JS homeEntry() 负责，日志不再误报"等待"。
    if ((int)now % 10 < 2) UCLog(@"AUTO OPEN: no task entry label (see NATIVE TEXTS)");
    return NO;
}
// 由 pump（每2秒）调用。busy 锁防止异步回调交错污染状态。
static void ucRotationTick(void) {
    if (!ucafEnabled || ucRotStopped) return;
    if (ucRotPaused) { ucAutoOpenTaskPage(); return; }  // v3.5：掉回首页时仍允许自动重新进任务页
    // 回调丢失兜底：busy 超过 10 秒强制解锁，避免轮转永久卡死
    NSTimeInterval bnow = [NSDate date].timeIntervalSince1970;
    if (ucRotBusy && bnow - ucRotBusySince > 10.0) {
        ucRotBusy = NO;
        UCLog(@"ROT busy timeout, force unlock");
    }
    if (ucRotBusy) return;
    ucLearnTaskURLs();
    NSInteger where = -1;
    WKWebView *wv = ucTaskWebView(&where);
    if (!wv || where < 0) { ucAutoOpenTaskPage(); return; }   // v3.5：不在可见任务页 → 自动点首页入口进去
    ucAutoOpenTries = 0;                                      // 已真正进任务页，重置，掉回首页还能自动再进
    ucRotBusy = YES;
    ucRotBusySince = [NSDate date].timeIntervalSince1970;
    [wv evaluateJavaScript:@"[window.__ucafRound||0,window.__ucafPhase||'',window.__ucafNoMore||0]" completionHandler:^(id r, NSError *e) {
        ucRotBusy = NO;
        if (![r isKindOfClass:[NSArray class]] || [r count] < 3) return;
        NSInteger round = [r[0] integerValue];
        NSString *phase = r[1];
        BOOL noMore = [r[2] boolValue];
        NSTimeInterval now = [NSDate date].timeIntervalSince1970;
        if (ucLastRound < 0) { ucLastRound = round; ucLastProgress = now; return; }  // 首读建基线
        if (round > ucLastRound || [phase isEqualToString:@"watching"]) {
            ucLastRound = round; ucLastProgress = now; ucHadProgress = YES; ucNavFails = 0;
            return;
        }
        // 无进展：优先「完成信号」（页面明确说没有更多任务），其次超时（覆盖浏览时长任务）
        BOOL bySignal = noMore;
        BOOL byTimeout = (now - ucLastProgress > kUCIdleSwitch);
        if (!bySignal && !byTimeout) return;
        BOOL wasEmpty = !ucHadProgress || bySignal;
        if (where == 0) ucFarmEmpty = wasEmpty; else ucYuanbaoEmpty = wasEmpty;
        UCLog([NSString stringWithFormat:@"ROT task done: %@ empty=%d signal=%d (farm=%d yuanbao=%d)",
               where == 0 ? @"FARM" : @"YUANBAO", wasEmpty, bySignal, ucFarmEmpty, ucYuanbaoEmpty]);
        if (ucFarmEmpty && ucYuanbaoEmpty) {
            // v3.5：用户要求「循环重复」，两页做完不停止，清空标记重新开始一轮
            UCLog(@"=== ROT ALL TASKS DONE, restart cycle ===");
            ucFarmEmpty = NO; ucYuanbaoEmpty = NO; ucNavFails = 0; ucLastProgress = now;
            return;
        }
        // v4.1：默认不自动跳元宝页——元宝页用简化 URL 外部唤起会反复弹「用户协议」框，
        // 且是另一套 sign_wg/kps_wg 鉴权。先专注把农场页任务跑通（用户可手动切元宝页，插件照样处理广告）。
        ucRotPaused = YES;
        UCLog(@"ROT PAUSE: stay on current page (no auto nav to yuanbao in v4.1)");
        return;
    }];
}

#pragma mark - 构造函数

__attribute__((constructor)) static void UCAutoFarmInit(void) {
    allWebViews = [NSHashTable weakObjectsHashTable];
    fastPlayers = [NSMutableSet set];
    ucLastNat = [NSMutableDictionary dictionary];
    UCResetLog();
    // v2.6/v2.7：冷启动强制自动运行，悬浮钮只控制“本次进程”的停止/开始。
    // 旧版本把关闭状态写进 NSUserDefaults，导致重装后仍显示 enabled=0、完全不做事。
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud removeObjectForKey:@"ucaf_enabled"];
    [ud synchronize];
    ucafEnabled = YES;
    UCLog(@"=== UCAutoFarm v6.3 (ad observe window before skip) loaded | enabled=1 ===");

    // 模块1+2：goodbyeads 移植（秒过 + 广告域名拦截）
    installAVPlayerHook();
    installNSURLHook();
    // v4.4：禁止跳转外部 APP（受悬浮开关控制）
    installOpenURLHook();

    // 模块3：WKWebView hook + JS 状态机
    Class wk = [WKWebView class];
    Method m1 = class_getInstanceMethod(wk, @selector(initWithFrame:configuration:));
    if (m1) {
        origInitFrameConfig = method_getImplementation(m1);
        method_setImplementation(m1, imp_implementationWithBlock(^id(id self, CGRect frame, id config) {
            injectScriptIntoConfig(config);
            id obj = ((id (*)(id, SEL, CGRect, id))origInitFrameConfig)(self, @selector(initWithFrame:configuration:), frame, config);
            attachWebView(obj); return obj;
        }));
        UCLog(@"swizzled initWithFrame:configuration:");
    }
    Method m2 = class_getInstanceMethod(wk, @selector(initWithConfiguration:));
    if (m2) {
        origInitConfig = method_getImplementation(m2);
        method_setImplementation(m2, imp_implementationWithBlock(^id(id self, id config) {
            injectScriptIntoConfig(config);
            id obj = ((id (*)(id, SEL, id))origInitConfig)(self, @selector(initWithConfiguration:), config);
            attachWebView(obj); return obj;
        }));
        UCLog(@"swizzled initWithConfiguration:");
    }
    startTimer();

    // v2.1：原生扫描 + 悬浮开关也改 static NSTimer（GCD 局部 source 被 ARC 释放→不触发）
    static NSTimer *ntimer = nil, *ftimer = nil;
    if (!ntimer) {
        ntimer = [NSTimer timerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *tm){
            if (ucafEnabled) ucNativeTimerTick();
        }];
        [[NSRunLoop mainRunLoop] addTimer:ntimer forMode:NSRunLoopCommonModes];
    }
    if (!ftimer) {
        ftimer = [NSTimer timerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *tm){
            ucEnsureFloatWindow();
        }];
        [[NSRunLoop mainRunLoop] addTimer:ftimer forMode:NSRunLoopCommonModes];
    }

    // 兜底：UI 生命周期事件一到就立刻再试一次（scene 就绪信号）
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
        object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n){
            ucEnsureFloatWindow();
        }];

    UCLog(@"=== hooks installed (v2.1 NSTimer), open UC farm page now ===");
}
