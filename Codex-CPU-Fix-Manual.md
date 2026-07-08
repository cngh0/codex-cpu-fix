# Codex 空闲 CPU 占用过高（~26%）排障与修复手册

> 适用环境：Windows 10，Codex 以 Microsoft Store (UWP) 应用形式安装
> 实测版本：OpenAI.Codex 26.623.19656.0
> 修复日期：2026-07-09
> 修复效果：空闲 CPU 从 ~26% 降至 0.17%（长期稳定）

---

## 问题概述

Codex 在空闲（未发送请求、未执行任务）时持续占用 15%~30% CPU。经两轮排查，确认根因是 Codex 高频调用 `git write-tree` + `git add -A` 检测工作区变更，当工作区存在异常条件时，单次 git 操作耗时可达 18~21 秒，叠加高频轮询导致 CPU 饱和。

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
> **判定**：10 秒内新增 git 进程 >= 5 个 -> 确诊为 git 死循环。

**③ 抓取 git 命令行，确认是 write-tree 或 add -A 轮询**

```powershell
Get-CimInstance Win32_Process -Filter "Name='git.exe'" |
  Select-Object ProcessId, @{N='父PID';E={$_.ParentProcessId}}, CommandLine |
  Format-List
```
> **判定**：命令行含 `write-tree` 或 `add -A`，且父进程是 `Codex.exe` -> 确诊。

**④ 测量 git 操作耗时（定位是哪个触发因素）**

```powershell
# 获取当前活跃工作区
$gs = "C:\Users\Administrator\.codex\.codex-global-state.json"
$j = Get-Content $gs -Raw | ConvertFrom-Json
$ws = $j.'active-workspace-roots'

# 在活跃工作区测量 git 操作耗时
Push-Location $ws
$sw=[System.Diagnostics.Stopwatch]::StartNew()
git -c core.hooksPath=NUL -c core.fsmonitor= add -A --dry-run 2>&1 | Out-Null
$sw.Stop()
Write-Host ("git add -A 耗时: {0} ms (>3000ms 即异常)" -f $sw.ElapsedMilliseconds)
Pop-Location
```
> **判定**：`git add -A` 耗时 > 3000ms -> 工作区内有大量非业务文件拖慢扫描。

### 一次确认当前活跃工作区

```powershell
$gs = "C:\Users\Administrator\.codex\.codex-global-state.json"
$j = Get-Content $gs -Raw | ConvertFrom-Json
$j.'active-workspace-roots'
```
> 输出的目录就是 Codex 当前轮询 git 的目标目录，下一步重点检查它。

---

## 二、原因分析（合并两轮排查结论）

### 完整因果链

Codex 内置工作区变更检测机制，高频调用 `git write-tree`（计算树哈希）和 `git add -A`（暂存全部文件）来检测文件变更。这两个命令共享同一个轮询周期，当工作区存在以下**三种异常条件中的任意一种**时，单次 git 操作耗时飙升至数十秒，叠加高频轮询导致 CPU 饱和：

```
Codex 高频调用 git write-tree + git add -A 轮询工作区变更
         |
         +-- write-tree 慢  <- .git/objects 膨胀 (因素A)
         |
         +-- write-tree fatal <- 非 Git 目录 (因素B)
         |
         +-- add -A 慢      <- 工作区混入大量非业务文件 (因素C)
              |
              +-- 三者可独立或叠加触发 -> 单次18~21秒 -> CPU 15%~30%
                 只修部分因素 -> 残留因素仍触发 -> CPU 部分回落但复发
```

### 三个触发因素详解

**因素A：`.git/objects` 膨胀 -> write-tree 遍历慢**

```
目录: C:\Users\Administrator\Documents\简历
.git/objects: 6086 个 loose objects, 共 675 MB
仓库状态: "No commits yet"（无提交，全部 loose objects 为不可达垃圾）
成因: 之前反复 git add 大文件（如 PDF）但从未 commit，堆积海量不可达对象
```

虽然 `git write-tree` 在该仓库能成功（exit=0），但每次执行都要遍历 675MB 膨胀数据。

**因素B：工作区目录非 Git 仓库 -> write-tree fatal 失败 -> 重试**

```
目录: C:\Users\Administrator\Documents\数理方程
命令: git write-tree
结果: fatal: not a git repository (or any of the parent directories): .git
退出码: 128  <- Codex 判定为失败，立即重试
```

**因素C：工作区混入大量非业务文件 -> git add -A 扫描慢（第一轮遗漏，第二轮发现）**

```
目录: C:\Users\Administrator\Documents\简历
工作区内有:
  edge_debug_profile/  -> 4154 个文件, 772 MB (Edge浏览器缓存)
  tmp_edge_profile/    -> 1117 个文件, 114 MB (Edge浏览器临时文件)
合计 5271 个非业务文件被 git add -A 反复扫描

实测耗时:
  无 .gitignore:  git add -A 耗时 21000 ms (21秒!)
  有 .gitignore:  git add -A 耗时  213 ms (0.2秒)
  提速 50 倍
```

