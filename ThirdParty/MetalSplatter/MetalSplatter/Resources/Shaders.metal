#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

constant const int kMaxViewCount = 2;
constant static const float kBoundsRadius = 2;
constant static const float kBoundsRadiusSquared = kBoundsRadius*kBoundsRadius;

constant const float kSHC0 = 0.28209479177387814;
constant const float kSHC1 = 0.4886025119029199;
constant const float kSHC2[] = {
     1.0925484305920792,
    -1.0925484305920792,
     0.31539156525252005,
    -1.0925484305920792,
     0.5462742152960396,
};
constant const float kSHC3[] = {
    -0.5900435899266435,
     2.890611442640554,
    -0.4570457994644658,
     0.3731763325901154,
    -0.4570457994644658,
     1.445305721320277,
    -0.5900435899266435,
};

enum BufferIndex: int32_t
{
    BufferIndexUniforms = 0,
    BufferIndexSplat    = 1,
    BufferIndexOrder    = 2,
    BufferIndexSphericalHarmonic = 3,
    BufferIndexRenderSettings = 4,
};

enum RenderMode: uint
{
    RenderModeSplat      = 0,
    RenderModeAlbedo     = 1,
    RenderModeEllipsoids = 2,
    RenderModeDepth      = 3,
    RenderModePoints     = 4,
};

// The Gaussian quad spans 2 * sqrt(2) sigma along each axis; this brings it to 1 sigma.
constant const float kEllipsoidQuadScale = 0.35355339059327373;
// Rim over the outer 15% of the 1-sigma radius.
constant const float kEllipsoidRimStartSquared = 0.85 * 0.85;
constant const float kEllipsoidRimShade = 0.45;

// Near to far, bright to dark, with luminance falling monotonically between stops.
constant const float3 kDepthRamp[] = {
    float3(1.00, 0.97, 0.88),
    float3(0.99, 0.70, 0.33),
    float3(0.85, 0.30, 0.33),
    float3(0.42, 0.12, 0.45),
    float3(0.07, 0.05, 0.16),
};

typedef struct
{
    matrix_float4x4 projectionMatrix;
    matrix_float4x4 viewMatrix;
    packed_float3 cameraWorldPosition;
    uint sphericalHarmonicDegree;
    uint2 screenSize;
    matrix_float4x4 inverseViewProjectionMatrix;
} Uniforms;

typedef struct
{
    float3x3 cropRotation;   // world to box
    float3 cropCenter;
    float3 cropHalfExtents;
    float cropOutsideAlphaScale;
    float minimumOpacity;
    float maximumCovarianceTrace;
    float depthNear;
    float depthFar;
    float pointSize;
    uint renderMode;
    uint cropEnabled;
    uint cropShape;
    float cropEdgeSoftness;  // band width past the surface, in half extents
    float cropFootprintSigmas; // sigmas of a splat's spread judged toward the surface
    uint cropAnalyticClip;
} RenderSettings;

static_assert(sizeof(Uniforms) == 224 && __builtin_offsetof(Uniforms, inverseViewProjectionMatrix) == 160,
              "Uniforms must match SplatRenderer.Uniforms");
static_assert(sizeof(RenderSettings) == 128 && __builtin_offsetof(RenderSettings, cropAnalyticClip) == 124,
              "RenderSettings must match SplatRenderer.RenderSettings");

enum CropShape: uint
{
    CropShapeBox       = 0,
    CropShapeEllipsoid = 1,
    CropShapeCylinder  = 2,
};

// Matches ResolvedSplatFilter.minimumCropExtent.
constant const float kMinimumCropExtent = 1e-12;

typedef struct
{
    Uniforms uniforms[kMaxViewCount];
} UniformsArray;

typedef struct
{
    packed_float3 position;
    packed_half4 color;
    packed_float3 covA;
    packed_float3 covB;
} Splat;

typedef struct
{
    float4 position [[position]];
    float2 textureCoordinates;
    float4 color [[flat]];
    uint clipSplatIndex [[flat]];
    ushort ampId [[flat]];
    float2 ndcOffset;
    float centerW [[flat]];
    float2 centerClipDistances [[flat]];
} ColorInOut;

