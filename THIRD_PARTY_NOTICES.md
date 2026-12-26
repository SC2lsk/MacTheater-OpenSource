# Third-Party Notices

MacTheater uses third-party software and data. Their licenses remain applicable.

## Project license

The MacTheater source tree is licensed under GNU GPL version 3 or later (`GPL-3.0-or-later`). See [LICENSE](LICENSE).

## whisper.cpp and Whisper model

- Component: whisper.cpp CLI and ggml libraries
- Version: commit `c331e9ca30b539cb5104150cabd654b6d6cd011c`
- License: MIT
- License text: [licenses/whisper.cpp-LICENSE](licenses/whisper.cpp-LICENSE)
- Source: https://github.com/ggml-org/whisper.cpp

- Component: `ggml-large-v3-turbo-q5_0.bin`
- Upstream: OpenAI Whisper large-v3-turbo, ggml conversion by `ggerganov/whisper.cpp`
- License: MIT (as declared by the upstream model card)
- Model card: https://huggingface.co/ggerganov/whisper.cpp
- Source: https://github.com/openai/whisper

The model is not stored in Git. `scripts/download-speech-model.sh` downloads it and verifies its SHA-256.

## mpv / libmpv

- Version: Homebrew `mpv 0.42.0_1`
- License: GPL-2.0-or-later and LGPL-2.1-or-later, depending on component
- License texts: [licenses/homebrew/mpv-LICENSE.GPL](licenses/homebrew/mpv-LICENSE.GPL), [licenses/homebrew/mpv-LICENSE.LGPL](licenses/homebrew/mpv-LICENSE.LGPL)
- Source: https://github.com/mpv-player/mpv
- SBOM: [licenses/homebrew/mpv-sbom.spdx.json](licenses/homebrew/mpv-sbom.spdx.json)

## FFmpeg

- Version: Homebrew `ffmpeg 9.1`
- License: LGPL-2.1-or-later and GPL-2.0-or-later, depending on build options
- License texts: [licenses/homebrew/ffmpeg-LICENSE.md](licenses/homebrew/ffmpeg-LICENSE.md), [licenses/homebrew/ffmpeg-COPYING.LGPLv2.1](licenses/homebrew/ffmpeg-COPYING.LGPLv2.1), [licenses/homebrew/ffmpeg-COPYING.GPLv2](licenses/homebrew/ffmpeg-COPYING.GPLv2)
- Source: https://github.com/FFmpeg/FFmpeg
- SBOM: [licenses/homebrew/ffmpeg-sbom.spdx.json](licenses/homebrew/ffmpeg-sbom.spdx.json)

## Samba

- Version: Homebrew `samba 4.25.1`
- License: GPL-3.0-or-later
- License text: [licenses/homebrew/samba-COPYING](licenses/homebrew/samba-COPYING)
- Source: https://github.com/samba-team/samba
- SBOM: [licenses/homebrew/samba-sbom.spdx.json](licenses/homebrew/samba-sbom.spdx.json)

## MoltenVK

- Version: Homebrew `molten-vk 1.4.2`
- License: Apache-2.0
- License text: [licenses/homebrew/molten-vk-LICENSE](licenses/homebrew/molten-vk-LICENSE)
- Source: https://github.com/KhronosGroup/MoltenVK
- SBOM: [licenses/homebrew/molten-vk-sbom.spdx.json](licenses/homebrew/molten-vk-sbom.spdx.json)

## Vulkan Loader

- Version: Homebrew `vulkan-loader 1.4.363.0`
- License: Apache-2.0
- Source: https://github.com/KhronosGroup/Vulkan-Loader
- SBOM: [licenses/homebrew/vulkan-loader-sbom.spdx.json](licenses/homebrew/vulkan-loader-sbom.spdx.json)

## Pinyin data

`pinyin3500.json` is generated from publicly available data:

- `ben-hua/general_standard_chinese` — public standard Chinese character list.
- `mozillazg/pinyin-data` — MIT.
- `mozillazg/phrase-pinyin-data` — MIT.
- `fxsjy/jieba` — MIT (frequency ordering).

See [MacTheater/Resources/m09/README.md](MacTheater/Resources/m09/README.md) for source versions and regeneration instructions.

## Other bundled libraries

The standalone app may bundle additional Homebrew libraries required by mpv, FFmpeg, Samba and MoltenVK. The included SBOM files list the dependency closure and license identifiers. Corresponding source is available from each upstream project and from the Homebrew formula source links.
