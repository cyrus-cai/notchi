import AppKit
import SwiftUI

// MARK: - Settings Primitives (Notchi Capsule Language + shadcn Structure)

/// Shared sizing tokens for Settings controls, keeping Notchi's native
/// full-capsule (`Capsule`) form factor and borderless glass surfaces while
/// unifying button/badge/input/step structure across panes.
enum SettingsUI {
    /// Standard heights matching shadcn `sm` / `default`.
    static let heightSM: CGFloat = 28
    static let heightMD: CGFloat = 30

    /// Subtle focus border for text inputs — hairline, never a heavy box.
    static let focusBorder = Tokens.ink.opacity(0.20)
}

// MARK: - SettingsButton

/// Unified Settings button wearing Notchi's `Capsule` shape with consistent
/// shadcn semantic variants and sizes.
struct SettingsButton: View {
    enum Variant {
        /// Primary CTA on the glass (`prominentSurface` capsule).
        case primary
        /// Standard recessed action (`recessedSurface` capsule).
        case secondary
        /// Subtle hairline outline capsule (Cancel, Allow, About social).
        case outline
        /// Borderless at rest, faint capsule wash on hover (Test, Change, Retry).
        case ghost
        /// Low-saturation danger capsule (Forget, Delete, Clear all).
        case destructive
        /// Inline text link: clean at rest, underlined on hover.
        case link
    }

    enum Size {
        case sm
        case md
        case icon

        var height: CGFloat {
            switch self {
            case .sm, .icon: return SettingsUI.heightSM
            case .md:        return SettingsUI.heightMD
            }
        }

        var fontSize: CGFloat {
            switch self {
            case .sm, .icon: return Tokens.TypeSize.meta
            case .md:        return Tokens.TypeSize.label
            }
        }

        var horizontalPadding: CGFloat {
            switch self {
            case .sm:   return 11
            case .md:   return 13
            case .icon: return 0
            }
        }
    }

    var title: String
    var variant: Variant = .secondary
    var size: Size = .sm
    var systemImage: String? = nil
    var external: Bool = false
    var loading: Bool = false
    var fullWidth: Bool = false
    var action: () -> Void

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var look = AppearanceStore.shared
    @State private var hovering = false

    private var shape: Capsule { Capsule(style: .continuous) }

