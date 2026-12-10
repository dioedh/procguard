<#
  ProcGuard · 检测脚本
  按骨架仓（magisk-module-baseline）tools/ 约定实现：PowerShell + UTF-8 BOM，
  放在模块 tools\ 下，build.ps1 的 excludeDirs 会自动排除，不进 zip。

  用法:
    .\tools\detect.ps1                 静态 + 装机态 + 运行态，一轮
    .\tools\detect.ps1 -Rounds 2       循环 2 轮，每轮重新注入靶子
    .\tools\detect.ps1 -StaticOnly     只查本地源码与 dist 包，完全不碰设备
    .\tools\detect.ps1 -SkipBehavior   静态 + 装机态，不做靶子注入
    .\tools\detect.ps1 -Adb <路径>     指定 adb.exe

  约束:
    - 不改模块源码；FREEZE_TTL 临时改动在退出时还原
    - 靶子进程用后即清，不留在设备上
    - 不重启设备，全部热检测
    - 有 FAIL 时 exit 1
#>
param(
    [int]$Rounds = 1,
    [switch]$StaticOnly,
    [switch]$SkipBehavior,
    [string]$Adb = '',
    [string]$Root = ''
)

$ErrorActionPreference = 'Stop'
if (-not $Root) { $Root = Split-Path -Parent $PSScriptRoot }
$Root = (Resolve-Path -LiteralPath $Root).Path
$ModId = 'procguard'
$ModDir = "/data/adb/modules/$ModId"
$DataDir = "/data/adb/$ModId"

# ---------------- 结果收集 ----------------
$script:results = New-Object System.Collections.Generic.List[object]
function Add-Res([string]$id, [string]$name, [string]$state, [string]$detail) {
    $script:results.Add([pscustomobject]@{ ID = $id; 项 = $name; 结论 = $state; 证据 = $detail })
}
function Set-Res([string]$id, [string]$name, [bool]$ok, [string]$detail) {
    if ($ok) { Add-Res $id $name 'PASS' $detail } else { Add-Res $id $name 'FAIL' $detail }
}

# ---------------- adb ----------------
function Resolve-Adb {
    if ($Adb) {
        if (Test-Path -LiteralPath $Adb) { return $Adb }
        throw "指定的 adb 不存在: $Adb"
    }
    foreach ($c in @('C:\Users\83845\platform-tools\adb.exe',
                     (Join-Path $env:LOCALAPPDATA 'Android\Sdk\platform-tools\adb.exe'))) {
        if (Test-Path -LiteralPath $c) { return $c }
    }
    $cmd = Get-Command adb -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return $null
}

function Invoke-Sh([string]$Body) {
    # 经 sh -s 走 stdin，不往手机推任何脚本文件
    $r = @($Body | & $script:adb shell "su -c 'sh -s'" 2>&1)
    return $r
}

function Get-Prop([string]$text) {
    $h = @{}
    foreach ($l in ($text -split "`r?`n")) {
        if ($l -match '^\s*([A-Za-z0-9_.-]+)\s*=(.*)$') { $h[$Matches[1]] = $Matches[2].Trim() }
    }
    return $h
}

function Get-ZipFlags([string]$zipPath) {
    # .NET 的 ZipArchiveEntry 不公开通用位标志（Flags 是内部字段），
    # 直接解析中央目录才能在打包前确认 使用说明.txt 的 UTF-8(EFS) 位。
    $h = @{}
    $b = [IO.File]::ReadAllBytes($zipPath)
    $i = 0
    while ($i -lt $b.Length - 46) {
        if ($b[$i] -eq 0x50 -and $b[$i + 1] -eq 0x4B -and $b[$i + 2] -eq 0x01 -and $b[$i + 3] -eq 0x02) {
            $flags = $b[$i + 8] + $b[$i + 9] * 256
            $nlen = $b[$i + 28] + $b[$i + 29] * 256
            $xlen = $b[$i + 30] + $b[$i + 31] * 256
            $clen = $b[$i + 32] + $b[$i + 33] * 256
            if ($i + 46 + $nlen -le $b.Length) {
                $name = [Text.Encoding]::UTF8.GetString($b, $i + 46, $nlen)
                $h[$name] = $flags
            }
            $i = $i + 46 + $nlen + $xlen + $clen
        } else {
            $i++
        }
    }
    return $h
}

# ================= 静态面 =================
$propLocal = Join-Path $Root 'module.prop'
$propText = Get-Content -LiteralPath $propLocal -Raw -Encoding UTF8
$prop = Get-Prop $propText

