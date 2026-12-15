#!/usr/bin/env bash
# ts-tools setup —— 一条命令在（全新的）Linux 沙箱里完成:
#   1) dummy0 网卡 + 私网 IPv4（否则 tailscale 认为没有 IPv4 而暂停登录）
#   2) 安装并启动 tailscaled（无 systemd / 无 TUN 时自动降级为 userspace 模式）
#   3) tailscale up --authkey
#   4) 安装 sshpass；生成 rssh / rscp / xfer / xfer-up 包装命令（凭据存 ~/.ts-tools/env, 权限 600）
#   5) SSH 到目标机，打印（不存在则创建）agents.md / todo.md
#   6) （可选）配置 GitHub token、启动 xfer 文件传输并写入 ~/.xfer.json
#
# 所有密钥都通过参数或环境变量传入，仓库里不含任何凭据。
#
# 用法:
#   bash setup.sh --ts-key tskey-auth-xxx --host 100.x.y.z --user me --pass 'pw' [选项]
#   TS_AUTHKEY=... SSH_HOST=... SSH_USER=... SSH_PASS=... bash setup.sh
#
# 选项（对应的环境变量）:
#   --ts-key KEY        Tailscale auth key                (TS_AUTHKEY)
#   --host HOST         目标机 Tailscale IP / 主机名      (SSH_HOST)
#   --user USER         目标机 SSH 用户                   (SSH_USER)
#   --pass PASS         目标机 SSH 密码                   (SSH_PASS)
#   --gh-token TOKEN    GitHub token (可选, 配置 git/gh)  (GH_TOKEN)
#   --remote-dir DIR    目标机上的项目目录, 默认 ~/project (REMOTE_DIR)
#   --hostname NAME     本机在 tailnet 里的名字, 默认 sandbox-<随机>  (TS_HOSTNAME)
#   --dummy-ip IP       dummy0 地址, 默认 10.255.255.1    (DUMMY_IP)
#   --xfer              同时启动目标机 xfer 服务并保存 URL+PSK  (SETUP_XFER=1)
#   --userspace         强制 tailscaled userspace 网络模式
#   --no-docs           不读取/创建 agents.md、todo.md
#   --home DIR          安装目录, 默认 ~/.ts-tools        (TS_TOOLS_HOME)
#   --repo OWNER/REPO   下载 xfer.mjs 的发布仓库, 默认 hyarto/ts-tools
#   -h, --help
set -uo pipefail

REPO="${TS_TOOLS_REPO:-hyarto/ts-tools}"
TS_AUTHKEY="${TS_AUTHKEY:-}"; SSH_HOST="${SSH_HOST:-}"; SSH_USER="${SSH_USER:-}"; SSH_PASS="${SSH_PASS:-}"
GH_TOKEN="${GH_TOKEN:-}"; REMOTE_DIR="${REMOTE_DIR:-project}"; TS_HOSTNAME="${TS_HOSTNAME:-}"
DUMMY_IP="${DUMMY_IP:-10.255.255.1}"; SETUP_XFER="${SETUP_XFER:-0}"; FORCE_USERSPACE=0; DOCS=1
TS_TOOLS_HOME="${TS_TOOLS_HOME:-$HOME/.ts-tools}"

usage() { sed -n '2,/^set -uo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }
while [ $# -gt 0 ]; do
  case "$1" in
    --ts-key) TS_AUTHKEY="$2"; shift 2 ;;
    --host) SSH_HOST="$2"; shift 2 ;;
    --user) SSH_USER="$2"; shift 2 ;;
    --pass) SSH_PASS="$2"; shift 2 ;;
    --gh-token) GH_TOKEN="$2"; shift 2 ;;
    --remote-dir) REMOTE_DIR="$2"; shift 2 ;;
    --hostname) TS_HOSTNAME="$2"; shift 2 ;;
    --dummy-ip) DUMMY_IP="$2"; shift 2 ;;
    --home) TS_TOOLS_HOME="$2"; shift 2 ;;
    --repo) REPO="$2"; shift 2 ;;
    --xfer) SETUP_XFER=1; shift ;;
    --userspace) FORCE_USERSPACE=1; shift ;;
    --no-docs) DOCS=0; shift ;;
    -h|--help) usage 0 ;;
    *) echo "未知参数: $1" >&2; usage 1 ;;
  esac
