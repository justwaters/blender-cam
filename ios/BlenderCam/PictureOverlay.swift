import SwiftUI

struct Guides: Codable, Equatable {
    enum Mask: String, Codable, CaseIterable, Identifiable {
        case none, wide, flat, classic, square, vertical
        var id: Self { self }
        var label: String {
            switch self {
            case .none: "Off"
            case .wide: "2.39:1"
            case .flat: "1.85:1"
            case .classic: "4:3"
            case .square: "1:1"
            case .vertical: "9:16"
            }
        }
        var aspect: Double? {
            switch self {
            case .none: nil
            case .wide: 2.39
            case .flat: 1.85
            case .classic: 4 / 3
            case .square: 1
            case .vertical: 9 / 16
            }
        }
    }

    var thirds = false
    var safeAreas = false
    var level = false
    var mask = Mask.none

    static func load() -> Guides {
        UserDefaults.standard.data(forKey: "guides").flatMap { try? JSONDecoder().decode(Guides.self, from: $0) } ?? Guides()
    }
    func save() { UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: "guides") }
}

extension CGRect {
    /// The largest centred rectangle with this shape that fits inside.
    func fitting(aspect: Double) -> CGRect {
        let size = width / height > aspect ? CGSize(width: height * aspect, height: height)
                                           : CGSize(width: width, height: width / aspect)
        return CGRect(x: midX - size.width / 2, y: midY - size.height / 2, width: size.width, height: size.height)
    }
}

/// Guides drawn exactly over the picture, and tapping it to focus.
struct PictureOverlay: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        GeometryReader { geometry in
            let picture = CGRect(origin: .zero, size: geometry.size).fitting(aspect: model.pictureAspect)
            let frame = model.guides.mask.aspect.map { picture.fitting(aspect: $0) } ?? picture
            ZStack {
                Color.clear.contentShape(.rect).onTapGesture { location in
                    guard model.hasPicture, picture.contains(location) else { return }
                    let point = CGPoint(x: (location.x - picture.minX) / picture.width,
                                        y: (location.y - picture.minY) / picture.height)
                    if model.isPickingColor { model.pickColor(at: point) } else { model.focus(at: point) }
                }
                .accessibilityLabel("Live view")
                .accessibilityHint(model.isPickingColor ? "Tap the screen behind the person" : "Tap to focus")
                if model.isRepositioning, model.hasPicture { RepositionSurface(model: model, picture: picture) }
                if model.hasPicture { guides(picture, frame).allowsHitTesting(false) }
                if let point = model.focusPoint {
                    FocusBox()
                        .position(x: picture.minX + point.x * picture.width, y: picture.minY + point.y * picture.height)
                        .id("\(point.x) \(point.y)")
                        .allowsHitTesting(false)
                }
            }
        }
        .ignoresSafeArea()
    }

    @ViewBuilder private func guides(_ picture: CGRect, _ frame: CGRect) -> some View {
        if frame != picture {
            Path { $0.addRect(picture); $0.addRect(frame) }.fill(.black.opacity(0.65), style: FillStyle(eoFill: true))
        }
        if model.guides.thirds {
            Path { path in
                for i in 1...2 {
                    let x = frame.minX + frame.width * Double(i) / 3, y = frame.minY + frame.height * Double(i) / 3
                    path.move(to: CGPoint(x: x, y: frame.minY)); path.addLine(to: CGPoint(x: x, y: frame.maxY))
                    path.move(to: CGPoint(x: frame.minX, y: y)); path.addLine(to: CGPoint(x: frame.maxX, y: y))
                }
            }
            .stroke(.white.opacity(0.45), lineWidth: 0.7)
        }
        if model.guides.safeAreas {
            Path { path in  // Action safe and title safe
                for inset in [0.035, 0.05] { path.addRect(frame.insetBy(dx: frame.width * inset, dy: frame.height * inset)) }
            }
            .stroke(.white.opacity(0.5), style: StrokeStyle(lineWidth: 0.7, dash: [5, 4]))
        }
        if model.guides.level { LevelLine().position(x: frame.midX, y: frame.midY) }
    }
}

