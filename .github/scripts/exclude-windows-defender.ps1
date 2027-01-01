$ErrorActionPreference = 'Stop'
try {
  $defender = Get-Service -Name WinDefend -ErrorAction SilentlyContinue
} catch {
  $message = ($_.Exception.Message -replace '[\r\n]+', ' ').Trim()
  Write-Output "::warning::Windows Defender service check failed: $message"
  exit 0
}
if ($null -eq $defender -or $defender.Status -ne 'Running') {
  exit 0
}
$workspaceDir = if ($env:WORKSPACE_DIR) { $env:WORKSPACE_DIR } else { $env:GITHUB_WORKSPACE }
$cargoHome = if ($env:CARGO_HOME) { $env:CARGO_HOME } elseif ($env:USERPROFILE) { Join-Path $env:USERPROFILE '.cargo' } else { $null }
$rustupHome = if ($env:USERPROFILE) { Join-Path $env:USERPROFILE '.rustup' } else { $null }
$pubCache = if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'Pub\Cache' } else { $null }
$paths = @(
  @(
    $workspaceDir,
    $cargoHome,
    $rustupHome,
    $env:RUNNER_TOOL_CACHE,
    $env:RUNNER_TEMP,
    $env:TEMP,
    $env:TMP,
    $pubCache
  ) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique
)
if ($paths.Count -eq 0) {
  exit 0
}
try {
  Add-MpPreference -ExclusionPath $paths -ErrorAction Stop
  exit 0
} catch {
  # Fall back to per-path registration so one invalid path never drops valid exclusions.
}
foreach ($path in $paths) {
  try {
    Add-MpPreference -ExclusionPath $path -ErrorAction Stop
  } catch {
    $message = if ($_.Exception -and -not [string]::IsNullOrWhiteSpace($_.Exception.Message)) {
      $_.Exception.Message
    } else {
      "$_"
    }
    $message = ($message -replace '[\r\n]+', ' ').Trim()
    Write-Output "::warning::Windows Defender exclusion skipped for '$path': $message"
  }
}
exit 0
