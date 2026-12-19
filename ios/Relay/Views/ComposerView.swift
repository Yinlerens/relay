import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import UIKit

// MARK: - Pending attachment model

struct PendingAttachment: Identifiable, Equatable, Sendable {
    let id = UUID()
    var filename: String
    var mimeType: String
    var sizeBytes: Int
    var isImage: Bool
    var preview: UIImage?
    var uploaded: Attachment?
    var failed = false

    var isUploading: Bool { uploaded == nil && !failed }

    static func == (lhs: PendingAttachment, rhs: PendingAttachment) -> Bool {
        lhs.id == rhs.id && lhs.uploaded == rhs.uploaded && lhs.failed == rhs.failed
    }
}

enum ImageProcessing {
    /// Redraws (normalizing orientation) and caps the longest edge in pixels.
    /// When `opaque` is true, fills white first so transparent PNGs never turn black in JPEG output.
    static func resized(_ image: UIImage, maxEdge: CGFloat, opaque: Bool = true) -> UIImage {
        let pixelWidth = image.size.width * image.scale
        let pixelHeight = image.size.height * image.scale
        let longest = max(pixelWidth, pixelHeight)
        guard longest > 0 else { return image }
        let ratio = longest > maxEdge ? maxEdge / longest : 1
        let target = CGSize(
            width: max(1, (pixelWidth * ratio).rounded()),
            height: max(1, (pixelHeight * ratio).rounded())
        )
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = opaque
        return UIGraphicsImageRenderer(size: target, format: format).image { ctx in
            if opaque {
                ctx.cgContext.setFillColor(CGColor(gray: 1, alpha: 1))
                ctx.cgContext.fill(CGRect(origin: .zero, size: target))
            }
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }

    static func previewThumbnail(from image: UIImage, maxEdge: CGFloat = 160) -> UIImage {
        Self.resized(image, maxEdge: maxEdge, opaque: false)
    }

    static func jpegPayload(from image: UIImage) -> (data: Data, preview: UIImage)? {
        let scaled = Self.resized(image, maxEdge: 2048, opaque: true)
        guard let data = scaled.jpegData(compressionQuality: 0.82) else { return nil }
        let preview = Self.previewThumbnail(from: scaled, maxEdge: 160)
        return (data, preview)
    }
}

// MARK: - Composer

struct ComposerView: View {
    let sessionId: String
    let style: AgentStyle
    let agentName: String
    @Binding var text: String
    var focusTrigger: Int = 0

    @Environment(AppStore.self) private var store
    @State private var attachments: [PendingAttachment] = []
    @State private var uploadTasks: [UUID: Task<Void, Never>] = [:]
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var showPhotoPicker = false
    @State private var showFileImporter = false
    @State private var isSending = false
    @FocusState private var focused: Bool
    @Namespace private var composerGlassNamespace

    private static let maxUploadBytes = 25 * 1024 * 1024
    private static let maxRawImageBytes = 60 * 1024 * 1024

    private var session: SessionSummary? { store.session(sessionId) }
    private var isRunning: Bool { session?.isRunning ?? false }
    private var trimmedText: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var hasUploading: Bool { attachments.contains(where: \.isUploading) }
    private var hasFailedAttachments: Bool { attachments.contains(where: \.failed) }
    private var canSend: Bool {
        !isSending
            && !hasUploading
            && !hasFailedAttachments
            && (!trimmedText.isEmpty || attachments.contains { $0.uploaded != nil })
    }

    private var slashQuery: String? {
        guard text.hasPrefix("/") else { return nil }
        let afterSlash = text.dropFirst()
        if afterSlash.contains(where: { $0 == " " || $0 == "\n" }) { return nil }
        return String(afterSlash).lowercased()
    }

    private var slashMatches: [SlashCommand] {
        guard let query = slashQuery, let commands = session?.availableCommands, !commands.isEmpty else { return [] }
        guard !query.isEmpty else { return commands }
        let prefixed = commands.filter { $0.name.lowercased().hasPrefix(query) }
        let fuzzy = commands.filter {
            !$0.name.lowercased().hasPrefix(query)
                && ($0.name.lowercased().contains(query) || $0.description.lowercased().contains(query))
        }
        return prefixed + fuzzy
    }

