"""Compare matching, sequential tools/scenes/benchmark.ctl capture directories."""
import argparse
import hashlib
import json
import math
from pathlib import Path
import re

PHASES = ("steady", "camera_cuts", "flight")
MATCH = ("client_sha256", "scene_sha256", "world", "level_sha256", "chunks", "renderer",
         "dimension", "ray_tracing", "resource_sha256", "backend", "window", "fov", "present_mode")
SCENE = Path(__file__).with_name("scenes") / "benchmark.ctl"


def valid_timings(row):
    raw = sorted(row["gpu_ms"])
    gpu = row["gpu"]
    if (len(raw) < 30 or not 0 < row["seconds"] < math.inf or not 0 < row["avg_fps"] < math.inf
            or not all(0 < value < math.inf for value in raw) or gpu["max_ms"] != raw[-1]):
        return False
    # Allow either adjacent sample when the percentile lies between ranks.
    for percentile in (50, 95, 99):
        rank = (len(raw) - 1) * percentile / 100
        if not raw[math.floor(rank)] <= gpu[f"p{percentile}_ms"] <= raw[math.ceil(rank)]:
            return False
    return True


def read_run(folder):
    """Require an actual GPU timing series and distinguish pack from no-pack output."""
    meta = json.loads((folder / "run.json").read_text(encoding="utf-8"))
    renderer = meta["renderer"]
    if (meta["still"] is not False or renderer["dynamic_resolution"] is not False
            or renderer["resolution_scale"] != 100):
        raise ValueError(f"{folder}: benchmark requires a live clock and fixed resolution")
    meta.setdefault("fov", 0.0)  # Before the slider flag, capture.py always used zero.
    if (not -1 <= meta["fov"] <= 1 or renderer["backend"].lower() != meta["backend"]
            or not renderer["gpu"] or not renderer["driver"] or not renderer["msaa_samples"]
            or not meta["world"] or meta["ray_tracing"] is not False or meta["chunks"] <= 0
            or any(len(size) != 2 or min(size) <= 0 for size in (meta["window"], renderer["size"]))):
        raise ValueError(f"{folder}: invalid capture conditions")
    for key in ("client_sha256", "level_sha256", "resource_sha256", "pack_sha256"):
        if key in ("client_sha256", "level_sha256") or key in meta:
            if not re.fullmatch("[0-9a-f]{64}", meta[key]):
                raise ValueError(f"{folder}: invalid {key}")
    if bool(meta.get("pack")) != bool(meta.get("pack_sha256")):
        raise ValueError(f"{folder}: incomplete pack identity")
    if meta["scene_sha256"] != hashlib.sha256(SCENE.read_bytes()).hexdigest():
        raise ValueError(f"{folder}: run does not match {SCENE.name}")
    replies = (folder / "capture.jsonl").read_bytes()
    rows = [json.loads(line) for line in replies.decode("utf-8-sig").splitlines()]
    statuses = [row for row in rows if "renderer" in row]
    if len(statuses) != 2:
        raise ValueError(f"{folder}: expected initial and final renderer status")
    meta["present_mode"] = statuses[0]["renderer"].get("present_mode")
    for status in statuses:
        if (status["dimension"] != meta["dimension"] or status["render_distance"] != meta["chunks"]
                or status["renderer"].get("present_mode") != meta["present_mode"]
                or any(status["renderer"].get(k) != v for k, v in renderer.items())):
            raise ValueError(f"{folder}: renderer status disagrees with capture conditions")
    samples = [row for row in rows if "gpu_ms" in row]
    if len(samples) != len(PHASES):
        raise ValueError(f"{folder}: expected {len(PHASES)} raw GPU measurements")
    result = dict(name=folder.name, capture_sha256=hashlib.sha256(replies).hexdigest(),
                  pack=meta.get("pack"), version=meta.get("version"), preset=meta.get("preset", "Off"),
                  sha256=meta.get("pack_sha256"), shadow=meta.get("shadow"), phases={})
    for name, row in zip(PHASES, samples):
        gpu = row["gpu"]
        # The fly command reports whole-frame timings without the pass breakdown.
        if name != "flight" or "shader_passes" in row:
            if bool(row.get("shader_passes")) != bool(meta.get("pack")):
                raise ValueError(f"{folder}: unexpected active shader passes for {name}")
        if not valid_timings(row):
            raise ValueError(f"{folder}: insufficient or invalid timings for {name}")
        result["phases"][name] = dict(
            frames=len(row["gpu_ms"]), seconds=row["seconds"], fps=row["avg_fps"],
            gpu=gpu, gpu_passes=row.get("gpu_passes", {}), shader_passes=row.get("shader_passes", {}),
        )
    return {key: meta.get(key) for key in MATCH}, result


def compare(dirs):
    if len({folder.name for folder in dirs}) != len(dirs):
        raise ValueError("Benchmark run names must be unique")
    common, control = read_run(dirs[0])
    runs = [control]
    for folder in dirs[1:]:
        meta, data = read_run(folder)
        if any(data["capture_sha256"] == run["capture_sha256"] for run in runs):
            raise ValueError(f"{folder}: duplicate capture log")
        differences = [key for key in MATCH if common[key] != meta[key]]
        if differences:
            raise ValueError(f"{folder}: unmatched {', '.join(differences)}")
        for name, phase in data["phases"].items():
            deltas = {}
            for reference in runs:
                if reference is not control and reference["sha256"] == data["sha256"]:
                    continue
                base = reference["phases"][name]["gpu"]
                delta = phase["gpu"]["p50_ms"] - base["p50_ms"]
                deltas[reference["name"]] = dict(p50_ms=delta, p50_percent=100 * delta / base["p50_ms"],
                                                p95_ms=phase["gpu"]["p95_ms"] - base["p95_ms"])
            phase["delta_vs"] = deltas
            phase["median_delta_ms"] = deltas[control["name"]]["p50_ms"]
        runs.append(data)
    return dict(conditions=common, reference=control["name"], runs=runs)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folders", nargs="+", type=Path, help="reference followed by comparison runs")
    parser.add_argument("--output", type=Path, help="also save per-pass data in JSON")
    args = parser.parse_args()
    report = compare(args.folders)
    if args.output:
        args.output.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print("Whole-frame GPU time in ms, with median change from first run")
    print(f"{'Run':24} {'Phase':12}  Frames     p50     p95     p99   Change       %")
    for run in report["runs"]:
        for name, phase in run["phases"].items():
            gpu = phase["gpu"]
            percent = phase.get("delta_vs", {}).get(report["reference"], {}).get("p50_percent", 0)
            print(f"{run['name']:24} {name:12} {phase['frames']:7} {gpu['p50_ms']:7.3f} "
                  f"{gpu['p95_ms']:7.3f} {gpu['p99_ms']:7.3f} {phase.get('median_delta_ms', 0):+8.3f} {percent:+7.2f}")


if __name__ == "__main__":
    main()
