import Foundation
import Security

/// Only this helper target can load NDI. Constructors in the main app never do.
final class NDIRuntime: NetworkRuntimeAdapter {
    private enum State {
        case loaded(OpaquePointer)
        case sender(OpaquePointer)
        case probe(OpaquePointer)
        case closed
    }
    private let stateLock = NSLock()
    private var state: State

    private var activeHandle: OpaquePointer? {
        stateLock.withLock {
            switch state {
            case .loaded(let handle), .sender(let handle), .probe(let handle): handle
            case .closed: nil
            }
        }
    }
    private var loadedHandle: OpaquePointer? {
        stateLock.withLock {
            if case .loaded(let handle) = state { return handle }
            return nil
        }
    }
    private var senderHandle: OpaquePointer? {
        stateLock.withLock {
            if case .sender(let handle) = state { return handle }
            return nil
        }
    }
    private var probeHandle: OpaquePointer? {
        stateLock.withLock {
            if case .probe(let handle) = state { return handle }
            return nil
        }
    }

    var version: String {
        guard let handle = activeHandle else { return "" }
        return eucaly_ndi_version(handle).map { String(cString: $0) } ?? ""
    }

    init() throws {
        let paths = NDIRuntimeInstallation.searchPaths.filter { FileManager.default.fileExists(atPath: $0) }
        guard let path = paths.first else {
            throw NetworkHelperError.message("Install the macOS NDI runtime to enable this output.")
        }
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        var code: SecStaticCode?, requirement: SecRequirement?
        let expression = "anchor apple generic and identifier \"libndi\" and certificate leaf[subject.OU] = \"W8U66ET244\""
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), requirement) == errSecSuccess else {
            throw NetworkHelperError.message("The installed NDI runtime has an unrecognized or invalid signature. Reinstall it from NDI.")
        }
        var error = [CChar](repeating: 0, count: 256)
        guard let handle = eucaly_ndi_open(url.path, &error, error.count) else {
            throw NetworkHelperError.message(String(cString: error))
        }
        state = .loaded(handle)
    }

    var sourceName: String? {
        guard let handle = senderHandle else { return nil }
        return eucaly_ndi_source_name(handle).map { String(cString: $0) }
    }
    var videoConsumption: NetworkVideoConsumption { .borrowedUntilNextSendOrFlush }

    func createSender(name: String) -> Bool {
        guard let handle = loadedHandle else { return false }
        guard eucaly_ndi_create_sender(handle, name) else { return false }
        return stateLock.withLock {
            guard case .loaded = state else { return false }
            state = .sender(handle)
            return true
        }
    }

    func sendVideo(_ bytes: UnsafeMutableRawPointer, format: NetworkVideoPixelFormat, timecode: Int64) -> Int32? {
        guard let handle = senderHandle else { return nil }
        if format == .bgra {
            eucaly_ndi_send_bgra(handle, bytes, Int32(NetworkHelperWire.width), Int32(NetworkHelperWire.height),
                                Int32(format.bytesPerRow), timecode)
        } else {
            eucaly_ndi_send_yuv(handle, bytes, Int32(NetworkHelperWire.width), Int32(NetworkHelperWire.height),
                               Int32(format.bytesPerRow), format == .uyva, timecode)
        }
        return nil // NDI's asynchronous API supplies no enqueue result.
    }

    func videoSubmissionObservation(_ context: NetworkVideoSubmissionContext) -> NetworkVideoSubmissionObservation {
        guard let handle = senderHandle else { return .init(connections: 0) }
        return .init(connections: max(0, Int(eucaly_ndi_connections(handle))))
    }

    func sendAudio(_ bytes: UnsafeRawPointer, sampleTime: Int64) -> Int32? {
        guard let handle = senderHandle else { return nil }
        eucaly_ndi_send_audio(handle, bytes, sampleTime)
        return nil // NDI's void API supplies no enqueue/delivery result.
    }

    func audioSubmissionObservation() -> (any NetworkTransportStatusObservation)? { nil }
    func flush() {
        guard let handle = senderHandle else { return }
        eucaly_ndi_flush(handle)
    }

    #if DEBUG
    func createProbe(source: String, audioOnly: Bool) -> Bool {
        guard let handle = loadedHandle else { return false }
        guard eucaly_ndi_create_probe(handle, source, audioOnly) else { return false }
        return stateLock.withLock {
            guard case .loaded = state else { return false }
            state = .probe(handle)
            return true
        }
    }

    func probeFrame(bytes: UnsafeMutableRawPointer, capacity: Int) -> NetworkProbeResult<Int64> {
        guard let handle = probeHandle else { return .invalid }
        var timecode: Int64 = 0
        let result = eucaly_ndi_probe_frame(handle, bytes, capacity, &timecode)
        if result > 0 { return .received(timecode) }
        return result == 0 ? .pending : .invalid
    }

    func probeAudio() -> NetworkProbeResult<NetworkAudioObservation> {
        guard let handle = probeHandle else { return .invalid }
        var result = eucaly_ndi_audio_observation()
        let status = eucaly_ndi_probe_audio(handle, &result)
        let receivedAt = DispatchTime.now().uptimeNanoseconds
        guard status > 0 else { return status == 0 ? .pending : .invalid }
        return .received(.init(samples: Int(result.samples), sampleRate: Int(result.sample_rate),
            timecode: result.timecode, receivedAtNanoseconds: receivedAt, left: result.left, right: result.right,
            leftRMS: result.left_rms, rightRMS: result.right_rms,
            droppedFrames: result.dropped_frames, queuedFrames: Int(result.queued_frames)))
    }
    #endif

    // Destruction can block in the SDK. The owner confines it to its worker;
    // the supervisor can terminate this entire process within a finite deadline.
    func close() {
        let handle: OpaquePointer? = stateLock.withLock {
            let previous = state
            state = .closed
            switch previous {
            case .loaded(let value), .sender(let value), .probe(let value): return value
            case .closed: return nil
            }
        }
        if let handle { eucaly_ndi_close(handle) }
    }
    deinit { close() }
}
