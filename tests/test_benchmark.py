"""Synthetic capture records only. No client, fixture or GPU required."""
import hashlib
import json
from pathlib import Path
import tempfile
import unittest

from tools.summarize_benchmark import compare, SCENE
from tools.validate import verified_benchmark


class BenchmarkTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.folder = Path(temp.name)
        self.archive = self.folder / "plume_shader-0.8.0.hshader"
        self.archive.write_bytes(b"current")
        (self.folder / "plume_shader-0.7.8.hshader").write_bytes(b"stock")
        self.source = dict(id="plume_shader", version="0.8.0",
                           sha256=hashlib.sha256(b"current").hexdigest())
        self.runtime = dict(pack_sha256=self.source["sha256"],
                            performance={"benchmark_report": "result.json"})
        self.dirs = []
        for index, name in enumerate(("Off", "Stock", "Lite", "Balanced", "High", "Ultra")):
            folder = self.folder / name
            folder.mkdir()
            self.dirs.append(folder)
            renderer = dict(gpu="GPU", driver="Driver", backend="Vulkan", size=[1920, 1200],
                            msaa_samples=1, resolution_scale=100, dynamic_resolution=False)
            meta = dict(client_sha256="1"*64, scene_sha256=hashlib.sha256(SCENE.read_bytes()).hexdigest(),
                        world="Fixture", level_sha256="2"*64, chunks=12, renderer=renderer,
                        dimension="overworld", ray_tracing=False, backend="vulkan", still=False,
                        window=[1536, 960])
            if index:
                meta.update(pack=self.source["id"], version=self.source["version"],
                            pack_sha256=self.source["sha256"], preset=name, fov=0)
            if index == 1:
                meta.update(version="0.7.8", preset="Balanced", pack_sha256=hashlib.sha256(b"stock").hexdigest())
            (folder / "run.json").write_text(json.dumps(meta))
            status = dict(renderer=renderer, dimension="overworld", render_distance=12)
            ms = 2 + index
            sample = dict(seconds=7, avg_fps=120, gpu_ms=[ms]*30,
                          gpu=dict(p50_ms=ms, p95_ms=ms, p99_ms=ms, max_ms=ms))
            detail = dict(sample, shader_passes={"sky": 1} if index else {})
            rows = [status, detail, detail, sample, status]
            (folder / "capture.jsonl").write_text("\n".join(map(json.dumps, rows)))

    def verify(self, report):
        (self.folder / "result.json").write_text(json.dumps(report))
        return verified_benchmark(self.runtime, self.folder, self.source, self.archive)

    def test_deltas_and_exact_evidence(self):
        report = compare(self.dirs)
        deltas = report["runs"][2]["phases"]["flight"]["delta_vs"]
        self.assertEqual(deltas["Off"], dict(p50_ms=2, p50_percent=100, p95_ms=2))
        self.assertEqual(deltas["Stock"]["p50_ms"], 1)
        self.assertTrue(self.verify(report))
        deltas["Off"]["p50_ms"] = -2
        self.assertFalse(self.verify(report))

    def test_missing_or_wrong_reference_and_presets(self):
        self.assertFalse(self.verify(compare(self.dirs[1:])))
        self.assertFalse(self.verify(compare(self.dirs[:1] + self.dirs[2:])))
        self.assertFalse(self.verify(compare(self.dirs[:-1])))
        self.assertFalse(verified_benchmark({}, self.folder, self.source, self.archive))

    def test_stale_runtime_and_archives(self):
        report = compare(self.dirs)
        self.runtime["pack_sha256"] = "0"*64
        self.assertFalse(self.verify(report))
        self.runtime["pack_sha256"] = self.source["sha256"]
        self.archive.write_bytes(b"changed")
        self.assertFalse(self.verify(report))
        self.archive.write_bytes(b"current")
        (self.folder / "plume_shader-0.7.8.hshader").write_bytes(b"changed")
        self.assertFalse(self.verify(report))

    def test_capture_conditions(self):
        path = self.dirs[1] / "run.json"
        meta = json.loads(path.read_text())
        for change in (dict(fov=0.25), dict(resource_sha256="a"*64), dict(backend="dx12"),
                       dict(level_sha256="b"*64), dict(window=[512, 512]), dict(still=True),
                       dict(renderer=dict(meta["renderer"], gpu="another device"))):
            with self.subTest(change=change), self.assertRaises(ValueError):
                path.write_text(json.dumps(dict(meta, **change)))
                compare(self.dirs)

    def test_invalid_raw_samples_and_late_shader_dropout(self):
        path = self.dirs[1] / "capture.jsonl"
        rows = list(map(json.loads, path.read_text().splitlines()))
        original = rows[2]
        for change in (dict(shader_passes={}), dict(gpu_ms=[3]*29), dict(gpu_ms=[8]*30)):
            with self.subTest(change=change), self.assertRaises(ValueError):
                rows[2] = dict(original, **change)
                path.write_text("\n".join(map(json.dumps, rows)))
                compare(self.dirs)

    def test_copied_log_cannot_supply_another_preset(self):
        (self.dirs[3] / "capture.jsonl").write_bytes((self.dirs[2] / "capture.jsonl").read_bytes())
        with self.assertRaisesRegex(ValueError, "duplicate capture"):
            compare(self.dirs)
