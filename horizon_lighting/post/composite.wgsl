override bloom_strength: f32 = select(0.0, 0.40, quality_preset >= PRESET_BALANCED);
override surface_reflections: bool = quality_preset >= PRESET_BALANCED;
override underwater_shafts: f32 = 2.0;
override contact_ao: bool = quality_preset >= PRESET_BALANCED;

// Metadata carries solar bloom rather than separate ambient/direct radiance.
// Conservatively protect faces oriented toward the sun and bright solar highlights.
fn contact_ambient_fraction(normal: vec3<f32>, data: f32) -> f32 {
    let solar = f32((surface_data_bits(data) >> 24u) & 31u) / 30.0;
    let daylight = smoothstep(-0.04, 0.16, frame.sun_direction.y) * (1.0 - 0.65 * frame.rain);
    let incidence = max(dot(normal, frame.sun_direction), 0.0);
    return (1.0 - 0.78 * daylight * smoothstep(0.0, 0.65, incidence)) * (1.0 - 0.85 * solar);
}

fn upsample_contact_ao_cached(uv: vec2<f32>, distance: f32, receiver: SurfaceData) -> f32 {
    if !contact_ao || frame.dimension != 0 || frame.eye_in != 0u || distance >= 26.0
        || !receiver.present || !receives_contact_ao(receiver.data) || receiver.smoothness > 0.80 {
        return 0.0;
    }
    let size = vec2<f32>(textureDimensions(contact_occlusion));
    let pixel = uv * size - 0.5;
    let base = floor(pixel);
    let fraction = fract(pixel);
    var contact = 0.0;
    var total = 0.0;
    for (var y = 0; y < 2; y++) {
        for (var x = 0; x < 2; x++) {
            let offset = vec2<f32>(f32(x), f32(y));
            let tap = vec2<i32>(clamp(base + offset, vec2<f32>(0.0), size - 1.0));
            let sample = textureLoad(contact_occlusion, tap, 0);
            if sample.w <= 0.0 { continue; }
            // The AO buffer stores axis-aligned terrain normal IDs; reject cross-face
            // reconstruction at stair lips and wall/floor junctions.
            var axis = vec3<f32>(0.0);
            if sample.z == 1.0 { axis.x = -1.0; }
            if sample.z == 2.0 { axis.x = 1.0; }
            if sample.z == 3.0 { axis.y = -1.0; }
            if sample.z == 4.0 { axis.y = 1.0; }
            if sample.z == 5.0 { axis.z = -1.0; }
            if sample.z == 6.0 { axis.z = 1.0; }
            if sample.z > 0.0 && dot(axis, receiver.normal) < 0.95 { continue; }
            let spatial = mix(1.0 - fraction, fraction, offset);
            let depth_weight = 1.0 - smoothstep(0.04, 0.22 + 0.018 * distance, abs(sample.y - distance));
            let weight = spatial.x * spatial.y * depth_weight;
            contact += sample.x * weight;
            total += weight;
        }
    }
    return contact / max(total, 0.35);
}

fn apply_air_shafts_headroom(colour: vec3<f32>, scattering: vec3<f32>, strength: f32, headroom: f32) -> vec3<f32> {
    let luma = vec3<f32>(0.2126, 0.7152, 0.0722);
    let haze = mix(vec3<f32>(dot(scattering, luma)), scattering, 0.80);
    let peak = max(haze.r, max(haze.g, haze.b));
    let shoulder = (0.0165 + 0.070 * dot(max(colour, vec3<f32>(0.0)), luma)) * headroom;
    // Soft toe keeps dim background air and shadow gaps crystal clear while bright shafts shine cleanly.
    let contrast = peak / (peak + 0.032);
    return colour + haze * contrast * (shoulder / (shoulder + peak)) * (2.0 * strength);
}

fn apply_air_shafts(colour: vec3<f32>, scattering: vec3<f32>, strength: f32) -> vec3<f32> {
    return apply_air_shafts_headroom(colour, scattering, strength, 1.0);
}

fn distance_at_uv(uv: vec2<f32>) -> f32 {
    let d = depth_at(uv);
    if d == 0.0 { return max(frame.far, 1024.0); }
    return length(view_position(uv, d));
}

fn ray_distance_clamped(view_zero: vec4<f32>, view_dz: vec4<f32>, depth: f32, reach: f32) -> f32 {
    if depth <= 0.0 { return reach; }
    let view = view_zero + view_dz * depth;
    return min(length(view.xyz) / max(abs(view.w), 0.000001), reach);
}

