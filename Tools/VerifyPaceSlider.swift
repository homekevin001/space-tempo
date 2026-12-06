import AppKit

@main
struct VerifyPaceSlider {
    @MainActor static func main() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let control = PaceSliderControl(frame: NSRect(x: 0, y: 0, width: 436, height: 46))
        let window = NSWindow(contentRect: control.frame, styleMask: .borderless, backing: .buffered, defer: true)
        window.contentView = control
        control.layoutSubtreeIfNeeded()
        control.displayIfNeeded()

        guard let slider = control.subviews.compactMap({ $0 as? NSSlider }).first,
              let cell = slider.cell as? NSSliderCell else {
            fatalError("The pace control requires an NSSlider.")
        }
        let buttons = control.subviews.compactMap { $0 as? NSButton }.sorted { $0.tag < $1.tag }
        precondition(slider.numberOfTickMarks == 3 && buttons.count == 3)
        precondition(!slider.allowsTickMarkValuesOnly && slider.isContinuous)
        var selected: Double?
        control.onChange = { selected = $0 }

        for (index, expected) in [0.0, 0.5, 1.0].enumerated() {
            precondition(slider.tickMarkValue(at: index) == expected)
            buttons[index].performClick(nil)
            precondition(selected == expected && slider.doubleValue == expected)
            let knob = slider.convert(cell.knobRect(flipped: slider.isFlipped), to: control)
            precondition(knob.width > 0)
            precondition(abs(buttons[index].frame.midX - knob.midX) < 0.01)
        }
        control.apply(0.39)
        precondition(slider.doubleValue == 0.39)
        for nearby in [0.4843, 0.4997, 0.5006, 0.517] {
            slider.doubleValue = nearby
            slider.sendAction(slider.action, to: slider.target)
            precondition(selected == nearby && slider.doubleValue == nearby)
        }
        print("Preset labels aligned with the native knob within 0.01 pt; continuous drag values passed.")
    }
}
