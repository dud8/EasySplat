// compiled at runtime with makeLibrary(source:) since SwiftPM has no Metal build phase
enum OverlayShaders {
    static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct OverlayUniforms {
        float4x4 viewProjection;
        float2 viewportSize;
        float pointSize;
        float antialiasWidth;
        float rimOpacity; // dark rim under lines, as a share of their opacity; 0 for none
    };

    struct OverlaySegment {
        float4 a; // xyz endpoint, w camera index
        float4 b; // xyz endpoint, w 1 for a strut
    };

    struct OverlayCameraStyle {
        float4 color;  // straight alpha, sRGB code values
        float4 params; // x half width in pixels, y visible, z struts hidden, w 1 for butt caps
    };

    struct OverlayPoint {
        packed_float3 position;
        uint color;
    };

    struct LineOut {
        float4 position [[position]];
        float4 color;
        float edge [[center_no_perspective]];
        float halfWidth [[flat]];
    };

    vertex LineOut overlayLineVertex(
        uint vid [[vertex_id]],
        uint iid [[instance_id]],
        const device OverlaySegment *segments [[buffer(0)]],
        const device OverlayCameraStyle *styles [[buffer(1)]],
        constant OverlayUniforms &u [[buffer(2)]]
    ) {
        OverlaySegment s = segments[iid];
        OverlayCameraStyle style = styles[uint(s.a.w)];
        LineOut out;
        out.color = style.color;
        out.halfWidth = style.params.x;
        out.edge = 0;
        float4 a = u.viewProjection * float4(s.a.xyz, 1);
        float4 b = u.viewProjection * float4(s.b.xyz, 1);
        bool hidden = style.params.y < 0.5 || (style.params.z > 0.5 && s.b.w > 0.5);
        if (hidden || (a.z < 0 && b.z < 0)) {
            out.position = float4(2, 2, -1, 1);
            return out;
        }
        if (a.z < 0) {
            a = mix(a, b, a.z / (a.z - b.z));
        } else if (b.z < 0) {
            b = mix(b, a, b.z / (b.z - a.z));
        }
        float2 halfViewport = 0.5 * u.viewportSize;
        float2 sa = a.xy / a.w * halfViewport;
        float2 sb = b.xy / b.w * halfViewport;
        float2 d = sb - sa;
        float len = length(d);
        float2 dir = len > 1e-4 ? d / len : float2(1, 0);
        float2 normal = float2(-dir.y, dir.x);
        float extent = style.params.x + u.antialiasWidth + (u.rimOpacity > 0 ? 1.0 : 0.0);
        bool atB = vid >= 2;
        float side = (vid & 1) ? 1.0 : -1.0;
        float4 p = atB ? b : a;
        float endCap = style.params.w > 0.5 ? 0.0 : extent;
        float2 offset = normal * (side * extent) + dir * (atB ? endCap : -endCap);
        out.position = float4(p.xy + offset / halfViewport * p.w, 0.5 * p.w, p.w);
        out.edge = side * extent;
        return out;
    }

    fragment float4 overlayLineFragment(
        LineOut in [[stage_in]],
        constant OverlayUniforms &u [[buffer(0)]]
    ) {
        float coverage = saturate(
            (in.halfWidth + 0.5 * u.antialiasWidth - abs(in.edge)) / u.antialiasWidth
        );
        if (u.rimOpacity <= 0) {
            return float4(in.color.rgb, in.color.a * coverage);
        }
        // a one-pixel dark rim so the line holds over bright splats; blending is straight alpha
        float rim = u.rimOpacity * saturate(
            (in.halfWidth + 1.0 + 0.5 * u.antialiasWidth - abs(in.edge)) / u.antialiasWidth
        );
        float alpha = in.color.a * mix(rim, 1.0, coverage);
        float3 rgb = alpha > 0 ? in.color.rgb * (in.color.a * coverage / alpha) : in.color.rgb;
        return float4(rgb, alpha);
    }

    struct PointOut {
        float4 position [[position]];
        float4 color;
        float size [[point_size]];
    };

