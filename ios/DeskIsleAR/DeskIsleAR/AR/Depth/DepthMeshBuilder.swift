import Foundation
import Metal
import UIKit
import simd

/// 深度图 → 网格顶点。GPU 负责顶点、法线、UV 与 alpha 采样，CPU 只做索引装配。
final class DepthMeshBuilder {

    struct Params {
        var width: Int32
        var height: Int32
        var sizeX: Float
        var sizeY: Float
        var depthScale: Float
    }

    struct Result {
        let width: Int
        let height: Int
        let positions: [SIMD3<Float>]
        let normals: [SIMD3<Float>]
        let uvs: [SIMD2<Float>]
        let alphas: [Float]
        /// 四个角都不透明的格子，按逆时针给出 4 个顶点索引
        let quads: [Int32]
        let sizeX: Float
        let sizeY: Float
    }

    enum BuildError: Error {
        case noDevice
        case noLibrary
        case noFunction
        case noTexture
        case bufferFailed
        case commandFailed
    }

    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private let sampler: MTLSamplerState

    init() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw BuildError.noDevice }
        guard let queue = device.makeCommandQueue() else { throw BuildError.noDevice }
        guard let library = device.makeDefaultLibrary() else { throw BuildError.noLibrary }
        guard let function = library.makeFunction(name: "buildDepthMesh") else {
            throw BuildError.noFunction
        }
        self.device = device
        self.queue = queue
        self.pipeline = try device.makeComputePipelineState(function: function)

        let desc = MTLSamplerDescriptor()
        desc.minFilter = .linear
        desc.magFilter = .linear
        desc.sAddressMode = .clampToEdge
        desc.tAddressMode = .clampToEdge
        guard let sampler = device.makeSamplerState(descriptor: desc) else {
            throw BuildError.noTexture
        }
        self.sampler = sampler
    }

    /// - Parameters:
    ///   - depth: 归一化到 0..1 的深度，1 表示离观察者最近
    ///   - depthSize: (宽, 高)
    ///   - image: 原图，用来采样 alpha 和取尺寸比例
    ///   - targetWidth: 网格横向顶点数上限
    func build(
        depth: [Float],
        depthSize: (Int, Int),
        image: UIImage,
        characterHeight: Float,
        targetWidth: Int = 200
    ) throws -> Result {
        let imageAspect = Float(image.size.height / max(image.size.width, 1))
        let width = max(24, min(targetWidth, depthSize.0))
        var height = Int(Float(width) * imageAspect)
        height = max(24, min(height, 460))

        let count = width * height
        let sizeY = characterHeight
        let sizeX = sizeY / max(imageAspect, 0.01)
        // 厚度取身高的 12%，够看出鼻子和衣褶，又不至于像个球
        let depthScale = characterHeight * 0.12

        guard let depthBuffer = device.makeBuffer(
            length: count * MemoryLayout<Float>.stride,
            options: .storageModeShared
        ) else { throw BuildError.bufferFailed }
        // 深度图尺寸和网格尺寸不一定一致，先做一次双线性重采样
        let resampled = resample(depth: depth, from: depthSize, to: (width, height))
        depthBuffer.contents().copyMemory(
            from: resampled,
            byteCount: count * MemoryLayout<Float>.stride
        )

        guard let positionBuffer = device.makeBuffer(length: count * MemoryLayout<SIMD3<Float>>.stride, options: .storageModeShared),
              let normalBuffer = device.makeBuffer(length: count * MemoryLayout<SIMD3<Float>>.stride, options: .storageModeShared),
              let uvBuffer = device.makeBuffer(length: count * MemoryLayout<SIMD2<Float>>.stride, options: .storageModeShared),
              let alphaBuffer = device.makeBuffer(length: count * MemoryLayout<Float>.stride, options: .storageModeShared)
        else { throw BuildError.bufferFailed }

        guard let texture = makeTexture(from: image) else { throw BuildError.noTexture }

        var params = Params(
            width: Int32(width),
            height: Int32(height),
            sizeX: sizeX,
            sizeY: sizeY,
            depthScale: depthScale
        )

        guard let command = queue.makeCommandBuffer(),
              let encoder = command.makeComputeCommandEncoder()
        else { throw BuildError.commandFailed }

        encoder.setComputePipelineState(pipeline)
        encoder.setBuffer(depthBuffer, offset: 0, index: 0)
        encoder.setTexture(texture, index: 0)
        encoder.setBuffer(positionBuffer, offset: 0, index: 1)
        encoder.setBuffer(normalBuffer, offset: 0, index: 2)
        encoder.setBuffer(uvBuffer, offset: 0, index: 3)
        encoder.setBuffer(alphaBuffer, offset: 0, index: 4)
        encoder.setBytes(&params, length: MemoryLayout<Params>.stride, index: 5)

        let threadWidth = pipeline.threadExecutionWidth
        let threadHeight = max(1, pipeline.maxTotalThreadsPerThreadgroup / threadWidth)
        let threadsPerGroup = MTLSize(width: threadWidth, height: threadHeight, depth: 1)
        let groups = MTLSize(
            width: (width + threadWidth - 1) / threadWidth,
            height: (height + threadHeight - 1) / threadHeight,
            depth: 1
        )
        encoder.dispatchThreadgroups(groups, threadsPerThreadgroup: threadsPerGroup)
        encoder.endEncoding()
        command.commit()
        command.waitUntilCompleted()

        let positions = readBuffer(positionBuffer, count: count, as: SIMD3<Float>.self)
        let normals = readBuffer(normalBuffer, count: count, as: SIMD3<Float>.self)
        let uvs = readBuffer(uvBuffer, count: count, as: SIMD2<Float>.self)
        let alphas = readBuffer(alphaBuffer, count: count, as: Float.self)

        var quads: [Int32] = []
        quads.reserveCapacity(count * 2)
        for y in 0..<(height - 1) {
            for x in 0..<(width - 1) {
                let i0 = y * width + x
                let i1 = i0 + 1
                let i2 = i0 + width + 1
                let i3 = i0 + width
                // 四个角都要足够不透明，否则轮廓外会拖出一层灰边
                let minAlpha = min(min(alphas[i0], alphas[i1]), min(alphas[i2], alphas[i3]))
                if minAlpha < 0.45 { continue }
                quads.append(contentsOf: [Int32(i0), Int32(i1), Int32(i2), Int32(i3)])
            }
        }

        return Result(
            width: width,
            height: height,
            positions: positions,
            normals: normals,
            uvs: uvs,
            alphas: alphas,
            quads: quads,
            sizeX: sizeX,
            sizeY: sizeY
        )
    }

    // MARK: - 封边

    /// 侧面封边：正面和背面是同一套顶点镜像出来的，边缘那一圈现在是空的，
    /// 侧面看过去会像一张对折的纸。这里沿轮廓把前后两圈缝起来。
    struct Rim {
        let points: [SIMD3<Float>]
        let normals: [SIMD3<Float>]
        let uvs: [SIMD2<Float>]
        let quads: [Int32]
    }

    func buildRim(
        positions: [SIMD3<Float>],
        uvs: [SIMD2<Float>],
        quads: [Int32],
        maxEdges: Int = 8000
    ) -> Rim? {
        guard quads.count >= 4, positions.count == uvs.count else { return nil }

        // 四边形四条边；只出现一次的边就是轮廓边
        var edgeCount: [UInt64: Int] = [:]
        var edges: [(Int32, Int32)] = []
        let quadCount = quads.count / 4
        for q in 0..<quadCount {
            let base = q * 4
            let a = quads[base], b = quads[base + 1], c = quads[base + 2], d = quads[base + 3]
            for (p, r) in [(a, b), (b, c), (c, d), (d, a)] {
                let lo = min(p, r), hi = max(p, r)
                let key = UInt64(UInt32(lo)) << 32 | UInt64(UInt32(hi))
                edgeCount[key, default: 0] += 1
                edges.append((p, r))
            }
        }

        var centroid = SIMD3<Float>.zero
        for p in positions { centroid += p }
        centroid /= Float(max(positions.count, 1))

        var points: [SIMD3<Float>] = []
        var normals: [SIMD3<Float>] = []
        var rimUVs: [SIMD2<Float>] = []
        var rimQuads: [Int32] = []
        points.reserveCapacity(1024 * 4)
        rimQuads.reserveCapacity(1024 * 4)

        for (p, r) in edges {
            let lo = min(p, r), hi = max(p, r)
            let key = UInt64(UInt32(lo)) << 32 | UInt64(UInt32(hi))
            guard edgeCount[key] == 1 else { continue }

            let pa = positions[Int(p)], pb = positions[Int(r)]
            let edge = pb - pa
            let mid = (pa + pb) * 0.5
            var outward = mid - centroid
            outward.z = 0
            // 取与边垂直的分量，作为封边朝向
            let len2 = edge.x * edge.x + edge.y * edge.y
            var n = outward
            if len2 > 1e-8 {
                let t = (outward.x * edge.x + outward.y * edge.y) / len2
                n = SIMD3<Float>(outward.x - edge.x * t, outward.y - edge.y * t, 0)
            }
            let nl = (n.x * n.x + n.y * n.y + n.z * n.z).squareRoot()
            n = nl > 1e-6 ? n / nl : SIMD3<Float>(0, 0, 1)

            // 每个轮廓边生成 4 个独立顶点（前后各两点），不共享，省得管索引
            let i0 = Int32(points.count)
            points.append(SIMD3<Float>(pa.x, pa.y, abs(pa.z)))
            points.append(SIMD3<Float>(pb.x, pb.y, abs(pb.z)))
            points.append(SIMD3<Float>(pb.x, pb.y, -abs(pb.z)))
            points.append(SIMD3<Float>(pa.x, pa.y, -abs(pa.z)))
            for _ in 0..<4 { normals.append(n) }
            rimUVs.append(uvs[Int(p)])
            rimUVs.append(uvs[Int(r)])
            rimUVs.append(uvs[Int(r)])
            rimUVs.append(uvs[Int(p)])
            rimQuads.append(contentsOf: [i0, i0 + 1, i0 + 2, i0 + 3])

            if rimQuads.count / 4 >= maxEdges { break }
        }

        guard !rimQuads.isEmpty else { return nil }
        return Rim(points: points, normals: normals, uvs: rimUVs, quads: rimQuads)
    }

    // MARK: - 内部

    private func readBuffer<T>(_ buffer: MTLBuffer, count: Int, as: T.Type) -> [T] {
        let pointer = buffer.contents().bindMemory(to: T.self, capacity: count)
        return Array(UnsafeBufferPointer(start: pointer, count: count))
    }

    /// 深度图尺寸固定（模型输出），网格尺寸随图片比例变，必须重采样一次。
    private func resample(depth: [Float], from: (Int, Int), to: (Int, Int)) -> [Float] {
        let (sw, sh) = from
        let (dw, dh) = to
        var out = [Float](repeating: 0, count: dw * dh)
        for y in 0..<dh {
            let sy = (Float(y) + 0.5) / Float(dh) * Float(sh) - 0.5
            let y0 = max(0, min(sh - 1, Int(floor(sy))))
            let y1 = max(0, min(sh - 1, y0 + 1))
            let fy = max(0, min(1, sy - Float(y0)))
            for x in 0..<dw {
                let sx = (Float(x) + 0.5) / Float(dw) * Float(sw) - 0.5
                let x0 = max(0, min(sw - 1, Int(floor(sx))))
                let x1 = max(0, min(sw - 1, x0 + 1))
                let fx = max(0, min(1, sx - Float(x0)))
                let a = depth[y0 * sw + x0] * (1 - fx) + depth[y0 * sw + x1] * fx
                let b = depth[y1 * sw + x0] * (1 - fx) + depth[y1 * sw + x1] * fx
                out[y * dw + x] = a * (1 - fy) + b * fy
            }
        }
        return out
    }

    private func makeTexture(from image: UIImage) -> MTLTexture? {
        guard let cgImage = image.cgImage else { return nil }
        let width = cgImage.width
        let height = cgImage.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: desc) else { return nil }
        texture.replace(
            region: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0,
            withBytes: pixels,
            bytesPerRow: width * 4
        )
        return texture
    }
}