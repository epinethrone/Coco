import SwiftUI

// MARK: - Skill hub

/// Finding and installing new skills from the hub.
/// Installing asks the Mac to fetch the skill in the background; Coco follows
/// that job until it ends and then reloads the skills list.
struct SkillHubView: View {
    let scope: CocoSettingsScope
    @EnvironmentObject private var connection: HermesConnection
    @EnvironmentObject private var store: SkillsStore
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var results: [Result] = []
    @State private var installed: Set<String> = []
    @State private var progress: [String: InstallState] = [:]
    @State private var searching = false
    @State private var searched = false
    @State private var notice: String?
    @State private var requestID = UUID()
    @State private var pendingInstall: Result?
    @State private var installTask: Task<Void, Never>?
    private var current: Bool { scope == CocoSettingsScope(connection) }
    private var writable: Bool { current && scope.server.baseURL.scheme?.lowercased() == "https" }
    private var installing: Bool { progress.values.contains(.running) }

    struct Result: Identifiable {
        let identifier: String
        let name: String
        let description: String
        let source: String
        let trust: String
        var id: String { identifier }
    }

    enum InstallState: Equatable { case running, finished, failed, unconfirmed }

    var body: some View {
        CocoSettingsPage(title: "Find skills", onBack: { dismiss() }) {
            CocoSettingsSearchField(placeholder: "Search the skill hub", text: $query) { Task { await search() } }
            if !current {
                CocoSettingsNote("The connection or profile changed. Close this page.")
            } else if searching {
                CocoSettingsStatusView(status: .loading)
            } else if results.isEmpty {
                CocoSettingsNote(searched ? "Nothing found for that search." : "Search for skills Hermes can add, for example “weather” or “pdf”.")
            } else {
                CocoSettingsGroup(title: "Results") {
                    ForEach(results) { result in
                        HStack(spacing: 14) {
                            if let artwork = BrandIcon.skillAsset(for: result.name) {
                                BrandTile(asset: artwork, size: 28)
                            } else {
                                Image(systemName: BrandIcon.skillSymbol(for: result.name, category: nil))
                                    .font(.system(size: 21, weight: .regular)).frame(width: 28)
                                    .accessibilityHidden(true)
                            }
                            VStack(alignment: .leading, spacing: 4) {
                                Text(result.name).font(.body)
                                let detail = [result.description, Self.trustLabel(result.trust)]
                                    .filter { !$0.isEmpty }.joined(separator: " · ")
                                if !detail.isEmpty {
                                    Text(detail).font(.footnote).foregroundStyle(CocoSettingsStyle.secondary)
                                        .lineLimit(3)
                                }
                            }
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            trailing(result)
                        }
                        .padding(.horizontal, 20).padding(.vertical, 12)
                        .frame(minHeight: 56)
                        .accessibilityElement(children: .combine)
                        if result.id != results.last?.id { CocoSettingsDivider(leading: 62) }
                    }
                }
                if !writable { CocoSettingsNote("Installing skills needs an HTTPS connection to Hermes.") }
            }
            if let notice { CocoSettingsNote(notice) }
        }
        .presentationBackground(CocoSettingsStyle.page)
        .onChange(of: current) { _, valid in
            if !valid { requestID = UUID(); results = []; installed = []; progress = [:]; pendingInstall = nil; searching = false }
        }
        .confirmationDialog("Install this skill?", isPresented: Binding(
            get: { pendingInstall != nil }, set: { if !$0 { pendingInstall = nil } }
        ), presenting: pendingInstall) { result in
            Button("Install") { pendingInstall = nil; installTask = Task { await install(result) } }
            Button("Cancel", role: .cancel) { pendingInstall = nil }
        } message: { result in
            Text("Install \(result.name) from \(result.source.isEmpty ? "the skill hub" : result.source) into \(scope.profile). Only install skills you trust; Hermes runs its security scan first.")
        }
        .onDisappear {
            installTask?.cancel()
            if current && !progress.isEmpty {
                Task { if scope.isCurrent(connection) { await store.load(connection: connection, force: true) } }
            }
        }
    }