    var body: some View {
        let matches = slashMatches

        GlassGroup(spacing: 10) {
            VStack(spacing: 10) {
                if !matches.isEmpty {
                    SlashCommandTray(commands: matches, style: style) { command in
                        text = "/\(command.name) "
                        Haptics.selection()
                    }
                    .glassEffectID("slash-tray", in: composerGlassNamespace)
                    .transition(.move(edge: .bottom).combined(with: .opacity).combined(with: .scale(scale: 0.97, anchor: .bottom)))
                }

                VStack(spacing: 0) {
                    if !attachments.isEmpty {
                        attachmentStrip
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }

                    HStack(alignment: .bottom, spacing: 8) {
                        attachMenu

                        TextField("给 \(agentName) 发消息…", text: $text, axis: .vertical)
                            .font(RelayFont.body)
                            .lineLimit(1...6)
                            .focused($focused)
                            .padding(.vertical, 9)
                            .tint(style.tint)

                        SendStopButton(isRunning: isRunning, canSend: canSend, isSending: isSending, style: style) {
                            primaryAction()
                        }
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 6)
                }
                .glassRounded(26, tint: focused ? style.glow : nil)
                .glassEffectID("composer-bar", in: composerGlassNamespace)
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 8)
        .animation(.spring(response: 0.34, dampingFraction: 0.86), value: matches.map(\.name))
        .animation(.spring(response: 0.34, dampingFraction: 0.86), value: attachments)
        .animation(.easeInOut(duration: 0.2), value: focused)
        .onChange(of: focusTrigger) { _, _ in
            focused = true
        }
        .onChange(of: sessionId) { _, _ in
            cancelAllUploads(clearAttachments: true)
            isSending = false
        }
        .onDisappear {
            cancelAllUploads(clearAttachments: false)
            attachments.removeAll(where: \.isUploading)
        }
        .photosPicker(isPresented: $showPhotoPicker, selection: $photoItems, maxSelectionCount: 6, matching: .images)
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty else { return }
            let picked = items
            photoItems = []
            Task { await importPhotos(picked) }
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            handleFiles(result)
        }
    }

    // MARK: Subviews

    private var attachMenu: some View {
        Menu {
            Button {
                showPhotoPicker = true
            } label: {
                Label("照片", systemImage: "photo.on.rectangle.angled")
            }
            Button {
                showFileImporter = true
            } label: {
                Label("文件", systemImage: "doc.badge.plus")
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Palette.textSecondary)
                .frame(width: 36, height: 36)
                .background(Circle().fill(Palette.fieldFill))
                .contentShape(Circle())
        }
        .accessibilityLabel("添加附件")
    }