### 为什么第一轮修复后"先正常后复发"

第一轮只修了因素A（gc 清理 objects）和因素B（git init），**遗漏了因素C**（工作区文件数）。第一轮修复后立刻测 CPU 时，恰好赶上 Codex 刚重启、git 轮询周期还没触发到 `git add -A`（测到的是 `write-tree` 已不再 fatal）。等 Codex 运行一段时间，`git add -A` 周期触发，每次 21 秒，CPU 飙回 15%+。

| 状态 | write-tree 耗时 | add -A 耗时 | CPU |
|---|---|---|---|
| 修复前 | ~18秒(objects膨胀) | ~21秒(5271个缓存文件) | ~26% |
| 第一轮后(只修A+B) | <1秒 | **仍 ~21秒** | 先0.06%后复升至15%+ |
| 第二轮后(A+B+C全修) | <1秒 | 213ms | 0.17% 长期稳定 |

### 嫌疑排查结论

本次排查覆盖了三个预设嫌疑，结论如下：

| 嫌疑 | 是否主因 | 依据 |
|---|---|---|
| ① Git 状态轮询死循环 | **是（真正根因）** | 10 秒 spawn 10+ 个 git 进程，命令为 `write-tree` 和 `add -A` |
| ② SQLite/日志异常膨胀 | 部分贡献（次要） | `logs_2.sqlite` 232MB、桌面日志 654MB，加剧 I/O |
| ③ 守护进程保活配置 | 否 | relay 代理属 aimami 组件，历史仅 5MB，未空转 |

### 膨胀数据全景

| 位置 | 体积 | 性质 | 触发因素 |
|---|---|---|---|
| `简历/.git/objects` | 675 MB / 6086 个文件 | 不可达 loose objects 垃圾 | A |
| `简历/edge_debug_profile/` | 772 MB / 4154 个文件 | Edge 浏览器缓存（非业务文件） | C |
| `简历/tmp_edge_profile/` | 114 MB / 1117 个文件 | Edge 浏览器临时文件 | C |
| `数理方程` 目录 | — | 非 Git 仓库 | B |
| `.codex/logs_2.sqlite` | 232 MB | 日志数据库膨胀（次要） | — |
| `.codex/sqlite/logs_2.sqlite` | 44 MB | 日志数据库副本 | — |
| `AppData\Local\Codex\Logs` | 654 MB / 143 个文件 | 桌面日志堆积（次要） | — |
| `毕设/.git/objects` | 170 MB | 不可达 loose objects | A |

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

### 修复一：给非 Git 工作区目录执行 git init（切断因素B）

对诊断命令输出指向的、**不是 Git 仓库**的目录执行：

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

### 修复二：清理 Git 仓库的膨胀 loose objects（切断因素A）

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

> `git gc --prune=now --aggressive` 会删除所有不可达对象。本次 `简历` 仓库从 675MB 降至 0MB，`毕设` 从 170MB 降至 0MB。

### 修复三：添加 .gitignore 排除非业务文件（切断因素C，关键修复）

对**工作区内混入大量非业务文件**的目录，添加 `.gitignore` 排除缓存/临时/构建产物目录：

```powershell
foreach($d in $dirs){
  if(Test-Path (Join-Path $d ".git")){
    Push-Location $d
    # 扫描子目录文件数，找出非业务大目录
    Get-ChildItem -Directory -Force -ErrorAction SilentlyContinue |
      Where-Object { $_.Name -notmatch "^\.git$" } |
      ForEach-Object {
        $cnt = (Get-ChildItem $_.FullName -Recurse -File -Force -ErrorAction SilentlyContinue |
                Measure-Object).Count
        if($cnt -gt 100){
          Write-Host "[警告] $d\$($_.Name) 含 $cnt 个文件，建议加入 .gitignore"
        }
      }
    Pop-Location
  }
}
```

确认后，手动创建或追加 `.gitignore`：

```powershell
# 示例：在简历目录创建 .gitignore
$ignore = @"
edge_debug_profile/
tmp_edge_profile/
node_modules/
*.pdf
*.png
*.db
*.db-journal
"@
Set-Content -Path "C:\Users\Administrator\Documents\简历\.gitignore" -Value $ignore -Encoding UTF8
```

> 本修复将 `git add -A` 耗时从 **21000ms 降至 213ms**（提速 50 倍），是第二轮排查的核心发现。

### 修复四：备份清理膨胀的 SQLite 日志库（次要，缓解 I/O）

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

### 修复五：裁剪 7 天前的桌面日志（次要，回收空间）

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