    @ViewBuilder private func trailing(_ result: Result) -> some View {
        if installed.contains(result.identifier) || progress[result.identifier] == .finished {
            Text("Installed").font(.callout).foregroundStyle(CocoSettingsStyle.secondary)
        } else {
            switch progress[result.identifier] {
            case .running?: ProgressView().accessibilityLabel("Installing")
            case .failed?: Text("Failed").font(.callout).foregroundStyle(.red)
            case .unconfirmed?: Text("Unconfirmed").font(.callout).foregroundStyle(CocoSettingsStyle.secondary)
            default:
                Button("Install") { pendingInstall = result }
                    .disabled(!writable || installing)
                    .font(.callout.weight(.semibold))
                    .buttonStyle(.plain)
                    .foregroundStyle(Color(uiColor: .systemBlue))
                    .frame(minHeight: 44)
            }
        }
    }

    static func trustLabel(_ trust: String) -> String {
        switch trust {
        case "builtin", "official": "Official"
        case "trusted": "Trusted"
        case "community": "Community"
        default: ""
        }
    }

    private func search() async {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, scope.isCurrent(connection), !installing else { return }
        let request = UUID(); requestID = request; notice = nil
        searching = true
        searched = true
        defer { if requestID == request { searching = false } }
        guard let (data, response) = try? await connection.signedRequest(
            path: "api/skills/hub/search",
            query: [URLQueryItem(name: "q", value: trimmed),
                    URLQueryItem(name: "limit", value: "25"),
                    URLQueryItem(name: "profile", value: scope.profile)], stored: scope.server),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            if requestID == request, scope.isCurrent(connection) { results = []; notice = "Could not search the skill hub. Try again." }
            return
        }
        guard requestID == request, scope.isCurrent(connection) else { return }
        if let map = object["installed"] as? [String: Any] {
            installed = Set(map.keys)
        }
        results = (object["results"] as? [[String: Any]] ?? []).compactMap { row in
            guard let identifier = (row["identifier"] as? String) ?? (row["id"] as? String) else { return nil }
            return Result(identifier: identifier,
                          name: (row["name"] as? String) ?? identifier,
                          description: (row["description"] as? String) ?? "",
                          source: (row["source"] as? String) ?? "",
                          trust: (row["trust_level"] as? String) ?? "")
        }
        if let timedOut = object["timed_out"] as? [Any], !timedOut.isEmpty {
            notice = "Some skill sources did not answer in time, so results may be incomplete."
        }
    }

    private func install(_ result: Result) async {
        guard writable, scope.isCurrent(connection), !installing, !searching, progress[result.identifier] == nil,
              results.contains(where: { $0.identifier == result.identifier }) else { return }
        notice = nil
        // Do not automatically replay a possibly accepted install.
        progress[result.identifier] = .running
        let action: String
        do {
            let (data, response) = try await connection.signedRequest(
                path: "api/skills/hub/install", method: "POST",
                json: ["identifier": result.identifier, "profile": scope.profile],
                query: scope.query, stored: scope.server, allowRelogin: false)
            guard scope.isCurrent(connection) else { return }
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let receipt = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  receipt["ok"] as? Bool == true, let name = receipt["name"] as? String, !name.isEmpty else {
                progress[result.identifier] = .unconfirmed
                notice = CocoHostDetail.message(data).map { "Hermes did not start the install: \($0)" }
                    ?? "The install request is unconfirmed. Check the skills list before trying again."
                return
            }
            action = name
        } catch {
            if scope.isCurrent(connection) {
                progress[result.identifier] = .unconfirmed
                notice = "The install request is unconfirmed. Check the skills list before trying again."
            }
            return
        }
        // Follow the background job for up to five minutes.
        for _ in 0..<150 {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, scope.isCurrent(connection) else { return }
            guard let (data, response) = try? await connection.signedRequest(
                path: "api/actions/\(action)/status", query: scope.query, stored: scope.server),
                  scope.isCurrent(connection),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let status = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            if status["running"] as? Bool == true { continue }
            if status["exit_code"] as? Int == 0 {
                progress[result.identifier] = .finished
                notice = "\(result.name) is installed. It appears in your skills list."
                await store.load(connection: connection, force: true)
            } else {
                progress[result.identifier] = .failed
                notice = "Hermes could not install \(result.name). Its security scan or download may have refused it. Check on the Mac for details."
            }
            return
        }
        progress[result.identifier] = .unconfirmed
        notice = "The install is still running on the Mac. Search again later to check."
    }
}
