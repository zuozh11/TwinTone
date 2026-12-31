"""Match the two white fields. The camera's code values are not luminance."""

import numpy as np

LUMA = np.array([0.2126, 0.7152, 0.0722])
TOLERANCE = 0.018
MAX_SPREAD = 0.075


def field_gap(field):
    """Positive if the camera sees the MacBook as brighter."""
    gray = field @ LUMA
    q = np.log(np.maximum(gray[0], 10) / np.maximum(gray[1], 10)).reshape(4, 6)
    center = np.median(q[1:3, 1:5])
    return float(0.65 * center + 0.35 * np.median(q)), float(
        np.percentile(q, 85) - np.percentile(q, 15)
    )


def frame_pose(corners, shape):
    """Use all marker centres, not the surrounding window or the live preview."""
    p = np.asarray(corners).reshape(2, 2, 2, 2)
    h, w = shape[:2]
    widths = np.linalg.norm(p[:, :, 1] - p[:, :, 0], axis=-1)
    heights = np.linalg.norm(p[:, 0] - p[:, 1], axis=-1)
    centers = p.mean((1, 2)) / [w, h]
    return np.array(
        [
            *centers.mean(0),
            *widths.mean(1) / w,
            *heights.mean(1) / h,
            *np.log(heights[:, 0] / heights[:, 1]),
            *np.log(widths[:, 0] / widths[:, 1]),
        ]
    )


def stability_hint(recent, clips, poses, diagnostics=None):
    def reject(message, metric, value, limit):
        if diagnostics is not None:
            diagnostics.update(metric=metric, value=round(float(value), 5), limit=limit)
        return message

    for name, columns, limit in (
        ("center", slice(0, 2), 0.035),
        ("size", slice(2, 6), 0.022),
    ):
        motion = np.max(np.ptp(poses[:, columns], axis=0))
        if motion > limit:
            return reject("请保持手机位置和距离稳定", name, motion, limit)
    signal = np.median(recent @ LUMA, axis=2)
    # Use the same three time blocks as the RGB check. Individual noisy
    # frames are allowed, large alternating brightness differences are not.
    n = len(signal) // 3
    gaps = np.array([field_gap(x)[0] for x in recent])
    jitter = np.ptp(np.percentile(gaps, [10, 90]))
    if jitter > 0.024:
        return reject("等待两屏读数稳定", "gap_jitter", jitter, 0.024)
    levels = np.median(signal.reshape(3, n, 2), axis=1)
    drift = np.max(np.ptp(levels, axis=0) / np.maximum(np.median(signal, axis=0), 1))
    if drift > 0.016:
        return reject("等待相机曝光稳定", "exposure", drift, 0.016)
    drift = np.ptp(np.median(gaps.reshape(3, n), axis=1))
    if drift > TOLERANCE / 2:
        return reject("等待白场读数稳定", "gap_drift", drift, TOLERANCE / 2)
    return None


def next_level(samples):
    """Damped one-way corrections from same-scene measurements only."""
    measured = samples[-1]
    x = measured["level"]
    gap = measured["white"]
    if gap <= TOLERANCE or x <= 0.15 or measured["spread"] > MAX_SPREAD:
        return None
    # Use all well-separated point pairs so a noisy last step cannot set the gain.
    slopes = [
        (a["white"] - b["white"]) / (a["level"] - b["level"])
        for i, a in enumerate(samples)
        for b in samples[i + 1 :]
        if a["level"] - b["level"] > 0.01
    ]
    slope = float(np.clip(np.median(slopes), 0.55, 3.4)) if slopes else 1.25
    # Taper continuously at the deadband. A tiny threshold crossing used to
    # trigger a full correction even when the readings were within noise.
    error = min(gap, 2 * (gap - TOLERANCE))
    step = min(0.10, 0.87 * error / slope)
    return None if step < 0.002 else max(0.15, x - step)
