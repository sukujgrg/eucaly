import XCTest
import AVFoundation
import IOSurface
import VideoToolbox
@testable import eucaly

@MainActor
final class NetworkVideoInputTests: XCTestCase {
    func testPlanarValidationRequiresRealBoundedPlanesAndMatchingRange() throws {
        let frame = try nv12(matrix: .rec709, fullRange: false)
        XCTAssertTrue(NetworkHelperWire.validMedia(frame.surface))
        XCTAssertEqual(frame.input.format, .nv12VideoRange)
        XCTAssertTrue(frame.input.isOpaque)
        var request = NetworkMediaRenderRequest(generation: UUID(), revision: 1, foreground: true,
            colour: .init(alpha: 0), foregroundInput: frame.input)
        XCTAssertTrue(NetworkMediaSubmission(request: request, foreground: frame).isValid)
        request.foregroundInput.format = .nv12FullRange
        XCTAssertFalse(NetworkMediaSubmission(request: request, foreground: frame).isValid)
        request.foregroundInput = .init()
        XCTAssertFalse(NetworkMediaSubmission(request: request, foreground: frame).isValid)
        let invalid = try XCTUnwrap(IOSurface(properties: [.width: 320, .height: 180, .bytesPerElement: 2,
            .bytesPerRow: 640, .allocSize: 640 * 180, .pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]))
        XCTAssertFalse(NetworkHelperWire.validMedia(invalid), "A FourCC alone cannot establish plane bounds")
    }

    func testNV12MatricesAndRangesComposeToRec709PackedVideo() async throws {
        let log = VideoInputEvents(), id = UUID(), helper = NetworkHelperSupervisor(event: log.record)
        defer { helper.stop() }
        helper.start(generation: id, configuration: .init(purpose: .renderYUV))
        try await until { log.ready || log.failure != nil }
        let expected = [[102, 63, 240, 63], [42, 173, 26, 173], [240, 32, 118, 32],
                        [128, 235, 128, 235], [128, 16, 128, 16]]
        var revision: UInt64 = 0
        for matrix: NetworkMediaInput.Matrix in [.rec601, .rec709] {
            for fullRange in [false, true] {
                revision += 1
                let frame = try nv12(matrix: matrix, fullRange: fullRange)
                helper.renderMedia(.init(request: .init(generation: id, revision: revision, foreground: true,
                    colour: .init(alpha: 0), foregroundGeometry: frame.geometry, foregroundInput: frame.input), foreground: frame))
                try await until { log.revision == revision || log.failure != nil }
                XCTAssertNil(log.failure)
                let surface = try XCTUnwrap(log.surface)
                XCTAssertEqual(surface.pixelFormat, NetworkVideoPixelFormat.uyvy.rawValue, "Opaque, full-canvas NV12 needs no alpha plane")
                let bytes = surface.baseAddress.assumingMemoryBound(to: UInt8.self)
                for (index, colour) in expected.enumerated() {
                    let offset = 540 * surface.bytesPerRow + (index * 384 + 192) * 2
                    for channel in 0..<4 {
                        XCTAssertEqual(Int(bytes[offset + channel]), colour[channel], accuracy: 3,
                            "\(matrix) \(fullRange ? "full" : "video") range palette \(index), byte \(channel)")
                    }
                }
            }
        }
    }

    func testOpacityProofRetainsFitGuttersAndUnknownBGRAAlpha() async throws {
        let log = VideoInputEvents(), id = UUID(), helper = NetworkHelperSupervisor(event: log.record)
        defer { helper.stop() }
        helper.start(generation: id, configuration: .init(purpose: .renderYUV))
        try await until { log.ready || log.failure != nil }
        let frame = try nv12(matrix: .rec709, fullRange: false)
        let square = NetworkMediaGeometry(width: 180, height: 180)
        var request = NetworkMediaRenderRequest(generation: id, revision: 1, foreground: true,
            colour: .init(alpha: 0), foregroundGeometry: square, foregroundInput: frame.input)
        XCTAssertFalse(request.hasOpaqueCanvas(foreground: frame.surface, background: nil))
        helper.renderMedia(.init(request: request, foreground: frame))
        try await until { log.revision == 1 || log.failure != nil }
        let fit = try XCTUnwrap(log.surface)
        XCTAssertEqual(fit.pixelFormat, NetworkVideoPixelFormat.uyva.rawValue)
        XCTAssertEqual(fit.baseAddress.load(fromByteOffset: 3840 * 1080 + 540 * 1920 + 10, as: UInt8.self), 0)
        XCTAssertEqual(fit.baseAddress.load(fromByteOffset: 3840 * 1080 + 540 * 1920 + 960, as: UInt8.self), 255)
        request.revision = 2; request.foregroundFill = true
        helper.renderMedia(.init(request: request, foreground: frame))
        try await until { log.revision == 2 || log.failure != nil }
        XCTAssertNil(log.failure)
        XCTAssertEqual(log.surface?.pixelFormat, NetworkVideoPixelFormat.uyvy.rawValue)
        // Retaining a prior exported picture must protect its alpha plane.
        XCTAssertEqual(fit.baseAddress.load(fromByteOffset: 3840 * 1080 + 540 * 1920 + 10, as: UInt8.self), 0)
        request.foregroundInput = .init(); request.foregroundGeometry = nil
        let bgra = try XCTUnwrap(IOSurface(properties: [.width: 16, .height: 9, .bytesPerElement: 4,
            .bytesPerRow: 64, .allocSize: 64 * 9, .pixelFormat: kCVPixelFormatType_32BGRA]))
        XCTAssertFalse(request.hasOpaqueCanvas(foreground: bgra, background: nil))
        request.foregroundInput.opaque = true
        XCTAssertTrue(request.hasOpaqueCanvas(foreground: bgra, background: nil))
        request.foregroundFill = false; request.foregroundGeometry = .init(width: 1920, height: 1080.001)
        XCTAssertFalse(request.hasOpaqueCanvas(foreground: bgra, background: nil), "An almost-matching aspect must retain its transparent gutters")
        request.foreground = false; request.foregroundInput = .init(); request.background = true
        request.backgroundInput = .init(opaque: true); request.backgroundFill = true; request.dimming = 1
        XCTAssertTrue(request.hasOpaqueCanvas(foreground: nil, background: bgra), "Dimming an opaque background changes RGB, not alpha")
    }

