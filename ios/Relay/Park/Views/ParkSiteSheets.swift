import SwiftUI
import UIKit
import WebKit

struct ParkWebSheetRequest: Identifiable, Hashable, Sendable {
    var id = UUID()
    var title: String
    var urlString: String
    var sourceKey: String
    var domains: [String]
}

// MARK: - Interactive On-Device WKWebView Sheet (Cloudflare / Login / WebVideo / Online HTML5 Games)

struct ParkSiteWebSheet: View {
    let request: ParkWebSheetRequest
    var onFinished: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(ParkStore.self) private var parkStore
    @State private var currentURLString: String = ""
    @State private var pageTitle: String = ""
    @State private var isLoading: Bool = true
    @State private var reloadToken: Int = 0
    @State private var isSyncingCookies: Bool = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if isLoading {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                        .background(Palette.surface)
                }

                ParkInteractiveWebViewRepresentable(
                    initialURLString: request.urlString,
                    sourceKey: request.sourceKey,
                    reloadToken: reloadToken,
                    currentURLString: $currentURLString,
                    pageTitle: $pageTitle,
                    isLoading: $isLoading
                )
                .ignoresSafeArea(edges: .bottom)
            }
            .navigationTitle(pageTitle.isEmpty ? request.title : pageTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        reloadToken += 1
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }

                ToolbarItemGroup(placement: .topBarTrailing) {
                    if let url = URL(string: currentURLString.isEmpty ? request.urlString : currentURLString) {
                        Link(destination: url) {
                            Image(systemName: "safari")
                        }
                    }

                    Button {
                        syncCookiesAndClose()
                    } label: {
                        if isSyncingCookies {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("完成同步")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(ParkTheme.tint)
                        }
                    }
                }
            }
        }
    }

    private func syncCookiesAndClose() {
        isSyncingCookies = true
        Task {
            let fallbackHost = URL(string: currentURLString.isEmpty ? request.urlString : currentURLString)?.host
            let count = await ParkNetwork.shared.importCookiesFromWebKit(
                for: request.sourceKey,
                domains: request.domains,
                fallbackHost: fallbackHost
            )
            isSyncingCookies = false
            if count > 0 {
                parkStore.onBanner?("已同步 \(count) 项站点 Cookie 与验证状态", false)
            }
            onFinished()
            dismiss()
        }
    }
}

private struct ParkInteractiveWebViewRepresentable: UIViewRepresentable {
    let initialURLString: String
    let sourceKey: String
    let reloadToken: Int
    @Binding var currentURLString: String
    @Binding var pageTitle: String
    @Binding var isLoading: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        // Per-site isolated WKWebsiteDataStore: prevents cross-site and cross-module cookie pollution.
        cfg.websiteDataStore = ParkNetwork.websiteDataStore(for: sourceKey)
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []

        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.navigationDelegate = context.coordinator
        wv.allowsBackForwardNavigationGestures = true

        let coordinator = context.coordinator
        let targetSourceKey = sourceKey
        let targetURLString = initialURLString
        Task { @MainActor in
            await ParkNetwork.shared.prepareWebKitCookies(for: targetSourceKey)
            let ua = await ParkNetwork.shared.effectiveUserAgent(for: targetSourceKey)
            wv.customUserAgent = ua
            if let url = URL(string: targetURLString),
               (try? ParkNetworkSecurity.validatePublicURL(url, sourceKey: targetSourceKey)) != nil {
                wv.load(URLRequest(url: url))
            } else {
                coordinator.parent.isLoading = false
            }
        }
        return wv
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.parent = self
        if context.coordinator.lastReloadToken != reloadToken {
            context.coordinator.lastReloadToken = reloadToken
            webView.reload()
        }
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.navigationDelegate = nil
        uiView.stopLoading()
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        var parent: ParkInteractiveWebViewRepresentable
        var lastReloadToken: Int

