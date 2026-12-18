override wetness_strength: f32 = 1.0;
override wet_in_clear: bool = false;
override dry_sun_strength: f32 = 1.0;
override contact_ao: bool = quality_preset >= PRESET_BALANCED;
override surface_micro_relief: bool = quality_preset >= PRESET_BALANCED;

// Sprite tags follow declaration order in the manifest.
const ROOTED_GRASS: u32 = 1u;
const TALL_LOWER: u32 = 2u;
const THIN_GROUND_LEAF: u32 = 4u;

fn material(input: MaterialInput) -> Surface {
    if input.translucent {
        if input.albedo.a < 0.01 { return Surface(vec4<f32>(0.0)); }
        if pack_underwater() && input.fluid == 1u {
            return submerged_interface(input);
        }
        return shade_material(input);
    }
    // Engine coverage handles solid early-Z and cutout alpha testing before shading.
    return Surface(vec4<f32>(shade_material(input).color.rgb, input.albedo.a));
}

fn tex_height(texel: vec4<f32>, fallback: f32) -> f32 {
    if texel.a < 0.5 { return fallback; }
    return sqrt(max(dot(texel.rgb, vec3<f32>(0.2126, 0.7152, 0.0722)), 0.0));
}

struct BlockMaps {
    normal: vec3<f32>,
    ao: f32,
    specular: vec4<f32>,
    has_normal: bool,
    has_specular: bool,
}

fn mapped_normal(n: vec3<f32>, basis: vec4<f32>, encoded: vec2<f32>) -> vec3<f32> {
    let t = basis.xyz - n * dot(n, basis.xyz);
    let len2 = dot(t, t);
    if len2 < 0.0001 || len2 > 4.0 || abs(basis.w) < 0.5 { return n; }
    let tangent = t * inverseSqrt(len2);
    let bitangent = cross(n, tangent) * basis.w;
    let slope = 2.0 * encoded - 1.0;
    // Both 127 and 128 occur in flat RG8 normal maps.
    let xy = select(slope, vec2<f32>(0.0), abs(slope) < vec2<f32>(0.0041));
    let z = sqrt(max(1.0 - dot(xy, xy), 0.0001));
    return safe_direction(tangent * xy.x + bitangent * xy.y + n * z);
}

fn read_block_maps(input: MaterialInput, n: vec3<f32>, eligible: bool) -> BlockMaps {
    var maps = BlockMaps(n, 1.0, vec4<f32>(0.0), false, false);
    if !eligible || !block_pbr_maps() { return maps; }
    // Horizon's default helpers follow the diffuse sprite's mip footprint.
    // Presence is pack-wide. Detect missing data on this sprite separately.
    let normal = block_normal_map(input.uv);
    maps.has_normal = any(abs(normal - vec4<f32>(0.5, 0.5, 1.0, 1.0)) > vec4<f32>(0.0021));
    if maps.has_normal {
        maps.normal = mapped_normal(n, input.tangent, normal.rg);
        maps.ao = mix(0.35, 1.0, normal.b);
    }
    let spec = block_specular_map(input.uv);
    maps.has_specular = any(spec > vec4<f32>(0.0001));
    if maps.has_specular {
        // 255 means no emission, not the brightest texel. Avoid averaging
        // that sentinel into the intensities of adjacent luminous inlays.
        var glow = 0.0;
        if spec.a > 0.0 && spec.a < 0.9981 {
            let texel = block_specular_map_level(input.uv, 0.0).a;
            glow = select(texel, 0.0, texel >= 0.9981);
        }
        maps.specular = vec4<f32>(spec.rgb, glow);
    }
    return maps;
}

fn leaf_chord(uv: vec2<f32>, n: vec3<f32>, tangent: vec4<f32>, sun: vec3<f32>) -> f32 {
    // Reconstruct the receiver inside its own unit cube from the texture
    // basis. Unlike fract(world), this follows the leaf when wind moves it
    // across a block boundary. A small inset represents the visible layer.
    let bitangent = cross(n, tangent.xyz) * tangent.w;
    let local = clamp(vec3<f32>(0.5) + 0.44 * n
        + (uv.x - 0.5) * tangent.xyz + (uv.y - 0.5) * bitangent,
        vec3<f32>(0.005), vec3<f32>(0.995));
    let to_edge = select(local, 1.0 - local, sun > vec3<f32>(0.0));
    let path = to_edge / max(abs(sun), vec3<f32>(0.0001));
    return min(path.x, min(path.y, path.z));
}

