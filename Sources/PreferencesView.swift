import AppKit
import SwiftUI

private enum GestureEditor: Hashable {
    case finish
    case cancel

    var profile: WritableKeyPath<SwipeSettings, ReleaseProfile> {
        self == .finish ? \.finish : \.cancel
    }

    var defaultProfile: ReleaseProfile { self == .finish ? .standard : .standardReturn }
    var timing: WritableKeyPath<ReleaseTimingCurves, ReleaseTiming> {
        self == .finish ? \.finish : \.returning
    }
}

@MainActor
struct PreferencesView: View {
    private struct PreviewConfiguration: Equatable {
        let plays: Bool
        let gesture: GestureEditor
        let settings: SwipeSettings
    }

    @ObservedObject var preferences: Preferences
    @State private var selection = GestureEditor.finish
    @State private var advanced = false
    @State private var showsPresetInfo = false
    @State private var previewPosition = 0.0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var language: AppLanguage { preferences.language }
    private var settings: SwipeSettings { preferences.settings }
    private func text(_ key: String) -> String { language.text(key) }

    var body: some View {
        let preview = PreviewConfiguration(
            plays: preferences.isSettingsOpen && !reduceMotion && (!advanced || settings.usesCustomProfile),
            gesture: advanced ? selection : .finish, settings: settings
        )
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Text(text("Desktop speed adjustment"))
                    .font(.system(.title2, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Toggle(text("Adjust desktop switching"), isOn: key(\.enabled))
                    .toggleStyle(.switch)
                    .labelsHidden()
            }
            if settings.enabled, preferences.status != .ready {
                statusRow
            }

            VStack(alignment: .leading, spacing: 11) {
                DesktopPreview(position: previewPosition)
                    .accessibilityHidden(true)
                HStack {
                    Text(text("Switching speed")).font(.headline)
                    Spacer()
                    presetInfoButton
                }
                PaceSlider(value: tempo, language: language)
                    .frame(height: 45)
            }
            .padding(12)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 16))
            .overlay {
                RoundedRectangle(cornerRadius: 16).strokeBorder(Color(nsColor: .separatorColor))
                    .allowsHitTesting(false)
            }

