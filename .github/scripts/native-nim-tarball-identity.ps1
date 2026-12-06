# Identity and location check for the reviewed Nim 2.2.10 tarball that the
# windows-x64 CI leg realizes through repro (`--tool-provisioning-for=nim=tarball`).
#
# Dot-sourced by bind-selected-native-nim.ps1, which calls
# Assert-ReviewedNimTarball for a profile whose installMethod is not `path`,
# and by tests/test_bind_selected_native_nim.ps1, which drives the same
# function against fixtures. It only defines functions; it has no side
# effects when sourced.
#
# WHERE THE PREFIX LIVES. Up to 2026-12-06 this check required the realized
# prefix under the checkout, `$GITHUB_WORKSPACE/.repro/build/repro/tool-store`,
# and the archive beside it. The fleet-pinned engine (reprobuild 3e219067)
# realizes every tarball tool into the shared `<store root>/tool-store`
# instead: `buildToolStoreRoot` in reprobuild
# libs/repro_cli_support/src/repro_cli_support.nim, because a realized prefix
# is keyed on the archive digest, not on the project. The store root is
# `REPRO_STORE_ROOT`, else on Windows `%LOCALAPPDATA%\repro\store`
# (`defaultUserStoreRoot` in libs/repro_local_store/src/repro_local_store/store.nim).
# The operator accepted that anchor (ruling of 2026-12-06 on isonim-pm
# issues/2026-11-18-nim-libvterm-windows-x64-native-nim-binding-rejects-the-nim-the-fleet-pinned-engine-selects.md,
# commit 58a6930f): the prefix must be
# `<root>\tool-store\prefixes\nim\2.2.10-<key>` and the archive
# `<root>\tool-store\downloads\<sha256>.archive`. Only the anchor moved. The
# URL, sha256, lockIdentity and blake3, the archive's own sha256, the per-file
# comparison, the reparse-point checks and realizationBoundary ==
# selectedStorePath are unchanged; the PE and version checks stay in
# bind-selected-native-nim.ps1.

Set-StrictMode -Version Latest

function Get-ReviewedNimTarballIdentity {
  # REVIEWED IDENTITY: the vccexe Nim 2.2.10 windows-x64 archive. Changing any
  # value here is a re-review, not a refactor.
  $archiveSha = 'e6eaf87df71f83629a8877ac496bcd8cdb7755f9e860b982bb0b886e38eac1c3'
  return @{
    version = '2.2.10'
    packageId = 'nim@2.2.10'
    archiveSha256 = $archiveSha
    tarballUrl = 'https://github.com/metacraft-labs/nim/releases/download/nim-2.2.10-vccexe-8910b50d2d21ca1a3e982fe8b8b9bf0d8832e633/nim-2.2.10-vccexe-8910b50d2d21ca1a3e982fe8b8b9bf0d8832e633-windows-x64.zip'
    lockIdentity = "tarball:nim@2.2.10:sha256:$archiveSha"
    executableDigest = 'blake3:b5e0e2d606410f1a0b64c4d29d6638e844ac0183f040cc09e7c325405b6870f7'
  }
}

function Resolve-ReproStoreRoot {
  # The store root the engine realizes tarball tools under, with the
  # engine's precedence: REPRO_STORE_ROOT, else %LOCALAPPDATA%\repro\store.
  # The engine's further USERPROFILE fallback is not accepted (the ruling
  # names only these two), and neither is a relative root: the engine would
  # resolve one against its own working directory, which this step cannot
  # know. Either case refuses.
  param(
    [AllowEmptyString()][AllowNull()][string]$ExplicitRoot = $env:REPRO_STORE_ROOT,
    [AllowEmptyString()][AllowNull()][string]$LocalAppData = $env:LOCALAPPDATA
  )
  if (-not [string]::IsNullOrEmpty($ExplicitRoot)) {
    if (-not [System.IO.Path]::IsPathFullyQualified($ExplicitRoot)) { throw "REPRO_STORE_ROOT is not an absolute path: '$ExplicitRoot'." }
    $candidate = $ExplicitRoot
  } elseif (-not [string]::IsNullOrEmpty($LocalAppData)) {
    if (-not [System.IO.Path]::IsPathFullyQualified($LocalAppData)) { throw "LOCALAPPDATA is not an absolute path: '$LocalAppData'." }
    $candidate = Join-Path (Join-Path $LocalAppData 'repro') 'store'
  } else {
    throw 'Cannot resolve the reprobuild store root: neither REPRO_STORE_ROOT nor LOCALAPPDATA is set.'
  }
  return [System.IO.Path]::TrimEndingDirectorySeparator([System.IO.Path]::GetFullPath($candidate))
}

