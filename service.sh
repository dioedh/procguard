#!/system/bin/sh
# ProcGuard supervisor（Magisk/KSU late_start service）
# 职责：单实例守护监控进程、写心跳、响应停止标记。自身不做任何处置动作。

MODDIR=${0%/*}
DATA=/data/adb/procguard
RUN=$DATA/run
LOGD=$DATA/log

mkdir -p "$RUN" "$LOGD" 2>/dev/null

# 单实例：pid 存活 + 命令行校验，防止 pid 复用误判
if [ -f "$RUN/service.pid" ]; then
  old=$(cat "$RUN/service.pid" 2>/dev/null)
  case "$old" in ''|*[!0-9]*) old="" ;; esac
  if [ -n "$old" ] && [ "$old" != "$$" ] && kill -0 "$old" 2>/dev/null && grep -q procguard "/proc/$old/cmdline" 2>/dev/null; then
    exit 0
  fi
fi
echo $$ > "$RUN/service.pid"
rm -f "$RUN/stopped"

cap() {
  f=$1; max=$2
  [ -f "$f" ] || return 0
  s=$(wc -c < "$f" 2>/dev/null)
  case "$s" in ''|*[!0-9]*) return 0;; esac
  [ "$s" -gt "$max" ] && tail -c "$max" "$f" > "$f.tmp" && mv -f "$f.tmp" "$f"
}

while true; do
  [ -f "$RUN/stopped" ] && break

  mp=$(cat "$RUN/mon.pid" 2>/dev/null)
  case "$mp" in ''|*[!0-9]*) mp="" ;; esac
  need=1
  if [ -n "$mp" ] && kill -0 "$mp" 2>/dev/null && grep -q procguard "/proc/$mp/cmdline" 2>/dev/null; then
    need=0
  fi
  if [ "$need" -eq 1 ]; then
    rm -f "$RUN/mon.pid"
    sh "$MODDIR/bin/procguard.sh" monitor >> "$LOGD/monitor.out" 2>&1 &
    echo "$(date +%s) respawn monitor" >> "$LOGD/supervisor.log"
  fi

  date +%s > "$RUN/service.hb"
  cap "$LOGD/monitor.out" 262144
  cap "$LOGD/supervisor.log" 65536
  sleep 10
done

rm -f "$RUN/service.pid"
