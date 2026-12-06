import AppKit
import Combine

/// Settings gallery for operator chrome themes. One theme id supplies both schemes.
@MainActor
final class ThemesSettingsController: NSViewController {
    enum PresentationMode: Equatable {
        case hidden
        case presented
    }

    let themes: ChromeThemeProvider
    private let form = OutputSettingsForm(frame: .zero)
    private let cardsStack = NSStackView()
    private var cards: [ChromeThemeID: ChromeThemeCardView] = [:]
    private var themeSubscription: AnyCancellable?
    private(set) var presentationMode: PresentationMode = .hidden
    var isPresented: Bool { presentationMode == .presented }

    init(themes: ChromeThemeProvider? = nil) {
        let resolved = themes ?? ChromeThemeProvider.shared
        self.themes = resolved
        super.init(nibName: nil, bundle: nil)
        themeSubscription = resolved.$themeID
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.renderSelection() }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        view = NSView()
        outputSettingsPin(form, to: view, inset: 20)
        form.section("Themes")
        form.add(outputSettingsLabel(
            "One theme for Light and Dark. Appearance follows macOS.",
            secondary: true
        ))

        cardsStack.orientation = .horizontal
        cardsStack.alignment = .top
        cardsStack.spacing = 16
        cardsStack.translatesAutoresizingMaskIntoConstraints = false

        for theme in ChromeTheme.catalog {
            let card = ChromeThemeCardView(theme: theme)
            card.target = self
            card.action = #selector(selectTheme(_:))
            cards[theme.id] = card
            cardsStack.addArrangedSubview(card)
        }

        let scroller = NSScrollView()
        scroller.drawsBackground = false
        scroller.hasHorizontalScroller = true
        scroller.hasVerticalScroller = false
        scroller.autohidesScrollers = true
        scroller.borderType = .noBorder
        scroller.documentView = cardsStack
        scroller.translatesAutoresizingMaskIntoConstraints = false
        cardsStack.leadingAnchor.constraint(equalTo: scroller.contentView.leadingAnchor).isActive = true
        cardsStack.topAnchor.constraint(equalTo: scroller.contentView.topAnchor).isActive = true
        cardsStack.bottomAnchor.constraint(equalTo: scroller.contentView.bottomAnchor).isActive = true
        scroller.heightAnchor.constraint(equalToConstant: ChromeThemeCardView.preferredHeight + 8).isActive = true

        form.add(scroller)
        renderSelection()
    }

    func setPresented(_ value: Bool) {
        let next: PresentationMode = value ? .presented : .hidden
        presentationMode = next
        switch next {
        case .presented:
            _ = view
            renderSelection()
        case .hidden:
            break
        }
    }

    func finishEditing() {
        guard isViewLoaded else { return }
        finishOutputSettingsFieldEditing(in: view)
    }

    @objc private func selectTheme(_ sender: ChromeThemeCardView) {
        themes.select(sender.themeID)
        renderSelection()
    }

    private func renderSelection() {
        guard isViewLoaded else { return }
        let selected = themes.themeID
        for (id, card) in cards {
            let state: ChromeThemeCardView.SelectionState = id == selected ? .selected : .unselected
            card.apply(selection: state, accent: themes.color(.accent))
        }
    }
}

@MainActor
final class ChromeThemeCardView: NSView {
    static let preferredWidth: CGFloat = 168
    static let preferredHeight: CGFloat = 148

    enum SelectionState: Equatable {
        case selected
        case unselected
    }

    let themeID: ChromeThemeID
    private let theme: ChromeTheme
    private let titleLabel = NSTextField(labelWithString: "")
    private let lightPreview = ChromeThemeSchemePreviewView()
    private let darkPreview = ChromeThemeSchemePreviewView()
    private let ringLayer = CALayer()
    private var selectionState: SelectionState = .unselected

    weak var target: AnyObject?
    var action: Selector?

