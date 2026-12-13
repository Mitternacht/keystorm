#include <metal_stdlib>
using namespace metal;

// A light front travels from the microphone through the glass. The three
// wavelengths bend by slightly different amounts at the crest.
static float softBand(float distance, float width) {
    float x = distance / width;
    return exp2(-x * x);
}

[[ stitchable ]] half4 dictationWave(float2 position, half4 source, float4 bounds,
                                   float phase, float strength, float motion, float dark) {
    float2 uv = (position - bounds.xy) / bounds.zw;
    float t = phase * 6.2831853;
    float2 p = uv - float2(0.06, 0.76);
    p.y *= 0.43;
    float radius = length(p);
    float bend = 0.022 * sin(uv.y * 6.1 - t) + 0.014 * sin(uv.x * 17.0 - t * 2.0);
    float front = radius - (phase * 1.53 - 0.18) + bend;
    float packet = softBand(front, 0.126) * motion;
    float lens = front * packet * 0.82;
    float2 q = uv - lens * p / max(radius, 0.001) * float2(1.0, 3.2);
    float x = q.x;
    float y = q.y;
    float flow = sin(8.7 * x - t) * 0.075 + sin(15.6 * x + t * 2.0) * 0.036;
    float lower = 1.045 - y - flow - 0.10 * strength - 0.13 * packet;
    float upper = y + 0.055 + 0.65 * flow - 0.06 * strength - 0.08 * packet;
    float side = min(x, 1.0 - x);
    // Blend distances where the bending light wraps around a corner.
    float vertical = min(lower, upper);
    float horizontal = 3.4 * side + 0.07;
    float blend = saturate(0.5 + 0.5 * (horizontal - vertical) / 0.15);
    float rim = mix(horizontal, vertical, blend) - 0.15 * blend * (1.0 - blend);
    float edgeLight = softBand(rim, 0.143);
    float flare = softBand(front - 0.42 * lens, 0.049) * motion;
    float spread = (0.50 + 0.50 * strength);
    float3 wavelengths = float3(-0.027, 0.0, 0.028) * spread;
    float3 refraction = (front - 0.45 * lens + wavelengths) / 0.062;
    float3 prism = exp2(-refraction * refraction);
    float3 rose = float3(1.0, 0.41, 0.76);
    float3 gold = float3(1.0, 0.71, 0.47);
    float3 ice = float3(0.26, 0.73, 1.0);
    float3 under = mix(float3(0.28, 0.34, 0.99), ice, 0.5 + 0.5 * sin(x * 13.0 - t));
    float3 over = mix(rose, gold, 0.5 + 0.5 * sin(x * 11.0 + t));
    float3 fringe = mix(under, over, 0.5 + 0.5 * sin(9.0 * rim + 7.0 * x - t));
    float3 color = mix(fringe, float3(0.92, 0.96, 1.0), 0.58 * softBand(rim, 0.05));
    color = mix(color, prism * 0.77 + 0.23, flare * 0.88);
    // Keep contrast in the reading area. Give the edges and the leading caustic more light.
    float falloff = smoothstep(0.12, 0.51, abs(uv.y - 0.5));
    float energy = edgeLight * 0.75 + packet * (0.14 + 0.24 * falloff)
                 + flare * (0.19 + 0.32 * falloff);
    // Keep the brilliant crest on the glass margins and in the space between the controls.
    float reading = smoothstep(0.008, 0.11, uv.y) * (1.0 - smoothstep(0.59, 0.72, uv.y));
    float toolbar = smoothstep(0.61, 0.74, uv.y) * (1.0 - smoothstep(0.91, 1.0, uv.y));
    float buttons = 1.0 - smoothstep(0.21, 0.33, uv.x) + smoothstep(0.58, 0.71, uv.x);
    float protectedArea = max(reading, toolbar * buttons) * smoothstep(0.0, 0.034, side);
    float alpha = min(0.88, energy * strength) * (1.0 - 0.7 * dark * protectedArea);
    color *= mix(0.80, 1.0, dark);
    return half4(half3(saturate(color)) * half(alpha), half(alpha)) * source.a;
}
