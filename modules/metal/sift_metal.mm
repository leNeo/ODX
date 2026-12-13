// ODX Apple Metal SIFT feature extractor (SIFT_METAL) for OpenSfM.
// Implements Lowe / OpenCV-compatible scale-space SIFT entirely on Apple Silicon Metal GPU:
//   - Optional 2x bilinear upsampling (first_octave = -1, matching OpenCV SIFT)
//   - Separable Gaussian pyramid & Difference-of-Gaussians (DoG)
//   - 3D scale-space extrema detection + iterative 3D Taylor/Hessian subpixel localization
//   - Contrast & Harris edge-ratio filtering
//   - 36-bin smoothed orientation histogram with multi-peak emission
//   - 128-D trilinear-interpolated SIFT descriptors (+ optional RootSIFT)

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <mutex>
#include <vector>

namespace {

static const char* kSiftMetalShaders = R"METAL(
#include <metal_stdlib>
using namespace metal;

struct ImageSize {
    uint width;
    uint height;
};

struct BlurParams {
    uint width;
    uint height;
    int  radius;
};

struct ExtremaParams {
    uint  width;
    uint  height;
    uint  octave;
    uint  layer;          // 1 .. n_intervals
    uint  n_intervals;
    float prelim_thresh;  // 0.5 * contrast_thresh / n_intervals
    float contrast_thresh;// contrast_thresh / n_intervals
    float edge_thresh;    // e.g. 10.0
    float sigma;          // base sigma (1.6)
    uint  max_keypoints;
};

struct RawKeypoint {
    uint  octave;
    uint  layer;
    float x;         // in octave coordinates
    float y;         // in octave coordinates
    float sigma_oct; // effective sigma in octave pixels
    float response;  // |DoG value|
};

struct OrientedKeypoint {
    float x_img;
    float y_img;
    float size_img;
    float angle_deg;
    uint  octave;
    uint  layer;
    float x_oct;
    float y_oct;
    float sigma_oct;
    float response;
};

struct OrientParams {
    uint  width;
    uint  height;
    uint  octave;
    uint  layer;
    uint  n_raw;
    float scale_factor; // octave pixels -> original image pixels
    uint  orig_width;
    uint  orig_height;
    uint  max_oriented;
};

struct DescrParams {
    uint  width;
    uint  height;
    uint  octave;
    uint  layer;
    uint  n_oriented;
    uint  root_sift;
};

// Convert uint8 grayscale [0..255] -> float32 [0..1]
kernel void u8_to_f32(
    device const uchar* src [[buffer(0)]],
    device float*       dst [[buffer(1)]],
    constant ImageSize& p   [[buffer(2)]],
    uint2 gid               [[thread_position_in_grid]])
{
    if (gid.x >= p.width || gid.y >= p.height) return;
    uint idx = gid.y * p.width + gid.x;
    dst[idx] = float(src[idx]) * (1.0f / 255.0f);
}

// 2x bilinear upsample (matching OpenCV SIFT octave -1)
kernel void upsample_2x(
    device const float* src  [[buffer(0)]],
    device float*       dst  [[buffer(1)]],
    constant ImageSize& srcP [[buffer(2)]],
    constant ImageSize& dstP [[buffer(3)]],
    uint2 gid                [[thread_position_in_grid]])
{
    if (gid.x >= dstP.width || gid.y >= dstP.height) return;
    float sx = (float(gid.x) + 0.5f) * 0.5f - 0.5f;
    float sy = (float(gid.y) + 0.5f) * 0.5f - 0.5f;
    int x0 = clamp(int(floor(sx)), 0, int(srcP.width) - 1);
    int y0 = clamp(int(floor(sy)), 0, int(srcP.height) - 1);
    int x1 = min(x0 + 1, int(srcP.width) - 1);
    int y1 = min(y0 + 1, int(srcP.height) - 1);
    float fx = clamp(sx - float(x0), 0.0f, 1.0f);
    float fy = clamp(sy - float(y0), 0.0f, 1.0f);
    float v00 = src[uint(y0) * srcP.width + uint(x0)];
    float v10 = src[uint(y0) * srcP.width + uint(x1)];
    float v01 = src[uint(y1) * srcP.width + uint(x0)];
    float v11 = src[uint(y1) * srcP.width + uint(x1)];
    float v0 = mix(v00, v10, fx);
    float v1 = mix(v01, v11, fx);
    dst[gid.y * dstP.width + gid.x] = mix(v0, v1, fy);
}

// 2x box-filter downsample (exact pixel-center alignment across octaves)
kernel void downsample_2x(
    device const float* src  [[buffer(0)]],
    device float*       dst  [[buffer(1)]],
    constant ImageSize& srcP [[buffer(2)]],
    constant ImageSize& dstP [[buffer(3)]],
    uint2 gid                [[thread_position_in_grid]])
{
    if (gid.x >= dstP.width || gid.y >= dstP.height) return;
    uint x0 = min(gid.x * 2, srcP.width - 1);
    uint x1 = min(gid.x * 2 + 1, srcP.width - 1);
    uint y0 = min(gid.y * 2, srcP.height - 1);
    uint y1 = min(gid.y * 2 + 1, srcP.height - 1);
    float v = 0.25f * (src[y0 * srcP.width + x0] + src[y0 * srcP.width + x1] +
                       src[y1 * srcP.width + x0] + src[y1 * srcP.width + x1]);
    dst[gid.y * dstP.width + gid.x] = v;
}

// Separable horizontal 1D Gaussian blur (replicate border)
kernel void blur_h(
    device const float* src    [[buffer(0)]],
    device float*       dst    [[buffer(1)]],
    device const float* weights[[buffer(2)]],
    constant BlurParams& p     [[buffer(3)]],
    uint2 gid                  [[thread_position_in_grid]])
{
    if (gid.x >= p.width || gid.y >= p.height) return;
    int max_x = int(p.width) - 1;
    uint row = gid.y * p.width;
    float acc = src[row + gid.x] * weights[0];
    int cx = int(gid.x);
    for (int k = 1; k <= p.radius; ++k) {
        float w = weights[k];
        int xl = max(0, cx - k);
        int xr = min(max_x, cx + k);
        acc += w * (src[row + uint(xl)] + src[row + uint(xr)]);
    }
    dst[row + gid.x] = acc;
}

// Separable vertical 1D Gaussian blur (replicate border)
kernel void blur_v(
    device const float* src    [[buffer(0)]],
    device float*       dst    [[buffer(1)]],
    device const float* weights[[buffer(2)]],
    constant BlurParams& p     [[buffer(3)]],
    uint2 gid                  [[thread_position_in_grid]])
{
    if (gid.x >= p.width || gid.y >= p.height) return;
    int max_y = int(p.height) - 1;
    uint col = gid.x;
    float acc = src[gid.y * p.width + col] * weights[0];
    int cy = int(gid.y);
    for (int k = 1; k <= p.radius; ++k) {
        float w = weights[k];
        int yt = max(0, cy - k);
        int yb = min(max_y, cy + k);
        acc += w * (src[uint(yt) * p.width + col] + src[uint(yb) * p.width + col]);
    }
    dst[gid.y * p.width + col] = acc;
}

// Difference of Gaussians: dog = g_next - g_prev
kernel void compute_dog(
    device const float* g_prev [[buffer(0)]],
    device const float* g_next [[buffer(1)]],
    device float*       dog    [[buffer(2)]],
    constant ImageSize& p      [[buffer(3)]],
    uint2 gid                  [[thread_position_in_grid]])
{
    if (gid.x >= p.width || gid.y >= p.height) return;
    uint idx = gid.y * p.width + gid.x;
    dog[idx] = g_next[idx] - g_prev[idx];
}

// 3D scale-space extrema detection + iterative 3D Taylor refinement + edge ratio check
kernel void detect_extrema(
    device const float* dog_prev [[buffer(0)]],
    device const float* dog_curr [[buffer(1)]],
    device const float* dog_next [[buffer(2)]],
    device RawKeypoint* out_kps  [[buffer(3)]],
    device atomic_uint* out_cnt  [[buffer(4)]],
    constant ExtremaParams& p    [[buffer(5)]],
    uint2 gid                    [[thread_position_in_grid]])
{
    constexpr int kBorder = 5;
    if (int(gid.x) < kBorder || int(gid.x) >= int(p.width) - kBorder ||
        int(gid.y) < kBorder || int(gid.y) >= int(p.height) - kBorder) {
        return;
    }

    uint w = p.width;
    uint idx = gid.y * w + gid.x;
    float val = dog_curr[idx];
    if (fabs(val) <= p.prelim_thresh) return;

    // 26-neighbor strict extremum check
    bool is_max = (val > 0.0f);
    bool is_min = (val < 0.0f);
    if (!is_max && !is_min) return;

    for (int dy = -1; dy <= 1; ++dy) {
        uint r = uint(int(gid.y) + dy) * w;
        for (int dx = -1; dx <= 1; ++dx) {
            uint c = uint(int(gid.x) + dx);
            float vp = dog_prev[r + c];
            float vn = dog_next[r + c];
            if (is_max) {
                if (val < vp || val < vn) return;
                if ((dx != 0 || dy != 0) && val < dog_curr[r + c]) return;
            } else {
                if (val > vp || val > vn) return;
                if ((dx != 0 || dy != 0) && val > dog_curr[r + c]) return;
            }
        }
    }

    // Iterative 3D subpixel quadratic refinement (up to 5 steps; fixed layer plane pointers)
    int cx = int(gid.x);
    int cy = int(gid.y);
    float xi = 0.0f, xr = 0.0f, xc = 0.0f;
    bool converged = false;
    float dxx = 0.0f, dyy = 0.0f, dxy = 0.0f;
    float gx = 0.0f, gy = 0.0f, gs = 0.0f;
    float v_center = val;

    for (int iter = 0; iter < 5; ++iter) {
        if (cx < kBorder || cx >= int(p.width) - kBorder ||
            cy < kBorder || cy >= int(p.height) - kBorder) {
            return;
        }
        uint r0 = uint(cy) * w;
        uint rm = uint(cy - 1) * w;
        uint rp = uint(cy + 1) * w;
        uint c0 = uint(cx);

        v_center = dog_curr[r0 + c0];
        gx = 0.5f * (dog_curr[r0 + c0 + 1] - dog_curr[r0 + c0 - 1]);
        gy = 0.5f * (dog_curr[rp + c0]     - dog_curr[rm + c0]);
        gs = 0.5f * (dog_next[r0 + c0]     - dog_prev[r0 + c0]);

        float v2 = 2.0f * v_center;
        dxx = dog_curr[r0 + c0 + 1] + dog_curr[r0 + c0 - 1] - v2;
        dyy = dog_curr[rp + c0]     + dog_curr[rm + c0]     - v2;
        float dss = dog_next[r0 + c0] + dog_prev[r0 + c0]   - v2;
        dxy = 0.25f * (dog_curr[rp + c0 + 1] - dog_curr[rp + c0 - 1] -
                       dog_curr[rm + c0 + 1] + dog_curr[rm + c0 - 1]);
        float dxs = 0.25f * (dog_next[r0 + c0 + 1] - dog_next[r0 + c0 - 1] -
                             dog_prev[r0 + c0 + 1] + dog_prev[r0 + c0 - 1]);
        float dys = 0.25f * (dog_next[rp + c0] - dog_next[rm + c0] -
                             dog_prev[rp + c0] + dog_prev[rm + c0]);

        // Closed-form 3x3 symmetric linear solve: H * [xc, xr, xi]^T = -[gx, gy, gs]^T
        float c00 = dyy * dss - dys * dys;
        float c01 = dys * dxs - dxy * dss;
        float c02 = dxy * dys - dyy * dxs;
        float c11 = dxx * dss - dxs * dxs;
        float c12 = dxy * dxs - dxx * dys;
        float c22 = dxx * dyy - dxy * dxy;
        float det = dxx * c00 + dxy * c01 + dxs * c02;
        if (fabs(det) < 1e-12f) return;
        float inv_det = -1.0f / det;

        xc = (c00 * gx + c01 * gy + c02 * gs) * inv_det;
        xr = (c01 * gx + c11 * gy + c12 * gs) * inv_det;
        xi = (c02 * gx + c12 * gy + c22 * gs) * inv_det;

        if (fabs(xc) < 0.5f && fabs(xr) < 0.5f && fabs(xi) < 0.5f) {
            converged = true;
            break;
        }
        if (fabs(xc) > 1e4f || fabs(xr) > 1e4f || fabs(xi) > 1e4f) return;
        cx += int(rint(xc));
        cy += int(rint(xr));
        // If scale step leaves current layer plane, stop refinement
        if (fabs(xi) >= 0.5f && iter == 4) return;
    }

    if (!converged) return;

    float contr = v_center + 0.5f * (gx * xc + gy * xr + gs * xi);
    if (fabs(contr) < p.contrast_thresh) return;

    // Principal curvature (edge response) check
    float tr = dxx + dyy;
    float det_xy = dxx * dyy - dxy * dxy;
    float r_edge = p.edge_thresh;
    if (det_xy <= 0.0f) return;
    if (tr * tr * r_edge >= (r_edge + 1.0f) * (r_edge + 1.0f) * det_xy) return;

    float s_sub = float(p.layer) + xi;
    if (s_sub < 0.5f || s_sub > float(p.n_intervals) + 0.5f) return;

    uint slot = atomic_fetch_add_explicit(out_cnt, 1u, memory_order_relaxed);
    if (slot >= p.max_keypoints) return;

    RawKeypoint kp;
    kp.octave    = p.octave;
    kp.layer     = p.layer;
    kp.x         = float(cx) + xc;
    kp.y         = float(cy) + xr;
    kp.sigma_oct = p.sigma * pow(2.0f, s_sub / float(p.n_intervals));
    kp.response  = fabs(contr);
    out_kps[slot] = kp;
}

// Compute 36-bin smoothed orientation histogram for each raw keypoint matching (octave, layer)
kernel void assign_orientations(
    device const float*        gauss_img [[buffer(0)]],
    device const RawKeypoint*  raw_kps   [[buffer(1)]],
    device OrientedKeypoint*   out_kps   [[buffer(2)]],
    device atomic_uint*        out_cnt   [[buffer(3)]],
    constant OrientParams&     p         [[buffer(4)]],
    uint gid                             [[thread_position_in_grid]])
{
    if (gid >= p.n_raw) return;
    RawKeypoint rk = raw_kps[gid];
    if (rk.octave != p.octave || rk.layer != p.layer) return;

    constexpr int kBins = 36;
    float hist[kBins];
    for (int i = 0; i < kBins; ++i) hist[i] = 0.0f;

    float sigma_w = 1.5f * rk.sigma_oct;
    int radius = min(int(rint(3.0f * sigma_w)), 24);
    float expf_scale = -0.5f / (sigma_w * sigma_w);

    int cx = int(rint(rk.x));
    int cy = int(rint(rk.y));
    int w = int(p.width);
    int h = int(p.height);

    for (int dy = -radius; dy <= radius; ++dy) {
        int y = cy + dy;
        if (y <= 0 || y >= h - 1) continue;
        for (int dx = -radius; dx <= radius; ++dx) {
            int x = cx + dx;
            if (x <= 0 || x >= w - 1) continue;
            float gx = gauss_img[uint(y) * p.width + uint(x + 1)] - gauss_img[uint(y) * p.width + uint(x - 1)];
            float gy = gauss_img[uint(y + 1) * p.width + uint(x)] - gauss_img[uint(y - 1) * p.width + uint(x)];
            float mag = sqrt(gx * gx + gy * gy);
            float weight = exp(float(dx * dx + dy * dy) * expf_scale);
            float ori = atan2(gy, gx); // [-pi, pi]
            if (ori < 0.0f) ori += 6.283185307f;
            int bin = int(rint(ori * (float(kBins) / 6.283185307f))) % kBins;
            hist[bin] += weight * mag;
        }
    }

    // Smooth histogram with [1, 4, 6, 4, 1] / 16 (matching OpenCV)
    float smooth[kBins];
    float max_val = 0.0f;
    for (int i = 0; i < kBins; ++i) {
        int im2 = (i + kBins - 2) % kBins;
        int im1 = (i + kBins - 1) % kBins;
        int ip1 = (i + 1) % kBins;
        int ip2 = (i + 2) % kBins;
        float v = (hist[im2] + hist[ip2]) * (1.0f / 16.0f) +
                  (hist[im1] + hist[ip1]) * (4.0f / 16.0f) +
                  hist[i] * (6.0f / 16.0f);
        smooth[i] = v;
        if (v > max_val) max_val = v;
    }

    float mag_thr = max_val * 0.8f;
    if (mag_thr <= 0.0f) return;

    float x_img = clamp((rk.x + 0.5f) * p.scale_factor - 0.5f, 0.0f, float(p.orig_width - 1));
    float y_img = clamp((rk.y + 0.5f) * p.scale_factor - 0.5f, 0.0f, float(p.orig_height - 1));
    float size_img = rk.sigma_oct * p.scale_factor * 2.0f;

    int emitted = 0;
    for (int i = 0; i < kBins; ++i) {
        int l = (i + kBins - 1) % kBins;
        int r = (i + 1) % kBins;
        float v = smooth[i];
        if (v > smooth[l] && v > smooth[r] && v >= mag_thr) {
            float denom = smooth[l] - 2.0f * v + smooth[r];
            float peak = float(i) + (fabs(denom) > 1e-12f ? 0.5f * (smooth[l] - smooth[r]) / denom : 0.0f);
            if (peak < 0.0f) peak += float(kBins);
            if (peak >= float(kBins)) peak -= float(kBins);
            float angle_deg = peak * (360.0f / float(kBins));
            if (angle_deg >= 360.0f) angle_deg -= 360.0f;

            uint slot = atomic_fetch_add_explicit(out_cnt, 1u, memory_order_relaxed);
            if (slot >= p.max_oriented) return;
            OrientedKeypoint okp;
            okp.x_img     = x_img;
            okp.y_img     = y_img;
            okp.size_img  = size_img;
            okp.angle_deg = angle_deg;
            okp.octave    = rk.octave;
            okp.layer     = rk.layer;
            okp.x_oct     = rk.x;
            okp.y_oct     = rk.y;
            okp.sigma_oct = rk.sigma_oct;
            okp.response  = rk.response;
            out_kps[slot] = okp;
            if (++emitted >= 4) break;
        }
    }
}

// Compute 128-D SIFT descriptor (4x4 spatial x 8 orientation bins, trilinear interpolation)
kernel void compute_descriptors(
    device const float*            gauss_img [[buffer(0)]],
    device const OrientedKeypoint* kps       [[buffer(1)]],
    device float*                  out_desc  [[buffer(2)]],
    constant DescrParams&          p         [[buffer(3)]],
    uint gid                                 [[thread_position_in_grid]])
{
    if (gid >= p.n_oriented) return;
    OrientedKeypoint kp = kps[gid];
    if (kp.octave != p.octave || kp.layer != p.layer) return;

    constexpr int d = 4;
    constexpr int n = 8;
    float hist[128];
    for (int i = 0; i < 128; ++i) hist[i] = 0.0f;

    float angle_rad = kp.angle_deg * (3.1415926535f / 180.0f);
    float cos_t = cos(angle_rad);
    float sin_t = sin(angle_rad);
    float hist_width = 3.0f * kp.sigma_oct;
    float inv_hw = 1.0f / max(hist_width, 1e-4f);
    float cos_s = cos_t * inv_hw;
    float sin_s = sin_t * inv_hw;
    int radius = min(int(rint(hist_width * 1.41421356f * float(d + 1) * 0.5f)), 48);
    float exp_scale = -1.0f / (0.5f * float(d * d));

    int cx = int(rint(kp.x_oct));
    int cy = int(rint(kp.y_oct));
    int w = int(p.width);
    int h = int(p.height);

    for (int i = -radius; i <= radius; ++i) {
        int y = cy + i;
        if (y <= 0 || y >= h - 1) continue;
        for (int j = -radius; j <= radius; ++j) {
            int x = cx + j;
            if (x <= 0 || x >= w - 1) continue;

            float c_rot = float(j) * cos_s + float(i) * sin_s;
            float r_rot = -float(j) * sin_s + float(i) * cos_s;
            float rbin = r_rot + float(d) * 0.5f - 0.5f;
            float cbin = c_rot + float(d) * 0.5f - 0.5f;
            if (rbin <= -1.0f || rbin >= float(d) || cbin <= -1.0f || cbin >= float(d)) {
                continue;
            }

            float gx = gauss_img[uint(y) * p.width + uint(x + 1)] - gauss_img[uint(y) * p.width + uint(x - 1)];
            float gy = gauss_img[uint(y + 1) * p.width + uint(x)] - gauss_img[uint(y - 1) * p.width + uint(x)];
            float mag = sqrt(gx * gx + gy * gy);
            float weight = exp((c_rot * c_rot + r_rot * r_rot) * exp_scale) * mag;

            float ori = atan2(gy, gx) - angle_rad;
            // Wrap to [0, 2*pi)
            ori = ori - 6.283185307f * floor(ori * (1.0f / 6.283185307f));
            float obin = ori * (float(n) / 6.283185307f);

            int r0 = int(floor(rbin));
            int c0 = int(floor(cbin));
            int o0 = int(floor(obin));
            float dr = rbin - float(r0);
            float dc = cbin - float(c0);
            float dob = obin - float(o0);

            int o0_w = ((o0 % n) + n) % n;
            int o1_w = (o0_w + 1) % n;

            for (int rr = 0; rr <= 1; ++rr) {
                int ri = r0 + rr;
                if (ri < 0 || ri >= d) continue;
                float wr = (rr == 0) ? (1.0f - dr) : dr;
                for (int cc = 0; cc <= 1; ++cc) {
                    int ci = c0 + cc;
                    if (ci < 0 || ci >= d) continue;
                    float wc = (cc == 0) ? (1.0f - dc) : dc;
                    float wrc = weight * wr * wc;
                    int base = (ri * d + ci) * n;
                    hist[base + o0_w] += wrc * (1.0f - dob);
                    hist[base + o1_w] += wrc * dob;
                }
            }
        }
    }

    // L2 normalize, clip at 0.2, re-normalize, scale to OpenCV [0..255] float32 (or RootSIFT)
    float norm2 = 0.0f;
    for (int i = 0; i < 128; ++i) norm2 += hist[i] * hist[i];
    float thr = sqrt(norm2) * 0.2f;
    float norm2_clip = 0.0f;
    for (int i = 0; i < 128; ++i) {
        if (hist[i] > thr) hist[i] = thr;
        norm2_clip += hist[i] * hist[i];
    }
    float inv_norm = 512.0f / max(sqrt(norm2_clip), 1e-7f);

    device float* dst = out_desc + gid * 128;
    if (p.root_sift) {
        float l1 = 0.0f;
        for (int i = 0; i < 128; ++i) {
            float v = clamp(hist[i] * inv_norm, 0.0f, 255.0f);
            hist[i] = v;
            l1 += v;
        }
        float inv_l1 = 1.0f / max(l1, 1e-7f);
        for (int i = 0; i < 128; ++i) {
            dst[i] = sqrt(hist[i] * inv_l1);
        }
    } else {
        for (int i = 0; i < 128; ++i) {
            dst[i] = clamp(hist[i] * inv_norm, 0.0f, 255.0f);
        }
    }
}
)METAL";

