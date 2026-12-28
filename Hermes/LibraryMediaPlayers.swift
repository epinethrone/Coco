import SwiftUI
import UIKit
import AVKit
import AVFoundation

// MARK: - Library native media previews
//
// Playback only ever uses a protected local copy of the original bytes that
// were read through the authenticated, bounded connection. AVFoundation is
// never pointed at the host directly, so the connection's TLS, credential and
// redirect policy cannot be bypassed and no session token appears in a URL.

/// A stream-ticket response from `POST /api/files/ticket`. Parsed and bounded
/// for future streaming of large media; current previews use local copies.
enum LibraryStreamTicket {
    static func parse(_ data: Data) throws -> String {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ticket = object["ticket"] as? String, !ticket.isEmpty, ticket.utf8.count <= 512,
              ticket.unicodeScalars.allSatisfy({ CharacterSet.urlQueryAllowed.contains($0) && $0 != "&" && $0 != "=" })
        else { throw LibraryReadError.failed }
        return ticket
    }

    /// `/api/files/stream?path=…&ticket=…` on the same origin. Refuses unsafe
    /// transports and never carries credentials.
    static func url(base: URL, path: String, ticket: String, profile: String) -> URL? {
        guard HermesAddress.isAllowedTransport(base), base.user == nil, base.password == nil,
              var components = URLComponents(url: base.appendingPathComponent("api/files/stream"),
                                             resolvingAgainstBaseURL: false) else { return nil }
        components.queryItems = [URLQueryItem(name: "path", value: path),
                                 URLQueryItem(name: "profile", value: profile),
                                 URLQueryItem(name: "ticket", value: ticket)]
        return components.url
    }
}

enum LibraryPosterFrame {
    /// First meaningful frame of a local video, bounded in size, as JPEG.
    static func generate(from url: URL, maxDimension: CGFloat = 480) async throws -> Data {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxDimension, height: maxDimension)
        let (image, _) = try await generator.image(at: CMTime(seconds: 0.5, preferredTimescale: 600))
        guard let data = UIImage(cgImage: image).jpegData(compressionQuality: 0.8) else {
            throw LibraryReadError.failed
        }
        return data
    }
}

// MARK: Video

struct LibraryVideoPlayerView: View {
    let file: LibraryDocumentFile
    let name: String
    var poster: UIImage?
    @State private var player: AVPlayer?

    var body: some View {
        ZStack {
            Color.black
            if let player {
                LibraryAVPlayerController(player: player)
            } else {
                if let poster {
                    Image(uiImage: poster).resizable().scaledToFit()
                        .accessibilityHidden(true)
                }
                Button {
                    let created = AVPlayer(url: file.url)
                    player = created
                    created.play()
                } label: {
                    Image(systemName: "play.fill")
                        .font(.system(size: 28, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 72, height: 72)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Play " + name)
                .accessibilityIdentifier("library.video.play")
            }
        }
        .onDisappear {
            player?.pause()
            player = nil
        }
        .accessibilityIdentifier("library.video.preview")
    }
}

private struct LibraryAVPlayerController: UIViewControllerRepresentable {
    let player: AVPlayer

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.allowsPictureInPicturePlayback = false
        controller.entersFullScreenWhenPlaybackBegins = false
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        if controller.player !== player { controller.player = player }
    }

    static func dismantleUIViewController(_ controller: AVPlayerViewController, coordinator: ()) {
        controller.player?.pause()
        controller.player = nil
    }
}

// MARK: Audio

enum LibraryAudioFormat {
    static let rates: [Float] = [0.75, 1, 1.25, 1.5, 2]

    static func time(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        let hours = total / 3600, minutes = (total % 3600) / 60, secs = total % 60
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, secs)
                         : String(format: "%d:%02d", minutes, secs)
    }

    static func rateLabel(_ rate: Float) -> String {
        rate == rate.rounded() ? String(format: "%.0f×", rate) : String(format: "%g×", rate)
    }
}

@MainActor final class LibraryAudioController: ObservableObject {
    @Published private(set) var isPlaying = false
    @Published private(set) var duration: Double = 0
    @Published var position: Double = 0
    @Published private(set) var rate: Float = 1
    @Published private(set) var failed = false
    private let player: AVPlayer
    private var observer: Any?
    private var endObserver: NSObjectProtocol?
    private var scrubbing = false

