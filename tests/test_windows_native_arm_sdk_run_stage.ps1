# Tests Run-Stage, the native-stage runner of
# .github/scripts/windows-native-arm-sdk.ps1, on its own.
#
# Run: pwsh -NoProfile -File tests/test_windows_native_arm_sdk_run_stage.ps1
# (`just test-arm-sdk-run-stage`). Runs on Linux, macOS and Windows.
#
# The provider script refuses to run anywhere but a native Windows ARM64 host,
# so this test does not run the script. It parses it, takes the definitions of
# Run-Stage and Hash-File out of its syntax tree, and calls Run-Stage on a real
# child process: this pwsh itself, printing a known line. Nothing is faked: the
# stage's stdout, stderr and ownership record are real files in a temporary
# directory, removed at the end.
#
# What it pins: Run-Stage returns the stage's stdout as ONE string. The callers
# do `(Run-Stage ...).Trim()` and `-notmatch` on the result. A statement that
# emits a value into the function's output (for example a Task awaiter's
# GetResult(), which returns a VoidTaskResult on .NET) turns the result into an
# array, and `.Trim()` then fails with "[System.Threading.Tasks.VoidTaskResult]
# does not contain a method named 'Trim'" (CI (reprobuild) windows-arm64,
# 2026-12-19). A failing stage must still throw.

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$scriptPath = Join-Path $PSScriptRoot '../.github/scripts/windows-native-arm-sdk.ps1'
$tokens = $null; $parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count -ne 0) { throw "windows-native-arm-sdk.ps1 does not parse: $($parseErrors[0])" }
foreach ($name in @('Hash-File', 'Run-Stage')) {
  $definition = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name }, $true))
  if ($definition.Count -ne 1) { throw "expected one definition of $name, found $($definition.Count)" }
  . ([scriptblock]::Create($definition[0].Extent.Text))
}

$script:failures = 0
$script:passes = 0
$tempRoot = if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { [System.IO.Path]::GetTempPath() }
# Run-Stage reads $root (where it writes the stage files) and appends to
# $receipt.stages, as the provider script's own top level provides them.
$root = Join-Path $tempRoot ("arm-sdk-run-stage-test-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $root | Out-Null
$receipt = [ordered]@{ stages = @() }
$pwshImage = (Get-Process -Id $PID).Path

function Check([string]$Name, [scriptblock]$Body) {
  try { & $Body; $script:passes++; Write-Host "ok   $Name" }
  catch { $script:failures++; Write-Host "FAIL $Name : $($_.Exception.Message)" }
}

try {
  Check 'a successful stage returns its stdout as one string' {
    $result = Run-Stage 'echo-stage' $pwshImage @('-NoProfile', '-NonInteractive', '-Command', "[Console]::Out.Write('native-arm-roundtrip')")
    if ($result -isnot [string]) {
      $types = (@($result) | ForEach-Object { if ($null -eq $_) { 'null' } else { $_.GetType().FullName } }) -join ', '
      throw "Run-Stage returned [$types], not one string"
    }
    if ($result.Trim() -ne 'native-arm-roundtrip') { throw "stdout was '$result'" }
  }
  Check 'a failing stage throws and is recorded' {
    $threw = $false
    try { Run-Stage 'fail-stage' $pwshImage @('-NoProfile', '-NonInteractive', '-Command', 'exit 3') | Out-Null }
    catch { $threw = $_.Exception.Message -eq 'Native stage failed: fail-stage' }
    if (-not $threw) { throw 'a stage that exits 3 did not throw "Native stage failed: fail-stage"' }
    $last = $receipt.stages[-1]
    if ($last.name -ne 'fail-stage' -or $last.exit -ne 3) { throw "receipt row is name=$($last.name) exit=$($last.exit)" }
  }
} finally {
  Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "$script:passes passed, $script:failures failed"
if ($script:failures -ne 0) { exit 1 }
