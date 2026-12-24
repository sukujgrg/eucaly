@preconcurrency import AVFoundation
import VideoToolbox

/// A workspace's media runtime owns acquisition, while each destination leases
/// its inputs. Removing one destination never detaches another one's output.
@MainActor
final class NetworkSharedVideoFrames {
    private struct Key: Hashable {
        let player: ObjectIdentifier
        let item: ObjectIdentifier?
    }
    private struct Entry {
        let source: NetworkVideoFrameSource
        var consumers: Set<UUID>
    }
    private var entries: [Key: Entry] = [:]
    var sourceCount: Int { entries.count }

    func acquire(_ player: AVPlayer) -> NetworkVideoFrameLease {
        let key = Key(player: ObjectIdentifier(player), item: player.currentItem.map(ObjectIdentifier.init))
        let consumer = UUID()
        let source: NetworkVideoFrameSource
        if var entry = entries[key] {
            source = entry.source; entry.consumers.insert(consumer); entries[key] = entry
        } else {
            source = NetworkVideoFrameSource(player: player)
            entries[key] = .init(source: source, consumers: [consumer])
        }
        return NetworkVideoFrameLease(source: source) { [weak self, weak source] in
            guard let self, let source, var entry = self.entries[key], entry.source === source else { return }
            entry.consumers.remove(consumer)
            if entry.consumers.isEmpty { self.entries[key] = nil; source.stop() }
            else { self.entries[key] = entry }
        }
    }
    func stop(player: AVPlayer) {
        for key in Array(entries.keys) where key.player == ObjectIdentifier(player) {
            entries.removeValue(forKey: key)?.source.stop()
        }
    }
    func stop() {
        let old = entries; entries.removeAll()
        for entry in old.values { entry.source.stop() }
    }
}

@MainActor
final class NetworkVideoFrameLease {
    nonisolated let source: NetworkVideoFrameSource
    private var releaseAction: (@MainActor @Sendable () -> Void)?
    init(source: NetworkVideoFrameSource, release: @escaping @MainActor @Sendable () -> Void) {
        self.source = source; releaseAction = release
    }
    nonisolated var item: AVPlayerItem? { source.item }
    nonisolated func latest() throws -> NetworkFrameResource? { try source.latest() }
    func release() { let action = releaseAction; releaseAction = nil; action?() }
    deinit {
        // Explicit release handles normal teardown; a discarded broker/plan
        // still relinquishes its lease without calling AVFoundation off-main.
        if let releaseAction { Task { @MainActor in releaseAction() } }
    }
}

