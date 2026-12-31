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
        board = chart(j)
        for i in range(6):
            b = board.copy()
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
    v -= v.mean()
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


def err(a):
    gray = a[:, :8]
    w = np.array([0.2126, 0.7152, 0.0722])
    luma = (gray[1] - gray[0]) @ w
    a = a / np.maximum(15, a.mean(axis=2, keepdims=True)) * 128
    delta = a[1] - a[0]
    ne = np.mean(np.abs(delta[:8]))
    clr = np.mean(np.abs(delta[8:]))
    skin = np.mean(np.abs(delta[14:16]))
    lum = np.mean(abs(luma))
    loss = 0.28 * lum + 0.85 * ne + 1.45 * clr + 0.35 * skin
    return {
        k: round(float(v), 3)
        for k, v in zip(
            ["loss", "gray", "color", "skin", "light"], [loss, ne, clr, skin, lum]
        )
    }


def fit(pair, single=None, inputs=None):
    # Neutral-preserving correction in linear RGB. Fit only unsaturated training colours.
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
    rgb = data[0, 8:] / 255
    samples = pair[:, 8:]
    if single is not None:
        rgb = np.vstack([rgb, np.asarray(inputs) / 255])
        samples = np.concatenate([samples, single], axis=1)
    # Approximate relative chromatic residuals in linear light after neutral-ramp effects.
    u = samples[0] / samples[0].mean(1, keepdims=True)
    v = samples[1] / samples[1].mean(1, keepdims=True)
    delta = (u - v) * rgb.mean(1, keepdims=True)
    ok = (np.min(samples, axis=(0, 2)) > 12) & (np.max(samples, axis=(0, 2)) < 246)
    if ok.sum() < 10:
        raise ValueError("clipped training chart")
    x = rgb**2.2
    x -= x.mean(1, keepdims=True)
    target = 2.2 * rgb**1.2 * np.clip(delta, -0.08, 0.08)
    T = np.linalg.solve(x[ok].T @ x[ok] + 0.14 * np.eye(3), x[ok].T @ target[ok]).T
    T -= T.mean(1, keepdims=True)
    T *= min(0.57, 0.044 / max(np.max(abs(T)), 0.001))
    if not np.allclose(T.sum(1), 0):
        raise ValueError("Unstable neutral axis")
    return np.array(curves), T


def candidate(src, curves, T, name):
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
    if not (
        np.diff(curves).min() > 0.55 and np.allclose(curves[:, [0, 255]], [0, 255])
    ):
        raise ValueError("Invalid tonal curve")
    return profile(src, [1] * 3, name, curves, matrix)


if __name__ == "__main__":
    prep()
