# M09 输入资源（拼音表）

本目录只放 **M09 屏幕键盘** 的内置数据，不参与 Swift 编译，不修改 `Package.swift`。

| 文件 | 说明 |
|---|---|
| `pinyin3500.json` | 运行时唯一读取的拼音表：3500 个一级常用字 + 10910 个常用词 + 405 个无调音节 |
| `tools/generate_pinyin_table.py` | 生成脚本；只有更新数据时才运行，不进构建 |

## pinyin3500.json 结构（紧凑 JSON，382054 B，sha256 `b7d04ee7fd7b344f96ae99d21eb7d6f9d886247785fce8476649b881863ebc09`）

```json
{
  "version": 1,
  "charCount": 3500,
  "chars": [["一", "yi", 163697], ["重", "zhong", 36877, ["chong"]]],
  "words": [["星际", ["xingji"], 276], ["音乐", ["yinyue", "yinle"], 6216]],
  "syllables": ["a", "ai", "an", "ang", "ao"]
}
```

- `chars[i] = [汉字, 无声调主拼写, 常用度, 其他可匹配拼写*]`；`ü` 记作 `v`，并同时给出 `u` 形式（`lv`/`lu` 都可输入）。
- `words[i] = [词, 可匹配拼写数组, 词频]`；拼写由 phrase-pinyin-data 的词组读音得到，缺失时才用单字主读音拼接。
- 所有拼写均为小写、无调、只含 `a-z` 和 `v`；T9 数字键盘映射在代码里做（`abc→2 … wxyz→9`）。
- 候选排序：单字按「常用度」降序，词组按「词频」降序。

## 数据来源与许可

| 来源 | 用途 | 许可 | 落地版本 |
|---|---|---|---|
| [ben-hua/general_standard_chinese](https://github.com/ben-hua/general_standard_chinese) `gsc_level_1.txt` | 3500 个一级常用字 | 仓库声明为公开整理数据（通用规范汉字表 2013 一级字表） | main @ 2026-11-29，sha256 `3903895b…82141c` |
| [mozillazg/pinyin-data](https://github.com/mozillazg/pinyin-data) `kMandarin.txt` | 单字主读音 | MIT | 0.16.0，sha256 `643c38f4…299198a` |
| [mozillazg/pinyin-data](https://github.com/mozillazg/pinyin-data) `pinyin.txt` | 多音字可匹配读音 | MIT | 0.16.0，sha256 `2342a6f9…6c2011` |
| [mozillazg/phrase-pinyin-data](https://github.com/mozillazg/phrase-pinyin-data) `pinyin.txt` | 词组读音（多音词正确） | MIT | 0.20.1，sha256 `8dc18f4d…a457aa8` |
| [fxsjy/jieba](https://github.com/fxsjy/jieba) `dict.txt` | 词/字频次，仅用于排序 | MIT | master @ 2026-11-29，sha256 `7197c321…e12a8` |

> 词表只保留「全部由一级字表汉字组成、长度 2–4」的词条；不复制 jieba 的整本词典，只取词条与频次用于排序。
> 数据只用于离线输入法候选，不随网络请求发送。

## 重新生成

```bash
# 在任意空目录下载 5 份源数据（本机经验：raw.githubusercontent 不稳定，用 jsDelivr CDN）
B=https://cdn.jsdelivr.net/gh
curl -sSfL --retry 3 -o gsc1.txt         "$B/ben-hua/general_standard_chinese@main/gsc_level_1.txt"
curl -sSfL --retry 3 -o kMandarin.txt    "$B/mozillazg/pinyin-data@master/kMandarin.txt"
curl -sSfL --retry 3 -o pinyin-all.txt   "$B/mozillazg/pinyin-data@master/pinyin.txt"
curl -sSfL --retry 3 -o phrases.txt      "$B/mozillazg/phrase-pinyin-data@master/pinyin.txt"
curl -sSfL --retry 3 -o jieba-dict.txt   "$B/fxsjy/jieba@master/jieba/dict.txt"

cd MacTheater
python3 Resources/m09/tools/generate_pinyin_table.py \
  --level1 gsc1.txt --kmandarin kMandarin.txt --pinyin-all pinyin-all.txt \
  --phrases phrases.txt --jieba jieba-dict.txt \
  --out Resources/m09/pinyin3500.json
```

脚本会校验：一级字必须 3500 个且不重复、每个字都有拼音、必需常用词在表内、输出体积 200–400KB；任一不满足即非零退出。

## 运行时怎么拿到这个文件

`Package.swift` 冻结、M09 target 未声明 resources，所以阶段一按以下顺序解析（见 `Sources/M09Input/Keyboard/PinyinResourceLocator.swift`）：

1. 环境变量 `MT_M09_PINYIN_TABLE`（绝对路径，调试/验收用）；
2. 可执行文件旁的 `Resources/m09/pinyin3500.json`（打包后位置）；
3. 源码树：由 `#filePath` 反推 `MacTheater/Resources/m09/pinyin3500.json`（`swift run` 开发态）。

**待 M00 接线**：给 `M09Input` target 声明 `.copy("../../Resources/m09")` 或等价 resources 后，改为 `Bundle.module` 首选。属清单改动，需 RFC/PM 授权，本轮未改。
