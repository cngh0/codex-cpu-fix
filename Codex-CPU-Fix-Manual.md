# Codex 空闲 CPU 占用过高（~26%）排障与修复手册

> 适用环境：Windows 10，Codex 以 Microsoft Store (UWP) 应用形式安装
> 实测版本：OpenAI.Codex 26.623.19656.0
> 修复日期：2026-07-09
> 修复效果：空闲 CPU 从 ~26% 降至 0.06%

---

## 一、如何检测自己是否遇到本问题

如果你的 Codex 在**空闲（未发送请求、未执行任务）**时仍然占用高 CPU，按下面三步即可确认是否为同一个 Bug。

### 症状识别

| 症状 | 表现 |
|---|---|
| 空闲 CPU 异常 | Codex 进程组整体 CPU 长期维持在 15%~30%，无下降趋势 |
| 任务管理器 | 可见多个 `Codex.exe` 子进程，其中一个主进程持续吃 CPU |
| 风扇/发热 | 机器无明显负载却持续发热、风扇高速运转 |

### 诊断命令（PowerShell）

依次执行以下三条命令，命中任意一条即高度疑似本问题。

**① 确认 Codex 进程组的高 CPU**

```powershell
Get-Process -Name "codex" -ErrorAction SilentlyContinue |
  Sort-Object CPU -Descending |
  Select-Object Id, @{N='CPU秒';E={[math]::Round($_.CPU,1)}},
          @{N='MemMB';E={[math]::Round($_.WorkingSet64/1MB,1)}}
```
> 若主进程 CPU 秒数持续增长且无业务请求，疑似。

**② 监控 git 进程 spawn 频率（核心判据）**

```powershell
$seen=@{}; $t0=Get-Date
while((Get-Date) -lt $t0.AddSeconds(10)){
  $cur = Get-Process -Name "git" -ErrorAction SilentlyContinue
  if($cur){ foreach($g in $cur){
    if(-not $seen.ContainsKey($g.Id)){
      $seen[$g.Id]=$g.StartTime.ToString("HH:mm:ss.fff")
      Write-Host ("+新git进程 PID={0} 启动@{1}" -f $g.Id, $g.StartTime.ToString("HH:mm:ss.fff"))
    }
  }}
  Start-Sleep -Milliseconds 500
}
Write-Host ("10秒内累计新git进程数: {0}" -f $seen.Count)
```
> **判定**：10 秒内新增 git 进程 ≥ 5 个 → 确诊为 git 死循环。

**③ 抓取 git 命令行，确认是 write-tree 轮询**

```powershell
Get-CimInstance Win32_Process -Filter "Name='git.exe'" |
  Select-Object ProcessId, @{N='父PID';E={$_.ParentProcessId}}, CommandLine |
  Format-List
```
> **判定**：命令行含 `write-tree`，且父进程是 `Codex.exe` → 确诊。

### 一次确认当前活跃工作区

```powershell
$gs = "C:\Users\Administrator\.codex\.codex-global-state.json"
$j = Get-Content $gs -Raw | ConvertFrom-Json
$j.'active-workspace-roots'
```
> 输出的目录就是 Codex 当前轮询 git 的目标目录，下一步重点检查它。

---

## 二、原因分析

### 嫌疑排查结论

本次排查覆盖了三个预设嫌疑，结论如下：

| 嫌疑 | 是否主因 | 依据 |
|---|---|---|
| ① Git 状态轮询死循环 | **是（真正根因）** | 10 秒 spawn 10 个 `git write-tree`，父进程是 Codex 主进程 |
| ② SQLite/日志异常膨胀 | 部分贡献（次要） | `logs_2.sqlite` 232MB、桌面日志 654MB，加剧 I/O |
| ③ 守护进程保活配置 | 否 | relay 代理属 aimami 组件，历史仅 5MB，未空转 |

### 真正根因：git write-tree 高频轮询 × 仓库膨胀/缺失

Codex 内置了工作区变更检测机制，会**高频调用 `git write-tree`** 来计算当前目录的树哈希，用于检测文件变更。这个机制在两种异常情况下会演变为死循环：

**异常一：工作区目录非 Git 仓库 → 命令 fatal 失败 → 重试**

```
目录: C:\Users\Administrator\Documents\数理方程
命令: git write-tree
结果: fatal: not a git repository (or any of the parent directories): .git
退出码: 128  ← Codex 判定为失败，立即重试
```