# -- S1 module.prop --
$miss = @()
foreach ($k in @('id', 'name', 'version', 'versionCode', 'author', 'description')) {
    if (-not $prop.ContainsKey($k) -or [string]::IsNullOrWhiteSpace($prop[$k])) { $miss += $k }
}
if ($miss.Count -gt 0) {
    Add-Res 'S1' 'module.prop 字段' 'FAIL' ('缺少或为空: ' + ($miss -join ','))
} else {
    $segs = ($prop['version'] -replace '^v', '') -split '\.'
    $badSeg = @($segs | Where-Object { $_ -notmatch '^\d$' })
    $idOk = $prop['id'] -cmatch '^[a-z][a-z0-9._-]*$'
    $codeOk = $prop['versionCode'] -match '^\d+$'
    if ($badSeg.Count -eq 0 -and $idOk -and $codeOk) {
        Add-Res 'S1' 'module.prop 字段' 'PASS' ("id={0} version={1} code={2}" -f $prop['id'], $prop['version'], $prop['versionCode'])
    } else {
        $why = @()
        if (-not $idOk) { $why += 'id 非小写合法' }
        if ($badSeg.Count -gt 0) { $why += 'version 每段须一位数字' }
        if (-not $codeOk) { $why += 'versionCode 非整数' }
        Add-Res 'S1' 'module.prop 字段' 'FAIL' ($why -join '; ')
    }
}

# -- S2 安装模式 --
$hasCustom = Test-Path -LiteralPath (Join-Path $Root 'customize.sh')
$hasUb = Test-Path -LiteralPath (Join-Path $Root 'META-INF\com\google\android\update-binary')
$hasUs = Test-Path -LiteralPath (Join-Path $Root 'META-INF\com\google\android\updater-script')
$hasFn = Test-Path -LiteralPath (Join-Path $Root 'common\functions.sh')
if ($hasUb -and $hasUs -and $hasCustom -and $hasFn) { $mode = 'MMT' }
elseif ($hasUb -and $hasUs -and $hasCustom) { $mode = '极简' }
elseif ($hasCustom) { $mode = 'Magisk 原生' }
else { $mode = '' }
Set-Res 'S2' '安装模式可判定' ([bool]$mode) $(if ($mode) { "$mode 模式，customize.sh 存在=$hasCustom" } else { '既无 META-INF 也无 customize.sh' })

# -- S3 shell 脚本 shebang --
$shellFiles = @(Get-ChildItem -LiteralPath $Root -Recurse -File -Filter *.sh |
    Where-Object { $_.FullName -notlike '*\dist\*' -and $_.FullName -notlike '*\tools\*' })
$noShebang = @()
foreach ($f in $shellFiles) {
    $first = Get-Content -LiteralPath $f.FullName -TotalCount 1
    if ($first -notmatch '^#!') { $noShebang += $f.Name }
}
if ($shellFiles.Count -eq 0) { Add-Res 'S3' '脚本 shebang' 'FAIL' '没有任何 .sh' }
else { Set-Res 'S3' '脚本 shebang' ($noShebang.Count -eq 0) $(if ($noShebang.Count -eq 0) { "$($shellFiles.Count) 个 .sh 全部带 shebang" } else { '缺 shebang: ' + ($noShebang -join ',') }) }

# -- S4 换行符 / BOM --
$encScan = @(Get-ChildItem -LiteralPath $Root -Recurse -File |
    Where-Object { $_.Extension -in @('.sh', '.prop') -or $_.Name -in @('update-binary', 'updater-script') } |
    Where-Object { $_.FullName -notlike '*\dist\*' -and $_.FullName -notlike '*\tools\*' })
$encBad = @()
foreach ($f in $encScan) {
    $b = [IO.File]::ReadAllBytes($f.FullName)
    $crlf = 0
    for ($i = 1; $i -lt $b.Length; $i++) { if ($b[$i] -eq 10 -and $b[$i - 1] -eq 13) { $crlf++ } }
    $bom = ($b.Length -ge 3 -and $b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF)
    if ($crlf -gt 0) { $encBad += "$($f.Name)=CRLF($crlf)" }
    if ($bom) { $encBad += "$($f.Name)=BOM" }
}
Set-Res 'S4' 'LF 与无 BOM' ($encBad.Count -eq 0) $(if ($encBad.Count -eq 0) { "$($encScan.Count) 个文件合规" } else { $encBad -join ', ' })

# -- S5 危险命令 --
$rules = @(
    @{ P = '(?m)rm\s+-[a-zA-Z]*[rf][a-zA-Z]*\s+/\s*(\*|$)'; D = '删除根目录' },
    @{ P = '(?m)>\s*/system/'; D = '直写只读 /system' },
    @{ P = '(?m)chmod\s+-R\s+777\s+/\s*$'; D = '根目录 777' }
)
$danger = @()
foreach ($f in $shellFiles) {
    $t = Get-Content -LiteralPath $f.FullName -Raw
    foreach ($r in $rules) { if ($t -match $r.P) { $danger += "$($f.Name):$($r.D)" } }
}
Set-Res 'S5' '危险命令扫描' ($danger.Count -eq 0) $(if ($danger.Count -eq 0) { '未命中' } else { $danger -join ', ' })

