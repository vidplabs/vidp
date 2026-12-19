#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Md Mostafijur Rahman
# SPDX-License-Identifier: GPL-3.0-or-later

"""Benchmark new libmpv handles against synthetic local video, never a real library."""
import argparse
import json
import os
from pathlib import Path
import shlex
import statistics
import subprocess
import tempfile
import time

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
ENCODERS = {"mkv": "libx264", "mp4": "libx264", "avi": "mpeg4", "webm": "libvpx-vp9"}
AUDIO_ENCODERS = {"mkv": "aac", "mp4": "aac", "avi": "libmp3lame", "webm": "libopus"}


def run(args, timeout=30):
    return subprocess.run(args, check=True, capture_output=True, text=True, timeout=timeout).stdout


def build_helper(binary):
    env = os.environ.copy()
    extra = run(["bash", str(ROOT / "scripts/mpv-pkg-config-path.sh")]).strip()
    if extra:
        env["PKG_CONFIG_PATH"] = extra
    flags = shlex.split(subprocess.check_output(
        ["pkg-config", "--cflags", "--libs", "mpv"], text=True, env=env))
    run(["clang", "-std=c11", "-O2", "-Wall", "-Wextra", "-Werror",
         str(HERE / "thumbnail.c"), "-o", str(binary), *flags])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runs", type=int, default=5)
    args = parser.parse_args()
    if args.runs < 1:
        parser.error("--runs must be positive")

    with tempfile.TemporaryDirectory(prefix="vidp-thumbnail-spike-") as workspace:
        root = Path(workspace)
        binary = root / "thumbnail"
        build_helper(binary)
        failed = False
        for extension, encoder in ENCODERS.items():
            clip = root / f"sample.{extension}"
            run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=24",
                 "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000", "-t", "2",
                 "-c:v", encoder, "-c:a", AUDIO_ENCODERS[extension], str(clip)])
            timings = []
            process_timings = []
            for index in range(args.runs):
                output = root / f"{extension}-{index}"
                output.mkdir()
                started = time.monotonic()
                reported_ms = run([str(binary), str(clip), str(output)], timeout=8)
                process_timings.append((time.monotonic() - started) * 1000)
                timings.append(float(reported_ms.strip()))
                frames = list(output.iterdir())
                if len(frames) != 1 or frames[0].suffix.lower() not in {".jpg", ".jpeg"}:
                    raise RuntimeError(f"{extension}: expected one JPEG, found {frames}")
                probe = json.loads(run(["ffprobe", "-v", "error", "-select_streams", "v:0",
                                        "-show_entries", "stream=width,height,codec_name",
                                        "-of", "json", str(frames[0])]))["streams"]
                if probe != [{"codec_name": "mjpeg", "width": 480, "height": 270}]:
                    raise RuntimeError(f"{extension}: unexpected thumbnail {probe}")
            print(f"{extension.upper():4}  libmpv median {statistics.median(timings):6.1f} ms"
                  f"  max {max(timings):6.1f} ms"
                  f"  process max {max(process_timings):6.1f} ms  n={len(timings)}", flush=True)
            failed |= max(timings) >= 300
        return int(failed)


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except subprocess.CalledProcessError as failure:
        raise SystemExit(f"{failure.cmd[0]} failed: {failure.stderr}") from failure