struct ImageSizeHost { uint32_t width, height; };
struct BlurParamsHost { uint32_t width, height; int32_t radius; };
struct ExtremaParamsHost {
    uint32_t width, height, octave, layer, n_intervals;
    float prelim_thresh, contrast_thresh, edge_thresh, sigma;
    uint32_t max_keypoints;
};
struct RawKeypointHost {
    uint32_t octave, layer;
    float x, y, sigma_oct, response;
};
struct OrientedKeypointHost {
    float x_img, y_img, size_img, angle_deg;
    uint32_t octave, layer;
    float x_oct, y_oct, sigma_oct, response;
};
struct OrientParamsHost {
    uint32_t width, height, octave, layer, n_raw;
    float scale_factor;
    uint32_t orig_width, orig_height, max_oriented;
};
struct DescrParamsHost {
    uint32_t width, height, octave, layer, n_oriented, root_sift;
};

struct SiftMetalContext {
    id<MTLDevice> device = nil;
    id<MTLCommandQueue> queue = nil;
    id<MTLComputePipelineState> pso_u8_to_f32 = nil;
    id<MTLComputePipelineState> pso_upsample_2x = nil;
    id<MTLComputePipelineState> pso_downsample_2x = nil;
    id<MTLComputePipelineState> pso_blur_h = nil;
    id<MTLComputePipelineState> pso_blur_v = nil;
    id<MTLComputePipelineState> pso_dog = nil;
    id<MTLComputePipelineState> pso_extrema = nil;
    id<MTLComputePipelineState> pso_orient = nil;
    id<MTLComputePipelineState> pso_descr = nil;
    bool initialized = false;
    bool ok = false;
    std::mutex mu;

