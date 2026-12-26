#!/usr/bin/env python3
"""生成 M09 屏幕键盘内置拼音表（pinyin3500.json）。

输入（均为公开开源数据，下载命令见 Resources/m09/README.md）：
  - 通用规范汉字表一级字表 3500 字（ben-hua/general_standard_chinese, gsc_level_1.txt）
  - mozillazg/pinyin-data, kMandarin.txt（单读音，带声调）
  - mozillazg/pinyin-data, pinyin.txt（多读音，带声调）
  - mozillazg/phrase-pinyin-data, pinyin.txt（词组读音，带声调）
  - fxsjy/jieba, dict.txt（词频；本脚本只用其整数频次做排序，不复制其词典正文）

输出：MacTheater/Resources/m09/pinyin3500.json（UTF-8，紧凑 JSON）
  {"version":1, "chars":[["一","yi",163697,...]], "words":[["星际",["xingji"],276]], "syllables":[...]}

约束：目标 200–400KB；3500 个一级字必须全部有拼音，缺一个就失败退出。
本脚本只在数据更新时运行，不进入构建；运行时只读 JSON。
"""
import argparse
import hashlib
import json
import re
import sys
import unicodedata
from pathlib import Path

# 候选字按常用度排序：jieba 单字词频为主键。
# 词组候选按词频排序；验收用的一批常用词无条件保留。
REQUIRED_WORDS = {
    "星际", "穿越", "搜索", "播放", "电影", "设置", "网络", "下载", "字幕", "音轨",
    "家庭", "影院", "继续", "文件", "媒体", "退出", "暂停", "返回", "确认", "输入",
    "密码", "网址", "视频", "音乐", "相册", "收藏", "记录", "音量", "画质", "声道",
    "放映", "目录", "正在", "加载", "失败", "重试", "播放器",
}
MAX_BYTES = 400_000
MIN_BYTES = 200_000


def toneless(pinyin: str) -> str:
    """带声调拼音 -> 无声调小写；ü 统一写作 v（输入时 v/u 都可匹配）。"""
    out = []
    for ch in unicodedata.normalize("NFD", pinyin):
        if unicodedata.combining(ch):
            if ch == "\u0308" and out and out[-1].lower() == "u":
                out[-1] = "v"
            continue
        out.append(ch)
    return "".join(out).lower()


def spellings(pinyin: str) -> list:
    """一个读音的无声调拼写集合：v 形式优先，补 u 形式以兼容 lv/lu 两种输入。"""
    base = toneless(pinyin)
    result = [base]
    if "v" in base:
        alt = base.replace("v", "u")
        if alt not in result:
            result.append(alt)
    return result


def read_chars(path: Path) -> list:
    chars = []
    for line in path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        m = re.match(r"^\d{4}\s+(\S)$", line)
        if not m:
            raise SystemExit(f"一级字表行格式不认识: {line!r}")
        chars.append(m.group(1))
    if len(chars) != 3500 or len(set(chars)) != 3500:
        raise SystemExit(f"一级字表应为 3500 个不重复汉字，实际 {len(chars)}")
    return chars


def read_pinyin_map(path: Path) -> dict:
    """U+XXXX: pīn,yīn  # 字 -> {char: [pinyin, ...]}"""
    result = {}
    pattern = re.compile(r"^U\+([0-9A-Fa-f]+):\s*([^#]+?)\s*(?:#\s*(.*))?$")
    for line in path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        m = pattern.match(line)
        if not m:
            continue
        char = chr(int(m.group(1), 16))
        readings = [r.strip() for r in m.group(2).split(",") if r.strip()]
        if readings:
            result[char] = readings
    return result


def read_phrases(path: Path) -> dict:
    result = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        if ": " not in line:
            continue
        word, pinyin = line.split(": ", 1)
        if 2 <= len(word) <= 4:
            result[word] = [s for s in pinyin.split() if s]
    return result


def read_jieba(path: Path) -> tuple:
    """返回 (单字词频 dict, [(词, 频次)])。"""
    single, words = {}, []
    for line in path.read_text(encoding="utf-8").splitlines():
        parts = line.split()
        if len(parts) < 2 or not parts[1].isdigit():
            continue
        word, freq = parts[0], int(parts[1])
        if len(word) == 1:
            single[word] = max(single.get(word, 0), freq)
        else:
            words.append((word, freq))
    return single, words


