// ODX Apple Metal acceleration backend for OpenSfM feature matching and image remapping / rolling-shutter deskewing.
// Uses Metal + MetalPerformanceShaders (MPSMatrixMultiplication) on Apple Silicon unified memory.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <MetalPerformanceShaders/MetalPerformanceShaders.h>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <mutex>
#include <string>
#include <vector>

namespace {

static const char* kOdxMetalShaders = R"METAL(
#include <metal_stdlib>
using namespace metal;

struct Top2Params {
    uint tile_rows;
    uint tile_cols;
    uint row_offset;
    uint col_offset;
    uint tile_stride; // elements per row in dot_tile
};

// Update running top-2 squared L2 distances for each row i in [row_offset, row_offset + tile_rows).
// dot_tile[r * tile_stride + c] = dot(d1[row_offset + r], d2[col_offset + c]).
kernel void update_top2_rows(
    device const float* dot_tile   [[buffer(0)]],
    device const float* norm1      [[buffer(1)]],
    device const float* norm2      [[buffer(2)]],
    device float* best1_dist       [[buffer(3)]],
    device int*   best1_idx        [[buffer(4)]],
    device float* best2_dist       [[buffer(5)]],
    constant Top2Params& p         [[buffer(6)]],
    uint gid                       [[thread_position_in_grid]])
{
    if (gid >= p.tile_rows) return;
    uint row = p.row_offset + gid;
    float n1 = norm1[row];
    float b1 = best1_dist[row];
    int   i1 = best1_idx[row];
    float b2 = best2_dist[row];

    device const float* dot_row = dot_tile + gid * p.tile_stride;
    device const float* n2_ptr  = norm2 + p.col_offset;
    uint cols = p.tile_cols;

    for (uint c = 0; c < cols; ++c) {
        float dist2 = n1 + n2_ptr[c] - 2.0f * dot_row[c];
        if (dist2 < 0.0f) dist2 = 0.0f;
        if (dist2 < b1) {
            b2 = b1;
            b1 = dist2;
            i1 = int(p.col_offset + c);
        } else if (dist2 < b2) {
            b2 = dist2;
        }
    }

    best1_dist[row] = b1;
    best1_idx[row]  = i1;
    best2_dist[row] = b2;
}

// Update running top-2 squared L2 distances for each column j in [col_offset, col_offset + tile_cols).
kernel void update_top2_cols(
    device const float* dot_tile   [[buffer(0)]],
    device const float* norm1      [[buffer(1)]],
    device const float* norm2      [[buffer(2)]],
    device float* best1_dist       [[buffer(3)]],
    device int*   best1_idx        [[buffer(4)]],
    device float* best2_dist       [[buffer(5)]],
    constant Top2Params& p         [[buffer(6)]],
    uint gid                       [[thread_position_in_grid]])
{
    if (gid >= p.tile_cols) return;
    uint col = p.col_offset + gid;
    float n2 = norm2[col];
    float b1 = best1_dist[col];
    int   i1 = best1_idx[col];
    float b2 = best2_dist[col];

    uint rows = p.tile_rows;
    uint stride = p.tile_stride;
    device const float* n1_ptr = norm1 + p.row_offset;

    for (uint r = 0; r < rows; ++r) {
        float dist2 = n1_ptr[r] + n2 - 2.0f * dot_tile[r * stride + gid];
        if (dist2 < 0.0f) dist2 = 0.0f;
        if (dist2 < b1) {
            b2 = b1;
            b1 = dist2;
            i1 = int(p.row_offset + r);
        } else if (dist2 < b2) {
            b2 = dist2;
        }
    }

    best1_dist[col] = b1;
    best1_idx[col]  = i1;
    best2_dist[col] = b2;
}

// Catmull-Rom bicubic weight (a = -0.5)
inline float cubic_w(float x) {
    float ax = fabs(x);
    if (ax < 1.0f) {
        return (1.5f * ax - 2.5f) * ax * ax + 1.0f;
    } else if (ax < 2.0f) {
        return ((-0.5f * ax + 2.5f) * ax - 4.0f) * ax + 2.0f;
    }
    return 0.0f;
}

struct DeskewParams {
    uint width;
    uint height;
    uint channels;
    float shift_x; // full top-to-bottom RS shift in pixels (+x right)
    float shift_y; // full top-to-bottom RS shift in pixels (+y down)
};

kernel void deskew_rs_u8(
    device const uchar* src    [[buffer(0)]],
    device uchar*       dst    [[buffer(1)]],
    constant DeskewParams& p   [[buffer(2)]],
    uint2 gid                  [[thread_position_in_grid]])
{
    if (gid.x >= p.width || gid.y >= p.height) return;

    float H = float(p.height);
    float denom = 1.0f + p.shift_y / H;
    float t_rs = (float(gid.y) / H - 0.5f) / denom;
    float sx = float(gid.x) - t_rs * p.shift_x;
    float sy = float(gid.y) - t_rs * p.shift_y;

    int ix = int(floor(sx));
    int iy = int(floor(sy));
    float fx = sx - float(ix);
    float fy = sy - float(iy);

    float wx[4] = { cubic_w(fx + 1.0f), cubic_w(fx), cubic_w(1.0f - fx), cubic_w(2.0f - fx) };
    float wy[4] = { cubic_w(fy + 1.0f), cubic_w(fy), cubic_w(1.0f - fy), cubic_w(2.0f - fy) };

    int max_x = int(p.width) - 1;
    int max_y = int(p.height) - 1;
    uint C = p.channels;

    float acc[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    for (int j = -1; j <= 2; ++j) {
        int yy = clamp(iy + j, 0, max_y);
        float wj = wy[j + 1];
        uint row_off = uint(yy) * p.width * C;
        for (int i = -1; i <= 2; ++i) {
            int xx = clamp(ix + i, 0, max_x);
            float w = wj * wx[i + 1];
            uint idx = row_off + uint(xx) * C;
            for (uint c = 0; c < C; ++c) {
                acc[c] += w * float(src[idx + c]);
            }
        }
    }

    uint out_idx = (gid.y * p.width + gid.x) * C;
    for (uint c = 0; c < C; ++c) {
        dst[out_idx + c] = uchar(clamp(rint(acc[c]), 0.0f, 255.0f));
    }
}

kernel void deskew_rs_u16(
    device const ushort* src   [[buffer(0)]],
    device ushort*       dst   [[buffer(1)]],
    constant DeskewParams& p   [[buffer(2)]],
    uint2 gid                  [[thread_position_in_grid]])
{
    if (gid.x >= p.width || gid.y >= p.height) return;

    float H = float(p.height);
    float denom = 1.0f + p.shift_y / H;
    float t_rs = (float(gid.y) / H - 0.5f) / denom;
    float sx = float(gid.x) - t_rs * p.shift_x;
    float sy = float(gid.y) - t_rs * p.shift_y;

    int ix = int(floor(sx));
    int iy = int(floor(sy));
    float fx = sx - float(ix);
    float fy = sy - float(iy);

    float wx[4] = { cubic_w(fx + 1.0f), cubic_w(fx), cubic_w(1.0f - fx), cubic_w(2.0f - fx) };
    float wy[4] = { cubic_w(fy + 1.0f), cubic_w(fy), cubic_w(1.0f - fy), cubic_w(2.0f - fy) };

    int max_x = int(p.width) - 1;
    int max_y = int(p.height) - 1;
    uint C = p.channels;

    float acc[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    for (int j = -1; j <= 2; ++j) {
        int yy = clamp(iy + j, 0, max_y);
        float wj = wy[j + 1];
        uint row_off = uint(yy) * p.width * C;
        for (int i = -1; i <= 2; ++i) {
            int xx = clamp(ix + i, 0, max_x);
            float w = wj * wx[i + 1];
            uint idx = row_off + uint(xx) * C;
            for (uint c = 0; c < C; ++c) {
                acc[c] += w * float(src[idx + c]);
            }
        }
    }

    uint out_idx = (gid.y * p.width + gid.x) * C;
    for (uint c = 0; c < C; ++c) {
        dst[out_idx + c] = ushort(clamp(rint(acc[c]), 0.0f, 65535.0f));
    }
}

struct RemapParams {
    uint src_width;
    uint src_height;
    uint dst_width;
    uint dst_height;
    uint channels;
    float shift_x; // optional fused rolling shutter shift (in source pixels)
    float shift_y;
};

kernel void remap_bicubic_u8(
    device const uchar* src    [[buffer(0)]],
    device const float* map_x  [[buffer(1)]],
    device const float* map_y  [[buffer(2)]],
    device uchar*       dst    [[buffer(3)]],
    constant RemapParams& p    [[buffer(4)]],
    uint2 gid                  [[thread_position_in_grid]])
{
    if (gid.x >= p.dst_width || gid.y >= p.dst_height) return;

    uint m_idx = gid.y * p.dst_width + gid.x;
    float sx = map_x[m_idx];
    float sy = map_y[m_idx];

    if (p.shift_x != 0.0f || p.shift_y != 0.0f) {
        float H = float(p.src_height);
        float t_rs = (sy / H - 0.5f) / (1.0f + p.shift_y / H);
        sx -= t_rs * p.shift_x;
        sy -= t_rs * p.shift_y;
    }

    uint C = p.channels;
    uint out_idx = m_idx * C;
    if (sx < 0.0f || sy < 0.0f || sx > float(p.src_width - 1) || sy > float(p.src_height - 1)) {
        for (uint c = 0; c < C; ++c) dst[out_idx + c] = 0;
        return;
    }

    int ix = int(floor(sx));
    int iy = int(floor(sy));
    float fx = sx - float(ix);
    float fy = sy - float(iy);

    float wx[4] = { cubic_w(fx + 1.0f), cubic_w(fx), cubic_w(1.0f - fx), cubic_w(2.0f - fx) };
    float wy[4] = { cubic_w(fy + 1.0f), cubic_w(fy), cubic_w(1.0f - fy), cubic_w(2.0f - fy) };

    int max_x = int(p.src_width) - 1;
    int max_y = int(p.src_height) - 1;

    float acc[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    for (int j = -1; j <= 2; ++j) {
        int yy = clamp(iy + j, 0, max_y);
        float wj = wy[j + 1];
        uint row_off = uint(yy) * p.src_width * C;
        for (int i = -1; i <= 2; ++i) {
            int xx = clamp(ix + i, 0, max_x);
            float w = wj * wx[i + 1];
            uint idx = row_off + uint(xx) * C;
            for (uint c = 0; c < C; ++c) {
                acc[c] += w * float(src[idx + c]);
            }
        }
    }

    for (uint c = 0; c < C; ++c) {
        dst[out_idx + c] = uchar(clamp(rint(acc[c]), 0.0f, 255.0f));
    }
}

kernel void remap_bicubic_u16(
    device const ushort* src   [[buffer(0)]],
    device const float*  map_x [[buffer(1)]],
    device const float*  map_y [[buffer(2)]],
    device ushort*       dst   [[buffer(3)]],
    constant RemapParams& p    [[buffer(4)]],
    uint2 gid                  [[thread_position_in_grid]])
{
    if (gid.x >= p.dst_width || gid.y >= p.dst_height) return;

    uint m_idx = gid.y * p.dst_width + gid.x;
    float sx = map_x[m_idx];
    float sy = map_y[m_idx];

    if (p.shift_x != 0.0f || p.shift_y != 0.0f) {
        float H = float(p.src_height);
        float t_rs = (sy / H - 0.5f) / (1.0f + p.shift_y / H);
        sx -= t_rs * p.shift_x;
        sy -= t_rs * p.shift_y;
    }

    uint C = p.channels;
    uint out_idx = m_idx * C;
    if (sx < 0.0f || sy < 0.0f || sx > float(p.src_width - 1) || sy > float(p.src_height - 1)) {
        for (uint c = 0; c < C; ++c) dst[out_idx + c] = 0;
        return;
    }

    int ix = int(floor(sx));
    int iy = int(floor(sy));
    float fx = sx - float(ix);
    float fy = sy - float(iy);

    float wx[4] = { cubic_w(fx + 1.0f), cubic_w(fx), cubic_w(1.0f - fx), cubic_w(2.0f - fx) };
    float wy[4] = { cubic_w(fy + 1.0f), cubic_w(fy), cubic_w(1.0f - fy), cubic_w(2.0f - fy) };

    int max_x = int(p.src_width) - 1;
    int max_y = int(p.src_height) - 1;

    float acc[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    for (int j = -1; j <= 2; ++j) {
        int yy = clamp(iy + j, 0, max_y);
        float wj = wy[j + 1];
        uint row_off = uint(yy) * p.src_width * C;
        for (int i = -1; i <= 2; ++i) {
            int xx = clamp(ix + i, 0, max_x);
            float w = wj * wx[i + 1];
            uint idx = row_off + uint(xx) * C;
            for (uint c = 0; c < C; ++c) {
                acc[c] += w * float(src[idx + c]);
            }
        }
    }

    for (uint c = 0; c < C; ++c) {
        dst[out_idx + c] = ushort(clamp(rint(acc[c]), 0.0f, 65535.0f));
    }
}
)METAL";

struct Top2ParamsHost {
    uint32_t tile_rows;
    uint32_t tile_cols;
    uint32_t row_offset;
    uint32_t col_offset;
    uint32_t tile_stride;
};

struct DeskewParamsHost {
    uint32_t width;
    uint32_t height;
    uint32_t channels;
    float shift_x;
    float shift_y;
};

struct RemapParamsHost {
    uint32_t src_width;
    uint32_t src_height;
    uint32_t dst_width;
    uint32_t dst_height;
    uint32_t channels;
    float shift_x;
    float shift_y;
};

struct MetalContext {
    id<MTLDevice> device = nil;
    id<MTLCommandQueue> queue = nil;
    id<MTLComputePipelineState> pso_top2_rows = nil;
    id<MTLComputePipelineState> pso_top2_cols = nil;
    id<MTLComputePipelineState> pso_deskew_u8 = nil;
    id<MTLComputePipelineState> pso_deskew_u16 = nil;
    id<MTLComputePipelineState> pso_remap_u8 = nil;
    id<MTLComputePipelineState> pso_remap_u16 = nil;
    bool initialized = false;
    bool ok = false;
    std::string device_name;
    std::mutex mu;

    bool ensure_init() {
        std::lock_guard<std::mutex> lock(mu);
        if (initialized) return ok;
        initialized = true;

        @autoreleasepool {
            device = MTLCreateSystemDefaultDevice();
            if (!device || !MPSSupportsMTLDevice(device)) {
                return false;
            }
            device_name = [[device name] UTF8String];
            queue = [device newCommandQueue];
            if (!queue) return false;

            NSError* err = nil;
            NSString* src = [NSString stringWithUTF8String:kOdxMetalShaders];
            id<MTLLibrary> lib = [device newLibraryWithSource:src options:nil error:&err];
            if (!lib) {
                if (err) {
                    fprintf(stderr, "[odx_metal] Shader compile error: %s\n",
                            [[err localizedDescription] UTF8String]);
                }
                return false;
            }

            auto make_pso = [&](const char* name) -> id<MTLComputePipelineState> {
                id<MTLFunction> fn = [lib newFunctionWithName:[NSString stringWithUTF8String:name]];
                if (!fn) return nil;
                NSError* perr = nil;
                id<MTLComputePipelineState> pso = [device newComputePipelineStateWithFunction:fn error:&perr];
                if (!pso && perr) {
                    fprintf(stderr, "[odx_metal] PSO error (%s): %s\n", name,
                            [[perr localizedDescription] UTF8String]);
                }
                return pso;
            };

            pso_top2_rows = make_pso("update_top2_rows");
            pso_top2_cols = make_pso("update_top2_cols");
            pso_deskew_u8 = make_pso("deskew_rs_u8");
            pso_deskew_u16 = make_pso("deskew_rs_u16");
            pso_remap_u8 = make_pso("remap_bicubic_u8");
            pso_remap_u16 = make_pso("remap_bicubic_u16");

            ok = (pso_top2_rows && pso_top2_cols && pso_deskew_u8 && pso_deskew_u16 &&
                  pso_remap_u8 && pso_remap_u16);
        }
        return ok;
    }
};

MetalContext& get_ctx() {
    static MetalContext ctx;
    return ctx;
}

inline size_t align_bytes(size_t n, size_t a = 256) {
    return (n + a - 1) & ~(a - 1);
}

} // namespace

extern "C" {

int odx_metal_available(void) {
    return get_ctx().ensure_init() ? 1 : 0;
}

int odx_metal_device_name(char* buf, int buf_len) {
    auto& ctx = get_ctx();
    if (!ctx.ensure_init() || !buf || buf_len <= 0) return -1;
    std::snprintf(buf, static_cast<size_t>(buf_len), "%s", ctx.device_name.c_str());
    return 0;
}

// Exact L2 descriptor matching on Apple Metal GPU via tiled MPSMatrixMultiplication.
// Returns number of matches (>= 0) or -1 on error.
int odx_metal_match_l2(
    const float* d1,
    int n1,
    const float* d2,
    int n2,
    int dim,
    float lowes_ratio,
    int symmetric,
    int* out_i,
    int* out_j,
    int max_out)
{
    if (n1 < 2 || n2 < 2 || dim <= 0 || !d1 || !d2 || !out_i || !out_j || max_out <= 0) {
        return 0;
    }
    auto& ctx = get_ctx();
    if (!ctx.ensure_init()) return -1;

    std::lock_guard<std::mutex> lock(ctx.mu);

    @autoreleasepool {
        // Tile size chosen so tile dot matrix is <= 64 MB (4096 x 4096 x 4B)
        constexpr int kTile = 4096;
        const size_t row_bytes_d = align_bytes(static_cast<size_t>(dim) * sizeof(float), 16);
        const bool packed_d = (row_bytes_d == static_cast<size_t>(dim) * sizeof(float));

        id<MTLBuffer> buf_d1 = [ctx.device newBufferWithLength:static_cast<size_t>(n1) * row_bytes_d
                                                       options:MTLResourceStorageModeShared];
        id<MTLBuffer> buf_d2 = [ctx.device newBufferWithLength:static_cast<size_t>(n2) * row_bytes_d
                                                       options:MTLResourceStorageModeShared];
        id<MTLBuffer> buf_n1 = [ctx.device newBufferWithLength:static_cast<size_t>(n1) * sizeof(float)
                                                       options:MTLResourceStorageModeShared];
        id<MTLBuffer> buf_n2 = [ctx.device newBufferWithLength:static_cast<size_t>(n2) * sizeof(float)
                                                       options:MTLResourceStorageModeShared];

        if (!buf_d1 || !buf_d2 || !buf_n1 || !buf_n2) return -1;

        // Copy descriptors & compute squared L2 norms (contiguous fast path when dim % 4 == 0, e.g. 128)
        float* p_d1 = static_cast<float*>([buf_d1 contents]);
        float* p_d2 = static_cast<float*>([buf_d2 contents]);
        float* p_n1 = static_cast<float*>([buf_n1 contents]);
        float* p_n2 = static_cast<float*>([buf_n2 contents]);

        if (packed_d) {
            std::memcpy(p_d1, d1, static_cast<size_t>(n1) * dim * sizeof(float));
            std::memcpy(p_d2, d2, static_cast<size_t>(n2) * dim * sizeof(float));
        } else {
            const size_t stride_f = row_bytes_d / sizeof(float);
            for (int i = 0; i < n1; ++i) {
                std::memcpy(p_d1 + i * stride_f, d1 + static_cast<size_t>(i) * dim, dim * sizeof(float));
            }
            for (int j = 0; j < n2; ++j) {
                std::memcpy(p_d2 + j * stride_f, d2 + static_cast<size_t>(j) * dim, dim * sizeof(float));
            }
        }
        for (int i = 0; i < n1; ++i) {
            const float* r = d1 + static_cast<size_t>(i) * dim;
            float s = 0.0f;
            for (int k = 0; k < dim; ++k) s += r[k] * r[k];
            p_n1[i] = s;
        }
        for (int j = 0; j < n2; ++j) {
            const float* r = d2 + static_cast<size_t>(j) * dim;
            float s = 0.0f;
            for (int k = 0; k < dim; ++k) s += r[k] * r[k];
            p_n2[j] = s;
        }

        // Running top-2 buffers
        const float kInf = 1e30f;
        id<MTLBuffer> buf_r_b1 = [ctx.device newBufferWithLength:static_cast<size_t>(n1) * sizeof(float)
                                                         options:MTLResourceStorageModeShared];
        id<MTLBuffer> buf_r_i1 = [ctx.device newBufferWithLength:static_cast<size_t>(n1) * sizeof(int)
                                                         options:MTLResourceStorageModeShared];
        id<MTLBuffer> buf_r_b2 = [ctx.device newBufferWithLength:static_cast<size_t>(n1) * sizeof(float)
                                                         options:MTLResourceStorageModeShared];
        float* r_b1 = static_cast<float*>([buf_r_b1 contents]);
        int*   r_i1 = static_cast<int*>([buf_r_i1 contents]);
        float* r_b2 = static_cast<float*>([buf_r_b2 contents]);
        std::fill(r_b1, r_b1 + n1, kInf);
        std::fill(r_i1, r_i1 + n1, -1);
        std::fill(r_b2, r_b2 + n1, kInf);

        id<MTLBuffer> buf_c_b1 = nil;
        id<MTLBuffer> buf_c_i1 = nil;
        id<MTLBuffer> buf_c_b2 = nil;
        float* c_b1 = nullptr;
        int*   c_i1 = nullptr;
        float* c_b2 = nullptr;

        if (symmetric) {
            buf_c_b1 = [ctx.device newBufferWithLength:static_cast<size_t>(n2) * sizeof(float)
                                              options:MTLResourceStorageModeShared];
            buf_c_i1 = [ctx.device newBufferWithLength:static_cast<size_t>(n2) * sizeof(int)
                                              options:MTLResourceStorageModeShared];
            buf_c_b2 = [ctx.device newBufferWithLength:static_cast<size_t>(n2) * sizeof(float)
                                              options:MTLResourceStorageModeShared];
            c_b1 = static_cast<float*>([buf_c_b1 contents]);
            c_i1 = static_cast<int*>([buf_c_i1 contents]);
            c_b2 = static_cast<float*>([buf_c_b2 contents]);
            std::fill(c_b1, c_b1 + n2, kInf);
            std::fill(c_i1, c_i1 + n2, -1);
            std::fill(c_b2, c_b2 + n2, kInf);
        }

        const int tile_m_max = std::min(n1, kTile);
        const int tile_n_max = std::min(n2, kTile);
        const size_t tile_row_bytes = align_bytes(static_cast<size_t>(tile_n_max) * sizeof(float), 16);
        const uint32_t tile_stride = static_cast<uint32_t>(tile_row_bytes / sizeof(float));

        id<MTLBuffer> buf_tile = [ctx.device newBufferWithLength:static_cast<size_t>(tile_m_max) * tile_row_bytes
                                                         options:MTLResourceStorageModePrivate];
        if (!buf_tile) return -1;

        id<MTLCommandBuffer> cmd = [ctx.queue commandBuffer];
        if (!cmd) return -1;

        for (int r0 = 0; r0 < n1; r0 += kTile) {
            int rm = std::min(kTile, n1 - r0);
            MPSMatrixDescriptor* descA = [MPSMatrixDescriptor
                matrixDescriptorWithRows:rm
                                 columns:dim
                                rowBytes:row_bytes_d
                                dataType:MPSDataTypeFloat32];
            MPSMatrix* matA = [[MPSMatrix alloc] initWithBuffer:buf_d1
                                                         offset:static_cast<NSUInteger>(r0) * row_bytes_d
                                                     descriptor:descA];

            for (int c0 = 0; c0 < n2; c0 += kTile) {
                int cn = std::min(kTile, n2 - c0);
                MPSMatrixDescriptor* descB = [MPSMatrixDescriptor
                    matrixDescriptorWithRows:cn
                                     columns:dim
                                    rowBytes:row_bytes_d
                                    dataType:MPSDataTypeFloat32];
                MPSMatrix* matB = [[MPSMatrix alloc] initWithBuffer:buf_d2
                                                             offset:static_cast<NSUInteger>(c0) * row_bytes_d
                                                         descriptor:descB];

                MPSMatrixDescriptor* descC = [MPSMatrixDescriptor
                    matrixDescriptorWithRows:rm
                                     columns:cn
                                    rowBytes:tile_row_bytes
                                    dataType:MPSDataTypeFloat32];
                MPSMatrix* matC = [[MPSMatrix alloc] initWithBuffer:buf_tile
                                                             offset:0
                                                         descriptor:descC];

                // C(rm x cn) = A(rm x dim) * B(cn x dim)^T
                MPSMatrixMultiplication* gemm = [[MPSMatrixMultiplication alloc]
                    initWithDevice:ctx.device
                     transposeLeft:NO
                    transposeRight:YES
                        resultRows:rm
                     resultColumns:cn
                   interiorColumns:dim
                             alpha:1.0
                              beta:0.0];
                [gemm encodeToCommandBuffer:cmd leftMatrix:matA rightMatrix:matB resultMatrix:matC];

                Top2ParamsHost tp{
                    static_cast<uint32_t>(rm),
                    static_cast<uint32_t>(cn),
                    static_cast<uint32_t>(r0),
                    static_cast<uint32_t>(c0),
                    tile_stride
                };

                id<MTLComputeCommandEncoder> enc = [cmd computeCommandEncoder];
                [enc setComputePipelineState:ctx.pso_top2_rows];
                [enc setBuffer:buf_tile offset:0 atIndex:0];
                [enc setBuffer:buf_n1   offset:0 atIndex:1];
                [enc setBuffer:buf_n2   offset:0 atIndex:2];
                [enc setBuffer:buf_r_b1 offset:0 atIndex:3];
                [enc setBuffer:buf_r_i1 offset:0 atIndex:4];
                [enc setBuffer:buf_r_b2 offset:0 atIndex:5];
                [enc setBytes:&tp length:sizeof(tp) atIndex:6];
                NSUInteger tg = std::min<NSUInteger>(256, ctx.pso_top2_rows.maxTotalThreadsPerThreadgroup);
                [enc dispatchThreads:MTLSizeMake(static_cast<NSUInteger>(rm), 1, 1)
                    threadsPerThreadgroup:MTLSizeMake(tg, 1, 1)];

                if (symmetric) {
                    [enc setComputePipelineState:ctx.pso_top2_cols];
                    [enc setBuffer:buf_tile offset:0 atIndex:0];
                    [enc setBuffer:buf_n1   offset:0 atIndex:1];
                    [enc setBuffer:buf_n2   offset:0 atIndex:2];
                    [enc setBuffer:buf_c_b1 offset:0 atIndex:3];
                    [enc setBuffer:buf_c_i1 offset:0 atIndex:4];
                    [enc setBuffer:buf_c_b2 offset:0 atIndex:5];
                    [enc setBytes:&tp length:sizeof(tp) atIndex:6];
                    NSUInteger tgc = std::min<NSUInteger>(256, ctx.pso_top2_cols.maxTotalThreadsPerThreadgroup);
                    [enc dispatchThreads:MTLSizeMake(static_cast<NSUInteger>(cn), 1, 1)
                        threadsPerThreadgroup:MTLSizeMake(tgc, 1, 1)];
                }
                [enc endEncoding];
            }
        }

        [cmd commit];
        [cmd waitUntilCompleted];
        if ([cmd status] != MTLCommandBufferStatusCompleted) {
            return -1;
        }

        const float ratio2 = lowes_ratio * lowes_ratio;
        int count = 0;
        for (int i = 0; i < n1; ++i) {
            int j = r_i1[i];
            if (j < 0 || j >= n2) continue;
            if (r_b1[i] >= ratio2 * r_b2[i]) continue;
            if (symmetric) {
                if (c_i1[j] != i) continue;
                if (c_b1[j] >= ratio2 * c_b2[j]) continue;
            }
            if (count < max_out) {
                out_i[count] = i;
                out_j[count] = j;
                ++count;
            }
        }
        return count;
    }
}

static int run_deskew_impl(
    const void* src, void* dst, int width, int height, int channels,
    float shift_x, float shift_y, bool is_u16)
{
    if (!src || !dst || width <= 0 || height <= 0 || channels < 1 || channels > 4) return -1;
    auto& ctx = get_ctx();
    if (!ctx.ensure_init()) return -1;

    std::lock_guard<std::mutex> lock(ctx.mu);
    @autoreleasepool {
        const size_t elem_sz = is_u16 ? sizeof(uint16_t) : sizeof(uint8_t);
        const size_t bytes = static_cast<size_t>(width) * height * channels * elem_sz;
        id<MTLBuffer> buf_src = [ctx.device newBufferWithBytes:src
                                                        length:bytes
                                                       options:MTLResourceStorageModeShared];
        id<MTLBuffer> buf_dst = [ctx.device newBufferWithLength:bytes
                                                        options:MTLResourceStorageModeShared];
        if (!buf_src || !buf_dst) return -1;

        DeskewParamsHost p{
            static_cast<uint32_t>(width),
            static_cast<uint32_t>(height),
            static_cast<uint32_t>(channels),
            shift_x,
            shift_y
        };

        id<MTLCommandBuffer> cmd = [ctx.queue commandBuffer];
        id<MTLComputeCommandEncoder> enc = [cmd computeCommandEncoder];
        id<MTLComputePipelineState> pso = is_u16 ? ctx.pso_deskew_u16 : ctx.pso_deskew_u8;
        [enc setComputePipelineState:pso];
        [enc setBuffer:buf_src offset:0 atIndex:0];
        [enc setBuffer:buf_dst offset:0 atIndex:1];
        [enc setBytes:&p length:sizeof(p) atIndex:2];
        [enc dispatchThreads:MTLSizeMake(static_cast<NSUInteger>(width), static_cast<NSUInteger>(height), 1)
            threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        [enc endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        if ([cmd status] != MTLCommandBufferStatusCompleted) return -1;

        std::memcpy(dst, [buf_dst contents], bytes);
        return 0;
    }
}

int odx_metal_deskew_rs_u8(const uint8_t* src, uint8_t* dst, int width, int height, int channels,
                           float shift_x, float shift_y) {
    return run_deskew_impl(src, dst, width, height, channels, shift_x, shift_y, false);
}

int odx_metal_deskew_rs_u16(const uint16_t* src, uint16_t* dst, int width, int height, int channels,
                            float shift_x, float shift_y) {
    return run_deskew_impl(src, dst, width, height, channels, shift_x, shift_y, true);
}

static int run_remap_impl(
    const void* src, int src_w, int src_h,
    const float* map_x, const float* map_y,
    void* dst, int dst_w, int dst_h, int channels,
    float shift_x, float shift_y, bool is_u16)
{
    if (!src || !map_x || !map_y || !dst || src_w <= 0 || src_h <= 0 ||
        dst_w <= 0 || dst_h <= 0 || channels < 1 || channels > 4) return -1;
    auto& ctx = get_ctx();
    if (!ctx.ensure_init()) return -1;

    std::lock_guard<std::mutex> lock(ctx.mu);
    @autoreleasepool {
        const size_t elem_sz = is_u16 ? sizeof(uint16_t) : sizeof(uint8_t);
        const size_t src_bytes = static_cast<size_t>(src_w) * src_h * channels * elem_sz;
        const size_t dst_bytes = static_cast<size_t>(dst_w) * dst_h * channels * elem_sz;
        const size_t map_bytes = static_cast<size_t>(dst_w) * dst_h * sizeof(float);

        id<MTLBuffer> buf_src = [ctx.device newBufferWithBytes:src length:src_bytes options:MTLResourceStorageModeShared];
        id<MTLBuffer> buf_mx  = [ctx.device newBufferWithBytes:map_x length:map_bytes options:MTLResourceStorageModeShared];
        id<MTLBuffer> buf_my  = [ctx.device newBufferWithBytes:map_y length:map_bytes options:MTLResourceStorageModeShared];
        id<MTLBuffer> buf_dst = [ctx.device newBufferWithLength:dst_bytes options:MTLResourceStorageModeShared];
        if (!buf_src || !buf_mx || !buf_my || !buf_dst) return -1;

        RemapParamsHost p{
            static_cast<uint32_t>(src_w),
            static_cast<uint32_t>(src_h),
            static_cast<uint32_t>(dst_w),
            static_cast<uint32_t>(dst_h),
            static_cast<uint32_t>(channels),
            shift_x,
            shift_y
        };

        id<MTLCommandBuffer> cmd = [ctx.queue commandBuffer];
        id<MTLComputeCommandEncoder> enc = [cmd computeCommandEncoder];
        id<MTLComputePipelineState> pso = is_u16 ? ctx.pso_remap_u16 : ctx.pso_remap_u8;
        [enc setComputePipelineState:pso];
        [enc setBuffer:buf_src offset:0 atIndex:0];
        [enc setBuffer:buf_mx  offset:0 atIndex:1];
        [enc setBuffer:buf_my  offset:0 atIndex:2];
        [enc setBuffer:buf_dst offset:0 atIndex:3];
        [enc setBytes:&p length:sizeof(p) atIndex:4];
        [enc dispatchThreads:MTLSizeMake(static_cast<NSUInteger>(dst_w), static_cast<NSUInteger>(dst_h), 1)
            threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        [enc endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        if ([cmd status] != MTLCommandBufferStatusCompleted) return -1;

        std::memcpy(dst, [buf_dst contents], dst_bytes);
        return 0;
    }
}

int odx_metal_remap_u8(const uint8_t* src, int src_w, int src_h,
                       const float* map_x, const float* map_y,
                       uint8_t* dst, int dst_w, int dst_h, int channels,
                       float shift_x, float shift_y) {
    return run_remap_impl(src, src_w, src_h, map_x, map_y, dst, dst_w, dst_h, channels, shift_x, shift_y, false);
}

int odx_metal_remap_u16(const uint16_t* src, int src_w, int src_h,
                        const float* map_x, const float* map_y,
                        uint16_t* dst, int dst_w, int dst_h, int channels,
                        float shift_x, float shift_y) {
    return run_remap_impl(src, src_w, src_h, map_x, map_y, dst, dst_w, dst_h, channels, shift_x, shift_y, true);
}

} // extern "C"