# -- S6 dist 包：权限位 / EFS / 内容与源一致 --
$distDir = Join-Path $Root 'dist'
$zip = $null
if (Test-Path -LiteralPath $distDir) {
    $zip = (Get-ChildItem -LiteralPath $distDir -Filter *.zip | Sort-Object LastWriteTime -Descending | Select-Object -First 1)
}
if (-not $zip) {
    Add-Res 'S6' 'dist 包结构' 'FAIL' 'dist 下没有 zip，先打包'
} else {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $za = [IO.Compression.ZipFile]::OpenRead($zip.FullName)
    try {
        $bad = @()
        foreach ($e in $za.Entries) {
            $mode = ($e.ExternalAttributes -shr 16) -band 0xFFFF
            $isSh = $e.FullName -match '\.sh$'
            $want = if ($isSh) { 0x81ED } else { 0x81A4 }   # 100755 / 100644
            if ($mode -ne $want) { $bad += ("{0}=mode {1:0000}" -f $e.FullName, $mode) }
        }
        $name = $zip.Name
        $nameOk = $name -match ('^{0}-v?\d+(\.\d+)*\.zip$' -f $ModId)
        $detail = "{0} 个条目, 命名={1}" -f $za.Entries.Count, $name
        if ($bad.Count -gt 0) { $detail += '; 权限位不符: ' + ($bad -join ', ') }
        if (-not $nameOk) { $detail += '; 命名应为 <id>-<version>.zip' }
        Set-Res 'S6' 'dist 包结构' ($bad.Count -eq 0 -and $nameOk) $detail

        # 使用说明.txt 的 UTF-8 标志位
        $flagsMap = Get-ZipFlags $zip.FullName
        if ($flagsMap.ContainsKey('使用说明.txt')) {
            $efs = [bool]($flagsMap['使用说明.txt'] -band 0x800)
            Set-Res 'S7' '使用说明 UTF-8 标志' $efs $(if ($efs) { 'EFS=True' } else { 'EFS=False，解压中文名会乱码' })
        } else {
            Add-Res 'S7' '使用说明 UTF-8 标志' 'WARN' '包里没有 使用说明.txt'
        }

        # 包内 module.prop 必须与源一致（防止改了源码忘了打包）
        $ep = $za.Entries | Where-Object { $_.FullName -eq 'module.prop' } | Select-Object -First 1
        if ($ep) {
            $sr = New-Object IO.StreamReader($ep.Open())
            $zProp = Get-Prop $sr.ReadToEnd()
            $sr.Dispose()
            $same = ($zProp['version'] -eq $prop['version']) -and ($zProp['versionCode'] -eq $prop['versionCode'])
            Set-Res 'S8' '包内版本=源码版本' $same ("包 {0}/{1} 源 {2}/{3}" -f $zProp['version'], $zProp['versionCode'], $prop['version'], $prop['versionCode'])
        } else {
            Add-Res 'S8' '包内版本=源码版本' 'FAIL' '包内无 module.prop'
        }

        # 包内不应出现 tools/ dist/
        $junk = @($za.Entries | Where-Object { $_.FullName -like 'tools/*' -or $_.FullName -like 'dist/*' })
        Set-Res 'S9' '包内无工具目录' ($junk.Count -eq 0) $(if ($junk.Count -eq 0) { '无 tools/ dist/' } else { '含: ' + (($junk | ForEach-Object { $_.FullName }) -join ',') })
    } finally { $za.Dispose() }
    Add-Res 'S6zip' '检测对象' 'INFO' $zip.FullName
}

if ($StaticOnly) {
    # 输出并结束
} else {
    $script:adb = Resolve-Adb
    if (-not $script:adb) { Add-Res 'D0' 'adb 可用' 'FAIL' '找不到 adb.exe'; }
}

