// QKAutoFarm - 夸克芭芭农场 直调插件（iOS 14.4 / TrollStore 注入）
// 原理：Hook WKWebView 注入 JS -> 在 H5 上下文内用 window.ucapi 拿 ut / 签名(spam.sign)
//       直接调用 farm-server.quark.cn 的接口：
//       1) /home 读状态  2) /watering 直接把当天施肥次数用完（免签）
//       3) /task/querySignIn + /task/triggerSignIn 签到
//       4) /task/queryTaskList -> 对未完成任务直接 triggerTask(type=complete) -> 再 triggerTask(type=award) 领肥料
//       5) /task/drawCustomTaskAward(TOMORROW_GIFT) 领肥料
// 日志：<App沙盒>/Documents/qk_autofarm.log（也可用 爱思/理应用 的 App 文件查看）
// v1.0  2026-12-19 首版

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import <objc/runtime.h>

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
    if (f) { fwrite([line UTF8String], 1, [line lengthOfBytesUsingEncoding:NSUTF8StringEncoding], f); fclose(f); }
    NSLog(@"[QKAutoFarm] %@", msg);
}

static NSHashTable *qkWebViews = nil;
static IMP qkOrigInitFrameConfig = NULL;
static IMP qkOrigInitConfig = NULL;
static NSString *qkLastDump = @"";

