import PDFKit
import SwiftUI

/// A file, folder or image that travelled with a message. The host writes
/// them into the text of the message itself: a reference line for each, and
/// below a footer carrying the contents it handed the model.
struct MessageAttachment: Codable, Equatable, Identifiable {
    enum Kind: String, Codable { case file, folder, image }
    var id = UUID()
    var kind: Kind
    var name: String
    var path: String
    /// What the host inlined for the model, when it did.
    var content: String?
    var tokens: Int?
    var isPaste: Bool
    /// For a picture this phone has only just sent: the key its bytes are
    /// cached under, so a host echo can adopt the durable path without
    /// losing the picture the person already saw.
    var memoryKey: String?
    /// A picture flattened into the message as a data URL. Never a path.
    var inlineData: String?

    var title: String { isPaste ? "Pasted content" : name }

    var detail: String {
        var parts: [String] = []
        if let content {
            let bytes = content.utf8.count
            parts.append(bytes < 1024 ? "\(bytes) B"
                         : bytes < 1_048_576 ? String(format: "%.1f KB", Double(bytes) / 1024)
                         : String(format: "%.1f MB", Double(bytes) / 1_048_576))
        }
        if let tokens { parts.append("\(tokens) tokens") }
        if parts.isEmpty { parts.append(kind == .image ? "Image" : kind == .folder ? "Folder" : "File") }
        return parts.joined(separator: " · ")
    }

    var symbol: String {
        switch kind {
        case .image: return "photo"
        case .folder: return "folder"
        case .file: return "doc.text"
        }
    }

    /// Markdown files read better rendered; everything else is shown as written.
    var rendersMarkdown: Bool { name.lowercased().hasSuffix(".md") || name.lowercased().hasSuffix(".markdown") }

    /// Splits a host message into what the person typed and what rode along.
    /// Text with no attachment in it comes back unchanged.
    static func split(_ raw: String) -> (text: String, attachments: [MessageAttachment]) {
        guard raw.contains("@file:") || raw.contains("@folder:")
                || raw.contains("[The user attached an image")
                || raw.contains("[image]") || raw.contains("[screenshot]")
                || raw.contains("data:image/")
                || raw.contains("--- Attached Context ---") else { return (raw, []) }

        var body = raw
        var footer = ""
        if let marker = raw.range(of: "--- Attached Context ---") {
            body = String(raw[..<marker.lowerBound])
            footer = String(raw[marker.upperBound...])
        }
        // A message that only carries host warnings keeps them: they are
        // not attachments, and they are not words the person wrote either.
        if let warnings = body.range(of: "--- Context Warnings ---") { body = String(body[..<warnings.lowerBound]) }

        let contents = Self.footerContents(footer)
        var attachments: [MessageAttachment] = []
        var kept: [String] = []
        var consumed = Set<Int>()
        var fence: Character?
        // An `[image]` marker with the path on the following line (the
        // vision_analyze form) is one card, not a card and a stray line.
        var pendingImage: Int?

        for rawLine in body.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") || line.hasPrefix("~~~"), let marker = line.first {
                if fence == marker { fence = nil } else if fence == nil { fence = marker }
                kept.append(rawLine)
                continue
            }
            if fence != nil { kept.append(rawLine); continue }

