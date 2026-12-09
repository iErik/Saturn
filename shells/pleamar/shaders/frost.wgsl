// The frosting behind the glass: a separable Gaussian at half size, across and
// then down, with optional fine grain noise matching the compositor blur controls.
//
// s.a.x   blur sigma in logical pixels (driven by Blur Intensity / Passes*Offset)
// s.a.y   noise grain strength (0..0.22, driven by Noise Intensity)

fn sigma(s: Blur) -> f32 {
    return max(s.a.x * s.scale * 0.5, 0.25);
}

fn weight(s: Blur, k: i32) -> f32 {
    let g = sigma(s);
    return exp(-f32(k * k) / (2.0 * g * g));
}

fn hash_grain(p: vec2<f32>) -> f32 {
    let h = fract(sin(dot(p, vec2<f32>(127.1, 311.7))) * 43758.5453);
    return h - 0.5;
}

fn wide(s: Blur) -> vec4<f32> {
    let r = min(i32(ceil(sigma(s) * 2.5)), 96);
    var total = vec4<f32>(0.0);
    var sum = 0.0;
    for (var k = -r; k <= r; k++) {
        let w = weight(s, k);
        total += input(s, s.uv + vec2<f32>(f32(k) / s.size.x, 0.0)) * w;
        sum += w;
    }
    return total / sum;
}

fn tall(s: Blur) -> vec4<f32> {
    let r = min(i32(ceil(sigma(s) * 2.5)), 96);
    var total = vec4<f32>(0.0);
    var sum = 0.0;
    for (var k = -r; k <= r; k++) {
        let w = weight(s, k);
        total += prev(s, s.uv + vec2<f32>(0.0, f32(k) / s.size.y)) * w;
        sum += w;
    }
    var col = total / sum;
    let noise_amt = clamp(s.a.y, 0.0, 0.25);
    if (noise_amt > 0.001) {
        let g = hash_grain(floor(s.pos)) * noise_amt * 0.55;
        col = vec4<f32>(clamp(col.rgb + vec3<f32>(g) * col.a, vec3<f32>(0.0), vec3<f32>(col.a)), col.a);
    }
    return col;
}
