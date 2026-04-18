#!/usr/bin/env bash
# upload.sh — 把大文件分 2G 块, GPG 加密, 上传百度盘.
# 架构: producer + consumer 两个异步进程, 通过 WORK_DIR 共享状态.
#   producer: 按序 dd → gpg, 算 md5/sha256 并保存; 缓冲区上限 BUF_SIZE 块.
#   consumer: 按序读已加密块, 上传前比 md5 (相同跳过, 不同删后传, 没有直接传),
#             上传后再比 md5; 失败等随机 10–30s 重传.
# 中断后重跑自动续传 (依赖 .uploaded / .local_md5 / manifest.sha256 / 残留 .gpg).
set -euo pipefail

# ========== 改这里 ==========
SOURCE_FILE="/absolute/path/to/bigfile"        # 大文件绝对路径
REMOTE_DIR="/bigfile_backup"                   # 百度盘目标目录
RECIPIENT="recipient@example.com"              # 对方 GPG 公钥 UID / key-id / email
WORK_DIR="$(dirname "$SOURCE_FILE")/.chunks"   # 本地临时块目录
CHUNK_SIZE_MB=2048
BUF_SIZE=5                                     # 缓冲区: 同时存在多少加密块 (峰值磁盘 ≈ BUF_SIZE × 2G)
# ============================

BASENAME=$(basename "$SOURCE_FILE")
CHUNK_BYTES=$((CHUNK_SIZE_MB * 1024 * 1024))
STATE_FILE="$WORK_DIR/.uploaded"
MANIFEST="$WORK_DIR/manifest.sha256"
LOCAL_MD5="$WORK_DIR/.local_md5"

mkdir -p "$WORK_DIR"
touch "$STATE_FILE" "$MANIFEST" "$LOCAL_MD5"

[[ -r "$SOURCE_FILE" ]] || { echo "源文件不可读: $SOURCE_FILE" >&2; exit 1; }
command -v BaiduPCS-Go >/dev/null || { echo "缺 BaiduPCS-Go" >&2; exit 1; }
command -v gpg >/dev/null         || { echo "缺 gpg" >&2; exit 1; }
gpg --list-keys "$RECIPIENT" >/dev/null 2>&1 || { echo "本地无 $RECIPIENT 公钥" >&2; exit 1; }

FILE_SIZE=$(stat -c%s "$SOURCE_FILE")
TOTAL=$(( (FILE_SIZE + CHUNK_BYTES - 1) / CHUNK_BYTES ))
echo "源文件 $FILE_SIZE 字节, 共 $TOTAL 块, 缓冲 $BUF_SIZE 块 (≈ $((BUF_SIZE * CHUNK_SIZE_MB / 1024))G)"

BaiduPCS-Go mkdir "$REMOTE_DIR" >/dev/null 2>&1 || true

# ---------- 工具函数 ----------
chunk_name()     { printf '%s.part%05d.gpg' "$BASENAME" "$1"; }
get_local_md5()  { awk -v n="$1" '$2==n {print $1; exit}' "$LOCAL_MD5"; }
get_remote_md5() {
    BaiduPCS-Go meta "$REMOTE_DIR/$1" 2>/dev/null \
        | grep -oiE '\b[a-f0-9]{32}\b' | head -1 || true
}
upsert_line() {  # $1=file $2=hash $3=name; 同名行替换, 否则追加
    local file="$1" hash="$2" name="$3"
    grep -v "  $name\$" "$file" > "$file.tmp" 2>/dev/null || true
    mv -f "$file.tmp" "$file" 2>/dev/null || true
    echo "$hash  $name" >> "$file"
}
is_done()   { grep -qx "$1" "$STATE_FILE"; }
mark_done() { is_done "$1" || echo "$1" >> "$STATE_FILE"; }

# ---------- 启动前对账 ----------
# 远程 md5 必须等于本地保存的 md5 才算数. 没有本地 md5 记录的远程块视为不可信, 待重传.
echo "拉取远程文件列表..."
if ! raw_ls=$(BaiduPCS-Go ls "$REMOTE_DIR" 2>&1); then
    echo "获取远程列表失败:" >&2
    echo "$raw_ls" | tail -5 >&2
    exit 1
fi
remote_names=$(echo "$raw_ls" | awk '{print $NF}')

: > "$STATE_FILE"
verified=0
for ((i=1; i<=TOTAL; i++)); do
    n=$(chunk_name "$i")
    echo "$remote_names" | grep -qxF "$n" || continue
    lmd5=$(get_local_md5 "$n")
    [[ -z "$lmd5" ]] && continue
    rmd5=$(get_remote_md5 "$n")
    if [[ -n "$rmd5" && "$lmd5" == "$rmd5" ]]; then
        mark_done "$n"
        verified=$((verified+1))
    fi
done
echo "对账完成: 已验证 $verified/$TOTAL 块, 待处理 $((TOTAL - verified)) 块"

