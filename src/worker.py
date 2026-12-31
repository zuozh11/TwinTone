"""Local calibration worker. The Cocoa host sends only requested BGRA frames."""

import json
import os
import select
import struct
import sys
import time
import traceback
from pathlib import Path

import numpy as np

from cards import comparison, fields, names
from displays import Rig, active
from engine import candidate, err, fit, normalize, order, white_ref
from icc import paper_white
from measure import detect

clock = time.monotonic
action = Path("action")
report = {"tests": []}
folder = Path.cwd()
hint = "横拿 iPhone，两张色卡的四角全部入镜"


class Cancel(Exception):
    pass


def log(*a):
    print(time.strftime("%H:%M:%S"), *a, file=sys.stderr, flush=True)


def send(**d):
    print(json.dumps(d, ensure_ascii=False), flush=True)


def check():
    if action.exists() or os.getppid() == 1:
        raise Cancel()


def frame():
    check()
    print("F", flush=True)
    end = clock() + 75
    fd = sys.stdin.fileno()

    def read(n):
        parts = []
        while n:
            check()
            if clock() > end:
                raise RuntimeError("camera timeout")
            if not select.select([fd], [], [], 0.2)[0]:
                continue
            buf = os.read(fd, n)
            if not buf:
                raise Cancel()
            parts.append(buf)
            n -= len(buf)
        return b"".join(parts)

    w, h, stride = struct.unpack("=III", read(12))
    if not 1 <= w * h <= 13000000 or not w * 4 <= stride <= 50000:
        raise ValueError("frame")
    return (
        np.frombuffer(read(h * stride), np.uint8)
        .reshape(h, stride)[:, : w * 4]
        .reshape(h, w, 4)
    )


def save():
    (folder / "report.json").write_text(
        json.dumps(report, ensure_ascii=False, indent=1)
    )


def status(text, phase, detail, pr, index=None, inview=3, **kw):
    if index is not None:
        kw["field"] = index
    send(
        title=text,
        phase=phase,
        detail=detail,
        progress=pr,
        got=inview,
        hint="请保持手机平稳    ·    正在自动采样" if pr > 0 else hint,
        **kw,
    )


def read(label, index, pr, stage, detail, first=False):
    check()
    status(label, stage, detail, pr, index, 0 if first else 3)
    if not first:
        time.sleep(0.56)
    t = clock()
    seq = []
    locs = []
    last = 0
    lost = 0
    clips = []
    while clock() - t < (1800 if first else 75):
        im = frame()
        flags, v, loc = detect(im, True)
        if clock() - last > 1.5:
            last = clock()
            log("seen", index, flags, len(seq))
            status(
                label
                if flags == 3
                else [
                    "请将两张色卡同时放入取景框",
                    "请完整拍到外屏四角",
                    "请完整拍到内屏四角",
                ][flags],
                stage,
                detail,
                pr,
                None,
                flags,
            )
        if flags != 3:
            lost += 1
            if lost > 4:
                seq = []
                locs = []
                clips = []
            continue
        lost = 0
        if index in (0, 1) and stage.startswith("01"):
            center = loc.mean(0) / np.array([im.shape[1], im.shape[0]])
            if abs(center[0] - 0.5) > 0.12 or abs(center[1] - 0.5) > 0.26:
                if not seq and clock() - last < 0.05:
                    status(
                        "请将两张卡的中点对准画面中心",
                        stage,
                        detail,
                        pr,
                        None,
                        flags,
                    )
                seq.clear()
                locs.clear()
                clips.clear()
                time.sleep(0.05)
                continue
        if locs and np.max(abs(loc - locs[-1])) > 80:
            seq = []
            locs = []
            clips = []
        if index == 0 and np.min(np.median(v[:, :24], axis=(1, 2))) < 155:
            continue
        if 2 <= index <= 5:
            z = v[:, :24].mean(-1)
            if index % 2:
                z = z[:, ::-1]
            z = z[:, np.argsort(order)]
            if np.min(z[:, 7] - z[:, 0]) < 64:
                continue
        seq.append(v[:, :24])
        locs.append(loc)
        clips.append(v[:, 24:])
        N = 15 if index in (0, 1) else 10
        if len(seq) >= N:
            recent = np.array(seq[-N:])
            rgb = np.median(recent, axis=0)
            if np.std((recent[:, 1] - recent[:, 0]).mean(1), axis=0).max() > 3.2:
                continue
            if np.max(np.ptp(locs[-N:], axis=0)) > 75:
                continue
            clip = np.mean(clips[-N:])
            if clip > (0.035 if index in (0, 1) else 0.07):
                continue
            log("accepted", label, index, round(clip, 3))
            report["tests"].append(
                {
                    "name": label,
                    "board": index,
                    "rgb": rgb.round(2).tolist(),
                    "clip": float(clip),
                    "time": time.time(),
                }
            )
            save()
            return rgb
        time.sleep(0.026)
    raise TimeoutError(label)


