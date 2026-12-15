# ts-tools

给"临时 Linux 沙箱 ⇄ 通过 Tailscale 连接的远程机器"这类工作流准备的两件工具：

| 工具 | 作用 |
|---|---|
| `setup.sh` | 一键初始化沙箱：dummy0 网卡 → 安装/启动 tailscaled → `tailscale up` → SSH 包装命令 → 读取/创建目标机的 `agents.md` / `todo.md` → （可选）GitHub token、启动 xfer |
| `xfer` | 经 cloudflared 隧道的文件传输（Tailscale 走 DERP 中继时 scp 很慢/会卡）：分块并行、断点续传、sha256 校验，零依赖 Node ≥ 18 |

> **仓库里不含任何密钥。** 所有 key / 密码都作为 `setup.sh` 的参数（或环境变量）传入。

## 快速开始

```bash
curl -fsSL https://github.com/hyarto/ts-tools/releases/latest/download/setup.sh -o setup.sh
bash setup.sh \
  --ts-key  tskey-auth-xxxxxxxx \
  --host    100.x.y.z \
  --user    myuser \
  --pass    'ssh-password' \
  [--gh-token ghp_xxx] [--xfer]
source ~/.ts-tools/env.sh
```

等价的环境变量：`TS_AUTHKEY` `SSH_HOST` `SSH_USER` `SSH_PASS` `GH_TOKEN`。

> 命令行参数会出现在 `ps` 里；在共享机器上请用环境变量传入。

### 参数

| 参数 | 环境变量 | 说明 |
|---|---|---|
| `--ts-key` | `TS_AUTHKEY` | Tailscale auth key（已登录时可省略） |
| `--host` / `--user` / `--pass` | `SSH_HOST` / `SSH_USER` / `SSH_PASS` | 目标机 SSH 信息 |
| `--gh-token` | `GH_TOKEN` | 可选；配置 `git` credential helper（和已安装的 `gh`） |
| `--remote-dir` | `REMOTE_DIR` | 目标机项目目录（相对 `$HOME`），默认 `project` |
| `--hostname` | `TS_HOSTNAME` | 本机在 tailnet 中的名字，默认 `sandbox-<随机>` |
| `--dummy-ip` | `DUMMY_IP` | dummy0 地址，默认 `10.255.255.1` |
| `--xfer` | `SETUP_XFER=1` | 同时在目标机启动 xfer，把 URL+PSK 写入 `~/.xfer.json` |
| `--userspace` | | 强制 tailscaled userspace 模式（无 `/dev/net/tun` 时自动启用，SSH 走 `tailscale nc`） |
| `--no-docs` | | 不读取/创建 `agents.md`、`todo.md` |
| `--home` | `TS_TOOLS_HOME` | 安装目录，默认 `~/.ts-tools` |

凭据保存在 `~/.ts-tools/env`（权限 600）。**同一沙箱再次运行 `bash setup.sh`（不带参数）会复用已保存的凭据**。

### 为什么需要 dummy0

沙箱的 `eth0` 往往只有链路本地地址（`169.254.x.x`），Tailscale 会认为"没有可用 IPv4"而暂停登录。`setup.sh` 先建 `dummy0` 并加一个私网地址，再登录。

## 安装后可用的命令（`~/.ts-tools/bin`）

```bash
rssh 'ls ~/project'                 # 在目标机执行命令（目标机若是 zsh，复杂脚本用 rssh 'bash -s' <<'X' … X）
rscp put local.txt project/         # 小文件走 scp
rscp get project/a.txt ./a.txt
xfer-up [--restart]                 # 取得/启动目标机 xfer 会话 → ~/.xfer.json
xfer put <文件|目录> [远程路径]
xfer get <远程路径> [本地路径]
xfer ls [目录] | rm <路径> | sha <路径>
```

## xfer 说明

- 目标机上 `$REMOTE_DIR/xfer/start.sh` 启动 `server.mjs`（随机 PSK）+ cloudflared quick tunnel，输出 `XFER_URL` / `XFER_PSK`。目标机缺少 xfer 目录时，`xfer-up` 会自动上传服务端文件；缺少 `cloudflared` 时 `start.sh` 会自动下载（macOS/Linux, arm64/amd64）。
- 默认 `--protocol http2`（有代理软件的机器上 QUIC 入站几乎不通）；quick tunnel 短时间多次创建会 429，`start.sh` 自带退避重试。
- 选项：`--chunk-mb 4 --parallel 4 --no-verify`；配置优先级：`--url/--psk` > `XFER_URL/XFER_PSK` > `~/.xfer.json`。
- 安全：Bearer PSK（192 bit、`timingSafeEqual`），失败延迟 + IP 锁定，路径限制在 root 内。用完执行 `./stop.sh`。

## Release 内容

`setup.sh` · `xfer.mjs`（客户端）· `server.mjs` `start.sh` `stop.sh`（目标机服务端）· `ts-tools.tgz`（全部打包）

## 让下一个对话"不丢记忆"

在目标机项目目录维护 `agents.md`（环境/连接/踩坑/进度）与 `todo.md`；`setup.sh` 末尾会把它们打印出来，新对话一开始就能接上。**不要把密钥写进这两个文件。**
