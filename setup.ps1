param(
    [string]$BaseUrl = "http://127.0.0.1:3900",
    [switch]$StartVoiceStudio
)
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
New-Item -ItemType Directory -Force -Path (Join-Path $here 'data\output'),(Join-Path $here 'data\state'),(Join-Path $here 'data\translated'),(Join-Path $here 'data\profiles') | Out-Null
Write-Host '检查 VoiceStudio API...' -ForegroundColor Cyan
try {
    $health = Invoke-RestMethod -Uri ($BaseUrl.TrimEnd('/') + '/health') -TimeoutSec 5
    Write-Host 'VoiceStudio API 已连接。' -ForegroundColor Green
} catch {
    Write-Warning "无法连接 $BaseUrl。请先启动 VoiceStudio，再重新运行 setup.ps1。"
}
try {
    Invoke-RestMethod -Method Put -Uri ($BaseUrl.TrimEnd('/') + '/api/settings/compute-device') -ContentType 'application/json' -Body '{"value":"cpu"}' -TimeoutSec 10 | Out-Null
    Write-Host '已请求 CPU-only 计算模式。' -ForegroundColor Green
} catch {
    Write-Warning 'CPU 设置接口暂不可用；请在 VoiceStudio 设置中选择 CPU。'
}
$manifest = Get-Content (Join-Path $here 'model-manifest.json') -Raw -Encoding UTF8 | ConvertFrom-Json
Write-Host "模型清单已读取：$($manifest.required_models.Count) 项。" -ForegroundColor Green
Write-Host "缓存目录：$($manifest.cache_root)" -ForegroundColor DarkGray
Write-Host '请在 VoiceStudio 模型管理页下载清单中的 required=true 项；Argos Translate 需安装 en→fr 包。' -ForegroundColor Yellow
Write-Host '安装检查完成。现在可双击 Open-French-Video-Tool.cmd。' -ForegroundColor Green
