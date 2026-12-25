import SwiftUI

/// Laid out like a camera: picture edge to edge, shutter under the right thumb, lenses along the bottom.
struct ViewfinderView: View {
    @Environment(AppModel.self) private var model
    @State private var isWide = true

    var body: some View {
        ZStack {
            LiveView(model: model).ignoresSafeArea()
            if let message { Banner(text: message) }
        }
        .overlay(alignment: .top) {
            VStack(spacing: 8) {
                RecordingClock()
                if let notice = model.notice { Banner(text: notice).transition(.opacity) }
            }
            .padding(.top, 10)
            .animation(.default, value: model.notice)
        }
        .overlay(alignment: .topLeading) { Readout().padding(12) }
        .overlay(alignment: isWide ? .leading : .bottomLeading) { tools.padding(12) }
        .overlay(alignment: isWide ? .trailing : .bottom) { shutterRail.padding(12) }
        .overlay(alignment: .bottom) { LensControl().padding(.bottom, isWide ? 10 : 110) }
        .onGeometryChange(for: Bool.self) { $0.size.width > $0.size.height } action: { isWide = $0 }
        .persistentSystemOverlays(.hidden)
        .statusBarHidden()
        .sensoryFeedback(.selection, trigger: model.isLocked)
    }

    private var message: String? {
        if model.connectionLost { return "Connection lost. Still recording on this device." }
        if let problem = model.scene.problem { return problem }
        switch model.tracking {
        case .starting: return "Move the device slowly to start tracking"
        case .limited(let reason), .failed(let reason): return reason
        case .good: return model.hasPicture ? nil : "Waiting for Blender…"
        }
    }

    private var tools: some View {
        @Bindable var model = model
        return VStack(spacing: 14) {
            RoundToggle(isOn: $model.isLocked, on: "lock.fill", off: "lock.open", label: "Lock position")
            RoundToggle(isOn: $model.recordsAudio, on: "mic.fill", off: "mic.slash", label: "Record sound")
                .disabled(model.recording != .off)
        }
    }

    private var shutterRail: some View {
        let layout = isWide ? AnyLayout(VStackLayout(spacing: 26)) : AnyLayout(HStackLayout(spacing: 40))
        return layout {
            SettingsMenu()
            ShutterButton()
            Button { model.recenter() } label: { RoundIcon("arrow.counterclockwise") }
                .accessibilityLabel("Return to starting position")
                .disabled(model.recording != .off)
        }
    }
}

// MARK: Controls

private struct ShutterButton: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let isOn = model.recording != .off
        Button { model.toggleRecording() } label: {
            ZStack {
                Circle().fill(.black.opacity(0.25))
                Circle().strokeBorder(.white, lineWidth: 4)
                RoundedRectangle(cornerRadius: isOn ? 7 : 30)
                    .fill(.red)
                    .frame(width: isOn ? 30 : 60, height: isOn ? 30 : 60)
                    .opacity(model.recording == .starting ? 0.5 : 1)
            }
            .frame(width: 74, height: 74)
            .contentShape(.circle)
        }
        .buttonStyle(ShutterStyle())
        .animation(.spring(duration: 0.3), value: isOn)
        .sensoryFeedback(.impact(weight: .medium), trigger: isOn)
        .disabled(!model.hasPicture)
        .accessibilityLabel(isOn ? "Stop recording" : "Record")
    }

    private struct ShutterStyle: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.label.scaleEffect(configuration.isPressed ? 0.93 : 1)
        }
    }
}

private struct SettingsMenu: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Menu {
            Picker("Start recording at", selection: $model.startsAtCurrentFrame) {
                Text("Scene start").tag(false)
                Text("Current frame").tag(true)
            }
            .pickerStyle(.menu)
            Picker("Picture", selection: $model.quality) {
                ForEach(StreamQuality.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.menu)
            Button("Unpair", systemImage: "xmark.circle", role: .destructive) { model.forget() }
        } label: { RoundIcon("gearshape.fill") }
            .accessibilityLabel("Settings")
            .disabled(model.recording != .off)
    }
}

