"""Local calibration worker. The Cocoa host sends only requested BGRA frames."""

import json
import os
import select
import struct
import sys
import time
import traceback
from collections import deque
from pathlib import Path

import numpy as np

from brightness import (
    MAX_SPREAD,
    TOLERANCE,
    field_gap,
    frame_pose,
    next_level,
)
from cards import comparison, fields, names
from displays import STATE, Rig, active, snapshot
from engine import (
    color_profile,
    err,
    feedback,
    fit_color,
    fit_gray,
    gray_profile,
    neutral_loss,
    normalize,
    white_ref,
)
from icc import paper_white
from measure import WINDOW, detect
from sampling import BUDGET, evaluate, guide, inside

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


class FramePipe:
    """Keep packet boundaries if the camera stalls halfway through a frame."""

    def __init__(self):
        self.pending = False
        self.last_pixels = None
        self.buffer = bytearray()
        self.size = 12

    def receive(self, deadline):
        fd = sys.stdin.fileno()
        discard = self.pending
        while clock() < deadline:
            check()
            if not self.pending:
                print("F", flush=True)
                self.pending = True
            left = deadline - clock()
            if left <= 0 or not select.select([fd], [], [], min(0.1, left))[0]:
                continue
            data = os.read(fd, self.size - len(self.buffer))
            if not data:
                raise Cancel()
            self.buffer.extend(data)
            if len(self.buffer) < self.size:
                continue
            w, h, stride = struct.unpack_from("=III", self.buffer)
            if not 1 <= w * h <= 13000000 or not w * 4 <= stride <= 50000:
                raise ValueError("frame")
            if self.size == 12:
                self.size += h * stride
                continue
            packet = self.buffer
            self.buffer = bytearray()
            self.size = 12
            self.pending = False
            if discard:
                discard = False
                continue
            im = (
                np.frombuffer(packet, np.uint8, offset=12)
                .reshape(h, stride)[:, : w * 4]
                .reshape(h, w, 4)
            )
            # Continuity Camera sometimes sends the same buffer repeatedly.
            # Ignore byte-identical previews, including frozen frames with valid markers.
            sample = im[::16, ::16, :3].tobytes()
            if sample == self.last_pixels:
                continue
            self.last_pixels = sample
            return im
        return None


frame = FramePipe().receive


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


CAMERA_WAIT = 0.8


def wait_for_camera(label, index, stage, pr, reason, remaining):
    """Stay inside the current read call, keeping the active ICC."""
    started = clock()
    log("camera paused", label, index, reason)
    send(
        title="测量已暂停",
        phase="等待画面恢复",
        detail=label,
        hint="进度已保留，重新对准后自动继续",
        progress=pr,
        got=0,
        guide=guide(None, None),
        paused=True,
        stalled=reason == "stream",
    )
    last_update = started
    aligned_since = None
    while True:
        check()
        im = frame(clock() + CAMERA_WAIT)
        now = clock()
        flags = 0
        pose = None
        if im is not None:
            flags, _, _, corners = detect(im, True, geometry=True, expected=index)
            if flags == 3:
                pose = frame_pose(corners, im.shape)
        if inside(pose):
            if aligned_since is None:
                aligned_since = now
            # Let auto exposure settle after a notification or reconnect.
            if now - aligned_since >= 0.45:
                break
        else:
            aligned_since = None
        if now - last_update >= 0.12:
            send(guide=guide(pose, None), paused=True, stalled=im is None)
            last_update = now
        if im is not None:
            time.sleep(0.05)
    duration = clock() - started
    log("camera resumed", label, index, round(duration, 2))
    report.setdefault("camera_pauses", []).append(
        {"board": index, "name": label, "reason": reason, "seconds": round(duration, 3)}
    )
    send(
        title=label,
        phase=stage,
        detail="画面已恢复，继续当前色卡",
        hint="请将圆点保持在圈内",
        progress=pr,
        got=3,
        guide=guide(pose, remaining),
        paused=False,
    )