float3 evaluateSphericalHarmonics(float3 direction,
                                  device const packed_half3* coefficients,
                                  uint splatIndex) {
    device const packed_half3* payload = coefficients + splatIndex * 16;
    float3 result = kSHC0 * float3(payload[0]);
    device const packed_half3* sh = payload + 1;
    float x = direction.x;
    float y = direction.y;
    float z = direction.z;
    result -= kSHC1 * y * float3(sh[0]);
    result += kSHC1 * z * float3(sh[1]);
    result -= kSHC1 * x * float3(sh[2]);

    float xx = x * x;
    float yy = y * y;
    float zz = z * z;
    float xy = x * y;
    float yz = y * z;
    float xz = x * z;
    float xxPlusYy = xx + yy;
    float xxMinusYy = xx - yy;
    result += kSHC2[0] * xy * float3(sh[3]);
    result += kSHC2[1] * yz * float3(sh[4]);
    result += kSHC2[2] * (2.0 * zz - xxPlusYy) * float3(sh[5]);
    result += kSHC2[3] * xz * float3(sh[6]);
    result += kSHC2[4] * xxMinusYy * float3(sh[7]);

    float fourZZMinusXXYY = 4.0 * zz - xxPlusYy;
    result += kSHC3[0] * y * (3.0 * xx - yy) * float3(sh[8]);
    result += kSHC3[1] * xy * z * float3(sh[9]);
    result += kSHC3[2] * y * fourZZMinusXXYY * float3(sh[10]);
    result += kSHC3[3] * z * (2.0 * zz - 3.0 * xxPlusYy) * float3(sh[11]);
    result += kSHC3[4] * x * fourZZMinusXXYY * float3(sh[12]);
    result += kSHC3[5] * z * xxMinusYy * float3(sh[13]);
    result += kSHC3[6] * x * (xx - 3.0 * yy) * float3(sh[14]);
    return max(result + 0.5, 0.0);
}

float3 calcCovariance2D(float3 viewPos,
                        packed_float3 cov3Da,
                        packed_float3 cov3Db,
                        float4x4 viewMatrix,
                        float4x4 projectionMatrix,
                        uint2 screenSize) {
    float invViewPosZ = 1 / viewPos.z;
    float invViewPosZSquared = invViewPosZ * invViewPosZ;

    float tanHalfFovX = 1 / projectionMatrix[0][0];
    float tanHalfFovY = 1 / projectionMatrix[1][1];
    float limX = 1.3 * tanHalfFovX;
    float limY = 1.3 * tanHalfFovY;
    viewPos.x = clamp(viewPos.x * invViewPosZ, -limX, limX) * viewPos.z;
    viewPos.y = clamp(viewPos.y * invViewPosZ, -limY, limY) * viewPos.z;

    float focalX = screenSize.x * projectionMatrix[0][0] / 2;
    float focalY = screenSize.y * projectionMatrix[1][1] / 2;

    float3x3 J = float3x3(
        focalX * invViewPosZ, 0, 0,
        0, focalY * invViewPosZ, 0,
        -(focalX * viewPos.x) * invViewPosZSquared, -(focalY * viewPos.y) * invViewPosZSquared, 0
    );
    float3x3 W = float3x3(viewMatrix[0].xyz, viewMatrix[1].xyz, viewMatrix[2].xyz);
    float3x3 T = J * W;
    float3x3 Vrk = float3x3(
        cov3Da.x, cov3Da.y, cov3Da.z,
        cov3Da.y, cov3Db.x, cov3Db.y,
        cov3Da.z, cov3Db.y, cov3Db.z
    );
    float3x3 cov = T * Vrk * transpose(T);

    // Apply low-pass filter: every Gaussian should be at least
    // one pixel wide/high. Discard 3rd row and column.
    cov[0][0] += 0.3;
    cov[1][1] += 0.3;
    return float3(cov[0][0], cov[0][1], cov[1][1]);
}

// cov2D is a flattened 2d covariance matrix. Given
// covariance = | a b |
//              | c d |
// (where b == c because the Gaussian covariance matrix is symmetric),
// cov2D = ( a, b, d )
bool decomposeCovariance(float3 cov2D, thread float2 &v1, thread float2 &v2) {
    float a = cov2D.x;
    float b = cov2D.y;
    float d = cov2D.z;
    float lambda1;
    float lambda2;
    float2 eigenvector1;
    if (b == 0) {
        lambda1 = max(a, d);
        lambda2 = min(a, d);
        eigenvector1 = (a > d) ? float2(1, 0) : float2(0, 1);
    } else {
        float halfDifference = 0.5f * a - 0.5f * d;
        float scale = max(abs(halfDifference), abs(b));
        float2 scaled = float2(halfDifference, b) / scale;
        float q = length(scaled) + abs(scaled.x);
        float t = scaled.y / q;
        // Preserve the covariance itself; a radius floor must not reshape its axes.
        lambda1 = fma(b, t, max(a, d));
        lambda2 = fma(-b, t, min(a, d));
        eigenvector1 = normalize((a > d) ? float2(q, scaled.y) : float2(scaled.y, q));
    }
    if (!isfinite(lambda1) || !isfinite(lambda2) || lambda2 <= 0) return false;

    // Gaussian axes are orthogonal
    float2 eigenvector2 = float2(eigenvector1.y, -eigenvector1.x);

    v1 = eigenvector1 * (sqrt(lambda1) * 1.4142135623730951f);
    v2 = eigenvector2 * (sqrt(lambda2) * 1.4142135623730951f);
    return all(isfinite(v1)) && all(isfinite(v2));
}

float3 depthColor(float depth, constant RenderSettings &settings) {
    float x = saturate((depth - settings.depthNear) / (settings.depthFar - settings.depthNear)) * 4;
    uint stop = min(uint(x), 3u);
    return mix(kDepthRamp[stop], kDepthRamp[stop + 1], x - float(stop));
}

