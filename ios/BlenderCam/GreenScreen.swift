import Compression
import Metal
import QuartzCore
import UIKit
import os

/// Filming a person in front of a green screen.
struct GreenScreenSettings: Codable, Equatable, Sendable {
    var isOn = false
    /// 0 only removes strong greens, 1 removes faint ones too.
    var strength = 0.5
    /// Off puts the person in front of the whole scene. On lets objects nearer than `distance` cover them.
    var isPlaced = false
    var distance = 3.0
    static let range = 0.5...30.0

    /// In metres, or 0 for in front of everything, which is how Blender is told.
    var sentDistance: Double { isPlaced ? distance : 0 }

    static func load() -> Self {
        UserDefaults.standard.data(forKey: "greenScreen").flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? Self()
    }
    func save() { UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: "greenScreen") }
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

/// Removes the green from camera frames and draws the person over Blender's picture.
///
/// Blender's picture is always a little late, so recent frames are kept and the one from the same moment
/// is shown. Otherwise the person would slide around whenever the device moves.
final class GreenScreen: @unchecked Sendable {
    private struct Slot { var texture: MTLTexture; var time = 0.0; var spread = 1.0; var aspect = 0.75; var turn = 0.0 }

    private struct KeyValues { var fadeStart: Float; var gone: Float }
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

    /// Keep in step with `limits` in person.py.
    static func limits(_ strength: Double) -> (fadeStart: Double, gone: Double) {
        let gone = 0.38 - 0.32 * min(1, max(0, strength))
        return (gone * 0.3, gone)
    }

    func clear() {
        lock.withLock { slots = []; next = 0; cover = nil }
    }

    // MARK: Keying

    @discardableResult
    func add(_ frame: CameraFrame, strength: Double, wait: Bool = false) -> MTLTexture? {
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
        let (start, gone) = Self.limits(strength)
        var values = KeyValues(fadeStart: Float(start), gone: Float(gone))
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

    struct KeyValues { float fadeStart, gone; };

    kernel void keyOut(texture2d<float> bright [[texture(0)]], texture2d<float> color [[texture(1)]],
                       texture2d<float, access::write> result [[texture(2)]],
                       constant KeyValues &values [[buffer(0)]], uint2 at [[thread_position_in_grid]]) {
        if (at.x >= result.get_width() || at.y >= result.get_height()) return;
        float2 uv = (float2(at) + 0.5) / float2(result.get_width(), result.get_height());
        float y = bright.sample(smooth, uv, level(0)).r;
        float2 c = color.sample(smooth, uv, level(0)).rg - 0.5;
        float3 rgb = saturate(float3(y + 1.402 * c.y, y - 0.3441 * c.x - 0.7141 * c.y, y + 1.772 * c.x));
        float other = max(rgb.r, rgb.b);
        float alpha = 1 - saturate((rgb.g - other - values.fadeStart) / (values.gone - values.fadeStart));
        rgb.g = min(rgb.g, other);  // Takes away the green light the screen throws on people.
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
    /// Someone in front of a green screen, for the simulator and tests.
    static func example(time: TimeInterval, turn: Double = 0, width: Int = 640, height: Int = 480) -> CameraFrame? {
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
                    // Green is rgb(40, 170, 60) and the person is rgb(200, 120, 90).
                    if plane == 0 { base[y * row + x] = person ? 140 : 119 } else {
                        base[y * row + x * 2] = person ? 100 : 95
                        base[y * row + x * 2 + 1] = person ? 171 : 72
                    }
                }
            }
        }
        return CameraFrame(buffer: buffer, time: time, spread: 1.2, turn: turn)
    }
}
#endif
