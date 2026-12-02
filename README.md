# 进程守护 ProcGuard

Magisk / KernelSU 模块：找出手机上**任何**把 CPU 长期占满的进程——失控脚本、卡死的原生守护、某个 App——然后按类别分级处置。系统进程只记录，永不动手。

## 为什么不是"自动杀进程"

自动杀进程是最容易出事故的做法：杀错系统进程直接软重启，杀错状态残留一堆半死进程。这个模块的第二档是 `SIGSTOP` 暂停——进程原地停住、CPU 归零、随时 `SIGCONT` 恢复，和杀掉的差别是**可逆**。

## 判定方式

- 每 5 秒读一次 `/proc/[pid]/stat` 的 `utime+stime` 差分，除以真实经过时间得到单核占用百分比。
- 连续 2 个采样窗口 ≥ 80% 才算命中，编译、解压这类短时峰值不会触发。
- 不看"可疑名单"，新出现的陌生进程一样能抓。
- 首次见到的进程只记基线，不把历史累计 CPU 时间当成瞬时占用。

## 按类别分级处置

| 类别 | 判定 | 处置 |
|---|---|---|
| 内核线程 | 无 exe 或 `ppid=2` | 只写日志 |
| 系统进程 | exe 在 `/system`、`/vendor`、`/apex` 等 | 只写日志 |
| 厂商常驻 | 名字含 oplus/coloros/qti/perfd/thermal 等 | 只降优先级，不冻结 |
| 应用进程 | uid ≥ 10000 | 可 `kill -9`，每小时 3 次上限，10 分钟 8 次转观察模式 |
| 原生守护 / 失控脚本 | root 且跑在 `/data` 下的 sh、busybox 等 | 第一档降权 + background cpuset，第二档 `SIGSTOP`，900 秒后自动复查 |

`systemui`、桌面、输入法即使命中空转也只降权，不终止，避免界面重启。

## 硬白名单

`init` `kthreadd` `zygote` `zygote64` `system_server` `surfaceflinger` `audioserver` `mediaserver` `netd` `vold` `logd` `kswapd0` `magiskd` `ksud` `apd`，以及 pid ≤ 1、自身与父进程。

## 安装

1. 仓库根目录即模块内容，把根目录打包成 zip（内含 `module.prop`、`customize.sh` 等）后用 Magisk / KernelSU 安装。
2. 重启手机，模块自动常驻，无需手动配置。
3. 打开终端查看：`su -c /data/adb/modules/procguard/bin/pgctl.sh status`

## 命令

```sh
/data/adb/modules/procguard/bin/pgctl.sh status      # 状态 + 最近日志
/data/adb/modules/procguard/bin/pgctl.sh top 20      # 当前 CPU 占用前 20
/data/adb/modules/procguard/bin/pgctl.sh log 100     # 最近 100 行日志
/data/adb/modules/procguard/bin/pgctl.sh unfreeze    # 恢复全部被暂停进程
/data/adb/modules/procguard/bin/pgctl.sh dryrun on    # 只记录不处置
/data/adb/modules/procguard/bin/pgctl.sh stop|start|restart
```

## 配置

`/data/adb/procguard/config.conf`，改完 `pgctl.sh restart` 生效：

| 键 | 默认 | 说明 |
|---|---|---|
| `INTERVAL` | 5 | 采样间隔（秒），调大省电但检出变慢 |
| `HIT_WINDOWS` | 2 | 连续命中窗口数 |
| `CPU_PCT` | 80 | 命中阈值（单核百分比） |
| `DO_RENICE` / `DO_FREEZE` / `DO_KILL_APP` | 1 | 各档处置开关 |
| `DRY_RUN` | 0 | 1 = 只记录不处置 |
| `KILL_CAP_HOUR` | 3 | 同一应用每小时终止上限 |
| `MAX_ACTIONS` | 5 | 单轮最多处置数 |
| `FREEZE_TTL` | 900 | 暂停多少秒后自动复查 |
| `LOG_MAX_KB` / `LOG_KEEP` | 512 / 2 | 日志上限与保留份数 |

## 可靠性

- supervisor 单实例守护，监控进程被杀 10 秒内自动拉起，心跳写文件。
- 监控进程校验父进程存活，supervisor 消失即自毁，不留孤儿。
- 日志超限自动轮转，采样目录每小时清理死进程基线。
- 卸载脚本先 `SIGCONT` 恢复所有被暂停进程，再删数据目录。

## 实测数据（一台 ColorOS 设备）

- 一次全量扫描约 200ms，自身开销 ≈ 单核 2%（1000 个进程规模）。
- 失控脚本：`RENICE` → 11 秒后 `STOP`，`STAT=T`、CPU 0%，`unfreeze` 后立即回到 `R`。
- 非 root（uid 2000）进程只出 `RECORD`，`NI` 仍为 0、状态 `R`，未被触碰。
- ColorOS 的 `/dev/freezer` 只进 `FREEZING` 不真正停机，故第二档改用 `SIGSTOP`。

## 已知限制

- 只看 CPU，不处理内存缓慢泄漏。
- 不采样温度与耗电。
- 应用终止档需要真实 app uid 才能触发，测试环境无法伪造，仅做过代码路径审查。