fn upsample_atmosphere(uv: vec2<f32>, depth: f32, air_shafts: bool) -> vec3<f32> {
    let size = vec2<f32>(textureDimensions(atmosphere));
    let reach = atmosphere_reach(!air_shafts);
    let clip_zero = vec4<f32>(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0, 0.0, 1.0);
    let view_zero = frame.projection_inverse * clip_zero;
    let view_dz = frame.projection_inverse[2];
    let here = ray_distance_clamped(view_zero, view_dz, depth, reach);

    // Fast path for flat/smooth-slope regions (~85% of the frame: sky, open water, ground):
    // 4 corner depth checks around the center + 4 hardware-bilinear taps at 2x2 quad centers
    // average all 16 phases of the 4x4 Bayer matrix with identical weight (zero grain).
    let p = uv * size;
    let box_min = clamp(floor(p - 1.5), vec2<f32>(0.0), max(size - 4.0, vec2<f32>(0.0)));
    let ray_len = length(view_zero.xyz);
    let straight_z = dot(view_dz.xyz, view_dz.xyz) < 0.000001;
    let c00 = (box_min + vec2<f32>(0.5, 0.5)) / size;
    let c10 = (box_min + vec2<f32>(3.5, 0.5)) / size;
    let c01 = (box_min + vec2<f32>(0.5, 3.5)) / size;
    let c11 = (box_min + vec2<f32>(3.5, 3.5)) / size;
    let d00 = ray_distance_clamped(view_zero, view_dz, depth_at(c00), reach);
    let d10 = ray_distance_clamped(view_zero, view_dz, depth_at(c10), reach);
    let d01 = ray_distance_clamped(view_zero, view_dz, depth_at(c01), reach);
    let d11 = ray_distance_clamped(view_zero, view_dz, depth_at(c11), reach);
    let min_d = min(here, min(min(d00, d10), min(d01, d11)));
    let max_d = max(here, max(max(d00, d10), max(d01, d11)));
    let flat_limit = max(0.45, min_d * 0.07);
    if max_d - min_d <= flat_limit {
        let q00 = (box_min + vec2<f32>(1.0, 1.0)) / size;
        let q10 = (box_min + vec2<f32>(3.0, 1.0)) / size;
        let q01 = (box_min + vec2<f32>(1.0, 3.0)) / size;
        let q11 = (box_min + vec2<f32>(3.0, 3.0)) / size;
        return 0.25 * (
            textureSampleLevel(atmosphere, linear_sampler, q00, 0.0).rgb
            + textureSampleLevel(atmosphere, linear_sampler, q10, 0.0).rgb
            + textureSampleLevel(atmosphere, linear_sampler, q01, 0.0).rgb
            + textureSampleLevel(atmosphere, linear_sampler, q11, 0.0).rgb
        );
    }

    // Depth-edge path: Lite uses a 4-tap Bayer-balanced subset (exact 0.5 mean);
    // Balanced/High/Ultra use an 8-tap Bayer-balanced subset (exact 0.5 mean across all
    // 4 rows, columns, and phase quartiles) for 2x lower tree-edge bandwidth than 16 taps.
    let lite_edges = quality_preset == PRESET_LITE;
    var colour = vec3<f32>(0.0);
    var total = 0.0;
    var fallback_colour = vec3<f32>(0.0);
    var fallback_total = 0.0;
    for (var y = 0; y < 4; y++) {
        for (var x = 0; x < 4; x++) {
            if lite_edges {
                if !((y == 0 || y == 3) && (x == 0 || x == 3)) { continue; }
            } else if !(((y == 0 || y == 3) && x < 2) || ((y == 1 || y == 2) && x >= 2)) {
                continue;
            }
            let tap = clamp(box_min + vec2<f32>(f32(x), f32(y)), vec2<f32>(0.0), size - 1.0);
            let tap_uv = (tap + 0.5) / size;
            let raw_d = depth_at(tap_uv);
            var tap_dist = reach;
            if raw_d > 0.0 {
                if straight_z {
                    tap_dist = min(ray_len / max(abs(view_zero.w + view_dz.w * raw_d), 0.000001), reach);
                } else {
                    tap_dist = ray_distance_clamped(view_zero, view_dz, raw_d, reach);
                }
            }
            let sample_rgb = textureSampleLevel(atmosphere, nearest_sampler, tap_uv, 0.0).rgb;
            let delta = abs(tap_dist - here);
            let sigma = max(1.5, min(here, tap_dist) * 0.14);
            let weight = exp(-delta / sigma);
            colour += sample_rgb * weight;
            total += weight;

            // Path-length-scaled fallback for 1px geometry (bamboo stalks, distant leaves, vines)
            // whose depth falls between half-res depth taps: prevents both near-edge halos and black dropouts.
            let path_scale = min(here / max(tap_dist, 0.5), 1.0);
            fallback_colour += sample_rgb * path_scale;
            fallback_total += 1.0;
        }
    }
    let bilateral = colour / max(total, 0.0001);
    let fallback = fallback_colour / max(fallback_total, 0.0001);
    let support = smoothstep(select(0.08, 0.04, lite_edges), select(0.75, 0.38, lite_edges), total);
    return mix(fallback, bilateral, support);
}

