#!/system/bin/sh
# ProcGuard 控制台

MODDIR=${0%/*}
DATA=/data/adb/procguard
RUN=$DATA/run
LOGD=$DATA/log
CONF=$DATA/config.conf
MON=$MODDIR/procguard.sh

sts(){
  echo "=== ProcGuard 状态 ==="
  mp=$(cat "$RUN/mon.pid" 2>/dev/null)
  case "$mp" in ''|*[!0-9]*) mp="" ;; esac
  if [ -n "$mp" ] && kill -0 "$mp" 2>/dev/null; then
    echo "监控进程: 运行中 (pid $mp)"
  else
    echo "监控进程: 未运行"
  fi
  hb=$(cat "$RUN/mon.hb" 2>/dev/null)
  case "$hb" in ''|*[!0-9]*) hb=0 ;; esac
  if [ "$hb" -gt 0 ]; then
    echo "心跳: $(( $(date +%s) - hb )) 秒前"
  fi
  ob=$(cat "$RUN/observe" 2>/dev/null)
  case "$ob" in ''|*[!0-9]*) ob=0 ;; esac
  [ "$ob" -gt "$(date +%s)" ] && echo "观察模式: 剩余 $(( ob - $(date +%s) )) 秒（只记录不处置）"
  echo "生效配置: $(grep -E '^(INTERVAL|CPU_PCT|HIT_WINDOWS|ENABLE|DO_FREEZE|DO_KILL_APP|DRY_RUN)=' "$CONF" 2>/dev/null | tr '\n' ' ')"
  nf=0
  [ -f "$DATA/state/frozen.list" ] && nf=$(wc -l < "$DATA/state/frozen.list" 2>/dev/null)
  echo "已冻结进程: ${nf:-0}"
  echo
  echo "--- 最近 15 条日志 ---"
  tail -n 15 "$LOGD/procguard.log" 2>/dev/null
}

case "$1" in
  status) sts ;;
  top) sh "$MON" once "${2:-25}" ;;
  log) n=${2:-30}; tail -n "$n" "$LOGD/procguard.log" 2>/dev/null ;;
  unfreeze) sh "$MON" unfreeze ;;
  stop) touch "$RUN/stopped"; sp=$(cat "$RUN/service.pid" 2>/dev/null); case "$sp" in ''|*[!0-9]*) ;; *) kill "$sp" 2>/dev/null;; esac; echo "已停止" ;;
  start)
    rm -f "$RUN/stopped"
    if [ -f "$MODDIR/service.sh" ]; then sh "$MODDIR/service.sh" >/dev/null 2>&1 & echo "已启动 supervisor"; else echo "找不到 service.sh"; fi
    ;;
  restart)
    "$0" stop >/dev/null 2>&1; sleep 1; "$0" start
    ;;
  dryrun)
    v=$2
    if [ "$v" = "on" ]; then sed -i 's/^DRY_RUN=.*/DRY_RUN=1/' "$CONF"; echo "DRY_RUN=1（只记录不处置）"
    elif [ "$v" = "off" ]; then sed -i 's/^DRY_RUN=.*/DRY_RUN=0/' "$CONF"; echo "DRY_RUN=0（实际处置）"
    else echo "用法: pgctl.sh dryrun on|off"; fi
    "$0" restart
    ;;
  *)
    echo "用法: pgctl.sh status|top [n]|log [n]|unfreeze|start|stop|restart|dryrun on|off"
    ;;
esac
