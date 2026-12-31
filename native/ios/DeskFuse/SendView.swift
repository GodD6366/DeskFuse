import CoreTransferable
import ImageIO
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct SendView: View {
    let session: QuickShare
    let sent: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var text = ""
    @State private var photo: PhotosPickerItem?
    @State private var pickingFile = false
    @State private var draft: OutboxItem?
    @State private var operation: Task<Void, Never>?
    @State private var status = ""
    @State private var errorMessage: String?

    private var hasFile: Bool {
        if let draft, case .file = draft.content { return true }
        return false
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if let draft, case .file(let file) = draft.content {
                        AttachmentPreview(file: file).id(draft.id).frame(maxWidth: .infinity)
                        Button("移除", role: .destructive) { clearDraft() }
                    } else {
                        TextField("输入文字或链接", text: $text, axis: .vertical)
                            .lineLimit(4...10).autocorrectionDisabled()
                            .onChange(of: text) { clearDraft() }
                        PasteButton(payloadType: String.self) { values in
                            text += values.joined(separator: "\n")
                        }
                        if text.isEmpty {
                            PhotosPicker(selection: $photo, matching: .images, preferredItemEncoding: .current) {
                                Label("选择照片", systemImage: "photo")
                            }
                            if session.desktop == .windows {
                                Button("选择文件", systemImage: "folder") { pickingFile = true }
                            }
                        }
                    }
                } footer: {
                    Text(session.desktop == .mac
                        ? "一次发送文字或一张照片。内容会加入 Mac 历史，可能同步到其他已配对电脑。"
                        : "一次发送文字或一个文件。请在 Windows 上确认接收。")
                    Text("文件和照片上限为 64 MiB。快传未加密，请勿发送敏感内容。")
                }
                .disabled(operation != nil)

                Section {
                    if let errorMessage {
                        Label(errorMessage, systemImage: "exclamationmark.triangle")
                    }
                    if operation != nil {
                        ProgressView(status)
                    } else {
                        Button(errorMessage != nil && draft != nil ? "重试发送" : "发送", action: send)
                            .frame(maxWidth: .infinity)
                            .disabled(!hasFile && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            .navigationTitle("发送到 \(session.desktop.rawValue)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        operation?.cancel()
                        dismiss()
                    }
                }
            }
            .onChange(of: photo) {
                guard let photo else { return }
                self.photo = nil
                prepare {
                    guard let selection = try await photo.loadTransferable(type: PickedPhoto.self) else {
                        throw QuickShareError.photoFormat
                    }
                    return selection.file
                }
            }
            .fileImporter(isPresented: $pickingFile, allowedContentTypes: [.data]) { result in
                switch result {
                case .success(let url): prepare { try await Attachment.read(url) }
                case .failure: errorMessage = QuickShareError.invalidFile.errorDescription
                }
            }
        }
        .interactiveDismissDisabled(operation != nil)
        .onDisappear { operation?.cancel() }
        .privacySensitive()
        .overlay {
            if phase != .active { Color(uiColor: .systemBackground).ignoresSafeArea() }
        }
    }

    private func clearDraft() {
        draft = nil
        errorMessage = nil
    }

    private func prepare(_ read: @escaping @MainActor () async throws -> Attachment) {
        guard operation == nil else { return }
        clearDraft()
        status = "正在读取…"
        operation = Task {
            defer { operation = nil }
            do {
                let file = try await read()
                try Task.checkCancellation()
                draft = OutboxItem(content: .file(file))
            } catch {
                if !Task.isCancelled { errorMessage = message(for: error) }
            }
        }
    }

    private func send() {
        guard operation == nil else { return }
        let item = draft ?? OutboxItem(content: .text(text))
        draft = item
        status = "正在发送…"
        errorMessage = nil
        operation = Task {
            defer { operation = nil }
            do {
                let result = try await session.send(item)
                try Task.checkCancellation()
                sent(result)
            } catch {
                if !Task.isCancelled { errorMessage = message(for: error) }
            }
        }
    }
}

/// Read the provider's temporary file inside the import callback, with the same cap as Files.
private struct PickedPhoto: Transferable {
    let file: Attachment

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            let original = try await Attachment.read(received.file)
            guard let source = CGImageSourceCreateWithData(original.data as CFData, nil),
                  let identifier = CGImageSourceGetType(source) as String?,
                  let type = UTType(identifier), type.conforms(to: .image),
                  let ext = type.preferredFilenameExtension else { throw QuickShareError.photoFormat }
            return PickedPhoto(file: try Attachment(name: "Photo.\(ext)", data: original.data))
        }
    }
}