    init(theme: ChromeTheme) {
        self.theme = theme
        self.themeID = theme.id
        super.init(frame: .init(x: 0, y: 0, width: Self.preferredWidth, height: Self.preferredHeight))
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.masksToBounds = false

        ringLayer.cornerRadius = 14
        ringLayer.borderWidth = 0
        ringLayer.masksToBounds = true
        layer?.addSublayer(ringLayer)

        titleLabel.stringValue = theme.displayName
        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.alignment = .center
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        lightPreview.translatesAutoresizingMaskIntoConstraints = false
        darkPreview.translatesAutoresizingMaskIntoConstraints = false
        lightPreview.apply(colors: snapshot(theme.tokens.light, appearance: .aqua))
        darkPreview.apply(colors: snapshot(theme.tokens.dark, appearance: .darkAqua))

        let previews = NSStackView(views: [lightPreview, darkPreview])
        previews.orientation = .horizontal
        previews.spacing = 8
        previews.distribution = .fillEqually
        previews.translatesAutoresizingMaskIntoConstraints = false

        addSubview(previews)
        addSubview(titleLabel)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.preferredWidth),
            heightAnchor.constraint(equalToConstant: Self.preferredHeight),
            previews.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            previews.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            previews.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            previews.heightAnchor.constraint(equalToConstant: 96),
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            titleLabel.topAnchor.constraint(equalTo: previews.bottomAnchor, constant: 10),
            titleLabel.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -8)
        ])

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(theme.displayName)
        setAccessibilityIdentifier("settings.themes.\(theme.id.rawValue)")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        ringLayer.frame = bounds.insetBy(dx: -2, dy: -2)
    }

    func apply(selection: SelectionState, accent: NSColor) {
        selectionState = selection
        switch selection {
        case .selected:
            ringLayer.borderWidth = 3
            ringLayer.borderColor = accent.cgColor
            setAccessibilityValue("Selected")
        case .unselected:
            ringLayer.borderWidth = 1
            ringLayer.borderColor = NSColor.separatorColor.cgColor
            setAccessibilityValue(nil)
        }
    }

    override func mouseDown(with event: NSEvent) {
        _ = target?.perform(action, with: self)
    }

    override func accessibilityPerformPress() -> Bool {
        _ = target?.perform(action, with: self)
        return true
    }

    private func snapshot(_ colors: ChromeSchemeColors, appearance: NSAppearance.Name) -> ChromeSchemeColors {
        guard let named = NSAppearance(named: appearance) else { return colors }
        return ChromeSchemeColors(
            surface: resolve(colors.surface, under: named),
            onSurface: resolve(colors.onSurface, under: named),
            accent: resolve(colors.accent, under: named),
            onAccent: resolve(colors.onAccent, under: named)
        )
    }

    private func resolve(_ color: NSColor, under appearance: NSAppearance) -> NSColor {
        var resolved = color
        appearance.performAsCurrentDrawingAppearance {
            resolved = color.usingColorSpace(.deviceRGB) ?? color
        }
        return resolved
    }
}

@MainActor
private final class ChromeThemeSchemePreviewView: NSView {
    private let sample = NSTextField(labelWithString: "Aa")
    private let accentPill = NSView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.masksToBounds = true

        sample.font = .systemFont(ofSize: 18, weight: .semibold)
        sample.alignment = .center
        sample.translatesAutoresizingMaskIntoConstraints = false

        accentPill.wantsLayer = true
        accentPill.layer?.cornerRadius = 3
        accentPill.translatesAutoresizingMaskIntoConstraints = false

        addSubview(sample)
        addSubview(accentPill)
        NSLayoutConstraint.activate([
            sample.centerXAnchor.constraint(equalTo: centerXAnchor, constant: -6),
            sample.centerYAnchor.constraint(equalTo: centerYAnchor),
            accentPill.widthAnchor.constraint(equalToConstant: 6),
            accentPill.heightAnchor.constraint(equalToConstant: 28),
            accentPill.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            accentPill.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func apply(colors: ChromeSchemeColors) {
        layer?.backgroundColor = colors.surface.cgColor
        sample.textColor = colors.onSurface
        accentPill.layer?.backgroundColor = colors.accent.cgColor
    }
}
