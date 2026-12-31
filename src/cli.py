import argparse
import fcntl
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

from cards import generate
from displays import ROOT, STATE, Rig, screens, snapshot
from engine import prep
from icc import paper_white


def main():
    ap = argparse.ArgumentParser(
        description="TwinTone · iPhone-assisted relative display matching"
    )
    ap.add_argument("command", choices=["run", "check", "restore", "demo"])
    ap.add_argument(
        "--record", action="store_true", help="save window + camera recordings locally"
    )
    ap.add_argument(
        "--resume-level",
        type=float,
        metavar="PERCENT",
        help="Reuse a known MacBook brightness and begin at paper white",
    )
    ap.add_argument(
        "--paper",
        nargs=2,
        metavar=("WARM", "TINT"),
        type=int,
        help="Resume paper offsets, each in -100..100",
    )
    args = ap.parse_args()
    if args.paper and (args.command != "run" or max(map(abs, args.paper)) > 100):
        ap.error("Invalid offsets")
    if args.resume_level is not None and (
        args.command != "run" or not 15 <= args.resume_level <= 100
    ):
        ap.error("--resume-level requires run and a percentage in 15..100")
    os.umask(0o077)
    STATE.mkdir(exist_ok=True)
    with (STATE / "session.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        run_locked(args)


def run_locked(args):
    latest = STATE / "latest"
    if args.command == "restore":
        p = STATE / latest.read_text().strip()
        state = json.loads((p / "initial.json").read_text())
        now = screens()
        if [s["uuid"] for s in now] != [s["uuid"] for s in state["displays"]]:
            raise RuntimeError("Reconnect the same two screens.")
        # Preserve the original factory/custom flag even if a temporary ICC is still active.
        for original, connected in zip(state["displays"], now):
            original["id"] = connected["id"]
        Rig(state).restore()
        print("Restored the original ICC and brightness settings.")
        return
    scale = 75
    while True:
        if args.command == "demo":
            s = {"displays": screens(), "brightness": [0.8, 0.8], "demo": True}
        else:
            s = snapshot()
            paper_white(s["profile"], 0, 0, "TwinTone preflight")
            print("Two displays, native panel controls and matrix ICC verified.")
            if args.command == "check":
                return
            if args.resume_level is not None:
                s["resume_level"] = args.resume_level / 100
            if args.paper:
                s["warm"], s["tint"] = args.paper
            s["record"] = args.record
            s["demo"] = False
        folder = Path(tempfile.mkdtemp(prefix="session-", dir=STATE))
        s["scale"] = scale
        os.chdir(folder)
        Path("initial.json").write_text(json.dumps(s))
        for f in ["ui.log", "engine.log"]:
            Path(f).touch()
        prep()
        generate()
        print("Session:", folder, flush=True)
        if not s["demo"]:
            latest.write_text(folder.name)
        subprocess.run(
            [
                "open",
                "-W",
                "-n",
                str(ROOT / ".build/TwinTone.app"),
                "--args",
                str(folder),
            ],
            check=True,
        )
        if not s["demo"]:
            if not Path("result.json").exists():
                raise RuntimeError(
                    "No accepted result. Check engine.log and ui.log. Use ./twintone restore if needed."
                )
            state = json.loads(Path("result.json").read_text())["state"]
            print(state, flush=True)
            if state == "Restart":
                scale = int(Path("scale.txt").read_text())
                args.resume_level = args.paper = None
                continue
        return


if __name__ == "__main__":
    try:
        main()
    except BlockingIOError:
        sys.exit("Another TwinTone session is active.")
    except Exception as exc:  # noqa: BLE001 - command-line error boundary
        sys.exit(str(exc))
