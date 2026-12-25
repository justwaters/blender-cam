import Compression
import Metal
import QuartzCore
import UIKit
import os

/// A screen's color as the camera sees it, from 0 to 1.
struct KeyColor: Codable, Equatable, Sendable {
    var red, green, blue: Double
    static let blueScreen = KeyColor(red: 0.12, green: 0.24, blue: 0.63)

    /// The color without its brightness. Keep in step with `direction` in person.py.
    private var tint: SIMD3<Double> {
        let color = SIMD3(red, green, blue)
        return color - color.sum() / 3
    }
    private var saturation: Double { (tint * tint).sum().squareRoot() }
    /// Grays can't be told apart from shadows, hair and clothes.
    var isTooGray: Bool { saturation < 0.12 }
    /// Which way the color differs from gray, and by how much.
    var direction: SIMD4<Float> { SIMD4(SIMD3<Float>(tint / max(saturation, 1e-6)), Float(saturation)) }
}

/// Filming a person in front of a green screen, or one of another color.
struct GreenScreenSettings: Codable, Equatable, Sendable {
    var isOn = false
    /// 0 only removes strong greens, 1 removes faint ones too.
    var strength = 0.5
    var isCustom = false
    /// The screen's color when `isCustom`.
    var color = KeyColor.blueScreen
    /// Off puts the person in front of the whole scene. On lets objects nearer than `distance` cover them.
    var isPlaced = false
    var distance = 3.0
    static let range = 0.5...30.0

    /// In metres, or 0 for in front of everything, which is how Blender is told.
    var sentDistance: Double { isPlaced ? distance : 0 }
    /// Nil for the usual green.
    var key: KeyColor? { isCustom ? color : nil }

    static func load() -> Self {
        UserDefaults.standard.data(forKey: "greenScreen").flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? Self()
    }
    func save() { UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: "greenScreen") }
}

extension GreenScreenSettings {
    /// Settings saved by older versions don't have every value.
    init(from decoder: Decoder) throws {
        self.init()
        let saved = try decoder.container(keyedBy: CodingKeys.self)
        isOn = try saved.decodeIfPresent(Bool.self, forKey: .isOn) ?? isOn
        strength = try saved.decodeIfPresent(Double.self, forKey: .strength) ?? strength
        isCustom = try saved.decodeIfPresent(Bool.self, forKey: .isCustom) ?? isCustom
        color = try saved.decodeIfPresent(KeyColor.self, forKey: .color) ?? color
        isPlaced = try saved.decodeIfPresent(Bool.self, forKey: .isPlaced) ?? isPlaced
        distance = try saved.decodeIfPresent(Double.self, forKey: .distance) ?? distance
    }
}

/// A picture from the device's camera, as the sensor sees it: always landscape.
struct CameraFrame: @unchecked Sendable {
    var buffer: CVPixelBuffer
    var time: TimeInterval
    /// Width of the view per metre of distance.
    var spread: Double
    /// How far the sensor's picture has to turn anticlockwise to be upright, in degrees.
    var turn: Double

    var aspect: Double { Double(CVPixelBufferGetHeight(buffer)) / Double(max(1, CVPixelBufferGetWidth(buffer))) }
    /// Width of the upright view per metre of distance.
    var uprightSpread: Double { abs(turn) == 90 ? spread * aspect : spread }

    /// Where the camera saw what's at `point` in Blender's picture. Both run from 0 to 1 from the top left.
    /// Keep in step with the `person` shader.
    func position(of point: CGPoint, viewSpread: Double, pictureAspect: Double) -> CGPoint? {
        let x = (point.x - 0.5) * viewSpread, y = (0.5 - point.y) / pictureAspect * viewSpread
        let angle = turn * .pi / 180
        let at = CGPoint(x: (x * cos(angle) + y * sin(angle)) / spread + 0.5,
                         y: -(y * cos(angle) - x * sin(angle)) / aspect / spread + 0.5)
        return (0...1).contains(at.x) && (0...1).contains(at.y) ? at : nil
    }

