#!/system/bin/sh
# 安装收尾：解包、权限、首次配置生成。不做任何联网动作。

SKIPUNZIP=1
ui_print "- 进程守护 ProcGuard 安装中"

unzip -o "$ZIPFILE" -x 'META-INF/*' -d "$MODPATH" >/dev/null 2>&1

set_perm_recursive "$MODPATH" 0 0 0755 0644
set_perm "$MODPATH/service.sh" 0 0 0755
set_perm "$MODPATH/uninstall.sh" 0 0 0755
set_perm "$MODPATH/action.sh" 0 0 0755
set_perm "$MODPATH/verify.sh" 0 0 0755
set_perm "$MODPATH/bin/procguard.sh" 0 0 0755
set_perm "$MODPATH/bin/pgctl.sh" 0 0 0755

mkdir -p /data/adb/procguard/run /data/adb/procguard/log /data/adb/procguard/state /data/adb/procguard/run/samples
chmod 0755 /data/adb/procguard /data/adb/procguard/run /data/adb/procguard/log /data/adb/procguard/state

# 配置只在缺失时生成，升级不覆盖用户改过的阈值
if [ ! -f /data/adb/procguard/config.conf ]; then
  cat > /data/adb/procguard/config.conf <<'EOF'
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
  chmod 0644 /data/adb/procguard/config.conf
fi

ui_print "- 安装完成，重启后自动生效"
ui_print "- 配置: /data/adb/procguard/config.conf"
ui_print "- 日志: /data/adb/procguard/log/procguard.log"