// 1 on the crop's surface, below 1 inside, scaled per axis by the half extents.
float shapeDistance(float3 q, uint shape) {
    switch (shape) {
        case CropShapeEllipsoid: return length(q);
        case CropShapeCylinder: return max(length(q.xz), q.y);
        default: return max(max(q.x, q.y), q.z);
    }
}

float cropDistance(float3 local, constant RenderSettings &settings) {
    return shapeDistance(abs(local) / max(settings.cropHalfExtents, float3(kMinimumCropExtent)), settings.cropShape);
}

// The variance of a splat along the unit model-space direction `d`.
float varianceAlong(float3 d, float3 covA, float3 covB) {
    float3 row = float3(covA.x * d.x + covA.y * d.y + covA.z * d.z,
                        covA.y * d.x + covB.x * d.y + covB.y * d.z,
                        covA.z * d.x + covB.y * d.y + covB.z * d.z);
    return max(dot(d, row), 0.0);
}

// cropDistance of the splat's far side: for each surface, the centre's distance plus
// the splat's reach along that surface's outward normal. Mirrored by
// ResolvedSplatFilter.cropFootprintDistance.
float cropFootprintDistance(float3 local, float3 covA, float3 covB, constant RenderSettings &settings) {
    if (settings.cropFootprintSigmas <= 0) {
        return cropDistance(local, settings);
    }
    float3 h = max(settings.cropHalfExtents, float3(kMinimumCropExtent));
    float3 q = abs(local) / h;
    float3x3 axes = transpose(settings.cropRotation);
    float k = settings.cropFootprintSigmas;
    switch (settings.cropShape) {
        case CropShapeEllipsoid: {
            float3 gradient = local / (h * h);
            float len = length(gradient);
            if (len <= kMinimumCropExtent) {
                return cropDistance(local, settings);
            }
            float radial = length(q);
            float reach = k * sqrt(varianceAlong(axes * (gradient / len), covA, covB));
            return radial + reach * len / max(radial, kMinimumCropExtent);
        }
        case CropShapeCylinder: {
            float2 flat = float2(local.x / (h.x * h.x), local.z / (h.z * h.z));
            float flatLength = length(flat);
            float radial = length(q.xz);
            float side;
            if (flatLength > kMinimumCropExtent && radial > kMinimumCropExtent) {
                float3 normal = float3(flat.x, 0, flat.y) / flatLength;
                side = radial + k * sqrt(varianceAlong(axes * normal, covA, covB)) * flatLength / radial;
            } else {
                side = radial + k * sqrt(varianceAlong(axes * float3(1, 0, 0), covA, covB)) / h.x;
            }
            return max(side, q.y + k * sqrt(varianceAlong(axes * float3(0, 1, 0), covA, covB)) / h.y);
        }
        default:
            return max(q.x + k * sqrt(varianceAlong(axes * float3(1, 0, 0), covA, covB)) / h.x,
                       max(q.y + k * sqrt(varianceAlong(axes * float3(0, 1, 0), covA, covB)) / h.y,
                           q.z + k * sqrt(varianceAlong(axes * float3(0, 0, 1), covA, covB)) / h.z));
    }
}

// 1 inside the crop, easing to the outside scale across the band past its surface.
float cropAlphaScale(float3 local, float3 covA, float3 covB, constant RenderSettings &settings) {
    if (settings.cropShape == CropShapeBox && settings.cropEdgeSoftness <= 0 && settings.cropFootprintSigmas <= 0) {
        return any(abs(local) > settings.cropHalfExtents) ? settings.cropOutsideAlphaScale : 1;
    }
    float distance = cropFootprintDistance(local, covA, covB, settings);
    if (distance <= 1) {
        return 1;
    }
    float t = settings.cropEdgeSoftness > 0 ? (distance - 1) / settings.cropEdgeSoftness : 1;
    if (t >= 1) {
        return settings.cropOutsideAlphaScale;
    }
    float fade = t * t * (3 - 2 * t);
    return 1 + (settings.cropOutsideAlphaScale - 1) * fade;
}

// A three-sigma ellipsoid fits inside this crop-aligned box. Each shape's
// distance increases monotonically with the absolute value of each coordinate.
float2 analyticBounds(float3 offset, float3 local, Splat splat, constant RenderSettings &settings) {
    float3 h = max(settings.cropHalfExtents, float3(kMinimumCropExtent));
    float3 q = abs(local) / h;
    float3x3 axes = transpose(settings.cropRotation);
    float3 a = splat.covA, b = splat.covB;
    float epsilon = 8 * FLT_EPSILON;
    float guardVariance = epsilon * max(0.0f, a.x + b.x + b.z);
    float3 p = 3 * sqrt(guardVariance + float3(varianceAlong(axes[0], a, b),
                                              varianceAlong(axes[1], a, b),
                                              varianceAlong(axes[2], a, b))) / h;
    float3 rotationError = abs(settings.cropRotation[0]) * abs(offset.x)
                         + abs(settings.cropRotation[1]) * abs(offset.y)
                         + abs(settings.cropRotation[2]) * abs(offset.z);
    p += epsilon * (q + p + 1 + rotationError / h);
    return float2(shapeDistance(max(q - p, 0.0f), settings.cropShape),
                  shapeDistance(q + p, settings.cropShape));
}

