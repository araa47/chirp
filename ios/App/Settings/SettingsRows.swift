import ChirpIOSCore
import SwiftUI

// The Settings rows (#194, restyled in #404): a grouped inset list as on Apple's own Settings. A group is an
// eyebrow label, one `surface` card (radius 18) with hairline dividers between its rows, and an optional caption.
// Each row shows one line plus an optional one-line summary, with the paragraph behind an ⓘ InfoSheet. Rows are at
// least 44 pt (56 with a summary) and grow with Dynamic Type.

private struct InSettingsGroupKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    /// True inside a `SettingsGroup`: rows and items draw no fill or corner of their own, the group's card does.
    var inSettingsGroup: Bool {
        get { self[InSettingsGroupKey.self] }
        set { self[InSettingsGroupKey.self] = newValue }
    }
}

/// The eyebrow above a group: 12 pt semibold, uppercase, tracked, muted.
struct SettingsEyebrow: View {
    let text: String
    var body: some View {
        Text(text).font(.caption.weight(.semibold)).textCase(.uppercase).kerning(0.24)
            .foregroundStyle(Color.chirp.inkMuted)
            .padding(.leading, 6).accessibilityAddTraits(.isHeader)
    }
}

/// The caption under a group or a page's lead text: footnote, muted, 6 pt in from the card's edge.
struct SettingsCaption: View {
    let text: String
    var body: some View {
        Text(text).font(.footnote).foregroundStyle(Color.chirp.inkMuted)
            .padding(.horizontal, 6).frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A group: an optional eyebrow, one rounded `surface` card whose rows are separated by hairlines, and an optional
/// caption. Light cards carry the reference's two near-invisible shadows; dark cards sit on black with no shadow.
struct SettingsGroup<Content: View>: View {
    var title: String?
    var caption: String?
    @ViewBuilder var content: Content
    @Environment(\.colorScheme) private var scheme
    @Environment(\.displayScale) private var displayScale
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: ChirpRadius.card, style: .continuous)
        VStack(alignment: .leading, spacing: ChirpSpacing.s8) {
            if let title { SettingsEyebrow(text: title) }
            Group(subviews: content) { rows in
                VStack(spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                        if index > 0 {
                            Rectangle().fill(Color.chirp.border).frame(height: 1 / displayScale)
                                .padding(.leading, ChirpSpacing.s16).accessibilityHidden(true)
                        }
                        row
                    }
                }
            }
            .environment(\.inSettingsGroup, true)
            .clipShape(shape)
            .background {
                shape.fill(Color.chirp.surface)
                    .shadow(color: scheme == .dark ? .clear : .black.opacity(0.04), radius: 1, y: 1)
                    .shadow(color: scheme == .dark ? .clear : .black.opacity(0.04), radius: 10, y: 6)
            }
            if let caption { SettingsCaption(text: caption) }
        }.fixedSize(horizontal: false, vertical: true)
    }
}

extension SettingsGroup where Content == EmptyView {
    init(title: String? = nil, caption: String? = nil) { self.init(title: title, caption: caption, content: { }) }
}

/// Free-form content (chips, pickers, banners) as one row of a `SettingsGroup`.
struct SettingsItem<Content: View>: View {
    @ViewBuilder var content: Content
    @Environment(\.inSettingsGroup) private var grouped
    var body: some View {
        VStack(alignment: .leading, spacing: ChirpSpacing.s8) { content }
            .padding(.horizontal, ChirpSpacing.s16).padding(.vertical, ChirpSpacing.s12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(grouped ? Color.clear : Color.chirp.surface,
                        in: RoundedRectangle(cornerRadius: grouped ? 0 : ChirpRadius.card, style: .continuous))
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// The paragraph behind a row, as an ⓘ that opens an `InfoSheet` labelled "About <row>".
private struct RowInfo: View {
    let title: String
    let text: String
    var body: some View {
        LearnMore(title: title) { Text(text) }
    }
}

/// Title plus an optional one-line summary (wrapping at accessibility sizes), and an optional leading SF Symbol.
/// At accessibility sizes the symbol sits above the text, so the title has the row's whole width and a word such as
/// "Connection" is never hyphenated to fit a narrow column (#271 L1).
struct RowText: View {
    let title: String
    var summary: String?
    var symbol: String?
    var color: Color = Color.chirp.ink
    /// At accessibility sizes, the most lines the summary may take (the Settings home keeps every tile short).
    var summaryLimit: Int?
    /// The symbol column grows with the text, so a large symbol never spills into the title or the tile edge.
    @ScaledMetric(relativeTo: .body) private var symbolWidth: CGFloat = 28
    @Environment(\.dynamicTypeSize) private var typeSize
    var body: some View {
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: ChirpSpacing.s8) {
                if let symbol { icon(symbol) }
                text
            }
        } else {
            HStack(alignment: .firstTextBaseline, spacing: ChirpSpacing.s12) {
                if let symbol {
                    icon(symbol).frame(width: symbolWidth, alignment: .center)
                        .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 6 }
                }
                text
            }
        }
    }

