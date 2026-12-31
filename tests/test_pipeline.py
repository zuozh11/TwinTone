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
        expected = {"demo": False, "profile": "stub", "scale": 60}
        self.assertEqual(sessions[1], expected)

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
        T = engine.fit_color(np.array([base, obs]))
        self.assertGreater(T[0, 1], 0)
        self.assertLess(T[0, 0], 0)
        np.testing.assert_allclose(T.sum(1), 0, atol=1e-7)
        written = engine.color_profile(self.src, T, "TwinTone test")
        self.assertNotEqual(
            tags(written)[b"gXYZ"], tags(self.src.read_bytes())[b"gXYZ"]
        )

    def test_feedback(self):
        # The probe corrects twice the actual error. Half its gain should win.
        a = np.stack([engine.data[0]] * 2)
        b = a.copy()
        b[1, 8:, 0] += 8
        c = a.copy()
        c[1, 8:, 0] -= 8
        for probe, expected in [(c, 0.5), (a, 1.0), (b, 0.0)]:
            gain, _ = engine.feedback([b, b], [probe, probe])
            self.assertEqual(gain, expected)
        bad = b.copy()
        bad[1, 8:, 0] += 8
        self.assertEqual(engine.feedback([b, b], [bad, bad])[0], 0)

    def test_white_and_ramp_preserved(self):
        paper = Path("paper.icc")
        paper.write_bytes(paper_white(self.src, 20, -10, "TwinTone Paper"))
        w = np.ones((2, 24, 3)) * 210
        w[1] *= [0.94, 1.01, 1.02]
        fac = engine.white_ref(w, w)
        np.testing.assert_allclose(w[0], w[1] * fac)
        a = np.stack([engine.data[0]] * 2)
        a[1, :8] += 3
        curve = engine.fit_gray(a)
        a[1, 8:] += 20
        np.testing.assert_allclose(curve, engine.fit_gray(a))
        gray = Path("gray.icc")
        gray.write_bytes(engine.gray_profile(paper, curve, "TwinTone Gray"))
        final = engine.color_profile(
            gray, np.array([[0.02, -0.02, 0], [0, 0, 0], [0, 0, 0]]), "TwinTone Color"
        )

        def lut(b):
            return np.frombuffer(tags(b)[b"vcgt"][18:], dtype=">u2").reshape(3, 256)

        np.testing.assert_array_equal(
            lut(paper.read_bytes())[:, [0, -1]], lut(final)[:, [0, -1]]
        )
        np.testing.assert_array_equal(lut(gray.read_bytes()), lut(final))
        self.assertTrue(np.any(lut(final) != lut(paper.read_bytes())))
        for ch in [b"rXYZ", b"gXYZ", b"bXYZ"]:
            self.assertEqual(tags(paper.read_bytes())[ch], tags(gray.read_bytes())[ch])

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

    def test_guide_tracks_mirrored_preview(self):
        image = self.camera(0)
        _, rgb, _, normal = detect(image, True, geometry=True)
        flags, mirrored_rgb, _, mirrored = detect(image[:, ::-1], True, geometry=True)
        self.assertEqual(flags, 3)
        np.testing.assert_allclose(rgb, mirrored_rgb, atol=1)
        np.testing.assert_allclose(
            normal[:, :, 0] + mirrored[:, :, 0], image.shape[1] - 1, atol=1
        )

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
        virtual_time = [0.0]
        # Keep one color fluctuating beyond the time budget.
        frame_number = 0
        outages = []
        resumed = []
        missing_until = 0.0
        reverse_visits = 0
        control_log = []

        def tick(duration):
            virtual_time[0] += duration

        def next_frame(deadline):
            nonlocal frame_number
            if virtual_time[0] < missing_until:
                if self.index == 3:
                    tick(deadline - virtual_time[0])
                    return None
                tick(0.04)
                return imgs[1]  # live feed but no markers for the requested target
            tick(min(0.033, deadline - virtual_time[0]))
            if virtual_time[0] >= deadline:
                return None
            frame_number += 1
            image = imgs[self.index]
            if self.index == 7 and frame_number % 2:
                image = image.copy()
                image[:, :, 1] += 12
            return image

        imgs = [self.camera(i) for i in range(14)]

        def send(**kw):
            nonlocal reverse_visits, missing_until
            self.index = kw.get("field", self.index)
            if kw.get("field") == 3:
                reverse_visits += 1
            if (kw.get("field") == 3 and reverse_visits == 3) or kw.get("field") == 10:
                missing_until = virtual_time[0] + 7.0
                outages.append((self.index, r.p, len(worker.report["tests"])))
            if kw.get("paused") is False:
                resumed.append((self.index, r.p, len(worker.report["tests"])))
            if kw.get("field") is not None:
                control_log.append(kw["field"])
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
                frame=next_frame,
                clock=lambda: virtual_time[0],
                send=send,
                folder=Path.cwd(),
                report={"tests": []},
                poll=events.__next__,
            ),
            patch("time.sleep", tick),
            patch("worker.log"),
        ):
            if cancel:
                with self.assertRaises(worker.Cancel):
                    worker.worker()
                self.assertTrue(r.restored)
            else:
                worker.worker()
                self.assertFalse(r.restored)
                self.assertEqual(outages, resumed)
                self.assertEqual([n for n, _, _ in resumed], [10, 3])
                self.assertEqual(control_log.count(10), 1)
                self.assertEqual(reverse_visits, 3)
                self.assertEqual(
                    [v["reason"] for v in worker.report["camera_pauses"]],
                    ["markers", "stream"],
                )
                saved = worker.report["tests"]
                self.assertTrue(all(t["elapsed"] <= 5 for t in saved))
                self.assertEqual([t["board"] for t in saved if t["fallback"]], [7])
                self.assertEqual(worker.report["best_effort"], 1)
                self.assertGreater(
                    next(t["elapsed"] for t in saved if t["board"] == 7), 4.8
                )
                self.assertTrue(Path("comparison.png").is_file())
                self.assertEqual(Path("selected.icc").read_bytes(), r.p.read_bytes())
                self.assertFalse(worker.report["recommended"])
                self.assertEqual(
                    [t["profile"] for t in saved if "profile" in t],
                    [
                        "original",
                        "paper",
                        "gray",
                        "after",
                        "after",
                        "gray",
                        "paper",
                        "original",
                    ],
                )
                self.assertEqual([t["board"] for t in saved[-8:]], [4] * 4 + [5] * 4)
                self.assertTrue(Path("gray.icc").exists())
                self.assertEqual(
                    worker.report["scores"][worker.report["best_profile"]]["loss"],
                    min(x["loss"] for x in worker.report["scores"].values()),
                )
                self.assertEqual(worker.report["choice"], "after")
                self.assertEqual(Path("automatic.icc").read_bytes(), r.p.read_bytes())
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

    def test_saves_user_choice_even_when_recommendation_differs(self):
        shown = []
        candidate = Path("automatic.icc")
        candidate.write_bytes(b"automatic")
        paper = Path("paper.icc")
        paper.write_bytes(b"paper")

        class Preview:
            original = self.src

            def apply(self, path):
                shown.append(path)

        gray = Path("gray.icc")
        gray.write_bytes(b"gray")
        profiles = {
            "paper": paper,
            "gray": gray,
            "after": candidate,
            "original": self.src,
        }
        for best in profiles:
            for choice, expected in [
                ("after", candidate),
                ("original", self.src),
                ("gray", gray),
                ("paper", paper),
            ]:
                for immediate in [True, False]:
                    metrics = {
                        "before": {"loss": 2.1},
                        "after": {"loss": 3.55},
                        "best_profile": best,
                        "drift": 0.01,
                        "scores": {
                            k: {"loss": 1 if k == best else 2} for k in profiles
                        },
                    }
                    sent = []
                    events = iter(
                        [{"cmd": "keep", "choice": choice}]
                        if immediate
                        else [{"cmd": choice}, {"cmd": "keep"}]
                    )
                    with (
                        patch.multiple(
                            worker,
                            report=metrics,
                            folder=Path.cwd(),
                            send=lambda sent=sent, **kw: sent.append(kw),
                            poll=events.__next__,
                        ),
                        patch("time.sleep", lambda s: None),
                    ):
                        picked = worker.review(Preview(), profiles)
                    self.assertEqual(sent[0]["initial_choice"], best)
                    self.assertEqual(picked, expected)
                    self.assertEqual(shown[-1], expected)
                    self.assertEqual(metrics["choice"], choice)
                    self.assertEqual(
                        Path("selected.icc").read_bytes(), expected.read_bytes()
                    )
