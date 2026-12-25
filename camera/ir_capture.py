#!/usr/bin/env python3
"""Capture a still from the Surface Book 2 infrared camera (OV7251) as PNG.

Needs v4l-utils (media-ctl, v4l2-ctl). No root, no extra kernel modules.
"""
import argparse, os, re, struct, subprocess, sys, tempfile, zlib

W, H = 640, 480


def run(*cmd):
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode:
        sys.exit(f"{' '.join(cmd)}\n{r.stdout}{r.stderr}")
    return r.stdout


def find_pipeline(media):
    """Return sensor name, its subdev node, CSI entity and video node."""
    topo = run("media-ctl", "-d", media, "-p")
    ents = {}
    for block in re.split(r"\n(?=- entity)", topo):
        m = re.match(r"- entity \d+: (.+?) \(", block)
        if m:
            node = re.search(r"device node name (\S+)", block)
            ents[m[1]] = (node and node[1], block)
    sensor = next((n for n in ents if n.startswith("ov7251")), None)
    if not sensor:
        sys.exit("OV7251 not found in " + media)
    csi = re.search(r'-> "(.+?)":0', ents[sensor][1])[1]
    video = re.search(r'-> "(.+?)":0', ents[csi][1])[1]
    return sensor, ents[sensor][0], csi, ents[video][0]


def unpack(frame, stride):
    """IPU3 packing: 25 little-endian 10-bit pixels per 32 bytes."""
    rows = []
    for y in range(H):
        line, row = frame[y * stride:(y + 1) * stride], []
        for i in range(0, stride, 32):
            v = int.from_bytes(line[i:i + 32], "little")
            row += [(v >> (10 * k)) & 1023 for k in range(25)]
        rows.append(row[:W])
    return rows


def write_png(path, rows, stretch):
    flat = sorted(p for r in rows for p in r)
    lo, hi = (flat[len(flat) // 100], flat[-len(flat) // 100]) if stretch else (0, 1023)
    scale = 255 / max(hi - lo, 1)
    raw = b"".join(b"\0" + bytes(min(255, max(0, int((p - lo) * scale))) for p in r) for r in rows)
    chunk = lambda t, d: struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d))
    with open(path, "wb") as f:
        f.write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", W, H, 8, 0, 0, 0, 0))
                + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))
    print(f"{path}: raw min {flat[0]}, median {flat[len(flat) // 2]}, max {flat[-1]} (of 1023)")


def main():
    a = argparse.ArgumentParser(description=__doc__)
    a.add_argument("output", nargs="?", default="ir.png")
    a.add_argument("--exposure", type=int, default=1700, help="1-1704")
    a.add_argument("--gain", type=int, default=128, help="16-1023")
    a.add_argument("--no-stretch", action="store_true", help="keep true brightness")
    a.add_argument("--test-pattern", action="store_true", help="sensor test image instead of the scene")
    a.add_argument("--media", default="/dev/media0")
    o = a.parse_args()

    sensor, subdev, csi, video = find_pipeline(o.media)
    fmt = f"fmt:Y10_1X10/{W}x{H}"
    run("media-ctl", "-d", o.media, "-l", f'"{sensor}":0 -> "{csi}":0 [1]')
    for pad in (f'"{sensor}":0', f'"{csi}":0', f'"{csi}":1'):
        run("media-ctl", "-d", o.media, "-V", f"{pad} [{fmt}]")
    run("v4l2-ctl", "-d", subdev, "-c",
        f"exposure={o.exposure},gain={o.gain},test_pattern={int(o.test_pattern)}")
    run("v4l2-ctl", "-d", video, f"--set-fmt-video=width={W},height={H},pixelformat=ip3y")
    stride = int(re.search(r"Bytes per Line\s*:\s*(\d+)", run("v4l2-ctl", "-d", video, "--get-fmt-video"))[1])
    with tempfile.TemporaryDirectory() as d:
        raw = os.path.join(d, "f.raw")
        try:
            # Skip the first frames while exposure settles.
            run("timeout", "10", "v4l2-ctl", "-d", video, "--stream-mmap=4", "--stream-skip=5",
                "--stream-count=1", f"--stream-to={raw}")
        finally:
            run("v4l2-ctl", "-d", subdev, "-c", "test_pattern=0")
        data = open(raw, "rb").read()
    if len(data) < stride * H:
        sys.exit(f"Short frame: {len(data)} bytes, expected {stride * H}")
    write_png(o.output, unpack(data, stride), not o.no_stretch)


if __name__ == "__main__":
    main()
