import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// MCP can propose one definition. Only this local review window can save it.
@MainActor
enum AIWorkflowDraft {
    static let didSave = Notification.Name("DeskFuse.AIWorkflowDraft.didSave")
    private static var active: Review?

    static func present(runtime: AppRuntime, name: String, steps: [[String: Any]]) -> String? {
        guard runtime.preferences.isFeatureEnabled(.workflows) else {
            return "工作流功能已关闭。请先在 DeskFuse 设置中启用工作流。"
        }
        guard !runtime.isStopping, runtime.readyAIIntegration?.serviceRunning == true,
              runtime.workflowReady, let session = runtime.workflows else {
            return "本机工作流尚未就绪，请稍后重试。"
        }
        guard active == nil else { return "已有一份工作流草稿待确认，请先在本机处理。" }
        guard (1...WorkflowLimits.maximumStepCount).contains(steps.count) else {
            return WorkflowPresentation.message(WorkflowError.invalidStepCount)
        }
        guard name.rangeOfCharacter(from: CharacterSet.controlCharacters.union(.newlines)) == nil else {
            return "工作流名称不能包含控制字符或换行。"
        }

        // WorkflowStep also models shortcuts and automatic output. Allow only
        // the parameters visible in this review, including no implicit nulls.
        for (index, step) in steps.enumerated() {
            let keys = Set(step.keys)
            let valid: Bool
            switch step["kind"] as? String {
            case "resize": valid = keys == ["kind", "maxEdge"]
            case "convert": valid = keys == ["kind", "format"]
            case "compress":
                valid = keys.count > 1 && keys.isSubset(of: ["kind", "quality", "targetBytes"])
            case "copy": valid = keys == ["kind"] && index > 0 && index == steps.count - 1
            default: valid = false
            }
            guard valid, !step.values.contains(where: { $0 is NSNull }) else {
                return "第 \(index + 1) 步无效。只允许调整尺寸、转换格式、压缩图片，最后可选复制结果。"
            }
        }
        guard let json = try? JSONSerialization.data(withJSONObject: steps),
              let decoded = try? JSONDecoder().decode([WorkflowStep].self, from: json) else {
            return "尺寸、质量和目标字节数须为整数，格式仅支持 jpeg、png、webp、heic。"
        }
        let definition = WorkflowDefinition(
            id: UUID().uuidString.lowercased(), name: name.trimmingCharacters(in: .whitespaces),
            enabled: false, inputType: .image, steps: decoded
        )
        do { try definition.validate() } catch { return WorkflowPresentation.message(error) }
        let review = Review(runtime: runtime, session: session, definition: definition)
        active = review
        review.show()
        return nil
    }

