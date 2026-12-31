"""CoreGraphics screen IDs, ColorSync profiles and MacBook panel control."""

import ctypes as ct
import json
import subprocess
import tempfile
import time
from pathlib import Path

from icc import TOOL

ROOT = TOOL.parents[1]
STATE = ROOT / ".runs"
PROFILES = Path.home() / "Library/ColorSync/Profiles"


def screens():
    rows = json.loads(subprocess.check_output([TOOL], timeout=5))
    if (
        len(rows) != 2
        or any(d["mirrored"] for d in rows)
        or sum(x["builtin"] for x in rows) != 1
    ):
        raise RuntimeError("Use one built-in screen and one extended external screen.")
    return sorted(rows, key=lambda x: not x["builtin"])


def identities(rows):
    return [(x["uuid"], x["id"]) for x in rows]


def active(screen):
    target = screens()[1]
    if identities([target]) != identities([screen]):
        raise RuntimeError("Target changed")
    return Path(target["profile"])


class Panel:
    """Private API. Fail closed if the host cannot report real brightness."""

    def __init__(self, screen):
        self.id = ct.c_uint32(screen["id"])
        if not screen["builtin"]:
            raise ValueError("Only control the built-in panel")
        self.lib = ct.CDLL(
            "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices"
        )

    def _call(self, method, argument):
        code = getattr(self.lib, "DisplayServices" + method)(self.id, argument)
        if code:
            raise RuntimeError(f"{method} failed ({code})")

    def level(self):
        v = ct.c_float()
        self._call("GetBrightness", ct.byref(v))
        if not 0 <= v.value <= 1:
            raise RuntimeError("Unexpected brightness")
        return round(v.value, 4)

    def auto(self):
        v = ct.c_uint32()
        self._call("AmbientLightCompensationEnabled", ct.byref(v))
        return bool(v.value)

    def setauto(self, value):
        if self.auto() != value:
            self._call("EnableAmbientLightCompensation", ct.c_bool(value))
            time.sleep(0.65)
            if self.auto() != value:
                raise RuntimeError("Auto brightness did not switch")

    def setlevel(self, value):
        if not 0 <= value <= 1:
            raise ValueError(value)
        if abs(self.level() - value) > 0.00005:
            self._call("SetBrightness", ct.c_float(value))
            time.sleep(0.42)
        actual = self.level()
        if abs(actual - value) > 0.02:
            raise RuntimeError("Panel brightness did not settle")
        return actual


def snapshot():
    a, b = screens()
    if b.get("hdr", True):
        raise RuntimeError("Switch the external display to SDR before matching.")
    source = Path(b["profile"])
    if not source.is_file():
        raise RuntimeError("Original profile is missing")
    panel = Panel(a)
    return {
        "displays": [a, b],
        "brightness": [panel.level(), 1.0],
        "auto": panel.auto(),
        "profile": str(source),
    }


class Rig:
    def __init__(self, state):
        self.state = state
        self.a, self.b = state["displays"]
        self.panel = Panel(self.a)
        self.original = Path(state["profile"])
        self.reference = self.original
        self.level = list(state["brightness"])
        self.temp = []

    def guard(self):
        rows = screens()
        if identities(rows) != identities(self.state["displays"]) or rows[1].get(
            "hdr", True
        ):
            raise RuntimeError(
                "Display topology or mode changed. Reconnect and restore."
            )

    def apply(self, p):
        self.guard()
        if not p.is_file():
            raise FileNotFoundError(p)
        if active(self.b) != p:
            revert = p == self.original and not self.b.get("custom", True)
            subprocess.run(
                [TOOL, "assign", str(self.b["id"]), "--factory" if revert else str(p)],
                check=True,
                timeout=6,
            )
            for _ in range(9):
                time.sleep(0.12)
                if active(self.b) == p:
                    return
            raise RuntimeError("ColorSync did not apply the profile")

    def install(self, data):
        PROFILES.mkdir(parents=True, exist_ok=True)
        with tempfile.NamedTemporaryFile(
            prefix="TwinTone-", suffix=".icc", dir=PROFILES, delete=False
        ) as out:
            path = Path(out.name)
            self.temp.append(path)
            out.write(data)
        return path

    def discard(self, p):
        if p in self.temp and p != active(self.b):
            p.unlink(missing_ok=True)
            self.temp.remove(p)

    def setauto(self, value):
        self.guard()
        self.panel.setauto(value)

    def setlevel(self, i, value):
        if i != 0:
            raise ValueError("External brightness is fixed")
        self.guard()
        self.level[0] = self.panel.setlevel(value)

    def restore(self):
        errors = []
        for fn in [
            lambda: self.apply(self.original),
            lambda: self.setauto(self.state["auto"]),
            lambda: self.setlevel(0, self.state["brightness"][0]),
        ]:
            try:
                fn()
            except Exception as e:  # noqa: BLE001 - attempt every restoration step
                errors.append(str(e))
        if errors:
            raise RuntimeError("Restore incomplete: " + " / ".join(errors))

    def cleanup(self):
        self.guard()
        selected = active(self.b)
        for p in self.temp:
            if p != selected:
                p.unlink(missing_ok=True)
