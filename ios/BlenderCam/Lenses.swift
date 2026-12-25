import AVFoundation

/// The focal lengths offered in the viewfinder.
struct LensKit: Codable, Equatable {
    static let common = [14, 18, 21, 24, 28, 35, 40, 50, 65, 85, 100, 135, 200]
    static let range = 12...200
    /// More than this don't fit next to the other controls.
    static let limit = 8

    /// Shown in the viewfinder, shortest first.
    private(set) var shown = [18, 24, 35, 50, 85]
    /// Added by the user, whether or not they're shown.
    private(set) var custom: [Int] = []

    var isFull: Bool { shown.count >= Self.limit }

    /// The last one stays, so there's always something to tap or drag.
    func canToggle(_ lens: Int) -> Bool { shown.contains(lens) ? shown.count > 1 : !isFull }

    mutating func toggle(_ lens: Int) {
        guard canToggle(lens) else { return }
        if let index = shown.firstIndex(of: lens) { shown.remove(at: index) } else { shown = (shown + [lens]).sorted() }
    }

    /// `suggested` are already on the page, so they don't become custom ones too.
    mutating func add(_ lens: Int, suggested: [Int]) {
        guard Self.range.contains(lens) else { return }
        if !suggested.contains(lens), !custom.contains(lens) { custom = (custom + [lens]).sorted() }
        if !shown.contains(lens) { toggle(lens) }
    }

    mutating func remove(custom lens: Int) {
        custom.removeAll { $0 == lens }
        if shown.contains(lens) { toggle(lens) }
    }

    static func load() -> LensKit {
        UserDefaults.standard.data(forKey: "lensKit").flatMap { try? JSONDecoder().decode(LensKit.self, from: $0) } ?? LensKit()
    }
    func save() { UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: "lensKit") }
}

/// A camera built into this device, as its 35 mm equivalent.
struct BuiltInLens: Identifiable, Equatable, Sendable {
    let name: String
    let millimeters: Int
    var id: String { name }

    static func all() -> [BuiltInLens] {
        #if targetEnvironment(simulator)
        return [.init(name: "Ultra Wide", millimeters: 13), .init(name: "Main", millimeters: 24),
                .init(name: "Main 2×", millimeters: 48), .init(name: "Telephoto", millimeters: 77)]
        #else
        let kinds: [(AVCaptureDevice.DeviceType, String)] = [
            (.builtInUltraWideCamera, "Ultra Wide"), (.builtInWideAngleCamera, "Main"), (.builtInTelephotoCamera, "Telephoto")]
        return kinds.flatMap { type, name -> [BuiltInLens] in
            guard let camera = AVCaptureDevice.default(type, for: .video, position: .back),
                  let base = focalLength(of: camera) else { return [] }
            // Cameras with enough pixels also have a sharp crop that Apple counts as another lens.
            let crops = Set(camera.formats.flatMap(\.secondaryNativeResolutionZoomFactors).map { Double($0) }).sorted()
            return [BuiltInLens(name: name, millimeters: Int(base.rounded()))] + crops.map {
                BuiltInLens(name: "\(name) \($0.formatted(.number.precision(.fractionLength(0...1))))×",
                            millimeters: Int((base * $0).rounded()))
            }
        }
        #endif
    }

    private static func focalLength(of camera: AVCaptureDevice) -> Double? {
        if #available(iOS 26, *), camera.nominalFocalLengthIn35mmFilm > 0 { return Double(camera.nominalFocalLengthIn35mmFilm) }
        // The widest 4:3 format uses the whole sensor.
        let widest = camera.formats.filter {
            let size = CMVideoFormatDescriptionGetDimensions($0.formatDescription)
            return abs(Double(size.width) / Double(max(1, size.height)) - 4 / 3) < 0.02
        }.map(\.videoFieldOfView).max()
        return widest.flatMap { equivalent(horizontalDegrees: Double($0)) }
    }

    /// Compares diagonals, as the 35 mm equivalents that phone makers print do.
    static func equivalent(horizontalDegrees: Double) -> Double? {
        guard horizontalDegrees > 0, horizontalDegrees < 180 else { return nil }
        let diagonal = 2 * tan(horizontalDegrees * .pi / 360) * 1.25  // 4:3, so the diagonal is 5/4 of the width.
        return 43.27 / diagonal
    }
}