fn upsample_reflection_cached(uv: vec2<f32>, position: vec3<f32>, here: f32,
                              full_size: vec2<i32>, receiver: SurfaceData) -> vec3<f32> {
    if !receiver.present || receiver.smoothness <= 0.0 {
        return vec3<f32>(0.0);
    }
    let size = vec2<f32>(textureDimensions(surface_reflection));
    let pixel = uv * size - 0.5;
    let base = floor(pixel);
    let fraction = fract(pixel);
    var colour = vec3<f32>(0.0);
    var total = 0.0;
    for (var y = 0; y < 2; y++) {
        for (var x = 0; x < 2; x++) {
            let offset = vec2<f32>(f32(x), f32(y));
            let tap_uv = clamp((base + offset + 0.5) / size, 0.5 / size, 1.0 - 0.5 / size);
            let sample_surface = surface_at(clamp(vec2<i32>(tap_uv * vec2<f32>(full_size)), vec2<i32>(0), full_size - 1));
            if !sample_surface.present || sample_surface.smoothness <= 0.0
                || dot(receiver.normal, sample_surface.normal) < 0.95
                || abs(receiver.smoothness - sample_surface.smoothness) > 0.04 { continue; }
            let delta = abs(distance_at_uv(tap_uv) - here);
            let spatial = mix(1.0 - fraction, fraction, offset);
            let weight = spatial.x * spatial.y * exp(-delta / max(0.15, here * 0.01));
            colour += textureSampleLevel(surface_reflection, nearest_sampler, tap_uv, 0.0).rgb * weight;
            total += weight;
        }
    }
    let view = safe_direction(-position);
    let fresnel = fresnel_schlick(decode_f0(receiver.data), max(dot(view, receiver.normal), 0.0));
    let visibility = surface_visibility(position);
    return colour / max(total, 0.0001) * fresnel * receiver.smoothness * receiver.smoothness
        * surface_gloss_strength() * visibility;
}

fn lit_foliage(surface: SurfaceData) -> bool {
    let flags = surface_data_bits(surface.data) >> 24u;
    return surface.present && (flags & (BLOOM_EMISSIVE | BLOOM_FOLIAGE)) == BLOOM_FOLIAGE;
}

fn leaf_filter_weight(footprint: f32, distance: f32) -> f32 {
    // The short axis of a projected leaf texel can be much smaller than
    // one screen pixel at grazing angles, even close to a tree.
    let unresolved = 1.0 - smoothstep(1.8, 6.8, footprint);
    // Nearby crowns often span several layers while each texel is still
    // fully resolved. Keep those veins crisp, smoothing only thin projections.
    let layers = mix(0.32, 0.93, smoothstep(6.0, 16.0, distance)) * smoothstep(2.0, 5.0, distance);
    // Resolve the same geometry equally when the camera turns away from
    // the sun. Fade smoothly at the far end of the reconstruction range.
    return max(unresolved, layers) * (1.0 - smoothstep(42.0, 52.0, distance));
}

fn filter_foliage(colour: vec3<f32>, pixel: vec2<i32>, size: vec2<i32>, depth: f32,
                  point: vec3<f32>, distance: f32, normal: vec3<f32>) -> vec3<f32> {
    let view = point / max(distance, 0.001);
    let focal = 0.5 * f32(size.y) * length(transpose(frame.projection)[1].xyz);
    let footprint = focal * abs(dot(view, normal)) / max(distance * 16.0, 0.001);
    let amount = leaf_filter_weight(footprint, distance);
    if amount < 0.02 { return colour; }
    // Restrict the reconstruction to adjacent, overlapping leaf cutouts.
    // A clear gap still reveals the actual sky, water, branches or entities.
    var sum = colour * 1.3;
    var weight = 1.3;
    var delta = vec2<i32>(1, 0);
    for (var i = 0; i < 8; i++) {
        if i == 4 { delta = vec2<i32>(1, 1); }
        let tap = clamp(pixel + delta, vec2<i32>(0), size - 1);
        delta = vec2<i32>(-delta.y, delta.x);
        if !lit_foliage(surface_at(tap)) { continue; }
        let d = textureLoad(scene_depth, tap, 0);
        let gap = abs(depth / max(d, 0.000001) - 1.0) * distance;
        let w = (1.0 - smoothstep(1.1, 3.2, gap)) * select(1.0, 0.80, i >= 4);
        sum += textureLoad(scene_color, tap, 0).rgb * w;
        weight += w;
    }
    let average = sum / weight;
    let bright = max(dot(colour, frame.luminance), dot(average, frame.luminance));
    // Diffuse leaf pixels have texture detail of their own. Reserve the
    // stronger resolve for tiny bright glints that can flicker in motion.
    let weight_glint = smoothstep(0.17, 0.65, bright);
    let coverage = smoothstep(0.012, 0.080, bright) * mix(0.31, 1.0, weight_glint);
    return mix(colour, average, amount * coverage);
}

