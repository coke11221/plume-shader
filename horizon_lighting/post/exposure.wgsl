// Scene referred, pre-bloom exposure. This pass draws exactly one pixel.
// R32F retains sub-millistop updates at high frame rates. Zero is a cleared
// history, so store a positive gain instead of a signed logarithm.
fn exposure_stops(log_luminance: f32, sky_access: f32, daylight_weight: f32) -> f32 {
    // A glimpse of a bright sky or of a shaded trunk should hardly affect an
    // outdoor view. A sheltered eye is allowed up to one stop more light.
    let indoors = 1.0 - smoothstep(0.06, 0.75, sky_access);
    let room = mix(0.06, 1.0, max(indoors, 0.42 * (1.0 - daylight_weight)));
    let deviation = -3.14 - log_luminance;
    let offset = sign(deviation) * max(abs(deviation) - 0.44, 0.0);
    return clamp(offset * 0.26, -0.18, room);
}

fn exposure_gain(old_gain: f32, stops: f32, delta: f32, reset: bool) -> f32 {
    if reset || delta <= 0.0 || !(old_gain >= 0.8 && old_gain <= 2.01) { return 1.0; }
    let old = log2(old_gain);
    let dt = min(delta, 0.10);
    let half_life = select(0.68, 0.22, stops < old);
    let step = (stops - old) * (1.0 - exp2(-dt / half_life));
    return exp2(old + clamp(step, -1.36 * dt, 0.58 * dt));
}

fn post(input: PostInput) -> vec4<f32> {
    if !adaptive_exposure || frame.dimension != 0 || frame.eye_in != 0u
        || max(frame.darkness, max(frame.blindness, frame.night_vision)) > 0.001 {
        return vec4<f32>(1.0);
    }
    // Stratify a fixed grid, weighting the centre and rejecting outliers in
    // log space. Tiny lights and the solar disc cannot dominate the average.
    let size = vec2<f32>(textureDimensions(scene_depth));
    var sum = 0.0;
    var weights = 0.0;
    for (var y = 0; y < 8; y++) {
        for (var x = 0; x < 12; x++) {
            let uv = (vec2<f32>(f32(x), f32(y)) + 0.5) / vec2<f32>(12.0, 8.0);
            let rgb = textureSampleLevel(scene_color, linear_sampler, uv, 0.0).rgb;
            let depth = textureLoad(scene_depth, vec2<i32>(uv * size), 0);
            let d = uv - 0.5;
            let w = select(0.18, 1.0, depth > 0.0) / (1.0 + 6.0 * dot(d, d));
            sum += w * log2(clamp(dot(rgb, frame.luminance), 0.003, 0.68));
            weights += w;
        }
    }
    let access = mix(frame.eye_light_smooth.y, frame.eye_light.y, 0.55);
    let stops = exposure_stops(sum / weights, access, daylight());
    let last = textureLoad(eye_meter_previous, vec2<i32>(0), 0).r;
    let reset = frame.reset_reasons != 0u || dot(frame.camera_motion, frame.camera_motion) > 16.0;
    return vec4<f32>(exposure_gain(last, stops, frame.delta_time, reset));
}
