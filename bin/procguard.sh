#!/system/bin/sh
# ProcGuard —— 全类别异常进程监控（版本见 module.prop）
# 只读采样 /proc，按进程类别分级处置：
#   内核/系统进程 -> 只记录；厂商常驻 -> 只降优先级；
#   应用进程     -> 可终止（系统会自行重启，风险最低）；
#   原生守护/脚本 -> 先降优先级，再 SIGSTOP 暂停（可逆，超时自动恢复），反复才记录提示。
# 自身带父进程存活校验与 TTL 自毁，断联不留孤儿。

DATA=/data/adb/procguard
RUN=$DATA/run
LOGD=$DATA/log
STATE=$DATA/state
SAMPLES=$RUN/samples
CONF=$DATA/config.conf

mkdir -p "$RUN" "$LOGD" "$STATE" "$SAMPLES" 2>/dev/null
LOGF=$LOGD/procguard.log

# ---------------- 默认配置 ----------------
INTERVAL=5          # 采样间隔（秒）
HIT_WINDOWS=2       # 连续命中窗口数才处置
CPU_PCT=80          # 命中阈值：单核占用百分比
ENABLE=1            # 总开关
DO_RENICE=1         # 降优先级
DO_FREEZE=1         # 允许冻结原生守护
DO_KILL_APP=1       # 允许终止应用进程
FG_EXEMPT_ADJ=300   # 前台/可见应用豁免线：oom_score_adj 低于此值一律不终止
DRY_RUN=0           # 1 = 只记日志不动作
KILL_CAP_HOUR=3     # 同一进程每小时最多终止次数
MAX_ACTIONS=5       # 单轮最多处置数
FREEZE_TTL=900      # 冻结多少秒后自动解冻复查
LOG_MAX_KB=512
LOG_KEEP=2

[ -f "$CONF" ] && . "$CONF"

# ---------------- 配置兜底 ----------------
# 配置写坏（写成 abc、80%、负数、空值）时回落默认并夹到合法区间，
# 否则 sleep 会立即返回导致监控空转烧 CPU，算术比较会每轮报错。
num_or(){
  case "$1" in
    ''|*[!0-9]*)
      case "$1" in
        -*) t=${1#-}; case "$t" in ''|*[!0-9]*) echo "$2"; return;; esac;;
        *) echo "$2"; return;;
      esac;;
  esac
  echo "$1"
}

san(){
  v=$(num_or "$1" "$2")
  [ "$v" = "$2" ] && [ "$1" != "$2" ] && : > "$RUN/.cfgbad" 2>/dev/null
  [ "$v" -lt "$3" ] && v=$3
  [ "$v" -gt "$4" ] && v=$4
  echo "$v"
}

INTERVAL=$(san "$INTERVAL" 10 3 3600)
HIT_WINDOWS=$(san "$HIT_WINDOWS" 2 1 60)
CPU_PCT=$(san "$CPU_PCT" 80 1 400)
ENABLE=$(san "$ENABLE" 1 0 1)
DO_RENICE=$(san "$DO_RENICE" 1 0 1)
DO_FREEZE=$(san "$DO_FREEZE" 1 0 1)
DO_KILL_APP=$(san "$DO_KILL_APP" 1 0 1)
FG_EXEMPT_ADJ=$(san "$FG_EXEMPT_ADJ" 300 -1000 1000)
DRY_RUN=$(san "$DRY_RUN" 0 0 1)
KILL_CAP_HOUR=$(san "$KILL_CAP_HOUR" 3 0 100)
MAX_ACTIONS=$(san "$MAX_ACTIONS" 5 1 100)
FREEZE_TTL=$(san "$FREEZE_TTL" 900 10 86400)
LOG_MAX_KB=$(san "$LOG_MAX_KB" 512 16 1048576)
LOG_KEEP=$(san "$LOG_KEEP" 2 1 9)

HZ=$(getconf CLK_TCK 2>/dev/null)
case "$HZ" in ''|*[!0-9]*) HZ=100;; esac

# 硬白名单：名字命中即永不触碰（pid<=1 另判）
PROTECT_NAMES=" init kthreadd zygote zygote64 system_server surfaceflinger audioserver mediaserver netd vold logd kswapd0 magiskd ksud apd procguard.sh pgctl.sh"