    private func icon(_ symbol: String) -> some View {
        Image(systemName: symbol).symbolRenderingMode(.hierarchical)
            .font(.body).foregroundStyle(color).accessibilityHidden(true)
    }

    private var text: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.body).foregroundStyle(color)
            if let summary {
                Text(summary).font(.footnote).foregroundStyle(Color.chirp.inkMuted)
                    .lineLimit(typeSize.isAccessibilitySize ? summaryLimit : nil)
            }
        }.fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The row container, at least 44 pt (56 with a summary), growing with Dynamic Type. Inside a group it is
/// transparent (the card is the surface); alone it is its own `surface` tile. `fill` marks a selected row.
struct RowTile<Content: View>: View {
    var hasSummary: Bool
    var fill: Color?
    @ViewBuilder var content: Content
    @Environment(\.inSettingsGroup) private var grouped
    init(hasSummary: Bool, fill: Color? = nil, @ViewBuilder content: () -> Content) {
        self.hasSummary = hasSummary; self.fill = fill; self.content = content()
    }
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: ChirpSpacing.s8) { content }
            .padding(.horizontal, ChirpSpacing.s16).padding(.vertical, 11)
            .frame(minHeight: hasSummary ? 56 : 44, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(fill ?? (grouped ? Color.clear : Color.chirp.surface),
                        in: RoundedRectangle(cornerRadius: grouped ? 0 : ChirpRadius.row, style: .continuous))
            .contentShape(Rectangle())
    }
}

/// The whole row toggles. `set` runs the page's save or consent path; the binding keeps the true state,
/// so a consent dialog that is cancelled leaves the switch where it was.
struct SwitchRow: View {
    let title: String
    /// The true state; writes go through `set`, so a consent dialog can still decline.
    var isOn: Bool
    var summary: String?
    var symbol: String?
    var infoTitle: String?
    var infoBody: String?
    var identifier: String?
    var disabled = false
    var set: (Bool) -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    var body: some View {
        RowTile(hasSummary: summary != nil) {
            if typeSize.isAccessibilitySize {
                // Text first at the full row width, then the ⓘ and the switch on their own line, so
                // neither is pushed past the edge (#271 A2-2).
                VStack(alignment: .leading, spacing: ChirpSpacing.s8) {
                    RowText(title: title, summary: summary, symbol: symbol)
                    HStack(spacing: ChirpSpacing.s8) {
                        if let infoTitle, let infoBody { RowInfo(title: infoTitle, text: infoBody) }
                        Spacer(minLength: 0)
                        toggle
                    }
                }
            } else {
                RowText(title: title, summary: summary, symbol: symbol)
                Spacer(minLength: 0)
                if let infoTitle, let infoBody { RowInfo(title: infoTitle, text: infoBody) }
                toggle.alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 6 }
            }
        }
        .opacity(disabled ? 0.55 : 1)
        .contentShape(Rectangle())
        .onTapGesture { if !disabled { set(!isOn) } }
    }

    private var toggle: some View {
        Toggle("", isOn: Binding(get: { isOn }, set: set))
            .labelsHidden().tint(Color.chirp.lily).fixedSize().disabled(disabled)
            .accessibilityLabel([title, summary].compactMap { $0 }.joined(separator: ", "))
            .accessibilityIdentifier(identifier ?? "")
    }
}

/// Opens a pushed page, dialog or app: trailing chevron.
struct NavRow<Destination: View>: View {
    let title: String
    var summary: String?
    var symbol: String?
    var identifier: String?
    @ViewBuilder var destination: Destination
    var body: some View {
        NavigationLink {
            destination
        } label: {
            RowTile(hasSummary: summary != nil) {
                RowText(title: title, summary: summary, symbol: symbol)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                    .foregroundStyle(Color.chirp.inkMuted).accessibilityHidden(true)
            }
        }
        .buttonStyle(.rowPress)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(identifier ?? "")
    }
}

/// Does something in place. Destructive actions use the `record` colour.
struct ActionRow: View {
    let title: String
    var summary: String?
    var symbol: String?
    var destructive = false
    var disabled = false
    var identifier: String?
    var action: () -> Void
    var body: some View {
        Button(role: destructive ? .destructive : nil, action: action) {
            RowTile(hasSummary: summary != nil) {
                RowText(title: title, summary: summary, symbol: symbol,
                        color: destructive ? Color.chirp.record : Color.chirp.ink)
                Spacer(minLength: 0)
            }
        }
        .buttonStyle(.rowPress)
        .opacity(disabled ? 0.45 : 1)
        .disabled(disabled)
        .accessibilityIdentifier(identifier ?? "")
    }
}

