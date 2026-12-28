import SwiftUI
import UniformTypeIdentifiers
import CoreTransferable
import UIKit

enum AttachmentImportBudget {
    static let fileLimit = 8_000_000
    static let photoSourceLimit = 32_000_000
    static let totalLimit = 48_000_000
    static let countLimit = 12

    enum ImportError: Error { case tooLarge, unreadable }

    static func permits(existingCount: Int, existingBytes: Int, additionalBytes: Int) -> Bool {
        existingCount >= 0 && existingCount < countLimit && existingBytes >= 0
            && existingBytes <= totalLimit && additionalBytes >= 0
            && additionalBytes <= fileLimit && additionalBytes <= totalLimit - existingBytes
    }

    /// Reject declared oversized files early, and enforce the real byte
    /// limit even when file metadata changes or the source grows.
    nonisolated static func read(_ url: URL, limit: Int) throws -> Data {
        guard limit >= 0, limit <= photoSourceLimit else { throw ImportError.tooLarge }
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard info.isRegularFile == true else { throw ImportError.unreadable }
        if let size = info.fileSize, size > limit { throw ImportError.tooLarge }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var result = Data()
        while true {
            try Task.checkCancellation()
            let length = min(64 * 1024, limit - result.count + 1)
            guard let chunk = try handle.read(upToCount: length), !chunk.isEmpty else { break }
            guard chunk.count <= limit - result.count else { throw ImportError.tooLarge }
            result.append(chunk)
        }
        try Task.checkCancellation()
        return result
    }
}

/// A file representation lets Photos transfer an original without first
/// materializing an arbitrarily large Data object in the app.
struct ComposerPhotoImport: Transferable, Sendable {
    let data: Data
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            ComposerPhotoImport(data: try AttachmentImportBudget.read(received.file,
                limit: AttachmentImportBudget.photoSourceLimit))
        }
    }
}


/// A file, photo or long paste waiting to go with the next message. The
/// bytes stay on the phone until Send; nothing is uploaded for a draft.
struct ComposerAttachment: Identifiable, Equatable {
    enum Kind { case image, file, paste }
    let id = UUID()
    var kind: Kind
    var name: String
    var data: Data
    var thumbnail: UIImage?

    /// A paste longer than this many characters in one edit becomes a chip.
    static let pasteThreshold = 1500

    var text: String? { kind == .image ? nil : String(data: data, encoding: .utf8) }

    var symbol: String { kind == .image ? "photo" : kind == .paste ? "doc.plaintext" : "doc" }

    static func paste(_ text: String, at date: Date = .now) -> ComposerAttachment {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd_HH-mm-ss-SSS"
        return ComposerAttachment(kind: .paste, name: "pasted_content_\(f.string(from: date)).txt", data: Data(text.utf8))
    }

    /// What the chat shows at once, before the host has echoed the row.
    var shown: MessageAttachment {
        var attachment = MessageAttachment(kind: kind == .image ? .image : .file, name: name, path: "", content: text,
                          tokens: nil, isPaste: kind == .paste)
        if kind == .image { attachment.memoryKey = attachment.imageKey }
        return attachment
    }

    /// The part of `new` that was inserted in one go, when `old` is what
    /// it was before (a paste, or a dictation chunk).
    static func inserted(old: String, new: String) -> String? {
        guard new.count > old.count else { return nil }
        let a = Array(old), b = Array(new)
        var head = 0
        while head < a.count, a[head] == b[head] { head += 1 }
        var tail = 0
        while tail < a.count - head, a[a.count - 1 - tail] == b[b.count - 1 - tail] { tail += 1 }
        guard head + tail == a.count else { return nil }
        return String(b[head ..< b.count - tail])
    }

    static func mime(of name: String) -> String {
        switch (name as NSString).pathExtension.lowercased() {
        case "md", "markdown": return "text/markdown"
        case "json": return "application/json"
        case "txt", "log", "swift", "py", "js", "ts", "csv", "yml", "yaml", "html", "css", "sh": return "text/plain"
        case "pdf": return "application/pdf"
        default: return "application/octet-stream"
        }
    }
}