// At the centre's clip depth, every point of the billboard has a witness on
// its ray. Bound the entire projected rectangle, including the low-pass pixel
// footprint and perspective linearisation, before bypassing the fragment clip.
bool quadInsideCrop(float3 center, float clipW, float2 ndcExtent,
                    constant Uniforms &uniforms, constant RenderSettings &settings) {
    float4 u = uniforms.inverseViewProjectionMatrix[0] * (clipW * ndcExtent.x);
    float4 v = uniforms.inverseViewProjectionMatrix[1] * (clipW * ndcExtent.y);
    float dw = abs(u.w) + abs(v.w);
    float minW = 1 - dw - 8 * FLT_EPSILON * (1 + dw);
    if (minW <= 0 || all(uniforms.inverseViewProjectionMatrix[2] == 0)) return false;
    float3 reach = (abs(settings.cropRotation * (u.xyz - center * u.w))
                  + abs(settings.cropRotation * (v.xyz - center * v.w))) / minW;
    float3 offset = center - settings.cropCenter;
    float3 local = settings.cropRotation * offset;
    // Round outward when a narrow crop axis nearly cancels a long displacement.
    float3 inputs = abs(offset) + (abs(u.xyz) + abs(v.xyz) + abs(center) * dw) / minW;
    float error = 8 * FLT_EPSILON * (inputs.x + inputs.y + inputs.z);
    return cropDistance(abs(local) + reach + error, settings) < 1 - 8 * FLT_EPSILON;
}

// Mirrored on the CPU by SplatSelectionSource; keep the two in step.
bool passesFilters(Splat splat, constant RenderSettings &settings, thread float &alphaScale, thread float &upperDistance) {
    if (float(splat.color.a) < settings.minimumOpacity) {
        return false;
    }
    float trace = float(splat.covA.x) + float(splat.covB.x) + float(splat.covB.z);
    if (trace > settings.maximumCovarianceTrace) {
        return false;
    }
    if (settings.cropEnabled != 0) {
        float3 offset = float3(splat.position) - settings.cropCenter;
        float3 local = settings.cropRotation * offset;
        float scale;
        if (settings.cropAnalyticClip == 0) {
            scale = cropAlphaScale(local, float3(splat.covA), float3(splat.covB), settings);
        } else if (settings.renderMode == RenderModePoints) {
            scale = cropDistance(local, settings) <= 1 ? 1 : settings.cropOutsideAlphaScale;
        } else {
            float2 bounds = analyticBounds(offset, local, splat, settings);
            if (bounds.x < 1) {
                upperDistance = bounds.y;
                return true;
            }
            scale = settings.cropOutsideAlphaScale;
        }
        if (scale < 1) {
            if (scale <= 0) {
                return false;
            }
            alphaScale = scale;
        }
    }
    return true;
}

// Keep the low product/sum bits when a rotated disc has a nearly singular
// covariance or a ray grazes a curved surface. Ordinary FP32 rounds those
// residuals away before the pivot or discriminant is taken.
float2 clipSum(float2 a, float2 b) {
#pragma clang fp reassociate(off) contract(off)
    float sum = a.x + b.x;
    float v = sum - a.x;
    float error = ((a.x - (sum - v)) + (b.x - v)) + (a.y + b.y);
    float hi = sum + error;
    return float2(hi, error - (hi - sum));
}

float2 clipProduct(float2 a, float2 b) {
#pragma clang fp reassociate(off) contract(off)
    float product = a.x * b.x;
    float error = fma(a.x, b.x, -product) + (a.x * b.y + a.y * b.x);
    float hi = product + error;
    return float2(hi, error - (hi - product));
}

float2 clipDot(float3 a, float3 b) {
    return clipSum(clipSum(clipProduct(float2(a.x, 0.0f), float2(b.x, 0.0f)),
                           clipProduct(float2(a.y, 0.0f), float2(b.y, 0.0f))),
                   clipProduct(float2(a.z, 0.0f), float2(b.z, 0.0f)));
}

// The far-plane distance can be much smaller than one ulp of clip W. Form
// the plane W-Z first, then evaluate it at the centre before rounding.
float2 centerClipDistances(float3 center, constant Uniforms &uniforms) {
    float2 nearDistance = 0, farDistance = 0;
    for (int i = 0; i < 4; ++i) {
        float3 row = float3(uniforms.viewMatrix[0][i], uniforms.viewMatrix[1][i], uniforms.viewMatrix[2][i]);
        float2 view = clipSum(clipDot(row, center), float2(uniforms.viewMatrix[3][i], 0));
        float2 z = float2(uniforms.projectionMatrix[i].z, 0);
        float2 wMinusZ = clipSum(float2(uniforms.projectionMatrix[i].w, 0), -z);
        nearDistance = clipSum(nearDistance, clipProduct(z, view));
        farDistance = clipSum(farDistance, clipProduct(wMinusZ, view));
    }
    return float2(nearDistance.x, farDistance.x);
}

