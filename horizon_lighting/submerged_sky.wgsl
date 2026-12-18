// View bob translates the lens. This displacement can exceed the
// entire path through water when the surface is near the clip plane.
fn water_eye_offset() -> vec3<f32> {
    let eye = frame.projection_inverse[2];
    if abs(eye.w) <= 0.0001 { return vec3<f32>(0.0); }
    return (frame.view_inverse * vec4<f32>(eye.xyz / eye.w, 1.0)).xyz;
}

fn submerged_sky(position: vec3<f32>, skylight: f32, native: vec3<f32>) -> vec3<f32> {
    let surface = frame.camera_position + position;
    let path = position - water_eye_offset();
    let travel = length(path);
    let ray = safe_direction(path);
    let haze = underwater_haze();
    if ray.y <= 0.0 { return haze; }

    let footprint = travel / max(frame.resolution.y * ray.y, 1.0);
    let slope = water_ripple_slope(surface.xz, frame.time, footprint) * 0.78;
    let inward = safe_direction(vec3<f32>(-slope.x, -1.0, -slope.y));
    let outside = refract(ray, inward, 1.0 / WATER_AIR_IOR_RATIO);
    // Beyond Snell's window refract returns zero. The reflected ray sees
    // progressively darker water toward the local horizon.
    let facing = smoothstep(0.0, 0.82, -reflect(ray, inward).y);
    let underside = haze * mix(vec3<f32>(0.24, 0.62, 0.89), vec3<f32>(0.40, 1.25, 1.42), facing);
    let window = smoothstep(0.0, 0.45, outside.y) * smoothstep(0.12, 0.84, skylight);
    if window <= 0.0 { return underside; }

    var sky = overworld_sky_radiance(outside);
    // The atmosphere pass scatters the forward halo. The refracted image
    // of the sun, native lunar phase and stars belong behind the clouds.
    let sun = max(0.0, 1.0 - dot(outside, frame.sun_direction));
    sky += sun_colour() * (3.2 * exp(-1700.0 * sun) * sun_presence() * (1.0 - overcast_weight()));
    sky += native * smoothstep(0.045, 0.22, max(native.r, native.g)) * moonlight_presence();
    sky = clouded_from_dome(sky, surface, outside, 1.0, CLOUD_SKY_STEPS);
    // Attenuate only to the exit, including elevated and flowing pools.
    let transmission = exp(-vec3<f32>(0.099, 0.043, 0.035) * travel);
    let through = mix(haze, sky * vec3<f32>(0.87, 0.94, 0.86), transmission);
    return mix(underside, through, window);
}
