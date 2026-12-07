# Tests the tarball identity and location check of the windows-x64 native Nim
# binding (.github/scripts/native-nim-tarball-identity.ps1, called by
# bind-selected-native-nim.ps1) against fixtures on the real filesystem.
#
# Run: pwsh -NoProfile -File tests/test_bind_selected_native_nim.ps1
# (`just test-native-nim-binding`). Runs on Linux, macOS and Windows.
#
# Why fixtures and a fixture identity rather than the real Nim: no fixture can
# reproduce the reviewed archive's sha256 or nim.exe's blake3, so the checking
# function takes the reviewed table as a parameter and the cases here pass a
# fixture's table built from a small zip. The reviewed constants themselves
# are pinned by the first case. Nothing else is faked: the store is a real
# directory tree, the archive a real zip, the aliases real symlinks
# (junctions on Windows), and the profile has the shape of a keyed
# tool-identity entry. The PE and `nim --version` checks need a real Windows
# nim.exe and stay with bind-selected-native-nim.ps1; they are not covered.
#
# Each refusal case is paired with the accepting case on an identical fixture,
# so a check that refused everything would fail the positive control.

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '../.github/scripts/native-nim-tarball-identity.ps1')
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

$script:failures = 0
$script:passes = 0
# Everything the test writes is under this one directory, removed at the end;
# it never reads or writes a real reprobuild store.
$tempRoot = if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { [System.IO.Path]::GetTempPath() }
$tempBase = Join-Path $tempRoot ("native-nim-binding-test-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tempBase | Out-Null

$fixtureKey = '0123456789abcdef0123456789abcdef01234567'
$fixtureMembers = [ordered]@{
  'bin/nim.exe' = "MZ fixture nim executable`n"
  'config/nim.cfg' = "# fixture nim.cfg`n"
  'lib/system.nim' = "# fixture system`n"
  'lib/pure/times.nim' = "# fixture times`n"
  'lib/std/monotimes.nim' = "# fixture monotimes`n"
  'lib/pure/asyncdispatch.nim' = "# fixture asyncdispatch`n"
}

function New-DirectoryAlias([string]$Path, [string]$Target) {
  # A directory alias the binding must refuse: a junction on Windows (which
  # needs no privilege), a symlink elsewhere. .NET reports both with
  # FileAttributes.ReparsePoint (checked for Unix symlinks with pwsh 7.6).
  if ($IsWindows) { New-Item -ItemType Junction -Path $Path -Target $Target | Out-Null }
  else { New-Item -ItemType SymbolicLink -Path $Path -Value $Target | Out-Null }
  if (-not ((Get-Item -Force -LiteralPath $Path).Attributes -band [System.IO.FileAttributes]::ReparsePoint)) { throw "Fixture alias $Path does not carry the ReparsePoint attribute; the reparse cases would prove nothing." }
}

function New-Fixture([string]$Omit = '') {
  # A store root holding a realized prefix and its archive, a reviewed table
  # for that archive, and a profile shaped like the engine's keyed entry.
  # -Omit leaves one member out of both the prefix and the archive.
  $base = Join-Path $tempBase ([guid]::NewGuid().ToString('N'))
  $storeRoot = Join-Path $base 'store'
  $prefix = Join-Path $storeRoot "tool-store/prefixes/nim/2.2.10-$fixtureKey"
  $members = @($fixtureMembers.Keys | Where-Object { $_ -ne $Omit })
  foreach ($relative in $members) {
    $path = Join-Path $prefix $relative
    New-Item -ItemType Directory -Force -Path (Split-Path $path -Parent) | Out-Null
    [System.IO.File]::WriteAllText($path, $fixtureMembers[$relative])
  }
  $downloads = Join-Path $storeRoot 'tool-store/downloads'
  New-Item -ItemType Directory -Force -Path $downloads | Out-Null
  $staging = Join-Path $base 'nim.zip'
  $stream = [System.IO.File]::Open($staging, [System.IO.FileMode]::CreateNew)
  $zip = [System.IO.Compression.ZipArchive]::new($stream, [System.IO.Compression.ZipArchiveMode]::Create)
  try {
    foreach ($relative in $members) {
      $writer = [System.IO.StreamWriter]::new($zip.CreateEntry("nim-2.2.10/$relative").Open())
      try { $writer.Write($fixtureMembers[$relative]) } finally { $writer.Dispose() }
    }
  } finally { $zip.Dispose(); $stream.Dispose() }
  $sha = (Get-FileHash -LiteralPath $staging -Algorithm SHA256).Hash.ToLowerInvariant()
  Move-Item -LiteralPath $staging -Destination (Join-Path $downloads "$sha.archive")
  $url = 'https://example.invalid/nim-2.2.10-windows-x64.zip'
  $reviewed = @{
    version = '2.2.10'
    packageId = 'nim@2.2.10'
    archiveSha256 = $sha
    tarballUrl = $url
    lockIdentity = "tarball:nim@2.2.10:sha256:$sha"
    executableDigest = 'blake3:' + ('ab' * 32)
  }
  $nimProfile = [pscustomobject]@{
    packageSelector = 'nim'; executableName = 'nim'; packageId = 'nim@2.2.10'
    installMethod = 'tarball'; archiveType = 'zip'; stripComponents = 1
    tarballSha256 = $sha; tarballUrl = $url; tarballSelectedUrl = $url
    declaredExecutablePath = 'bin/nim.exe'; resolvedExecutableDigest = $reviewed.executableDigest
    resolvedExecutablePath = (Join-Path $prefix 'bin/nim.exe')
    selectedStorePath = $prefix; realizationBoundary = $prefix; realizedStorePaths = @($prefix)
    lockIdentity = $reviewed.lockIdentity
  }
  return [pscustomobject]@{ base = $base; storeRoot = $storeRoot; prefix = $prefix; reviewed = $reviewed; profile = $nimProfile }
}

function Set-ProfilePrefix($Fixture, [string]$Prefix) {
  $Fixture.profile.selectedStorePath = $Prefix
  $Fixture.profile.realizationBoundary = $Prefix
  $Fixture.profile.realizedStorePaths = @($Prefix)
  $Fixture.profile.resolvedExecutablePath = Join-Path $Prefix 'bin/nim.exe'
}

function Invoke-Check($Fixture) {
  Assert-ReviewedNimTarball -SelectedProfile $Fixture.profile -StoreRoot $Fixture.storeRoot -Reviewed $Fixture.reviewed
}

function Test-Accepts([string]$Name, [scriptblock]$Arrange) {
  $fixture = New-Fixture
  try {
    & $Arrange $fixture
    $result = Invoke-Check $fixture
    if ($result.files.Count -ne $fixtureMembers.Count -or $result.nim -ne (Join-Path $fixture.profile.selectedStorePath 'bin/nim.exe')) { throw "accepted with an unexpected result: $($result.files.Count) files, nim=$($result.nim)" }
    $script:passes++; Write-Host "PASS accepts: $Name"
  } catch { $script:failures++; Write-Host "FAIL accepts: $Name -- refused: $($_.Exception.Message)" }
}

function Test-Refuses([string]$Name, [string]$ExpectedMessage, [scriptblock]$Arrange, [string]$Omit = '') {
  $fixture = New-Fixture -Omit $Omit
  $arranged = $false
  try {
    & $Arrange $fixture
    $arranged = $true
    $null = Invoke-Check $fixture
    $script:failures++; Write-Host "FAIL refuses: $Name -- the check ACCEPTED it"
  } catch {
    if (-not $arranged) { $script:failures++; Write-Host "FAIL refuses: $Name -- fixture setup failed: $($_.Exception.Message)" }
    elseif ($_.Exception.Message -like "*$ExpectedMessage*") { $script:passes++; Write-Host "PASS refuses: $Name" }
    else { $script:failures++; Write-Host "FAIL refuses: $Name -- refused for the wrong reason: $($_.Exception.Message)" }
  }
}

try {
  # The reviewed constants the binding passes are the reviewed ones.
  $real = Get-ReviewedNimTarballIdentity
  $pinned = @{
    version = '2.2.10'
    packageId = 'nim@2.2.10'
    archiveSha256 = 'e6eaf87df71f83629a8877ac496bcd8cdb7755f9e860b982bb0b886e38eac1c3'
    tarballUrl = 'https://github.com/metacraft-labs/nim/releases/download/nim-2.2.10-vccexe-8910b50d2d21ca1a3e982fe8b8b9bf0d8832e633/nim-2.2.10-vccexe-8910b50d2d21ca1a3e982fe8b8b9bf0d8832e633-windows-x64.zip'
    lockIdentity = 'tarball:nim@2.2.10:sha256:e6eaf87df71f83629a8877ac496bcd8cdb7755f9e860b982bb0b886e38eac1c3'
    executableDigest = 'blake3:b5e0e2d606410f1a0b64c4d29d6638e844ac0183f040cc09e7c325405b6870f7'
  }
  $drift = @($pinned.Keys | Where-Object { $real[$_] -cne $pinned[$_] }) + @($real.Keys | Where-Object { -not $pinned.ContainsKey($_) })
  if ($drift.Count -eq 0) { $script:passes++; Write-Host 'PASS reviewed identity constants are the reviewed values' }
  else { $script:failures++; Write-Host "FAIL reviewed identity constants differ: $($drift -join ', ')" }

  # Positive control.
  Test-Accepts 'the reviewed prefix and archive under the store root' { param($f) }

  # (a) Wrong executable digest: the profile's blake3, and the bytes on disk.
  Test-Refuses 'a profile whose nim.exe blake3 is not the reviewed one' 'resolvedExecutableDigest: actual=<blake3:' {
    param($f) $f.profile.resolvedExecutableDigest = 'blake3:' + ('cd' * 32)
  }
  Test-Refuses 'a prefix whose nim.exe bytes differ from the archive' 'Selected Nim differs from acquired archive: bin/nim.exe' {
    param($f) [System.IO.File]::AppendAllText((Join-Path $f.prefix 'bin/nim.exe'), 'tampered')
  }
  Test-Refuses 'an archive whose sha256 is not the reviewed one' 'Missing or wrong acquired Nim archive.' {
    param($f)
    $archive = Join-Path $f.storeRoot "tool-store/downloads/$($f.reviewed.archiveSha256).archive"
    [System.IO.File]::AppendAllText($archive, 'tampered')
  }

  # (b) Reparse points on the path from the prefix to the store root.
  Test-Refuses 'a prefix directory that is an alias' 'reparse-point alias' {
    param($f)
    $real = Join-Path $f.base 'elsewhere'
    Move-Item -LiteralPath $f.prefix -Destination $real
    New-DirectoryAlias $f.prefix $real
  }
  Test-Refuses 'an intermediate store directory that is an alias' 'reparse-point alias' {
    param($f)
    $prefixes = Join-Path $f.storeRoot 'tool-store/prefixes'
    $real = Join-Path $f.base 'elsewhere-prefixes'
    Move-Item -LiteralPath $prefixes -Destination $real
    New-DirectoryAlias $prefixes $real
  }
  Test-Refuses 'a store root that is an alias' 'reparse-point alias' {
    param($f)
    $real = Join-Path $f.base 'elsewhere-store'
    Move-Item -LiteralPath $f.storeRoot -Destination $real
    New-DirectoryAlias $f.storeRoot $real
  }
  if (-not $IsWindows) {
    # File symlinks need a privilege on Windows; the member check is the
    # same attribute test as above.
    Test-Refuses 'a closure member that is a symlink' 'Nim member is not a regular acquired file.' {
      param($f)
      $member = Join-Path $f.prefix 'lib/system.nim'
      $real = Join-Path $f.base 'system.nim'
      Move-Item -LiteralPath $member -Destination $real
      New-Item -ItemType SymbolicLink -Path $member -Value $real | Out-Null
    }
  }

  # The anchor itself.
  Test-Refuses 'a prefix in the old per-checkout tool store' 'Foreign or ambiguous Nim prefix.' {
    param($f)
    $old = Join-Path $f.base "checkout/.repro/build/repro/tool-store/prefixes/nim/2.2.10-$fixtureKey"
    New-Item -ItemType Directory -Force -Path (Split-Path $old -Parent) | Out-Null
    Copy-Item -Recurse -LiteralPath $f.prefix -Destination $old
    Set-ProfilePrefix $f $old
  }
  Test-Refuses 'a prefix leaf with a legacy 16-hex key' 'Foreign or ambiguous Nim prefix.' {
    param($f)
    $other = Join-Path (Split-Path $f.prefix -Parent) '2.2.10-0123456789abcdef'
    Move-Item -LiteralPath $f.prefix -Destination $other
    Set-ProfilePrefix $f $other
  }
  Test-Refuses 'a prefix leaf for another version' 'Foreign or ambiguous Nim prefix.' {
    param($f)
    $other = Join-Path (Split-Path $f.prefix -Parent) "2.2.8-$fixtureKey"
    Move-Item -LiteralPath $f.prefix -Destination $other
    Set-ProfilePrefix $f $other
  }
  Test-Refuses 'a prefix leaf with an upper-case key' 'Foreign or ambiguous Nim prefix.' {
    param($f)
    $other = Join-Path (Split-Path $f.prefix -Parent) ("2.2.10-" + $fixtureKey.ToUpperInvariant())
    $staging = Join-Path $f.base 'staging-prefix'
    Move-Item -LiteralPath $f.prefix -Destination $staging
    Move-Item -LiteralPath $staging -Destination $other
    Set-ProfilePrefix $f $other
  }
  Test-Refuses 'a realization boundary other than the selected prefix' 'Foreign or ambiguous Nim prefix.' {
    param($f) $f.profile.realizationBoundary = Split-Path $f.prefix -Parent
  }
  Test-Refuses 'a profile whose lockIdentity is not the reviewed one' 'Foreign or ambiguous Nim prefix.' {
    param($f) $f.profile.lockIdentity = 'tarball:nim@2.2.10:sha256:' + ('0' * 64)
  }
  Test-Refuses 'more than one realized store path' 'Foreign or ambiguous Nim prefix.' {
    param($f) $f.profile.realizedStorePaths = @($f.prefix, (Split-Path $f.prefix -Parent))
  }
  Test-Refuses 'a realized store path other than the selected prefix' 'Foreign or ambiguous Nim prefix.' {
    param($f) $f.profile.realizedStorePaths = @(Split-Path $f.prefix -Parent)
  }
  Test-Refuses 'a resolved executable outside the selected prefix' 'Selected Nim executable does not match its acquired prefix.' {
    param($f) $f.profile.resolvedExecutablePath = Join-Path $f.base 'nim.exe'
  }
  Test-Refuses 'an archive without a required closure member' 'Missing acquired Nim closure member: lib/pure/times.nim' {
    param($f)
  } -Omit 'lib/pure/times.nim'

  # Every acquisition-identity field, one at a time. Each refusal must name
  # the field, so dropping any one comparison fails its case.
  $wrongValues = [ordered]@{
    packageSelector = 'nimble'
    executableName = 'nimsuggest'
    packageId = 'nim@2.2.8'
    installMethod = 'path'
    archiveType = 'tar.gz'
    stripComponents = 0
    tarballSha256 = ('0' * 64)
    tarballUrl = 'https://example.invalid/other-nim.zip'
    tarballSelectedUrl = 'https://example.invalid/mirror/nim.zip'
    declaredExecutablePath = 'bin/nim'
  }
  foreach ($field in $wrongValues.Keys) {
    $value = $wrongValues[$field]
    Test-Refuses "a profile whose $field is not the reviewed one" "${field}: actual=<" ({
      param($f) $f.profile.$field = $value
    }.GetNewClosure())
  }

  # Store-root resolution.
  $fakeLocal = if ($IsWindows) { 'C:\Users\ci\AppData\Local' } else { '/home/ci/.local-app-data' }
  $explicit = if ($IsWindows) { 'D:\repro-store\' } else { '/srv/repro-store/' }
  $cases = @(
    @{ name = 'REPRO_STORE_ROOT wins over LOCALAPPDATA'; explicit = $explicit; local = $fakeLocal; expect = [System.IO.Path]::TrimEndingDirectorySeparator($explicit) },
    @{ name = 'LOCALAPPDATA\repro\store without REPRO_STORE_ROOT'; explicit = ''; local = $fakeLocal; expect = (Join-Path (Join-Path $fakeLocal 'repro') 'store') },
    @{ name = 'neither variable set'; explicit = ''; local = ''; expect = $null },
    @{ name = 'a relative REPRO_STORE_ROOT'; explicit = 'relative/store'; local = $fakeLocal; expect = $null },
    @{ name = 'a relative LOCALAPPDATA'; explicit = ''; local = 'relative'; expect = $null }
  )
  foreach ($case in $cases) {
    try {
      $resolved = Resolve-ReproStoreRoot -ExplicitRoot $case.explicit -LocalAppData $case.local
      if ($null -ne $case.expect -and $resolved -ceq $case.expect) { $script:passes++; Write-Host "PASS store root: $($case.name)" }
      else { $script:failures++; Write-Host "FAIL store root: $($case.name) -- resolved <$resolved>" }
    } catch {
      if ($null -eq $case.expect) { $script:passes++; Write-Host "PASS store root refuses: $($case.name)" }
      else { $script:failures++; Write-Host "FAIL store root: $($case.name) -- refused: $($_.Exception.Message)" }
    }
  }
} finally {
  Remove-Item -Recurse -Force -LiteralPath $tempBase -ErrorAction SilentlyContinue
}

Write-Host "$($script:passes) passed, $($script:failures) failed"
if ($script:failures -ne 0) { exit 1 }
