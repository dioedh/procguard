#!/system/bin/sh
# KSU/Magisk 模块动作按钮：打印一次当前状态。

PG_ROOT=${0%/*}
"$PG_ROOT/bin/pgctl.sh" status
