# Run from a clean disposable test machine with Go, Chrome for Testing and Node.
# The test exercises real Native Messaging registry lookup for this Windows user.
param([switch]$DisposableVM)
$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest
Set-Location (Join-Path $PSScriptRoot "..")
function Invoke-Checked([string]$Program, [string[]]$Arguments) {
  & $Program @Arguments
  if ($LASTEXITCODE -ne 0) { throw "$Program failed with exit code $LASTEXITCODE" }
}
Invoke-Checked "go" @("run", "github.com/tc-hib/go-winres@v0.3.3", "make", "--arch", "amd64,arm64")
Invoke-Checked "go" @("vet", "./...")
Invoke-Checked "go" @("test", "-count=3", "./...")
Invoke-Checked "node" @("tests/build.mjs")
if ($DisposableVM) {
  $env:AI_DESK_DISPOSABLE_VM = "1"
  Invoke-Checked "npm.cmd" @("ci", "--ignore-scripts", "--no-fund", "--no-audit")
  Invoke-Checked "node" @("node_modules/playwright-core/cli.js", "install", "chromium", "--no-shell")
  Invoke-Checked "node" @("tests/chrome.mjs")
} else {
  Write-Host "The Chrome integration test requires -DisposableVM on a clean Windows test machine."
}