            HStack {
                Toggle(text("Launch at Login"), isOn: Binding(
                    get: { preferences.loginItemRegistered },
                    set: { preferences.setLaunchAtLogin($0) }
                ))
                Spacer()
                if preferences.loginItemStatus == .requiresApproval {
                    Button(text("Allow in System Settings…"), action: preferences.openLoginItems)
                }
                Button(text("Advanced…")) { advanced = true }
            }
        }
        .padding(22)
        .frame(width: 464)
        .task(id: preview) { await playPreview(preview) }
        .sheet(isPresented: $advanced) { advancedSettings }
        .alert(text("Could not update login item"), isPresented: Binding(
            get: { preferences.loginItemError != nil },
            set: { if !$0 { preferences.loginItemError = nil } }
        )) {
            Button(text("OK"), role: .cancel) { preferences.loginItemError = nil }
        } message: {
            Text(preferences.loginItemError ?? "")
        }
    }

    private var presetInfoButton: some View {
        Button { showsPresetInfo.toggle() } label: {
            Image(systemName: "info.circle")
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(text("About the speed presets"))
        .popover(isPresented: $showsPresetInfo, arrowEdge: .trailing) {
            VStack(alignment: .leading, spacing: 11) {
                speedDescription("Slow", detail: "Follows native ProMotion timing, including on a fixed 60 Hz display.")
                speedDescription("Normal", detail: "Follows the timing of macOS at a fixed 60 Hz.")
                speedDescription("Fast", detail: "Shortens the transition at both 60 Hz and higher refresh rates.")
            }
            .padding(16)
            .frame(width: 276, alignment: .leading)
        }
    }

    private func speedDescription(_ title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(text(title)).font(.subheadline.weight(.semibold))
            Text(text(detail)).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var advancedSettings: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(text("Advanced")).font(.system(.title3, weight: .semibold))
                Spacer()
                Button(text("Done")) { advanced = false }.keyboardShortcut(.defaultAction)
            }
            Toggle(text("Return faster when a swipe is canceled"), isOn: key(\.accelerateCancel))
            Toggle(text("Use custom curves"), isOn: Binding(
                get: { settings.usesCustomProfile },
                set: { enabled in preferences.edit { $0.setCustomProfile(enabled) } }
            ))
            if settings.usesCustomProfile {
                Divider()
                curveSettings
            }
            Divider()
            Picker(text("Language"), selection: Binding(
                get: { language }, set: { preferences.setLanguage($0) }
            )) {
                ForEach(AppLanguage.allCases) { option in Text(option.title(in: language)).tag(option) }
            }
            .pickerStyle(.menu)
            Toggle(text("Show icon in menu bar"), isOn: Binding(
                get: { preferences.showsMenuBarIcon }, set: { preferences.setMenuBarIconVisible($0) }
            ))
        }
        .padding(22)
        .frame(width: 444)
    }

    private var curveSettings: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker(text("Gesture"), selection: $selection) {
                Text(text("Complete switch")).tag(GestureEditor.finish)
                Text(text("Return to original desktop")).tag(GestureEditor.cancel)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            DesktopPreview(position: previewPosition, height: 82)
                .accessibilityHidden(true)
            if settings.usesLegacyProfile {
                legacyCurveEditor
            } else {
                let sample = releaseSample(settings, returning: selection == .cancel)
                TimingCurveEditor(timing: timing, release: sample.release, held: sample.held,
                                  returning: selection == .cancel, language: language)
                    .disabled(selection == .cancel && !settings.accelerateCancel)
            }
        }
    }

    private var legacyCurveEditor: some View {
        VStack(alignment: .leading, spacing: 8) {
            ReleaseCurve(values: key(selection.profile.appending(path: \.points)), language: language)
            HStack {
                Text(text("Acceleration strength"))
                Slider(value: key(selection.profile.appending(path: \.strength)), in: 0...1.25) {
                    Text(text("Acceleration strength"))
                }
                .labelsHidden()
                Button(text("Restore Defaults")) { preferences.edit { $0[keyPath: selection.profile] = selection.defaultProfile } }
            }
        }
    }

    private var tempo: Binding<Double> {
        Binding(get: { settings.tempoLevel }, set: { level in
            preferences.edit { $0.setTempo(level) }
        })
    }

    private var timing: Binding<ReleaseTiming> {
        Binding(get: { settings.timingCurves?[keyPath: selection.timing] ?? ReleaseTiming() },
                set: { new in preferences.edit { $0.timingCurves?[keyPath: selection.timing] = new } })
    }

    private func playPreview(_ configuration: PreviewConfiguration) async {
        guard configuration.plays else { return }
        do {
            try await Task.sleep(for: .milliseconds(105))
            while !Task.isCancelled {
                try await previewSwipe(configuration)
                try await Task.sleep(for: .seconds(2))
            }
        } catch {
            return
        }
    }

    private func releaseSample(_ settings: SwipeSettings, returning: Bool) -> (held: Double, release: WorkspaceRelease) {
        let progress = 0.45
        let speed = 6.0
        let held = WorkspaceMotion.dragPosition(progress)
        let blend = settings.canAdjustWorkspace ? WorkspacePacing.blend(at: settings.tempoLevel) : 0
        let motion = WorkspaceMotion(from: held, speed: 0.94 * speed, returning: returning, proMotionBlend: blend)
        let scale: Double
        if settings.canAdjustWorkspace {
            let presetScale = WorkspacePacing.scale(at: settings.tempoLevel)
            scale = returning && !settings.accelerateCancel ? max(1, presetScale) : presetScale
        } else {
            let display = (NSScreen.main?.deviceDescription[.init("NSScreenNumber")] as? NSNumber)?.uint32Value
            let rate = display.flatMap { CGDisplayCopyDisplayMode($0)?.refreshRate } ?? ReleaseCalibration.referenceRate
            let phase: SwipePhase = returning ? .cancelled : .ended
            let nativeSpeed = returning ? -speed : speed
            let adjusted = settings.profile(for: phase)?.velocity(phase: phase, progress: progress,
                                                                  original: nativeSpeed) ?? nativeSpeed
            scale = ReleaseCalibration.previewDuration(speed: abs(adjusted), refreshRate: rate) / motion.duration
        }
        let timing = settings.activeTimings.timing(forReturning: returning)
        return (held, WorkspaceRelease(motion: motion, scale: scale, timing: timing))
    }

    private func previewSwipe(_ configuration: PreviewConfiguration) async throws {
        let start = previewPosition < 0.5 ? 0.0 : 1.0
        let direction = 1 - 2 * start
        let sample = releaseSample(configuration.settings, returning: configuration.gesture == .cancel)
        try await animatePreview(for: 0.16) { start + direction * sample.held * $0 / 0.16 }
        try await animatePreview(for: sample.release.duration) { start + direction * sample.release.position(at: $0) }
    }

    private func animatePreview(for duration: TimeInterval, position: (TimeInterval) -> Double) async throws {
        let start = ProcessInfo.processInfo.systemUptime
        var elapsed = 0.0
        while elapsed < duration {
            try Task.checkCancellation()
            previewPosition = position(elapsed)
            try await Task.sleep(for: .milliseconds(16))
            elapsed = ProcessInfo.processInfo.systemUptime - start
        }
        previewPosition = position(duration)
    }

    private func key<Value>(_ path: WritableKeyPath<SwipeSettings, Value>) -> Binding<Value> {
        Binding(get: { settings[keyPath: path] }, set: { value in
            preferences.edit { $0[keyPath: path] = value }
        })
    }

    @ViewBuilder private var statusRow: some View {
        switch preferences.status {
        case .accessibility:
            accessNotice(.accessibility, title: "Accessibility permission required",
                         reason: "Space Tempo uses Accessibility to adjust desktop transitions.")
        case .inputMonitoring:
            accessNotice(.inputMonitoring, title: "Input Monitoring permission required",
                         reason: "Enable Input Monitoring to adjust Control-arrow transitions.")
        case .reduceMotion:
            Text(text("Paused while Reduce Motion is on.")).foregroundStyle(.secondary)
        case .unavailable:
            HStack {
                Text(text("Desktop gesture service unavailable.")).foregroundStyle(.secondary)
                Spacer()
                Button(text("Retry")) { preferences.refresh() }
            }
        case .ready:
            EmptyView()
        }
    }

    private func accessNotice(_ permission: Preferences.Status, title: String, reason: String) -> some View {
        let requested = preferences.requestedAccess == permission
        let message: String
        if preferences.openedAccessSettings == permission {
            message = "If the switch is already on and this message stays visible, re-add Space Tempo in System Settings."
        } else if requested {
            message = "Turn on the switch next to Space Tempo in System Settings, then return here."
        } else {
            message = reason
        }
        return GroupBox {
            VStack(alignment: .leading, spacing: 9) {
                Text(text(title)).fontWeight(.semibold).accessibilityAddTraits(.isHeader)
                Text(text(message))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button(text(requested ? "Open System Settings…" : "Continue…")) { preferences.requestAccess() }
                    .buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(5)
        }
    }
}

