"""Exercise the production cloud calendar and wind on the GPU."""

import unittest

import test_gpu_adapters as gpu


@unittest.skipUnless(gpu.AVAILABLE, "optional wgpu runtime not installed")
class CloudVariation(unittest.TestCase):
    setUpClass = classmethod(gpu.GpuAdapterRegression.setUpClass.__func__)
    execute = gpu.GpuAdapterRegression.execute
    source = (gpu.ROOT / "horizon_lighting" / "common.wgsl").read_text("utf-8")

    def test_submerged_views_keep_the_same_dome_as_air(self):
        opacity, error, lava, other = self.execute(self.source, """
            frame.sun_direction = normalize(vec3<f32>(0.9, 0.36, -0.2));
            let origin = vec3<f32>(28.0, 60.0, 4.0);
            var result = vec4<f32>(0.0);
            for (var i = 0u; i < 25u; i++) {
                let ray = normalize(vec3<f32>(f32(i % 5u) - 2.0, 1.5, f32(i / 5u) - 2.0));
                frame.dimension = 0;
                frame.eye_in = 0u;
                let air = cloud_dome_layer(origin, ray);
                frame.eye_in = 1u;
                let submerged = cloud_dome_layer(origin, ray);
                result.x += submerged.a;
                result.y = max(result.y, distance(air, submerged));
                frame.eye_in = 2u;
                result.z += cloud_dome_layer(origin, ray).a;
                frame.eye_in = 1u;
                frame.dimension = 1;
                result.w += cloud_dome_layer(origin, ray).a;
            }
            output[0] = result;
        """)
        self.assertGreater(opacity, 0.45)
        self.assertLess(error, 0.00001)
        self.assertEqual(lava + other, 0.0)

    def test_high_cloud_shapes_are_periodic_and_not_parallel(self):
        # Structure tensor of the actual opacity field. Parallel bands
        # concentrate its gradients on one axis, even if rotated off-grid.
        coherence, density, contrast, seam = self.execute(self.source, """
            var tensor = vec3<f32>(0.0);
            var density = 0.0;
            var seam = 0.0;
            let sun = vec2<f32>(0.65, 0.1);
            for (var i = 0u; i < 1024u; i++) {
                let p = (vec2<f32>(f32(i % 32u), f32(i / 32u)) + 0.375) / 32.0;
                let center = cirrus_shape(p, sun);
                let dx = cirrus_shape(p + vec2<f32>(0.003, 0.0), sun).x
                       - cirrus_shape(p - vec2<f32>(0.003, 0.0), sun).x;
                let dy = cirrus_shape(p + vec2<f32>(0.0, 0.003), sun).x
                       - cirrus_shape(p - vec2<f32>(0.0, 0.003), sun).x;
                tensor += vec3<f32>(dx * dx, dy * dy, dx * dy);
                density += center.x;
                seam = max(seam, distance(center, cirrus_shape(p + vec2<f32>(1.0, 0.0), sun)));
                seam = max(seam, distance(center, cirrus_shape(p - vec2<f32>(0.0, 1.0), sun)));
            }
            let trace = tensor.x + tensor.y;
            let coherence = length(vec2<f32>(tensor.x - tensor.y, 2.0 * tensor.z)) / max(trace, 1e-6);
            output[0] = vec4<f32>(coherence, density / 1024.0, trace / 1024.0, seam);
        """)
        self.assertLess(coherence, 0.45)
        self.assertTrue(0.05 < density < 0.40)
        self.assertGreater(contrast, 0.002)
        self.assertLess(seam, 0.001)

    def test_vertical_motion_keeps_the_same_high_cloud_over_a_world_point(self):
        # Aim at fixed points on the curved ice sheet from three elevations.
        # The view ray changes, but it should hit the exact same patch of ice.
        density, lifted, lowered, parallel = self.execute(self.source, """
            frame.sun_direction = normalize(vec3<f32>(0.6, 0.8, 0.0));
            let origin = vec3<f32>(-332.0, 92.0, -213.0);
            let up = origin + vec3<f32>(0.0, 126.0, 0.0);
            let down = origin - vec3<f32>(0.0, 16.0, 0.0);
            let radius = CLOUD_PLANET_RADIUS + CLOUD_L3_HEIGHT - CLOUD_SEA_LEVEL;
            var pal: CloudPalette;
            var result = vec4<f32>(0.0);
            for (var i = 0u; i < 100u; i++) {
                let offset = (vec2<f32>(f32(i % 10u), f32(i / 10u)) - 4.5) * 190.0;
                let y = sqrt(radius * radius - dot(offset, offset)) - CLOUD_PLANET_RADIUS + CLOUD_SEA_LEVEL;
                let point = vec3<f32>(origin.x + offset.x, y, origin.z + offset.y);
                let dir = normalize(point - origin);
                let a = cloud_cirrus_layer(origin, dir, 0.0, pal).a;
                let b = cloud_cirrus_layer(up, normalize(point - up), 0.0, pal).a;
                let c = cloud_cirrus_layer(down, normalize(point - down), 0.0, pal).a;
                let d = cloud_cirrus_layer(up, dir, 0.0, pal).a;
                result += vec4<f32>(a, abs(a - b), abs(a - c), abs(a - d));
            }
            output[0] = result / 100.0;
        """)
        self.assertGreater(density, 0.015)
        self.assertLess(lifted, 0.0005)
        self.assertLess(lowered, 0.0005)
        self.assertGreater(parallel, 0.01)

    def test_successive_noons_change_both_clouds_and_shadows(self):
        clear, cloudy, sun, shade = self.execute(self.source, """
            frame.day_time = 0.25;
            frame.sun_direction = vec3<f32>(0.0, 1.0, 0.0);
            var result = vec4<f32>(0.0);
            for (var i = 0u; i < 64u; i++) {
                let p = vec3<f32>(f32(i % 8u) * 427.0, 80.0, f32(i / 8u) * 457.0);
                frame.moon_phase = 0u;
                result.x += cloud_volume(p, frame.sun_direction, 0.0, CLOUD_SKY_STEPS).a;
                result.z += cloud_light_transmission(p, frame.sun_direction);
                frame.moon_phase = 1u;
                result.y += cloud_volume(p, frame.sun_direction, 0.0, CLOUD_SKY_STEPS).a;
                result.w += cloud_light_transmission(p, frame.sun_direction);
            }
            output[0] = result / 64.0;
        """)
        self.assertGreater(cloudy - clear, 0.2)
        self.assertGreater(sun - shade, 0.05)

    def test_front_continuity_at_every_dawn_and_lunar_wrap(self):
        low, mid, morning, evening = self.execute(self.source, """
            var error = vec2<f32>(0.0);
            for (var day = 0u; day < 8u; day++) {
                frame.moon_phase = day;
                frame.day_time = 23999.0 / 24000.0;
                let before = cloud_time_coverage();
                frame.moon_phase = (day + 1u) % 8u;
                frame.day_time = 0.0;
                error = max(error, abs(before - cloud_time_coverage()));
            }
            frame.day_time = 1080.0 / 24000.0;
            let dawn = cloud_time_coverage();
            frame.day_time = 11100.0 / 24000.0;
            let dusk = cloud_time_coverage();
            output[0] = vec4<f32>(error, dawn.x - dawn.y, dusk.x - dusk.y);
        """)
        self.assertLess(max(low, mid), 0.0001)
        self.assertGreater(morning, 0.05)
        self.assertLess(evening, 0.01)

    def test_upper_layers_drift_more_slowly_through_hour_boundary(self):
        low, mid, high, seam = self.execute(self.source, """
            let p = vec2<f32>(0.0);
            frame.time = 3599.0;
            let a = cloud_coordinates(p);
            let b = cloud_l2_coordinates(p);
            let c = cloud_l3_coordinates(p);
            frame.time = 0.0;
            let speeds = vec3<f32>(distance(a, cloud_coordinates(p)),
                distance(b, cloud_l2_coordinates(p)), distance(c, cloud_l3_coordinates(p)));
            frame.time = 3598.0;
            let prior = vec3<f32>(distance(a, cloud_coordinates(p)),
                distance(b, cloud_l2_coordinates(p)), distance(c, cloud_l3_coordinates(p)));
            output[0] = vec4<f32>(speeds * CLOUD_PERIOD, length(speeds - prior) * CLOUD_PERIOD);
        """)
        self.assertGreater(low, mid)
        self.assertGreater(mid, high)
        self.assertGreater(high, 0.1)
        self.assertLess(seam, 0.005)

    def test_cirrus_moves_between_days_and_crosses_lunar_wrap(self):
        drift, seam, _, _ = self.execute(self.source, """
            let p = vec2<f32>(0.0);
            let dawn = cloud_l3_coordinates(p);
            frame.moon_phase = 1u;
            let next = cloud_l3_coordinates(p);
            frame.moon_phase = 7u;
            frame.day_time = 23999.0 / 24000.0;
            let before = cloud_l3_coordinates(p);
            output[0] = vec4<f32>(distance(dawn, next), distance(before, dawn), 0.0, 0.0);
        """)
        self.assertGreater(drift, 0.05)
        self.assertLess(seam, 0.00001)
