import unittest
from unittest.mock import Mock, patch

import numpy as np

import worker
from brightness import frame_pose, stability_hint
from sampling import guide, inside


class Capture(unittest.TestCase):
    def setUp(self):
        self.corners = np.array(
            [
                [[120, 160], [420, 160], [120, 340], [420, 340]],
                [[580, 160], [880, 160], [580, 340], [880, 340]],
            ],
            float,
        )
        self.pose = frame_pose(self.corners, (500, 1000, 4))
        self.poses = np.tile(self.pose, (15, 1))
        self.batch = np.full((15, 2, 24, 3), 200.0)
        self.clip = np.zeros_like(self.batch)

    def test_alignment(self):
        # The physical radius and center must match what the host draws.
        self.assertFalse(inside(None))
        pose = self.pose.copy()
        pose[2:] = [0.37, 0.27, 0.35, 0.31, 0.156, -0.058, -0.028, -0.026]
        radius = guide(pose, None)["radius"] * 198
        for angle in np.linspace(0, 2 * np.pi, 17):
            for r, expected in [(0, True), (radius, True), (radius + 0.01, False)]:
                pose[:2] = [
                    0.5 + np.cos(angle) * r / 352,
                    0.5 + np.sin(angle) * r / 198,
                ]
                self.assertEqual(inside(pose), expected)
                self.assertEqual(guide(pose, 1.0)["aligned"], expected)

    def test_stability(self):
        self.assertIsNone(stability_hint(self.batch, self.clip, self.poses))
        self.poses[:5, 0] += 0.04
        self.assertIn("手机", stability_hint(self.batch, self.clip, self.poses))

    def test_common_mode_exposure(self):
        self.batch += np.linspace(-6, 6, 15)[:, None, None, None]
        self.assertTrue(np.all(self.batch[:, 0] == self.batch[:, 1]))
        self.assertIn("曝光", stability_hint(self.batch, self.clip, self.poses))

    def test_clipping_does_not_block_capture(self):
        self.clip[:, 1, :, 0] = 0.06
        self.assertLess(self.clip.mean(), 0.025)
        self.assertIsNone(stability_hint(self.batch, self.clip, self.poses))

    def test_noisy_ratio(self):
        self.batch[::2, 0] += 5
        self.assertIn("两屏", stability_hint(self.batch, self.clip, self.poses))


class Feedback(unittest.TestCase):
    def simulate(self, gray, uneven=False):
        rig = Mock(level=[0.8607, 1.0])
        writes = []
        fields = []

        def change(screen, level):
            self.assertEqual(screen, 0)
            self.assertNotIn(1, fields)
            rig.level[0] = level
            writes.append(level)

        rig.setlevel.side_effect = change

        def read(label, index, *args):
            fields.append(index)
            sample = np.full((2, 24, 3), 200.0)
            if index == 1 and gray is None:
                raise TimeoutError(label)
            gap = gray if index == 1 else 0.5 * (rig.level[0] - 0.86)
            sample[0] *= np.exp(gap)
            if uneven and not index:
                sample[0, :12] *= 1.1
            return sample

        data = {}
        with patch.multiple(
            worker,
            read=read,
            report=data,
            check=Mock(),
            send=Mock(),
            save=Mock(),
            log=Mock(),
        ):
            worker.sync(rig)
        self.assertEqual(fields, [0] * (len(fields) - 1) + [1])
        self.assertLessEqual(fields.count(0), 4)
        self.assertEqual(writes[0], 1.0)
        self.assertTrue(np.all(np.diff(writes) < 0))
        self.assertTrue(np.all(np.diff(writes) >= -0.100001))
        return writes, data["brightness"]

    def test_gray_has_no_control_authority(self):
        baseline, record = self.simulate(0.0)
        self.assertAlmostEqual(baseline[-1], 0.86, delta=0.02)
        self.assertEqual(record["state"], "白场已匹配")
        for off in [-0.09, 0.11]:
            with self.subTest(gray=off):
                levels, result = self.simulate(off)
                self.assertEqual(levels, baseline)
                self.assertIn("中灰", result["state"])
        with self.assertRaisesRegex(TimeoutError, "复核中灰"):
            self.simulate(None)

    def test_spatial_error_stops_dimming(self):
        levels, result = self.simulate(0.02, uneven=True)
        self.assertEqual(levels, [1.0])
        self.assertIn("不均", result["state"])