    var body: some View {
        if variant == .primary && !fullWidth {
            LiquidGlassButton(
                height: Double(size.height),
                tintColor: look.palette.control,
                borderColor: NSColor.white,
                borderAlpha: 0.24,
                action: action
            ) {
                content
                    .foregroundStyle(Color.white)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, size.horizontalPadding)
                    .frame(width: size == .icon ? size.height : nil, height: size.height)
            }
            .opacity(isEnabled ? 1 : 0.45)
        } else if (variant == .secondary || variant == .outline || variant == .destructive) && !fullWidth {
            let destructiveTint = colorScheme == .dark ? lgHexColor(0x4A1E22) : lgHexColor(0xFCE8E8)
            let destructiveBorder = colorScheme == .dark ? lgHexColor(0xFF4245) : lgHexColor(0xFF383C)
            LiquidGlassButton(
                height: Double(size.height),
                tintColor: variant == .destructive ? destructiveTint : nil,
                borderColor: variant == .destructive ? destructiveBorder : nil,
                borderAlpha: variant == .destructive ? 0.30 : (variant == .outline ? 0.22 : 0.16),
                action: action
            ) {
                content
                    .foregroundStyle(
                        variant == .destructive
                            ? (colorScheme == .dark ? Color(red: 1.0, green: 0.259, blue: 0.271) : Color(red: 1.0, green: 0.220, blue: 0.235))
                            : Tokens.text1
                    )
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, size.horizontalPadding)
                    .frame(width: size == .icon ? size.height : nil, height: size.height)
            }
        } else {
            Button(action: action) {
                content
                    .fixedSize(horizontal: !fullWidth, vertical: false)
                    .padding(.horizontal, variant == .link ? 0 : size.horizontalPadding)
                    .frame(width: size == .icon ? size.height : nil,
                           height: variant == .link ? nil : size.height)
                    .frame(maxWidth: fullWidth ? .infinity : nil)
                    .background(backgroundView)
                    .overlay(borderView)
                    .contentShape(shape)
            }
            .buttonStyle(.plain).exemptsDoubleClickPin()
            .opacity(isEnabled ? 1 : 0.45)
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: Tokens.hoverFade), value: hovering)
        }
    }

    @ViewBuilder
    private var content: some View {
        HStack(spacing: 6) {
            if loading {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.8)
            } else if let systemImage {
                Image(icon: systemImage)
                    .font(.sf(size.fontSize, weight: .regular))
            }
            if !title.isEmpty {
                Text(title)
                    .font(.sf(size.fontSize, weight: .regular))
                    .underline(variant == .link && hovering)
                    .lineLimit(1)
            }
            if external {
                Image(icon: "arrow.up.right")
                    .font(.sf(Tokens.TypeSize.badge, weight: .regular))
                    .opacity(0.75)
            }
        }
        .foregroundStyle(foregroundColor)
    }

    private var foregroundColor: Color {
        switch variant {
        case .primary:
            return Tokens.text1
        case .secondary:
            return hovering ? Tokens.text1 : Tokens.text1.opacity(0.92)
        case .outline:
            return hovering ? Tokens.text1 : Tokens.text2
        case .ghost:
            return hovering ? Tokens.text1 : Tokens.text2
        case .destructive:
            return Tokens.danger.opacity(hovering ? 1.0 : 0.88)
        case .link:
            return hovering ? Tokens.text1 : Tokens.text3
        }
    }

    @ViewBuilder
    private var backgroundView: some View {
        switch variant {
        case .primary:
            shape.fill(hovering && isEnabled ? Tokens.prominentFillLit : Tokens.prominentFill)
        case .secondary:
            shape.fill(hovering && isEnabled ? Tokens.recessFillLit : Tokens.recessFill)
        case .outline:
            shape.fill(hovering && isEnabled ? Tokens.ink.opacity(0.06) : Color.clear)
        case .ghost:
            shape.fill(hovering && isEnabled ? Tokens.ink.opacity(0.08) : Color.clear)
        case .destructive:
            shape.fill(Tokens.danger.opacity(hovering && isEnabled ? 0.16 : 0.10))
        case .link:
            Color.clear
        }
    }

    @ViewBuilder
    private var borderView: some View {
        switch variant {
        case .primary:
            shape.strokeBorder(hovering && isEnabled ? Tokens.prominentRimLit : Tokens.prominentRim, lineWidth: 0.5)
        case .secondary:
            shape.strokeBorder(hovering && isEnabled ? Tokens.recessRimLit : Tokens.recessRim, lineWidth: 0.5)
        case .outline:
            shape.strokeBorder(hovering && isEnabled ? Tokens.ink.opacity(0.24) : Tokens.ink.opacity(0.14), lineWidth: 0.5)
        case .destructive:
            shape.strokeBorder(Tokens.danger.opacity(hovering && isEnabled ? 0.34 : 0.22), lineWidth: 0.5)
        case .ghost, .link:
            EmptyView()
        }
    }
}

// MARK: - SettingsBadge

/// Unified non-interactive capsule badge for Settings metadata and status.
struct SettingsBadge: View {
    enum Variant {
        case `default`
        case secondary
        case outline
        case destructive
        case accent
        case sale
    }

    var text: String
    var variant: Variant = .secondary
    var height: CGFloat = 20
    @ObservedObject private var look = AppearanceStore.shared

    private var shape: Capsule { Capsule(style: .continuous) }