非 Git 目录导致命令直接 fatal，Codex 不断重试，形成"失败-重试"死循环。

**异常二：Git 仓库存在但 .git/objects 严重膨胀 → 操作极慢 → 累积 CPU**

```
目录: C:\Users\Administrator\Documents\简历
.git/objects: 6086 个 loose objects, 共 675 MB
仓库状态: "No commits yet"（无提交，全部 loose objects 为不可达垃圾）
成因: 之前反复 git add 大文件（如 PDF）但从未 commit，堆积海量不可达对象
```

虽然 `git write-tree` 在该仓库能成功（exit=0），但每次执行都要遍历 675MB 膨胀数据，叠加 10 秒 10 次的高频轮询，CPU 被持续拉满。

### 膨胀数据全景

| 位置 | 体积 | 性质 |
|---|---|---|
| `简历/.git/objects` | 675 MB / 6086 个文件 | 不可达 loose objects 垃圾（主因） |
| `.codex/logs_2.sqlite` | 232 MB | 日志数据库膨胀（次要） |
| `.codex/sqlite/logs_2.sqlite` | 44 MB | 日志数据库副本（带活跃 WAL） |
| `AppData\Local\Codex\Logs` | 654 MB / 143 个文件 | 桌面日志堆积（次要） |
| `数理方程` 目录 | — | 非 Git 仓库，write-tree fatal（主因） |

### config.toml 配置审查结论

> 关键提醒：`config.toml` 顶部（`aimami-relay codex-router` 段）与底部（`aimami-relay managed` 段）是 AiMaMi 智能路由托管段，**严禁手动修改**。

经全量检索，本版本 Codex 的配置中**不存在**以下开关字段：

| 查找的字段 | 是否存在 | 说明 |
|---|---|---|
| `git.autorefresh` | 否 | 无法通过配置关闭 git 轮询 |
| `telemetry` | 否 | 命中的全是第三方插件描述文本，非运行时开关 |
| `backgroundSync` | 否 | — |
| `fileWatcher` | 否 | — |

因此**不能**通过修改配置来关闭 git 轮询，只能从仓库层面消除触发条件。强行写入未知键会让 TOML 解析失败，导致 Codex 无法启动。

---

## 三、解决方法

### 前置：强制关闭 Codex（必须，避免文件占用冲突）

```powershell
# 杀掉所有 Codex 子进程
Get-Process -Name "codex" -ErrorAction SilentlyContinue | Stop-Process -Force
Start-Sleep -Seconds 3
# 杀掉残留的 git 子进程（gc 前必须清理，避免锁冲突）
Get-Process -Name "git" -ErrorAction SilentlyContinue | Stop-Process -Force
```

### 修复一：给非 Git 工作区目录执行 git init（切断 fatal 重试）

对诊断命令③输出（或 `.codex-global-state.json` 中 `active-workspace-roots`）指向的、**不是 Git 仓库**的目录执行：

```powershell
# 列出所有工作区目录并检测 Git 状态
$dirs = @(
  "C:\Users\Administrator\Documents\数理方程",
  "C:\Users\Administrator\Documents\简历",
  "C:\Users\Administrator\Documents\翻译"
  # ... 补全你的所有工作区目录
)
foreach($d in $dirs){
  if(Test-Path $d){
    Push-Location $d
    git rev-parse --is-inside-work-tree 2>$null | Out-Null
    if($LASTEXITCODE -ne 0){
      Write-Host "非Git目录，执行 init: $d"
      git init $d
    } else {
      Write-Host "已是Git仓库: $d"
    }
    Pop-Location
  }
}
```

### 修复二：清理 Git 仓库的膨胀 loose objects（切断慢操作）

对**已是 Git 仓库但 `.git/objects` 异常大**的目录执行垃圾回收：

```powershell
# 先检测哪个仓库膨胀
foreach($d in $dirs){
  $objDir = Join-Path $d ".git\objects"
  if(Test-Path $objDir){
    $size = (Get-ChildItem $objDir -Recurse -File -Force -ErrorAction SilentlyContinue |
             Measure-Object Length -Sum).Sum
    $sizeMB = [math]::Round($size/1MB,2)
    if($sizeMB -gt 50){
      Write-Host "膨胀仓库($sizeMB MB): $d  -> 执行 gc"
      Push-Location $d
      git gc --prune=now --aggressive
      Pop-Location
    }
  }
}
```