    bool ensure_init() {
        std::lock_guard<std::mutex> lock(mu);
        if (initialized) return ok;
        initialized = true;
        @autoreleasepool {
            device = MTLCreateSystemDefaultDevice();
            if (!device) return false;
            queue = [device newCommandQueue];
            if (!queue) return false;

            NSError* err = nil;
            NSString* src = [NSString stringWithUTF8String:kSiftMetalShaders];
            id<MTLLibrary> lib = [device newLibraryWithSource:src options:nil error:&err];
            if (!lib) {
                if (err) {
                    fprintf(stderr, "[sift_metal] Shader compile error: %s\n",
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
                    fprintf(stderr, "[sift_metal] PSO error (%s): %s\n", name,
                            [[perr localizedDescription] UTF8String]);
                }
                return pso;
            };

            pso_u8_to_f32    = make_pso("u8_to_f32");
            pso_upsample_2x  = make_pso("upsample_2x");
            pso_downsample_2x = make_pso("downsample_2x");
            pso_blur_h       = make_pso("blur_h");
            pso_blur_v       = make_pso("blur_v");
            pso_dog          = make_pso("compute_dog");
            pso_extrema      = make_pso("detect_extrema");
            pso_orient       = make_pso("assign_orientations");
            pso_descr        = make_pso("compute_descriptors");

            ok = (pso_u8_to_f32 && pso_upsample_2x && pso_downsample_2x &&
                  pso_blur_h && pso_blur_v && pso_dog &&
                  pso_extrema && pso_orient && pso_descr);
        }
        return ok;
    }
};

SiftMetalContext& get_sift_ctx() {
    static SiftMetalContext ctx;
    return ctx;
}

std::vector<float> make_gaussian_half_kernel(float sigma, int& radius) {
    radius = std::max(1, static_cast<int>(std::ceil(3.0f * sigma)));
    std::vector<float> w(radius + 1);
    float sum = 1.0f;
    w[0] = 1.0f;
    float inv2s2 = -0.5f / (sigma * sigma);
    for (int k = 1; k <= radius; ++k) {
        w[k] = std::exp(static_cast<float>(k * k) * inv2s2);
        sum += 2.0f * w[k];
    }
    for (int k = 0; k <= radius; ++k) w[k] /= sum;
    return w;
}

void encode_blur(
    id<MTLCommandBuffer> cmd,
    SiftMetalContext& ctx,
    id<MTLBuffer> src,
    id<MTLBuffer> tmp,
    id<MTLBuffer> dst,
    uint32_t w,
    uint32_t h,
    float sigma)
{
    int radius = 1;
    std::vector<float> kernel = make_gaussian_half_kernel(sigma, radius);
    id<MTLBuffer> buf_w = [ctx.device newBufferWithBytes:kernel.data()
                                                  length:kernel.size() * sizeof(float)
                                                 options:MTLResourceStorageModeShared];
    BlurParamsHost bp{w, h, radius};
    MTLSize grid = MTLSizeMake(w, h, 1);
    MTLSize tg   = MTLSizeMake(16, 16, 1);

    id<MTLComputeCommandEncoder> enc = [cmd computeCommandEncoder];
    [enc setComputePipelineState:ctx.pso_blur_h];
    [enc setBuffer:src offset:0 atIndex:0];
    [enc setBuffer:tmp offset:0 atIndex:1];
    [enc setBuffer:buf_w offset:0 atIndex:2];
    [enc setBytes:&bp length:sizeof(bp) atIndex:3];
    [enc dispatchThreads:grid threadsPerThreadgroup:tg];

    [enc setComputePipelineState:ctx.pso_blur_v];
    [enc setBuffer:tmp offset:0 atIndex:0];
    [enc setBuffer:dst offset:0 atIndex:1];
    [enc setBuffer:buf_w offset:0 atIndex:2];
    [enc setBytes:&bp length:sizeof(bp) atIndex:3];
    [enc dispatchThreads:grid threadsPerThreadgroup:tg];
    [enc endEncoding];
}

} // namespace

