import SwiftUI

/// Laid out like a camera: picture edge to edge, shutter under the right thumb, lenses along the bottom.
struct ViewfinderView: View {
    @Environment(AppModel.self) private var model
    enum Panel { case movement, focus }
    @State private var isWide = true
    @State private var panel: Panel?
    @State private var showsTakes = false

    var body: some View {
        ZStack {
            LiveView(model: model).ignoresSafeArea()
            PictureOverlay()
            if let message { Banner(text: message).allowsHitTesting(false) }
            if case .countdown(let left) = model.recording { CountdownNumber(left: left) }
        }
        .overlay(alignment: .top) {
            VStack(spacing: 8) {
                RecordingClock()
                if let notice = model.notice { Banner(text: notice).transition(.opacity) }
            }
            .padding(.top, 10)
            .allowsHitTesting(false)
            .animation(.default, value: model.notice)
        }
        .overlay(alignment: .topLeading) { Readout().padding(12) }
        .overlay(alignment: isWide ? .leading : .bottomLeading) { tools.padding(12).padding(.top, isWide ? 34 : 0) }
        .overlay(alignment: isWide ? .trailing : .bottom) { shutterRail.padding(12) }
        .overlay(alignment: .bottom) { bottomControl.padding(.bottom, isWide ? 10 : 110).padding(.horizontal, isWide ? 90 : 70) }
        .onGeometryChange(for: Bool.self) { $0.size.width > $0.size.height } action: { isWide = $0 }
        .sheet(isPresented: $showsTakes) { TakesView() }
        .persistentSystemOverlays(.hidden)
        .statusBarHidden()
        .sensoryFeedback(.selection, trigger: model.isLocked)
        #if DEBUG
        .task {  // `-showPanel movement|focus|takes`, for screenshots
            switch UserDefaults.standard.string(forKey: "showPanel") {
            case "movement": panel = .movement
            case "focus": panel = .focus
            case "takes": showsTakes = true
            case "reposition": model.isRepositioning = true
            default: break
            }
        }
        #endif
    }

    private var message: String? {
        if model.connectionLost { return "Connection lost. Still recording on this device." }
        if model.isBlenderBusy { return "Blender is busy…" }
        if let problem = model.scene.problem { return problem }
        switch model.tracking {
        case .starting: return "Move the device slowly to start tracking"
        case .limited(let reason), .failed(let reason): return reason
        case .good: return model.hasPicture ? nil : "Waiting for Blender…"
        }
    }

    @ViewBuilder private var bottomControl: some View {
        if let id = model.library.playing {
            Button { model.stopPlaying() } label: {
                Label("Stop \(model.library.takes.first { $0.id == id }?.name ?? "Take")", systemImage: "stop.fill")
                    .font(.headline).padding(.horizontal, 18).frame(height: 46)
                    .background(.black.opacity(0.65), in: .capsule)
            }
            .foregroundStyle(.white)
        } else if model.isRepositioning {
            HStack(spacing: 14) {
                Text("Drag to move · Pinch to go closer · Twist to turn")
                Button("Done") { model.isRepositioning = false }.fontWeight(.semibold).foregroundStyle(.yellow)
            }
            .font(.subheadline).padding(.horizontal, 18).frame(minHeight: 46)
            .background(.black.opacity(0.65), in: .capsule)
        } else {
            switch panel {
            case .movement: MovementPanel()
            case .focus: FocusPanel()
            case nil: LensControl()
            }
        }
    }

    private var tools: some View {
        @Bindable var model = model
        return VStack(spacing: 12) {
            RoundToggle(isOn: $model.isLocked, on: "lock.fill", off: "lock.open", label: "Lock position")
            panelButton(.movement, "Movement", isActive: model.movementScale != 1 || model.smoothing >= 0.01) { tint in
                if model.movementScale == 1 {
                    RoundIcon("figure.walk", tint: tint)
                } else {
                    RoundText(MovementPanel.format(model.movementScale), tint: tint)
                }
            }
            panelButton(.focus, "Focus", isActive: model.scene.dof == true) { RoundIcon("camera.aperture", tint: $0) }
            RoundToggle(isOn: $model.isRepositioning, on: "hand.draw.fill", off: "hand.draw", label: "Reposition")
                .disabled(!model.hasPicture || model.recording != .off || model.library.playing != nil)
            SpotsMenu().disabled(model.recording != .off)
        }
    }

    private func panelButton(_ target: Panel, _ label: String, isActive: Bool,
                             @ViewBuilder icon: (Color) -> some View) -> some View {
        Button { withAnimation(.snappy(duration: 0.2)) { panel = panel == target ? nil : target } } label: {
            icon(isActive ? .yellow : .white)
                .overlay { Circle().strokeBorder(.yellow, lineWidth: panel == target ? 1.5 : 0) }
        }
        .accessibilityLabel(label)
        .accessibilityValue(target == .movement ? MovementPanel.format(model.movementScale) : isActive ? "On" : "Off")
    }