/// Select the format before attaching an output. SDR 601/709 enters 8-bit NV12,
/// HDR/wide-colour progressive video enters 10-bit P010 for Metal tone-mapping,
/// and alpha, composed video, ProRes 4444 and unknown codecs retain BGRA.
nonisolated enum NetworkVideoInputPolicy {
    enum PixelSelection: Equatable, Sendable {
        case nv12
        case p010HDR
        case bgra

        var outputConfiguration: (pixelFormat: OSType, allowWideColor: Bool) {
            switch self {
            case .nv12: (kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, false)
            case .p010HDR: (kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, true)
            case .bgra: (kCVPixelFormatType_32BGRA, false)
            }
        }
    }

    /// Colour conversion and opacity are independent decisions. A plain local
    /// H.264/AV1 track cannot add transparency, even when AVFoundation must
    /// perform its colour conversion into BGRA. Unknown codecs/metadata retain alpha.
    static func provesOpaqueBGRA(_ formats: [CMFormatDescription], localFile: Bool,
                                 composed: Bool, trackContainsAlpha: Bool?) -> Bool {
        guard localFile, !composed, trackContainsAlpha == false, !formats.isEmpty else { return false }
        return formats.allSatisfy { format in
            let codec = CMFormatDescriptionGetMediaSubType(format)
            guard CMFormatDescriptionGetMediaType(format) == kCMMediaType_Video,
                  codec == kCMVideoCodecType_H264 || codec == kCMVideoCodecType_AV1,
                  CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_AlphaChannelMode) == nil else { return false }
            if let alpha = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_ContainsAlphaChannel) {
                guard let containsAlpha = alpha as? Bool, !containsAlpha else { return false }
            }
            return true
        }
    }

    static func prefersNV12(_ formats: [CMFormatDescription], composed: Bool) -> Bool {
        !composed && !formats.isEmpty && formats.allSatisfy { format in
            let codec = CMFormatDescriptionGetMediaSubType(format)
            guard codec == kCMVideoCodecType_H264 || codec == kCMVideoCodecType_HEVC || codec == kCMVideoCodecType_AV1,
                  CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_ContainsAlphaChannel) as? Bool != true else { return false }
            func value(_ key: CFString) -> String? { CMFormatDescriptionGetExtension(format, extensionKey: key) as? String }
            // Untagged SD video may acquire guessed SMPTE-C primaries only
            // after decoding. Leave those conversions to AVFoundation rather
            // than guessing a colour space or switching outputs after failure.
            guard let matrixName = value(kCMFormatDescriptionExtension_YCbCrMatrix),
                  let matrix = NetworkMediaInput.Matrix.attachments[matrixName],
                  matrix == .rec601 || matrix == .rec709,
                  let primaries = value(kCMFormatDescriptionExtension_ColorPrimaries),
                  let transfer = value(kCMFormatDescriptionExtension_TransferFunction) else { return false }
            let chroma = value(kCMFormatDescriptionExtension_ChromaLocationTopField)
            let bottomChroma = value(kCMFormatDescriptionExtension_ChromaLocationBottomField)
            let fields = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_FieldCount) as? Int ?? 1
            return NetworkMediaInput.supportsPlanarColour(primaries: primaries, transfer: transfer)
                && fields == 1 && (bottomChroma == nil || bottomChroma == chroma)
                && (chroma.map { NetworkMediaInput.ChromaLocation.attachments[$0] != nil } ?? true)
        }
    }

    static func selectPixelFormat(_ formats: [CMFormatDescription], composed: Bool,
                                  trackContainsAlpha: Bool? = nil) -> PixelSelection {
        guard trackContainsAlpha != true else { return .bgra }
        if prefersNV12(formats, composed: composed) { return .nv12 }
        guard !composed, !formats.isEmpty else { return .bgra }
        let hdrEligible = formats.allSatisfy { format in
            let codec = CMFormatDescriptionGetMediaSubType(format)
            let supportedCodec = codec == kCMVideoCodecType_H264 || codec == kCMVideoCodecType_HEVC
                || codec == kCMVideoCodecType_AV1 || codec == kCMVideoCodecType_AppleProRes422
                || codec == kCMVideoCodecType_AppleProRes422HQ || codec == kCMVideoCodecType_AppleProRes422LT
                || codec == kCMVideoCodecType_AppleProRes422Proxy
            guard supportedCodec,
                  CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_ContainsAlphaChannel) as? Bool != true,
                  CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_AlphaChannelMode) == nil else {
                return false
            }
            func value(_ key: CFString) -> String? { CMFormatDescriptionGetExtension(format, extensionKey: key) as? String }
            let fields = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_FieldCount) as? Int ?? 1
            let chroma = value(kCMFormatDescriptionExtension_ChromaLocationTopField)
            let bottomChroma = value(kCMFormatDescriptionExtension_ChromaLocationBottomField)
            guard fields == 1, bottomChroma == nil || bottomChroma == chroma,
                  chroma.map({ NetworkMediaInput.ChromaLocation.attachments[$0] != nil }) ?? true else {
                return false
            }
            let primaries = value(kCMFormatDescriptionExtension_ColorPrimaries).flatMap { NetworkMediaInput.Primaries.attachments[$0] }
            let transfer = value(kCMFormatDescriptionExtension_TransferFunction).flatMap { NetworkMediaInput.Transfer.attachments[$0] }
            let matrix = value(kCMFormatDescriptionExtension_YCbCrMatrix).flatMap { NetworkMediaInput.Matrix.attachments[$0] }
            guard matrix != nil else { return false }
            let isHDRTransfer = transfer == .pq || transfer == .hlg
            let isWideGamut = primaries == .rec2020 || primaries == .p3D65
            return (isHDRTransfer || isWideGamut) && (transfer != nil) && (primaries != nil || isHDRTransfer)
        }
        return hdrEligible ? .p010HDR : .bgra
    }

    static func colourFallback(from formats: [CMFormatDescription]) -> NetworkMediaInput.ColourFallback {
        guard let first = formats.first else { return .init() }
        func resolved<T: Equatable>(_ key: CFString, table: [String: T]) -> T? {
            guard let firstName = CMFormatDescriptionGetExtension(first, extensionKey: key) as? String,
                  let value = table[firstName] else { return nil }
            let consistent = formats.allSatisfy { format in
                (CMFormatDescriptionGetExtension(format, extensionKey: key) as? String).flatMap { table[$0] } == value
            }
            return consistent ? value : nil
        }
        return .init(
            primaries: resolved(kCMFormatDescriptionExtension_ColorPrimaries, table: NetworkMediaInput.Primaries.attachments),
            transfer: resolved(kCMFormatDescriptionExtension_TransferFunction, table: NetworkMediaInput.Transfer.attachments),
            matrix: resolved(kCMFormatDescriptionExtension_YCbCrMatrix, table: NetworkMediaInput.Matrix.attachments)
        )
    }

    /// Apple AV1 decode is hardware-only. Unsupported hosts must fail before the
    /// sampler waits for frames that can never arrive.
    static func supportsHardwareDecode(_ formats: [CMFormatDescription]) -> Bool {
        formats.allSatisfy { format in
            let codec = CMFormatDescriptionGetMediaSubType(format)
            guard codec == kCMVideoCodecType_AV1 else { return true }
            return VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)
        }
    }
}

