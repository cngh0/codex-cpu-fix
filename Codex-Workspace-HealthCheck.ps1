# Codex 工作区健康巡检脚本
# 检查: 非Git目录 / .git膨胀 / 工作区文件数 / git add -A 耗时
# 用法: powershell -ExecutionPolicy Bypass -File Codex-Workspace-HealthCheck.ps1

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

  if(-not $isGit){
    Write-Host "[警告] $d 非 Git 目录 -> write-tree 会 fatal" -ForegroundColor Yellow
    $warn = $true; continue
  }

  $objDir = Join-Path $d ".git\objects"
  $objMB = [math]::Round((Get-ChildItem $objDir -Recurse -File -Force -ErrorAction SilentlyContinue |
            Measure-Object Length -Sum).Sum/1MB,2)
  if($objMB -gt 50){
    Write-Host "[警告] $d .git/objects=$objMB MB -> 执行 git gc --prune=now" -ForegroundColor Yellow
    $warn = $true
  }

  $fileCnt = (Get-ChildItem $d -Recurse -File -Force -ErrorAction SilentlyContinue | Measure-Object).Count
  if($fileCnt -gt 500){
    Write-Host "[警告] $d 含 $fileCnt 个文件 -> 检查是否有非业务目录需加入 .gitignore" -ForegroundColor Yellow
    $warn = $true
  }

  if(-not (Test-Path (Join-Path $d ".gitignore"))){
    Write-Host "[提示] $d 无 .gitignore -> 建议添加以排除非业务文件" -ForegroundColor Cyan
  }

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

$logDb = "C:\Users\Administrator\.codex\logs_2.sqlite"
if(Test-Path $logDb){
  $logMB = [math]::Round((Get-Item $logDb).Length/1MB,2)
  if($logMB -gt 50){
    Write-Host "[警告] logs_2.sqlite=$logMB MB -> 备份后清空" -ForegroundColor Yellow
    $warn = $true
  }
}

if(-not $warn){ Write-Host "所有工作区健康度正常" -ForegroundColor Green }
