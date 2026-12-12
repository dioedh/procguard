# 进程守护 ProcGuard

Magisk / KernelSU 模块：找出手机上**任何**把 CPU 长期占满的进程——失控脚本、卡死的原生守护、某个 App——然后按类别分级处置。系统进程只记录，永不动手。

不含 WebUI，没有任何前端页面；全部通过命令行与配置文件操作。

## 为什么不是"自动杀进程"

自动杀进程是最容易出事故的做法：杀错系统进程直接软重启，杀错状态残留一堆半死进程。

这个模块的处置分档，最重的一档是 `SIGSTOP` 暂停——进程原地停住、CPU 归零、随时 `SIGCONT` 恢复，与"杀掉"的区别是**完全可逆**，超时还会自动解冻复查。

## 判定方式

- 每 `INTERVAL` 秒（默认 10 秒）读一次 `/proc/[pid]/stat` 的 `utime+stime` 差分，除以真实经过时间得到单核占用百分比。
- 连续 `HIT_WINDOWS` 个窗口（默认 2）≥ `CPU_PCT`（默认 80%）才算命中，编译、解压这类短时峰值不会触发。
- 不看"可疑名单"，新出现的陌生进程一样能抓。
- 首次见到的进程只记基线，不把历史累计 CPU 时间当成瞬时占用。
- pid 复用、进程重启导致计数回退时自动清状态，不会被误判成持续命中。

## 按类别分级处置

| 类别 | 判定 | 处置 |
|---|---|---|
| 内核线程 | 无 exe 或 `ppid=2` | 只写日志 |
| 系统进程 | exe 在 `/system`、`/vendor`、`/apex` 等 | 只写日志 |
| 厂商常驻 | 名字含 oplus/coloros/qti/perfd/thermal 等 | 只降优先级，不冻结 |
| 应用进程 | uid ≥ 10000 | 可 `kill -9`，每小时 3 次上限，10 分钟 8 次转观察模式 |
| 原生守护 / 失控脚本 | root 且跑在 `/data` 下的 sh、busybox 等 | 第一档降权 + background cpuset，第二档 `SIGSTOP`，超时后自动解冻复查 |

`systemui`、桌面、输入法即使命中空转也只降权，不终止，避免界面重启。

## 两类豁免

**前台应用豁免**：正在被用户使用的应用绝不被杀。

- 第一道：`oom_score_adj` 低于 `FG_EXEMPT_ADJ`（默认 300）一律放行，覆盖前台 0 / 可见 100 / 可感知 200。
- 第二道：解析当前前台包名后，同 UID 的其它进程同样放行。
- 第二道不调 `dumpsys`、不解析包名：直接读 `/dev/cpuset/top-app/tasks` 里在跑的 tid，反查其 uid 与目标进程比对，零 fork、单轮不额外起进程；读不到该 cpuset 时这一道不生效，由第一道的 `oom_score_adj` 兜住。
- 放行只记一条 `RECORD`，同一 pid 30 分钟限一条，不刷屏。

**模块域豁免**：任何从 `/data/adb/modules/` 下跑起来的进程——别的模块的 `sleep`、`tr`、守护脚本——只记录、永不处置。避免一个模块把另一个模块的服务冻死。

## 硬白名单

`init` `kthreadd` `zygote` `zygote64` `system_server` `surfaceflinger` `audioserver` `mediaserver` `netd` `vold` `logd` `kswapd0` `magiskd` `ksud` `apd`，以及 pid ≤ 1、自身与父进程。

## 安装

1. 从 Releases 下载 `procguard-v*.zip`，用 Magisk / KernelSU 安装。
2. 重启手机，模块自动常驻，无需手动配置。
3. 查看状态：`su -c /data/adb/modules/procguard/bin/pgctl.sh status`

