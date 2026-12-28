import Foundation
@preconcurrency import Metal
@preconcurrency import CoreImage
import CoreGraphics

public enum AGMetalError: Error, LocalizedError, Sendable {
    case deviceUnavailable
    case commandQueueUnavailable
    case libraryUnavailable
    case pipelineCreationFailed(String)
    case textureAllocationFailed(Int, Int)
    case commandEncodingFailed

    public var errorDescription: String? {
        switch self {
        case .deviceUnavailable: return "Metal GPU device is unavailable."
        case .commandQueueUnavailable: return "Failed to create Metal command queue."
        case .libraryUnavailable: return "Failed to load default Metal shader library."
        case .pipelineCreationFailed(let name): return "Failed to build Metal compute pipeline: \(name)"
        case .textureAllocationFailed(let w, let h): return "Failed to allocate Metal texture (\(w)x\(h))."
        case .commandEncodingFailed: return "Failed to encode Metal GPU command buffer."
        }
    }
}

/// Shared Metal compute + CoreImage linear-float rendering infrastructure.
/// Strictly uses RGBA16Float / R16Float / R32Float / R16Uint precision — never 8-bit RGBA8 for fusion.
///
/// COORDINATE INVARIANT (Audited V4 Fix):
/// Every `MTLTexture` produced by `AGMetalRenderer` uses **top-left origin** (row 0 = top of photograph),
/// guaranteeing 100% pixel-aligned orientation parity with `CVPixelBuffer` (Bayer RAW), `AVDepthData`,
/// Vision landmark masks, and UIKit/CGImage buffers.
public final class AGMetalRenderer: @unchecked Sendable {
    public static let shared = AGMetalRenderer()

    public let device: MTLDevice?
    public let commandQueue: MTLCommandQueue?
    public let ciContext: CIContext

    private let library: MTLLibrary?
    private let lock = NSLock()
    private var pipelineCache: [String: MTLComputePipelineState] = [:]

    public init() {
        let dev = MTLCreateSystemDefaultDevice()
        self.device = dev
        self.commandQueue = dev?.makeCommandQueue()
        self.library = dev?.makeDefaultLibrary()

        let linearCS = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
            ?? CGColorSpace(name: CGColorSpace.linearSRGB)
            ?? CGColorSpaceCreateDeviceRGB()

        let options: [CIContextOption: Any] = [
            .workingColorSpace: linearCS,
            .workingFormat: CIFormat.RGBAh,
            .useSoftwareRenderer: false,
            .priorityRequestLow: false
        ]
        if let dev {
            self.ciContext = CIContext(mtlDevice: dev, options: options)
        } else {
            self.ciContext = CIContext(options: options)
        }
    }

    public func computePipeline(named name: String) throws -> MTLComputePipelineState {
        lock.lock()
        if let cached = pipelineCache[name] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        guard let device else { throw AGMetalError.deviceUnavailable }
        guard let library else { throw AGMetalError.libraryUnavailable }
        guard let fn = library.makeFunction(name: name) else {
            throw AGMetalError.pipelineCreationFailed(name)
        }
        let state = try device.makeComputePipelineState(function: fn)

        lock.lock()
        pipelineCache[name] = state
        lock.unlock()
        return state
    }