    var body: some View {
        Text(text)
            .font(.sf(Tokens.TypeSize.caption, weight: .regular))
            .tracking(0.2)
            .foregroundStyle(foregroundColor)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, height > 20 ? 11 : 7)
            .frame(height: height)
            .background(fillColor, in: shape)
            .overlay(borderView)
    }

    private var foregroundColor: Color {
        switch variant {
        case .default:     return Tokens.text1
        case .secondary:   return Tokens.text2
        case .outline:     return Tokens.text2
        case .destructive: return Tokens.danger.opacity(0.92)
        case .accent:      return Tokens.accent
        case .sale:        return Tokens.sale
        }
    }

    private var fillColor: Color {
        switch variant {
        case .default:     return Tokens.prominentFill
        case .secondary:   return Tokens.lightWhite(dark: 0.07, light: 0.80)
        case .outline:     return Color.clear
        case .destructive: return Tokens.danger.opacity(0.10)
        case .accent:      return Tokens.accent.opacity(0.16)
        case .sale:        return Tokens.sale.opacity(0.12)
        }
    }

    @ViewBuilder
    private var borderView: some View {
        switch variant {
        case .outline:
            shape.strokeBorder(Tokens.ink.opacity(0.16), lineWidth: 0.5)
        case .destructive:
            shape.strokeBorder(Tokens.danger.opacity(0.22), lineWidth: 0.5)
        case .sale:
            shape.strokeBorder(Tokens.sale.opacity(0.26), lineWidth: 0.5)
        case .default, .secondary, .accent:
            EmptyView()
        }
    }
}

// MARK: - SettingsInputBox & SettingsTextField

/// Clean recessed text field surface with a crisp focus border (no outer halo).
/// Single-line fields wear the same continuous capsule curvature as Settings
/// buttons and the search field; multi-line fields use `Tokens.Radius.menu`
/// (18pt) so they nest naturally inside `SettingsMetrics.cardRadius` (32pt) cards.
struct SettingsInputBox: ViewModifier {
    var focused: Bool
    var invalid: Bool = false
    var height: CGFloat? = 34
    var multiline: Bool = false
    var multilineRadius: CGFloat = Tokens.Radius.menu

    private var shape: RoundedRectangle {
        let radius: CGFloat = multiline ? multilineRadius : (height ?? 34) / 2
        return RoundedRectangle(cornerRadius: radius, style: .continuous)
    }

    func body(content: Content) -> some View {
        if !multiline {
            let h = Double(height ?? 34)
            content
                .padding(.horizontal, 14)
                .frame(minHeight: height)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                .background {
                    LiquidGlassFieldChrome(
                        hasText: false,
                        isFocused: focused,
                        invalid: invalid,
                        height: h,
                        onClear: {}
                    )
                    .allowsHitTesting(false)
                }
                .contentShape(shape)
        } else {
            let borderColor: Color = invalid
                ? Tokens.danger.opacity(focused ? 0.70 : 0.45)
                : (focused ? SettingsUI.focusBorder : Tokens.ink.opacity(0.10))

            content
                .padding(.horizontal, 14)
                .frame(minHeight: height)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                .background(shape.fill(Tokens.ink.opacity(focused ? 0.08 : 0.045)))
                .clipShape(shape)
                .contentShape(shape)
                .overlay(shape.strokeBorder(borderColor, lineWidth: 0.5))
                .animation(.easeOut(duration: 0.14), value: focused)
        }
    }
}

extension View {
    func settingsInputBox(focused: Bool, invalid: Bool = false, height: CGFloat? = 34, multiline: Bool = false,
                          multilineRadius: CGFloat = Tokens.Radius.menu) -> some View {
        modifier(SettingsInputBox(focused: focused, invalid: invalid, height: height, multiline: multiline,
                                  multilineRadius: multilineRadius))
    }
}

/// Self-focus-tracking single-line or multi-line input field with unified placeholder & focus rim.
struct SettingsTextField: View {
    var placeholder: String
    @Binding var text: String
    var secure: Bool = false
    var monospaced: Bool = false
    var lines: ClosedRange<Int>? = nil
    var disabled: Bool = false
    var invalid: Bool = false
    var onSubmit: (() -> Void)? = nil
    var onChange: ((String) -> Void)? = nil
    /// Single-line only: false hides the clear button beside the field.
    var clearable: Bool = true
    /// Multi-line only: the box's corner radius.
    var multilineRadius: CGFloat = Tokens.Radius.menu

    @FocusState private var isFocused: Bool
    @State private var multilineFocused = false