# ---------------- 基础工具 ----------------
log(){ echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >> "$LOGF"; }

num(){ case "$1" in ''|*[!0-9]*) echo 0;; *) echo "$1";; esac; }

# 进程启动时刻（/proc/<pid>/stat 第 22 字段，单位 clock tick）。
# pid 会被复用：冻结列表里只写 pid，到期 CONT 时可能打到同一个号的新进程上。
# 记下启动时刻，解冻前比一次，对不上就不是当初那个进程，一律不动手。
proc_start(){
  ps_l=""
  # 循环体必须用承接变量：proc 文件末行不带换行，read 最后会再跑一次并清空变量，
  # 直接拿 read 的目标变量取值会得到空串（启动时刻被记成 0）。
  while IFS= read -r ps_c; do ps_l=$ps_c; done 2>/dev/null < "/proc/$1/stat"
  [ -n "$ps_l" ] || { echo 0; return; }
  set -- ${ps_l##*\) }
  echo "$(num "${20}")"
}

# 进程 UID（/proc/<pid>/status 的 Uid 行，第一个字段是真实 uid）
proc_uid(){
  pu_l=""
  while IFS= read -r pu_l; do
    case "$pu_l" in
      Uid:*) set -- $pu_l; echo "$(num "$2")"; return;;
    esac
  done 2>/dev/null < "/proc/$1/status"
  echo 99999
}

LAST_ROT=0
SWEEPS=0
rot(){
  now=$(date +%s)
  [ $((now - LAST_ROT)) -lt 30 ] && return
  LAST_ROT=$now
  [ -f "$LOGF" ] || return
  sz=$(wc -c < "$LOGF" 2>/dev/null)
  sz=$(num "$sz")
  [ "$sz" -gt $((LOG_MAX_KB * 1024)) ] || return
  i=$LOG_KEEP
  while [ "$i" -gt 1 ]; do
    [ -f "$LOGF.$((i - 1))" ] && mv -f "$LOGF.$((i - 1))" "$LOGF.$i"
    i=$((i - 1))
  done
  mv -f "$LOGF" "$LOGF.1"
  : > "$LOGF"
}

is_protected(){
  case " $PROTECT_NAMES " in *" $1 "*) return 0;; esac
  return 1
}

is_system_path(){
  case "$1" in
    /system/*|/system_ext/*|/vendor/*|/product/*|/odm/*|/apex/*|/sbin/*) return 0;;
  esac
  return 1
}

is_vendor(){
  case "$1" in
    *oplus*|*coloros*|*oppo*|*realme*|*oneplus*|*vivo*|*bbk*|*xiaomi*|*miui*|*qualcomm*|*qti*|*perfd*|*thermal*|*sensors*) return 0;;
  esac
  return 1
}

# 解释器本体在 /system/bin 下，但跑的是 /data 里的脚本；root 的失控 sh 循环必须能抓
is_shell_exe(){
  case "$1" in
    */sh|*/ash|*/dash|*/mksh|*/busybox|*/toybox) return 0;;
  esac
  return 1
}

# ---------------- 处置动作 ----------------
do_renice(){
  renice -n 19 -p "$1" >/dev/null 2>&1 || renice 19 -p "$1" >/dev/null 2>&1
  [ -w /dev/cpuset/background/tasks ] && echo "$1" > /dev/cpuset/background/tasks 2>/dev/null
  return 0
}

FREEZE_WRITE="SIGSTOP"
freeze_pid(){
  # 用 SIGSTOP 代替 cgroup 冻结：同语义、可逆、全平台可用
  # （实测 ColorOS 的 /dev/freezer 只进 FREEZING 不真正停机）
  kill -STOP "$1" 2>/dev/null || return 1
  return 0
}

unfreeze_pid(){
  kill -CONT "$1" 2>/dev/null
  return 0
}

