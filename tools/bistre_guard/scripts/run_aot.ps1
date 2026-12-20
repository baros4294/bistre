$ErrorActionPreference = 'Stop'
if ($args.Count -lt 1) {
  [Console]::Error.WriteLine('ERROR: missing AOT tool name')
  exit 64
}
$Tool = [string]$args[0]
[string[]]$ToolArgs = @()
if ($args.Count -gt 1) {
  [string[]]$ToolArgs = @($args[1..($args.Count - 1)])
}

$entryMap = @{
  'bistre_guard'   = 'tools/bistre_guard/bin/bistre_guard.dart'
  'bistre_i18n'    = 'tools/bistre_i18n/bin/bistre_i18n.dart'
  'bistre_version' = 'tools/bistre_guard/bin/bistre_version.dart'
}
if (-not $entryMap.ContainsKey($Tool)) {
  [Console]::Error.WriteLine("ERROR: unknown AOT tool '$Tool'")
  exit 64
}
$entry = $entryMap[$Tool]

$cacheDir = '.dart_tool/bistre_tools'
$null = New-Item -ItemType Directory -Force -Path $cacheDir

$dartVer = (& dart --version 2>&1 | Out-String).Trim()
$osArch = "$($env:OS)/$($env:PROCESSOR_ARCHITECTURE)"

$sha = [System.Security.Cryptography.SHA256]::Create()
$enc = [System.Text.Encoding]::UTF8
function Add-HashString([string]$s) {
  $b = $enc.GetBytes($s)
  $null = $sha.TransformBlock($b, 0, $b.Length, $b, 0)
}
function Add-HashFile([string]$rel) {
  if (Test-Path -LiteralPath $rel) {
    Add-HashString("FILE:$rel`n")
    $bytes = [System.IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $rel).Path)
    $null = $sha.TransformBlock($bytes, 0, $bytes.Length, $bytes, 0)
    Add-HashString("`n")
  }
}

Add-HashString("TOOL:$Tool`nSDK:$dartVer`nARCH:$osArch`n")
Add-HashFile('pubspec.lock')

$roots = @('tools/bistre_guard/lib', 'tools/bistre_guard/bin', 'tools/bistre_i18n/lib', 'tools/bistre_i18n/bin')
$files = @()
foreach ($r in $roots) {
  if (Test-Path -LiteralPath $r) {
    $files += Get-ChildItem -File -Recurse -Path $r | Where-Object { $_.Extension -eq '.dart' }
  }
}
$cwd = (Get-Location).Path
$relFiles = $files | ForEach-Object { $_.FullName.Substring($cwd.Length + 1).Replace('\', '/') } | Sort-Object
foreach ($rel in $relFiles) {
  Add-HashFile($rel)
}
Add-HashFile('tools/bistre_guard/pubspec.yaml')
Add-HashFile('tools/bistre_i18n/pubspec.yaml')

$empty = [byte[]]@()
$null = $sha.TransformFinalBlock($empty, 0, 0)
$hashHex = ([BitConverter]::ToString($sha.Hash)).Replace('-', '').ToLowerInvariant().Substring(0, 16)
$sha.Dispose()

$binPath = Join-Path $cacheDir "$Tool-$hashHex.exe"

if (-not (Test-Path -LiteralPath $binPath)) {
  $tmpPath = Join-Path $cacheDir "$Tool-$hashHex.$PID.tmp.exe"
  & dart compile exe $entry -o $tmpPath | Out-Null
  if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $tmpPath)) {
    Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue
    & dart run $entry @ToolArgs
    exit $LASTEXITCODE
  }
  try {
    Move-Item -LiteralPath $tmpPath -Destination $binPath -Force
  } catch {
    Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue
    if (-not (Test-Path -LiteralPath $binPath)) {
      & dart run $entry @ToolArgs
      exit $LASTEXITCODE
    }
  }
  Get-ChildItem -File -Path $cacheDir -Filter "$Tool-*.exe" -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -ne "$Tool-$hashHex.exe" -and -not $_.Name.Contains('.tmp.') } |
    ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue }
}

try {
  & $binPath @ToolArgs
  exit $LASTEXITCODE
} catch {
  & dart run $entry @ToolArgs
  exit $LASTEXITCODE
}