    private var attachmentStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(attachments) { item in
                    AttachmentChip(item: item) {
                        uploadTasks.removeValue(forKey: item.id)?.cancel()
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                            attachments.removeAll { $0.id == item.id }
                        }
                        Haptics.tap(.soft)
                    }
                    .transition(.scale(scale: 0.7).combined(with: .opacity))
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 10)
            .padding(.bottom, 2)
        }
    }

    // MARK: Actions

    private func primaryAction() {
        if isRunning {
            Task { await store.cancel(sessionId: sessionId) }
            return
        }
        guard canSend else { return }
        let targetSessionId = sessionId
        let outgoingText = text
        let outgoingAttachments = attachments
        let uploaded = attachments.compactMap(\.uploaded)
        text = ""
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
            attachments = []
        }
        isSending = true
        Task {
            let ok = await store.send(sessionId: targetSessionId, text: outgoingText, attachments: uploaded)
            if sessionId == targetSessionId {
                isSending = false
            }
            if !ok && sessionId == targetSessionId && text.isEmpty && attachments.isEmpty {
                text = outgoingText
                attachments = outgoingAttachments
            }
        }
    }

    private func importPhotos(_ items: [PhotosPickerItem]) async {
        let targetSessionId = sessionId
        for (index, item) in items.enumerated() {
            guard !Task.isCancelled, sessionId == targetSessionId else { return }
            guard let data = try? await item.loadTransferable(type: Data.self) else {
                store.showBanner("无法读取所选照片")
                continue
            }
            guard !Task.isCancelled, sessionId == targetSessionId else { return }
            guard data.count <= Self.maxRawImageBytes else {
                store.showBanner("所选照片过大，无法处理")
                continue
            }
            let payload: (data: Data, preview: UIImage)? = await Task.detached(priority: .userInitiated) {
                guard let image = UIImage(data: data) else { return nil }
                return ImageProcessing.jpegPayload(from: image)
            }.value
            guard !Task.isCancelled, sessionId == targetSessionId else { return }
            guard let payload else {
                store.showBanner("无法处理所选照片")
                continue
            }
            guard payload.data.count <= Self.maxUploadBytes else {
                store.showBanner("压缩后照片仍超过 25 MB 上限")
                continue
            }
            let stamp = Int(Date().timeIntervalSince1970)
            let pending = PendingAttachment(
                filename: "IMG_\(stamp)_\(index + 1).jpg",
                mimeType: "image/jpeg",
                sizeBytes: payload.data.count,
                isImage: true,
                preview: payload.preview
            )
            startUpload(pending, data: payload.data)
        }
    }

    private func handleFiles(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            store.showBanner("无法打开文件：\(error.localizedDescription)")
        case .success(let urls):
            let targetSessionId = sessionId
            let maxUpload = Self.maxUploadBytes
            let maxRawImage = Self.maxRawImageBytes
            Task {
                for url in urls {
                    guard !Task.isCancelled, sessionId == targetSessionId else { return }
                    let loaded: FileImportOutcome = await Task.detached(priority: .userInitiated) {
                        Self.readAndPrepareFile(url: url, maxUploadBytes: maxUpload, maxRawImageBytes: maxRawImage)
                    }.value
                    guard !Task.isCancelled, sessionId == targetSessionId else { return }
                    switch loaded {
                    case .success(let pending, let payload):
                        startUpload(pending, data: payload)
                    case .failure(let message):
                        store.showBanner(message)
                    }
                }
            }
        }
    }

    private enum FileImportOutcome: Sendable {
        case success(PendingAttachment, Data)
        case failure(String)
    }

    private nonisolated static func readAndPrepareFile(
        url: URL,
        maxUploadBytes: Int,
        maxRawImageBytes: Int
    ) -> FileImportOutcome {
        let accessing = url.startAccessingSecurityScopedResource()
        defer {
            if accessing { url.stopAccessingSecurityScopedResource() }
        }

        var filename = url.lastPathComponent
        let type = UTType(filenameExtension: url.pathExtension)
        let isImage = type?.conforms(to: .image) ?? false

        // Check file size BEFORE loading bytes into RAM to prevent OOM crashes on large files.
        if let resourceValues = try? url.resourceValues(forKeys: [.fileSizeKey]),
           let fileSize = resourceValues.fileSize {
            let preReadLimit = isImage ? maxRawImageBytes : maxUploadBytes
            if fileSize > preReadLimit {
                let limitLabel = isImage ? "60 MB" : "25 MB"
                return .failure("\(filename) 超过 \(limitLabel) 上限")
            }
        }

        guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]) else {
            return .failure("无法读取 \(filename)")
        }

        var mime = type?.preferredMIMEType ?? "application/octet-stream"
        if mime == "application/octet-stream", let type, type.conforms(to: .text) {
            mime = "text/plain"
        }
        var payload = data
        var preview: UIImage?

        if isImage {
            guard data.count <= maxRawImageBytes else {
                return .failure("\(filename) 超过 60 MB 原始图片上限")
            }
            if let image = UIImage(data: data), let jpeg = ImageProcessing.jpegPayload(from: image) {
                payload = jpeg.data
                preview = jpeg.preview
                mime = "image/jpeg"
                filename = (filename as NSString).deletingPathExtension + ".jpg"
            }
        }

        guard payload.count <= maxUploadBytes else {
            return .failure("\(filename) 超过 25 MB 上限")
        }

        let pending = PendingAttachment(
            filename: filename,
            mimeType: mime,
            sizeBytes: payload.count,
            isImage: preview != nil,
            preview: preview
        )
        return .success(pending, payload)
    }

    private func cancelAllUploads(clearAttachments: Bool) {
        let tasks = Array(uploadTasks.values)
        uploadTasks.removeAll()
        for task in tasks {
            task.cancel()
        }
        if clearAttachments {
            attachments.removeAll()
        }
    }

    private func startUpload(_ item: PendingAttachment, data: Data) {
        let targetSessionId = sessionId
        withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
            attachments.append(item)
        }
        Haptics.tap(.soft)
        let scopeKey = store.api(forSession: targetSessionId)?.cacheScopeKey ?? store.api?.cacheScopeKey
        let task = Task {
            defer { uploadTasks.removeValue(forKey: item.id) }
            do {
                let uploaded = try await store.upload(
                    sessionId: targetSessionId,
                    data: data,
                    filename: item.filename,
                    mimeType: item.mimeType
                )
                guard !Task.isCancelled, sessionId == targetSessionId else { return }
                if item.isImage {
                    let decoded: UIImage? = await Task.detached(priority: .utility) {
                        guard !Task.isCancelled, let img = UIImage(data: data) else { return nil }
                        return await img.byPreparingForDisplay() ?? img
                    }.value
                    if let decoded, !Task.isCancelled {
                        AttachmentImageCache.shared.store(decoded, for: uploaded.id, scopeKey: scopeKey)
                    }
                }
                guard !Task.isCancelled, sessionId == targetSessionId else { return }
                if let idx = attachments.firstIndex(where: { $0.id == item.id }) {
                    attachments[idx].uploaded = uploaded
                }
            } catch is CancellationError {
                return
            } catch {
                if Task.isCancelled { return }
                if let urlError = error as? URLError, urlError.code == .cancelled { return }
                guard sessionId == targetSessionId else { return }
                if let idx = attachments.firstIndex(where: { $0.id == item.id }) {
                    attachments[idx].failed = true
                }
                Haptics.error()
                store.showBanner("上传失败：\(error.localizedDescription)")
            }
        }
        uploadTasks[item.id] = task
    }
}