    static func dismiss(runtime: AppRuntime) {
        guard let active, active.runtime === runtime, !active.saving, let window = active.window else { return }
        if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .cancel) }
        window.close()
    }

    @MainActor
    private final class Review: NSObject, ObservableObject, NSWindowDelegate {
        weak var runtime: AppRuntime?
        let session: NativeWorkflowSession
        let definition: WorkflowDefinition
        var window: NSWindow?
        @Published var preview: Preview?
        @Published var previewing = false
        @Published var saving = false
        @Published var saved = false
        @Published var error: String?
        private let cancellation = WorkflowCancellationToken()

        init(runtime: AppRuntime, session: NativeWorkflowSession, definition: WorkflowDefinition) {
            self.runtime = runtime
            self.session = session
            self.definition = definition
        }

        func show() {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 510),
                                  styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.title = "DeskFuse · 审阅 AI 工作流草稿"
            window.isReleasedWhenClosed = false
            window.isRestorable = false
            window.delegate = self
            let hosting = NSHostingController(rootView: ReviewView(review: self))
            hosting.sizingOptions = []
            window.contentViewController = hosting
            window.contentMinSize = NSSize(width: 480, height: 380)
            window.center()
            self.window = window
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
        }

        func windowShouldClose(_ sender: NSWindow) -> Bool { !saving }

        func windowWillClose(_ notification: Notification) {
            cancellation.cancel()
            window = nil
            if AIWorkflowDraft.active === self { AIWorkflowDraft.active = nil }
        }

        func save() async {
            guard window != nil, !previewing, !saving, !saved else { return }
            guard let runtime, !runtime.isStopping, runtime.readyAIIntegration?.serviceRunning == true,
                  runtime.preferences.isFeatureEnabled(.workflows), runtime.workflowReady,
                  runtime.workflows === session else {
                error = "工作流或 AI 服务已关闭或重新启动，请关闭草稿后重新生成。"
                return
            }
            saving = true
            defer { saving = false }
            do {
                try await session.save(definition)
                saved = true
                error = nil
                NotificationCenter.default.post(name: AIWorkflowDraft.didSave, object: runtime)
            } catch {
                self.error = WorkflowPresentation.message(error)
            }
        }

        func chooseSample() async {
            guard let window, window.attachedSheet == nil, !previewing, !saving, !saved else { return }
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.jpeg, .png, .heic, .heif, .webP]
            panel.canChooseDirectories = false
            panel.allowsMultipleSelection = false
            guard await panel.beginSheetModal(for: window) == .OK, let url = panel.url,
                  self.window === window, !saving, !saved else { return }
            preview = nil
            error = nil
            previewing = true
            defer { previewing = false }
            do {
                let steps = definition.steps
                let token = cancellation
                preview = try await Task.detached(priority: .userInitiated) {
                    try Preview(url: url, steps: steps, cancellation: token)
                }.value
            } catch {
                self.error = error is WorkflowError ? WorkflowPresentation.message(error) : "无法读取样图，请重新选择。"
            }
        }
    }

    /// Keep the sample local and in memory. Never invoke clipboard publication.
    private struct Preview: Sendable {
        let image: CGImage
        let details: String

        init(url: URL, steps: [WorkflowStep], cancellation: WorkflowCancellationToken) throws {
            try cancellation.check()
            let limit = WorkflowImageLimits.maximumEncodedBytes
            let properties = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard properties.isRegularFile == true, let size = properties.fileSize, size > 0 else {
                throw WorkflowError.invalidSource
            }
            guard size <= limit else { throw WorkflowError.imageTooLarge }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            guard var data = try handle.read(upToCount: size + 1), data.count == size else {
                throw WorkflowError.sourceChanged
            }
            guard WorkflowImageProcessor.detectFormat(data) != nil else { throw WorkflowError.unsupportedInputType }
            var output: WorkflowImageOutput?
            for step in steps where step.kind != .copy {
                let result = try WorkflowImageProcessor.apply(step: step, data: data, cancellation: cancellation)
                data = result.data
                output = result
            }
            // Like WorkflowExecutor, keep the tightest byte limit even when a
            // later format conversion would otherwise exceed it.
            if let target = steps.compactMap(\.targetBytes).min(), UInt64(data.count) > target {
                let quality = steps.last { $0.kind == .convert || $0.kind == .compress }?.quality ?? 85
                let final = WorkflowStep(kind: .compress, quality: quality, targetBytes: target)
                let result = try WorkflowImageProcessor.apply(step: final, data: data, cancellation: cancellation)
                data = result.data
                output = result
            }
            try cancellation.check()
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: 1024,
            ]
            guard let output, let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                throw WorkflowError.imageDecodeFailed
            }
            image = thumbnail
            let bytes = ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file)
            details = "\(WorkflowPresentation.imageFormat(output.format)) · \(output.width) × \(output.height) · \(bytes)"
        }
    }

    private struct ReviewView: View {
        @ObservedObject var review: Review

        var body: some View {
            VStack(alignment: .leading, spacing: DFSpace.l) {
                Text(verbatim: review.definition.name).font(DFType.title)
                Text("输入一张图片。样图只在本机预览，原图和剪贴板不会更改。保存后请到「工作流」手动启用。")
                    .font(DFType.detail).dfSecondaryText().fixedSize(horizontal: false, vertical: true)
                ScrollView {
                    VStack(alignment: .leading, spacing: DFSpace.m) {
                        ForEach(review.definition.steps.indices, id: \.self) { index in
                            Text("\(index + 1). \(description(review.definition.steps[index]))").font(DFType.body)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(DFMetrics.cardPadding)
                    .dfCard()
                }
                if let preview = review.preview {
                    Image(decorative: preview.image, scale: 1).resizable().scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: 180)
                    Text(preview.details).font(DFType.detail).dfSecondaryText()
                } else if review.previewing {
                    ProgressView("正在本机处理样图…")
                }
                if let error = review.error {
                    Text(error).font(DFType.detail).foregroundStyle(DFPalette.warning)
                }
                HStack {
                    if review.saved {
                        Text("已保存为停用的工作流。").font(DFType.bodyMedium)
                    } else {
                        Button("选择样图预览…") { Task { await review.chooseSample() } }
                            .buttonStyle(.df(.secondary)).disabled(review.previewing || review.saving)
                    }
                    Spacer()
                    Button(review.saved ? "完成" : "取消") { review.window?.close() }
                        .buttonStyle(.df(.secondary)).keyboardShortcut(.cancelAction).disabled(review.saving)
                    if !review.saved {
                        Button(review.saving ? "正在保存…" : "保存工作流") { Task { await review.save() } }
                            .buttonStyle(.df(.primary)).disabled(review.previewing || review.saving)
                    }
                }
            }
            .padding(DFSpace.xl)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }

        private func description(_ step: WorkflowStep) -> String {
            switch step.kind {
            case .resize: return "将最长边限制为 \(step.maxEdge ?? 0) 像素"
            case .convert: return "转换为 \(WorkflowPresentation.imageFormat(step.format))"
            case .compress:
                let target = step.targetBytes.map { "，目标不超过 \($0) 字节" } ?? ""
                return "压缩图片，质量 \(step.quality)%\(target)"
            case .copy: return "运行时将结果复制到剪贴板"
            default: return WorkflowPresentation.stepKind(step.kind)
            }
        }
    }
}