def field_gap(field):
    """Positive means the reference (MacBook) appears brighter."""
    gray = field @ np.array([0.2126, 0.7152, 0.0722])
    q = np.log(np.maximum(gray[0], 10) / np.maximum(gray[1], 10)).reshape(4, 6)
    # Patches are mirrored. Prefer the middle while retaining spatial diagnostics.
    center = np.median(q[1:3, 1:5])
    return float(0.65 * center + 0.35 * np.median(q)), float(
        np.percentile(q, 85) - np.percentile(q, 15)
    )


def bars(rig):
    return [f"内屏背光   {rig.level[0]:.1%}", "外屏固定"]


def sync(rig):
    # Every pass starts from the original monitor profile. Panel changes
    # always go down from 100%. Never try to drive an external backlight.
    rig.setauto(False)
    rig.apply(rig.original)
    rig.setlevel(0, 1.0)
    send(
        bars=bars(rig),
        mode="capture",
        field=0,
        progress=0.025,
        got=0,
        title="请把两张卡片同时放入画面",
        phase="01    同步亮度",
        detail="外屏固定    ·    内屏从 100% 开始",
        hint=hint,
    )
    history = []

    def observe(label):
        check()
        send(bars=bars(rig))
        stage = "01    同步亮度"
        pr = min(0.19, 0.035 + 0.015 * len(history))
        white, sw = field_gap(
            read(
                label + "    ·    白场",
                0,
                pr,
                stage,
                "外屏固定    /    最多四组",
                not history,
            )
        )
        gray, sg = field_gap(
            read(label + "    ·    中灰", 1, pr + 0.006, stage, "取中心与全场中位数")
        )
        item = {
            "level": rig.level[0],
            "white": white,
            "gray": gray,
            "spread": max(sw, sg),
            "gap": 0.45 * white + 0.55 * gray,
        }
        history.append(item)
        log("brightness", item)
        return item

    # Each adjustment doubles as a check. Never collect a second final block.
    measured = observe("起始测量")
    slope = 1.25
    while len(history) < 4:
        check()
        x = rig.level[0]
        gap = measured["gap"]
        uncertainty = 0.18 * measured["spread"]
        if abs(gap) < max(0.018, uncertainty * 1.5) or gap < 0 or x <= 0.16:
            if len(history) == 1 or measured["spread"] > 0.065:
                verify = observe("确认亮度")
                measured = dict(
                    verify,
                    gap=0.5 * (gap + verify["gap"]),
                    spread=max(
                        measured["spread"],
                        verify["spread"],
                        abs(gap - verify["gap"]) * 3,
                    ),
                )
            break
        target = max(0.15, x - min(0.16, 0.87 * gap / slope))
        if x - target < 0.004:
            break
        rig.setlevel(0, target)
        measured = observe(f"内屏微调 {len(history)}")
        if x - rig.level[0] > 0.002:
            slope = float(
                np.clip((gap - measured["gap"]) / (x - rig.level[0]), 0.55, 3.4)
            )
        if measured["gap"] > gap + 0.01:
            if len(history) < 4:
                measured = observe("确认亮度")
            break
    final = measured["gap"]
    noise = 0.18 * measured["spread"]
    state = (
        "内屏已到亮度上限"
        if final < -0.018 and rig.level[0] > 0.999
        else (
            "已同步" if abs(final) < 0.022 and noise < 0.018 else "仍有差异，可重新测量"
        )
    )
    record = {
        "selected": rig.level[0],
        "samples": history,
        "gap": final,
        "spread": noise,
        "state": state,
    }
    report.setdefault("brightness_runs", []).append(record)
    report["brightness"] = record
    save()
    return state


def poll():
    check()
    p = Path("control.json")
    if p.exists():
        v = json.loads(p.read_text())
        if v["seq"] != poll.last:
            poll.last = v["seq"]
            return v
    time.sleep(0.06)
    return {}


poll.last = 0


