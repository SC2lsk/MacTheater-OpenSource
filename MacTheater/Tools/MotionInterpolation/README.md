# Native VideoToolbox FRC — isolated 1080p SDR feasibility probe

This is a bench, **not a live playback filter**. Does not open a window or change any display mode, app, NAS, package or global setting. No source-film copy. `vtfrc.m` accepts only local files and bounds a run to 1–30s. This experiment is for upright BT.709 SDR, not HDR/Dolby Vision, with a 60 Hz output grid. Input PTS drive fractional interpolation; neither repeated frames nor alpha blends stand in for motion estimation. `usePrecomputedFlow:NO` invokes Apple's own flow-based `VTFrameProcessor`. Normal quality, default revision. No assertion about which GPU/ANE execution units the OS uses.

On this machine `VTFrameRateConversionConfiguration.isSupported` is true. For 1920×1080 the native frame type is RGhA (RGBA half-float IOSurface). The program reads video-range NV12 via AVAssetReader, converts using a Metal-backed CIContext into reusable IOSurface pool buffers, requests one or more fractional outputs per adjacent source pair, and optionally converts to BGRA and writes a BT.709 H.264 MOV. Requires macOS 15.4+ and a compatible device. Audio for the preview is separately decoded and AAC encoded from the same source interval. No claim that Decode→RGB→FRC→mpv is zero copy. Warm-up is included in the recorded figures, percentile timings are per source-pair request (not per displayed frame); process CPU excludes other system services.

Run from the project root (use unique, non-existing output files):

```sh
D=$(mktemp -d); S=/absolute/path/to/1080p-SDR-sample.mp4
clang -O2 -fobjc-arc -mmacosx-version-min=15.4 -Wno-deprecated-declarations \
  -framework AVFoundation -framework VideoToolbox -framework CoreMedia -framework CoreVideo \
  -framework CoreImage -framework Foundation -framework Metal -framework CoreGraphics \
  MacTheater/Tools/MotionInterpolation/vtfrc.m -o "$D/vtfrc"
"$D/vtfrc" "$S" 60 4
"$D/vtfrc" "$S" 60 12 "$D/video.mov"
ffmpeg -v error -n -i "$D/video.mov" -ss 60 -t 12 -i "$S" -map 0:v -map 1:a:0 \
  -c:v copy -c:a aac -b:a 192k -t 12 -movflags +faststart "$D/frc60.mp4"
```

**Results:** No-encode 4s benchmark: 240 output frames (239 computed by Apple FRC); elapsed 8.272s, 29.0 output frames/s, median/p95 **78.6/107.9 ms** per source pair. Input 23.974 fps gives about 41.7 ms per pair. Encoded 12s run: 720 output frames, 715 FRC outputs; metrics in `encoded-benchmark.json`. The native serial configuration misses its real-time budget **before** adding an mpv/VapourSynth system-memory bridge. `isSupported` alone does not justify presenting this as real-time hardware MEMC. A multistream scheduler or a different Metal algorithm would require a new quality, latency and sustained throughput gate. No such plugin installed.

**Private comparison:** `Reference-1080p24.mp4` and `Native-FRC-1080p60.mp4` are short derivatives of the user-supplied clip at 60s for local testing only. Both full 1920×1080, H.264 + AAC. Reference first presented frame begins at ~42 ms (container seek/edit), so do not use this reference to measure exact A/V skew. Native clip video and audio start at 0, duration 12.000s. `comparison-check.json` verifies all 720 native frames decode and have distinct downsampled luma checksums (that alone is not a motion quality test); watch moving edges/cuts for artifacts. The Apple FRC path, not checksum uniqueness, establishes the method. Neither clip was shown on the projector during development.
