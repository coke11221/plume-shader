override shadows: bool = true;
// Surface PCF taps by preset: Lite 1 (engine bilinear), Balanced 4, High 5, Ultra 9.
override shadow_quality: i32 = select(select(select(4, 3, quality_preset == PRESET_HIGH), 2,
    quality_preset == PRESET_BALANCED), 1, quality_preset == PRESET_LITE);

fn shadow_edge_fade(clip_xy: vec2<f32>) -> f32 {
    // Horizon culls casters against the square before warping shadow texels.
    let edge = max(abs(clip_xy.x), abs(clip_xy.y));
    return smoothstep(0.88, 1.0, edge);
}

fn shadow_uv(clip_xy: vec2<f32>) -> vec2<f32> {
    return shadow_distort(clip_xy) * vec2<f32>(0.5, -0.5) + vec2<f32>(0.5);
}

fn shadow_fallback() -> f32 {
    // Long cast shadows are most likely to leave coverage when the sun is low.
    let low_sun = sun_presence() * (1.0 - smoothstep(0.14, 0.36, frame.sun_direction.y));
    return mix(1.0, 0.28, low_sun);
}

// The light uses an orthographic projection. Measure depth along its axis so the
// search follows the client's actual clip range and works for both sun and moon.
fn shadow_depth_scale() -> f32 {
    return max(abs((frame.shadow_view_proj * vec4<f32>(frame.light_direction, 0.0)).z), 0.00001);
}

// Four contiguous depth gathers give a tent-filtered distribution in world
// units. Filter the penetration lengths before calculating transmission.
fn leaf_depth_moments(depth: vec4<f32>, weight: vec4<f32>, z: f32,
                      scale: f32, chord: f32, margin: f32) -> vec2<f32> {
    let travel = max((vec4<f32>(z) - depth) / scale, vec4<f32>(0.0));
    let limit = vec4<f32>(chord + 0.02);
    let lit = weight * (1.0 - smoothstep(limit, limit + vec4<f32>(margin), travel));
    return vec2<f32>(dot(lit, vec4<f32>(1.0)), dot(lit, min(travel, vec4<f32>(chord))));
}

// Return incident coverage and the fraction of the chord in shadow. A leaf
// behind a gap in the opposite cutout sees much less tissue than one behind
// two opaque texels. Test the far boundary first to reject unrelated casters.
fn leaf_entry_sun(position: vec3<f32>, chord: f32) -> vec2<f32> {
    if !shadows || frame.has_shadow == 0u || frame.dimension != 0 { return vec2<f32>(0.0); }
    let clip = frame.shadow_view_proj * vec4<f32>(position, 1.0);
    let uv = shadow_uv(clip.xy);
    let fade = 1.0 - shadow_edge_fade(clip.xy);
    let depth_scale = shadow_depth_scale();
    let z = clip.z - (chord + 0.045) * depth_scale;
    if fade <= 0.0 || z <= 0.0 || clip.z >= 1.0
        || any(uv < vec2<f32>(0.002)) || any(uv > vec2<f32>(0.998)) { return vec2<f32>(0.0); }
    let pixel = uv * frame.shadow_resolution - 0.5;
    let f = fract(pixel);
    let centre = (floor(pixel) + 1.0) / frame.shadow_resolution;
    let a = vec2<f32>(1.0, 1.0) / frame.shadow_resolution;
    let b = vec2<f32>(a.x, -a.y);
    let x = vec4<f32>(1.0 - f.x, 2.0 - f.x, 1.0 + f.x, f.x) * 0.25;
    let y = vec4<f32>(1.0 - f.y, 2.0 - f.y, 1.0 + f.y, f.y) * 0.25;
    // Gather order is bottom left, bottom right, top right, top left.
    // Only the sampler's address mode is used, and the border is excluded above.
    let margin = 0.13 + 0.05 * chord;
    let m00 = leaf_depth_moments(textureGather(shadow_map, water_normal_sampler, centre - a),
        x.xyyx * y.yyxx, clip.z, depth_scale, chord, margin);
    let m10 = leaf_depth_moments(textureGather(shadow_map, water_normal_sampler, centre + b),
        x.zwwz * y.yyxx, clip.z, depth_scale, chord, margin);
    let m01 = leaf_depth_moments(textureGather(shadow_map, water_normal_sampler, centre - b),
        x.xyyx * y.wwzz, clip.z, depth_scale, chord, margin);
    let m11 = leaf_depth_moments(textureGather(shadow_map, water_normal_sampler, centre + a),
        x.zwwz * y.wwzz, clip.z, depth_scale, chord, margin);
    let moments = m00 + m10 + m01 + m11;
    return vec2<f32>(moments.x * fade, moments.y / max(moments.x * chord, 0.005));
}

