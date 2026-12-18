"""GPU checks for Plume's native dimension fallbacks and paired lamp control."""

import unittest

import test_gpu_adapters as gpu


@unittest.skipUnless(gpu.AVAILABLE, "optional wgpu runtime not installed")
class DimensionRegression(unittest.TestCase):
    setUpClass = classmethod(gpu.GpuAdapterRegression.setUpClass.__func__)
    execute = gpu.GpuAdapterRegression.execute

    def check_dimensions(self, body, expected, options=None):
        source = gpu.MATERIAL_INPUT + "struct SkyInput { color: vec4<f32>, direction: vec3<f32> }\n"
        source += "\n".join((gpu.ROOT / "horizon_lighting" / f"{name}.wgsl").read_text("utf-8")
                            for name in ("common", "gloss", "fog", "lighting", "water", "sky"))
        for dimension in (-1, 1):
            with self.subTest(dimension=dimension):
                result = self.execute(source, f"frame.dimension = {dimension};\n" + body, options)
                for sample, target in zip(result, expected):
                    self.assertAlmostEqual(sample, target, delta=0.00002)

    def test_surface_ignores_celestial_weather_and_preserves_emission(self):
        self.check_dimensions("""
            let p = vec3<f32>(2.0, 0.0, -4.0);
            let n = vec3<f32>(0.0, 1.0, 0.0);
            let white = vec3<f32>(1.0);
            let dark = vec3<f32>(0.0);
            frame.sun_direction = n;
            frame.light_direction = n;
            let clear = shade_surface(p, n, 1.0, white, 0.0, dark, false, false, 1.0);
            frame.sun_direction = -n;
            frame.moon_direction = n;
            frame.rain = 1.0;
            frame.thunder = 1.0;
            let night = shade_surface(p, n, 0.0, white, 0.0, dark, false, false, 0.0);
            let source = shade_surface(p, n, 0.0, white, 1.0, dark, false, false, 0.0);
            let hue = f32(frame.dimension) * (night.b - night.r);
            output[0] = vec4<f32>(distance(clear, night), f32(hue > 0.01),
                f32(all(night > vec3<f32>(0.01)) && all(night < vec3<f32>(0.06))),
                f32(all(source > white)));
        """, (0, 1, 1, 1))

    def test_native_sky_fog_and_mirror_mix_survive_overworld_features(self):
        self.check_dimensions("""
            let native = vec4<f32>(0.1, 0.2, 0.3, 0.7);
            let ray = vec3<f32>(0.0, 1.0, 0.0);
            frame.sun_direction = ray;
            frame.eye_light_smooth.y = 1.0;
            frame.fog_color = native.rgb;
            frame.fog_environment = vec2<f32>(16.0, 48.0);
            let p = vec3<f32>(0.0, 0.0, -32.0);
            let base = vec3<f32>(0.7);
            let mirror = water_environment(base, native.rgb, 0.25, p, ray);
            let fog = surface_fog(base, p);
            let expected = pow(0.5 * (pow(base, vec3<f32>(1.0/2.2))
                + pow(native.rgb, vec3<f32>(1.0/2.2))), vec3<f32>(2.2));
            output[0] = vec4<f32>(distance(sky(SkyInput(native, ray)), native),
                distance(mirror, mix(base, native.rgb, 0.25)), distance(fog, expected),
                distance(apply_custom_fog(base, 120.0), base));
        """, (0, 0, 0, 0), {"custom_fog": True})

    def test_colored_field_needs_block_light_access_and_respects_status(self):
        self.check_dimensions("""
            let p = vec3<f32>(0.0, 0.0, -4.0);
            test_light_field = vec4<f32>(1.0, 0.4, 0.1, 1.0);
            let sealed = block_surface_light(p, 0.0);
            let lit = block_surface_light(p, 0.95);
            let base = vec3<f32>(0.5);
            let vanilla = vec3<f32>(0.1, 0.3, 0.5);
            frame.night_vision = 1.0;
            let vision = respect_effects(lit, base, vanilla);
            frame.night_vision = 0.0;
            frame.darkness = 1.0;
            output[0] = vec4<f32>(length(sealed), f32(lit.r > lit.b && lit.r > 0.5),
                distance(vision, base * vanilla), distance(respect_effects(lit, base, vanilla), base * vanilla));
        """, (0, 1, 0, 0))

    def test_glossy_miss_has_no_overworld_environment(self):
        # A projection with zero clip.w forces a miss. A bright sentinel makes
        # any accidental call to the Overworld environment path observable.
        root = gpu.ROOT / "horizon_lighting"
        source = (root / "common.wgsl").read_text("utf-8") + (root / "gloss.wgsl").read_text("utf-8")
        source += """
            struct PostInput { uv: vec2<f32>, depth: f32 }
            struct TestSurface { present: bool, smoothness: f32, normal: vec3<f32>, data: f32 }
            fn surface_at(pixel: vec2<i32>) -> TestSurface {
                return TestSurface(true, 0.9, vec3<f32>(0.0, 1.0, 0.0), test_surface_data);
            }
            fn view_position(uv: vec2<f32>, depth: f32) -> vec3<f32> {
                return vec3<f32>(0.0, -1.0, -2.0);
            }
            fn depth_at(uv: vec2<f32>) -> f32 { return 0.0; }
            fn clouded_from_dome(base: vec3<f32>, origin: vec3<f32>, ray: vec3<f32>,
                                 strength: f32, steps: u32) -> vec3<f32> { return vec3<f32>(1.0); }
        """
        source += (root / "post/reflections.wgsl").read_text("utf-8").replace(
            "scene_depth", "opaque_depth").replace("scene_color", "opaque_color").replace(
            "linear_sampler", "reflection_sampler")
        for data in (-1.0, 1.0):
            with self.subTest(data=data):
                values = self.execute(source, f"test_surface_data = {data};\n" + """
                    frame.resolution = vec2<f32>(1920.0, 1200.0);
                    let input = PostInput(vec2<f32>(0.5), 0.5);
                    frame.dimension = 0;
                    let before = post(input).rgb;
                    frame.dimension = -1;
                    let nether = post(input).rgb;
                    frame.dimension = 1;
                    let end = post(input).rgb;
                    frame.dimension = 0;
                    output[0] = vec4<f32>(length(before), length(nether), length(end),
                        distance(before, post(input).rgb));
                """)
                self.assertGreater(values[0], 0.1)
                self.assertEqual(values[1:], (0.0, 0.0, 0.0))
