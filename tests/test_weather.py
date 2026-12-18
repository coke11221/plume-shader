"""Production shader checks for damp surfaces, post-storm skies and sunshowers."""

import unittest

import test_gpu_adapters as gpu


@unittest.skipUnless(gpu.AVAILABLE, "optional wgpu runtime not installed")
class WeatherRegression(unittest.TestCase):
    setUpClass = classmethod(gpu.GpuAdapterRegression.setUpClass.__func__)
    execute = gpu.GpuAdapterRegression.execute
    source = (gpu.ROOT / "horizon_lighting/common.wgsl").read_text("utf-8")

    def test_drying_opens_the_sky_before_the_last_water_evaporates(self):
        cloud, paving, clearing, dry = self.execute(self.source, """
            frame.rain = 0.0;
            frame.wetness = 0.42;
            let cover = cloud_weather();
            let soaked = surface_moisture(frame.rain, frame.wetness);
            frame.wetness = 0.115;
            let contrast = surface_moisture(frame.rain, frame.wetness) - cloud_weather();
            frame.wetness = 0.0;
            output[0] = vec4<f32>(cover, soaked, contrast, cloud_weather() + surface_moisture(0.0, 0.0));
        """)
        self.assertTrue(0.38 < cloud < 0.75)
        self.assertGreater(paving, 0.85)
        self.assertGreater(clearing, 0.32)
        self.assertEqual(dry, 0.0)

    def test_cover_and_wetness_are_continuous_through_the_shower(self):
        jump, backwards, cloud, paving = self.execute(self.source, """
            frame.wetness = 0.22;
            var error = vec2<f32>(0.0);
            var old = vec2<f32>(cloud_weather(), surface_moisture(0.0, frame.wetness));
            for (var i = 1; i <= 200; i++) {
                frame.rain = f32(i) * 0.005;
                let next_step = vec2<f32>(cloud_weather(), surface_moisture(frame.rain, frame.wetness));
                let d = next_step - old;
                error = max(error, vec2<f32>(max(d.x, d.y), -min(d.x, d.y)));
                old = next_step;
            }
            output[0] = vec4<f32>(error, old);
        """)
        self.assertLess(jump, 0.011)
        self.assertLess(backwards, 0.00001)
        self.assertAlmostEqual(cloud, 1.0)
        self.assertAlmostEqual(paving, 1.0)

    def test_rainbow_follows_the_sun_and_has_a_red_outer_edge(self):
        red, blue, opposite, peak = self.execute(self.source, """
            frame.rain = 0.32;
            frame.sun_direction = vec3<f32>(0.96, 0.28, 0.0);
            let vertical = vec3<f32>(-0.28, 0.96, 0.0);
            let outer = -frame.sun_direction * 0.742 + vertical * sqrt(1.0 - 0.742 * 0.742);
            let inner = -frame.sun_direction * 0.765 + vertical * sqrt(1.0 - 0.765 * 0.765);
            let sky = vec3<f32>(0.44);
            let rim = rainbow_light(outer, sky);
            let violet = rainbow_light(inner, sky);
            frame.sun_direction.x *= -1.0;
            let old = rainbow_light(outer, sky);
            let mirrored = rainbow_light(vec3<f32>(-outer.x, outer.yz), sky);
            output[0] = vec4<f32>(rim.r - rim.b, violet.b - violet.r, length(old) + distance(rim, mirrored), rim.r);
        """)
        self.assertGreater(red, 0.08)
        self.assertGreater(blue, 0.06)
        self.assertAlmostEqual(opposite, 0.0, delta=0.00001)
        self.assertTrue(0.12 < peak < 0.38)

    def test_rainbow_requires_daylight_droplets_and_overworld_air(self):
        no_drops, night, storm, excluded = self.execute(self.source, """
            let ray = normalize(vec3<f32>(-0.91, 0.41, 0.0));
            let sky = vec3<f32>(0.35);
            frame.sun_direction = vec3<f32>(0.96, 0.28, 0.0);
            let dry = rainbow_light(ray, sky);
            frame.rain = 0.30;
            let control = length(rainbow_light(ray, sky));
            frame.sun_direction.y = -0.28;
            let dark = rainbow_light(ray, sky);
            frame.sun_direction.y = 0.28;
            frame.rain = 1.0;
            let full = rainbow_light(ray, sky);
            frame.rain = 0.30;
            frame.eye_in = 1u;
            var invalid = rainbow_light(ray, sky);
            frame.eye_in = 0u;
            frame.dimension = -1;
            invalid += rainbow_light(ray, sky);
            frame.dimension = 1;
            invalid += rainbow_light(ray, sky);
            output[0] = vec4<f32>(length(dry), length(dark), length(full), length(invalid) + f32(control < 0.06));
        """)
        self.assertEqual((no_drops, night, storm, excluded), (0.0,) * 4)
