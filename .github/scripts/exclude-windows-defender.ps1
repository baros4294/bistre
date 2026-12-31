$ErrorActionPreference = 'Stop'
if ((Get-Service -Name WinDefend -ErrorAction SilentlyContinue).Status -ne 'Running') {
  exit 0
}
$workspaceDir = if ($env:WORKSPACE_DIR) { $env:WORKSPACE_DIR } else { $env:GITHUB_WORKSPACE }
$cargoHome = if ($env:CARGO_HOME) { $env:CARGO_HOME } else { Join-Path $env:USERPROFILE '.cargo' }
$paths = @(
  $workspaceDir,
  $cargoHome,
  (Join-Path $env:USERPROFILE '.rustup'),
  $env:RUNNER_TOOL_CACHE,
  $env:RUNNER_TEMP,
  (Join-Path $env:LOCALAPPDATA 'Pub\Cache')
) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique
if ($paths.Count -gt 0) {
  Add-MpPreference -ExclusionPath $paths
}
