/*
 * TBWoolGuard - 保守羊毛任务引擎 (JS 侧)
 * 针对 TB 分层黑号措施（L1 收益降权 / L2 场景级黑 / L3 账号级功能限制）的保号策略
 *
 * 硬原则：
 *   1. 只读响应观察，绝不改写请求参数/URL/Header/签名/设备指纹
 *   2. 只点击页面已呈现、可见、未禁用的安全任务按钮，单轮最多 1 次
 *   3. 命中 L1/L2/L3 任意信号立即停摆并分层冷却，绝不补刷试探
 *   4. 默认排除福气/CZJ/支付/借贷/拉人；福气兑换点击为独立开关(fuqi)，默认关，
 *      仅在真机 WebView 内点击页面按钮，由页面 JS 自行生成 baxia 参数(uab/umid/et)，
 *      插件只读观察响应，绝不自行构造 redeem 请求或签名
 *   5. 不扫整段响应正文做风控误判，只解析 ret/errorCode/errorMsg/status + 业务字段
 */
(function () {
  if (window.__tbwgInstalled) return;
  window.__tbwgInstalled = 1;

  var CFG = {
    enabled: 0,       // 总开关，默认关
    sign: 1,          // 每日签到（最低风险）
    browse: 0,        // 浏览/逛逛（默认关）
    feed: 1,          // 农场收/领饲料（低风险，但 L1 降权立即停）
    reward: 0,        // 普通可领奖励（默认关，不含福气/抢兑）
    fuqi: 0,          // 福气兑换点击（独立开关，默认关；真机WebView点按钮，页面JS带baxia）
    fuqiTiers: '5,10',// 福气兑换目标档位（元）
    fuqiGap: 8,       // 福气点击最小间隔（秒）
    interval: 35,     // 最小操作间隔（秒）
    dailyCap: 30,     // 每日操作上限
    typeCap: 8        // 单类任务每日上限
  };

  var STATS = {
    date: '', attempt: 0, success: 0, fail: 0, skip: 0, risk: 0,
    l1: 0, l2: 0, l3: 0, feedToday: 0, feedTotal: 0, byType: {},
    zeroGain: 0, l2Explicit: 0, fuqiClick: 0, fuqiWin: 0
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
  var WATCHDOG_STOP = 0; // 注入后长时间无有效响应则停摆，不反复注入
  var LOG = [];
  var lastAct = 0;
  var lastRespAt = 0;
  var booted = Date.now();
  var lastDomCheck = 0;
  var seenToday = {};
  var pendingClick = null;
  var lastFuqiAct = 0;
  var FUQI_URL = /(?:pages-fast\.m\.taobao\.com|main\.m\.taobao\.com).*(?:hudong-dynamic|fuqi|benefit|wztm)|fuqi/i;
  var FUQI_DENY = /(已抢光|已兑完|抢光|售罄|兑换完|次数已用完|不符合|暂不可)/;
  var FUQI_BTN = /(立即|马上|点击)?兑换|抢兑|去兑换|马上抢/;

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
      STATS.fuqiClick = 0; STATS.fuqiWin = 0;
      SERVER_QUOTA = -1; WATCHDOG_STOP = 0;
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
    parseQuota(text);
    var obj = null;
    try { obj = JSON.parse(text); } catch (e) {}
    /* 只判定状态/业务字段，不把任务标题等静态文案当风控 */
    var sig = obj ? [pickField(obj, ['ret', 'errorCode', 'errorMsg', 'msg', 'code', 'status', 'resultStatus'])]
                  : [text.slice(0, 600)];
    /* 福气 redeem 业务结果在 data.redeemResult 嵌套层，必须单独提取，否则 InsecureAttemptFound 漏判 */
    if (obj && obj.data && typeof obj.data === 'object') {
      var rr = obj.data.redeemResult;
      if (rr && typeof rr === 'object') {
        sig.push(pickField(rr, ['status', 'code', 'desc', 'errorCode', 'errorMsg']));
      }
    }
    var joined = sig.join(' ');
    if (/DRAW_WIN/.test(text)) {
      STATS.fuqiWin++;
      log('FUQI WIN 兑换成功 ' + STATS.fuqiWin + ' ' + String(url || '').slice(0, 70));
    }
    var hit3 = scanSignals(joined, 3);
    var hit2 = scanSignals(joined, 2);
    if (hit3 || hit2) {
      onRisk(hit3 ? 3 : 2, hit3 || hit2, true, false);
      return;
    }

    /* 空任务列表 = 场景级黑（L2），不做空轮询探测 */
    if (obj && typeof obj === 'object') {
      var data = obj.data && typeof obj.data === 'object' ? obj.data : obj;
      var lists = ['taskList', 'taskInfoList', 'forestTasksNew', 'farmTaskList', 'antOceanTaskVOList'];
      for (var i = 0; i < lists.length; i++) {
        var arr = data[lists[i]];
        if (Array.isArray(arr) && arr.length === 0 && PAGE_ALLOW.test(String(url || location.href))) {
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
    if (!window.fetch || window.__tbwgFetchHooked) return;
    window.__tbwgFetchHooked = 1;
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
    if (!window.XMLHttpRequest || window.__tbwgXHRHooked) return;
    window.__tbwgXHRHooked = 1;
    var oOpen = XMLHttpRequest.prototype.open;
    var oSend = XMLHttpRequest.prototype.send;
    XMLHttpRequest.prototype.open = function (m, u) {
      this.__tbwgUrl = String(u || '');
      return oOpen.apply(this, arguments);
    };
    XMLHttpRequest.prototype.send = function () {
      var self = this;
      try {
        this.addEventListener('readystatechange', function () {
          if (self.readyState === 4) {
            try { observe(String(self.responseText || ''), self.__tbwgUrl); } catch (e) {}
          }
        });
      } catch (e) {}
      return oSend.apply(this, arguments);
    };
  }

  var PAGE_ALLOW = /(farm|orchard|baba|task|sign|welfare|benefit|award|energy|manor)/i;
  var PAGE_DENY = /(login|pay|order|trade|captcha|verify|auth|bind|credit|loan|fuqi|flash|redeem|draw|lottery|alipay)/i;
  var TASK_DENY = /(福气|抢兑|红包雨|充值金|话费券|抽奖|支付|下单|购买|借钱|贷款|信用卡|实名|授权|绑定|邀请|分享|拉人|助力|好友|现金|提现|充值|开通|订阅|自动续费)/;

  /* ===== 福气兑换点击：只在真机 WebView 内点页面按钮，请求由页面 JS 发出（含 baxia 参数） ===== */
  function fuqiPage() {
    var href = String(location.href || '');
    var title = String(document.title || '');
    return FUQI_URL.test(href) || /福气兑换|红包兑换/.test(title);
  }
  function fuqiButtons() {
    var nodes = document.querySelectorAll('button,a,[role="button"],[class*="btn"],[class*="button"],span');
    var out = [];
    for (var i = 0; i < nodes.length && out.length < 30; i++) {
      var el = nodes[i];
      if (!visible(el)) continue;
      var txt = String(el.textContent || el.innerText || '').replace(/\s+/g, ' ').trim();
      if (txt.length < 2 || txt.length > 18) continue;
      if (!FUQI_BTN.test(txt)) continue;
      if (FUQI_DENY.test(txt)) continue;
      var cn = String(el.className || '');
      if (/disabled|gray|grey|forbid/i.test(cn)) continue;
      var ctx = '';
      var p = el;
      for (var k = 0; k < 4 && p; k++) { ctx += ' ' + String(p.textContent || ''); p = p.parentElement; }
      if (FUQI_DENY.test(ctx.slice(0, 400))) continue;
      var mm = ctx.match(/(\d{1,3})\s*元/);
      var tier = mm ? parseInt(mm[1], 10) : 0;
      out.push({ el: el, tier: tier, txt: txt, key: 'fuqi|' + tier });
    }
    return out;
  }
  function runFuqi() {
    if (!CFG.fuqi || PUNISH_LOCK || COOL_UNTIL > now()) return;
    if (!fuqiPage()) return;
    if (now() - lastFuqiAct < CFG.fuqiGap * 1000) return;
    var want = String(CFG.fuqiTiers || '5,10').split(',');
    var list = fuqiButtons();
    var picked = null;
    for (var i = 0; i < list.length; i++) {
      if (want.indexOf(String(list[i].tier)) < 0) continue;
      if (seenToday[list[i].key]) continue;
      picked = list[i]; break;
    }
    if (!picked) return;
    lastFuqiAct = now();
    seenToday[picked.key] = 1;
    STATS.fuqiClick++;
    pendingClick = { fuqi: true, tier: picked.tier, key: picked.key };
    log('FUQI click ' + picked.tier + '元 "' + picked.txt + '" by page JS (baxia auto)');
    try { picked.el.click(); } catch (e) {
      pendingClick = null; STATS.fail++; log('FUQI click err ' + String(e));
    }
    setTimeout(function () {
      if (pendingClick && pendingClick.fuqi) {
        pendingClick = null; STATS.fail++; log('FUQI no response in 6s');
      }
    }, 6000);
  }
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
    if (TASK_DENY.test(txt)) return '';
    if (/签到|打卡/.test(txt)) return 'sign';
    if (/收饲料|领饲料|领取饲料|收肥料|领肥料|施肥|喂饲料|喂食|收集饲料/.test(txt)) return 'feed';
    if (/去浏览|逛一逛|去逛逛|浏览[\d一二三四五六七八九十]*秒/.test(txt)) return 'browse';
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
      var type = classify(txt);
      if (!type || !CFG[type]) continue;
      var key = type + '|' + txt;
      if (seenToday[key]) continue;
      out.push({ el: el, txt: txt, type: type, key: key });
    }
    return out;
  }
  function checkWatchdog() {
    if (WATCHDOG_STOP) return true;
    if (!CFG.enabled || STATS.attempt > 0) return false;
    /* 注入后 2 分钟起、连续 3 分钟无任何有效响应：停摆，绝不反复注入 */
    if (now() - booted > 120000 && lastRespAt && now() - lastRespAt > 180000) {
      WATCHDOG_STOP = 1;
      log('WATCHDOG stop: no valid response after inject');
      return true;
    }
    return false;
  }
  function runOne() {
    ensureDay();
    if (!CFG.enabled || PUNISH_LOCK || checkWatchdog()) return;
    if (COOL_UNTIL > now()) return;
    if (checkDomRisk()) return;
    var cap = capNow();
    if (STATS.attempt >= cap) { log('DAILY cap reached ' + cap + (SERVER_QUOTA >= 0 ? ' (server quota)' : '')); return; }
    if (!goodPage()) { STATS.skip++; return; }
    var list = candidates();
    var picked = null;
    for (var i = 0; i < list.length; i++) {
      if (typeCount(list[i].type) < CFG.typeCap) { picked = list[i]; break; }
    }
    if (!picked) { STATS.skip++; return; }
    if (now() - lastAct < CFG.interval * 1000) return;
    lastAct = now();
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
    /* 点击后仅等待响应，不重试、不连点 */
    setTimeout(function () {
      if (pendingClick === picked) {
        pendingClick = null;
        STATS.fail++;
        log('ACT no confirmed resp');
      }
    }, 4500);
  }

  function tick() {
    ensureDay();
    if (CFG.fuqi) { try { runFuqi(); } catch (e) { log('FUQI err ' + String(e)); } }
    if (CFG.enabled && checkDomRisk()) return;
    if (COOL_UNTIL > now() || PUNISH_LOCK || WATCHDOG_STOP) return;
    if (now() - booted < 8000) return;
    var jitter = rand(0, 12);
    if (now() - lastAct < (CFG.interval + jitter) * 1000) return;
    runOne();
  }

  window.__tbwgSetConfig = function (json) {
    try {
      var c = JSON.parse(json);
      for (var k in CFG) if (Object.prototype.hasOwnProperty.call(c, k)) CFG[k] = c[k];
      ensureDay();
      log('CFG ' + JSON.stringify(CFG));
      if (CFG.enabled) {
        hookFetch(); hookXHR();
        lastAct = now() - Math.max(0, CFG.interval - 8) * 1000;
      }
    } catch (e) { log('CFG err ' + String(e)); }
  };
  window.__tbwgManual = function () {
    ensureDay();
    WATCHDOG_STOP = 0;
    if (PUNISH_LOCK) { log('MANUAL blocked by L3 punish lock'); return; }
    if (COOL_UNTIL > now()) { log('MANUAL blocked by cooldown'); return; }
    lastAct = 0;
    runOne();
  };
  window.__tbwgClearCooldown = function () {
    COOL_UNTIL = 0; COOL_REASON = ''; COOL_LEVEL = 0; PUNISH_LOCK = 0; SCENE_BAN = {};
    SERVER_QUOTA = -1; WATCHDOG_STOP = 0; STATS.zeroGain = 0; STATS.l2Explicit = 0;
    log('COOLDOWN cleared manually (user confirmed)');
  };
  window.__tbwgUI = function () {
    ensureDay();
    var cool = COOL_UNTIL > now() ? Math.ceil((COOL_UNTIL - now()) / 60000) : 0;
    return 'EN=' + CFG.enabled +
      ' act=' + STATS.attempt + '/' + capNow() +
      ' ok=' + STATS.success +
      ' feed=+' + STATS.feedToday +
      ' L1/2/3=' + STATS.l1 + '/' + STATS.l2 + '/' + STATS.l3 +
      ' FQ=' + CFG.fuqi + '/' + STATS.fuqiClick + 'W' + STATS.fuqiWin +
      ' cool=' + cool + 'm' + (PUNISH_LOCK ? ' LOCK' : '') + (WATCHDOG_STOP ? ' WD' : '');
  };
  window.__tbwgDrain = function () {
    ensureDay();
    var out = {
      log: LOG.slice(),
      stats: {
        date: STATS.date, attempt: STATS.attempt, success: STATS.success,
        fail: STATS.fail, skip: STATS.skip, risk: STATS.risk,
        l1: STATS.l1, l2: STATS.l2, l3: STATS.l3,
        feedToday: STATS.feedToday, feedTotal: STATS.feedTotal,
        byType: Object.assign({}, STATS.byType),
        zeroGain: STATS.zeroGain, l2Explicit: STATS.l2Explicit,
        fuqiClick: STATS.fuqiClick, fuqiWin: STATS.fuqiWin
      },
      coolUntil: Math.floor(COOL_UNTIL / 1000),
      coolReason: COOL_REASON,
      level: COOL_LEVEL,
      punishLock: PUNISH_LOCK,
      serverQuota: SERVER_QUOTA,
      watchdog: WATCHDOG_STOP,
      sceneBan: Object.assign({}, SCENE_BAN),
      fuqiClick: STATS.fuqiClick, fuqiWin: STATS.fuqiWin,
      ui: window.__tbwgUI()
    };
    LOG = [];
    return JSON.stringify(out);
  };

  hookFetch();
  hookXHR();
  setInterval(tick, 2000);
  log('TBWoolGuard JS installed | L1/L2/L3 guard active');
})();
