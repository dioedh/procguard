# 更新日志

## v0.2.4 (2026-12-12)

首个对外发布的 v0.2.x 版本（v0.2.2 / v0.2.3 是本地中间包，未发布，不单列）。

- **打点迁出模块目录**：生命周期打点由模块目录改写到 `/data/adb/procguard/run`（`service.sh` 的 `MARK=$RUN`）。模块目录升级时整体替换，写在里面的运行记录会一起丢。
- **前台豁免第二道换实现**：删除 `dumpsys` 四级回退（`topResumedActivity` → `mResumedActivity` → `mCurrentFocus` → `mFocusedApp`），改为 `fg_uid_match()` 直接读 `/dev/cpuset/top-app/tasks` 的 tid 反查 uid 比对，零 fork、单轮不再额外起进程；顺带消掉未初始化变量 `FG_PKG_AT` 导致的 `bad number` 报错。读不到该 cpuset 时这一道不生效，由 `oom_score_adj` 那道兜住。
- **冻结表改三列并防 pid 复用**：`frozen.list` 由 `pid 冻结时刻` 改为 `pid 启动时刻 冻结时刻`。解冻前读 `/proc/<pid>/stat` 第 22 字段核对启动时刻，不符则只写日志 `UNFREEZE ... 原因=pid 已被复用(启动时刻不符)`，绝不对陌生进程发 `SIGCONT`。`frozen_ttl`、`uninstall.sh`、`verify.sh` 四处同步。
- **失控脚本不再漏抓**：非 app、非 root 的进程按 exe 判断；`sh`、`busybox` 这类解释器归入 `native` 档，uid 1000/2000 长期占满 CPU 的脚本不会因为"不是 root 起的"被永久放过。
- **减少无谓写入**：`/proc/<pid>/stat` 的 `utime+stime` 未变且档位为 0 时不落采样文件；`frozen.list` 用 `cmp -s` 比对，内容没变不重写。闪存写入量与日志噪声同步下降。
- **验收与卸载跟着加严**：`verify.sh` 扩到 19 条，冻结表检查支持三列并核对启动时刻；`uninstall.sh` 同样先校验再 `SIGCONT`，不会在卸载时误恢复别人。
- 仓库 `tools/` 随骨架检测套件更新（`check.ps1` / `verify.ps1` / `deploy.ps1` / `detect.ps1`，均不进模块包）。

## 发布记录 · v0.2.4 回滚计划

- **触发条件**：升级后 `pgctl.sh status` 无输出，或三进程缺一，或心跳超过 `INTERVAL*3+20` 秒不更新；或同一 uid 的应用确实在 `top-app` 里却被 `STOP`（误冻结）；或开机 5 分钟内 `/data/adb/procguard/run/service.start` 未生成。
- **回滚步骤**：`adb push dist/procguard-v0.2.1.zip /data/local/tmp/` → `adb shell su -c "magisk --install-module /data/local/tmp/procguard-v0.2.1.zip"` → 重启手机 → `.\tools\verify.ps1 -Device <序列号>` 确认 6 项 0 失败。只是误冻结时不必回滚：`su -c /data/adb/modules/procguard/bin/pgctl.sh unfreeze` 立即恢复全部被暂停进程。
- **恢复时间目标**：误冻结类 1 分钟内 `unfreeze` 恢复；整包回滚 10 分钟内回到 v0.2.1 可用状态。

## v0.2.1 (2026-12-10)

- 修正 `versionCode` 递增规则（与 version 同步 +1），避免后续版本被判为降级。
- 打包改由基线 `build.ps1` 生成：zip 内写入 Unix 权限位（`*.sh` 0755、其余 0644），不再依赖安装器补权限。
- 产物命名与目录统一为 `dist/<id>-<version>.zip`。
- 修正脚本头注释中的旧版本号与已废弃的 cgroup 冻结描述。
- 仓库内新增 `tools/detect.ps1` 检测脚本（不进模块包）。

## v0.2.0 (2026-12-08)

- **模块域豁免**：`/proc/<pid>` 的 exe、cwd 或 cmdline 任一指到 `/data/adb/modules/` 时只记录不处置，修复冻结其它模块 `sleep`/`tr` 的跨模块误伤。
- **前台豁免**（修复前台播放视频被误杀）：`oom_score_adj < FG_EXEMPT_ADJ` 一律放行；同 UID（前台应用）的进程同样放行；放行日志 30 分钟限一条。
- **息屏前台解析**：前台包名四级回退，空结果缓存 60 秒，息屏时第二道闸门不再静默失效。
- **配置自愈**：`config.conf` 缺失时启动即重建默认配置。
- **配置兜底**：数值非法（`abc`、`80%`）回落默认并夹到合法区间，修复坏配置导致 `sleep` 立即返回、监控空转烧 CPU。
- **监控自愈**：supervisor 按心跳年龄（`INTERVAL*3+20`）判定卡死并重拉。
- **目录自愈**：`run/samples` 被删后每轮自动重建。
- **时钟回拨**：冻结时间落在未来时立即解冻。
- **反向守卫**：新增 `service.sh --guard`，15 秒巡检 supervisor，并看 `service.hb` 心跳；主控与守卫互相盯守。

## v0.1.1 (2026-12-02)

首个版本。

- 只读采样 `/proc`，按 utime+stime 差分计算单核占用，连续 2 窗口 ≥80% 命中。
- 按类别分级处置：内核/系统只记录、厂商常驻只降权、应用可终止、原生守护与失控脚本降权后 `SIGSTOP`。
- 硬白名单 + pid≤1 + 自身/父进程排除。
- supervisor 单实例守护、心跳、监控进程被杀自动拉起。
- 日志 512KB 轮转，采样基线 60 分钟清理。
- 卸载时 `SIGCONT` 恢复全部被暂停进程。

真机修复（装机后逐轮实测）：

- 修复 `#*(` 被 mksh 当扩展通配解析导致的语法失败。
- 修复 `$12`/`$13` 被解析为 `${1}`+数字导致 CPU 恒为 0。
- 修复非数字 `/proc` 条目导致数值比较报错。
- 首轮采样只存基线，修复把累计 CPU 当瞬时占用（曾出现 409%）。
- 扫描耗时由 5.7 秒降到约 200ms（跳过内核线程、冷进程零 fork）。
- 修复档位被冷分支清零、永远到不了第二档。
- ColorOS `/dev/freezer` 假冻结，第二档改用 `SIGSTOP`/`SIGCONT`。