### CPU 采样观测（建议 60 秒以上，覆盖多个轮询周期）

```powershell
$names = @("codex")
$cores = (Get-CimInstance Win32_ComputerSystem).NumberOfLogicalProcessors
$t0 = Get-Date
$cpu0 = ((Get-Process -Name $names -ErrorAction SilentlyContinue |
          Measure-Object CPU -Sum).Sum); if(-not $cpu0){$cpu0=0}
Write-Host "开始采样 60 秒..."
for($i=1;$i -le 20;$i++){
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
- `git add -A` 单次耗时 < 3000ms

### 实测结果

| 指标 | 修复前 | 第一轮后 | 第二轮后（最终） |
|---|---|---|---|
| 空闲 CPU 占用 | ~26% | 0.06%(短暂) 后复升至 15%+ | **0.17%** 长期稳定 |
| git 进程 spawn | 10秒10个 | 暂停后复发 10秒16个 | **0 个** |
| `git add -A` 耗时 | ~21秒 | **仍 ~21秒** | **213ms** |
| `简历/.git/objects` | 675 MB | 0 MB | 0 MB |
| `简历` 非业务文件 | 5271个/887MB | 5271个/887MB(未处理) | 被.gitignore排除 |
| `毕设/.git/objects` | 170 MB | 170 MB | 0 MB |
| `数理方程` git 状态 | 非 Git | 已 init | 已 init |
| `logs_2.sqlite` | 232 MB | 已备份 | 已备份 |

---

## 五、修复持久性评估

| 修复项 | 持久性 | 复发风险 | 复发条件 |
|---|---|---|---|
| `.gitignore` 排除缓存目录 | **长期有效** | 低 | .gitignore 被删，或新增其他大目录未加入忽略 |
| `git gc --prune=now` 清理 objects | **暂时有效** | 中 | Codex 继续 git add 大文件但不 commit |
| `git init` 非Git目录 | **长期有效** | 低 | 目录被删重建 |
| SQLite/日志清理 | **暂时有效** | 高 | logs_2.sqlite 已被 Codex 重建，会随使用再次膨胀 |

**核心缺口**：以上修复均针对症状。真正的缺陷（Codex 缺少 git 操作超时/退避机制、不区分业务文件与缓存文件）仍在。以下场景会复发：
- 在工作区引入新的大目录（node_modules、缓存、构建产物等）
- `.gitignore` 被误删或 Codex 的 `git add -A` 使用了 `--force`
- 新的工作区目录没做 `git init`

---

## 六、长期维护方案

### 巡检脚本

将以下脚本保存为 `Codex-Workspace-HealthCheck.ps1`，建议每周运行一次，或设为 Windows 计划任务：

```powershell
# Codex 工作区健康巡检脚本
# 检查: 非Git目录 / .git膨胀 / 工作区文件数 / git add -A 耗时

$workspaces = @(
  "C:\Users\Administrator\Documents\数理方程",
  "C:\Users\Administrator\Documents\简历",
  "C:\Users\Administrator\Documents\翻译",
  "C:\Users\Administrator\Documents\测试markdown",
  "C:\Users\Administrator\Documents\news-aggregation-project",
  "C:\Users\Administrator\Documents\ai-agent项目",
  "C:\Users\Administrator\Documents\lele_api price eval",
  "C:\Users\Administrator\Documents\warcraft3 1.27 map edit",
  "C:\Users\Administrator\Documents\毕设"
)

$warn = $false
foreach($d in $workspaces){
  if(-not (Test-Path $d)){ continue }
  $isGit = Test-Path (Join-Path $d ".git")

  # 检查1: 非Git目录
  if(-not $isGit){
    Write-Host "[警告] $d 非 Git 目录 -> write-tree 会 fatal" -ForegroundColor Yellow
    $warn = $true; continue
  }

  # 检查2: .git/objects 膨胀
  $objDir = Join-Path $d ".git\objects"
  $objMB = [math]::Round((Get-ChildItem $objDir -Recurse -File -Force -ErrorAction SilentlyContinue |
            Measure-Object Length -Sum).Sum/1MB,2)
  if($objMB -gt 50){
    Write-Host "[警告] $d .git/objects=$objMB MB -> 执行 git gc --prune=now" -ForegroundColor Yellow
    $warn = $true
  }

  # 检查3: 工作区文件数（含子目录）
  $fileCnt = (Get-ChildItem $d -Recurse -File -Force -ErrorAction SilentlyContinue | Measure-Object).Count
  if($fileCnt -gt 500){
    Write-Host "[警告] $d 含 $fileCnt 个文件 -> 检查是否有非业务目录需加入 .gitignore" -ForegroundColor Yellow
    $warn = $true
  }

  # 检查4: .gitignore 是否存在
  if(-not (Test-Path (Join-Path $d ".gitignore"))){
    Write-Host "[提示] $d 无 .gitignore -> 建议添加以排除非业务文件" -ForegroundColor Cyan
  }

  # 检查5: git add -A 耗时
  Push-Location $d
  $sw=[System.Diagnostics.Stopwatch]::StartNew()
  git -c core.hooksPath=NUL -c core.fsmonitor= add -A --dry-run 2>&1 | Out-Null
  $sw.Stop()
  if($sw.ElapsedMilliseconds -gt 3000){
    Write-Host "[警告] $d git add -A 耗时 $($sw.ElapsedMilliseconds)ms -> 工作区有大量非业务文件" -ForegroundColor Yellow
    $warn = $true
  }
  Pop-Location
}

