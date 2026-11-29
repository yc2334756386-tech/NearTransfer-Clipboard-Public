param([string[]]$Offer, [switch]$Clipboard)
$ErrorActionPreference = 'Stop'
Set-Location -LiteralPath $PSScriptRoot
$pythonCommand = Get-Command python -ErrorAction SilentlyContinue
if (-not $pythonCommand) { throw '请先安装 Python 3.11 或更新版本，并勾选 Add Python to PATH。' }
if (-not (Test-Path -LiteralPath '.venv\Scripts\python.exe')) {
    & python -m venv .venv
    if ($LASTEXITCODE -ne 0) { throw '创建 Python 环境失败。' }
}
$taskPython = Join-Path $PSScriptRoot '.venv\Scripts\python.exe'
& $taskPython -m pip install -r requirements.txt
if ($LASTEXITCODE -ne 0) { throw '安装依赖失败，请检查网络。' }
$taskArgs = @('neartransfer.py', '--data', (Join-Path $PSScriptRoot 'peer-data'))
if ($Clipboard) { $taskArgs += '--clipboard' }
foreach ($path in $Offer) { $taskArgs += @('--offer', $path) }
& $taskPython @taskArgs