/// One predicate governs both the visible action and the submit guard.
/// The host/outbox remains the authority for actual delivery.
enum ComposerDraftPolicy {
    static func hasContent(text: String, attachmentCount: Int) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || attachmentCount > 0
    }
}

/// Stable identity for unsent bytes. Never use a transient runtime socket
/// ID or an unscoped "current chat" key for drafts.
struct ComposerDraftScope: Hashable {
    let owner: String
    let profile: String
    let session: String

    init?(server: StoredHermesServer, conversation: String) {
        let prefix = server.address + "|" + server.profileName + "|"
        guard conversation.hasPrefix(prefix) else { return nil }
        let session = String(conversation.dropFirst(prefix.count))
        guard !session.isEmpty else { return nil }
        owner = ConversationOwner(server).namespace
        profile = server.profileName
        self.session = session
    }
}

/// A mounted composer may only edit the conversation it opened, even if
/// the reader switches away and back to the same conversation.
struct ComposerDraftHandle: Equatable {
    let scope: ComposerDraftScope
    let restoreToken: UUID?
}

/// Process-local drafts: retain completed imports across navigation, not
/// app termination. No file writes, backup, network, or silent eviction.
/// Bound both encoded bytes and thumbnail count across all conversations.
struct ComposerAttachmentDrafts {
    static let totalByteLimit = AttachmentImportBudget.totalLimit
    static let totalItemLimit = 24
    private var drafts: [ComposerDraftScope: [ComposerAttachment]] = [:]

    func hasDraft(profile: String) -> Bool {
        // Conservative even across accounts: this process may hold a draft
        // from an earlier connection using the same profile identifier.
        drafts.contains { $0.key.profile == profile && !$0.value.isEmpty }
    }

    func items(in scope: ComposerDraftScope) -> [ComposerAttachment] {
        drafts[scope] ?? []
    }

    @discardableResult
    mutating func replace(_ items: [ComposerAttachment], in scope: ComposerDraftScope) -> Bool {
        guard items.count <= AttachmentImportBudget.countLimit,
              Set(items.map(\.id)).count == items.count,
              items.allSatisfy({ $0.data.count <= AttachmentImportBudget.fileLimit }) else { return false }
        let bytes = items.reduce(0) { $0 + $1.data.count }
        guard bytes <= AttachmentImportBudget.totalLimit else { return false }
        var totalBytes = bytes
        var totalItems = items.count
        for (key, saved) in drafts where key != scope {
            totalBytes += saved.reduce(0) { $0 + $1.data.count }
            totalItems += saved.count
        }
        guard totalBytes <= Self.totalByteLimit, totalItems <= Self.totalItemLimit else { return false }
        if items.isEmpty { drafts.removeValue(forKey: scope) }
        else { drafts[scope] = items }
        return true
    }

    mutating func remove(_ scope: ComposerDraftScope) {
        drafts.removeValue(forKey: scope)
    }

    mutating func removeAll() {
        drafts.removeAll()
    }
}

enum ComposerAttachmentTileMetrics {
    static let side: CGFloat = 88
    static let gap: CGFloat = 8
    static let dismissGlyph: CGFloat = 24
    static let hitTarget: CGFloat = 44
    // Bounded local thumbnail, sufficient for the tile on 3x displays.
    static let thumbnailSide: CGFloat = 288
}

