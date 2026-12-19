import SwiftUI
import UniformTypeIdentifiers

// MARK: - Gacha Import / Local PC Scan / Backup Sheet

struct SilverGachaImportSheet: View {
    @Environment(SilverStore.self) private var silver
    @Environment(\.dismiss) private var dismiss

    @State private var redirectText = ""
    @State private var showFileImporter = false
    @State private var exportURL: URL? = nil

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if silver.localAPIProvider?() != nil {
                        if let status = silver.localNodeStatus {
                            LabeledContent("日志目录状态", value: status.available ? "已就绪" : "未检测到目录")
                            LabeledContent("电脑节点已存记录", value: "\(status.storedPullCount) 条")
                            if !status.discoveredPools.isEmpty {
                                ForEach(status.discoveredPools) { pool in
                                    LabeledContent(
                                        pool.poolName,
                                        value: pool.timestamp > 0
                                            ? SharedDateFormatters.formatDate(
                                                Date(timeIntervalSince1970: TimeInterval(pool.timestamp)),
                                                format: "MM-dd HH:mm"
                                            )
                                            : pool.sourceFile
                                    )
                                    .font(.system(size: 13))
                                }
                            } else if status.available {
                                Text("暂未发现破幕链接。请在电脑游戏内打开想同步的卡池「破幕记录」页面后点击下方扫描。")
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(Palette.textSecondary)
                            }
                        } else if let nodeErr = silver.localNodeError {
                            Label(nodeErr, systemImage: "exclamationmark.triangle.fill")
                                .font(.system(size: 12.5))
                                .foregroundStyle(Palette.danger)
                        } else {
                            Text("已配对局域网 Windows 电脑节点，可直接只读扫描本地 cef3*.log 中的破幕链接。")
                                .font(.system(size: 12.5))
                                .foregroundStyle(Palette.textSecondary)
                        }

                        Button {
                            Haptics.tap()
                            Task {
                                if await silver.scanFromLocalNode() {
                                    dismiss()
                                }
                            }
                        } label: {
                            HStack {
                                Spacer()
                                if silver.isScanningLocal {
                                    ProgressView()
                                } else {
                                    Label("从电脑节点同步破幕记录", systemImage: "desktopcomputer.and.arrow.down")
                                        .fontWeight(.semibold)
                                }
                                Spacer()
                            }
                        }
                        .disabled(silver.isScanningLocal)

                        if let feedback = silver.localScanFeedback {
                            Label(
                                feedback,
                                systemImage: silver.localScanFeedbackIsError ? "xmark.octagon.fill" : "checkmark.circle.fill"
                            )
                            .font(.system(size: 12.5))
                            .foregroundStyle(silver.localScanFeedbackIsError ? Palette.danger : Palette.success)
                        }

                        if !silver.lastLocalScanResults.isEmpty {
                            ForEach(silver.lastLocalScanResults) { res in
                                HStack {
                                    Image(systemName: res.status == "ok" ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                        .foregroundStyle(res.status == "ok" ? Palette.success : Palette.warning)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("\(res.poolName)（池 \(res.poolId)）")
                                            .font(.system(size: 13, weight: .medium))
                                        Text(res.status == "ok" ? "拉取 \(res.fetched) 条，新增 \(res.added) 条" : (res.error ?? "抓取失败"))
                                            .font(.system(size: 11.5))
                                            .foregroundStyle(Palette.textSecondary)
                                    }
                                }
                            }
                        }
                    } else {
                        Text("未配对局域网电脑节点。若在电脑上运行了 Relay 节点，在设置中连接局域网电脑节点后即可免复制一键抓日志。")
                            .font(.system(size: 12.5))
                            .foregroundStyle(Palette.textSecondary)
                    }
                } header: {
                    Text("Windows 电脑节点同步")
                } footer: {
                    Text("官方破幕链接的 ticket 为一次性票据（游戏打开即消费）。请在电脑运行 server/scripts/silver-capture.ps1 一键抓取各卡池记录（自动推送云端与电脑节点），再点「云同步」或上方按钮拉取。")
                }

                Section {
                    TextField(
                        "粘贴 https://pd-release-cn-gacha.happyelement.com.cn/gacha/redirect?... 或整段 cef3.log",
                        text: $redirectText,
                        axis: .vertical
                    )
                    .lineLimit(3...6)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                    Button {
                        Task {
                            if await silver.importRedirectURLs(redirectText) {
                                dismiss()
                            }
                        }
                    } label: {
                        HStack {
                            Spacer()
                            if silver.isImportingGacha {
                                ProgressView()
                            } else {
                                Text("解析链接并读取记录").fontWeight(.semibold)
                            }
                            Spacer()
                        }
                    }
                    .disabled(silver.isImportingGacha || redirectText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } header: {
                    Text("手动粘贴破幕链接 / 日志片段")
                } footer: {
                    Text("支持一次粘贴多条不同卡池的链接，自动提取每个卡池最新签名 URL 逐页拉取。")
                }

                Section("本地 JSON 永久备份（突破 6 个月限制）") {
                    Button("从文件导入备份 JSON") {
                        showFileImporter = true
                    }
                    if !silver.pulls.isEmpty {
                        if let exportURL {
                            ShareLink("分享 / 导出当前破幕备份", item: exportURL)
                        } else {
                            Button("生成破幕备份 JSON") {
                                Task {
                                    if let data = try? await silver.exportBackupData() {
                                        let tmp = FileManager.default.temporaryDirectory
                                            .appendingPathComponent("silver-palace-gacha-backup.json")
                                        try? data.write(to: tmp, options: [.atomic])
                                        exportURL = tmp
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("导入破幕记录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                }
            }
            .task {
                await silver.refreshLocalNodeStatus()
            }
            .fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.json]) { result in
                guard case .success(let url) = result else { return }
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                if let data = try? Data(contentsOf: url) {
                    Task {
                        if await silver.importBackupJSON(data) {
                            dismiss()
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Data & Cache Status Sheet

struct SilverDataSheet: View {
    @Environment(SilverStore.self) private var silver
    @Environment(\.dismiss) private var dismiss

    var onOpenGachaImport: () -> Void

    var body: some View {
        NavigationStack {
            List {
                Section("图鉴资料库缓存") {
                    LabeledContent("资料库版本", value: silver.codex.gameVersion.isEmpty ? "未同步" : "v\(silver.codex.gameVersion)")
                    LabeledContent("角色图鉴", value: "\(silver.codex.characters.count) 名（详情缓存 \(silver.detailsByCharacterId.count)）")
                    LabeledContent("动机图鉴", value: "\(silver.codex.motives.count) 件")
                    LabeledContent("行装套装", value: "\(silver.codex.equipmentSuits.count) 套")
                    Button {
                        Task { await silver.refreshCodex(force: true) }
                    } label: {
                        HStack {
                            Text("立即检查并更新图鉴")
                            Spacer()
                            if silver.isLoadingCodex {
                                ProgressView().controlSize(.small)
                            }
                        }
                    }
                    .disabled(silver.isLoadingCodex)
                }

                Section("破幕记录与同步") {
                    LabeledContent("本地破幕记录", value: "\(silver.pulls.count) 条")
                    LabeledContent("已记录卡池", value: "\(silver.poolSummaries.count) 个")
                    if let syncText = silver.lastCloudSyncText {
                        LabeledContent("最近云端同步", value: syncText)
                    }

                    if silver.localAPIProvider?() != nil {
                        Button {
                            Haptics.tap()
                            Task { await silver.scanFromLocalNode() }
                        } label: {
                            HStack {
                                Text("从 Windows 电脑节点同步记录")
                                Spacer()
                                if silver.isScanningLocal {
                                    ProgressView().controlSize(.small)
                                }
                            }
                        }
                        .disabled(silver.isScanningLocal)

                        if let feedback = silver.localScanFeedback {
                            Label(
                                feedback,
                                systemImage: silver.localScanFeedbackIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"
                            )
                            .font(.system(size: 12.5))
                            .foregroundStyle(silver.localScanFeedbackIsError ? Palette.danger : Palette.success)
                        } else if let nodeErr = silver.localNodeError {
                            Label(nodeErr, systemImage: "exclamationmark.triangle.fill")
                                .font(.system(size: 12.5))
                                .foregroundStyle(Palette.danger)
                        }
                    }

                    if silver.relayAPIProvider?() != nil {
                        Button {
                            Task { await silver.syncFromRelayServer(showToast: true) }
                        } label: {
                            HStack {
                                Text("从 Relay 主服务端同步破幕历史")
                                Spacer()
                                if silver.isSyncingCloud {
                                    ProgressView().controlSize(.small)
                                }
                            }
                        }
                        .disabled(silver.isSyncingCloud)
                    }

                    Button("导入 / 导出破幕记录") {
                        onOpenGachaImport()
                    }
                }

                Section("关于白银之城模块") {
                    Text("角色技能、Lv.1–20 倍率、潜能、动机与行装数据来自实时中文图鉴资料库并持久化至本地离线缓存；由于游戏暂未开放官方战绩社区 API，当前不同步实时账号面板，角色持有状态由破幕记录自动关联并支持手动标记。")
                        .font(.system(size: 12.5))
                        .foregroundStyle(Palette.textSecondary)
                }
            }
            .navigationTitle("白银之城数据与同步")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}