    /// The average color of a small area.
    func color(at point: CGPoint) -> KeyColor? {
        guard CVPixelBufferGetPlaneCount(buffer) == 2 else { return nil }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        func average(_ plane: Int, _ channel: Int, of channels: Int) -> Double? {
            guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane)?.assumingMemoryBound(to: UInt8.self) else { return nil }
            let width = CVPixelBufferGetWidthOfPlane(buffer, plane), height = CVPixelBufferGetHeightOfPlane(buffer, plane)
            let row = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane), reach = max(1, width / 100)
            let x = min(max(Int(point.x * Double(width)), 0), width - 1), y = min(max(Int(point.y * Double(height)), 0), height - 1)
            var total = 0, count = 0
            for v in max(0, y - reach)...min(height - 1, y + reach) {
                for u in max(0, x - reach)...min(width - 1, x + reach) {
                    total += Int(base[v * row + u * channels + channel])
                    count += 1
                }
            }
            return Double(total) / Double(count) / 255
        }
        guard let y = average(0, 0, of: 1), let cb = average(1, 0, of: 2), let cr = average(1, 1, of: 2) else { return nil }
        let (b, r) = (cb - 0.5, cr - 0.5)
        func limit(_ value: Double) -> Double { min(1, max(0, value)) }
        return KeyColor(red: limit(y + 1.402 * r), green: limit(y - 0.3441 * b - 0.7141 * r), blue: limit(y + 1.772 * b))
    }

    static func turn(for orientation: UIInterfaceOrientation) -> Double {
        switch orientation {
        case .landscapeLeft: 180
        case .portrait: -90
        case .portraitUpsideDown: 90
        default: 0
        }
    }
}

/// What Blender says about one video frame: how wide its view is, and what covers the person.
struct PersonView: Sendable {
    var frame: UInt32
    var spread: Double
    var width = 0
    var height = 0
    var cover = Data()

    init?(payload: Data) {
        let bytes = [UInt8](payload.prefix(12))
        guard bytes.count == 12 else { return nil }
        func number(_ range: Range<Int>) -> UInt32 { range.reversed().reduce(0) { $0 << 8 | UInt32(bytes[$1]) } }
        frame = number(0..<4)
        spread = Double(Float(bitPattern: number(4..<8)))
        guard spread.isFinite, spread > 0 else { return nil }
        let size = (Int(number(8..<10)), Int(number(10..<12)))
        guard size.0 > 0, size.1 > 0, size.0 <= 1024, size.1 <= 1024 else { return }
        // Never unpacks more than the size it announced, plus one byte that shows there was more.
        let expected = size.0 * size.1
        let packed = [UInt8](payload.dropFirst(12))
        var data = Data(count: expected + 1)
        let count = data.withUnsafeMutableBytes { target in
            compression_decode_buffer(target.bindMemory(to: UInt8.self).baseAddress!, expected + 1,
                                      packed, packed.count, nil, COMPRESSION_ZLIB)
        }
        guard count == expected else { return nil }
        data.removeLast()
        (width, height, cover) = (size.0, size.1, data)
    }
}

/// Removes the screen from camera frames and draws the person over Blender's picture.
///
/// Blender's picture is always a little late, so recent frames are kept and the one from the same moment
/// is shown. Otherwise the person would slide around whenever the device moves.
final class GreenScreen: @unchecked Sendable {
    private struct Slot { var texture: MTLTexture; var time = 0.0; var spread = 1.0; var aspect = 0.75; var turn = 0.0 }

    private struct KeyValues {
        var direction = SIMD4<Float>()  // For a custom color
        var fadeStart: Float = 0
        var gone: Float = 1
        var mode: Float  // 0 removes green, 1 a custom color, 2 nothing
        var padding: Float = 0
    }
    /// A color to read from the next camera frame.
    private struct Sample { var point: CGPoint; var viewSpread: Double; var pictureAspect: Double; var done: @Sendable (KeyColor?) -> Void }
    private struct DrawValues {
        var size: SIMD2<Float>
        var turn: SIMD2<Float>  // cosine and sine
        var pictureAspect: Float
        var viewSpread: Float
        var cameraSpread: Float
        var cameraAspect: Float
        var hasCover: Float
        var padding: Float = 0
    }

