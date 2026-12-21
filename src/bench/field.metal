// The full-screen triangle interpolates rays, avoiding a matrix inverse
// per fragment. The camera looks along +Y with +Z up in all three runs.
struct FieldRay {
    float4 position [[position]];
    float3 direction;
};

vertex FieldRay opaque_vertex(uint id [[vertex_id]], constant FrameUniforms& u [[buffer(2)]]) {
    float2 ndc = float2(id == 1 ? 3 : -1, id == 2 ? 3 : -1);
    return {float4(ndc, 0, 1), float3(ndc.x / u.view_proj[0].x, 1, ndc.y / u.view_proj[2].y)};
}

float box_distance(float3 p, float3 half_size) {
    float3 q = abs(p) - half_size;
    return length(max(q, 0.0f)) + min(max(q.x, max(q.y, q.z)), 0.0f);
}

// Independently describe the same solids as field_scene.zig. Subtract
// an infinite arched passage from the wall, leaving a conservative step.
float2 scene(float3 p) {
    float floor_d = box_distance(p - float3(0, 3.5, -0.2), float3(10, 11.5, 0.2));
    float wall = box_distance(p - float3(0, 0.75, 2.25), float3(5, 0.75, 2.25));
    float opening = length(float2(p.x, max(p.z - 1.8f, 0.0f))) - 1.63f;
    float rear = box_distance(p - float3(0, 11.5, 2.75), float3(6, 0.5, 2.75));
    float2 result = float2(min(min(floor_d, rear), max(wall, -opening)), 0);
    float curve = length(float2(p.x + 3.2f, min(p.y + 1.0f, 0.0f))) - 1.63f;
    float red = max(curve, max(p.y + 0.7f, abs(p.z - 0.575f) - 0.575f));
    float blue = box_distance(p - float3(3.475, -2.1, 0.6), float3(1.125, 0.5, 0.6));
    float orange = box_distance(p - float3(-1.5, 6.5, 1.15), float3(1.5, 0.5, 1.15));
    if (red < result.x) result = float2(red, 1);
    if (orange < result.x) result = float2(orange, 2);
    if (blue < result.x) result = float2(blue, 3);
    return result;
}

// Write real depth so the comparison includes the cost of compositing
// the field with opaque players. Misses preserve the clear color.
struct FieldHit {
    float4 color [[color(0)]];
    float depth [[depth(any)]];
};

fragment FieldHit opaque_fragment(FieldRay ray [[stage_in]], constant FrameUniforms& u [[buffer(2)]]) {
    float3 direction = normalize(ray.direction);
    float t = 0.1f;
    for (uint i = 0; i < RAY_STEPS && t < 30.0f; ++i) {
        float3 p = EYE + direction * t;
        float2 sample = scene(p);
        if (sample.x < 0.0001f) {
            float3 e = float3(0.0002, 0, 0);
            VsOut hit;
            hit.position = u.view_proj * float4(p, 1);
            hit.normal = float3(scene(p + e.xyy).x - scene(p - e.xyy).x,
                                scene(p + e.yxy).x - scene(p - e.yxy).x,
                                scene(p + e.yyx).x - scene(p - e.yyx).x);
            hit.view_depth = hit.position.w;
            hit.material = uint(sample.y);
            hit.ao = 1;
            return {light_surface(hit, u), hit.position.z / hit.position.w};
        }
        t += sample.x;
    }
    discard_fragment();
    return {float4(0), 1};
}
