#!/usr/bin/env python3
"""版本一致性闸：build.zig.zon 与 /api/v1/system/info 的 version 必须一致。

src/modules/system/api.zig 的 .version 是手写常量（曾长期停在 0.2.0，
2026-12-23 才被发现）；发版时 build.zig.zon 与 system/info 两处都要改，
漏改一处由本脚本在 CI 拦下。
"""

import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent


def main() -> int:
    zon = (ROOT / "build.zig.zon").read_text(encoding="utf-8")
    api = (ROOT / "src/modules/system/api.zig").read_text(encoding="utf-8")
    mz = re.search(r'^\s*\.version\s*=\s*"([^"]+)"', zon, re.M)
    ma = re.search(r'^\s*\.version\s*=\s*"([^"]+)"', api, re.M)
    if not mz or not ma:
        print("FAIL: 找不到 version 字段（build.zig.zon / src/modules/system/api.zig）")
        return 1
    zv, av = mz.group(1), ma.group(1)
    if zv != av:
        print(f"FAIL: 版本不一致 — build.zig.zon={zv} vs system/info api.zig={av}；发版时两处都要改")
        return 1
    print(f"OK: version sync ({zv}) — build.zig.zon == system/info")
    return 0


if __name__ == "__main__":
    sys.exit(main())