def read(label, index, pr, stage, detail, first=False, until=None, repeat=False):
    check()
    brightness = stage.startswith("01")
    align_only = first and brightness
    start = clock()
    # Exposure and signal noise count against the budget. Camera outages do not.
    deadline = None if first else (until if until is not None else start + BUDGET)
    ready = start + (0 if first or repeat else 1.2 if brightness else 0.8)
    status(
        label,
        stage,
        detail,
        pr,
        index,
        0,
        guide=guide(None, None if first else max(0.0, deadline - start)),
    )
    samples = deque(maxlen=WINDOW)
    best = None
    last_update = last_log = float("-inf")
    was_inside = False
    last_pair = start
    paused_seconds = 0.0
    while True:
        check()
        end = deadline if deadline is not None else start + 1800
        # Leave time to finalize the report before the displayed limit.
        expired = clock() >= end - 0.06
        if expired and best is not None:
            break
        if samples and not expired:
            time.sleep(min(0.05, max(0, end - 0.06 - clock())))
        request_at = clock()
        request_end = min(end - 0.04, request_at + CAMERA_WAIT)
        im = None if expired else frame(request_end)
        now = clock()
        interruption = None
        if im is None:
            if expired or request_end - request_at < CAMERA_WAIT - 0.001:
                if best is not None:
                    break
                interruption = "alignment"
            else:
                interruption = "stream"
        else:
            flags, v, _, corners = detect(im, True, geometry=True, expected=index)
            pose = frame_pose(corners, im.shape) if flags == 3 else None
            aligned = inside(pose)
            if flags == 3:
                last_pair = now
            elif now - last_pair > CAMERA_WAIT and deadline is not None:
                interruption = "markers"
        if interruption:
            # Keep completed cards. Never mix frames across the interruption.
            lost_at = (
                request_at
                if interruption == "stream"
                else last_pair
                if interruption == "markers"
                else now
            )
            left = None if deadline is None else max(0.0, deadline - lost_at)
            if left is not None and left < 0.45 and best is None:
                left = BUDGET
            wait_for_camera(label, index, stage, pr, interruption, left)
            resumed = clock()
            pause = resumed - lost_at
            paused_seconds += pause
            start += pause
            if deadline is not None:
                deadline = resumed + left
                if start > resumed or deadline - start > BUDGET + 0.001:
                    start = resumed
            ready = resumed
            last_pair = resumed
            samples.clear()
            last_log = last_update = float("-inf")
            continue
        if aligned and deadline is None:
            deadline = now + BUDGET
            ready = now if align_only else max(start + 0.8, now)
            start = now
        if now - last_update >= 0.1 or aligned != was_inside:
            send(
                guide=guide(
                    pose, None if deadline is None else max(0.0, deadline - now)
                )
            )
            last_update = now
            was_inside = aligned
        if aligned and align_only:
            # The original white is diagnostic only. Start measuring at once.
            return v[:, :24]
        if aligned and now >= ready and np.isfinite(v).all():
            if samples and now - samples[-1][0] > 0.5:
                samples.clear()
            samples.append((now, v, pose))
            if len(samples) >= 3 and (
                len(samples) == WINDOW or best is None or best.data["frames"] < WINDOW
            ):
                candidate = evaluate(samples, brightness, index, start)
                full = len(samples) == WINDOW
                if full and not candidate.reason:
                    best = candidate
                    break
                if (
                    best is None
                    or len(samples) > best.data["frames"]
                    or (
                        len(samples) == best.data["frames"]
                        and candidate.quality <= best.quality
                    )
                ):
                    best = candidate
        if now - last_log >= 1.0:
            last_log = now
            log(
                "seen",
                index,
                flags,
                len(samples),
                "inside" if aligned else "align",
                best.reason if best else "",
                best.data["diagnostic"] if best else "",
            )
            status(
                label
                if aligned
                else "让圆点进入圆圈"
                if flags == 3
                else "两张色卡都要入镜",
                stage,
                detail,
                pr,
                None,
                flags,
            )
    check()
    if best is None:
        raise TimeoutError("没有拍到可用的双屏色卡：" + label)
    fallback = bool(best.reason or best.data["frames"] < WINDOW)
    log(
        "accepted",
        label,
        index,
        best.data["frames"],
        "best" if fallback else "stable",
        round(clock() - start, 3),
    )
    report["tests"].append(
        dict(
            best.data,
            name=label,
            time=time.time(),
            fallback=fallback,
            reason=best.reason or ("short_window" if fallback else ""),
            elapsed=round(clock() - start, 3),
            paused_seconds=round(paused_seconds, 3),
        )
    )
    save()
    return best.rgb


def bars(rig):
    return [f"内屏背光   {rig.level[0]:.2%}", "外屏固定", rig.level[0]]


