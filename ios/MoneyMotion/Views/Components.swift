import SwiftUI

extension EnvironmentValues {
    /// Cards sit two to a narrow row (the Duo unfolded in portrait): less
    /// padding, tighter tables.
    @Entry var compactCards = false
    /// How the Duo is held, from the whole window (set in RootView), for
    /// sheets that can't measure the screen themselves.
    @Entry var posture: Posture = .compact
}

/// "INCOME", with an optional icon. Always as tall as one with an icon, so
/// titles side by side line up.
struct CardTitle: View {
    var title: String
    var icon: String?
    var color = Theme.ink2

    var body: some View {
        HStack(spacing: 0) {
            if let icon {
                Image(systemName: icon).foregroundStyle(Theme.lime).padding(.trailing, 6)
            } else {
                Image(systemName: "circle").hidden().frame(width: 0)
            }
            Text(title.uppercased()).kerning(1.2).lineLimit(1).minimumScaleFactor(0.7)
        }
        .font(.caption2.weight(.semibold))
        .foregroundStyle(color)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// nil title: the content draws its own (see Left in Checking).
struct Card<Content: View>: View {
    var title: String?
    var icon: String?
    @ViewBuilder var content: Content
    @Environment(\.compactCards) private var compact

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let title { CardTitle(title: title, icon: icon) }
            content
        }
        .padding(compact ? 10 : 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.surface, in: .rect(cornerRadius: 16))
        .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(Theme.line) }
    }
}

struct Money: View {
    enum Tone { case auto, positive, negative, plain, muted }

    var cents: Int
    var tone: Tone = .auto
    var signed = false

    init(_ cents: Int, tone: Tone = .auto, signed: Bool = false) {
        self.cents = cents
        self.tone = tone
        self.signed = signed
    }

    var body: some View {
        Text(dollars(cents, signed: signed))
            .fontWeight(.semibold)
            .monospacedDigit()
            .lineLimit(1)
            .foregroundStyle(color)
    }

    private var color: Color {
        switch tone {
        case .auto: cents > 0 ? Theme.lime : cents < 0 ? Theme.neg : Theme.ink3
        case .positive: Theme.lime
        case .negative: Theme.neg
        case .plain: Theme.ink
        case .muted: Theme.ink3
        }
    }
}

/// A label on the left, an amount on the right.
struct AmountRow<Label: View>: View {
    var cents: Int
    var tone: Money.Tone = .auto
    @ViewBuilder var label: Label

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            label.lineLimit(1).foregroundStyle(Theme.ink2)
            Spacer(minLength: 8)
            // the amount always shows in full; a long label gives way first
            Money(cents, tone: tone).fixedSize()
        }
        .font(.subheadline)
        .accessibilityElement(children: .combine)
    }
}

extension AmountRow where Label == Text {
    init(_ label: String, _ cents: Int, tone: Money.Tone = .auto) {
        self.init(cents: cents, tone: tone) { Text(label) }
    }
}

struct Line: View {
    var body: some View { Theme.line.frame(height: 1).padding(.vertical, 2) }
}

struct ProgressBar: View {
    var fraction: Double

    var body: some View {
        GeometryReader { geo in
            Capsule().fill(Theme.surface2)
                .overlay(alignment: .leading) {
                    Capsule()
                        .fill(LinearGradient(colors: [Theme.forest, Theme.accent], startPoint: .leading, endPoint: .trailing))
                        .frame(width: geo.size.width * min(1, max(0, fraction)))
                }
        }
        .frame(height: 6)
        .accessibilityHidden(true)
    }
}

struct Pill: View {
    var text: String
    var highlighted = false

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 8).padding(.vertical, 2)
            .background(highlighted ? Theme.forest.opacity(0.25) : Theme.surface2, in: .capsule)
            .foregroundStyle(highlighted ? Theme.lime : Theme.ink2)
    }
}

/// Tear-off calendar tile, like the website's.
struct MonthTile: View {
    var month: String
    private static let emoji = ["⛄", "💘", "☘️", "🌧️", "🌸", "☀️", "🎆", "🏖️", "🍎", "🎃", "🦃", "🎄"]

    var body: some View {
        VStack(spacing: 0) {
            Text("\(Self.emoji[LocalDate.monthNumber(month) - 1]) \(month.prefix(4))")
                .font(.footnote.bold()).kerning(2)
                .foregroundStyle(Theme.bg)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 2)
                .background(LinearGradient(colors: [Theme.forest, Theme.lime], startPoint: .leading, endPoint: .trailing))
            Text(LocalDate.monthName(month).uppercased())
                .font(.title3.weight(.heavy))
                .foregroundStyle(Theme.accent)
                .padding(.horizontal, 12).padding(.vertical, 4)
        }
        .fixedSize()
        .background(Theme.surface)
        .clipShape(.rect(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.lime.opacity(0.4)) }
        .accessibilityElement()
        .accessibilityLabel("\(LocalDate.monthName(month)) \(month.prefix(4))")
    }
}