function Assert-ReviewedNimTarball {
  # Refuses (throws) unless $SelectedProfile is the reviewed tarball Nim,
  # realized under $StoreRoot and byte-identical to the reviewed archive in
  # that store. Returns the prefix, the nim.exe path and the matched files.
  # $Reviewed is Get-ReviewedNimTarballIdentity's table; the test passes a
  # fixture's, because no fixture can reproduce the reviewed archive bytes.
  param(
    [Parameter(Mandatory)]$SelectedProfile,
    [Parameter(Mandatory)][string]$StoreRoot,
    [Parameter(Mandatory)][hashtable]$Reviewed,
    [string]$InspectionPath = '',
    [int]$EntryCount = 0,
    [int]$IdentityCount = 0
  )
  $ErrorActionPreference = 'Stop'
  $archiveSha = $Reviewed.archiveSha256
  # Ordered [name, actual, expected] comparisons: a refusal names every field
  # that differs (values are hashes, URLs and ids only) and which keyed
  # inspection entry supplied the profile.
  $acquisitionChecks = @(
    ,@('packageSelector', $SelectedProfile.packageSelector, 'nim')
    ,@('executableName', $SelectedProfile.executableName, 'nim')
    ,@('packageId', $SelectedProfile.packageId, $Reviewed.packageId)
    ,@('installMethod', $SelectedProfile.installMethod, 'tarball')
    ,@('archiveType', $SelectedProfile.archiveType, 'zip')
    ,@('stripComponents', $SelectedProfile.stripComponents, 1)
    ,@('tarballSha256', $SelectedProfile.tarballSha256, $archiveSha)
    ,@('tarballUrl', $SelectedProfile.tarballUrl, $Reviewed.tarballUrl)
    ,@('tarballSelectedUrl', $SelectedProfile.tarballSelectedUrl, $SelectedProfile.tarballUrl)
    ,@('declaredExecutablePath', $SelectedProfile.declaredExecutablePath, 'bin/nim.exe')
    ,@('resolvedExecutableDigest', $SelectedProfile.resolvedExecutableDigest, $Reviewed.executableDigest)
  )
  $acquisitionMismatches = @($acquisitionChecks | Where-Object { $_[1] -ne $_[2] } | ForEach-Object { "$($_[0]): actual=<$($_[1])> expected=<$($_[2])>" })
  if ($acquisitionMismatches.Count -ne 0) {
    throw ('Selected Nim acquisition identity differs from the reviewed current profile.' + [Environment]::NewLine + ($acquisitionMismatches -join [Environment]::NewLine) + [Environment]::NewLine + "chosen inspection entry: $InspectionPath" + [Environment]::NewLine + "keyed entries seen: $($EntryCount); distinct Nim identities: $($IdentityCount)")
  }
  if (-not [System.IO.Path]::IsPathFullyQualified($StoreRoot)) { throw 'Reprobuild store root is not an absolute path.' }
  $root = [System.IO.Path]::TrimEndingDirectorySeparator([System.IO.Path]::GetFullPath($StoreRoot))
  $prefix = [System.IO.Path]::GetFullPath($SelectedProfile.selectedStorePath)
  $prefixParent = [System.IO.Path]::GetFullPath((Join-Path $root 'tool-store/prefixes/nim'))
  # The leaf is `<version>-<key>`: the engine's realizationDirName
  # (reprobuild libs/repro_local_store/src/repro_local_store/prefix_paths.nim)
  # names every new prefix with the first 40 lowercase hex characters of its
  # realization hash. The 16-hex name older builds used is read-compatibility
  # only and is not accepted here.
  $leafPattern = '^' + [regex]::Escape($Reviewed.version) + '-[0-9a-f]{40}$'
  if ([System.IO.Path]::GetDirectoryName($prefix) -ne $prefixParent -or [System.IO.Path]::GetFileName($prefix) -cnotmatch $leafPattern -or $SelectedProfile.lockIdentity -ne $Reviewed.lockIdentity -or $SelectedProfile.realizationBoundary -ne $SelectedProfile.selectedStorePath -or @($SelectedProfile.realizedStorePaths).Count -ne 1 -or $SelectedProfile.realizedStorePaths[0] -ne $SelectedProfile.selectedStorePath) { throw 'Foreign or ambiguous Nim prefix.' }
  # Every directory from the prefix up to and including the store root must
  # be a real directory, not a symlink or junction. -Force: the store root
  # sits under AppData, and Get-Item refuses Hidden items without it.
  $cursor = $prefix
  while ($cursor.Length -gt $root.Length) {
    if ((Get-Item -Force -LiteralPath $cursor).Attributes -band [System.IO.FileAttributes]::ReparsePoint) { throw 'Selected Nim prefix traverses a reparse-point alias.' }
    $cursor = [System.IO.Path]::GetDirectoryName($cursor)
  }
  if ($cursor -ne $root) { throw 'Selected Nim prefix is not within the reprobuild store root.' }
  if ((Get-Item -Force -LiteralPath $root).Attributes -band [System.IO.FileAttributes]::ReparsePoint) { throw 'Selected Nim prefix traverses a reparse-point alias.' }
  $nim = Join-Path $prefix 'bin/nim.exe'
  if ([System.IO.Path]::GetFullPath($SelectedProfile.resolvedExecutablePath) -ne [System.IO.Path]::GetFullPath($nim)) { throw 'Selected Nim executable does not match its acquired prefix.' }
  $archive = Join-Path $root "tool-store/downloads/$archiveSha.archive"
  if ((Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToLowerInvariant() -ne $archiveSha) { throw 'Missing or wrong acquired Nim archive.' }
  Add-Type -AssemblyName System.IO.Compression.FileSystem
  $zip = [System.IO.Compression.ZipFile]::OpenRead($archive)
  $files = [ordered]@{}
  try {
    $nimEntries = @($zip.Entries | Where-Object { $_.FullName -match '^[^/]+/bin/nim.exe$' })
    if ($nimEntries.Count -ne 1) { throw 'Missing or ambiguous archive Nim executable.' }
    $archiveRoot = $nimEntries[0].FullName.Substring(0, $nimEntries[0].FullName.Length - 'bin/nim.exe'.Length)
    $entries = @($zip.Entries | Where-Object { $_.FullName -eq $nimEntries[0].FullName -or $_.FullName.StartsWith($archiveRoot + 'config/') -or $_.FullName.StartsWith($archiveRoot + 'lib/') })
    foreach ($entry in $entries) {
      if ($entry.FullName.EndsWith('/')) { continue }
      $relative = $entry.FullName.Substring($archiveRoot.Length)
      if ($relative -match '(^|/)\.\.(/|$)' -or $files.Contains($relative)) { throw 'Unsafe or duplicate Nim archive member.' }
      $path = [System.IO.Path]::GetFullPath((Join-Path $prefix $relative))
      if (-not $path.StartsWith($prefix + [System.IO.Path]::DirectorySeparatorChar, [System.StringComparison]::OrdinalIgnoreCase)) { throw 'Nim archive member escapes prefix.' }
      $item = Get-Item -LiteralPath $path
      if ($item.PSIsContainer -or ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) { throw 'Nim member is not a regular acquired file.' }
      $stream = $entry.Open()
      $algorithm = [System.Security.Cryptography.SHA256]::Create()
      try { $archiveFileSha = ([BitConverter]::ToString($algorithm.ComputeHash($stream))).Replace('-', '') }
      finally { $stream.Dispose(); $algorithm.Dispose() }
      $fileSha = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash
      if ($fileSha -ne $archiveFileSha) { throw "Selected Nim differs from acquired archive: $relative" }
      $files[$relative] = $fileSha
    }
  } finally { $zip.Dispose() }
  foreach ($required in @('bin/nim.exe', 'config/nim.cfg', 'lib/system.nim', 'lib/pure/times.nim', 'lib/std/monotimes.nim', 'lib/pure/asyncdispatch.nim')) {
    if (-not $files.Contains($required)) { throw "Missing acquired Nim closure member: $required" }
  }
  return [pscustomobject]@{ prefix = $prefix; nim = $nim; files = $files }
}
