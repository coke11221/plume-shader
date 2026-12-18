override surface_reflections: bool = quality_preset >= PRESET_BALANCED;
override reflection_steps: i32 = select(select(18, 12, quality_preset == PRESET_HIGH), 8,
    quality_preset <= PRESET_BALANCED);

const REFLECTION_REACH: f32 = 24.0;

fn project_view(view_pos: vec3<f32>) -> vec3<f32> {
    let clip = frame.projection * vec4<f32>(view_pos, 1.0);
    if clip.w <= 0.001 { return vec3<f32>(-1.0); }
    let inv_w = 1.0 / clip.w;
    return vec3<f32>(clip.x * inv_w * 0.5 + 0.5, 0.5 - clip.y * inv_w * 0.5, clip.z * inv_w);
}

fn view_z_at(uv: vec2<f32>, depth: f32) -> f32 {
    let x = uv.x * 2.0 - 1.0;
    let y = 1.0 - uv.y * 2.0;
    let z = frame.projection_inverse[0].z * x
          + frame.projection_inverse[1].z * y
          + frame.projection_inverse[2].z * depth
          + frame.projection_inverse[3].z;
    let w = frame.projection_inverse[0].w * x
          + frame.projection_inverse[1].w * y
          + frame.projection_inverse[2].w * depth
          + frame.projection_inverse[3].w;
    return z / (select(-1.0, 1.0, w >= 0.0) * max(abs(w), 0.000001));
}

fn reflection_pixel(uv: vec2<f32>) -> vec2<i32> {
    let size = vec2<i32>(textureDimensions(scene_depth));
    return clamp(vec2<i32>(uv * vec2<f32>(size)), vec2<i32>(0), size - 1);
}

fn reflected_colour(uv: vec2<f32>, roughness: f32, travel: f32) -> vec3<f32> {
    let center = textureSampleLevel(scene_color, linear_sampler, uv, 0.0).rgb;
    if roughness < 0.16 { return center; }
    let texel = 1.0 / vec2<f32>(textureDimensions(scene_color));
    let radius = texel * roughness * min(travel, 12.0) * 1.5;
    var c = center * 0.4;
    c += textureSampleLevel(scene_color, linear_sampler, uv + vec2<f32>(radius.x, 0.0), 0.0).rgb * 0.15;
    c += textureSampleLevel(scene_color, linear_sampler, uv - vec2<f32>(radius.x, 0.0), 0.0).rgb * 0.15;
    c += textureSampleLevel(scene_color, linear_sampler, uv + vec2<f32>(0.0, radius.y), 0.0).rgb * 0.15;
    c += textureSampleLevel(scene_color, linear_sampler, uv - vec2<f32>(0.0, radius.y), 0.0).rgb * 0.15;
    return c;
}

