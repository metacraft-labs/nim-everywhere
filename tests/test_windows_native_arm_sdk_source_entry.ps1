# Tests how .github/scripts/windows-native-arm-sdk.ps1 hashes one tracked
# entry of the owning source (Source-Entry-Bytes, Git-Link-Target-Bytes,
# Git-Blob-OID and the refusal Assert-Pinned-Blob), on its own.
#
# Run: pwsh -NoProfile -File tests/test_windows_native_arm_sdk_source_entry.ps1
# (`just test-arm-sdk-source-entry`). Runs on Linux, macOS and Windows.
#
# The provider script refuses to run anywhere but a native Windows ARM64 host,
# so this test parses it and takes the three definitions out of its syntax
# tree, as tests/test_windows_native_arm_sdk_run_stage.ps1 does. Nothing is
# faked: the entries are real symlinks and real files in a temporary
# directory, removed at the end. Creating a symlink needs the right to do so
# on Windows; without it the test fails rather than skipping.
#
# What it pins: a symlink's blob is its target in Git's form, with "/"
# separators. Git for Windows writes the target with "\" when it checks the
# link out, and the provider read it back as .NET reports it: the likely
# reason the checkout of this repository's own .agents/AGENTS.md
# (-> ../AGENTS.md) was refused as "Physical source differs from pinned
# blob" on a host that creates real symlinks. The repair rewrites "\" to "/" in a symlink's target only: a
# regular file's bytes, and a target that names another path, still differ.

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$scriptPath = Join-Path $PSScriptRoot '../.github/scripts/windows-native-arm-sdk.ps1'
$tokens = $null; $parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count -ne 0) { throw "windows-native-arm-sdk.ps1 does not parse: $($parseErrors[0])" }
foreach ($name in @('Git-Link-Target-Bytes', 'Git-Blob-OID', 'Assert-Pinned-Blob', 'Source-Entry-Bytes')) {
  $definition = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name }, $true))
  if ($definition.Count -ne 1) { throw "expected one definition of $name, found $($definition.Count)" }
  . ([scriptblock]::Create($definition[0].Extent.Text))
}

# The blob Git records for .agents/AGENTS.md (`git ls-tree HEAD .agents/AGENTS.md`):
# the 12 bytes "../AGENTS.md". The same text with "\" hashes to 05b5d1a3...,
# which is what the provider computed before the repair.
$pinnedLinkOID = 'be77ac83a1895cfa9e271961ba1e565c273c717c'
$backslashTextOID = '05b5d1a39daeb7196d14e7b27cbb4718e3c240cd'

$script:failures = 0
$script:passes = 0
$tempRoot = if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { [System.IO.Path]::GetTempPath() }
$root = Join-Path $tempRoot ("arm-sdk-source-entry-test-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $root | Out-Null

function Check([string]$Name, [scriptblock]$Body) {
  try { & $Body; $script:passes++; Write-Host "ok   $Name" }
  catch { $script:failures++; Write-Host "FAIL $Name : $($_.Exception.Message)" }
}
function New-Link([string]$name, [string]$target) {
  $path = Join-Path $root $name
  [System.IO.File]::CreateSymbolicLink($path, $target) | Out-Null
  $item = Get-Item -LiteralPath $path -Force
  if (-not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw "$name was not created as a symlink" }
  if ([string]$item.LinkTarget -ne $target) { throw "$name reads back as '$($item.LinkTarget)', not '$target'" }
  $path
}
function New-File([string]$name, [string]$text) {
  $path = Join-Path $root $name
  [System.IO.File]::WriteAllBytes($path, [Text.Encoding]::UTF8.GetBytes($text))
  $path
}

try {
  Check 'the oid function agrees with Git for the pinned link blob' {
    $oid = Git-Blob-OID ([Text.Encoding]::UTF8.GetBytes('../AGENTS.md'))
    if ($oid -ne $pinnedLinkOID) { throw "got $oid" }
  }
  Check 'a symlink whose target reads back with "\" matches the pinned blob' {
    $entry = Source-Entry-Bytes (New-Link 'back' '..\AGENTS.md') '120000'
    if ($entry.kind -ne 'link') { throw "kind $($entry.kind)" }
    # Source-State hashes these bytes with SHA256::HashData, which takes byte[] only.
    if ($entry.bytes -isnot [byte[]]) { throw "bytes are $($entry.bytes.GetType().FullName), not byte[]" }
    Assert-Pinned-Blob '.agents/AGENTS.md' $pinnedLinkOID $entry.bytes
  }
  Check 'a symlink whose target reads back with "/" matches the pinned blob' {
    $oid = Git-Blob-OID (Source-Entry-Bytes (New-Link 'fwd' '../AGENTS.md') '120000').bytes
    if ($oid -ne $pinnedLinkOID) { throw "got $oid" }
  }
  Check 'a symlink to another path still differs from the pinned blob' {
    $bytes = (Source-Entry-Bytes (New-Link 'other' '..\README.md') '120000').bytes
    $refusal = $null
    try { Assert-Pinned-Blob '.agents/AGENTS.md' $pinnedLinkOID $bytes } catch { $refusal = $_.Exception.Message }
    if ($null -eq $refusal) { throw 'a different target was accepted' }
    $found = Git-Blob-OID ([Text.Encoding]::UTF8.GetBytes('../README.md'))
    $expected = "Physical source differs from pinned blob: .agents/AGENTS.md (pinned $pinnedLinkOID, found $found)"
    if ($refusal -ne $expected) { throw "refused with '$refusal'" }
  }
  Check 'a regular file is hashed as it is: "\" in its content is kept' {
    $entry = Source-Entry-Bytes (New-File 'plain' '..\AGENTS.md') '100644'
    if ($entry.kind -ne 'file') { throw "kind $($entry.kind)" }
    if ($entry.bytes -isnot [byte[]]) { throw "bytes are $($entry.bytes.GetType().FullName), not byte[]" }
    $oid = Git-Blob-OID $entry.bytes
    if ($oid -ne $backslashTextOID) { throw "got $oid" }
  }
  Check 'a link checked out as a plain file is hashed as it is' {
    $entry = Source-Entry-Bytes (New-File 'plainlink' '..\AGENTS.md') '120000'
    if ($entry.kind -ne 'regular-file-link') { throw "kind $($entry.kind)" }
    if ((Git-Blob-OID $entry.bytes) -ne $backslashTextOID) { throw 'its content was rewritten' }
    $refused = $false
    try { Assert-Pinned-Blob '.agents/AGENTS.md' $pinnedLinkOID $entry.bytes } catch { $refused = $true }
    if (-not $refused) { throw 'a plain file holding "\" was accepted as the pinned link' }
    $entry = Source-Entry-Bytes (New-File 'plainlink2' '../AGENTS.md') '120000'
    if ((Git-Blob-OID $entry.bytes) -ne $pinnedLinkOID) { throw 'its content was not hashed as it is' }
  }
  Check 'a symlink at a path Git records as a regular file is refused' {
    $threw = $false
    try { Source-Entry-Bytes (New-Link 'notalink' '../AGENTS.md') '100644' | Out-Null } catch { $threw = $_.Exception.Message -eq 'Unexpected source reparse point' }
    if (-not $threw) { throw 'not refused' }
  }
}
finally {
  if ($root -and (Test-Path -LiteralPath $root)) { Remove-Item -LiteralPath $root -Recurse -Force }
}

Write-Host "$($script:passes) passed, $($script:failures) failed"
if ($script:failures -ne 0) { exit 1 }
