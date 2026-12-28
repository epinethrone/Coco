import Foundation

// The server side of the Hermex port (MIT, adapted to this
// app's shape): one Hermes dashboard, its address rules, its
// status probe, and the record kept in the Keychain.

/// A Hermes dashboard address, parsed the way Hermex parses
/// it: pasted links are reduced to the proxy prefix before
/// the first dashboard path segment, a missing scheme
/// defaults to HTTPS. Explicit HTTP is allowed only for a local/private
/// address; a TLS failure never falls back.
enum HermesAddress {
    enum ParseError: Error { case invalid }

    static func parse(_ raw: String) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else {
            throw ParseError.invalid
        }
        var text = trimmed
        var typedScheme: String?
        if let range = text.range(of: "://") {
            typedScheme = String(text[..<range.lowerBound]).lowercased()
            if typedScheme == "ws" { text = "http" + text[range.lowerBound...]; typedScheme = "http" }
            if typedScheme == "wss" { text = "https" + text[range.lowerBound...]; typedScheme = "https" }
        } else {
            text = "https://" + text
        }
        guard var components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil else {
            throw ParseError.invalid
        }
        if let port = components.port, !(1...65535).contains(port) { throw ParseError.invalid }
        // A digits-and-dots host must be a real IPv4 address.
        if host.allSatisfy({ $0.isNumber || $0 == "." }), ipv4Octets(host) == nil {
            throw ParseError.invalid
        }
        components.query = nil
        components.fragment = nil

        // Keep only the proxy prefix: every segment before the
        // first dashboard segment of a pasted link.
        let stopSegments: Set<String> = ["login", "auth", "api", "chat", "sessions"]
        var kept: [String] = []
        for segment in components.path.split(separator: "/", omittingEmptySubsequences: true) {
            if stopSegments.contains(segment.lowercased()) { break }
            kept.append(String(segment))
        }
        components.path = kept.isEmpty ? "" : "/" + kept.joined(separator: "/")

        components.host = host.lowercased()
        guard let url = components.url, isAllowedTransport(url) else { throw ParseError.invalid }
        return url
    }

    static func isAllowedTransport(_ url: URL) -> Bool {
        guard let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else { return false }
        if url.scheme?.lowercased() == "https" { return true }
        return url.scheme?.lowercased() == "http" && isPrivateHost(host)
    }

    private static func ipv4Octets(_ host: String) -> [Int]? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        let octets = parts.map { Int($0) }
        guard octets.allSatisfy({ $0 != nil && (0...255).contains($0!) }) else { return nil }
        return octets.map { $0! }
    }

    private static func isPrivateHost(_ host: String) -> Bool {
        let lower = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if lower == "localhost" || lower.hasSuffix(".localhost") || lower.hasSuffix(".local") { return true }
        if lower.contains(":") {
            return lower == "::1" || lower.hasPrefix("fc") || lower.hasPrefix("fd") || lower.hasPrefix("fe80:")
        }
        if !lower.contains(".") { return true } // explicit single-label local name
        guard let octets = ipv4Octets(lower) else { return false }
        switch octets[0] {
        case 10, 127: return true
        case 172: return (16...31).contains(octets[1])
        case 192: return octets[1] == 168
        case 169: return octets[1] == 254
        case 100: return (64...127).contains(octets[1])      // Tailscale CGNAT
        default: return false
        }
    }
}

/// `GET /api/status`, the dashboard's public identity card.
struct HermesStatus: Decodable {
    var version: String?
    var installID: String?
    var authRequired: Bool?
    var authProviders: [String]
    var authFlows: [String]

    enum CodingKeys: String, CodingKey {
        case version
        case installID = "install_id"
        case authRequired = "auth_required"
        case authProviders = "auth_providers"
        case authFlows = "auth_flows"
    }

    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        version = try box.decodeIfPresent(String.self, forKey: .version)
        installID = try box.decodeIfPresent(String.self, forKey: .installID)
        authRequired = try box.decodeIfPresent(Bool.self, forKey: .authRequired)
        authProviders = try box.decodeIfPresent([String].self, forKey: .authProviders) ?? []
        authFlows = try box.decodeIfPresent([String].self, forKey: .authFlows) ?? []
    }
}

/// Dotted-version comparison. An unparseable version counts
/// as supported, as it does in Hermex: the gate exists to
/// refuse known-too-old hosts, not to guess.
enum HermesVersion {
    static func isSupported(_ version: String) -> Bool {
        let minimum = [0, 21, 3]
        let parts = version.split(separator: ".").map { Int($0) }
        guard parts.count == 3, parts.allSatisfy({ $0 != nil }) else { return true }
        let numbers = parts.map { $0! }
        for index in 0..<3 where numbers[index] != minimum[index] {
            return numbers[index] > minimum[index]
        }
        return true
    }
}

/// The one saved server: address, sign-in and the host
/// identity learned on first sight. Kept whole in the
/// Keychain, as Hermex keeps its connection record.
struct StoredHermesServer: Codable, Equatable {
    var address: String
    var username: String
    var password: String
    var installID: String?
    var version: String?
    /// The Hermes profile the app talks to. Optional so
    /// records saved before profiles existed still read.
    var profile: String?

    var profileName: String { profile ?? "default" }

    var baseURL: URL { URL(string: address) ?? URL(fileURLWithPath: "/") }
    var hostLabel: String { baseURL.host ?? address }
}
