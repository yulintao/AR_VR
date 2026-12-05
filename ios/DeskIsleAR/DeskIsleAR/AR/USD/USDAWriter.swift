import Foundation
import simd

/// 自己拼 USDA：不依赖 SceneKit / ModelIO，也不经过任何第三方转换。
///
/// 只写我们用得到的那一小撮类型（Xform / Mesh / Material / Shader），
/// 好处是完全可控：顶点顺序、UV、材质引用都能逐项对上，出了问题可以直接读文本。
enum USDAWriter {

    /// 一片网格：正面和背面各写一个 Mesh，共用 UV 与贴图。
    struct Shell {
        var name: String
        var points: [SIMD3<Float>]
        var normals: [SIMD3<Float>]
        var uvs: [SIMD2<Float>]
        var quadIndices: [Int32]   // 每 4 个一组，顺时针或逆时针一致即可
        /// 背面用同一份数据，但 z 取反、法线取反，UV 保持（贴图本身就是背面图）
        var flipped: Bool = false
    }

    static func makeDocument(heightMeters: Float, shells: [Shell], textureName: String) -> String {
        var out = ""
        out.reserveCapacity(1 << 22)
        out += "#usda 1.0\n(\n"
        out += "    defaultPrim = \"YinYue\"\n"
        out += "    metersPerUnit = 1\n"
        out += "    upAxis = \"Y\"\n"
        out += ")\n\n"
        out += "def Xform \"YinYue\"\n{\n"

        for shell in shells {
            out += "    def Mesh \"\(shell.name)\"\n    {\n"
            out += "        uniform bool doubleSided = 0\n"
            out += "        uniform token subdivisionScheme = \"none\"\n"
            out += "        rel material:binding = </YinYue/materials/body>\n"

            out += "        int[] faceVertexCounts = ["
            let quadCount = shell.quadIndices.count / 4
            out += Array(repeating: "4", count: quadCount).joined(separator: ", ")
            out += "]\n"

            out += "        int[] faceVertexIndices = ["
            out += shell.quadIndices.map(String.init).joined(separator: ", ")
            out += "]\n"

            out += "        point3f[] points = ["
            var buffer: [String] = []
            buffer.reserveCapacity(shell.points.count)
            for p in shell.points {
                let z = shell.flipped ? -p.z : p.z
                buffer.append("(\(f(p.x)), \(f(p.y)), \(f(z)))")
            }
            out += buffer.joined(separator: ", ")
            out += "]\n"

            if shell.normals.count == shell.points.count {
                out += "        normal3f[] normals = ["
                var nb: [String] = []
                nb.reserveCapacity(shell.normals.count)
                for n in shell.normals {
                    let z = shell.flipped ? -n.z : n.z
                    nb.append("(\(f(n.x)), \(f(n.y)), \(f(n.z == 0 ? 0.0001 : z)))")
                }
                out += nb.joined(separator: ", ")
                out += "] (\n            interpolation = \"vertex\"\n        )\n"
            }

            out += "        texCoord2f[] primvars:st = ["
            var ub: [String] = []
            ub.reserveCapacity(shell.uvs.count)
            for t in shell.uvs {
                let u = shell.flipped ? 1 - t.x : t.x
                ub.append("(\(f(u)), \(f(t.y)))")
            }
            out += ub.joined(separator: ", ")
            out += "] (\n            interpolation = \"vertex\"\n        )\n"

            out += "    }\n\n"
        }

        out += """
            def Scope "materials"
            {
                def Material "body"
                {
                    token outputs:surface.connect = </YinYue/materials/body/preview.outputs:surface>

                    def Shader "preview"
                    {
                        uniform token info:id = "UsdPreviewSurface"
                        color3f inputs:diffuseColor.connect = </YinYue/materials/body/tex.outputs:rgb>
                        float inputs:metallic = 0
                        float inputs:roughness = 0.62
                        token outputs:surface
                    }

                    def Shader "tex"
                    {
                        uniform token info:id = "UsdUVTexture"
                        asset inputs:file = @\(textureName)@
                        float2 inputs:st.connect = </YinYue/materials/body/stReader.outputs:result>
                        token inputs:wrapS = "clamp"
                        token inputs:wrapT = "clamp"
                        float3 outputs:rgb
                    }

                    def Shader "stReader"
                    {
                        uniform token info:id = "UsdPrimvarReader_float2"
                        string inputs:varname = "st"
                        float2 outputs:result
                    }
                }
            }
            """.split(separator: "\n").map { $0 + "\n" }.joined()

        out += "}\n"
        return out
    }

    /// USD 习惯用 6 位小数，再多就是浪费字节。
    private static func f(_ v: Float) -> String {
        if !v.isFinite { return "0" }
        return String(format: "%.5f", v)
    }
}