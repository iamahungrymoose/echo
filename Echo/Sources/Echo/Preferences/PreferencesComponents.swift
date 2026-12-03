import SwiftUI
import AppKit

//MARK: - Custom Theme Controls & Styles

///Custom slider with an explicit EchoTheme.green thumb ("slider button") and track,
///replacing the system NSSlider white thumb that caused white-on-white contrast issues.
public struct EchoSlider: View {
    @Binding var value: Double
    var range: ClosedRange<Double> = 10...600
    var step: Double = 5
    var warningThreshold: Double? = nil
    var warningColor: Color = EchoTheme.errorRed
    var accessibilityLabel: String = "Value"
    
    public init(
        value: Binding<Double>,
        range: ClosedRange<Double> = 10...600,
        step: Double = 5,
        warningThreshold: Double? = nil,
        warningColor: Color = EchoTheme.errorRed,
        accessibilityLabel: String = "Value"
    ) {
        self._value = value
        self.range = range
        self.step = step
        self.warningThreshold = warningThreshold
        self.warningColor = warningColor
        self.accessibilityLabel = accessibilityLabel
    }
    
    public var body: some View {
        GeometryReader { geometry in
            let totalWidth = geometry.size.width
            let knobDiameter: CGFloat = 16
            let availableWidth = max(totalWidth - knobDiameter, 1)
            let progress = max(0, min(1, (value - range.lowerBound) / (range.upperBound - range.lowerBound)))
            let knobX = progress * availableWidth
            let isWarning = warningThreshold != nil && value > warningThreshold!
            let activeColor = isWarning ? warningColor : EchoTheme.green
            
            ZStack(alignment: .leading) {
 //Background Track
                Capsule()
                    .fill(Color(red: 0x40/255.0, green: 0x42/255.0, blue: 0x41/255.0).opacity(0.15))
                    .frame(height: 5)
                
 //Active Track
                Capsule()
                    .fill(activeColor)
                    .frame(width: knobX + knobDiameter / 2, height: 5)
                
 //Knob ("Slider Button")
                Circle()
                    .fill(activeColor)
                    .frame(width: knobDiameter, height: knobDiameter)
                    .overlay(
                        Circle()
                            .stroke(Color.white, lineWidth: 2)
                    )
                    .shadow(color: Color.black.opacity(0.18), radius: 2, x: 0, y: 1)
                    .offset(x: knobX)
            }
            .frame(height: geometry.size.height)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        let clampedX = max(0, min(gesture.location.x - knobDiameter / 2, availableWidth))
                        let ratio = clampedX / availableWidth
                        let rawValue = range.lowerBound + ratio * (range.upperBound - range.lowerBound)
                        let stepped = (round((rawValue - range.lowerBound) / step) * step) + range.lowerBound
                        value = min(max(stepped, range.lowerBound), range.upperBound)
                    }
            )
        }
        .frame(height: 20)
 //the drag-only gesture above has no keyboard or
 //VoiceOver path at all - replacing the system Slider (which gets adjustable
 //slider semantics for free) with a custom View silently dropped both. This
 //restores the accessible-slider contract SwiftUI's own Slider provides:
 //VoiceOver announces the label + current value and Up/Down arrow keys (via
 //the adjustable action, when focused with VoiceOver) step by `step`, clamped
 //to `range` - same behavior as before, just re-implemented since the drawing
 //is now hand-rolled.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(Text("\(Int(value)) seconds"))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment:
                value = min(value + step, range.upperBound)
            case .decrement:
                value = max(value - step, range.lowerBound)
            @unknown default:
                break
            }
        }
    }
}

