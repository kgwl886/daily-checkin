# 每日自动签到 / 领积分（daily_checkin）

开机（登录）时自动启动几个 AI 客户端，用 Chrome DevTools Protocol 找到「签到 / 领取」按钮并真实点击，
领完（或找不到）就把工具启动的客户端关掉，不在后台常驻。

## 文件

| 文件 | 作用 |
| --- | --- |
| `checkin.ps1` | 主引擎：读配置 → 启动客户端（带调试端口）→ 调用 `cdp.js` 签到 → 关闭 |
| `cdp.js` | CDP 驱动：扫页面文字、找按钮、发真实鼠标点击、复验结果 |
| `apps_config.json` | 每个客户端的进程名、exe 路径、端口、按钮文字规则（由 `detect_apps.ps1` 自动生成） |
| `detect_apps.ps1` | 自动识别本机已安装的客户端并生成/修复配置：运行进程 → 各盘常见安装目录 → 开始菜单/桌面快捷方式 → 注册表卸载项 |
| `install.ps1` | 注册 / 移除「登录时触发」的计划任务（先自动运行 `detect_apps.ps1`） |
| `server.js` | 本地控制台服务（零依赖，127.0.0.1:9420） |
| `public/index.html` | 控制台页面：开关、单独/全部运行、编辑规则、看日志 |
| `ui.bat` | 双击启动控制台 |
| `logs\checkin.log` | 运行日志 |

## 前端控制台（可选）

双击 `ui.bat`（或 `node server.js`），浏览器自动打开 `http://127.0.0.1:9420`：

- **每个客户端一张卡片**：启用/停用开关、今天是否已处理、最近一次结果、端口/刷新时间/重试次数等徽标；
- **▶ 只跑这个 / ▶ 运行全部**：直接调 checkin.ps1（同一时间只允许一个任务）；
- **✎ 自定义规则**：在线编辑 `actions / done / openers / refreshAt / retries / waitSeconds / keepRunning`，
  保存即写回 `apps_config.json`，无需手动改 JSON；
- **运行日志**：实时 tail `logs\checkin.log`（3 秒轮询）。

服务只监听 127.0.0.1，不对外网开放；`logs\` 已在 `.gitignore` 里，分享到 GitHub 时不会带上运行记录。

## 导出为 Trae Skill

本工具可以打包成 **Trae Skill**：别人把它导入自己的 Trae（全局技能目录）后，对 Trae 说
「签到 / 领积分 / 自动签到」，Agent 就会按 skill 指引自动完成 —— 复制脚本、生成并修正
`apps_config.json`、注册计划任务、跑首次签到并汇报每个 app 的结果。

```powershell
# 打包（生成 dist\daily-checkin-skill.zip，含 SKILL.md + 全部工具脚本）
powershell -NoProfile -ExecutionPolicy Bypass -File export_skill.ps1
```

也可以在控制台页面点 **⬇ 导出 Skill** 按钮。导入方式任选：

- Trae 技能安装入口选择 zip 文件；
- 或把解压出的 `daily-checkin\` 文件夹放进 `~/.trae-cn/skills/`（国际版为 `~/.trae/skills/`）。

skill 的真实内容在仓库的 `skill\daily-checkin\`（`SKILL.md` + `references\apps.md`），
`export_skill.ps1` 会把工具脚本作为 `assets\` 一并打入。注意 `apps_config.json` 含本机
路径，已在 `.gitignore` 排除——仓库与 skill 包都只带 `apps_config.example.json` 模板，
导入后运行 `detect_apps.ps1` 即可自动识别已安装的客户端并生成正式配置。

## 安装（只需一次）

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File ".\install.ps1"
```

**无需手动配置路径**：安装时会先运行 `detect_apps.ps1`，自动识别本机已安装的客户端
（运行中的进程 → 各盘常见安装目录 → 开始菜单/桌面快捷方式 → 注册表卸载项），
生成 `apps_config.json`；识别不到的客户端自动停用并提示，之后装好重跑一次探测即可。
已有配置里路径仍然有效的条目不会被改动，自定义规则安全。

