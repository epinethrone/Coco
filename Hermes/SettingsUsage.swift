import SwiftUI

// MARK: - Usage

/// The dashboard's /api/analytics/usage response. Every key must be present;
/// a SQL sum over no sessions arrives as null and is shown as "None", never
/// guessed. Malformed responses must not appear as valid usage.
struct UsageSnapshot: Decodable {
    struct Totals: Decodable {
        let total_input: Int?
        let total_output: Int?
        let total_api_calls: Int?
        let total_sessions: Int
        let total_estimated_cost: Double?
        let total_actual_cost: Double?
        let total_tool_calls: Int?

        private enum CodingKeys: String, CodingKey {
            case total_input, total_output, total_api_calls, total_sessions
            case total_estimated_cost, total_actual_cost, total_tool_calls
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            // `decode(Int?.self)` requires the key but accepts null.
            total_input = try c.decode(Int?.self, forKey: .total_input)
            total_output = try c.decode(Int?.self, forKey: .total_output)
            total_api_calls = try c.decode(Int?.self, forKey: .total_api_calls)
            total_sessions = try c.decode(Int.self, forKey: .total_sessions)
            total_estimated_cost = try c.decodeIfPresent(Double.self, forKey: .total_estimated_cost)
            total_actual_cost = try c.decodeIfPresent(Double.self, forKey: .total_actual_cost)
            total_tool_calls = try c.decodeIfPresent(Int.self, forKey: .total_tool_calls)
        }
    }
    struct Model: Decodable {
        let model: String
        let input_tokens: Int?
        let output_tokens: Int?
        let estimated_cost: Double?
        let actual_cost: Double?
        let billing_provider: String?
        let sessions: Int?
    }
    let totals: Totals
    let by_model: [Model]

    private static func count(_ value: Int?) -> String {
        value.map { $0.formatted() } ?? "None"
    }

    var totalRows: [(label: String, value: String)] {
        var rows: [(String, String)] = [
            ("Chats", totals.total_sessions.formatted()),
            ("Model calls", Self.count(totals.total_api_calls)),
            ("Tokens in", Self.count(totals.total_input)),
            ("Tokens out", Self.count(totals.total_output))
        ]
        if let tools = totals.total_tool_calls { rows.append(("Tool calls", tools.formatted())) }
        if let estimated = totals.total_estimated_cost {
            rows.append(("Estimated cost", estimated.formatted(.currency(code: "USD"))))
        }
        // The host reports 0 when no provider returned a real bill.
        if let actual = totals.total_actual_cost, actual > 0 {
            rows.append(("Billed by providers", actual.formatted(.currency(code: "USD"))))
        }
        return rows
    }

    var modelRows: [(name: String, detail: String)] {
        by_model.map { row in
            var details = ["\(Self.count(row.input_tokens)) in · \(Self.count(row.output_tokens)) out"]
            if let actual = row.actual_cost, actual > 0 {
                details.append(actual.formatted(.currency(code: "USD")) + " billed")
            } else if let estimate = row.estimated_cost {
                details.append(estimate.formatted(.currency(code: "USD")) + " estimated")
            }
            if let provider = row.billing_provider, !provider.isEmpty { details.append(provider) }
            return (row.model.isEmpty ? "Unknown model" : row.model, details.joined(separator: " · "))
        }
    }
}

/// One atomically published response tied to the exact authenticated scope.
/// Reopening or refreshing requests a new snapshot; late replies are discarded.
@MainActor
final class UsageStore: ObservableObject {
    @Published private(set) var snapshot: UsageSnapshot?
    @Published private(set) var scope: CocoSettingsScope?
    @Published private(set) var status: CocoSettingsReadStatus = .disconnected
    private var requestID = UUID()

    func load(connection: HermesConnection, target: CocoSettingsScope?) async {
        guard !Task.isCancelled, target == CocoSettingsScope(connection) else { return }
        let request = UUID()
        requestID = request
        snapshot = nil
        scope = target
        status = target == nil ? .disconnected : .loading
        guard let target, target.isCurrent(connection) else { return }
        do {
            let (data, response) = try await connection.signedRequest(
                path: "api/analytics/usage",
                query: target.query + [URLQueryItem(name: "days", value: "30")],
                stored: target.server)
            guard requestID == request, target.isCurrent(connection) else { return }
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else {
                status = .failure(httpStatus: code)
                return
            }
            snapshot = try JSONDecoder().decode(UsageSnapshot.self, from: data)
            status = .ready
        } catch {
            guard requestID == request, target.isCurrent(connection) else { return }
            status = .failed
        }
    }
}

struct UsageView: View {
    @EnvironmentObject private var connection: HermesConnection
    @StateObject private var store = UsageStore()
    @Environment(\.dismiss) private var dismiss
    @State private var reload = UUID()

    private struct ReadKey: Equatable {
        let scope: CocoSettingsScope?
        let reload: UUID
    }
    private var key: ReadKey {
        ReadKey(scope: CocoSettingsScope(connection), reload: reload)
    }

    var body: some View {
        CocoSettingsPage(title: "Usage", onBack: { dismiss() }) {
            if let scope = key.scope, store.scope == scope, store.status == .ready,
               let snapshot = store.snapshot {
                CocoSettingsGroup(title: "Last 30 days · \(scope.profile)") {
                    ForEach(Array(snapshot.totalRows.enumerated()), id: \.offset) { index, row in
                        if index > 0 { CocoSettingsDivider() }
                        CocoSettingsRow(title: row.label, trailing: row.value)
                    }
                }
                CocoSettingsGroup(title: "By model") {
                    if snapshot.modelRows.isEmpty {
                        CocoSettingsRow(title: "No model usage in this period")
                    }
                    ForEach(Array(snapshot.modelRows.enumerated()), id: \.offset) { index, row in
                        if index > 0 { CocoSettingsDivider() }
                        CocoSettingsRow(title: row.name, subtitle: row.detail)
                    }
                }
                CocoSettingsNote("Counted by Hermes from this profile's chats. Estimates use public prices; your providers' own bills are authoritative.")
                CocoSettingsGroup {
                    CocoSettingsRow(icon: "arrow.clockwise", title: "Refresh", action: { reload = UUID() })
                }
            } else {
                CocoSettingsStatusView(
                    status: key.scope == nil ? .disconnected :
                        (store.scope == key.scope ? store.status : .loading),
                    retry: { reload = UUID() })
            }
        }
        .presentationBackground(CocoSettingsStyle.page)
        .task(id: key) { await store.load(connection: connection, target: key.scope) }
    }
}
