import struct

import cv2 as cv
import numpy as np

from chart import centers, chart
from icc import profile, tags

train = [
    [193, 98, 91],
    [99, 176, 115],
    [99, 128, 196],
    [197, 170, 93],
    [97, 175, 183],
    [172, 109, 174],
    [207, 162, 136],
    [127, 97, 81],
    [124, 154, 174],
    [165, 128, 85],
    [107, 163, 139],
    [164, 117, 143],
    [148, 176, 105],
    [113, 97, 158],
    [177, 132, 110],
    [142, 142, 195],
]
val = [
    [180, 111, 108],
    [122, 187, 101],
    [107, 145, 201],
    [203, 175, 114],
    [98, 181, 166],
    [188, 112, 161],
    [214, 173, 150],
    [158, 103, 83],
    [120, 145, 167],
    [201, 139, 94],
    [115, 166, 117],
    [148, 117, 172],
    [142, 183, 118],
    [111, 112, 171],
    [185, 140, 133],
    [141, 174, 198],
]
levels = [73, 99, 127, 151, 174, 195, 215, 235]
items = [[levels[i]] * 3 for i in range(8)]
data = np.array(
    [items + train, [[k] * 3 for k in [86, 112, 139, 161, 180, 201, 220, 239]] + val],
    dtype=float,
)
order = np.array(
    [
        8,
        1,
        9,
        10,
        6,
        11,
        2,
        12,
        13,
        14,
        15,
        5,
        16,
        17,
        0,
        7,
        18,
        19,
        20,
        3,
        21,
        22,
        4,
        23,
    ]
)


