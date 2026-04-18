#!/usr/bin/env bash
# 把从百度盘下载的所有 *.gpg 和 manifest.sha256 放到同一目录, 运行:
#   bash merge.sh 输出文件名
# 例: bash merge.sh ./bigfile.tar
set -euo pipefail

OUT="${1:-}"
[[ -z "$OUT" ]] && { echo "用法: $0 <输出文件路径>"; exit 1; }
command -v gpg >/dev/null || { echo "请先安装 gpg"; exit 1; }
[[ -f manifest.sha256 ]] || { echo "当前目录缺 manifest.sha256"; exit 1; }

echo "[1/2] 校验所有块 (1T 数据大概要几十分钟)..."
if ! sha256sum -c manifest.sha256; then
    echo "有文件损坏或缺失(上面 FAILED 的那些), 重新下载后再跑本脚本."
    exit 1
fi

echo "[2/2] 解密合并到 $OUT ..."
shopt -s nullglob
files=( *.part*.gpg )
[[ ${#files[@]} -eq 0 ]] && { echo "没找到 *.part*.gpg"; exit 1; }
: > "$OUT"
for f in "${files[@]}"; do
    echo "  $f"
    gpg --batch --quiet --decrypt "$f" >> "$OUT"
done

echo "完成: $OUT ($(wc -c < "$OUT") 字节)"