然后注册任务 `DailyCheckin`：**当前用户登录时**运行一次，窗口隐藏，跑完即退。
也可以改成固定时间（例如 9:30）：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "...\install.ps1" -Time 09:30
```

卸载：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "...\install.ps1" -Uninstall
```

## 手动测试

```powershell
# 全部跑一遍
powershell -NoProfile -ExecutionPolicy Bypass -File "...\checkin.ps1" -Mode run

# 只跑某一个（名字要和 apps_config.json 里的 name 一致；不受每日一次限制）
powershell -NoProfile -ExecutionPolicy Bypass -File "...\checkin.ps1" -Mode run -Only Qoder

# 当天已经跑过还想再完整跑一遍（绕过每日一次守卫）
powershell -NoProfile -ExecutionPolicy Bypass -File "...\checkin.ps1" -Force

# 只看看能不能连上调试端口、列出页面（不签到）
powershell -NoProfile -ExecutionPolicy Bypass -File "...\checkin.ps1" -Mode scan

# 立即执行已注册的计划任务
Start-ScheduledTask -TaskName DailyCheckin
```

结果看 `logs\checkin.log`，关键行：

- `RESULT <App>: OK [...] clicked "签到"` —— 点到了，且点了之后复验到「已签到」。
- `RESULT <App>: CLICKED [...] UNVERIFIED` —— 点到了，但没复验到「已签到」的文字（可能需要放宽 `done` 规则）。
- `RESULT <App>: ALREADY` —— 今天已经签过了。
- `RESULT <App>: NOTFOUND` —— 页面上没找到规则里的按钮文字（需要补/改 `actions`）。
- `SKIP <App>: already running without debug port` —— 客户端已经在跑，但没带调试端口，工具不会动它。

## 配置说明（apps_config.json）

```json
{
  "name": "显示名 / -Only 用的名字",
  "enabled": true,
  "process": "任务管理器里的进程名（不带 .exe）",
  "exe": "启动用的 exe 路径",
  "port": 9410,
  "waitSeconds": 50,
  "retries": 8,
  "notfoundRecheck": 2,
  "keepRunning": false,
  "openers": [],
  "actions": ["签到", "领取积分"],
  "done": ["已签到", "明天再来"]
}
```

- `retries`：一次没找到按钮时，每隔 5 秒重试一次（IDE 面板加载慢时有用）。
- `api`：走**官方 HTTP 接口**签到（`trae_api.js`，Trae CN 专用）：解密 `%APPDATA%\Trae CN\User\globalStorage\storage.json`
  里的登录态信封（AES-128-CBC，盐值常量运行时从客户端 `main.js` 的 byteCrypto 模块提取、失败用内嵌兜底），
  调 `POST https://api.trae.cn/trae/api/v2/ug/checkin_credits/status` 查询、`/claim` 领取（幂等，可重入）。
  **免 GUI、免窗口、免进程**，巡查（Passive）模式也能跑；服务器返回的 `checked_in` 是权威判定，不再靠像素猜。
  头部要求 `Authorization: Cloud-IDE-JWT <token>` + `x-device-id`（取自 storage.json 的 `iCubeAuthInfo://icube-dc:<数字>` 键名，
  缺失 claim 返回 9004）。token 约 14 天有效：`NOAUTH` 时打开一次 Trae CN 客户端即自动续期（客户端自己会刷新 storage.json），
  次日自愈。限流（9074）不盖章等巡查重试；其它失败回落 GUI 通道。盐值/接口随客户端版本可能变化，
  以本机 `resources/app/out/main.js` 为准（脚本会自动重新提取）。
- `uia`：走 UIAutomation，在**用户开着的实例**里按按钮名（actions 精确匹配）点击并
  复验。适用于弹窗只在用户实例渲染、调试口实例被屏蔽的应用（Trae）。此类应用
  NOTFOUND 不盖章，巡查任务会持续重试。