# ================= 设备面 =================
if (-not $StaticOnly -and $script:adb) {
    $dev = @((& $script:adb devices 2>&1) | Where-Object { $_ -match '\sdevice\s*$' })
    if ($dev.Count -ne 1) {
        Add-Res 'D0' '设备连接' 'FAIL' ("已连接设备数=$($dev.Count)，需恰好 1 台")
    } else {
        Add-Res 'D0' '设备连接' 'PASS' ($dev[0] -replace '\s+device\s*$', '')

        # -- D1 装机三进程 --
        $out = Invoke-Sh @'
D=/data/adb/procguard
sup=$(pgrep -f 'procguard/service.sh$' | wc -l)
gua=$(pgrep -f -- 'service.sh --guard' | wc -l)
mon=$(pgrep -f 'procguard.sh monitor' | wc -l)
hb=$(cat $D/run/mon.hb 2>/dev/null || echo 0)
now=$(date +%s)
iv=$(grep '^INTERVAL=' $D/config.conf 2>/dev/null | cut -d= -f2)
case "$iv" in ''|*[!0-9]*) iv=10;; esac
echo "R|D1|$sup/$gua/$mon|$((now-hb))|$iv"
'@
        $line = $out | Where-Object { $_ -match '^R\|D1\|' } | Select-Object -First 1
        if (-not $line) {
            Add-Res 'D1' '装机三进程' 'FAIL' '无法读取运行态（模块未装或未启动）'
        } else {
            $p = $line -split '\|'
            $cnt = $p[2]; $age = [int]$p[3]; $iv = [int]$p[4]
            $limit = $iv * 3 + 20
            $okCnt = ($cnt -eq '1/1/1')
            $okHb = ($age -le $limit)
            Set-Res 'D1' '装机三进程' ($okCnt -and $okHb) ("supervisor/guard/monitor=$cnt 心跳=${age}s(上限${limit}s)")
        }

        # -- D2 落位权限 --
        $out = Invoke-Sh @'
M=/data/adb/modules/procguard
for f in service.sh action.sh uninstall.sh bin/procguard.sh bin/pgctl.sh module.prop; do
  echo "R|D2|$f|$(stat -c %a "$M/$f" 2>/dev/null)"
done
'@
        $permBad = @()
        $permInfo = @()
        foreach ($l in ($out | Where-Object { $_ -match '^R\|D2\|' })) {
            $q = $l -split '\|'
            $f = $q[2]; $m = $q[3]
            $want = if ($f -like '*.sh') { '755' } else { '644' }
            $permInfo += "$f=$m"
            if ($m -ne $want) { $permBad += "$f=$m(应$want)" }
        }
        Set-Res 'D2' '落位权限' ($permBad.Count -eq 0 -and $permInfo.Count -eq 6) $(if ($permBad.Count) { $permBad -join ', ' } else { ($permInfo -join ' ') })

        # -- D3 配置完整合法 --
        $out = Invoke-Sh @'
D=/data/adb/procguard
for k in INTERVAL HIT_WINDOWS CPU_PCT ENABLE DO_RENICE DO_FREEZE DO_KILL_APP FG_EXEMPT_ADJ DRY_RUN KILL_CAP_HOUR MAX_ACTIONS FREEZE_TTL LOG_MAX_KB LOG_KEEP; do
  v=$(grep "^$k=" $D/config.conf 2>/dev/null | cut -d= -f2)
  echo "R|D3|$k|$v"
done
'@
        $range = @{
            INTERVAL = @(3, 3600); HIT_WINDOWS = @(1, 60); CPU_PCT = @(1, 400); ENABLE = @(0, 1)
            DO_RENICE = @(0, 1); DO_FREEZE = @(0, 1); DO_KILL_APP = @(0, 1); FG_EXEMPT_ADJ = @(-1000, 1000)
            DRY_RUN = @(0, 1); KILL_CAP_HOUR = @(0, 100); MAX_ACTIONS = @(1, 100); FREEZE_TTL = @(10, 86400)
            LOG_MAX_KB = @(16, 1048576); LOG_KEEP = @(1, 9)
        }
        $cfgBad = @(); $cfgInfo = @()
        foreach ($l in ($out | Where-Object { $_ -match '^R\|D3\|' })) {
            $q = $l -split '\|'
            $k = $q[2]; $v = $q[3]
            if ($v -notmatch '^-?\d+$') { $cfgBad += "$k 缺失/非数字"; continue }
            $n = [int]$v
            $lo = $range[$k][0]; $hi = $range[$k][1]
            $cfgInfo += "$k=$n"
            if ($n -lt $lo -or $n -gt $hi) { $cfgBad += "$k=$n 越界[$lo,$hi]" }
        }
        if ($cfgInfo.Count -ne 14) { $cfgBad += "配置项缺失（读到 $($cfgInfo.Count)/14）" }
        Set-Res 'D3' '配置完整合法' ($cfgBad.Count -eq 0) $(if ($cfgBad.Count) { $cfgBad -join ', ' } else { ($cfgInfo -join ' ') })

        # -- D4 源码与设备文件一致 --
        # customize.sh 属安装器：Magisk 用它装完后不会留在模块目录，不能参与比对
        $pairs = @('service.sh', 'action.sh', 'uninstall.sh', 'module.prop', 'bin/procguard.sh', 'bin/pgctl.sh', '使用说明.txt')
        $out = Invoke-Sh (@'
M=/data/adb/modules/procguard
for f in __LIST__; do echo "R|D4|$f|$(md5sum "$M/$f" 2>/dev/null | cut -d" " -f1)"; done
'@ -replace '__LIST__', ($pairs -join ' '))
        $stale = @(); $same = 0
        foreach ($l in ($out | Where-Object { $_ -match '^R\|D4\|' })) {
            $q = $l -split '\|'
            $f = $q[2]; $devMd5 = $q[3].Trim().ToLower()
            $loc = Join-Path $Root ($f -replace '/', '\')
            if (-not (Test-Path -LiteralPath $loc)) { $stale += "$f 本地缺失"; continue }
            $locMd5 = (Get-FileHash -LiteralPath $loc -Algorithm MD5).Hash.ToLower()
            if ($devMd5 -ne $locMd5) { $stale += "$f 设备≠源码" } else { $same++ }
        }
        Set-Res 'D4' '设备运行源=本地源码' ($stale.Count -eq 0 -and $same -eq $pairs.Count) $(if ($stale.Count) { $stale -join ', ' } else { "$same/$($pairs.Count) 文件 md5 一致" })

        # -- D5 日志错误行 --
        $out = Invoke-Sh @'
D=/data/adb/procguard
n=$(grep -c -E 'not found|syntax error|Permission denied|can.t execute' $D/log/procguard.log 2>/dev/null || true)
echo "R|D5|$n"
'@
        $n = ($out | Where-Object { $_ -match '^R\|D5\|' } | Select-Object -First 1) -split '\|' | Select-Object -Last 1
        $n = ($n -replace '\D', '')
        if (-not $n) { $n = '0' }
        Set-Res 'D5' '日志无错误行' ([int]$n -eq 0) "错误行=$n"

        # -- D6 前置：记录 stderr 文件当前长度，末尾只统计本次新增 --
        $out = Invoke-Sh @'
D=/data/adb/procguard
a=$(wc -c < $D/log/monitor.out 2>/dev/null || echo 0)
b=$(wc -c < $D/log/supervisor.out 2>/dev/null || echo 0)
echo "R|MARK|$a|$b"
'@
        $mk = ($out | Where-Object { $_ -match '^R\|MARK\|' } | Select-Object -First 1) -split '\|'
        $script:markA = if ($mk.Count -ge 4) { [int]($mk[2] -replace '\D', '') } else { 0 }
        $script:markB = if ($mk.Count -ge 4) { [int]($mk[3] -replace '\D', '') } else { 0 }

    }
}

# ================= 运行态行为 =================
if (-not $StaticOnly -and -not $SkipBehavior -and $script:adb) {
    $round = 0
    while ($round -lt [Math]::Max(1, $Rounds)) {
        $round++
        $sfx = if ($Rounds -gt 1) { "#$round" } else { '' }

        # -- B1 monitor 被杀自愈 --
        $out = Invoke-Sh @'
D=/data/adb/procguard
mp=$(cat $D/run/mon.pid 2>/dev/null)
kill -9 "$mp" 2>/dev/null
t0=$(date +%s); st=FAIL; np=""
for i in $(seq 1 8); do
  sleep 5
  np=$(cat $D/run/mon.pid 2>/dev/null)
  if [ -n "$np" ] && [ "$np" != "$mp" ] && kill -0 "$np" 2>/dev/null; then st=PASS; break; fi
done
echo "R|B1|$st|$(( $(date +%s) - t0 ))|$mp|$np"
'@
        $q = ($out | Where-Object { $_ -match '^R\|B1\|' } | Select-Object -First 1) -split '\|'
        if ($q.Count -ge 6) { Set-Res "B1$sfx" 'monitor 被杀自愈' ($q[2] -eq 'PASS') ("+$($q[3])s 旧pid=$($q[4]) 新pid=$($q[5])") }
        else { Add-Res "B1$sfx" 'monitor 被杀自愈' 'FAIL' '无输出' }

# -- B2 supervisor 被杀自愈 --
        # 预期时序：supervisor 被杀 → monitor 按设计自毁（不留孤儿）→ 守卫 ≤15s 拉起 supervisor
        # → supervisor 立即重建 monitor。所以三进程齐备需要 ~30s，不能只等 6s。
        $out = Invoke-Sh @'
D=/data/adb/procguard
sp=$(cat $D/run/service.pid 2>/dev/null)
kill -9 "$sp" 2>/dev/null
t0=$(date +%s); st=FAIL; np=""; trio="0/0/0"; tsup=0
for i in $(seq 1 12); do
  sleep 5
  np=$(cat $D/run/service.pid 2>/dev/null)
  if [ -n "$np" ] && [ "$np" != "$sp" ] && kill -0 "$np" 2>/dev/null; then st=PASS; tsup=$(( $(date +%s) - t0 )); break; fi
done
for i in $(seq 1 10); do
  mon=$(pgrep -f 'procguard.sh monitor' | wc -l)
  sup=$(pgrep -f 'procguard/service.sh$' | wc -l)
  gua=$(pgrep -f -- 'service.sh --guard' | wc -l)
  trio="$sup/$gua/$mon"
  [ "$trio" = "1/1/1" ] && break
  sleep 5
done
echo "R|B2|$st|$(( $(date +%s) - t0 ))|$sp|$np|$trio|$tsup"
'@
        $q = ($out | Where-Object { $_ -match '^R\|B2\|' } | Select-Object -First 1) -split '\|'
        if ($q.Count -ge 8) { Set-Res "B2$sfx" 'supervisor 被杀自愈' ($q[2] -eq 'PASS' -and $q[6] -eq '1/1/1') ("supervisor +$($q[7])s 重拉(pid $($q[5]))，三进程齐备 +$($q[3])s = $($q[6])") }
        else { Add-Res "B2$sfx" 'supervisor 被杀自愈' 'FAIL' '无输出' }

        # -- B3 处置链 RENICE → STOP → TTL 解冻 --
        $out = Invoke-Sh @'
M=/data/adb/modules/procguard; D=/data/adb/procguard; LG=$D/log/procguard.log
orig=$(grep '^FREEZE_TTL=' $D/config.conf | cut -d= -f2)
case "$orig" in ''|*[!0-9]*) orig=900;; esac
A=""
cleanup(){
  sed -i "s/^FREEZE_TTL=.*/FREEZE_TTL=$orig/" $D/config.conf 2>/dev/null
  [ -n "$A" ] && { kill -CONT "$A" 2>/dev/null; kill -9 "$A" 2>/dev/null; }
  pkill -9 -f 'while :; do :; done' 2>/dev/null
  sh $M/bin/pgctl.sh unfreeze >/dev/null 2>&1
  sh $M/bin/pgctl.sh restart >/dev/null 2>&1
}
trap cleanup EXIT
pkill -9 -f 'while :; do :; done' 2>/dev/null
rm -f $D/state/fgk.* $D/state/modk.* $D/state/repeat.* $D/state/notice.* $D/state/frozen.list
sed -i 's/^FREEZE_TTL=.*/FREEZE_TTL=20/' $D/config.conf
sh $M/bin/pgctl.sh restart >/dev/null 2>&1
# 等监控真正转起来（心跳前进两次）再注入靶子，避免重启竞态把窗口算乱
h1=$(cat $D/run/mon.hb 2>/dev/null); case "$h1" in ''|*[!0-9]*) h1=0;; esac
for i in $(seq 1 12); do
  sleep 5
  h2=$(cat $D/run/mon.hb 2>/dev/null); case "$h2" in ''|*[!0-9]*) h2=0;; esac
  [ "$h2" -gt "$h1" ] && break