fn penumbra_radius(gaps: vec4<f32>, texel: f32, slope: f32, quality: i32) -> f32 {
    // Ignore the receiver's own plane. A soft threshold avoids a hard jump as
    // the search starts to include an adjacent face or a single thin blade.
    let guard = texel * (2.5 + 8.0 * slope * slope);
    let weight = smoothstep(vec4<f32>(guard), vec4<f32>(guard * 2.0), gaps);
    let separation = dot(weight, min(gaps, vec4<f32>(18.0))) / max(dot(weight, vec4<f32>(1.0)), 1.0);
    let width = 0.017 * separation / texel;
    let limit = select(1.60, select(1.98, 2.85, quality >= 4), quality >= 3);
    return min(sqrt(0.36 + width * width), limit);
}

fn blocker_depths(uv: vec2<f32>) -> vec4<f32> {
    // Fixed in shadow space. No noise tied to screen pixels or frame number.
    let xy = uv * frame.shadow_resolution;
    return vec4<f32>(
        textureLoad(shadow_map, vec2<i32>(xy + vec2<f32>(1.75, 1.10)), 0),
        textureLoad(shadow_map, vec2<i32>(xy + vec2<f32>(-1.10, 1.75)), 0),
        textureLoad(shadow_map, vec2<i32>(xy + vec2<f32>(-1.75, -1.10)), 0),
        textureLoad(shadow_map, vec2<i32>(xy + vec2<f32>(1.10, -1.75)), 0));
}

// Keep the opaque visibility separate from the spectrum. Only direct light
// passes through the pane. Ambient light and nearby emitters retain their colour.
struct LightPath {
    visibility: f32,
    filter_rgb: vec3<f32>,
    water_length: f32,
    coverage: f32,
}

fn glass_spectrum(sample: vec4<f32>) -> vec3<f32> {
    // Colour includes the caster face's directional shade and AO. Divide out
    // that brightness so a clear window stays neutral even on its darker side.
    let peak = max(sample.r, max(sample.g, sample.b));
    let hue = sample.rgb / max(peak, 0.001);
    let saturation = 1.0 - min(hue.r, min(hue.g, hue.b));
    let stain = smoothstep(0.50, 0.79, saturation) * smoothstep(0.015, 0.25, sample.a);
    let spectrum = 0.92 * hue + 0.08 * sqrt(hue);
    let neutral = 1.0 - 0.45 * (1.0 - smoothstep(0.008, 0.025, peak))
        * smoothstep(0.12, 0.50, sample.a);
    return mix(vec3<f32>(neutral), spectrum * 0.97, 0.96 * stain);
}

fn pane_filter(texel: vec2<i32>, z: f32) -> vec3<f32> {
    let sample = textureLoad(shadow_color, texel, 0);
    if sample.a >= 0.995 || textureLoad(shadow_map_translucent, texel, 0) >= z {
        return vec3<f32>(1.0);
    }
    return glass_spectrum(sample);
}