//cleanup: EchoGreenButtonStyle/EchoRedButtonStyle/
//EchoSlateButtonStyle were three ~44-line ButtonStyle structs, identical except
//for fill/pressed-fill/foreground/shadow colors. Collapsed into one struct
//parameterized by color, with static factories preserving the original call-site
//spelling everywhere it's used (`.green(size:)` etc. instead of three types).
///Colored pill button style shared by Echo's primary/destructive/secondary
///actions - only the colors differ between variants (see the static factories
///below).
public struct EchoActionButtonStyle: ButtonStyle {
    var fill: Color
    var pressedFill: Color
    var foreground: Color
    var shadowColor: Color
    var shadowOpacityIdle: Double
    var shadowOpacityPressed: Double
    var size: ControlSize = .regular
    
    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: fontSize, weight: .semibold))
            .foregroundColor(foreground)
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(configuration.isPressed ? pressedFill : fill)
            )
            .shadow(color: shadowColor.opacity(configuration.isPressed ? shadowOpacityPressed : shadowOpacityIdle), radius: 1.5, x: 0, y: 1)
            .contentShape(Rectangle())
    }
    
    private var fontSize: CGFloat {
        switch size {
        case .mini: return 10.5
        case .small: return 11.5
        default: return 12.5
        }
    }
    
    private var horizontalPadding: CGFloat {
        switch size {
        case .mini: return 8
        case .small: return 10
        default: return 14
        }
    }
    
    private var verticalPadding: CGFloat {
        switch size {
        case .mini: return 3.5
        case .small: return 5
        default: return 6.5
        }
    }
    
 ///High-contrast green for primary actions against EchoTheme.white card backgrounds.
    public static func green(size: ControlSize = .regular) -> EchoActionButtonStyle {
        EchoActionButtonStyle(fill: EchoTheme.green, pressedFill: EchoTheme.green.opacity(0.82), foreground: .white, shadowColor: EchoTheme.green, shadowOpacityIdle: 0.22, shadowOpacityPressed: 0.08, size: size)
    }
    
 ///High-contrast red for destructive/cancel actions.
    public static func red(size: ControlSize = .regular) -> EchoActionButtonStyle {
        EchoActionButtonStyle(fill: EchoTheme.errorRed, pressedFill: EchoTheme.errorRed.opacity(0.82), foreground: .white, shadowColor: EchoTheme.errorRed, shadowOpacityIdle: 0.22, shadowOpacityPressed: 0.08, size: size)
    }
    
 ///Slate for unselected options / secondary actions matching Echo's slate theme.
    public static func slate(size: ControlSize = .regular) -> EchoActionButtonStyle {
        EchoActionButtonStyle(fill: EchoTheme.slate, pressedFill: EchoTheme.slateRaised, foreground: EchoTheme.onSlate, shadowColor: .black, shadowOpacityIdle: 0.15, shadowOpacityPressed: 0.05, size: size)
    }

 ///High-contrast Bloosh blue for Meeting Mode actions.
    public static func blue(size: ControlSize = .regular) -> EchoActionButtonStyle {
        EchoActionButtonStyle(fill: EchoTheme.blue, pressedFill: EchoTheme.blue.opacity(0.82), foreground: .white, shadowColor: EchoTheme.blue, shadowOpacityIdle: 0.22, shadowOpacityPressed: 0.08, size: size)
    }

 ///Neutral grey for unselected toggle / format options on white cards.
    public static func grey(size: ControlSize = .regular) -> EchoActionButtonStyle {
        EchoActionButtonStyle(
            fill: Color(red: 0x40/255.0, green: 0x42/255.0, blue: 0x41/255.0).opacity(0.10),
            pressedFill: Color(red: 0x40/255.0, green: 0x42/255.0, blue: 0x41/255.0).opacity(0.18),
            foreground: EchoTheme.onWhiteSecondary,
            shadowColor: .clear,
            shadowOpacityIdle: 0,
            shadowOpacityPressed: 0,
            size: size
        )
    }
}

///Two-tone switch toggle with explicit Green for ON, Red for OFF, and white sliding knob.
public struct EchoSwitch: View {
    @Binding var isOn: Bool
    var accessibilityLabel: String = "Setting"
    
    public init(isOn: Binding<Bool>, accessibilityLabel: String = "Setting") {
        self._isOn = isOn
        self.accessibilityLabel = accessibilityLabel
    }
    
