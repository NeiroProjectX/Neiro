#!/usr/bin/env bash
# 本地化键值与三表（Base/en/ja）完整性检查（调用 check_localization_keys.py）。
#
# 校验逻辑放在 Python 里：这份检查要做 UTF-8 精确匹配，而 shell 的 perl/grep/cut 组合
# 在不同平台与 locale 下行为不一致，失败时还只能报出"缺少键"这种误导性现象。
#
# 这里不只判断解释器"存不存在"，还要**实际跑一次**：Windows 上 `python3` 往往是
# 应用商店的占位程序，存在但立刻以 49 退出；只判断存在会把这类机器误判成可用。
# `PYTHONIOENCODING=utf-8`：诊断里含中文键名，默认编码在 CI 日志里会变成乱码。
set -euo pipefail

repo_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
script="$repo_dir/tools/check_localization_keys.py"

for candidate in python3 python; do
  if command -v "$candidate" >/dev/null 2>&1 && "$candidate" -c 'pass' >/dev/null 2>&1; then
    PYTHONIOENCODING=utf-8 exec "$candidate" "$script"
  fi
done

printf 'need a working python3 to check localization keys\n' >&2
exit 2