- `panel`：走积分面板坐标点击（Trae 积分中心兜底通道）：激活用户实例 → 面板没开就点
  标题栏右侧绿色积分入口图标 → 面板内找白底签到按钮（像素检测）→ 真实点击 →
  前后像素 diff 复验。需要主窗口可见（最小化/被遮挡会失败），只在 api 通道失败时兜底。
  `winTitle` 为主窗口标题正则。失败（NOTFOUND/UNVERIFIED）不盖章，巡查重试。
- `launchPlain`：配合 card/uia/panel 使用——应用没运行时**正常启动**（不带调试口）。
  这类应用的弹窗/签到卡只在正常启动的实例里渲染（调试实例一律被屏蔽），启动后
  由对应通道点击，领完自动关闭（Trae 只关主窗口进程，常驻悬浮窗不受影响）。
- `notfoundRecheck`：弹窗型应用当天 NOTFOUND 时不立即盖章收尾，而是记为「待复核」，
  10 分钟巡查任务会在当天自动补开应用重试这么多次（开机网络没就绪、弹窗延迟下发时
  兜底），用完次数才锁定当天。给 0 或不配则保持旧行为（NOTFOUND 直接盖章）。
- `openers`：先要点开的入口文字（部分匹配），点完再找 `actions`；只点一次，防止反复开关菜单。

- `actions`：要去点的按钮文字，**先精确匹配、再部分匹配**（不区分大小写），命中的元素里选面积最小的那个点。
- `done`：出现即视为「今天已完成」，命中就不点。
- `keepRunning: false`：工具自己启动的客户端，签到后会被关掉；`true` 则留着。
  已经是用户手动开着（且带调试端口）的客户端，工具不会去关。

## 已知限制

- **每个 app 每天只跑一次（per-app 日期戳）。** 计划任务有**两个触发器**（登录 + 每天 10:05），
  每个 app 在 `logs\lastrun_<app>.txt` 记自己的完成日期：
  - 结论为 OK / ALREADY / NOTFOUND → 写戳，当天后续触发跳过；
  - SKIP（用户自己开着）/ FAIL / UNVERIFIED → 不写戳，下次触发自动重试；
  - `-Only`、`-Force` 不受戳限制，也不会写戳。
- **Qoder CN 的每日刷新是 10:00 (UTC+8)。** 配置里 `refreshAt: "10:05"`：此前的运行直接跳过它——
  因为刷新前权益中心还显示昨天的「已领取」，引擎会误判为 ALREADY（2026-11-30 就这样漏领了一天），
  10:05 的二次触发会在刷新后正常领取。

- **只接管「自己启动」的客户端。** 如果你开机时手动先打开了某个客户端（它没有 `--remote-debugging-port`），
  工具连不上，会写一行 `SKIP ... already running without debug port` 然后跳过。想让工具接管，先把它关掉。
- **Trae CN 已启用（api 通道 2026-12-27 真实验证）。** 签到 = 积分中心每日签到（50+100 积分/天），走
  **官方 HTTP 接口**（`api: true` + `trae_api.js`），不再依赖 GUI：
  - 登录态信封 `iCubeAuthInfo://icube.cloudide` 解密流程已逆向验证（`tc` 头 + 32B 随机数 + AES-128-CBC，
    SHA-512 完整性校验，密钥 = SHA512(SHA512(random) + SALT_C^SALT_D)），token/userId/userRegion/host
    全部取自明文 JSON；
  - `claim` 接口幂等（已签到状态下调用返回 `{"code":0}`，不会重复领取）；
  - 服务器返回的 `checked_in` 是权威判定 —— 之前 panel 像素通道连续 NOTFOUND 的根因是
    **用户 Trae 主窗口常最小化/无窗口**（panel 通道的前提根本不成立），而非签到失败；
  - `NOAUTH`（token 过期，约 14 天）时打开一次 Trae CN 客户端即自动续期，次日自愈；
  - 历史 GUI 通道（CDP 调试实例 / UIA / plain launch / panel 坐标点击）均已证实对 Trae 无效或
    极不稳定，panel 保留为 API 失败时的兜底；`launchPlain` 已移除（路由服务吞启动请求，主窗口
    永远出不来，只会留泄漏进程）；
  - 早期误报（点到了 AI 聊天回复里含「签到」的整句话）已修复：`cdp.js` 的模糊兜底匹配现在只认
    真实控件（button/a/[role]/aria-label/class 含 button），长句文本一律不点。