fn transmitted_light(p: vec3<f32>) -> vec4<f32> {
    let clear_path = vec4<f32>(1.0, 1.0, 1.0, 0.0);
    // The combined depth includes solid geometry. A positive difference
    // from the solid comparison isolates the nearest translucent caster.
    let both = textureSampleCompareLevel(shadow_map_translucent, shadow_sampler, p.xy, p.z);
    if both >= 1.0 { return clear_path; }
    let solid = textureSampleCompareLevel(shadow_map, shadow_sampler, p.xy, p.z);
    let fraction = max(solid - both, 0.0) / max(solid, 0.001);
    if fraction <= 0.0 { return clear_path; }
    let xy = p.xy * frame.shadow_resolution;
    let texel = vec2<i32>(xy);
    let sample = textureLoad(shadow_color, texel, 0);
    if sample.a >= 0.995 && any(sample.rgb < vec3<f32>(0.999)) {
        // Fluid alpha is reserved by Horizon. Never treat a blue river as glass.
        let depth = textureLoad(shadow_map_translucent, texel, 0);
        let travel = max(p.z - depth, 0.0) / shadow_depth_scale();
        return vec4<f32>(1.0, 1.0, 1.0, travel * fraction);
    }
    // Filter the result of the depth and material tests. Interpolating raw
    // alpha or depth first would invent panes at glass/water boundaries.
    let origin = vec2<i32>(xy - 0.5);
    let f = fract(xy - 0.5);
    let top = mix(pane_filter(origin, p.z), pane_filter(origin + vec2<i32>(1, 0), p.z), f.x);
    let bottom = mix(pane_filter(origin + vec2<i32>(0, 1), p.z),
                     pane_filter(origin + vec2<i32>(1, 1), p.z), f.x);
    return vec4<f32>(mix(top, bottom, f.y), 0.0);
}