/// Rows press like tiles: a quick dim, never a tint flood.
struct RowPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.65 : 1)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

extension ButtonStyle where Self == RowPressStyle { static var rowPress: RowPressStyle { .init() } }

/// What one option of a `ChoiceChips` says to VoiceOver and tests: the same in both layouts.
struct ChoiceChipItem<Option: Hashable> {
    let option: Option
    let label: String
    let selected: Bool
    var traits: AccessibilityTraits { selected ? [.isSelected] : [] }

    /// The items for `options`, exactly one of them selected (or none when `selection` is not among the options).
    static func items(_ options: [Option], selection: Option, label: (Option) -> String) -> [ChoiceChipItem] {
        options.map { ChoiceChipItem(option: $0, label: label($0), selected: $0 == selection) }
    }
}

/// Single-select choice. When every option fits on one line it is a segmented control (an `inkWash` capsule track and
/// a `segThumb` thumb that slides with a spring); when they do not (long or localized labels, large text) it falls
/// back to wrapping chips: the selected one inverse (`koi` fill, check mark), the rest `inkWash`. Writes go through
/// `selection`'s binding, so the caller's side effect lives there.
struct ChoiceChips<Option: Hashable>: View {
    let options: [Option]
    @Binding var selection: Option
    let label: (Option) -> String
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var thumb

    private var items: [ChoiceChipItem<Option>] { ChoiceChipItem.items(options, selection: selection, label: label) }

    var body: some View {
        if typeSize.isAccessibilitySize {
            chips
        } else {
            ViewThatFits(in: .horizontal) { segmented; chips }
        }
    }

    private func choose(_ option: Option) {
        if reduceMotion { selection = option } else { withAnimation(.spring(duration: 0.5, bounce: 0.25)) { selection = option } }
    }

    private var segmented: some View {
        HStack(spacing: 0) {
            ForEach(items, id: \.option) { item in
                Button { choose(item.option) } label: {
                    Text(item.label).font(.footnote.weight(item.selected ? .semibold : .medium)).lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(item.selected ? Color.chirp.ink : Color.chirp.inkMuted)
                        .padding(.horizontal, ChirpSpacing.s12).frame(maxWidth: .infinity, minHeight: 38)
                        .background {
                            if item.selected {
                                Capsule().fill(Color.chirp.segThumb).matchedGeometryEffect(id: "thumb", in: thumb)
                                    .shadow(color: .black.opacity(0.08), radius: 1, y: 1)
                            }
                        }
                        .contentShape(Capsule())
                }.buttonStyle(.plain).accessibilityAddTraits(item.traits)
            }
        }
        .padding(3).frame(minHeight: 44)
        .background(Color.chirp.inkWash, in: Capsule())
    }

    private var chips: some View {
        FlowLayout(spacing: ChirpSpacing.s8) {
            ForEach(items, id: \.option) { item in
                Button { choose(item.option) } label: {
                    HStack(spacing: ChirpSpacing.s4) {
                        if item.selected { Image(systemName: "checkmark").font(.caption.weight(.bold)).accessibilityHidden(true) }
                        Text(item.label).font(.footnote.weight(.medium))
                    }
                    .foregroundStyle(item.selected ? Color.chirp.onKoi : Color.chirp.body)
                    .padding(.horizontal, ChirpSpacing.s16).frame(minHeight: 44)
                    .background(item.selected ? Color.chirp.koi : Color.chirp.inkWash, in: Capsule())
                }.buttonStyle(.plain).accessibilityAddTraits(item.traits)
            }
        }
    }
}

/// One line while it fits, then wrapped: as Android's FlowRow behaves for the settings chips.
struct FlowLayout<Content: View>: View {
    var spacing: CGFloat
    @ViewBuilder var content: Content
    var body: some View { WrapLayout(spacing: spacing) { content } }
}

/// Children are measured at no more than the proposed width, so a long label wraps inside its chip
/// instead of widening the page (the AX5 overflow, #271 A2-2); the result never exceeds the proposal.
private struct WrapLayout: Layout {
    var spacing: CGFloat
    private func rows(_ subviews: Subviews, width: CGFloat) -> (frames: [CGRect], size: CGSize) {
        var frames: [CGRect] = [], x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(ProposedViewSize(width: width.isFinite ? width : nil, height: nil))
            if x > 0, x + size.width > width { x = 0; y += rowHeight + spacing; rowHeight = 0 }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            x += size.width + spacing; rowHeight = max(rowHeight, size.height); widest = max(widest, x - spacing)
        }
        return (frames, CGSize(width: widest, height: y + rowHeight))
    }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        rows(subviews, width: proposal.width ?? .infinity).size
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let laidOut = rows(subviews, width: bounds.width).frames
        for (view, frame) in zip(subviews, laidOut) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                       proposal: ProposedViewSize(width: frame.width, height: frame.height))
        }
    }
}
