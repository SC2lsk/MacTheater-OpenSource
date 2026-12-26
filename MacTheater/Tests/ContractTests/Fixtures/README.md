# 测试语音样本

`voice-pause.wav` 由 macOS 系统 TTS 音色 `Tingting` 朗读「暂停播放」生成，并通过 `afconvert` 转为 16 kHz、单声道、16-bit PCM WAV。

它不是真人录音，不包含真人声纹。生成命令：

```bash
say -v Tingting -o /tmp/voice-pause.aiff '暂停播放'
afconvert -f WAVE -d LEI16@16000 -c 1 /tmp/voice-pause.aiff voice-pause.wav
```
