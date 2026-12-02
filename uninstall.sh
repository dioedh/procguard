#!/system/bin/sh
# 卸载清理：停监控、解冻所有被冻结进程、删数据目录。不留残留。

MODDIR=${0%/*}
DATA=/data/adb/procguard

# 先解冻，避免被冻结的进程在模块移除后一直挂着
if [ -f "$DATA/state/frozen.list" ]; then
  while read -r fp fe; do
    case "$fp" in ''|*[!0-9]*) continue;; esac
    kill -CONT "$fp" 2>/dev/null
  done < "$DATA/state/frozen.list"
fi

# 停 supervisor 与 monitor
touch "$DATA/run/stopped" 2>/dev/null
sp=$(cat "$DATA/run/service.pid" 2>/dev/null)
case "$sp" in ''|*[!0-9]*) sp="" ;; esac
[ -n "$sp" ] && kill "$sp" 2>/dev/null
mp=$(cat "$DATA/run/mon.pid" 2>/dev/null)
case "$mp" in ''|*[!0-9]*) mp="" ;; esac
[ -n "$mp" ] && kill "$mp" 2>/dev/null
sleep 1
[ -n "$mp" ] && kill -9 "$mp" 2>/dev/null

sleep 2
rm -rf "$DATA"