done
# 复用上次保存的凭据（重复运行 / 新对话只想重连时不必再传参）
if [ -f "$TS_TOOLS_HOME/env" ]; then
  _s() { ( . "$TS_TOOLS_HOME/env" 2>/dev/null; eval "printf '%s' \"\${$1:-}\"" ); }
  [ -z "$SSH_HOST" ] && SSH_HOST="$(_s SSH_HOST)"
  [ -z "$SSH_USER" ] && SSH_USER="$(_s SSH_USER)"
  [ -z "$SSH_PASS" ] && SSH_PASS="$(_s SSH_PASS)"
  [ -z "$GH_TOKEN" ] && GH_TOKEN="$(_s GH_TOKEN)"
fi
[ -z "$TS_HOSTNAME" ] && TS_HOSTNAME="sandbox-$(head -c4 /dev/urandom | od -An -tx1 | tr -d ' \n')"
REMOTE_DIR="${REMOTE_DIR#\~/}"   # 统一为相对 $HOME 的路径（目标机 zsh/bash 通用）

say()  { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
ok()   { printf '  \033[32m✓\033[0m %s\n' "$*"; }
warn() { printf '  \033[33m! %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }
export PATH="$PATH:/usr/sbin:/sbin:/usr/local/sbin"
SUDO=""; [ "$(id -u)" -ne 0 ] && SUDO="sudo"
_SRC="${BASH_SOURCE[0]:-}"; SELF_DIR="$(cd "$(dirname "${_SRC:-.}")" 2>/dev/null && pwd || echo .)"
TS_SOCK=/run/tailscale/tailscaled.sock
TS="tailscale --socket=$TS_SOCK"
mkdir -p "$TS_TOOLS_HOME/bin"; chmod 700 "$TS_TOOLS_HOME"

# ---------------------------------------------------------------- 1. dummy0
say "1/6 dummy0 + 私网 IPv4 ($DUMMY_IP)"
if command -v ip >/dev/null; then
  $SUDO ip link show dummy0 >/dev/null 2>&1 || $SUDO ip link add dummy0 type dummy 2>/dev/null || warn "无法创建 dummy0（可能无权限）"
  if $SUDO ip link show dummy0 >/dev/null 2>&1; then
    $SUDO ip -4 addr show dev dummy0 | grep -q "inet " || $SUDO ip addr add "$DUMMY_IP/24" dev dummy0
    $SUDO ip link set dummy0 up
    ok "dummy0: $(ip -4 -br addr show dummy0 | awk '{print $3}')"
  fi
else warn "没有 ip 命令, 跳过 dummy0"; fi

# ---------------------------------------------------------------- 2. tailscale
say "2/6 tailscale 安装 / 启动"
install_ts_static() {
  local arch; case "$(uname -m)" in x86_64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) return 1 ;; esac
  local f; f="$(curl -fsSL https://pkgs.tailscale.com/stable/ | grep -o "tailscale_[0-9.]*_${arch}.tgz" | head -1)" || return 1
  [ -n "$f" ] || return 1
  local d="$TS_TOOLS_HOME/tailscale-static"; mkdir -p "$d"
  curl -fsSL "https://pkgs.tailscale.com/stable/$f" | tar -xz -C "$d" --strip-components=1 || return 1
  $SUDO install -m755 "$d/tailscale" "$d/tailscaled" /usr/local/bin/
}
if ! command -v tailscaled >/dev/null; then
  echo "  安装 tailscale ..."
  if ! (curl -fsSL https://tailscale.com/install.sh | $SUDO sh >"$TS_TOOLS_HOME/ts-install.log" 2>&1) || ! command -v tailscaled >/dev/null; then
    warn "官方安装脚本失败 (见 $TS_TOOLS_HOME/ts-install.log), 改用静态包"
    install_ts_static || die "tailscale 安装失败"
  fi
fi
ok "tailscale $(tailscale version 2>/dev/null | head -1)"

USERSPACE=0
if [ "$FORCE_USERSPACE" = 1 ] || ! $SUDO test -c /dev/net/tun 2>/dev/null; then USERSPACE=1; fi
if ! $TS status >/dev/null 2>&1 && ! $TS status 2>&1 | grep -qi "logged out\|Stopped\|NeedsLogin"; then
  $SUDO mkdir -p /var/lib/tailscale /run/tailscale
  TSD_ARGS="--state=/var/lib/tailscale/tailscaled.state --socket=$TS_SOCK"
  [ "$USERSPACE" = 1 ] && TSD_ARGS="$TSD_ARGS --tun=userspace-networking"
  echo "  启动 tailscaled ($([ $USERSPACE = 1 ] && echo userspace || echo tun))"
  $SUDO sh -c "nohup tailscaled $TSD_ARGS >$TS_TOOLS_HOME/tailscaled.log 2>&1 &"
  for _ in $(seq 1 20); do $TS status >/dev/null 2>&1 && break; $TS status 2>&1 | grep -qi "logged out\|Stopped\|NeedsLogin" && break; sleep 0.5; done
fi
# 已经在 userspace 模式下运行的情况
pgrep -af tailscaled 2>/dev/null | grep -q userspace-networking && USERSPACE=1

# ---------------------------------------------------------------- 3. up
say "3/6 tailscale up"
if $TS ip -4 >/dev/null 2>&1 && [ -n "$($TS ip -4 2>/dev/null)" ]; then
  ok "已在线: $($TS ip -4 | head -1)"
else
  [ -n "$TS_AUTHKEY" ] || die "未登录且未提供 --ts-key / TS_AUTHKEY"
  $SUDO $TS up --authkey="$TS_AUTHKEY" --hostname="$TS_HOSTNAME" --accept-dns=false --timeout=60s \
    || warn "tailscale up 返回非 0（检查 key 是否过期/已被使用, 以及 dummy0 是否有 IPv4）"
  for _ in $(seq 1 20); do [ -n "$($TS ip -4 2>/dev/null)" ] && break; sleep 1; done
  [ -n "$($TS ip -4 2>/dev/null)" ] || die "tailscale 未获得 IP, 日志: $TS_TOOLS_HOME/tailscaled.log"
  ok "已登录: $($TS ip -4 | head -1) ($TS_HOSTNAME)"
fi

# ---------------------------------------------------------------- 4. ssh tools
say "4/6 SSH 工具 (sshpass / rssh / rscp / xfer)"
if ! command -v sshpass >/dev/null; then
  ($SUDO apt-get install -y sshpass >/dev/null 2>&1 || $SUDO apk add sshpass >/dev/null 2>&1 || $SUDO yum install -y sshpass >/dev/null 2>&1) || true
fi
command -v sshpass >/dev/null && ok "sshpass 已就绪" || warn "没有 sshpass, 回退到 SSH_ASKPASS"

ENVF="$TS_TOOLS_HOME/env"
umask 077
{
  echo "# 由 ts-tools setup.sh 生成 (权限 600, 含凭据, 不要提交)"
  printf 'SSH_HOST=%q\nSSH_USER=%q\nSSH_PASS=%q\n' "$SSH_HOST" "$SSH_USER" "$SSH_PASS"
  printf 'REMOTE_DIR=%q\nTS_SOCK=%q\nTS_USERSPACE=%q\nTS_TOOLS_REPO=%q\n' "$REMOTE_DIR" "$TS_SOCK" "$USERSPACE" "$REPO"
  [ -n "$GH_TOKEN" ] && printf 'GH_TOKEN=%q\n'  "$GH_TOKEN"
} > "$ENVF.new"
mv "$ENVF.new" "$ENVF"
chmod 600 "$ENVF"
umask 022

# --- 公共库 ---
cat > "$TS_TOOLS_HOME/lib.sh" <<'EOF'
# shellcheck shell=bash
. "${TS_TOOLS_HOME:-$HOME/.ts-tools}/env"
SSH_OPTS=(-o StrictHostKeyChecking=accept-new -o ServerAliveInterval=15 -o ServerAliveCountMax=8 -o ConnectTimeout=30 -o LogLevel=ERROR)
if [ "${TS_USERSPACE:-0}" = 1 ]; then
  SSH_OPTS+=(-o "ProxyCommand=tailscale --socket=${TS_SOCK:-/run/tailscale/tailscaled.sock} nc %h %p")
fi
ts_ssh_wrap() {  # ts_ssh_wrap <ssh|scp> args...
  local bin="$1"; shift
  if command -v sshpass >/dev/null; then
    SSHPASS="$SSH_PASS" exec sshpass -e "$bin" "${SSH_OPTS[@]}" "$@"
  else
    local ap; ap="$(mktemp "${TS_TOOLS_HOME:-$HOME/.ts-tools}/askpass.XXXXXX")"; chmod 700 "$ap"
    printf '#!/bin/sh\necho "$SSH_PASS"\n' > "$ap"; trap 'rm -f "$ap"' EXIT
    SSH_PASS="$SSH_PASS" SSH_ASKPASS="$ap" SSH_ASKPASS_REQUIRE=force DISPLAY=:0 "$bin" "${SSH_OPTS[@]}" -o PreferredAuthentications=password,keyboard-interactive "$@"
  fi
}
EOF

# --- rssh ---
cat > "$TS_TOOLS_HOME/bin/rssh" <<'EOF'
#!/usr/bin/env bash
# rssh '<命令>'      在目标机执行命令 (无参数则交互 shell)
# 目标机默认 shell 可能是 zsh; 复杂脚本用: rssh 'bash -s' <<'X' ... X
. "${TS_TOOLS_HOME:-$HOME/.ts-tools}/lib.sh"
ts_ssh_wrap ssh "$SSH_USER@$SSH_HOST" "$@"
EOF
# --- rscp ---
cat > "$TS_TOOLS_HOME/bin/rscp" <<'EOF'
#!/usr/bin/env bash
# rscp [-r] put <本地> <远程(相对 $HOME 或绝对)>   |   rscp [-r] get <远程> <本地>
# 注意: Tailscale DERP 中继下 scp 很慢, 大文件请用 xfer。
. "${TS_TOOLS_HOME:-$HOME/.ts-tools}/lib.sh"
R=""; [ "${1:-}" = "-r" ] && { R="-r"; shift; }
case "${1:-}" in
  put) ts_ssh_wrap scp $R "$2" "$SSH_USER@$SSH_HOST:$3" ;;
  get) ts_ssh_wrap scp $R "$SSH_USER@$SSH_HOST:$2" "$3" ;;
  *) echo "用法: rscp [-r] put <本地> <远程> | rscp [-r] get <远程> <本地>" >&2; exit 1 ;;