freeze_all_off(){
  [ -f "$STATE/frozen.list" ] || return 0
  while read -r fp fs fe; do
    [ -n "$fp" ] || continue
    # 同样防 pid 复用：号对得上、启动时刻对不上就不是当初冻结的那个进程
    if [ -n "$fs" ] && [ "$fs" != "0" ] && [ "$(proc_start "$fp")" != "$fs" ]; then
      log "UNFREEZE pid=$fp 原因=批量解冻但 pid 已复用，跳过"
      continue
    fi
    unfreeze_pid "$fp" && log "UNFREEZE pid=$fp 原因=批量解冻"
  done < "$STATE/frozen.list"
  : > "$STATE/frozen.list"
}

kill_guard(){
  # 同一进程每小时终止次数上限
  k_key="$STATE/kc.$(printf %s "$1" | tr -c 'A-Za-z0-9._-' '_')"
  n=0
  if [ -f "$k_key" ]; then
    while read -r t; do
      t=$(num "$t")
      [ "$t" -gt 0 ] && [ $((NOW - t)) -lt 3600 ] && n=$((n + 1))
    done < "$k_key"
  fi
  [ "$n" -ge "$KILL_CAP_HOUR" ] && return 1
  echo "$NOW" >> "$k_key"
  # 全局风暴保护：10 分钟内终止超过 8 次，转观察模式 10 分钟
  echo "$NOW" >> "$STATE/kills.hist"
  kn=0
  while read -r t; do
    t=$(num "$t")
    [ "$t" -gt 0 ] && [ $((NOW - t)) -lt 600 ] && kn=$((kn + 1))
  done < "$STATE/kills.hist"
  if [ "$kn" -ge 8 ]; then
    echo $((NOW + 600)) > "$RUN/observe"
    log "GUARD 终止过于频繁($kn/10min)，进入观察模式 10 分钟"
  fi
  [ "$kn" -gt 200 ] && tail -n 100 "$STATE/kills.hist" > "$STATE/kills.tmp" && mv -f "$STATE/kills.tmp" "$STATE/kills.hist"
  return 0
}

# 前台判定（豁免第二道）：候选进程的 UID 是否出现在 top-app cpuset 里。
# 前台应用的进程都会被放进 /dev/cpuset/top-app，读一个文件、比几次 UID 就够，
# 全程零 fork。之前用 dumpsys activity/window 四级回退取包名，单次可达数百毫秒：
# 一旦触发就把整轮扫描拖慢，心跳跟着滞后，supervisor 会误判"心跳滞留"把 monitor 杀掉重拉。
fg_uid_match(){
  fu_uid=$1
  case "$fu_uid" in ''|*[!0-9]*) return 1;; esac
  [ -r /dev/cpuset/top-app/tasks ] || return 1
  while read -r fu_p; do
    case "$fu_p" in ''|*[!0-9]*) continue;; esac
    [ "$(proc_uid "$fu_p")" = "$fu_uid" ] && return 0
  done < /dev/cpuset/top-app/tasks
  return 1
}