extern "C" {

// Extract SIFT keypoints & 128-D descriptors on Apple Metal GPU.
// Handles OpenSfM's adaptive peak threshold reduction WITHOUT rebuilding the pyramid!
// Returns number of extracted keypoints (>= 0) or -1 on error.
int odx_metal_sift_extract(
    const uint8_t* gray,
    int width,
    int height,
    float peak_threshold,
    float edge_threshold,
    int octave_layers,
    float sigma,
    int min_features,
    int max_features,
    int root_sift,
    float* out_points, // max_out * 4 floats: (x, y, size, angle_deg)
    float* out_desc,   // max_out * 128 floats
    int max_out)
{
    if (!gray || width < 16 || height < 16 || !out_points || !out_desc || max_out <= 0) {
        return -1;
    }
    auto& ctx = get_sift_ctx();
    if (!ctx.ensure_init()) return -1;

    const int S = std::max(1, std::min(octave_layers, 6));
    const float base_sigma = (sigma > 0.3f) ? sigma : 1.6f;
    const float edge_thr = (edge_threshold > 1.0f) ? edge_threshold : 10.0f;
    const bool upsample_first = (std::max(width, height) <= 4500);

    std::lock_guard<std::mutex> lock(ctx.mu);
    @autoreleasepool {
        // Compute octave dimensions
        uint32_t w0 = upsample_first ? static_cast<uint32_t>(width * 2) : static_cast<uint32_t>(width);
        uint32_t h0 = upsample_first ? static_cast<uint32_t>(height * 2) : static_cast<uint32_t>(height);
        int n_octaves = static_cast<int>(std::floor(std::log2(static_cast<double>(std::min(w0, h0))))) - 3;
        n_octaves = std::max(1, std::min(n_octaves, 7));

        const int n_gauss = S + 3;
        const int n_dog   = S + 2;

        // Precompute incremental Gaussian sigmas (exact OpenCV SIFT formula)
        std::vector<float> sig_inc(n_gauss, 0.0f);
        double k = std::pow(2.0, 1.0 / S);
        for (int i = 1; i < n_gauss; ++i) {
            double sig_prev = std::pow(k, i - 1) * base_sigma;
            double sig_total = sig_prev * k;
            sig_inc[i] = static_cast<float>(std::sqrt(sig_total * sig_total - sig_prev * sig_prev));
        }

        // Upload uint8 input
        id<MTLBuffer> buf_u8 = [ctx.device newBufferWithBytes:gray
                                                       length:static_cast<size_t>(width) * height
                                                      options:MTLResourceStorageModeShared];
        id<MTLBuffer> buf_orig_f32 = [ctx.device newBufferWithLength:static_cast<size_t>(width) * height * sizeof(float)
                                                             options:MTLResourceStorageModePrivate];
        if (!buf_u8 || !buf_orig_f32) return -1;

        // Allocate Gaussian & DoG pyramids per octave
        std::vector<uint32_t> oct_w(n_octaves), oct_h(n_octaves);
        std::vector<std::vector<id<MTLBuffer>>> gauss(n_octaves);
        std::vector<std::vector<id<MTLBuffer>>> dog(n_octaves);

        uint32_t cw = w0, ch = h0;
        for (int o = 0; o < n_octaves; ++o) {
            oct_w[o] = cw;
            oct_h[o] = ch;
            size_t nbytes = static_cast<size_t>(cw) * ch * sizeof(float);
            gauss[o].resize(n_gauss);
            dog[o].resize(n_dog);
            for (int i = 0; i < n_gauss; ++i) {
                gauss[o][i] = [ctx.device newBufferWithLength:nbytes options:MTLResourceStorageModePrivate];
                if (!gauss[o][i]) return -1;
            }
            for (int i = 0; i < n_dog; ++i) {
                dog[o][i] = [ctx.device newBufferWithLength:nbytes options:MTLResourceStorageModePrivate];
                if (!dog[o][i]) return -1;
            }
            cw /= 2;
            ch /= 2;
        }
        id<MTLBuffer> buf_tmp = [ctx.device newBufferWithLength:static_cast<size_t>(w0) * h0 * sizeof(float)
                                                        options:MTLResourceStorageModePrivate];
        if (!buf_tmp) return -1;

        // Build entire Gaussian + DoG pyramid in ONE Metal command buffer!
        id<MTLCommandBuffer> cmd_pyr = [ctx.queue commandBuffer];
        {
            ImageSizeHost origP{static_cast<uint32_t>(width), static_cast<uint32_t>(height)};
            id<MTLComputeCommandEncoder> enc = [cmd_pyr computeCommandEncoder];
            [enc setComputePipelineState:ctx.pso_u8_to_f32];
            [enc setBuffer:buf_u8 offset:0 atIndex:0];
            [enc setBuffer:buf_orig_f32 offset:0 atIndex:1];
            [enc setBytes:&origP length:sizeof(origP) atIndex:2];
            [enc dispatchThreads:MTLSizeMake(width, height, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
            [enc endEncoding];

            // Octave 0 base image
            float assumed_blur = upsample_first ? 1.0f : 0.5f;
            float init_sigma = std::sqrt(std::max(base_sigma * base_sigma - assumed_blur * assumed_blur, 0.01f));
            if (upsample_first) {
                id<MTLBuffer> buf_up = [ctx.device newBufferWithLength:static_cast<size_t>(w0) * h0 * sizeof(float)
                                                               options:MTLResourceStorageModePrivate];
                ImageSizeHost dstP{w0, h0};
                id<MTLComputeCommandEncoder> enc2 = [cmd_pyr computeCommandEncoder];
                [enc2 setComputePipelineState:ctx.pso_upsample_2x];
                [enc2 setBuffer:buf_orig_f32 offset:0 atIndex:0];
                [enc2 setBuffer:buf_up offset:0 atIndex:1];
                [enc2 setBytes:&origP length:sizeof(origP) atIndex:2];
                [enc2 setBytes:&dstP length:sizeof(dstP) atIndex:3];
                [enc2 dispatchThreads:MTLSizeMake(w0, h0, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                [enc2 endEncoding];
                encode_blur(cmd_pyr, ctx, buf_up, buf_tmp, gauss[0][0], w0, h0, init_sigma);
            } else {
                encode_blur(cmd_pyr, ctx, buf_orig_f32, buf_tmp, gauss[0][0], w0, h0, init_sigma);
            }

            for (int o = 0; o < n_octaves; ++o) {
                uint32_t ow = oct_w[o], oh = oct_h[o];
                if (o > 0) {
                    ImageSizeHost srcP{oct_w[o - 1], oct_h[o - 1]};
                    ImageSizeHost dstP{ow, oh};
                    id<MTLComputeCommandEncoder> enc_ds = [cmd_pyr computeCommandEncoder];
                    [enc_ds setComputePipelineState:ctx.pso_downsample_2x];
                    [enc_ds setBuffer:gauss[o - 1][S] offset:0 atIndex:0];
                    [enc_ds setBuffer:gauss[o][0] offset:0 atIndex:1];
                    [enc_ds setBytes:&srcP length:sizeof(srcP) atIndex:2];
                    [enc_ds setBytes:&dstP length:sizeof(dstP) atIndex:3];
                    [enc_ds dispatchThreads:MTLSizeMake(ow, oh, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                    [enc_ds endEncoding];
                }
                for (int i = 1; i < n_gauss; ++i) {
                    encode_blur(cmd_pyr, ctx, gauss[o][i - 1], buf_tmp, gauss[o][i], ow, oh, sig_inc[i]);
                }
                ImageSizeHost szP{ow, oh};
                id<MTLComputeCommandEncoder> enc_dog = [cmd_pyr computeCommandEncoder];
                [enc_dog setComputePipelineState:ctx.pso_dog];
                for (int i = 0; i < n_dog; ++i) {
                    [enc_dog setBuffer:gauss[o][i]     offset:0 atIndex:0];
                    [enc_dog setBuffer:gauss[o][i + 1] offset:0 atIndex:1];
                    [enc_dog setBuffer:dog[o][i]       offset:0 atIndex:2];
                    [enc_dog setBytes:&szP length:sizeof(szP) atIndex:3];
                    [enc_dog dispatchThreads:MTLSizeMake(ow, oh, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                }
                [enc_dog endEncoding];
            }
        }
        [cmd_pyr commit];
        [cmd_pyr waitUntilCompleted];
        if ([cmd_pyr status] != MTLCommandBufferStatusCompleted) return -1;

        // Detect extrema on resident DoG pyramid with adaptive threshold reduction (zero pyramid rebuild!)
        const uint32_t max_raw = static_cast<uint32_t>(std::max(max_out * 2, 131072));
        id<MTLBuffer> buf_raw = [ctx.device newBufferWithLength:max_raw * sizeof(RawKeypointHost)
                                                        options:MTLResourceStorageModeShared];
        id<MTLBuffer> buf_raw_cnt = [ctx.device newBufferWithLength:sizeof(uint32_t)
                                                            options:MTLResourceStorageModeShared];
        if (!buf_raw || !buf_raw_cnt) return -1;

        float cur_peak = (peak_threshold > 0.0f) ? peak_threshold : 0.04f;
        uint32_t n_raw = 0;

        while (true) {
            *static_cast<uint32_t*>([buf_raw_cnt contents]) = 0u;
            float contrast_thr = cur_peak / static_cast<float>(S);
            float prelim_thr = 0.5f * contrast_thr;

            id<MTLCommandBuffer> cmd_ext = [ctx.queue commandBuffer];
            id<MTLComputeCommandEncoder> enc = [cmd_ext computeCommandEncoder];
            [enc setComputePipelineState:ctx.pso_extrema];
            for (int o = 0; o < n_octaves; ++o) {
                uint32_t ow = oct_w[o], oh = oct_h[o];
                for (int s = 1; s <= S; ++s) {
                    ExtremaParamsHost ep{
                        ow, oh,
                        static_cast<uint32_t>(o),
                        static_cast<uint32_t>(s),
                        static_cast<uint32_t>(S),
                        prelim_thr, contrast_thr, edge_thr, base_sigma, max_raw
                    };
                    [enc setBuffer:dog[o][s - 1] offset:0 atIndex:0];
                    [enc setBuffer:dog[o][s]     offset:0 atIndex:1];
                    [enc setBuffer:dog[o][s + 1] offset:0 atIndex:2];
                    [enc setBuffer:buf_raw       offset:0 atIndex:3];
                    [enc setBuffer:buf_raw_cnt   offset:0 atIndex:4];
                    [enc setBytes:&ep length:sizeof(ep) atIndex:5];
                    [enc dispatchThreads:MTLSizeMake(ow, oh, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                }
            }
            [enc endEncoding];
            [cmd_ext commit];
            [cmd_ext waitUntilCompleted];
            if ([cmd_ext status] != MTLCommandBufferStatusCompleted) return -1;

            n_raw = std::min(*static_cast<uint32_t*>([buf_raw_cnt contents]), max_raw);
            if (static_cast<int>(n_raw) < min_features && cur_peak > 0.0005f) {
                cur_peak = (cur_peak * 2.0f) / 3.0f;
            } else {
                break;
            }
        }

        if (n_raw == 0) return 0;

        // Assign orientations on GPU
        const uint32_t max_ori = static_cast<uint32_t>(std::max(max_out * 2, 196608));
        id<MTLBuffer> buf_ori = [ctx.device newBufferWithLength:max_ori * sizeof(OrientedKeypointHost)
                                                        options:MTLResourceStorageModeShared];
        id<MTLBuffer> buf_ori_cnt = [ctx.device newBufferWithLength:sizeof(uint32_t)
                                                            options:MTLResourceStorageModeShared];
        if (!buf_ori || !buf_ori_cnt) return -1;
        *static_cast<uint32_t*>([buf_ori_cnt contents]) = 0u;

        id<MTLCommandBuffer> cmd_ori = [ctx.queue commandBuffer];
        {
            id<MTLComputeCommandEncoder> enc = [cmd_ori computeCommandEncoder];
            [enc setComputePipelineState:ctx.pso_orient];
            NSUInteger tg = std::min<NSUInteger>(256, ctx.pso_orient.maxTotalThreadsPerThreadgroup);
            for (int o = 0; o < n_octaves; ++o) {
                float scale_factor = upsample_first ? (0.5f * static_cast<float>(1 << o))
                                                    : static_cast<float>(1 << o);
                for (int s = 1; s <= S; ++s) {
                    OrientParamsHost op{
                        oct_w[o], oct_h[o],
                        static_cast<uint32_t>(o),
                        static_cast<uint32_t>(s),
                        n_raw,
                        scale_factor,
                        static_cast<uint32_t>(width),
                        static_cast<uint32_t>(height),
                        max_ori
                    };
                    [enc setBuffer:gauss[o][s] offset:0 atIndex:0];
                    [enc setBuffer:buf_raw     offset:0 atIndex:1];
                    [enc setBuffer:buf_ori     offset:0 atIndex:2];
                    [enc setBuffer:buf_ori_cnt offset:0 atIndex:3];
                    [enc setBytes:&op length:sizeof(op) atIndex:4];
                    [enc dispatchThreads:MTLSizeMake(n_raw, 1, 1) threadsPerThreadgroup:MTLSizeMake(tg, 1, 1)];
                }
            }
            [enc endEncoding];
        }
        [cmd_ori commit];
        [cmd_ori waitUntilCompleted];
        if ([cmd_ori status] != MTLCommandBufferStatusCompleted) return -1;

        uint32_t n_ori = std::min(*static_cast<uint32_t*>([buf_ori_cnt contents]), max_ori);
        if (n_ori == 0) return 0;

        // Optional top-K cap (if max_features > 0 or n_ori > max_out) before computing descriptors!
        int cap = max_out;
        if (max_features > 0 && max_features < cap) cap = max_features;
        OrientedKeypointHost* ori_ptr = static_cast<OrientedKeypointHost*>([buf_ori contents]);
        if (static_cast<int>(n_ori) > cap) {
            std::nth_element(
                ori_ptr, ori_ptr + cap, ori_ptr + n_ori,
                [](const OrientedKeypointHost& a, const OrientedKeypointHost& b) {
                    return a.response > b.response;
                });
            n_ori = static_cast<uint32_t>(cap);
        }

        // Compute 128-D descriptors on GPU
        id<MTLBuffer> buf_desc = [ctx.device newBufferWithLength:static_cast<size_t>(n_ori) * 128 * sizeof(float)
                                                         options:MTLResourceStorageModeShared];
        if (!buf_desc) return -1;

        id<MTLCommandBuffer> cmd_desc = [ctx.queue commandBuffer];
        {
            id<MTLComputeCommandEncoder> enc = [cmd_desc computeCommandEncoder];
            [enc setComputePipelineState:ctx.pso_descr];
            NSUInteger tg = std::min<NSUInteger>(128, ctx.pso_descr.maxTotalThreadsPerThreadgroup);
            for (int o = 0; o < n_octaves; ++o) {
                for (int s = 1; s <= S; ++s) {
                    DescrParamsHost dp{
                        oct_w[o], oct_h[o],
                        static_cast<uint32_t>(o),
                        static_cast<uint32_t>(s),
                        n_ori,
                        root_sift ? 1u : 0u
                    };
                    [enc setBuffer:gauss[o][s] offset:0 atIndex:0];
                    [enc setBuffer:buf_ori     offset:0 atIndex:1];
                    [enc setBuffer:buf_desc    offset:0 atIndex:2];
                    [enc setBytes:&dp length:sizeof(dp) atIndex:3];
                    [enc dispatchThreads:MTLSizeMake(n_ori, 1, 1) threadsPerThreadgroup:MTLSizeMake(tg, 1, 1)];
                }
            }
            [enc endEncoding];
        }
        [cmd_desc commit];
        [cmd_desc waitUntilCompleted];
        if ([cmd_desc status] != MTLCommandBufferStatusCompleted) return -1;

        // Copy results to caller buffers
        for (uint32_t i = 0; i < n_ori; ++i) {
            out_points[i * 4 + 0] = ori_ptr[i].x_img;
            out_points[i * 4 + 1] = ori_ptr[i].y_img;
            out_points[i * 4 + 2] = ori_ptr[i].size_img;
            out_points[i * 4 + 3] = ori_ptr[i].angle_deg;
        }
        std::memcpy(out_desc, [buf_desc contents], static_cast<size_t>(n_ori) * 128 * sizeof(float));
        return static_cast<int>(n_ori);
    }
}

} // extern "C"