    private var effectiveFocused: Bool {
        lines == nil ? isFocused : multilineFocused
    }

    var body: some View {
        if lines == nil {
            ZStack(alignment: .leading) {
                LiquidGlassFieldChrome(
                    hasText: clearable && !text.isEmpty && !disabled,
                    isFocused: effectiveFocused,
                    invalid: invalid,
                    height: 34,
                    onClear: {
                        text = ""
                        onChange?("")
                    }
                )
                HStack(spacing: 0) {
                    ZStack(alignment: .leading) {
                        if text.isEmpty {
                            Text(placeholder)
                                .font(fieldFont)
                                .foregroundStyle(Tokens.placeholder)
                                .lineLimit(1)
                                .allowsHitTesting(false)
                        }
                        Group {
                            if secure {
                                SecureField("", text: $text)
                            } else {
                                TextField("", text: $text)
                            }
                        }
                        .textFieldStyle(.plain)
                        .font(fieldFont)
                        .foregroundStyle(Tokens.text1)
                        .disabled(disabled)
                        .focused($isFocused)
                        .onSubmit { onSubmit?() }
                        .onChange(of: text) { _, newValue in onChange?(newValue) }
                    }
                    .padding(.leading, 14)
                    .padding(.trailing, (clearable && !text.isEmpty && !disabled) ? 56 : 14)
                }
            }
            .frame(height: 34)
            .opacity(disabled ? 0.5 : 1)
        } else {
            ZStack(alignment: lines == nil ? .leading : .topLeading) {
                if text.isEmpty {
                    Text(placeholder)
                        .font(fieldFont)
                        .foregroundStyle(Tokens.placeholder)
                        .lineLimit(1)
                        .allowsHitTesting(false)
                        .padding(.vertical, lines == nil ? 0 : 10)
                }
                if let lines {
                    let displayLines = lines.upperBound <= 3 ? lines.upperBound : min(lines.upperBound, 6)
                    let editorHeight = CGFloat(displayLines) * 18 + 20
                    SettingsMultilineTextView(
                        text: $text,
                        isFocused: $multilineFocused,
                        font: nsFieldFont,
                        disabled: disabled,
                        onChange: onChange
                    )
                    .frame(height: editorHeight)
                } else {
                    Group {
                        if secure {
                            SecureField("", text: $text)
                        } else {
                            TextField("", text: $text)
                        }
                    }
                    .textFieldStyle(.plain)
                    .font(fieldFont)
                    .foregroundStyle(Tokens.text1)
                    .disabled(disabled)
                    .focused($isFocused)
                    .onSubmit { onSubmit?() }
                    .onChange(of: text) { _, newValue in onChange?(newValue) }
                }
            }
            .settingsInputBox(
                focused: effectiveFocused,
                invalid: invalid,
                height: lines == nil ? 34 : nil,
                multiline: lines != nil,
                multilineRadius: multilineRadius
            )
            .opacity(disabled ? 0.5 : 1)
        }
    }

    private var fieldFont: Font {
        monospaced
            ? .system(size: Tokens.TypeSize.label, design: .monospaced)
            : .sf(Tokens.TypeSize.form)
    }

    private var nsFieldFont: NSFont {
        monospaced
            ? .monospacedSystemFont(ofSize: Tokens.TypeSize.label, weight: .regular)
            : .systemFont(ofSize: Tokens.TypeSize.form, weight: .regular)
    }
}