// MARK: - Attachment chip

struct AttachmentChip: View {
    let item: PendingAttachment
    var onRemove: () -> Void

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Group {
                if let preview = item.preview {
                    Image(uiImage: preview)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 58, height: 58)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                } else {
                    HStack(spacing: 8) {
                        Image(systemName: FileChip.symbol(for: item.mimeType, filename: item.filename))
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(Palette.textSecondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.filename)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(Palette.textPrimary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text(RelayFormat.bytes(item.sizeBytes))
                                .font(.system(size: 10.5))
                                .foregroundStyle(Palette.textTertiary)
                        }
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 58)
                    .frame(maxWidth: 190)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Palette.fieldFill))
                }
            }
            .overlay {
                if item.isUploading {
                    ZStack {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(.black.opacity(0.35))
                        ProgressView()
                            .tint(.white)
                    }
                } else if item.failed {
                    ZStack {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(Palette.danger.opacity(0.35))
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.white)
                    }
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(Palette.hairline, lineWidth: 0.6)
            )

            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .heavy))
                    .foregroundStyle(.white)
                    .frame(width: 19, height: 19)
                    .background(Circle().fill(.black.opacity(0.72)))
                    .overlay(Circle().stroke(Color.white.opacity(0.35), lineWidth: 0.6))
            }
            .buttonStyle(.plain)
            .offset(x: 6, y: -6)
            .accessibilityLabel("移除附件")
        }
        .padding(.top, 6)
        .padding(.trailing, 6)
    }
}

// MARK: - Send / Stop morph button

struct SendStopButton: View {
    var isRunning: Bool
    var canSend: Bool
    var isSending: Bool
    var style: AgentStyle
    var action: () -> Void

    private var active: Bool { isRunning || canSend }

    var body: some View {
        Button(action: action) {
            ZStack {
                if isRunning {
                    Circle().fill(Palette.textPrimary)
                } else if canSend {
                    Circle().fill(style.gradient)
                } else {
                    Circle().fill(Palette.fieldFill)
                }
                if isSending && !isRunning {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                } else {
                    Image(systemName: isRunning ? "stop.fill" : "arrow.up")
                        .font(.system(size: isRunning ? 13 : 16, weight: .bold))
                        .foregroundStyle(isRunning ? Palette.canvas : (canSend ? Color.white : Palette.textTertiary))
                        .contentTransition(.symbolEffect(.replace))
                }
            }
            .frame(width: 36, height: 36)
            .shadow(color: canSend && !isRunning ? style.glow.opacity(0.45) : .clear, radius: 8, y: 3)
            .scaleEffect(active ? 1 : 0.92)
        }
        .buttonStyle(.pressable)
        .disabled(!active)
        .animation(.spring(response: 0.32, dampingFraction: 0.68), value: isRunning)
        .animation(.spring(response: 0.32, dampingFraction: 0.68), value: canSend)
        .accessibilityLabel(isRunning ? "停止生成" : "发送")
    }
}

// MARK: - Slash command tray

struct SlashCommandTray: View {
    let commands: [SlashCommand]
    let style: AgentStyle
    var onSelect: (SlashCommand) -> Void

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(commands) { command in
                    Button {
                        onSelect(command)
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            Text("/\(command.name)")
                                .font(RelayFont.mono(14, weight: .semibold))
                                .foregroundStyle(style.tint)
                                .lineLimit(1)
                            VStack(alignment: .leading, spacing: 2) {
                                if !command.description.isEmpty {
                                    Text(command.description)
                                        .font(.system(size: 13))
                                        .foregroundStyle(Palette.textSecondary)
                                        .lineLimit(2)
                                }
                                if let hint = command.hint, !hint.isEmpty {
                                    Text(hint)
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(Palette.textTertiary)
                                        .lineLimit(1)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 11)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.pressable)
                }
            }
            .padding(.vertical, 6)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxHeight: min(CGFloat(commands.count) * 58 + 12, 270))
        .glassRounded(22)
    }
}