    private var shutterRail: some View {
        let layout = isWide ? AnyLayout(VStackLayout(spacing: 26)) : AnyLayout(HStackLayout(spacing: 40))
        return layout {
            SettingsMenu()
            ShutterButton()
            Button { showsTakes = true } label: { RoundIcon("film.stack") }
                .accessibilityLabel("Takes")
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
        .disabled(!model.hasPicture || model.library.playing != nil)
        .accessibilityLabel(label)
    }

    private var label: String {
        switch model.recording {
        case .off: "Record"
        case .countdown: "Cancel countdown"
        case .starting, .on: "Stop recording"
        }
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
            Section("Recording") {
                Toggle("Record Sound", systemImage: "mic", isOn: $model.recordsAudio)
                Picker("Countdown", systemImage: "timer", selection: $model.countdown) {
                    Text("Off").tag(0)
                    ForEach([3, 5, 10], id: \.self) { Text("\($0) seconds").tag($0) }
                }
                .pickerStyle(.menu)
                Picker("Start At", systemImage: "backward.end", selection: $model.startsAtCurrentFrame) {
                    Text("Scene start").tag(false)
                    Text("Current frame").tag(true)
                }
                .pickerStyle(.menu)
            }
            Section("Picture") {
                Menu("Guides", systemImage: "grid") {
                    Toggle("Grid", isOn: $model.guides.thirds)
                    Toggle("Level", isOn: $model.guides.level)
                    Toggle("Safe Areas", isOn: $model.guides.safeAreas)
                    Picker("Frame", selection: $model.guides.mask) {
                        ForEach(Guides.Mask.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.menu)
                }
                Picker("Shading", systemImage: "circle.lefthalf.filled",
                       selection: Binding { model.scene.shading ?? "SOLID" } set: { model.setShading($0) }) {
                    Text("Solid").tag("SOLID")
                    Text("Material Preview").tag("MATERIAL")
                    Text("Rendered").tag("RENDERED")
                }
                .pickerStyle(.menu)
                Picker("Quality", systemImage: "sparkles.tv", selection: $model.quality) {
                    ForEach(StreamQuality.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.menu)
            }
            Button("Unpair", systemImage: "xmark.circle", role: .destructive) { model.forget() }
        } label: { RoundIcon("gearshape.fill") }
            .accessibilityLabel("Settings")
            .disabled(model.recording != .off)
    }
}

private struct SpotsMenu: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Menu {
            Button("Return to Start", systemImage: "arrow.counterclockwise") { model.recenter() }
            Button("Save This Spot", systemImage: "plus") { model.saveSpot() }
            if !model.library.spots.isEmpty {
                Section("Go To") {
                    ForEach(model.library.spots) { spot in
                        Button(spot.name, systemImage: "mappin") { model.go(to: spot) }
                    }
                }
                Menu("Delete Spot", systemImage: "trash") {
                    ForEach(model.library.spots) { spot in
                        Button(spot.name, role: .destructive) { model.delete(spot) }
                    }
                }
            }
        } label: { RoundIcon("mappin.and.ellipse") }
            .accessibilityLabel("Camera spots")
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
            if model.library.cameras.count > 1, model.recording == .off {
                Menu {
                    Picker("Camera", selection: Binding { model.scene.camera ?? "" } set: { model.useCamera($0) }) {
                        ForEach(model.library.cameras, id: \.self) { Text($0).tag($0) }
                    }
                } label: {
                    HStack(spacing: 6) { name; Image(systemName: "chevron.down").imageScale(.small) }
                        .foregroundStyle(.white).padding(.vertical, 6).contentShape(.rect)
                }
                .padding(.vertical, -6)
                .accessibilityLabel("Camera, \(model.scene.camera ?? "none")")
            } else {
                name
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

    private var name: some View {
        HStack(spacing: 6) {
            Circle().fill(model.connectionLost ? .orange : .green).frame(width: 6, height: 6)
            Text(model.scene.camera ?? "No camera")
        }
    }
}

private struct CountdownNumber: View {
    let left: Int
    var body: some View {
        Text("\(left)")
            .font(.system(size: 150, weight: .light, design: .rounded))
            .contentTransition(.numericText(countsDown: true))
            .animation(.snappy, value: left)
            .shadow(color: .black.opacity(0.6), radius: 8)
            .sensoryFeedback(.impact, trigger: left)
            .allowsHitTesting(false)
            .accessibilityLabel("Recording in \(left)")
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

private struct RoundText: View {
    let text: String
    let tint: Color
    init(_ text: String, tint: Color) { self.text = text; self.tint = tint }

    var body: some View {
        Text(text)
            .font(.system(size: 14, weight: .semibold, design: .rounded).monospacedDigit()).foregroundStyle(tint)
            .minimumScaleFactor(0.6).lineLimit(1).padding(4)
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
