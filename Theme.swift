import SwiftUI

/// Brand tokens for „Teplý kalendář oslav“.
/// Guided by návrh-zlepšení + UI/UX Pro Max (Soft UI Evolution depth,
/// Local Events / Food Delivery warm orange surfaces, Classic Elegant → New York + SF).
enum Theme {
    // MARK: – Brand colors

    static let brandPrimary = Color(hex: "#E07A3D")!   // meruňková CTA / accent
    static let brandDeep = Color(hex: "#8B3A1F")!      // wordmark / důraz
    static let brandSoft = Color(hex: "#F3C9A8")!      // hero wash
    static let champagne = Color(hex: "#F7E7D3")!      // hero highlight

    static let nameday = Color(hex: "#D97706")!
    static let birthday = Color(hex: "#C45C7A")!
    static let holiday = Color(hex: "#B91C1C")!

    static let ink = Color(hex: "#1C1917")!
    static let inkSecondary = Color(hex: "#78716C")!

    /// Warm page background (light) / charcoal (dark).
    static var surface: Color {
        Color(light: Color(hex: "#FFF8F1")!, dark: Color(hex: "#1C1917")!)
    }

    /// Elevated card fill with a touch of warmth in light mode.
    static var surfaceCard: Color {
        Color(light: .white, dark: Color(hex: "#292524")!)
    }

    /// Soft brand-tinted card edge.
    static var cardStroke: Color {
        Color(light: brandPrimary.opacity(0.14), dark: Color.white.opacity(0.08))
    }

    static var heroGradient: LinearGradient {
        LinearGradient(
            colors: [
                Color(light: champagne, dark: Color(hex: "#3F2A1E")!),
                Color(light: brandSoft.opacity(0.85), dark: Color(hex: "#2A1B14")!),
                Color(light: Color(hex: "#FFF3E8")!, dark: Color(hex: "#1F1612")!)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    // MARK: – Category tints (brand-derived, ne rainbow)

    static func categoryColor(_ category: String?) -> Color {
        switch category {
        case "Rodina":  return Color(hex: "#C45C7A")!
        case "Práce":   return Color(hex: "#B45309")!
        case "Přátelé": return brandPrimary
        case "Ostatní": return Color(hex: "#A67C52")!
        default:        return brandPrimary
        }
    }

    /// Avatar picker – 8 teplých odstínů odvozených od brandu.
    static let avatarPalette: [String] = [
        "#E07A3D", "#D97706", "#C45C7A", "#B45309",
        "#E8A87C", "#8B5E3C", "#D4A574", "#A67C52"
    ]

    // MARK: – Spacing / radius (Soft UI Evolution)

    static let radiusHero: CGFloat = 22
    static let radiusCard: CGFloat = 16
    static let radiusChip: CGFloat = 12
    static let softShadow = Color.black.opacity(0.06)

    // MARK: – Typography

    /// Wordmark – systémový New York (serif) jako praktická náhrada Playfair/Fraunces.
    static func wordmark(_ size: CGFloat = 28) -> Font {
        .system(size: size, weight: .bold, design: .serif)
    }

    static func displayDate(_ size: CGFloat = 30) -> Font {
        .system(size: size, weight: .bold, design: .serif)
    }

    static var sectionLabel: Font {
        .subheadline.weight(.semibold)
    }
}

// MARK: – Shared helpers

extension Color {
    init?(hex: String) {
        var str = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if str.hasPrefix("#") { str.removeFirst() }
        guard str.count == 6, let value = UInt64(str, radix: 16) else { return nil }
        let r = Double((value >> 16) & 0xFF) / 255
        let g = Double((value >> 8)  & 0xFF) / 255
        let b = Double(value         & 0xFF) / 255
        self.init(red: r, green: g, blue: b)
    }

    init(light: Color, dark: Color) {
        self.init(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark ? UIColor(dark) : UIColor(light)
        })
    }
}

extension View {
    func brandCardStyle(radius: CGFloat = Theme.radiusCard) -> some View {
        self
            .background(Theme.surfaceCard, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .stroke(Theme.cardStroke, lineWidth: 1)
            )
            .shadow(color: Theme.softShadow, radius: 10, x: 0, y: 4)
    }
}

struct SlavimeWordmark: View {
    var size: CGFloat = 28
    var showSubtitle: Bool = true

    var body: some View {
        VStack(spacing: 2) {
            Text("Slavíme")
                .font(Theme.wordmark(size))
                .foregroundStyle(Theme.brandDeep)
                .tracking(-0.4)
            if showSubtitle {
                Text("Svátky & narozeniny")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Theme.inkSecondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
