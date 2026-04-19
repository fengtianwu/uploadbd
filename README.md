# uploadbd

把大文件分块, GPG 加密, 上传百度盘; 对方下载后校验合并还原. 适合备份单个大文件 (GB~TB 级) 到不受信任的云盘.

## 工作流

1. 发送方: `upload.sh` 按 2G 分块 → GPG 公钥加密 → 上传百度盘, 同时生成 `manifest.sha256`.
2. 接收方: `download.sh` 从百度盘拉全部块 → 校验 SHA256 → GPG 私钥解密合并.

内容安全由 GPG 保证; 完整性由 `manifest.sha256` 端到端校验. 百度盘只看到不透明的 `*.gpg` 块.

## 前置

- `BaiduPCS-Go` (发送/接收方, 已登录各自账号)
- `gpg` (发送方导入接收方公钥; 接收方持有对应私钥)

## 发送方

```sh
./upload.sh <source_file> <remote_dir> <recipient> [chunk_size_mb] [buf_size]
```

- `source_file` 大文件绝对路径
- `remote_dir` 百度盘目标目录 (不存在会自动创建)
- `recipient` 对方 GPG 公钥 UID / key-id / email
- `chunk_size_mb` 分块大小 MB, 默认 2048
- `buf_size` 缓冲区块数 (峰值磁盘 ≈ `buf_size × chunk_size`), 默认 5

例:

```sh
./upload.sh /data/bigfile.tar /bigfile_backup recipient@example.com
```

架构: producer + consumer 异步. producer 按序 `dd → gpg`, 写满 `BUF_SIZE` 块就等; consumer 按序上传, 上传前后都比 size (百度大文件 md5 非标准, 不用). 上传失败随机 10–30s 重试.

中断后重跑同命令即可续传: 远程已存在且 size 匹配的块跳过, 残破块重新加密上传. 状态文件在 `<source_file_dir>/.chunks/` 下.

## 接收方

两种方式, 任选:

### A. `download.sh` — 一条龙

```sh
bash download.sh <百度盘目录> <输出文件路径>
# 例: bash download.sh /bigfile_backup ./bigfile.tar
```

自动下载 + 校验 + 解密合并. 中断重跑自动续传.

### B. `merge.sh` — 已经手动下载好所有块

把所有 `*.part*.gpg` 和 `manifest.sha256` 放到同一目录, 在该目录下:

```sh
bash merge.sh <输出文件路径>
```

## 注意

- 发送方 `WORK_DIR` 默认在 `<source_file>` 同级的 `.chunks/` 下, 需要足够空间放 `buf_size × chunk_size` 的加密块 + 状态文件.
- `manifest.sha256` 在全部块上传成功后才上传; 接收方必须拿到它才能校验.
- 分块顺序编号 (`part00001.gpg` 起), 合并按文件名排序, 不要手动改名.
