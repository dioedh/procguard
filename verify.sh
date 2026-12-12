#!/system/bin/sh
# ProcGuard 效果验收脚本
# 协议：每行输出「名称|OK|说明」或「名称|FAIL|说明」，全部 OK 且退出码 0 才算通过。
# 每个检查项都以字面量写出（不靠函数拼接），features.md 里的 verify 行才能对得上账。
# 只读检查，不处置任何进程、不改配置；可在装机后随时重复执行。

: "${MODDIR:=${0%/*}}"
DATA=/data/adb/procguard
RUN=$DATA/run
LOGD=$DATA/log
CONF=$DATA/config.conf
BIN=$MODDIR/bin

FAILED=0

now=$(date +%s)
case "$now" in
  ''|*[!0-9]*)
    echo "基础环境|FAIL|date 不可用，无法继续验收"
    echo "总计 1 项，失败 1 项"
    exit 1
    ;;
esac

# ---- 1) 落位：模块本体与运行数据都在 ----
miss=""
[ -f "$MODDIR/module.prop" ] || miss="$miss module.prop"
[ -f "$MODDIR/service.sh" ] || miss="$miss service.sh"
[ -f "$BIN/procguard.sh" ] || miss="$miss bin/procguard.sh"
[ -f "$BIN/pgctl.sh" ] || miss="$miss bin/pgctl.sh"
[ -f "$CONF" ] || miss="$miss config.conf"
if [ -n "$miss" ]; then
  echo "落位|FAIL|缺少文件:$miss"
  FAILED=$((FAILED + 1))
else
  echo "落位|OK|本体脚本与 config.conf 齐备"
fi

# ---- 2) 三进程：supervisor / monitor / guard 都活着 ----
alive() {
  # $1=pid 文件  $2=cmdline 关键字
  p=$(cat "$1" 2>/dev/null)
  case "$p" in ''|*[!0-9]*) return 1;; esac
  kill -0 "$p" 2>/dev/null || return 1
  grep -q -- "$2" "/proc/$p/cmdline" 2>/dev/null || return 1
  return 0
}
dead=""
alive "$RUN/service.pid" procguard || dead="$dead supervisor"
alive "$RUN/mon.pid" procguard || dead="$dead monitor"
alive "$RUN/guard.pid" --guard || dead="$dead guard"
if [ -n "$dead" ]; then
  echo "三进程|FAIL|未存活:$dead"
  FAILED=$((FAILED + 1))
else
  echo "三进程|OK|supervisor/monitor/guard 均在运行且命令行匹配"
fi

# ---- 3) 心跳：monitor 与 supervisor 的心跳都在阈值内 ----
cfg_int=$(grep '^INTERVAL=' "$CONF" 2>/dev/null | head -1 | cut -d= -f2)
case "$cfg_int" in ''|*[!0-9]*) cfg_int=10 ;; esac
[ "$cfg_int" -lt 3 ] && cfg_int=3
stale=$((cfg_int * 3 + 20))
bad=""
for pair in "mon.hb:monitor" "service.hb:supervisor"; do
  f=${pair%%:*}; who=${pair##*:}
  hb=$(cat "$RUN/$f" 2>/dev/null)
  case "$hb" in
    ''|*[!0-9]*) bad="$bad $who(无心跳文件)"; continue ;;
  esac
  age=$((now - hb))
  if [ "$hb" -le 0 ]; then
    bad="$bad $who(时间戳为 0)"
  elif [ "$age" -gt "$stale" ]; then
    bad="$bad $who(已 $age 秒，阈值 $stale)"
  fi
done
if [ -n "$bad" ]; then
  echo "心跳|FAIL|心跳异常:$bad"
  FAILED=$((FAILED + 1))
else
  echo "心跳|OK|monitor 与 supervisor 心跳均在 $stale 秒内（INTERVAL=$cfg_int）"
fi

# ---- 4) 配置：14 项齐全且取值合法 ----
KEYS="INTERVAL HIT_WINDOWS CPU_PCT ENABLE DO_RENICE DO_FREEZE DO_KILL_APP FG_EXEMPT_ADJ DRY_RUN KILL_CAP_HOUR MAX_ACTIONS FREEZE_TTL LOG_MAX_KB LOG_KEEP"
bad=""
for k in $KEYS; do
  v=$(grep "^$k=" "$CONF" 2>/dev/null | head -1 | cut -d= -f2)
  if [ -z "$v" ]; then
    bad="$bad $k(缺失)"
  else
    case "$v" in ''|*[!0-9]*) bad="$bad $k=$v(非整数)";; esac
  fi
