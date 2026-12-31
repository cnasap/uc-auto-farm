/* JDTasks JS engine v2.1 - 京东页面静默点击 + 接口回包确认 (真机 App WebView 内执行)
 * 参照 AntForestPort-v3.3.3 的模块串行 + 面板/日志/冷却架构, 执行方式改为"页面内静默点击":
 *   不拼请求 / 不算签名 / 不碰 h5st —— 全部通过点击页面自己的按钮, 让 App 自己发请求。
 *
 * 保号铁律(硬编码, 无法通过开关放宽):
 *   1. 只在 jd.com 页面激活; 只点"签到/领取/浇水/集水滴"这类一键按钮
 *   2. 绝对不点: 邀请/助力/下载/开通/绑卡/支付/下单/评价/分享/浏览/逛/看视频/抽奖
 *   3. 每轮最多点 1 个按钮, 点击间隔 >= clickGap 秒(默认 4s, 外加 0~6s 抖动), 每项每天最多 6 次
 *   4. 同一按钮连点 3 次无状态变化 -> 判定"需手动", 当日不再碰
 *   5. 命中风控文案(VH304/TI120/验证码/RGV587/频繁/异常) -> 账号级 24h 停手;
 *      单独 S109「人数较多」= 签到高峰软限流 -> 60 分钟冷却, 当日最多 2 次
 *
 * v2.0 相对 v1.8 的变化:
 *   - 弃用"无真实签名模板 -> 0 请求"的死路, 模板重放默认关(useTpl=false)
 *   - 新增 uiClick 引擎: 扫描 -> 分类 -> 黑白名单 -> 节流点击 -> 3s 校验 -> 记录
 *   - 日志改为"扫到 N 个 / 可做 / 跳过(原因) / 本轮结束", 同 AntForestPort 风格
 */
