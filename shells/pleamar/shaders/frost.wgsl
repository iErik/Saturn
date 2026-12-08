// The frosting behind the glass: a gaussian at half size, across and then
// down, like pleamar's own. It is the scene's own only for its `reach:` in
// saturn.plm (how much of the desktop around the glass each screenshot
// takes in), which pleamar's own frosting cannot change.
//
// s.a.x   how wide, in logical pixels (the gaussian's sigma)

fn sigma(s: Blur) -> f32 {
    return s.a.x * s.scale * 0.5;
}

fn weight(s: Blur, k: i32) -> f32 {
    let g = sigma(s);
    return exp(-f32(k * k) / (2.0 * g * g));
}

fn wide(s: Blur) -> vec4<f32> {
    let r = i32(ceil(sigma(s) * 2.5));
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
    let r = i32(ceil(sigma(s) * 2.5));
    var total = vec4<f32>(0.0);
    var sum = 0.0;
    for (var k = -r; k <= r; k++) {
        let w = weight(s, k);
        total += prev(s, s.uv + vec2<f32>(0.0, f32(k) / s.size.y)) * w;
        sum += w;
    }
    return total / sum;
}
