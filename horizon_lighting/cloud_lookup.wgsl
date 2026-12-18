// Shared sky-dome cloud LUT lookup for stages declaring `reads = ["cloud_dome"]`.
fn clouded_from_dome(base: vec3<f32>, world_origin: vec3<f32>, direction: vec3<f32>,
                     strength: f32, fallback_steps: u32) -> vec3<f32> {
    if !procedural_clouds || frame.dimension != 0 || frame.eye_in > 1u || strength <= 0.0 {
        return base;
    }
    var sky = base;
    if frame.camera_position.y < CLOUD_L1_BASE {
        if direction.y <= 0.0 { return base; }
        let dome = textureSampleLevel(cloud_dome, cloud_noise_sampler, cloud_dome_uv(direction), 0.0);
        let coverage = strength * smoothstep(0.0, 0.09, direction.y);
        sky = base * (1.0 - dome.a * coverage) + dome.rgb * coverage;
    } else {
        sky = clouded_environment(base, world_origin, direction, strength, fallback_steps);
    }
    // Nearby droplets scatter in front of the clouds. Mirror pixels on
    // actual terrain keep the native image through the same coverage mask.
    return sky + rainbow_light(direction, sky) * strength;
}
