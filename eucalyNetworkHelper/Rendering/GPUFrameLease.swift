import Foundation
import IOSurface
import Metal

/// A lease stays alive through GPU completion and the selected adapter's raw
/// buffer consumption boundary. Four slots cover current, borrow, pending and GPU.
final class GPUFrameLease: @unchecked Sendable {
    enum Storage {
        case surface(IOSurface)
        case packedBuffer(MTLBuffer, format: NetworkVideoPixelFormat)
    }

    let storage: Storage
    let poolOccupancy: Int
    var gpuMilliseconds: Double = 0 // Written once before handoff to submission.
    var producedAtNanoseconds = DispatchTime.now().uptimeNanoseconds
    private let release: @Sendable () -> Void

    init(_ surface: IOSurface, poolOccupancy: Int = 0, release: @escaping @Sendable () -> Void = {}) {
        storage = .surface(surface)
        self.poolOccupancy = poolOccupancy
        self.release = release
    }

    init(_ buffer: MTLBuffer, format: NetworkVideoPixelFormat, poolOccupancy: Int = 0, release: @escaping @Sendable () -> Void = {}) {
        storage = .packedBuffer(buffer, format: format)
        self.poolOccupancy = poolOccupancy
        self.release = release
    }

    var surface: IOSurface? {
        if case .surface(let surface) = storage { return surface }
        return nil
    }

    var buffer: MTLBuffer? {
        if case .packedBuffer(let buffer, _) = storage { return buffer }
        return nil
    }

    var format: NetworkVideoPixelFormat {
        switch storage {
        case .surface: .bgra
        case .packedBuffer(_, let format): format
        }
    }

    var baseAddress: UnsafeMutableRawPointer {
        switch storage {
        case .surface(let surface): surface.baseAddress
        case .packedBuffer(let buffer, _): buffer.contents()
        }
    }

    var isValid: Bool {
        switch storage {
        case .surface(let surface): NetworkHelperWire.valid(surface)
        case .packedBuffer(let buffer, let format): format != .bgra && buffer.length >= format.byteCount
        }
    }

    #if DEBUG
    /// Only read-only render tests export packed bytes. Production sends the
    /// shared Metal buffer directly and never performs this CPU copy.
    func exportedSurface() throws -> IOSurface {
        switch storage {
        case .surface(let surface):
            return surface
        case .packedBuffer(let buffer, let format):
            guard let surface = IOSurface(properties: [.width: NetworkHelperWire.width, .height: NetworkHelperWire.height,
                .bytesPerElement: 2, .bytesPerRow: format.bytesPerRow, .allocSize: format.byteCount,
                .pixelFormat: format.rawValue]) else { throw NetworkHelperWire.Failure.unavailable }
            surface.baseAddress.copyMemory(from: buffer.contents(), byteCount: format.byteCount)
            return surface
        }
    }
    #endif

    deinit { release() }
}