// An upper bound on the screenHalfExtent the covariance path in splatVertexShader can
// produce, whatever the covariance holds. A splat whose centre is farther off screen than
// this fails that path's bounds test anyway, so culling it first changes no pixel.
//   decomposeCovariance: each component of |axis1| + |axis2| <= sqrt(2 * (lambda1 + lambda2))
//     (orthonormal eigenvectors), and lambda1 + lambda2 = a + d <= |a| + |d|.
//   calcCovariance2D: a = t0 V t0^T + 0.3 and d = t1 V t1^T + 0.3 for rows t of J W, and
//     |t V t^T| <= |t|^2 max row sum of |V|; |row_i(J) W| <= |row_i(J)| |W|_F.
//   |row_0(J)|^2 = (fx / z)^2 (1 + (x / z)^2) with |x / z| <= 1.3 / P00 after its clamp, so
//     fx^2 (1 + (x / z)^2) <= (w / 2)^2 (P00^2 + 1.69); likewise for y.
// The 1.25 covers rounding in both paths. A NaN or infinite bound never culls.
float2 maximumScreenHalfExtent(float3 viewPos,
                               Splat splat,
                               float4x4 viewMatrix,
                               float4x4 projectionMatrix,
                               uint2 screenSize) {
    float3 a = float3(splat.covA);
    float3 b = float3(splat.covB);
    float spread = max(abs(a.x) + abs(a.y) + abs(a.z),
                       max(abs(a.y) + abs(b.x) + abs(b.y),
                           abs(a.z) + abs(b.y) + abs(b.z)));
    float3 w0 = viewMatrix[0].xyz;
    float3 w1 = viewMatrix[1].xyz;
    float3 w2 = viewMatrix[2].xyz;
    float rotation = dot(w0, w0) + dot(w1, w1) + dot(w2, w2);
    float2 screen = float2(screenSize);
    float2 scale = float2(projectionMatrix[0][0], projectionMatrix[1][1]);
    float2 jacobian = 0.25 * screen * screen * (scale * scale + 1.69);
    float variance = spread * rotation * (jacobian.x + jacobian.y) / (viewPos.z * viewPos.z) + 0.6;
    return 1.25 * 2 * kBoundsRadius * 1.4142135623730951f * sqrt(variance) / screen;
}