    let layer = CAMetalLayer()
    private static let kept = 24
    private static let width = 960
    private let device: MTLDevice
    private let commands: MTLCommandQueue
    private let key: MTLComputePipelineState
    private let draw: MTLRenderPipelineState
    private let lock = NSLock()
    private var cache: CVMetalTextureCache?
    private var slots: [Slot] = []
    private var next = 0
    private var cover: MTLTexture?
    private var sample: Sample?

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let commands = device.makeCommandQueue(),
              // Compiled here so that building the app doesn't need the separate Metal toolchain.
              let library = try? device.makeLibrary(source: Self.shaders, options: nil),
              let keyFunction = library.makeFunction(name: "keyOut"),
              let key = try? device.makeComputePipelineState(function: keyFunction) else { return nil }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "fill")
        descriptor.fragmentFunction = library.makeFunction(name: "person")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        guard let draw = try? device.makeRenderPipelineState(descriptor: descriptor) else { return nil }
        (self.device, self.commands, self.key, self.draw) = (device, commands, key, draw)
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.isOpaque = false
        layer.isHidden = true
        layer.presentsWithTransaction = true  // Changes together with Blender's picture.
    }

    /// For green, how much it exceeds red and blue. For a custom color, the share of that color's own strength.
    /// Keep in step with `limits` in person.py.
    static func limits(_ strength: Double, custom: Bool = false) -> (fadeStart: Double, gone: Double) {
        let strength = min(1, max(0, strength))
        let gone = custom ? 0.9 - 0.7 * strength : 0.38 - 0.32 * strength
        return (gone * 0.3, gone)
    }

    func clear() {
        lock.withLock { slots = []; next = 0; cover = nil; sample = nil }
    }

    // MARK: Keying

    /// Reads the color at `point` in Blender's picture, or nil if the camera doesn't see that far.
    func readColor(at point: CGPoint, viewSpread: Double, pictureAspect: Double, done: @escaping @Sendable (KeyColor?) -> Void) {
        lock.withLock { sample = Sample(point: point, viewSpread: viewSpread, pictureAspect: pictureAspect, done: done) }
    }

    /// `color` is nil for green. `untouched` keeps the whole picture, for choosing a color in it.
    @discardableResult
    func add(_ frame: CameraFrame, strength: Double, color custom: KeyColor? = nil, untouched: Bool = false, wait: Bool = false) -> MTLTexture? {
        if let sample = lock.withLock({ defer { sample = nil }; return sample }) {
            sample.done(frame.position(of: sample.point, viewSpread: sample.viewSpread, pictureAspect: sample.pictureAspect)
                .flatMap(frame.color))
        }
        guard let cache, CVPixelBufferGetPlaneCount(frame.buffer) == 2 else { return nil }
        func plane(_ index: Int, _ format: MTLPixelFormat) -> CVMetalTexture? {
            var texture: CVMetalTexture?
            CVMetalTextureCacheCreateTextureFromImage(
                nil, cache, frame.buffer, nil, format, CVPixelBufferGetWidthOfPlane(frame.buffer, index),
                CVPixelBufferGetHeightOfPlane(frame.buffer, index), index, &texture)
            return texture
        }
        guard let bright = plane(0, .r8Unorm), let color = plane(1, .rg8Unorm),
              let brightTexture = CVMetalTextureGetTexture(bright), let colorTexture = CVMetalTextureGetTexture(color),
              let buffer = commands.makeCommandBuffer(), let encoder = buffer.makeComputeCommandEncoder(),
              let index = reserve(aspect: frame.aspect) else { return nil }
        let target = lock.withLock { slots.indices.contains(index) ? slots[index].texture : nil }
        guard let target else { encoder.endEncoding(); return nil }
        let (start, gone) = Self.limits(strength, custom: custom != nil)
        var values = KeyValues(direction: custom?.direction ?? SIMD4(), fadeStart: Float(start), gone: Float(gone),
                               mode: untouched || custom?.isTooGray == true ? 2 : custom == nil ? 0 : 1)
        encoder.setComputePipelineState(key)
        encoder.setTexture(brightTexture, index: 0)
        encoder.setTexture(colorTexture, index: 1)
        encoder.setTexture(target, index: 2)
        encoder.setBytes(&values, length: MemoryLayout<KeyValues>.stride, index: 0)
        encoder.dispatchThreadgroups(MTLSize(width: (target.width + 15) / 16, height: (target.height + 15) / 16, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        encoder.endEncoding()
        nonisolated(unsafe) let inUse = (bright, color, frame.buffer)
        buffer.addCompletedHandler { _ in _ = inUse }  // The camera's memory has to last until the GPU is done.
        buffer.commit()
        if wait { buffer.waitUntilCompleted() }
        lock.withLock {
            guard slots.indices.contains(index) else { return }
            slots[index].time = frame.time
            slots[index].spread = frame.spread
            slots[index].aspect = frame.aspect
            slots[index].turn = frame.turn
        }
        return target
    }

    /// The slot to overwrite, which is the oldest one.
    private func reserve(aspect: Double) -> Int? {
        lock.withLock {
            let height = Int((Double(Self.width) * aspect).rounded())
            if slots.first?.texture.height != height { slots = []; next = 0 }
            if slots.count < Self.kept {
                let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .rgba8Unorm, width: Self.width, height: height, mipmapped: false)
                descriptor.usage = [.shaderRead, .shaderWrite]
                #if targetEnvironment(simulator)
                descriptor.storageMode = .shared
                #else
                descriptor.storageMode = .private
                #endif
                guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
                slots.append(Slot(texture: texture))
                return slots.count - 1
            }
            next = (next + 1) % slots.count
            slots[next].time = 0  // Not to be shown while it's being written.
            return next
        }
    }

    // MARK: Drawing

    /// Which of the kept frames to show with a Blender picture of the moment `time`.
    static func nearest(_ times: [TimeInterval], to time: TimeInterval) -> Int? {
        times.indices.filter { times[$0] > 0 }.min { abs(times[$0] - time) < abs(times[$1] - time) }
    }

    /// Call inside the transaction that shows Blender's picture.
    @MainActor
    func show(at time: TimeInterval, view: PersonView, pictureAspect: Double) {
        let slot = lock.withLock { Self.nearest(slots.map(\.time), to: time).map { slots[$0] } }
        guard let slot, layer.drawableSize.width > 0, let drawable = layer.nextDrawable(),
              let buffer = commands.makeCommandBuffer() else { return }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        encode(slot, view: view, pictureAspect: pictureAspect, pass: pass, size: layer.drawableSize, into: buffer)
        layer.isHidden = false
        buffer.commit()
        buffer.waitUntilScheduled()
        drawable.present()
    }

    private func encode(_ slot: Slot, view: PersonView, pictureAspect: Double, pass: MTLRenderPassDescriptor,
                        size: CGSize, into buffer: MTLCommandBuffer) {
        guard let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        let angle = Float(slot.turn * .pi / 180)
        var values = DrawValues(size: [Float(size.width), Float(size.height)], turn: [cos(angle), sin(angle)],
                                pictureAspect: Float(pictureAspect), viewSpread: Float(view.spread),
                                cameraSpread: Float(slot.spread), cameraAspect: Float(slot.aspect),
                                hasCover: view.width > 0 ? 1 : 0)
        let mask = view.width > 0 ? makeCover(view) : nil
        if mask == nil { values.hasCover = 0 }
        encoder.setRenderPipelineState(draw)
        encoder.setFragmentTexture(slot.texture, index: 0)
        encoder.setFragmentTexture(mask ?? slot.texture, index: 1)
        encoder.setFragmentBytes(&values, length: MemoryLayout<DrawValues>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
    }

    /// A new texture each time, since the GPU may still be reading the last one.
    private func makeCover(_ view: PersonView) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r8Unorm, width: view.width, height: view.height, mipmapped: false)
        let texture = device.makeTexture(descriptor: descriptor)
        view.cover.withUnsafeBytes {
            texture?.replace(region: MTLRegionMake2D(0, 0, view.width, view.height), mipmapLevel: 0,
                             withBytes: $0.baseAddress!, bytesPerRow: view.width)
        }
        return texture
    }

    /// Draws the newest frame into memory as BGRA, for tests.
    func snapshot(view: PersonView, pictureAspect: Double, width: Int, height: Int) -> [UInt8]? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        descriptor.usage = .renderTarget
        descriptor.storageMode = .shared
        guard let slot = lock.withLock({ slots.max { $0.time < $1.time } }),
              let target = device.makeTexture(descriptor: descriptor), let buffer = commands.makeCommandBuffer() else { return nil }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        encode(slot, view: view, pictureAspect: pictureAspect, pass: pass, size: CGSize(width: width, height: height), into: buffer)
        buffer.commit()
        buffer.waitUntilCompleted()
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        target.getBytes(&bytes, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        return bytes
    }

    private static let shaders = """
    #include <metal_stdlib>
    using namespace metal;
    constexpr sampler smooth(filter::linear, address::clamp_to_edge);

    struct KeyValues { float4 direction; float fadeStart, gone, mode, padding; };

    kernel void keyOut(texture2d<float> bright [[texture(0)]], texture2d<float> color [[texture(1)]],
                       texture2d<float, access::write> result [[texture(2)]],
                       constant KeyValues &values [[buffer(0)]], uint2 at [[thread_position_in_grid]]) {
        if (at.x >= result.get_width() || at.y >= result.get_height()) return;
        float2 uv = (float2(at) + 0.5) / float2(result.get_width(), result.get_height());
        float y = bright.sample(smooth, uv, level(0)).r;
        float2 c = color.sample(smooth, uv, level(0)).rg - 0.5;
        float3 rgb = saturate(float3(y + 1.402 * c.y, y - 0.3441 * c.x - 0.7141 * c.y, y + 1.772 * c.x));
        float amount = 0;
        if (values.mode < 0.5) {
            float other = max(rgb.r, rgb.b);
            amount = rgb.g - other;
            rgb.g = min(rgb.g, other);  // Takes away the green light the screen throws on people.
        } else if (values.mode < 1.5) {
            // How far the pixel goes from gray towards the color, less how far it strays to either side.
            float3 tint = rgb - (rgb.r + rgb.g + rgb.b) / 3;
            float along = dot(tint, values.direction.xyz);
            float extra = max(0.0, along - length(tint - along * values.direction.xyz));
            amount = extra / values.direction.w;
            rgb = saturate(rgb - extra * values.direction.xyz);
        }
        float alpha = 1 - saturate((amount - values.fadeStart) / (values.gone - values.fadeStart));
        result.write(float4(rgb * alpha, alpha), at);
    }

    struct Corner { float4 position [[position]]; };
    vertex Corner fill(uint id [[vertex_id]]) {
        return { float4(id == 1 ? 3 : -1, id == 2 ? 3 : -1, 0, 1) };
    }

    struct DrawValues {
        float2 size, turn;
        float pictureAspect, viewSpread, cameraSpread, cameraAspect, hasCover, padding;
    };

    fragment float4 person(Corner in [[stage_in]], texture2d<float> filmed [[texture(0)]],
                           texture2d<float> cover [[texture(1)]], constant DrawValues &v [[buffer(0)]]) {
        // Where this is in Blender's picture, which is fitted into the screen.
        float2 picture = float2(min(v.size.x, v.size.y * v.pictureAspect), 0);
        picture.y = picture.x / v.pictureAspect;
        float2 uv = (in.position.xy - (v.size - picture) / 2) / picture;
        if (any(uv < 0) || any(uv > 1)) return 0;
        // The direction it looks in, and where the device's camera saw that.
        float2 look = float2(uv.x - 0.5, (0.5 - uv.y) / v.pictureAspect) * v.viewSpread;
        look = float2(look.x * v.turn.x + look.y * v.turn.y, look.y * v.turn.x - look.x * v.turn.y);
        float2 at = float2(look.x, -look.y / v.cameraAspect) / v.cameraSpread + 0.5;
        if (any(at < 0) || any(at > 1)) return 0;
        float4 result = filmed.sample(smooth, at);
        return v.hasCover > 0 ? result * (1 - cover.sample(smooth, uv).r) : result;
    }
    """
}