        init(parent: ParkInteractiveWebViewRepresentable) {
            self.parent = parent
            self.lastReloadToken = parent.reloadToken
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction
        ) async -> WKNavigationActionPolicy {
            guard let url = navigationAction.request.url else { return .cancel }
            if url.absoluteString == "about:blank" {
                return .allow
            }
            if (try? ParkNetworkSecurity.validatePublicURL(url, sourceKey: parent.sourceKey)) != nil {
                return .allow
            }
            return .cancel
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            parent.isLoading = true
            parent.currentURLString = webView.url?.absoluteString ?? parent.initialURLString
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            parent.isLoading = false
            parent.currentURLString = webView.url?.absoluteString ?? parent.initialURLString
            parent.pageTitle = webView.title ?? ""
            if let ua = webView.customUserAgent, !ua.isEmpty {
                let src = parent.sourceKey
                Task { await ParkNetwork.shared.setSourceUserAgent(ua, for: src) }
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            parent.isLoading = false
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            parent.isLoading = false
        }
    }
}

// MARK: - Privacy, Plugin Hot-Update & 99-Site Manager Sheet

struct ParkSiteManagerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(ParkStore.self) private var parkStore
    @State private var filterText: String = ""
    @State private var cookieImportEntry: ParkIndexEntry?
    @State private var rawCookieInput: String = ""
    @State private var webLoginRequest: ParkWebSheetRequest?
    @State private var showHotUpdateConfirmAlert = false

    var body: some View {
        @Bindable var bindablePark = parkStore

        NavigationStack {
            List {
                Section("隐私与防社死保护") {
                    Toggle(isOn: $bindablePark.faceIdLockEnabled) {
                        Label("面容 ID / 密码解锁", systemImage: "faceid")
                    }
                    Toggle(isOn: $bindablePark.backgroundBlurEnabled) {
                        Label("切后台多任务模糊遮罩", systemImage: "rectangle.portrait.slash")
                    }
                    Toggle(isOn: $bindablePark.coverBlurEnabled) {
                        Label("SFW 封面全局模糊", systemImage: "eye.slash")
                    }
                    Toggle(isOn: $bindablePark.incognitoMode) {
                        Label("无痕模式（不记录浏览历史）", systemImage: "theatermasks")
                    }
                }

                Section {
                    HStack {
                        Label(
                            ParkJSRuntime.shared.isHotUpdateActive ? "已启用手动热更新源" : "已锁定内置安全源（默认）",
                            systemImage: ParkJSRuntime.shared.isHotUpdateActive ? "exclamationmark.shield" : "checkmark.shield.fill"
                        )
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(ParkJSRuntime.shared.isHotUpdateActive ? ParkTheme.accentGold : Palette.success)
                        Spacer()
                    }

                    Button {
                        showHotUpdateConfirmAlert = true
                    } label: {
                        HStack {
                            Label("手动从官方仓库热更新插件…", systemImage: "arrow.triangle.2.circlepath.icloud")
                            Spacer()
                            if parkStore.isUpdatingPlugins {
                                ProgressView().controlSize(.small)
                            }
                        }
                    }
                    .disabled(parkStore.isUpdatingPlugins)

                    if ParkJSRuntime.shared.isHotUpdateActive {
                        Button(role: .destructive) {
                            parkStore.resetToBundledPlugins()
                        } label: {
                            Label("还原并锁定内置安全插件源", systemImage: "arrow.uturn.backward.circle")
                        }
                    }

                    Button(role: .destructive) {
                        Task {
                            await ParkImageLoader.shared.clearCache()
                            parkStore.onBanner?("已清理本地图片缓存", false)
                        }
                    } label: {
                        Label("清理搜索图片磁盘缓存", systemImage: "trash")
                    }
                } header: {
                    Text("本地插件引擎（已剔除酒馆源 · 共 \(parkStore.allSources.count) 站）")
                } footer: {
                    Text("默认仅执行随应用内置的插件脚本，禁用未签名远程脚本自动拉取；每个站点使用独立 Cookie 沙箱与 Keychain 存储。")
                }

                Section("站点开关、网页登录与 Cookie 导入") {
                    TextField("筛选站点名称或标识…", text: $filterText)

                    ForEach(filteredSources) { site in
                        let isEnabled = !parkStore.disabledSourceKeys.contains(site.key)
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(site.name)
                                        .font(.system(size: 15, weight: .medium))
                                    Text("v\(site.version)")
                                        .font(RelayFont.mono(11))
                                        .foregroundStyle(Palette.textTertiary)
                                }
                                if let desc = site.description, !desc.isEmpty {
                                    Text(desc)
                                        .font(.system(size: 12))
                                        .foregroundStyle(Palette.textSecondary)
                                        .lineLimit(1)
                                }
                            }

                            Spacer()

                            Menu {
                                Button {
                                    openWebLogin(for: site)
                                } label: {
                                    Label("内置网页登录 / 过盾", systemImage: "safari")
                                }

                                Button {
                                    rawCookieInput = ""
                                    cookieImportEntry = site
                                } label: {
                                    Label("手动粘贴导入 Cookie", systemImage: "key.fill")
                                }
                            } label: {
                                Image(systemName: "ellipsis.circle")
                                    .font(.system(size: 18))
                                    .foregroundStyle(ParkTheme.tint)
                            }
                            .buttonStyle(.plain)

                            Toggle("", isOn: Binding(
                                get: { isEnabled },
                                set: { newVal in
                                    if newVal { parkStore.disabledSourceKeys.remove(site.key) }
                                    else { parkStore.disabledSourceKeys.insert(site.key) }
                                }
                            ))
                            .labelsHidden()
                        }
                    }
                }
            }
            .navigationTitle("搜索隐私与站点")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
            .sheet(item: $webLoginRequest) { req in
                ParkSiteWebSheet(request: req) {
                    parkStore.reloadCurrentFeed()
                }
            }
            .alert(
                "确认手动热更新远程插件？",
                isPresented: $showHotUpdateConfirmAlert
            ) {
                Button("确认拉取并校验", role: .destructive) {
                    Task { await parkStore.hotUpdatePlugins(userConfirmed: true) }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将从 GitHub 官方仓库拉取第三方未签名 JS 插件脚本，并执行白名单文件名、路径边界与 SHA-256 记录校验。你可随时还原并锁定为内置插件源。")
            }
            .alert(
                "导入 \(cookieImportEntry?.name ?? "") Cookie",
                isPresented: Binding(
                    get: { cookieImportEntry != nil },
                    set: { if !$0 { cookieImportEntry = nil } }
                )
            ) {
                TextField("name=value; cf_clearance=...", text: $rawCookieInput)
                Button("导入") {
                    if let site = cookieImportEntry {
                        importRawCookie(for: site, raw: rawCookieInput)
                    }
                    cookieImportEntry = nil
                }
                Button("取消", role: .cancel) { cookieImportEntry = nil }
            } message: {
                Text("粘贴浏览器抓包的 Cookie 字符串，将保存在该站点本机独立沙箱中。")
            }
        }
    }

    private var filteredSources: [ParkIndexEntry] {
        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return parkStore.allSources }
        return parkStore.allSources.filter {
            $0.name.lowercased().contains(q)
                || $0.key.lowercased().contains(q)
                || ($0.description?.lowercased().contains(q) ?? false)
        }
    }

    private func openWebLogin(for site: ParkIndexEntry) {
        Task {
            let mf = try? await ParkJSRuntime.shared.manifest(for: site)
            let url = mf?.account?.loginUrl ?? mf?.homepage ?? "https://\(site.key).com"
            webLoginRequest = ParkWebSheetRequest(
                title: "\(site.name) · 登录/过盾",
                urlString: url,
                sourceKey: site.key,
                domains: mf?.domains ?? []
            )
        }
    }

    private func importRawCookie(for site: ParkIndexEntry, raw: String) {
        Task {
            let mf = try? await ParkJSRuntime.shared.manifest(for: site)
            let domainURL = mf?.account?.cookieUrl ?? mf?.homepage ?? ""
            let count = await ParkNetwork.shared.importRawCookieHeader(raw, for: site.key, domainUrlString: domainURL)
            parkStore.onBanner?(count > 0 ? "已为 \(site.name) 导入 \(count) 项 Cookie" : "未识别到有效 Cookie 或站点地址", count == 0)
        }
    }
}