# ---------- Producer ----------
producer() {
    local i n p md5 sha actual saved pending
    for ((i=1; i<=TOTAL; i++)); do
        n=$(chunk_name "$i")
        p="$WORK_DIR/$n"
        is_done "$n" && continue

        # 缓冲区满则等
        while :; do
            pending=$(find "$WORK_DIR" -maxdepth 1 -name "${BASENAME}.part*.gpg" 2>/dev/null | wc -l)
            (( pending < BUF_SIZE )) && break
            sleep 2
        done

        # 已有块: md5 对得上才复用, 不然当成残破文件重新加密
        local need_encrypt=true
        if [[ -s "$p" ]]; then
            actual=$(md5sum "$p" | awk '{print $1}')
            saved=$(get_local_md5 "$n")
            if [[ -n "$saved" && "$actual" == "$saved" ]]; then
                echo "[P] $n 复用已加密块 ($i/$TOTAL)"
                need_encrypt=false
            else
                echo "[P] $n 残破或 md5 不一致, 重新加密"
                rm -f "$p"
            fi
        fi

        if $need_encrypt; then
            echo "[P] $n 加密 ($i/$TOTAL)"
            dd if="$SOURCE_FILE" bs=4M iflag=fullblock,skip_bytes,count_bytes \
               skip=$(( (i-1) * CHUNK_BYTES )) count=$CHUNK_BYTES status=none \
               | gpg --batch --yes --trust-model always --encrypt -r "$RECIPIENT" --output "$p"
            md5=$(md5sum "$p" | awk '{print $1}')
            sha=$(sha256sum "$p" | awk '{print $1}')
            upsert_line "$MANIFEST"  "$sha" "$n"
            upsert_line "$LOCAL_MD5" "$md5" "$n"
        fi
    done
    echo "[P] 全部加密完成"
}

# ---------- Consumer ----------
consumer() {
    local i n p lmd5 rmd5 check wait_s
    for ((i=1; i<=TOTAL; i++)); do
        n=$(chunk_name "$i")
        p="$WORK_DIR/$n"
        if is_done "$n"; then
            echo "[C] $n 跳过 (已上传)"
            continue
        fi

        # 等 producer 把这一块准备好 (.gpg 文件 + .local_md5 写入)
        while :; do
            if [[ -s "$p" ]] && [[ -n "$(get_local_md5 "$n")" ]]; then
                break
            fi
            if ! kill -0 "$PROD_PID" 2>/dev/null; then
                echo "[C] producer 已退出但 $n 未准备好, 终止" >&2
                exit 1
            fi
            sleep 2
        done
        lmd5=$(get_local_md5 "$n")

        # 上传前: 看远程已有什么
        rmd5=$(get_remote_md5 "$n")
        if [[ -n "$rmd5" && "$rmd5" == "$lmd5" ]]; then
            echo "[C] $n 远程已存在且 md5 一致, 不上传 ($i/$TOTAL)"
            mark_done "$n"
            rm -f "$p"
            continue
        fi
        if [[ -n "$rmd5" ]]; then
            echo "[C] $n 远程存在但 md5 不一致, 删除"
            BaiduPCS-Go rm "$REMOTE_DIR/$n" >/dev/null 2>&1 || true
        fi

        # 上传 + 上传后 md5 校验, 不通过随机 10–30s 后重传
        while :; do
            echo "[C] $n 上传 ($i/$TOTAL)"
            BaiduPCS-Go upload "$p" "$REMOTE_DIR/" || true
            check=$(get_remote_md5 "$n")
            if [[ -n "$check" && "$check" == "$lmd5" ]]; then
                echo "[C] $n 上传成功"
                break
            fi
            wait_s=$(( RANDOM % 21 + 10 ))
            echo "[C] $n 上传后 md5 不匹配 (期望 ${lmd5:0:8}, 远程 ${check:0:8}), ${wait_s}s 后重传" >&2
            BaiduPCS-Go rm "$REMOTE_DIR/$n" >/dev/null 2>&1 || true
            sleep "$wait_s"
        done
        mark_done "$n"
        rm -f "$p"
    done
    echo "[C] 全部上传完成"
}

# ---------- 主流程 ----------
producer &
PROD_PID=$!
trap 'kill "$PROD_PID" 2>/dev/null || true' EXIT INT TERM

consumer

wait "$PROD_PID" 2>/dev/null || true
trap - EXIT INT TERM

echo "上传 manifest.sha256..."
attempt=0
until BaiduPCS-Go upload "$MANIFEST" "$REMOTE_DIR/"; do
    attempt=$((attempt+1))
    [ $attempt -ge 5 ] && { echo "manifest 上传失败 5 次, 退出" >&2; exit 1; }
    sleep $(( RANDOM % 21 + 10 ))
done

echo "全部完成. 告诉对方在 $REMOTE_DIR 下载所有 *.gpg 和 manifest.sha256, 跑 download.sh 或 merge.sh"