> `git gc --prune=now --aggressive` 会删除所有不可达对象。本次 `简历` 仓库从 675MB 降至 0MB，write-tree 仍正常工作。

### 修复三：备份清理膨胀的 SQLite 日志库（次要，缓解 I/O）

```powershell
$ts = Get-Date -Format "yyyyMMdd_HHmmss"
$bak = @(
  "C:\Users\Administrator\.codex\logs_2.sqlite",
  "C:\Users\Administrator\.codex\logs_2.sqlite-wal",
  "C:\Users\Administrator\.codex\logs_2.sqlite-shm",
  "C:\Users\Administrator\.codex\sqlite\logs_2.sqlite",
  "C:\Users\Administrator\.codex\sqlite\logs_2.sqlite-wal",
  "C:\Users\Administrator\.codex\sqlite\logs_2.sqlite-shm"
)
foreach($f in $bak){
  if(Test-Path $f){
    $dst = "$f.bak"
    if(Test-Path $dst){ $dst = "$f.bak.$ts" }
    Move-Item -LiteralPath $f -Destination $dst -Force
    Write-Host "备份: $f -> $dst"
  }
}
# Codex 下次启动会自动重建空库
```

> 注意：**不要动** `goals_1.sqlite`、`state_5.sqlite`、`memories_1.sqlite`（均 <1MB，是正常状态库）。

### 修复四：裁剪 7 天前的桌面日志（次要，回收空间）

```powershell
$cutoff = (Get-Date).AddDays(-7)
$old = Get-ChildItem "C:\Users\Administrator\AppData\Local\Codex\Logs" `
  -Recurse -Filter "codex-desktop-*.log" -File -Force -ErrorAction SilentlyContinue |
  Where-Object { $_.LastWriteTime -lt $cutoff }
$freed = [math]::Round(($old | Measure-Object Length -Sum).Sum/1MB,2)
$old | Remove-Item -Force -ErrorAction SilentlyContinue
Write-Host "删除旧日志: $($old.Count) 个, 释放: $freed MB"
```

---

## 四、验证

### 冷启动 Codex（UWP 应用）

Codex 是 Microsoft Store 应用，不能用普通 exe 启动，需用 shell:AppsFolder：

```powershell
Start-Process "explorer.exe" "shell:AppsFolder\OpenAI.Codex_2p2nqsd0c76g0!App"
Start-Sleep -Seconds 8  # 等待初始化
```

> PackageFamilyName `OpenAI.Codex_2p2nqsd0c76g0` 可通过注册表路径
> `HKCU:\Software\Classes\Local Settings\Software\Microsoft\Windows\CurrentVersion\AppModel\Repository\Packages`
> 中匹配 `odex` 的子项获取。

### CPU 采样观测

```powershell
$names = @("codex")
$cores = (Get-CimInstance Win32_ComputerSystem).NumberOfLogicalProcessors
$t0 = Get-Date
$cpu0 = ((Get-Process -Name $names -ErrorAction SilentlyContinue |
          Measure-Object CPU -Sum).Sum); if(-not $cpu0){$cpu0=0}
Write-Host "开始采样 30 秒..."
for($i=1;$i -le 10;$i++){
  Start-Sleep -Seconds 3
  $p = Get-Process -Name $names -ErrorAction SilentlyContinue
  $cnt = if($p){@($p).Count}else{0}
  $nowCpu = if($p){($p | Measure-Object CPU -Sum).Sum}else{0}
  $span = (Get-Date) - $t0
  $avgPct = if($span.TotalSeconds -gt 0){
    (($nowCpu - $cpu0) / ($span.TotalSeconds * $cores)) * 100
  } else { 0 }
  Write-Host ("[{0}] 进程={1}  区间平均CPU={2}%" -f (Get-Date).ToString("HH:mm:ss"), $cnt, [math]::Round($avgPct,2))
}
$t1 = Get-Date
$cpu1 = ((Get-Process -Name $names -ErrorAction SilentlyContinue |
          Measure-Object CPU -Sum).Sum); if(-not $cpu1){$cpu1=0}
