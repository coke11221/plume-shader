"""Run a Horizon control script against a disposable, offscreen copy of a world."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import struct
import subprocess
import time
import tomllib
import zipfile


ROOT = Path(__file__).resolve().parents[1]
PRESETS = ("Lite", "Balanced", "High", "Ultra")


def digest(path):
    with path.open("rb") as source:
        return hashlib.file_digest(source, "sha256").hexdigest()


def configure(source, dest, changes):
    data = source.read_text(encoding="utf-8-sig") if source.exists() else ""
    for key, value in changes.items():
        data = re.sub(rf"^{re.escape(key)}:.*\n?", "", data, flags=re.M)
        data = data.rstrip() + f"\n{key}:{value}\n"
    dest.write_text(data, encoding="utf-8")


def verify_capture(output, record, pack):
    status = json.loads((output / "status.jsonl").read_text(encoding="utf-8-sig"))
    renderer = status["renderer"]
    if renderer["backend"].lower() != record["backend"]:
        raise RuntimeError(f"Backend fallback to {renderer['backend']}, requested {record['backend']}")
    if renderer["resolution_scale"] != 100 or renderer["dynamic_resolution"]:
        raise RuntimeError("The client changed the resolution scale.")
    if status["render_distance"] != record["chunks"]:
        raise RuntimeError("The capture does not use the requested render distance.")
    record["renderer"] = {key: renderer.get(key) for key in (
        "gpu", "driver", "backend", "size", "msaa_samples", "resolution_scale", "dynamic_resolution")}
    record["dimension"] = status["dimension"]
    for path in output.glob("*.png"):
        with path.open("rb") as png:
            header = png.read(24)
            png.seek(-8, os.SEEK_END)
            if (header[:8] != b"\x89PNG\r\n\x1a\n" or png.read(4) != b"IEND"
                    or list(struct.unpack(">II", header[16:])) != renderer["size"]):
                raise ValueError(f"Invalid or incorrectly sized screenshot {path}")
    for log in (output / "capture.jsonl", *output.glob("resume-*.jsonl")):
        for line in log.read_text(encoding="utf-8-sig").splitlines():
            reply = json.loads(line)
            if any("Incorrect argument" in text or "Unknown or incomplete command" in text
                   for text in reply.get("chat", [])):
                raise RuntimeError(f"Failed in-game command in {log}.")
            if "path" in reply and reply.get("pack"):
                active = reply["pack"]
                if active.get("kind") == "native":
                    if not pack or Path(active["name"]).name != pack.name:
                        raise RuntimeError(f"Unexpected shader while capturing {reply['path']}")
                elif pack:
                    raise RuntimeError(f"Shader inactive while capturing {reply['path']}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("script", type=Path, help="horizon-ctl script with CAPTURE_DIR placeholders")
    parser.add_argument("output", type=Path, help="new directory for captures and measurements")
    parser.add_argument("--client", type=Path, required=True, help="Horizon version directory")
    parser.add_argument("--resources", type=Path)
    parser.add_argument("--world", type=Path, default=ROOT / ".tools/golden-test/saves/GoldenLab")
    parser.add_argument("--pack", type=Path, help="archive (omit for the shaders-off control)")
    parser.add_argument("--preset", choices=PRESETS, default="Balanced")
    parser.add_argument("--backend", choices=("vulkan", "dx12", "gl"), default="vulkan")
    parser.add_argument("--width", type=int, default=1536)
    parser.add_argument("--height", type=int, default=960)
    parser.add_argument("--fov", type=float, default=0.0, help="Minecraft options.txt FOV slider value")
    parser.add_argument("--distance", type=int, default=12)
    parser.add_argument("--timeout", type=int, default=180)
    parser.add_argument("--still", action="store_true", help="fixed render clock for screenshot-sequence")
    parser.add_argument("--ray-tracing", action="store_true",
                        help="request ray queries for a separate RT experiment (default off)")
    parser.add_argument("--discard-fixture", action="store_true",
                        help="discard only the temporary world copy after a successful capture")
    parser.add_argument("--resource-pack", type=Path, help="optional test zip")
    args = parser.parse_args()
    output = args.output.resolve()
    client = args.client.resolve()
    resources = (args.resources or client / ".local/horizon-client/26.3").resolve()
    if not resources.is_dir() or not (args.world / "level.dat").exists():
        parser.error("Prepared resources and a world with level.dat are required")
    if output.is_relative_to(args.world.resolve()):
        parser.error("The capture directory must be outside the source world")
    if min(args.width, args.height, args.distance, args.timeout) <= 0:
        parser.error("Dimensions, distance, and timeout must be positive")
    if not -1.0 <= args.fov <= 1.0:
        parser.error("Use the normalized FOV slider value in [-1, 1].")
    output.mkdir(parents=True)
    game = output / "game"
    packs = game / "shaderpacks"
    options = packs / ".horizon-options"
    options.mkdir(parents=True)
    fixture = game / "saves" / "Fixture"
    shutil.copytree(args.world, fixture, ignore=shutil.ignore_patterns("session.lock"))
    socket = game / "control.json"
    env = dict(os.environ, HORIZON_HOME=str(game), HORIZON_LAUNCHER_HOME=str(game / "launcher"),
               HORIZON_NO_AUDIO="1", HORIZON_RAY_TRACING="1" if args.ray_tracing else "0",
               HORIZON_CONTROL=str(socket),
               WGPU_BACKEND=args.backend)
    for name in ("HORIZON_SHADER_PACK", "HORIZON_HDR_FRAME", "HORIZON_STILL"):
        env.pop(name, None)
    if args.still:
        env["HORIZON_STILL"] = "1"
    record = dict(scene=args.script.name, scene_sha256=digest(args.script),
                  world=args.world.name, level_sha256=digest(args.world / "level.dat"),
                  client=client.name, client_sha256=digest(client / "horizon-client.exe"),
                  backend=args.backend, window=[args.width, args.height], chunks=args.distance, fov=args.fov,
                  still=args.still, ray_tracing=args.ray_tracing)
    if args.pack:
        with zipfile.ZipFile(args.pack) as archive:
            manifest = tomllib.loads(archive.read("horizon-shaders.toml").decode())
        pack_id = manifest["id"]
        shutil.copyfile(args.pack, packs / args.pack.name)
        env["HORIZON_SHADER_PACK"] = args.pack.name
        quality = next((opt for opt in manifest.get("options", []) if opt["id"] == "quality_preset"), None)
        if quality is not None:
            index = quality["values"].index(args.preset)
            (options / f"{pack_id}.txt").write_text(f"quality_preset={index}\n")
        elif args.preset != "Balanced":
            parser.error("The reference archive has no quality preset selector")
        record.update(pack=pack_id, version=manifest["version"], pack_sha256=digest(args.pack),
                      preset=args.preset if quality is not None else "archive defaults", shadow=manifest.get("shadow"))
    settings = dict(enableVsync="false", maxFps=260, fov=args.fov, renderDistance=args.distance, chunkSectionFadeInTime=0.0,
                    graphicsPreset='"fancy"', resourcePacks='["vanilla"]')
    if args.resource_pack:
        (game / "resourcepacks").mkdir()
        shutil.copyfile(args.resource_pack, game / "resourcepacks/fixture.zip")
        settings["resourcePacks"] = '["vanilla","file/fixture.zip"]'
        record["resource_sha256"] = digest(args.resource_pack)
    defaults = ROOT / ".tools/golden-test"
    configure(defaults / "options.txt", game / "options.txt", settings)
    configure(defaults / "horizon-graphics.txt", game / "horizon-graphics.txt",
              dict(graphicsApi=args.backend, framePacing="immediate", resolutionScale=100,
                   dynamicResolution="false", hdr="false", shadowCache="false", pickedShaderPack=""))
    (output / "run.json").write_text(json.dumps(record, indent=2) + "\n")
    script = args.script.read_text(encoding="utf-8-sig").replace("CAPTURE_DIR", output.as_posix())
    (output / "capture.ctl").write_text(script, encoding="utf-8")
    launch = [client / "horizon-client.exe", "--offscreen", "--control", "--control-socket", socket,
              "--home", game, "--game-dir", game, "--player-dir", game, "--resources", resources,
              "--world", "Fixture", "--creative", "--render-distance", str(args.distance),
              "--width", str(args.width), "--height", str(args.height), "--timeout-seconds",
              str(args.timeout), "--smoke-report", output / "smoke.json"]

    def control(name, *commands, timeout=45):
        cmd = [client / "horizon-ctl.exe", "--socket", socket, "--timeout", str(timeout), *commands]
        with (output / f"{name}.jsonl").open("wb") as log:
            subprocess.run(cmd, stdout=log, cwd=game, env=env, check=True, timeout=timeout + 10)

    print(f"Capturing {args.script.name} in {output}", flush=True)
    with (output / "stdout.log").open("wb") as out, (output / "stderr.log").open("wb") as err:
        process = subprocess.Popen(launch, cwd=game, env=env, stdout=out, stderr=err,
                                   creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
        try:
            deadline = time.monotonic() + 45
            while not socket.exists():
                if process.poll() is not None or time.monotonic() > deadline:
                    raise RuntimeError(f"Offscreen client did not start. See {output / 'stderr.log'}")
                time.sleep(0.2)
            # Loading 32 chunks from a fresh terrain clone can take longer
            # than the control client's default timeout on a cold start.
            control("ready", "wait-ready", str(args.timeout), timeout=args.timeout)
            # wait-ready is a world/control barrier. Shader compilation is
            # asynchronous and can still switch a running export mid-shot.
            if args.pack:
                deadline = time.monotonic() + min(90, args.timeout)
                loaded = f"shader pack {pack_id} {manifest['version']}:"
                while True:
                    log = (output / "stderr.log").read_text(encoding="utf-8", errors="replace")
                    if re.search(r"^shader pack .*?(failed|rejected|invalid|refused)", log, re.M | re.I):
                        raise RuntimeError("The renderer rejected the requested pack. See stderr.log.")
                    if loaded in log:
                        break
                    if process.poll() is not None or time.monotonic() > deadline:
                        raise RuntimeError("Shader failed to activate before capture. See stderr.log.")
                    time.sleep(0.2)
            # A pending chunk mesh can invalidate a fixed-clock capture. Repeat only
            # the interrupted sequence, never world edits or a completed benchmark.
            pending = script.splitlines()
            for attempt in range(9):
                stem = "capture" if not attempt else f"resume-{attempt}"
                if attempt:
                    (output / f"{stem}.ctl").write_text("\n".join(pending) + "\n", encoding="utf-8")
                try:
                    control(stem, "script", output / f"{stem}.ctl", timeout=args.timeout)
                    break
                except subprocess.CalledProcessError:
                    replies = (output / f"{stem}.jsonl").read_text(encoding="utf-8").splitlines()
                    if not replies or attempt == 8:
                        raise
                    last = json.loads(replies[-1])
                    index = last.get("line", 0) - 1
                    if not 0 <= index < len(pending):
                        raise
                    error = last.get("error", "")
                    # Some clients add a command prefix if loading starts
                    # between the first and last sample of a sequence.
                    reason = error.removeprefix("screenshot-sequence: ")
                    interim = (reason.startswith(("the camera, world",
                                                  "screenshot-sequence needs a loaded world in play"))
                               and pending[index].startswith("screenshot-sequence "))
                    # A held export rejects camera changes while the previous
                    # step is settling. Resume at the rejected pose only.
                    busy = (error.startswith("an export is running;")
                            and pending[index].startswith(("look ", "look-at ", "tp ")))
                    if not (interim or busy):
                        raise
                    pending = ["sleep 2", *pending[index:]]
            control("status", "status")
        finally:
            if process.poll() is None:
                try:
                    control("end", "quit", timeout=8)
                    process.wait(timeout=15)
                except subprocess.SubprocessError:
                    process.terminate()
                    process.wait(timeout=10)
    log = (output / "stderr.log").read_text(encoding="utf-8", errors="replace")
    if args.ray_tracing and "ray queries on (" not in log:
        raise RuntimeError("The client did not confirm hardware ray queries. Check stderr.log.")
    if args.pack and f"shader pack {pack_id} {manifest['version']}:" not in log:
        raise RuntimeError("Could not confirm the requested shader loaded. Check stderr.log.")
    if re.search(r"^shader pack .*?(failed|rejected|invalid|refused)", log, re.M | re.I):
        raise RuntimeError("The renderer reported a shader failure. Check stderr.log.")
    if not args.pack and re.search(r"^shader pack \S+ [\d.]+:", log, re.M):
        raise RuntimeError("A shader was active in the control run.")
    verify_capture(output, record, args.pack)
    frames = 0
    for path in (game / "exports").glob("*/export.json"):
        export = json.loads(path.read_text(encoding="utf-8"))
        if export["state"] != "finished" or export["frames_written"] != export["spec"]["frames"]:
            raise RuntimeError(f"Incomplete frame export. Check {path}.")
        frames += export["frames_written"]
    record.update(screenshots=len(list(output.glob("*.png"))), export_frames=frames)
    if args.discard_fixture:
        # output.mkdir above requires a new directory. Only remove the exact
        # copy made by this invocation, after the client has quit and verified.
        target = fixture.resolve(strict=True)
        if target != fixture or not target.is_relative_to(output) or args.world.resolve().is_relative_to(target):
            raise RuntimeError(f"Refusing to discard redirected fixture: {target}")
        shutil.rmtree(target)
        record["fixture_discarded"] = True
    (output / "run.json").write_text(json.dumps(record, indent=2) + "\n", encoding="utf-8")
    print(f"Saved {len(list(output.glob('*.png')))} screenshots and {frames} exported frames")


if __name__ == "__main__":
    main()