esac
EOF
# --- xfer-up : 在目标机启动/读取 xfer 会话并写 ~/.xfer.json ---
cat > "$TS_TOOLS_HOME/bin/xfer-up" <<'EOF'
#!/usr/bin/env bash
# xfer-up [--restart]   取得 (必要时启动) 目标机 xfer 的 URL+PSK, 写入 ~/.xfer.json
# 目标机上 xfer 目录: $REMOTE_DIR/xfer (不存在会自动从 ts-tools 上传 server.mjs/start.sh/stop.sh)
. "${TS_TOOLS_HOME:-$HOME/.ts-tools}/lib.sh"
H="${TS_TOOLS_HOME:-$HOME/.ts-tools}"; RD="$REMOTE_DIR/xfer"
RS="$H/bin/rssh"
if ! "$RS" "test -f $RD/start.sh"; then
  echo "目标机缺少 $RD, 上传服务端 ..." >&2
  "$RS" "mkdir -p $RD"
  for f in server.mjs start.sh stop.sh; do "$H/bin/rscp" put "$H/xfer/$f" "$RD/$f" || exit 1; done
  "$RS" "chmod +x $RD/start.sh $RD/stop.sh"
fi
J=""
if [ "${1:-}" != "--restart" ]; then J="$("$RS" "cat $RD/session.json 2>/dev/null")"; fi
if [ -n "$J" ]; then
  URL="$(printf '%s' "$J" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>console.log(JSON.parse(s).url))')"
  curl -fsS --max-time 15 "$URL/healthz" >/dev/null 2>&1 || { echo "会话已失效, 重启 ..." >&2; J=""; }
