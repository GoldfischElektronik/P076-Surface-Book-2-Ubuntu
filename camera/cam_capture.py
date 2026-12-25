#!/usr/bin/env python3
"""Capture a colour PNG from the Surface Book 2 front (OV5693) or rear (OV8865) camera.

Reads raw sensor data and develops it in software, so the ipu3_imgu module is
not needed. Needs v4l-utils (media-ctl, v4l2-ctl). No root.
Output is half the sensor resolution (each 2x2 Bayer cell becomes one pixel).
"""
import argparse, os, re, struct, subprocess, sys, tempfile, zlib

CAMS = {
    "front": dict(sensor="ov5693", w=2592, h=1944, exposure=2000, gain=(8, 127)),
    "rear": dict(sensor="ov8865", w=3264, h=2448, exposure=2400, gain=(128, 2048)),
}
BLACK, WHITE = 64, 1023
TARGET = 300  # wanted mean green level above black


def run(*cmd):
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode:
        sys.exit(f"{' '.join(cmd)}\n{r.stdout}{r.stderr}")
    return r.stdout


def find_pipeline(media, prefix):
    ents = {}
    for block in re.split(r"\n(?=- entity)", run("media-ctl", "-d", media, "-p")):
        m = re.match(r"- entity \d+: (.+?) \(", block)
        if m:
            node = re.search(r"device node name (\S+)", block)
            ents[m[1]] = (node and node[1], block)
    sensor = next((n for n in ents if n.startswith(prefix)), None)
    if not sensor:
        sys.exit(f"{prefix} not found in {media}")
    csi = re.search(r'-> "(.+?)":0', ents[sensor][1])[1]
    video = re.search(r'-> "(.+?)":0', ents[csi][1])[1]
    lens = next((v[0] for n, v in ents.items() if n.startswith("dw9719")), None)
    return sensor, ents[sensor][0], csi, ents[video][0], lens


def unpack_row(frame, y, stride, w):
    """IPU3 packing: 25 little-endian 10-bit pixels per 32 bytes."""
    row = []
    for i in range(y * stride, (y + 1) * stride, 32):
        v = int.from_bytes(frame[i:i + 32], "little")
        row += [(v >> s) & 1023 for s in range(0, 250, 10)]
    return row[:w]


def grab(video, frames_to_skip=4):
    with tempfile.TemporaryDirectory() as d:
        raw = os.path.join(d, "f.raw")
        run("timeout", "15", "v4l2-ctl", "-d", video, "--stream-mmap=4",
            f"--stream-skip={frames_to_skip}", "--stream-count=1", f"--stream-to={raw}")
        with open(raw, "rb") as f:
            return f.read()


def develop(frame, w, h, stride):
    """BGGR Bayer -> 8-bit RGB, rotated 180 degrees (sensors are mounted upside down)."""
    planes = []
    sums = [0, 0, 0]
    for y in range(0, h, 2):
        a, b = unpack_row(frame, y, stride, w), unpack_row(frame, y + 1, stride, w)
        r, bl = b[1::2], a[0::2]
        g = [(p + q) // 2 for p, q in zip(a[1::2], b[0::2])]
        planes.append((r, g, bl))
        for i, c in enumerate((r, g, bl)):
            sums[i] += sum(c)
    n = (w // 2) * (h // 2)
    mean = [max(s / n - BLACK, 1) for s in sums]
    luts = []
    for m in mean:  # grey-world white balance + gamma
        k = min(mean[1] / m, 4) / (WHITE - BLACK)
        luts.append(bytes(int(255 * min(1, max(0, (v - BLACK) * k)) ** (1 / 2.2)) for v in range(1024)))
    rows = []
    for r, g, bl in reversed(planes):
        out = bytearray(3 * len(r))
        for i, (c, lut) in enumerate(zip((r, g, bl), luts)):
            out[i::3] = bytes(lut[v] for v in reversed(c))
        rows.append(b"\0" + bytes(out))
    print("mean above black R/G/B:", [round(m) for m in mean])
    return b"".join(rows)


def main():
    a = argparse.ArgumentParser(description=__doc__)
    a.add_argument("camera", choices=CAMS)
    a.add_argument("output", nargs="?")
    a.add_argument("--gain", type=int, help="fixed gain instead of automatic")
    a.add_argument("--focus", type=int, default=0, help="rear lens position, 0-1023")
    a.add_argument("--media", default="/dev/media0")
    o = a.parse_args()
    c = CAMS[o.camera]
    w, h, (lo, hi) = c["w"], c["h"], c["gain"]

    sensor, subdev, csi, video, lens = find_pipeline(o.media, c["sensor"])
    run("media-ctl", "-d", o.media, "-l", f'"{sensor}":0 -> "{csi}":0 [1]')
    for pad in (f'"{sensor}":0', f'"{csi}":0', f'"{csi}":1'):
        run("media-ctl", "-d", o.media, "-V", f"{pad} [fmt:SBGGR10_1X10/{w}x{h}]")
    run("v4l2-ctl", "-d", video, f"--set-fmt-video=width={w},height={h},pixelformat=ip3b")
    info = run("v4l2-ctl", "-d", video, "--get-fmt-video")
    stride = int(re.search(r"Bytes per Line\s*:\s*(\d+)", info)[1])
    if o.camera == "rear" and lens:
        run("v4l2-ctl", "-d", lens, "-c", f"focus_absolute={o.focus}")

    exposure, gain = c["exposure"], o.gain or lo
    for _ in range(5):
        run("v4l2-ctl", "-d", subdev, "-c", f"exposure={exposure},analogue_gain={gain}")
        frame = grab(video)
        if len(frame) < stride * h:
            sys.exit(f"Short frame: {len(frame)} bytes, expected {stride * h}")
        s = [v for y in range(0, h, 64) for v in unpack_row(frame, y, stride, w)[1::2]]
        level = max(sum(s) / len(s) - BLACK, 1)
        print(f"exposure {exposure}, gain {gain}: level {level:.0f}")
        ratio = TARGET / level
        if o.gain or 0.7 < ratio < 1.4:
            break
        total = exposure * gain * ratio
        new_gain = min(hi, max(lo, int(total / c["exposure"])))
        new_exposure = min(c["exposure"], max(4, int(total / new_gain)))
        if (new_gain, new_exposure) == (gain, exposure):
            break
        gain, exposure = new_gain, new_exposure

    raw = develop(frame, w, h, stride)
    out = o.output or f"{o.camera}.png"
    chunk = lambda t, d: struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d))
    with open(out, "wb") as f:
        f.write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w // 2, h // 2, 8, 2, 0, 0, 0))
                + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))
    print("saved", out)


if __name__ == "__main__":
    main()
