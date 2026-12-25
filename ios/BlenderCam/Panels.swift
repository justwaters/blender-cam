import SwiftUI

/// How the device's movement carries over: distance and steadiness.
struct MovementPanel: View {
    @Environment(AppModel.self) private var model

    /// 0.05x suits miniatures and 50x suits flying over a city.
    private static let range = log2(0.05)...log2(50.0)

    var body: some View {
        @Bindable var model = model
        PanelBox {
            HStack {
                Text("Movement").foregroundStyle(.white.opacity(0.7))
                Text(Self.format(model.movementScale)).foregroundStyle(.yellow)
                Spacer()
                Text(example).foregroundStyle(.white.opacity(0.7))
                Button("1×") { model.movementScale = 1 }
                    .buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.small)
                    .disabled(model.movementScale == 1)
                    .accessibilityLabel("Reset to real size")
            }
            Slider(value: Binding {
                log2(model.movementScale)
            } set: { value in
                // Real size is the setting people come back to, so it's easy to land on.
                model.movementScale = abs(value) < 0.18 ? 1 : pow(2, value)
            }, in: Self.range) { Text("Movement scale") } minimumValueLabel: {
                Image(systemName: "ant.fill").font(.caption)
            } maximumValueLabel: {
                Image(systemName: "airplane").font(.caption)
            }
            .accessibilityValue(example)
            .sensoryFeedback(.selection, trigger: model.movementScale == 1)
            HStack {
                Text("Smoothing").foregroundStyle(.white.opacity(0.7))
                Slider(value: $model.smoothing, in: 0...1) { Text("Smoothing") }
                Text(model.smoothing < 0.01 ? "Off" : "\(Int((model.smoothing * 100).rounded()))%")
                    .foregroundStyle(model.smoothing < 0.01 ? .white : .yellow)
                    .frame(width: 44, alignment: .trailing)
            }
        }
    }

    static func format(_ scale: Double) -> String {
        "\(scale.formatted(.number.precision(.significantDigits(1...(scale < 10 ? 2 : 3)))))×"
    }

    private var example: String {
        func text(_ value: Double) -> String { value.formatted(.number.precision(.significantDigits(1...2))) }
        let scale = model.movementScale
        if Locale.current.measurementSystem == .metric {
            return "1 m → " + (scale < 1 ? "\(text(scale * 100)) cm" : "\(text(scale)) m")
        }
        return "1 ft → " + (scale < 1 ? "\(text(scale * 12)) in" : "\(text(scale)) ft")
    }
}

struct FocusPanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let isOn = model.scene.dof == true
        PanelBox {
            HStack {
                Text("Focus").foregroundStyle(.white.opacity(0.7))
                if isOn, let focus = model.scene.focus {
                    Text(Measurement(value: focus, unit: UnitLength.meters)
                        .formatted(.measurement(width: .abbreviated, usage: .asProvided,
                                                numberFormatStyle: .number.precision(.fractionLength(0...2)))))
                        .foregroundStyle(.yellow)
                } else {
                    Text("Tap the picture to focus")
                }
                Spacer()
                Toggle("Depth of field", isOn: Binding { isOn } set: { model.setDepthOfField($0) })
                    .labelsHidden().tint(.yellow)
                    .disabled(model.recording != .off)
            }
            HStack {
                Text("Aperture").foregroundStyle(.white.opacity(0.7))
                Slider(value: Binding { log2(model.aperture ?? 2.8) } set: { model.setAperture(pow(2, $0)) },
                       in: log2(AppModel.apertureRange.lowerBound)...log2(AppModel.apertureRange.upperBound)) {
                    Text("Aperture")
                }
                Text("ƒ\((model.aperture ?? 2.8).formatted(.number.precision(.fractionLength(0...1))))")
                    .foregroundStyle(.yellow).frame(width: 44, alignment: .trailing)
            }
            .disabled(!isOn)
            Text("Blur shows in Blender's camera view and renders, not in this live view.")
                .font(.caption2).foregroundStyle(.white.opacity(0.6))
        }
    }
}