static NSString *QKInjectJS(void) {
    static NSString *js = nil; static dispatch_once_t once;
    dispatch_once(&once, ^{
        js = [@"" stringByAppendingString:
    @"(function(){\n"
    @"if(window.__qkafInstalled){return;}window.__qkafInstalled=1;\n"
    @"window.__qkafLog=[];\n"
    @"function P(s){try{window.__qkafLog.push(String(s));if(window.__qkafLog.length>300){window.__qkafLog.shift();}}catch(e){}}\n"
    @"var APP='quark_baba_farm_task';\n"
    @"var HOST='https://farm-server.quark.cn';\n"
    @"var SALT='sy5th908xb9bmgiz2ssy0cykzezkq1jf';\n"
    @"var A={busy:0,phase:'boot',tick:0,left:-1,happy:-1,cost:-1,waterOk:0,waterFail:0,signOk:0,signFail:0,claimOk:0,claimFail:0,compOk:0,compFail:0,last:0,todo:[],claim:[],tCur:0,cCur:0};\n"
    @"window.__qkafA=A;\n"
    @"function isFarm(){try{var h=location.href||'';if(h.indexOf('b.quark.cn')>=0&&(h.indexOf('ucfarm')>=0||h.indexOf('farm')>=0)){return true;}if(h.indexOf('farm-server.quark.cn')>=0){return true;}return false;}catch(e){return false;}}\n"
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
    @"var _ut='';\n"
    @"function getUt(){if(_ut){return Promise.resolve(_ut);}return inv('biz.ucparams',{params:'ut',isHttps:false}).then(function(r){var o=norm(r);var u=(o&&o.ut)||'';try{u=decodeURIComponent(u);}catch(e){}_ut=u;if(!A.utLogged){A.utLogged=1;P('UT len='+u.length+' head='+String(u).slice(0,8)+' keys='+(o&&typeof o==='object'?Object.keys(o).join(','):typeof o)+' rawHead='+String(r&&r.ut?r.ut:r).slice(0,40));}return u;}).catch(function(e){P('UT_ERR '+String(e).slice(0,80));return '';});}\n"
    @"function sign(text){return inv('spam.sign',{text:text,salt:SALT}).then(function(r){var o=norm(r);var s=(o&&o.output_text)||'';if(!A.sigLogged){A.sigLogged=1;P('SIGN1 textLen='+text.length+' outLen='+s.length+' outHead='+String(s).slice(0,10)+' keys='+(o&&typeof o==='object'?Object.keys(o).join(','):typeof o)+' rawHead='+String(typeof r==='string'?r:JSON.stringify(r)).slice(0,120));}if(s){A.signOk++;}else{A.signFail++;}return s;}).catch(function(e){P('SIGN_ERR '+String(e).slice(0,80));return '';});}\n"
    @"function qs(extra){var arr=['__t='+Date.now(),'appId='+APP,'kps='+encodeURIComponent(getKps()),'requestId='+uuid()];\n"
    @"try{var q=new URLSearchParams(srch());var ks=['uc_param_str','ds','dn','fr','pf','bi','ve','ss','bt','bm','ni','la','up','ut','og','pi','nt','nw','pr','mt','pc','sv','ch'];\n"
    @"for(var i=0;i<ks.length;i++){var v=q.get(ks[i]);if(v){arr.push(ks[i]+'='+encodeURIComponent(v));}}}catch(e){}\n"
    @"if(extra){for(var k in extra){if(Object.prototype.hasOwnProperty.call(extra,k)&&extra[k]!==undefined&&extra[k]!==null){arr.push(k+'='+encodeURIComponent(extra[k]));}}}\n"
    @"return arr.join('&');}\n"
    @"function req(method,path,body,extra){var opt={method:method,credentials:'include',headers:{'Content-Type':'application/json','Accept':'*/*'}};if(body!==null&&typeof body!=='undefined'){opt.body=JSON.stringify(body);}\n"
    @"var url=HOST+path+'?'+qs(extra);\n"
    @"return fetch(url,opt).then(function(r){return r.text().then(function(t){var j=null;try{j=JSON.parse(t);}catch(e){}return {status:r.status,json:j,raw:t};});}).catch(function(e){return {status:0,json:null,raw:String(e)};});}\n"
    @"function short(r){if(!r){return 'null';}var j=r.json;if(j){return 'st='+r.status+' ok='+j.success+' code='+(j.code||'')+' msg='+((j.msg||'')+'').slice(0,60);}return 'st='+r.status+' '+String(r.raw||'').slice(0,100);}\n"
    @"function setClaimable(t){for(var i=0;i<A.claim.length;i++){if(A.claim[i].id===t.id){return;}}A.claim.push(t);}\n"
    @"function startWater(){if(A.left<0){A.left=0;}A.phase='water';A.last=0;P('WATER start left='+A.left+' happy='+A.happy+' cost='+A.cost);}\n"
    @"function nextPhase(np){A.phase=np;A.last=0;P('PHASE -> '+np);}\n"
    @"function doBoot(){\n"
    @"if(!isFarm()){return;}\n"
    @"var k=getKps();\n"
    @"if(k){if(!A.kpsLogged){A.kpsLogged=1;P('KPS ok len='+k.length+' src='+(A.kpsSrc||'?')+' url='+String(location.href).slice(0,220));}nextPhase('home');return;}\n"
    @"if(!A.diagDone){A.diagDone=1;P('DIAG ucapi='+(typeof window.ucapi)+' invoke='+(window.ucapi?typeof window.ucapi.invoke:'-')+' rs='+((typeof document!=='undefined'&&document.readyState)?document.readyState:'-')+' search='+String(srch()).slice(0,180)+' appState='+((window.appState&&window.appState.global_state)?'yes':'no')+' title='+String((typeof document!=='undefined'&&document.title)||'').slice(0,30));}\n"
    @"if(_uiPending){return;}\n"
    @"fetchUserInfo().then(function(o){if(o&&o.kps_wg){_kps=o.kps_wg;A.kpsSrc='account.getUserInfo';P('KPS from account.getUserInfo len='+_kps.length+' loginStatus='+(o.loginStatus===undefined?'?':o.loginStatus)+' hasUtdId='+(o.utdId?1:0));}else if(A.tick%6===0){P('BOOT wait kps (getUserInfo null)');}});\n"
    @"}\n"
    @"function doHome(){A.busy=1;\n"
    @"req('GET','/home',null,{entry:'navi'}).then(function(r){A.busy=0;var j=r.json;if(j&&j.data&&j.data.gameInfo){var acc=j.data.gameInfo.accountInfo||{};A.left=(typeof acc.wateringLeftTimes==='number')?acc.wateringLeftTimes:-1;A.happy=(typeof acc.happyPoint==='number')?acc.happyPoint:-1;A.cost=(typeof acc.wateringCost==='number')?acc.wateringCost:-1;P('HOME '+short(r)+' left='+A.left+' happy='+A.happy+' cost='+A.cost);startWater();}\n"
    @"else{P('HOME FAIL '+short(r));nextPhase('signin');}});}\n"
    @"function doWater(){if(Date.now()-A.last<1400+Math.random()*1200){return;}\n"
    @"if(A.left<=0){P('WATER DONE left=0 ok='+A.waterOk);nextPhase('signin');return;}\n"
    @"if(A.happy>=0&&A.cost>0&&A.happy<A.cost){P('WATER DONE no fert happy='+A.happy+' cost='+A.cost+' ok='+A.waterOk);nextPhase('signin');return;}\n"
    @"if(A.waterOk>=220){P('WATER DONE cap 220');nextPhase('signin');return;}\n"
    @"A.busy=1;A.last=Date.now();\n"
    @"req('POST','/watering',{appId:APP,kps:getKps(),requestId:uuid(),waterTimes:1},null).then(function(r){A.busy=0;var j=r.json;\n"
    @"if(j&&j.success){A.waterOk++;A.left--;if(A.cost>0){A.happy-=A.cost;}P('WATER ok #'+A.waterOk+' left='+A.left+' happy='+A.happy);}\n"
    @"else{A.waterFail++;P('WATER FAIL '+short(r)+' waterOk='+A.waterOk);nextPhase('signin');}});}\n"
    @"function doSignin(){A.busy=1;\n"
    @"req('GET','/task/querySignIn',null,null).then(function(r){A.busy=0;var j=r.json;var d=j&&j.data;\n"
    @"if(d&&d.todayCompleted){P('SIGNIN already todayCompleted total='+d.totalCompletedDay);nextPhase('tasklist');return;}\n"
    @"P('SIGNIN query '+short(r));\n"
    @"getUt().then(function(ut){var rid=uuid();var txt=getKps()+ut+APP+rid;\n"
    @"sign(txt).then(function(sg){if(!sg){P('SIGNIN no sign (skip)');nextPhase('tasklist');return;}\n"
    @"req('POST','/task/triggerSignIn',{appId:APP,kps:getKps(),requestId:rid,sign:sg},null).then(function(r2){P('SIGNIN trigger '+short(r2)+' '+(r2.json&&r2.json.data&&r2.json.data.prizes?JSON.stringify(r2.json.data.prizes).slice(0,160):''));nextPhase('tasklist');});});});});}\n"
    @"function doTasklist(){A.busy=1;\n"
    @"req('GET','/task/queryTaskList',null,null).then(function(r){A.busy=0;var j=r.json;var vs=(j&&j.data&&j.data.values)||[];\n"
    @"if(!vs.length){P('TASKS empty '+short(r));nextPhase('done');return;}\n"
    @"var todo=[],claim=[];var st={};\n"
    @"for(var i=0;i<vs.length;i++){var t=vs[i];var s=String(t.state);st[s]=(st[s]||0)+1;\n"
    @"if(t.state===1){claim.push(t);}\n"
    @"else if(t.state===0){todo.push(t);}}\n"
    @"var ss=[];for(var k in st){ss.push(k+':'+st[k]);}\n"
    @"P('TASKS n='+vs.length+' states='+ss.join(',')+' todo='+todo.length+' claim='+claim.length);\n"
    @"for(var q=0;q<todo.length&&q<40;q++){P('T0['+q+'] id='+todo[q].id+' ev='+todo[q].event+' '+String(todo[q].name||'').slice(0,18)+' p='+todo[q].progress+'/'+todo[q].target);}\n"
    @"for(var q2=0;q2<claim.length;q2++){setClaimable(claim[q2]);}\n"
    @"A.todo=todo;A.tCur=0;A.cCur=0;nextPhase('complete');});}\n"
    @"function doComplete(){if(A.tCur>=A.todo.length){P('COMPLETE finished ok='+A.compOk+' fail='+A.compFail);nextPhase('award');return;}\n"
    @"if(Date.now()-A.last<2200+Math.random()*1800){return;}\n"
    @"var t=A.todo[A.tCur];A.tCur++;A.last=Date.now();A.busy=1;\n"
    @"getUt().then(function(ut){var rid=uuid();var txt=getKps()+ut+APP+t.id+'complete'+rid;\n"
    @"sign(txt).then(function(sg){if(!sg){A.compFail++;A.busy=0;P('COMPLETE id='+t.id+' no sign');return;}\n"
    @"req('POST','/task/triggerTask',{appId:APP,kps:getKps(),requestId:rid,taskId:t.id,type:'complete',sign:sg,useUtCompleteTask:!!t.useUtCompleteTask,publishId:t.publishId},null).then(function(r){A.busy=0;var j=r.json;\n"
    @"if(j&&j.success){A.compOk++;P('COMPLETE ok id='+t.id+' '+String(t.name||'').slice(0,16)+' '+short(r)+' state='+(j.data&&j.data.curTask?j.data.curTask.state:'?'));setClaimable(t);}\n"
    @"else{A.compFail++;P('COMPLETE fail id='+t.id+' '+String(t.name||'').slice(0,16)+' '+short(r));}});});});}\n"
    @"function doAward(){if(A.cCur>=A.claim.length){P('AWARD finished ok='+A.claimOk+' fail='+A.claimFail);nextPhase('drawgift');return;}\n"
    @"if(Date.now()-A.last<1800+Math.random()*1500){return;}\n"
    @"var t=A.claim[A.cCur];A.cCur++;A.last=Date.now();A.busy=1;\n"
    @"getUt().then(function(ut){var rid=uuid();var txt=getKps()+ut+APP+t.id+'award'+rid;\n"
    @"sign(txt).then(function(sg){if(!sg){A.claimFail++;A.busy=0;P('AWARD id='+t.id+' no sign');return;}\n"
    @"req('POST','/task/triggerTask',{appId:APP,kps:getKps(),requestId:rid,taskId:t.id,type:'award',sign:sg,useUtCompleteTask:!!t.useUtCompleteTask,publishId:t.publishId},null).then(function(r){A.busy=0;var j=r.json;\n"
    @"if(j&&j.success){A.claimOk++;var pz='';try{pz=JSON.stringify((j.data&&j.data.prizes)||[]).slice(0,160);}catch(e){}P('AWARD ok id='+t.id+' '+String(t.name||'').slice(0,16)+' '+short(r)+' prizes='+pz);}\n"
    @"else{A.claimFail++;P('AWARD fail id='+t.id+' '+String(t.name||'').slice(0,16)+' '+short(r));}});});});}\n"
    @"function doDrawGift(){A.busy=1;var tt='TOMORROW_GIFT';var rid=uuid();\n"
    @"getUt().then(function(ut){var txt=getKps()+ut+APP+rid+tt;sign(txt).then(function(sg){if(!sg){A.busy=0;nextPhase('done');return;}\n"
    @"req('POST','/task/drawCustomTaskAward',{appId:APP,kps:getKps(),requestId:rid,taskType:tt,sign:sg},null).then(function(r){A.busy=0;P('DRAWGIFT '+short(r)+' '+(r.json&&r.json.data?JSON.stringify(r.json.data).slice(0,120):''));nextPhase('done');});});});}\n"
    @"function doDone(){P('ALL DONE waterOk='+A.waterOk+' compOk='+A.compOk+' claimOk='+A.claimOk);A.busy=1;}\n"
    @"window.__qkafTick=function(){try{A.tick++;if(window.__qkafEnabled===0){return;}if(!isFarm()){return;}if(A.busy){return;}\n"
    @"switch(A.phase){\n"
    @"case 'boot':doBoot();break;\n"
    @"case 'home':doHome();break;\n"
    @"case 'water':doWater();break;\n"
    @"case 'signin':doSignin();break;\n"
    @"case 'tasklist':doTasklist();break;\n"
    @"case 'complete':doComplete();break;\n"
    @"case 'award':doAward();break;\n"
    @"case 'drawgift':doDrawGift();break;\n"
    @"default:break;}\n"
    @"}catch(e){P('tickErr '+String(e).slice(0,120));}};\n"
    @"window.__qkafDump=function(){try{return 'QK phase='+A.phase+' busy='+A.busy+' tick='+A.tick+' left='+A.left+' wOk='+A.waterOk+' comp='+A.compOk+'/'+A.compFail+' claim='+A.claimOk+'/'+A.claimFail+' sign='+A.signOk+'/'+A.signFail+' kps='+(getKps()?'1':'0')+' url='+String(location.href).slice(0,90);}catch(e){return '';}};\n"
    @"P('QKAutoFarm JS installed');\n"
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
                if (![inst isEqualToString:@"1"]) {
                    [wv evaluateJavaScript:QKInjectJS() completionHandler:^(id r2, NSError *e2) {
                        if (e2) QKLog([NSString stringWithFormat:@"inject err %@", e2.localizedDescription]);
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
                [wv evaluateJavaScript:@"try{window.__qkafDump?window.__qkafDump():''}catch(e){return ''}"
                     completionHandler:^(id dres, NSError *de) {
                    if ([dres isKindOfClass:[NSString class]] && [(NSString *)dres length] > 0 && ![dres isEqualToString:qkLastDump]) {
                        qkLastDump = [dres copy];
                        QKLog([NSString stringWithFormat:@"DUMP %@", dres]);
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
    QKLog(@"=== QKAutoFarm v1.2 loaded ===");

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
        timer = [NSTimer timerWithTimeInterval:1.5 repeats:YES block:^(NSTimer *tm) {
            QKPump();
        }];
        [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
    }
    static NSTimer *scanTimer = nil;
    if (!scanTimer) {
        scanTimer = [NSTimer timerWithTimeInterval:3.0 repeats:YES block:^(NSTimer *tm) {
            QKScanForWebViews();
        }];
        [[NSRunLoop mainRunLoop] addTimer:scanTimer forMode:NSRunLoopCommonModes];
    }
    QKLog(@"=== hooks installed (WKWebView swizzle + 1.5s pump) ===");
}