# 模块域判定：exe / cwd / 命令行任一指到 /data/adb/modules/ 即视为其它模块的进程
is_module_proc(){
  mp_pid=$1
  for mp_f in exe cwd; do
    mp_t=$(readlink "/proc/$mp_pid/$mp_f" 2>/dev/null)
    case "$mp_t" in /data/adb/modules/*) return 0 ;; esac
  done
  mp_c=""
  while IFS= read -r mp_l; do mp_c="$mp_c $mp_l"; done 2>/dev/null < "/proc/$mp_pid/cmdline"
  case "$mp_c" in *"/data/adb/modules/"*) return 0 ;; esac
  return 1
}

fg_record_once(){
  # 放行日志限流：同一 pid 30 分钟只记一条，避免前台一直占用时刷屏
  frf="$STATE/fgk.$1"
  fl=0
  [ -f "$frf" ] && fl=$(num "$(cat "$frf" 2>/dev/null)")
  [ $((NOW - fl)) -lt 1800 ] && return 0
  echo "$NOW" > "$frf"
  log "RECORD pid=$1 comm=$2 cpu=${3}% class=app $4，放行不处置"
}

act(){
  a_pid=$1; a_cls=$2; a_comm=$3; a_pct=$4; a_stage=$5

  # 模块域进程豁免：任何从 /data/adb/modules/* 跑起来的进程（其它模块的 sleep/tr/守护脚本）
  # 一律只记录不动手，避免一个模块把另一个模块的服务冻死。
  if is_module_proc "$a_pid"; then
    mk="$STATE/modk.$a_pid"
    last=0
    [ -f "$mk" ] && last=$(num "$(cat "$mk" 2>/dev/null)")
    if [ $((NOW - last)) -ge 3600 ]; then
      log "RECORD pid=$a_pid comm=$a_comm cpu=${a_pct}% class=$a_cls 模块域进程(/data/adb/modules)，跳过处置"
      echo "$NOW" > "$mk"
    fi
    return 0
  fi

  case "$a_cls" in
    sys|kernel)
      mk="$STATE/notice.$a_pid"
      last=0
      [ -f "$mk" ] && last=$(num "$(cat "$mk" 2>/dev/null)")
      [ $((NOW - last)) -lt 3600 ] && return 0
      log "RECORD pid=$a_pid comm=$a_comm cpu=${a_pct}% class=$a_cls 系统/内核进程，仅记录不处置"
      echo "$NOW" > "$mk"
      return 0
      ;;
  esac

  if [ "$DRY_RUN" -eq 1 ]; then
    log "DRY pid=$a_pid comm=$a_comm cpu=${a_pct}% class=$a_cls stage=$a_stage 命中，未实际处置"
    return 0
  fi

  case "$a_cls" in
    vendor)
      [ "$DO_RENICE" -eq 1 ] || return 0
      do_renice "$a_pid"
      log "RENICE pid=$a_pid comm=$a_comm cpu=${a_pct}% class=vendor 降优先级(不冻结)"
      ;;
    app)
      [ "$DO_KILL_APP" -eq 1 ] || return 0
      # —— 前台豁免第一道：oom_score_adj 说明进程正被用户看见/使用，绝不动手 ——
      # 前台 0、可见 100、可感知 200；后台应用通常在 700-999，界线清晰
      a_adj=$(num "$(cat "/proc/$a_pid/oom_score_adj" 2>/dev/null)")
      if [ "$a_adj" -lt "$FG_EXEMPT_ADJ" ]; then
        fg_record_once "$a_pid" "$a_comm" "$a_pct" "前台/可见应用(adj=$a_adj)"
        return 0
      fi
      # systemui / 桌面 / 输入法等被终止会直接影响使用感，只降权
      acl=""
      while IFS= read -r acl; do break; done 2>/dev/null < "/proc/$a_pid/cmdline"
      case "$acl" in
        *systemui*|*launcher*|*inputmethod*|*android.process.acore*)
          do_renice "$a_pid"
          log "RENICE pid=$a_pid comm=$a_comm cpu=${a_pct}% class=app 命中豁免项($acl)，仅降优先级"
          return 0
          ;;
      esac
      # —— 前台豁免第二道：同属前台应用的其它进程也不终止 ——
      if fg_uid_match "$(proc_uid "$a_pid")"; then
        fg_record_once "$a_pid" "$a_comm" "$a_pct" "属于前台应用(uid=$(proc_uid "$a_pid"), top-app)"
        return 0
      fi
      if kill_guard "$a_comm"; then
        kill -9 "$a_pid" 2>/dev/null
        log "KILL pid=$a_pid comm=$a_comm cpu=${a_pct}% class=app adj=$a_adj 后台应用空转，系统会自行重启"
      else
        log "SKIP pid=$a_pid comm=$a_comm cpu=${a_pct}% class=app 已达每小时终止上限，本次不动"
      fi
      ;;
    native)
      if [ "$a_stage" -lt 1 ]; then
        do_renice "$a_pid"
        log "RENICE pid=$a_pid comm=$a_comm cpu=${a_pct}% class=native 第一档：降优先级"
        echo 1
        return 0
      fi
      if [ "$DO_FREEZE" -eq 1 ]; then
        a_st=$(proc_start "$a_pid")
        if freeze_pid "$a_pid"; then
          # 记 pid + 启动时刻 + 冻结时刻：pid 会被复用，解冻前要靠启动时刻认人
          echo "$a_pid $a_st $NOW" >> "$STATE/frozen.list"
          [ -f "$STATE/repeat.$a_pid" ] && extra=" 反复触发" || extra=""
          log "STOP pid=$a_pid comm=$a_comm cpu=${a_pct}% class=native 第二档：SIGSTOP 暂停(可逆)${extra}"
          echo 2
          return 0
        fi
        log "FAIL pid=$a_pid comm=$a_comm cpu=${a_pct}% 冻结不可用，保持降权并记录"
      fi
      ;;
  esac
  echo "$a_stage"
}

# ---------------- 冻结超时复查 ----------------
frozen_ttl(){
  [ -s "$STATE/frozen.list" ] || return 0
  : > "$STATE/frozen.list.new"
  while read -r fp fs fe; do
    fp=$(num "$fp"); fs=$(num "$fs"); fe=$(num "$fe")
    [ "$fp" -le 1 ] && continue
    if ! kill -0 "$fp" 2>/dev/null; then continue; fi
    # pid 复用：号还在、启动时刻对不上，说明当初那个进程早没了。
    # 这时绝不能 CONT（会打到一个同号的新进程上），直接从表里划掉。
    # 启动时刻为 0 是老格式/取不到，按"未知"处理，走正常超时解冻，不至于把进程永久挂着。
    if [ "$fs" != "0" ] && [ "$(proc_start "$fp")" != "$fs" ]; then
      log "UNFREEZE pid=$fp 原因=pid 已被复用(启动时刻不符)，不动手，直接出表"
      continue
    fi
    # 冻结时间落在未来（系统时钟回拨/时间同步）时按超时处理，避免永久暂停
    if [ "$fe" -gt $((NOW + 120)) ]; then
      if unfreeze_pid "$fp"; then
        log "UNFREEZE pid=$fp 原因=冻结时间异常(时钟回拨)，立即恢复"
      fi
      continue
    fi
    if [ $((NOW - fe)) -ge "$FREEZE_TTL" ]; then
      if unfreeze_pid "$fp"; then
        log "UNFREEZE pid=$fp 原因=冻结超时复查(${FREEZE_TTL}s)"
        touch "$STATE/repeat.$fp"
      fi
    else
      echo "$fp $fs $fe" >> "$STATE/frozen.list.new"
    fi
  done < "$STATE/frozen.list"
  # 表里没变化就不落盘：之前每轮无条件 mv 一次，白造一次 inode 轮换
  if cmp -s "$STATE/frozen.list.new" "$STATE/frozen.list"; then
    rm -f "$STATE/frozen.list.new"
  else
    mv -f "$STATE/frozen.list.new" "$STATE/frozen.list"
  fi
}

# 清理已消失进程的采样基线：按存活判定，不受 pid 复用与时间阈值影响
prune_samples(){
  for pfs in "$SAMPLES"/*; do
    [ -f "$pfs" ] || continue
    psp=${pfs##*/}
    case "$psp" in ''|*[!0-9]*) rm -f "$pfs"; continue;; esac
    [ -e "/proc/$psp" ] || rm -f "$pfs"
  done
  # 放行日志限流文件同样按存活清理
  for fgk in "$STATE"/fgk.*; do
    [ -f "$fgk" ] || continue
    fp2=${fgk##*/fgk.}
    case "$fp2" in ''|*[!0-9]*) rm -f "$fgk"; continue;; esac
    [ -e "/proc/$fp2" ] || rm -f "$fgk"
  done
}