- **Qoder CN 已启用（权益中心每日领 100 Credits）。** 链路 = 左下角「打开用户菜单」→「权益中心」→
  屏幕中央弹窗里点「领取」按钮（`+ 100 Credits` 只是数额标签，不是按钮）。两个要点：
  - 弹窗内容是**主窗口里的 iframe**（`gateway.qoder.com.cn/growth-page/activity-iframe`），
    CDP target 只有在点完「权益中心」之后才会出现，引擎因此每轮都会重新拉取 target 列表；
    另有一个始终冻结的空标题 target，引擎会自动跳过。
  - 每天 10:00（UTC+8）刷新，领取后 30 天有效；领取成功后弹窗出现「领取成功，Credits 已到账 / 已领取」→ `done` 命中记 OK/ALREADY。
    当天权益中心入口不可见（如服务端无活动）→ 记 `NOTFOUND` 属正常。
- **WorkBuddy（Buddy 加油站）已启用（`bubble: true` 专用流程）。** 签到卡渲染在一个独立 BrowserView 的
  **closed shadow DOM** 里（`.daily-checkin` 气泡 = 运营位轮播，签到卡只是其中一张卡，按钮文字由服务端下发），
  普通文字扫描完全看不到，因此引擎走专用路径：
  1. CDP `DOM.getDocument({pierce:true})` 穿透 closed shadow；
  2. 逐个点轮播圆点（trusted click），每张卡读按钮 `.go` 文字，出现「领取/签到」才点（推广卡按钮是
     「查看详情/立即前往」，绝不误点）；
  3. 点完轮询 `localStorage['pcfc.lastClaimBjDay']` 是否变成今天（北京时间天序号），变了即到账。
  当天已领过时（本地缓存=今天）直接记 `ALREADY [bubble]`，不启动应用也能判定。
- **豆包已启用。** 每日第一次登录时左下角自动弹出签到/领积分入口，工具启动后扫到即点；
  当天弹窗已消耗过 → 记 `NOTFOUND` 属正常。豆包真正接受调试端口的程序是 `D:\Doubao\app\Doubao.exe`
  （`D:\Doubao\Doubao.exe` 是启动器，会吞掉参数）。
- **Tuanjie Cowork 已启用（未当日验证，代码走查级确认）。** Tauri/WebView2 应用（不是 Electron）：
  - 启动必须在进程创建前设置环境变量 `WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS=--remote-debugging-port=<port>`
    （配置里 `webview2: true`，checkin.ps1 会自动设；命令行参数对 WebView2 无效）；
  - 签到 = 左下角自动弹出的「每日签到可领取300分」卡片，按钮「今日签到」，点击后变「已签到（Xs）」
    并在倒计时结束后自动消失，所以 `done` 用「已签到（」带全角括号匹配完成态，避免撞上进度文案「本月已签到 X/Y 天」；
  - 卡片消失后 DOM 扫不到，兜底用 `lsKey`（`codely.dailyCheckInCard.handledDays`）：该 localStorage 键的
    值里出现北京时区当天日期（YYYY-MM-DD）即记 `ALREADY [ls]`——应用自动签到/用户手动关卡片也会写入；
  - 注意：用户手动点 ✕ 关闭卡片同样会写入该键，当天引擎会视为已处理（卡片本来也不会再弹）；
  - cowork 原有 HKCU Run 开机自启项（不带调试端口），登录时总是抢在计划任务前面导致每天 SKIP。
    2026-11-30 已删除该自启项，改为工具全托管：开机由工具带端口启动 → 领积分 → 关闭，用编辑器时再手动打开。
- 计划任务只在该用户登录且桌面会话可用时执行（Electron 客户端需要桌面环境），
  `RunLevel Limited`，不需要管理员权限。
