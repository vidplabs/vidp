# Headless thumbnail spike (LIB-002)

From the repository root on macOS, with the existing libmpv build dependency
and FFmpeg/ffprobe installed:

```sh
python3 Library/Spikes/Thumbnail/benchmark.py --runs 7
```

The benchmark generates four disposable, two-second 1280×720 fixtures
(MKV/H.264, MP4/H.264, AVI/MPEG-4 and WebM/VP9). Each includes an audio track.
Every run creates a new libmpv handle, forces the image-only video output,
disables audio, scripts and user configuration, seeks to 0.25 seconds,
and writes one JPEG. It uses no visible window or audio device. Output is
validated with ffprobe as one 480×270 JPEG; the fixtures and output are deleted
after the run. It reads no user's media or playback history.

## Result

Apple Silicon Mac, macOS 27.3, libmpv 0.42.0, seven runs per format. The libmpv
measurement includes creation, option setup, seek, encode, write and teardown.
The separately reported process measurement also includes launching the
standalone benchmark helper.

| Format | libmpv median | libmpv max | Helper process max |
| --- | ---: | ---: | ---: |
| MKV | 66.9 ms | 81.1 ms | 400.2 ms |
| MP4 | 64.6 ms | 66.9 ms | 101.2 ms |
| AVI | 59.1 ms | 64.2 ms | 99.7 ms |
| WebM | 68.9 ms | 76.2 ms | 110.7 ms |

All 28 libmpv handle runs met the 300 ms target on these fixtures. The cold
first helper invocation did not meet 300 ms end to end; these measurements
do not justify a per-thumbnail subprocess, nor guarantee performance on 4K,
long-GOP, damaged, or externally stored media. The target is an in-process
worker, not a separate process per thumbnail. The probe is not integrated into
Vidp or VidpLibrary.

## If the image output is unavailable

Fail closed: don't allow mpv to fall back to an ordinary display output.
Keep showing the title placeholder rather than opening a player window or
playing audio. For future production work, evaluate AVAssetImageGenerator
for inputs AVFoundation supports; for the remaining formats, a separate
headless FFmpeg-library decoder can be evaluated using the same test matrix.
Do not assume a system ffmpeg executable is installed. Neither decoder
fallback is implemented by this spike.
