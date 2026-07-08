# Codex 空闲 CPU 占用过高排障手册

> 修复 Codex (Microsoft Store / UWP 版) 在 Windows 10 空闲时 CPU 占用高达 ~26% 的问题。
> 实测修复后空闲 CPU 降至 **0.06%**。

## 问题概述

Codex 在空闲（未发送请求）时持续占用 15%~30% CPU，机器发热、风扇高速运转。

## 根因

Codex 内置工作区变更检测机制，高频调用 `git write-tree` 计算树哈希。当工作区目录出现以下两种异常时，演变为死循环：

1. **非 Git 目录** — `git write-tree` 返回 fatal(128)，Codex 不断重试
2. **Git 仓库 .git/objects 膨胀** — 675MB 不可达 loose objects，每次操作极慢，叠加高频轮询拉满 CPU

## 文档内容

完整排障手册见 [`Codex-CPU-Fix-Manual.md`](./Codex-CPU-Fix-Manual.md)，包含：

- **检测方法** — 三条诊断命令，快速判断是否命中本 Bug
- **原因分析** — 三嫌疑排查、根因定位、膨胀数据全景、配置审查结论
- **解决方法** — 四个修复步骤（git init / git gc / SQLite 备份 / 日志裁剪），配可执行脚本
- **验证** — UWP 冷启动 + 30 秒 CPU 采样脚本 + 达标标准
- **复发预防** — 巡检脚本 + 日常注意事项

## 快速自检

```powershell
# 监控 git 进程 spawn 频率（10秒内新增 ≥5 个即确诊）
$seen=@{}; $t0=Get-Date
while((Get-Date) -lt $t0.AddSeconds(10)){
  Get-Process -Name "git" -ErrorAction SilentlyContinue | ForEach-Object {
    if(-not $seen.ContainsKey($_.Id)){ $seen[$_.Id]=1; Write-Host "+新git进程 PID=$($_.Id)" }
  }
  Start-Sleep -Milliseconds 500
}
Write-Host "10秒内新增git进程: $($seen.Count) 个"
```

## 环境

- Windows 10
- Codex 26.623.19656.0 (Microsoft Store / UWP)
- 修复日期：2026-07-09
