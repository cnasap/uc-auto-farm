/* JDTasks JS engine - 京东农场/京豆/话费 (真机 App WebView 内执行)
 * 参照 AntForestPort-v3.3.3: 设置面板每项任务独立开关, 保号优先
 * 协议源: /ql/scripts/shufflewzc_faker2_main/jd_daily.py (京豆明文接口)
 * 保号铁律:
 *   1. 只在 jd.com 页面激活, 用真机 WebView 自带 cookie/h5st 环境
 *   2. 不伪造浏览/点击埋点, 不抢兑/下单/评价/抽奖, 不绕滑块
 *   3. 每项任务每天最多 1 轮; 命中 VH304/TI120/验证码/风控即停 24h
 *      v1.3: 仅 S109/「人数较多」为签到高峰软限流 -> 60m 短冷却, 当日最多 2 次,
 *            用尽后转 24h 硬冷却; 其余风控门控完全不变
 *   4. v1.4: 京豆接口优先原样重放页面真实带 h5st 签名模板, 无模板才退回明文 api;
 *            同时输出每项任务状态(完成/未完成/跳过/未启用/冷却)供主面板展示
 *   5. 农场/话费默认关, 只复用当前页面真实捕获到的请求模板, 无模板则 0 请求
 */
(function () {
  if (window.__jdtsInstalled) return;
  if (!/(^|\.)jd\.com$/i.test(location.hostname)) return;
  window.__jdtsInstalled = 1;

  var API = 'https://api.m.jd.com/client.action';
  var CFG = {
    enabled: false, beanSign: true, beanTasks: true,
    farmCollect: false, farmFert: false, phoneBill: false,
    interval: 8, dailyCap: 2, typeCap: 10
  };
  var LOG = [];
  var ST = { date: '', attempt: 0, success: 0, fail: 0, risk: 0, softRetry: 0,
             beanSign: 0, beanTasks: 0, farmCollect: 0, farmFert: 0, phoneBill: 0,
             doneSub: 0, skipped: 0 };
  var LAST = {};   /* v1.4: 每项任务最近一次状态说明, 供主面板展示 */
  var SOFT_RISK_RE = /S109|人数较多/i;   /* v1.3: 签到高峰软限流, 非黑号/封禁 */
  var SOFT_COOL_MIN = 60;                /* 短冷却 60 分钟 */
  var SOFT_RETRY_MAX = 2;                /* 当日最多 2 次软重试, 用尽转 24h */
  var COOL_UNTIL = 0, COOL_REASON = '', PUNISH_LOCK = false;
  var lastAct = 0, booted = Date.now(), running = false;
  var lastUiAt = 0;   /* v1.2：30s 低频 UI 心跳，便于判断前台是否真正活跃 */
  var captured = [];   /* 页面真实请求模板 (含 h5st), 只记录不篡改 */
  var rawFetch = null; /* v1.4: 保存未 hook 的原始 fetch, 避免本引擎明文请求污染 captured */

  function now() { return Date.now(); }
  function today() {
    var d = new Date();
    return d.getFullYear() + '-' + ('0' + (d.getMonth() + 1)).slice(-2) + '-' + ('0' + d.getDate()).slice(-2);
  }
  function log(s) {
    LOG.push('[' + new Date().toTimeString().slice(0, 8) + '] ' + s);
    if (LOG.length > 200) LOG = LOG.slice(-120);
  }
  function rand(a, b) { return a + Math.random() * (b - a); }
  function isRisk(s) {
    return /VH304|TI120|火爆|人数较多|验证码|风控|risk|RGV587|captcha|频繁|操作过快/i.test(s || '');
  }
  function cool(minutes, reason) {
    COOL_UNTIL = now() + minutes * 60000;
    COOL_REASON = reason;
    ST.risk++;
    log('JDTS_RISK|' + reason + ' -> 冷却 ' + minutes + ' 分钟');
  }
  function dayState() {
    var d = today();
      if (ST.date !== d) {
        ST.date = d; ST.attempt = 0; ST.success = 0; ST.fail = 0; ST.risk = 0; ST.softRetry = 0;
        ST.beanSign = 0; ST.beanTasks = 0; ST.farmCollect = 0; ST.farmFert = 0; ST.phoneBill = 0;
        ST.doneSub = 0; ST.skipped = 0; LAST = {};
      }
    return d;
  }
  function uuid() {
    var s = '', cs = '0123456789abcdef';
    for (var i = 0; i < 16; i++) s += cs.charAt(Math.floor(Math.random() * 16));
    return s;
  }

  /* 记录页面真实请求模板(含 h5st 签名), 供农场/话费页内安全复用 */
  function hookTemplates() {
    var of = window.fetch;
    rawFetch = of;
    if (of && !of.__jdtsHooked) {
      window.fetch = function (input, init) {
        try {
          var u = typeof input === 'string' ? input : (input && input.url) || '';
          if (u.indexOf('api.m.jd.com') >= 0 && captured.length < 40) {
            var fid = (u.match(/functionId=([^&]+)/) || [])[1] || '';
            if (fid) captured.push({ url: u, method: (init && init.method) || 'GET',
                                     body: (init && init.body) || '', fid: fid, t: now() });
          }
        } catch (e) {}
        return of.apply(this, arguments);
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
          try {
            var u = this.__jdtsUrl || '';
            if (u.indexOf('api.m.jd.com') >= 0 && captured.length < 40) {
              var fid = (u.match(/functionId=([^&]+)/) || [])[1] || '';
              if (fid) captured.push({ url: u, method: this.__jdtsMethod || 'GET',
                                       body: b || '', fid: fid, t: now() });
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
  function rf() { return (rawFetch || window.fetch).apply(window, arguments); }

  /* v1.4: 优先原样重放本页真实带 h5st 签名的请求模板(无伪造/无篡改);
     无模板才退回 jd_daily.py 明文格式, 并打完整响应诊断供排障。 */
  function api(fid, body) {
    var tpl = null;
    for (var i = captured.length - 1; i >= 0; i--) {
      var c = captured[i];
      if (c.fid === fid && (now() - c.t < 600000) &&
          (c.url.indexOf('h5st=') >= 0 || String(c.body || '').indexOf('h5st') >= 0)) {
        tpl = c; break;
      }
    }
    if (tpl) {
      var opt = { method: tpl.method || 'GET', credentials: 'include', mode: 'cors',
                  headers: { 'Accept': '*/*', 'Referer': 'https://h5.m.jd.com/' } };
      if (/^POST$/i.test(opt.method) && tpl.body) opt.body = tpl.body;
      log('API_TPL|' + fid + '|真实签名模板重放');
      return rf(tpl.url, opt).then(function (r) { return r.text(); }).then(parseRes)
        .catch(function (e) { return { error: String(e).slice(0, 80) }; });
    }
    var p = {
      functionId: fid, appid: 'ld', client: 'android', clientVersion: '11.0.0',
      networkType: 'wifi', osVersion: '31', uuid: uuid(), timestamp: String(now())
    };
    var url = API + '?' + Object.keys(p).map(function (k) {
      return encodeURIComponent(k) + '=' + encodeURIComponent(p[k]);
    }).join('&');
    return rf(url, {
      method: 'POST', credentials: 'include', mode: 'cors',
      headers: { 'Content-Type': 'application/x-www-form-urlencoded; charset=UTF-8',
                 'Accept': '*/*', 'Referer': 'https://h5.m.jd.com/' },
      body: 'body=' + encodeURIComponent(JSON.stringify(body)) + '&build=167728'
    }).then(function (r) { return r.text(); }).then(parseRes)
      .catch(function (e) { return { error: String(e).slice(0, 80) }; });
  }
  function handleRes(j, tag) {
    var code = String(j && (j.errorCode != null ? j.errorCode : (j.code != null ? j.code : '')) || '');
    var s = code + ' ' + String(j && (j.errorMessage || '')) +
            ' ' + String(j && (j.error || '')) + ' ' + String(j && (j.echo || ''));
    /* v1.4: 非成功响应留完整诊断, 便于区分签名失效/高峰限流/真风控 */
    if (s.trim() && (code !== '0' && code !== '200' && !/^success$/i.test(code) || (j && j.error))) {
      log('API_DIAG|' + tag + '|' + s.slice(0, 120));
    }
    /* v1.3: S109/「人数较多」单独走短冷却, 且当日最多 2 次; 用尽按硬风控 24h 停手 */
    if (SOFT_RISK_RE.test(s)) {
      if (ST.softRetry >= SOFT_RETRY_MAX) {
        cool(1440, tag + ' 高峰软限流已用尽(当日' + ST.softRetry + '/' + SOFT_RETRY_MAX + '): ' + s.slice(0, 70));
        return true;
      }
      ST.softRetry++;
      cool(SOFT_COOL_MIN, tag + ' 高峰限流(软冷却' + SOFT_COOL_MIN + 'm, 当日' +
           ST.softRetry + '/' + SOFT_RETRY_MAX + '): ' + s.slice(0, 70));
      return true;
    }
    if (isRisk(s)) { cool(1440, tag + ' 命中风控: ' + s.slice(0, 70)); return true; }
    return false;
  }

  function doBeanSign() {
    if (ST.beanSign >= 1) { log('京豆签到: 今日已执行, 跳过'); return Promise.resolve({ ok: true }); }
    return api('signBeanIndex', { flag: 'cp_sign', version: 2, channel: '签到领京豆' }).then(function (j) {
      if (handleRes(j, 'signBeanIndex')) return { ok: false, stop: true };
      return api('signBeanAct', { flag: 'cp_sign', version: 2, channel: '签到领京豆' }).then(function (a) {
        if (handleRes(a, 'signBeanAct')) return { ok: false, stop: true };
        ST.beanSign = 1;
        var d = a.data || {};
        LAST.beanSign = '已完成';
        log('京豆签到 OK: ' + (d.beanNum || d.message || '已签到'));
        return { ok: true };
      });
    });
  }

  function doBeanTasks() {
    if (ST.beanTasks >= 1) { log('京豆任务: 今日已执行, 跳过'); return Promise.resolve({ ok: true }); }
    return api('beanHomeIconDoTask', { flag: '0', viewChannel: 'myjd' }).then(function (r1) {
      if (handleRes(r1, 'beanHomeIconDoTask')) return { ok: false, stop: true };
      return new Promise(function (res) { setTimeout(res, rand(2000, 4000)); });
    }).then(function (p) {
      if (p && p.stop) return p;
      return api('beanHomeIconDoTask', { flag: '1', viewChannel: 'AppHome' });
    }).then(function (r2) {
      if (!r2 || r2.stop) return r2 || { ok: false };
      if (handleRes(r2, 'beanHomeIconDoTask')) return { ok: false, stop: true };
      return api('beanTaskList', { viewChannel: 'AppHome', beanVersion: 1 });
    }).then(function (res) {
      if (!res || res.stop) return res || { ok: false };
      if (handleRes(res, 'beanTaskList')) return { ok: false, stop: true };
      var tasks = ((res.data || {}).taskInfos) || [];
      log('京豆任务列表: ' + tasks.length + ' 项');
      var done = 0, maxSub = Math.min(CFG.typeCap || 10, 10);
      var chain = Promise.resolve();
      for (var i = 0; i < tasks.length && done < maxSub; i++) {
        (function (t) {
          chain = chain.then(function () {
            if (done >= maxSub || COOL_UNTIL > now()) return;
            if ((t.times || 0) >= (t.maxTimes || 1)) return;
            var subs = t.subTaskVOS || [];
            for (var j = 0; j < subs.length; j++) {
              var sub = subs[j];
              if (sub.status !== 1 || !sub.taskToken) continue;
              var token = sub.taskToken;
              return api('beanDoTask', { actionType: 1, taskToken: token }).then(function (r) {
                if (handleRes(r, 'beanDoTask')) return { stop: true };
                var wait = (t.taskType === 8 || t.taskType === 9)
                  ? Math.min(t.waitDuration || 5, 15) * 1000 + rand(1000, 3000) : rand(500, 1500);
                return new Promise(function (rs) { setTimeout(rs, wait); }).then(function () {
                  return api('beanDoTask', { actionType: 0, taskToken: token });
                }).then(function (r0) {
                  if (handleRes(r0, 'beanDoTask')) return { stop: true };
                  done++; ST.doneSub++;
                  log('京豆任务 OK: ' + (t.taskName || '?'));
                });
              }).then(function (x) {
                return new Promise(function (rs) { setTimeout(rs, rand(CFG.interval * 1000, CFG.interval * 1000 + 4000)); })
                  .then(function () { return x; });
              });
            }
          });
        })(tasks[i]);
      }
      return chain.then(function () {
        ST.beanTasks = 1;
        LAST.beanTasks = done > 0 ? ('完成 ' + done + ' 项') : '跳过(无可领)';
        if (done === 0) ST.skipped++;
        log('京豆任务扫描结束, 完成 ' + done + ' 项 (上限 ' + maxSub + ')');
        return { ok: true };
      });
    });
  }

  /* 农场/话费: 只复用当前页面真实捕获到的请求模板, 不伪造 h5st */
  function replayTemplate(kind, pattern, stKey) {
    if (ST[stKey] >= 1) { log(kind + ': 今日已执行, 跳过'); return Promise.resolve({ ok: true }); }
    var valid = captured.filter(function (c) {
      return pattern.test(c.fid) && (now() - c.t < 600000) && /^GET$/i.test(c.method);
    });
    if (!valid.length) {
      log(kind + ': 当前页面未捕获到可用的真实请求模板, 0 请求跳过');
      ST[stKey] = 1; ST.skipped++;
      LAST[stKey] = '跳过(无模板)';
      return Promise.resolve({ ok: true, skipped: true });
    }
    var tpl = valid[valid.length - 1];
    return rf(tpl.url, { method: 'GET', credentials: 'include', mode: 'cors' })
      .then(function (r) { return r.text(); }).then(function (t) {
        try { var j = JSON.parse(t); if (handleRes(j, kind)) return { ok: false, stop: true }; } catch (e) {}
        ST[stKey] = 1;
        LAST[stKey] = '已完成';
        log(kind + ' OK: 复用页面真实模板 ' + tpl.fid);
        return { ok: true };
      }).catch(function (e) { return { ok: false }; });
  }
  function doFarmCollect() {
    return replayTemplate('农场集肥料', /fertil|collect|farm|harvest|water/i, 'farmCollect');
  }
  function doFarmFert() {
    /* 施肥是写动作, 只复用明确 fertilize/apply 模板且仅 1 次, 默认关 */
    return replayTemplate('农场施肥', /fertiliz|applyfertil|usefertil/i, 'farmFert');
  }
  function doPhoneBill() {
    return replayTemplate('话费任务', /dwapp|charge|phonebill|exchange/i, 'phoneBill');
  }

  function runOne() {
    if (running) return;
    running = true; lastAct = now(); dayState(); ST.attempt++;
    var chain = Promise.resolve({ ok: true });
    if (CFG.beanSign) chain = chain.then(function (p) { return p && p.stop ? p : doBeanSign(); });
    if (CFG.beanTasks) chain = chain.then(function (p) { return p && p.stop ? p : doBeanTasks(); });
    if (CFG.farmCollect) chain = chain.then(function (p) { return p && p.stop ? p : doFarmCollect(); });
    if (CFG.farmFert) chain = chain.then(function (p) { return p && p.stop ? p : doFarmFert(); });
    if (CFG.phoneBill) chain = chain.then(function (p) { return p && p.stop ? p : doPhoneBill(); });
    chain.then(function (p) {
      if (p && p.ok) ST.success++; else ST.fail++;
    }).catch(function (e) { ST.fail++; log('runOne err ' + String(e).slice(0, 80)); })
      .then(function () { running = false; });
  }

  function tick() {
    dayState();
    /* v1.2: 30s 低频心跳，只打日志不改任何状态；冷却/熔断时也能看出 act/ok/fail/cool */
    if (CFG.enabled && now() - lastUiAt >= 30000) {
      lastUiAt = now();
      log('UI ' + window.__jdtsUI());
    }
    if (!CFG.enabled || PUNISH_LOCK || COOL_UNTIL > now()) return;
    if (now() - booted < 2000) return;   /* v1.2: 首轮缓冲 6s -> 2s，前台十秒内即可触发首轮 */
    if (!CFG.beanSign && !CFG.beanTasks && !CFG.farmCollect && !CFG.farmFert && !CFG.phoneBill) return;
    if (ST.attempt >= (CFG.dailyCap || 2)) return;
    if (now() - lastAct < (CFG.interval + rand(0, 6)) * 1000) return;
    runOne();
  }
  setInterval(tick, 2000);
  hookTemplates();

  window.__jdtsSetConfig = function (json) {
    try {
      /* 原生侧两种传参都兼容: JSON 字符串字面量 或 JSON 对象字面量。
         旧版传对象字面量时 JSON.parse 会收到 "[object Object]"，导致配置永远传不进来。 */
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
        /* 只在配置真正变化时拉近 lastAct；pump 每 2s 会重复下发配置，
           若每次都重置 lastAct，tick 的 (interval + rand) 间隔永远不满足 -> 任务永不执行。 */
        if (CFG.enabled) lastAct = now() - Math.max(0, CFG.interval - 5) * 1000;
      }
    } catch (e) { log('CFG err ' + String(e)); }
  };
  window.__jdtsManual = function () {
    dayState(); COOL_UNTIL = 0; PUNISH_LOCK = false; lastAct = 0;
    runOne();
  };
  window.__jdtsClearCooldown = function () {
    COOL_UNTIL = 0; COOL_REASON = ''; PUNISH_LOCK = false;
    log('COOLDOWN cleared manually');
  };
  window.__jdtsUI = function () {
    dayState();
    var cool = COOL_UNTIL > now() ? Math.ceil((COOL_UNTIL - now()) / 60000) : 0;
    return 'EN=' + CFG.enabled + ' act=' + ST.attempt + '/' + CFG.dailyCap +
      ' ok=' + ST.success + ' fail=' + ST.fail + ' risk=' + ST.risk + ' cool=' + cool + 'm' +
      ' run=' + (running ? 1 : 0) + ' soft=' + ST.softRetry + '/' + SOFT_RETRY_MAX;
  };
  var TASK_NAMES = {
    beanSign: '京豆每日签到', beanTasks: '京豆任务扫描',
    farmCollect: '农场集肥料', farmFert: '农场施肥', phoneBill: '话费任务'
  };
  function taskState(k) {
    if (!CFG[k]) return 'off';
    if (COOL_UNTIL > now()) return 'cool';
    if (ST[k] >= 1) return (LAST[k] && LAST[k].indexOf('跳过') >= 0) ? 'skip' : 'done';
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
      stats: { date: ST.date, attempt: ST.attempt, success: ST.success, fail: ST.fail, risk: ST.risk,
               softRetry: ST.softRetry, done: nd, pending: np, skipped: ns, doneSub: ST.doneSub,
               l1: 0, l2: 0, l3: COOL_REASON ? 1 : 0, feedToday: ST.beanSign + ST.beanTasks,
               feedTotal: 0, byState: byState,
               byType: { beanSign: ST.beanSign, beanTasks: ST.beanTasks,
               farmCollect: ST.farmCollect, farmFert: ST.farmFert, phoneBill: ST.phoneBill },
               zeroGain: 0, l2Explicit: 0 },
      coolUntil: Math.floor(COOL_UNTIL / 1000),
      coolReason: COOL_REASON,
      punishLock: PUNISH_LOCK,
      ui: window.__jdtsUI()
    };
    LOG = [];
    return JSON.stringify(out);
  };
  log('JDTasks JS installed | host=' + location.hostname + ' | 保号优先, 总开关默认关');
})();