    public func makeTexture(
        width: Int,
        height: Int,
        pixelFormat: MTLPixelFormat = .rgba16Float,
        usage: MTLTextureUsage = [.shaderRead, .shaderWrite]
    ) throws -> MTLTexture {
        guard let device else { throw AGMetalError.deviceUnavailable }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: pixelFormat,
            width: max(1, width),
            height: max(1, height),
            mipmapped: false
        )
        desc.usage = usage
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else {
            throw AGMetalError.textureAllocationFailed(width, height)
        }
        return tex
    }

    /// Renders a CoreImage (bottom-left origin) into a top-left origin Metal texture
    /// so row 0 of the Metal texture is always the TOP of the photograph.
    public func renderCIImageToTexture(_ image: CIImage, pixelFormat: MTLPixelFormat = .rgba16Float) throws -> MTLTexture {
        let extent = image.extent.integral
        let w = max(1, Int(extent.width))
        let h = max(1, Int(extent.height))
        let tex = try makeTexture(width: w, height: h, pixelFormat: pixelFormat, usage: [.shaderRead, .shaderWrite])

        guard let commandBuffer = commandQueue?.makeCommandBuffer() else {
            throw AGMetalError.commandEncodingFailed
        }
        let translated = image.transformed(by: CGAffineTransform(translationX: -extent.origin.x, y: -extent.origin.y))
        // Flip Y so CIImage top (y = h) maps to Metal texture row 0 (top-left origin)
        let topLeftOriented = translated
            .transformed(by: CGAffineTransform(scaleX: 1.0, y: -1.0))
            .transformed(by: CGAffineTransform(translationX: 0.0, y: CGFloat(h)))

        let linearCS = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
            ?? CGColorSpace(name: CGColorSpace.linearSRGB)
            ?? CGColorSpaceCreateDeviceRGB()

        ciContext.render(
            topLeftOriented,
            to: tex,
            commandBuffer: commandBuffer,
            bounds: CGRect(x: 0, y: 0, width: w, height: h),
            colorSpace: linearCS
        )
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        return tex
    }

    /// Wraps a top-left origin Metal texture back into a standard upright CoreImage (bottom-left origin).
    public func makeCIImage(from texture: MTLTexture) -> CIImage? {
        let linearCS = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
            ?? CGColorSpace(name: CGColorSpace.linearSRGB)
            ?? CGColorSpaceCreateDeviceRGB()
        guard let rawCI = CIImage(mtlTexture: texture, options: [.colorSpace: linearCS]) else {
            return nil
        }
        // Inverse Y-flip restores upright CoreImage orientation (row 0 -> top y = height)
        return rawCI
            .transformed(by: CGAffineTransform(scaleX: 1.0, y: -1.0))
            .transformed(by: CGAffineTransform(translationX: 0.0, y: CGFloat(texture.height)))
    }

    /// Renders a CIImage into a top-left origin L8 byte buffer (row 0 = top of image).
    public func renderCIImageToTopLeftL8Bytes(_ image: CIImage, width: Int, height: Int) -> [UInt8] {
        let extent = image.extent.integral
        let sx = CGFloat(width) / max(1, extent.width)
        let sy = CGFloat(height) / max(1, extent.height)
        let scaledTopLeft = image
            .transformed(by: CGAffineTransform(translationX: -extent.origin.x, y: -extent.origin.y))
            .transformed(by: CGAffineTransform(scaleX: sx, y: -sy))
            .transformed(by: CGAffineTransform(translationX: 0, y: CGFloat(height)))

        var bytes = [UInt8](repeating: 0, count: width * height)
        ciContext.render(
            scaledTopLeft,
            toBitmap: &bytes,
            rowBytes: width,
            bounds: CGRect(x: 0, y: 0, width: width, height: height),
            format: .L8,
            colorSpace: CGColorSpaceCreateDeviceGray()
        )
        return bytes
    }

    public func exportRGBA16FloatBytes(from texture: MTLTexture) -> Data? {
        guard texture.pixelFormat == .rgba16Float else { return nil }
        let bytesPerRow = texture.width * 8
        var data = Data(count: bytesPerRow * texture.height)
        data.withUnsafeMutableBytes { ptr in
            if let base = ptr.baseAddress {
                texture.getBytes(
                    base,
                    bytesPerRow: bytesPerRow,
                    from: MTLRegionMake2D(0, 0, texture.width, texture.height),
                    mipmapLevel: 0
                )
            }
        }
        return data
    }

    public func loadRGBA16FloatTexture(data: Data, width: Int, height: Int) throws -> MTLTexture {
        let bytesPerRow = width * 8
        guard data.count >= bytesPerRow * height else {
            throw AGMetalError.textureAllocationFailed(width, height)
        }
        let tex = try makeTexture(width: width, height: height, pixelFormat: .rgba16Float, usage: [.shaderRead, .shaderWrite])
        data.withUnsafeBytes { ptr in
            if let base = ptr.baseAddress {
                tex.replace(
                    region: MTLRegionMake2D(0, 0, width, height),
                    mipmapLevel: 0,
                    withBytes: base,
                    bytesPerRow: bytesPerRow
                )
            }
        }
        return tex
    }

    public func makeFlatMaskTexture(value: Float, width: Int = 8, height: Int = 8) throws -> MTLTexture {
        let tex = try makeTexture(width: width, height: height, pixelFormat: .r32Float, usage: [.shaderRead])
        let pixels = [Float](repeating: value, count: width * height)
        pixels.withUnsafeBytes { ptr in
            if let base = ptr.baseAddress {
                tex.replace(
                    region: MTLRegionMake2D(0, 0, width, height),
                    mipmapLevel: 0,
                    withBytes: base,
                    bytesPerRow: width * MemoryLayout<Float>.stride
                )
            }
        }
        return tex
    }

    public func dispatch2D(
        pipeline: MTLComputePipelineState,
        width: Int,
        height: Int,
        encoder: MTLComputeCommandEncoder
    ) {
        let tw = max(1, min(16, pipeline.threadExecutionWidth))
        let th = max(1, min(16, pipeline.maxTotalThreadsPerThreadgroup / tw))
        let threadsPerGroup = MTLSize(width: tw, height: th, depth: 1)
        let threadsPerGrid = MTLSize(width: width, height: height, depth: 1)
        encoder.dispatchThreads(threadsPerGrid, threadsPerThreadgroup: threadsPerGroup)
    }

    public func adaptiveMaxFusionDimension(thermalState: ProcessInfo.ThermalState, requestedFrames: Int) -> Int {
        switch thermalState {
        case .nominal: return requestedFrames >= 12 ? 4032 : 6048
        case .fair: return 4032
        case .serious: return 3024
        case .critical: return 2048
        @unknown default: return 4032
        }
    }
}
