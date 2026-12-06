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

        guard let slider = control.subviews.compactMap({ $0 as? NSSlider }).first else {
            fatalError("The pace control requires an NSSlider.")
        }
        let buttons = control.subviews.compactMap { $0 as? NSButton }.sorted { $0.tag < $1.tag }
        precondition(slider.numberOfTickMarks == 3 && buttons.count == 3)
        precondition(!slider.allowsTickMarkValuesOnly && slider.isContinuous)
        var selected: Double?
        control.onChange = { selected = $0 }

        for (index, expected) in [0.0, 0.5, 1.0].enumerated() {
            let mark = slider.convert(slider.rectOfTickMark(at: index), to: control)
            precondition(mark.width > 0)
            precondition(abs(buttons[index].frame.midX - mark.midX) < 0.01)
            precondition(slider.tickMarkValue(at: index) == expected)
            buttons[index].performClick(nil)
            precondition(selected == expected && slider.doubleValue == expected)
        }
        control.apply(0.39)
        precondition(slider.doubleValue == 0.39)
        for nearby in [0.4843, 0.4997, 0.5006, 0.517] {
            slider.doubleValue = nearby
            slider.sendAction(slider.action, to: slider.target)
            precondition(selected == nearby && slider.doubleValue == nearby)
        }
        print("Three native ticks aligned within 0.01 pt; tapping presets and continuous values around the midpoint passed.")
    }
}