def sync(rig):
    # Every pass starts from the original monitor profile. Panel changes
    # always go down from 100%. Never try to drive an external backlight.
    rig.setauto(False)
    rig.apply(rig.original)
    cutoff = clock() + BUDGET
    rig.setlevel(0, 1.0)
    send(
        bars=bars(rig),
        mode="capture",
        field=0,
        progress=0.025,
        got=0,
        title="请把两张卡片同时放入画面",
        phase="01    同步亮度",
        detail="外屏固定    ·    仅匹配白场",
        hint=hint,
    )
    first_test = len(report.get("tests", []))
    history = []
    warning = None

    def observe(label, repeat=False):
        nonlocal cutoff
        check()
        send(bars=bars(rig))
        white, spread = field_gap(
            read(
                label,
                0,
                min(0.18, 0.035 + 0.035 * len(history)),
                "01    同步亮度",
                "保持白场不变，外屏固定",
                False,
                cutoff,
                repeat,
            )
        )
        if report.get("tests"):
            cutoff += report["tests"][-1].get("paused_seconds", 0.0)
        item = {"level": rig.level[0], "white": white, "spread": spread}
        log("brightness", item)
        return item

    for step in range(4):
        measured = observe("测量内屏满亮度" if not step else f"内屏微调 {step}")
        history.append(measured)
        if step and measured["white"] > history[-2]["white"] + 0.01:
            warning = "亮度变化异常，建议重测"
            break
        if measured["spread"] > MAX_SPREAD:
            break
        if measured["white"] <= 2 * TOLERANCE:
            # Require independent evidence at the same level before the final
            # reduction. Keep one control point per distinct backlight value.
            if cutoff - clock() < 1.0:
                break
            try:
                verify = observe("保持亮度不变，复核白场", True)
            except TimeoutError:
                # The first reading is valid. Don't restart the clock just to confirm it.
                break
            first_gap = measured["white"]
            measured.update(
                first_white=first_gap,
                confirm_white=verify["white"],
                white=(first_gap + verify["white"]) / 2,
                spread=max(measured["spread"], verify["spread"]),
            )
            if abs(first_gap - verify["white"]) > TOLERANCE / 2:
                warning = "白场不稳定，请重新取景"
                break
            if min(first_gap, verify["white"]) <= TOLERANCE:
                break
        if step == 3:
            break
        target = next_level(history)
        if target is None:
            break
        cutoff = clock() + BUDGET
        rig.setlevel(0, target)
    final = measured["white"]
    # Changing gray changes the phone's processing. Only check it after the
    # backlight is fixed; never feed this second scene back to the controller.
    gray, gray_spread = field_gap(
        read(
            "复核中灰",
            1,
            0.19,
            "01    同步亮度",
            "只作检查，不再改变亮度",
            False,
        )
    )
    if warning:
        state = warning
    elif measured["spread"] > MAX_SPREAD:
        state = "画面亮度不均，建议摆正手机重测"
    elif final < -TOLERANCE and rig.level[0] > 0.999:
        state = "内屏已到亮度上限"
    elif abs(final) > TOLERANCE:
        state = "白场仍有差异，请目视微调"
    elif abs(gray - final) > 0.03 or abs(gray) > 0.035 or gray_spread > MAX_SPREAD:
        state = "白场接近，中灰有差异"
    else:
        state = "白场已匹配"
    used_best = any(t.get("fallback") for t in report.get("tests", [])[first_test:])
    if used_best and not warning:
        state = "已采用较稳样本，可目视微调"
    record = {
        "fallback": used_best,
        "selected": rig.level[0],
        "samples": history,
        "gap": final,
        "spread": measured["spread"],
        "gray_check": gray,
        "gray_spread": gray_spread,
        "state": state,
        "method": "settled_white",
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
            guide=False,
            mode="white",
            detail=state,
            title="先调内屏亮度，再调外屏白色",
            hint="点数字直接输入，回车应用，Tab 换项",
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


PROFILE_NAMES = {
    "original": "原颜色",
    "paper": "仅纸白",
    "gray": "灰阶",
    "after": "自动校色",
}


def calibrate(rig, paper):
    first_test = len(report["tests"])
    suffix = folder.name[-6:]
    stage1 = "03    纸白与灰阶"
    stage2 = "03    彩色校正"
    validation = "03    独立验证"

    def activate(path):
        check()
        rig.apply(path)
        if active(rig.b) != path:
            raise RuntimeError("Unexpected display profile")

    def chart(i, label, pr, phase):
        return read(label, i, pr, phase, "同一色卡交换位置，抵消取景差异")

    def training(name, pr, phase):
        return [
            chart(
                i,
                name + (" · 正向" if i == 2 else " · 反向"),
                pr + 0.024 * (i - 2),
                phase,
            )
            for i in (2, 3)
        ]

    def normalized(charts, factors):
        return [normalize(z, factors, i) for i, z in enumerate(charts)]

    def gray_loss(charts):
        score = err(np.mean(normalized(charts, anchor), axis=0))
        return neutral_loss(score["light"], score["gray"])

    def white_signature(white):
        return np.median(
            np.log(np.maximum(white[0], 1) / np.maximum(white[1], 1)), axis=0
        )

    # All scores use the same reference. Never normalize a validation result
    # to its own white, or a changed white point would look perfect.
    activate(paper)
    w = read("记录你确认的纸白", 0, 0.23, stage1, "保留手调亮度和纸白", True)
    m = read("测量中灰", 1, 0.255, stage1, "估计画面不同位置的明暗差")
    anchor = white_ref(w, m)
    initial = training("测量八级灰阶", 0.28, stage1)
    curves = fit_gray(np.mean(normalized(initial, anchor), axis=0))
    gray = rig.install(gray_profile(paper, curves, "TwinTone Gray " + suffix))
    Path("gray.icc").write_bytes(gray.read_bytes())
    activate(gray)
    w1 = read("灰阶已应用，复测纸白", 0, 0.33, stage1, "比较相机读数和你确认的白色")
    m1 = read("重新测量中灰", 1, 0.355, stage1, "更新取景位置补偿")
    neutral = training("复核灰阶", 0.38, stage1)
    drift = float(np.max(abs(white_signature(w1) - white_signature(w))))
    gray_ok = drift <= 0.024 and gray_loss(neutral) < gray_loss(initial)
    base = gray if gray_ok else paper
    # If the gray correction was not helpful, measure colors on the confirmed
    # paper profile instead. The gray version remains available for comparison.
    activate(base)
    factors = white_ref(w1, m1) if gray_ok else anchor
    training_base = normalized(neutral if gray_ok else initial, factors)
    report["calibration"] = {
        "base": "gray" if gray_ok else "paper",
        "paper_ratio": np.exp(white_signature(w)).tolist(),
        "gray_ratio": np.exp(white_signature(w1)).tolist(),
        "gray_drift": drift,
        "neutral_loss": [gray_loss(initial), gray_loss(neutral)],
    }
    save()
    uniform = []
    for j, name in enumerate(names):
        v = read(
            f"单色测量    {j + 1} / {len(fields)}    {name}",
            j + 6,
            0.43 + j * 0.023,
            stage2,
            "以实测灰阶为基准" if gray_ok else "保留纸白，校正彩色",
        )
        v[1] *= factors
        uniform.append(np.median(v, axis=1))
    check()
    if active(rig.b) != base:
        raise RuntimeError("The profile changed during measurement")
    T = fit_color(np.mean(training_base, axis=0), np.stack(uniform, axis=1), fields)
    probe = rig.install(color_profile(base, T, "TwinTone Match " + suffix))
    activate(probe)
    measured = normalized(training("复测彩色调整方向", 0.62, stage2), factors)
    gain, losses = feedback(training_base, measured)
    # Gain zero is already available as the parent in the comparison.
    # If it wins, test only the weakest nonzero alternative against it.
    applied_gain = gain if gain else 0.125
    if applied_gain == 1.0 or not np.any(T):
        new = probe
    else:
        new = rig.install(
            color_profile(base, T * applied_gain, "TwinTone Color " + suffix)
        )
        activate(new)
        rig.discard(probe)
    Path("automatic.icc").write_bytes(new.read_bytes())
    report["calibration"].update(
        matrix=T.tolist(),
        feedback=losses,
        best_gain=gain,
        applied_gain=applied_gain if np.any(T) else 0.0,
    )
    save()

    endw = read("复核自动校色的白色", 0, 0.675, validation, "与最初确认的纸白比较")
    white_drift = float(np.max(abs(white_signature(endw) - white_signature(w))))
    profiles = {"paper": paper, "gray": gray, "after": new}
    labels = PROFILE_NAMES.copy()
    if paper != rig.original:
        profiles = {"original": rig.original, **profiles}
    else:
        labels["paper"] = "原颜色"

    # Forward and reverse layouts have opposite profile order. Nothing
    # observed here feeds the fitted curves, matrix or feedback gain.
    trials = {key: [] for key in profiles}
    keys = list(profiles)
    for j, key in enumerate(keys + keys[::-1]):
        i = 4 if j < len(keys) else 5
        activate(profiles[key])
        sample = chart(
            i,
            labels[key] + " · 独立色卡",
            0.70 + 0.265 * j / (2 * len(keys)),
            validation,
        )
        z = normalize(sample, anchor, i % 2)
        if active(rig.b) != profiles[key]:
            raise RuntimeError("Unexpected profile change")
        trials[key].append(z)
        report["tests"][-1].update(profile=key, metric=err(z))
        save()
    means = {k: np.mean(v, axis=0) for k, v in trials.items()}
    scores = {k: err(v) for k, v in means.items()}
    # Prefer the user-confirmed white if the measured scores tie.
    best = min(scores, key=lambda k: (scores[k]["loss"], k != "paper"))
    activate(profiles[best])
    comparison(means["paper"], means["gray"], means["after"])
    report.update(
        before=scores["paper"],
        gray=scores["gray"],
        after=scores["after"],
        scores=scores,
        best_profile=best,
        drift=white_drift,
        recommended=best == "after",
        best_effort=sum(bool(t.get("fallback")) for t in report["tests"][first_test:]),
    )
    save()
    return profiles


def review(rig, profiles):
    check()
    current = report["best_profile"]
    labels = PROFILE_NAMES.copy()
    if "original" not in profiles:
        labels["paper"] = "原颜色"
    count = report.get("best_effort", 0)
    recommendation = "实测推荐  " + labels[current]
    if count:
        recommendation += f"  ·  {count} 组有波动"
    if report["drift"] > 0.024:
        recommendation += "  ·  请复核白色"
    send(
        guide=False,
        mode="result",
        title="独立色卡误差 · 越低越好",
        hint="切换配置对比，保存当前选项",
        detail=recommendation,
        progress=1,
        got=3,
        same_paper="original" not in profiles,
        initial_choice=current,
        scores={k: float(v["loss"]) for k, v in report["scores"].items()},
    )
    time.sleep(1.1)
    send(stop=True)
    since = clock()
    while clock() - since < 1800:
        e = poll()
        cmd = e.get("cmd")
        if cmd in profiles:
            rig.apply(profiles[cmd])
            current = cmd
            send(preview=current, ack=e.get("seq", 0))
        elif cmd == "keep":
            # The save event carries the choice too, even if a fast click coalesced a preview.
            current = e.get("choice", current)
            selected = profiles[current]
            rig.apply(selected)
            check()
            Path("selected.icc").write_bytes(selected.read_bytes())
            report["choice"] = current
            save()
            return selected
    raise TimeoutError("Review timeout")


def worker():
    s = json.loads(Path("initial.json").read_text())
    if s.get("record"):
        raise RuntimeError("Recording disabled. Start a new session without --record.")
    rig = Rig(s)
    committed = False
    dirty = False
    try:
        rig.guard()
        if active(rig.b) != rig.original:
            raise RuntimeError("Initial profile changed")
        if "resume_level" not in s:
            ready = read(
                "等待你准备好，取景稳定后自动开始",
                0,
                0,
                "01    等待就绪",
                "让两张卡的中点落在圆圈内",
                True,
            )
        if folder.parent == STATE:
            # A user can spend time arranging targets before opening the camera.
            # Snapshot the original backlight at the point we actually take control.
            current = snapshot()
            rig.guard()
            if current["profile"] != s["profile"]:
                raise RuntimeError("Display profile changed before measurement")
            s.update(brightness=current["brightness"], auto=current["auto"])
            rig.level = list(s["brightness"])
            Path("initial.tmp").write_text(json.dumps(s))
            Path("initial.tmp").replace("initial.json")
            (STATE / "latest.tmp").write_text(folder.name)
            (STATE / "latest.tmp").replace(STATE / "latest")
        if "resume_level" not in s:
            gap, spread = field_gap(ready)
            report["preflight"] = {
                "level": rig.level[0],
                "white": gap,
                "spread": spread,
            }
            save()
        dirty = True
        paper = adjust(rig)
        profiles = calibrate(rig, paper)
        selected = review(rig, profiles)
        Path("result.json").write_text(
            json.dumps(
                {
                    "state": "Saved",
                    "profile": str(selected),
                    "choice": report["choice"],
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
    except TimeoutError as exc:
        log("timeout", exc)
        Path("result.json").write_text(json.dumps({"state": "Cancelled"}))
        send(
            guide=False,
            title="测量已停止",
            hint=str(exc),
            phase="测量已停止",
            got=0,
        )
        time.sleep(1.5)
    except Exception:  # noqa: BLE001 - log failures before exiting
        traceback.print_exc()
        send(
            title="校色中断，请查看终端日志",
            hint="可运行 ./twintone restore 恢复配置",
            phase="已停止",
            got=0,
        )
        time.sleep(2)
    send(stop=True)
    send(exit=True)
