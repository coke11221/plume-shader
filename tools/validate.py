"""Check real shader modules, quality combinations, and the installable distribution."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import tomllib

if __package__:
    from .summarize_benchmark import compare
else:
    from summarize_benchmark import compare

ROOT = Path(__file__).resolve().parents[1]
PACK = ROOT / "horizon_lighting"
LOCAL_CHECKER = ROOT / ".tools" / "target" / "release" / "horizon-shader.exe"
LOCAL_REVISION = "0a875da91dbb0fdcb7ba8c42c11341aa229af51a"
PROFILES = {
    "lite": {"quality_preset": "Lite"},
    "balanced": {"quality_preset": "Balanced"},
    "high": {"quality_preset": "High"},
    "ultra": {"quality_preset": "Ultra"},
}
STOCK = {("horizon_lighting", "0.3.9", "archive defaults"),
         ("plume_shader", "0.7.8", "Balanced")}


def verified_benchmark(runtime, folder, source, archive):
    """Verify local evidence again, even if a previous validation marked it complete."""
    report_name = runtime.get("performance", {}).get("benchmark_report")
    if not report_name or runtime.get("pack_sha256") != source["sha256"]:
        return False
    try:
        if Path(report_name).name != report_name:
            return False
        report = json.loads((folder / report_name).read_text("utf-8"))
        runs = report["runs"]
        names = [run["name"] for run in runs]
        if any(Path(name).name != name or not name for name in names):
            return False
        if compare([folder / name for name in names]) != report:
            return False
        control = runs[0]
        if control["pack"] or control["preset"] != "Off" or control["version"] or control["shadow"]:
            return False
        if hashlib.sha256(archive.read_bytes()).hexdigest() != source["sha256"]:
            return False
        stock = set()
        presets = []
        for run in runs[1:]:
            identity = (run["pack"], run["version"], run["preset"])
            if identity in STOCK and not presets and identity not in stock:
                old = archive.parent / f"{run['pack']}-{run['version']}.hshader"
                if hashlib.sha256(old.read_bytes()).hexdigest() != run["sha256"]:
                    return False
                stock.add(identity)
            elif (identity[:2] == (source["id"], source["version"])
                  and run["sha256"] == source["sha256"]):
                presets.append(run["preset"])
            else:
                return False
        return bool(stock) and sorted(presets) == sorted(p["quality_preset"] for p in PROFILES.values())
    except (OSError, ValueError, KeyError, IndexError, TypeError, AttributeError) as exc:
        print(f"Unverified benchmark evidence: {exc}", file=sys.stderr)
        return False


def run_check(checker, path, label):
    result = subprocess.run([str(checker), "check", str(path), "--json"],
                            capture_output=True, text=True, encoding="utf-8")
    try:
        report = json.loads(result.stdout)[0]
    except (ValueError, IndexError) as exc:
        raise RuntimeError(f"Invalid checker output: {result.stdout}\n{result.stderr}") from exc
    report["path"] = label
    if result.returncode or not report["ok"]:
        raise RuntimeError(json.dumps(report, indent=2) + "\n" + result.stderr)
    print(f"{label}: official check passed ({len(report['stages'])} stages)")
    return report


def with_defaults(manifest, values):
    def update(match):
        block = match.group(0)
        option_id = re.search(r'^id = "([^"]+)"', block, re.M).group(1)
        if option_id not in values:
            return block
        # All profile defaults are JSON literals valid as TOML scalar values.
        return re.sub(r"^default = [^\r\n]*", "default = " + json.dumps(values[option_id]), block, flags=re.M)
    return re.sub(r"(?ms)^\[\[options\]\].*?(?=^\[|\Z)", update, manifest)


def build_archive(checker, archive, expected_sha):
    # A mapped archive cannot be truncated on Windows. Stage in the same
    # directory so the replacement inherits the distribution folder's ACL.
    archive.parent.mkdir(exist_ok=True)
    with tempfile.NamedTemporaryFile(prefix=".pack-", suffix=".hshader",
                                     dir=archive.parent, delete=False) as tmp:
        staged = Path(tmp.name)
    try:
        subprocess.run([str(checker), "pack", str(PACK), "--out", str(staged)], check=True)
        checked = run_check(checker, staged, "distribution")
        if checked["sha256"] != expected_sha:
            raise RuntimeError("Pack sources changed during validation. Rerun the check.")
        staged.replace(archive)
        return checked
    finally:
        staged.unlink(missing_ok=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--checker", required=True, type=Path)
    parser.add_argument("--checker-revision", help="Full Horizon commit used to build this checker")
    parser.add_argument("--package", action="store_true")
    args = parser.parse_args()
    revision = args.checker_revision
    if revision is not None and not re.fullmatch("[0-9a-f]{40}", revision):
        parser.error("--checker-revision must be a full lowercase Git commit hash")
    if revision is None and args.checker.resolve() == LOCAL_CHECKER:
        revision = LOCAL_REVISION
    report_dir = ROOT / "validation"
    report_dir.mkdir(exist_ok=True)
    reports = [run_check(args.checker, PACK, "source/default")]
    scratch = ROOT / ".tools"
    scratch.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="quality-", dir=scratch) as folder:
        for name, defaults in PROFILES.items():
            copy = Path(folder) / name
            shutil.copytree(PACK, copy)
            manifest = copy / "horizon-shaders.toml"
            # Preserve line endings so the Balanced check reproduces the source hash.
            original = manifest.read_bytes().decode("utf-8")
            manifest.write_bytes(with_defaults(original, defaults).encode("utf-8"))
            reports.append(run_check(args.checker, copy, name))
    manifest_data = tomllib.loads((PACK / "horizon-shaders.toml").read_text("utf-8"))
    pack_id = manifest_data["id"]
    version = manifest_data["version"]
    archive = ROOT / "dist" / f"{pack_id}-{version}.hshader"
    if args.package:
        reports.append(build_archive(args.checker, archive, reports[0]["sha256"]))
    elif archive.exists():
        reports.append(run_check(args.checker, archive, "distribution"))
    test = subprocess.run([sys.executable, "-m", "unittest", "discover", "-s", "tests", "-v"], cwd=ROOT)
    latest_runtime = report_dir / version / "runtime.json"
    if not latest_runtime.exists():
        latest_runtime = report_dir / "latest-client-runtime.json"
    runtime = json.loads(latest_runtime.read_text("utf-8")) if latest_runtime.exists() else {}
    full_pack_visual = (runtime.get("full_pack_loaded") is True
                        and runtime.get("visual_captured") is True
                        and runtime.get("pack_sha256") == reports[0]["sha256"])
    comparative = verified_benchmark(runtime, latest_runtime.parent, reports[0], archive)
    short_timing = (runtime.get("pack_sha256") == reports[0]["sha256"]
                    and runtime.get("performance", {}).get("short_fixture_gpu_timing") is True)
    evidence = {
        "upstream_revision": revision,
        "checks": reports,
        "package_contract_tests_passed": test.returncode == 0,
        "backends": ["SPIR-V (Vulkan)", "MSL (Metal)", "HLSL (DirectX)"],
        "official_checker_option_sets": ["defaults", "all minimums", "all maximums"],
        "full_pack_runtime_visual_verified": full_pack_visual,
        "full_pack_runtime_report": latest_runtime.relative_to(report_dir).as_posix()
        if latest_runtime.exists() else None,
        "performance_measured": comparative or short_timing,
        "comparative_shader_overhead_measured": comparative,
    }
    (report_dir / "checker.json").write_text(json.dumps(evidence, indent=2) + "\n", encoding="utf-8")
    return test.returncode


if __name__ == "__main__":
    sys.exit(main())
