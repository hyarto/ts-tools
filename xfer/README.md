# xfer — cloudflared tunnel + 随机 PSK 文件传输

目标机上跑 `server.mjs`（零依赖 Node）+ `cloudflared quick tunnel`；任意机器用 `xfer.mjs` 上传/下载。
Tailscale 走 DERP 中继时 scp 又慢又会卡，隧道更稳。

## 服务端（目标机）
    ./start.sh [--root DIR]   # 输出 XFER_URL / XFER_PSK，并写入 session.json(600)
    ./stop.sh
- 每次启动 PSK 随机、URL 随机（trycloudflare）。短时间重复创建会被限流(429)，start.sh 会退避重试。
- 默认 `--protocol http2`（`XFER_PROTOCOL=quic` 可改）。缺 cloudflared 会自动下载到 `bin/`。
- 文件根目录默认 `./box`；路径严格限制在根目录内。

## 客户端（Node >= 18，单文件）
    export XFER_URL=https://xxx.trycloudflare.com XFER_PSK=...   # 或 ~/.xfer.json {"url","psk"}
    node xfer.mjs ls [dir]
    node xfer.mjs put <文件|目录> [远程路径]   # 4MB 分块 x4 并行，重试，断点续传，sha256 校验
    node xfer.mjs get <远程路径> [本地路径]    # Range 分块并行下载 + sha256 校验
    node xfer.mjs rm|sha <远程路径>
选项: `--chunk-mb 4 --parallel 4 --no-verify`

## 踩坑
1. cloudflared 默认 QUIC 在有代理软件(Clash/V2rayU)的机器上入站几乎不通 → 用 http2。
2. quick tunnel 短时间多次创建会 429。
3. 新 URL 的 DNS 需要等 ~10s。
4. tunnel.log 含二进制字符，grep 要加 `-a`。
5. 不要用 `pkill -f xfer.mjs`（会杀掉自己的 shell）。