fn post(input: PostInput) -> vec4<f32> {
    var c = textureSampleLevel(scene_color, linear_sampler, input.uv, 0.0).rgb;
    let has_depth = input.depth > 0.0;
    let full_size = vec2<i32>(textureDimensions(scene_depth));
    let pixel = clamp(vec2<i32>(input.uv * vec2<f32>(full_size)), vec2<i32>(0), full_size - 1);
    var point = vec3<f32>(0.0);
    var dist = 0.0;
    if has_depth {
        point = view_position(input.uv, input.depth);
        dist = length(point);
    }
    // Cheap bilinear probe on half-res surface_reflection avoids 128-bit scene_surface reads on dry terrain.
    var has_refl = false;
    if has_depth && surface_reflections && gloss_strength > 0.0 && uses_pack_lighting()
        && frame.eye_in == 0u && dist < 56.0
        && max(frame.night_vision, max(frame.blindness, frame.darkness)) <= 0.01 {
        let refl_probe = textureSampleLevel(surface_reflection, linear_sampler, input.uv, 0.0).rgb;
        has_refl = dot(refl_probe, vec3<f32>(1.0)) > 0.00001;
    }
    let need_ao = has_depth && contact_ao && frame.dimension == 0 && frame.eye_in == 0u && dist < 26.0;
    let need_fog_surface = has_depth && custom_fog && frame.dimension == 0 && frame.eye_in == 0u && point.y > 16.0;
    var receiver: SurfaceData;
    let filter_leaves = quality_preset >= PRESET_BALANCED && has_depth && frame.dimension == 0
        && frame.eye_in == 0u && frame.sun_direction.y > 0.0 && dist < 52.0;
    if need_ao || has_refl || need_fog_surface || filter_leaves {
        receiver = surface_at(pixel);
    }
    if filter_leaves && lit_foliage(receiver) {
        c = filter_foliage(c, pixel, full_size, input.depth, point, dist, receiver.normal);
    }
    if need_ao {
        c *= 1.0 - upsample_contact_ao_cached(input.uv, dist, receiver)
            * contact_ambient_fraction(receiver.normal, receiver.data);
    }
    if pack_underwater() && frame.dimension != 0 && !has_depth {
        let effects = clamp(max(frame.blindness, frame.darkness), 0.0, 1.0);
        c = mix(c, underwater_haze(), 1.0 - effects);
    }
    if has_refl {
        c += upsample_reflection_cached(input.uv, point, dist, full_size, receiver);
    }
    let shaft_strength = air_shaft_strength();
    let air_shafts = frame.eye_in == 0u && frame.has_shadow != 0u && shaft_strength > 0.0;
    let water_shafts = frame.eye_in == 1u && underwater_shafts > 0.0;
    if frame.dimension == 0 && (air_shafts || water_shafts) {
        var run_atmosphere = true;
        if air_shafts {
            // Skip the entire atmosphere upsample when looking well away from the sun/moon
            // (matches atmosphere.wgsl's phase_gate cutoff with margin for the 4x4 kernel).
            var ray_vec = point;
            if !has_depth {
                ray_vec = view_position(input.uv, 0.00001);
            }
            run_atmosphere = dot(safe_direction(ray_vec), celestial_direction()) > -0.14;
        }
        if run_atmosphere {
            let scattering = upsample_atmosphere(input.uv, input.depth, air_shafts);
            if air_shafts {
                let night_headroom = select(1.30, 1.75, quality_preset >= PRESET_ULTRA);
                let headroom = select(night_headroom, shaft_headroom, frame.sun_direction.y >= 0.0);
                c = apply_air_shafts_headroom(c, scattering, shaft_strength, headroom);
            } else {
                c += scattering;
            }
        }
    }
    if bloom_strength > 0.0 {
        c += textureSampleLevel(bloom_vertical, linear_sampler, input.uv, 0.0).rgb * bloom_strength;
    }
    // Fog the resolved scene once, including reflection and bloom.
    if custom_fog && frame.dimension == 0 && frame.eye_in == 0u && has_depth {
        // The client's cloud layer can write depth. Keep high backdrop pixels out of the fog.
        if point.y <= 16.0 || receiver.present {
            c = apply_custom_fog(c, dist);
        }
    }
    if adaptive_exposure {
        c *= textureLoad(eye_meter, vec2<i32>(0), 0).r;
    }
    return vec4<f32>(sanitize_rgb(c), 1.0);
}