done
setsid sh -c 'while :; do :; done' >/dev/null 2>&1 &
sleep 2
A=$(pgrep -f 'while :; do :; done' | head -1)
t0=$(date +%s); st1=FAIL; st2=FAIL
if [ -n "$A" ]; then
  for i in $(seq 1 18); do
    sleep 10
    [ "$(awk '{print $3}' /proc/$A/stat 2>/dev/null)" = T ] && { st1=PASS; break; }
  done
fi
t1=$(( $(date +%s) - t0 ))
if [ -n "$A" ]; then
  for i in $(seq 1 12); do
    sleep 5
    s=$(awk '{print $3}' /proc/$A/stat 2>/dev/null)
    [ -n "$s" ] && [ "$s" != T ] && { st2=PASS; break; }
  done
fi
t2=$(( $(date +%s) - t0 ))
chain=""
[ -n "$A" ] && chain=$(grep "pid=$A " $LG | awk '{print $3}' | tr '\n' ',' | sed 's/,$//')
ttl=""
[ -n "$A" ] && ttl=$(grep "UNFREEZE pid=$A " $LG | tail -1 | grep -c '冻结超时')
ni=$(awk '{print $19}' /proc/$A/stat 2>/dev/null || echo 0)
echo "R|B3|$st1|$t1|$st2|$t2|$chain|$ni|$A|$ttl"
'@
        $q = ($out | Where-Object { $_ -match '^R\|B3\|' } | Select-Object -First 1) -split '\|'
        if ($q.Count -ge 10) {
            $bothOk = ($q[2] -eq 'PASS' -and $q[4] -eq 'PASS' -and $q[9] -eq '1')
            Set-Res "B3$sfx" '处置链 降权→冻结→TTL解冻' $bothOk ("靶子pid=$($q[8]) STOP +$($q[3])s, 解冻 +$($q[5])s, TTL解冻标志=$($q[9]), 链=[$($q[6])], NI=$($q[7])")
        } else { Add-Res "B3$sfx" '处置链 降权→冻结→TTL解冻' 'FAIL' '无输出' }

        # -- B4 模块域豁免 + B5 白名单（三靶同轮） --
        $out = Invoke-Sh @'