            if let ref = Self.reference(line) {
                var item = MessageAttachment(kind: ref.kind, name: Self.fileName(ref.path), path: ref.path,
                                             content: nil, tokens: nil, isPaste: Self.isPaste(ref.path))
                if let found = Self.footerEntry(contents, path: ref.path, name: item.name, consumed: &consumed) {
                    item.content = found.content; item.tokens = found.tokens
                }
                attachments.append(item)
                pendingImage = nil
            } else if let vision = Self.visionPath(line) {
                if let pending = pendingImage, pending < attachments.count,
                   attachments[pending].kind == .image, attachments[pending].path.isEmpty {
                    attachments[pending].path = vision
                } else {
                    attachments.append(MessageAttachment(kind: .image, name: Self.fileName(vision), path: vision,
                                                         content: nil, tokens: nil, isPaste: false))
                }
                pendingImage = nil
            } else if line == "[image]" || line == "[screenshot]" {
                // A placeholder with the path still to come; an honest
                // unavailable card if none ever arrives.
                attachments.append(MessageAttachment(kind: .image, name: "Image", path: "",
                                                     content: nil, tokens: nil, isPaste: false))
                pendingImage = attachments.count - 1
            } else if let image = Self.imageNote(line) {
                attachments.append(MessageAttachment(kind: .image, name: image.name, path: image.path ?? "",
                                                     content: nil, tokens: nil, isPaste: false))
                pendingImage = attachments.count - 1
            } else if line.hasPrefix("data:image/"), line.contains(";base64,"), !line.contains(where: \.isWhitespace) {
                // A flattened inline picture is never chat text or a filesystem path.
                attachments.append(MessageAttachment(kind: .image, name: "Image", path: "",
                                                     content: nil, tokens: nil, isPaste: false,
                                                     inlineData: line))
                pendingImage = nil
            } else {
                if pendingImage != nil { pendingImage = nil }
                kept.append(rawLine)
            }
        }

        // Contents the footer carries for a file the body never named.
        for (index, found) in contents.enumerated() where !consumed.contains(index)
                && !attachments.contains(where: { $0.path == found.path }) {
            attachments.append(MessageAttachment(kind: .file, name: Self.fileName(found.path), path: found.path,
                                                 content: found.content, tokens: found.tokens,
                                                 isPaste: Self.isPaste(found.path)))
        }

        guard !attachments.isEmpty || !footer.isEmpty else { return (raw, []) }
        while kept.last?.isEmpty == true { kept.removeLast() }
        let typed = Self.flattenKept(kept)
        return (typed, attachments)
    }

    /// Keeps one blank line between paragraphs and drops the doubled blanks
    /// left where an attachment line was removed, so a picture between two
    /// paragraphs does not leave a gap of its own.
    private static func flattenKept(_ lines: [String]) -> String {
        var out = ""
        for line in lines {
            if line.isEmpty, out.hasSuffix("\n\n") { continue }
            out += line + "\n"
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The footer entry that belongs to a reference, consuming it so the
    /// footer-only pass below does not add it a second time. The path wins;
    /// the file name is the fallback for a host that rewrote it.
    private static func footerEntry(_ contents: [(path: String, tokens: Int?, content: String)],
                                    path: String, name: String,
                                    consumed: inout Set<Int>) -> (path: String, tokens: Int?, content: String)? {
        if let index = contents.firstIndex(where: { $0.path == path }) {
            consumed.insert(index); return contents[index]
        }
        guard let index = contents.firstIndex(where: { fileName($0.path) == name }) else { return nil }
        consumed.insert(index); return contents[index]
    }

    private static func reference(_ line: String) -> (kind: Kind, path: String)? {
        for (prefix, kind) in [("@file:", Kind.file), ("@folder:", Kind.folder)] where line.hasPrefix(prefix) {
            var path = String(line.dropFirst(prefix.count))
            guard !path.contains("\n"), !path.contains(" @"),
                  !path.contains("://"), !path.lowercased().hasPrefix("data:") else { return nil }
            let quoted = (path.hasPrefix("`") && path.hasSuffix("`"))
                || (path.hasPrefix("\"") && path.hasSuffix("\""))
                || (path.hasPrefix("'") && path.hasSuffix("'"))
            path = quoted ? String(path.dropFirst().dropLast())
                          : path.trimmingCharacters(in: .whitespaces)
            return path.isEmpty ? nil : (kind, path)
        }
        return nil
    }

    /// The host's second line for a picture: where it keeps the bytes.
    private static func visionPath(_ line: String) -> String? {
        let prefix = "[Examine it with the vision_analyze tool using image_url: "
        guard line.hasPrefix(prefix), line.hasSuffix("]") else { return nil }
        let path = String(line.dropFirst(prefix.count).dropLast())
            .trimmingCharacters(in: CharacterSet(charactersIn: "`\"' ").union(.whitespaces))
        return path.isEmpty ? nil : path
    }

    /// The host's note for a picture: its name on the first line and, on the
    /// second, where the host keeps it (`image_url:`), which is what the
    /// thumbnail is fetched by.
    private static func imageNote(_ line: String) -> (name: String, path: String?)? {
        guard line.hasPrefix("[The user attached an image:") else { return nil }
        let name = line.dropFirst("[The user attached an image:".count).prefix { $0 != "]" && $0 != "\n" }
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        var path: String?
        if let range = line.range(of: "image_url:") {
            let found = line[range.upperBound...].prefix { $0 != "]" && $0 != "\n" }
                .trimmingCharacters(in: CharacterSet(charactersIn: "`\"' ").union(.whitespaces))
            path = found.isEmpty ? nil : found
        }
        return (trimmed.isEmpty ? "Image" : trimmed, path)
    }

    /// Each "📄 @file:path (N tokens)" entry with the fenced text under it.
    /// The fence closes at the entry's own last fence, since the text inside
    /// can hold fences of its own. The path may contain spaces; the token
    /// count is the last thing on the line.
    private static func footerContents(_ footer: String) -> [(path: String, tokens: Int?, content: String)] {
        let header = /(?m)^(?:[^\n@]*?@(?:file|folder):)(?P<path>.+?)(?:\s+\((?P<tokens>[\d,]+)\s+tokens?\))?[ \t]*$/
        let matches = footer.matches(of: header)
        var result: [(String, Int?, String)] = []
        for (index, match) in matches.enumerated() {
            let end = index + 1 < matches.count ? matches[index + 1].range.lowerBound : footer.endIndex
            var chunk = String(footer[match.range.upperBound..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard chunk.hasPrefix("```") else { continue }
            if let eol = chunk.firstIndex(of: "\n") { chunk = String(chunk[chunk.index(after: eol)...]) } else { continue }
            if let close = chunk.range(of: "```", options: .backwards) { chunk = String(chunk[..<close.lowerBound]) }
            let tokens = match.2.flatMap { Int($0.replacingOccurrences(of: ",", with: "")) }
            result.append((String(match.1).trimmingCharacters(in: .whitespaces), tokens,
                           chunk.trimmingCharacters(in: .newlines)))
        }
        return result
    }

    private static func fileName(_ path: String) -> String {
        let name = URL(fileURLWithPath: path).lastPathComponent
        return name.replacingOccurrences(of: #"^[0-9A-Fa-f]{8}-(?:[0-9A-Fa-f]{4}-){3}[0-9A-Fa-f]{12}-"#, with: "", options: .regularExpression)
    }

    private static func isPaste(_ path: String) -> Bool {
        fileName(path).range(of: #"^pasted_content_[\w-]+\.txt$"#, options: .regularExpression) != nil
    }
}

/// An attachment in the transcript: one quiet row, tapped to read it whole.
struct AttachmentCard: View {
    let attachment: MessageAttachment
    let scope: AttachmentScope
    var grouped = false
    private static let columnWidth: CGFloat = 300
    @State private var open = false

    var body: some View {
        if attachment.kind == .image { ImageAttachmentView(attachment: attachment, scope: scope) } else { card }
    }

    private var card: some View {
        Button { open = true } label: {
            HStack(spacing: 12) {
                Image(systemName: attachment.symbol)
                    .font(.system(size: 18)).foregroundStyle(.secondary)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(attachment.title).font(.system(size: 15, weight: .medium)).lineLimit(1)
                    Text(attachment.detail).font(.caption).foregroundStyle(.secondary)
                }
                if attachment.content != nil {
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            // This is an ideal, not a fixed width. BubbleRow can still offer
            // less on narrow screens and the label can wrap or truncate.
            .frame(minWidth: 0, idealWidth: grouped ? Self.columnWidth : nil,
                   maxWidth: Self.columnWidth, alignment: .leading)
            .background(Color.surface, in: RoundedRectangle(cornerRadius: BubbleMetrics.cornerRadius))
            .contentShape(RoundedRectangle(cornerRadius: BubbleMetrics.cornerRadius))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(attachment.title), \(attachment.detail)")
        .accessibilityHint(attachment.content != nil ? "Opens the full content" : "Loads and opens the file")
        .sheet(isPresented: $open) { AttachmentViewer(attachment: attachment, scope: scope) }
    }
}

/// The whole text of an attachment, scrollable and selectable.
struct AttachmentViewer: View {
    let attachment: MessageAttachment
    let scope: AttachmentScope
    // Unsent files have no remote path. Their bounded draft bytes are
    // sufficient for a local preview; never try the host for them.
    var localData: Data? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false
    @State private var loadedText: String?
    @State private var pdf: PDFDocument?
    @State private var loading = true
    @State private var failed = false

    private var previewText: String? { loadedText ?? attachment.content }

    /// The preview reloads when the file or its conversation scope changes,
    /// so a delayed result from the old conversation cannot land in the new one.
    var previewKey: String {
        if localData != nil { return "draft:" + attachment.id.uuidString }
        return AttachmentKey(scope: scope, identity: attachment.path).cacheKey
    }

    var body: some View {
        NavigationStack {
            Group {
                if let pdf {
                    AttachmentPDFView(document: pdf)
                } else if let text = previewText {
                    ScrollView {
                        Group {
                            if attachment.rendersMarkdown, let rendered = try? AttributedString(
                                markdown: text,
                                options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
                                Text(rendered)
                            } else {
                                Text(text).font(.system(size: 14, design: .monospaced))
                            }
                        }
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                    }
                } else if loading {
                    ProgressView("Loading attachment")
                } else {
                    ContentUnavailableView("Preview unavailable", systemImage: "doc.badge.ellipsis",
                                           description: Text("This file could not be read."))
                }
            }
            .navigationTitle(attachment.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        UIPasteboard.general.string = previewText
                        copied = true
                    } label: {
                        Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                    .disabled(previewText == nil)
                }
                ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } }
            }
        }
        .presentationDetents([.large])
        .task(id: previewKey) {
            guard attachment.content == nil else {
                loadedText = attachment.content
                loading = false
                return
            }
            pdf = nil; loadedText = nil; failed = false; loading = true
            defer { if !Task.isCancelled { loading = false } }
            let data: Data
            if let localData {
                data = localData
            } else {
                guard !attachment.path.isEmpty else { failed = true; return }
                let key = AttachmentKey(scope: scope, identity: attachment.path)
                guard let fetched = await AttachmentImages.shared.file(for: key) else {
                    if !Task.isCancelled { failed = true }
                    return
                }
                data = fetched
            }
            guard !Task.isCancelled else { return }
            if let document = PDFDocument(data: data) {
                pdf = document
            } else if let text = String(data: data, encoding: .utf8) {
                loadedText = text
            } else {
                failed = true
            }
        }
    }
}

/// A PDF in the viewer, filling the space the navigation stack gives it.
struct AttachmentPDFView: UIViewControllerRepresentable {
    let document: PDFDocument

    func makeUIViewController(context: Context) -> UIViewController {
        let host = UIViewController()
        let view = PDFView()
        view.document = document
        view.autoScales = true
        view.translatesAutoresizingMaskIntoConstraints = false
        host.view.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: host.view.topAnchor),
            view.bottomAnchor.constraint(equalTo: host.view.bottomAnchor),
            view.leadingAnchor.constraint(equalTo: host.view.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: host.view.trailingAnchor),
        ])
        return host
    }

    func updateUIViewController(_ host: UIViewController, context: Context) {
        (host.view.subviews.first as? PDFView)?.document = document
    }
}