done
if [ -n "$bad" ]; then
  echo "配置|FAIL|配置项不合法:$bad"
  FAILED=$((FAILED + 1))
else
  iv=$(grep '^INTERVAL=' "$CONF" | head -1 | cut -d= -f2)
  cp=$(grep '^CPU_PCT=' "$CONF" | head -1 | cut -d= -f2)
  if [ "$iv" -lt 3 ] || [ "$iv" -gt 3600 ]; then
    echo "配置|FAIL|INTERVAL=$iv 超出 3-3600 秒"
    FAILED=$((FAILED + 1))
  elif [ "$cp" -lt 1 ] || [ "$cp" -gt 100 ]; then
    echo "配置|FAIL|CPU_PCT=$cp 超出 1-100"
    FAILED=$((FAILED + 1))
  else
    echo "配置|OK|14 项齐全，INTERVAL=$iv CPU_PCT=$cp 在合法区间"
  fi
fi

# ---- 5) 冻结表：留档的 pid 必须真实存在，死 pid 不该滞留 ----
FL=$DATA/state/frozen.list
n=0
ghost=""
if [ -f "$FL" ]; then
  while read -r fp fs fe; do
    [ -z "$fp" ] && continue
    case "$fp" in
      ''|*[!0-9]*) ghost="$ghost $fp(非数字)"; continue ;;
    esac
    n=$((n + 1))
    [ -d "/proc/$fp" ] || { ghost="$ghost $fp(已不存在)"; continue; }
    # 表项必须是 pid 启动时刻 冻结时刻 三列；两列旧格式说明升级残留，不能放过
    case "$fs" in ''|*[!0-9]*) ghost="$ghost $fp(缺启动时刻)"; continue ;; esac
    case "$fe" in ''|*[!0-9]*) ghost="$ghost $fp(缺冻结时刻)"; continue ;; esac
    stl=""
    while IFS= read -r sl; do stl=$sl; done 2>/dev/null < "/proc/$fp/stat"
    set -- ${stl##*\) }
    [ "${20}" = "$fs" ] || ghost="$ghost $fp(pid已复用)"
  done < "$FL"
fi
if [ -n "$ghost" ]; then
  echo "冻结表|FAIL|存在失效记录:$ghost"
  FAILED=$((FAILED + 1))
else
  echo "冻结表|OK|留档 $n 项，pid 全部有效"
fi

# ---- 6) 日志：本次开机以来没有 shell 级报错 ----
# 日志行不带时间戳，只能按文件修改时间判断"这条报错是不是本次开机产生的"：
# 早于开机时刻的算上次开机残留，报 OK 并把文件名点出来，不让旧账永久压红。
up=$(cut -d. -f1 /proc/uptime 2>/dev/null)
case "$up" in ''|*[!0-9]*) up=$now ;; esac
boot=$((now - up))
bad=""
old=""
for f in "$LOGD/procguard.log" "$LOGD/supervisor.log" "$LOGD/monitor.out"; do
  [ -f "$f" ] || continue
  hit=$(tail -n 200 "$f" 2>/dev/null | grep -E 'bad number|not found|syntax error|Permission denied|cannot create' | tail -n 2)
  [ -z "$hit" ] && continue
  mt=$(stat -c %Y "$f" 2>/dev/null)
  case "$mt" in ''|*[!0-9]*) mt=$now ;; esac
  if [ "$mt" -ge "$boot" ]; then
    bad="$bad ${f##*/}[$hit]"
  else
    old="$old ${f##*/}"
  fi
done
if [ -n "$bad" ]; then
  echo "日志|FAIL|本次开机有报错:$bad"
  FAILED=$((FAILED + 1))
elif [ -n "$old" ]; then
  echo "日志|OK|本次开机无报错（上次开机残留，已隔离:$old）"
else
  echo "日志|OK|procguard.log / supervisor.log / monitor.out 末 200 行无 shell 报错"
fi

# ---- 7) 采样：采样目录可写 ----
if [ ! -d "$RUN/samples" ]; then
  echo "采样|FAIL|缺少采样目录 $RUN/samples"
  FAILED=$((FAILED + 1))
elif ! echo x > "$RUN/samples/.wtest" 2>/dev/null; then
  echo "采样|FAIL|采样目录不可写"
  FAILED=$((FAILED + 1))
else
  rm -f "$RUN/samples/.wtest" 2>/dev/null
  cnt=$(ls "$RUN/samples" 2>/dev/null | wc -l)
  echo "采样|OK|采样目录可写，当前 $cnt 个采样文件"
fi

echo "总计 7 项，失败 $FAILED 项"
[ "$FAILED" -eq 0 ] || exit 1
exit 0