Magisk 里点模块的「操作」按钮同样会执行 `pgctl.sh status` 并显示结果。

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
| `INTERVAL` | 10 | 采样间隔（秒），调大省电但检出变慢，最小 3 |
| `HIT_WINDOWS` | 2 | 连续命中窗口数 |
| `CPU_PCT` | 80 | 命中阈值（单核百分比） |
| `DO_RENICE` / `DO_FREEZE` / `DO_KILL_APP` | 1 | 各档处置开关 |
| `FG_EXEMPT_ADJ` | 300 | 前台豁免线，`oom_score_adj` 低于它不终止 |
| `DRY_RUN` | 0 | 1 = 只记录不处置 |
| `KILL_CAP_HOUR` | 3 | 同一应用每小时终止上限 |
| `MAX_ACTIONS` | 5 | 单轮最多处置数 |
| `FREEZE_TTL` | 900 | 暂停多少秒后自动解冻复查 |
| `LOG_MAX_KB` / `LOG_KEEP` | 512 / 2 | 日志上限与保留份数 |

配置缺失会自动重建；写成 `abc`、`80%` 这类非法值时回落默认并夹到合法区间，同时在日志留一条 `CFG` 提示，不会导致监控空转。

## 可靠性

- supervisor 单实例守护监控进程，心跳写文件；心跳超过 `INTERVAL*3+20` 秒未更新（被暂停/卡死）就杀掉重拉。
- 监控进程校验父进程存活，supervisor 消失即自毁，不留孤儿。
- 反向守卫 `service.sh --guard` 独立于父进程，每 15 秒巡检 supervisor，失联或心跳超 60 秒即重新拉起；主控与守卫互相盯守。
- 采样目录、运行目录被误删后自动重建，检测不会静默失效。
- 冻结时间落在未来（时钟回拨）时按超时处理，立即解冻，不会永久暂停。
- 安装落位固定：模块本体只写 `/data/adb/modules/procguard/`，运行数据只写 `/data/adb/procguard/`（`run/`、`log/`、`state/`、`run/samples/`），不碰 `/system`、`/sdcard`、`/data/local/tmp`。
- 冻结表落盘为 `/data/adb/procguard/state/frozen.list`，一行三列 `pid 启动时刻 冻结时刻`；解冻前核对启动时刻，pid 已被复用就不动手，只写日志。冻结表里留档的 pid 全部真实存在，死 pid 不滞留。- 日志按容量轮转；死进程的采样基线与限流文件按存活清理。
- 卸载时先 `SIGCONT` 恢复所有被暂停进程，再停进程、删数据目录。

## 实测数据（一台 ColorOS 设备）

- 一次全量扫描约 200ms，自身三进程合计开销 ≈ 单核 2%。
- 失控脚本：`RENICE` → `STOP`（`STAT=T`、CPU 0%）→ 超时 `UNFREEZE` 自动回到 `R`。
- 模块域靶子（cwd 在 `/data/adb/modules/` 下）全程 `R`、`NI=0`，同轮普通靶子被冻结，对照成立。
- ColorOS 的 `/dev/freezer` 只进 `FREEZING` 不真正停机，故第二档改用 `SIGSTOP`。

## 检测

`tools/` 下三个脚本随仓库提供，都不进模块包：

```powershell
.\tools\check.ps1 -Root .          # 打包前静态全量：包内结构、版本、验收项对账
.\tools\verify.ps1 -Device <序列号> # 装机后运行态：安装、启用、执行、进程、功能、日志
.\tools\deploy.ps1 -Zip dist\procguard-v*.zip -Activate -Device <序列号>   # 装机并热激活
```

`tools/detect.ps1` 是合并入口，一次铺全静态、装机、运行态三层：

```powershell
.\tools\detect.ps1                # 一轮
.\tools\detect.ps1 -Rounds 2      # 循环两轮
.\tools\detect.ps1 -StaticOnly    # 只查本地与包，不碰设备
```

模块自身还带 `verify.sh`（19 条验收项，`su -c sh /data/adb/modules/procguard/verify.sh`），`verify.ps1` 的功能段调的就是它。

## 已知限制

- 只看 CPU，不处理内存缓慢泄漏。
- 不采样温度与耗电。
- 应用终止档需要真实 app uid 才能触发，测试环境无法伪造，仅做过代码路径审查。
- 主控与守卫**同时**被强杀（整目录清理、批量 `pkill -9`）时无人可救，需重启手机。