$elapsed = ($t1 - $t0).TotalSeconds
$finalAvg = (($cpu1 - $cpu0) / ($elapsed * $cores)) * 100
Write-Host ("平均CPU占用: {0}%" -f [math]::Round($finalAvg,2))
if($finalAvg -lt 3.0){ Write-Host "结论: 已恢复正常(<3%), 修复成功!" }
elseif($finalAvg -lt 10){ Write-Host "结论: 明显改善, 建议继续观察" }
else{ Write-Host "结论: 仍偏高, 需进一步排查" }
```

### 达标标准

- 空闲平均 CPU < 3%
- 无持续 spawn 的 git 进程（`Get-Process -Name "git"` 短期无输出）

本次实测结果：

| 指标 | 修复前 | 修复后 |
|---|---|---|
| 空闲 CPU 占用 | ~26% | **0.06%** |
| git 进程死循环 | 10 秒 spawn 10 个 | **0 个** |
| `简历/.git` 体积 | 675 MB（6086 个垃圾 object） | **0 MB** |
| `数理方程` git 状态 | 非 Git（write-tree fatal） | **已 init** |
| `logs_2.sqlite` | 232 MB | 已备份清空 |

---

## 五、复发预防

本 Bug 的复发模式高度可预测，建议定期执行以下巡检：

### 巡检脚本（可设为定时任务）

```powershell
# 检查所有 Codex 工作区的 git 仓库健康度
$workspaces = @(
  "C:\Users\Administrator\Documents\数理方程",
  "C:\Users\Administrator\Documents\简历"
  # ... 你的所有工作区
)
foreach($d in $workspaces){
  if(-not (Test-Path $d)){ continue }
  $objDir = Join-Path $d ".git\objects"
  if(Test-Path $objDir){
    $sizeMB = [math]::Round((Get-ChildItem $objDir -Recurse -File -Force -ErrorAction SilentlyContinue |
               Measure-Object Length -Sum).Sum/1MB,2)
    if($sizeMB -gt 50){
      Write-Host "[警告] $d 的 .git/objects 已达 $sizeMB MB，建议执行 git gc --prune=now"
    }
  } elseif(-not (Test-Path (Join-Path $d ".git"))){
    Write-Host "[提示] $d 非 Git 目录，若被 Codex 打开会触发 write-tree fatal"
  }
}
```

### 日常注意事项

- 在 Codex 工作区目录里 `git add` 大文件后**及时 commit**，避免不可达 loose objects 堆积。
- 若某个工作区不需要版本控制，仍然 `git init` 一个空仓库（哪怕不提交），让 `git write-tree` 能正常返回而不是 fatal。
- 若 CPU 再次升高，首先运行诊断命令②监控 git spawn 频率，再定位到具体膨胀目录清理。

### 备份文件清理

修复产生的 `.bak` 备份文件（约 280MB）确认稳定 1-2 天后可删除：

```powershell
# 确认 Codex 稳定运行后，删除备份
Remove-Item "C:\Users\Administrator\.codex\logs_2.sqlite*.bak" -Force -ErrorAction SilentlyContinue
Remove-Item "C:\Users\Administrator\.codex\sqlite\logs_2.sqlite*.bak" -Force -ErrorAction SilentlyContinue
```

---

## 附：本次排查的完整命令链路

1. 检测工作目录 Git 状态 → 非 Git 仓库（但该目录是 TRAE 工作区，非 Codex 运行目录）
2. 定位 Codex 数据目录 → `.codex`、`AppData\Roaming\Codex`、`AppData\Local\Codex`
3. 扫描大文件 → `logs_2.sqlite`(232MB)、桌面日志(654MB)
4. 读取 `config.toml` → 无 git/telemetry 开关，aimami 段不动
5. 备份清理 SQLite + 裁剪桌面日志 → 释放 346MB
6. 冷启动 Codex → UWP 应用用 shell:AppsFolder 启动
7. CPU 采样 → 仍 18%（含启动开销）
8. 进程明细 → 主进程 PID 22024 吃 CPU
9. git 命令行抓取 → `git write-tree`，父进程是 Codex
10. git spawn 监控 → 10 秒 10 个，确诊死循环
11. 定位活跃工作区 → `简历`（`.git` 膨胀 675MB）+ `数理方程`（非 Git）
12. `git init 数理方程` + `git gc --prune=now 简历` → 释放 675MB
13. 复测 CPU → **0.06%，修复成功**