private struct DesktopPreview: View {
    let position: Double
    var height: CGFloat = 147

    var body: some View {
        GeometryReader { geometry in
            let width: CGFloat = geometry.size.width
            let panelWidth: CGFloat = width * 0.65
            let gap: CGFloat = 12
            let leading: CGFloat = (width - panelWidth) / 2
            let offset: CGFloat = leading - (panelWidth + gap) * CGFloat(position)
            HStack(spacing: gap) {
                desktop(second: false).frame(width: panelWidth)
                desktop(second: true).frame(width: panelWidth)
            }
            .fixedSize(horizontal: true, vertical: false)
            .padding(.vertical, 14)
            .offset(x: offset)
        }
        .frame(height: height)
        .background(Color(red: 0.075, green: 0.11, blue: 0.17))
        .clipShape(RoundedRectangle(cornerRadius: 11))
    }

    private func desktop(second: Bool) -> some View {
        let colors = second
            ? [Color(red: 0.11, green: 0.47, blue: 0.48), Color(red: 0.10, green: 0.24, blue: 0.35)]
            : [Color(red: 0.25, green: 0.40, blue: 0.71), Color(red: 0.17, green: 0.22, blue: 0.47)]
        let shape = RoundedRectangle(cornerRadius: 8)
        return ZStack {
            LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
            ZStack {
                mockWindow(width: 99, height: 61).offset(x: second ? 21 : -21, y: -6)
                mockWindow(width: 67, height: 45).offset(x: second ? -31 : 31, y: 12)
            }
            .scaleEffect(height < 120 ? 0.80 : 1)
        }
        .clipShape(shape)
        .overlay(shape.strokeBorder(.white.opacity(0.19)))
        .shadow(color: .black.opacity(0.26), radius: 7, x: 0, y: 4)
    }

