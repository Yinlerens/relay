import Photos
import SwiftUI
import UIKit

/// Full-screen zoomable lightbox for authenticated image attachments.
struct LightboxView: View {
    private enum SaveState: Equatable {
        case idle
        case saving
        case saved
        case failed
    }

    let attachment: Attachment
    var sessionId: String? = nil

    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var image: UIImage?
    @State private var failed = false
    @State private var reloadToken = 0
    @State private var scale: CGFloat = 1
    @State private var baseScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var baseOffset: CGSize = .zero
    @State private var chromeVisible = true
    @State private var saveState: SaveState = .idle

    var body: some View {
        ZStack {
            Color.black
                .ignoresSafeArea()

            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .scaleEffect(scale)
                    .offset(offset)
                    .gesture(magnify)
                    .gesture(panDrag, isEnabled: scale > 1.01)
                    .onTapGesture(count: 2) {
                        Haptics.tap(.soft)
                        withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) {
                            if scale > 1.01 {
                                resetZoom()
                            } else {
                                scale = 2.5
                                baseScale = 2.5
                            }
                        }
                    }
                    .onTapGesture {
                        withAnimation(.easeInOut(duration: 0.2)) { chromeVisible.toggle() }
                    }
                    .ignoresSafeArea()
                    .transition(.opacity)
            } else if failed {
                VStack(spacing: 14) {
                    Image(systemName: "photo.badge.exclamationmark")
                        .font(.system(size: 36, weight: .light))
                        .foregroundStyle(.white.opacity(0.65))
                    Text("图片加载失败")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.white.opacity(0.85))
                    Button {
                        Haptics.tap(.soft)
                        reloadToken += 1
                    } label: {
                        Label("重试", systemImage: "arrow.clockwise")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 9)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.capsule)
                }
                .padding(24)
            } else {
                ProgressView()
                    .tint(.white)
                    .controlSize(.large)
            }
        }
        .overlay(alignment: .topTrailing) {
            if chromeVisible {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .padding(.trailing, 18)
                .padding(.top, 8)
                .transition(.opacity)
                .accessibilityLabel("关闭")
            }
        }
        .overlay(alignment: .bottom) {
            if chromeVisible {
                HStack(spacing: 12) {
                    Text(attachment.filename)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white.opacity(0.9))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let image {
                        Button {
                            Task { await saveToPhotoLibrary(image) }
                        } label: {
                            Group {
                                switch saveState {
                                case .saving:
                                    ProgressView()
                                        .tint(.white)
                                        .controlSize(.small)
                                case .saved:
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundStyle(Palette.success)
                                case .failed:
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundStyle(Palette.warning)
                                case .idle:
                                    Image(systemName: "square.and.arrow.down")
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundStyle(.white)
                                }
                            }
                            .frame(width: 24, height: 24)
                        }
                        .buttonStyle(.plain)
                        .disabled(saveState == .saving)
                        .accessibilityLabel("保存到相册")

                        ShareLink(
                            item: Image(uiImage: image),
                            preview: SharePreview(attachment.filename, image: Image(uiImage: image))
                        ) {
                            Image(systemName: "square.and.arrow.up")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 24, height: 24)
                        }
                    }
                }
                .padding(.horizontal, 18)
                .frame(height: 44)
                .glassCapsule()
                .padding(.bottom, 16)
                .transition(.opacity)
            }
        }
        .relayBannerOverlay()
        .environment(\.colorScheme, .dark)
        .statusBarHidden(!chromeVisible)
        .task(id: "\(attachment.id)|\(reloadToken)") {
            image = nil
            failed = false
            resetZoom()
            let resolvedAPI = sessionId.flatMap({ store.api(forSession: $0) }) ?? store.api
            if let cached = AttachmentImageCache.shared.cached(attachment.id, scopeKey: resolvedAPI?.cacheScopeKey) {
                image = cached
                return
            }
            guard let api = resolvedAPI else {
                failed = true
                return
            }
            let loaded = await AttachmentImageCache.shared.image(for: attachment.id, api: api)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.25)) {
                image = loaded
                failed = loaded == nil
            }
        }
    }

    private var magnify: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                scale = min(max(baseScale * value.magnification, 1), 6)
            }
            .onEnded { _ in
                baseScale = scale
                if scale <= 1.01 {
                    withAnimation(.spring(response: 0.4, dampingFraction: 0.82)) { resetZoom() }
                }
            }
    }

    private var panDrag: some Gesture {
        DragGesture()
            .onChanged { value in
                offset = CGSize(
                    width: baseOffset.width + value.translation.width,
                    height: baseOffset.height + value.translation.height
                )
            }
            .onEnded { _ in
                baseOffset = offset
            }
    }

    private func resetZoom() {
        scale = 1
        baseScale = 1
        offset = .zero
        baseOffset = .zero
    }

    private func saveToPhotoLibrary(_ imageToSave: UIImage) async {
        guard saveState != .saving else { return }
        saveState = .saving
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            saveState = .failed
            Haptics.error()
            store.showBanner("请在系统设置中允许 Relay 保存图片到相册")
            return
        }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAsset(from: imageToSave)
            }
            saveState = .saved
            Haptics.success()
            try? await Task.sleep(for: .seconds(2))
            if saveState == .saved {
                saveState = .idle
            }
        } catch {
            saveState = .failed
            Haptics.error()
            store.showBanner("保存图片失败：\(error.localizedDescription)")
        }
    }
}