/// One or two fingers drag, pinch and twist at the same time, which SwiftUI's gestures can't do together
/// without losing track of the point between the fingers.
private struct RepositionSurface: UIViewRepresentable {
    let model: AppModel
    let picture: CGRect

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeUIView(context: Context) -> UIView {
        let view = Surface()
        view.isMultipleTouchEnabled = true
        view.isAccessibilityElement = true
        view.accessibilityLabel = "Reposition"
        view.accessibilityHint = "Drag to move, pinch to go closer, twist to turn, or drag with three fingers to move along one axis"
        let coordinator = context.coordinator
        let pan = UIPanGestureRecognizer(target: coordinator, action: #selector(Coordinator.pan))
        pan.maximumNumberOfTouches = 2
        for recognizer in [pan, UIPinchGestureRecognizer(target: coordinator, action: #selector(Coordinator.pinch)),
                           UIRotationGestureRecognizer(target: coordinator, action: #selector(Coordinator.twist))] {
            recognizer.delegate = coordinator
            view.addGestureRecognizer(recognizer)
        }
        let slide = UIPanGestureRecognizer(target: coordinator, action: #selector(Coordinator.slide))
        slide.minimumNumberOfTouches = 3
        slide.maximumNumberOfTouches = 3
        slide.delegate = coordinator
        view.addGestureRecognizer(slide)
        return view
    }

    /// Three fingers would otherwise also bring up the system's undo and copy controls.
    private final class Surface: UIView {
        override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }
    }

    func updateUIView(_ view: UIView, context: Context) { context.coordinator.picture = picture }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        private let model: AppModel
        var picture = CGRect.zero
        private var active = 0

        init(model: AppModel) { self.model = model }

        func gestureRecognizer(_: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith _: UIGestureRecognizer) -> Bool { true }

        /// Asks for the distance once, when the first finger starts moving.
        private func track(_ gesture: UIGestureRecognizer) {
            switch gesture.state {
            case .began:
                active += 1
                guard active == 1, picture.width > 0 else { return }
                let point = gesture.location(in: gesture.view)
                model.beginReposition(at: CGPoint(x: (point.x - picture.minX) / picture.width,
                                                  y: (point.y - picture.minY) / picture.height))
            case .ended, .cancelled, .failed: active = max(0, active - 1)
            default: break
            }
        }

        @objc func pan(_ gesture: UIPanGestureRecognizer) {
            track(gesture)
            let moved = gesture.translation(in: gesture.view)
            gesture.setTranslation(.zero, in: gesture.view)
            guard gesture.state == .changed, picture.width > 0 else { return }
            model.reposition(drag: CGSize(width: moved.x / picture.width, height: moved.y / picture.width))
        }

        @objc func slide(_ gesture: UIPanGestureRecognizer) {
            track(gesture)
            let others = gesture.view?.gestureRecognizers?.filter { $0 !== gesture } ?? []
            let moved = gesture.translation(in: gesture.view)
            switch gesture.state {
            case .began: others.forEach { $0.isEnabled = false }  // Fingers land one by one, so these may have started.
            case .changed where picture.width > 0:
                // A few points of travel show which way the drag goes.
                guard model.slideAxis != nil || hypot(moved.x, moved.y) > 8 else { return }
                gesture.setTranslation(.zero, in: gesture.view)
                model.slide(CGSize(width: moved.x / picture.width, height: moved.y / picture.width))
            case .ended, .cancelled, .failed:
                others.forEach { $0.isEnabled = true }
                model.endSlide()
            default: break
            }
        }

        @objc func pinch(_ gesture: UIPinchGestureRecognizer) {
            track(gesture)
            if gesture.state == .changed { model.reposition(zoom: gesture.scale) }
            gesture.scale = 1
        }

        @objc func twist(_ gesture: UIRotationGestureRecognizer) {
            track(gesture)
            if gesture.state == .changed { model.reposition(twist: gesture.rotation) }
            gesture.rotation = 0
        }
    }
}

private struct LevelLine: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let isLevel = abs(model.roll) < 0.6
        ZStack {
            HStack(spacing: 116) {
                Rectangle().frame(width: 18, height: 1.5)
                Rectangle().frame(width: 18, height: 1.5)
            }
            .foregroundStyle(isLevel ? .yellow : .white.opacity(0.7))
            Rectangle().frame(width: 104, height: 1.5)
                .foregroundStyle(isLevel ? .yellow : .white)
                .rotationEffect(.degrees(isLevel ? 0 : model.roll))
        }
        .shadow(color: .black.opacity(0.5), radius: 1)
        .sensoryFeedback(.alignment, trigger: isLevel) { _, now in now }
        .accessibilityHidden(true)
    }
}

private struct FocusBox: View {
    @State private var settled = false
    var body: some View {
        Rectangle().stroke(.yellow, lineWidth: 1.5)
            .overlay(alignment: .top) { Rectangle().fill(.yellow).frame(width: 1.5, height: 6) }
            .overlay(alignment: .bottom) { Rectangle().fill(.yellow).frame(width: 1.5, height: 6) }
            .overlay(alignment: .leading) { Rectangle().fill(.yellow).frame(width: 6, height: 1.5) }
            .overlay(alignment: .trailing) { Rectangle().fill(.yellow).frame(width: 6, height: 1.5) }
            .frame(width: 74, height: 74)
            .scaleEffect(settled ? 1 : 1.4)
            .onAppear { withAnimation(.easeOut(duration: 0.2)) { settled = true } }
    }
}
