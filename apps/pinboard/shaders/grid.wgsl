// Infinite pan-and-zoom dot grid for Pinboard.
//
// Values passed from the scene:
//   s.a.x = pan_x            (screen px of world origin X)
//   s.a.y = pan_y            (screen px of world origin Y)
//   s.a.z = zoom             (screen px per world px)
//   s.a.w = transparent_mode (0 = Matte opaque canvas + light dots,
//                             1 = Transparent overlay with subtle black dots)
//   s.color  = canvas background colour (used when transparent_mode == 0)
//   s.color2 = dot colour (used when transparent_mode == 0)
//
// Reads neither s.time nor s.pointer so Pleamar paints only when the camera,
// appearance, or window size changes.

fn grid_dot(world: vec2<f32>, step: f32, zoom: f32, radius: f32, aa: f32) -> f32 {
    let nearest = round(world / step) * step;
    let d_px = length(world - nearest) * zoom;
    return 1.0 - smoothstep(radius - aa, radius + aa, d_px);
}

fn shade(s: Shader) -> vec4<f32> {
    let pan = vec2<f32>(s.a.x, s.a.y);
    let zoom = max(s.a.z, 0.001);
    let world = (s.pos - pan) / zoom;
    let aa = 0.55 / max(s.scale, 1.0);

    // Two-level adaptive grid (factor of 4 between levels) keeping screen-space
    // spacing roughly between 18 px and 144 px across any zoom factor.
    let raw = log2(1.0 / zoom) * 0.5;
    let lvl = floor(raw);
    let frac = raw - lvl;

    let step0 = 36.0 * pow(4.0, lvl);
    let step1 = step0 * 4.0;

    let d0 = grid_dot(world, step0, zoom, 0.65, aa) * (1.0 - frac) * 0.55;
    let d1 = grid_dot(world, step1, zoom, 0.85, aa) * (0.45 + 0.55 * frac);

    // Subtle world-origin marker at (0, 0) so resetting to origin has an anchor.
    let orig_px = length(world) * zoom;
    let orig_ring = (1.0 - smoothstep(2.4, 3.2, orig_px)) * smoothstep(1.2, 1.8, orig_px) * 0.65;

    let k = clamp(max(max(d0, d1), orig_ring), 0.0, 1.0);

    if (s.a.w > 0.5) {
        // Overlay mode for Liquid Glass / Clear: crisp black dots with a
        // whisper-thin light etched rim so they read cleanly over both bright
        // windows and dark frosted glass, while staying 100% transparent between dots.
        let r0 = 0.85;
        let r1 = 1.05;
        let core0 = grid_dot(world, step0, zoom, r0, aa) * (1.0 - frac) * 0.70;
        let core1 = grid_dot(world, step1, zoom, r1, aa) * (0.55 + 0.45 * frac);
        let core = clamp(max(max(core0, core1), orig_ring), 0.0, 1.0);

        let halo0 = grid_dot(world, step0, zoom, r0 + 0.85, aa) * (1.0 - frac) * 0.65;
        let halo1 = grid_dot(world, step1, zoom, r1 + 0.85, aa) * (0.55 + 0.45 * frac);
        let halo = clamp(max(halo0, halo1) - core, 0.0, 1.0);

        let dark_a = core * 0.78;
        let rim_a = halo * 0.22;
        let out_a = clamp(dark_a + rim_a, 0.0, 1.0);
        if (out_a < 0.001) {
            return vec4<f32>(0.0, 0.0, 0.0, 0.0);
        }
        // Straight-alpha colour: black in core, soft white in the 1px etched rim.
        let lum = rim_a / out_a;
        return vec4<f32>(lum, lum, lum, out_a);
    }

    let rgb = mix(s.color.rgb, s.color2.rgb, k);
    return vec4<f32>(rgb, s.color.a);
}
