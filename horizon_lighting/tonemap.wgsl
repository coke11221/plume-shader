override exposure: f32 = 1.0;
override edge_smoothing: bool = quality_preset >= PRESET_BALANCED;

fn roll_off(value: vec3<f32>, shoulder: f32, peak: f32) -> vec3<f32> {
    let room = peak - shoulder;
    return min(value, vec3<f32>(shoulder)) + room
        * (vec3<f32>(1.0) - exp(-max(value - shoulder, vec3<f32>(0.0)) / room));
}

fn smooth_edges(uv: vec2<f32>, center: vec3<f32>) -> vec3<f32> {
    let texel = 1.0 / vec2<f32>(textureDimensions(previous));
    let nw = textureSampleLevel(previous, linear_sampler, uv + texel * vec2<f32>(-1.0, -1.0), 0.0).rgb;
    let ne = textureSampleLevel(previous, linear_sampler, uv + texel * vec2<f32>(1.0, -1.0), 0.0).rgb;
    let sw = textureSampleLevel(previous, linear_sampler, uv + texel * vec2<f32>(-1.0, 1.0), 0.0).rgb;
    let se = textureSampleLevel(previous, linear_sampler, uv + texel * vec2<f32>(1.0, 1.0), 0.0).rgb;
    // Perceptual luminance for edge detection; RGB sampling/averaging stays linear.
    let luma = vec4<f32>(sqrt(max(dot(nw, frame.luminance), 0.0)),
                         sqrt(max(dot(ne, frame.luminance), 0.0)),
                         sqrt(max(dot(sw, frame.luminance), 0.0)),
                         sqrt(max(dot(se, frame.luminance), 0.0)));
    let centre = sqrt(max(dot(center, frame.luminance), 0.0));
    let low = min(centre, min(min(luma.x, luma.y), min(luma.z, luma.w)));
    let high = max(centre, max(max(luma.x, luma.y), max(luma.z, luma.w)));
    if high - low < max(0.035, high * 0.125) { return center; }
    var direction = vec2<f32>(-((luma.x + luma.y) - (luma.z + luma.w)),
                               (luma.x + luma.z) - (luma.y + luma.w));
    let reduce = max(dot(luma, vec4<f32>(0.03125)), 0.0078125);
    let scale = 1.0 / (min(abs(direction.x), abs(direction.y)) + reduce);
    direction = clamp(direction * scale, vec2<f32>(-6.0), vec2<f32>(6.0)) * texel;
    let a = 0.5 * (textureSampleLevel(previous, linear_sampler, uv + direction * (-1.0 / 6.0), 0.0).rgb
                 + textureSampleLevel(previous, linear_sampler, uv + direction * (1.0 / 6.0), 0.0).rgb);
    let b = a * 0.5 + 0.25 * (textureSampleLevel(previous, linear_sampler, uv - direction * 0.5, 0.0).rgb
                           + textureSampleLevel(previous, linear_sampler, uv + direction * 0.5, 0.0).rgb);
    let b_luma = sqrt(max(dot(b, frame.luminance), 0.0));
    return select(b, a, b_luma < low || b_luma > high);
}

