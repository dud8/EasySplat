import Foundation

extension SplatRendererRenderModeTests {
    /// The baseline without render modes or filters, with Float32 covariance and
    /// Metal depth clipping. The default mode must composite the same pixels.
    static let baselineShaderSource = #"""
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
    };

    typedef struct
    {
        matrix_float4x4 projectionMatrix;
        matrix_float4x4 viewMatrix;
        packed_float3 cameraWorldPosition;
        uint sphericalHarmonicDegree;
        uint2 screenSize;
    } Uniforms;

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
        float4 color;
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

    vertex ColorInOut splatVertexShader(uint vertexID [[vertex_id]],
                                        uint instanceID [[instance_id]],
                                        ushort amp_id [[amplification_id]],
                                        constant Splat* splatArray [[ buffer(BufferIndexSplat) ]],
                                        constant metal::uint32_t* orderArray [[ buffer(BufferIndexOrder) ]],
                                        device const packed_half3* sphericalHarmonicCoefficients [[ buffer(BufferIndexSphericalHarmonic) ]],
                                        constant UniformsArray & uniformsArray [[ buffer(BufferIndexUniforms) ]]) {
        ColorInOut out;

        Uniforms uniforms = uniformsArray.uniforms[min(int(amp_id), kMaxViewCount)];

        uint splatIndex = orderArray[instanceID];
        Splat splat = splatArray[splatIndex];
        float4 viewPosition4 = uniforms.viewMatrix * float4(splat.position, 1);
        float3 viewPosition3 = viewPosition4.xyz;

        float3 cov2D = calcCovariance2D(viewPosition3, splat.covA, splat.covB,
                                        uniforms.viewMatrix, uniforms.projectionMatrix, uniforms.screenSize);

        float2 axis1;
        float2 axis2;
        if (!decomposeCovariance(cov2D, axis1, axis2)) {
            out.position = float4(0, 0, 2, 1);
            return out;
        }

        float4 projectedCenter = uniforms.projectionMatrix * viewPosition4;

        // Billboards write depth zero, so enforce Metal's depth interval here.
        if (projectedCenter.z < 0 || projectedCenter.z > projectedCenter.w) {
            out.position = float4(0, 0, 2, 1);
            return out;
        }

        float2 screenCenter = projectedCenter.xy / projectedCenter.w;
        float2 screenSizeFloat = float2(uniforms.screenSize.x, uniforms.screenSize.y);
        float2 screenHalfExtent = (abs(axis1) + abs(axis2)) * 2 * kBoundsRadius / screenSizeFloat;
        if (screenCenter.x + screenHalfExtent.x < -1 ||
            screenCenter.x - screenHalfExtent.x > 1 ||
            screenCenter.y + screenHalfExtent.y < -1 ||
            screenCenter.y - screenHalfExtent.y > 1) {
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
        float2 screenDelta =
            (vertexRelativePosition.x * axis1 +
             vertexRelativePosition.y * axis2)
            * 2
            * kBoundsRadius
            / screenSizeFloat;
        float2 screenVertex = screenCenter + screenDelta;

        out.position = float4(screenVertex.x, screenVertex.y, 0, 1);
        out.textureCoordinates = textureCoordinates;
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
        return out;
    }

    fragment float4 splatFragmentShader(ColorInOut in [[stage_in]]) {
        float2 v = kBoundsRadius * float2(in.textureCoordinates.x * 2 - 1, in.textureCoordinates.y * 2 - 1);
        float negativeVSquared = -dot(v, v);
        if (negativeVSquared < -kBoundsRadiusSquared) {
            discard_fragment();
        }

        float alpha = saturate(exp(negativeVSquared)) * in.color.a;
        return float4(alpha * in.color.rgb, alpha);
    }
    """#
}
