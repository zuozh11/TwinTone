from chart import MARKERS_PER_FIELD, D, centers, cv, markers, np

params = cv.aruco.DetectorParameters()
params.cornerRefinementMethod = cv.aruco.CORNER_REFINE_SUBPIX
params.minMarkerPerimeterRate = 0.038
params.adaptiveThreshWinSizeMax = 45
det = cv.aruco.ArucoDetector(D, params)
src = np.array(
    [
        xy + off
        for xy in markers
        for off in [(-84, -84), (84, -84), (84, 84), (-84, 84)]
    ],
    np.float32,
)


def detect(bgr, flip=False, *, geometry=False, expected=None):
    gray = cv.cvtColor(
        bgr, cv.COLOR_BGRA2GRAY if bgr.shape[2] == 4 else cv.COLOR_BGR2GRAY
    )

    def find(a):
        cs, ids, _ = det.detectMarkers(a)
        best = {}
        if ids is not None:
            group = expected
            if group is None:
                group = np.bincount(ids.ravel() // MARKERS_PER_FIELD).argmax()
            for marker, c in zip(ids.ravel(), cs):
                field, k = divmod(int(marker), MARKERS_PER_FIELD)
                if field != group:
                    continue
                if k not in best or cv.contourArea(c[0]) > cv.contourArea(best[k]):
                    best[int(k)] = c[0]
        return best

    spots = find(gray)
    # A reflected marker can decode as a different valid ID. A single
    # false hit must not suppress the mirrored pass.
    mirrored = False
    if flip and len(spots) < 6:
        reverse = find(gray[:, ::-1])
        if len(reverse) > len(spots):
            mirrored = True
            spots = reverse
            bgr = bgr[:, ::-1]
    out = []
    flags = 0
    loc = []
    corners = []
    for j in range(2):
        ks = [i for i in range(4) if i + 4 * j in spots]
        if len(ks) < 3:
            continue
        x = src.reshape(4, 4, 2)[ks].reshape(-1, 2)
        y = np.concatenate([spots[k + j * 4] for k in ks])
        H, m = cv.findHomography(x, y, cv.RANSAC, 3.0)
        if H is None or m.sum() < 10:
            continue

        def proj(z, transform=H):
            return cv.perspectiveTransform(np.float32(z)[None], transform)[0]

        p = proj(markers)
        c = (
            proj(centers)
            if j == 0
            else proj(centers).reshape(4, 6, 2)[:, ::-1].reshape(-1, 2)
        )
        if (
            not cv.isContourConvex(p[[0, 1, 3, 2]])
            or abs(cv.contourArea(p[[0, 1, 3, 2]])) < 12000
        ):
            continue
        radius = int(
            np.clip(
                np.min(np.linalg.norm(proj(centers + [19, 0]) - proj(centers), axis=1)),
                3,
                18,
            )
        )
        if (
            c[:, 0].min() < radius
            or c[:, 1].min() < radius
            or c[:, 0].max() + radius >= bgr.shape[1]
            or c[:, 1].max() + radius >= bgr.shape[0]
        ):
            continue
        samples = np.array(
            [
                bgr[b - radius : b + radius, a - radius : a + radius, :3]
                for a, b in np.rint(c).astype(int)
            ]
        )
        rgb = np.mean(samples, axis=(1, 2))[:, ::-1]
        clip = ((samples >= 253) | (samples <= 2)).mean((1, 2))[:, ::-1]
        flags |= 1 << j
        out.append(np.vstack((rgb, clip)))
        loc.append(p.mean(0))
        if geometry:
            # Project the guide back onto the unmodified camera preview.
            if mirrored:
                p[:, 0] = bgr.shape[1] - 1 - p[:, 0]
            corners.append(p)
    result = flags, np.array(out), np.array(loc)
    return (*result, np.array(corners)) if geometry else result


# Three adjacent blocks of six frames. Compare each screen and each channel
# separately so shared exposure changes cannot disappear in a subtraction.
WINDOW = 18


def rgb_stability(recent, diagnostics=None):
    # Remove each patch's baseline before aggregating. A noisy pixel can
    # move either way, while exposure or white-balance shifts are coherent.
    baseline = np.median(recent, axis=0)
    signal = np.median(recent - baseline, axis=2)
    blocks = np.median(signal.reshape(3, len(recent) // 3, 2, 3), axis=1)
    drift = np.ptp(blocks, axis=0)
    jitter = np.ptp(np.percentile(signal, [10, 90], axis=0), axis=0)
    level = np.median(baseline, axis=1)
    drift_limit = 1.5 + 0.006 * level
    jitter_limit = 7 + 0.01 * level
    # Catch a change confined to part of a chart. Subtract the typical
    # within-block noise before checking the spread of the block medians.
    parts = recent.reshape(3, len(recent) // 3, *recent.shape[1:])
    centers = np.median(parts, axis=1)
    noise = np.median(abs(parts - centers[:, None]), axis=(0, 1))
    local = np.percentile(np.ptp(centers, axis=0) - 2 * noise, 80, axis=1)
    checks = (
        ("rgb_drift", drift, drift_limit),
        ("rgb_jitter", jitter, jitter_limit),
        ("patch_drift", local, drift_limit + 2),
    )
    for metric, value, limit in checks:
        if np.any(value > limit):
            if diagnostics is not None:
                display, channel = np.unravel_index(
                    np.argmax(value / limit), value.shape
                )
                diagnostics.update(
                    metric=metric,
                    screen=("internal", "external")[display],
                    channel="RGB"[channel],
                    value=round(float(value[display, channel]), 3),
                    limit=round(float(limit[display, channel]), 3),
                )
            return False, drift, jitter
    return True, drift, jitter