fn grade_and_tonemap(raw_color: vec3<f32>) -> vec3<f32> {
    let c = max(raw_color * exposure, vec3<f32>(0.0));
    let peak = max(frame.headroom, 1.0);
    let effect = clamp(max(frame.night_vision, max(frame.blindness, frame.darkness)), 0.0, 1.0);
    if frame.dimension != 0 || frame.eye_in != 0u || effect >= 1.0 {
        return roll_off(c, peak * 0.6, peak);
    }
    // Clean natural contrast, balanced saturation, and warm midtones without overexposing highlights.
    let luma = dot(c, vec3<f32>(0.2126, 0.7152, 0.0722));
    let toe = smoothstep(0.015, 0.14, luma);
    let mid = smoothstep(0.05, 0.48, luma);
    // Lift the lowest visible tones gently, fading the lift away before
    // mid-grey. Black stays at zero, including in an unlit tunnel.
    let graded_scalar = mix(0.86, 0.95, toe) + 0.07 * mid
        + 0.18 * (1.0 - smoothstep(0.002, 0.045, luma));
    var graded = c * graded_scalar;
    let sat_weight = 1.0 - smoothstep(0.50, 0.98, luma);
    let g_luma = luma * graded_scalar;
    // Protect rich greens from a second amber cast and from clipping the blue
    // channel to zero. Neutral stone, sunlight and warm wood retain the grade.
    let green = smoothstep(0.06, 0.41, (c.g - max(c.r, c.b)) / max(c.g, 0.001));
    graded = max(mix(vec3<f32>(g_luma), graded, 1.0 + mix(0.14, 0.065, green) * sat_weight), vec3<f32>(0.0));
    let warm_weight = smoothstep(0.025, 0.24, luma) * (1.0 - smoothstep(0.55, 0.98, luma));
    graded *= mix(vec3<f32>(1.0), vec3<f32>(1.03, 1.005, 0.955), warm_weight);
    // Time-of-day outdoor world color grade: warm golden amber at sunrise, deeper
    // orange-red at sunset. Zero effect at midday, night, heavy rain, or in caves.
    let sun_y = frame.sun_direction.y;
    let sun_horiz = length(frame.sun_direction.xz);
    let golden_band = smoothstep(-0.08, 0.05, sun_y) * (1.0 - smoothstep(0.24, 0.56, sun_y))
        * smoothstep(0.10, 0.50, sun_horiz);
    let outdoors = smoothstep(0.08, 0.65, frame.eye_light_smooth.y);
    let clear_sky = 1.0 - smoothstep(0.0, 0.94, max(frame.rain, frame.thunder));
    let golden_grade = golden_band * outdoors * clear_sky * (1.0 - 0.86 * green);
    if golden_grade > 0.0 {
        // Sunrise (+X): warm honey-gold; Sunset (-X): richer warm orange-red.
        let sunset_t = 1.0 - smoothstep(-0.55, 0.55, frame.sun_direction.x);
        let grade_mask = smoothstep(0.004, 0.08, luma) * (1.0 - smoothstep(0.58, 0.96, luma));
        let sunrise_tint = vec3<f32>(1.14, 0.99, 0.78);
        let sunset_tint = vec3<f32>(1.24, 0.91, 0.66);
        graded *= mix(vec3<f32>(1.0), mix(sunrise_tint, sunset_tint, sunset_t), golden_grade * grade_mask);
        // Subtle warm split-tone in shadows so water reflections and dark foliage join the warm mood.
        let shadow_mask = smoothstep(0.002, 0.03, luma) * (1.0 - smoothstep(0.04, 0.34, luma));
        let shadow_tint = mix(vec3<f32>(1.08, 0.99, 0.86), vec3<f32>(1.16, 0.92, 0.76), sunset_t);
        graded *= mix(vec3<f32>(1.0), shadow_tint, golden_grade * shadow_mask * 0.75);
    }
    let brightest = max(graded.r, max(graded.g, graded.b));
    let shoulder = peak * 0.54;
    var mapped = graded;
    if brightest > shoulder {
        // Compress one shared multiplier to preserve color ratios up to display peak.
        let room = peak - shoulder;
        // A unit-slope join and a longer tail retain texture inside bright
        // silver edges and lamp cores as they approach the display ceiling.
        let tail = room / (room + 0.5 * (brightest - shoulder));
        let highlight = peak - room * tail * tail;
        mapped *= highlight / brightest;
    }
    if effect > 0.0 { return mix(mapped, roll_off(c, peak * 0.6, peak), effect); }
    return mapped;
}

fn tonemap(input: TonemapInput) -> vec3<f32> {
    var source = input.color;
    if edge_smoothing {
        source = smooth_edges(input.uv, source);
    }
    return grade_and_tonemap(source);
}
