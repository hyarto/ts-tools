#!/bin/bash
cd "$(dirname "$0")"
for f in tunnel.pid server.pid; do
  [ -f "$f" ] && kill "$(cat $f)" 2>/dev/null && echo "stopped $f"
  rm -f "$f"
done
rm -f session.json