    private func mockWindow(width: CGFloat, height: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 3) {
                ForEach(0..<3) { _ in Circle().fill(.white.opacity(0.58)).frame(width: 3, height: 3) }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6)
            .frame(height: 12)
            .background(.white.opacity(0.16))
            HStack(spacing: 4) {
                RoundedRectangle(cornerRadius: 2).fill(.white.opacity(0.20)).frame(width: width * 0.21)
                RoundedRectangle(cornerRadius: 2).fill(.white.opacity(0.28))
            }
            .padding(5)
        }
        .frame(width: width, height: height)
        .background(.black.opacity(0.25), in: RoundedRectangle(cornerRadius: 5))
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.white.opacity(0.26)))
    }
}

private struct ReleaseCurve: View {
    @Binding var values: [Double]
    let language: AppLanguage
    @State private var activePoint: Int?

    private let guides: [Double] = [0, 20, 40, 60]
    private let leading: CGFloat = 25
    private let trailing: CGFloat = 16

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(language.text("Target release speed"))
            GeometryReader { proxy in
                let plot = CGRect(x: leading, y: 12, width: proxy.size.width - leading - trailing, height: proxy.size.height - 24)
                ZStack(alignment: .topLeading) {
                    Canvas { context, _ in
                        for tick in guides {
                            let y = location(0, tick, in: plot).y
                            let line = Path { path in
                                path.move(to: CGPoint(x: plot.minX, y: y))
                                path.addLine(to: CGPoint(x: plot.maxX, y: y))
                            }
                            context.stroke(line, with: .color(.secondary.opacity(0.24)), lineWidth: 1)
                        }
                        let curve = Path { path in
                            path.addLines(values.indices.map { location($0, values[$0], in: plot) })
                        }
                        context.stroke(curve, with: .color(.accentColor), style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
                    }
                    .accessibilityHidden(true)
                    ForEach(guides, id: \.self) { tick in
                        Text(tick, format: .number.precision(.fractionLength(0)))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .position(x: 10, y: location(0, tick, in: plot).y)
                            .accessibilityHidden(true)
                    }
                    ForEach(values.indices, id: \.self) { index in
                        handle(index, in: plot)
                    }
                }
                .coordinateSpace(name: "release-curve")
            }
            .frame(height: 144)
            HStack {
                Text(0.0, format: .percent)
                Spacer()
                Text(language.text("Swipe progress at release"))
                Spacer()
                Text(1.0, format: .percent)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.leading, leading - 10)
            .padding(.trailing, trailing - 14)
            .accessibilityHidden(true)
        }
    }

    private func handle(_ index: Int, in plot: CGRect) -> some View {
        let position = location(index, values[index], in: plot)
        return Circle()
            .fill(Color(nsColor: .controlBackgroundColor))
            .overlay(Circle().strokeBorder(Color.accentColor, lineWidth: 2.5))
            .frame(width: 13, height: 13)
            .frame(width: 26, height: 26)
            .contentShape(Rectangle())
            .overlay(alignment: values[index] > 48 ? .bottom : .top) {
                if activePoint == index {
                    Text(values[index], format: .number.precision(.fractionLength(0)))
                        .font(.caption.monospacedDigit())
                        .padding(.horizontal, 4)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 4))
                        .offset(y: values[index] > 48 ? 12 : -12)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .focusable()
            .onMoveCommand { direction in
                if direction == .up { set(index, values[index] + 1) }
                if direction == .down { set(index, values[index] - 1) }
            }
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("release-curve"))
                .onChanged { drag in
                    activePoint = index
                    let position = Double((drag.location.y - plot.minY) / plot.height)
                    set(index, (1 - position) * ReleaseProfile.maximumSpeed)
                }
                .onEnded { _ in activePoint = nil }
            )
            .accessibilityRepresentation {
                let value = Binding(get: { values[index] }, set: { set(index, $0) })
                Slider(value: value, in: 0...ReleaseProfile.maximumSpeed, step: 1) {
                    Text(String(format: language.text("Release speed at %@"),
                                (Double(index) / Double(ReleaseProfile.pointCount - 1)).formatted(.percent.precision(.fractionLength(0)))))
                }
            }
            .position(position)
    }

    private func location(_ index: Int, _ speed: Double, in plot: CGRect) -> CGPoint {
        CGPoint(x: plot.minX + plot.width * Double(index) / Double(ReleaseProfile.pointCount - 1),
                y: plot.maxY - plot.height * speed / ReleaseProfile.maximumSpeed)
    }

    private func set(_ index: Int, _ speed: Double) {
        values[index] = max(0, min(ReleaseProfile.maximumSpeed, speed.rounded()))
    }
}
