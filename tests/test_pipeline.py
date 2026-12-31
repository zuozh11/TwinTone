import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import cv2 as cv
import numpy as np

import cards
import cli
import engine
import worker
from icc import TOOL, paper_white, tags
from measure import detect


class Fixture(unittest.TestCase):
    def setUp(self):
        old = os.getcwd()
        td = tempfile.TemporaryDirectory()
        self.addCleanup(td.cleanup)
        self.addCleanup(os.chdir, old)
        os.chdir(td.name)
        self.src = Path("base.icc")
        subprocess.run([TOOL, "fixture", self.src], check=True)
        engine.prep()
        cards.generate()

    def test_recording_disabled(self):
        with (
            patch("sys.argv", ["twintone", "run", "--record"]),
            patch.object(cli, "snapshot") as snapshot,
            patch("sys.stderr"),
        ):
            with self.assertRaises(SystemExit) as exc:
                cli.main()
            self.assertEqual(exc.exception.code, 2)
            snapshot.assert_not_called()
        Path("initial.json").write_text(json.dumps({"record": True}))
        with (
            patch.object(worker, "Rig") as rig,
            self.assertRaisesRegex(RuntimeError, "Recording disabled"),
        ):
            worker.worker()
        rig.assert_not_called()

    def test_restart(self):
        sessions = []

        def launch(args, check):
            folder = Path(args[-1])
            self.assertEqual(folder, Path.cwd())
            sessions.append(json.loads(Path("initial.json").read_text()))
            Path("scale.txt").write_text("60")
            Path("result.json").write_text(
                json.dumps({"state": "Restart" if len(sessions) == 1 else "Cancelled"})
            )

        with (
            patch.multiple(
                cli,
                STATE=Path.cwd() / "runs",
                snapshot=lambda: {"profile": "stub"},
                paper_white=lambda *args: None,
                generate=lambda: None,
                prep=lambda: None,
            ),
            patch(
                "sys.argv",
                [
                    "twintone",
                    "run",
                    "--paper",
                    "4",
                    "-5",
                    "--resume-level",
                    "83",
                ],
            ),
            patch("subprocess.run", launch),
        ):
            mask = os.umask(0o077)
            try:
                cli.main()
            finally:
                os.umask(mask)
        self.assertEqual(len(sessions), 2)
        self.assertEqual(sessions[0]["warm"], 4)
        self.assertEqual(sessions[1], {"demo": False, "profile": "stub", "scale": 60})

    def test_slider_axes(self):
        for warm, tint, ch in [(100, 0, 2), (-100, 0, 0), (0, 100, 1)]:
            buf = paper_white(self.src, warm, tint, "TwinTone test")
            curve = np.frombuffer(
                tags(buf)[b"vcgt"][18:], dtype=">u2", count=768
            ).reshape(3, 256)
            self.assertEqual(np.argmin(curve[:, -1]), ch)
            self.assertTrue((np.diff(curve.astype(float), axis=1) >= 0).all())
        with self.assertRaises(ValueError):
            paper_white(self.src, 0, 120, "test")

    def test_matrix(self):
        base = engine.data[0]
        obs = base.copy()
        obs[:, 0] -= 0.06 * (obs[:, 1] - obs[:, 0])
        curve, T = engine.fit(np.array([base, obs]))
        self.assertGreater(T[0, 1], 0)
        self.assertLess(T[0, 0], 0)
        np.testing.assert_allclose(T.sum(1), 0, atol=1e-7)
        written = engine.candidate(self.src, curve, T, "TwinTone test")
        self.assertNotEqual(
            tags(written)[b"gXYZ"], tags(self.src.read_bytes())[b"gXYZ"]
        )

    def test_rejection(self):
        a = np.stack([engine.data[1]] * 2)
        b = a.copy()
        b[1, 10:15, 0] += 20
        self.assertFalse(worker.accept(a, a, b, b)[-1])
        self.assertFalse(worker.accept(a, a, a, a)[-1])
        self.assertTrue(worker.accept(b, b, a, a)[-1])

    def test_camera_order(self):
        for i in range(14):
            a = self.camera(i)
            flag, b, _ = detect(a, True)
            self.assertEqual(flag, 3)
            np.testing.assert_allclose(b[0, :24], b[1, :24], atol=1)
            if 2 <= i <= 5:
                got = engine.normalize(b[:, :24], np.ones((24, 3)), i % 2)
                np.testing.assert_allclose(
                    got[0], 0.8 * engine.data[(i - 2) // 2], atol=1.1
                )
        self.assertNotEqual(detect(a[:, : a.shape[1] // 2])[0], 3)

    @staticmethod
    def camera(i):
        a = np.hstack([cv.imread(f"board{i}-{j}.png") for j in range(2)])
        return cv.resize(
            cv.copyMakeBorder(
                (a * 0.8).astype("uint8"), 40, 40, 40, 40, cv.BORDER_CONSTANT
            ),
            None,
            fx=0.57,
            fy=0.57,
        )

    def simulate(self, cancel):
        # Run the same protocol as the camera without requesting access or writing real settings.
        case = self

        class Fake:
            def __init__(self, state):
                self.original = self.reference = self.p = case.src
                self.state = state
                self.b = None
                self.level = [0.7, 0.9]
                self.restored = False

            def setlevel(self, i, x):
                self.level[i] = x

            def guard(self):
                pass

            def cleanup(self):
                pass

            def setauto(self, on):
                pass

            def install(self, b):
                f = Path(str(len(list(Path().glob("*.icc")))) + ".icc")
                f.write_bytes(b)
                return f

            def apply(self, f):
                self.p = f

            def discard(self, f):
                pass

            def restore(self):
                self.restored = True
                self.p = self.original

        state = {"brightness": [0.7, 0.9], "record": False}
        r = Fake(state)
        Path("initial.json").write_text(json.dumps(state))
        self.index = 0
        imgs = [self.camera(i) for i in range(14)]

        def send(**kw):
            self.index = kw.get("field", self.index)
            if cancel and self.index == 12:
                raise worker.Cancel()

        events = iter(
            [
                {"cmd": "white", "warm": 3, "tint": -2, "level": 0.65},
                {"cmd": "remeasure", "warm": 3, "tint": -2},
                {"cmd": "confirm", "warm": 3, "tint": -2, "level": 0.78},
                {"cmd": "original"},
                {"cmd": "after"},
                {"cmd": "keep"},
            ]
        )
        with (
            patch.multiple(
                worker,
                Rig=lambda s: r,
                active=lambda x: r.p,
                frame=lambda: imgs[self.index],
                send=send,
                folder=Path.cwd(),
                report={"tests": []},
                poll=lambda: next(events),
            ),
            patch("time.sleep", lambda n: None),
            patch("worker.log"),
        ):
            if cancel:
                with self.assertRaises(worker.Cancel):
                    worker.worker()
                self.assertTrue(r.restored)
            else:
                worker.worker()
                self.assertFalse(r.restored)
                self.assertTrue(Path("comparison.png").is_file())
                self.assertEqual(Path("selected.icc").read_bytes(), r.p.read_bytes())
                self.assertFalse(worker.report["accepted"])
                self.assertEqual(len(worker.report["brightness_runs"]), 2)
                self.assertEqual(worker.report["paper"], (3, -2))
                self.assertEqual(r.level, [0.78, 0.9])
                self.assertEqual(worker.report["brightness"]["selected"], 0.78)
                self.assertNotEqual(
                    worker.report["brightness_runs"][-1]["selected"], 0.78
                )

    def test_end_to_end(self):
        self.simulate(False)

    def test_cancel(self):
        self.simulate(True)

    def test_soft_dimming_range(self):
        import icc

        for step in [1.0, 0.86, 0.74, 0.65]:
            buf = icc.profile(self.src, [step] * 3, "TwinTone dimming")
            curve = np.frombuffer(
                tags(buf)[b"vcgt"][18:], dtype=">u2", count=768
            ).reshape(3, 256)
            np.testing.assert_allclose(curve[:, -1] / 65535, step, atol=0.0001)
        with self.assertRaises(ValueError):
            icc.profile(self.src, [0.60] * 3, "TwinTone dimming")

    def test_only_the_internal_display_can_dim(self):
        class DisplayPair:
            def __init__(self):
                self.level = [0.4, 1.0]
                self.changes = []
                self.original = case_original

            def apply(self, p):
                pass

            def setauto(self, value):
                self.auto = value

            def setlevel(self, i, value):
                assert i == 0
                self.changes.append(value)
                self.level[i] = value

        case_original = self.src
        for brighter in (0, 1):
            rig = DisplayPair()

            def sample(*args, rig=rig, brighter=brighter):
                emitted = np.array(rig.level)
                emitted[brighter] *= 1.19
                return np.ones((2, 24, 3)) * 160 * emitted[:, None, None]

            with patch.multiple(
                worker,
                send=lambda **kwargs: None,
                read=sample,
                save=lambda: None,
                report={},
            ):
                worker.sync(rig)
            self.assertLessEqual(len(rig.changes), 4)
            self.assertFalse(rig.auto)
            self.assertEqual(rig.level[1], 1.0)
            self.assertEqual(rig.changes[0], 1.0)
            self.assertTrue(all(x < 0 for x in np.diff(rig.changes)))
            self.assertAlmostEqual(
                rig.level[0], 1 / 1.19 if brighter == 0 else 1, delta=0.02
            )

    def test_failed_candidate_is_preview_only(self):
        shown = []
        candidate = Path("rejected.icc")

        class Preview:
            original = self.src

            def apply(self, path):
                shown.append(path)

        metrics = {"before": {"loss": 2.1}, "after": {"loss": 3.55}}
        events = iter([{"cmd": "after"}, {"cmd": "keep"}])
        with (
            patch.multiple(
                worker,
                report=metrics,
                send=lambda **kw: None,
                poll=lambda: next(events),
            ),
            patch("time.sleep", lambda s: None),
        ):
            picked = worker.review(Preview(), self.src, self.src, candidate)
        self.assertEqual(picked, self.src)
        self.assertEqual(shown, [candidate, self.src])