M=/data/adb/modules/procguard; D=/data/adb/procguard; LG=$D/log/procguard.log
OTH=""
for d in /data/adb/modules/*; do
  b=${d##*/}
  [ "$b" = procguard ] && continue
  [ -d "$d" ] && { OTH=$d; break; }
done
TMPD=0
if [ -z "$OTH" ]; then OTH=/data/adb/modules/_pgdetect; mkdir -p "$OTH"; TMPD=1; fi
MD=""; NM=""; ZY=""
cleanup(){
  [ -n "$MD" ] && kill -9 "$MD" 2>/dev/null
  [ -n "$NM" ] && { kill -CONT "$NM" 2>/dev/null; kill -9 "$NM" 2>/dev/null; }
  [ -n "$ZY" ] && kill -9 "$ZY" 2>/dev/null
  rm -f $M/bin/zygote64
  [ "$TMPD" = 1 ] && rmdir "$OTH" 2>/dev/null
  sh $M/bin/pgctl.sh unfreeze >/dev/null 2>&1
  rm -f $D/state/fgk.* $D/state/modk.* $D/state/repeat.* $D/state/notice.*
}
trap cleanup EXIT
rm -f $D/state/fgk.* $D/state/modk.* $D/state/repeat.* $D/state/notice.*
setsid sh -c "cd $OTH 2>/dev/null; exec sh -c 'while :; do :; done'" >/dev/null 2>&1 & MD=$!
setsid sh -c 'while :; do :; done' >/dev/null 2>&1 & NM=$!
cp /system/bin/sh $M/bin/zygote64 2>/dev/null && chmod 0755 $M/bin/zygote64
setsid $M/bin/zygote64 -c 'while :; do :; done' >/dev/null 2>&1 & ZY=$!
sleep 2
cwdmd=$(readlink /proc/$MD/cwd 2>/dev/null)
for i in 1 2 3 4 5 6 7 8; do sleep 10; done
sm=$(awk '{print $3}' /proc/$MD/stat 2>/dev/null); nm_m=$(awk '{print $19}' /proc/$MD/stat 2>/dev/null)
sn=$(awk '{print $3}' /proc/$NM/stat 2>/dev/null); nn=$(awk '{print $19}' /proc/$NM/stat 2>/dev/null)
sz=$(awk '{print $3}' /proc/$ZY/stat 2>/dev/null); nz=$(awk '{print $19}' /proc/$ZY/stat 2>/dev/null)
rec=$(grep "pid=$MD " $LG | tail -1 | awk '{print $2}')
echo "R|B4|$sm|$nm_m|$sn|$nn|$cwdmd|$rec"
echo "R|B5|$sz|$nz"
sixty=$(cat /proc/$ZY/comm 2>/dev/null)
echo "R|B5c|$sixty"
'@
        $q4 = ($out | Where-Object { $_ -match '^R\|B4\|' } | Select-Object -First 1) -split '\|'
        if ($q4.Count -ge 8) {
            $mdOk = ($q4[2] -eq 'R' -and $q4[3] -eq '0')
            $nmOk = ($q4[4] -eq 'T')
            Set-Res "B4$sfx" '模块域进程不被处置' ($mdOk -and $nmOk) ("模块域 cwd=$($q4[6]) State=$($q4[2]) NI=$($q4[3]); 对照普通靶 State=$($q4[4]) NI=$($q4[5]); 日志档=$($q4[7])")
        } else { Add-Res "B4$sfx" '模块域进程不被处置' 'FAIL' '无输出' }

        $q5 = ($out | Where-Object { $_ -match '^R\|B5\|' } | Select-Object -First 1) -split '\|'
        if ($q5.Count -ge 4) {
            Set-Res "B5$sfx" '白名单进程不被处置' ($q5[2] -eq 'R' -and $q5[3] -eq '0') ("comm=zygote64 State=$($q5[2]) NI=$($q5[3])")
        } else { Add-Res "B5$sfx" '白名单进程不被处置' 'FAIL' '无输出' }

        # -- B6 空闲开销 --
        $out = Invoke-Sh @'
