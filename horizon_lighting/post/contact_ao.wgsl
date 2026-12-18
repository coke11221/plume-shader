override contact_ao: bool = quality_preset >= PRESET_BALANCED;

// Azimuth samples lie between the axes so that every ray contributes at a
// straight wall. The first four form an even cross for the lower presets.
var<private> CONTACT_AO_TAPS: array<vec2<f32>, 8> = array<vec2<f32>, 8>(
    vec2<f32>(0.92388, 0.38268), vec2<f32>(-0.38268, 0.92388),
    vec2<f32>(-0.92388, -0.38268), vec2<f32>(0.38268, -0.92388),
    vec2<f32>(0.38268, 0.92388), vec2<f32>(-0.92388, 0.38268),
    vec2<f32>(-0.38268, -0.92388), vec2<f32>(0.92388, -0.38268));

fn contact_weight(offset: vec3<f32>, normal: vec3<f32>) -> f32 {
    let height = dot(offset, normal);
    let separation = length(offset);
    // Angular bias suppresses almost coplanar samples and grazing self-occlusion.
    return smoothstep(0.014, 0.085, height) * smoothstep(0.08, 0.53, height / max(separation, 0.001))
        * (1.0 - smoothstep(0.18, 0.68, separation));
}

// Axis IDs let the half-resolution resolve reject perpendicular block faces.
// Bumped surfaces retain depth-aware reconstruction without pretending to be axes.
fn contact_normal_code(normal: vec3<f32>) -> f32 {
    let axis = abs(normal);
    if axis.x > 0.999 { return select(1.0, 2.0, normal.x > 0.0); }
    if axis.y > 0.999 { return select(3.0, 4.0, normal.y > 0.0); }
    if axis.z > 0.999 { return select(5.0, 6.0, normal.z > 0.0); }
    return 0.0;
}

// Only reuse rigid surfaces whose normal, depth and frame stamp match.
// A visible change in contact always takes priority over a stale sample.
fn contact_confidence(old: vec4<f32>, stamp: f32, code: f32,
                      distance: f32, contact: f32) -> f32 {
    if code == 0.0 || old.z != code || old.w != stamp { return 0.0; }
    let gap = abs(old.y - distance);
    let range = 0.035 + 0.003 * distance;
    let agreement = 1.0 - smoothstep(0.028, 0.135, abs(old.x - contact));
    return agreement * (1.0 - smoothstep(range * 0.35, range, gap));
}

fn stable_contact(position: vec3<f32>, code: f32, current: f32) -> f32 {
    if quality_preset < PRESET_HIGH || code == 0.0 || frame.frame_index == 0u
        || frame.reset_reasons != 0u || frame.delta_time <= 0.0 || frame.delta_time > 0.12
        || dot(frame.camera_motion, frame.camera_motion) > 0.49 { return current; }
    let old_position = position + frame.camera_motion;
    let clip = frame.previous_view_projection * vec4<f32>(old_position, 1.0);
    if clip.w <= 0.0001 { return current; }
    let uv = vec2<f32>(clip.x, -clip.y) * (0.5 / clip.w) + 0.5;
    if any(uv <= vec2<f32>(0.0)) || any(uv >= vec2<f32>(1.0)) { return current; }
    let size = vec2<i32>(textureDimensions(contact_occlusion_previous));
    let old_pixel = uv * vec2<f32>(size) - 0.5;
    let base = vec2<i32>(floor(old_pixel));
    let f = fract(old_pixel);
    let radial = length(old_position);
    let stamp = f32((frame.frame_index - 1u) % 1024u + 1u);
    // Reconstruct at subpixel accuracy without interpolating across a seam.
    var correction = 0.0;
    for (var i = 0; i < 4; i++) {
        let offset = vec2<i32>(i & 1, i >> 1);
        let tap = clamp(base + offset, vec2<i32>(0), size - 1);
        let old = textureLoad(contact_occlusion_previous, tap, 0);
        let weight = mix(1.0 - f, f, vec2<f32>(offset));
        let confidence = contact_confidence(old, stamp, code, radial, current);
        correction += clamp(old.x - current, -0.052, 0.052) * weight.x * weight.y * confidence;
    }
    return current + correction * 0.76;
}

fn post(input: PostInput) -> vec4<f32> {
    let effects = max(frame.night_vision, max(frame.blindness, frame.darkness));
    if !contact_ao || frame.dimension != 0 || frame.eye_in != 0u || input.depth <= 0.0 || effects > 0.0 {
        return vec4<f32>(0.0);
    }
    let position = view_position(input.uv, input.depth);
    let distance = length(position);
    let reach = 1.0 - smoothstep(16.0, 26.0, distance);
    if reach <= 0.0 { return vec4<f32>(0.0); }
    let size = vec2<f32>(textureDimensions(scene_depth));
    let receiver = surface_at(vec2<i32>(input.uv * size));
    if !receiver.present || !receives_contact_ao(receiver.data) || receiver.smoothness > 0.80 {
        return vec4<f32>(0.0);
    }
    let projection_rows = transpose(frame.projection);
    let lens = vec2<f32>(length(projection_rows[0].xyz), length(projection_rows[1].xyz));
    // Projection uses axial view depth, not radial distance: contact radius stays
    // constant as a corner moves from the image centre toward its edges.
    let view_depth = abs((frame.view * vec4<f32>(position, 1.0)).z);
    let step = 0.50 * lens / max(view_depth, 0.75);
    // Trace a short horizon in each direction, retaining the strongest
    // blocker on that ray. Cosine-weighted solid angle is sin(elevation)^2.
    var contact = 0.0;
    let rays = select(4u, 8u, quality_preset >= PRESET_HIGH);
    let levels = select(1u, 2u, quality_preset >= PRESET_HIGH);
    for (var i = 0u; i < rays; i++) {
        let delta = CONTACT_AO_TAPS[i] * step;
        var horizon = 0.0;
        for (var j = 0u; j < levels; j++) {
            let radius = select(0.16, 0.375, j == 1u || levels == 1u);
            let sample_uv = input.uv + delta * radius;
            if any(sample_uv <= vec2<f32>(0.0)) || any(sample_uv >= vec2<f32>(1.0)) { break; }
            let tap = vec2<i32>(sample_uv * size);
            let depth = textureLoad(scene_depth, tap, 0);
            if depth <= 0.0 { continue; }
            let uv = (vec2<f32>(tap) + 0.5) / size;
            let offset = view_position(uv, depth) - position;
            let weight = contact_weight(offset, receiver.normal);
            if weight <= 0.0 { continue; }
            let elevation = max(dot(receiver.normal, offset), 0.0);
            let sine2 = elevation * elevation / max(dot(offset, offset), 0.00001);
            let angle = weight * sine2 * (1.0 - smoothstep(0.04, 0.49, length(offset)));
            if angle <= horizon { continue; }
            let caster = surface_at(tap);
            if caster.present && receives_contact_ao(caster.data) && caster.smoothness <= 0.80 {
                horizon = angle;
            }
        }
        contact += horizon;
    }
    let occlusion = 0.32 * (1.0 - exp(-4.2 * contact / f32(rays))) * reach;
    let code = contact_normal_code(receiver.normal);
    let stamp = f32(frame.frame_index % 1024u + 1u);
    return vec4<f32>(stable_contact(position, code, occlusion), distance, code, stamp);
}
