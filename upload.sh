#!/usr/bin/env bash
# 把大文件分 2G 块, GPG 加密, 上传百度盘. 峰值本地磁盘占用约 2G.
# 中断后直接重跑本脚本即可续传.
set -euo pipefail

# ========== 改这里 ==========
SOURCE_FILE="/absolute/path/to/bigfile"     # 大文件绝对路径
REMOTE_DIR="/apps/bigfile"                  # 百度盘目标目录
RECIPIENT="recipient@example.com"           # 对方 GPG 公钥 UID / key-id / email
WORK_DIR="$(dirname "$SOURCE_FILE")/.chunks" # 临时块目录, 需 ~3G 空闲
CHUNK_SIZE_MB=2048
# ============================

BASENAME="$(basename "$SOURCE_FILE")"
CHUNK_BYTES=$((CHUNK_SIZE_MB * 1024 * 1024))
STATE_FILE="$WORK_DIR/.uploaded"
MANIFEST="$WORK_DIR/manifest.sha256"

mkdir -p "$WORK_DIR"
touch "$STATE_FILE" "$MANIFEST"

[[ -r "$SOURCE_FILE" ]] || { echo "源文件不可读"; exit 1; }
command -v BaiduPCS-Go >/dev/null || { echo "缺 BaiduPCS-Go"; exit 1; }
command -v gpg >/dev/null         || { echo "缺 gpg"; exit 1; }
gpg --list-keys "$RECIPIENT" >/dev/null 2>&1 || { echo "本地无 $RECIPIENT 的公钥"; exit 1; }

FILE_SIZE=$(stat -c%s "$SOURCE_FILE")
TOTAL=$(( (FILE_SIZE + CHUNK_BYTES - 1) / CHUNK_BYTES ))
echo "源文件 $FILE_SIZE 字节, 共 $TOTAL 块"

BaiduPCS-Go mkdir "$REMOTE_DIR" >/dev/null 2>&1 || true

# 后台上传函数: 内部带 meta 校验 + 指数退避重试, 成功返回 0 失败返回 1
# 退避序列 30s, 60s, 120s, 300s, 600s — 总共能扛约 17 分钟的网络抽风/限流
upload_one() {
    local p="$1" n="$2" a=0
    local backoffs=(30 60 120 300 600)
    while :; do
        BaiduPCS-Go upload "$p" "$REMOTE_DIR/" || true
        # BaiduPCS-Go 在某些 API 错误时会返回 0 假成功, 必须 meta 验证远程文件真存在
        if BaiduPCS-Go meta "$REMOTE_DIR/$n" >/dev/null 2>&1; then
            return 0
        fi
        if [ $a -ge ${#backoffs[@]} ]; then
            return 1
        fi
        local wait=${backoffs[$a]}
        a=$((a+1))
        echo "  [$n] 远程校验失败, ${wait}s 后重试 (第 $a/${#backoffs[@]} 次)" >&2
        sleep "$wait"
    done
}

PREV_PID=""; PREV_NAME=""; PREV_PATH=""

finish_prev() {
    [[ -z "$PREV_PID" ]] && return 0
    if wait "$PREV_PID"; then
        echo "$PREV_NAME" >> "$STATE_FILE"
        rm -f "$PREV_PATH"
        echo "  [$PREV_NAME] 上传完成"
    else
        echo "  [$PREV_NAME] 上传失败, 退出"
        exit 1
    fi
    PREV_PID=""
}

# 中断时杀掉后台上传进程, 防止脚本退出后还在跑
trap '[[ -n "$PREV_PID" ]] && kill "$PREV_PID" 2>/dev/null' EXIT

# 启动前和远程对账: 以云上实际存在的块为准, 重建 .uploaded
# (BaiduPCS-Go 偶尔返回 0 假成功 / 网络抽风会让 .uploaded 和实际不一致)
echo "拉取远程文件列表对账..."
if ! raw_ls=$(BaiduPCS-Go ls "$REMOTE_DIR" 2>&1); then
    echo "获取远程列表失败, 请检查登录态和网络:" >&2
    echo "$raw_ls" | tail -5 >&2
    exit 1
fi
remote_names=$(echo "$raw_ls" | awk '{print $NF}')

: > "$STATE_FILE"
for i in $(seq 1 "$TOTAL"); do
    idx=$(printf '%05d' "$i")
    name="${BASENAME}.part${idx}.gpg"
    if echo "$remote_names" | grep -qxF "$name"; then
        echo "$name" >> "$STATE_FILE"
    fi
done
synced=$(wc -l < "$STATE_FILE" | tr -d ' ')
echo "远程实际已有 $synced/$TOTAL 块, 需要传 $((TOTAL - synced)) 块"

for i in $(seq 1 "$TOTAL"); do
    idx=$(printf '%05d' "$i")
    name="${BASENAME}.part${idx}.gpg"
    path="$WORK_DIR/$name"

    if grep -qx "$name" "$STATE_FILE"; then
        echo "[$i/$TOTAL] 跳过(已上传) $name"; continue
    fi

    echo "[$i/$TOTAL] 加密 $name (并行: 上一块正在上传)"
    dd if="$SOURCE_FILE" bs=4M iflag=fullblock,skip_bytes,count_bytes \
       skip=$(( (i-1) * CHUNK_BYTES )) count=$CHUNK_BYTES status=none \
      | gpg --batch --yes --trust-model always --encrypt -r "$RECIPIENT" --output "$path"

    sha=$(sha256sum "$path" | awk '{print $1}')
    grep -v "  $name\$" "$MANIFEST" > "$MANIFEST.tmp" 2>/dev/null || true
    mv -f "$MANIFEST.tmp" "$MANIFEST" 2>/dev/null || true
    echo "$sha  $name" >> "$MANIFEST"

    # 等上一块上传完(若有), 成功后才标记 state 并删除临时文件
    finish_prev

    # 当前块丢后台上传, 主进程继续下一轮加密
    echo "[$i/$TOTAL] 后台上传 $name"
    upload_one "$path" "$name" &
    PREV_PID=$!
    PREV_NAME="$name"
    PREV_PATH="$path"
done

# 等最后一块传完
finish_prev

echo "上传 manifest..."
BaiduPCS-Go upload "$MANIFEST" "$REMOTE_DIR/"
echo "全部完成. 告诉对方下载 $REMOTE_DIR 下所有 *.gpg 和 manifest.sha256, 放同一目录, 跑 merge.sh"