/// The removable previews above the field.
struct ComposerAttachmentStrip: View {
    @Binding var items: [ComposerAttachment]
    @State private var previewing: ComposerAttachment?

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .bottom, spacing: ComposerAttachmentTileMetrics.gap) {
                ForEach(items) { item in
                    Group {
                        if item.kind == .paste { chip(item) }
                        else { tile(item) }
                    }
                    .transition(.scale(scale: 0.85).combined(with: .opacity))
                }
            }
            .padding(.horizontal, 4).padding(.top, 4).padding(.bottom, 2)
        }
        .sheet(item: $previewing) { item in
            if item.kind == .image {
                ComposerImagePreview(item: item)
            } else {
                AttachmentViewer(attachment: MessageAttachment(id: item.id, kind: .file, name: item.name, path: "",
                    content: item.name.lowercased().hasSuffix(".pdf") ? nil : item.text,
                    tokens: nil, isPaste: item.kind == .paste), scope: .local,
                    localData: item.data)
            }
        }
    }

    private func tile(_ item: ComposerAttachment) -> some View {
        let metrics = ComposerAttachmentTileMetrics.self
        return Button { previewing = item } label: {
            ZStack {
                RoundedRectangle(cornerRadius: 14).fill(Color.surface)
                if let thumbnail = item.thumbnail {
                    Image(uiImage: thumbnail)
                        .resizable()
                        .scaledToFill()
                        .frame(width: metrics.side, height: metrics.side)
                        .clipped()
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        Image(systemName: item.symbol)
                            .font(.system(size: 22, weight: .regular))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        Text(item.name)
                            .font(.caption2.weight(.medium))
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        Text(ByteCountFormatter.string(fromByteCount: Int64(item.data.count), countStyle: .file))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .padding(8)
                    .padding(.top, 6)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                }
            }
            .frame(width: metrics.side, height: metrics.side)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .contentShape(RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Preview \(item.name)")
        .overlay(alignment: .topTrailing) {
            Button {
                withAnimation(.ui) { items.removeAll { $0.id == item.id } }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: metrics.dismissGlyph, height: metrics.dismissGlyph)
                    .background(Color.black.opacity(0.65), in: Circle())
                    .frame(width: metrics.hitTarget, height: metrics.hitTarget, alignment: .topTrailing)
                    .contentShape(Rectangle())
                    .padding(4)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove \(item.name)")
        }
        .accessibilityElement(children: .contain)
    }

    private func chip(_ item: ComposerAttachment) -> some View {
        HStack(spacing: 8) {
            Button { previewing = item } label: {
                HStack(spacing: 8) {
                    if let image = item.thumbnail {
                        Image(uiImage: image).resizable().scaledToFill()
                            .frame(width: 30, height: 30).clipShape(RoundedRectangle(cornerRadius: 8))
                    } else {
                        Image(systemName: item.symbol).font(.system(size: 16)).foregroundStyle(.secondary)
                            .frame(width: 30, height: 30)
                    }
                    VStack(alignment: .leading, spacing: 0) {
                        Text(item.kind == .paste ? "Pasted content" : item.name)
                            .font(.system(size: 13, weight: .medium)).lineLimit(1)
                        Text(ByteCountFormatter.string(fromByteCount: Int64(item.data.count), countStyle: .file))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: 150, alignment: .leading)
                }
            }
            .buttonStyle(.plain)
            Button {
                withAnimation(.ui) { items.removeAll { $0.id == item.id } }
            } label: {
                Image(systemName: "xmark.circle.fill").font(.system(size: 18)).foregroundStyle(.secondary)
                    .frame(width: 32, height: 32).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove \(item.name)")
        }
        .padding(.leading, 8).padding(.trailing, 2).padding(.vertical, 4)
        .background(Color.surface, in: RoundedRectangle(cornerRadius: 14))
        .accessibilityElement(children: .contain)
    }
}

/// Inspect the locally staged photo, not its tiny strip thumbnail and
/// not a host path. Decode within the same bounded image pipeline.
private struct ComposerImagePreview: View {
    let item: ComposerAttachment
    @Environment(\.dismiss) private var dismiss
    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let image {
                ImageViewer(image: image, title: item.name)
            } else {
                NavigationStack {
                    Group {
                        if failed {
                            ContentUnavailableView("Preview unavailable", systemImage: "photo.badge.exclamationmark")
                        } else {
                            ProgressView("Loading attachment")
                        }
                    }
                    .navigationTitle(item.name)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } }
                    }
                }
            }
        }
        .presentationDetents([.large])
        .task(id: item.id) {
            let bytes = item.data
            let worker = Task.detached(priority: .userInitiated) {
                AttachmentImages.decode(bytes, longestSide: 2400)
            }
            let decoded = await withTaskCancellationHandler {
                await worker.value
            } onCancel: { worker.cancel() }
            guard !Task.isCancelled else { return }
            image = decoded
            failed = decoded == nil
        }
    }
}
