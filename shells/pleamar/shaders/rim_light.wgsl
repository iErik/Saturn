// Physical Liquid Glass rim & bevel shader for the Control Bar, Toolbar, and
// Control Center (scene/glass.plm).
//
// Computes a continuous, sub-pixel smooth signed distance field and analytic
// surface normal from the exact glass silhouette (`inside`), then shades a
// curved 3D glass bevel with:
//   * overhead studio skylight specular + curved end-cap reflections
//   * subtle optical thickness (bright outer rim, faint dark refraction groove,
//     and soft inner bevel shoulder)
//   * internal bottom-rim caustic bounce (transmitted light exiting the slab)
//   * delicate thin-film chromatic dispersion along grazing bevels
//   * silky, continuous pointer-tracking specular reflection (no 2° stepping)
//   * gentle upper-surface glossy glass dome sheen across the interior
//
// Parameters (values passed via `shader: rim_light, ...`):
//   s.a.x        overall strength (0..1, from Skin's edge_amt)
//   s.a.y        light mode (0 = dark, 1 = light)
//   s.a.z        panel expansion (0 = closed pill, 1 = Control Center / window)
//   s.a.w        smooth pointer hover presence (0..1 spring)
//   s.b.x,y      pointer position in group-local logical pixels (`cursor - origin`)
//   s.b.z        packed 6-bit/channel accent RGB (`r + g*64 + b*4096`)
//   s.b.w        prismatic dispersion strength (0..1)

fn unpack_accent(packed: f32) -> vec3<f32> {
    let p = max(packed, 0.0);
    let r = floor(p % 64.0) / 63.0;
    let g = floor((p / 64.0) % 64.0) / 63.0;
    let b = floor((p / 4096.0) % 64.0) / 63.0;
    return clamp(vec3<f32>(r, g, b), vec3<f32>(0.0), vec3<f32>(1.0));
}

fn thin_film_spectrum(phase: f32) -> vec3<f32> {
    // Refined iridescent prism palette: ice cyan -> periwinkle -> rose-amber.
    let t = phase * 6.2831853;
    return clamp(vec3<f32>(0.58) + vec3<f32>(0.42) * cos(t + vec3<f32>(0.2, 2.25, 4.15)), vec3<f32>(0.0), vec3<f32>(1.0));
}

