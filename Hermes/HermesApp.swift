import SwiftUI
import UIKit

// MARK: - App

@main
struct HermesApp: App {
    /// APNs token callbacks and notification taps; see NotificationService.
    @UIApplicationDelegateAdaptor(CocoAppDelegate.self) private var appDelegate

    init() { LocalDataHygiene.performLaunchMaintenance() }

    var body: some Scene {
        WindowGroup {
            Group {
            #if DEBUG
            if uiHarnessActive { UIHarnessView() } else {
                RootView().task {
                    NarrationDiag.log("launch availability=\(NarrationDiag.availability)")
                    if ProcessInfo.processInfo.arguments.contains("-NarrationSelfTest") { await NarrationDiag.selfTest() }
                }
            }
            #else
            RootView()
            #endif
            }
            .appLockProtected()
        }
    }
}

// MARK: - Stored settings

/// `@AppStorage` keys, shared by every view that reads or writes them.
enum StorageKey {
    static let chatTheme = "chatTheme"
    static let avatarSize = "avatarSize"
    static let appMode = "appMode"
    static let feedInstructions = "feedInstructions"
}

/// The chat theme: one pastel worn by the avatar disc and the user's
/// bubbles. Each colour is a dynamic light/dark pair.
enum ChatTheme: String, CaseIterable, Identifiable {
    case ice, sand, sky, lavender, pink, amber, mint
    var id: Self { self }

    /// Built once: a fresh dynamic `Color` per access would compare
    /// unequal every time and invalidate every view that reads it.
    var color: Color { Self.colors[self] ?? .clear }

    /// Text colour that stays readable on any theme colour.
    static let onColor = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? .white : UIColor(white: 0.13, alpha: 1)
    })

    private static let colors = Dictionary(uniqueKeysWithValues: allCases.map { theme in
        let (light, dark) = theme.rgb
        return (theme, Color(uiColor: UIColor { traits in
            let c = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: c.0, green: c.1, blue: c.2, alpha: 1)
        }))
    })

    private var rgb: (light: (CGFloat, CGFloat, CGFloat), dark: (CGFloat, CGFloat, CGFloat)) {
        switch self {
        case .ice:      ((0.80, 0.90, 0.98), (0.18, 0.30, 0.40))
        case .sand:     ((0.91, 0.85, 0.77), (0.35, 0.29, 0.22))
        case .sky:      ((0.72, 0.85, 0.99), (0.16, 0.26, 0.42))
        case .lavender: ((0.85, 0.78, 0.95), (0.30, 0.24, 0.45))
        case .pink:     ((0.98, 0.75, 0.86), (0.45, 0.20, 0.30))
        case .amber:    ((1.00, 0.82, 0.60), (0.29, 0.19, 0.10))
        case .mint:     ((0.78, 0.92, 0.78), (0.17, 0.33, 0.22))
        }
    }
}

/// How large the avatar sits in the chat header.
enum AvatarSize: String, CaseIterable, Identifiable {
    case small, medium, large, extraLarge, hidden
    var id: Self { self }

    var label: String {
        switch self {
        case .extraLarge: "Extra large"
        default: rawValue.capitalized
        }
    }

    /// Disc diameter in the header (0 when hidden).
    var disc: CGFloat {
        switch self {
        case .small: 46
        case .medium: 56
        case .large: 68
        case .extraLarge: 80
        case .hidden: 0
        }
    }

    var nameFont: Font {
        switch self {
        case .small: .footnote.weight(.semibold)
        case .medium, .large, .hidden: .subheadline.weight(.semibold)
        case .extraLarge: .headline
        }
    }
}

/// The app's colour mode, applied at the window level so the chat,
/// open sheets and menus all switch in the same moment.
enum AppMode: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: Self { self }
    var label: String { rawValue.capitalized }

    private var style: UIUserInterfaceStyle {
        switch self {
        case .system: .unspecified
        case .light: .light
        case .dark: .dark
        }
    }

    func apply() {
        UIApplication.windowScene?.windows.forEach { $0.overrideUserInterfaceStyle = style }
    }
}

extension EnvironmentValues {
    @Entry var themeColor: Color = ChatTheme.sand.color
}

enum HermesDate {
    static func parse(_ value: Any?) -> Date? {
        if let number = value as? NSNumber {
            let seconds = number.doubleValue
            guard seconds.isFinite else { return nil }
            return Date(timeIntervalSince1970: seconds > 1e12 ? seconds / 1000 : seconds)
        }
        if let seconds = value as? Double, seconds.isFinite {
            return Date(timeIntervalSince1970: seconds > 1e12 ? seconds / 1000 : seconds)
        }
        guard let text = value as? String else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: text) { return date }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: text)
    }

    static func parse(_ row: [String: Any], keys: [String]) -> Date? {
        for key in keys {
            if let date = parse(row[key]) { return date }
        }
        return nil
    }
}

enum HermesFormat {
    static func compactDuration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "" }
        return seconds < 10
            ? String(format: "%.1fs", seconds)
            : "\(Int(seconds.rounded()))s"
    }

    static func activityDuration(_ seconds: Double) -> String? {
        guard seconds.isFinite, seconds >= 0, seconds <= 86_400 else { return nil }
        if seconds < 0.001 { return "under 1 ms" }
        if seconds < 1 { return "\(Int((seconds * 1000).rounded())) ms" }
        let raw = String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), seconds)
        let trimmed = raw.hasSuffix("00") ? String(raw.dropLast(2))
            : (raw.hasSuffix("0") ? String(raw.dropLast()) : raw)
        return trimmed + " s"
    }
}