    func testGeometryRetainsCleanAperturePixelAspectAndRightAngleRotation() throws {
        let frame = try nv12(matrix: .rec709, fullRange: false)
        let buffer = try XCTUnwrap(frame.pixelBuffer)
        CVBufferSetAttachment(buffer, kCVImageBufferCleanApertureKey, [
            kCVImageBufferCleanApertureWidthKey: 160,
            kCVImageBufferCleanApertureHeightKey: 90,
            kCVImageBufferCleanApertureHorizontalOffsetKey: 0,
            kCVImageBufferCleanApertureVerticalOffsetKey: 0
        ] as CFDictionary, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferPixelAspectRatioKey, [
            kCVImageBufferPixelAspectRatioHorizontalSpacingKey: 2,
            kCVImageBufferPixelAspectRatioVerticalSpacingKey: 1
        ] as CFDictionary, .shouldPropagate)
        let rotation = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 0, ty: 0)
        let geometry = NetworkMediaGeometry(pixelBuffer: buffer, transform: rotation)
        XCTAssertTrue(geometry.isValid)
        XCTAssertEqual(geometry.width, 90, accuracy: 0.000001)
        XCTAssertEqual(geometry.height, 320, accuracy: 0.000001)
        XCTAssertEqual(geometry.cropMinX, 0.25); XCTAssertEqual(geometry.cropMinY, 0.25)
        XCTAssertEqual(geometry.cropMaxX, 0.75); XCTAssertEqual(geometry.cropMaxY, 0.75)
        XCTAssertEqual(geometry.a, 0); XCTAssertEqual(geometry.b, -0.5)
        XCTAssertEqual(geometry.c, 0.5); XCTAssertEqual(geometry.d, 0)
        XCTAssertEqual(geometry.tx, 0.25); XCTAssertEqual(geometry.ty, 0.75)
        XCTAssertFalse(geometry.coversCanvas(fill: false), "Portrait fit must retain gutters")
        XCTAssertTrue(geometry.coversCanvas(fill: true), "A cropped, anamorphic 90-degree movie still covers a filled canvas")
        XCTAssertEqual(try JSONDecoder().decode(NetworkMediaGeometry.self, from: JSONEncoder().encode(geometry)), geometry)
        var invalid = geometry
        invalid.cropMinX = invalid.cropMaxX
        XCTAssertFalse(invalid.isValid, "An empty aperture cannot enter the helper")
        invalid = geometry; invalid.cropMaxY = 1.01
        XCTAssertFalse(invalid.isValid, "The aperture must stay inside the backing texture")
    }

    func testOpacityProofRejectsHolesInsideARotatedBoundingBox() throws {
        let frame = try nv12(matrix: .rec709, fullRange: false)
        let buffer = try XCTUnwrap(frame.pixelBuffer)
        let geometry = NetworkMediaGeometry(pixelBuffer: buffer, transform: .init(rotationAngle: .pi / 4))
        XCTAssertTrue(geometry.isValid)
        var request = NetworkMediaRenderRequest(generation: UUID(), revision: 1, foreground: true,
            foregroundFill: true, colour: .init(alpha: 0), foregroundGeometry: geometry, foregroundInput: frame.input)
        XCTAssertFalse(request.hasOpaqueCanvas(foreground: frame.surface, background: nil),
            "Filling a rotated bounding box does not make its empty corners opaque")
        request.foregroundFill = false
        XCTAssertFalse(request.hasOpaqueCanvas(foreground: frame.surface, background: nil))
        request.foreground = false; request.foregroundInput = .init(); request.foregroundGeometry = nil
        request.background = true; request.backgroundFill = true
        request.backgroundGeometry = geometry; request.backgroundInput = frame.input
        XCTAssertFalse(request.hasOpaqueCanvas(foreground: nil, background: frame.surface),
            "A rotated background has the same aperture holes as a foreground")
        request.colour = .chromaGreen
        XCTAssertTrue(request.hasOpaqueCanvas(foreground: nil, background: frame.surface),
            "An explicit opaque key colour covers the transformed holes")
        let rightAngle = NetworkMediaGeometry(pixelBuffer: buffer,
            transform: .init(a: 0, b: 1, c: -1, d: 0, tx: 0, ty: 0))
        XCTAssertTrue(rightAngle.coversCanvas(fill: true))
        XCTAssertTrue(NetworkMediaGeometry(width: 320, height: 180).coversCanvas(fill: false))
        XCTAssertFalse(NetworkMediaGeometry(width: 320, height: 180.001).coversCanvas(fill: false))
    }

    func testNativeVideoSelectionPreservesAlphaHDRAndCompositionConversion() throws {
        func format(_ codec: CMVideoCodecType, _ extensions: [String: Any] = [:]) throws -> CMVideoFormatDescription {
            var description: CMVideoFormatDescription?
            XCTAssertEqual(CMVideoFormatDescriptionCreate(allocator: nil, codecType: codec, width: 1920, height: 1080,
                extensions: extensions as CFDictionary, formatDescriptionOut: &description), noErr)
            return try XCTUnwrap(description)
        }
        let colour: [String: Any] = [kCMFormatDescriptionExtension_ColorPrimaries as String: kCVImageBufferColorPrimaries_ITU_R_709_2,
            kCMFormatDescriptionExtension_TransferFunction as String: kCVImageBufferTransferFunction_ITU_R_709_2,
            kCMFormatDescriptionExtension_YCbCrMatrix as String: kCVImageBufferYCbCrMatrix_ITU_R_709_2]
        XCTAssertTrue(NetworkVideoInputPolicy.prefersNV12([try format(kCMVideoCodecType_H264, colour)], composed: false))
        XCTAssertTrue(NetworkVideoInputPolicy.prefersNV12([try format(kCMVideoCodecType_HEVC, colour)], composed: false))
        XCTAssertTrue(NetworkVideoInputPolicy.prefersNV12([try format(kCMVideoCodecType_AV1, colour)], composed: false))
        XCTAssertFalse(NetworkVideoInputPolicy.prefersNV12([try format(kCMVideoCodecType_H264)], composed: false), "Untagged SD video must keep AVFoundation's guessed-colour conversion")
        XCTAssertFalse(NetworkVideoInputPolicy.prefersNV12([try format(kCMVideoCodecType_AV1)], composed: false), "Untagged AV1 must keep AVFoundation's colour conversion")
        XCTAssertFalse(NetworkVideoInputPolicy.prefersNV12([], composed: false))
        XCTAssertFalse(NetworkVideoInputPolicy.prefersNV12([try format(kCMVideoCodecType_H264, colour)], composed: true))
        XCTAssertFalse(NetworkVideoInputPolicy.prefersNV12([try format(kCMVideoCodecType_AV1, colour)], composed: true))
        for codec in [kCMVideoCodecType_AppleProRes4444, kCMVideoCodecType_HEVCWithAlpha] {
            XCTAssertFalse(NetworkVideoInputPolicy.prefersNV12([try format(codec, colour)], composed: false))
        }
        for extensions: [String: Any] in [
            [kCMFormatDescriptionExtension_ContainsAlphaChannel as String: true],
            [kCMFormatDescriptionExtension_ColorPrimaries as String: kCVImageBufferColorPrimaries_P3_D65],
            [kCMFormatDescriptionExtension_TransferFunction as String: kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ],
            [kCMFormatDescriptionExtension_TransferFunction as String: kCVImageBufferTransferFunction_ITU_R_2100_HLG],
            [kCMFormatDescriptionExtension_YCbCrMatrix as String: kCVImageBufferYCbCrMatrix_ITU_R_2020],
            [kCMFormatDescriptionExtension_FieldCount as String: 2]
        ] {
            XCTAssertFalse(NetworkVideoInputPolicy.prefersNV12([try format(kCMVideoCodecType_HEVC, colour.merging(extensions) { _, new in new })], composed: false))
        }
        XCTAssertTrue(NetworkVideoInputPolicy.supportsHardwareDecode([try format(kCMVideoCodecType_H264, colour)]))
        XCTAssertEqual(NetworkVideoInputPolicy.supportsHardwareDecode([try format(kCMVideoCodecType_AV1, colour)]),
                       VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1))
    }

    func testSharedSamplerSurvivesOneConsumerReleaseAndFencesStoppedLeases() async throws {
        let url = try await Task.detached { try await NetworkRegressionTests.makePortraitVideoFixture(tagged: true) }.value
        defer { try? FileManager.default.removeItem(at: url) }
        let player = AVPlayer(url: url), pool = NetworkSharedVideoFrames()
        let a = pool.acquire(player), b = pool.acquire(player)
        defer { a.release(); b.release(); pool.stop(); player.pause() }
        XCTAssertTrue(a.source === b.source); XCTAssertEqual(pool.sourceCount, 1)
        player.play()
        var frame: NetworkFrameResource?
        try await until { frame = try b.latest(); return frame != nil }
        XCTAssertEqual(frame?.input.format, .nv12VideoRange)
        XCTAssertNotNil(player.videoOutput)
        a.release()
        XCTAssertEqual(pool.sourceCount, 1)
        XCTAssertNotNil(try b.latest())
        let retained = try XCTUnwrap(frame)
        player.pause()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 { group.addTask { for _ in 0..<50 { _ = try b.latest() } } }
            try await group.waitForAll()
        }
        pool.stop()
        XCTAssertNil(try b.latest())
        try await until { player.videoOutput == nil }
        XCTAssertNil(player.videoOutput)
        XCTAssertTrue(retained.input.matches(retained.surface), "A retained decoded picture remains valid after output detachment")
        let replacement = pool.acquire(player)
        b.release() // A late release from the retired pool must not remove this source.
        XCTAssertEqual(pool.sourceCount, 1)
        try await until { try replacement.latest() != nil }
        XCTAssertNotNil(player.videoOutput)
        replacement.release()
        XCTAssertEqual(pool.sourceCount, 0)
        try await until { player.videoOutput == nil }
        XCTAssertNil(player.videoOutput)
        let cancelled = pool.acquire(player); cancelled.release()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertNil(player.videoOutput, "Cancelled metadata preparation cannot install a late output")
    }

    func testStoppingSamplerDoesNotWaitForAnInFlightFrameRead() async throws {
        let url = try await Task.detached { try await NetworkRegressionTests.makePortraitVideoFixture(tagged: true) }.value
        defer { try? FileManager.default.removeItem(at: url) }
        let player = AVPlayer(url: url), entered = expectation(description: "Frame read entered")
        let finished = expectation(description: "Frame read released")
        let resume = DispatchSemaphore(value: 0)
        let source = NetworkVideoFrameSource(player: player, sampleHook: {
            entered.fulfill()
            _ = resume.wait(timeout: .now() + 2)
        })
        defer { resume.signal(); source.stop(); player.pause() }
        try await until { player.videoOutput != nil }
        DispatchQueue.global(qos: .userInitiated).async {
            defer { finished.fulfill() }
            _ = try? source.latest()
        }
        await fulfillment(of: [entered], timeout: 2)
        // Bound the regression itself even when the old stop implementation
        // waits on the decoder while holding the main thread.
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(400)) { resume.signal() }
        let started = ProcessInfo.processInfo.systemUptime
        source.stop()
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, 0.1, "Output shutdown must not wait for AVFoundation frame acquisition")
        resume.signal()
        await fulfillment(of: [finished], timeout: 2)
        try await until { player.videoOutput == nil }
        XCTAssertNil(try source.latest(), "A frame completing after shutdown must be rejected")
    }

    func testStoppedVideoFrameSourceNeverSurfacesPreparationFailure() async throws {
        // 1. Missing player item stopped immediately must never surface a preparation failure.
        let emptyPlayer = AVPlayer()
        let emptySource = NetworkVideoFrameSource(player: emptyPlayer)
        emptySource.stop()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(try emptySource.latest(), "A stopped source with no item must stay stopped instead of surfacing Failure.format")

        // 2. Corrupt local asset: verify preparation fails while active, then stop() clears failure semantics.
        let corruptURL = FileManager.default.temporaryDirectory.appendingPathComponent("eucaly-corrupt-video-\(UUID()).mov")
        try Data("not a valid quicktime movie".utf8).write(to: corruptURL)
        defer { try? FileManager.default.removeItem(at: corruptURL) }

        let failingPlayer = AVPlayer(url: corruptURL)
        let failingSource = NetworkVideoFrameSource(player: failingPlayer)
        defer { failingSource.stop(); failingPlayer.pause() }
        var observedFailure = false
        try await until {
            do {
                _ = try failingSource.latest()
                return false
            } catch is NetworkVideoFrameSource.Failure {
                observedFailure = true
                return true
            }
        }
        XCTAssertTrue(observedFailure)
        failingSource.stop()
        XCTAssertNil(try failingSource.latest(), "Stopping a failed source must return nil rather than rethrowing the prior failure")

        // 3. Corrupt local asset stopped before preparation completes must never overwrite stopped with failed.
        let racingPlayer = AVPlayer(url: corruptURL)
        let racingSource = NetworkVideoFrameSource(player: racingPlayer)
        racingSource.stop()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertNil(try racingSource.latest(), "Preparation failing after stop() must not overwrite stopped state")
        XCTAssertNil(racingPlayer.videoOutput)

        // 4. Valid asset stopped synchronously inside makeOutput must not attach videoOutput or surface frames.
        let validURL = try await Task.detached { try await NetworkRegressionTests.makePortraitVideoFixture(tagged: true) }.value
        defer { try? FileManager.default.removeItem(at: validURL) }
        let validPlayer = AVPlayer(url: validURL)
        @MainActor final class SourceBox { var source: NetworkVideoFrameSource? }
        let box = SourceBox()
        let invokedMakeOutput = expectation(description: "makeOutput invoked")
        let source = NetworkVideoFrameSource(player: validPlayer, makeOutput: { selection in
            box.source?.stop()
            invokedMakeOutput.fulfill()
            return NetworkVideoFrameSource.makeOutput(selection: selection)
        })
        box.source = source
        defer { source.stop(); validPlayer.pause() }
        await fulfillment(of: [invokedMakeOutput], timeout: 5)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(validPlayer.videoOutput, "Stopping during output construction must not attach a late AVPlayerVideoOutput")
        XCTAssertNil(try source.latest())
    }

    func testPlanarColourResolvesUnspecifiedCICPCode2FromTrackFallback() throws {
        var description: CMVideoFormatDescription?
        XCTAssertEqual(CMVideoFormatDescriptionCreate(allocator: nil, codecType: kCMVideoCodecType_H264, width: 1280, height: 720,
            extensions: [
                kCMFormatDescriptionExtension_ColorPrimaries as String: "ColorPrimaries#2",
                kCMFormatDescriptionExtension_TransferFunction as String: kCVImageBufferTransferFunction_ITU_R_709_2,
                kCMFormatDescriptionExtension_YCbCrMatrix as String: kCVImageBufferYCbCrMatrix_ITU_R_709_2
            ] as CFDictionary, formatDescriptionOut: &description), noErr)
        XCTAssertFalse(NetworkVideoInputPolicy.prefersNV12([try XCTUnwrap(description)], composed: false),
            "prefersNV12 must remain restricted to explicit ITU_R_709_2 container tags")

        var pixel: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 320, 180, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &pixel), kCVReturnSuccess)
        let buffer = try XCTUnwrap(pixel)
        // VideoToolbox stamps "ColorPrimaries#2" for CICP 2 on IOSurface-backed buffers,
        // while unspecified transfer/matrix arrive as missing (nil) attachments.
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, "ColorPrimaries#2" as CFString, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferChromaLocationTopFieldKey, kCVImageBufferChromaLocation_Left, .shouldPropagate)

        let fallback = NetworkMediaInput.ColourFallback(primaries: .rec709, transfer: .sdr, matrix: .rec709)
        let frame = try XCTUnwrap(NetworkFrameResource(pixelBuffer: buffer, colourFallback: fallback))
        XCTAssertEqual(frame.input.format, .nv12VideoRange)
        XCTAssertEqual(frame.input.primaries, .rec709)
        XCTAssertEqual(frame.input.transfer, .sdr)
        XCTAssertEqual(frame.input.matrix, .rec709)
        XCTAssertEqual(frame.input.chromaLocation, .left)

        // Unsupported attachments on IOSurface-backed buffers must be rejected rather than treated as unspecified.
        for (key, value) in [
            (kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_SMPTE_C as String),
            (kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_UseGamma as String),
            (kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_SMPTE_240M_1995 as String)
        ] {
            var badPixel: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(nil, 320, 180, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &badPixel), kCVReturnSuccess)
            let badBuffer = try XCTUnwrap(badPixel)
            CVBufferSetAttachment(badBuffer, key, value as CFString, .shouldPropagate)
            XCTAssertNil(NetworkMediaInput(pixelBuffer: badBuffer, fallback: fallback),
                "Unsupported attachment \(value) must be rejected")
        }

        // Literal unrecognized strings (preserved on non-IOSurface buffers) must also be rejected.
        var rawPixel: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 320, 180, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &rawPixel), kCVReturnSuccess)
        let rawBuffer = try XCTUnwrap(rawPixel)
        CVBufferSetAttachment(rawBuffer, kCVImageBufferColorPrimariesKey, "UnknownPrimaries" as CFString, .shouldPropagate)
        XCTAssertNil(NetworkMediaInput(pixelBuffer: rawBuffer, fallback: fallback))
    }

    func testPixelSelectionRoutesSDRHDRAndAlphaAndControlsWideColor() throws {
        func format(_ codec: CMVideoCodecType, _ extensions: [String: Any] = [:]) throws -> CMVideoFormatDescription {
            var description: CMVideoFormatDescription?
            XCTAssertEqual(CMVideoFormatDescriptionCreate(allocator: nil, codecType: codec, width: 1920, height: 1080,
                extensions: extensions as CFDictionary, formatDescriptionOut: &description), noErr)
            return try XCTUnwrap(description)
        }
        let sdr709: [String: Any] = [
            kCMFormatDescriptionExtension_ColorPrimaries as String: kCVImageBufferColorPrimaries_ITU_R_709_2,
            kCMFormatDescriptionExtension_TransferFunction as String: kCVImageBufferTransferFunction_ITU_R_709_2,
            kCMFormatDescriptionExtension_YCbCrMatrix as String: kCVImageBufferYCbCrMatrix_ITU_R_709_2
        ]
        let pq2020: [String: Any] = [
            kCMFormatDescriptionExtension_ColorPrimaries as String: kCVImageBufferColorPrimaries_ITU_R_2020,
            kCMFormatDescriptionExtension_TransferFunction as String: kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ,
            kCMFormatDescriptionExtension_YCbCrMatrix as String: kCVImageBufferYCbCrMatrix_ITU_R_2020
        ]
        let hlg2020: [String: Any] = [
            kCMFormatDescriptionExtension_ColorPrimaries as String: kCVImageBufferColorPrimaries_ITU_R_2020,
            kCMFormatDescriptionExtension_TransferFunction as String: kCVImageBufferTransferFunction_ITU_R_2100_HLG,
            kCMFormatDescriptionExtension_YCbCrMatrix as String: kCVImageBufferYCbCrMatrix_ITU_R_2020
        ]
        let sdr2020: [String: Any] = [
            kCMFormatDescriptionExtension_ColorPrimaries as String: kCVImageBufferColorPrimaries_ITU_R_2020,
            kCMFormatDescriptionExtension_TransferFunction as String: kCVImageBufferTransferFunction_ITU_R_2020,
            kCMFormatDescriptionExtension_YCbCrMatrix as String: kCVImageBufferYCbCrMatrix_ITU_R_2020
        ]
        XCTAssertEqual(NetworkVideoInputPolicy.selectPixelFormat([try format(kCMVideoCodecType_H264, sdr709)], composed: false), .nv12)
        XCTAssertEqual(NetworkVideoInputPolicy.selectPixelFormat([try format(kCMVideoCodecType_HEVC, sdr2020)], composed: false), .p010HDR)
        XCTAssertEqual(NetworkVideoInputPolicy.selectPixelFormat([try format(kCMVideoCodecType_HEVC, pq2020)], composed: false), .p010HDR)
        XCTAssertEqual(NetworkVideoInputPolicy.selectPixelFormat([try format(kCMVideoCodecType_HEVC, hlg2020)], composed: false), .p010HDR)
        XCTAssertEqual(NetworkVideoInputPolicy.selectPixelFormat([try format(kCMVideoCodecType_AV1, pq2020)], composed: false), .p010HDR)
        XCTAssertEqual(NetworkVideoInputPolicy.selectPixelFormat([try format(kCMVideoCodecType_AppleProRes422HQ, hlg2020)], composed: false), .p010HDR)
        XCTAssertEqual(NetworkVideoInputPolicy.selectPixelFormat([try format(kCMVideoCodecType_AppleProRes4444, pq2020)], composed: false), .bgra)
        XCTAssertEqual(NetworkVideoInputPolicy.selectPixelFormat([try format(kCMVideoCodecType_HEVC, pq2020)], composed: true), .bgra)
        XCTAssertEqual(NetworkVideoInputPolicy.selectPixelFormat([try format(kCMVideoCodecType_HEVC, pq2020)], composed: false, trackContainsAlpha: true), .bgra)

        // Missing primaries on a 10-bit PQ/Rec.2020 buffer must default to Rec.2020 rather than Rec.709.
        var hdrPixel: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 320, 180, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &hdrPixel), kCVReturnSuccess)
        let hdrBuffer = try XCTUnwrap(hdrPixel)
        CVBufferSetAttachment(hdrBuffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, .shouldPropagate)
        CVBufferSetAttachment(hdrBuffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
        let hdrInput = try XCTUnwrap(NetworkMediaInput(pixelBuffer: hdrBuffer))
        XCTAssertEqual(hdrInput.primaries, .rec2020)
        XCTAssertEqual(hdrInput.transfer, .pq)
        XCTAssertEqual(hdrInput.matrix, .rec2020)

        XCTAssertEqual(NetworkVideoInputPolicy.PixelSelection.nv12.outputConfiguration.pixelFormat, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        XCTAssertFalse(NetworkVideoInputPolicy.PixelSelection.nv12.outputConfiguration.allowWideColor)
        XCTAssertEqual(NetworkVideoInputPolicy.PixelSelection.p010HDR.outputConfiguration.pixelFormat, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        XCTAssertTrue(NetworkVideoInputPolicy.PixelSelection.p010HDR.outputConfiguration.allowWideColor)
        XCTAssertEqual(NetworkVideoInputPolicy.PixelSelection.bgra.outputConfiguration.pixelFormat, kCVPixelFormatType_32BGRA)
        XCTAssertFalse(NetworkVideoInputPolicy.PixelSelection.bgra.outputConfiguration.allowWideColor)
    }

    func testP010HDRPQAndHLGToneMapToRec709PackedVideo() async throws {
        func pqOETF(_ nits: Double) -> Double {
            let m1 = 2610.0 / 16384.0, m2 = 2523.0 / 32.0
            let c1 = 3424.0 / 4096.0, c2 = 2413.0 / 128.0, c3 = 2392.0 / 128.0
            let ym1 = pow(max(0.0, nits / 10000.0), m1)
            return pow((c1 + c2 * ym1) / (1.0 + c3 * ym1), m2)
        }
        func hlgOETF(_ linear: Double) -> Double {
            let a = 0.17883277, b = 0.28466892, c = 0.55991073
            let e = max(0.0, min(1.0, linear))
            return e <= 1.0 / 12.0 ? sqrt(3.0 * e) : a * Foundation.log(12.0 * e - b) + c
        }
        func p010GrayPatches(_ signals: [Double], transfer: NetworkMediaInput.Transfer) throws -> NetworkFrameResource {
            var pixel: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(nil, 320, 180, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &pixel), kCVReturnSuccess)
            let buffer = try XCTUnwrap(pixel)
            CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferChromaLocationTopFieldKey, kCVImageBufferChromaLocation_Center, .shouldPropagate)
            XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, []), kCVReturnSuccess)
            let luma = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(buffer, 0)).assumingMemoryBound(to: UInt16.self)
            let chroma = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(buffer, 1)).assumingMemoryBound(to: UInt16.self)
            let lumaStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) / 2
            let chromaStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) / 2
            let bandWidth = 320 / signals.count
            for y in 0..<180 {
                for x in 0..<320 {
                    let signal = signals[min(signals.count - 1, x / bandWidth)]
                    let code10 = UInt16(round(64.0 + 876.0 * max(0.0, min(1.0, signal))))
                    luma[y * lumaStride + x] = code10 << 6
                }
            }
            for y in 0..<90 {
                for x in stride(from: 0, to: 320, by: 2) {
                    chroma[y * chromaStride + x] = 512 << 6
                    chroma[y * chromaStride + x + 1] = 512 << 6
                }
            }
            XCTAssertEqual(CVPixelBufferUnlockBaseAddress(buffer, []), kCVReturnSuccess)
            let fallback = NetworkMediaInput.ColourFallback(primaries: .rec2020, transfer: transfer, matrix: .rec2020)
            return try XCTUnwrap(NetworkFrameResource(pixelBuffer: buffer, colourFallback: fallback))
        }

        let log = VideoInputEvents(), id = UUID(), helper = NetworkHelperSupervisor(event: log.record)
        defer { helper.stop() }
        helper.start(generation: id, configuration: .init(purpose: .renderYUV))
        try await until { log.ready || log.failure != nil }

        let cases: [(NetworkMediaInput.Transfer, [Double])] = [
            (.pq, [0.0, pqOETF(36.54), pqOETF(203.0), pqOETF(1000.0)]),
            (.hlg, [0.0, hlgOETF(pow(36.54 / 1000.0, 1.0 / 1.2)), hlgOETF(pow(203.0 / 1000.0, 1.0 / 1.2)), hlgOETF(1.0)])
        ]
        var revision: UInt64 = 0
        for (transfer, signals) in cases {
            revision += 1
            let frame = try p010GrayPatches(signals, transfer: transfer)
            XCTAssertTrue(NetworkHelperWire.validMedia(frame.surface))
            XCTAssertEqual(frame.input.format, .p010VideoRange)
            XCTAssertEqual(frame.input.primaries, .rec2020)
            XCTAssertEqual(frame.input.transfer, transfer)
            XCTAssertEqual(frame.input.matrix, .rec2020)

            helper.renderMedia(.init(request: .init(generation: id, revision: revision, foreground: true,
                colour: .init(alpha: 0), foregroundGeometry: frame.geometry, foregroundInput: frame.input), foreground: frame))
            try await until { log.revision == revision || log.failure != nil }
            XCTAssertNil(log.failure)
            let surface = try XCTUnwrap(log.surface)
            XCTAssertEqual(surface.pixelFormat, NetworkVideoPixelFormat.uyvy.rawValue)
            let bytes = surface.baseAddress.assumingMemoryBound(to: UInt8.self)
            func patchY(_ index: Int) -> (u: Int, y: Int, v: Int) {
                let x = (index * 480 + 240) & ~1
                let offset = 540 * surface.bytesPerRow + x * 2
                return (Int(bytes[offset]), Int(bytes[offset + 1]), Int(bytes[offset + 2]))
            }
            let black = patchY(0), midGray = patchY(1), sdrWhite = patchY(2), hdrPeak = patchY(3)
            XCTAssertEqual(black.y, 16, accuracy: 2, "\(transfer) black")
            XCTAssertEqual(midGray.y, 106, accuracy: 4, "\(transfer) 18% gray")
            XCTAssertEqual(sdrWhite.y, 210, accuracy: 4, "\(transfer) 203-nit SDR white")
            XCTAssertGreaterThan(hdrPeak.y, sdrWhite.y, "\(transfer) 1000-nit peak must stay above 203-nit white")
            XCTAssertLessThanOrEqual(hdrPeak.y, 235, "\(transfer) 1000-nit peak must not exceed video white")
            for patch in [black, midGray, sdrWhite, hdrPeak] {
                XCTAssertEqual(patch.u, 128, accuracy: 2, "\(transfer) neutral U")
                XCTAssertEqual(patch.v, 128, accuracy: 2, "\(transfer) neutral V")
            }
        }
    }

    func testSamplerFailuresProduceSpecificUserFacingMessages() {
        let failures: [NetworkVideoFrameSource.Failure] = [
            .missingVideoTrack,
            .hardwareDecoderUnavailable,
            .decoderTimeout,
            .playbackFailed("Cannot Decode"),
            .unsupportedFrameFormat
        ]
        let messages = failures.map(\.userFacingMessage)
        XCTAssertEqual(Set(messages).count, failures.count)
        for message in messages {
            XCTAssertFalse(message.contains("Use an SDR video file"), "Errors must not misleadingly blame HDR: \(message)")
        }
    }

    private func nv12(matrix: NetworkMediaInput.Matrix, fullRange: Bool) throws -> NetworkFrameResource {
        let palettes: [[UInt8]]
        switch (matrix, fullRange) {
        case (.rec709, false): palettes = [[63, 102, 240], [173, 42, 26], [32, 240, 118], [235, 128, 128], [16, 128, 128]]
        case (.rec709, true): palettes = [[54, 99, 255], [182, 30, 12], [18, 255, 116], [255, 128, 128], [0, 128, 128]]
        case (.rec601, false): palettes = [[81, 90, 240], [145, 54, 34], [41, 240, 110], [235, 128, 128], [16, 128, 128]]
        case (.rec601, true): palettes = [[76, 85, 255], [150, 44, 21], [29, 255, 107], [255, 128, 128], [0, 128, 128]]
        case (.rec2020, _): fatalError("nv12 helper is SDR 601/709 only")
        }
        var pixel: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 320, 180, fullRange ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &pixel), kCVReturnSuccess)
        let buffer = try XCTUnwrap(pixel)
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey,
            matrix == .rec709 ? kCVImageBufferYCbCrMatrix_ITU_R_709_2 : kCVImageBufferYCbCrMatrix_ITU_R_601_4, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferChromaLocationTopFieldKey, kCVImageBufferChromaLocation_Center, .shouldPropagate)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, []), kCVReturnSuccess)
        let luma = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(buffer, 0)).assumingMemoryBound(to: UInt8.self)
        let chroma = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(buffer, 1)).assumingMemoryBound(to: UInt8.self)
        for y in 0..<180 { for x in 0..<320 { luma[y * CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) + x] = palettes[x / 64][0] } }
        for y in 0..<90 { for x in stride(from: 0, to: 320, by: 2) {
            let offset = y * CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) + x
            chroma[offset] = palettes[x / 64][1]; chroma[offset + 1] = palettes[x / 64][2]
        } }
        XCTAssertEqual(CVPixelBufferUnlockBaseAddress(buffer, []), kCVReturnSuccess)
        return try XCTUnwrap(NetworkFrameResource(pixelBuffer: buffer))
    }
    private func until(_ check: () throws -> Bool) async throws {
        let end = ProcessInfo.processInfo.systemUptime + 8
        while try !check(), ProcessInfo.processInfo.systemUptime < end { try await Task.sleep(for: .milliseconds(20)) }
        guard try check() else { XCTFail("Timed out waiting for video input"); throw NetworkHelperWire.Failure.unavailable }
    }
}

private final class VideoInputEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var value = (ready: false, revision: UInt64(0), surface: Optional<IOSurface>.none, failure: Optional<String>.none)
    var ready: Bool { lock.withLock { value.ready } }
    var revision: UInt64 { lock.withLock { value.revision } }
    var surface: IOSurface? { lock.withLock { value.surface } }
    var failure: String? { lock.withLock { value.failure } }
    func record(_ event: NetworkHelperSupervisor.Event) {
        lock.withLock {
            switch event {
            case .ready: value.ready = true
            case .frame(_, let revision, let surface): value.revision = revision; value.surface = surface
            case .failed(_, let reason): value.failure = reason
            default: break
            }
        }
    }
}