# ---------------- 单轮扫描 ----------------
scan(){
  NOW=$(date +%s)
  # 运行目录被清理/误删时自愈，否则采样无法落盘，检测会静默失效
  [ -d "$RUN" ] || mkdir -p "$RUN" 2>/dev/null
  [ -d "$STATE" ] || mkdir -p "$STATE" 2>/dev/null
  [ -d "$SAMPLES" ] || mkdir -p "$SAMPLES" 2>/dev/null
  rot
  frozen_ttl

  observing=0
  if [ -f "$RUN/observe" ]; then
    ou=$(num "$(cat "$RUN/observe" 2>/dev/null)")
    [ "$NOW" -lt "$ou" ] && observing=1
  fi

  acted=0
  for d in /proc/[0-9]*; do
    pid=${d#/proc/}
    case "$pid" in ''|*[!0-9]*) continue;; esac
    [ "$pid" = "$$" ] && continue   # 自己
    [ "$pid" = "$PPID" ] && continue # 父进程
    [ "$pid" -le 1 ] && continue

    statline=""
    while IFS= read -r l; do statline=$l; done 2>/dev/null < "/proc/$pid/stat"
    [ -n "$statline" ] || continue
    rest=${statline##*\) }
    [ -n "$rest" ] || continue

    set -- $rest
    ppid=$2; ut=${12}; st=${13}
    case "$ut" in ''|*[!0-9]*) continue;; esac
    case "$st" in ''|*[!0-9]*) continue;; esac
    case "$ppid" in ''|*[!0-9]*) ppid=0;; esac
    # kthreadd 子进程都是内核线程，不可控也无需管
    [ "$ppid" = "2" ] && continue

    sf="$SAMPLES/$pid"
    # 首次见到该进程只存基线，避免把历史累计 CPU 时间当成瞬时占用
    if [ ! -f "$sf" ]; then
      echo "$ut $st 0 0 $NOW" > "$sf"
      continue
    fi
    put=0; ph=0; hits=0; stage=0; pts=0
    read -r put ph hits stage pts < "$sf" 2>/dev/null
    case "$put" in ''|*[!0-9]*) put=0;; esac
    case "$ph" in ''|*[!0-9]*) ph=0;; esac
    case "$hits" in ''|*[!0-9]*) hits=0;; esac
    case "$stage" in ''|*[!0-9]*) stage=0;; esac
    case "$pts" in ''|*[!0-9]*) pts=0;; esac
    if [ "$pts" -le 0 ]; then
      echo "$ut $st 0 0 $NOW" > "$sf"
      continue
    fi
    el=$((NOW - pts))
    [ "$el" -lt 1 ] && el=1

    du=$((ut - put)); [ "$du" -lt 0 ] && du=0
    ds=$((st - ph)); [ "$ds" -lt 0 ] && ds=0
    # pid 复用或重启后计数归零：清掉旧状态，避免误判成"持续命中"
    [ "$ut" -lt "$put" ] && { hits=0; stage=0; }
    # 用真实经过时间归一化，扫描自身耗时不参与误算
    pct=$(( (du + ds) * 100 / (el * HZ) ))

    # 冷进程到此结束：不读 comm/uid/exe，不做任何 fork
    if [ "$pct" -lt "$CPU_PCT" ]; then
      # 只是暂时回落不清档位，真正哑火(pct<10)才衰减回 0，避免每次重新从降权开始
      [ "$pct" -lt 10 ] && stage=0
      # 基线一动没动（这轮没吃 CPU、档位仍是 0）就不重写：
      # 之前每轮给 600+ 个 pid 各写一次，10 秒一轮，白造大量写放大
      if [ "$du" -gt 0 ] || [ "$ds" -gt 0 ] || [ "$stage" -gt 0 ]; then
        echo "$ut $st 0 $stage $NOW" > "$sf"
      fi
      continue
    fi

    hits=$((hits + 1))

    comm=""
    while IFS= read -r cl; do comm=$cl; done 2>/dev/null < "/proc/$pid/comm"
    if is_protected "$comm"; then
      echo "$ut $st 0 $stage $NOW" > "$sf"
      continue
    fi

    uid=""
    while IFS= read -r sl; do
      case "$sl" in
        Uid:*) set -- $sl; uid=$2; break;;
      esac
    done 2>/dev/null < "/proc/$pid/status"
    case "$uid" in ''|*[!0-9]*) uid=99999;; esac

    if [ "$uid" -ge 10000 ]; then
      cls=app
    else
      # 非 app 不再一刀切当"厂商常驻只记录"：uid 2000(shell)/1000(system) 下
      # 跑的失控脚本原来会永远落进 sys，等于永不处置。这里按 exe 判：
      # shell 解释器一律 native（降权→暂停，可逆），其余保持原来的系统/vendor 分类。
      if [ ! -e "/proc/$pid/exe" ]; then
        echo "$ut $st 0 $stage $NOW" > "$sf"
        continue
      fi
      exe=$(readlink "/proc/$pid/exe" 2>/dev/null)
      case "$exe" in *procguard*) echo "$ut $st 0 $stage $NOW" > "$sf"; continue;; esac
      if [ -z "$exe" ]; then
        cls=kernel
      elif is_shell_exe "$exe"; then
        cls=native
      elif is_system_path "$exe"; then
        if is_vendor "$comm"; then cls=vendor; else cls=sys; fi
      elif is_vendor "$comm" || is_vendor "$exe"; then
        cls=vendor
      else
        cls=native
      fi
    fi

    if [ "$ENABLE" -eq 1 ] && [ "$observing" -eq 0 ] && [ "$hits" -ge "$HIT_WINDOWS" ]; then
      if [ "$acted" -lt "$MAX_ACTIONS" ]; then
        newstage=$(act "$pid" "$cls" "$comm" "$pct" "$stage")
        case "$newstage" in
          ''|*[!0-9]*) ;;
          *) stage=$newstage ;;
        esac
        hits=0
        acted=$((acted + 1))
      fi
    fi

    echo "$ut $st $hits $stage $NOW" > "$sf"
  done

  SWEEPS=$((SWEEPS + 1))
  if [ "$SWEEPS" -ge 6 ]; then
    SWEEPS=0
    prune_samples
  fi
  echo "$NOW" > "$RUN/mon.hb"
}

