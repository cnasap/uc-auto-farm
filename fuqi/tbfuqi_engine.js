/*
 * TBFuqiRedeem - 福气抢兑点击引擎（仅真机 WebView，装 TM）
 * 核心：只在福气兑换页点击页面自身的「兑换」按钮，请求由页面 JS 发出并自带
 *       baxia 的 uab/umid/et 参数——与手动点击同一链路；插件只读观察响应，
 *       绝不自行构造 redeem 请求/签名/header，绝不伪造设备指纹。
 *
 * 保号硬规则：
 *   1. 默认全关，需手动开总开关才动作
 *   2. 每账号每档位每天只抢一次，DRAW_WIN 成功即停该档；全部档位成功后整场停
 *   3. 命中 InsecureAttemptFound/太热情/系统开小差 -> L2 停场景冷却，不连点不重试
 *   4. L3 信号（功能限制/SESSION_EXPIRED）-> 全停 + 处罚锁，需人工解锁
 *   5. 只点页面可见、未禁用的按钮，单轮最多 1 次点击
 */
(function () {
  if (window.__tbfqInstalled) return;
  window.__tbfqInstalled = 1;

  var CFG = {
    enabled: 0,        // 总开关，默认关（需要抢才开）
    t5: 1, t10: 1, t100: 1, // 各档独立开关（仅5/10/100，1/2元手动可抢不参与）
    capture: 0,        // 票据回传开关（默认关），捕获兑换请求URL回传青龙
    qlHost: 'http://192.168.3.100:5700', // 青龙地址（局域网）
    qlClient: '7CZaohD83wR-', qlSecret: 'FRZmLVh_iJJF_DSdczEZW0fM',
    gap: 8,            // 最小点击间隔（秒）
    dailyCapPerTier: 1 // 每档每天上限（用户要求：每账号每档每天只抢一次）
  };
  /* 当前勾选的档位列表（元）；未勾选的档位即使有按钮也不点 */
  function enabledTiers() {
    var out = [];
    if (CFG.t5) out.push(5);
    if (CFG.t10) out.push(10);
    if (CFG.t100) out.push(100);
    return out;
  }
  var STATS = {
    date: '', click: 0, win: 0, fail: 0, risk: 0,
    byTier: {}, winTiers: {}, cool: 0, level: 0, lock: 0
  };
  var L3 = ['功能限制', '账号异常', 'USER_VALIDATE', 'RGV587', 'FAIL_SYS_USER_VALIDATE',
    'BLOCK', 'punish', 'captcha', '验证码', 'SESSION_EXPIRED', 'SESSION_EXOIRED',
    'TOKEN_ILLEGAL', '请重新登录', '账号受限'];
  var L2 = ['InsecureAttemptFound', '太热情', '请稍后再试', '系统开小差', '稍候重试',
    '操作频繁', '限流', 'RISK_CONTROL', 'SECURITY_CHECK', '今日已达上限'];
  var FUQI_URL = /(?:pages-fast\.m\.taobao\.com|main\.m\.taobao\.com).*(?:hudong-dynamic|fuqi|benefit|wztm)|fuqi/i;
  var BTN = /(立即|马上|点击)?兑换|抢兑|去兑换|马上抢/;
  var DENY = /(已抢光|已兑完|抢光|售罄|兑换完|次数已用完|不符合|暂不可)/;
  var LOG = [];
  var lastAct = 0;
  var booted = Date.now();
  var pending = null;

  function now() { return Date.now(); }
  function sec() { return Math.floor(now() / 1000); }
  function today() {
    var d = new Date();
    return d.getFullYear() + '-' + ('0' + (d.getMonth() + 1)).slice(-2) + '-' + ('0' + d.getDate()).slice(-2);
  }
  function log(m) { LOG.push(m); if (LOG.length > 300) LOG.splice(0, LOG.length - 300); }
  function ensureDay() {
    var t = today();
    if (STATS.date !== t) {
      STATS.date = t; STATS.click = 0; STATS.win = 0; STATS.fail = 0;
      STATS.risk = 0; STATS.byTier = {}; STATS.winTiers = {};
      /* 处罚锁跨日保留，不自动解锁 */
      if (!STATS.lock) { STATS.cool = 0; STATS.level = 0; }
      log('DAY reset ' + t);
    }
  }
  function onRisk(level, reason) {
    STATS.risk++;
    STATS.level = level;
    if (level === 3) { STATS.lock = 1; STATS.cool = now() + 24 * 3600 * 1000; }
    else if (level === 2) STATS.cool = now() + 30 * 60 * 1000;
    LOG.push('TBFQ_RISK|L' + level + '|' + reason);
    log('RISK L' + level + ' ' + reason + ' -> ' + (level === 3 ? 'LOCK 24h' : 'cool 30min'));
    pending = null;
  }
  function scan(s, arr) {
    for (var i = 0; i < arr.length; i++) if (s.toLowerCase().indexOf(arr[i].toLowerCase()) >= 0) return arr[i];
    return '';
  }
  function pick(o, keys) {
    if (!o || typeof o !== 'object') return '';
    for (var i = 0; i < keys.length; i++) {
      var v = o[keys[i]];
      if (v !== undefined && v !== null) return String(v);
    }
    return '';
  }

  /* ===== 票据回传：捕获兑换请求完整URL，POST 青龙 env（默认关）===== */
  var lastCapture = 0;
  function captureTicket(url) {
    if (!CFG.capture || !url) return;
    var u = String(url);
    if (!/securitySet|benefit\.redeem|farm\.reward\.exchange|commonapi/i.test(u)) return;
    if (Date.now() - lastCapture < 3000) return;  // 防重复
    lastCapture = Date.now();
    var snap = {
      account: '', scene: /securitySet|commonapi|farm/i.test(u) ? 'sunfarm' : 'fuqi',
      url: u, ua: navigator.userAgent, referer: String(document.location.href || ''),
      cookie: document.cookie || '', ts: Math.floor(Date.now() / 1000)
    };
    var payload = {name: 'TBWG_TICKET_SNAPSHOT', value: JSON.stringify(snap), remarks: 'plugin-ticket'};
    try {
      fetch(CFG.qlHost + '/open/auth/token?client_id=' + CFG.qlClient + '&client_secret=' + CFG.qlSecret,
            {method: 'GET'})
        .then(function (r) { return r.json(); })
        .then(function (j) {
          var tok = j && j.data && j.data.token;
          if (!tok) return;
          return fetch(CFG.qlHost + '/open/envs', {
            method: 'POST',
            headers: {'Content-Type': 'application/json', 'Authorization': 'Bearer ' + tok},
            body: JSON.stringify(payload)
          });
        })
        .then(function () { log('TICKET captured -> ' + snap.scene + ' ' + u.slice(0, 70)); })
        .catch(function (e) { log('TICKET post err ' + String(e).slice(0, 60)); });
    } catch (e) {}
  }

  /* 只读响应观察：只看状态/业务字段，识别 DRAW_WIN 与风控 */
  function observe(text, url) {
    captureTicket(url);
    if (!text || text.length > 200000) return;
    var obj = null;
    try { obj = JSON.parse(text); } catch (e) {}
    var sig = obj ? [pick(obj, ['ret', 'errorCode', 'errorMsg', 'msg', 'code', 'status', 'resultStatus'])]
                  : [String(text).slice(0, 600)];
    if (obj && obj.data && typeof obj.data === 'object') {
      var rr = obj.data.redeemResult;
      if (rr && typeof rr === 'object') sig.push(pick(rr, ['status', 'code', 'desc', 'errorCode', 'errorMsg']));
    }
    var joined = sig.join(' ');
    if (scan(joined, L3)) { onRisk(3, scan(joined, L3)); return; }
    if (scan(joined, L2)) { onRisk(2, scan(joined, L2)); return; }
    if (/DRAW_WIN/.test(text)) {
      STATS.win++;
      var tier = pending && pending.tier ? pending.tier : 0;
      if (tier) STATS.winTiers[tier] = 1;
      log('DRAW_WIN 兑换成功 ' + (tier ? tier + '元 ' : '') + '累计' + STATS.win +
          ' | ' + String(url || '').slice(0, 60));
      pending = null;
    } else if (pending) {
      STATS.fail++;
      log('RESP no win ' + String(url || '').slice(0, 60));
      pending = null;
    }
  }

  /* 只读 hook：不改写请求/URL/Header/响应 */
  function hookFetch() {
    if (!window.fetch || window.__tbfqFetch) return;
    window.__tbfqFetch = 1;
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
    if (!window.XMLHttpRequest || window.__tbfqXHR) return;
    window.__tbfqXHR = 1;
    var oOpen = XMLHttpRequest.prototype.open, oSend = XMLHttpRequest.prototype.send;
    XMLHttpRequest.prototype.open = function (m, u) {
      this.__tbfqUrl = String(u || '');
      return oOpen.apply(this, arguments);
    };
    XMLHttpRequest.prototype.send = function () {
      var self = this;
      try {
        this.addEventListener('readystatechange', function () {
          if (self.readyState === 4) {
            try { observe(String(self.responseText || ''), self.__tbfqUrl); } catch (e) {}
          }
        });
      } catch (e) {}
      return oSend.apply(this, arguments);
    };
  }

  function visible(el) {
    if (!el || el.disabled) return false;
    var s = window.getComputedStyle(el);
    if (!s || s.display === 'none' || s.visibility === 'hidden' || parseFloat(s.opacity || '1') < 0.2) return false;
    var r = el.getBoundingClientRect();
    return r.width > 12 && r.height > 12 && r.top < window.innerHeight && r.bottom > 0;
  }
  function fuqiPage() {
    var href = String(location.href || '');
    var title = String(document.title || '');
    return FUQI_URL.test(href) || /福气兑换|红包兑换/.test(title);
  }
  function buttons() {
    var nodes = document.querySelectorAll('button,a,[role="button"],[class*="btn"],[class*="button"],span');
    var out = [];
    for (var i = 0; i < nodes.length && out.length < 30; i++) {
      var el = nodes[i];
      if (!visible(el)) continue;
      var txt = String(el.textContent || el.innerText || '').replace(/\s+/g, ' ').trim();
      if (txt.length < 2 || txt.length > 18 || !BTN.test(txt) || DENY.test(txt)) continue;
      if (/disabled|gray|grey|forbid/i.test(String(el.className || ''))) continue;
      var ctx = '', p = el;
      for (var k = 0; k < 4 && p; k++) { ctx += ' ' + String(p.textContent || ''); p = p.parentElement; }
      if (DENY.test(ctx.slice(0, 400))) continue;
      var mm = ctx.match(/(\d{1,3})\s*元/);
      var tier = mm ? parseInt(mm[1], 10) : 0;
      out.push({ el: el, tier: tier, txt: txt });
    }
    return out;
  }

  function runOnce() {
    ensureDay();
    if (!CFG.enabled || STATS.lock || STATS.cool > now()) return;
    if (!fuqiPage()) return;
    if (now() - lastAct < CFG.gap * 1000) return;
    if (pending) return; // 等上一笔响应，不连点
    /* 每账号每档位每天只抢一次：已成功的档位跳过 */
    var list = buttons();
    var picked = null;
    for (var i = 0; i < list.length; i++) {
      var t = list[i].tier;
      if (enabledTiers().indexOf(t) < 0) continue;
      if (STATS.winTiers[t]) continue;              // 该档今天已成功 -> 停
      if ((STATS.byTier[t] || 0) >= CFG.dailyCapPerTier) continue; // 该档已达每日上限
      picked = list[i]; break;
    }
    if (!picked) {
      var allDone = enabledTiers().every(function (t) { return STATS.winTiers[t] || (STATS.byTier[t] || 0) >= CFG.dailyCapPerTier; });
      if (allDone) log('ALL TIERS DONE for today, stop');
      return;
    }
    lastAct = now();
    STATS.byTier[picked.tier] = (STATS.byTier[picked.tier] || 0) + 1;
    STATS.click++;
    pending = { tier: picked.tier };
    log('CLICK ' + picked.tier + '元 "' + picked.txt + '" (page JS + baxia auto) ' +
        STATS.click + ' win=' + STATS.win);
    try { picked.el.click(); } catch (e) {
      pending = null; STATS.fail++; log('CLICK err ' + String(e));
    }
    setTimeout(function () {
      if (pending && pending.tier === picked.tier) {
        pending = null; STATS.fail++; log('NO RESP 6s');
      }
    }, 6000);
  }

  window.__tbfqSetConfig = function (json) {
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
      hookFetch(); hookXHR();
      if (changed) log('CFG ' + JSON.stringify(CFG));
    } catch (e) { log('CFG err ' + String(e)); }
  };
  window.__tbfqManual = function () {
    ensureDay();
    STATS.lock = 0; STATS.cool = 0;
    lastAct = 0; runOnce();
  };
  window.__tbfqClearLock = function () {
    STATS.lock = 0; STATS.cool = 0; STATS.level = 0;
    log('LOCK cleared by user (confirm 24-72h rest first)');
  };
  window.__tbfqUI = function () {
    ensureDay();
    var left = STATS.cool > now() ? Math.ceil((STATS.cool - now()) / 60000) : 0;
    return 'FQ=' + CFG.enabled + ' clk=' + STATS.click + ' win=' + STATS.win +
      ' L' + STATS.level + ' ' + (left ? 'cool' + left + 'm' : '') + (STATS.lock ? ' LOCK' : '');
  };
  window.__tbfqDrain = function () {
    ensureDay();
    var out = {
      log: LOG.slice(),
      stats: JSON.parse(JSON.stringify(STATS)),
      ui: window.__tbfqUI()
    };
    LOG = [];
    return JSON.stringify(out);
  };

  hookFetch(); hookXHR();
  setInterval(runOnce, 2000);
  log('TBFuqiRedeem JS installed | tiers=' + enabledTiers().join('/') + ' perTierCap=' + CFG.dailyCapPerTier);
})();