    init(url: URL) {
        player = AVPlayer(url: url)
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600),
                                                  queue: .main) { [weak self] time in
            MainActor.assumeIsolated { self?.tick(time) }
        }
        endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: player.currentItem, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isPlaying = false
                self?.player.seek(to: .zero)
                self?.position = 0
            }
        }
    }

    deinit {
        if let observer { player.removeTimeObserver(observer) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        player.pause()
    }

    func load() async {
        guard let item = player.currentItem else { failed = true; return }
        do {
            let seconds = try await item.asset.load(.duration).seconds
            if seconds.isFinite, seconds > 0 { duration = seconds } else { failed = true }
        } catch {
            failed = true
        }
    }

    private func tick(_ time: CMTime) {
        guard !scrubbing else { return }
        let seconds = time.seconds
        if seconds.isFinite { position = seconds }
        if player.currentItem?.status == .failed { failed = true; isPlaying = false }
    }

    func toggle() {
        if isPlaying {
            player.pause()
            isPlaying = false
        } else {
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
            player.playImmediately(atRate: rate)
            isPlaying = true
        }
    }

    func setRate(_ value: Float) {
        rate = value
        if isPlaying { player.rate = value }
    }

    func scrub(editing: Bool) {
        scrubbing = editing
        if !editing {
            player.seek(to: CMTime(seconds: position, preferredTimescale: 600),
                        toleranceBefore: .zero, toleranceAfter: .zero)
        }
    }

    func stop() {
        player.pause()
        isPlaying = false
    }
}

struct LibraryAudioPlayerView: View {
    let file: LibraryDocumentFile
    let name: String
    @StateObject private var controller: LibraryAudioController

    init(file: LibraryDocumentFile, name: String) {
        self.file = file
        self.name = name
        _controller = StateObject(wrappedValue: LibraryAudioController(url: file.url))
    }