# ---------------- 主循环 ----------------
run_loop(){
  echo $$ > "$RUN/mon.pid"
  log "START pid=$$ interval=${INTERVAL}s threshold=${CPU_PCT}% hz=$HZ"
  if [ -f "$RUN/.cfgbad" ]; then
    rm -f "$RUN/.cfgbad"
    log "CFG 配置项存在非法值，已回落默认并夹到合法区间（interval=${INTERVAL}s threshold=${CPU_PCT}% hit=${HIT_WINDOWS} ttl=${FREEZE_TTL}s）"
  fi
  while true; do
    [ -f "$RUN/stopped" ] && { log "STOP 收到停止标记"; break; }
    # 父进程存活校验：supervisor 消失即自毁，不留孤儿
    if [ -n "$PPID" ] && [ "$PPID" -gt 1 ] && ! kill -0 "$PPID" 2>/dev/null; then
      log "EXIT 父进程 $PPID 已消失，自毁退出"
      break
    fi
    scan
    sleep "$INTERVAL"
  done
  rm -f "$RUN/mon.pid"
  log "EXIT 监控退出"
}

# ---------------- 一次性诊断 ----------------
once(){
  NOW=$(date +%s)
  lim=${2:-25}
  case "$lim" in ''|*[!0-9]*) lim=25;; esac
  echo "PID      UID    CPU_TICKS  CLASS    COMM"
  for d in /proc/[0-9]*; do
    pid=${d#/proc/}
    case "$pid" in ''|*[!0-9]*) continue;; esac
    [ "$pid" = "$$" ] && continue
    [ "$pid" -le 1 ] && continue
    statline=""
    while IFS= read -r l; do statline=$l; done 2>/dev/null < "/proc/$pid/stat"
    [ -n "$statline" ] || continue
    comm=""
    while IFS= read -r cl; do comm=$cl; done 2>/dev/null < "/proc/$pid/comm"
    rest=${statline##*\) }
    set -- $rest
    ppid=$2; ut=$(num "${12}"); st=$(num "${13}")
    total=$(( (ut + st) * 10 / HZ ))   # 累计 CPU 时间（十分之一秒）
    uid=$(num "$(stat -c %u "/proc/$pid" 2>/dev/null)")
    exe=$(readlink "/proc/$pid/exe" 2>/dev/null)
    if [ "$uid" -ge 10000 ]; then cls=app
    elif [ -z "$exe" ] || [ "$ppid" = "2" ]; then cls=kernel
    elif [ "$uid" = "0" ] && is_shell_exe "$exe"; then cls=native
    elif is_system_path "$exe"; then cls=sys
    elif is_vendor "$comm" || is_vendor "$exe"; then cls=vendor
    else cls=native; fi
    printf "%-8s %-6s %-10s %-8s %s\n" "$pid" "$uid" "$total" "$cls" "$comm"
  done | sort -k3 -nr | head -n "$lim"
}

case "$1" in
  monitor) run_loop ;;
  once) once "$@" ;;
  unfreeze) freeze_all_off ;;
  *) echo "用法: procguard.sh monitor|once|unfreeze" ;;
esac