vertex ColorInOut splatVertexShader(uint vertexID [[vertex_id]],
                                    uint instanceID [[instance_id]],
                                    ushort amp_id [[amplification_id]],
                                    device const Splat* splatArray [[ buffer(BufferIndexSplat) ]],
                                    device const metal::uint32_t* orderArray [[ buffer(BufferIndexOrder) ]],
                                    device const packed_half3* sphericalHarmonicCoefficients [[ buffer(BufferIndexSphericalHarmonic) ]],
                                    constant UniformsArray & uniformsArray [[ buffer(BufferIndexUniforms) ]],
                                    constant RenderSettings & settings [[ buffer(BufferIndexRenderSettings) ]]) {
    ColorInOut out = {};
    out.clipSplatIndex = ~0u;
    out.ampId = min(amp_id, ushort(kMaxViewCount - 1));
    constant Uniforms &uniforms = uniformsArray.uniforms[out.ampId];

    uint splatIndex = orderArray[instanceID];
    Splat splat = splatArray[splatIndex];

    float alphaScale = 1;
    float upperDistance = -1;
    if (!passesFilters(splat, settings, alphaScale, upperDistance)) {
        out.position = float4(0, 0, 2, 1);
        return out;
    }

    float4 viewPosition4 = uniforms.viewMatrix * float4(splat.position, 1);
    float3 viewPosition3 = viewPosition4.xyz;

    if (uniforms.screenSize.x == 0 || uniforms.screenSize.y == 0) {
        out.position = float4(0, 0, 2, 1);
        return out;
    }

    float4 projectedCenter = uniforms.projectionMatrix * viewPosition4;

    // Billboards write depth zero, so enforce Metal's depth interval here.
    if (projectedCenter.w <= 0 || projectedCenter.z < 0 || projectedCenter.z > projectedCenter.w) {
        out.position = float4(0, 0, 2, 1);
        return out;
    }

    float2 textureCoordinates;
    switch (vertexID % 4) {
        case 0: textureCoordinates = float2(0, 0); break;
        case 1: textureCoordinates = float2(0, 1); break;
        case 2: textureCoordinates = float2(1, 0); break;
        case 3: textureCoordinates = float2(1, 1); break;
    }
    float2 vertexRelativePosition = float2((textureCoordinates.x - 0.5) * 2, (textureCoordinates.y - 0.5) * 2);
    float2 screenCenter = projectedCenter.xy / projectedCenter.w;
    float2 screenSizeFloat = float2(uniforms.screenSize.x, uniforms.screenSize.y);
    float2 screenDelta;
    float2 screenHalfExtent;
    if (settings.renderMode == RenderModePoints) {
        screenDelta = vertexRelativePosition * settings.pointSize / screenSizeFloat;
        screenHalfExtent = settings.pointSize / screenSizeFloat;
    } else {
        if (!isfinite(viewPosition3.z) || abs(viewPosition3.z) <= 1e-6f ||
            !isfinite(uniforms.projectionMatrix[0][0]) || uniforms.projectionMatrix[0][0] == 0.0f ||
            !isfinite(uniforms.projectionMatrix[1][1]) || uniforms.projectionMatrix[1][1] == 0.0f) {
            out.position = float4(0, 0, 2, 1);
            return out;
        }
        // the bound is never negative, so only a centre off screen can be culled; skip it for the rest
        if (any(abs(screenCenter) > 1)) {
            if (any(abs(screenCenter) - maximumScreenHalfExtent(viewPosition3, splat, uniforms.viewMatrix,
                                                                uniforms.projectionMatrix, uniforms.screenSize) > 1)) {
                out.position = float4(0, 0, 2, 1);
                return out;
            }
        }
        float3 cov2D = calcCovariance2D(viewPosition3, splat.covA, splat.covB,
                                        uniforms.viewMatrix, uniforms.projectionMatrix, uniforms.screenSize);

        float2 axis1;
        float2 axis2;
        if (!decomposeCovariance(cov2D, axis1, axis2)) {
            out.position = float4(0, 0, 2, 1);
            return out;
        }

        screenHalfExtent = (abs(axis1) + abs(axis2)) * 2 * kBoundsRadius / screenSizeFloat;
        screenDelta =
            (vertexRelativePosition.x * axis1 +
             vertexRelativePosition.y * axis2)
            * 2
            * kBoundsRadius
            / screenSizeFloat;
        if (settings.renderMode == RenderModeEllipsoids) {
            screenHalfExtent *= kEllipsoidQuadScale;
            screenDelta *= kEllipsoidQuadScale;
        }
    }
    if (any(screenCenter + screenHalfExtent < -1) || any(screenCenter - screenHalfExtent > 1)) {
        out.position = float4(0, 0, 2, 1);
        return out;
    }
    if (upperDistance >= 0 &&
        (upperDistance > 1 || !quadInsideCrop(splat.position, projectedCenter.w, screenHalfExtent, uniforms, settings))) {
        out.clipSplatIndex = splatIndex;
        out.centerW = projectedCenter.w;
        out.centerClipDistances = centerClipDistances(splat.position, uniforms);
        out.ndcOffset = screenDelta;
    }
    float2 screenVertex = screenCenter + screenDelta;

    out.position = float4(screenVertex.x, screenVertex.y, 0, 1);
    out.textureCoordinates = textureCoordinates;
    switch (settings.renderMode) {
        case RenderModeSplat:
            if (uniforms.sphericalHarmonicDegree < 3) {
                out.color = float4(splat.color);
            } else {
                float3 cameraToSplat = float3(splat.position) - float3(uniforms.cameraWorldPosition);
                float directionLengthSquared = dot(cameraToSplat, cameraToSplat);
                float3 direction = isfinite(directionLengthSquared) && directionLengthSquared > 1e-12
                    ? cameraToSplat * rsqrt(directionLengthSquared)
                    : float3(0, 0, 1);
                float3 srgb = evaluateSphericalHarmonics(
                    direction,
                    sphericalHarmonicCoefficients,
                    splatIndex
                );
                out.color = float4(srgb, splat.color.a);
            }
            break;
        case RenderModeAlbedo:
            out.color = float4(splat.color);
            break;
        case RenderModeDepth:
            out.color = float4(depthColor(-viewPosition3.z, settings), splat.color.a);
            break;
        default:
            out.color = float4(float3(splat.color.rgb), 1);
            break;
    }
    out.color.a *= alphaScale;
    return out;
}

float2 clipDivide(float2 a, float2 b) {
    float q = a.x / b.x;
    float2 residual = clipSum(a, -clipProduct(float2(q, 0), b));
    return clipSum(float2(q, 0), float2(residual.x / b.x, 0));
}

struct GaussianLower {
    float2 yx, zx, zy;
};

// Sigma = scale * L D L^T. No matrix inverse is formed. Keep the ridge as
// a separate low part so adding 1e-8 of the trace works even on rank-one data.
bool gaussianFactor(float3 a, float3 b, float ridge, thread GaussianLower &lower, thread float3 &pivots) {
    float2 xx = clipSum(float2(a.x, 0), float2(ridge, 0));
    float2 yy = clipSum(float2(b.x, 0), float2(ridge, 0));
    float2 zz = clipSum(float2(b.z, 0), float2(ridge, 0));
    if (xx.x <= 0) return false;
    float2 l10 = clipDivide(float2(a.y, 0), xx);
    float2 l20 = clipDivide(float2(a.z, 0), xx);
    float2 d1 = clipSum(yy, -clipProduct(float2(a.y, 0), l10));
    if (d1.x <= 0) return false;
    float2 yz = clipSum(float2(b.y, 0), -clipProduct(float2(a.y, 0), l20));
    float2 l21 = clipDivide(yz, d1);
    float2 d2 = clipSum(clipSum(zz, -clipProduct(float2(a.z, 0), l20)), -clipProduct(yz, l21));
    if (d2.x <= 0) return false;
    lower = { l10, l20, l21 };
    pivots = float3(xx.x, d1.x, d2.x);
    return true;
}

