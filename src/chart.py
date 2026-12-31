import cv2 as cv
import numpy as np

cv.setNumThreads(3)
D = cv.aruco.getPredefinedDictionary(cv.aruco.DICT_4X4_250)
# Neutral ramp, local RGB probes, independent memory colours and two white/highlight checks
colors = np.array(
    [
        [54] * 3,
        [84] * 3,
        [110] * 3,
        [136] * 3,
        [165] * 3,
        [192] * 3,
        [255] * 3,
        [229] * 3,
        [184] * 3,
        [235] * 3,
        [255] * 3,
        [105] * 3,
        [181, 81, 71],
        [79, 155, 101],
        [65, 112, 182],
        [219, 170, 69],
        [99, 172, 183],
        [166, 97, 146],
        [217, 171, 143],
        [149, 101, 78],
        [130, 152, 178],
        [129] * 3,
        [207] * 3,
        [255] * 3,
    ]
)
centers = np.array([(300 + 120 * (i % 6), 174 + 144 * (i // 6)) for i in range(24)])
markers = np.array([(112, 112), (1088, 112), (112, 668), (1088, 668)])


# Each field owns a group of eight IDs (two screens, four corners per screen).
MARKERS_PER_FIELD = 8


def chart(board, field=0):
    a = np.full((780, 1200, 3), 180, np.uint8)
    for i, (x, y) in enumerate(markers):
        a[y - 112 : y + 112, x - 112 : x + 112] = 246
        a[y - 84 : y + 84, x - 84 : x + 84] = cv.aruco.generateImageMarker(
            D, field * MARKERS_PER_FIELD + board * 4 + i, 168
        )[:, :, None]
    for (x, y), rgb in zip(
        centers if board == 0 else centers.reshape(4, 6, 2)[:, ::-1].reshape(-1, 2),
        colors,
    ):
        a[y - 65 : y + 65, x - 56 : x + 56] = rgb[::-1]
    return a


if __name__ == "__main__":
    for j in range(2):
        cv.imwrite(f"chart{j}.png", chart(j))
