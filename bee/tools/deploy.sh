#!/usr/bin/env bash
# 把程序复制进单人存档里 OC 电脑的硬盘（Linux / macOS / Git Bash / WSL）
#
# 用法：
#   tools/deploy.sh "<saves 目录>" "<存档名>" [--overwrite-config]
#
# 前提：在游戏里的 OC 电脑上先执行过一次
#   echo bee > /home/.bee-disk
set -euo pipefail

SAVES="${1:?用法: deploy.sh <saves目录> <存档名> [--overwrite-config]}"
WORLD="${2:?用法: deploy.sh <saves目录> <存档名> [--overwrite-config]}"
OVERWRITE="${3:-}"

HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$HERE/../home"
OC="$SAVES/$WORLD/opencomputers"
[ -d "$OC" ] || { echo "找不到 $OC（存档名对吗？OC 电脑开过机吗？）"; exit 1; }

DISKS=()
for m in "$OC"/*/home/.bee-disk; do
  [ -e "$m" ] && DISKS+=("$(dirname "$(dirname "$m")")")
done
if [ "${#DISKS[@]}" -eq 0 ]; then
  echo "没找到标记文件。请在游戏里的 OC 电脑上执行： echo bee > /home/.bee-disk"; exit 1
fi
if [ "${#DISKS[@]}" -gt 1 ]; then
  echo "找到多个带标记的硬盘：${DISKS[*]}"; exit 1
fi
DISK="${DISKS[0]}"
echo "目标硬盘：$DISK"

mkdir -p "$DISK/home/bin" "$DISK/home/lib/bee" "$DISK/home/bee/data"
cp -f "$SRC/bin/bee.lua" "$DISK/home/bin/bee.lua"
cp -f "$SRC"/lib/bee/*.lua "$DISK/home/lib/bee/"
if [ "$OVERWRITE" = "--overwrite-config" ] || [ ! -f "$DISK/home/bee/config.lua" ]; then
  cp -f "$SRC/bee/config.lua" "$DISK/home/bee/config.lua"
  echo "已写入 config.lua"
else
  echo "保留已有的 config.lua（要覆盖请加 --overwrite-config）"
fi
echo "完成。回到游戏，在 OC 电脑上运行： bee scan"
