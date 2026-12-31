"""One stationary target and one time budget per camera measurement."""

from dataclasses import dataclass

import numpy as np

from brightness import LUMA, field_gap, stability_hint
from measure import rgb_stability

BUDGET = 5.0
# Radius relative to preview height. The host draws the same circle.
RADIUS = 18 / 198
ASPECT = 352 / 198


def inside(pose):
    return (
        pose is not None
        and np.hypot((pose[0] - 0.5) * ASPECT, pose[1] - 0.5) <= RADIUS + 1e-10
    )


def guide(pose, remaining):
    return {
        "point": [] if pose is None else pose[:2].tolist(),
        "aligned": bool(inside(pose)),
        "radius": RADIUS,
        "remaining": remaining,
    }


@dataclass
class Reading:
    rgb: np.ndarray
    quality: float
    reason: str
    data: dict


def evaluate(samples, brightness, index, start):
    """Compare valid, paired frames only. Geometry can affect rank, never eligibility."""
    times, values, poses = map(np.asarray, zip(*samples))
    recent, clips = values[:, :, :24], values[:, :, 24:]
    pose = np.median(poses, axis=0)
    clip = float(clips.mean())
    rgb = np.median(recent, axis=0)
    # Keep a short sample only as a fallback for a slow camera. Full windows
    # always take priority. For the statistics use three equal time blocks.
    n = len(samples)
    used = n // 3 * 3
    diag = {}
    stable, drift, jitter = rgb_stability(recent[-used:], diag)
    movement = max(
        np.ptp(poses[:, :2], axis=0).max() / 0.035,
        np.ptp(poses[:, 2:6], axis=0).max() / 0.022,
    )
    reason = ""
    if movement > 1:
        reason = "movement"
    elif (
        not stable
        or brightness
        and stability_hint(recent[-used:], clips[-used:], poses[-used:], diag)
    ):
        reason = diag["metric"]
    # Lower is better. Compare measured drift, instability and motion
    # on their own scales. A persistent perspective offset cannot block a shot.
    quality = float(
        drift.max() / 3
        + jitter.max() / 9
        + movement
        + np.max(np.abs(pose[6:]))
        + abs(np.log(pose[2] / pose[3]))
    )
    extra = {}
    if brightness:
        gaps = np.array([field_gap(x)[0] for x in recent])
        quality += float(np.ptp(np.percentile(gaps, [10, 90])) / 0.024)
        extra["signal"] = np.median(recent @ LUMA, axis=2).round(2).tolist()
        extra["frame_gaps"] = gaps.round(5).tolist()
    return Reading(
        rgb,
        quality,
        reason,
        dict(
            **extra,
            board=index,
            rgb=rgb.round(2).tolist(),
            clip=clip,
            clip_by_channel=clips.mean((0, 2)).round(6).tolist(),
            pose=pose.round(5).tolist(),
            frame_seconds=(times - start).round(3).tolist(),
            rgb_drift=drift.round(3).tolist(),
            rgb_jitter=jitter.round(3).tolist(),
            diagnostic=diag,
            score=round(quality, 4),
            frames=n,
        ),
    )