fn leaf_scatter(input: MaterialInput, n: vec3<f32>, vein: f32) -> vec2<f32> {
    if frame.sun_direction.y <= 0.0 || frame.has_shadow == 0u
        || quality_preset == PRESET_LITE || input.light.y <= 0.42 { return vec2<f32>(0.0); }
    let sun = frame.sun_direction;
    let angle = dot(n, sun);
    let behind = smoothstep(0.015, 0.94, -angle);
    let sky = smoothstep(0.42, 0.94, input.light.y);
    let crown = max(n.y, 0.0);
    let wall = 1.0 - abs(n.y);
    let grazing = 1.0 - smoothstep(0.33, 0.86, sun.y);
    let front = smoothstep(0.0, 0.28, angle);
    let tangent = wall * (1.0 - front) * (1.0 - behind);
    // Strong transmission is reserved for grazing and backlit clusters.
    // A face already in direct light gets a small share of its waxy
    // return from inside the leaf, with no second full-strength light.
    let skin_light = (0.026 + 0.38 * grazing) * crown + 0.042 * max(angle, 0.0) * wall;
    let amount = (mix(0.12, 1.58, grazing) * tangent
        + 1.53 * mix(0.05, 1.0, wall) * behind + skin_light) * sky;
    if amount < 0.001 { return vec2<f32>(0.0); }
    let chord = leaf_chord(input.uv, n, input.tangent, sun);
    // Sample inside the cluster. Sunward faces see light through a shallow
    // layer and away-facing ones see the full path to the entry point.
    let near_face = crown + front * wall;
    let inset = 0.16 * tangent + 0.06 * near_face;
    let reach = mix(max(chord, 0.24 * near_face), 1.18, tangent);
    let ray = leaf_entry_sun(input.position - n * inset, reach);
    if ray.x <= 0.0 { return vec2<f32>(0.0); }
    let local = block_texture_level(input.uv, 1.65);
    let density = mix(1.26, 0.78, vein) * mix(0.88, 1.0, local.a);
    // Let partially covered side rays keep a little more energy, but
    // never treat a gap in a deep cluster as a fresh white highlight.
    let back_path = 0.64 * chord + 0.47 * reach * ray.y;
    let side_path = 0.040 + 0.143 * chord + 0.340 * reach * ray.y + 0.09 * (1.0 - ray.x);
    let through = mix(back_path, side_path, tangent);
    let surface = 0.024 + 0.15 * chord + 0.095 * ray.y + 0.13 * (1.0 - vein);
    let depth = mix(through, surface, near_face);
    let thickness = (0.024 + 0.085 * (1.0 - vein) + depth) * density;
    // Preserve the thin rim and deep shade. Let a little more of the
    // transmitted light survive in between without moving the boundary.
    let middle = smoothstep(0.14, 0.40, thickness) * (1.0 - smoothstep(0.54, 0.95, thickness));
    let power = mix(0.36 + 0.40 * tangent, -0.16, middle);
    let incident = ray.x * mix(1.0, ray.x, power);
    return vec2<f32>(amount * incident, thickness * (1.0 - 0.135 * middle));
}

