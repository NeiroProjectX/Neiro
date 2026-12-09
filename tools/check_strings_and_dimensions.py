#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""语言表与维度表的纯数据校验（无需 macOS 工具链，可在任意平台运行）。

覆盖四类真实回归风险：
1. Base / en / ja / zh-Hans 四表键集必须完全一致，且任一语言表不得存在重复键。
2. 代码引用到的中文键必须全覆盖（含 Text / 按钮标题 / alert 首参 / 无障碍标签 / .neiroLocalized 等全部形态）。
3. 同一键在四种语言里的 `printf` 占位符必须同型同序（否则 `String(format:)` 会错位或崩溃）。
4. 18 个性癖维度的 nameKey / 正则及 4 个象限标题必须唯一并齐备于语言表（注：脚本当前读取了 `TasteRadarView.swift`，尚未对 `radarAxes` 做遍历校验）。

用法：python tools/check_strings_and_dimensions.py
退出码 0 表示全部通过。
"""
from __future__ import annotations

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
RESOURCES = ROOT / "NeiroApp" / "Resources"
SOURCES = ROOT / "NeiroApp" / "Sources"

ENTRY_RE = re.compile(r'^"((?:[^"\\]|\\.)*)"\s*=\s*"((?:[^"\\]|\\.)*)";')
CALL_RE = re.compile(r'NeiroLocalization\.string\("((?:[^"\\]|\\.)*)"\)')
LOCALIZED_KEY_RE = re.compile(r'LocalizedStringKey\("((?:[^"\\]|\\.)*)"\)')
TEXT_RE = re.compile(r'Text\("((?:[^"\\]|\\.)*)"\)')

# 其余会把字面量当作语言键的调用形态，纳入扫描以防弹窗/按钮/无障碍文案漏进 zh-Hans。
ADDITIONAL_KEY_RES = (
    re.compile(r'\.alert\("((?:[^"\\]|\\.)*)"'),
    re.compile(r'confirmationDialog\("((?:[^"\\]|\\.)*)"'),
    re.compile(r'\b(?:Button|Label|Toggle|TextField|SecureField|Link)\("((?:[^"\\]|\\.)*)"'),
    re.compile(r'floatingConfirmation\("((?:[^"\\]|\\.)*)"'),
    re.compile(r'"((?:[^"\\]|\\.)*)"\s*\)?\s*\.neiroLocalized'),
    re.compile(r'\.accessibilityLabel\("((?:[^"\\]|\\.)*)"'),
)
PLACEHOLDER_RE = re.compile(r'%(?:\d+\$)?[-+ #0]*[\d.]*(?:ll|l|h|z|t|j)?[diouxXeEfgGaAcspn%]')
# 只把「后面确实是转换字符」的 % 当作占位符：日文/中文文案里 `85% を` 这种
# 「百分号 + 空格 + 假名」不是格式符，用显式白名单避免误判。
KNOWN_PLACEHOLDERS = re.compile(r'%(?:\d+\$)?(?:ll|l|h|z|t|j)?[@dioxuXeEfgGaAcspn]|%%|%\.\d+f')

TABLES = ("Base", "en", "ja", "zh-Hans")
SHARED_TABLES = ("Base", "en", "ja")

FAILURES: list[str] = []
NOTES: list[str] = []


def fail(message: str) -> None:
    FAILURES.append(message)


def load(name: str) -> dict[str, str]:
    path = RESOURCES / f"{name}.lproj" / "Localizable.strings"
    entries: dict[str, str] = {}
    duplicates: list[str] = []
    for lineno, raw in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        if not raw.strip() or raw.lstrip().startswith(("/*", "//")):
            continue
        match = ENTRY_RE.match(raw)
        if not match:
            fail(f"{name}.lproj:{lineno} 无法解析：{raw[:60]}")
            continue
        key, value = match.group(1), match.group(2)
        if key in entries:
            duplicates.append(key)
        entries[key] = value
    if duplicates:
        fail(f"{name}.lproj 存在 {len(duplicates)} 个重复键：{duplicates[:10]}")
    return entries


def has_cjk(text: str) -> bool:
    return any(0x4E00 <= ord(c) <= 0x9FFF for c in text)


def referenced_keys() -> set[str]:
    used: set[str] = set()
    for swift in SOURCES.rglob("*.swift"):
        text = swift.read_text(encoding="utf-8")
        used |= set(CALL_RE.findall(text))
        used |= set(LOCALIZED_KEY_RE.findall(text))
        used |= set(TEXT_RE.findall(text))
        for pattern in ADDITIONAL_KEY_RES:
            used |= set(pattern.findall(text))
    # 只统计中文原文键：`Text("\(count) 个作品")` 这类是插值字面量，不是语言表键。
    return {k for k in used if has_cjk(k) and "\\(" not in k}


def main() -> int:
    tables = {name: load(name) for name in TABLES}

    # 1) 四表键集一致（含 zh-Hans，避免缺失键静默回落到 Base）
    base_keys = set(tables["Base"])
    for name in ("en", "ja", "zh-Hans"):
        only_base = sorted(base_keys - set(tables[name]))
        only_other = sorted(set(tables[name]) - base_keys)
        if only_base:
            fail(f"Base 有但 {name} 缺失（{len(only_base)} 个）：{only_base[:10]}")
        if only_other:
            fail(f"{name} 有但 Base 缺失（{len(only_other)} 个）：{only_other[:10]}")
    NOTES.append(
        f"四表键数：Base={len(base_keys)} en={len(tables['en'])} "
        f"ja={len(tables['ja'])} zh-Hans={len(tables['zh-Hans'])}"
    )

    # 2) 简中覆盖：代码引用到的中文键必须全部存在
    used = referenced_keys()
    missing_zh = sorted(k for k in used if k not in tables["zh-Hans"])
    if missing_zh:
        fail(f"zh-Hans 缺 {len(missing_zh)} 个被引用的中文键（会回落 Base）：{missing_zh[:10]}")
    NOTES.append(f"代码引用中文键 {len(used)} 个，zh-Hans 覆盖 {len(used) - len(missing_zh)} 个")

    # 3) 占位符同型同序
    mismatch: list[str] = []
    for key in sorted(base_keys):
        if not any(c in key for c in "%"):
            continue
        shapes = {}
        for name in TABLES:
            value = tables[name].get(key)
            if value is None:
                continue
            # 用显式白名单，避免把 `85% を` 这类「百分号 + 假名」误判为格式符
            shapes[name] = KNOWN_PLACEHOLDERS.findall(value)
        values = list(shapes.values())
        if values and any(shape != values[0] for shape in values[1:]):
            mismatch.append(f"{key} -> {shapes}")
    if mismatch:
        fail(f"{len(mismatch)} 个键的占位符在不同语言间不一致：{mismatch[:5]}")
    NOTES.append("占位符一致性检查完成")

    # 4) 18 维唯一性与 radarAxes 覆盖
    model = (SOURCES / "Services" / "TasteProfileScore.swift").read_text(encoding="utf-8")
    radar = (SOURCES / "Features" / "Library" / "Statistics" / "TasteRadarView.swift").read_text(encoding="utf-8")

    # 注意行尾：仓库里这些文件是 CRLF，`\s*$` 会先吃掉 `\r` 再匹配 `$`，
    # 而多行模式下 `$` 也能匹配到 `\r` 之前的位置；两者叠加会让整条正则失配，
    # 导致 cases 变空。这里统一先规范化行尾再解析。
    model_norm = model.replace("\r\n", "\n")
    cases = re.findall(r'^\s{4}case (\w+)\b', model_norm[model_norm.index('enum TasteDimension'):model_norm.index('var quadrant')], re.M)
    # 只接受「块缩进 + case」形态，避免把 `} catch { case ... }` 之类误收
    if len(cases) != 18:
        fail(f"TasteDimension 期望 18 个 case，实际 {len(cases)}：{cases[:20]}")
    if len(set(cases)) != len(cases):
        fail("TasteDimension 存在重复 case")

    name_key_block = model_norm[model_norm.index("var nameKey"):model_norm.index("var axisIcon")]
    name_keys = dict(re.findall(r'case \.(\w+): return "([^"]+)"', name_key_block))
    if set(name_keys) != set(cases):
        fail(f"nameKey 未覆盖全部 case：缺 {sorted(set(cases) - set(name_keys))}")
    if len(set(name_keys.values())) != len(name_keys):
        fail("nameKey 文案键存在重复（雷达图会无法区分）")
    for case, key in name_keys.items():
        for name in SHARED_TABLES:
            if key not in tables[name]:
                fail(f"{case}.nameKey={key!r} 在 {name} 表缺失")

    patterns = re.findall(r'\n\s*case \.(\w+):\s*\n[^}]*?return\s+"((?:[^"\\]|\\.)*)"', model)
    pattern_map = dict(patterns)
    if len(pattern_map) != len(cases):
        fail(f"正则表只覆盖 {len(pattern_map)}/{len(cases)} 个 case")
    duplicated = [p for p in set(pattern_map.values()) if list(pattern_map.values()).count(p) > 1]
    if duplicated:
        fail(f"正则存在完全重复：{duplicated}")

    # 检查四大象限 title 键在三表中齐备
    quadrant_cases = re.findall(r'^\s{4}case (\w+)\s*(?://.*)?$', model_norm[model_norm.index("enum TasteQuadrant"):model_norm.index("enum TasteDimension")], re.M)
    if len(quadrant_cases) != 4:
        fail(f"TasteQuadrant 期望 4 个 case，实际 {len(quadrant_cases)}")

    quad_titles = re.findall(r'case \.(\w+): return NeiroLocalization\.string\("([^"]+)"\)', model_norm)
    for case, key in quad_titles:
        for name in SHARED_TABLES:
            if key not in tables[name]:
                fail(f"TasteQuadrant.{case} 标题 {key!r} 在 {name} 表缺失")

    for note in NOTES:
        print(f"[info] {note}")
    if FAILURES:
        print()
        for message in FAILURES:
            print(f"[FAIL] {message}")
        print(f"\n共 {len(FAILURES)} 项失败")
        return 1
    print("\n语言表与维度表校验通过")
    return 0


if __name__ == "__main__":
    sys.exit(main())
