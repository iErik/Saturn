// Physical Liquid Glass rim & bevel shader for the Control Bar, Toolbar,
// Control Center, Notification surfaces, Settings, Snap, and Pinboard.
//
// Computes a continuous, sub-pixel smooth signed distance field and analytic
// surface normal from the exact glass silhouette (`inside`), then shades one
// unified curved 3D glass slab with zero inner seam:
//   * crisp Fresnel hairline catchlight + curved end-cap reflections
//   * silky optical bevel meniscus / light-guide shoulder (smoothly windowed)
//   * internal bottom-rim caustic bounce (transmitted light exiting the slab)
//   * delicate thin-film chromatic dispersion concentrated along grazing curves
//   * continuous full-surface curved crystal crown sheen
//   * silky, continuous pointer-tracking specular reflection (no 2° stepping)
//
// NOTE: Keep this shader silhouette-only (no backdrop-sampling helpers);
// Pleamar enables `wlr-screencopy` capture on any scene declaring a shader
// that samples the backdrop, which would break `kind: window` scenes
// (`settings.plm`, `use_lens: false`).
//
// Parameters (values passed via `shader: rim_light, ...`):
//   s.a.x        overall strength (0..~1.4, from Skin's edge_amt)
//   s.a.y        light mode (0 = dark, 1 = light)
//   s.a.z        panel expansion (0 = closed pill, 1 = Control Center / window)
//   s.a.w        smooth pointer hover presence (0..1 spring)
//   s.b.x,y      pointer position in group-local logical pixels (`cursor - origin`)
//   s.b.z        packed 6-bit/channel accent RGB (`r + g*64 + b*4096`)
//   s.b.w        prismatic dispersion strength (0..~1.8)

fn unpack_accent(packed: f32) -> vec3<f32> {
    let p = max(packed, 0.0);
    let r = floor(p % 64.0) / 63.0;
    let g = floor((p / 64.0) % 64.0) / 63.0;
    let b = floor((p / 4096.0) % 64.0) / 63.0;
    return clamp(vec3<f32>(r, g, b), vec3<f32>(0.0), vec3<f32>(1.0));
}

