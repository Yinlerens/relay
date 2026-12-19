import Observation
import SwiftUI
import WebKit

// MARK: - Account Sheet

struct ZzzAccountSheet: View {
    @Environment(ZzzStore.self) private var zzz
    @Environment(\.dismiss) private var dismiss

    var onOpenLogin: () -> Void

    var body: some View {
        NavigationStack {
            List {
                Section("米游社 / HoYoLAB 账号") {
                    if let session = zzz.session {
                        LabeledContent("登录方式", value: session.loginLabel)
                        if !session.accountId.isEmpty {
                            LabeledContent("通行证 ID", value: session.accountId)
                        }
                        if let role = zzz.activeGameRole {
                            LabeledContent("绳匠昵称", value: role.nickname)
                            LabeledContent("绝区零 UID", value: role.gameUid)
                            LabeledContent("区服", value: role.regionName.isEmpty ? role.region : role.regionName)
                            LabeledContent("绳网等级", value: "Lv.\(role.level)")
                        }
                        if zzz.snapshot.roles.count > 1 {
                            Picker("切换区服角色", selection: Binding(
                                get: { zzz.snapshot.selectedRoleId ?? "" },
                                set: { nextId in
                                    Task { await zzz.refreshRoster(roleId: nextId, hydrateDetails: false) }
                                }
                            )) {
                                ForEach(zzz.snapshot.roles) { r in
                                    Text("\(r.nickname) · \(r.gameUid)").tag(r.gameUid)
                                }
                            }
                        }
                        Button {
                            Task { await zzz.refreshRoster(hydrateDetails: true) }
                        } label: {
                            HStack {
                                Text("批量刷新全部代理人面板")
                                Spacer()
                                if let prog = zzz.hydrationProgressText {
                                    Text(prog)
                                        .font(.system(size: 12))
                                        .monospacedDigit()
                                        .foregroundStyle(Palette.textSecondary)
                                } else if zzz.isSyncing {
                                    ProgressView().controlSize(.small)
                                }
                            }
                        }
                        .disabled(zzz.isSyncing || zzz.hydrationProgressText != nil)

                        Button(role: .destructive) {
                            Task {
                                await zzz.logout()
                                dismiss()
                            }
                        } label: {
                            Text("退出米游社登录")
                        }
                    } else {
                        Text("未登录米游社账号")
                            .foregroundStyle(Palette.textSecondary)
                        Button("登录 / 导入 Cookie") {
                            onOpenLogin()
                        }
                    }
                }

                Section("本地与云端历史数据") {
                    LabeledContent("已缓存代理人面板", value: "\(zzz.detailsByAgentId.count) 位")
                    LabeledContent("驱动盘历史快照", value: "\(zzz.historyByAgentId.values.reduce(0) { $0 + $1.count }) 条")
                    if zzz.relayAPIProvider?() != nil {
                        Button {
                            Task { await zzz.syncFromRelayServer(showToast: true) }
                        } label: {
                            HStack {
                                Text("与 Relay 服务端双向同步历史")
                                Spacer()
                                if zzz.isSyncingCloud {
                                    ProgressView().controlSize(.small)
                                }
                            }
                        }
                        .disabled(zzz.isSyncingCloud)
                    }
                }
            }
            .navigationTitle("绝区零账号与数据")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

// MARK: - Login Sheet (In-App WebView OR Manual Cookie Import)

struct ZzzLoginSheet: View {
    @Environment(ZzzStore.self) private var zzz
    @Environment(\.dismiss) private var dismiss

    enum LoginMode: String, CaseIterable, Identifiable {
        case web = "米游社网页登录"
        case cookie = "粘贴 Cookie"
        var id: String { rawValue }
    }

    @State private var mode: LoginMode = .web
    @State private var targetURL = URL(string: "https://user.mihoyo.com/")!
    @State private var reloadTrigger = UUID()
    @State private var webSessionId = UUID()
    @State private var cookieBridge = ZzzWebViewBridge()
    @State private var extractingWebCookie = false

    @State private var rawCookie = ""
    @State private var isOverseas = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("登录方式", selection: $mode) {
                    ForEach(LoginMode.allCases) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                if mode == .web {
                    webLoginBody
                } else {
                    manualCookieBody
                }
            }
            .navigationTitle("登录米游社")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                if mode == .web {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            Button("米游社通行证 (user.mihoyo.com)") {
                                let regionChanged = isOverseas
                                isOverseas = false
                                targetURL = URL(string: "https://user.mihoyo.com/")!
                                if regionChanged { webSessionId = UUID() }
                                reloadTrigger = UUID()
                            }
                            Button("米游社绝区零战绩页 (m.miyoushe.com)") {
                                let regionChanged = isOverseas
                                isOverseas = false
                                targetURL = URL(string: "https://m.miyoushe.com/zzz/")!
                                if regionChanged { webSessionId = UUID() }
                                reloadTrigger = UUID()
                            }
                            Button("HoYoLAB 国际服 (hoyolab.com)") {
                                let regionChanged = !isOverseas
                                isOverseas = true
                                targetURL = URL(string: "https://www.hoyolab.com/home")!
                                if regionChanged { webSessionId = UUID() }
                                reloadTrigger = UUID()
                            }
                        } label: {
                            Image(systemName: "globe")
                        }
                        .accessibilityLabel("切换登录站点")
                    }
                }
            }
        }
    }

    private var webLoginBody: some View {
        VStack(spacing: 0) {
            ZzzLoginWebView(
                url: targetURL,
                reloadTrigger: reloadTrigger,
                bridge: cookieBridge
            )
            .id(webSessionId)

            VStack(spacing: 8) {
                Text("在上方完成短信/密码登录后，点击下方按钮即可自动提取凭证并绑定。")
                    .font(.system(size: 12))
                    .foregroundStyle(Palette.textSecondary)
                    .multilineTextAlignment(.center)

                Button {
                    Task { await captureAndBindFromWebView() }
                } label: {
                    HStack(spacing: 8) {
                        Spacer()
                        if extractingWebCookie || zzz.authBusy == "login" {
                            ProgressView()
                                .tint(ZzzStyle.accentInk)
                        }
                        Text(extractingWebCookie || zzz.authBusy == "login" ? "正在验证并同步…" : "提取登录凭证并绑定")
                            .font(.system(size: 14.5, weight: .semibold))
                        Spacer()
                    }
                    .foregroundStyle(ZzzStyle.accentInk)
                    .padding(.vertical, 12)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(ZzzStyle.accent)
                    )
                }
                .buttonStyle(.pressable)
                .disabled(extractingWebCookie || zzz.authBusy != nil)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(.ultraThinMaterial)
        }
    }

    private var manualCookieBody: some View {
        Form {
            Section("Cookie 凭证") {
                TextField("粘贴包含 ltoken_v2 / cookie_token_v2 的完整 Cookie", text: $rawCookie, axis: .vertical)
                    .lineLimit(4...8)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Toggle("国际服 (HoYoLAB)", isOn: $isOverseas)
            }

            Section {
                Button {
                    Task {
                        if await zzz.loginWithCookie(
                            rawCookie,
                            isOverseas: isOverseas,
                            loginLabel: isOverseas ? "HoYoLAB Cookie" : "米游社 Cookie"
                        ) {
                            dismiss()
                        }
                    }
                } label: {
                    HStack {
                        Spacer()
                        if zzz.authBusy == "login" {
                            ProgressView()
                        } else {
                            Text("验证并保存至钥匙串").fontWeight(.semibold)
                        }
                        Spacer()
                    }
                }
                .disabled(zzz.authBusy != nil || rawCookie.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private func captureAndBindFromWebView() async {
        extractingWebCookie = true
        defer { extractingWebCookie = false }

        var cookies = await cookieBridge.readCookies()
        var filtered = ZzzAuthCookieFilter.filterAndAssemble(cookies, isOverseasHint: isOverseas)

        let activeCookies = cookies.filter { ZzzAuthCookieFilter.isUnexpired($0) }
        let hasLtoken = activeCookies.contains {
            ["ltoken_v2", "ltoken"].contains($0.name)
                && !$0.value.isEmpty
                && ZzzAuthCookieFilter.domainMatches($0.domain, suffixes: ZzzAuthCookieFilter.cnDomainSuffixes)
        }
        let hasCookieToken = activeCookies.contains {
            ["cookie_token_v2", "cookie_token"].contains($0.name)
                && !$0.value.isEmpty
                && ZzzAuthCookieFilter.domainMatches($0.domain, suffixes: ZzzAuthCookieFilter.cnDomainSuffixes)
        }

        // If user logged into user.mihoyo.com (got cookie_token_v2) without visiting m.miyoushe.com yet,
        // nudge WebView once to m.miyoushe.com/zzz/ so BBS sets ltoken_v2 automatically.
        if !hasLtoken && hasCookieToken && !filtered.overseasDetected {
            cookieBridge.load(url: URL(string: "https://m.miyoushe.com/zzz/")!)
            try? await Task.sleep(for: .milliseconds(2200))
            cookies = await cookieBridge.readCookies()
            filtered = ZzzAuthCookieFilter.filterAndAssemble(cookies, isOverseasHint: isOverseas)
        }

        guard !filtered.cookieHeader.isEmpty else {
            zzz.onBanner?("尚未检测到米游社登录态，请先在网页中完成登录。", true)
            return
        }

        let label = filtered.overseasDetected ? "HoYoLAB 网页登录" : "米游社网页登录"
        if await zzz.loginWithCookie(
            filtered.cookieHeader,
            isOverseas: filtered.overseasDetected,
            loginLabel: label
        ) {
            dismiss()
        }
    }
}

/// Strict dot-boundary domain matching and expiry filtering for Miyoushe / HoYoLAB WebView cookies.
enum ZzzAuthCookieFilter: Sendable {
    static let cnDomainSuffixes = ["mihoyo.com", "miyoushe.com"]
    static let osDomainSuffixes = ["hoyolab.com", "hoyoverse.com"]

    static func domainMatches(_ rawDomain: String, suffixes: [String]) -> Bool {
        let normalized = rawDomain
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !normalized.isEmpty else { return false }
        return suffixes.contains { suffix in
            normalized == suffix || normalized.hasSuffix(".\(suffix)")
        }
    }

    static func isUnexpired(_ cookie: HTTPCookie, now: Date = Date()) -> Bool {
        if let exp = cookie.expiresDate {
            return exp > now
        }
        return true
    }

    static func filterAndAssemble(
        _ cookies: [HTTPCookie],
        isOverseasHint: Bool,
        now: Date = Date()
    ) -> (cookieHeader: String, overseasDetected: Bool) {
        let valid = cookies.filter {
            !$0.name.isEmpty && !$0.value.isEmpty && isUnexpired($0, now: now)
        }
        let cnCookies = valid.filter { domainMatches($0.domain, suffixes: cnDomainSuffixes) }
        let osCookies = valid.filter { domainMatches($0.domain, suffixes: osDomainSuffixes) }

        let useOverseas: Bool
        if isOverseasHint {
            useOverseas = true
        } else if !cnCookies.isEmpty {
            useOverseas = false
        } else {
            useOverseas = !osCookies.isEmpty
        }

        let selected = useOverseas ? osCookies : cnCookies
        // Prefer more-specific domain and later expiry when duplicate cookie names exist.
        var bestByName: [String: HTTPCookie] = [:]
        var order: [String] = []
        for item in selected {
            if let prev = bestByName[item.name] {
                let prevExp = prev.expiresDate ?? .distantFuture
                let curExp = item.expiresDate ?? .distantFuture
                let curMoreSpecific = item.domain.count > prev.domain.count
                if curExp > prevExp || (curExp == prevExp && curMoreSpecific) {
                    bestByName[item.name] = item
                }
            } else {
                bestByName[item.name] = item
                order.append(item.name)
            }
        }
        let header = order.compactMap { name -> String? in
            guard let c = bestByName[name] else { return nil }
            return "\(c.name)=\(c.value)"
        }.joined(separator: "; ")

        return (header, useOverseas)
    }
}

@MainActor
@Observable
private final class ZzzWebViewBridge {
    @ObservationIgnored weak var webView: WKWebView?

    func load(url: URL) {
        webView?.load(URLRequest(url: url))
    }

    func readCookies() async -> [HTTPCookie] {
        guard let store = webView?.configuration.websiteDataStore.httpCookieStore else {
            return []
        }
        return await store.allCookies()
    }
}

private struct ZzzLoginWebView: UIViewRepresentable {
    var url: URL
    var reloadTrigger: UUID
    var bridge: ZzzWebViewBridge

    func makeCoordinator() -> Coordinator {
        Coordinator(lastTrigger: reloadTrigger)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.customUserAgent =
            "Mozilla/5.0 (iPhone; CPU iPhone OS 18_3 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Mobile/15E148 Safari/604.1"
        bridge.webView = webView
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        bridge.webView = uiView
        if context.coordinator.lastTrigger != reloadTrigger {
            context.coordinator.lastTrigger = reloadTrigger
            uiView.load(URLRequest(url: url))
        }
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.navigationDelegate = nil
        uiView.stopLoading()
        uiView.loadHTMLString("", baseURL: nil)
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        var lastTrigger: UUID
        init(lastTrigger: UUID) {
            self.lastTrigger = lastTrigger
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction
        ) async -> WKNavigationActionPolicy {
            guard let url = navigationAction.request.url else {
                return .cancel
            }
            let scheme = url.scheme?.lowercased() ?? ""
            if scheme == "https" || url.absoluteString.lowercased() == "about:blank" {
                return .allow
            }
            return .cancel
        }
    }
}