/// Focal lengths to tap, which turn into a dial when dragged.
private struct LensControl: View {
    @Environment(AppModel.self) private var model
    @State private var dragStart: Double?
    @State private var showsDial = false
    private let presets: [Double] = [18, 24, 35, 50, 85]
    private let pointsPerDoubling = 130.0

    var body: some View {
        if let lens = model.lens {
            ZStack {
                if showsDial { dial(lens) } else { buttons(lens) }
            }
            .frame(height: 58)
            .contentShape(.rect)
            .gesture(drag(lens))
            .task(id: dragStart == nil) {
                guard dragStart == nil, showsDial else { return }
                try? await Task.sleep(for: .seconds(1))
                if !Task.isCancelled { withAnimation { showsDial = false } }
            }
            .accessibilityElement(children: .contain)
        }
    }

    private func drag(_ lens: Double) -> some Gesture {
        DragGesture(minimumDistance: 6)
            .onChanged { value in
                let start = dragStart ?? lens
                if dragStart == nil {
                    dragStart = start
                    withAnimation(.easeOut(duration: 0.15)) { showsDial = true }
                }
                model.setLens(start * pow(2, -value.translation.width / pointsPerDoubling))
            }
            .onEnded { _ in dragStart = nil }
    }

    private func buttons(_ lens: Double) -> some View {
        let nearest = presets.min { abs(log($0 / lens)) < abs(log($1 / lens)) }
        return HStack(spacing: 8) {
            ForEach(presets, id: \.self) { preset in
                let isCurrent = preset == nearest
                Button { model.setLens(preset) } label: {
                    Text(isCurrent ? "\(label(lens))mm" : label(preset))
                        .font(.system(size: isCurrent ? 13 : 12, weight: .semibold, design: .rounded).monospacedDigit())
                        .foregroundStyle(isCurrent ? .yellow : .white)
                        .frame(width: isCurrent ? 58 : 36, height: 36)
                        .background(.black.opacity(0.5), in: .capsule)
                        .frame(minHeight: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(label(preset)) millimeter lens")
                .accessibilityAddTraits(isCurrent ? .isSelected : [])
            }
        }
        .padding(.horizontal, 8)
        .background(.black.opacity(0.3), in: .capsule)
        .animation(.snappy(duration: 0.2), value: nearest)
    }

    private func dial(_ lens: Double) -> some View {
        VStack(spacing: 2) {
            Text("\(label(lens))mm").font(.system(.subheadline, design: .rounded, weight: .semibold).monospacedDigit())
                .foregroundStyle(.yellow)
            Canvas { context, size in
                let middle = size.width / 2
                for tick in stride(from: 12.0, through: 200, by: 1) where tick < 50 || tick.truncatingRemainder(dividingBy: 5) == 0 {
                    let x = middle + log2(tick / lens) * pointsPerDoubling
                    guard x > 0, x < size.width else { continue }
                    let isPreset = presets.contains(tick)
                    let height = isPreset ? 16.0 : 9
                    let fade = 1 - abs(x - middle) / middle
                    context.fill(Path(CGRect(x: x - 0.75, y: 0, width: 1.5, height: height)),
                                 with: .color(.white.opacity((isPreset ? 1 : 0.6) * fade)))
                    if isPreset {
                        context.draw(Text(label(tick)).font(.system(size: 10)).foregroundStyle(.white.opacity(fade)),
                                     at: CGPoint(x: x, y: 25))
                    }
                }
                context.fill(Path(CGRect(x: middle - 1, y: 0, width: 2, height: 20)), with: .color(.yellow))
            }
            .frame(width: 300, height: 32)
        }
        .padding(.horizontal, 12).padding(.vertical, 2)
        .background(.black.opacity(0.5), in: .rect(cornerRadius: 16))
        .accessibilityHidden(true)
    }

    private func label(_ lens: Double) -> String { String(Int(lens.rounded())) }
}

// MARK: Information

private struct RecordingClock: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if case .on(let since) = model.recording {
            TimelineView(.periodic(from: since, by: 1)) { context in
                clock(max(0, Int(context.date.timeIntervalSince(since).rounded())))
            }
            .background(.red, in: .rect(cornerRadius: 6))
        } else {
            clock(0).background(.black.opacity(0.4), in: .rect(cornerRadius: 6))
        }
    }

