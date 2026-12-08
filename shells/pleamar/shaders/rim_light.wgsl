// The Control Center's edge light: a group's shader over a plain copy of the
// glass's silhouette (scene/glass.plm). It finds how far each point is from
// the silhouette's edge, and which way is out, by looking at the silhouette
// around it (`inside`), so it follows the exact outline, the curves into the
// pill included. Then, as real glass catches light (after the chrome edge of
// sudarshanmg/liquid-glass):
//   * a thin rim, lit only where the edge faces the light, white in the
//     middle and a little blue on one side and warm on the other;
//   * a soft glow just inside that rim;
//   * a faint echo on the opposite side, the light leaving the glass;
//   * a very faint line everywhere else, so the dark side still has an edge.
// Nothing outside the silhouette is touched.
//
// s.a.x   strength, 0 to 1
// s.a.y, s.a.z   where the light is, as a fraction of the group's box
//                (0, 0 its top-left corner; y grows downwards): a point, so
//                the highlight peaks where the edge faces it squarely and
//                fades along the edge, as on a real pane, instead of lighting
//                a whole straight side evenly

fn shade(s: Shader) -> vec4<f32> {
    let k = s.a.x;
    let here = inside(s, s.pos).a;
    if (k <= 0.001 || here < 0.01) {
        return vec4<f32>(0.0);
    }
    let light_at = vec2<f32>(s.a.y, s.a.z) * s.size;
    let to_light = light_at - s.pos;
    let light = normalize(to_light);
    // Further from the light, less of it.
    let near = 1.0 - 0.55 * smoothstep(0.0, length(s.size), length(to_light));

    // How deep this point is, up to 8 px, and the way out: the first ring
    // around it that reaches outside the silhouette, and where it does.
    var radii = array<f32, 8>(1.0, 1.5, 2.0, 3.0, 4.0, 5.0, 6.5, 8.0);
    var depth = 9.0;
    var out_dir = vec2<f32>(0.0);
    for (var i = 0; i < 8; i++) {
        let r = radii[i];
        var found = false;
        for (var j = 0; j < 16; j++) {
            let ang = f32(j) * 0.3926991;
            let d = vec2<f32>(cos(ang), sin(ang));
            let outside = 1.0 - inside(s, s.pos + d * r).a;
            if (outside > 0.5) {
                out_dir += d * outside;
                found = true;
            }
        }
        if (found) {
            depth = r;
            break;
        }
    }
    if (depth > 8.5 || length(out_dir) < 0.001) {
        return vec4<f32>(0.0);
    }
    // At the very edge the silhouette's own antialiasing says how far in.
    depth = min(depth, depth - 0.5 + here * 0.5);
    let n = normalize(out_dir);

    // How squarely the edge faces the light, and the light leaving the glass
    // on the far side.
    let facing = dot(n, light);
    let lit = pow(smoothstep(0.1, 1.0, facing), 2.0) * near;
    let echo = pow(smoothstep(0.35, 1.0, -facing), 2.0) * 0.32;

    // The rim (about 1.5 px) and the glow inside it.
    let ring = 1.0 - smoothstep(1.0, 2.2, depth);
    let glow = exp(-pow(depth / 3.2, 2.0)) * 0.45;

    // Prism: blue on one side of the brightest point, warm on the other.
    let side = n.x * light.y - n.y * light.x;
    let blue = vec3<f32>(0.70, 0.82, 1.0);
    let warm = vec3<f32>(1.0, 0.88, 0.74);
    let tone = mix(vec3<f32>(1.0), select(blue, warm, side > 0.0), smoothstep(0.15, 0.85, abs(side)) * 0.7);

    let amount = (ring + glow) * (lit + echo) + ring * 0.07;
    return vec4<f32>(tone, clamp(amount * k, 0.0, 1.0) * here);
}
