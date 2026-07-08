# Codex 空闲 CPU 占用过高排障手册

> 修复 Codex (Microsoft Store / UWP 版) 在 Windows 10 空闲时 CPU 占用高达 ~26% 的问题。
> 经两轮排查，实测修复后空闲 CPU 长期稳定在 **0.17%**。

## 问题概述

Codex 在空闲（未发送请求）时持续占用 15%~30% CPU，机器发热、风扇高速运转。

## 根因

Codex 内置工作区变更检测机制，高频调用 `git write-tree` + `git add -A` 检测文件变更。当工作区存在以下三种异常中的任意一种时，单次 git 操作耗时飙升至 18~21 秒，叠加高频轮询导致 CPU 饱和：

1. **非 Git 目录** — `git write-tree` 返回 fatal(128)，Codex 不断重试（因素B）
2. **.git/objects 膨胀** — 675MB 不可达 loose objects，write-tree 遍历极慢（因素A）
3. **工作区混入大量非业务文件** — 5271 个浏览器缓存文件，`git add -A` 扫描耗时 21 秒（因素C，第二轮发现）

> 三者可独立或叠加触发。第一轮只修了 A+B，遗漏 C，导致 CPU 先正常后复发。第二轮补修 C 后长期稳定。

## 文档内容

完整排障手册见 [`Codex-CPU-Fix-Manual.md`](./Codex-CPU-Fix-Manual.md)，包含：

- **检测方法** — 四条诊断命令（CPU 监控 / git spawn 频率 / 命令行抓取 / add-A 耗时），快速判断是否命中本 Bug
- **原因分析** — 完整因果链、三因素详解、为什么第一轮修复后复发、膨胀数据全景、配置审查结论
- **解决方法** — 五个修复步骤（git init / git gc / .gitignore / SQLite 备份 / 日志裁剪），配可执行脚本
- **验证** — UWP 冷启动 + 60 秒 CPU 采样脚本 + 达标标准 + 三阶段实测对比
- **持久性评估** — 每项修复的持久性/复发风险/核心缺口
- **长期维护方案** — 巡检脚本 + 计划任务配置 + 日常注意事项

## 快速自检

```powershell
# 监控 git 进程 spawn 频率（10秒内新增 >=5 个即确诊）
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
