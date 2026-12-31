from chart import D, centers, cv, markers, np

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


def detect(bgr, flip=False):
    gray = cv.cvtColor(
        bgr, cv.COLOR_BGRA2GRAY if bgr.shape[2] == 4 else cv.COLOR_BGR2GRAY
    )

    def find(a):
        cs, ids, _ = det.detectMarkers(a)
        best = {}
        if ids is not None:
            for k, c in zip(ids.ravel(), cs):
                if k < 8 and (
                    k not in best or cv.contourArea(c[0]) > cv.contourArea(best[k])
                ):
                    best[int(k)] = c[0]
        return best

    spots = find(gray)
    if not spots and flip:
        spots = find(gray[:, ::-1])
        bgr = bgr[:, ::-1]
    out = []
    flags = 0
    loc = []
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
    return flags, np.array(out), np.array(loc)
