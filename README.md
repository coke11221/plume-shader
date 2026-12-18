# <img src="icons/plume_shader.png" alt="" width="44" height="44" align="absmiddle"> Plume Shader

![Last Light, sunset reflecting off the water beside a lantern-lit pier](showcase/v8/01-last-light.jpg)

**[Download 0.8.1](https://github.com/coke11221/plume-shader/releases/download/v0.8.1/plume_shader-0.8.1.hshader)** · [Horizon registry](https://playhorizon.dev/mods/plume_shader) · [License](LICENSE)

Plume is a raster shader pack for **Horizon** on Minecraft 26.3. Sunlight filters through tree crowns, clouds drift over the landscape, and lanterns reflect in wet planks. It runs with ordinary Minecraft textures and requires Horizon's native **Shader API 0.2**. Ray tracing is unnecessary.

## What's new in 0.8.1

- **Sky and weather.** Wisps drift above lower cloud banks, cloud cover varies from day to day, and walking no longer adds a second bob to the sky. As rain clears, the ground dries gradually and a rainbow can appear opposite the sun.
- **Light and shadow.** Backlit leaves, flowers and grass respond to the viewing angle. Shadows soften away from the objects casting them. Stained glass colors the light that reaches nearby surfaces.
- **Water.** Ripples reflect the sky, shallow water reveals the bottom, and distant water keeps its depth tint. Look up while swimming to see clouds through the waves. Daylight casts moving patterns on the riverbed.
- **Exposure.** High and Ultra adjust to changing light when you move between open sky and shade. They also reuse matching surface details across frames to keep contact shadows steady.

## Install

1. Use **Open Pack Folder** in Horizon to find the active instance's `shaderpacks/` folder. Move older copies of Plume out of that folder so Horizon sees one `plume_shader` pack.
2. Copy [`plume_shader-0.8.1.hshader`](dist/plume_shader-0.8.1.hshader) into `shaderpacks/`. Leave the archive intact.
3. Open **Shader Packs** in Horizon's settings, select **Plume Shader** and start with **Balanced**. Enable the client's **Dynamic Lights** setting for illumination from held and dropped items.
4. For a round moon with eight phases and translucent rain splashes, optionally put [Horizon Lighting Resources](dist/horizon-lighting-resources.zip) in `resourcepacks/` and enable it in **Resource Packs**.

## Quality presets

**Quality preset** is the only setting in the pack. All four presets use a 2048 px shadow map with a 96-block half-width. Choose **Lite** for speed, **Balanced** for everyday play, **High** for adaptive exposure, or **Ultra** for the longest and strongest light shafts.

| Effect | Lite | Balanced (default) | High | Ultra |
| --- | --- | --- | --- | --- |
| Nearby shadow filter | 1 tap | 4 taps | 5 taps | 9 taps |
| Clouds | Single layer | Volumetric | Volumetric | Volumetric |
| Light shaft samples | 8 | 12 | 16 | 24 |
| Stained glass | Off | Surfaces | Surfaces and shafts | Surfaces and shafts |
| Screen-space reflection steps | Off | 8 | 12 | 18 |
| Contact shadows | Off | Spatial | With history | With history |
| Exposure | Fixed | Fixed | Adaptive | Adaptive |
| Foliage wind, surface relief, bloom and edge smoothing | Off | On | On | On |

## Gallery

These eight scenes, including the cover, were captured in Horizon at 1920 × 1080 with Plume 0.8.1 on **Ultra**. The pier, grotto, reef and some wildlife were arranged in-game.

| Cherry Orchard | Birch Grove |
| --- | --- |
| ![Bees over a sunlit meadow of cherry trees](showcase/v8/02-cherry-orchard.jpg) | ![Sunlight filtering between birch trunks](showcase/v8/03-birch-grove.jpg) |
| **Frozen Spires** | **Polar Twilight** |
| ![Low sun casting long shadows over snowy ice spires](showcase/v8/04-frozen-spires.jpg) | ![Ice silhouettes against pink clouds at dusk](showcase/v8/05-polar-twilight.jpg) |
| **Amethyst Grotto** | **Reef Crossing** |
| ![Glow berries, amethyst, lava and soul lanterns in a cave](showcase/v8/06-amethyst-grotto.jpg) | ![A sea turtle and tropical fish under the rippled surface](showcase/v8/07-reef-crossing.jpg) |

**Summer Rain**

![Lanterns reflected in rain-soaked boards along the pier](showcase/v8/08-summer-rain.jpg)

[Previous gallery from 0.7.8](showcase/chosen-shots/)

## Rendering notes

- **Reflection coverage.** Horizon provides one horizontal reflection plane for solid terrain. Plume adds its own sky and clouds. Elevated pools, side faces, entities and offscreen scenery can differ from a full mirror.
- **Distant mountains.** If low sunlight leaks through a ridge, try increasing render distance. In the test scene, moving from 8 to 16 chunks restored the missing shadow.
- **Light sources.** Warm torches, cool soul lights and other emitters have distinct colors. Nearby lights can mix across a wall because the client supplies limited occlusion information. Hand, item and particle lighting also depends on the client build.
- **Dimensions and smoothing.** The Nether and End keep their native skies and fog. Plume handles spatial edge smoothing in its own post-processing chain. Native temporal anti-aliasing and upscaling are unavailable with this chain.

## Development and verification

For live editing, copy the entire [`horizon_lighting/`](horizon_lighting/) directory to `shaderpacks/` in place of the archive. Keep the source file bytes intact when comparing package checksums.

The [validation report](validation/checker.json) covers the source defaults, four preset variants and the installable archive. Horizon checks each shader stage for SPIR-V, MSL and HLSL. The current report uses the [Horizon revision pinned by the registry](https://github.com/horizon-rust/horizon/tree/11cd4438f756aa5ed1fb90802dfde0cf7a9e38be) and the [standalone checker lockfile](validation/checker-Cargo.lock).

Use Python 3.11 or newer. From a checkout of the matching Horizon revision, build the checker with `cargo build --release -p horizon-shader-api --bin horizon-shader`. Run these commands from the Plume checkout, supplying the path to that checker.

```powershell
.\tools\check.ps1 -Checker C:\path\to\horizon-shader.exe -CheckerRevision 11cd4438f756aa5ed1fb90802dfde0cf7a9e38be -Package
```

```sh
python tools/validate.py --checker /path/to/horizon-shader --checker-revision 11cd4438f756aa5ed1fb90802dfde0cf7a9e38be --package
```

Omit the package flag to check the existing archive. Tests cover stage and preset configuration, resource ordering, raster-only dependencies and byte-for-byte archive contents. For GPU regressions, install `wgpu==0.33.0` with `python -m pip install --target .tools/pythonlibs wgpu==0.33.0`. Without the runtime, the GPU tests are skipped.

The [benchmark camera script](tools/scenes/benchmark.ctl) and [timing comparison tool](tools/summarize_benchmark.py) describe the test route and how matching runs are compared. Raw captures and test worlds stay in the development workspace.

[Shader authoring guide](https://github.com/horizon-rust/horizon/blob/11cd4438f756aa5ed1fb90802dfde0cf7a9e38be/docs/api/shaders.md) · [API 0.2 reference](https://github.com/horizon-rust/horizon/blob/11cd4438f756aa5ed1fb90802dfde0cf7a9e38be/docs/api/shaders-reference-0.2.md)

## Credits

**[Plume Shader by coke](https://github.com/coke11221/plume-shader)** · All Rights Reserved. See the [license](LICENSE) for personal use, showcase attribution and redistribution terms.
