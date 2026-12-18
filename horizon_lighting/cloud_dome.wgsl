// Precomputes the upper-hemisphere volumetric cloud + storm-deck dome into a 512x512
// hemi-octahedral kept rgba16float LUT before the world draws, using 4-frame interleaving.
fn compute(input: ComputeInput) {
    if !input.in_bounds { return; }
    let cell = vec2<i32>(input.cell.xy);
    // An immersed camera can see the same sky through the water interface.
    if !procedural_clouds || frame.dimension != 0 || frame.eye_in > 1u
        || frame.camera_position.y >= CLOUD_L1_BASE {
        // A clear texel is valid cloud data. Mark a skipped view separately
        // so re-entering a valid view cannot expose checkerboard holes.
        textureStore(cloud_dome, cell, vec4<f32>(0.0, 0.0, 0.0, -1.0));
        return;
    }
    // Update 1/4 of the dome per frame (65,536 texels) during steady flight/walking;
    // refresh 100% immediately on startup, resets, option changes, or fast travel.
    let full_refresh = frame.reset_reasons != 0u || frame.frame_index < 4u
        || frame.delta_time <= 0.0 || dot(frame.camera_motion, frame.camera_motion) > 2.25;
    let slot = (input.cell.x & 1u) | ((input.cell.y & 1u) << 1u);
    if !full_refresh && slot != (frame.frame_index & 3u) {
        let previous = textureLoad(cloud_dome_previous, cell, 0);
        if previous.a >= 0.0 {
            textureStore(cloud_dome, cell, previous);
            return;
        }
    }
    let uv = (vec2<f32>(input.cell.xy) + 0.5) / vec2<f32>(input.size.xy);
    let direction = cloud_dome_direction(uv);
    textureStore(cloud_dome, cell, cloud_dome_layer(frame.camera_position, direction));
}