def adjust(rig):
    values = (rig.state.get("warm", 0), rig.state.get("tint", 0))
    preview = rig.original
    resume = rig.state.get("resume_level")

    def render(target, previous):
        p = (
            rig.original
            if target == (0, 0)
            else rig.install(
                paper_white(rig.original, *target, "TwinTone Paper " + folder.name[-6:])
            )
        )
        rig.apply(p)
        if previous != rig.original and previous != p:
            rig.discard(previous)
        return p

    while True:
        check()
        if resume is not None:
            rig.setauto(False)
            rig.setlevel(0, resume)
            report["brightness"] = {"selected": rig.level[0], "state": "resumed"}
            save()
            state = "已沿用上次亮度，外屏固定"
            resume = None
        else:
            state = sync(rig)
        preview = render(values, preview)
        measured = requested = rig.level[0]
        send(
            baseline=measured,
            mode="white",
            detail=state,
            title="微调外屏，直到两边的纸白一致",
            hint="可返回重测亮度，纸白数值会保留",
            bars=bars(rig),
            progress=0.21,
            got=3,
        )
        since = clock()
        while clock() - since < 1800:
            e = poll()
            if not e:
                continue
            cmd = e.get("cmd")
            if cmd not in ("white", "confirm", "remeasure"):
                continue
            target = (int(e["warm"]), int(e["tint"]))
            if cmd == "remeasure":
                values = target
                send(
                    mode="capture",
                    title="恢复基线，准备重测",
                    hint=hint,
                    field=0,
                    got=0,
                )
                break
            level = float(e.get("level", requested))
            if level != requested:
                if not 0.0 < level <= 1.0:
                    raise ValueError("Invalid brightness")
                rig.setlevel(0, level)
                requested = level
                send(bars=bars(rig))
            if target != values:
                send(detail="正在应用纸白调整…")
                preview = render(target, preview)
                values = target
            send(detail="已应用，左右比较白色", ack=e.get("seq", 0))
            if cmd == "confirm":
                report["brightness"] = dict(
                    report["brightness"], automated=measured, selected=rig.level[0]
                )
                report["paper"] = values
                save()
                send(
                    mode="capture",
                    title="请重新将两张色卡放入画面",
                    hint=hint,
                    field=0,
                    got=0,
                )
                return preview
        else:
            raise TimeoutError("Paper white timeout")


def accept(a, a2, b, b2):
    orig = err((a + a2) / 2)
    test = err((b + b2) / 2)
    passed = (
        test["loss"] < orig["loss"] * 0.96
        and test["color"] < orig["color"]
        and test["skin"] < orig["skin"] + 0.85
        and test["gray"] < orig["gray"] + 0.4
        and all(err(z)["loss"] <= err(y)["loss"] * 1.025 for y, z in [(a, b), (a2, b2)])
    )
    return orig, test, passed


def calibrate(rig, paper):
    read("确认双屏都已入镜", 0, 0, "03    单色测量", "对准两张卡片，自动开始", True)
    w = read("锁定刚刚确认的纸白", 0, 0.24, "03    单色测量", "保持白色基准")
    m = read("估计镜头与位置带来的明暗差", 1, 0.27, "03    单色测量", "左右对称采样")
    fac = white_ref(w, m)
    uniform = []
    for j, name in enumerate(names):
        v = read(
            f"单色测量    {j + 1} / {len(fields)}    {name}",
            j + 6,
            0.30 + j * 0.033,
            "03    单色测量",
            "提取中心区域，剔除极端读数",
        )
        v[1] *= fac
        uniform.append(np.median(v, axis=1))

    def pair(i, title, pr, stage, description):
        return normalize(read(title, i, pr, stage, description), fac, i % 2)

    train1 = pair(2, "拟合灰阶和彩色响应", 0.57, "03    构建配置", "训练色卡")
    train2 = pair(
        3, "交换色块位置，重复测量", 0.61, "03    构建配置", "抵消部分取景差异"
    )
    c, T = fit((train1 + train2) * 0.5, np.stack(uniform, axis=1), fields)
    check()
    rig.guard()
    if active(rig.b) != paper:
        raise RuntimeError("The profile changed during measurement")
    new = rig.install(candidate(paper, c, T, "TwinTone Match " + folder.name[-6:]))

    def trial(p, i, pr):
        check()
        name = "纸白配置" if p == paper else "新配置"
        status("切换至" + name, "03    交叉验证", "这组颜色没有参与拟合", pr)
        rig.apply(p)
        z = pair(
            i, name + "    ·    独立色卡验证", pr, "03    交叉验证", "保持手机稳定"
        )
        if active(rig.b) != p:
            raise RuntimeError("Unexpected profile change")
        report["tests"][-1]["metric"] = err(z)
        save()
        return z

    a = trial(paper, 4, 0.66)
    b = trial(new, 4, 0.71)
    b2 = trial(new, 5, 0.76)
    a2 = trial(paper, 5, 0.81)
    orig, test, passed = accept(a, a2, b, b2)
    check()
    rig.apply(new if passed else paper)
    endw = read(
        "复核白色是否稳定", 0, 0.86, "03    白场复核", "检查开始和结束时的白色差异"
    )

    def wr(x):
        ratio = np.median(np.log(np.maximum(x[1], 1) / np.maximum(x[0], 1)), axis=0)
        return ratio - ratio.mean()

    drift = float(np.max(abs(wr(endw) - wr(w))))
    if drift > 0.024:
        passed = False
    check()
    rig.apply(new if passed else paper)
    final = pair(4, "确认最终配置", 0.92, "03    最终复测", "确认独立色卡表现")
    if passed and err(final)["loss"] >= err(a)["loss"] * 1.05:
        passed = False
    selected = new if passed else paper
    rig.apply(selected)
    comparison((a + a2) / 2, (b + b2) / 2)
    report.update(
        before=orig, after=test, drift=drift, accepted=passed, final_check=err(final)
    )
    save()
    return selected, new


