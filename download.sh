#!/usr/bin/env bash
# 从百度盘把加密块全部下载, 校验, 解密合并, 一条龙.
# 前置: BaiduPCS-Go 已装并登录 (自己的账号或发送方账号); gpg 已装且本机私钥能解密.
# 中断后重跑本脚本即可续传 (下载、合并都是幂等的).
#
# 用法: bash download.sh <百度盘目录> <输出文件路径>
# 例:   bash download.sh /bigfile_backup ./bigfile.tar
set -euo pipefail

REMOTE_DIR="${1:-}"
OUT="${2:-}"
if [[ -z "$REMOTE_DIR" || -z "$OUT" ]]; then
    echo "用法: $0 <百度盘目录> <输出文件路径>"
    echo "例:  $0 /bigfile_backup ./bigfile.tar"
    exit 1
fi

# 输出路径转绝对
[[ "$OUT" != /* ]] && OUT="$PWD/$OUT"

command -v BaiduPCS-Go >/dev/null || { echo "请先装 BaiduPCS-Go 并登录"; exit 1; }
command -v gpg >/dev/null         || { echo "请先装 gpg"; exit 1; }

DL_DIR="$PWD/_chunks"
mkdir -p "$DL_DIR"

echo "[1/3] 下载 $REMOTE_DIR 到 $DL_DIR (已下载的自动跳过/续传)..."
attempt=0
while :; do
    if BaiduPCS-Go download --saveto "$DL_DIR" "$REMOTE_DIR"; then
        break
    fi
    attempt=$((attempt+1))
    [ $attempt -ge 3 ] && { echo "下载失败3次, 退出. 网络恢复后重跑本脚本即可继续."; exit 1; }
    echo "失败, 30秒后重试 ($attempt)"
    sleep 30
done

# BaiduPCS-Go 通常在 --saveto 下再建一层 REMOTE_DIR 最后一段的子目录
leaf="$(basename "$REMOTE_DIR")"
if [[ -d "$DL_DIR/$leaf" ]]; then
    CHUNK_DIR="$DL_DIR/$leaf"
else
    CHUNK_DIR="$DL_DIR"
fi

[[ -f "$CHUNK_DIR/manifest.sha256" ]] || { echo "没找到 manifest.sha256 (应在 $CHUNK_DIR 下)"; exit 1; }

echo "[2/3] 校验 SHA256 (数据大可能要几十分钟)..."
(cd "$CHUNK_DIR" && sha256sum -c manifest.sha256) || {
    echo "有块损坏或缺失. 删掉上面 FAILED 的文件, 重跑本脚本会自动重下."
    exit 1
}

echo "[3/3] 解密合并到 $OUT ..."
shopt -s nullglob
files=( "$CHUNK_DIR"/*.part*.gpg )
[[ ${#files[@]} -eq 0 ]] && { echo "没找到 *.part*.gpg"; exit 1; }
: > "$OUT"
for f in "${files[@]}"; do
    echo "  $(basename "$f")"
    gpg --batch --quiet --decrypt "$f" >> "$OUT"
done

echo "完成: $OUT ($(wc -c < "$OUT") 字节)"
echo "若不再需要加密块, 清理: rm -rf $DL_DIR"
