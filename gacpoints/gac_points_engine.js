/* GACPoints JS engine - 广汽传祺每日签到 + 积分任务 (真机 WebView 内执行)
 * 协议源: /ql/scripts/chuanqi/gacmotor_signin.py + next.gacmotor.com H5 主包
 * 保号铁律:
 *   1. 只在 next.gacmotor.com 页面激活, 真机 WebView 内发请求(自带设备指纹/风控环境)
 *   2. 不模拟浏览/点击埋点(pointReport), 不自动抽奖/发帖/评论(会扣G豆), 不绕滑块
 *   3. 中/高风险直接跳过并冷却 24h; 只在服务端明确可领时执行幂等领取
 *   4. 低频(默认 8s + 抖动), 每日上限 20 次
 */
(function () {
  if (window.__gacpInstalled) return;
  if (!/next\.gacmotor\.com/i.test(location.hostname)) return;
  window.__gacpInstalled = 1;

  var BASE = 'https://next.gacmotor.com/app';
  /* 签到主体在 ObjC 侧(打开 APP 即静默执行); JS 仅负责 token 暴露与可选积分任务 */
  var CFG = { enabled: false, sign: false, points: false, blind: false, interval: 8, dailyCap: 20 };
  var LOG = [];
  var STATS = { date: '', attempt: 0, success: 0, fail: 0, risk: 0, feedToday: 0, signOk: 0, pointsOk: 0 };
  var COOL_UNTIL = 0, COOL_REASON = '', PUNISH_LOCK = false;
  var lastAct = 0, booted = Date.now(), authFail = 0, running = false;
  var TOKEN = '', DEVICE_ID = '';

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
  function ensureDay() {
    var d = today();
    if (STATS.date !== d) { STATS.date = d; STATS.attempt = 0; STATS.success = 0; STATS.fail = 0;
      STATS.risk = 0; STATS.feedToday = 0; STATS.signOk = 0; STATS.pointsOk = 0; }
  }
  function cool(minutes, reason) {
    COOL_UNTIL = now() + minutes * 60000;
    COOL_REASON = reason;
    STATS.risk++;
    log('GACP_RISK|' + reason + ' -> 冷却 ' + minutes + ' 分钟');
  }

  /* 从真机 WebView 环境提取 accessToken; 设备ID按设备稳定生成, 不硬编码共用 */
  function getDeviceId() {
    if (DEVICE_ID) return DEVICE_ID;
    try {
      DEVICE_ID = localStorage.getItem('gacp_deviceId') || '';
      if (!DEVICE_ID) {
        var s = '';
        var cs = 'abcdef0123456789';
        for (var i = 0; i < 20; i++) s += cs.charAt(Math.floor(Math.random() * cs.length));
        DEVICE_ID = s;
        localStorage.setItem('gacp_deviceId', DEVICE_ID);
      }
    } catch (e) { DEVICE_ID = 'gacp' + String(Math.floor(Math.random() * 1e12)); }
    return DEVICE_ID;
  }
  function findToken() {
    if (TOKEN) return TOKEN;
    var keys = ['accessToken', 'apptoken', 'token', 'GAC_ACCESS_TOKEN', 'gac_accessToken', 'gacmotor_at'];
    try {
      for (var i = 0; i < keys.length; i++) {
        var v = localStorage.getItem(keys[i]);
        if (v && v.length > 20) { TOKEN = v; return TOKEN; }
      }
      for (var j = 0; j < keys.length; j++) {
        var v2 = sessionStorage.getItem(keys[j]);
        if (v2 && v2.length > 20) { TOKEN = v2; return TOKEN; }
      }
      var m = document.cookie.match(/(?:accessToken|apptoken|token)=([^;]+)/i);
      if (m && m[1].length > 20) { TOKEN = decodeURIComponent(m[1]); return TOKEN; }
      var s = JSON.stringify(window);
      for (var k = 0; k < keys.length; k++) {
        var rx = new RegExp('"' + keys[k] + '"\\s*:\\s*"([A-Za-z0-9._-]{24,})"');
        var mm = s.match(rx);
        if (mm) { TOKEN = mm[1]; return TOKEN; }
      }
    } catch (e) {}
    return '';
  }
  function headers(withJson) {
    var h = {
      'version': '6.2.4', 'terminalVersion': '6.0.14', 'terminal': 'H5',
      'platformNo': 'iOS', 'deviceId': getDeviceId(), 'dealerapptoken': '',
      'x-app-header': '', 'Accept': '*/*', 'Accept-Language': 'zh-CN,zh-Hans;q=0.9'
    };
    var t = findToken();
    if (t) { h['apptoken'] = t; h['token'] = t; window.__gacpToken = t; }
    if (withJson) h['Content-Type'] = 'application/json';
    return h;
  }
  function riskText(s) {
    return /RGV587|USER_VALIDATE|captcha|x5sec|被挤爆|异常G豆回收|高频|频繁/i.test(s || '');
  }
  function api(method, path, body) {
    var url = BASE + path;
    var opt = { method: method, headers: headers(!!body), credentials: 'include', mode: 'cors' };
    if (body) opt.body = JSON.stringify(body);
    return fetch(url, opt).then(function (r) {
      return r.text();
    }).then(function (txt) {
      try { return JSON.parse(txt); } catch (e) { return { resultCode: 'PARSE', resultMsg: txt.slice(0, 80) }; }
    }).catch(function (e) { return { resultCode: 'NET', resultMsg: String(e).slice(0, 80) }; });
  }
  function handleRisk(j, tag) {
    var s = String(j && (j.resultCode || '')) + ' ' + String(j && (j.resultMsg || ''));
    if (/E4000022|E4000021|登录|TOKEN_INVALID/i.test(s)) {
      authFail++;
      log('AUTH invalid (' + tag + '), 停止写请求, 需真机重新登录: ' + s.slice(0, 70));
      if (authFail >= 2) cool(120, 'AUTH_INVALID');
      return true;
    }
    if (riskText(s)) { cool(1440, tag + ' 命中风控: ' + s.slice(0, 70)); return true; }
    return false;
  }

  /* 1. 每日签到: 对齐真机 JS 的 getRiskLevelCommon(GET) + submitHc({captchaId,lastReq}) */
  function doSign() {
    return api('GET', '/app-api/sign/signStatus').then(function (j) {
      if (handleRisk(j, 'signStatus')) return { ok: false, stop: true };
      if (String(j.resultCode) !== '0') { log('signStatus err ' + j.resultCode + ' ' + j.resultMsg); return { ok: false }; }
      if (j.data === true) { log('每日签到: 今日已签到, 跳过'); return { ok: true, skipped: true }; }
      return api('GET', '/app-api/common/hcRiskControl/getRiskLevelCommon?eventId=signIn').then(function (rj) {
        if (handleRisk(rj, 'getRiskLevelCommon')) return { ok: false, stop: true };
        var rd = rj.data || {};
        var lv = String(rd.riskLevel || '');
        if (String(rj.resultCode) !== '0' || !rd.requestId) {
          log('风控接口异常 ' + rj.resultCode + ' ' + rj.resultMsg); return { ok: false };
        }
        if (lv === 'highRiskLevel' || lv === 'mediumRiskLevel') {
          cool(1440, '签到命中 ' + lv + ' (不绕滑块/不硬刷)'); return { ok: false, stop: true };
        }
        return api('POST', '/app-api/sign/submitHc', {
          captchaId: rd.captchaId || '', lastReq: rd.requestId
        }).then(function (sj) {
          if (handleRisk(sj, 'submitHc')) return { ok: false, stop: true };
          var sd = sj.data;
          return api('GET', '/app-api/sign/signStatus').then(function (v) {
            var ok = String(sj.resultCode) === '0' && sd && v && v.data === true;
            if (ok) {
              STATS.signOk++;
              log('每日签到 OK: 连续' + (sd.dayCount || '?') + '天, 奖励+' + (sd.operationValue || '?') + 'G豆 (真机WebView)');
              return { ok: true, gain: Number(sd.operationValue || 0) };
            }
            log('每日签到失败: ' + sj.resultCode + ' ' + sj.resultMsg + ' verified=' + !!(v && v.data));
            return { ok: false };
          });
        });
      });
    });
  }

  /* 2. 积分/会员任务: 只读取并领取明确可领的, 绝不伪造浏览/点击/下单埋点 */
  function doPoints() {
    return api('POST', '/app-api/userGrade/getMemberTaskList', {}).then(function (j) {
      if (handleRisk(j, 'getMemberTaskList')) return { ok: false, stop: true };
      var list = (j && j.data) || [];
      var claimable = 0;
      for (var i = 0; i < list.length; i++) {
        var t = list[i] || {};
        var st = String(t.status || t.taskStatus || '').toUpperCase();
        if (st === 'AWARDING' || st === 'CAN_RECEIVE' || st === 'RECEIVABLE') claimable++;
      }
      log('会员/积分任务 ' + list.length + ' 项, 可领取 ' + claimable + ' 项 (仅幂等领取, 不模拟行为)');
      if (claimable > 0) {
        log('发现可领取积分任务, 需真机任务中心确认领取入口 (避免误触发扣豆埋点)');
      }
      return { ok: true, info: 'tasks=' + list.length + ',claimable=' + claimable };
    });
  }

  /* 3. 盲盒签到活动只读查询 */
  function doBlind() {
    return api('GET', '/activity/api/blindSignActivity/getActivity').then(function (j) {
      if (handleRisk(j, 'blindSignActivity')) return { ok: false, stop: true };
      var a = j.data || {};
      log('盲盒签到活动: ' + (a.activityName || '无') + ' ' + ((a.beginTime || '').slice(0, 10)) + '~' + ((a.endTime || '').slice(0, 10)));
      return { ok: true };
    });
  }

  function runOne() {
    if (running) return;
    running = true;
    lastAct = now();
    ensureDay();
    STATS.attempt++;
    var chain = Promise.resolve({ ok: true });
    if (CFG.sign) chain = chain.then(function (p) { return p.stop ? p : doSign(); });
    if (CFG.points) chain = chain.then(function (p) { return p.stop ? p : doPoints(); });
    if (CFG.blind) chain = chain.then(function (p) { return p.stop ? p : doBlind(); });
    chain.then(function (p) {
      if (p && p.gain) { STATS.feedToday += p.gain; STATS.success++; }
      else if (p && p.ok) STATS.success++;
      else STATS.fail++;
    }).catch(function (e) { STATS.fail++; log('runOne err ' + String(e).slice(0, 80)); })
      .then(function () { running = false; });
  }

  function tick() {
    ensureDay();
    if (!CFG.enabled) return;
    if (PUNISH_LOCK || COOL_UNTIL > now() || authFail >= 2) return;
    if (now() - booted < 6000) return;
    if (STATS.attempt >= CFG.dailyCap) return;
    if (now() - lastAct < (CFG.interval + rand(0, 6)) * 1000) return;
    runOne();
  }
  setInterval(tick, 2000);

  window.__gacpSetConfig = function (json) {
    try {
      /* 原生侧两种传参都兼容: JS 字符串字面量 或 JSON 对象字面量。
         旧版传对象字面量时 JSON.parse 收到 "[object Object]" -> CFG err 刷屏且配置不生效。 */
      var c = (typeof json === 'string') ? JSON.parse(json) : (json || {});
      if (!c || typeof c !== 'object') { log('CFG err bad type ' + typeof json); return; }
      var changed = false;
      for (var k in CFG) if (Object.prototype.hasOwnProperty.call(c, k)) {
        if (CFG[k] !== c[k]) changed = true;
        CFG[k] = c[k];
      }
      ensureDay();
      if (changed) {
        log('CFG ' + JSON.stringify(CFG));
        /* 只在配置真正变化时拉近 lastAct；pump 每 2s 重复下发配置，
           若每次都重置，tick 的 (interval + rand) 间隔永远不满足 -> 任务永不执行。 */
        if (CFG.enabled) { findToken(); lastAct = now() - Math.max(0, CFG.interval - 5) * 1000; }
      }
    } catch (e) { log('CFG err ' + String(e)); }
  };
  window.__gacpManual = function () {
    ensureDay();
    COOL_UNTIL = 0; PUNISH_LOCK = false; authFail = 0; lastAct = 0;
    runOne();
  };
  window.__gacpClearCooldown = function () {
    COOL_UNTIL = 0; COOL_REASON = ''; PUNISH_LOCK = false; authFail = 0;
    log('COOLDOWN cleared manually');
  };
  window.__gacpUI = function () {
    ensureDay();
    var cool = COOL_UNTIL > now() ? Math.ceil((COOL_UNTIL - now()) / 60000) : 0;
    return 'EN=' + CFG.enabled + ' act=' + STATS.attempt + '/' + CFG.dailyCap +
      ' sign=' + STATS.signOk + ' ok=' + STATS.success + ' fail=' + STATS.fail +
      ' risk=' + STATS.risk + ' cool=' + cool + 'm';
  };
  window.__gacpDrain = function () {
    ensureDay();
    var out = {
      log: LOG.slice(),
      stats: {
        date: STATS.date, attempt: STATS.attempt, success: STATS.success,
        fail: STATS.fail, risk: STATS.risk, feedToday: STATS.feedToday,
        signOk: STATS.signOk, pointsOk: STATS.pointsOk
      },
      coolUntil: Math.floor(COOL_UNTIL / 1000),
      coolReason: COOL_REASON,
      punishLock: PUNISH_LOCK,
      ui: window.__gacpUI()
    };
    LOG = [];
    return JSON.stringify(out);
  };
  findToken();
  if (TOKEN) window.__gacpToken = TOKEN;
  log('GACPoints JS installed | host=' + location.hostname + ' | token=' + (TOKEN ? 'FOUND' : 'MISSING'));
})();
