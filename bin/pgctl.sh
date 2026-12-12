#!/system/bin/sh
# ProcGuard 控制台

PG_ROOT=${0%/*}
# 本脚本在 bin/ 下，模块根目录是其上一级
case "$PG_ROOT" in */bin) PG_ROOT=${PG_ROOT%/bin};; esac
BIN=$PG_ROOT/bin
DATA=/data/adb/procguard
RUN=$DATA/run
LOGD=$DATA/log
CONF=$DATA/config.conf
MON=$BIN/procguard.sh

sts(){
  echo "=== ProcGuard 状态 ==="
  mp=$(cat "$RUN/mon.pid" 2>/dev/null)
  case "$mp" in ''|*[!0-9]*) mp="" ;; esac
  if [ -n "$mp" ] && kill -0 "$mp" 2>/dev/null; then
    echo "监控进程: 运行中 (pid $mp)"
  else
    echo "监控进程: 未运行"
  fi
  gp=$(cat "$RUN/guard.pid" 2>/dev/null)
  case "$gp" in ''|*[!0-9]*) gp="" ;; esac
  if [ -n "$gp" ] && kill -0 "$gp" 2>/dev/null; then
    echo "守护守卫: 运行中 (pid $gp)"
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
  stop)
    touch "$RUN/stopped"
    sp=$(cat "$RUN/service.pid" 2>/dev/null)
    case "$sp" in ''|*[!0-9]*) sp="" ;; esac
    mp=$(cat "$RUN/mon.pid" 2>/dev/null)
    case "$mp" in ''|*[!0-9]*) mp="" ;; esac
    [ -n "$sp" ] && kill "$sp" 2>/dev/null
    [ -n "$mp" ] && kill "$mp" 2>/dev/null
    # 等旧 supervisor 真正退出再清 pid，否则新的会误判"已在运行"而退出
    i=0
    while [ "$i" -lt 12 ] && [ -n "$sp" ] && kill -0 "$sp" 2>/dev/null; do
      sleep 0.5; i=$((i + 1))
    done
    [ -n "$sp" ] && kill -9 "$sp" 2>/dev/null
    i=0
    while [ "$i" -lt 8 ] && [ -n "$mp" ] && kill -0 "$mp" 2>/dev/null; do
      sleep 0.5; i=$((i + 1))
    done
    [ -n "$mp" ] && kill -9 "$mp" 2>/dev/null
    # 守卫进程必须在主控之后杀掉：否则它会以为主控失联而重新拉起
    gp=$(cat "$RUN/guard.pid" 2>/dev/null)
    case "$gp" in ''|*[!0-9]*) gp="" ;; esac
    if [ -n "$gp" ] && grep -q 'procguard/service.sh' "/proc/$gp/cmdline" 2>/dev/null; then
      kill -9 "$gp" 2>/dev/null
    fi
    rm -f "$RUN/service.pid" "$RUN/mon.pid" "$RUN/guard.pid"
    echo "已停止"
    ;;
  start)
    rm -f "$RUN/stopped"
    if [ ! -f "$PG_ROOT/service.sh" ]; then
      echo "找不到 service.sh"
      exit 1
    fi
    sh "$PG_ROOT/service.sh" >/dev/null 2>&1 &
    i=0
    while [ "$i" -lt 12 ]; do
      sleep 0.5; i=$((i + 1))
      mp=$(cat "$RUN/mon.pid" 2>/dev/null)
      case "$mp" in ''|*[!0-9]*) continue;; esac
      if kill -0 "$mp" 2>/dev/null; then
        echo "已启动 supervisor（monitor pid=$mp）"
        exit 0
      fi
    done
    echo "启动异常：6 秒内未见 monitor，请检查日志"
    exit 1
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