float3 whiten(float3 x, GaussianLower lower, float3 invStd) {
    float2 y = clipSum(float2(x.y, 0), -clipProduct(lower.yx, float2(x.x, 0)));
    float2 z = clipSum(float2(x.z, 0), -clipProduct(lower.zx, float2(x.x, 0)));
    z = clipSum(z, -clipProduct(lower.zy, y));
    return float3(x.x, y.x, z.x) * invStd;
}

float erfClip(float x) {
    // Abramowitz and Stegun 7.1.26, max absolute error 1.5e-7.
    float t = 1 / (1 + 0.3275911f * abs(x));
    float polynomial = (((((1.061405429f * t - 1.453152027f) * t) + 1.421413741f) * t
                          - 0.284496736f) * t + 0.254829592f) * t;
    return copysign(1 - polynomial * exp(-min(x*x, 80.0f)), x);
}

float gaussianInterval(Splat splat, float3 delta, float3 d, float2 interval) {
    float3 a = splat.covA, b = splat.covB;
    int exponent;
    frexp(max(max(a.x, b.x), max(b.z, 1e-8f)), exponent);
    a = ldexp(a, int3(-exponent));
    b = ldexp(b, int3(-exponent));
    float trace = max(a.x + b.x + b.z, ldexp(1e-8f, -exponent));
    GaussianLower lower;
    float3 pivots;
    if (!gaussianFactor(a, b, 1e-8f * trace, lower, pivots)) {
        // Stored FP32 off-diagonals can round a positive covariance indefinite.
        if (!gaussianFactor(a, b, 1e-6f * trace, lower, pivots)) return 0;
    }
    float3 invStd = rsqrt(pivots);
    float3 wd = whiten(d, lower, invStd);
    float3 w0 = whiten(delta, lower, invStd);
    float aRay = dot(wd, wd);
    if (!(aRay > 0)) return 0;
    float mean = -dot(wd, w0) / aRay;
    float sigma = sqrt(ldexp(1 / aRay, exponent));
    if (!(sigma > 0)) return 0;
    float2 z = clamp((interval - mean) / sigma, -12.0f, 12.0f) * 0.7071067811865475f;
    return saturate(0.5f * (erfClip(z.y) - erfClip(z.x)));
}

bool clipSlab(float o, float d, thread float2 &interval) {
    if (d == 0) return abs(o) <= 1;
    float2 roots = (float2(-1, 1) - o) / d;
    interval = float2(max(interval.x, min(roots.x, roots.y)), min(interval.y, max(roots.x, roots.y)));
    return interval.x < interval.y;
}

float2 clipRadialCross(float a, float b, float c, float d) {
    return clipSum(clipProduct(float2(a, 0.0f), float2(b, 0.0f)),
                  -clipProduct(float2(c, 0.0f), float2(d, 0.0f)));
}

bool clipRadial(float3 o, float3 direction, thread float2 &interval) {
    // D = dot(d,d) - dot(cross(o,d), cross(o,d)); retain the cancellation residual.
    float magnitude = max(max(abs(direction.x), abs(direction.y)), abs(direction.z));
    if (magnitude == 0.0f) {
        float2 difference = clipSum(float2(1.0f, 0.0f), -clipDot(o, o));
        return difference.x >= 0.0f && interval.x < interval.y;
    }
    int exponent;
    frexp(magnitude, exponent);
    float3 d = ldexp(direction, int3(-exponent));
    float2 a = clipDot(d, d);
    float2 x = clipRadialCross(o.y, d.z, o.z, d.y);
    float2 y = clipRadialCross(o.z, d.x, o.x, d.z);
    float2 z = clipRadialCross(o.x, d.y, o.y, d.x);
    float2 crossSquare = clipSum(clipSum(clipProduct(x, x), clipProduct(y, y)), clipProduct(z, z));
    float discriminant = clipSum(a, -crossSquare).x;
    if (!(discriminant > 0.0f)) return false;
    float longitudinal = clipDot(o, d).x;
    float halfWidth = sqrt(discriminant);
    float2 roots = (float2(-longitudinal) + float2(-halfWidth, halfWidth)) / a.x;
    if (abs(longitudinal) <= 2 * halfWidth) {
        // Near a surface one root can be much smaller than either summand.
        // Get it from the product of the roots without subtracting them.
        float q = -longitudinal - copysign(halfWidth, longitudinal);
        float c = clipSum(clipDot(o, o), float2(-1, 0)).x;
        float other = c / q;
        roots = float2(min(q / a.x, other), max(q / a.x, other));
    }
    roots = ldexp(roots, int2(-exponent));
    interval = float2(max(interval.x, roots.x), min(interval.y, roots.y));
    return interval.x < interval.y;
}

bool clipHalfSpace(float value, float slope, thread float2 &interval) {
    if (slope == 0) return value >= 0;
    float boundary = -value / slope;
    if (slope > 0) interval.x = max(interval.x, boundary);
    else interval.y = min(interval.y, boundary);
    return interval.x < interval.y;
}

