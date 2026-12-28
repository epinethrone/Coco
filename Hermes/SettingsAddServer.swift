import SwiftUI

// MARK: - Settings page helpers
//
// Small pieces the shared kit (CocoSettingsToggle, CocoSettingsField, ...) does
// not cover yet. They reuse the kit's metrics: 20 pt side padding, 12 pt
// vertical padding, a 56 pt minimum row and the kit's secondary colour.

/// A labelled text or secret field: the label on the left, the value on the
/// right, stacked at accessibility text sizes.
struct CocoSettingsLabeledField: View {
    let title: String
    let placeholder: String
    @Binding var text: String
    var secure = false
    var keyboard: UIKeyboardType = .default
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 12))
        layout {
            Text(title).font(.body)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: dynamicTypeSize.isAccessibilitySize ? nil : 96, alignment: .leading)
                .accessibilityHidden(true)
            Group {
                if secure { SecureField(placeholder, text: $text) } else { TextField(placeholder, text: $text) }
            }
            .font(.body)
            .keyboardType(keyboard)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .accessibilityLabel(title)
        }
        .padding(.horizontal, 20).padding(.vertical, 12)
        .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
    }
}

/// A row whose text opens a detail page and whose switch changes one setting.
struct CocoSettingsSwitchRow: View {
    var icon: String? = nil
    var artwork: String? = nil
    let title: String
    var subtitle: String? = nil
    @Binding var isOn: Bool
    var switchEnabled = true
    let onOpen: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onOpen) {
                HStack(spacing: 14) {
                    if let artwork {
                        BrandTile(asset: artwork, size: 28)
                    } else if let icon {
                        Image(systemName: icon)
                            .font(.system(size: 21, weight: .regular))
                            .frame(width: 28)
                            .accessibilityHidden(true)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title).font(.body).foregroundStyle(Color.primary)
                        if let subtitle, !subtitle.isEmpty {
                            Text(subtitle).font(.footnote)
                                .foregroundStyle(CocoSettingsStyle.secondary)
                                .lineLimit(3)
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Shows details")
            Toggle(title, isOn: $isOn)
                .labelsHidden()
                .tint(Color(uiColor: .systemBlue))
                .disabled(!switchEnabled)
        }
        .padding(.horizontal, 20).padding(.vertical, 12)
        .frame(minHeight: 56)
    }
}

/// A rounded search field matching the settings search fill.
struct CocoSettingsSearchField: View {
    let placeholder: String
    @Binding var text: String
    var onSubmit: () -> Void = {}

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(CocoSettingsStyle.secondary)
                .accessibilityHidden(true)
            TextField(placeholder, text: $text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit(onSubmit)
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(CocoSettingsStyle.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 44)
        .background(CocoSettingsStyle.search, in: Capsule())
    }
}

/// The host's own short explanation from an error body (`{"detail": "..."}`),
/// bounded and single-paragraph. Never used for success.
enum CocoHostDetail {
    static func message(_ data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let raw = (object["detail"] as? String) ?? (object["error"] as? String) ?? (object["message"] as? String)
        guard let raw else { return nil }
        let text = raw.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : String(text.prefix(300))
    }
}

// MARK: - Add a custom tool server

struct AddServerView: View {
    @EnvironmentObject private var connection: HermesConnection
    @EnvironmentObject private var store: ConnectorsStore
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var url = ""
    @State private var useBearer = false
    @State private var token = ""
    @State private var error: String?
    @State private var saving = false

    var body: some View {
        CocoSettingsPage(title: "Add a tool server", onBack: { if !saving { token = ""; dismiss() } }) {
            CocoSettingsGroup {
                CocoSettingsLabeledField(title: "Name", placeholder: "my-server", text: $name)
                CocoSettingsDivider()
                CocoSettingsLabeledField(title: "Address", placeholder: "https://…", text: $url, keyboard: .URL)
            }
            CocoSettingsNote("Use a short name with letters, numbers, dashes or underscores. Servers that run a program on the Mac are added there instead.")
            CocoSettingsGroup(title: "Sign-in") {
                CocoSettingsPicker(title: "Authentication", selection: $useBearer,
                                   options: [(false, "None"), (true, "Access token")])
                if useBearer {
                    CocoSettingsDivider()
                    CocoSettingsField(placeholder: "Access token", text: $token, secure: true)
                }
            }
            if useBearer {
                CocoSettingsNote("An access token needs HTTPS for both Hermes and the tool server. Hermes stores it on the selected profile.")
            }
            if let error { CocoSettingsNote(error) }
            CocoSettingsButton(title: "Add server", busyTitle: "Adding…", busy: saving,
                               enabled: !name.isEmpty && !url.isEmpty && (!useBearer || !token.isEmpty)) {
                Task { await add() }
            }
        }
        .presentationBackground(CocoSettingsStyle.page)
        .interactiveDismissDisabled(saving)
        .scrollDismissesKeyboard(.interactively)
    }

    private func add() async {
        guard !saving, connection.state == .connected, let server = connection.server else {
            error = "Connect to Hermes first."; return
        }
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleanName.range(of: "^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$", options: .regularExpression) != nil,
              let address = URL(string: cleanURL), let scheme = address.scheme?.lowercased(),
              ["http", "https"].contains(scheme), address.host != nil,
              address.user == nil, address.password == nil, address.query == nil, address.fragment == nil else {
            error = "Use a short name and a web address that starts with https:// and has no sign-in details in it."; return
        }
        guard !useBearer || (scheme == "https" && server.baseURL.scheme?.lowercased() == "https" && !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) else {
            error = "An access token needs HTTPS for both Hermes and the tool server."; return
        }
        let generation = connection.authenticationGeneration
        let profile = connection.currentProfile
        let query = [URLQueryItem(name: "profile", value: profile)]
        var payload: [String: Any] = ["name": cleanName, "url": cleanURL]
        if useBearer { payload["auth"] = "header"; payload["bearer_token"] = token }
        saving = true
        error = nil
        defer { saving = false; token = "" }
        do {
            let (data, response) = try await connection.signedRequest(
                path: "api/mcp/servers", method: "POST", json: payload, query: query,
                stored: server, allowRelogin: false)
            guard !Task.isCancelled, generation == connection.authenticationGeneration,
                  profile == connection.currentProfile else { return }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            store.reset()
            await store.load(connection: connection)
            guard !Task.isCancelled, generation == connection.authenticationGeneration,
                  profile == connection.currentProfile else { return }
            if (200..<300).contains(status), store.mcpLoaded, store.servers.contains(where: { $0.id == cleanName }) {
                dismiss()
            } else if (400..<500).contains(status), let detail = CocoHostDetail.message(data) {
                error = "Hermes did not add the server: \(detail)"
            } else {
                error = "Could not confirm the server was added. Check the custom connector list before trying again."
            }
        } catch {
            if generation == connection.authenticationGeneration {
                store.reset()
                await store.load(connection: connection)
                self.error = "Could not confirm the server was added. Check the custom connector list before trying again."
            }
        }
    }
}
