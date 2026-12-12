#!/system/bin/sh
# ProcGuard supervisor（Magisk/KSU late_start service）
# 职责：单实例守护监控进程、写心跳、响应停止标记。自身不做任何处置动作。

PG_ROOT=${0%/*}
DATA=/data/adb/procguard
RUN=$DATA/run
LOGD=$DATA/log

mkdir -p "$RUN" "$LOGD" 2>/dev/null

# 守卫模式：独立进程（$$ 即自己的 pid），只盯 supervisor 存活。
# 必须放在单实例检查之前，否则会被当成"重复启动"直接退出。
if [ "$1" = "--guard" ]; then
  echo $$ > "$RUN/guard.pid"
  while true; do
    sleep 15
    [ -f "$RUN/stopped" ] && break
    sp=$(cat "$RUN/service.pid" 2>/dev/null)
    case "$sp" in ''|*[!0-9]*) sp="" ;; esac
    if [ -z "$sp" ] || ! kill -0 "$sp" 2>/dev/null || ! grep -q procguard "/proc/$sp/cmdline" 2>/dev/null; then
      echo "$(date +%s) supervisor 失联，看门狗重新拉起" >> "$LOGD/supervisor.log"
      setsid sh "$PG_ROOT/service.sh" >> "$LOGD/supervisor.out" 2>&1 &
      sleep 5
      continue
    fi
    # 进程在但心跳停了（被 SIGSTOP/卡死）：只判存活会漏，按心跳年龄处置
    if [ -f "$RUN/service.hb" ]; then
      shb=$(cat "$RUN/service.hb" 2>/dev/null)
      case "$shb" in ''|*[!0-9]*) shb=0 ;; esac
      if [ "$shb" -gt 0 ] && [ $(( $(date +%s) - shb )) -gt 60 ]; then
        echo "$(date +%s) supervisor 心跳滞留 $(( $(date +%s) - shb ))s(>60)，强制重拉" >> "$LOGD/supervisor.log"
        kill -9 "$sp" 2>/dev/null
        rm -f "$RUN/service.pid"
        setsid sh "$PG_ROOT/service.sh" >> "$LOGD/supervisor.out" 2>&1 &
        sleep 5
      fi
    fi
  done
  [ "$(cat "$RUN/guard.pid" 2>/dev/null)" = "$$" ] && rm -f "$RUN/guard.pid"
  exit 0
fi

# 配置自愈：数据目录被清理/误删后，起服务时重建可编辑的默认配置
if [ ! -f "$DATA/config.conf" ]; then
  cat > "$DATA/config.conf" <<'EOF'
# ProcGuard 配置（改完用 pgctl.sh restart 生效）
INTERVAL=10
HIT_WINDOWS=2
CPU_PCT=80
ENABLE=1
DO_RENICE=1
DO_FREEZE=1
DO_KILL_APP=1
FG_EXEMPT_ADJ=300
DRY_RUN=0
KILL_CAP_HOUR=3
MAX_ACTIONS=5
FREEZE_TTL=900
LOG_MAX_KB=512
LOG_KEEP=2
EOF
  chmod 0644 "$DATA/config.conf"
fi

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

# 动态检测打点：写进模块目录 run/，供骨架 tools/verify.ps1 判断本阶段是否执行。
# 缺失打点不影响模块运行，但装上去就测不出"跑没跑、卡在哪一步"。
# 打点必须写在数据目录：模块目录升级时整体替换，写里面的等于每次升级丢一遍（骨架 suite 4）
MARK=$RUN
mkdir -p "$RUN" "$LOGD" 2>/dev/null
echo "$(date +%s)" > "$MARK/svc.start" 2>/dev/null

# monitor.out 是"当前这代 monitor 的 stderr"，不是历史档案：翻旧账没有意义，
# 而只追加不截断会让上一次运行的报错永远留在尾部，verify.sh 只能靠文件时间猜新旧。
# 新的 supervisor 起来时清一次，之后 monitor 的报错就都属于本次运行。
: > "$LOGD/monitor.out" 2>/dev/null

cap() {
  f=$1; max=$2
  [ -f "$f" ] || return 0
  s=$(wc -c < "$f" 2>/dev/null)
  case "$s" in ''|*[!0-9]*) return 0;; esac
  [ "$s" -gt "$max" ] && tail -c "$max" "$f" > "$f.tmp" && mv -f "$f.tmp" "$f"
}

# 心跳看门狗阈值：monitor 正常每 INTERVAL 秒写一次 mon.hb，
# 卡死（SIGSTOP/死锁）时 pid 仍在，只判断存活会漏掉，必须看心跳年龄
cfg_int=$(grep '^INTERVAL=' "$DATA/config.conf" 2>/dev/null | head -1 | cut -d= -f2)
case "$cfg_int" in ''|*[!0-9]*) cfg_int=10 ;; esac
[ "$cfg_int" -lt 3 ] && cfg_int=3
HB_STALE=$((cfg_int * 3 + 20))

GUARD=$RUN/guard.pid
SELF="$PG_ROOT/service.sh"


# 反向看门狗：supervisor 被 SIGKILL(OOM/清理器/手滑 pkill) 后 Magisk 不会再拉，
# 模块会一直静默到重启手机。另起一个脱离父进程的守卫，发现主控失联就重新拉起。
start_guard(){
  gp=$(cat "$GUARD" 2>/dev/null)
  case "$gp" in ''|*[!0-9]*) gp="" ;; esac
  if [ -n "$gp" ] && [ "$gp" != "$$" ] && [ -e "/proc/$gp" ] && grep -q -- '--guard' "/proc/$gp/cmdline" 2>/dev/null; then
    return 0
  fi
  setsid sh "$SELF" --guard >/dev/null 2>&1 &
  sleep 1
}
start_guard

while true; do
  start_guard
  [ -f "$RUN/stopped" ] && break

  mp=$(cat "$RUN/mon.pid" 2>/dev/null)
  case "$mp" in ''|*[!0-9]*) mp="" ;; esac
  need=1
  if [ -n "$mp" ] && kill -0 "$mp" 2>/dev/null && grep -q procguard "/proc/$mp/cmdline" 2>/dev/null; then
    need=0
    # 心跳滞留：进程在但不再干活（被暂停/卡死），杀掉重拉
    if [ -f "$RUN/mon.hb" ]; then
      hb=$(cat "$RUN/mon.hb" 2>/dev/null)
      case "$hb" in
        ''|*[!0-9]*) hb=0 ;;
      esac
      if [ "$hb" -gt 0 ] && [ $(( $(date +%s) - hb )) -gt "$HB_STALE" ]; then
        kill -9 "$mp" 2>/dev/null
        rm -f "$RUN/mon.pid"
        echo "$(date +%s) monitor 心跳滞留 $(( $(date +%s) - hb ))s(>$HB_STALE)，强制重拉" >> "$LOGD/supervisor.log"
        need=1
      fi
    fi
  fi
  if [ "$need" -eq 1 ]; then
    rm -f "$RUN/mon.pid"
    sh "$PG_ROOT/bin/procguard.sh" monitor >> "$LOGD/monitor.out" 2>&1 &
    echo "$(date +%s) respawn monitor" >> "$LOGD/supervisor.log"
  fi

  date +%s > "$RUN/service.hb"
  cap "$LOGD/monitor.out" 262144
  cap "$LOGD/supervisor.log" 65536
  sleep 10
done

rm -f "$RUN/service.pid"
gp=$(cat "$GUARD" 2>/dev/null)
case "$gp" in
  ''|*[!0-9]*) ;;
  *) grep -q 'procguard/service.sh' "/proc/$gp/cmdline" 2>/dev/null && kill -9 "$gp" 2>/dev/null ;;
esac
rm -f "$GUARD"
# 正常退出打点（收到 stopped 标记或循环被 break）
echo "$(date +%s) 0" > "$MARK/svc.end" 2>/dev/null
