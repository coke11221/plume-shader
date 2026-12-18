override bloom_strength: f32 = select(0.0, 0.40, quality_preset >= PRESET_BALANCED);

fn resolve_bloom(light: vec4<f32>) -> vec3<f32> {
    // Apply the shoulder after integrating the footprint. The same ratio
    // scales all channels, including mixtures of different coloured lamps.
    return light.rgb / (1.0 + 4.1 * light.a);
}

fn post(input: PostInput) -> vec4<f32> {
    if bloom_strength <= 0.0 { return vec4<f32>(0.0, 0.0, 0.0, 1.0); }
    let light = blur_bloom(bloom_horizontal, input.uv, vec2<f32>(0.0, 1.0));
    return vec4<f32>(resolve_bloom(light), 1.0);
}