/// Scrollable AppKit `NSTextView` backing multi-line `SettingsTextField`.
/// Keeps long pasted text strictly inside its scroll view bounds so it can
/// scroll cleanly and never overflows to intercept clicks on sibling controls.
private struct SettingsMultilineTextView: NSViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool
    var font: NSFont
    var disabled: Bool
    var onChange: ((String) -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay

        let textView = NSTextView()
        textView.delegate = context.coordinator
        textView.drawsBackground = false
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.textContainerInset = NSSize(width: 0, height: 10)
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(
            width: 0,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.minSize = NSSize(width: 0, height: 0)
        textView.font = font
        textView.textColor = NSColor(Tokens.text1)
        textView.insertionPointColor = NSColor(Tokens.text1)
        textView.isEditable = !disabled
        textView.isSelectable = !disabled
        textView.string = text

        scroll.documentView = textView
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scroll.documentView as? NSTextView else { return }
        if textView.string != text && !textView.hasMarkedText() {
            textView.string = text
        }
        if textView.font != font {
            textView.font = font
        }
        textView.textColor = NSColor(Tokens.text1)
        textView.insertionPointColor = NSColor(Tokens.text1)
        textView.isEditable = !disabled
        textView.isSelectable = !disabled
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: SettingsMultilineTextView

        init(_ parent: SettingsMultilineTextView) {
            self.parent = parent
        }

        func textDidBeginEditing(_ notification: Notification) {
            DispatchQueue.main.async {
                self.parent.isFocused = true
            }
        }

        func textDidEndEditing(_ notification: Notification) {
            DispatchQueue.main.async {
                self.parent.isFocused = false
            }
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            let value = textView.string
            if parent.text != value {
                parent.text = value
                parent.onChange?(value)
            }
        }
    }
}

// MARK: - SettingsCollapsible (Borderless Full-Width Disclosure)

/// Borderless full-width disclosure row with a quiet hover wash, trailing summary,
/// and rotating chevron — no heavy card box painted around the section.
struct SettingsCollapsible<Content: View>: View {
    var title: String
    var summary: String? = nil
    @Binding var isOpen: Bool
    var onToggle: (() -> Void)? = nil
    @ViewBuilder var content: () -> Content

    @State private var hovering = false
    @Environment(\.settingsWindowPaneHeight) private var windowPane