fn shade(s: Shader) -> vec4<f32> {
    let k = s.a.x;
    let here = inside(s, s.pos).a;
    if (k <= 0.001 || here < 0.005) {
        return vec4<f32>(0.0);
    }

    let light_mode = s.a.y;
    let grow = clamp(s.a.z, 0.0, 1.0);
    let hover_k = clamp(s.a.w, 0.0, 1.0);
    let ptr_local = s.b.xy;
    let accent = unpack_accent(s.b.z);
    let disp_amt = clamp(s.b.w, 0.0, 1.8);

    // Sculpted glass chamfer thickness scales smoothly with refraction intensity
    // (razor-thin flat edge at low intensity, luscious bevel at high intensity).
    let ref_t = clamp((k - 0.15) / 1.25, 0.0, 1.0);
    let bevel_w = mix(2.6, mix(5.4, 6.2, grow), ref_t);

    // Barely-there interior glass clarity (no pillowy bubble wash).
    let y_norm = clamp(s.pos.y / max(s.size.y, 1.0), 0.0, 1.0);
    let dome_sheen = pow(1.0 - smoothstep(0.0, 0.35, y_norm), 2.8) * mix(0.014, 0.008, grow);

    // Subtle localized glass sheen near the pointer.
    let p_vec = ptr_local - s.pos;
    let p_dist = length(p_vec);
    let ptr_soft = exp(-pow(p_dist / 95.0, 2.0)) * hover_k;
    let interior_ptr = ptr_soft * mix(0.024, 0.014, grow);

    // Fast early-out for deep interior pixels: check 8 directions at `bevel_w`.
    var near_edge = false;
    for (var j = 0; j < 8; j++) {
        let ang = f32(j) * 0.78539816;
        let d = vec2<f32>(cos(ang), sin(ang));
        if (inside(s, s.pos + d * bevel_w).a < 0.99) {
            near_edge = true;
            break;
        }
    }

    if (!near_edge) {
        let base_a = (dome_sheen + interior_ptr) * k * here;
        let base_col = mix(vec3<f32>(1.0), mix(vec3<f32>(1.0), accent, 0.22), ptr_soft);
        return vec4<f32>(base_col, clamp(base_a, 0.0, 1.0));
    }

    // -------------------------------------------------------------------------
    // Pass 1: Coarse outward normal & tight radial bracket for the boundary
    // -------------------------------------------------------------------------
    var radii = array<f32, 4>(bevel_w * 0.22, bevel_w * 0.44, bevel_w * 0.72, bevel_w * 1.05);
    var r_lo = 0.0;
    var r_hi = bevel_w;
    var found_ring = false;
    var out_dir = vec2<f32>(0.0);

    for (var i = 0; i < 4; i++) {
        let r = radii[i];
        var ring_dir = vec2<f32>(0.0);
        var hits = 0.0;
        for (var j = 0; j < 16; j++) {
            let ang = f32(j) * 0.39269908;
            let d = vec2<f32>(cos(ang), sin(ang));
            let outside = 1.0 - inside(s, s.pos + d * r).a;
            if (outside > 0.05) {
                ring_dir += d * outside;
                hits += outside;
            }
        }
        if (hits > 0.05) {
            out_dir = ring_dir;
            r_hi = r;
            r_lo = select(0.0, radii[i - 1], i > 0);
            found_ring = true;
            break;
        }
    }

    if (!found_ring || length(out_dir) < 0.0005) {
        let base_a = (dome_sheen + interior_ptr) * k * here;
        return vec4<f32>(vec3<f32>(1.0), clamp(base_a, 0.0, 1.0));
    }

    var n = normalize(out_dir);

    // -------------------------------------------------------------------------
    // Pass 2: 5-step binary search along `n` for continuous sub-pixel distance
    // -------------------------------------------------------------------------
    var lo = r_lo;
    var hi = r_hi;
    for (var step = 0; step < 5; step++) {
        let mid = 0.5 * (lo + hi);
        let a_mid = inside(s, s.pos + n * mid).a;
        if (a_mid > 0.5) {
            lo = mid;
        } else {
            hi = mid;
        }
    }
    var depth = 0.5 * (lo + hi);
    // Smooth sub-pixel refinement at the antialiased silhouette edge itself.
    if (here < 0.99) {
        depth = min(depth, here);
    }

    // -------------------------------------------------------------------------
    // Pass 3: Analytic curve normal at the exact boundary point
    // -------------------------------------------------------------------------
    let p_edge = s.pos + n * depth;
    let eps = 1.15;
    let gx = inside(s, p_edge - vec2<f32>(eps, 0.0)).a - inside(s, p_edge + vec2<f32>(eps, 0.0)).a;
    let gy = inside(s, p_edge - vec2<f32>(0.0, eps)).a - inside(s, p_edge + vec2<f32>(0.0, eps)).a;
    let grad = vec2<f32>(gx, gy);
    if (length(grad) > 0.02) {
        n = normalize(mix(n, normalize(grad), 0.78));
    }

    // -------------------------------------------------------------------------
    // True 3D thin glass chamfer normal N & Schlick Fresnel
    // -------------------------------------------------------------------------
    let u = clamp(depth / bevel_w, 0.0, 1.0);
    let tilt = pow(1.0 - u, 2.2);
    let nz = sqrt(max(0.002, 1.0 - tilt * tilt * 0.96));
    let N = normalize(vec3<f32>(n.x * tilt, n.y * tilt, nz));
    let V = vec3<f32>(0.0, 0.0, 1.0);

    let ndv = max(N.z, 0.0);
    let fresnel = 0.04 + 0.96 * pow(1.0 - ndv, 3.8);

    // -------------------------------------------------------------------------
    // Continuous directional light shift (replaces Pleamar's glitchy 2°-stepped
    // `shine: pointer` with smooth 32-bit floating-point 3D light tracking).
    // At rest (`hover_k = 0`) light sits at a clean overhead studio angle; as
    // the cursor glides across the frame, the light smoothly tilts toward it,
    // sweeping the rim highlight, end-cap catchlight, and opposite-side exit
    // echo organically with zero snapping or 180° flips.
    // -------------------------------------------------------------------------
    let center = s.size * 0.5;
    let rel_p = ptr_local - center;
    let z_tilt = max(80.0, length(s.size) * 0.28);
    let L_rest = normalize(vec3<f32>(-0.22, -0.82, 0.53));
    let L_move = normalize(vec3<f32>(rel_p.x * 1.25, rel_p.y * 1.4 - 22.0, z_tilt));
    let L_dir = normalize(mix(L_rest, L_move, hover_k * 0.94));
    let H_dir = normalize(L_dir + V);
    let ndh_dir = max(dot(N, H_dir), 0.0);

    // 2D rim direction facing the shifting light (and the opposite exit echo).
    let l2_len = max(length(L_dir.xy), 0.001);
    let l2 = L_dir.xy / l2_len;
    let facing = dot(n, l2);
    let rim_lit = pow(smoothstep(-0.10, 1.0, facing), 1.8);
    let rim_echo = pow(smoothstep(0.20, 1.0, -facing), 2.0) * 0.34;

    // Smooth positional falloff along the bar so the brightest part of the rim
    // travels right with the cursor's position across long straight edges.
    let ptr_along = exp(-pow(p_dist / max(95.0, s.size.x * 0.26), 2.0));
    let sweep_env = mix(0.62 + 0.38 * smoothstep(0.08, 0.72, abs(n.x)), 0.26 + 0.96 * ptr_along, hover_k);

    // Tight, glossy crystal specular from the shifting directional light.
    let spec_sharp = pow(ndh_dir, 46.0) * 0.72 * sweep_env;
    let spec_broad = pow(ndh_dir, 12.0) * 0.14 * sweep_env;

    // -------------------------------------------------------------------------
    // Slim bevel optics: razor-clean outer glass hairline, whisper-thin inner
    // shoulder, and delicate bottom-edge caustic
    // -------------------------------------------------------------------------
    let outer_rim = 1.0 - smoothstep(0.25, 1.35, depth);
    let inner_shoulder = exp(-pow((depth - 1.50) / 1.30, 2.0));

    // Subtle dark edge contrast (kept very light so it doesn't look puffy).
    let groove_band = exp(-pow((depth - 1.35) / 0.55, 2.0));
    let groove_weight = groove_band * mix(0.04, 0.12, light_mode) * (1.0 - 0.85 * grow) * (0.35 + 0.65 * max(n.y, 0.0));

    // Delicate internal bottom-rim caustic bounce (shifts subtly with light).
    let caustic_band = exp(-pow((depth - 1.15) / 1.35, 2.0));
    let caustic = (pow(smoothstep(0.05, 0.95, n.y), 2.0) * 0.14 + rim_echo * 0.55) * caustic_band * mix(1.0, 0.70, light_mode);

    // Localized cursor-proximate specular sparkle right along the bevel nearest
    // the pointer.
    let to_ptr = vec3<f32>(p_vec.x, p_vec.y, 38.0);
    let L_ptr = normalize(to_ptr);
    let H_ptr = normalize(L_ptr + V);
    let ndh_ptr = max(dot(N, H_ptr), 0.0);

    let ptr_prox = exp(-pow(p_dist / 92.0, 2.0)) * hover_k;
    let ptr_rim_prox = exp(-pow(p_dist / 128.0, 2.0)) * hover_k;
    let ptr_facing = smoothstep(-0.25, 0.95, dot(n, normalize(p_vec + vec2<f32>(0.0001, 0.0001))));
    let ptr_spec = pow(ndh_ptr, 42.0) * 0.62 * ptr_prox;
    let ptr_rim = outer_rim * (0.32 + 0.68 * ptr_facing) * ptr_rim_prox * 0.62;

    // -------------------------------------------------------------------------
    // Thin-film chromatic dispersion: shifts organically across the rim as the
    // light angle turns (cool cyan on one flank of the highlight, warm/accent
    // on the other — like real dispersive crystal glass).
    // -------------------------------------------------------------------------
    let side = n.x * l2.y - n.y * l2.x;
    let film_phase = side * 0.35 + (1.0 - ndv) * 0.90 + (rel_p.x / max(s.size.x, 1.0)) * 0.45 * hover_k;
    let prism = thin_film_spectrum(film_phase);
    let prism_mix = mix(prism, accent, 0.28);

    let pure_white = vec3<f32>(0.98, 0.99, 1.0);
    let rim_tint = mix(pure_white, prism_mix, disp_amt * (0.36 + 0.34 * smoothstep(0.10, 0.85, abs(side))));
    let caustic_tint = mix(pure_white, mix(prism, accent, 0.45), 0.45 + 0.35 * disp_amt);

    // Combine luminous glass layers cleanly along the thin chamfer.
    let rim_base = outer_rim * (0.07 + (0.48 * rim_lit * sweep_env + 0.18 * rim_echo) * (0.45 + 0.55 * fresnel));
    let light_sum =
        pure_white * (spec_sharp * (0.65 + 0.35 * outer_rim) + ptr_spec * 0.70 + dome_sheen + interior_ptr) +
        rim_tint * (rim_base + spec_broad * inner_shoulder + ptr_spec * 0.30 + ptr_rim) +
        caustic_tint * caustic;

    let lum_alpha = clamp(
        (spec_sharp * 0.78 + spec_broad * inner_shoulder * 0.80 + rim_base + caustic * 0.80 + ptr_spec * 0.90 + ptr_rim + dome_sheen + interior_ptr),
        0.0,
        1.0
    );

    // Blend subtle dark optical thickness groove beneath the bright rim.
    let dark_groove_col = select(vec3<f32>(0.02, 0.03, 0.05), vec3<f32>(0.10, 0.13, 0.18), light_mode > 0.5);
    let total_a = clamp(lum_alpha + groove_weight * (1.0 - lum_alpha), 0.0, 1.0);
    var out_rgb = vec3<f32>(1.0);
    if (total_a > 0.0005) {
        let lit_rgb = light_sum / max(lum_alpha, 0.001);
        out_rgb = mix(dark_groove_col, clamp(lit_rgb, vec3<f32>(0.0), vec3<f32>(1.0)), lum_alpha / total_a);
    }

    // Keep output alpha well below 1.0 so Pleamar's `wlr-screencopy` unblending
    // never amplifies 8-bit rounding error into rim speckles.
    let mode_scale = mix(1.0, 0.88, light_mode);
    let max_alpha = mix(0.54, 0.40, grow);
    let final_a = min(total_a * k * mode_scale, max_alpha) * here;
    return vec4<f32>(out_rgb, final_a);
}
