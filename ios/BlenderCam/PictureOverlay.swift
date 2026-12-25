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
                    model.focus(at: CGPoint(x: (location.x - picture.minX) / picture.width,
                                            y: (location.y - picture.minY) / picture.height))
                }
                .accessibilityLabel("Live view")
                .accessibilityHint("Tap to focus")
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
