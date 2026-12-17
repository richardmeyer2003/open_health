import SwiftUI
import UIKit

enum Obs {
    private static func adaptive(light: UInt32, dark: UInt32) -> Color {
        Color(uiColor: UIColor { trait in
            let hex = trait.userInterfaceStyle == .dark ? dark : light
            return UIColor(
                red: CGFloat((hex >> 16) & 0xff) / 255,
                green: CGFloat((hex >> 8) & 0xff) / 255,
                blue: CGFloat(hex & 0xff) / 255,
                alpha: 1)
        })
    }

    static let paper = Color(uiColor: .systemGroupedBackground)
    static let surface = Color(uiColor: .secondarySystemGroupedBackground)
    static let ink = Color(uiColor: .label)
    static let ink2 = Color(uiColor: .secondaryLabel)
    static let muted = Color(uiColor: .secondaryLabel)
    static let rule = Color(uiColor: .separator)
    static let accent = adaptive(light: 0x2458a9, dark: 0x99bdff)
    static let sleep = adaptive(light: 0x6647a7, dark: 0xc4adf6)
    static let activity = adaptive(light: 0x087565, dark: 0x6ed6be)
    static let pulse = adaptive(light: 0xa62e46, dark: 0xff9bb1)

    static let chart = adaptive(light: 0x426992, dark: 0xa6c5eb)
    static let good = adaptive(light: 0x087152, dark: 0x53d9a4)
    static let bad = adaptive(light: 0x9e471d, dark: 0xffa476)
    static let alert = adaptive(light: 0xaa3038, dark: 0xff8d98)

    // Back-compat names. `teal` is the quiet chart color; `yellow` is a problem.
    static var teal: Color { chart }
    static var yellow: Color { bad }
    static var warn: Color { bad }
    static var black: Color { paper }
    static var base: Color { paper }
    static var baseLow: Color { paper }
    static var trace: Color { rule }

    static var canvas: Color { paper }

    // Sleep stages keep distinct hues (deep / light / REM / wake). Other charts
    // stay gray unless a value is actually good or a problem.
    static let deep = adaptive(light: 0x104281, dark: 0x5598e7)
    static let light = adaptive(light: 0x6da7ec, dark: 0x9ec5f4)
    static let rem = adaptive(light: 0x1baf7a, dark: 0x2ec48c)
    static let wake = adaptive(light: 0xeda100, dark: 0xeda100)
    private static let stagePalette: [Color] = [
        .clear,
        adaptive(light: 0x244b84, dark: 0x406aa7),
        adaptive(light: 0x327fba, dark: 0x5098cc),
        adaptive(light: 0x5cb9e6, dark: 0x75d1ff),
        adaptive(light: 0x555f70, dark: 0xf5f6f8)
    ]
    static func stage(_ s: Int) -> Color {
        stagePalette.indices.contains(s) ? stagePalette[s] : .clear
    }

    /// Color a delta only when it is large enough to be worth noticing.
    static func tone(delta: Double?, goodWhenPositive: Bool = true, threshold: Double = 8) -> Color {
        guard let d = delta else { return chart }
        let isGood = d >= 0 ? goodWhenPositive : !goodWhenPositive
        if abs(d) < threshold { return chart }
        return isGood ? good : bad
    }

    static func debt(_ state: String) -> Color {
        switch state {
        case "none": return good
        case "low": return chart
        case "moderate": return bad
        case "high": return alert
        default: return chart
        }
    }

    static func heading(_ size: CGFloat) -> Font {
        .system(textStyle(for: size)).weight(.semibold)
    }
    static func mono(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(textStyle(for: size)).weight(weight).monospacedDigit()
    }
    static func prose(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(textStyle(for: size)).weight(weight)
    }

    private static func textStyle(for size: CGFloat) -> Font.TextStyle {
        switch size {
        case 32...: return .largeTitle
        case 25...: return .title
        case 21...: return .title2
        case 19...: return .title3
        case 17...: return .body
        case 16...: return .callout
        case 14...: return .subheadline
        case 13...: return .footnote
        case 12...: return .caption
        default: return .caption2
        }
    }
}