    public var body: some View {
        Button(action: {
            withAnimation(.spring(response: 0.22, dampingFraction: 0.7)) {
                isOn.toggle()
            }
        }) {
            ZStack(alignment: isOn ? .trailing : .leading) {
                RoundedRectangle(cornerRadius: 11)
                    .fill(isOn ? EchoTheme.green : EchoTheme.errorRed)
                    .frame(width: 38, height: 22)
                
                Circle()
                    .fill(Color.white)
                    .frame(width: 18, height: 18)
                    .padding(2)
                    .shadow(color: Color.black.opacity(0.25), radius: 1.5, x: 0, y: 1)
            }
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityAddTraits(.isButton)
        .accessibilityValue(isOn ? "On" : "Off")
    }
}

///Model representing an individual dropdown menu item with optional status icon,
///section header capability, and separator support.
public struct EchoDropdownOption: Equatable {
    public let title: String
    public let systemImageName: String?
    public let isTrailingImage: Bool
    public let isHeader: Bool
    public let isSeparator: Bool
    public let optionIndex: Int?
    
    public init(
        title: String,
        systemImageName: String? = nil,
        isTrailingImage: Bool = false,
        isHeader: Bool = false,
        isSeparator: Bool = false,
        optionIndex: Int? = nil
    ) {
        self.title = title
        self.systemImageName = systemImageName
        self.isTrailingImage = isTrailingImage
        self.isHeader = isHeader
        self.isSeparator = isSeparator
        self.optionIndex = optionIndex
    }

    public static func header(_ title: String) -> EchoDropdownOption {
        EchoDropdownOption(title: title, isHeader: true)
    }

    public static func separator() -> EchoDropdownOption {
        EchoDropdownOption(title: "", isSeparator: true)
    }

    public static func item(
        title: String,
        systemImageName: String? = nil,
        isTrailingImage: Bool = false,
        index: Int
    ) -> EchoDropdownOption {
        EchoDropdownOption(
            title: title,
            systemImageName: systemImageName,
            isTrailingImage: isTrailingImage,
            optionIndex: index
        )
    }
}

///Dropdown picker wrapping AppKit's native NSPopUpButton to ensure system dropdown arrows
///(stepper / chevron) and native menu behavior are rendered reliably on macOS across all appearances.
public struct EchoDropdownPicker: NSViewRepresentable {
    public let items: [EchoDropdownOption]
    public let selectedIndex: Int
    public let onChange: (Int) -> Void

    public init(items: [EchoDropdownOption], selectedIndex: Int, onChange: @escaping (Int) -> Void) {
        self.items = items
        self.selectedIndex = selectedIndex
        self.onChange = onChange
    }

    public init(options: [String], selectedIndex: Int, onChange: @escaping (Int) -> Void) {
        self.items = options.enumerated().map { idx, str in
            EchoDropdownOption.item(title: str, index: idx)
        }
        self.selectedIndex = selectedIndex
        self.onChange = onChange
    }

    private func configureAppearance(_ button: NSPopUpButton) {
        button.autoresizingMask = [.width, .height]
        button.lineBreakMode = .byTruncatingTail
        if let cell = button.cell as? NSPopUpButtonCell {
            cell.lineBreakMode = .byTruncatingTail
            cell.truncatesLastVisibleLine = true
            cell.usesSingleLineMode = true
        }
        button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        button.setContentHuggingPriority(.defaultLow, for: .horizontal)
    }

