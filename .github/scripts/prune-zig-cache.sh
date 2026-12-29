#!/usr/bin/env bash
# 清理 .zig-cache/o 里「旧提交留下的大产物」目录，让跨提交构建缓存（actions/cache）保持有界。
#
# 背景：Zig 的编译产物按内容哈希寻址。每次提交都会重新生成 zweq / zweq-admin / test 的
# zcu 对象与可执行文件（debug 下每个数百 MB），旧提交的同类目录永远不会再命中；而
# translate-c 头文件翻译（~43s）、options/configurer 等小产物与新提交共用，是缓存的价值所在。
# 做法：按「产物签名」（目录里第一个 >5MB 的 *_zcu.o / 可执行文件的基名：zweq / zweq-admin /
# test / configurer）分组，同一签名只保留 mtime 最新的一份（= 本次构建的产物，或缓存命中时
# 唯一的那份），其余删除；小产物目录一律不动。这样缓存大小与提交数无关，也不会误删
# 缓存命中（未重编）的产物。
#
# 用法: prune-zig-cache.sh <zig-cache-dir>
set -euo pipefail

cache_dir="${1:?zig cache dir}"
[ -d "$cache_dir/o" ] || { echo "no $cache_dir/o, skip prune"; exit 0; }

seen="|"
kept=0
removed=0
while IFS= read -r d; do
  [ -d "$d" ] || continue
  key=""
  for f in "$d"*; do
    [ -f "$f" ] || continue
    case "$f" in
      *_zcu.o) key=$(basename "$f" _zcu.o) ;;
    esac
    if [ -z "$key" ] && [ -x "$f" ] && [ "$(wc -c < "$f" 2>/dev/null || echo 0)" -gt 5242880 ]; then
      key=$(basename "$f")
    fi
    [ -n "$key" ] && break
  done
  [ -n "$key" ] || continue
  case "$seen" in
    *"|$key|"*)
      rm -rf -- "$d"
      removed=$((removed + 1))
      ;;
    *)
      seen="$seen$key|"
      kept=$((kept + 1))
      ;;
  esac
done < <(ls -1dt "$cache_dir"/o/*/ 2>/dev/null || true)

echo "zig cache prune ($cache_dir): removed_stale_big=$removed kept_big=$kept"
du -sh "$cache_dir" ~/.cache/zig 2>/dev/null || true
