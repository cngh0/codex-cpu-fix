# Codex Git Polling Guard - Auto-kill git spin loops and log triggers
# Usage: powershell -ExecutionPolicy Bypass -File Codex-GitGuard.ps1
# Stop: close this PowerShell window

$LogPath = "C:\Users\Administrator\.codex\git-guard.log"
$Threshold = 5
$KillMode = $true

function Write-Log($msg, $color="White") {
    $line = "[{0}] {1}" -f (Get-Date).ToString("yyyy-MM-dd HH:mm:ss"), $msg
    Write-Host $line -ForegroundColor $color
    Add-Content -Path $LogPath -Value $line -Encoding UTF8
}

Write-Log "=== Codex GitGuard Started ===" "Green"
Write-Log "Mode: $(if($KillMode){'auto-kill'}else{'log-only'})  Threshold: >$Threshold git procs in 10s"
Write-Log "Log: $LogPath"
Write-Log ""

$round = 0
while($true) {
    $round++
    $seen = @{}
    $cmds = @()
    $t0 = Get-Date
    while((Get-Date) -lt $t0.AddSeconds(10)){
        $cur = Get-CimInstance Win32_Process -Filter "Name='git.exe'" -ErrorAction SilentlyContinue
        if($cur){
            foreach($p in $cur){
                if(-not $seen.ContainsKey($p.ProcessId)){
                    $seen[$p.ProcessId] = $p.CommandLine
                    $cmds += $p.CommandLine
                }
            }
        }
        Start-Sleep -Milliseconds 500
    }
    $count = $seen.Count

    if($count -ge $Threshold){
        Write-Log "[Round $round] SPIN LOOP DETECTED! $count git procs in 10s" "Red"
        $cmdTypes = @{}
        foreach($c in $cmds){
            if($c -match "diff "){ $cmdTypes["diff"]++ }
            elseif($c -match "write-tree"){ $cmdTypes["write-tree"]++ }
            elseif($c -match "add "){ $cmdTypes["add"]++ }
            elseif($c -match "status"){ $cmdTypes["status"]++ }
            else { $cmdTypes["other"]++ }
        }
        $cmdSummary = ($cmdTypes.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join " "
        Write-Log "  Commands: $cmdSummary" "Yellow"
        $main = Get-Process -Name "codex" -ErrorAction SilentlyContinue | Sort-Object CPU -Descending | Select-Object -First 1
        if($main){
            Write-Log "  Codex main PID=$($main.Id) CPU=$([math]::Round($main.CPU,1))s" "Yellow"
        }
        if($KillMode){
            Get-Process -Name "git" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
            Write-Log "  All git processes killed" "Cyan"
        }
        Write-Log ""
        Start-Sleep -Seconds 30
    } elseif($count -gt 0){
        Write-Log "[Round $round] Normal: $count git procs in 10s" "DarkGray"
    }
}
