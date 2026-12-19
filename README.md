# Relay

自托管的个人多 Agent ACP 控制面与 iOS 26 超级 App 客户端（支持 `Antigravity CLI`、`CodeBuddy CLI` 及任意标准 ACP Agent，并集成蜂群协作、SillyTavern 酒馆桥接、Telegram 代理与本地游戏/隐私搜索模块）。

## 目录结构与架构概览

- `server/`：Node.js 22 + TypeScript + Fastify + WebSocket + SQLite（`node:sqlite`）自托管服务端控制面，提供 ACP 会话调度、蜂群协同、SillyTavern 无头桥接、Telegram MTProto 媒体稀疏流加速以及游戏历史同步接口。
- `ios/`：Swift 6 / SwiftUI 原生 iOS 客户端，**最低系统要求 iOS 26.0**（基于 Xcode 26 Liquid Glass 材质与 `XcodeGen` 生成工程）：
  - **共享基础设施（`ios/Relay/Shared/`）**：提供带磁盘配额 LRU 淘汰与 `generation` 防回写竞态的图片缓存底座、通用 `AVPlayerLayer` 与横竖屏锁控制器、线程安全日期格式化器、SHA-256 指纹与历史折叠工具及跨模块缓存清理协调器。
  - **核心控制面模块（需配对自托管服务端）**：多 Agent ACP 会话与流式渲染、跨 Agent 蜂群协作、SillyTavern 酒馆桥接、Telegram 客户端；支持同时连接局域网电脑节点（与主服务端按命名空间严格隔离路由与磁盘缓存）。
  - **独立本地模块（无需配对主服务端即可直接使用）**：鸣潮 / 绝区零 / 白银之城本地图鉴、数值与历史分析、本机隐私聚合搜索与阅读器。
- `.github/workflows/build-ios-ipa.yml`：GitHub Actions `macos-latest` 自动运行单元测试、打包版本化未签名 `.ipa`；仅在 `main` 分支通过串行原子 `release` 阶段发布到 `latest` Release 并更新 SideStore 软件源（保留最近 10 个版本历史）。

## 安全与沙箱边界说明

- **服务端与双节点鉴权**：
  - 主服务端与局域网电脑节点凭证均采用 `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` 存储在系统 Keychain 中；
  - `relay://connect` 与 `relay://local` 深度链接均强制弹出原生确认对话框（对非私有局域网地址的电脑节点链接额外给出风险提示），绝不静默写入 Keychain；
  - 局域网电脑节点与主服务端采用独立命名空间路由与独立磁盘缓存目录，且局域网 WebSocket 严格屏蔽 `swarm_*`、`tavern_*`、`tg_*` 等主服专属全局事件；WebSocket 遇到 401/403 鉴权失败自动停止重连并提示更新令牌。
- **沙箱化与隔离 `WKWebView` 组件**：
  - 本客户端全仓共在 **7 处**使用受控隔离的 `WKWebView`（全仓 0 处使用共享的 `WKWebsiteDataStore.default()`）：
    - **Mermaid 离线架构图渲染（`MermaidDiagramView`）** 与 **SillyTavern 富交互卡片（`TavernHTMLCardView`）**：均启用 `WKWebsiteDataStore.nonPersistent()` 与导航白名单（外部链接仅在显式点击时交由系统打开）；其中酒馆卡片由 `TavernAssetSchemeHandler` 通过 `relay-st://card/<nonce>` 下发文档并在 HTTP 响应头注入 CSP（`relay-st://asset` 强制 `Content-Security-Policy: default-src 'none'; sandbox` 且禁止 `text/html`），`relaySlash` / `relaySend` Bridge 必须通过原生触摸时间戳门控、主框架校验与原生确认弹窗后才可执行；
    - **Park 插件运行时与站点浏览器（`ParkJSRuntime`、`ParkNetwork`、`ParkSiteSheets` 共 3 处）**：内置 98 个非酒馆插件源（已剔除 `telegram.js`），JS 运行时沙箱采用 `WKWebsiteDataStore.nonPersistent()` 离线隔离；站点网络桥接与交互登录/浏览页按站点 UUID 分配独立 `WKWebsiteDataStore(forIdentifier:)`，采用极简防呆策略（仅放行 `http`/`https` 协议并拦截访问用户配置的 Relay 主服与局域网节点主机），站点 Cookie 按站隔离保存于系统 Keychain（不混入第三方 OAuth `loginDomains`，生产环境不降级明文落盘）；
    - **游戏账号安全验证与登录（`WuwaAuthSheets`、`ZzzAuthSheets` 共 2 处）**：鸣潮 Geetest 安全验证与绝区零米游社网页登录均使用 `WKWebsiteDataStore.nonPersistent()` 临时会话，完成后即释放，不落盘共享 Cookie。
- **网络安全（ATS）**：
  - `Info.plist` 仅启用 `NSAllowsLocalNetworking: true`（允许访问自托管局域网节点），公网访问遵循系统默认 HTTPS ATS 策略。

## 添加自定义 ACP Agent

编辑服务端 `/opt/relay/agents.json`（参考 `server/agents.example.json`），增加一条带 `command` 与 `args` 的配置并重启 `relay.service` 即可。

## 在 iPhone 上安装与自动更新（SideStore / Feather）

1. 将本仓库推到 GitHub：推送改动 `ios/**` 到 `main` 分支会自动运行单元测试、编译版本化 `.ipa` 并原子更新 `latest` Release（非 `main` 分支手动触发仅生成构建 Artifact，不会覆盖生产源）。
2. **SideStore / Feather 软件源地址**：
   ```text
   https://github.com/Yinlerens/relay/releases/download/latest/source.json
   ```
   在手机端 **SideStore → Sources → `+`** 添加上述软件源即可一键安装（要求 iPhone / iPad 系统为 **iOS 26.0+**）并在后续自动接收更新提醒。
3. 打开 App 后可直接切换使用本地游戏与搜索模块，或随时在 **Agent / 设置** 中填入自托管服务端地址与 `RELAY_TOKEN` 完成配对。