fn thin_film_spectrum(phase: f32) -> vec3<f32> {
    // Refined dispersive crystal spectrum: cool ice-cyan -> periwinkle -> rose-gold.
    let t = phase * 6.2831853;
    return clamp(
        vec3<f32>(0.62) + vec3<f32>(0.38) * cos(t + vec3<f32>(0.15, 2.20, 4.10)),
        vec3<f32>(0.0),
        vec3<f32>(1.0)
    );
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

    // Normalized refraction/sculpting factor (0 at minimum, 1 at maximum).
    let ref_t = clamp((k - 0.15) / 1.25, 0.0, 1.0);
    // Smooth optical bevel reach: wide enough for a silky, boundary-free
    // chamfer decay, narrow enough to never crowd compact 44px pills.
    let bevel_w = mix(3.4, mix(7.2, 8.4, grow), ref_t);

    // Continuous curved-glass volume sheen across the whole slab so the
    // interior reads as one coherent curved crystal lens.
    let y_norm = clamp(s.pos.y / max(s.size.y, 1.0), 0.0, 1.0);
    let upper_crown = exp(-pow(y_norm / 0.34, 2.0)) * mix(0.052, 0.024, grow) * (0.45 + 0.55 * ref_t);
    let lower_lift = exp(-pow((1.0 - y_norm) / 0.22, 2.0)) * mix(0.014, 0.006, grow) * ref_t;
    let dome_sheen = (upper_crown + lower_lift) * mix(1.0, 1.20, light_mode);

    // Subtle localized glass sheen gliding beneath the pointer.
    let p_vec = ptr_local - s.pos;
    let p_dist = length(p_vec);
    let ptr_soft = exp(-pow(p_dist / 98.0, 2.0)) * hover_k;
    let interior_ptr = ptr_soft * mix(0.032, 0.018, grow);

    // Fast early-out for deep interior pixels: check 8 directions past `bevel_w`
    // (1.10x margin prevents missing angled corners between 45° rays).
    let probe_r = bevel_w * 1.10;
    var near_edge = false;
    for (var j = 0; j < 8; j++) {
        let ang = f32(j) * 0.78539816;
        let d = vec2<f32>(cos(ang), sin(ang));
        if (inside(s, s.pos + d * probe_r).a < 0.99) {
            near_edge = true;
            break;
        }
    }

    let pure_white = vec3<f32>(0.98, 0.99, 1.0);
    let mode_scale = mix(1.0, 0.92, light_mode);
    let max_alpha = mix(0.58, 0.44, grow);

    if (!near_edge) {
        let base_a = min((dome_sheen + interior_ptr) * k * mode_scale, max_alpha) * here;
        let base_col = mix(pure_white, mix(pure_white, accent, 0.24), ptr_soft);
        return vec4<f32>(base_col, clamp(base_a, 0.0, 1.0));
    }

    // -------------------------------------------------------------------------
    // Pass 1: Coarse outward normal & tight radial bracket for the boundary
    // -------------------------------------------------------------------------
    var radii = array<f32, 4>(bevel_w * 0.22, bevel_w * 0.46, bevel_w * 0.76, probe_r);
    var r_lo = 0.0;
    var r_hi = probe_r;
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
        let base_a = min((dome_sheen + interior_ptr) * k * mode_scale, max_alpha) * here;
        return vec4<f32>(pure_white, clamp(base_a, 0.0, 1.0));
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
        n = normalize(mix(n, normalize(grad), 0.84));
    }

    // Smooth window guarantees C1-continuous zero-crossing before `bevel_w`
    // so no boundary can ever appear where the bevel meets the interior.
    let u = clamp(depth / bevel_w, 0.0, 1.0);
    let bevel_env = 1.0 - smoothstep(0.62, 1.0, u);

    // -------------------------------------------------------------------------
    // True 3D curved glass chamfer normal N & Schlick Fresnel
    // -------------------------------------------------------------------------
    let tilt = pow(1.0 - u, 2.5);
    let nz = sqrt(max(0.002, 1.0 - tilt * tilt * 0.96));
    let N = normalize(vec3<f32>(n.x * tilt, n.y * tilt, nz));
    let V = vec3<f32>(0.0, 0.0, 1.0);

    let ndv = max(N.z, 0.0);
    let fresnel = 0.04 + 0.96 * pow(1.0 - ndv, 3.6);

    // -------------------------------------------------------------------------
    // Continuous directional studio light + fluid cursor tracking (replaces
    // Pleamar's 2°-stepped `shine: pointer` with smooth floating-point 3D light)
    // -------------------------------------------------------------------------
    let center = s.size * 0.5;
    let rel_p = ptr_local - center;
    let z_tilt = max(84.0, length(s.size) * 0.28);
    let L_rest = normalize(vec3<f32>(-0.24, -0.82, 0.52));
    let L_move = normalize(vec3<f32>(rel_p.x * 1.25, rel_p.y * 1.4 - 22.0, z_tilt));
    let L_dir = normalize(mix(L_rest, L_move, hover_k * 0.94));
    let H_dir = normalize(L_dir + V);
    let ndh_dir = max(dot(N, H_dir), 0.0);

    let l2_len = max(length(L_dir.xy), 0.001);
    let l2 = L_dir.xy / l2_len;
    let facing = dot(n, l2);
    let rim_lit = pow(smoothstep(-0.14, 1.0, facing), 1.65);
    let rim_echo = pow(smoothstep(0.16, 1.0, -facing), 1.85) * 0.40;
    // Curved end-caps and rounded corners catch slightly more grazing light.
    let corner_arc = smoothstep(0.10, 0.78, abs(n.x));

    let ptr_along = exp(-pow(p_dist / max(96.0, s.size.x * 0.26), 2.0));
    let sweep_env = mix(0.66 + 0.34 * corner_arc, 0.26 + 0.96 * ptr_along, hover_k);

    // Crisp crystal specular + silky broad bevel sheen.
    let spec_sharp = pow(ndh_dir, 48.0) * 0.78 * sweep_env * bevel_env;
    let spec_broad = pow(ndh_dir, 10.0) * 0.19 * sweep_env * bevel_env;

    // -------------------------------------------------------------------------
    // Multi-scale physical glass rim optics:
    //   1. Precision outer hairline (0..1.35 px)
    //   2. Soft internal meniscus / light-guide shoulder (smooth Gaussian tail)
    //   3. Transmitted bottom-rim caustic bounce
    //   4. Whisper-thin optical edge contrast (keeps glass crisp on bright bg)
    // -------------------------------------------------------------------------
    let outer_rim = 1.0 - smoothstep(0.22, 1.38, depth);
    let meniscus = exp(-pow((depth - 1.45) / mix(1.5, 2.3, ref_t), 2.0)) * bevel_env;

    // Subtle dark optical edge contrast (stronger and more even in light mode
    // so the glass silhouette stays razor-crisp against bright wallpapers).
    let unlit_bias = mix(0.28 + 0.72 * smoothstep(-0.15, 0.85, -facing), 0.46 + 0.54 * smoothstep(-0.25, 0.85, -facing), light_mode);
    let edge_shadow_band = (1.0 - smoothstep(0.0, 1.55, depth)) * unlit_bias;
    let groove_weight = edge_shadow_band * mix(0.06, 0.24, light_mode) * (1.0 - 0.30 * grow);

    // Transmitted internal caustic glow along the lower/opposite bevel.
    let caustic_band = exp(-pow((depth - 1.30) / mix(1.4, 2.1, ref_t), 2.0)) * bevel_env;
    let caustic = (pow(smoothstep(0.05, 0.95, n.y), 1.9) * 0.16 + rim_echo * 0.56) * caustic_band * mix(1.0, 0.72, light_mode);

    // Localized cursor-proximate specular sparkle right along the nearest bevel.
    let to_ptr = vec3<f32>(p_vec.x, p_vec.y, 38.0);
    let L_ptr = normalize(to_ptr);
    let H_ptr = normalize(L_ptr + V);
    let ndh_ptr = max(dot(N, H_ptr), 0.0);

    let ptr_prox = exp(-pow(p_dist / 92.0, 2.0)) * hover_k;
    let ptr_rim_prox = exp(-pow(p_dist / 132.0, 2.0)) * hover_k;
    let ptr_facing = smoothstep(-0.25, 0.95, dot(n, normalize(p_vec + vec2<f32>(0.0001, 0.0001))));
    let ptr_spec = pow(ndh_ptr, 42.0) * 0.65 * ptr_prox * bevel_env;
    let ptr_rim = outer_rim * (0.34 + 0.66 * ptr_facing) * ptr_rim_prox * 0.65;

    // -------------------------------------------------------------------------
    // Delicate thin-film chromatic dispersion along grazing curves & corners
    // -------------------------------------------------------------------------
    let side = n.x * l2.y - n.y * l2.x;
    let corner_prism = smoothstep(0.08, 0.85, abs(side)) * (0.55 + 0.45 * corner_arc);
    let film_phase = side * 0.38 + (1.0 - ndv) * 0.88 + (rel_p.x / max(s.size.x, 1.0)) * 0.45 * hover_k;
    let prism = thin_film_spectrum(film_phase);
    let prism_mix = mix(prism, accent, 0.25);

    let disp_k = clamp(disp_amt * 0.55, 0.0, 1.0);
    let rim_tint = mix(pure_white, prism_mix, disp_k * (0.28 + 0.48 * corner_prism));
    let caustic_tint = mix(pure_white, mix(prism, accent, 0.40), 0.35 + 0.45 * disp_k);

    // Combine luminous glass layers cleanly with zero hard inner edge.
    let rim_base = outer_rim * (0.09 + (0.54 * rim_lit * sweep_env + 0.20 * rim_echo) * (0.42 + 0.58 * fresnel));
    let shoulder_glow = meniscus * (0.07 * rim_lit * sweep_env + spec_broad * 1.15);

    let light_sum =
        pure_white * (spec_sharp * (0.68 + 0.32 * outer_rim) + ptr_spec * 0.70 + dome_sheen + interior_ptr) +
        rim_tint * (rim_base + shoulder_glow + ptr_spec * 0.30 + ptr_rim) +
        caustic_tint * caustic;

    let lum_alpha = clamp(
        (spec_sharp * 0.82 + shoulder_glow * 0.88 + rim_base + caustic * 0.82 + ptr_spec * 0.90 + ptr_rim + dome_sheen + interior_ptr),
        0.0,
        1.0
    );

    let dark_edge_col = select(vec3<f32>(0.02, 0.03, 0.05), vec3<f32>(0.12, 0.16, 0.24), light_mode > 0.5);
    let total_a = clamp(lum_alpha + groove_weight * (1.0 - lum_alpha), 0.0, 1.0);
    var out_rgb = pure_white;
    if (total_a > 0.0005) {
        let lit_rgb = light_sum / max(lum_alpha, 0.001);
        out_rgb = mix(dark_edge_col, clamp(lit_rgb, vec3<f32>(0.0), vec3<f32>(1.0)), lum_alpha / total_a);
    }

    // Keep output alpha well below 1.0 so Pleamar's `wlr-screencopy` unblending
    // never amplifies 8-bit rounding error into rim speckles.
    let final_a = min(total_a * k * mode_scale, max_alpha) * here;
    return vec4<f32>(out_rgb, final_a);
}
