"""Focused AO invariants, executing production helpers without duplicating adapters."""
import json
import unittest
import test_gpu_adapters as adapters


@unittest.skipUnless(adapters.AVAILABLE, "optional wgpu runtime not installed")
class ContactRegression(unittest.TestCase):
    setUpClass = classmethod(adapters.GpuAdapterRegression.setUpClass.__func__)
    execute = adapters.GpuAdapterRegression.execute

    @classmethod
    def tearDownClass(cls):
        path = adapters.ROOT / 'validation' / adapters.PACK_VERSION / 'contact-gpu.json'
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps({'adapter': dict(cls.adapter.info), 'cases': cls.results}, indent=2))

    test_local_contacts = adapters.GpuAdapterRegression.test_contact_occlusion_is_local_and_above_the_receiver

    def test_grazing_self_occlusion_is_rejected(self):
        source = adapters.production_function('post/contact_ao.wgsl', 'contact_weight')
        grazing, corner, rotated, opposite = self.execute(source, '''
            output[0] = vec4<f32>(
                contact_weight(vec3<f32>(0.4, 0.025, 0.0), vec3<f32>(0.0, 1.0, 0.0)),
                contact_weight(vec3<f32>(0.2, 0.2, 0.0), vec3<f32>(0.0, 1.0, 0.0)),
                contact_weight(vec3<f32>(0.2, 0.0, 0.2), vec3<f32>(1.0, 0.0, 0.0)),
                contact_weight(vec3<f32>(0.2, 0.2, 0.0), vec3<f32>(0.0, -1.0, 0.0)));
        ''')
        self.assertEqual(grazing, 0)
        self.assertGreater(corner, .8)
        self.assertAlmostEqual(corner, rotated)
        self.assertEqual(opposite, 0)

    def test_normal_codes_distinguish_faces_and_reject_bumped_approximations(self):
        source = adapters.production_function('post/contact_ao.wgsl', 'contact_normal_code')
        values = self.execute(source, """
            output[0] = vec4<f32>(contact_normal_code(vec3<f32>(0.0, 1.0, 0.0)),
                contact_normal_code(vec3<f32>(0.0, -1.0, 0.0)),
                contact_normal_code(vec3<f32>(1.0, 0.0, 0.0)),
                contact_normal_code(normalize(vec3<f32>(0.3, 1.0, 0.0))));
        """)
        self.assertEqual(values, (4, 3, 2, 0))

    def test_history_requires_the_previous_frame_same_face_and_surface(self):
        source = adapters.production_function('post/contact_ao.wgsl', 'contact_confidence')
        values = self.execute(source, """
            let old = vec4<f32>(0.18, 3.25, 4.0, 1024.0);
            output[0] = vec4<f32>(contact_confidence(old, 1024.0, 4.0, 3.25, 0.17),
                contact_confidence(old, 1023.0, 4.0, 3.25, 0.17),
                contact_confidence(old, 1024.0, 2.0, 3.25, 0.17),
                contact_confidence(old, 1024.0, 4.0, 3.35, 0.17));
        """)
        self.assertEqual(values, (1, 0, 0, 0))

    def test_history_yields_to_new_occlusion_and_ignores_invalid_normals(self):
        source = adapters.production_function('post/contact_ao.wgsl', 'contact_confidence')
        full, partial, removed, bumped = self.execute(source, """
            let old = vec4<f32>(0.18, 5.0, 3.0, 1.0);
            let unknown = vec4<f32>(0.18, 5.0, 0.0, 1.0);
            output[0] = vec4<f32>(contact_confidence(old, 1.0, 3.0, 5.0, 0.18),
                contact_confidence(old, 1.0, 3.0, 5.0, 0.11),
                contact_confidence(old, 1.0, 3.0, 5.0, 0.0),
                contact_confidence(unknown, 1.0, 0.0, 5.0, 0.18));
        """)
        self.assertEqual((full, removed, bumped), (1, 0, 0))
        self.assertLess(0, partial)
        self.assertLess(partial, full)

    def test_foliage_and_emissive_surfaces_are_ineligible(self):
        source = 'const SURFACE_DATA_BASE: u32 = 0x00800000u; const BLOOM_EMISSIVE: u32 = 32u; const BLOOM_FOLIAGE: u32 = 64u;\n'
        source += '\n'.join(adapters.production_function('gloss.wgsl', name) for name in
            ('surface_data_bits', 'encode_surface_data', 'receives_contact_ao'))
        result = self.execute(source, """
            let c = vec3<f32>(0.04);
            output[0] = vec4<f32>(f32(receives_contact_ao(encode_surface_data(c, false, false, false, 0.0))),
                f32(receives_contact_ao(encode_surface_data(c, false, true, false, 0.0))),
                f32(receives_contact_ao(encode_surface_data(c, false, false, true, 0.0))),
                f32(receives_contact_ao(encode_surface_data(c, true, false, true, 0.0))));
        """)
        self.assertEqual(result, (1, 0, 0, 0))

    def test_sunlight_and_highlights_are_protected_without_brightening(self):
        source = '\n'.join(adapters.production_function('gloss.wgsl', name) for name in
            ('surface_data_bits', 'encode_surface_data'))
        source = 'const SURFACE_DATA_BASE: u32 = 0x00800000u; const BLOOM_EMISSIVE: u32 = 32u; const BLOOM_FOLIAGE: u32 = 64u;\n' + source
        source += '\n' + adapters.production_function('post/composite.wgsl', 'contact_ambient_fraction')
        lit, shaded, highlight, night = self.execute(source, '''
            frame.sun_direction = vec3<f32>(0.0, 1.0, 0.0);
            let data = encode_surface_data(vec3<f32>(0.04), false, false, false, 0.0);
            let n = vec3<f32>(0.0, 1.0, 0.0);
            let lit = contact_ambient_fraction(n, data);
            let shaded = contact_ambient_fraction(-n, data);
            let glow = encode_surface_data(vec3<f32>(0.04), false, false, false, 3.1);
            let highlight = contact_ambient_fraction(n, glow);
            frame.sun_direction = -frame.sun_direction;
            output[0] = vec4<f32>(lit, shaded, highlight, contact_ambient_fraction(n, data));
        ''')
        self.assertLess(lit, .25)
        self.assertEqual(shaded, 1)
        self.assertLess(highlight, lit)
        self.assertEqual(night, 1)
        self.assertTrue(all(0 <= v <= 1 for v in (lit, shaded, highlight, night)))