fi
if [ -z "$J" ]; then
  OUT="$("$RS" "cd $RD && ./start.sh" 2>&1)"; echo "$OUT" >&2
  U="$(printf '%s\n' "$OUT" | sed -n 's/^XFER_URL=//p' | tail -1)"; P="$(printf '%s\n' "$OUT" | sed -n 's/^XFER_PSK=//p' | tail -1)"
  [ -n "$U" ] && [ -n "$P" ] || { echo "xfer 启动失败" >&2; exit 1; }
  J="{\"url\":\"$U\",\"psk\":\"$P\"}"
fi
( umask 077; printf '%s\n' "$J" > "$HOME/.xfer.json" )
echo "已写入 ~/.xfer.json: $(printf '%s' "$J" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>console.log(JSON.parse(s).url))')"
EOF
# --- xfer 客户端 ---
mkdir -p "$TS_TOOLS_HOME/xfer"
for f in xfer.mjs server.mjs start.sh stop.sh; do
  if [ -f "$SELF_DIR/xfer/$f" ]; then cp "$SELF_DIR/xfer/$f" "$TS_TOOLS_HOME/xfer/$f"
  else curl -fsSL "https://github.com/$REPO/releases/latest/download/$f" -o "$TS_TOOLS_HOME/xfer/$f" || warn "下载 $f 失败"; fi
