# TBWoolGuard v1.1（iOS 14.4 / TrollStore）

淘宝保守羊毛任务插件，参考 `AntForestPort-v3.3.2-iOS14` 架构与 `UCAutoFarm` 注入方式。
**保号优先**：只做页面可见的低风险任务，命中 L1/L2/L3 风控信号立即分层熔断，绝不补刷。

## GitHub 自动编译产出 dylib

仓库根目录 `.github/workflows/build.yml`，推送到 `main` 或手动点「Run workflow」即触发：

- Runner：`macos-13` + Xcode 14.3.1（iPhoneOS SDK，完整支持 iOS 14.4 部署目标）
- 编译参数：`-arch arm64 [-arch arm64e] -miphoneos-version-min=14.4 -fobjc-arc -fobjc-runtime=ios-14.0 -dynamiclib -undefined dynamic_lookup`
- 签名：`ldid -S`（Procursus 预编译版，TrollStore 注入用空签名，无额外 entitlements）
- 产出：`Actions → 最新运行 → Artifacts → TBWoolGuard-iOS14.4`（含 `TBWoolGuard.dylib` 与 zip）；打 `v*` tag 时额外生成 GitHub Release 可直接下载

手动入口：`Actions → Build TBWoolGuard (iOS 14.4 arm64 dylib) → Run workflow`，可调 `ios_min`（默认 `14.4`，填 `14.0` 可覆盖 iOS 14.0–14.8）与 `build_arm64e`。

## iOS 14.4 适配点

| 项 | 处理 |
|---|---|
| 部署目标 | `-miphoneos-version-min=14.4`（`TARGET := iphone:clang:latest:14.4`），覆盖 14.4 及以上 |
| 架构 | 优先 fat `arm64 + arm64e`（与 `AntForestPort-v3.3.2-iOS14` 一致），arm64e 失败自动回退单 arm64 |
| 前台判定 | 使用 iOS 13+ `UIWindowScene.activationState`，避免 `UIApplicationState` 弃用问题 |
| 悬浮窗 | `initWithWindowScene:` + `UIWindowLevelAlert + 1`，`hitTest` 只命中自身控件，不拦截淘宝操作 |
| 签名 | `ldid -S` 空签名，无 `platform-application` 等高风险权限 |
| 编译前置声明 | 补全 `TBWGAdminJS` / `TBWGPumpOnce` 前置声明，解决 clang 隐式声明错误 |

## 安装（TrollStore 注入）

1. 下载 `TBWoolGuard.dylib`，放到淘宝 App 目录（与 `AntForestPort` 同目录），注入到 `Taobao` 可执行文件（`optool install -c load -p "@executable_path/TBWoolGuard.dylib" -t Taobao` 或你已有的注入工具）。
2. 若使用 TrollStore 重签，确保 dylib 随 App 一起打包并已 `ldid -S`。
3. 重启淘宝，右上角出现 `TBWoolGuard` 悬浮条。

## 使用（默认全关，务必灰测）

- **总开关默认关**：点悬浮条展开 → 打开「总开关」，建议先只保留「签到 / 收饲料」，观察 2–3 天。
- 悬浮条实时显示：`OK/LOCK`、总开关、今日尝试/上限、饲料增量、L1/L2/L3 命中次数、冷却分钟。
- 按钮：`手动触发一次` / `清除风控冷却` / `清空日志` / `收起`。
- 日志：`/tmp/tbwool.log`（最多 512KB 自动截断）。
- **福气兑换点击（v1.3 新增，独立开关，默认关）**：打开「福气兑换点击(真机baxia)」开关，再在淘宝内打开福气兑换页（红包兑换页）。插件只在该页面点击页面自身的「兑换」按钮（默认 5/10 元档），请求由页面 JS 发出、自带 baxia 的 `uab/umid/et` 参数——与手动点击同一条链路，插件只读观察响应，不自行构造请求/签名。命中 `InsecureAttemptFound`/`太热情`/`系统开小差` 即按 L2 停场景冷却，绝不连点重试。`felix1314520` 已账号级风控，勿开；仅 `9733` 可试。悬浮条 `FQ=开关/点击数W成功数` 显示统计。
- 配置持久化：`NSUserDefaults`，前缀 `tbwg_`。

## 保号策略（硬编码，不可通过开关放宽）

| 层级 | 信号 | 动作 |
|---|---|---|
| L1 收益降权 | 施肥只涨 `0.01`、无奖励、奖励为空 | 停该场景并黑名单 7 天，绝不补刷 |
| L2 场景级黑 | 空任务列表、`PLATFORM_FILTER_NOT_HIT`、`INVISIBLE`、`InsecureAttemptFound` 等 | 场景黑名单 7 天 + 全局静默 30 分钟 |
| L3 账号级处罚 | 功能限制弹窗、`USER_VALIDATE`、`RGV587`、`SESSION_EXPIRED` 等 | 全号静默 24h + 处罚锁，需人工确认解锁 |

硬限制：最小间隔 20s（默认 35s + 0–12s 随机）、每日上限 30、单类 8、单轮最多 1 次点击、仅前台运行。
永久排除：CZJ 话费券、抢兑秒杀、抽奖、支付/借贷/拉人助力、设备指纹伪造、签名重放。
福气兑换为例外：仅通过独立开关 `fuqi` 在真机 WebView 内点击页面按钮（不自行构造请求），默认关；青龙 Python 脚本因缺 baxia 参数无法抢兑，已被本模块取代。

策略明细见 `policy.json`，JS 引擎见 `tbwool_engine.js`（只读 hook `fetch`/`XHR`，不改写请求、签名、UA、设备指纹）。