// At constant clip W and Z, the billboard's interpolated XY displacement
// unprojects directly to a displacement from the splat. This avoids subtracting
// distant near-plane points and works inside offset or amplified viewports.
float cropRayFraction(ColorInOut in, Splat splat, constant Uniforms &uniforms,
                      constant RenderSettings &settings) {
    float3 mu = splat.position;
    float4x4 inv = uniforms.inverseViewProjectionMatrix;
    float4 offset = (inv[0] * in.ndcOffset.x + inv[1] * in.ndcOffset.y) * in.centerW;
    float w = 1 + offset.w;
    if (!(w > 0)) return 0;
    float3 delta = (offset.xyz - mu * offset.w) / w;
    // Homogeneous depth derivative. Parameter t increases with NDC depth,
    // including for reverse Z, where the lower endpoint is the far plane.
    float3 tangent = (inv[2].xyz - mu * inv[2].w) - delta * inv[2].w;
    float speed = length(tangent);
    if (!(speed > 0)) return 0;
    float3 d = tangent / speed;
    float4x4 rows = transpose(uniforms.projectionMatrix);
    float4 planes[2] = { rows[2], rows[3] - rows[2] };
    float4 viewOffset = uniforms.viewMatrix * float4(delta, 0);
    float4 viewRay = uniforms.viewMatrix * float4(d, 0);
    float2 interval = float2(-FLT_MAX, FLT_MAX);
    for (int i = 0; i < 2; ++i) {
        if (!clipHalfSpace(in.centerClipDistances[i] + dot(planes[i], viewOffset),
                           dot(planes[i], viewRay), interval)) return 0;
    }
    float3 h = max(settings.cropHalfExtents, float3(kMinimumCropExtent));
    float3 o = settings.cropRotation * ((mu - settings.cropCenter) + delta) / h;
    float3 v = settings.cropRotation * d / h;
    switch (settings.cropShape) {
        case CropShapeEllipsoid:
            if (!clipRadial(o, v, interval)) return 0;
            break;
        case CropShapeCylinder:
            if (!clipSlab(o.y, v.y, interval) ||
                !clipRadial(float3(o.x, 0, o.z), float3(v.x, 0, v.z), interval)) return 0;
            break;
        default:
            if (!clipSlab(o.x, v.x, interval) || !clipSlab(o.y, v.y, interval) ||
                !clipSlab(o.z, v.z, interval)) return 0;
    }
    return interval.x < interval.y ? gaussianInterval(splat, delta, d, interval) : 0;
}

float clippedAlpha(ColorInOut in, constant UniformsArray &uniforms, device const Splat *splats,
                   constant RenderSettings &settings) {
    if (in.clipSplatIndex == ~0u) return in.color.a;
    float fraction = cropRayFraction(in, splats[in.clipSplatIndex], uniforms.uniforms[in.ampId], settings);
    float alpha = in.color.a * mix(settings.cropOutsideAlphaScale, 1.0f, fraction);
    if (alpha <= 0) discard_fragment();
    return alpha;
}

fragment float4 splatFragmentShader(ColorInOut in [[stage_in]],
                                    constant UniformsArray &uniforms [[buffer(BufferIndexUniforms)]],
                                    device const Splat *splats [[buffer(BufferIndexSplat)]],
                                    constant RenderSettings &settings [[buffer(BufferIndexRenderSettings)]]) {
    float2 v = kBoundsRadius * float2(in.textureCoordinates.x * 2 - 1, in.textureCoordinates.y * 2 - 1);
    float negativeVSquared = -dot(v, v);
    if (negativeVSquared < -kBoundsRadiusSquared) {
        discard_fragment();
    }

    float weight = saturate(exp(negativeVSquared));
    if (in.clipSplatIndex != ~0u && weight * in.color.a < 1e-4f) {
        discard_fragment();
    }
    float alpha = weight * clippedAlpha(in, uniforms, splats, settings);
    return float4(alpha * in.color.rgb, alpha);
}

// Solid 1-sigma ellipse with a darker rim, so each Gaussian reads as its own shape.
fragment float4 splatEllipsoidFragmentShader(ColorInOut in [[stage_in]],
                                    constant UniformsArray &uniforms [[buffer(BufferIndexUniforms)]],
                                    device const Splat *splats [[buffer(BufferIndexSplat)]],
                                    constant RenderSettings &settings [[buffer(BufferIndexRenderSettings)]]) {
    float2 v = in.textureCoordinates * 2 - 1;
    float radiusSquared = dot(v, v);
    if (radiusSquared > 1) {
        discard_fragment();
    }
    float shade = radiusSquared > kEllipsoidRimStartSquared ? kEllipsoidRimShade : 1;
    float alpha = clippedAlpha(in, uniforms, splats, settings);
    return float4(shade * alpha * in.color.rgb, alpha);
}

fragment float4 splatPointFragmentShader(ColorInOut in [[stage_in]]) {
    return float4(in.color.a * in.color.rgb, in.color.a);
}
