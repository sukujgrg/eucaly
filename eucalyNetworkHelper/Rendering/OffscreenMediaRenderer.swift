import Metal
import IOSurface

/// No player or filesystem access in the helper. Two read-only shared surfaces
/// are sampled into a fixed output pool, with at most one command in flight.
final class OffscreenMediaRenderer: @unchecked Sendable {
    private enum OutputMode {
        case pooledBGRA(SurfacePool)
        case unpooledBGRA
        case pooledPacked(VideoBufferPool)
        case unpooledPacked

        var isPacked: Bool {
            switch self {
            case .pooledPacked, .unpooledPacked: true
            case .pooledBGRA, .unpooledBGRA: false
            }
        }
    }
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private let empty: MTLTexture
    private let outputMode: OutputMode
    init(pooled: Bool = true, packedVideo: Bool = true) throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { throw NetworkHelperWire.Failure.unavailable }
        self.device = device; self.queue = queue
        switch (packedVideo, pooled) {
        case (true, true): outputMode = .pooledPacked(try VideoBufferPool(device: device))
        case (true, false): outputMode = .unpooledPacked
        case (false, true): outputMode = .pooledBGRA(try SurfacePool())
        case (false, false): outputMode = .unpooledBGRA
        }
        let library = try device.makeLibrary(source: """
        #include <metal_stdlib>
        using namespace metal;
        float pqEOTF(float e) {
            constexpr float m1 = 2610.0 / 16384.0;
            constexpr float m2 = 2523.0 / 32.0;
            constexpr float c1 = 3424.0 / 4096.0;
            constexpr float c2 = 2413.0 / 128.0;
            constexpr float c3 = 2392.0 / 128.0;
            float em2 = pow(clamp(e, 0.0, 1.0), 1.0 / m2);
            float num = max(em2 - c1, 0.0);
            float den = max(c2 - c3 * em2, 1e-6);
            return 10000.0 * pow(num / den, 1.0 / m1);
        }
        float pqOETF(float nits) {
            constexpr float m1 = 2610.0 / 16384.0;
            constexpr float m2 = 2523.0 / 32.0;
            constexpr float c1 = 3424.0 / 4096.0;
            constexpr float c2 = 2413.0 / 128.0;
            constexpr float c3 = 2392.0 / 128.0;
            float ym1 = pow(clamp(nits / 10000.0, 0.0, 1.0), m1);
            return pow((c1 + c2 * ym1) / (1.0 + c3 * ym1), m2);
        }
        float hlgInvOETF(float e) {
            constexpr float a = 0.17883277;
            constexpr float b = 0.28466892;
            constexpr float c = 0.55991073;
            float v = clamp(e, 0.0, 1.0);
            return v <= 0.5 ? (v * v) / 3.0 : (exp((v - c) / a) + b) / 12.0;
        }
        float rec709InvOETF(float v) {
            float e = clamp(v, 0.0, 1.0);
            return e < 0.081 ? e / 4.5 : pow((e + 0.099) / 1.099, 1.0 / 0.45);
        }
        float rec709OETF(float l) {
            float v = clamp(l, 0.0, 1.0);
            return v < 0.018 ? 4.5 * v : 1.099 * pow(v, 0.45) - 0.099;
        }
        // ITU-R BT.2390 EETF on normalized PQ signal: 1000-nit source peak -> 203-nit SDR white.
        float bt2390ToneMapNits(float nits) {
            constexpr float srcPeak = 1000.0;
            constexpr float dstPeak = 203.0;
            float eMaxSrc = pqOETF(srcPeak);
            float e1 = clamp(pqOETF(nits) / eMaxSrc, 0.0, 1.0);
            float maxLum = pqOETF(dstPeak) / eMaxSrc;
            float ks = 1.5 * maxLum - 0.5;
            float e2 = e1;
            if (e1 >= ks) {
                float t = (e1 - ks) / max(1.0 - ks, 1e-6);
                float t2 = t * t;
                float t3 = t2 * t;
                e2 = (2.0 * t3 - 3.0 * t2 + 1.0) * ks
                    + (t3 - 2.0 * t2 + t) * (1.0 - ks)
                    + (-2.0 * t3 + 3.0 * t2) * maxLum;
            }
            return clamp(pqEOTF(e2 * eMaxSrc) / dstPeak, 0.0, 1.0);
        }
        float4 layer(texture2d<float, access::sample> image, texture2d<float, access::sample> chroma,
                     float2 uv, bool fill, constant float *g, constant float *input) {
            float2 source = float2(g[0], g[1]);
            float2 canvas = float2(1920, 1080);
            float scale = fill ? max(canvas.x/source.x, canvas.y/source.y) : min(canvas.x/source.x, canvas.y/source.y);
            float2 coord = (uv * canvas - (canvas - source * scale) * 0.5) / (source * scale);
            if (any(coord < 0.0) || any(coord > 1.0)) return float4(0.0);
            coord = float2(g[2] * coord.x + g[4] * coord.y + g[6], g[3] * coord.x + g[5] * coord.y + g[7]);
            // Fit/fill covers the transformed bounding rectangle. Clip again
            // in source coordinates so rotation/shear cannot stretch texture
            // edges, or reveal pixels excluded by the source's clean aperture.
            if (any(coord < float2(g[8], g[9])) || any(coord > float2(g[10], g[11]))) return float4(0.0);
            constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
            if (input[0] == 0.0) return image.sample(s, coord);
            // Read the decoder's two planes directly. Colour conversion is
            // fused with composition; no expanded BGRA frame is allocated.
            float y = image.sample(s, coord).r;
            float2 offset = float2(input[4], input[5]) / float2(image.get_width(), image.get_height());
            float2 cbcrSample = chroma.sample(s, coord + offset).rg;
            float2 cbcr;
            if (input[0] == 1.0) {
                y = (y * 255.0 - 16.0) / 219.0;
                cbcr = (cbcrSample * 255.0 - 128.0) / 224.0;
            } else if (input[0] == 2.0) {
                cbcr = (cbcrSample * 255.0 - 128.0) / 255.0;
            } else if (input[0] == 3.0) {
                constexpr float scale10 = 65535.0 / 64.0;
                y = (y * scale10 - 64.0) / 876.0;
                cbcr = (cbcrSample * scale10 - 512.0) / 896.0;
            } else {
                constexpr float scale10 = 65535.0 / 64.0;
                y = (y * scale10) / 1023.0;
                cbcr = (cbcrSample * scale10 - 512.0) / 1023.0;
            }
            float kr = input[1], kb = input[2], kg = 1.0 - kr - kb;
            float r = y + (2.0 - 2.0 * kr) * cbcr.y;
            float b = y + (2.0 - 2.0 * kb) * cbcr.x;
            float green = y - kb * (2.0 - 2.0 * kb) / kg * cbcr.x - kr * (2.0 - 2.0 * kr) / kg * cbcr.y;
            float3 rgb = float3(r, green, b);
            // SDR Rec.709 NV12 stays bit-identical to the established fast path.
            if (input[6] == 0.0 && input[7] == 0.0) {
                return float4(clamp(rgb, 0.0, 1.0), 1.0);
            }
            rgb = max(rgb, 0.0);
            if (input[7] == 1.0) {
                float3 nits = float3(pqEOTF(rgb.r), pqEOTF(rgb.g), pqEOTF(rgb.b));
                float peak = max(nits.r, max(nits.g, nits.b));
                rgb = peak > 0.0 ? nits * (bt2390ToneMapNits(peak) / peak) : float3(0.0);
            } else if (input[7] == 2.0) {
                float3 es = float3(hlgInvOETF(rgb.r), hlgInvOETF(rgb.g), hlgInvOETF(rgb.b));
                // ITU-R BT.2100 HLG OOTF at 1000-nit reference peak (system gamma 1.2).
                float ys = dot(es, float3(0.2627, 0.6780, 0.0593));
                float3 nits = ys > 0.0 ? es * (1000.0 * pow(ys, 0.2)) : float3(0.0);
                float peak = max(nits.r, max(nits.g, nits.b));
                rgb = peak > 0.0 ? nits * (bt2390ToneMapNits(peak) / peak) : float3(0.0);
            } else {
                rgb = float3(rec709InvOETF(rgb.r), rec709InvOETF(rgb.g), rec709InvOETF(rgb.b));
            }
            if (input[6] == 2.0) {
                rgb = float3(
                     1.6604910 * rgb.r - 0.5876411 * rgb.g - 0.0728499 * rgb.b,
                    -0.1245505 * rgb.r + 1.1328999 * rgb.g - 0.0083494 * rgb.b,
                    -0.0181508 * rgb.r - 0.1005789 * rgb.g + 1.1187297 * rgb.b
                );
            } else if (input[6] == 1.0) {
                rgb = float3(
                     1.2249401 * rgb.r - 0.2249401 * rgb.g,
                    -0.0420569 * rgb.r + 1.0420569 * rgb.g,
                    -0.0196376 * rgb.r - 0.0786361 * rgb.g + 1.0982737 * rgb.b
                );
            }
            rgb = clamp(rgb, 0.0, 1.0);
            rgb = float3(rec709OETF(rgb.r), rec709OETF(rgb.g), rec709OETF(rgb.b));
            return float4(clamp(rgb, 0.0, 1.0), 1.0);
        }
        float4 picture(texture2d<float, access::sample> foreground,
                       texture2d<float, access::sample> background,
                       texture2d<float, access::sample> foregroundChroma,
                       texture2d<float, access::sample> backgroundChroma, constant float *u, uint2 p) {
            float2 uv = (float2(p) + 0.5) / float2(1920, 1080);
            float3 colour = float3(u[0], u[1], u[2]) * u[3];
            float alpha = u[3];
            if (u[8] > 0.0) {
                float4 bg = layer(background, backgroundChroma, uv, u[5] > 0.0, u + 24, u + 44);
                // Dimming belongs to the visual texture. The saved key colour
                // must remain exact in empty frames and fitted-image gutters.
                bg.rgb *= (1.0 - u[6]);
                colour = bg.rgb + colour * (1.0 - bg.a);
                alpha = bg.a + alpha * (1.0 - bg.a);
            }
            if (u[7] > 0.0 || u[9] > 0.0) {
                float4 fg = layer(foreground, foregroundChroma, uv, u[4] > 0.0, u + 12, u + 36);
                if (u[9] > 0.0) fg.rgb *= fg.a;
                colour = fg.rgb + colour * (1.0 - fg.a);
                alpha = fg.a + alpha * (1.0 - fg.a);
            }
            return float4(alpha > 0.0 ? clamp(colour / alpha, 0.0, 1.0) : float3(0.0), alpha);
        }
        kernel void compositeBGRA(texture2d<float, access::sample> foreground [[texture(0)]],
                                  texture2d<float, access::sample> background [[texture(1)]],
                                  texture2d<float, access::write> output [[texture(2)]],
                                  texture2d<float, access::sample> foregroundChroma [[texture(3)]],
                                  texture2d<float, access::sample> backgroundChroma [[texture(4)]],
                                  constant float *u [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {
            if (p.x < 1920 && p.y < 1080) output.write(picture(foreground, background, foregroundChroma, backgroundChroma, u, p), p);
        }
        float3 rec709(float3 rgb) {
            float y = dot(rgb, float3(0.2126, 0.7152, 0.0722));
            return float3(y, (rgb.b - y) / 1.8556, (rgb.r - y) / 1.5748);
        }
        uchar byte(float value) { return uchar(round(clamp(value, 0.0, 255.0))); }
        kernel void compositeYUV(texture2d<float, access::sample> foreground [[texture(0)]],
                                 texture2d<float, access::sample> background [[texture(1)]],
                                 texture2d<float, access::sample> foregroundChroma [[texture(3)]],
                                 texture2d<float, access::sample> backgroundChroma [[texture(4)]],
                                 constant float *u [[buffer(0)]], device uchar *output [[buffer(1)]],
                                 constant uint &hasAlpha [[buffer(2)]], uint2 p [[thread_position_in_grid]]) {
            if (p.x >= 960 || p.y >= 1080) return;
            uint2 pixel = uint2(p.x * 2, p.y);
            float4 a = picture(foreground, background, foregroundChroma, backgroundChroma, u, pixel);
            float4 b = picture(foreground, background, foregroundChroma, backgroundChroma, u, pixel + uint2(1, 0));
            float3 ca = rec709(a.rgb), cb = rec709(b.rgb);
            // Transparent neighbours must not desaturate coloured glyph edges.
            float weight = a.a + b.a;
            float2 chroma = hasAlpha ? (weight > 0.0 ? (ca.yz * a.a + cb.yz * b.a) / weight : float2(0.0))
                                    : (ca.yz + cb.yz) * 0.5;
            uint offset = p.y * 3840 + p.x * 4;
            output[offset] = byte(128.0 + 224.0 * chroma.x);
            output[offset + 1] = byte(16.0 + 219.0 * ca.x);
            output[offset + 2] = byte(128.0 + 224.0 * chroma.y);
            output[offset + 3] = byte(16.0 + 219.0 * cb.x);
            if (hasAlpha) {
                uint alpha = 3840 * 1080 + p.y * 1920 + pixel.x;
                output[alpha] = byte(a.a * 255.0); output[alpha + 1] = byte(b.a * 255.0);
            }
        }
        """, options: nil)
        guard let function = library.makeFunction(name: outputMode.isPacked ? "compositeYUV" : "compositeBGRA") else { throw NetworkHelperWire.Failure.unavailable }
        pipeline = try device.makeComputePipelineState(function: function)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 1, height: 1, mipmapped: false)
        descriptor.storageMode = .shared; descriptor.usage = .shaderRead
        guard let empty = device.makeTexture(descriptor: descriptor) else { throw NetworkHelperWire.Failure.unavailable }
        var zero: UInt32 = 0; empty.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &zero, bytesPerRow: 4)
        self.empty = empty
    }
    private func texture(_ surface: IOSurface?, input: NetworkMediaInput = .init(), plane: Int = 0,
                         usage: MTLTextureUsage = .shaderRead) throws -> MTLTexture {
        guard let surface else { return empty }
        if input.format == .bgra && plane == 1 { return empty }
        let planar = input.format.isPlanar
        let pixelFormat: MTLPixelFormat = if !planar {
            .bgra8Unorm
        } else if input.format.isTenBit {
            plane == 0 ? .r16Unorm : .rg16Unorm
        } else {
            plane == 0 ? .r8Unorm : .rg8Unorm
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat,
            width: planar ? surface.widthOfPlane(at: plane) : surface.width,
            height: planar ? surface.heightOfPlane(at: plane) : surface.height, mipmapped: false)
        descriptor.storageMode = .shared; descriptor.usage = usage
        guard let result = device.makeTexture(descriptor: descriptor, iosurface: surface, plane: plane) else { throw NetworkHelperWire.Failure.invalidSurface }
        return result
    }
    private func acquireOutputFrame(format: NetworkVideoPixelFormat) throws -> GPUFrameLease {
        switch outputMode {
        case .pooledPacked(let pool):
            guard let frame = pool.acquire(format: format) else { throw NetworkHelperWire.Failure.unavailable }
            return frame
        case .unpooledPacked:
            return GPUFrameLease(try VideoBufferPool.makeBuffer(device: device), format: format)
        case .pooledBGRA(let pool):
            guard let frame = pool.acquire() else { throw NetworkHelperWire.Failure.unavailable }
            return frame
        case .unpooledBGRA:
            return GPUFrameLease(try SurfacePool.makeSurface())
        }
    }
    func render(_ request: NetworkMediaRenderRequest, foreground: IOSurface?, background: IOSurface?,
                completion: @escaping @Sendable (GPUFrameLease?, String?) -> Void) throws {
        guard request.isValid else { throw NetworkHelperWire.Failure.unavailable }
        let format: NetworkVideoPixelFormat = request.hasOpaqueCanvas(foreground: foreground, background: background) ? .uyvy : .uyva
        let frame = try acquireOutputFrame(format: format)
        let fg = try texture(foreground, input: request.foregroundInput)
        let bg = try texture(background, input: request.backgroundInput)
        let fgPlane1 = try texture(foreground, input: request.foregroundInput, plane: 1)
        let bgPlane1 = try texture(background, input: request.backgroundInput, plane: 1)
        let outputSurfaceTexture: MTLTexture?
        if case .surface(let surface) = frame.storage {
            outputSurfaceTexture = try texture(surface, usage: .shaderWrite)
        } else {
            outputSurfaceTexture = nil
        }
        let uniforms: [Float] = [Float(request.colour.red), Float(request.colour.green), Float(request.colour.blue), Float(request.colour.alpha),
            request.foregroundFill ? 1 : 0, request.backgroundFill ? 1 : 0, Float(request.dimming), request.foreground ? 1 : 0,
            request.background ? 1 : 0, request.text != nil ? 1 : 0, 0, 0]
            + (request.foregroundGeometry ?? NetworkMediaGeometry(width: Double(fg.width), height: Double(fg.height))).uniforms
            + (request.backgroundGeometry ?? NetworkMediaGeometry(width: Double(bg.width), height: Double(bg.height))).uniforms
            + request.foregroundInput.uniforms + request.backgroundInput.uniforms
        guard let command = queue.makeCommandBuffer(),
              let encoder = command.makeComputeCommandEncoder() else { throw NetworkHelperWire.Failure.unavailable }
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(fg, index: 0); encoder.setTexture(bg, index: 1)
        encoder.setTexture(fgPlane1, index: 3)
        encoder.setTexture(bgPlane1, index: 4)
        switch frame.storage {
        case .packedBuffer(let buffer, let packedFormat):
            encoder.setBuffer(buffer, offset: 0, index: 1)
            var alpha: UInt32 = packedFormat == .uyva ? 1 : 0
            encoder.setBytes(&alpha, length: MemoryLayout<UInt32>.size, index: 2)
        case .surface:
            encoder.setTexture(outputSurfaceTexture, index: 2)
        }
        uniforms.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: $0.count, index: 0) }
        encoder.dispatchThreads(.init(width: outputMode.isPacked ? 960 : 1920, height: 1080, depth: 1), threadsPerThreadgroup: .init(width: 16, height: 16, depth: 1))
        encoder.endEncoding()
        command.addCompletedHandler { command in
            frame.gpuMilliseconds = max(0, command.gpuEndTime - command.gpuStartTime) * 1000
            // Input IOSurfaces and the sender's pixel-buffer lease are retained
            // until this completion is acknowledged to the host.
            withExtendedLifetime((foreground, background)) {}
            completion(command.status == .completed ? frame : nil, command.status == .completed ? nil : "GPU media composition failed")
        }
        command.commit()
    }
}
