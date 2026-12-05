#include <metal_stdlib>
using namespace metal;

struct MeshParams {
    int width;        // 网格横向顶点数
    int height;       // 网格纵向顶点数
    float sizeX;      // 角色在世界里的宽度（米）
    float sizeY;      // 角色在世界里的高度（米）
    float depthScale; // 深度归一值 0..1 映射到的厚度（米）
};

/// 把深度图变成网格顶点。
///
/// 一张定点图里有 5 万个顶点，逐个在 CPU 上算位置、法线和 alpha 采样会明显卡首屏，
/// 这里一次性丢给 GPU：每个线程算一个顶点，同时用同一个线程组把源图纹理的 alpha
/// 采样出来（这一趟顺便完成了"图像处理"那部分）。
kernel void buildDepthMesh(
    device const float* depth [[buffer(0)]],
    texture2d<float, access::sample> source [[texture(0)]],
    device float3* positions [[buffer(1)]],
    device float3* normals [[buffer(2)]],
    device float2* uvs [[buffer(3)]],
    device float* alpha [[buffer(4)]],
    constant MeshParams& params [[buffer(5)]],
    uint2 gid [[thread_position_in_grid]])
{
    if (int(gid.x) >= params.width || int(gid.y) >= params.height) {
        return;
    }

    const uint index = gid.y * uint(params.width) + gid.x;
    const float u = (float(gid.x) + 0.5) / float(params.width);
    const float v = (float(gid.y) + 0.5) / float(params.height);

    constexpr sampler smp(coord::normalized, filter::linear, address::clamp_to_edge);
    const float4 texel = source.sample(smp, float2(u, v));
    alpha[index] = texel.a;

    const float d = clamp(depth[index], 0.0, 1.0);
    const float x = (u - 0.5) * params.sizeX;
    const float y = (1.0 - v) * params.sizeY;
    const float z = d * params.depthScale;
    positions[index] = float3(x, y, z);
    uvs[index] = float2(u, 1.0 - v);

    // 法线用中心差分，边界处退化成单边差分
    const int w = params.width;
    const int h = params.height;
    const int ix = int(gid.x);
    const int iy = int(gid.y);
    const int left = max(ix - 1, 0);
    const int right = min(ix + 1, w - 1);
    const int up = max(iy - 1, 0);
    const int down = min(iy + 1, h - 1);

    const float dL = clamp(depth[iy * w + left], 0.0, 1.0);
    const float dR = clamp(depth[iy * w + right], 0.0, 1.0);
    const float dU = clamp(depth[up * w + ix], 0.0, 1.0);
    const float dD = clamp(depth[down * w + ix], 0.0, 1.0);

    const float dx = max(params.sizeX / float(w), 1e-5);
    const float dy = max(params.sizeY / float(h), 1e-5);
    const float dzdx = (dR - dL) * params.depthScale / (2.0 * dx);
    const float dzdy = (dD - dU) * params.depthScale / (2.0 * dy);

    // 曲面 z = f(x, y) 的法线：(-dz/dx, -dz/dy, 1) 归一化（y 轴在图像里向下，符号已对上）
    const float3 n = normalize(float3(-dzdx, dzdy, 1.0));
    normals[index] = n;
}