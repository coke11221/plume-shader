"""Dedicated GPU caustic checks using the existing adapter harness without its suite."""
import json
import unittest
import test_gpu_adapters as gpu

@unittest.skipUnless(gpu.AVAILABLE, 'optional wgpu runtime not installed')
class CausticRegression(unittest.TestCase):
    setUpClass = classmethod(gpu.GpuAdapterRegression.setUpClass.__func__)
    execute = gpu.GpuAdapterRegression.execute

    @classmethod
    def tearDownClass(cls):
        folder = gpu.ROOT / 'validation' / gpu.PACK_VERSION / 'caustic-tests'
        folder.mkdir(parents=True, exist_ok=True)
        (folder / 'gpu.json').write_text(json.dumps({'adapter': dict(cls.adapter.info), 'cases': cls.results}, indent=2))

    def run_field(self, body, constants=None):
        return self.execute((gpu.ROOT / 'horizon_lighting/common.wgsl').read_text(), '''
            frame.sun_direction = normalize(vec3<f32>(0.3, 0.9, 0.2));
            frame.resolution = vec2<f32>(1920.0, 1080.0);
            let up = vec3<f32>(0.0, 1.0, 0.0);
        ''' + body, constants)

    def test_dry_deep_distant_and_unlit_remain_neutral(self):
        result = self.run_field('''
            let p = vec3<f32>(3.0, -2.0, 4.0);
            let dry = water_caustic_gain(p, up, 0.0, 3.0);
            let deep = water_caustic_gain(p, up, 16.0, 3.0);
            let far = water_caustic_gain(p * 100.0, up, 2.0, 3.0);
            frame.sun_direction = vec3<f32>(0.0, -1.0, 0.0);
            output[0] = vec4<f32>(dry, deep, far, water_caustic_gain(p, up, 2.0, 3.0));
        ''')
        for value in result:
            self.assertEqual(value, 1.0)

    def test_bounded_animation_and_hourly_wrap(self):
        body = '''
            var change = 0.0; var wrap = 0.0; var minimum = 2.0; var maximum = 0.0;
            for (var i = 0u; i < 64u; i++) {
                let p = vec3<f32>(f32(i % 8u) * 1.7, -2.0, f32(i / 8u) * 1.7);
                let a = water_caustic_gain(p, up, 2.5, 0.0);
                let b = water_caustic_gain(p, up, 2.5, 12.0);
                change += abs(b-a);
                wrap += abs(water_caustic_gain(p, up, 2.5, 3600.0)-a);
                minimum = min(minimum, min(a,b)); maximum = max(maximum, max(a,b));
            }
            output[0] = vec4<f32>(change, wrap, minimum, maximum);
        '''
        values = self.run_field(body)
        self.assertGreater(values[0], 0.01)
        self.assertLess(values[1], 0.0001)
        self.assertGreaterEqual(values[2], 0.9399)
        self.assertLessEqual(values[3], 1.2401)
        frozen = self.run_field(body, {'water_speed': 0.0})
        self.assertLess(frozen[0], 0.00001)
        disabled = self.run_field(body, {'water_ripples': 0.0})
        self.assertEqual(disabled[2:], (1.0, 1.0))
    def test_solid_roof_and_non_solid_receivers_preserve_lighting(self):
        source = '\n'.join((gpu.ROOT / 'horizon_lighting' / f'{name}.wgsl').read_text()
                           for name in ('common', 'gloss', 'lighting'))
        source += '''
            fn receiver(p: vec3<f32>, solid: bool) -> vec3<f32> {
                return shade_surface_with_celestial_response(p, vec3<f32>(0.0, 1.0, 0.0), 1.0,
                    vec3<f32>(0.5), 0.0, vec3<f32>(0.0), false, false, false, solid, 0.0,
                    vec4<f32>(0.0), vec4<f32>(0.0), vec3<f32>(0.0, 1.0, 0.0)).rgb;
            }
        '''
        result = self.execute(source, '''
            frame.sun_direction = normalize(vec3<f32>(0.3, 0.9, 0.2));
            frame.light_direction = frame.sun_direction;
            frame.resolution = vec2<f32>(1920.0, 1080.0);
            frame.time = 12.0;
            frame.sky_color = vec3<f32>(0.4, 0.6, 0.9);
            frame.fog_color = frame.sky_color;
            let p = vec3<f32>(3.0, -2.0, 4.0);
            shadow = 0.0; test_water_length = 0.0; let roof_dry = receiver(p, true);
            test_water_length = 2.5; let roof_wet = receiver(p, true);
            shadow = 1.0; let lit_wet = receiver(p, true); let plant_wet = receiver(p, false);
            test_water_length = 0.0; let lit_dry = receiver(p, true); let plant_dry = receiver(p, false);
            frame.eye_in = 1u; let underwater_dry = receiver(p, true);
            test_water_length = 2.5; let underwater_wet = receiver(p, true);
            output[0] = vec4<f32>(length(roof_dry-roof_wet), length(lit_dry-lit_wet),
                                  length(plant_dry-plant_wet), length(underwater_wet-underwater_dry));
        ''', {'procedural_clouds': False})
        self.assertLess(result[0], 0.00001)
        self.assertGreater(result[1], 0.00001)
        self.assertLess(result[2], 0.00001)
        self.assertGreater(result[3], 0.00001)

