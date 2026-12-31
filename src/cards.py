"""Generate the sRGB test charts locally. The comparison photo is separate."""

import cv2 as cv
import numpy as np

from chart import chart
from engine import data

# Additional mid-saturation fields avoid phone clipping at the RGB cube corners.
fields = [
    (212, 105, 105),
    (106, 193, 106),
    (103, 112, 211),
    (96, 186, 189),
    (193, 104, 184),
    (200, 181, 100),
    (208, 162, 140),
    (125,) * 3,
]
names = ["红", "绿", "蓝", "青", "品红", "黄", "肤色", "中灰"]


def generate():
    for j in range(2):
        for i, c in enumerate(fields):
            b = chart(j, i + 6)
            b[:, 224:976] = c[::-1]
            cv.imwrite(f"board{i + 6}-{j}.png", b)
    # Diagnostic print, including a continuous ramp and warm/cool swatches.
    img = np.full((660, 1100, 3), 241, dtype=np.uint8)
    img[32:152, 30:1070] = np.linspace(0, 255, 1040, dtype=np.uint8)[None, :, None]
    for i, c in enumerate(data[1]):
        y, x = divmod(i, 8)
        x = 30 + x * 130
        y = 173 + y * 110
        img[y : y + 103, x : x + 124] = c[::-1]
    for i, c in enumerate(
        [
            (242, 219, 196),
            (223, 175, 146),
            (181, 118, 88),
            (111, 76, 63),
            (77, 56, 55),
            (106, 124, 137),
            (165, 194, 195),
            (226, 235, 234),
        ]
    ):
        x = 30 + i * 130
        img[518:627, x : x + 124] = c[::-1]
    cv.imwrite("compare.png", img)
    cv.imwrite("white.png", np.full_like(img, 255))


def comparison(before, gray, after):
    # Normalized diagnostic samples; show the candidate even when it was rejected.
    img = np.full((732, 1670, 3), 28, np.uint8)
    for i, (title, values) in enumerate(
        [
            ("MacBook / Reference", before[0]),
            ("External / Paper white", before[1]),
            ("External / Gray", gray[1]),
            ("External / Color", after[1]),
        ]
    ):
        x = 24 + i * 410
        cv.putText(
            img,
            title,
            (x, 55),
            cv.FONT_HERSHEY_SIMPLEX,
            0.82,
            (245, 245, 245),
            2,
            cv.LINE_AA,
        )
        for k, c in enumerate(values):
            col = k % 4
            row = k // 4
            xx = x + col * 96
            yy = 88 + row * 96
            img[yy : yy + 89, xx : xx + 89] = np.clip(c[::-1], 0, 255).astype(np.uint8)
    cv.putText(
        img,
        "Camera samples  /  relative RGB, not a colorimetric proof",
        (24, 699),
        cv.FONT_HERSHEY_SIMPLEX,
        0.68,
        (196, 196, 196),
        1,
        cv.LINE_AA,
    )
    if not cv.imwrite("comparison.png", img):
        raise OSError("Cannot write comparison")