def review(rig, paper, selected, proposed):
    check()
    # Freeze brightness during ICC comparisons so A/B changes only the profile.
    status_text = "新配置通过验证" if selected != paper else "候选未通过，最终保留纸白"
    summary = "独立色卡误差    {:.2f}  /  {:.2f}".format(
        report["before"]["loss"],
        report["after"]["loss"],
    )
    send(
        mode="result",
        title=status_text,
        hint=summary,
        detail="最终配置 · 自动校正" if selected != paper else "最终配置 · 纸白",
        progress=1,
        got=3,
        accepted=selected != paper,
        same_paper=rig.original == paper,
    )
    time.sleep(1.1)
    send(stop=True)
    since = clock()
    while clock() - since < 1800:
        e = poll()
        cmd = e.get("cmd")
        if cmd in ("original", "paper", "after"):
            p = {"original": rig.original, "paper": paper, "after": proposed}[cmd]
            rig.apply(p)
            send(
                detail={
                    "original": "开始前的 ICC",
                    "paper": "仅纸白",
                    "after": "候选 · 未通过，仅供预览"
                    if selected == paper
                    else "最终配置 · 自动校正",
                }[cmd]
            )
        if cmd == "keep":
            rig.apply(selected)
            check()
            Path("selected.icc").write_bytes(selected.read_bytes())
            return selected
    raise TimeoutError("Review timeout")


def worker():
    s = json.loads(Path("initial.json").read_text())
    rig = Rig(s)
    committed = False
    dirty = False
    try:
        rig.guard()
        if active(rig.b) != rig.original:
            raise RuntimeError("Initial profile changed")
        if s["record"]:
            read(
                "等待你准备好，取景稳定后自动开始",
                0,
                0,
                "01    等待就绪",
                "仅预览，尚未开始录制",
                True,
            )
            send(
                record=True, title="正在验证两路录像", detail="已对准，开始录制", got=3
            )
            for _ in range(65):
                check()
                text = Path("ui.log").read_text()
                if "recorder error" in text:
                    raise RuntimeError("Camera video writer failed")
                if all(
                    p.exists() and p.stat().st_size > 32000
                    for p in (Path("window.mov"), Path("iphone.mov"))
                ):
                    break
                time.sleep(0.1)
            else:
                raise RuntimeError("Dual recording did not start")
        dirty = True
        paper = adjust(rig)
        chosen, proposed = calibrate(rig, paper)
        selected = review(rig, paper, chosen, proposed)
        Path("result.json").write_text(
            json.dumps(
                {
                    "state": "Saved",
                    "profile": str(selected),
                    "brightness": rig.level,
                    "auto": False,
                }
            )
        )
        committed = True
    finally:
        if dirty and not committed:
            rig.restore()
        rig.cleanup()


if __name__ == "__main__":
    try:
        worker()
    except Cancel:
        restart = action.exists() and action.read_text().strip() == "restart"
        Path("result.json").write_text(
            json.dumps({"state": "Restart" if restart else "Cancelled"})
        )
    except Exception:  # noqa: BLE001 - log failures and finish both recordings
        traceback.print_exc()
        send(
            title="校色中断，请查看终端日志",
            hint="可运行 ./twintone restore 恢复配置",
            phase="已停止",
            got=0,
        )
        time.sleep(2)
    send(stop=True)
    if "record started" in Path("ui.log").read_text():
        for _ in range(55):
            text = Path("ui.log").read_text()
            if "record finished" in text and "window finished" in text:
                break
            time.sleep(0.1)
    send(exit=True)