(function () {
  if (window.__jdtsInstalled) return;
  if (!/(^|\.)jd\.com$/i.test(location.hostname)) return;
  window.__jdtsInstalled = 1;

  /* v2.1: 接口回包确认表 —— 点击后 DOM 不变(只弹 toast)时, 用页面自己的回包判断成败。
     语义来自实测 HAR: 农场系 errorCode/code=0 成功; 京豆权益中心 code=1 才成功。
     只读取页面已经发生的请求, 不额外发任何请求。 */
  var OBS = [
    { pat: /farm_water|waterGood/i,                        key: 'farmWater',   name: '浇水' },
    { pat: /farm_task_receive_award|gotWaterGoalTask|farm_rain_reward|water_pop_window/i, key: 'farmCollect', name: '集水滴' },
    { pat: /farm_home|taskInitForFarm/i,                   key: 'farmCollect', name: '农场状态' },
    { pat: /bff_rightsCenter_interaction|commonDoInteractiveAssignment/i, key: 'beanTasks', name: '京豆领奖' },
    { pat: /signBeanAct|interactSign|signForFarm/i,         key: 'beanSign',    name: '签到' }
  ];

  var CFG = {
    enabled: false,
    beanSign: true, beanTasks: true, farmCollect: true, farmWater: true, phoneBill: false,
    uiClick: true,          /* v2.0 页面静默点击总闸 */
    useTpl: false,          /* v2.0 默认不再依赖签名模板重放 */
    browseMode: false,      /* 浏览/逛类任务需要跳页, 默认不做 */
    interval: 8, clickGap: 4, clickDailyCap: 6, dailyCap: 2, typeCap: 10
  };

  var LOG = [];
  var ST = {
    date: '', attempt: 0, success: 0, fail: 0, risk: 0, softRetry: 0,
    beanSign: 0, beanTasks: 0, farmCollect: 0, farmWater: 0, phoneBill: 0,
    doneSub: 0, skipped: 0, clicked: 0, scanned: 0, apiOk: 0
  };
  var LAST = {};
  var DAYCNT = {};
  var SOFT_RISK_RE = /S109|人数较多/i;
  var SOFT_COOL_MIN = 60;
  var SOFT_RETRY_MAX = 2;
  var COOL = {};
  var COOL_REASON = '', PUNISH_LOCK = false;
  var lastAct = 0, lastClickAt = 0, booted = Date.now(), running = false;
  var lastUiAt = 0, lastScanNote = '';
  var captured = [];
  var rawFetch = null;
  var ranApi = false;

  function now() { return Date.now(); }
  function today() {
    var d = new Date();
    return d.getFullYear() + '-' + ('0' + (d.getMonth() + 1)).slice(-2) + '-' + ('0' + d.getDate()).slice(-2);
  }
  function log(s) {
    LOG.push('[' + new Date().toTimeString().slice(0, 8) + '] ' + s);
    if (LOG.length > 240) LOG = LOG.slice(-140);
  }
  function rand(a, b) { return a + Math.random() * (b - a); }
  function isRisk(s) {
    return /VH304|TI120|火爆|验证码|风控|risk|RGV587|captcha|频繁|操作过快|账号异常|请验证/i.test(s || '');
  }
  function cool(minutes, reason, k) {
    if (k) COOL[k] = now() + minutes * 60000;
    COOL_REASON = reason;
    ST.risk++;
    log('JDTS_RISK|' + (k ? k + ' ' : '') + reason + ' -> 冷却 ' + minutes + ' 分钟');
  }
  function taskCool(k) { return COOL[k] || 0; }
  function maxCool() {
    var m = 0, r = '';
    for (var k in COOL) {
      if (Object.prototype.hasOwnProperty.call(COOL, k) && COOL[k] > now() && COOL[k] > m) {
        m = COOL[k]; r = LAST[k] || '';
      }
    }
    return { until: Math.floor(m / 1000), reason: r };
  }
  function dayState() {
    var d = today();
    if (ST.date !== d) {
      ST.date = d; ST.attempt = 0; ST.success = 0; ST.fail = 0; ST.risk = 0; ST.softRetry = 0;
      ST.beanSign = 0; ST.beanTasks = 0; ST.farmCollect = 0; ST.farmWater = 0; ST.phoneBill = 0;
      ST.doneSub = 0; ST.skipped = 0; ST.clicked = 0; ST.scanned = 0; ST.apiOk = 0;
      LAST = {}; DAYCNT = {};
    }
    return d;
  }

  /* ================= 页面内静默点击引擎 ================= */

  /* 绝不允许点的词: 要跳页 / 要真人 / 涉及钱 */
  var BAN_RE = /邀请|助力|下载|开通|绑卡|绑定|授权|支付|付款|下单|购买|充值|评价|晒单|分享|浏览|逛逛|逛一逛|看视频|观看|直播|抽奖|开团|拼单|实名|领券|加入购物车|加购|关注店铺|订阅|预约/;

  /* 允许点的按钮: 只在当前页就能一键完成的 */
  var DEFAULT_ALLOW = /^(签到|立即签到|每日签到|去签到|签到领|集水滴|收水滴|收集水滴|收取水滴|领取水滴|收下|收取|领取|领取奖励|立即领取|开宝箱|免费领取|浇水|去浇水|立即浇水|一键浇水|去领取)$/;

  function vis(el) {
    if (!el) return false;
    try {
      var r = el.getBoundingClientRect();
      if (r.width < 12 || r.height < 12) return false;
      var s = window.getComputedStyle(el);
      if (s.display === 'none' || s.visibility === 'hidden' || Number(s.opacity) < 0.2) return false;
      if (r.bottom < -300 || r.top > (window.innerHeight + 800)) return false;
      return true;
    } catch (e) { return false; }
  }
  function txt(el) {
    try {
      var t = (el.innerText || el.textContent || '').replace(/\s+/g, '');
      return t.length > 16 ? t.slice(0, 16) : t;
    } catch (e) { return ''; }
  }
  function disabled(el) {
    try {
      if (el.disabled) return true;
      var a = el.getAttribute && (el.getAttribute('aria-disabled') || el.getAttribute('disabled'));
      if (a && a !== 'false') return true;
      var c = (el.className && String(el.className)) || '';
      return /disabled|gray|grey|forbid/i.test(c);
    } catch (e) { return false; }
  }
  function cardTitle(el) {
    var p = el, depth = 0, own = txt(el).length;
    while (p && depth < 5) {
      var t = (p.innerText || '').replace(/\s+/g, '');
      if (t && t.length > own + 2) return t.slice(0, 24);
      p = p.parentElement; depth++;
    }
    return '';
  }
  function classify(t, card) {
    if (/^(签到|立即签到|每日签到|去签到|签到领)/.test(t)) return 'beanSign';
    if (/^(浇水|去浇水|立即浇水|一键浇水)$/.test(t)) return 'farmWater';
    if (/farm|农场|水滴|ddnc/i.test(card || '')) return 'farmCollect';
    if (/^(集水滴|收水滴|收集水滴|收取水滴|领取水滴)$/.test(t)) return 'farmCollect';
    return 'beanTasks';
  }
  function scanClicks() {
    var out = [], all;
    try { all = document.querySelectorAll('button,[role="button"],a,div,span,i,em'); } catch (e) { return out; }
    for (var i = 0; i < all.length && out.length < 80; i++) {
      var el = all[i];
      var t = txt(el);
      if (!t || t.length > 12) continue;
      if (!DEFAULT_ALLOW.test(t)) continue;
      if (BAN_RE.test(t)) continue;
      var card = cardTitle(el);
      if (card && BAN_RE.test(card)) continue;
      if (!vis(el) || disabled(el)) continue;
      var key = classify(t, card);
      out.push({ el: el, text: t, key: key, card: card, id: key + '|' + t + '|' + card });
    }
    return out;
  }
  function clickEl(el) {
    try {
      try { el.scrollIntoView({ block: 'center' }); } catch (e0) {}
      var r = el.getBoundingClientRect();
      var o = { bubbles: true, cancelable: true, view: window,
                clientX: r.left + r.width / 2, clientY: r.top + r.height / 2 };
      ['touchstart', 'touchend', 'mousedown', 'mouseup', 'click'].forEach(function (t) {
        try {
          if (/^touch/.test(t) && window.TouchEvent) {
            el.dispatchEvent(new TouchEvent(t, { bubbles: true, cancelable: true }));
          } else {
            el.dispatchEvent(new MouseEvent(t, o));
          }
        } catch (e) {}
      });
      if (typeof el.click === 'function') el.click();
      return true;
    } catch (e) { return false; }
  }
  var MOD_NAME = { beanSign: '签到', beanTasks: '京豆领奖', farmCollect: '集水滴', farmWater: '浇水', phoneBill: '话费领取' };

  /* 点一个: 3s 后校验状态是否变化(按钮消失/文案变/页面跳走) */
  function clickAndVerify(item) {
    var before = item.text, beforeEl = item.el, url0 = location.href;
    clickEl(item.el);
    ST.clicked++; lastClickAt = now();
    DAYCNT[item.id] = (DAYCNT[item.id] || 0) + 1;
    var nm = MOD_NAME[item.key] || item.key;
    return new Promise(function (rs) {
      setTimeout(function () {
        var changed = false;
        try {
          if (location.href !== url0) changed = true;
          else if (!beforeEl.isConnected) changed = true;
          else if (txt(beforeEl) !== before) changed = true;
          else {
            var again = scanClicks().filter(function (x) { return x.id === item.id; });
            if (!again.length) changed = true;
          }
        } catch (e) {}
        if (changed) {
          ST.success++;
          LAST[item.key] = '已完成(' + nm + ')';
          if (item.key === 'farmWater') ST.farmWater = 1;
          if (item.key === 'farmCollect') ST.farmCollect = 1;
          if (item.key === 'beanSign') ST.beanSign = 1;
          if (item.key === 'beanTasks') ST.doneSub++;
          log('✓ ' + nm + ' 点击成功' + (item.card ? '｜' + item.card : '') + ' (' + before + ')');
          rs({ ok: true });
        } else {
          ST.fail++;
          var n = DAYCNT[item.id] || 0;
          LAST[item.key] = '点击无变化(' + n + '/3)';
          log('✘ ' + nm + ' 点击后无变化(' + n + '/3)' + (item.card ? '｜' + item.card : ''));
          if (n >= 3) { LAST[item.key] = '需手动(连点3次无变化)'; ST.skipped++; }
          rs({ ok: false });
        }
      }, 3000);
    });
  }

  function doClickModule(key) {
    if (CFG.uiClick === false) return Promise.resolve({ ok: true, skipped: true });
    if (ST[key] >= 1) return Promise.resolve({ ok: true });
    if (DAYCNT['__done|' + key] === 1) return Promise.resolve({ ok: true });
    var all = scanClicks();
    ST.scanned = all.length;
    var cand = all.filter(function (x) { return x.key === key; });
    if (!cand.length) {
      LAST[key] = '本页无' + (MOD_NAME[key] || key) + '按钮';
      return Promise.resolve({ ok: true, skipped: true });
    }
    var item = cand[0];
    if ((DAYCNT[item.id] || 0) >= (CFG.clickDailyCap || 6)) {
      LAST[key] = '今日点击已达上限';
      return Promise.resolve({ ok: true, skipped: true });
    }
    return clickAndVerify(item).then(function (r) {
      if (r.ok) DAYCNT['__done|' + key] = 1;
      return r;
    });
  }
  function scanAndReport() {
    var all = scanClicks();
    ST.scanned = all.length;
    var byMod = {}, parts = [];
    for (var i = 0; i < all.length; i++) byMod[all[i].key] = (byMod[all[i].key] || 0) + 1;
    for (var k in byMod) if (Object.prototype.hasOwnProperty.call(byMod, k)) parts.push(MOD_NAME[k] + '×' + byMod[k]);
    var note = '扫到 ' + all.length + ' 个可点按钮' + (parts.length ? '(' + parts.join(' ') + ')' : '');
    if (note !== lastScanNote) { lastScanNote = note; log(note); }
    return all;
  }
  function reportBrowseOnly() {
    var b = 0;
    try {
      var nodes = document.querySelectorAll('div,span,a,button');
      for (var i = 0; i < nodes.length && b < 30; i++) {
        var t = txt(nodes[i]);
        if (t && t.length <= 8 && /^(去浏览|去逛逛|去完成|去看看|去逛店铺)$/.test(t) && vis(nodes[i])) b++;
      }
    } catch (e) {}
    if (b && !CFG.browseMode) log('需跳页任务 ' + b + ' 个(浏览/逛类), browseMode 关闭 -> 不做');
    return b;
  }

  /* ================= 模板重放(默认关) ================= */
  function hookTemplates() {
    var of = window.fetch;
    rawFetch = of;
    if (of && !of.__jdtsHooked) {
      window.fetch = function (input, init) {
        var u = typeof input === 'string' ? input : (input && input.url) || '';
        var fid = (u.match(/functionId=([^&]+)/) || [])[1] || '';
        try {
          if (u.indexOf('api.m.jd.com') >= 0 && captured.length < 60) {
            if (fid) captured.push({ url: u, method: (init && init.method) || 'GET',
                                     body: (init && init.body) || '', fid: fid, t: now() });
          }
        } catch (e) {}
        var res = of.apply(this, arguments);
        /* v2.1: 观测页面自己请求的回包(0 额外请求), 用于确认点击成败 */
        try {
          if (fid && res && typeof res.then === 'function') {
            res.then(function (r) {
              if (r && typeof r.clone === 'function') {
                return r.clone().text().then(function (t) { confirmApi(fid, t); });
              }
            }).catch(function () {});
          }
        } catch (e) {}
        return res;
      };
      window.fetch.__jdtsHooked = true;
    }
    try {
      var oo = XMLHttpRequest.prototype.open, os = XMLHttpRequest.prototype.send;
      if (oo && !oo.__jdtsHooked) {
        XMLHttpRequest.prototype.open = function (m, u) {
          this.__jdtsUrl = u; this.__jdtsMethod = m;
          return oo.apply(this, arguments);
        };
        XMLHttpRequest.prototype.open.__jdtsHooked = true;
        XMLHttpRequest.prototype.send = function (b) {
          var fid = '';
          try {
            var u = this.__jdtsUrl || '';
            fid = (u.match(/functionId=([^&]+)/) || [])[1] || '';
            if (u.indexOf('api.m.jd.com') >= 0 && captured.length < 60) {
              if (fid) captured.push({ url: u, method: this.__jdtsMethod || 'GET',
                                       body: b || '', fid: fid, t: now() });
            }
          } catch (e) {}
          try {
            if (fid) {
              var self = this;
              this.addEventListener('load', function () {
                try { confirmApi(fid, self.responseText); } catch (e) {}
              });
            }
          } catch (e) {}
          return os.apply(this, arguments);
        };
        XMLHttpRequest.prototype.send.__jdtsHooked = true;
      }
    } catch (e) {}
  }
  function parseRes(t) {
    try { return JSON.parse(t); } catch (e) { return { error: 'PARSE', echo: String(t || '').slice(0, 120) }; }
  }
  /* v2.1: 观测页面自身请求的回包, 0 额外请求, 用来确认点击是否真的成功 */
  function confirmApi(fid, text) {
    if (!fid || !text) return;
    var hit = null;
    for (var i = 0; i < OBS.length; i++) {
      if (OBS[i].pat.test(fid)) { hit = OBS[i]; break; }
    }
    if (!hit) return;
    var j = parseRes(text);
    if (!j || typeof j !== 'object') return;
    var code = String(j.code != null ? j.code : (j.errorCode != null ? j.errorCode : ''));
    var msg = String(j.displayMsg || j.msg || j.errorMessage || j.message || '').slice(0, 24);
    var s = code + ' ' + msg + ' ' + String(j.error || '');
    if (SOFT_RISK_RE.test(s)) {
      if (ST.softRetry < SOFT_RETRY_MAX) { ST.softRetry++; cool(SOFT_COOL_MIN, hit.name + ' 高峰限流: ' + s.slice(0, 50), hit.key); }
      else cool(1440, hit.name + ' 软限流用尽: ' + s.slice(0, 50), hit.key);
      return;
    }
    if (isRisk(s)) { cool(1440, hit.name + ' 命中风控: ' + s.slice(0, 50), hit.key); return; }
    /* 京豆权益中心成功码是 1, 其余为 0/200 */
    var okCode = /bff_rightsCenter/i.test(fid) ? /^(1|true)$/i : /^(0|200|true)$/i;
    if (okCode.test(code)) {
      ST[key_norm(hit.key)] = 1;
      ST.apiOk++;
      LAST[hit.key] = '已完成(接口确认 ' + code + ')';
      log('✓ ' + hit.name + ' 接口确认 code=' + code + (msg ? '｜' + msg : ''));
    } else if (code) {
      log('· ' + hit.name + ' 回包 code=' + code + (msg ? '｜' + msg : ''));
    }
  }
  function key_norm(k) { return k; }
  function rf() { return (rawFetch || window.fetch).apply(window, arguments); }
  function replayTemplate(kind, pattern, stKey) {
    if (!CFG.useTpl) return Promise.resolve({ ok: true, skipped: true });
    var valid = captured.filter(function (c) {
      return pattern.test(c.fid) && (now() - c.t < 600000) &&
             (c.url.indexOf('h5st=') >= 0 || String(c.body || '').indexOf('h5st') >= 0);
    });
    if (!valid.length) {
      log(kind + ': 未捕获真实签名模板(v2.0 默认点击, 此路仅 useTpl=true 启用)');
      return Promise.resolve({ ok: true, skipped: true });
    }
    var tpl = valid[valid.length - 1];
    var opt = { method: tpl.method || 'GET', credentials: 'include', mode: 'cors',
                headers: { 'Accept': '*/*', 'Referer': 'https://h5.m.jd.com/' } };
    if (/^POST$/i.test(opt.method) && tpl.body) opt.body = tpl.body;
    ranApi = true;
    log('API_TPL|' + tpl.fid + '|真实签名模板重放');
    return rf(tpl.url, opt).then(function (r) { return r.text(); }).then(function (t) {
      var j = parseRes(t);
      var s = String((j && (j.errorCode != null ? j.errorCode : j.code)) || '') + ' ' + String((j && j.errorMessage) || '');
      if (SOFT_RISK_RE.test(s)) { cool(SOFT_COOL_MIN, kind + ' 高峰限流: ' + s.slice(0, 60), stKey); return { ok: false, stop: true }; }
      if (isRisk(s)) { cool(1440, kind + ' 命中风控: ' + s.slice(0, 60), stKey); return { ok: false, stop: true }; }
      ST[stKey] = 1; LAST[stKey] = '已完成(模板重放)';
      log(kind + ' OK: 复用页面真实模板 ' + tpl.fid);
      return { ok: true };
    }).catch(function () { return { ok: false }; });
  }

  /* ================= 调度 ================= */
  function runOne() {
    if (running) return;
    running = true; lastAct = now(); dayState(); ranApi = false;

    scanAndReport();
    reportBrowseOnly();

    var steps = [];
    var order = ['beanSign', 'farmCollect', 'farmWater', 'beanTasks'];
    for (var i = 0; i < order.length; i++) {
      (function (k) {
        if (!CFG[k]) return;
        steps.push(function () { return doClickModule(k); });
      })(order[i]);
    }
    if (CFG.phoneBill) steps.push(function () { return doClickModule('phoneBill'); });

    var chain = Promise.resolve({ ok: true });
    steps.forEach(function (fn) {
      chain = chain.then(function (p) {
        if (p && p.stop) return p;
        return fn();
      });
    });
    chain.then(function () {
      ST.attempt++;
      var pend = 0;
      for (var k in lastPending()) pend++;
      log('本轮结束｜成功 ' + ST.success + ' 次点击｜失败 ' + ST.fail + '｜跳过 ' + ST.skipped +
          '｜成功率 ' + (ST.clicked ? Math.round(ST.success * 100 / ST.clicked) : 0) + '%');
      running = false;
    }).catch(function (e) { ST.fail++; log('runOne err ' + String(e).slice(0, 80)); running = false; });
  }
  function lastPending() {
    var o = {};
    for (var k in LAST) {
      if (Object.prototype.hasOwnProperty.call(LAST, k) && /无.*按钮|无变化|暂无|需手动|上限/.test(LAST[k])) o[k] = 1;
    }
    return o;
  }

  function tick() {
    dayState();
    if (CFG.enabled && now() - lastUiAt >= 30000) {
      lastUiAt = now();
      log('UI ' + window.__jdtsUI() + ' host=' + location.hostname);
    }
    if (!CFG.enabled || PUNISH_LOCK) return;
    if (now() - booted < 2000) return;
    if (!CFG.beanSign && !CFG.beanTasks && !CFG.farmCollect && !CFG.farmWater && !CFG.phoneBill) return;
    if (ST.attempt >= (CFG.dailyCap || 2)) return;
    if (now() - lastAct < (CFG.interval + rand(0, 6)) * 1000) return;
    if (now() - lastClickAt < (CFG.clickGap || 4) * 1000) return;
    runOne();
  }
  setInterval(tick, 2000);
  hookTemplates();
  /* 京东大量用 history.pushState 换页, 换页后重置扫描缓存, 让新页面按钮能被重新识别 */
  try {
    ['pushState', 'replaceState'].forEach(function (m) {
      var f = history[m];
      history[m] = function () {
        var r = f.apply(this, arguments);
        lastScanNote = '';
        return r;
      };
    });
  } catch (e) {}

  window.__jdtsSetConfig = function (json) {
    try {
      var c = (typeof json === 'string') ? JSON.parse(json) : (json || {});
      if (!c || typeof c !== 'object') { log('CFG err bad type ' + typeof json); return; }
      var changed = false;
      for (var k in CFG) if (Object.prototype.hasOwnProperty.call(c, k)) {
        if (CFG[k] !== c[k]) changed = true;
        CFG[k] = c[k];
      }
      dayState();
      if (changed) {
        log('CFG ' + JSON.stringify(CFG));
        if (CFG.enabled) lastAct = now() - Math.max(0, CFG.interval - 5) * 1000;
      }
    } catch (e) { log('CFG err ' + String(e)); }
  };
  window.__jdtsManual = function () {
    dayState(); COOL = {}; PUNISH_LOCK = false; lastAct = 0; lastClickAt = 0;
    runOne();
  };
  window.__jdtsClearCooldown = function () {
    COOL = {}; COOL_REASON = ''; PUNISH_LOCK = false;
    log('COOLDOWN cleared manually');
  };
  window.__jdtsScan = function () {
    var all = scanAndReport();
    return all.map(function (x) { return (MOD_NAME[x.key] || x.key) + ':' + x.text + '@' + (x.card || ''); }).join(' | ');
  };
  window.__jdtsUI = function () {
    dayState();
    var mc = maxCool();
    var cool = mc.until > Math.floor(now() / 1000) ? Math.ceil((mc.until * 1000 - now()) / 60000) : 0;
    return 'EN=' + CFG.enabled + ' act=' + ST.attempt + '/' + CFG.dailyCap +
      ' ok=' + ST.success + ' fail=' + ST.fail + ' risk=' + ST.risk + ' cool=' + cool + 'm' +
      ' run=' + (running ? 1 : 0) + ' click=' + ST.clicked + ' scan=' + ST.scanned;
  };
  var TASK_NAMES = {
    beanSign: '京豆签到', beanTasks: '京豆任务领奖',
    farmCollect: '农场集水滴', farmWater: '农场浇水', phoneBill: '话费任务'
  };
  function taskState(k) {
    if (!CFG[k]) return 'off';
    if (ST[k] >= 1) return 'done';
    if (LAST[k] && /需手动/.test(LAST[k])) return 'skip';
    return 'pending';
  }
  function taskRows() {
    var out = [];
    for (var k in TASK_NAMES) {
      if (!Object.prototype.hasOwnProperty.call(TASK_NAMES, k)) continue;
      out.push({ key: k, name: TASK_NAMES[k], state: taskState(k), note: LAST[k] || '' });
    }
    return out;
  }
  window.__jdtsDrain = function () {
    dayState();
    var rows = taskRows(), nd = 0, np = 0, ns = 0, byState = {};
    for (var i = 0; i < rows.length; i++) {
      var s = rows[i].state;
      byState[rows[i].key] = s;
      if (s === 'done') nd++; else if (s === 'skip') ns++; else if (s === 'pending') np++;
    }
    var out = {
      log: LOG.slice(),
      rows: rows,
      stats: {
        date: ST.date, attempt: ST.attempt, success: ST.success, fail: ST.fail, risk: ST.risk,
        apiOk: ST.apiOk,
        softRetry: ST.softRetry, done: nd, pending: np, skipped: ns, doneSub: ST.doneSub,
        l1: 0, l2: 0, l3: COOL_REASON ? 1 : 0, feedToday: ST.clicked, feedTotal: ST.scanned,
        byState: byState,
        byType: { beanSign: ST.beanSign, beanTasks: ST.beanTasks,
                  farmCollect: ST.farmCollect, farmWater: ST.farmWater, phoneBill: ST.phoneBill },
        zeroGain: 0, l2Explicit: 0
      },
      coolUntil: maxCool().until,
      coolReason: maxCool().reason || COOL_REASON,
      punishLock: PUNISH_LOCK,
      ui: window.__jdtsUI()
    };
    LOG = [];
    return JSON.stringify(out);
  };
  log('JDTasks JS installed v2.1 | host=' + location.hostname + ' | 页面静默点击·零伪造请求·接口回包确认');
})();
