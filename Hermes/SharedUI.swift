import SwiftUI

/// Shared content roles. One spacing vocabulary for the accepted iOS
/// layout; keep native Dynamic Type fonts.
/// The approved profile shell and protected geometry remain unchanged.
enum CocoContentTokens {
    static let tight: CGFloat = 4
    static let compact: CGFloat = 8
    static let rowGap: CGFloat = 10
    static let small: CGFloat = 12
    static let inset: CGFloat = 16
    static let section: CGFloat = 20
    static let large: CGFloat = 24

    static var body: Font { .body }
    static var bodyMedium: Font { .body.weight(.medium) }
    static var subheadline: Font { .subheadline }
    static var caption: Font { .caption }
}

enum AppearanceGradient {
    static let primary = LinearGradient(
        colors: [Color(red: 0.02, green: 0.42, blue: 1.0),
                 Color(red: 0.30, green: 0.32, blue: 0.96)],
        startPoint: .leading,
        endPoint: .trailing
    )

    static let bottomFade = LinearGradient(
        stops: [
            .init(color: .clear, location: 0),
            .init(color: .black, location: 0.7)
        ],
        startPoint: .top,
        endPoint: .bottom
    )
}

extension View {
    func softVerticalScrollEdge() -> some View {
        scrollEdgeEffectStyle(.soft, for: .vertical)
    }

    func hardVerticalScrollEdge() -> some View {
        scrollEdgeEffectStyle(.hard, for: .vertical)
    }

    func bottomEdgeFade() -> some View {
        mask(AppearanceGradient.bottomFade)
    }

    func selectedBackground(_ selected: Bool, in shape: some Shape) -> some View {
        background(selected ? Color.selectionSurface : .clear, in: shape)
    }

    func selectedCapsule(_ selected: Bool, fill: Color = .surfaceRaised) -> some View {
        background {
            if selected {
                Capsule().fill(fill)
            }
        }
    }

    func elevatedShadow(radius: CGFloat, y: CGFloat = 0, opacity: CGFloat = 0.12) -> some View {
        shadow(color: .black.opacity(opacity), radius: radius, y: y)
    }
}

struct GlassCircleButton: View {
    let icon: String
    let label: String
    var action: () -> Void

    var body: some View {
        Button {
            haptic()
            action()
        } label: {
            Image(systemName: icon)
                .font(.body.weight(.medium))
                .frame(width: 44, height: 44)
                .glass(in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

struct CloseCircleButton: View {
    var compact = false
    var font: Font = .body.weight(.semibold)
    var action: () -> Void

    var body: some View {
        Button {
            haptic()
            action()
        } label: {
            if compact {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .bold))
                    .frame(width: 32, height: 32)
                    .background {
                        Circle().fill(Color.primary.opacity(0.08))
                    }
            } else {
                Image(systemName: "xmark")
                    .font(font)
                    .frame(width: 44, height: 44)
                    .glass(in: Circle())
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Close")
    }
}

struct MoreGlyph: View {
    var body: some View {
        Image(systemName: "ellipsis")
            .rotationEffect(.degrees(90))
            .foregroundStyle(.secondary)
    }
}

struct SectionHeading: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(height: 16)
            .padding(.top, 8)
            .padding(.bottom, 8)
    }
}

// The two shared pieces the tab/feed refactor references.
// TabPage is the scroll wrapper every tab page used to repeat by
// hand; PillButtonStyle is the Feed sheet's Cancel/Save pill,
// extracted from the buttons it now styles.

// MARK: - Tab page

struct TabPage<Content: View>: View {
    var spacing: CGFloat = 0
    /// Feed only: express the 170pt top clearance as a scroll
    /// content margin instead of content padding, so the native
    /// pull-to-refresh indicator lands in that clearance below the
    /// floating chrome instead of at the physical top of the
    /// screen, hidden behind the avatar.
    var topClearanceAsContentMargin = false
    var constrainsContentWidth = false
    @ViewBuilder var content: Content

    var body: some View {
        if constrainsContentWidth {
            GeometryReader { viewport in
                scrollPage(viewportWidth: viewport.size.width)
            }
            .ignoresSafeArea(edges: .top)
        } else {
            scrollPage(viewportWidth: nil)
                .ignoresSafeArea(edges: .top)
        }
    }

    private let horizontalInset: CGFloat = 16

    private func scrollPage(viewportWidth: CGFloat?) -> some View {
        ScrollView {
            if let viewportWidth {
                // Measure outside the scroll content. Propose its exact
                // inset width to the column and report that width back,
                // even if a descendant's minimum is larger.
                column.frame(width: max(0, viewportWidth - 2 * horizontalInset), alignment: .leading)
                    .padding(.horizontal, horizontalInset)
            } else {
                column.frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, horizontalInset)
                    .containerRelativeFrame(.horizontal, alignment: .leading)
            }
        }
        .contentMargins(.top, topClearanceAsContentMargin ? 170 : 0, for: .scrollContent)
        // Feed (spec section 03): content scrolling beneath the
        // floating chrome is darkened by the hard scroll-edge
        // effect, so the Feed heading never collides bright-on-
        // bright with the menu button. A gradient overlay here
        // broke XCUI hittable for everything under the chrome.
        .scrollEdgeEffectStyle(topClearanceAsContentMargin ? .hard : .soft,
                               for: .vertical)
    }

    private var column: some View {
        VStack(alignment: .leading, spacing: spacing) { content }
            .padding(.top, topClearanceAsContentMargin ? 0 : 170)
            .padding(.bottom, 16)
    }
}

// MARK: - Pill button
struct PillButtonStyle: ButtonStyle {
    var height: CGFloat
    var font: Font

    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(font)
            .foregroundStyle(Color.primary)
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .background(Color.surface, in: Capsule())
            .opacity(isEnabled ? (configuration.isPressed ? 0.65 : 1) : 0.45)
            .animation(.easeOut(duration: 0.15), value: configuration.isPressed)
    }
}

// MARK: - Avatar disc

/// The theme-colour disc with the looping portrait on it, as the
/// header shows it — the Appearance preview stands it in at its
/// chosen size.
struct AvatarDisc: View {
    var diameter: CGFloat

    @Environment(\.themeColor) private var themeColor
    @EnvironmentObject private var presence: PresenceStore

    var body: some View {
        ZStack {
            Circle().fill(themeColor)
            AvatarVideo(resource: presence.videoResource)
                .id(presence.videoResource)
        }
        .frame(width: diameter, height: diameter)
        .clipShape(Circle())
    }
}

// MARK: - Favicon

/// A site's favicon, fetched by host, with a globe standing in
/// until (or unless) it loads. The Sources sheet frames it.
struct Favicon: View {
    var host: String

    var body: some View {
        AsyncImage(url: URL(string: "https://www.google.com/s2/favicons?domain=\(host)&sz=128")) { phase in
            switch phase {
            case .success(let image):
                image.resizable().scaledToFit().padding(9)
            default:
                Image(systemName: "globe").foregroundStyle(.secondary)
            }
        }
    }
}
