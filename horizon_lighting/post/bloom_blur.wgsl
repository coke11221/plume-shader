fn bloom_tap_pair(source: texture_2d<f32>, uv: vec2<f32>, offset: vec2<f32>) -> vec4<f32> {
    return textureSampleLevel(source, linear_sampler, uv - offset, 0.0)
        + textureSampleLevel(source, linear_sampler, uv + offset, 0.0);
}

fn blur_bloom(source: texture_2d<f32>, uv: vec2<f32>, axis: vec2<f32>) -> vec4<f32> {
    let texel = axis / vec2<f32>(textureDimensions(source));
    let centre = textureSampleLevel(source, linear_sampler, uv, 0.0);
    // A normalized Gaussian, sigma 3.8 quarter-resolution pixels. Each
    // bilinear pair reproduces two adjacent weights. Its last sample is
    // under 0.001, so the outline disappears gradually even against black.
    return 0.10499844 * centre
        + 0.19284289 * bloom_tap_pair(source, uv, texel * 1.474054)
        + 0.13722103 * bloom_tap_pair(source, uv, texel * 3.439699)
        + 0.07436789 * bloom_tap_pair(source, uv, texel * 5.405913)
        + 0.03069409 * bloom_tap_pair(source, uv, texel * 7.372995)
        + 0.00964646 * bloom_tap_pair(source, uv, texel * 9.341213)
        + 0.00230807 * bloom_tap_pair(source, uv, texel * 11.310796)
        + 0.00042035 * bloom_tap_pair(source, uv, texel * 13.281931);
}