struct ObsTag: View {
    let text: String
    var icon: String? = nil
    init(_ text: String, icon: String? = nil) { self.text = text; self.icon = icon }
    var body: some View {
        HStack(spacing: 7) {
            if let icon {
                Image(systemName: icon)
                    .font(.subheadline)
                    .foregroundStyle(Obs.muted)
                    .accessibilityHidden(true)
            }
            Text(text.prefix(1).uppercased() + text.dropFirst())
                .font(.headline)
                .foregroundStyle(Obs.ink)
        }
    }
}

struct ObsRule: View {
    var body: some View {
        Rectangle().fill(Obs.rule).frame(height: 1)
            .padding(.top, 6).padding(.bottom, 2)
    }
}

struct ObsCard: ViewModifier {
    var padding: CGFloat = 16
    var radius: CGFloat = 20

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .background(Obs.surface, in: RoundedRectangle(cornerRadius: radius))
    }
}

extension View {
    func obsCard(padding: CGFloat = 16, radius: CGFloat = 20) -> some View {
        modifier(ObsCard(padding: padding, radius: radius))
    }

    @ViewBuilder
    func glassButton(prominent: Bool = false) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26, *) {
            if prominent { buttonStyle(.glassProminent) }
            else { buttonStyle(.glass) }
        } else {
            if prominent { buttonStyle(.borderedProminent) }
            else { buttonStyle(.bordered) }
        }
        #else
        if prominent { buttonStyle(.borderedProminent) }
        else { buttonStyle(.bordered) }
        #endif
    }

}

struct MetricGrid<Content: View>: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let maximumColumns: Int
    let content: Content

    init(columns: Int = 2, @ViewBuilder content: () -> Content) {
        maximumColumns = columns
        self.content = content()
    }

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .topLeading),
                                 count: typeSize.isAccessibilitySize ? 1 : maximumColumns),
                  alignment: .leading, spacing: 12) {
            content
        }
    }
}

struct MetricCardHeader: View {
    let title: String
    let icon: String
    let tint: Color

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: icon).font(.subheadline.weight(.semibold))
                .foregroundStyle(tint).accessibilityHidden(true)
            Text(title).font(.subheadline.weight(.semibold))
                .foregroundStyle(Obs.ink)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                .foregroundStyle(Obs.ink2).accessibilityHidden(true)
        }
    }
}

enum ReportDate {
    private static func formatter(_ template: String) -> DateFormatter {
        let f = DateFormatter()
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.setLocalizedDateFormatFromTemplate(template)
        return f
    }

    private static let input: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()
    private static let heading = formatter("yMMMd")
    private static let grouping = formatter("yMMMM")

    static func label(_ day: String) -> String {
        input.date(from: day).map { heading.string(from: $0) } ?? day
    }

    static func month(_ day: String) -> String? {
        input.date(from: day).map { grouping.string(from: $0) }
    }
}

struct MetricReading: View {
    let value: String?
    let unit: String
    var size: Font = .title

    var body: some View {
        if let value {
            Text("\(Text(value).font(size.weight(.semibold)).foregroundStyle(Obs.ink)) \(Text(unit).font(.subheadline).foregroundStyle(Obs.ink2))")
                .monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
        } else {
            Text("No reading")
                .font(.subheadline)
                .foregroundStyle(Obs.ink2)
        }
    }

    static func count(_ value: Double?) -> String? {
        guard let value, value.isFinite else { return nil }
        return value.rounded(.towardZero).formatted(.number.precision(.fractionLength(0)))
    }

    static func spoken(_ value: String?, unit: String) -> String {
        guard let value else { return "No reading" }
        let longUnit: String
        switch unit {
        case "bpm": longUnit = "beats per minute"
        case "ms": longUnit = "milliseconds"
        case "°F": longUnit = "degrees Fahrenheit"
        case "%": longUnit = "percent"
        case "h": longUnit = "hours"
        case "kcal": longUnit = "kilocalories"
        case "mi": longUnit = "miles"
        default: longUnit = unit
        }
        return "\(value) \(longUnit)"
    }
}

struct ObsStat: View {
    let label: String
    let value: String
    var accent: Color = Obs.ink
    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 16) {
                name.fixedSize()
                Spacer(minLength: 0)
                reading.fixedSize()
            }
            VStack(alignment: .leading, spacing: 4) {
                name
                reading
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(value)
    }

    private var name: some View { Text(label).font(.subheadline).foregroundStyle(Obs.ink2) }
    private var reading: some View { Text(value).font(.body.weight(.medium)).foregroundStyle(accent).monospacedDigit() }
}
