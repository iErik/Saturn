// The colour picker's magnifier (picker.plm): a round lens on the cursor
// showing the pixels around it `zoom` times bigger, each a crisp square, with
// the one under the cursor outlined in the middle. Its box is the whole
// cover; everywhere else it is clear.
//   s.a.x  zoom (pixels shown per real pixel)
//   s.a.y  the lens's radius, in logical pixels
//   s.a.z  screen.index (under `screens: each`, pleamar 0.8.12 places copy k
//          at y = k * 10000 on its plane while leaving s.origin at (0, 0), so
//          behind() subtracts k * 10000 unless we add it back)
//   s.a.w  ready (0 while picker.luau snapshots the clean screen)

fn shade(s: Shader) -> vec4<f32> {
    let zoom = s.a.x;
    let r = s.a.y;
    if (s.hovered < 0.5 || s.a.w < 0.5) {
        return vec4<f32>(0.0);
    }
    // The middle of the cursor's pixel, where the lens is centred.
    let mid = floor(s.pointer) + vec2<f32>(0.5, 0.5);
    let d = s.pos - mid;
    let dist = length(d);
    if (dist > r + 3.0) {
        return vec4<f32>(0.0);
    }

    // Which real pixel this point shows: nearest, so pixels stay squares.
    let sc = max(s.scale, 1.0);
    let src = (floor((mid + d / zoom) * sc) + vec2<f32>(0.5, 0.5)) / sc;
    // Compensate for pleamar's missing `screens: each` copy offset in
    // `shader_behind()`; subtracting `s.origin.y` keeps this safe if a future
    // pleamar populates `s.origin` with the copy's plane origin.
    let copy_y = max(s.a.z * 10000.0 - s.origin.y, 0.0);
    let seen = behind(s, src + vec2<f32>(0.0, copy_y));
    var col = mix(vec3<f32>(0.08, 0.09, 0.11), seen.rgb, seen.a);

    // The cursor's pixel: a two-tone outline just outside it, readable over
    // any colour.
    let half = zoom * 0.5;
    let q = abs(d);
    let edge = max(q.x, q.y);
    if (edge > half && edge <= half + 1.5) {
        col = vec3<f32>(1.0);
    } else if (edge > half + 1.5 && edge <= half + 2.5) {
        col = vec3<f32>(0.0);
    }

    // The rim: a light ring with a dark line outside it.
    let aa = 1.0 / max(s.scale, 1.0);
    if (dist > r - 2.0) {
        col = mix(col, vec3<f32>(0.96, 0.97, 0.98), smoothstep(r - 2.0 - aa, r - 2.0, dist));
    }
    if (dist > r) {
        col = mix(col, vec3<f32>(0.0), smoothstep(r, r + aa, dist));
    }
    // Never quite opaque: what `behind` sees is worked out from a screenshot
    // with the lens in it, so a lens that covered it all would leave nothing
    // to see the next time (0.88, like pleamar's own lens).
    return vec4<f32>(col, 0.88 * (1.0 - smoothstep(r + 1.5, r + 2.5, dist)));
}