def prep():
    for j in range(2):
        for i in range(6):
            b = chart(j, i)
            b[:, 224:976] = 177
            if i < 2:
                b[:, 224:976] = 255 if i == 0 else 172
            else:
                rows = data[(i - 2) // 2][order]
                if i % 2:
                    rows = rows[::-1]
                xy = (
                    centers
                    if j == 0
                    else centers.reshape(4, 6, 2)[:, ::-1].reshape(-1, 2)
                )
                for (x, y), rgb in zip(xy, rows):
                    b[y - 65 : y + 65, x - 56 : x + 56] = rgb[::-1]
            cv.imwrite(f"board{i}-{j}.png", b)
            if i == 0:
                cv.imwrite(f"chart{j}.png", b)


def white_ref(w, m):
    # Use the visually matched white to remove the fixed camera offset; estimate spatial shading on gray.
    ratio = np.log(np.maximum(w[0], 1) / np.maximum(w[1], 1))
    v = np.median(ratio, axis=0)
    # The user confirmed both brightness and tint. Preserve the full ratio.
    light = np.log(m[0].mean(1) / m[1].mean(1))
    x, y = ((centers - centers.mean(0)) / 600).T
    X = np.c_[np.ones(len(x)), x, y, x * y, x * x]
    z = X @ np.linalg.lstsq(X, light, rcond=None)[0]
    return np.exp(v + np.clip(z - np.median(z), -0.095, 0.095)[:, None])


def normalize(pair, factors, flip):
    x = pair.copy()
    x[1] = x[1] * factors
    if flip:
        x = x[:, ::-1]
    x = x[:, np.argsort(order)]
    return x


def chroma(rgb):
    return rgb / np.maximum(15, rgb.mean(axis=-1, keepdims=True)) * 128


def color_error(pair, skin):
    gap = np.abs(chroma(pair[1]) - chroma(pair[0]))
    return float(gap.mean()), float(gap[skin].mean()) if np.any(skin) else 0.0


def color_loss(color, skin):
    return 1.45 * color + 0.35 * skin


def neutral_loss(light, gray):
    return 0.28 * light + 0.85 * gray


def err(a):
    gray = a[:, :8]
    w = np.array([0.2126, 0.7152, 0.0722])
    luma = (gray[1] - gray[0]) @ w
    ne = np.mean(np.abs(chroma(gray[1]) - chroma(gray[0])))
    clr, skin = color_error(a[:, 8:], np.isin(np.arange(a.shape[1] - 8), [6, 7]))
    lum = np.mean(abs(luma))
    loss = neutral_loss(lum, ne) + color_loss(clr, skin)
    return {
        k: round(float(v), 3)
        for k, v in zip(
            ["loss", "gray", "color", "skin", "light"], [loss, ne, clr, skin, lum]
        )
    }


def fit_gray(pair):
    # Only the neutral ramp contributes to the first stage.
    a, b = pair

    n = np.arange(256)
    curves = []
    dif = a[:8] - b[:8]
    lum = dif @ np.array([0.2126, 0.7152, 0.0722])
    chrom = dif - dif.mean(axis=1, keepdims=True)
    for ch in range(3):
        off = np.clip(lum * 0.42, -3.6, 3.6) + np.clip(chrom[:, ch] * 0.44, -2.2, 2.2)
        off = np.interp(n, np.r_[0, levels, 255], np.r_[0, off, 0])
        off = np.convolve(np.pad(off, 11, "edge"), np.ones(23) / 23, mode="valid")
        off *= np.clip((255 - n) / 32, 0, 1) * np.clip(n / 24, 0, 1)
        curves.append(n + off)
    return np.array(curves)


def fit_color(pair, single=None, inputs=None):
    """Fit a neutral-preserving matrix to measured chroma, after the ramp is active."""
    rgb = data[0, 8:] / 255
    samples = pair[:, 8:]
    skin = np.isin(np.arange(len(rgb)), [6, 7])
    if single is not None:
        rgb = np.vstack([rgb, np.asarray(inputs) / 255])
        samples = np.concatenate([samples, single], axis=1)
        skin = np.r_[skin, np.arange(len(inputs)) == 6]
    ok = (np.min(samples, axis=(0, 2)) > 12) & (np.max(samples, axis=(0, 2)) < 246)
    if ok.sum() < 10:
        return np.zeros((3, 3))
    rgb = rgb[ok]
    target, measured = samples[:, ok]
    skin = skin[ok]
    linear = rgb**2.2

    def objective(t):
        # Local response approximation only. Actual panel response is measured
        # with both layouts before adjusting the gain or ranking profiles.
        drive = linear @ (np.eye(3) + t).T
        if drive.min() <= 0 or drive.max() > 1 or np.max(np.abs(t)) > 0.035:
            return np.inf
        prediction = measured * (drive ** (1 / 2.2) / rgb)
        return color_loss(
            *color_error(np.stack([target, prediction]), skin)
        ) + 12 * np.sum(t * t)

    # Each direction transfers equal amounts within a row. T @ [1,1,1] = 0.
    directions = []
    for row in range(3):
        for x, y in ((0, 1), (1, 2), (2, 0)):
            d = np.zeros((3, 3))
            d[row, x], d[row, y] = 1.0, -1.0
            directions.extend([d, -d])
    matrix = np.zeros((3, 3))
    best = objective(matrix)
    for step in (0.016, 0.008, 0.004, 0.002, 0.001):
        for _ in range(12):
            base = matrix
            for direction in directions:
                trial = base + step * direction
                value = objective(trial)
                if value < best - 1e-9:
                    matrix, best = trial, value
            if matrix is base:
                break
    return matrix


def feedback(base, probe):
    """Use measured change on training patches only. Gain zero is the parent ICC."""
    changes = []
    for before, after in zip(base, probe, strict=True):
        # Remove exposure changes shared with the internal display. Project
        # in the camera's measurement space, with the reference held fixed.
        ref_gain = np.maximum(before[0], 1) / np.maximum(after[0], 1)
        changes.append(after[1] * ref_gain - before[1])
    scores = []
    for gain in np.arange(0.0, 1.26, 0.125):
        projections = []
        for before, delta in zip(base, changes, strict=True):
            projected = before.copy()
            projected[1] = np.clip(before[1] + gain * delta, 0, 255)
            projections.append(projected)
        metrics = err(np.mean(projections, axis=0))
        scores.append({"gain": float(gain), **metrics})
    best = min(scores, key=lambda x: x["loss"])
    return best["gain"], scores


def gray_profile(src, curves, name):
    if not (
        np.diff(curves).min() > 0.55 and np.allclose(curves[:, [0, 255]], [0, 255])
    ):
        raise ValueError("Invalid tonal curve")
    return profile(src, [1] * 3, name, curves=curves)


def color_profile(src, T, name):
    if not np.allclose(T.sum(1), 0) or np.max(np.abs(T)) > 0.044:
        raise ValueError("Unstable neutral axis")
    m = np.column_stack(
        [
            np.array(struct.unpack_from(">iii", tags(src.read_bytes())[k + b"XYZ"], 8))
            / 65536
            for k in (b"r", b"g", b"b")
        ]
    )
    matrix = m @ np.linalg.inv(np.eye(3) + T)
    if not (np.allclose(matrix.sum(1), m.sum(1)) and np.linalg.det(matrix) > 0.08):
        raise ValueError("Invalid primaries")
    # The source already contains the first-stage vcgt. Never apply it twice.
    return profile(src, [1] * 3, name, matrix=matrix)


if __name__ == "__main__":
    prep()
