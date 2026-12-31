import datetime
import hashlib
import struct
import subprocess
import tempfile
from pathlib import Path

import numpy as np

TOOL = Path(__file__).resolve().parents[1] / ".build/colors"


def tags(b):
    if len(b) < 132 or b[36:40] != b"acsp" or b[12:20] != b"mntrRGB ":
        raise ValueError("Expected an RGB display ICC")
    if struct.unpack_from(">I", b, 128)[0] > 1024:
        raise ValueError("Bad ICC tag count")
    t = {}
    for i in range(struct.unpack_from(">I", b, 128)[0]):
        k, o, n = struct.unpack_from(">4sII", b, 132 + i * 12)
        if o + n > len(b):
            raise ValueError("Truncated ICC tag")
        t[k] = b[o : o + n]
    return t


def profile(original, gain, name, curves=None, matrix=None):
    data = Path(original).read_bytes()
    t = tags(data)
    if any(sig.startswith((b"A2B", b"B2A", b"D2B", b"B2D")) for sig in t) or any(
        ch + tag not in t for tag in [b"XYZ", b"TRC"] for ch in (b"r", b"g", b"b")
    ):
        raise ValueError(
            "A matrix/TRC display ICC is required. LUT profiles are unsupported."
        )
    v = t.get(b"vcgt", b"")
    X = np.arange(256)
    lut = np.tile(X / 255, (3, 1))
    if len(v) > 18 and v[8:12] == bytes(4):
        c, n, w = struct.unpack_from(">HHH", v, 12)
        if c != 3 or w not in [1, 2] or not 2 <= n <= 8192:
            raise ValueError("Unsupported video LUT")
        lut = np.array(
            [
                np.interp(X, np.linspace(0, 255, n), r)
                for r in np.frombuffer(
                    v[18 : 18 + 3 * w * n], dtype=">u" + str(w)
                ).reshape(3, n)
            ]
        ) / (2 ** (8 * w) - 1)
    elif v:
        if struct.unpack_from(">9I", v, 12) != (65536, 0, 65536) * 3:
            raise ValueError("Unsupported parametric video LUT")
    y = np.array(
        [
            np.interp(X * g, X, line)
            + np.maximum(0, X * g - 255) * (line[-1] - line[-9]) / 8
            for g, line in zip(gain, lut)
        ]
    )
    if curves is not None:
        y = np.array([np.interp(c, X, line) for c, line in zip(curves, lut)])
    if not (
        y.max() <= 1
        and y.min() >= 0
        and np.diff(y, axis=1).min() >= 0
        and min(gain) >= 0.65
    ):
        raise ValueError("Unsafe correction curve")
    t[b"vcgt"] = (
        b"vcgt"
        + bytes(8)
        + struct.pack(">HHH", 3, 256, 2)
        + np.rint(y * 65535).astype(">u2").tobytes()
    )
    if matrix is not None:
        for i, k in enumerate([b"rXYZ", b"gXYZ", b"bXYZ"]):
            t[k] = t[k][:8] + struct.pack(
                ">iii", *np.rint(matrix[:, i] * 65536).astype(int)
            )
        t.pop(b"chrm", None)

    def text(s):
        a = s.encode("utf-16-be")
        return (
            b"mluc" + bytes(4) + struct.pack(">II4sII", 1, 12, b"enUS", len(a), 28) + a
        )

    if data[8] >= 4:
        t[b"desc"] = text(name)
    else:
        t[b"desc"] = (
            b"desc"
            + bytes(4)
            + struct.pack(">I", len(name) + 1)
            + name.encode()
            + bytes(1 + 8 + 70)
        )
    for key in [b"CxF ", b"lumi", b"meta", b"DDPS", b"dmdd", b"dmnd"]:
        t.pop(key, None)
    header = bytearray(data[:128])
    header[24:36] = struct.pack(
        ">6H", *datetime.datetime.now(datetime.timezone.utc).timetuple()[:6]
    )
    header[84:100] = bytes(16)
    out = header + struct.pack(">I", len(t)) + bytes(12 * len(t))
    ofs = {}
    for i, (k, val) in enumerate(t.items()):
        if val not in ofs:
            ofs[val] = len(out)
            out += val + bytes(-len(val) % 4)
        struct.pack_into(">4sII", out, 132 + 12 * i, k, ofs[val], len(val))
    struct.pack_into(">I", out, 0, len(out))

    def finalize(buf):
        chk = bytearray(buf)
        chk[44:48] = bytes(4)
        chk[64:68] = bytes(4)
        chk[84:100] = bytes(16)
        buf[84:100] = hashlib.md5(chk).digest()

    finalize(out)
    with tempfile.TemporaryDirectory() as td:
        src = Path(td) / "candidate.icc"
        src.write_bytes(out)
        subprocess.run([TOOL, "canonicalize", src], check=True)
        raw = bytearray(src.read_bytes())
        if tags(raw) != tags(out):
            raise ValueError("ColorSync changed the profile payload")
        finalize(raw)
        src.write_bytes(raw)
        subprocess.run([TOOL, "verify", src], check=True)
        return raw


def paper_white(original, warm, tint, name):
    # Scale the device response after its existing calibration. Only attenuate:
    # no clipping even when a channel already reaches its maximum code.
    if max(abs(warm), abs(tint)) > 100:
        raise ValueError("Slider out of range")
    delta = np.array([warm * 0.00075, -tint * 0.00090, -warm * 0.00075])
    y = np.exp(delta - delta.max())
    return profile(original, y, name)