# 检查6: logs_2.sqlite 体积
$logDb = "C:\Users\Administrator\.codex\logs_2.sqlite"
if(Test-Path $logDb){
  $logMB = [math]::Round((Get-Item $logDb).Length/1MB,2)
  if($logMB -gt 50){
    Write-Host "[警告] logs_2.sqlite=$logMB MB -> 备份后清空" -ForegroundColor Yellow
    $warn = $true
  }
}

if(-not $warn){ Write-Host "所有工作区健康度正常" -ForegroundColor Green }
```

### 设为 Windows 计划任务（每周日 3:00 执行）

```powershell
$action = New-ScheduledTaskAction -Execute "powershell.exe" `
  -Argument "-ExecutionPolicy Bypass -File `"C:\path\to\Codex-Workspace-HealthCheck.ps1`""
$trigger = New-ScheduledTaskTrigger -Weekly -DaysOfWeek Sunday -At 3am
Register-ScheduledTask -TaskName "CodexWorkspaceHealthCheck" `
  -Action $action -Trigger $trigger -Description "巡检 Codex 工作区 git 健康度"
```

### 日常注意事项

- 在 Codex 工作区目录里 `git add` 大文件后**及时 commit**，避免不可达 loose objects 堆积
- 若某个工作区不需要版本控制，仍然 `git init` 一个空仓库（哪怕不提交），让 `git write-tree` 能正常返回而不是 fatal
- **不要在 Codex 工作区目录里放置浏览器缓存、node_modules、构建产物等大目录**；如果必须放，加入 `.gitignore`
- 若 CPU 再次升高，首先运行诊断命令②监控 git spawn 频率，再用诊断命令④测量 `git add -A` 耗时，定位到具体目录

### 备份文件清理

修复产生的 `.bak` 备份文件（约 280MB）确认稳定 1-2 天后可删除：

```powershell
# 确认 Codex 稳定运行后，删除备份
Remove-Item "C:\Users\Administrator\.codex\logs_2.sqlite*.bak" -Force -ErrorAction SilentlyContinue
Remove-Item "C:\Users\Administrator\.codex\sqlite\logs_2.sqlite*.bak" -Force -ErrorAction SilentlyContinue
```

---

## 附：完整排查命令链路

### 第一轮排查

1. 检测工作目录 Git 状态 -> 非 Git 仓库
2. 定位 Codex 数据目录 -> `.codex`、`AppData\Roaming\Codex`、`AppData\Local\Codex`
3. 扫描大文件 -> `logs_2.sqlite`(232MB)、桌面日志(654MB)
4. 读取 `config.toml` -> 无 git/telemetry 开关，aimami 段不动
5. 备份清理 SQLite + 裁剪桌面日志 -> 释放 346MB
6. 冷启动 Codex -> UWP 应用用 shell:AppsFolder 启动
7. CPU 采样 -> 仍 18%（含启动开销）
8. 进程明细 -> 主进程 PID 22024 吃 CPU
9. git 命令行抓取 -> `git write-tree`，父进程是 Codex
10. git spawn 监控 -> 10 秒 10 个，确诊死循环
11. 定位活跃工作区 -> `简历`（`.git` 膨胀 675MB）+ `数理方程`（非 Git）
12. `git init 数理方程` + `git gc --prune=now 简历` -> 释放 675MB
13. 复测 CPU -> 0.06%（短暂正常）

### 第二轮排查（修复不完整导致的复发）

14. 用户反馈 CPU 复升至 15%+
15. 实时抓取 -> git 命令变为 `git add -A`，10秒 spawn 16 个
16. 测量 `git add -A` 耗时 -> 21000ms（21秒）
17. GIT_TRACE 定位 -> 扫描 `edge_debug_profile`(4154文件) + `tmp_edge_profile`(1117文件)
18. 创建 `.gitignore` 排除缓存目录 + 清空暂存区
19. 重测 `git add -A` -> 213ms（提速 50 倍）
20. 同时清理 `毕设` 170MB 膨胀 objects
21. 60 秒长周期 CPU 采样 -> 0.17% 长期稳定