    public func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: false)
        button.target = context.coordinator
        button.action = #selector(Coordinator.selectionChanged(_:))
        button.font = .systemFont(ofSize: 11.5, weight: .medium)
        button.bezelStyle = .rounded
        button.appearance = NSAppearance(named: .aqua)
        configureAppearance(button)
        populateItems(on: button)
        applySelection(on: button)
        return button
    }

    public func updateNSView(_ nsView: NSPopUpButton, context: Context) {
        nsView.target = context.coordinator
        nsView.action = #selector(Coordinator.selectionChanged(_:))
        configureAppearance(nsView)
        let currentTitles = nsView.itemArray.map(\.title)
        let expectedTitles = items.map(\.title)
        if currentTitles != expectedTitles {
            populateItems(on: nsView)
        } else {
            for (idx, item) in items.enumerated() {
                if idx < nsView.numberOfItems, let menuItem = nsView.item(at: idx) {
                    configureMenuItemIcons(menuItem, for: item)
                }
            }
        }
        applySelection(on: nsView)
        nsView.appearance = NSAppearance(named: .aqua)
    }

    public func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSPopUpButton, context: Context) -> CGSize? {
        let width = proposal.width ?? 240
        let height = proposal.height ?? 24
        return CGSize(width: width, height: max(height, 24))
    }

    private func populateItems(on button: NSPopUpButton) {
        button.removeAllItems()
        for (idx, item) in items.enumerated() {
            if item.isHeader {
                let headerItem = NSMenuItem.sectionHeader(title: item.title)
                button.menu?.addItem(headerItem)
            } else if item.isSeparator {
                button.menu?.addItem(NSMenuItem.separator())
            } else {
                let menuItem = NSMenuItem(title: item.title, action: nil, keyEquivalent: "")
                configureMenuItemIcons(menuItem, for: item)
                menuItem.representedObject = item.optionIndex ?? idx
                button.menu?.addItem(menuItem)
            }
        }
    }

    private func configureMenuItemIcons(_ menuItem: NSMenuItem, for item: EchoDropdownOption) {
        guard let imageName = item.systemImageName else {
            menuItem.image = nil
            menuItem.attributedTitle = nil
            return
        }
        
        if item.isTrailingImage {
            menuItem.image = nil
            let attrTitle = NSMutableAttributedString(string: item.title, attributes: [
                .font: NSFont.systemFont(ofSize: 11.5, weight: .medium)
            ])
            let attachment = NSTextAttachment()
            let config = NSImage.SymbolConfiguration(pointSize: 10, weight: .regular)
            if let sym = NSImage(systemSymbolName: imageName, accessibilityDescription: "Download Required")?.withSymbolConfiguration(config) {
                attachment.image = sym
                attachment.bounds = CGRect(x: 0, y: -1.0, width: 11, height: 11)
                attrTitle.append(NSAttributedString(string: "  "))
                attrTitle.append(NSAttributedString(attachment: attachment))
                menuItem.attributedTitle = attrTitle
            }
        } else {
            menuItem.attributedTitle = nil
            let img = NSImage(systemSymbolName: imageName, accessibilityDescription: nil)
            if menuItem.image != img {
                menuItem.image = img
            }
        }
    }

    private func applySelection(on button: NSPopUpButton) {
        if let currentSelected = button.selectedItem,
           let mapped = currentSelected.representedObject as? Int,
           mapped == selectedIndex {
            return
        }
        if let targetItem = button.itemArray.first(where: { ($0.representedObject as? Int) == selectedIndex }) {
            button.select(targetItem)
        } else if selectedIndex >= 0 && selectedIndex < button.numberOfItems {
            button.selectItem(at: selectedIndex)
        }
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    public class Coordinator: NSObject {
        var parent: EchoDropdownPicker
        init(_ parent: EchoDropdownPicker) { self.parent = parent }

        @objc func selectionChanged(_ sender: NSPopUpButton) {
            if let selectedItem = sender.selectedItem,
               let mappedIndex = selectedItem.representedObject as? Int {
                parent.onChange(mappedIndex)
            } else {
                parent.onChange(sender.indexOfSelectedItem)
            }
        }
    }
}

///Configures the enclosing NSScrollView's appearance to.aqua and scrollerKnobStyle to.dark,
///ensuring the scrollbar thumb renders in crisp EchoTheme.slate (#404241) rather than
///inheriting the dark window appearance and rendering white-on-white against the light content pane.
public struct ThemedScrollViewScroller: NSViewRepresentable {
    public init() {}