struct GreenScreenPanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        let settings = model.greenScreen
        PanelBox {
            HStack {
                Text("Green Screen").foregroundStyle(.white.opacity(0.7))
                Spacer()
                Button("Match Lens") { model.matchLens() }
                    .buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.small)
                    .disabled(!settings.isOn)
                    .accessibilityHint("Sets the focal length so Blender sees as much as this device's camera")
                Toggle("Green screen", isOn: $model.greenScreen.isOn).labelsHidden().tint(.yellow)
                    .disabled(model.person == nil)
                    .accessibilityIdentifier("green-screen-on")
            }
            Group {
                HStack(spacing: 12) {
                    Picker("Screen color", selection: $model.greenScreen.isCustom) {
                        Text("Green").tag(false)
                        Text("Custom").tag(true)
                    }
                    .pickerStyle(.segmented)
                    if settings.isCustom {
                        ColorPicker("Screen color", selection: color, supportsOpacity: false).labelsHidden()
                            .accessibilityIdentifier("key-color")
                        Button("Pick", systemImage: "eyedropper") { model.isPickingColor = true }
                            .buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.small)
                            .accessibilityLabel("Pick from the camera")
                            .accessibilityIdentifier("pick-color")
                    }
                }
                if settings.key?.isTooGray == true {
                    Text("This color is too gray to remove. Choose a stronger one.").font(.footnote).foregroundStyle(.yellow)
                }
                HStack {
                    Text("Remove").foregroundStyle(.white.opacity(0.7))
                    Slider(value: $model.greenScreen.strength, in: 0...1) { Text("How much of the screen to remove") }
                    Text("\(Int((settings.strength * 100).rounded()))%").foregroundStyle(.yellow)
                        .frame(width: 44, alignment: .trailing)
                }
                HStack {
                    Picker("Person", selection: $model.greenScreen.isPlaced) {
                        Text("In Front").tag(false)
                        Text("Distance").tag(true)
                    }
                    .pickerStyle(.segmented).frame(maxWidth: settings.isPlaced ? 210 : .infinity)
                    if settings.isPlaced {
                        Slider(value: Binding { log2(settings.distance) } set: { model.greenScreen.distance = pow(2, $0) },
                               in: log2(GreenScreenSettings.range.lowerBound)...log2(GreenScreenSettings.range.upperBound)) {
                            Text("Distance to the person")
                        }
                        Text(distance).foregroundStyle(.yellow).frame(width: 52, alignment: .trailing)
                    }
                }
            }
            .disabled(!settings.isOn)
        }
        .disabled(model.recording != .off)
    }

    private var color: Binding<Color> {
        Binding {
            let color = model.greenScreen.color
            return Color(red: color.red, green: color.green, blue: color.blue)
        } set: {
            let color = $0.resolve(in: EnvironmentValues())
            func limit(_ value: Float) -> Double { Double(min(1, max(0, value))) }
            model.greenScreen.color = KeyColor(red: limit(color.red), green: limit(color.green), blue: limit(color.blue))
        }
    }

    private var distance: String {
        let metres = model.greenScreen.distance
        let isMetric = Locale.current.measurementSystem == .metric
        let value = isMetric ? metres : metres / 0.3048
        return value.formatted(.number.precision(.fractionLength(value < 10 ? 1 : 0))) + (isMetric ? " m" : " ft")
    }
}

private struct PanelBox<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        VStack(spacing: 8) { content }
            .font(.system(.subheadline, design: .rounded, weight: .medium).monospacedDigit())
            .tint(.yellow)
            .padding(.horizontal, 16).padding(.vertical, 10)
            .frame(maxWidth: 440)
            .background(.black.opacity(0.65), in: .rect(cornerRadius: 18))
    }
}