#if DEBUG || targetEnvironment(simulator)
extension CameraFrame {
    /// Someone in front of a green screen, or another color from 0 to 255, for the simulator and tests.
    static func example(time: TimeInterval, turn: Double = 0, width: Int = 640, height: Int = 480,
                        screen: SIMD3<Double> = [40, 170, 60]) -> CameraFrame? {
        let bright = (screen * [0.299, 0.587, 0.114]).sum()
        let (luma, cb, cr) = (UInt8(bright.rounded()), UInt8((128 + (screen.z - bright) / 1.772).rounded()),
                              UInt8((128 + (screen.x - bright) / 1.402).rounded()))
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                            [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        guard let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let middle = 0.5 + 0.15 * sin(time)
        func isPerson(_ x: Double, _ y: Double) -> Bool {
            let dx = (x - middle) * Double(width) / Double(height)
            return hypot(dx, y - 0.3) < 0.12 || (y > 0.45 && abs(dx) < 0.17)
        }
        for plane in 0...1 {
            guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane)?.assumingMemoryBound(to: UInt8.self) else { continue }
            let row = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
            let columns = width >> plane, rows = height >> plane
            for y in 0..<rows {
                for x in 0..<columns {
                    let person = isPerson((Double(x) + 0.5) / Double(columns), (Double(y) + 0.5) / Double(rows))
                    // The person is rgb(200, 120, 90).
                    if plane == 0 { base[y * row + x] = person ? 140 : luma } else {
                        base[y * row + x * 2] = person ? 100 : cb
                        base[y * row + x * 2 + 1] = person ? 171 : cr
                    }
                }
            }
        }
        return CameraFrame(buffer: buffer, time: time, spread: 1.2, turn: turn)
    }
}
#endif