    public func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { [weak view] in
            guard let scrollView = view?.enclosingScrollView else { return }
            scrollView.appearance = NSAppearance(named: .aqua)
            scrollView.scrollerKnobStyle = .dark
        }
        return view
    }
    
    public func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { [weak nsView] in
            guard let scrollView = nsView?.enclosingScrollView else { return }
            scrollView.appearance = NSAppearance(named: .aqua)
            scrollView.scrollerKnobStyle = .dark
        }
    }
}

//MARK: - Reusable Layout & Row Helpers

public func preferenceSectionHeader(_ title: String) -> some View {
    Text(title.uppercased())
        .font(.system(size: 10, weight: .bold))
        .foregroundColor(EchoTheme.onWhiteTertiary)
        .padding(.leading, 2)
}

public func preferenceCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
    VStack(alignment: .leading, spacing: 0) {
        content()
    }
    .background(EchoTheme.white)
    .cornerRadius(10)
    .overlay(
        RoundedRectangle(cornerRadius: 10)
            .stroke(EchoTheme.lineOnWhite, lineWidth: 1)
    )
}

public func preferenceSettingRow<Trailing: View>(
    title: String,
    subtitle: String,
    @ViewBuilder trailing: () -> Trailing
) -> some View {
    HStack(alignment: .center, spacing: 12) {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundColor(EchoTheme.onWhite)
            Text(subtitle)
                .font(.system(size: 10.5))
                .foregroundColor(EchoTheme.onWhiteTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        Spacer(minLength: 8)
        trailing()
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 10)
}

public func preferenceSettingRow<SubtitleView: View, Trailing: View>(
    title: String,
    @ViewBuilder subtitle: () -> SubtitleView,
    @ViewBuilder trailing: () -> Trailing
) -> some View {
    HStack(alignment: .center, spacing: 12) {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundColor(EchoTheme.onWhite)
            subtitle()
                .fixedSize(horizontal: false, vertical: true)
        }
        Spacer(minLength: 8)
        trailing()
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 10)
}

public func preferenceSettingRowCustom<TitleView: View, Trailing: View>(
    @ViewBuilder title: () -> TitleView,
    subtitle: String,
    @ViewBuilder trailing: () -> Trailing
) -> some View {
    HStack(alignment: .center, spacing: 12) {
        VStack(alignment: .leading, spacing: 2) {
            title()
            Text(subtitle)
                .font(.system(size: 10.5))
                .foregroundColor(EchoTheme.onWhiteTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        Spacer(minLength: 8)
        trailing()
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 10)
}

public var preferenceRowDivider: some View {
    Divider()
        .background(EchoTheme.lineOnWhite)
        .padding(.horizontal, 12)
}

public func preferenceFolderButton(help: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
        Image(systemName: "folder")
            .font(.system(size: 11))
    }
    .buttonStyle(EchoActionButtonStyle.slate(size: .small))
    .help(help)
}

public func preferenceTrashButton(help: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
        Image(systemName: "trash")
            .font(.system(size: 11))
    }
    .buttonStyle(EchoActionButtonStyle.red(size: .small))
    .help(help)
}

public func preferenceKeyBadge(_ text: String) -> some View {
    Text(text)
        .font(.system(size: 11, weight: .semibold, design: .monospaced))
        .foregroundColor(.white)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 5)
                .fill(EchoTheme.green)
        )
}

public func preferenceUnboundKeyBadge(_ text: String) -> some View {
    HStack(spacing: 4) {
        Image(systemName: "slash.circle")
            .font(.system(size: 9))
        Text(text)
            .font(.system(size: 11, weight: .medium, design: .monospaced))
    }
    .foregroundColor(EchoTheme.onWhiteSecondary)
    .padding(.horizontal, 8)
    .padding(.vertical, 4)
    .background(
        RoundedRectangle(cornerRadius: 5)
            .stroke(EchoTheme.lineOnWhite, lineWidth: 1)
    )
}