def is_cjk(ch: str) -> bool:
    return "\u4e00" <= ch <= "\u9fff"


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--level1", required=True, type=Path)
    parser.add_argument("--kmandarin", required=True, type=Path)
    parser.add_argument("--pinyin-all", required=True, type=Path)
    parser.add_argument("--phrases", required=True, type=Path)
    parser.add_argument("--jieba", required=True, type=Path)
    parser.add_argument("--out", required=True, type=Path)
    args = parser.parse_args()

    chars = read_chars(args.level1)
    kmandarin = read_pinyin_map(args.kmandarin)
    pinyin_all = read_pinyin_map(args.pinyin_all)
    phrases = read_phrases(args.phrases)
    single_freq, jieba_words = read_jieba(args.jieba)

    # ---- 单字：主读音取 kMandarin，多读音并入可匹配拼写 ----
    char_entries = []
    mismatched = []
    for index, ch in enumerate(chars):
        readings = pinyin_all.get(ch) or kmandarin.get(ch) or []
        if not readings:
            mismatched.append(ch)
            continue
        primary = spellings(readings[0])
        alts = []
        for reading in readings[1:]:
            for spelling in spellings(reading):
                if spelling not in primary and spelling not in alts:
                    alts.append(spelling)
            if len(alts) >= 2:
                break
        entry = [ch, primary[0], single_freq.get(ch, 0)]
        extra = primary[1:] + alts
        if extra:
            entry.append(extra[:3])
        char_entries.append(entry)
    if mismatched:
        raise SystemExit("以下一级字没有拼音: " + " ".join(mismatched))

    level1_set = set(chars)
    # 词内兜底只用单字主读音；多音词由 phrase 数据直接给正确读音，避免罕见读音制造噪声。
    char_primary = {e[0]: [e[1]] for e in char_entries}

    # ---- 词组：jieba 词频排序 + phrase 数据注音，补一级字覆盖 ----
    candidates = []
    seen = set()
    for word, freq in jieba_words:
        if word in seen or not (2 <= len(word) <= 4):
            continue
        if not all(is_cjk(c) and c in level1_set for c in word):
            continue
        seen.add(word)
        candidates.append((word, freq))
    candidates.sort(key=lambda kv: (-kv[1], kv[0]))

    # 先构造全部候选，再按体积截断；必需词保证保留。
    word_entries = []
    for word, freq in candidates:
        variants = []
        phrase = phrases.get(word)
        if phrase and len(phrase) == len(word):
            spelling = "".join(toneless(p) for p in phrase)
            variants.append(spelling)
        # 单字主读音兜底；多音字按 alt 生成最多 2 个组合，避免体积膨胀。
        combos = [""]
        for ch in word:
            readings = char_primary.get(ch, [])
            if not readings:
                combos = []
                break
            combos = [prefix + r for prefix in combos for r in readings[:2]][:4]
        for combo in combos:
            if combo and combo not in variants:
                variants.append(combo)
        if not variants:
            continue
        word_entries.append([word, variants, freq])

    required = [e for e in word_entries if e[0] in REQUIRED_WORDS]
    missing_required = REQUIRED_WORDS - {e[0] for e in required}
    if missing_required:
        raise SystemExit("必需常用词不在候选表: " + " ".join(sorted(missing_required)))
    rest = [e for e in word_entries if e[0] not in REQUIRED_WORDS]
    rest.sort(key=lambda e: (-e[2], e[0]))
    kept = required + rest

    syllables = sorted({s for entry in char_entries for s in [entry[1]] + (entry[3] if len(entry) > 3 else [])})
    payload = {
        "version": 1,
        "charCount": len(char_entries),
        "chars": char_entries,
        "words": kept,
        "syllables": syllables,
    }

    # 体积：先全量估，超上限就逐步丢弃低频词；低于下限则补回。
    def encode(data):
        return json.dumps(data, ensure_ascii=False, separators=(",", ":")).encode("utf-8")

    while len(encode(payload)) > MAX_BYTES and len(payload["words"]) > 1200:
        payload["words"] = payload["words"][: max(1200, int(len(payload["words"]) * 0.92))]
    # 必需词可能被截断：重新排序并确保保留。
    present = {e[0] for e in payload["words"]}
    for entry in required:
        if entry[0] not in present:
            payload["words"].append(entry)
    if len(encode(payload)) < MIN_BYTES:
        # 补回被截掉的低频词，直到达到下限或没有更多。
        used = {e[0] for e in payload["words"]}
        for entry in rest:
            if entry[0] in used:
                continue
            payload["words"].append(entry)
            used.add(entry[0])
            if len(encode(payload)) >= MIN_BYTES:
                break

    raw = encode(payload)
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_bytes(raw)
    if not (MIN_BYTES <= len(raw) <= MAX_BYTES):
        raise SystemExit(f"资源体积 {len(raw)} B 不在 {MIN_BYTES}–{MAX_BYTES} 之间")

    print(json.dumps({
        "out": str(args.out),
        "bytes": len(raw),
        "sha256": hashlib.sha256(raw).hexdigest(),
        "chars": len(char_entries),
        "words": len(payload["words"]),
        "syllables": len(syllables),
    }, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
