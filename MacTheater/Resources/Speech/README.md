# MacTheater 内置本地语音转写资源

本目录随 MacTheater 分发，只用于本机语音指令转写，不联网、不读取或写入钥匙串。

- `whisper-cli`：whisper.cpp 1.9.6-dev（commit `c331e9ca30b539cb5104150cabd654b6d6cd011c`），
  arm64 release 静态构建（GGML_METAL=OFF、无 CoreML；仅依赖系统 Accelerate/libc++/libSystem）。
  SHA-256 `a91fa7fe8c1a68feb5097bf700154cb64aa0c8f10bfb9c012f77f5309ffc2364`。
- `ggml-large-v3-turbo-q5_0.bin`：OpenAI Whisper large-v3-turbo 的 ggml q5_0 量化模型
  （574,041,195 字节 / 547.44 MiB），来自 `ggerganov/whisper.cpp`；
  SHA-256 `394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2`。
  模型卡：https://huggingface.co/ggerganov/whisper.cpp

  模型文件不纳入 Git 仓库。构建前从仓库根目录运行：

  ```bash
  bash scripts/download-speech-model.sh
  ```
- 许可证：whisper.cpp 为 MIT（全文见 `LICENSE-whisper.cpp`）；模型卡标注 license: mit，
  上游为 OpenAI Whisper（MIT）。
- 使用参数：`-m ggml-large-v3-turbo-q5_0.bin -f input.wav -l zh -nt -np -otxt -of transcript -t 4 -bs 1 -bo 1 -ac <audio_ctx>`。
  `-ac` 由 `LocalVoiceAssets.audioContextFrameCount(maxAudioSeconds:)` 推导：whisper audio context
  为 50 帧/秒，默认上限 20 秒 → 1024 帧（20.48 秒，留 24 帧余量；上限 1500）。
  只接受 16kHz 单声道 16-bit PCM WAV；单段最多 20 秒；转写后做繁→简归一。
- 内存与选择依据（`/usr/bin/time -l`，`-t 4`，无 prompt）：
  - large-v3-turbo-q5_0 + `-bs 1 -bo 1 -ac 1024`：21 条指令 max RSS **784.9MB / 748.6MiB**，
    peak footprint **789.8MB**；20 秒最坏输入 max RSS 583.4MB / footprint 788.4MB（21.5 秒，会随负载浮动）。
    两条口径均低于 820MB 预算。
  - 若用默认 5-beam + 30 秒窗口，turbo 的 peak footprint 约 886–896MB（max RSS 曾达 872.9MB），
    会越过 820MB 预算 → 因此固定 greedy（`-bs 1 -bo 1`）并收紧 audio context。
  - 准确率（Tingting 14 条）：严格 **13/14 = 92.9%**、CER **1.41%**（旧 base-q5_1 为 10/14、7.04%）；
    全部 21 条（Tingting+Eddy）15/21、CER 13.89%（base 12/21、20.37%）；12dB 噪声 4/6、CER 6.06%
    （base 2/6、18.18%）。Eddy 音色仍偏弱（2/7）。
  - medium-q5_0 实测 max RSS 930MB / footprint 1208MB（且 0.72 秒音频在高负载下约 80 秒）→ 超预算，不选。
   - tiny/small/medium 此前已评估淘汰；当前默认使用 large-v3-turbo q5_0。
