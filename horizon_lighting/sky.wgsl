fn sky(input: SkyInput) -> vec4<f32> {
    if frame.dimension != 0 || frame.eye_in > 1u { return input.color; }
    let effects = clamp(max(frame.darkness, frame.blindness), 0.0, 1.0);
    if frame.eye_in == 1u {
        // Only visible when the water surface lies inside the near clip
        // plane. Actual water faces replace this with their own path length.
        let near_hit = water_eye_offset() + input.direction * 0.05;
        let water = submerged_sky(near_hit, frame.eye_light.y, vec3<f32>(0.0));
        return vec4<f32>(mix(water, input.color.rgb, effects), input.color.a);
    }
    let base_sky = sky_backdrop(input.color.rgb, input.direction, effects);
    // Skip solar glare and cloud marching well below the horizon.
    if input.direction.y < -0.05 && frame.camera_position.y < CLOUD_L1_BASE
        && dot(input.direction, frame.sun_direction) < 0.85 {
        return vec4<f32>(base_sky, input.color.a);
    }
    // Horizon applies the walking pose to SkyInput (since #17974). Applying
    // projection_inverse here a second time makes clouds sway against the
    // horizon. True camera displacement still moves the layer intersections.
    let analytic = base_sky + solar_disk_and_glare(input.direction) * (1.0 - effects);
    if !procedural_clouds || effects >= 1.0 { return vec4<f32>(analytic, input.color.a); }
    return vec4<f32>(clouded_from_dome(analytic, frame.camera_position, input.direction,
        1.0 - effects, CLOUD_SKY_STEPS), input.color.a);
}

fn solar_disk_and_glare(direction: vec3<f32>) -> vec3<f32> {
    let horizon = smoothstep(-0.017, 0.028, frame.sun_direction.y);
    let alignment = dot(direction, frame.sun_direction);
    if alignment < 0.88 || horizon <= 0.0 { return vec3<f32>(0.0); }
    // A finite photosphere with a soft limb. Keeping the core near white prevents
    // the hue-preserving display curve turning its brightest point orange.
    let radius_squared = max(2.0 * (1.0 - alignment), 0.0);
    let radius = radius_squared / 0.00076;
    let limb = radius * radius;
    let core = 29.0 / (1.0 + limb * limb * limb);
    let fringe = 1.98 * exp(-176.0 * radius_squared);
    let halo = 0.72 * exp(-27.0 * radius_squared) * smoothstep(0.88, 0.95, alignment);
    let warm = sun_colour();
    let dusk = 1.0 - smoothstep(0.025, 0.20, frame.sun_direction.y);
    let core_colour = mix(vec3<f32>(1.0), warm, 0.004 + 0.26 * dusk);
    let halo_colour = mix(vec3<f32>(1.0), twilight_sun_colour(), 0.22 + 0.64 * dusk);
    // In heavy overcast diffuse transmission still lights the cloud deck but
    // cannot carry a sharp image of the sun through it.
    let storm = select(0.0, overcast_weight(), procedural_clouds);
    // Preserve contrast across the limb even when the low sky itself is bright.
    let veil = mix(1.0, 0.24, low_sun_air() * (1.0 - storm));
    return (core_colour * core * (1.0 - storm) + halo_colour * (fringe + halo) * veil * (1.0 - 0.64 * storm))
        * horizon * mix(0.28, 1.0, twilight_daylight());
}
