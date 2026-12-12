# ProcGuard 功能清单

一行一项功能。「由谁保证」三个取值：

- `verify` —— 模块根目录 `verify.sh` 里有同名检查项（`名称|OK|` / `名称|FAIL|`），`check.ps1` 会对账
- `manual` —— 只能人工确认，机器不管
- `log` —— 只看日志证据（本模块不用，zip 型验收走 `verify.sh`）

| 功能 | 由谁保证 | 说明 |
|---|---|---|
| 落位 | verify | module.prop、service.sh、bin/procguard.sh、bin/pgctl.sh、config.conf 齐全 |
| 三进程 | verify | supervisor + monitor + guard 都存活，且命令行与 pid 文件对得上 |
| 心跳 | verify | mon.hb 与 service.hb 都新鲜，超 INTERVAL*3+20 判失效 |
| 配置 | verify | 14 项配置齐全、均为整数，INTERVAL 3–3600、CPU_PCT 1–100 |
| 冻结表 | verify | frozen.list 里留档的 pid 全部真实存在，死 pid 不滞留 |
| 日志 | verify | procguard.log / supervisor.log / monitor.out 末 200 行无 shell 级报错 |
| 采样 | verify | run/samples 存在且可写（监控进程靠它算 CPU 差分） |
| 单实例与互盯自愈 | manual | supervisor、guard 相互重拉，需真杀进程才能观察，`pgctl.sh start/stop` 可复现 |
| 分级处置：内核/系统只记录 | manual | 要真造高占用系统进程，风险高，人工抽日志确认 |
| 分级处置：厂商常驻只降权 | manual | 需真实厂商服务空转场景 |
| 分级处置：应用可终止 | manual | 需可调试的三方应用，本机 `run-as` 不可用，靠日志实证 |
| 分级处置：原生守护先降权再暂停 | manual | 用 setsid 造靶子 + `FREEZE_TTL` 缩短后观察 frozen.list |
| 前台应用豁免 | manual | 依赖真实前台 oom_score_adj，靶子进程伪造不出 |
| 模块域豁免 | manual | 靶子 exe/cwd/cmdline 指向 /data/adb/modules/ 下才生效 |
| 终止频率上限 | manual | 每小时 3 次、转观察模式，需连续造命中 |
| SIGSTOP 超时自动解冻 | manual | 到期解冻靠 trap，缩短 TTL 后观察 |
| DRY_RUN 只记不动 | manual | 开关后对比日志与实际行动 |
| 白名单 15 项 | manual | 名单内进程一律不处置 |
