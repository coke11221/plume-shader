"""Check neutral surfaces through both production stages in open daylight and moonlight."""
import unittest

import test_gpu_adapters as adapters


@unittest.skipUnless(adapters.AVAILABLE, "optional wgpu runtime not installed")
class CategoryLighting(unittest.TestCase):
    setUpClass = classmethod(adapters.GpuAdapterRegression.setUpClass.__func__)
    execute = adapters.GpuAdapterRegression.execute

    def test_neutral_entity_and_terrain_share_celestial_colour(self):
        source = adapters.ENTITY_INPUT + adapters.MATERIAL_INPUT + "\n".join(
            (adapters.ROOT / "horizon_lighting" / f"{name}.wgsl").read_text("utf-8")
            for name in ("common", "gloss", "fog", "lighting", "water", "material", "entity"))
        body = """
            frame.sun_direction = normalize(vec3<f32>(SUN));
            frame.moon_direction = -frame.sun_direction;
            frame.light_direction = select(frame.moon_direction, frame.sun_direction, frame.sun_direction.y > 0.0);
            frame.fog_render = vec2<f32>(64.0, 192.0);
            frame.fog_environment = frame.fog_render;
            frame.eye_light_smooth.y = 1.0;
            shadow = 1.0;
            var tile: MaterialInput;
            tile.albedo = vec4<f32>(0.4, 0.4, 0.4, 0.7);
            tile.tint = vec4<f32>(1.0);
            tile.shaded_tint = tile.tint;
            tile.shade = 1.0;
            tile.ao = 1.0;
            tile.light.y = 1.0;
            tile.normal.y = 1.0;
            tile.position = vec3<f32>(0.0, -1.0, -6.0);
            var mob: EntityInput;
            mob.albedo = tile.albedo;
            mob.tint = tile.tint;
            mob.shade = 0.5;
            mob.normal = tile.normal;
            mob.light = tile.light;
            mob.position = tile.position;
            let terrain = shade_material(tile).color.rgb;
            let actor = entity(mob).color;
            mob.light_source_tier = 3u;
            let glow = entity(mob).color.rgb;
            output[0] = vec4<f32>(distance(normalize(terrain), normalize(actor.rgb)),
                length(actor.rgb), actor.a, length(glow) - length(actor.rgb));
        """
        levels = {}
        for phase, sun in (("noon", "0,1,0"), ("sunset", "1,0.08,0"), ("night", "0,-1,0")):
            with self.subTest(phase=phase):
                error, level, alpha, emission = self.execute(source, body.replace("SUN", sun))
                levels[phase] = level
                self.assertGreater(level, 0)
                self.assertAlmostEqual(alpha, 0.7, places=5)
                self.assertGreater(emission, 0)
                # Ignore material-specific intensity gains, bound the RGB angle to ~3 degrees.
                self.assertLess(error, 0.05)
        self.assertGreater(levels["noon"], levels["night"])
