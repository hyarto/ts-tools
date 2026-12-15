#!/bin/bash
# 启动 xfer 服务 + cloudflared quick tunnel（随机 PSK），把地址与 PSK 写到 session.json 并打印。
# 用法: ./start.sh [--root DIR]      停止: ./stop.sh
# 环境变量: XFER_PROTOCOL=http2(默认,穿代理更稳)|quic    XFER_NODE=/path/to/node
cd "$(dirname "$0")"
HERE="$PWD"

# ---- 找 node: $XFER_NODE > PATH > ~/project/.toolchain/node-*/bin ----
if [ -n "$XFER_NODE" ]; then NODE="$XFER_NODE"
elif command -v node >/dev/null 2>&1; then NODE="$(command -v node)"
else NODE="$(ls -d "$HOME"/project/.toolchain/node-*/bin/node "$HOME"/.toolchain/node-*/bin/node 2>/dev/null | tail -1)"; fi
[ -x "$NODE" ] || { echo "找不到 node (可设 XFER_NODE)" >&2; exit 1; }

# ---- 找/下载 cloudflared ----
CF="$HERE/bin/cloudflared"
if [ ! -x "$CF" ]; then
  if command -v cloudflared >/dev/null 2>&1; then CF="$(command -v cloudflared)"
  else
    mkdir -p "$HERE/bin"
    OS="$(uname -s)"; ARCH="$(uname -m)"
    case "$OS-$ARCH" in
      Darwin-arm64) A="cloudflared-darwin-arm64.tgz" ;;
      Darwin-x86_64) A="cloudflared-darwin-amd64.tgz" ;;
      Linux-x86_64) A="cloudflared-linux-amd64" ;;
      Linux-aarch64) A="cloudflared-linux-arm64" ;;
      *) echo "不支持的平台 $OS-$ARCH, 请手动放置 bin/cloudflared" >&2; exit 1 ;;
    esac
    echo "下载 cloudflared ($A) ..." >&2
    U="https://github.com/cloudflare/cloudflared/releases/latest/download/$A"
    if [[ "$A" == *.tgz ]]; then
      curl -fL --retry 3 -o "$HERE/bin/cf.tgz" "$U" && tar -xzf "$HERE/bin/cf.tgz" -C "$HERE/bin" && rm -f "$HERE/bin/cf.tgz"
    else
      curl -fL --retry 3 -o "$HERE/bin/cloudflared" "$U"
    fi
    chmod +x "$HERE/bin/cloudflared"; CF="$HERE/bin/cloudflared"
    [ -x "$CF" ] || { echo "cloudflared 下载失败" >&2; exit 1; }
  fi
fi

./stop.sh >/dev/null 2>&1
rm -f server.log tunnel.log
nohup "$NODE" server.mjs "$@" > server.log 2>&1 &
echo $! > server.pid
for i in $(seq 1 30); do grep -aq listening server.log && break; sleep 0.3; done
read -r PORT PSK < <(grep -a listening server.log | head -1 | "$NODE" -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{const j=JSON.parse(s);console.log(j.port,j.psk)})')
[ -n "$PORT" ] || { echo "server 启动失败:" >&2; cat server.log >&2; exit 1; }

URL=""
for attempt in 1 2 3 4 5 6; do
  rm -f tunnel.log
  nohup "$CF" tunnel --no-autoupdate --protocol "${XFER_PROTOCOL:-http2}" --url "http://127.0.0.1:$PORT" > tunnel.log 2>&1 &
  echo $! > tunnel.pid
  for i in $(seq 1 25); do
    URL=$(grep -ao 'https://[a-z0-9-]*\.trycloudflare\.com' tunnel.log | grep -v api | head -1)
    [ -n "$URL" ] && break
    grep -aq "provisioning failed\|no more connections" tunnel.log && break
    sleep 1
  done
  [ -n "$URL" ] && break
  kill "$(cat tunnel.pid)" 2>/dev/null
  echo "尝试 $attempt 失败: $(grep -a 'failed' tunnel.log | head -1 | cut -c1-120)  — $((attempt*20))s 后重试" >&2
  sleep $((attempt*20))
done
if [ -z "$URL" ]; then echo "tunnel 启动失败" >&2; exit 1; fi
umask 077
printf '{"url":"%s","psk":"%s","port":%s}\n' "$URL" "$PSK" "$PORT" > session.json
echo "XFER_URL=$URL"
echo "XFER_PSK=$PSK"
