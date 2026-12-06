import SwiftUI

struct TimingCurveEditor: View {
    private enum Handle: CaseIterable, Identifiable {
        case early
        case late

        var id: Self { self }
        var position: WritableKeyPath<ReleaseTiming, Double> { self == .early ? \.early : \.late }
        var range: ClosedRange<Double> { self == .early ? ReleaseTiming.earlyRange : ReleaseTiming.lateRange }
        var title: String { self == .early ? "Early motion timing" : "Tail timing" }
    }

    @Binding var timing: ReleaseTiming
    let release: WorkspaceRelease
    let held: Double
    let returning: Bool
    let language: AppLanguage

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(language.text("Completion")).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(language.text("Restore preset")) { timing = ReleaseTiming() }
                    .controlSize(.small)
                    .disabled(timing == ReleaseTiming())
            }
            GeometryReader { geometry in
                let plot = CGRect(origin: .zero, size: geometry.size).insetBy(dx: 14, dy: 13)
                ZStack {
                    Canvas { context, _ in
                        let guides = Path { path in
                            for progress in [0.0, 0.5, 1.0] {
                                let y = plot.maxY - plot.height * progress
                                path.move(to: CGPoint(x: plot.minX, y: y))
                                path.addLine(to: CGPoint(x: plot.maxX, y: y))
                            }
                        }
                        context.stroke(guides, with: .color(.secondary.opacity(0.20)), lineWidth: 1)
                        let curve = Path { path in
                            path.addLines((0...64).map { point(at: Double($0) / 64, in: plot) })
                        }
                        context.stroke(curve, with: .color(.accentColor),
                                       style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                    }
                    .accessibilityHidden(true)
                    ForEach(Handle.allCases) { handle in
                        control(handle, in: plot)
                    }
                }
                .coordinateSpace(name: "timingCurve")
            }
            .frame(height: 105)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 9))
            HStack(spacing: 11) {
                Text(language.text("Settling time"))
                Slider(value: $timing.durationMultiplier, in: ReleaseTiming.durationRange) {
                    Text(language.text("Settling time"))
                }
                .labelsHidden()
                Text(Duration.seconds(release.duration).formatted(.units(allowed: [.milliseconds], width: .narrow)))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
        }
    }

    private func point(at fraction: Double, in plot: CGRect) -> CGPoint {
        let current = release.position(at: release.duration * fraction)
        let completion = returning ? (held - current) / held : (current - held) / (1 - held)
        return CGPoint(x: plot.minX + plot.width * fraction,
                       y: plot.maxY - plot.height * completion)
    }

    private func control(_ handle: Handle, in plot: CGRect) -> some View {
        let value = $timing[dynamicMember: handle.position]
        return Circle()
            .fill(.background)
            .overlay(Circle().strokeBorder(Color.accentColor, lineWidth: 2.5))
            .frame(width: 13, height: 13)
            .frame(width: 29, height: 29)
            .contentShape(Rectangle())
            .focusable()
            .onMoveCommand { direction in
                if direction == .left { set(handle, to: value.wrappedValue - 0.01) }
                if direction == .right { set(handle, to: value.wrappedValue + 0.01) }
            }
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("timingCurve")).onChanged { drag in
                set(handle, to: Double((drag.location.x - plot.minX) / plot.width))
            })
            .help(language.text("Drag left to reach this point sooner, or right to reach it later."))
            .accessibilityRepresentation {
                Slider(value: value, in: handle.range, step: 0.01) { Text(language.text(handle.title)) }
            }
            .position(point(at: value.wrappedValue, in: plot))
    }

    private func set(_ handle: Handle, to value: Double) {
        timing[keyPath: handle.position] = min(handle.range.upperBound, max(handle.range.lowerBound, value))
    }
}
