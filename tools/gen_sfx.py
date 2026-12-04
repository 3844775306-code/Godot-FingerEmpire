# tools/gen_sfx.py
# 程序化合成本项目的补充音效（中世纪 RTS 风格 UI / 采集 / 提示音）。
# 不依赖外部素材，随时可重跑覆盖 resources/audio/sound 下的同名文件：
#   python tools/gen_sfx.py
import math
import os
import wave

import numpy as np

SR = 44100
OUT_DIR = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
                       "resources", "audio", "sound")


def t_axis(dur):
    return np.arange(int(SR * dur)) / SR


def env_exp(dur, tau, attack=0.002):
    """指数衰减包络，attack 段做快速淡入，避免爆音。"""
    t = t_axis(dur)
    e = np.exp(-t / tau)
    n_att = max(1, int(SR * attack))
    e[:n_att] *= np.linspace(0.0, 1.0, n_att)
    return e


def noise(dur, rng):
    return rng.standard_normal(int(SR * dur))


def bandpass(sig, lo, hi, order=2):
    """FFT 频域矩形带通，够用且不需要 scipy。"""
    spec = np.fft.rfft(sig)
    freqs = np.fft.rfftfreq(len(sig), 1.0 / SR)
    mask = np.ones_like(freqs)
    mask[freqs < lo] = 0.0
    mask[freqs > hi] = 0.0
    # 边缘做一点平滑，减少「铁皮味」
    edge = (freqs >= lo) & (freqs < lo * 1.15)
    mask[edge] = np.linspace(0.0, 1.0, edge.sum())
    edge2 = (freqs > hi * 0.87) & (freqs <= hi)
    mask[edge2] = np.linspace(1.0, 0.0, edge2.sum())
    return np.fft.irfft(spec * mask, n=len(sig))


def highpass(sig, fc):
    spec = np.fft.rfft(sig)
    freqs = np.fft.rfftfreq(len(sig), 1.0 / SR)
    mask = 1.0 / (1.0 + np.exp(-(freqs - fc) / (fc * 0.25 + 1e-6)))
    return np.fft.irfft(spec * mask, n=len(sig))


def sine(freq, dur, phase=0.0):
    return np.sin(2 * math.pi * freq * t_axis(dur) + phase)


def partials(freqs, amps, dur, taus, phase=None):
    """多泛音叠加（钟、铃、号角的核心）。"""
    n = int(SR * dur)
    out = np.zeros(n)
    for i, (f, a) in enumerate(zip(freqs, amps)):
        tau = taus[i] if isinstance(taus, (list, tuple)) else taus
        tt = np.arange(n) / SR
        e = np.exp(-tt / tau)
        na = max(1, int(SR * 0.004))
        e[:na] *= np.linspace(0.0, 1.0, na)
        ph = 0.0 if phase is None else phase[i]
        out += a * np.sin(2 * math.pi * f * tt + ph) * e
    return out


def reverb(sig, dur=0.45, decay=0.16, mix=0.18, seed=7):
    """简单卷积混响，给提示音一点空间感。"""
    rng = np.random.default_rng(seed)
    n_ir = int(SR * dur)
    ir = rng.standard_normal(n_ir) * np.exp(-np.arange(n_ir) / (SR * decay))
    ir[0] += 1.0
    ir /= np.abs(ir).sum() * 0.08 + 1e-9
    wet = np.convolve(sig, ir)[: len(sig)]
    return sig * (1.0 - mix) + wet * mix


def fade_out(sig, ms=12):
    n = max(2, int(SR * ms / 1000))
    sig[-n:] *= np.linspace(1.0, 0.0, n)
    return sig


def norm(sig, peak=0.72):
    m = np.max(np.abs(sig))
    if m < 1e-9:
        return sig
    return sig * (peak / m)