    vertex PointOut overlayPointVertex(
        uint vid [[vertex_id]],
        const device OverlayPoint *points [[buffer(0)]],
        constant OverlayUniforms &u [[buffer(1)]]
    ) {
        OverlayPoint point = points[vid];
        float4 clip = u.viewProjection * float4(float3(point.position), 1);
        PointOut out;
        out.position = clip.z < 0
            ? float4(2, 2, -1, 1)
            : float4(clip.xy, 0.5 * clip.w, clip.w);
        out.color = unpack_unorm4x8_to_float(point.color);
        out.size = u.pointSize;
        return out;
    }

    fragment float4 overlayPointFragment(
        PointOut in [[stage_in]],
        float2 coord [[point_coord]],
        constant OverlayUniforms &u [[buffer(0)]]
    ) {
        // Below a few pixels a disc and a square cover the same pixels; above, round.
        if (u.pointSize >= 4 && length_squared(coord - 0.5) > 0.25) {
            discard_fragment();
        }
        return in.color;
    }

    struct GuideHandle {
        float4 position; // xyz, w 1 for a square
        float4 color;
    };

    struct HandleOut {
        float4 position [[position]];
        float4 color;
        float2 local; // -1...1 across the handle plus its rim
        float square [[flat]];
        float pixels [[flat]];
    };

    // A solid handle `pointSize` pixels across with a thin dark rim, so it holds up
    // over bright and dark splats alike.
    vertex HandleOut overlayHandleVertex(
        uint vid [[vertex_id]],
        uint iid [[instance_id]],
        const device GuideHandle *handles [[buffer(0)]],
        constant OverlayUniforms &u [[buffer(1)]]
    ) {
        GuideHandle h = handles[iid];
        float4 clip = u.viewProjection * float4(h.position.xyz, 1);
        HandleOut out;
        out.color = h.color;
        out.square = h.position.w;
        float extent = 0.5 * u.pointSize + 1.5;
        out.pixels = extent;
        float2 corner = float2((vid & 1) ? 1.0 : -1.0, (vid & 2) ? 1.0 : -1.0);
        out.local = corner;
        if (clip.z < 0) {
            out.position = float4(2, 2, -1, 1);
            return out;
        }
        float2 offset = corner * extent / (0.5 * u.viewportSize) * clip.w;
        out.position = float4(clip.xy + offset, 0.5 * clip.w, clip.w);
        return out;
    }

    fragment float4 overlayHandleFragment(
        HandleOut in [[stage_in]],
        constant OverlayUniforms &u [[buffer(0)]]
    ) {
        float2 p = in.local * in.pixels;
        float radius = 0.5 * u.pointSize;
        float d = in.square > 0.5 ? max(abs(p.x), abs(p.y)) : length(p);
        float body = saturate(radius + 0.5 - d);
        float rim = saturate(radius + 1.5 - d) - body;
        float alpha = body * in.color.a + rim * 0.55;
        if (alpha <= 0) { discard_fragment(); }
        float3 rgb = (in.color.rgb * body * in.color.a) / max(alpha, 1e-4);
        return float4(rgb, alpha);
    }

    struct ImageVertex {
        float4 position;
        float4 uv;
    };

    struct ImageOut {
        float4 position [[position]];
        float2 uv;
    };

    vertex ImageOut overlayImageVertex(
        uint vid [[vertex_id]],
        constant ImageVertex *vertices [[buffer(0)]],
        constant OverlayUniforms &u [[buffer(1)]]
    ) {
        ImageOut out;
        out.position = u.viewProjection * vertices[vid].position;
        out.uv = vertices[vid].uv.xy;
        return out;
    }

    fragment float4 overlayImageFragment(
        ImageOut in [[stage_in]],
        texture2d<float> image [[texture(0)]],
        constant float &alpha [[buffer(0)]]
    ) {
        constexpr sampler linearSampler(filter::linear, address::clamp_to_edge);
        float4 color = image.sample(linearSampler, in.uv);
        return float4(color.rgb, color.a * alpha);
    }
    """
}
