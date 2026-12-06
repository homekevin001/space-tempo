import AppKit
import SwiftUI

struct PaceSlider: NSViewRepresentable {
    @Binding var value: Double
    let language: AppLanguage

    func makeNSView(context: Context) -> PaceSliderControl {
        PaceSliderControl(frame: .zero)
    }

    func updateNSView(_ view: PaceSliderControl, context: Context) {
        view.onChange = { value = $0 }
        view.apply(language)
        view.apply(value)
    }
}

final class PaceSliderControl: NSView {
    static let presetTitles = ["Slow", "Normal", "Fast"]
    private let slider = NSSlider(value: 0, minValue: 0, maxValue: 1, target: nil, action: nil)
    private var presets: [NSButton] = []
    private var language: AppLanguage?
    private let percent = NumberFormatter()
    var onChange: ((Double) -> Void)?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        slider.numberOfTickMarks = Self.presetTitles.count
        slider.tickMarkPosition = .below
        slider.allowsTickMarkValuesOnly = false
        slider.isContinuous = true
        slider.target = self
        slider.action = #selector(valueChanged)
        addSubview(slider)

        percent.numberStyle = .percent
        presets = Self.presetTitles.indices.map { index in
            let button = NSButton(title: "", target: self, action: #selector(selectPreset))
            button.isBordered = false
            button.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
            button.tag = index
            addSubview(button)
            return button
        }
        apply(.system)
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let sizes = presets.map(\.fittingSize)
        guard let first = sizes.first, let last = sizes.last else { return }
        let inset = ceil(max(first.width, last.width) / 2)
        let barHeight = max(22, ceil(slider.intrinsicContentSize.height))
        slider.frame = NSRect(x: inset, y: 0, width: max(1, bounds.width - 2 * inset), height: barHeight)
        let measuringCell = slider.cell?.copy() as? NSSliderCell
        measuringCell?.controlView = slider

        for (index, button) in presets.enumerated() {
            measuringCell?.doubleValue = slider.tickMarkValue(at: index)
            let alignmentRect: NSRect
            if let knob = measuringCell?.knobRect(flipped: slider.isFlipped), knob.width > 0 {
                alignmentRect = knob
            } else {
                alignmentRect = slider.rectOfTickMark(at: index)
            }
            let center = slider.convert(NSPoint(x: alignmentRect.midX, y: 0), to: self).x
            let size = sizes[index]
            button.frame = NSRect(x: center - size.width / 2, y: barHeight + 2,
                                  width: size.width, height: size.height)
        }
    }

    func apply(_ language: AppLanguage) {
        guard self.language != language else { return }
        self.language = language
        slider.setAccessibilityLabel(language.text("Switching speed"))
        for (button, title) in zip(presets, Self.presetTitles) { button.title = language.text(title) }
        needsLayout = true
        updateSelection()
    }

    func apply(_ value: Double) {
        guard slider.doubleValue != value else { return }
        slider.doubleValue = value
        updateSelection()
    }

    @objc private func valueChanged() {
        updateSelection()
        onChange?(slider.doubleValue)
    }

    @objc private func selectPreset(_ button: NSButton) {
        let value = slider.tickMarkValue(at: button.tag)
        apply(value)
        onChange?(value)
    }

    private func updateSelection() {
        var landmark: String?
        for button in presets {
            let selected = abs(slider.tickMarkValue(at: button.tag) - slider.doubleValue) < 0.0001
            button.contentTintColor = selected ? .controlAccentColor : .labelColor
            button.setAccessibilitySelected(selected)
            if selected { landmark = button.title }
        }
        slider.setAccessibilityValueDescription(landmark ?? percent.string(from: NSNumber(value: slider.doubleValue)))
    }
}
