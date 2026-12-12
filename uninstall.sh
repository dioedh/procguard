#!/system/bin/sh
# 卸载清理：停监控、解冻所有被冻结进程、删数据目录。不留残留。

DATA=/data/adb/procguard

# 先解冻，避免被冻结的进程在模块移除后一直挂着
if [ -f "$DATA/state/frozen.list" ]; then
  while read -r fp fs fe; do
    case "$fp" in ''|*[!0-9]*) continue;; esac
    # 只恢复"还是当初被冻结的那个进程"：pid 会被复用，盲发 CONT 会影响到无关进程
    if [ -n "$fs" ] && [ "$fs" != "0" ]; then
      stl=""
      while IFS= read -r sl; do stl=$sl; done 2>/dev/null < "/proc/$fp/stat"
      set -- ${stl##*\) }
      [ "${20}" = "$fs" ] || continue
    fi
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

# 守卫进程：不清掉会在数据目录删除后把 supervisor 重新拉起来
gp=$(cat "$DATA/run/guard.pid" 2>/dev/null)
case "$gp" in ''|*[!0-9]*) gp="" ;; esac
if [ -n "$gp" ] && grep -q 'procguard/service.sh' "/proc/$gp/cmdline" 2>/dev/null; then
  kill -9 "$gp" 2>/dev/null
fi
[ -n "$sp" ] && kill -9 "$sp" 2>/dev/null

sleep 2
rm -rf "$DATA"