// Resolve shadows once for the material, independently of the shaft samples.
fn surface_light_path(position: vec3<f32>, normal: vec3<f32>) -> LightPath {
    let clear_path = LightPath(1.0, vec3<f32>(1.0), 0.0, 0.0);
    if !shadows || frame.has_shadow == 0u || frame.dimension != 0 {
        return clear_path;
    }
    // Keep ground receivers tight to plant stems and walls; apply larger grazing clearance
    // only on steep/vertical block sides where PCF taps otherwise self-shadow.
    let radius = length(position.xz) / max(frame.shadow_distance, 1.0);
    let texel_world = max(frame.shadow_center_texel, 0.005) * (1.0 + radius * 3.0);
    let ndl = dot(normal, frame.light_direction);
    let slope = 1.0 - abs(ndl);
    let vertical = 1.0 - abs(normal.y);
    let away = 1.0 - max(ndl, 0.0);
    let normal_scale = mix(0.26 + 0.36 * slope, 0.75 + 1.50 * slope, vertical);
    let sun_pullback = vertical * (0.35 + 1.25 * away);
    let offset = normal * (texel_world * normal_scale)
        + frame.light_direction * (texel_world * sun_pullback);
    let clip = frame.shadow_view_proj * vec4<f32>(position + offset, 1.0);
    let edge_fade = shadow_edge_fade(clip.xy);
    let outside = LightPath(shadow_fallback(), vec3<f32>(1.0), 0.0, 0.0);
    if edge_fade >= 1.0 || clip.z >= 1.0 { return outside; }
    if clip.z <= 0.0 { return clear_path; }
    let p = vec3<f32>(shadow_uv(clip.xy), clip.z);
    let margin = 3.5 / max(frame.shadow_resolution, 1.0);
    if any(p.xy <= vec2<f32>(margin)) || any(p.xy >= vec2<f32>(1.0 - margin)) {
        return outside;
    }
    // Distance-based PCF LOD: full soft filtering up close (<38 blocks), stepping down
    // across mid-range (38..76 blocks) to 1-tap hardware 2x2 PCF beyond 76 blocks where
    // shadow texels already cover a larger area.
    let dist_sq = dot(position, position);
    var effective_quality = shadow_quality;
    if dist_sq > 5776.0 {
        effective_quality = 1;
    } else if dist_sq > 1444.0 {
        effective_quality = select(1, 2, shadow_quality >= 3);
    }
    let pcf = select(0.5, select(0.95, select(1.15, 1.45, effective_quality >= 4), effective_quality >= 3), effective_quality >= 2);
    let texel_scale = clamp(frame.shadow_center_texel / 0.031, 0.5, 4.0);
    let wall_bias = vertical * (0.00006 + 0.00080 * slope * slope) * (0.65 + 0.35 * pcf) * texel_scale;
    var z = p.z - (0.00009 + wall_bias);
    var radius_px = 1.0;
    if effective_quality >= 2 && dist_sq < 1444.0 {
        // The distortion stretches a texel with distance from the light axis.
        let k = frame.shadow_distortion;
        let warp = 1.0 + k * length(clip.xy) / max(1.0 - k, 0.01);
        let texel = max(frame.shadow_center_texel * warp, 0.005);
        let depth_scale = shadow_depth_scale();
        let gaps = (vec4<f32>(z) - blocker_depths(p.xy)) / depth_scale;
        let blend = 1.0 - smoothstep(784.0, 1444.0, dist_sq);
        radius_px = mix(1.0, penumbra_radius(gaps, texel, slope, effective_quality), blend);
        // Increase grazing clearance only for widened kernels, never at contact.
        z -= max(radius_px - 1.0, 0.0) * texel * depth_scale * slope / max(abs(ndl), 0.12);
    }
    let step_uv = radius_px / max(frame.shadow_resolution, 1.0);
    var lit = 0.0;
    var count = 1.0;
    if effective_quality == 2 {
        let diag = step_uv * 0.70;
        lit = textureSampleCompareLevel(shadow_map, shadow_sampler, p.xy + vec2<f32>(diag, diag), z)
            + textureSampleCompareLevel(shadow_map, shadow_sampler, p.xy + vec2<f32>(-diag, diag), z)
            + textureSampleCompareLevel(shadow_map, shadow_sampler, p.xy + vec2<f32>(diag, -diag), z)
            + textureSampleCompareLevel(shadow_map, shadow_sampler, p.xy - vec2<f32>(diag, diag), z);
        count = 4.0;
    } else {
        lit = textureSampleCompareLevel(shadow_map, shadow_sampler, p.xy, z);
        if effective_quality >= 3 {
            let a = vec2<f32>(0.90, 0.38) * step_uv;
            let b = vec2<f32>(-a.y, a.x);
            lit += textureSampleCompareLevel(shadow_map, shadow_sampler, p.xy + a, z);
            lit += textureSampleCompareLevel(shadow_map, shadow_sampler, p.xy - a, z);
            lit += textureSampleCompareLevel(shadow_map, shadow_sampler, p.xy + b, z);
            lit += textureSampleCompareLevel(shadow_map, shadow_sampler, p.xy - b, z);
            count = 5.0;
        }
        if effective_quality >= 4 {
            let a = vec2<f32>(0.30, 0.73) * step_uv;
            let b = vec2<f32>(-a.y, a.x);
            lit += textureSampleCompareLevel(shadow_map, shadow_sampler, p.xy + a, z);
            lit += textureSampleCompareLevel(shadow_map, shadow_sampler, p.xy - a, z);
            lit += textureSampleCompareLevel(shadow_map, shadow_sampler, p.xy + b, z);
            lit += textureSampleCompareLevel(shadow_map, shadow_sampler, p.xy - b, z);
            count = 9.0;
        }
    }
    let visibility = mix(lit / count, outside.visibility, edge_fade);
    if lit <= 0.0 || shadow_quality == 1 {
        return LightPath(visibility, vec3<f32>(1.0), 0.0, 1.0 - edge_fade);
    }
    let path = transmitted_light(vec3<f32>(p.xy, z));
    return LightPath(visibility, mix(path.rgb, vec3<f32>(1.0), edge_fade),
        path.a * (1.0 - edge_fade), 1.0 - edge_fade);
}