    private func clock(_ seconds: Int) -> some View {
        Text(String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60))
            .font(.system(.title3, weight: .medium).monospacedDigit())
            .padding(.horizontal, 8).padding(.vertical, 2)
            .accessibilityLabel(model.recording == .off ? "Not recording" : "Recording")
    }
}

private struct Readout: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Circle().fill(model.connectionLost ? .orange : .green).frame(width: 6, height: 6)
                Text(model.scene.camera ?? "No camera")
            }
            Text("\(model.frameRate) fps  \(model.delay) ms").foregroundStyle(.white.opacity(0.7))
                .accessibilityLabel("\(model.frameRate) frames per second, \(model.delay) milliseconds delay")
            if model.takesToSend > 0 {
                Label("Sending take", systemImage: "arrow.up.circle").foregroundStyle(.yellow)
            }
        }
        .font(.caption.monospacedDigit())
        .shadow(color: .black, radius: 2)
    }
}

private struct Banner: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.subheadline.weight(.medium)).multilineTextAlignment(.center)
            .padding(.horizontal, 16).padding(.vertical, 9)
            .background(.black.opacity(0.7), in: .rect(cornerRadius: 18))
            .frame(maxWidth: 420)
    }
}

private struct RoundToggle: View {
    @Binding var isOn: Bool
    let on: String
    let off: String
    let label: String

    var body: some View {
        Button { isOn.toggle() } label: { RoundIcon(isOn ? on : off, tint: isOn ? .yellow : .white) }
            .accessibilityLabel(label)
            .accessibilityAddTraits(.isToggle)
            .accessibilityValue(isOn ? "On" : "Off")
    }
}

private struct RoundIcon: View {
    let name: String
    let tint: Color
    init(_ name: String, tint: Color = .white) { self.name = name; self.tint = tint }

    var body: some View {
        Image(systemName: name)
            .font(.system(size: 18, weight: .medium)).foregroundStyle(tint)
            .contentTransition(.symbolEffect(.replace))
            .frame(width: 44, height: 44)
            .background(Color(white: 0.17).opacity(0.8), in: .circle)
    }
}

// MARK: Picture

private struct LiveView: UIViewRepresentable {
    let model: AppModel

    func makeUIView(context: Context) -> Host {
        let view = Host(picture: model.picture)
        view.onLayout = { [weak model] in model?.updateOrientation() }
        model.orientation = { [weak view] in view?.window?.windowScene?.effectiveGeometry.interfaceOrientation }
        return view
    }

    func updateUIView(_ view: Host, context: Context) {}

    final class Host: UIView {
        private let picture: CALayer
        var onLayout: (() -> Void)?

        init(picture: CALayer) {
            self.picture = picture
            super.init(frame: .zero)
            layer.addSublayer(picture)
            // Turning between the two landscape directions doesn't change the size, so layout alone misses it.
            UIDevice.current.beginGeneratingDeviceOrientationNotifications()
            NotificationCenter.default.addObserver(self, selector: #selector(turned),
                                                   name: UIDevice.orientationDidChangeNotification, object: nil)
        }

        required init?(coder: NSCoder) { fatalError("Not used from a storyboard") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { onLayout?() }
        }

        @objc private func turned() {
            // The interface finishes turning shortly after the device does.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.onLayout?() }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            picture.frame = bounds
            CATransaction.commit()
            onLayout?()
        }
    }
}
