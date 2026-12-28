import Foundation

/// Which build this is: the version, the build number, the commit the source
/// tree was at (with "+changes" when it had uncommitted edits) and when it was
/// built. The last two are written into BuildStamp.plist in the app by the build.
enum BuildInfo {
    static func summary(_ info: [String: Any]? = Bundle.main.infoDictionary, locale: Locale = .current) -> String {
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        let commit = info?["HermesGitCommit"] as? String ?? "unknown"
        var second = "Commit \(commit)"
        if let stamp = info?["HermesBuildTimestamp"] as? String, let date = ISO8601DateFormatter().date(from: stamp) {
            let format = DateFormatter()
            format.locale = locale; format.dateFormat = "d MMM yyyy HH:mm"
            second += " · built \(format.string(from: date))"
        }
        return "Hermes v\(version) (\(build))\n\(second)"
    }
    static var summary: String {
        var info = Bundle.main.infoDictionary ?? [:]
        if let url = Bundle.main.url(forResource: "BuildStamp", withExtension: "plist"),
           let stamp = NSDictionary(contentsOf: url) as? [String: Any] { info.merge(stamp) { $1 } }
        return summary(info)
    }
}
