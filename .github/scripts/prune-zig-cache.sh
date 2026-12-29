#!/usr/bin/env bash
# 清理 .zig-cache/o 里「旧提交留下的大产物」目录，让 actions/cache 的跨提交构建缓存保持有界。
#
# 背景：Zig 的编译产物按内容哈希寻址。每次提交都会重新生成 zweq / zweq-admin / test 的
# zcu 对象与可执行文件（debug 下每个数百 MB），旧提交的同类目录永远不会再命中；而
# translate-c 头文件翻译（~43s）、options/configurer 等小产物与新提交共用，是缓存的价值所在。
# 因此：删除「含 >5MB 的 *_zcu.o 或可执行文件、且不含本次构建新文件」的 o/<hash> 目录，
# 其余全部保留。mtime 若被缓存恢复重置（删不掉），兜底只保留最新的 8 个大产物目录。
#
# 用法: prune-zig-cache.sh <zig-cache-dir> <本次构建开始时间标记文件>
set -euo pipefail

cache_dir="${1:?zig cache dir}"
marker="${2:?build start marker}"
[ -d "$cache_dir/o" ] || { echo "no $cache_dir/o, skip prune"; exit 0; }

# 大产物目录：含 >5MB 的 *_zcu.o 或带可执行位的文件
is_big() {
  find "$1" -maxdepth 1 -type f \( -name '*_zcu.o' -o -perm -u+x \) -size +5M -print -quit 2>/dev/null | grep -q .
}

removed=0
for d in "$cache_dir"/o/*/; do
  [ -d "$d" ] || continue
  is_big "$d" || continue
  # 只要目录里有早于本次构建的文件（= 从缓存恢复来的旧产物），整个目录删掉
  if find "$d" -maxdepth 1 -type f ! -newer "$marker" -print -quit 2>/dev/null | grep -q .; then
    rm -rf -- "$d"
    removed=$((removed + 1))
  fi
done

# 兜底：大产物目录最多保留 8 个（2 exe + test + configurer + 余量）
kept=0
while IFS= read -r d; do
  kept=$((kept + 1))
  if [ "$kept" -gt 8 ]; then
    rm -rf -- "$d"
  fi
done < <(ls -1dt "$cache_dir"/o/*/ 2>/dev/null | while IFS= read -r d; do is_big "$d" && printf '%s\n' "$d" || true; done)

echo "zig cache prune ($cache_dir): removed_old_big=$removed kept_big=$kept"
du -sh "$cache_dir" ~/.cache/zig 2>/dev/null || true
