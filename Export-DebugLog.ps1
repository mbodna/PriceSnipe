# Writes the PriceSnipe debug log to a text file.
# In game: /reload (or log out) so WoW saves the log, then run this script.
# Usage: right-click > Run with PowerShell, or: powershell -File Export-DebugLog.ps1 [-OutFile path]
param([string]$OutFile)

$wow = (Resolve-Path (Join-Path $PSScriptRoot "..\..\..")).Path
$files = Get-ChildItem (Join-Path $wow "WTF\Account\*\SavedVariables\PriceSnipe.lua") -ErrorAction SilentlyContinue |
	Sort-Object LastWriteTime -Descending
if (-not $files) { Write-Host "No PriceSnipe saved data found under $wow\WTF. /reload in game first."; exit 1 }

$lines = New-Object System.Collections.Generic.List[string]
$inLog = $false
foreach ($line in Get-Content $files[0].FullName -Encoding UTF8) {
	if (-not $inLog) { if ($line -match '^\s*\["debugLog"\]\s*=\s*\{') { $inLog = $true }; continue }
	if ($line -match '^\s*\},?\s*$') { break }
	if ($line -match '^\s*"(.*)",(\s*--\s*\[\d+\])?\s*$') {
		$lines.Add(($matches[1] -replace '\\"', '"' -replace '\\\\', '\'))
	}
}
if ($lines.Count -eq 0) { Write-Host "The debug log is empty. Turn it on with /snipe debug on, then /reload."; exit 1 }

if (-not $OutFile) { $OutFile = Join-Path $wow ("PriceSnipe-debug-{0:yyyyMMdd-HHmmss}.txt" -f (Get-Date)) }
$lines | Set-Content $OutFile -Encoding UTF8
Write-Host "Wrote $($lines.Count) lines to $OutFile"