    var body: some View {
        VStack(spacing: 24) {
            Image(systemName: "waveform")
                .font(.system(size: 44, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 120, height: 120)
                .background(Color.surface, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
                .accessibilityHidden(true)
            Text(name).font(.headline).multilineTextAlignment(.center).lineLimit(3)
            if controller.failed {
                Text("This audio file cannot be played on this device.")
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            } else {
                VStack(spacing: 6) {
                    Slider(value: $controller.position, in: 0...max(controller.duration, 0.1)) { editing in
                        controller.scrub(editing: editing)
                    }
                    .accessibilityLabel("Playback position")
                    .accessibilityValue(LibraryAudioFormat.time(controller.position) + " of " +
                                        LibraryAudioFormat.time(controller.duration))
                    .accessibilityIdentifier("library.audio.scrubber")
                    HStack {
                        Text(LibraryAudioFormat.time(controller.position))
                        Spacer()
                        Text(LibraryAudioFormat.time(controller.duration))
                    }
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                }
                HStack(spacing: 28) {
                    Button { controller.toggle() } label: {
                        Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 26, weight: .semibold))
                            .frame(width: 64, height: 64)
                            .background(Color.surfaceRaised, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(controller.isPlaying ? "Pause" : "Play")
                    .accessibilityIdentifier("library.audio.toggle")
                    Menu {
                        ForEach(LibraryAudioFormat.rates, id: \.self) { rate in
                            Button { controller.setRate(rate) } label: {
                                if controller.rate == rate {
                                    Label(LibraryAudioFormat.rateLabel(rate), systemImage: "checkmark")
                                } else {
                                    Text(LibraryAudioFormat.rateLabel(rate))
                                }
                            }
                        }
                    } label: {
                        Text(LibraryAudioFormat.rateLabel(controller.rate))
                            .font(.body.weight(.medium).monospacedDigit())
                            .frame(minWidth: 56, minHeight: 44)
                            .background(Color.surface, in: Capsule())
                    }
                    .accessibilityLabel("Playback speed")
                    .accessibilityValue(LibraryAudioFormat.rateLabel(controller.rate))
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task { await controller.load() }
        .onDisappear { controller.stop() }
        .accessibilityIdentifier("library.audio.preview")
    }
}

// MARK: Code and structured documents

enum LibraryCodeHighlighter {
    enum Language: String { case swift, python, javascript, json, shell, ruby, go, rust, c, java, kotlin, yaml, toml, xml, sql, css, generic }

    static let highlightLimit = 60_000

    static func language(for name: String) -> Language? {
        switch (name as NSString).pathExtension.lowercased() {
        case "swift": return .swift
        case "py": return .python
        case "js", "ts", "tsx", "jsx": return .javascript
        case "json": return .json
        case "sh": return .shell
        case "rb": return .ruby
        case "go": return .go
        case "rs": return .rust
        case "c", "h", "cpp": return .c
        case "java": return .java
        case "kt": return .kotlin
        case "yaml", "yml": return .yaml
        case "toml": return .toml
        case "xml", "html": return .xml
        case "sql": return .sql
        case "css": return .css
        default: return nil
        }
    }

    static func keywords(_ language: Language) -> Set<String> {
        switch language {
        case .swift: return ["func", "let", "var", "struct", "class", "enum", "protocol", "extension", "import", "return",
            "if", "else", "guard", "switch", "case", "for", "in", "while", "do", "try", "catch", "throw", "throws",
            "async", "await", "actor", "private", "static", "self", "nil", "true", "false", "some", "any"]
        case .python: return ["def", "class", "import", "from", "return", "if", "elif", "else", "for", "in", "while",
            "try", "except", "finally", "with", "as", "lambda", "None", "True", "False", "and", "or", "not", "async", "await", "yield"]
        case .javascript: return ["function", "const", "let", "var", "return", "if", "else", "for", "while", "class",
            "import", "export", "from", "default", "new", "this", "async", "await", "try", "catch", "throw",
            "null", "undefined", "true", "false", "interface", "type"]
        case .json: return ["true", "false", "null"]
        case .shell: return ["if", "then", "else", "fi", "for", "do", "done", "while", "case", "esac", "function", "export", "local", "return"]
        case .ruby: return ["def", "end", "class", "module", "if", "else", "elsif", "unless", "do", "return", "nil", "true", "false", "require"]
        case .go: return ["func", "package", "import", "var", "const", "type", "struct", "interface", "return", "if", "else", "for", "range", "go", "defer", "nil", "true", "false"]
        case .rust: return ["fn", "let", "mut", "struct", "enum", "impl", "trait", "use", "pub", "return", "if", "else", "match", "for", "in", "loop", "while", "async", "await", "self", "true", "false"]
        case .c, .java, .kotlin: return ["int", "char", "void", "return", "if", "else", "for", "while", "struct", "class",
            "public", "private", "static", "new", "null", "true", "false", "fun", "val", "var", "import", "package", "include"]
        case .sql: return ["select", "from", "where", "insert", "into", "update", "delete", "create", "table", "join", "on", "and", "or", "not", "null", "order", "by", "group", "limit", "as",
            "SELECT", "FROM", "WHERE", "INSERT", "INTO", "UPDATE", "DELETE", "CREATE", "TABLE", "JOIN", "ON", "AND", "OR", "NOT", "NULL", "ORDER", "BY", "GROUP", "LIMIT", "AS"]
        case .yaml, .toml: return ["true", "false", "null", "yes", "no"]
        case .xml, .css, .generic: return []
        }
    }

    enum Token: Equatable { case plain, keyword, string, number, comment }

    /// Tokenizes a bounded prefix into token runs. Pure and deterministic.
    static func tokens(_ text: String, language: Language) -> [(Token, Substring)] {
        let keys = keywords(language)
        let hashComments: Set<Language> = [.python, .shell, .ruby, .yaml, .toml]
        let slashComments: Set<Language> = [.swift, .javascript, .go, .rust, .c, .java, .kotlin, .css]
        var output: [(Token, Substring)] = []
        var index = text.startIndex
        func emit(_ token: Token, _ end: String.Index) {
            guard end > index else { return }
            output.append((token, text[index..<end]))
            index = end
        }
        while index < text.endIndex {
            let char = text[index]
            let rest = text[index...]
            if (slashComments.contains(language) && rest.hasPrefix("//")) ||
                (hashComments.contains(language) && char == "#") ||
                (language == .sql && rest.hasPrefix("--")) {
                emit(.comment, text[index...].firstIndex(of: "\n") ?? text.endIndex)
            } else if char == "\"" || char == "'" {
                var end = text.index(after: index)
                while end < text.endIndex, text[end] != char, text[end] != "\n" {
                    if text[end] == "\\" { end = text.index(after: end); if end == text.endIndex { break } }
                    end = text.index(after: end)
                }
                if end < text.endIndex, text[end] == char { end = text.index(after: end) }
                emit(.string, end)
            } else if char.isNumber {
                var end = index
                while end < text.endIndex, text[end].isNumber || text[end] == "." { end = text.index(after: end) }
                emit(.number, end)
            } else if char.isLetter || char == "_" {
                var end = index
                while end < text.endIndex, text[end].isLetter || text[end].isNumber || text[end] == "_" {
                    end = text.index(after: end)
                }
                emit(keys.contains(String(text[index..<end])) ? .keyword : .plain, end)
            } else {
                var end = text.index(after: index)
                while end < text.endIndex {
                    let next = text[end]
                    if next.isLetter || next.isNumber || next == "_" || next == "\"" || next == "'" || next == "#" || next == "/" || next == "-" { break }
                    end = text.index(after: end)
                }
                emit(.plain, end)
            }
        }
        return output
    }

    static func highlight(_ text: String, language: Language) -> AttributedString {
        let head = String(text.prefix(highlightLimit))
        var result = AttributedString()
        for (token, run) in tokens(head, language: language) {
            var piece = AttributedString(String(run))
            switch token {
            case .keyword: piece.foregroundColor = Color(uiColor: .systemPink)
            case .string: piece.foregroundColor = Color(uiColor: .systemRed)
            case .number: piece.foregroundColor = Color(uiColor: .systemBlue)
            case .comment: piece.foregroundColor = Color(uiColor: .secondaryLabel)
            case .plain: break
            }
            result.append(piece)
        }
        if head.count < text.count {
            result.append(AttributedString(String(text.dropFirst(head.count))))
        }
        return result
    }
}

enum LibraryStructuredPreview {
    static let prettyLimit = 512 * 1024
    static let maxRecords = 200

    /// Pretty-printed JSON, or nil when the text is not a JSON document.
    static func prettyJSON(_ text: String) -> String? {
        guard text.utf8.count <= prettyLimit,
              let object = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed]),
              let data = try? JSONSerialization.data(withJSONObject: object,
                  options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed]) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    struct Record: Equatable, Identifiable {
        let id: Int
        let fields: [Field]
    }

    struct Field: Equatable, Identifiable {
        let id: Int
        let label: String
        let value: String
    }

    /// CSV as labeled vertical records (header row = labels), never a wide
    /// horizontal grid. Quoted fields and escaped quotes are respected.
    static func csvRecords(_ text: String) -> [Record]? {
        let rows = parseCSV(text)
        guard let header = rows.first, header.count > 1, rows.count > 1 else { return nil }
        return rows.dropFirst().prefix(maxRecords).enumerated().map { index, row in
            Record(id: index, fields: header.indices.map { column in
                Field(id: column, label: header[column].isEmpty ? "Column \(column + 1)" : header[column],
                      value: column < row.count ? row[column] : "")
            })
        }
    }

    static func parseCSV(_ text: String) -> [[String]] {
        var rows: [[String]] = []
        var row: [String] = []
        var field = ""
        var quoted = false
        var iterator = text.makeIterator()
        var pending: Character? = nil
        while let char = pending ?? iterator.next() {
            pending = nil
            if quoted {
                if char == "\"" {
                    if let next = iterator.next() {
                        if next == "\"" { field.append("\"") } else { quoted = false; pending = next }
                    } else { quoted = false }
                } else { field.append(char) }
            } else if char == "\"" && field.isEmpty {
                quoted = true
            } else if char == "," {
                row.append(field); field = ""
            } else if char == "\n" || char == "\r\n" || char == "\r" {
                row.append(field); field = ""
                if !(row.count == 1 && row[0].isEmpty) { rows.append(row) }
                row = []
                if rows.count > maxRecords { break }
            } else {
                field.append(char)
            }
        }
        if !field.isEmpty || !row.isEmpty { row.append(field); rows.append(row) }
        return rows
    }
}

struct LibraryCodePreviewView: View {
    let text: String
    let language: LibraryCodeHighlighter.Language
    let isPartial: Bool

    var body: some View {
        ScrollView([.vertical, .horizontal]) {
            VStack(alignment: .leading, spacing: 12) {
                if isPartial {
                    Label("Partial preview. The original file is larger.", systemImage: "info.circle")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Text(LibraryCodeHighlighter.highlight(text, language: language))
                    .font(.system(.footnote, design: .monospaced))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(20)
        }
        .background(Color.surface)
        .accessibilityIdentifier("library.code.preview")
    }
}

struct LibraryRecordsPreviewView: View {
    let records: [LibraryStructuredPreview.Record]
    let isPartial: Bool

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                if isPartial || records.count >= LibraryStructuredPreview.maxRecords {
                    Label("Partial preview. Export the original file to see every row.", systemImage: "info.circle")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                ForEach(records) { record in
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(record.fields) { field in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(field.label).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                Text(field.value.isEmpty ? " " : field.value).font(.callout).textSelection(.enabled)
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
            }
            .padding(20)
        }
        .accessibilityIdentifier("library.records.preview")
    }
}
