/*
 * TBWoolGuard - 保守羊毛任务引擎 (JS 侧)
 * 针对 TB 分层黑号措施（L1 收益降权 / L2 场景级黑 / L3 账号级功能限制）的保号策略
 *
 * 硬原则：
 *   1. 只读响应观察，绝不改写请求参数/URL/Header/签名/设备指纹
 *   2. 只点击页面已呈现、可见、未禁用的安全任务按钮，单轮最多 1 次
 *   3. 命中 L1/L2/L3 任意信号立即停摆并分层冷却，绝不补刷试探
 *   4. 排除福气抢兑 / CZJ 话费券 / 支付 / 借贷 / 拉人助力 / 抽奖等高对抗场景
 *   5. 不扫整段响应正文做风控误判，只解析 ret/errorCode/errorMsg/status + 业务字段
 */
(function () {
  if (window.__tbwtInstalled) return;
  window.__tbwtInstalled = 1;

  var CFG = {
    enabled: 0,       // 总开关，默认关
    sign: 1,          // 每日签到（最低风险）
    browse: 0,        // 浏览/逛逛（默认关）
    feed: 1,          // 农场收/领饲料（低风险，但 L1 降权立即停）
    reward: 0,        // 普通可领奖励（默认关，不含福气/抢兑）
    interval: 35,     // 最小操作间隔（秒）
    dailyCap: 30,     // 每日操作上限
    typeCap: 8        // 单类任务每日上限
  };

  var STATS = {
    date: '', attempt: 0, success: 0, fail: 0, skip: 0, risk: 0,
    l1: 0, l2: 0, l3: 0, feedToday: 0, feedTotal: 0, byType: {},
    zeroGain: 0, l2Explicit: 0
  };
  var L3_SIGNALS = ['SESSION_EXPIRED', 'SESSION_EXOIRED', 'TOKEN_ILLEGAL', 'FAIL_SYS_TOKEN',
    'FAIL_SYS_USER_VALIDATE', 'USER_VALIDATE', 'RGV587', 'RV587', 'ILLEGAL_ACCESS',
    'BLOCK', 'punish', 'captcha', '验证码', '功能限制', '账号异常', '登录已过期',
    '请重新登录', '黑名单', '身份校验', '访问被拒绝', '账号受限'];
  var L2_SIGNALS = ['PLATFORM_FILTER_NOT_HIT', 'INVISIBLE', 'rule_not_match',
    'InsecureAttemptFound', '操作频繁', '太热情', '系统开小差', 'USER_OPERATE_LIMIT',
    'LIMIT_EXCEEDED', '今日已达上限', 'rate limit', '限流', '暂不支持',
    '不符合参与条件', '活动已结束', '无权限', 'RISK_CONTROL', 'SECURITY_CHECK'];
  var L1_SIGNALS = ['0.01', '无奖励', '奖励为空', 'REWARD_EMPTY', '未获得饲料',
    '进度异常', '收益衰减'];
  var OK_MARK = ['SUCCESS', '"success":true', '"code":"OK"', '"code":0', '"status":0', '"status":"SUCCESS"'];
  var FEED_KEY = /(?:feed|fertilizer|manure|foodNum|foodStock|feedNum|饲料|肥料)["'\s:=]+(\d{1,6})/gi;
  var PUNISH_DIALOG = /(功能限制|账号异常|访问受限|该账号暂不可参与|当前账号不支持|请完成安全验证)/;

  var COOL_UNTIL = 0;
  var COOL_REASON = '';
  var COOL_LEVEL = 0;
  var PUNISH_LOCK = 0;   // L3 后需用户手动解除，不自动恢复
  var SCENE_BAN = {};    // sceneKey -> 到期秒
  var SERVER_QUOTA = -1; // 服务端下发今日剩余额度（canDoTaskTimesLimit / rightsTimesLimit）
  var WATCHDOG_STOP = 0; // 诊断标记（长时间无有效响应），不再阻断 tick/ACT，自动恢复
  var lastSkipSig = '';
  var lastSkipAt = 0;
  var lastScanSig = '';
  var lastScanAt = 0;
  var STATE_RESTORED = 0; /* v1.5：原生已写回跨 WebView 状态，CFG 下发不再强行拉近 lastAct */
  var NO_RESP_STREAK = 0; /* v1.6：连续点击无确认响应计数，达 3 次当日停，防无效重试 */
  var AUTO_STOP_TODAY = 0;/* v1.6：当日自动任务熔断（连续无响应 / 风控），原生据此停止自动导航 */
  var lastIdleAt = Date.now(); /* v1.6：低频心跳，便于定位「停在哪个页面、为何不动」 */
  var pageIdleStreak = 0;      /* v1.7：连续 tick 无候选计数，判定当前页任务已完成 */
  var autoPageDone = 0;        /* v1.7：当前页确认完成，原生据此切下一页（事件驱动，不按固定时间） */
  var autoPageUrl = '';
  var LOG = [];
  var lastAct = 0;
  var lastActText = '';
  var lastRespAt = 0;
  var booted = Date.now();
  var lastDomCheck = 0;
  var seenToday = {};
  var pendingClick = null;

  function now() { return Date.now(); }
  function sec() { return Math.floor(now() / 1000); }
  function today() {
    var d = new Date();
    return d.getFullYear() + '-' + ('0' + (d.getMonth() + 1)).slice(-2) + '-' + ('0' + d.getDate()).slice(-2);
  }
  function log(msg) {
    LOG.push(msg);
    if (LOG.length > 300) LOG.splice(0, LOG.length - 300);
  }
  function sceneKey() {
    var h = String(location.host || '');
    var p = String(location.pathname || '').split('/').filter(Boolean);
    return h + '/' + (p[0] || '');
  }
  function ensureDay() {
    var t = today();
    if (STATS.date !== t) {
      STATS.date = t;
      STATS.attempt = 0; STATS.success = 0; STATS.fail = 0;
      STATS.skip = 0; STATS.risk = 0; STATS.l1 = 0; STATS.l2 = 0; STATS.l3 = 0;
      STATS.feedToday = 0; STATS.byType = {};
      STATS.zeroGain = 0; STATS.l2Explicit = 0;
      SERVER_QUOTA = -1; WATCHDOG_STOP = 0;
      NO_RESP_STREAK = 0; AUTO_STOP_TODAY = 0;
      pageIdleStreak = 0; autoPageDone = 0; autoPageUrl = '';
      seenToday = {};
      /* L3 处罚锁与场景黑名单跨日保留，不因换日自动解锁 */
      if (COOL_UNTIL < now() && !PUNISH_LOCK) { COOL_REASON = ''; COOL_LEVEL = 0; }
      log('DAY reset ' + t);
    }
  }
  function rand(a, b) { return a + Math.floor(Math.random() * (b - a + 1)); }
  function typeCount(t) { return STATS.byType[t] || 0; }
  /* 服务端下发额度优先于本地上限，绝不超量试探 */
  function capNow() {
    return SERVER_QUOTA >= 0 ? Math.min(CFG.dailyCap, SERVER_QUOTA) : CFG.dailyCap;
  }
  function parseQuota(text) {
    var m = String(text || '').match(/(?:canDoTaskTimesLimit|rightsTimesLimit)\s*["'=:\s]+\s*(\d{1,4})/i);
    if (!m) return;
    var q = parseInt(m[1], 10);
    if (isNaN(q)) return;
    SERVER_QUOTA = SERVER_QUOTA < 0 ? q : Math.min(SERVER_QUOTA, q);
    log('SERVER_QUOTA=' + SERVER_QUOTA + ' cap=' + capNow());
    if (q === 0) onRisk(2, 'SERVER_QUOTA_ZERO', true, true);
  }

  function onRisk(level, reason, explicit, dayLong) {
    var dur = level === 3 || dayLong ? 24 * 3600 * 1000 : level === 2 ? 30 * 60 * 1000 : 0;
    var sk = sceneKey();
    STATS.risk++;
    if (level === 3) { STATS.l3++; PUNISH_LOCK = 1; }
    else if (level === 2) {
      STATS.l2++;
      if (explicit) STATS.l2Explicit++;
      SCENE_BAN[sk] = sec() + 7 * 24 * 3600;
      /* 同日 L2 命中>=2 次（或显式风控）升级为整天冷却，避免反复试探 */
      if (STATS.l2 >= 2 || STATS.l2Explicit >= 1) { dur = 24 * 3600 * 1000; dayLong = true; }
    } else STATS.l1++;
    if (level >= 2) {
      COOL_UNTIL = now() + dur;
      COOL_REASON = reason;
      COOL_LEVEL = level;
    }
    LOG.push('TBWG_RISK|L' + level + '|' + reason + '|' + sk);
    log('RISK L' + level + (explicit ? '(explicit)' : '(implicit)') + ' ' + reason +
        (level === 1 ? ' scene-ban 7d: ' + sk : ' cooldown ' + (dur / 60000) + 'min'));
    pendingClick = null;
  }

  function pickField(o, keys) {
    if (!o || typeof o !== 'object') return '';
    for (var i = 0; i < keys.length; i++) {
      var v = o[keys[i]];
      if (v !== undefined && v !== null) return String(v);
    }
    return '';
  }
  function scanSignals(s, level) {
    var arr = level === 3 ? L3_SIGNALS : level === 2 ? L2_SIGNALS : L1_SIGNALS;
    for (var i = 0; i < arr.length; i++) {
      if (s.toLowerCase().indexOf(arr[i].toLowerCase()) >= 0) return arr[i];
    }
    return '';
  }

  function observe(text, url) {
    if (!text || text.length > 200000) return;
    lastRespAt = now();
    if (WATCHDOG_STOP) { WATCHDOG_STOP = 0; log('WATCHDOG cleared: resp resumed'); }
    parseQuota(text);
    var obj = null;
    try { obj = JSON.parse(text); } catch (e) {}
    /* 只判定状态/业务字段，不把任务标题等静态文案当风控 */
    var sig = obj ? [pickField(obj, ['ret', 'errorCode', 'errorMsg', 'msg', 'code', 'status', 'resultStatus'])]
                  : [text.slice(0, 600)];
    var joined = sig.join(' ');
    var hit3 = scanSignals(joined, 3);
    var hit2 = scanSignals(joined, 2);
    if (hit3 || hit2) {
      onRisk(hit3 ? 3 : 2, hit3 || hit2, true, false);
      return;
    }

    /* 空任务列表 = 场景级黑（L2），不做空轮询探测。
       仅对原有任务型白名单生效；vip 签到页走权益/签到接口，空列表不等于场景黑，避免误封 7 天。 */
    if (obj && typeof obj === 'object') {
      var data = obj.data && typeof obj.data === 'object' ? obj.data : obj;
      var lists = ['taskList', 'taskInfoList', 'forestTasksNew', 'farmTaskList', 'antOceanTaskVOList'];
      for (var i = 0; i < lists.length; i++) {
        var arr = data[lists[i]];
        if (Array.isArray(arr) && arr.length === 0 && PAGE_ALLOW_CORE.test(String(url || location.href))) {
          onRisk(2, 'EMPTY_TASK_LIST');
          return;
        }
      }
    }
    /* L1 收益降权：仅在明确包含进度/饲料/奖励上下文时判 0.01 或空奖励 */
    if (/progress|进度|施肥|fertilizer|feed|饲料|reward|奖励/i.test(text)) {
      var l1 = scanSignals(text.slice(0, 4000), 1);
      if (l1) { onRisk(1, l1); return; }
    }
    var ok = false;
    for (var k = 0; k < OK_MARK.length; k++) {
      if (text.indexOf(OK_MARK[k]) >= 0) { ok = true; break; }
    }
    if (!ok) return;
    var gained = 0;
    FEED_KEY.lastIndex = 0;
    var m;
    while ((m = FEED_KEY.exec(text)) !== null) {
      var v = parseInt(m[1], 10);
      if (v > 0 && v <= 100000) gained += v;
    }
    var hadClick = !!pendingClick;
    if (hadClick) {
      STATS.success++;
      NO_RESP_STREAK = 0;
      pendingClick = null;
      log('RESP OK ' + String(url || '').slice(0, 80) + ' feed+=' + gained);
    }
    if (gained > 0) {
      STATS.zeroGain = 0;
      STATS.feedToday += gained;
      STATS.feedTotal += gained;
      log('FEED +' + gained + ' today=' + STATS.feedToday);
    } else if (hadClick && /feed|fertilizer|reward|饲料|施肥|奖励/i.test(String(url || ''))) {
      /* 连续 2 次点击后饲料增量恒为 0 = L1 影子降权，停场景不补刷 */
      STATS.zeroGain++;
      if (STATS.zeroGain >= 2) { onRisk(1, 'ZERO_GAIN_STREAK', false, false); return; }
    }
  }

  /* 只读 hook：绝不修改请求参数、URL、Header 或响应 */
  function hookFetch() {
    if (!window.fetch || window.__tbwtFetchHooked) return;
    window.__tbwtFetchHooked = 1;
    var orig = window.fetch;
    window.fetch = function () {
      var args = arguments;
      var url = '';
      try { url = typeof args[0] === 'string' ? args[0] : (args[0] && args[0].url) || ''; } catch (e) {}
      return orig.apply(this, args).then(function (res) {
        try {
          if (res && typeof res.clone === 'function') {
            res.clone().text().then(function (t) { observe(t, url); }).catch(function () {});
          }
        } catch (e) {}
        return res;
      });
    };
  }
  function hookXHR() {
    if (!window.XMLHttpRequest || window.__tbwtXHRHooked) return;
    window.__tbwtXHRHooked = 1;
    var oOpen = XMLHttpRequest.prototype.open;
    var oSend = XMLHttpRequest.prototype.send;
    XMLHttpRequest.prototype.open = function (m, u) {
      this.__tbwtUrl = String(u || '');
      return oOpen.apply(this, arguments);
    };
    XMLHttpRequest.prototype.send = function () {
      var self = this;
      try {
        this.addEventListener('readystatechange', function () {
          if (self.readyState === 4) {
            try { observe(String(self.responseText || ''), self.__tbwtUrl); } catch (e) {}
          }
        });
      } catch (e) {}
      return oSend.apply(this, arguments);
    };
  }

  /* 原任务型白名单：仅这些页面的空任务列表才按 L2 场景黑处理 */
  var PAGE_ALLOW_CORE = /(farm|orchard|baba|task|sign|welfare|benefit|award|energy|manor)/i;
  /* v1.4：vip 签到页加入白名单（pages-fast.m.taobao.com/wow/z/vip/hbqd5/qd）；
     precreate 预创建页加入黑名单降噪，不再刷 SKIP page(not-allow) */
  var PAGE_ALLOW = /(farm|orchard|baba|task|sign|welfare|benefit|award|energy|manor|vip\/hbqd5\/qd)/i;
  var PAGE_DENY = /(login|pay|order|trade|captcha|verify|auth|bind|credit|loan|fuqi|flash|redeem|draw|lottery|alipay|precreate)/i;
  var TASK_DENY = /(福气|抢兑|红包雨|充值金|话费券|抽奖|支付|下单|购买|借钱|贷款|信用卡|实名|授权|绑定|邀请|分享|拉人|助力|好友|现金|提现|充值|开通|订阅|自动续费)/;
  /* v1.4 保号收窄：进度文案、百分比、批量/多次按钮一律不点，
     实测误点「再施肥44.82%就可包邮到家啦」「一键施肥5次」即属此类 */
  var BULK_PROGRESS_DENY = /(?:一键|连续|批量|全部|十连|多连)\s*(?:施肥|收|领|领取|做|加)|(?:施肥|浇|喂|收|领)\s*\d+\s*次|\d+(?:\.\d+)?\s*%|包邮到家|还差|还需|再施肥|进度|浏览\s*\d+\s*秒|得\s*\+?\d+|\+\d{2,}/;
  /* v1.5：跳转到其它 APP 的任务无法静默完成，一律硬排除（不点、不拉起外部应用） */
  var APP_JUMP_DENY = /(?:打开|去|前往|跳转|拉起|唤醒|安装)\s*(?:淘宝|天猫|支付宝|淘特|点淘|一淘|闲鱼|飞猪|UC|饿了么|高德|钉钉|微信|京东|拼多多|抖音|快手|美团|小红书|夸克|网易|[A-Za-z]{2,}\s*APP|应用|客户端)|跳至|跳转|打开App|去App|第三方|站外|外部APP|拉起App/i;
  var APP_SCHEME = /^(?:tbopen|tmall|taobao|alipays|alipay|taobaoapp|eleme|dingtalk|weixin|wx|qq|jd|pinduoduo|douyin|kuaishou|meituan|ucbrowser|quark|alipayqr):/i;

  function goodPage() {
    var href = String(location.href || '');
    if (location.protocol !== 'https:') return false;
    if (PAGE_DENY.test(href)) return false;
    if ((SCENE_BAN[sceneKey()] || 0) > sec()) return false;
    return PAGE_ALLOW.test(href);
  }
  function visible(el) {
    if (!el) return false;
    if (el.disabled) return false;
    var s = window.getComputedStyle(el);
    if (!s || s.display === 'none' || s.visibility === 'hidden' || parseFloat(s.opacity || '1') < 0.2) return false;
    var r = el.getBoundingClientRect();
    return r.width > 12 && r.height > 12 && r.top < window.innerHeight && r.bottom > 0;
  }
  function classify(txt) {
    if (TASK_DENY.test(txt) || BULK_PROGRESS_DENY.test(txt) || APP_JUMP_DENY.test(txt)) return '';
    if (/签到|打卡/.test(txt)) return 'sign';
    /* v1.4：去掉裸「施肥」匹配，仅明确单次/收集动作；批量与进度文案已由 BULK_PROGRESS_DENY 统一拦截 */
    if (/收饲料|领饲料|领取饲料|收肥料|领肥料|喂饲料|喂食|收集饲料|去施肥|单次施肥/.test(txt)) return 'feed';
    /* v1.5：browse 只认页内纯动作，排除「浏览15秒得+700」这类跳转型任务引导按钮 */
    if (/^(?:去浏览|逛一逛|去逛逛|浏览一下|去看看)$/.test(txt)) return 'browse';
    if (/^领取$|^领奖$|领取奖励|接收奖励/.test(txt)) return 'reward';
    return '';
  }
  function checkDomRisk() {
    if (now() - lastDomCheck < 10000) return false;
    lastDomCheck = now();
    try {
      var txt = String(document.body && document.body.innerText || '').slice(0, 2500);
      if (PUNISH_DIALOG.test(txt)) {
        onRisk(3, 'PUNISH_DIALOG');
        return true;
      }
      if (/施肥\s*\+\s*0\.01|进度\s*\+\s*0\.01|获得\s*0\.01/.test(txt)) {
        onRisk(1, 'THROTTLE_0_01');
        return true;
      }
    } catch (e) {}
    return false;
  }
  function candidates() {
    var nodes = document.querySelectorAll('a,button,span,div[role="button"],[class*="btn"],[class*="task"]');
    var out = [];
    for (var i = 0; i < nodes.length && out.length < 40; i++) {
      var el = nodes[i];
      if (!visible(el)) continue;
      var txt = String(el.textContent || el.innerText || '').replace(/\s+/g, ' ').trim();
      if (txt.length < 2 || txt.length > 24) continue;
      var href = '';
      try { href = String(el.getAttribute('href') || el.href || ''); } catch (e) {}
      if (APP_SCHEME.test(href) || /\b(?:openInMiniapp|scheme|deeplink|externalApp)\s*=/i.test(href)) continue;
      var type = classify(txt);
      if (!type || !CFG[type]) continue;
      var key = type + '|' + txt;
      if (seenToday[key]) continue;
      out.push({ el: el, txt: txt, type: type, key: key });
    }
    return out;
  }
  function checkWatchdog() {
    if (WATCHDOG_STOP) return false;
    if (!CFG.enabled || STATS.attempt > 0) return false;
    /* 注入后 2 分钟起、连续 3 分钟没观察到有效响应：仅打诊断标记，不再永久停摆。
       旧版一旦置位 WATCHDOG_STOP=1 就永远 return（只能手动/跨日恢复），
       实测会造成整天 0 点击 0 领取 —— 观测不到网络响应≠风控，DOM 任务仍应继续。 */
    if (now() - booted > 120000 && lastRespAt && now() - lastRespAt > 180000) {
      WATCHDOG_STOP = 1;
      log('WATCHDOG idle: no observed net resp 180s (diagnostic only, continue DOM tick)');
    }
    return false;
  }
  function runOne() {
    ensureDay();
    if (!CFG.enabled || PUNISH_LOCK || AUTO_STOP_TODAY) return;
    checkWatchdog();
    if (COOL_UNTIL > now()) return;
    if (checkDomRisk()) return;
    var cap = capNow();
    if (STATS.attempt >= cap) { log('DAILY cap reached ' + cap + (SERVER_QUOTA >= 0 ? ' (server quota)' : '')); return; }
    if (!goodPage()) {
      STATS.skip++;
      var href0 = String(location.href || '');
      var why = location.protocol !== 'https:' ? 'proto'
              : PAGE_DENY.test(href0) ? 'deny'
              : (SCENE_BAN[sceneKey()] || 0) > sec() ? 'scene-ban' : 'not-allow';
      var sig0 = why + '|' + href0.split('?')[0];
      /* precreate 预创建页属浏览器预热噪声，只累计 skip 不写日志 */
      if (sig0 !== lastSkipSig && now() - lastSkipAt > 15000 && href0.indexOf('precreate') < 0) {
        lastSkipAt = now(); lastSkipSig = sig0;
        log('SKIP page(' + why + ') ' + href0.slice(0, 140));
      }
      return;
    }
    var list = candidates();
    if (!list.length) {
      STATS.skip++;
      var href1 = String(location.href || '').split('?')[0];
      if (href1 !== lastScanSig && now() - lastScanAt > 15000) {
        lastScanAt = now(); lastScanSig = href1;
        log('SCAN empty page ' + href1.slice(0, 140));
      }
      return;
    }
    var picked = null;
    for (var i = 0; i < list.length; i++) {
      if (typeCount(list[i].type) < CFG.typeCap) { picked = list[i]; break; }
    }
    if (!picked) {
      STATS.skip++;
      var href2 = String(location.href || '').split('?')[0];
      if (('capped|' + href2) !== lastScanSig && now() - lastScanAt > 15000) {
        lastScanAt = now(); lastScanSig = 'capped|' + href2;
        log('SCAN all capped page ' + href2.slice(0, 140));
      }
      return;
    }
    if (now() - lastAct < CFG.interval * 1000) return;
    lastAct = now();
    lastActText = picked.type + ' "' + picked.txt + '"';
    seenToday[picked.key] = 1;
    STATS.byType[picked.type] = typeCount(picked.type) + 1;
    STATS.attempt++;
    pendingClick = picked;
    log('ACT ' + picked.type + ' "' + picked.txt + '" ' + STATS.attempt + '/' + cap);
    try { picked.el.click(); } catch (e) {
      STATS.fail++;
      pendingClick = null;
      log('ACT err ' + String(e));
    }
    /* 点击后仅等待响应，不重试、不连点；连续 3 次无确认响应 = 当日熔断，防无效试探 */
    setTimeout(function () {
      if (pendingClick === picked) {
        pendingClick = null;
        STATS.fail++;
        NO_RESP_STREAK++;
        log('ACT no confirmed resp streak=' + NO_RESP_STREAK);
        if (NO_RESP_STREAK >= 3) {
          AUTO_STOP_TODAY = 1;
          COOL_UNTIL = now() + 30 * 60 * 1000;
          COOL_REASON = 'NO_RESP_STREAK';
          COOL_LEVEL = 2;
          log('AUTO STOP no-resp streak=3 cooldown=30m (no retry)');
        }
      }
    }, 4500);
  }

  function tick() {
    ensureDay();
    if (CFG.enabled && checkDomRisk()) return;
    if (now() - booted < 8000) return;
    /* v1.7 事件驱动：连续 3 次 tick(6s) 无可见可点任务、无在途点击，才判定本页任务已完成。
       任务多的页自然停留久，任务少的页完成后即切，不按固定时间切换。 */
    var pc = pendingCount();
    if (CFG.enabled && !PUNISH_LOCK && COOL_UNTIL <= now() && !AUTO_STOP_TODAY &&
        !pendingClick && goodPage() && pc === 0) {
      pageIdleStreak++;
      if (pageIdleStreak >= 3 && !autoPageDone) {
        autoPageDone = 1;
        autoPageUrl = String(location.href || '').split('?')[0];
        log('AUTO page done ' + autoPageUrl.slice(0, 110));
      }
    } else {
      pageIdleStreak = 0;
      autoPageDone = 0;
    }
    /* v1.6 低频心跳（60s）：明确写出当前页面、DOM候选数、待完成数与冷却，避免「0日志无法定位」 */
    if (now() - lastIdleAt >= 60000) {
      lastIdleAt = now();
      try {
        var nAll = document.querySelectorAll('a,button,span,div[role="button"],[class*="btn"],[class*="task"]').length;
        log('IDLE ' + String(location.href || '').split('?')[0].slice(0, 90) +
            ' nodes=' + nAll + ' pending=' + pc + ' attempt=' + STATS.attempt +
            ' cool=' + (COOL_UNTIL > now() ? Math.ceil((COOL_UNTIL - now()) / 60000) + 'm' : '0m') +
            (AUTO_STOP_TODAY ? ' AUTO_STOP' : ''));
      } catch (e) {}
    }
    if (COOL_UNTIL > now() || PUNISH_LOCK) return;
    var jitter = rand(0, 12);
    if (now() - lastAct < (CFG.interval + jitter) * 1000) return;
    runOne();
  }

  window.__tbwtSetConfig = function (json) {
    try {
      /* 原生侧两种传参都兼容：JS 字符串字面量 或 JSON 对象字面量。
         旧版传对象字面量时 JSON.parse 收到 "[object Object]" -> CFG err 刷屏、配置永远传不进来。 */
      var c = (typeof json === 'string') ? JSON.parse(json) : (json || {});
      if (!c || typeof c !== 'object') { log('CFG err bad type ' + typeof json); return; }
      var changed = false;
      for (var k in CFG) if (Object.prototype.hasOwnProperty.call(c, k)) {
        if (CFG[k] !== c[k]) changed = true;
        CFG[k] = c[k];
      }
      ensureDay();
      if (CFG.enabled) { hookFetch(); hookXHR(); }
      if (changed) {
        log('CFG ' + JSON.stringify(CFG));
        /* 只在配置真正变化时拉近 lastAct；pump 每 2s 重复下发配置，
           若每次都重置，tick 的 (interval + jitter) 间隔永远不满足 -> 任务永不执行。 */
        if (CFG.enabled && !STATE_RESTORED) lastAct = now() - Math.max(0, CFG.interval - 8) * 1000;
      }
    } catch (e) { log('CFG err ' + String(e)); }
  };
  /* v1.5 跨 WebView 状态恢复：跳转导致 WKWebView 重建时，原生把上一次 __tbwtDrain 的
     完整状态写回新注入的 JS，避免 attempt/seenToday/lastAct/冷却 归零造成重复点击或节奏断档 */
  window.__tbwtRestoreState = function (json) {
    try {
      var s = (typeof json === 'string') ? JSON.parse(json) : (json || {});
      if (!s || typeof s !== 'object') return;
      var t = s.stats;
      if (t && typeof t === 'object') {
        STATS.date = String(t.date || today());
        STATS.attempt = Number(t.attempt) || 0;
        STATS.success = Number(t.success) || 0;
        STATS.fail = Number(t.fail) || 0;
        STATS.skip = Number(t.skip) || 0;
        STATS.risk = Number(t.risk) || 0;
        STATS.l1 = Number(t.l1) || 0;
        STATS.l2 = Number(t.l2) || 0;
        STATS.l3 = Number(t.l3) || 0;
        STATS.feedToday = Number(t.feedToday) || 0;
        STATS.feedTotal = Number(t.feedTotal) || 0;
        STATS.byType = (t.byType && typeof t.byType === 'object') ? Object.assign({}, t.byType) : {};
        STATS.zeroGain = Number(t.zeroGain) || 0;
        STATS.l2Explicit = Number(t.l2Explicit) || 0;
      }
      if (s.seen && typeof s.seen === 'object') seenToday = Object.assign({}, s.seen);
      if (s.sceneBan && typeof s.sceneBan === 'object') SCENE_BAN = Object.assign({}, s.sceneBan);
      lastAct = Number(s.lastAct) || 0;
      booted = Number(s.booted) || 0;
      if (!booted) booted = now();
      COOL_UNTIL = (Number(s.coolUntil) || 0) * 1000;
      COOL_REASON = String(s.coolReason || '');
      COOL_LEVEL = Number(s.level) || 0;
      PUNISH_LOCK = !!s.punishLock;
      AUTO_STOP_TODAY = !!s.autoStop;
      NO_RESP_STREAK = Number(s.noResp) || 0;
      SERVER_QUOTA = (s.serverQuota === undefined || s.serverQuota === null) ? -1 : Number(s.serverQuota);
      WATCHDOG_STOP = Number(s.watchdog) || 0;
      lastActText = String(s.last || '');
      lastSkipSig = String(s.lastSkipSig || '');
      lastSkipAt = Number(s.lastSkipAt) || 0;
      lastScanSig = String(s.lastScanSig || '');
      lastScanAt = Number(s.lastScanAt) || 0;
      STATE_RESTORED = 1;
      ensureDay();
      log('STATE restored attempt=' + STATS.attempt + ' seen=' + Object.keys(seenToday).length +
          ' cool=' + (COOL_UNTIL > now() ? Math.ceil((COOL_UNTIL - now()) / 60000) + 'm' : '0m') +
          ' bootAge=' + Math.round((now() - booted) / 1000) + 's');
    } catch (e) { log('STATE restore err ' + String(e)); }
  };
  window.__tbwtManual = function () {
    ensureDay();
    WATCHDOG_STOP = 0;
    if (PUNISH_LOCK) { log('MANUAL blocked by L3 punish lock'); return; }
    if (COOL_UNTIL > now()) { log('MANUAL blocked by cooldown'); return; }
    AUTO_STOP_TODAY = 0; NO_RESP_STREAK = 0; lastAct = 0;
    pageIdleStreak = 0; autoPageDone = 0;
    runOne();
  };
  window.__tbwtClearCooldown = function () {
    COOL_UNTIL = 0; COOL_REASON = ''; COOL_LEVEL = 0; PUNISH_LOCK = 0; SCENE_BAN = {};
    SERVER_QUOTA = -1; WATCHDOG_STOP = 0; STATS.zeroGain = 0; STATS.l2Explicit = 0;
    AUTO_STOP_TODAY = 0; NO_RESP_STREAK = 0;
    pageIdleStreak = 0; autoPageDone = 0;
    log('COOLDOWN cleared manually (user confirmed)');
  };
  /* 当前页面可见、未点过且未超单类上限的待完成任务数（供悬浮窗实时显示） */
  function pendingCount() {
    if (!CFG.enabled || PUNISH_LOCK || COOL_UNTIL > now() || !goodPage()) return 0;
    var list = candidates();
    var n = 0;
    for (var i = 0; i < list.length; i++) {
      if (typeCount(list[i].type) < CFG.typeCap) n++;
    }
    return n;
  }
  window.__tbwtUI = function () {
    ensureDay();
    var cool = COOL_UNTIL > now() ? Math.ceil((COOL_UNTIL - now()) / 60000) : 0;
    return 'EN=' + CFG.enabled +
      ' act=' + STATS.attempt + '/' + capNow() +
      ' ok=' + STATS.success +
      ' feed=+' + STATS.feedToday +
      ' L1/2/3=' + STATS.l1 + '/' + STATS.l2 + '/' + STATS.l3 +
      ' cool=' + cool + 'm' + (PUNISH_LOCK ? ' LOCK' : '') + (WATCHDOG_STOP ? ' WD' : '');
  };
  window.__tbwtDrain = function () {
    ensureDay();
    var out = {
      log: LOG.slice(),
      stats: {
        date: STATS.date, attempt: STATS.attempt, success: STATS.success,
        fail: STATS.fail, skip: STATS.skip, risk: STATS.risk,
        l1: STATS.l1, l2: STATS.l2, l3: STATS.l3,
        feedToday: STATS.feedToday, feedTotal: STATS.feedTotal,
        byType: Object.assign({}, STATS.byType),
        zeroGain: STATS.zeroGain, l2Explicit: STATS.l2Explicit
      },
      /* 悬浮窗实时任务状态：正在完成 / 最近完成 / 待完成数量 / 跳过数量 */
      current: pendingClick ? (pendingClick.type + ' "' + pendingClick.txt + '"') : '',
      last: lastActText,
      pending: pendingCount(),
      skip: STATS.skip,
      coolUntil: Math.floor(COOL_UNTIL / 1000),
      coolReason: COOL_REASON,
      level: COOL_LEVEL,
      punishLock: PUNISH_LOCK,
      autoStop: AUTO_STOP_TODAY,
      noResp: NO_RESP_STREAK,
      autoPageDone: autoPageDone,
      autoPageUrl: autoPageUrl,
      serverQuota: SERVER_QUOTA,
      watchdog: WATCHDOG_STOP,
      sceneBan: Object.assign({}, SCENE_BAN),
      /* v1.5 跨 WebView 持久化字段：原生保存整份 drain，新 WebView 注入后写回 __tbwtRestoreState */
      seen: Object.assign({}, seenToday),
      lastAct: lastAct,
      booted: booted,
      lastSkipSig: lastSkipSig,
      lastSkipAt: lastSkipAt,
      lastScanSig: lastScanSig,
      lastScanAt: lastScanAt,
      ui: window.__tbwtUI()
    };
    LOG = [];
    return JSON.stringify(out);
  };

  hookFetch();
  hookXHR();
  setInterval(tick, 2000);
  log('TBWoolTasks JS installed | L1/L2/L3 guard active');
})();
