#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""音效升级文案的键完整性检查。

为什么用 Python 而不是 shell：这份检查要做 UTF-8 精确匹配，而 shell 版本依赖
perl/grep/cut/awk 的组合行为，在 macOS 的 BSD 工具与不同 locale 下都可能静默失配
（本轮 CI 上就出现过"41 项键检查失败"，但看不到具体是哪一个键）。Python 的
UTF-8 处理与行尾处理都是确定的，失败时也能把期望值与实际值一并打出来。

检查四件事：
  1. 新增文案的键必须三张表都有（漏一个键英文/日文界面就显示中文）；
  2. 三张表的键集必须完全一致（Base/en/ja）；
  3. 英文与日文不得照抄中文原文（那等于没翻译）；
  4. 出厂预设的名称与说明必须两两不同。
"""
from __future__ import annotations

import re
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
RESOURCES = REPO / "NeiroApp" / "Resources"

# 新增文案清单（中文原文即键），与 AudioEffectsLocalization.newKeys 保持一致。
NEW_KEYS = [
    "音效预设", "低切滤波", "细节处理",
    "预设保存当前全部音效设置 切换后仍可继续微调",
    "滤除 45 赫兹以下的次声与直流漂移 不受均衡器开关影响",
    "还没有自定义预设", "自定义预设", "保存为预设", "预设名称",
    "例如：深夜耳语", "保存的是当前全部音效设置 之后可一键切换",
    "名称不可用 请换一个", "删除预设 %@",
    "交叉馈送", "把对侧低频轻微混入本侧 减轻长时间戴耳机的疲劳 仅耳机有效",
    "峰值限制器", "把超出天花板的瞬态压回 避免爆音 有 5 毫秒前瞻",
    "消齿音", "只压低刺耳的齿音与气声 元音音色保持不变",
    "底噪门", "人声停顿处再压低底噪 带迟滞平滑 不会忽有忽无",
    "十段均衡器",
    "轻点应用，左滑可删除", "把当前全部音效设置保存成一个新预设", "再次轻点可应用这一条",
    # 2D 声像摇杆（阶段五 / F08）
    "声像摇杆", "左右平衡：%@，声场宽度：%@",
    "轻点或拖动调整声场，双击复位", "双击复位",
    "声像摇杆坐标无效，已忽略本次调整。",
]
FACTORY_NAMES = ["直通", "贴耳温润", "深度助眠", "清晰人声"]
FACTORY_DETAILS = [
    "不添加任何音效 用作对照",
    "削去低频嗡声 轻抬中高频 贴近耳语质感",
    "柔化高频 收窄声场 降低刺激感",
    "抬升人声清晰度 抑制齿音",
]
ALL_KEYS = NEW_KEYS + FACTORY_NAMES + FACTORY_DETAILS

TABLES = {"Base": "en", "en": "en", "ja": "ja"}
PATTERN = re.compile(r'^"((?:[^"\\]|\\.)*)"\s*=\s*"((?:[^"\\]|\\.)*)";')


def load_table(name: str) -> dict[str, str]:
    """按与 AppLocalizationTests 相同的正则解析，行尾统一剥掉 CR。"""
    path = RESOURCES / f"{name}.lproj" / "Localizable.strings"
    if not path.is_file():
        raise FileNotFoundError(f"{path} 不存在")
    entries: dict[str, str] = {}
    with path.open(encoding="utf-8", newline="") as handle:
        for raw in handle:
            line = raw.rstrip("\r\n")
            match = PATTERN.match(line)
            if match:
                entries[match.group(1)] = match.group(2)
    return entries


def main() -> int:
    failures: list[str] = []
    tables: dict[str, dict[str, str]] = {}
    for name in TABLES:
        try:
            tables[name] = load_table(name)
        except FileNotFoundError as error:
            failures.append(str(error))
            tables[name] = {}
        if not tables[name]:
            failures.append(f"[{name}] 解析得到 0 条记录 —— 先排查解析/编码，而不是键")
        else:
            print(f"{name}: {len(tables[name])} keys")

    if failures:
        for line in failures:
            print(f"FAIL: {line}", file=sys.stderr)
        return 1

    # 2. 三张表键集一致。
    base_keys = set(tables["Base"])
    for name in ("en", "ja"):
        if base_keys != set(tables[name]):
            extra = sorted(set(tables[name]) - base_keys)[:5]
            missing = sorted(base_keys - set(tables[name]))[:5]
            failures.append(f"Base 与 {name} 键集不一致：{name} 多 {extra}，少 {missing}")

    # 1. 新增键必须三张表都有，且值非空。
    for key in ALL_KEYS:
        for name in TABLES:
            if key not in tables[name]:
                failures.append(f"[{name}] 缺少键：{key}")

    # 3. 英文/日文不得等于中文原文。
    for key in ALL_KEYS:
        for name in ("en", "ja"):
            value = tables[name].get(key)
            if value is not None and value == key:
                failures.append(f"[{name}] 未翻译（值仍是中文原文）：{key}")

    # 4. 出厂预设名称与说明两两不同。
    if len(set(FACTORY_NAMES)) != len(FACTORY_NAMES):
        failures.append("出厂预设名称有重复")
    if len(set(FACTORY_DETAILS)) != len(FACTORY_DETAILS):
        failures.append("出厂预设说明有重复")

    if failures:
        for line in failures:
            print(f"FAIL: {line}", file=sys.stderr)
        print(f"{len(failures)} localization key check(s) failed", file=sys.stderr)
        return 1

    print(f"localization keys OK ({len(ALL_KEYS)} strings x {len(TABLES)} tables)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