M=/data/adb/modules/procguard; D=/data/adb/procguard
sh $M/bin/pgctl.sh restart >/dev/null 2>&1
sleep 6
sup=$(cat $D/run/service.pid); gua=$(cat $D/run/guard.pid); mon=$(cat $D/run/mon.pid); HZ=$(getconf CLK_TCK)
t(){ awk '{print $14+$15}' /proc/$1/stat 2>/dev/null || echo 0; }
a=$(t $mon); b=$(t $sup); c=$(t $gua); s0=$(date +%s)
sleep 30
a2=$(t $mon); b2=$(t $sup); c2=$(t $gua); s1=$(date +%s)
el=$(( (s1-s0)*HZ )); [ "$el" -lt 1 ] && el=1
echo "R|B6|$(( ((a2-a)+(b2-b)+(c2-c))*100/el ))|$sup/$gua/$mon"
'@
        $q6 = ($out | Where-Object { $_ -match '^R\|B6\|' } | Select-Object -First 1) -split '\|'
        if ($q6.Count -ge 4) {
            $pct = [int]$q6[2]
            Set-Res "B6$sfx" '空闲开销 <5% 单核' ($pct -lt 5) ("三进程合计 $pct% 单核 (pid $($q6[3]))")
        } else { Add-Res "B6$sfx" '空闲开销 <5% 单核' 'FAIL' '无输出' }

        # -- B7 收尾终态 --
        $out = Invoke-Sh @'
