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
                HStack(spacing: 8) {
                    Image(systemName: "lock.shield")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(ParkTheme.tint)
                        .fixedSize()
                    Text(displayHost)
                        .font(RelayFont.mono(11.5))
                        .foregroundStyle(Palette.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if isLoading {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Text("独立沙箱")
                            .font(.system(size: 10.5, weight: .semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundStyle(Palette.textTertiary)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(Palette.surface)

                Divider().overlay(Palette.hairline)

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
                    if let url = URL(string: currentURLString.isEmpty ? request.urlString : currentURLString),
                       let scheme = url.scheme?.lowercased(),
                       scheme == "http" || scheme == "https" {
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
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .foregroundStyle(ParkTheme.tint)
                        }
                    }
                }
            }
        }
    }

    private var displayHost: String {
        let raw = currentURLString.isEmpty ? request.urlString : currentURLString
        return URL(string: raw)?.host ?? raw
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

// MARK: - Privacy, Plugin Hot-Update & 98-Site Manager Sheet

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
                    HStack(alignment: .center, spacing: 10) {
                        Image(systemName: ParkJSRuntime.shared.isHotUpdateActive ? "exclamationmark.shield" : "checkmark.shield.fill")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(ParkJSRuntime.shared.isHotUpdateActive ? ParkTheme.accentGold : Palette.success)
                            .fixedSize()
                        VStack(alignment: .leading, spacing: 2) {
                            Text(ParkJSRuntime.shared.isHotUpdateActive ? "已启用手动热更新源" : "已锁定内置安全源（默认）")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(ParkJSRuntime.shared.isHotUpdateActive ? ParkTheme.accentGold : Palette.success)
                                .fixedSize(horizontal: false, vertical: true)
                            Text("各站点 Cookie 与鉴权状态独立沙箱存储")
                                .font(.system(size: 12))
                                .foregroundStyle(Palette.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.vertical, 2)

                    Button {
                        showHotUpdateConfirmAlert = true
                    } label: {
                        HStack(spacing: 10) {
                            Label("手动从官方仓库热更新插件…", systemImage: "arrow.triangle.2.circlepath.icloud")
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 8)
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
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 13.5))
                            .foregroundStyle(Palette.textTertiary)
                        TextField("筛选站点名称或标识…", text: $filterText)
                            .textInputAutocapitalization(.never)
                            .disableAutocorrection(true)
                        if !filterText.isEmpty {
                            Button {
                                filterText = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(Palette.textTertiary)
                            }
                            .buttonStyle(.borderless)
                        }
                    }

                    ForEach(filteredSources) { site in
                        let isEnabled = !parkStore.disabledSourceKeys.contains(site.key)
                        VStack(alignment: .leading, spacing: 9) {
                            HStack(alignment: .top, spacing: 12) {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 6) {
                                        Text(site.name)
                                            .font(.system(size: 15, weight: .semibold))
                                            .foregroundStyle(isEnabled ? Palette.textPrimary : Palette.textSecondary)
                                            .lineLimit(1)
                                            .truncationMode(.tail)

                                        Text(siteCategoryBadge(for: site))
                                            .font(.system(size: 10.5, weight: .semibold))
                                            .lineLimit(1)
                                            .fixedSize(horizontal: true, vertical: false)
                                            .foregroundStyle(ParkTheme.tint)
                                            .padding(.horizontal, 6.5)
                                            .padding(.vertical, 2)
                                            .background(ParkTheme.wash, in: Capsule())
                                            .layoutPriority(1)

                                        Text("v\(site.version)")
                                            .font(RelayFont.mono(10.5))
                                            .lineLimit(1)
                                            .fixedSize(horizontal: true, vertical: false)
                                            .foregroundStyle(Palette.textTertiary)
                                            .layoutPriority(1)
                                    }

                                    if let desc = site.description, !desc.isEmpty {
                                        Text(desc)
                                            .font(.system(size: 12))
                                            .foregroundStyle(Palette.textSecondary)
                                            .lineLimit(2)
                                    } else {
                                        Text(site.key)
                                            .font(RelayFont.mono(11.5))
                                            .foregroundStyle(Palette.textTertiary)
                                            .lineLimit(1)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)

                                Toggle("", isOn: Binding(
                                    get: { isEnabled },
                                    set: { newVal in
                                        if newVal { parkStore.disabledSourceKeys.remove(site.key) }
                                        else { parkStore.disabledSourceKeys.insert(site.key) }
                                    }
                                ))
                                .labelsHidden()
                                .fixedSize()
                            }

                            ParkFlowLayout(horizontalSpacing: 8, verticalSpacing: 6) {
                                Button {
                                    openWebLogin(for: site)
                                } label: {
                                    Label("登录 / 过盾", systemImage: "safari")
                                        .font(.system(size: 12, weight: .medium))
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                        .foregroundStyle(ParkTheme.tint)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5.5)
                                        .background(ParkTheme.wash, in: Capsule())
                                }
                                .buttonStyle(.borderless)

                                Button {
                                    rawCookieInput = ""
                                    cookieImportEntry = site
                                } label: {
                                    Label("导入 Cookie", systemImage: "key.fill")
                                        .font(.system(size: 12, weight: .medium))
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                        .foregroundStyle(Palette.textSecondary)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5.5)
                                        .background(Palette.fieldFill, in: Capsule())
                                }
                                .buttonStyle(.borderless)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.vertical, 4)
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

    private func siteCategoryBadge(for site: ParkIndexEntry) -> String {
        if site.isReverseSearchOnly { return "识图" }
        if site.metadataOnly == true { return "资料" }
        if site.type == "novel" || site.category == "novel" { return "小说" }
        if site.type == "voice" || site.category == "asmr" { return "音声" }
        if site.type == "game" || ["game", "onlineGame"].contains(site.category) { return "游戏" }
        if ["doujin", "gallery", "illustration"].contains(site.category) { return "漫画" }
        if ["anime", "jav", "adult", "aiDrama", "shortvideo", "recording", "live", "feed"].contains(site.category) { return "视频" }
        return "社区"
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