// MARK: - Tabs

enum AppTab: Int, CaseIterable, Identifiable {
    case chat, feed, ideas, goals, library
    var id: Self { self }

    var title: String {
        switch self {
        case .chat: "Main chat"
        case .feed: "Feed"
        case .ideas: "Ideas"
        case .goals: "Goals"
        case .library: "Library"
        }
    }

    var icon: String {
        switch self {
        case .chat: "bubble.left"
        case .feed: "newspaper"
        case .ideas: "lightbulb"
        case .goals: "checkmark.square"
        case .library: "square.grid.2x2"
        }
    }

    /// The tab bar swaps live SF Symbols for their filled forms; a
    /// pre-rendered bitmap keeps the thin outline. Rendered once.
    var outlineImage: UIImage { Self.outlineImages[self] ?? UIImage() }

    private static let outlineImages = Dictionary(uniqueKeysWithValues: allCases.map { tab in
        let config = UIImage.SymbolConfiguration(pointSize: 23, weight: .regular)
        guard let symbol = UIImage(systemName: tab.icon, withConfiguration: config) else { return (tab, UIImage()) }
        let bitmap = UIGraphicsImageRenderer(size: symbol.size).image { _ in symbol.draw(at: .zero) }
        return (tab, bitmap.withRenderingMode(.alwaysTemplate))
    })
}

// MARK: - Design tokens

extension Color {
    static let page = Color(uiColor: .systemBackground)
    static let groupedPage = Color(uiColor: .systemGroupedBackground)
    static let surface = Color(uiColor: .secondarySystemBackground)
    static let surfaceRaised = Color(uiColor: .tertiarySystemBackground)
    static let selectionSurface = Color(uiColor: .secondarySystemBackground)
    static let separator = Color(uiColor: .separator)
    static let contrastOverlay = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 0, alpha: 0.35)
            : .separator
    })
    static let profileCard = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 41 / 255, green: 41 / 255, blue: 41 / 255, alpha: 1)
            : .systemBackground
    })
    static let activityPage = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(white: 10 / 255, alpha: 1) : .systemBackground
    })
    static let activityTabs = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(white: 28 / 255, alpha: 1) : .secondarySystemBackground
    })
    static let activitySelection = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(white: 38 / 255, alpha: 1) : .tertiarySystemBackground
    })
    static let activityIcon = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 115 / 255, green: 115 / 255, blue: 137 / 255, alpha: 1)
            : UIColor(red: 213 / 255, green: 213 / 255, blue: 231 / 255, alpha: 1)
    })
    static let activityIconForeground = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 209 / 255, green: 213 / 255, blue: 246 / 255, alpha: 1)
            : .darkGray
    })
    /// Card fill on a grouped page: white in light mode, one step
    /// lighter than the standard card grey in dark mode.
    static let cardSurface = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? .tertiarySystemGroupedBackground : .secondarySystemGroupedBackground
    })
}

extension Animation {
    /// The app's standard UI spring.
    static let ui = Animation.spring(response: 0.35, dampingFraction: 0.85)
    /// The side panel's push.
    static let panel = Animation.spring(response: 0.3, dampingFraction: 0.8)
}

extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self { min(max(self, range.lowerBound), range.upperBound) }
}

extension String {
    /// Cut at a word boundary to at most `limit` characters, with an ellipsis.
    func truncated(to limit: Int) -> String {
        guard count > limit else { return self }
        let cut = prefix(limit)
        return String(cut[..<(cut.lastIndex(of: " ") ?? cut.endIndex)]) + "\u{2026}"
    }
}

extension View {
    /// Interactive Liquid Glass, optionally tinted.
    func glass(in shape: some Shape, tint: Color? = nil) -> some View {
        glassEffect((tint.map { Glass.regular.tint($0) } ?? .regular).interactive(), in: shape)
    }

    /// Marks a choice as selected for VoiceOver. The trait is removed
    /// explicitly when deselected: a conditionally added trait sticks.
    func accessibilitySelected(_ selected: Bool) -> some View {
        accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityRemoveTraits(selected ? [] : .isSelected)
    }

    /// The grouped-page card background.
    func card(cornerRadius: CGFloat = 28) -> some View {
        background(Color.cardSurface, in: RoundedRectangle(cornerRadius: cornerRadius))
    }
}

// MARK: - UIKit bridges

extension UIApplication {
    static var windowScene: UIWindowScene? {
        shared.connectedScenes.lazy.compactMap { $0 as? UIWindowScene }.first
    }
}

func haptic(_ style: UIImpactFeedbackGenerator.FeedbackStyle = .light) {
    UIImpactFeedbackGenerator(style: style).impactOccurred()
}

func dismissKeyboard() {
    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
}

/// The key window's top inset: a view presented in its own container
/// (a cover mid-transition) can report a different one.
func topSafeInset() -> CGFloat {
    UIApplication.windowScene?.keyWindow?.safeAreaInsets.top ?? 59
}

/// The screen's size, which, unlike a safe-area reader, does not
/// change while the keyboard moves.
func screenSize() -> CGSize {
    UIApplication.windowScene?.screen.bounds.size ?? .zero
}