def write(name, sig, peak=0.72):
    sig = fade_out(norm(sig, peak))
    # 加 2ms 静音头，避免某些设备的起始爆音
    sig = np.concatenate([np.zeros(int(SR * 0.002)), sig])
    pcm = np.clip(sig, -1.0, 1.0)
    data = (pcm * 32767).astype(np.int16)
    path = os.path.join(OUT_DIR, name)
    with wave.open(path, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(SR)
        w.writeframes(data.tobytes())
    print("wrote %-22s %5.0f ms" % (name, len(data) / SR * 1000))


def import_file(wav_name):
    """写 Godot 的 .import 配置；sample 缺失时编辑器会自动重新导入并刷新 hash。"""
    base = wav_name[:-4]
    # 生成一个格式合法、且每个文件互不相同的 uid（Godot 打开工程时会沿用/校正它）
    alphabet = "0123456789abcdefghijklmnopqrstuvwxyz"
    h = abs(hash("sfx:" + base))
    uid = "uid://b" + "".join(alphabet[(h >> (5 * i)) % 36] for i in range(12))
    txt = f'''[remap]

importer="wav"
type="AudioStreamWAV"
uid="{uid}"
path="res://.godot/imported/{wav_name}-genimport.sample"

[deps]

source_file="res://resources/audio/sound/{wav_name}"
dest_files=["res://.godot/imported/{wav_name}-genimport.sample"]

[params]

force/8_bit=false
force/mono=false
force/max_rate=false
force/max_rate_hz=44100
edit/trim=false
edit/normalize=false
edit/loop_mode=0
edit/loop_begin=0
edit/loop_end=-1
compress/mode=2
'''
    with open(os.path.join(OUT_DIR, wav_name + ".import"), "w", encoding="utf-8") as f:
        f.write(txt)


def main():
    os.makedirs(OUT_DIR, exist_ok=True)
    rng = np.random.default_rng(20261128)

    # ---------------- UI ----------------
    # 悬停：极轻的一声「嗒」，只有气声+高频芯，音量压得很低
    d = 0.05
    s = 0.35 * bandpass(noise(d, rng), 1800, 5200) * env_exp(d, 0.008) \
        + 0.25 * sine(2400, d) * env_exp(d, 0.006)
    write("ui_hover.wav", s, peak=0.30)

    # 点击：木石质感的短促敲击，皇家里拉一下的厚重感
    d = 0.13
    body = 0.55 * sine(186, d) * env_exp(d, 0.030) \
        + 0.30 * sine(372, d) * env_exp(d, 0.018) \
        + 0.18 * sine(560, d) * env_exp(d, 0.010)
    click = 0.40 * bandpass(noise(d, rng), 900, 4600) * env_exp(d, 0.006)
    s = body + click
    write("ui_click.wav", s, peak=0.55)

    # 拒绝 / 无效操作：两声闷响，比战事警报克制得多
    d = 0.24
    s = np.zeros(int(SR * d))
    for k, off in enumerate((0.0, 0.085)):
        tt = t_axis(0.10)
        hit = (0.55 * np.sin(2 * math.pi * (138 - 26 * tt) * tt)
               + 0.25 * bandpass(noise(0.10, rng), 300, 1600)) * np.exp(-tt / 0.028)
        i0 = int(SR * off)
        s[i0:i0 + len(hit)] += hit[: max(0, min(len(hit), len(s) - i0))]
    write("ui_deny.wav", s, peak=0.62)

    # 提示 / 通知：单音铃，短促柔和
    s = partials([1046, 2093, 3139], [0.55, 0.22, 0.10], 0.42, [0.13, 0.07, 0.045])
    write("ui_notify.wav", reverb(s, 0.3, 0.10, 0.15), peak=0.58)

    # ---------------- 研究 / 时代 ----------------
    # 研究完成：上行三音铃（C5-E5-G5），带一点流光
    d = 1.15
    s = np.zeros(int(SR * d))
    for i, (f, off) in enumerate(((784.0, 0.0), (988.0, 0.10), (1175.0, 0.20))):
        n = int(SR * 0.75)
        tt = np.arange(n) / SR
        v = partials([f, f * 2.0, f * 2.98], [0.5, 0.18, 0.08], 0.75,
                     [0.28, 0.14, 0.08])
        s[int(SR * off):int(SR * off) + n] += v[: max(0, min(n, len(s) - int(SR * off)))]
    s += 0.10 * highpass(noise(d, rng), 5000) * env_exp(d, 0.30, 0.15)
    write("research_done.wav", reverb(s, 0.5, 0.20, 0.28), peak=0.66)

    # 时代升级：中世纪号角式大三和弦，缓慢推起、末尾接一声钟
    d = 2.2
    n = int(SR * d)
    tt = np.arange(n) / SR
    vib = 1.0 + 0.004 * np.sin(2 * math.pi * 5.2 * tt)
    horn = np.zeros(n)
    for f, amp in ((261.6, 0.42), (392.0, 0.34), (523.2, 0.26), (784.0, 0.12)):
        for h in range(1, 6):
            horn += amp / (h * 1.6) * np.sin(2 * math.pi * f * h * tt * vib)
    # 号角包络：0.25s 推起，中段保持，1.4s 后回落
    env = np.ones(n)
    na = int(SR * 0.28)
    env[:na] = np.linspace(0.0, 1.0, na) ** 1.6
    nr = int(SR * 0.7)
    env[-nr:] = np.linspace(1.0, 0.0, nr) ** 1.4
    horn *= env
    horn = bandpass(horn, 110, 6500)
    bell = np.zeros(n)
    bi = int(SR * 1.5)
    bn = n - bi
    vt = np.arange(bn) / SR
    v = partials([1046.5, 1568.0, 2093.0], [0.35, 0.16, 0.08], bn / SR,
                 [0.45, 0.28, 0.18])
    if len(v) < bn:
        v = np.concatenate([v, np.zeros(bn - len(v))])
    bell[bi:] += v[:bn]
    s = 0.75 * horn + 0.55 * bell
    write("age_up.wav", reverb(s, 0.65, 0.28, 0.22), peak=0.70)

    # ---------------- 采集 ----------------
    # 砍树：木头的「咚 + 劈裂」
    d = 0.16
    s = 0.52 * sine(168, d) * env_exp(d, 0.028) \
        + 0.40 * bandpass(noise(d, rng), 500, 2600) * env_exp(d, 0.012) \
        + 0.20 * sine(336, d) * env_exp(d, 0.014)
    write("chop_wood.wav", s, peak=0.62)

    # 采矿 / 采金：铁镐磕石的脆响
    d = 0.17
    ring = partials([2380, 3560, 5210], [0.34, 0.20, 0.10], d, [0.055, 0.035, 0.02])
    s = 0.55 * bandpass(noise(d, rng), 2400, 9000) * env_exp(d, 0.008) + ring \
        + 0.18 * sine(120, d) * env_exp(d, 0.02)
    write("mine_stone.wav", s, peak=0.60)

    # 采食物（打猎/收割）：低沉的钝击 + 一点草叶摩擦
    d = 0.20
    s = 0.55 * sine(110, d) * env_exp(d, 0.045) \
        + 0.25 * bandpass(noise(d, rng), 300, 1400) * env_exp(d, 0.055, 0.02) \
        + 0.10 * highpass(noise(d, rng), 6000) * env_exp(d, 0.07, 0.02)
    write("gather_food.wav", s, peak=0.55)

    # 金币入账：两声金属轻响
    d = 0.24
    s = np.zeros(int(SR * d))
    for off, f in ((0.0, 2637.0), (0.075, 3520.0)):
        n2 = int(SR * 0.12)
        tt = np.arange(n2) / SR
        v = (0.4 * np.sin(2 * math.pi * f * tt)
             + 0.2 * np.sin(2 * math.pi * f * 2.01 * tt)) * np.exp(-tt / 0.035)
        i0 = int(SR * off)
        s[i0:i0 + n2] += v[: max(0, min(n2, len(s) - i0))]
    write("coin.wav", s, peak=0.52)

    # 单位选中：一声短促的中音号角，像「在！」
    d = 0.16
    s = partials([392.0, 588.0, 784.0], [0.45, 0.18, 0.08], d,
                 [0.045, 0.028, 0.018], phase=[0.0, 0.6, 1.2])
    s[: int(SR * 0.03)] += 0.12 * bandpass(noise(0.03, rng), 1200, 6000)
    write("unit_select.wav", fade_out(s, 8), peak=0.45)

    # ---- 兵种差异化应答：同一句「在！」，靠音色区分兵种 ----
    # 步兵沿用 unit_select.wav（中音号角），其余四种各有一个专属音色。

    # 弓箭手：弓弦轻拨 + 一口气声，短而脆
    d = 0.13
    s = partials([659.0, 988.0], [0.30, 0.10], d, [0.030, 0.020]) \
        + 0.22 * bandpass(noise(d, rng), 2200, 7000) * env_exp(d, 0.012)
    write("unit_select_archer.wav", fade_out(s, 8), peak=0.40)

    # 骑兵：低铜管双音 + 蹄铁落地，沉一点、宽一点
    d = 0.22
    s = partials([196.0, 294.0, 392.0], [0.38, 0.20, 0.10], d,
                 [0.055, 0.040, 0.025])
    th = t_axis(0.06)
    hoof = 0.30 * np.sin(2 * math.pi * 132.0 * th) * np.exp(-th / 0.014)
    s[: len(hoof)] += hoof
    write("unit_select_cavalry.wav", fade_out(s, 12), peak=0.42)

    # 农民/采集船：工具碰一下，轻快、带点金属屑
    d = 0.10
    s = 0.30 * sine(1046.0, d) * env_exp(d, 0.010) \
        + 0.28 * sine(233.0, d) * env_exp(d, 0.030) \
        + 0.18 * bandpass(noise(d, rng), 1500, 6000) * env_exp(d, 0.008)
    write("unit_select_worker.wav", fade_out(s, 8), peak=0.36)

    # 攻城器械：一记沉铁闷响 + 极短的金属余音
    d = 0.20
    s = partials([118.0, 236.0, 613.0, 918.0], [0.50, 0.22, 0.10, 0.05], d,
                 [0.048, 0.030, 0.018, 0.012])
    s += 0.16 * bandpass(noise(d, rng), 400, 3200) * env_exp(d, 0.010)
    write("unit_select_siege.wav", fade_out(s, 12), peak=0.44)

    # 建筑：一口温润的低钟，选建筑比选单位频繁，所以更短更钝
    d = 0.26
    s = partials([196.0, 294.0, 490.0], [0.40, 0.16, 0.07], d, [0.075, 0.045, 0.025])
    write("unit_select_building.wav", fade_out(s, 14), peak=0.38)

    # ---- 攻城器械开火前摇：棘轮+上弦+木结构受力，落在开炮前一拍 ----
    d = 0.62
    n = int(SR * d)
    tt = np.arange(n) / SR
    # 上弦吱嘎：低频带抖动（AM 18Hz）的锯齿感，频率缓慢上抬
    creep_f = 104 + 26 * (tt / d)
    creep = 0.34 * np.sin(2 * math.pi * np.cumsum(creep_f) / SR)
    creep *= 0.5 + 0.5 * np.sin(2 * math.pi * 17.0 * tt)
    creep *= np.clip(tt / 0.10, 0, 1) * np.clip((d - tt) / 0.12, 0, 1)
    # 棘轮咔哒：四声，越往后越密
    clicks = np.zeros(n)
    for off in (0.04, 0.16, 0.27, 0.36):
        n2 = int(SR * 0.035)
        c = bandpass(noise(0.035, rng), 1800, 7500) * np.exp(-np.arange(n2) / (SR * 0.006))
        i0 = int(SR * off)
        clicks[i0:i0 + n2] += 0.55 * c[: max(0, min(n2, n - i0))]
    # 木结构受力：低通噪声慢慢推起来
    creak = 0.22 * bandpass(noise(d, rng), 90, 700) * np.clip((tt - 0.10) / 0.35, 0, 1)
    s = creep + clicks + creak
    write("siege_windup.wav", fade_out(s, 25), peak=0.50)

    # ---- 面板开合：一记短促的气流声，开场上扬、关合下行 ----
    # 打开：噪声带通从低往上扫，尾部留一个轻木扣
    d = 0.30
    n = int(SR * d)
    tt = np.arange(n) / SR
    src = noise(d, rng)
    seg = 0.02
    out = np.zeros(n)
    steps = int(d / seg)
    for i in range(steps):
        i0 = int(SR * i * seg)
        i1 = min(n, int(SR * (i + 1) * seg))
        k = i / max(1, steps - 1)
        lo = 320 + 1500 * k
        hi = lo + 900
        out[i0:i1] = bandpass(src[i0:i1], lo, hi)[: i1 - i0]
    out *= np.clip(tt / 0.06, 0, 1) * np.clip((d - tt) / 0.10, 0, 1)
    tap = 0.20 * sine(880, d) * env_exp(d, 0.008)
    s = 0.55 * out + tap
    write("panel_open.wav", fade_out(s, 12), peak=0.42)

    d = 0.26
    n = int(SR * d)
    tt = np.arange(n) / SR
    src = noise(d, rng)
    out = np.zeros(n)
    steps = int(d / 0.02)
    for i in range(steps):
        i0 = int(SR * i * 0.02)
        i1 = min(n, int(SR * (i + 1) * 0.02))
        k = i / max(1, steps - 1)
        lo = 1800 - 1400 * k
        hi = lo + 900
        out[i0:i1] = bandpass(src[i0:i1], lo, hi)[: i1 - i0]
    out *= np.clip(tt / 0.03, 0, 1) * np.clip((d - tt) / 0.08, 0, 1)
    s = 0.5 * out + 0.16 * sine(420, d) * env_exp(d, 0.010)
    write("panel_close.wav", fade_out(s, 12), peak=0.40)

    for name in ("ui_hover.wav", "ui_click.wav", "ui_deny.wav", "ui_notify.wav",
                 "research_done.wav", "age_up.wav", "chop_wood.wav",
                 "mine_stone.wav", "gather_food.wav", "coin.wav", "unit_select.wav",
                 "unit_select_archer.wav", "unit_select_cavalry.wav",
                 "unit_select_worker.wav", "unit_select_siege.wav",
                 "unit_select_building.wav", "siege_windup.wav",
                 "panel_open.wav", "panel_close.wav"):
        import_file(name)


if __name__ == "__main__":
    main()