    var body: some View {
        LiquidGlassAccordion(variant: .pills, borderless: true, isOpen: $isOpen, onToggle: onToggle) {
            // In the window the chevron follows the title, so the title starts
            // where every other row's label does.
            HStack(spacing: 8) {
                if windowPane == nil { chevron }
                // In the window, the same text as every other row's label.
                Text(title)
                    .font(windowPane != nil ? .sf(Tokens.TypeSize.form)
                                            : .sf(Tokens.TypeSize.label, weight: .medium))
                    .foregroundStyle(Tokens.text1)
                    .lineLimit(1)
                if windowPane != nil { chevron }
                Spacer(minLength: 8)
                if let summary, !summary.isEmpty {
                    Text(summary)
                        .font(.sf(Tokens.TypeSize.meta, weight: .regular))
                        .foregroundStyle(Tokens.text3)
                        .lineLimit(1)
                }
            }
            .frame(minHeight: windowPane != nil ? SettingsMetrics.window.rowMinHeight : nil)
            .onHover { hovering = $0 }
        } content: {
            VStack(alignment: .leading, spacing: 12) {
                content()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var chevron: some View {
        Image(icon: "chevron.right")
            .font(.sf(11, weight: .semibold))
            .foregroundStyle(hovering || isOpen ? Tokens.text1 : Tokens.text3)
            .rotationEffect(.degrees(isOpen ? 90 : 0))
    }
}

// MARK: - SettingsPlanSteps (Borderless Trace / Plan)

/// Borderless collapsible step list modelled on shadcn/ui AI Elements `Trace` / `Plan`:
/// a quiet trigger line summarizing progress (`X / Y`) over an indented status-tracked
/// step list, with no extra card box painted behind it.
struct SettingsPlanSteps<Content: View>: View {
    var title: String
    var completedCount: Int
    var totalCount: Int
    @State private var expanded: Bool = true
    @ViewBuilder var content: () -> Content

    @State private var hoveringHeader = false

    var body: some View {
        LiquidGlassAccordion(variant: .pills, isOpen: $expanded) {
            HStack(spacing: 8) {
                Image(icon: "chevron.right")
                    .font(.sf(11, weight: .semibold))
                    .foregroundStyle(hoveringHeader || expanded ? Tokens.text1 : Tokens.text3)
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                Text(title)
                    .font(.sf(Tokens.TypeSize.label, weight: .medium))
                    .foregroundStyle(Tokens.text1)
                    .lineLimit(1)
                Text("\(completedCount) / \(totalCount)")
                    .font(.sf(Tokens.TypeSize.caption, weight: .regular).monospacedDigit())
                    .foregroundStyle(Tokens.text3)
                Spacer(minLength: 8)
            }
        } content: {
            VStack(alignment: .leading, spacing: 10) {
                content()
            }
            .padding(.leading, 2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

enum SettingsPlanStepStatus {
    case done, running, pending
}

/// One step inside `SettingsPlanSteps`, with `done` / `running` / `pending` status indicator.
struct SettingsPlanStep<Action: View, Detail: View>: View {
    var title: String
    var status: SettingsPlanStepStatus
    var isLast: Bool = false
    @ViewBuilder var action: () -> Action
    @ViewBuilder var detail: () -> Detail

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(spacing: 3) {
                statusGlyph
                    .frame(width: 16, height: 22)
                if !isLast {
                    Rectangle()
                        .fill(status == .done ? Tokens.ink.opacity(0.22) : Tokens.ink.opacity(0.09))
                        .frame(width: 1)
                        .frame(maxHeight: .infinity)
                }
            }
            .frame(width: 16)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(title)
                        .font(.sf(Tokens.TypeSize.label, weight: .regular))
                        .foregroundStyle(titleColor)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    if status == .running {
                        action()
                    }
                }
                .frame(minHeight: 22)

                detail()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private var statusGlyph: some View {
        switch status {
        case .done:
            Image(icon: "checkmark.circle.fill")
                .font(.sf(13, weight: .regular))
                .foregroundStyle(Tokens.text2)
        case .running:
            ZStack {
                Circle()
                    .strokeBorder(Tokens.text1.opacity(0.85), lineWidth: 1.5)
                    .frame(width: 13, height: 13)
                Circle()
                    .fill(Tokens.text1)
                    .frame(width: 5, height: 5)
            }
        case .pending:
            Circle()
                .strokeBorder(Tokens.text4.opacity(0.65), lineWidth: 1.2)
                .frame(width: 12, height: 12)
        }
    }

    private var titleColor: Color {
        switch status {
        case .done:    return Tokens.text3
        case .running: return Tokens.text1
        case .pending: return Tokens.text4
        }
    }
}

extension SettingsPlanStep where Detail == EmptyView {
    init(title: String, status: SettingsPlanStepStatus, isLast: Bool = false, @ViewBuilder action: @escaping () -> Action) {
        self.title = title
        self.status = status
        self.isLast = isLast
        self.action = action
        self.detail = { EmptyView() }
    }
}

// MARK: - SettingsTabs (Capsule Track + Sliding Capsule Pill)

/// Segmented capsule tabs with a shared subtle track and sliding active capsule.
struct SettingsTabs<Item: Hashable>: View {
    let items: [Item]
    let selection: Item
    let title: (Item) -> String
    let onSelect: (Item) -> Void
    /// Off for a short fixed set beside a heading: the tabs take their own
    /// width instead of a horizontal scroll view's.
    var scrolls: Bool = true
    var weight: Font.Weight = .medium
    /// Optional compact secondary label (such as a `connected/total` count)
    /// rendered beside the tab title.
    var badge: (Item) -> String? = { _ in nil }

    private static var bleed: CGFloat { 8 }

    var body: some View {
        let contentTrack = LiquidGlassTabs(
            items: items,
            selection: selection,
            title: title,
            badge: badge,
            onSelect: onSelect,
            weight: weight
        )
        if scrolls {
            // The scroll view clips at its bounds, which cut the track's
            // rounded ends and glass edge. It reaches `bleed` past the column
            // on each side and the track is inset by the same amount, so the
            // track stays aligned with the rows and draws whole.
            NotchScrollView(.horizontal) {
                contentTrack
                    .fixedSize()
                    .padding(.horizontal, Self.bleed)
                    .padding(.vertical, Self.bleed)
            }
            .padding(.horizontal, -Self.bleed)
            .padding(.vertical, -Self.bleed)
        } else {
            // Its own width, always: beside a label that takes the row's
            // spare room, a squeezed track drops its titles.
            contentTrack
                .fixedSize()
        }
    }
}

// MARK: - SettingsChoiceChip (Capsule Radio vs Checkbox)

/// Capsule choice chip that distinguishes single-select (radio) from multi-select (checkbox).
struct SettingsChoiceChip: View {
    enum Mode { case radio, checkbox }

    var title: String
    var active: Bool
    var mode: Mode
    var action: () -> Void

    @State private var hovering = false

    var body: some View {
        let chipLabel = HStack(spacing: 6) {
            indicator
            Text(title)
                .font(.sf(Tokens.TypeSize.meta, weight: .regular))
                .foregroundStyle(active ? Tokens.text1 : (hovering ? Tokens.text1 : Tokens.text2))
                .lineLimit(1)
        }
        .padding(.horizontal, 11)
        .frame(height: SettingsUI.heightSM)

        LiquidGlassButton(
            height: Double(SettingsUI.heightSM),
            borderAlpha: active ? 0.30 : (hovering ? 0.22 : 0.14),
            action: {
                NotchPanel.exemptNextDoubleClick()
                action()
            }
        ) {
            chipLabel
        }
        .onHover { hovering = $0 }
    }

    @ViewBuilder
    private var indicator: some View {
        switch mode {
        case .radio:
            LiquidGlassCheckbox(
                isOn: Binding(get: { active }, set: { _ in action() }),
                boxSize: 15,
                shape: .circle
            )
            .allowsHitTesting(false)
        case .checkbox:
            LiquidGlassCheckbox(
                isOn: Binding(get: { active }, set: { _ in action() }),
                boxSize: 15,
                shape: .rounded
            )
            .allowsHitTesting(false)
        }
    }
}

// MARK: - SettingsAlertDialog

/// Left-aligned confirmation dialog content with Title + Description and
/// bottom-right Cancel (outline capsule) + Confirm (destructive/primary capsule).
struct SettingsAlertDialog<Extra: View>: View {
    var title: String
    var description: String? = nil
    var confirmTitle: String
    var cancelTitle: String
    var destructive: Bool = true
    var caution: Bool = false
    var onCancel: () -> Void
    var onConfirm: () -> Void
    @ViewBuilder var extra: () -> Extra

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.sf(Tokens.TypeSize.reading, weight: .medium))
                    .foregroundStyle(Tokens.text1)
                    .fixedSize(horizontal: false, vertical: true)
                if let description, !description.isEmpty {
                    Text(description)
                        .font(.sf(Tokens.TypeSize.label, weight: .regular))
                        .foregroundStyle(Tokens.text3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            extra()
            if destructive {
                VStack(spacing: 8) {
                    LiquidGlassSlideToConfirm(
                        title: confirmTitle,
                        fillColor: lgHexColor(0xE5484D),
                        height: 48,
                        onConfirm: onConfirm
                    )
                    HStack {
                        Spacer(minLength: 0)
                        SettingsButton(title: cancelTitle, variant: .outline, size: .md, action: onCancel)
                    }
                }
                .padding(.top, 4)
            } else {
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    SettingsButton(title: cancelTitle, variant: .outline, size: .md, action: onCancel)
                    SettingsButton(title: confirmTitle,
                                   variant: (destructive || caution) ? .destructive : .primary,
                                   size: .md,
                                   action: onConfirm)
                }
                .padding(.top, 4)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 18)
        .frame(maxWidth: 320, alignment: .leading)
    }
}

extension SettingsAlertDialog where Extra == EmptyView {
    init(
        title: String,
        description: String? = nil,
        confirmTitle: String,
        cancelTitle: String,
        destructive: Bool = true,
        onCancel: @escaping () -> Void,
        onConfirm: @escaping () -> Void
    ) {
        self.title = title
        self.description = description
        self.confirmTitle = confirmTitle
        self.cancelTitle = cancelTitle
        self.destructive = destructive
        self.onCancel = onCancel
        self.onConfirm = onConfirm
        self.extra = { EmptyView() }
    }
}