done
chmod +x "$TS_TOOLS_HOME"/xfer/*.sh 2>/dev/null
cat > "$TS_TOOLS_HOME/bin/xfer" <<'EOF'
#!/usr/bin/env bash
# xfer ls|put|get|rm|sha ...   (配置: ~/.xfer.json, 由 xfer-up 生成)
exec node "${TS_TOOLS_HOME:-$HOME/.ts-tools}/xfer/xfer.mjs" "$@"
EOF
chmod +x "$TS_TOOLS_HOME"/bin/*
cat > "$TS_TOOLS_HOME/env.sh" <<EOF
export TS_TOOLS_HOME="$TS_TOOLS_HOME"
export PATH="$TS_TOOLS_HOME/bin:\$PATH"
EOF
export TS_TOOLS_HOME PATH="$TS_TOOLS_HOME/bin:$PATH"
# 方便后续对话: 常见 PATH 目录里放软链
for d in "$HOME/.local/bin" "$HOME/bin"; do
  if [ -d "$d" ] && [[ ":$PATH:" == *":$d:"* ]]; then for t in rssh rscp xfer xfer-up; do ln -sf "$TS_TOOLS_HOME/bin/$t" "$d/$t"; done; fi
done
ok "已安装到 $TS_TOOLS_HOME/bin  (source $TS_TOOLS_HOME/env.sh 加入 PATH)"

# ---------------------------------------------------------------- GitHub (可选)
if [ -n "$GH_TOKEN" ]; then
  cat > "$TS_TOOLS_HOME/bin/git-credential-tstools" <<'EOF'
#!/usr/bin/env bash
. "${TS_TOOLS_HOME:-$HOME/.ts-tools}/env"
[ "$1" = get ] && { echo "username=x-access-token"; echo "password=$GH_TOKEN"; }
EOF
  chmod +x "$TS_TOOLS_HOME/bin/git-credential-tstools"
  git config --global credential.https://github.com.helper "$TS_TOOLS_HOME/bin/git-credential-tstools"
  command -v gh >/dev/null && printf '%s' "$GH_TOKEN" | gh auth login --with-token 2>/dev/null
  ok "GitHub token 已配置 (git credential helper$(command -v gh >/dev/null && echo ' + gh'))"
fi

# ---------------------------------------------------------------- 5. connectivity + docs
say "5/6 连接目标机 $SSH_USER@$SSH_HOST"
if [ -z "$SSH_HOST" ] || [ -z "$SSH_USER" ]; then
  warn "未提供 --host/--user, 跳过连接与文档"; DOCS=0
else
  $TS ping -c 2 --timeout 8s "$SSH_HOST" 2>&1 | tail -2 | sed 's/^/  /'
  if OUTV="$("$TS_TOOLS_HOME/bin/rssh" 'echo "$(hostname) | $(uname -sm) | HOME=$HOME"' 2>&1 </dev/null)"; then ok "SSH 成功: $OUTV"
  else warn "SSH 失败: $OUTV"; DOCS=0; fi
fi

if [ "$DOCS" = 1 ]; then
  say "6/6 目标机 agents.md / todo.md ($REMOTE_DIR)"
  "$TS_TOOLS_HOME/bin/rssh" "bash -s" <<REMOTE
cd "\$HOME/$REMOTE_DIR" 2>/dev/null || { mkdir -p "\$HOME/$REMOTE_DIR" && cd "\$HOME/$REMOTE_DIR"; }
if [ ! -f agents.md ]; then
cat > agents.md <<'MD'
# agents.md — 项目交接/记忆文档 (常更新!)

## 环境与连接
- 目标机: (填写) 项目目录 ~/$REMOTE_DIR
- 沙箱每次新对话需重新运行 ts-tools 的 setup.sh (参数: --ts-key --host --user --pass [--gh-token] [--xfer])
- 凭据不要写入本文档, 由用户在对话里提供

## 项目概览
(待补充)

## 进度记录 / 踩坑
(待补充)
MD
echo "[已创建 agents.md 模板]"
fi
if [ ! -f todo.md ]; then
printf '# todo.md\n- [ ] (待补充)\n' > todo.md
echo "[已创建 todo.md 模板]"
fi
echo; echo "################ agents.md ################"; cat agents.md
echo; echo "################ todo.md ################"; cat todo.md
REMOTE
fi

# ---------------------------------------------------------------- xfer
if [ "$SETUP_XFER" = 1 ] && [ -n "$SSH_HOST" ]; then
  say "xfer: 启动目标机传输服务"
  "$TS_TOOLS_HOME/bin/xfer-up" </dev/null && ok "xfer 可用: xfer ls / put / get"
fi

cat <<EOF

────────────────────────────────────────
完成。后续使用:
  source $TS_TOOLS_HOME/env.sh
  rssh 'ls ~/$REMOTE_DIR'        # 在目标机执行命令
  rscp put a.txt $REMOTE_DIR/     # 小文件
  xfer-up && xfer put <文件|目录> [远程路径]   # 大文件 (走 cloudflared 隧道)
  xfer get <远程路径> [本地路径]
────────────────────────────────────────
EOF