fn post(input: PostInput) -> vec4<f32> {
    if !surface_reflections || gloss_strength <= 0.0 || !uses_pack_lighting()
        || frame.eye_in != 0u || input.depth <= 0.0
        || max(frame.night_vision, max(frame.blindness, frame.darkness)) > 0.01 {
        return vec4<f32>(0.0, 0.0, 0.0, 1.0);
    }
    let position = view_position(input.uv, input.depth);
    let dist_fade = 1.0 - smoothstep(40.0, 56.0, length(position));
    if dist_fade <= 0.0 {
        return vec4<f32>(0.0, 0.0, 0.0, 1.0);
    }
    let surface = surface_at(reflection_pixel(input.uv));
    if !surface.present || surface.smoothness <= 0.0 {
        return vec4<f32>(0.0, 0.0, 0.0, 1.0);
    }
    let view = safe_direction(-position);
    let direction = reflect(-view, surface.normal);
    let origin = position + surface.normal * 0.045;
    let world = frame.camera_position + origin;
    var seen = vec3<f32>(0.0);
    if frame.dimension == 0 {
        if surface.data < 0.0 {
            // The material already checked skylight. Broad ground bounce still reaches wet sides.
            let sky = smoothstep(-0.10, 0.08, direction.y);
            let ambient = clouded_from_dome(environment_sky(direction), world, direction, 1.0, 4u);
            let pool = smoothstep(0.72, 0.98, surface.smoothness)
                * smoothstep(0.95, 1.0, surface.normal.y);
            seen = ambient * mix(0.32, 0.80 + 0.20 * pool, sky);
        } else {
            let base = textureSampleLevel(scene_color, linear_sampler, input.uv, 0.0).rgb;
            // Dry polished surfaces have no sky visibility flag; approximate it from scene light.
            let sky_access = clamp(max(base.r, max(base.g, base.b)) * 3.0, 0.0, 1.0);
            let ambient = clouded_from_dome(environment_sky(direction), world, direction, 1.0, 4u);
            seen = ambient * sky_access * smoothstep(-0.08, 0.35, direction.y);
        }
    }
    // March directly in view space so each step uses 1 projection + 2 dot products instead of 5 mat4 multiplies.
    let view_origin = (frame.view * vec4<f32>(origin, 1.0)).xyz;
    let view_dir = (frame.view * vec4<f32>(direction, 0.0)).xyz;
    let min_sep = 2.0 / min(frame.resolution.x, frame.resolution.y);
    var previous_travel = 0.08;
    var previous_delta = -1.0;
    for (var i = 0; i < reflection_steps; i++) {
        let fraction = f32(i + 1) / f32(reflection_steps);
        let travel = 0.12 + REFLECTION_REACH * fraction * fraction;
        let view_ray = view_origin + view_dir * travel;
        let projected = project_view(view_ray);
        if projected.z <= 0.0 || projected.z > 1.0
            || any(projected.xy <= vec2<f32>(0.002)) || any(projected.xy >= vec2<f32>(0.998)) { break; }
        let depth = depth_at(projected.xy);
        if depth <= 0.0 { previous_delta = -1.0; previous_travel = travel; continue; }
        let delta = view_z_at(projected.xy, depth) - view_ray.z;
        let separation = length(projected.xy - input.uv);
        if delta > 0.0 && previous_delta <= 0.0 && separation > min_sep {
            // Refine the front-to-back crossing; never turn an arbitrary occluder into a hit.
            var low = previous_travel;
            var high = travel;
            var hit_uv = projected.xy;
            for (var refine = 0; refine < 3; refine++) {
                let mid = (low + high) * 0.5;
                let view_point = view_origin + view_dir * mid;
                let uv = project_view(view_point).xy;
                let d = depth_at(uv);
                let gap = view_z_at(uv, max(d, 0.000001)) - view_point.z;
                if d > 0.0 && gap > 0.0 { high = mid; hit_uv = uv; } else { low = mid; }
            }
            let hit_view = view_origin + view_dir * high;
            let hit_projection = project_view(hit_view);
            let hit_depth = depth_at(hit_projection.xy);
            let residual = view_z_at(hit_projection.xy, max(hit_depth, 0.000001)) - hit_view.z;
            if hit_depth <= 0.0 || hit_projection.z <= 0.0 || hit_projection.z > 1.0
                || any(hit_projection.xy <= vec2<f32>(0.002)) || any(hit_projection.xy >= vec2<f32>(0.998))
                || residual < 0.0 || residual > 0.15 + high * 0.025
                || length(hit_projection.xy - input.uv) <= min_sep {
                previous_delta = delta; previous_travel = travel; continue;
            }
            hit_uv = hit_projection.xy;
            let edge = min(min(hit_uv.x, 1.0 - hit_uv.x), min(hit_uv.y, 1.0 - hit_uv.y));
            let roughness = 1.0 - surface.smoothness;
            let thickness = 0.15 + high * 0.025;
            let confidence = smoothstep(0.015, 0.09 + 0.06 * roughness, edge)
                * (1.0 - smoothstep(18.0, REFLECTION_REACH, travel))
                * (1.0 - smoothstep(0.45 * thickness, thickness, residual));
            seen = mix(seen, reflected_colour(hit_uv, 1.0 - surface.smoothness, travel), confidence);
            break;
        }
        previous_delta = delta;
        previous_travel = travel;
    }
    // Store radiance only. Full-resolution composition applies each receiver's F0,
    // avoiding holes where neighbouring texture texels have different metal colours.
    return vec4<f32>(max(seen, vec3<f32>(0.0)) * dist_fade, 1.0);
}