M=/data/adb/modules/procguard; D=/data/adb/procguard
sh $M/bin/pgctl.sh unfreeze >/dev/null 2>&1
pkill -9 -f 'while :; do :; done' 2>/dev/null
rm -f $M/bin/zygote64
rmdir /data/adb/modules/_pgdetect 2>/dev/null
rm -f $D/state/fgk.* $D/state/modk.* $D/state/repeat.* $D/state/notice.*
sleep 3
sup=$(pgrep -f 'procguard/service.sh$' | wc -l); gua=$(pgrep -f -- 'service.sh --guard' | wc -l); mon=$(pgrep -f 'procguard.sh monitor' | wc -l)
tg=$(pgrep -f 'while :; do :; done' | wc -l)
fz=$(cat $D/state/frozen.list 2>/dev/null | wc -l)
ttl=$(grep '^FREEZE_TTL=' $D/config.conf | cut -d= -f2)
left=$([ -f $M/bin/zygote64 ] && echo 1 || echo 0)
echo "R|B7|$sup/$gua/$mon|$tg|$fz|$ttl|$left"
'@
        $q7 = ($out | Where-Object { $_ -match '^R\|B7\|' } | Select-Object -First 1) -split '\|'
        if ($q7.Count -ge 7) {
            $ok = ($q7[2] -eq '1/1/1' -and $q7[3] -eq '0' -and $q7[4] -eq '0' -and $q7[6] -eq '0')
            Set-Res "B7$sfx" '收尾无残留' $ok ("三进程=$($q7[2]) 靶子=$($q7[3]) 冻结=$($q7[4]) FREEZE_TTL=$($q7[5]) 残留文件=$($q7[6])")
        } else { Add-Res "B7$sfx" '收尾无残留' 'FAIL' '无输出' }
    }
}

# ================= 收尾：stderr 增量检查 =================
if (-not $StaticOnly -and $script:adb -and (Get-Variable -Name markA -Scope Script -ErrorAction SilentlyContinue)) {
    $body = @'
D=/data/adb/procguard
a=$(( __A__ + 1 )); b=$(( __B__ + 1 ))
pat='bad number|syntax error|not found|Permission denied|can.t execute'
c1=0; c2=0
[ -f $D/log/monitor.out ] && c1=$(tail -c +$a $D/log/monitor.out 2>/dev/null | grep -c -E "$pat")
[ -f $D/log/supervisor.out ] && c2=$(tail -c +$b $D/log/supervisor.out 2>/dev/null | grep -c -E "$pat")
case "$c1" in ''|*[!0-9]*) c1=0;; esac
case "$c2" in ''|*[!0-9]*) c2=0;; esac
echo "R|D6|$c1|$c2"
'@
    $body = $body.Replace('__A__', [string]$script:markA).Replace('__B__', [string]$script:markB)
    $out = Invoke-Sh $body
    $q = ($out | Where-Object { $_ -match '^R\|D6\|' } | Select-Object -First 1) -split '\|'
    if ($q.Count -ge 4) {
        $tot = [int]$q[2] + [int]$q[3]
        Set-Res 'D6' '本次检测无新增 stderr 报错' ($tot -eq 0) ("monitor.out=$($q[2]) supervisor.out=$($q[3])")
    } else { Add-Res 'D6' '本次检测无新增 stderr 报错' 'FAIL' '无输出' }
}

# ================= 输出 =================
$body = @($script:results | Where-Object { $_.结论 -ne 'INFO' })
$fail = @($body | Where-Object { $_.结论 -eq 'FAIL' })
$warn = @($body | Where-Object { $_.结论 -eq 'WARN' })
$pass = @($body | Where-Object { $_.结论 -eq 'PASS' })

Write-Output ''
Write-Output '================ ProcGuard 检测 ================'
$body | Format-Table -AutoSize -Wrap @{ L = 'ID'; E = { $_.ID } }, @{ L = '项'; E = { $_.项 } }, @{ L = '结论'; E = { $_.结论 } }, @{ L = '证据'; E = { $_.证据 } } | Out-String -Width 200 | Write-Output
Write-Output ("合计: {0} 通过, {1} 失败, {2} 警告" -f $pass.Count, $fail.Count, $warn.Count)
if ($fail.Count -eq 0) {
    Write-Output '结论: 没有问题。'
} else {
    Write-Output ('结论: 有问题 → ' + (($fail | ForEach-Object { "$($_.ID) $($_.项)" }) -join '; '))
}
if ($fail.Count -gt 0) { exit 1 } else { exit 0 }