/// Several destination clocks can call latest(). Acquisition and its cache are
/// serialized off-main; the state lock never encloses an AVFoundation call.
/// Stop closes admission immediately and defers detachment until reads finish.
nonisolated final class NetworkVideoFrameSource: @unchecked Sendable {
    private enum State {
        case preparing
        case ready(output: AVPlayerVideoOutput, transform: CGAffineTransform, provenOpaque: Bool, colourFallback: NetworkMediaInput.ColourFallback)
        case failed(Failure)
        case stopped
    }
    let player: AVPlayer
    let item: AVPlayerItem?
    private let lock = NSLock()
    private let samplingQueue = DispatchQueue(label: "com.suku.eucaly.network.video-sampling", qos: .userInitiated)
    private var state: State = .preparing
    // Sampling queue only. UI teardown never waits for this queue or clears its cache.
    private var cached: NetworkFrameResource?
    private var previousTime: CMTime = .invalid
    private let preparationStartedAt = ProcessInfo.processInfo.systemUptime
    private var lastFrame: TimeInterval?
    private let sampleHook: (@Sendable () -> Void)?
    @MainActor private var preparation: Task<Void, Never>?

    @MainActor init(
        player: AVPlayer,
        makeOutput: @escaping @MainActor @Sendable (NetworkVideoInputPolicy.PixelSelection) -> AVPlayerVideoOutput = {
            NetworkVideoFrameSource.makeOutput(selection: $0)
        },
        sampleHook: (@Sendable () -> Void)? = nil
    ) {
        self.player = player
        item = player.currentItem
        self.sampleHook = sampleHook
        preparation = Task { [weak self, item] in
            defer { self?.preparation = nil }
            do {
                guard let item else { throw Failure.missingVideoTrack }
                let tracks = try await item.asset.loadTracks(withMediaType: .video)
                guard let track = tracks.first else { throw Failure.missingVideoTrack }
                let transform = try await track.load(.preferredTransform)
                let formats = try await track.load(.formatDescriptions)
                guard NetworkVideoInputPolicy.supportsHardwareDecode(formats) else { throw Failure.hardwareDecoderUnavailable }
                // Failure to establish opacity keeps the existing alpha path;
                // it must not turn an optional optimization into decode failure.
                let characteristics = try? await track.load(.mediaCharacteristics)
                guard !Task.isCancelled, let self else { return }
                let composed = item.asset is AVComposition || item.videoComposition != nil || tracks.count != 1
                let selection = NetworkVideoInputPolicy.selectPixelFormat(
                    formats, composed: composed,
                    trackContainsAlpha: characteristics?.contains(.containsAlphaChannel)
                )
                let opaque = NetworkVideoInputPolicy.provesOpaqueBGRA(formats,
                    localFile: (item.asset as? AVURLAsset)?.url.isFileURL == true,
                    composed: composed, trackContainsAlpha: characteristics?.contains(.containsAlphaChannel))
                let colourFallback = NetworkVideoInputPolicy.colourFallback(from: formats)
                let output = makeOutput(selection)
                self.install(output, transform: transform, provenOpaque: opaque, colourFallback: colourFallback)
            } catch let failure as Failure {
                if !Task.isCancelled { self?.markPreparationFailed(failure) }
            } catch {
                if !Task.isCancelled { self?.markPreparationFailed(.playbackFailed(error.localizedDescription)) }
            }
        }
    }

    @MainActor static func makeOutput(selection: NetworkVideoInputPolicy.PixelSelection) -> AVPlayerVideoOutput {
        let config = selection.outputConfiguration
        let tags = [CMTag].monoscopicForVideoOutput()
        let specification = AVVideoOutputSpecification(tagCollections: [tags])
        let settings: [String: any Sendable] = [
            kCVPixelBufferPixelFormatTypeKey as String: config.pixelFormat,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Int](),
            kCVPixelBufferMetalCompatibilityKey as String: true,
            AVVideoAllowWideColorKey: config.allowWideColor
        ]
        specification.setOutputSettings(settings, for: tags)
        specification.defaultOutputSettings = settings
        return AVPlayerVideoOutput(specification: specification)
    }

    @MainActor private func install(_ output: AVPlayerVideoOutput, transform: CGAffineTransform,
                                    provenOpaque: Bool, colourFallback: NetworkMediaInput.ColourFallback) {
        let canInstall = lock.withLock {
            if case .preparing = state { return true }
            return false
        }
        guard canInstall, player.currentItem === item else { return }
        player.videoOutput = output
        let accepted = lock.withLock {
            guard case .preparing = state else { return false }
            state = .ready(output: output, transform: transform, provenOpaque: provenOpaque, colourFallback: colourFallback)
            return true
        }
        if !accepted, player.videoOutput === output { player.videoOutput = nil }
    }
    private func markPreparationFailed(_ failure: Failure) {
        lock.withLock {
            guard case .preparing = state else { return }
            state = .failed(failure)
        }
    }
    private func isStopped() -> Bool {
        lock.withLock {
            if case .stopped = state { return true }
            return false
        }
    }
    @MainActor func stop() {
        preparation?.cancel(); preparation = nil
        let old: AVPlayerVideoOutput? = lock.withLock {
            let previous = state
            state = .stopped
            if case .ready(let output, _, _, _) = previous { return output }
            return nil
        }
        samplingQueue.async { [self] in
            cached = nil
            if let old {
                let player = player
                DispatchQueue.main.async {
                    if player.videoOutput === old { player.videoOutput = nil }
                }
            }
        }
    }
    func latest() throws -> NetworkFrameResource? {
        try samplingQueue.sync {
            do {
                let frame = try sample()
                return isStopped() || player.currentItem !== item ? nil : frame
            } catch {
                if isStopped() || player.currentItem !== item { return nil }
                throw error
            }
        }
    }
    private func sample() throws -> NetworkFrameResource? {
        let currentState = lock.withLock { state }
        guard player.currentItem === item else { cached = nil; return nil }
        let output: AVPlayerVideoOutput, transform: CGAffineTransform, provenOpaque: Bool
        let colourFallback: NetworkMediaInput.ColourFallback
        switch currentState {
        case .stopped:
            cached = nil
            return nil
        case .failed(let failure):
            throw failure
        case .preparing:
            if ProcessInfo.processInfo.systemUptime - preparationStartedAt > 5 { throw Failure.decoderTimeout }
            return nil
        case .ready(let readyOutput, let readyTransform, let readyOpaque, let readyFallback):
            output = readyOutput; transform = readyTransform; provenOpaque = readyOpaque; colourFallback = readyFallback
        }
        if item?.status == .failed { throw Failure.playbackFailed(item?.error?.localizedDescription) }
        sampleHook?()
        if isStopped() || player.currentItem !== item { return nil }
        let now = ProcessInfo.processInfo.systemUptime
        let hostTime = CMClockGetTime(CMClockGetHostTimeClock())
        guard let sample = output.sample(forHostTime: hostTime) else {
            if player.rate == 0 {
                lastFrame = now
            } else if let anchor = lastFrame {
                if now - anchor > 5 { throw Failure.decoderTimeout }
            } else {
                lastFrame = now
            }
            return cached
        }
        let presentationTime = sample.presentationTime
        if previousTime.isNumeric && presentationTime.isNumeric && presentationTime < previousTime { cached = nil }
        previousTime = presentationTime
        let sampleTransform = sample.activeConfiguration.preferredTransform
        let resolvedTransform = sampleTransform == .identity ? transform : sampleTransform
        guard let buffer = Self.pixelBuffer(from: sample.taggedBuffers),
              let frame = NetworkFrameResource(pixelBuffer: buffer, transform: resolvedTransform,
                                               provenOpaque: provenOpaque, colourFallback: colourFallback) else {
            throw Failure.unsupportedFrameFormat
        }
        cached = frame; lastFrame = now
        return cached
    }

    private static func pixelBuffer(from taggedBuffers: [CMTaggedDynamicBuffer]) -> CVPixelBuffer? {
        for tagged in taggedBuffers {
            if case .pixelBuffer(let readOnly) = tagged.content {
                return readOnly.withUnsafeBuffer { buffer in buffer }
            }
        }
        return nil
    }

    enum Failure: Error, Equatable {
        case missingVideoTrack
        case hardwareDecoderUnavailable
        case decoderTimeout
        case playbackFailed(String?)
        case unsupportedFrameFormat

        var userFacingMessage: String {
            switch self {
            case .missingVideoTrack:
                return "Network output could not find a readable video track in the selected file. Choose Retry."
            case .hardwareDecoderUnavailable:
                return "This Mac does not support hardware decoding for the selected video codec. Convert the video to H.264 or HEVC and choose Retry."
            case .decoderTimeout:
                return "Network output timed out waiting for decoded video frames. Choose Retry."
            case .playbackFailed(let detail):
                if let detail, !detail.isEmpty {
                    return "Network output could not decode the video (\(detail)). Choose Retry."
                }
                return "Network output could not decode the selected video file. Choose Retry."
            case .unsupportedFrameFormat:
                return "Network output received an unsupported video frame format or size. Convert the video to H.264 or HEVC (up to 4K) and choose Retry."
            }
        }
    }
    deinit {
        let player = player
        if case .ready(let output, _, _, _) = state {
            DispatchQueue.main.async {
                if player.videoOutput === output { player.videoOutput = nil }
            }
        }
    }
}