// A blade or petal has no back wall to trace. Use the blade's height,
// its native texture and the path of the light across the sprite instead.
fn plant_scatter(input: MaterialInput, n: vec3<f32>) -> vec2<f32> {
    let sun = frame.sun_direction;
    if sun.y <= 0.0 || input.light.y <= 0.32 { return vec2<f32>(0.0); }
    var height = clamp(1.0 - input.uv.y, 0.0, 1.0);
    if (input.tags & TALL_LOWER) != 0u { height *= 0.5; }
    if input.material == 43u { height = 0.5 + 0.5 * height; }
    // Cane, vines and hanging plants repeat along their length. Avoid
    // drawing a bright stripe at every join. Ground litter lies flat.
    if input.material == 44u { height = 0.56; }
    if input.material == 47u { height = 0.41; }
    let incidence = abs(dot(n, sun));
    let across = (input.uv.x - 0.5) * dot(input.tangent.xyz, sun);
    let tip = smoothstep(0.04, 0.91, height + across * (0.52 * height));
    let dye = max(input.albedo.r, max(input.albedo.g, input.albedo.b));
    let vein = smoothstep(0.04, 0.92, sqrt(dye));
    // Only the thinner tips carry much light when viewed across the sun.
    // Near alignment the body of the blade also transmits coloured light.
    let phase = foliage_forward(dot(safe_direction(input.position), sun));
    let path = 0.095 + mix(0.72, 0.34, phase) * (1.0 - tip) + 0.15 * (1.0 - vein);
    let slant = 1.0 - smoothstep(0.32, 0.95, sun.y);
    let strength = (0.07 + 0.79 * tip) * (0.32 + 0.68 * vein)
        * (0.45 + 0.55 * incidence) * (0.21 + 0.79 * slant);
    let backlight = mix(0.23, 1.30, phase);
    return vec2<f32>(strength * backlight, path);
}

fn window_colour(lit: vec3<f32>, alpha: f32, pane: vec4<f32>,
                 background: vec3<f32>, strength: f32) -> vec4<f32> {
    // Alpha blending can only darken all three background channels equally.
    // Replace a bounded part of it with the dyed opaque snapshot, leaving
    // the remaining fraction to the engine for water and other panes behind.
    let dye = glass_spectrum(pane);
    let density = 1.0 - min(dye.r, min(dye.g, dye.b));
    let fraction = (1.0 - alpha) * min(2.5 * alpha, 0.74) * density * strength;
    let opacity = alpha + fraction;
    let colour = (lit * alpha + background * dye * fraction) / max(opacity, 0.0001);
    return vec4<f32>(colour, opacity);
}

// Reuse two bands of the seamless noise atlas in fixed world coordinates.
// Wide shallow depressions retain a smoother film than raised stone when
// drying. No screen-space noise or animated highlights on the paving.
fn pavement_film(world: vec3<f32>, wet: f32) -> f32 {
    let uv = world.xz * 0.083 + world.y * vec2<f32>(0.063, -0.037);
    let noise = textureSampleLevel(cloud_noise, cloud_noise_sampler, uv, 0.0);
    let level = dot(noise.rb, vec2<f32>(0.67, 0.33));
    return smoothstep(0.61, 0.78, level + 0.22 * wet);
}

fn shade_material(input: MaterialInput) -> Surface {
    let vanilla_base = input.albedo.rgb * input.shaded_tint.rgb;
    let alpha = input.albedo.a * input.shaded_tint.a;
    if !uses_pack_lighting() || frame.eye_in == 2u || (frame.dimension == -1 && input.fluid == 1u) {
        let fallback_dynamic = select(vec3<f32>(0.0), input.colored_light * dynamic_light_strength, dynamic_lights);
        return Surface(vec4<f32>(surface_fog(vanilla_base * (input.lightmap + fallback_dynamic), input.position), alpha));
    }
    if input.fluid == 1u && input.translucent { return shade_water(input); }
    // Preserve baked tint, AO and model shade. Normals face the camera and do
    // not identify the model's original shade (notably water viewed from below).
    // Guard against degenerate/NaN derivative normals on subpixel grazing faces (e.g. bamboo stalks).
    let raw_n = input.normal;
    let n_len_sq = dot(raw_n, raw_n);
    let n = select(safe_direction(-input.position),
        raw_n * inverseSqrt(max(n_len_sq, 0.0001)),
        n_len_sq > 0.0001 && n_len_sq < 4.0);
    let grass = is_thin_plant(input.material);
    let blade = input.material == 40u || input.material == 43u || input.material == 44u
        || (input.material == 47u && (input.tags & THIN_GROUND_LEAF) != 0u);
    let leaves = input.material == 42u;
    let stalk = input.material == 48u;
    let grass_surface = grass || input.material == 41u || stalk;
    var wetness = 0.0;
    let overworld = frame.dimension == 0;
    let solid_terrain = overworld && !input.translucent && input.fluid == 0u && frame.eye_in == 0u;
    // Use the original biome-tinted pigment so soil and autumn leaves keep their hues.
    let green_receiver = overworld && (grass_surface || leaves)
        && vanilla_base.g > max(vanilla_base.r, vanilla_base.b);
    if solid_terrain {
        // Free water forms a sheen well before the rain transition reaches its peak.
        let rain = clamp(frame.rain, 0.0, 1.0);
        let moisture = select(surface_moisture(rain, frame.wetness), 1.0, wet_in_clear);
        // Upward faces collect more water. Exposed sides still develop a film.
        let exposure = select(mix(0.72, 1.0, smoothstep(-0.65, 0.95, n.y)), 1.0, grass || stalk);
        // Baked skylight can lose levels near terrain edges and foliage even on open tops.
        wetness = moisture * wetness_strength * smoothstep(0.55, 0.82, input.light.y) * exposure;
    }
    // Moisture changes the brightness of the original pigment uniformly across RGB.
    let darkening = select(0.32, 0.24, green_receiver);
    let base = vanilla_base * (1.0 - wetness * darkening);
    let soft_foliage = grass || leaves || stalk;
    let top = n.y >= 0.98;
    var wet_smoothness = select(0.86, 0.73, soft_foliage);
    var wet_f0 = select(0.050, 0.030, soft_foliage);
    var coating = wetness;
    if top && wetness > 0.0 && (input.material == 60u || input.material == 0u) {
        let pool = pavement_film(input.position + frame.camera_position, wetness);
        wet_smoothness = mix(0.71, 0.985, pool);
        wet_f0 = mix(0.030, 0.075, pool);
        coating += (1.0 - coating) * wetness * pool;
    }
    let window = input.material == 30u && input.translucent && overworld && frame.eye_in == 0u;
    let maps = read_block_maps(input, n, !input.translucent && input.fluid == 0u && !soft_foliage);
    let map_glow = maps.specular.a;
    let emission = select(input.emission, 0.0, maps.has_specular);
    let emissive = max(emission, map_glow) > 0.0;
    var dry_finish = select(vec2<f32>(0.0), surface_finish(input.material), solid_terrain || top || window);
    if maps.has_specular {
        // LabPBR G values 0..229 encode dielectric F0. For metal IDs use
        // the supplied pigment as the conductor colour.
        dry_finish = vec2<f32>(maps.specular.r, f32(maps.specular.g >= 229.5 / 255.0));
    }
    var finish = dry_finish;
    finish.x = mix(finish.x, max(finish.x, wet_smoothness), coating);
    var dry_f0 = surface_f0(base, finish.y);
    if maps.has_specular {
        dry_f0 = select(vec3<f32>(maps.specular.g), clamp(input.albedo.rgb,
            vec3<f32>(0.02), vec3<f32>(0.98)), finish.y > 0.0);
    }
    let f0 = min(dry_f0 + vec3<f32>(coating * (1.0 - finish.y) * wet_f0), vec3<f32>(1.0));
    // Balance diffuse energy cleanly on top metallic faces.
    let local_metalness = select(0.0, finish.y, top || maps.has_specular);
    var relief_fade = 0.0;
    var n_bump = maps.normal;
    var relief_tint = 1.0;
    if surface_micro_relief && solid_terrain && !leaves && !grass_surface && input.material != 61u
        && !emissive && length(input.tangent.xyz) > 0.5 && !maps.has_normal && !maps.has_specular {
        let relief_far = select(24.0, 16.0, quality_preset <= PRESET_BALANCED);
        let relief_near = select(8.0, 6.0, quality_preset <= PRESET_BALANCED);
        let dist_fade = 1.0 - smoothstep(relief_near, relief_far, length(input.position));
        let relief_scale = select(0.55, 0.15, dry_finish.x > 0.0);
        relief_fade = dist_fade * relief_scale;
        if relief_fade > 0.0 {
            let tex_size = max(block_texture_size(), vec2<f32>(16.0));
            let inv_tex = 1.0 / tex_size;
            let texel = fract(input.uv * (tex_size / 16.0)) * 16.0;
            let h0 = tex_height(input.albedo, 0.0);
            let h_l = select(h0, tex_height(block_texture_level(input.uv - vec2<f32>(inv_tex.x, 0.0), 0.0), h0), texel.x > 0.75);
            let h_r = select(h0, tex_height(block_texture_level(input.uv + vec2<f32>(inv_tex.x, 0.0), 0.0), h0), texel.x < 15.25);
            let h_u = select(h0, tex_height(block_texture_level(input.uv - vec2<f32>(0.0, inv_tex.y), 0.0), h0), texel.y > 0.75);
            let h_d = select(h0, tex_height(block_texture_level(input.uv + vec2<f32>(0.0, inv_tex.y), 0.0), h0), texel.y < 15.25);
            let dhdx = clamp((h_r - h_l) * select(1.0, 0.5, texel.x > 0.75 && texel.x < 15.25), -0.24, 0.24);
            let dhdy = clamp((h_d - h_u) * select(1.0, 0.5, texel.y > 0.75 && texel.y < 15.25), -0.24, 0.24);
            let ortho_t = input.tangent.xyz - n * dot(n, input.tangent.xyz);
            let ortho_t_sq = dot(ortho_t, ortho_t);
            if ortho_t_sq > 0.0001 && ortho_t_sq < 4.0 {
                let tangent_dir = ortho_t * inverseSqrt(ortho_t_sq);
                let bitangent_dir = cross(n, tangent_dir) * input.tangent.w;
                n_bump = safe_direction(n - (0.65 * relief_fade) * (dhdx * tangent_dir + dhdy * bitangent_dir));
                let avg_h = 0.25 * (h_l + h_r + h_u + h_d);
                let crevice = clamp(avg_h - h0, 0.0, 0.14);
                let ridge = clamp(h0 - avg_h, 0.0, 0.12);
                let sky_tilt = clamp(1.0 + 0.08 * (n_bump.y - n.y) * relief_fade, 0.92, 1.08);
                // Keep stone/mineral micro-relief crisp and clean without muddy crevice smudging.
                relief_tint = clamp((1.0 - crevice * 0.35 * relief_fade + ridge * 0.14 * relief_fade) * sky_tilt, 0.90, 1.08);
            }
        }
    }
    let gloss = surface_gloss_strength();
    let dirt_surface = solid_terrain && (input.material == 61u || (input.material == 41u && !green_receiver));
    var diffuse_base = base * (1.0 - local_metalness * 0.65 * min(gloss, 1.0)) * relief_tint;
    if stalk && abs(n.y) < 0.5 {
        // Bamboo stalks are thin 3D prisms with Minecraft's 0.6/0.8 cardinal darken baked in,
        // while their attached bamboo leaves are unshaded. Recover true pigment on all sides.
        let stalk_tint_peak = max(input.shaded_tint.r, max(input.shaded_tint.g, input.shaded_tint.b));
        if stalk_tint_peak < 0.92 {
            let unshade = mix(1.0 / pow(0.8, 2.2), 1.0 / pow(0.6, 2.2), abs(n.x));
            diffuse_base *= min(unshade, 1.0 / max(stalk_tint_peak, 0.30));
        }
    }
    if dirt_surface {
        // Gently tame only the most extreme dark/bright dirt texels without flattening grain.
        let dirt_sun = sun_presence() * smoothstep(0.30, 0.78, input.light.y)
            * smoothstep(0.0, 0.25, dot(n, frame.light_direction));
        let dirt_tex_luma = dot(input.albedo.rgb, vec3<f32>(0.2126, 0.7152, 0.0722));
        let dirt_balance = mix(1.10, 0.93, smoothstep(0.05, 0.30, dirt_tex_luma));
        diffuse_base *= mix(1.0, dirt_balance, dirt_sun);
    }
    let noon_fill = select(0.0, high_sun(), !grass && input.fluid == 0u && frame.eye_in == 0u);
    let local = local_surface_light(input.position, input.light.x, input.colored_light);
    let dry_material = solid_terrain && !emissive;
    let dry = dry_light_response(input.material);
    var response = vec4<f32>(0.0);
    var leaf_thickness = 0.0;
    if dry_material {
        // Keep broad dry highlights out of the wet and polished reflection buffers,
        // and break up flat block faces with micro-relief grain so dry terrain stays rough.
        let base_dry_glint = select(dry.x, 0.022, dirt_surface);
        var dry_glint = base_dry_glint * f32(dry_finish.x == 0.0) * (1.0 - wetness);
        let sheen = dry_sheen_weight(select(input.material, 61u, dirt_surface));
        if sheen > 0.0 && !maps.has_specular && dry_glint > 0.0 && frame.sun_direction.y > 0.0 {
            let angular = dry_sheen(safe_direction(input.position), n_bump, frame.sun_direction);
            dry_glint *= 1.0 + sheen * angular;
        }
        if relief_fade > 0.0 && dry_glint > 0.0 && !soft_foliage {
            let view = safe_direction(-input.position);
            let half_v = safe_direction(view + frame.light_direction);
            let flat_nh = max(dot(n, half_v), 0.0);
            let bump_nh = max(dot(n_bump, half_v), 0.0);
            let micro_grain = clamp(pow(bump_nh / max(flat_nh, 0.08), 2.2) * relief_tint, 0.35, 1.65);
            dry_glint *= mix(1.0, micro_grain, relief_fade);
        }
        // The waxy film covers the whole leaf. Vary its response gently in
        // perceptual space. A threshold here turns the repeated cutout into
        // hundreds of bright point sources that shimmer in motion.
        var leaf_detail = 0.0;
        var scattering = 0.0;
        if leaves {
            dry_glint = 0.0;
            let texel = dot(input.albedo.rgb, vec3<f32>(0.2126, 0.7152, 0.0722));
            let vein = clamp(sqrt(texel) * 1.25, 0.0, 1.0);
            // A water film darkens the diffuse base. It does not block the
            // light inside the leaf when the sun breaks through after rain.
            leaf_detail = (0.27 + 0.68 * vein) * (1.0 - 0.12 * wetness);
            let path = leaf_scatter(input, n, vein);
            scattering = path.x;
            leaf_thickness = path.y;
        }
        response = vec4<f32>(dry_glint, dry.y, leaf_detail, scattering) * dry_sun_strength;
        if blade && quality_preset >= PRESET_BALANCED && frame.sun_direction.y > 0.0 {
            let tissue = plant_scatter(input, n);
            response = vec4<f32>(0.0, 0.0, 0.0, tissue.x * (1.0 - 0.12 * wetness) * dry_sun_strength);
            leaf_thickness = tissue.y;
        }
    }
    let rough_solar = select(0.0, 1.75, input.material == 60u && !maps.has_specular) * dry_sun_strength;
    let coated_solar = 6.5 * gloss;
    let solar = select(0.0, mix(rough_solar, coated_solar, select(coating, 1.0, dry_finish.x > 0.0)),
        (solid_terrain && !soft_foliage) || window);
    let dry_smoothness = max(dry_finish.x, select(0.0, 0.45 + 0.50 * dry.x, rough_solar > 0.0));
    let solar_smoothness = mix(dry_smoothness, max(dry_smoothness, wet_smoothness), coating);
    let smoothness = select(finish.x, solar_smoothness, frame.sun_direction.y > 0.0 && solar > 0.0);
    let highlight = surface_highlight(input.position, n_bump, smoothness, f0, vanilla_base,
        vec2<f32>(solar, select(0.0, gloss, finish.x > 0.0)));
    // Offset 3-texel-wide bamboo stalks slightly toward the light so their side and backlit faces
    // escape self-shadowing while still catching real cast shadows from trees and terrain.
    let shade_position = select(input.position, input.position + frame.light_direction * 0.22, stalk && solid_terrain);
    // The geometric normal still owns the receiver bias, face tint and sky
    // hemisphere. Only the direct cosine and reflection use the detail normal.
    let front = dot(n, frame.light_direction);
    let tilt = select(0.0, (dot(maps.normal, frame.light_direction) - front)
        * smoothstep(0.0, 0.18, front), maps.has_normal);
    let submerged_solid = frame.eye_in == 1u && !input.translucent && input.fluid == 0u && !emissive;
    let lighting = shade_surface_with_celestial_response(shade_position, n, input.light.y, diffuse_base, emission, local,
        grass, leaves || stalk, green_receiver, (dry_material || submerged_solid) && !grass && !stalk, noon_fill, response, highlight,
        vec3<f32>(tilt, maps.ao, leaf_thickness));
    var root_visibility = 1.0;
    if contact_ao && solid_terrain && grass && input.material != 44u && (input.tags & ROOTED_GRASS) != 0u {
        // Sprite V grows toward the roots. Cutout grass uses flat baked lighting.
        root_visibility = 1.0 - 0.59 * smoothstep(0.44, 0.98, input.uv.y);
    }
    var lit = lighting.rgb * root_visibility;
    let base_ndotl = dot(n, frame.light_direction);
    let sunlit_sky = sun_presence() * smoothstep(0.30, 0.78, input.light.y);
    if solid_terrain && !soft_foliage && !emissive && base_ndotl > 0.02 {
        let luma_lit = dot(lighting.rgb, vec3<f32>(0.2126, 0.7152, 0.0722));
        let ambient_floor = dot(vanilla_base, vec3<f32>(0.2126, 0.7152, 0.0722)) * (0.04 + 0.14 * input.light.y);
        let direct_ratio = smoothstep(ambient_floor, ambient_floor + 0.12, luma_lit);
        // Cleanly unshade Minecraft's baked cardinal face darken (0.6 on +-X, 0.8 on +-Z)
        // on directly sunlit walls, without amplifying torch-lit walls.
        let side_axis = smoothstep(0.95, 0.995, max(abs(n.x), abs(n.z))) * (1.0 - smoothstep(0.20, 0.86, abs(n.y)));
        let tint_peak = max(input.shaded_tint.r, max(input.shaded_tint.g, input.shaded_tint.b));
        let mc_darken = smoothstep(0.92, 0.68, tint_peak) * side_axis;
        if mc_darken > 0.0 && sunlit_sky > 0.0 {
            let full_unshade = mix(1.0 / pow(0.8, 2.2), 1.0 / pow(0.6, 2.2), abs(n.x));
            let overhead = max(frame.light_direction.y, 0.0);
            let already = clamp(overhead * full_unshade / max(base_ndotl, 0.001), 1.0, full_unshade);
            let unshade = clamp(full_unshade / already, 1.0, 2.00);
            let block_light_guard = 1.0 - smoothstep(0.32, 0.76, max(input.light.x, 0.0));
            lit *= mix(1.0, unshade, mc_darken * direct_ratio * sunlit_sky * block_light_guard);
        }
        if relief_fade > 0.0 {
            let bump_ndotl = max(dot(n_bump, frame.light_direction), 0.0);
            let dir_delta = clamp((bump_ndotl - base_ndotl) / max(base_ndotl, 0.28), -0.25, 0.25);
            lit *= 1.0 + dir_delta * direct_ratio * 0.45 * relief_fade;
        }
        if dirt_surface && sunlit_sky > 0.0 {
            // Keep sunset/sunrise sunlit dirt a natural warm earthy brown-tan instead of neon orange or flat rose.
            let dirt_luma = dot(lit, vec3<f32>(0.2126, 0.7152, 0.0722));
            let earthy_weight = 0.22 * golden_hour() * sunlit_sky * direct_ratio * smoothstep(0.02, 0.28, base_ndotl);
            lit = mix(lit, vec3<f32>(1.06, 0.99, 0.88) * dirt_luma, earthy_weight);
        }
    }
    // Limit maximum non-polished highlights (both sunlight and combined warm torch light)
    // so bright or warm blocks never blow out or look polished.
    if solid_terrain && !soft_foliage && !emissive && dry_finish.x <= 0.0 && lighting.a <= 0.05 {
        let lit_peak = max(lit.r, max(lit.g, lit.b));
        let sunlit_face = smoothstep(-0.02, 0.12, base_ndotl) * sunlit_sky;
        let soft_cap = mix(0.84, 0.62, sunlit_face);
        if lit_peak > soft_cap {
            let excess = lit_peak - soft_cap;
            lit *= (soft_cap + excess / (1.0 + 2.65 * excess)) / lit_peak;
        }
    }
    if local_metalness > 0.0 && gloss > 0.0 {
        // The field stores incoming light without a direction. Use a broad reflection.
        let facing = dot(n_bump, safe_direction(-input.position));
        lit += local * fresnel_schlick(f0, facing) * (0.90 * local_metalness * gloss);
    }
    if !input.translucent && quality_preset >= PRESET_BALANCED {
        let effects = clamp(max(frame.night_vision, max(frame.blindness, frame.darkness)), 0.0, 1.0);
        let solar_peak = lighting.a * root_visibility * (1.0 - effects);
        let solar_bloom = solar_peak * smoothstep(0.05, select(0.72, 0.28, soft_foliage), solar_peak);
        // A completely matte surface has no reflection to reconstruct. Use
        // its three unused F0 bytes for the pre-lighting leaf pigment. Wet
        // leaves retain real F0 for the reflection pass.
        let pigment = base / max(max(base.r, max(base.g, base.b)), 0.001);
        let colour_data = select(f0, pigment, (leaves || blade) && finish.x == 0.0 && !emissive);
        set_surface(n_bump, finish.x, encode_surface_data(colour_data, coating > 0.0, emissive, soft_foliage, solar_bloom));
    }
    if map_glow > 0.0 {
        // Authored emission is local to the texel and keeps the diffuse hue.
        lit += input.albedo.rgb * input.tint.rgb * (3.5 * map_glow * map_glow);
    } else if emission > 0.0 {
        let texel_peak = max(input.albedo.r, max(input.albedo.g, input.albedo.b));
        let torch = input.material == 50u;
        let hot_texel = smoothstep(select(0.24, 0.45, torch), select(0.68, 0.80, torch), texel_peak);
        var glow = select(1.45, 1.25, torch);
        if frame.dimension == -1 {
            // Lava and fire keep bright cores; glowstone retains its mottled texels.
            glow = select(1.10, 1.25, input.fluid == 2u || input.material == 51u || torch);
        }
        if frame.dimension == 1 { glow = 1.05; }
        lit *= 1.0 + hot_texel * input.emission * glow;
        if input.fluid == 2u {
            // Hot yellow texels add HDR energy for the flame-colored halo.
            let heat = smoothstep(0.105, 0.32, input.albedo.g);
            lit += vec3<f32>(1.0, 0.92, 0.28) * ((0.03 + 2.80 * heat) * input.emission);
        } else if torch {
            let peak = max(lit.r, max(lit.g, lit.b));
            lit = mix(lit, peak * vec3<f32>(1.0, 0.68, 0.30), hot_texel);
        } else {
            // Preserve each emitter's own hue while giving bright texels clean HDR core energy for bloom.
            let colour_peak = max(lit.r, max(lit.g, lit.b));
            let emitter_hue = lit / max(colour_peak, 0.0001);
            let tier = smoothstep(0.20, 0.95, input.emission);
            let core_boost = (0.35 + 1.05 * tier) * hot_texel;
            lit += emitter_hue * core_boost;
        }
    }
    let vanilla_light = input.lightmap + select(vec3<f32>(0.0), input.colored_light, dynamic_lights && !overworld);
    lit = respect_effects(lit, vanilla_base, vanilla_light);
    let with_scatter = apply_block_air_scatter(lit, input.position, input.light.x);
    let fogged = surface_fog(sanitize_rgb(with_scatter), input.position);
    if window && alpha < 0.999 {
        let background = textureLoad(opaque_color, water_texel(input.screen), 0).rgb;
        let effects = max(frame.night_vision, max(frame.blindness, frame.darkness));
        return Surface(window_colour(fogged, alpha, input.albedo, background,
            surface_visibility(input.position) * (1.0 - clamp(effects, 0.0, 1.0))));
    }
    return Surface(vec4<f32>(fogged, alpha));
}
