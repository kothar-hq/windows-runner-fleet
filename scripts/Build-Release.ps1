<#
.SYNOPSIS
Builds RunnerFleet-<version>.zip and SHA256SUMS from the files the manifest's FileList names.
.DESCRIPTION
Copies exactly the manifest's FileList into a RunnerFleet folder, checks that the copy is a valid module that
imports and exports the manifest's functions, zips the folder, and writes SHA256SUMS in sha256sum's format. The
zip holds one top-level folder, RunnerFleet, so `Expand-Archive` then `Import-Module <dir>\RunnerFleet` works.
.PARAMETER OutputDirectory
Where the zip and SHA256SUMS go. It is emptied first.
.EXAMPLE
./scripts/Build-Release.ps1 -OutputDirectory ./dist
#>
[CmdletBinding()]
param(
    [string]$OutputDirectory = (Join-Path (Split-Path -Parent $PSScriptRoot) 'dist')
)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$manifest = Import-PowerShellDataFile (Join-Path $root 'RunnerFleet.psd1')
$version = $manifest.ModuleVersion

if (Test-Path $OutputDirectory) { Remove-Item -Recurse -Force -LiteralPath $OutputDirectory }
$stage = Join-Path $OutputDirectory 'stage'
$module = Join-Path $stage 'RunnerFleet'
foreach ($file in $manifest.FileList) {
    $source = Join-Path $root $file
    if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { throw "FileList names $file, which doesn't exist" }
    $target = Join-Path $module $file
    New-Item -ItemType Directory -Force (Split-Path -Parent $target) | Out-Null
    Copy-Item -LiteralPath $source -Destination $target
}

# The staged copy must stand on its own: a valid manifest, and the same exports once imported.
$tested = Test-ModuleManifest (Join-Path $module 'RunnerFleet.psd1')
if ("$($tested.Version)" -ne $version) { throw "the staged manifest says $($tested.Version), not $version" }
$imported = Import-Module (Join-Path $module 'RunnerFleet.psd1') -Force -PassThru
try {
    $missing = @($manifest.FunctionsToExport | Where-Object { -not $imported.ExportedFunctions.ContainsKey($_) })
    if ($missing) { throw "the staged module doesn't export $($missing -join ', ')" }
}
finally {
    Remove-Module $imported -Force
}

$zipName = "RunnerFleet-$version.zip"
$zip = Join-Path $OutputDirectory $zipName
Add-Type -AssemblyName System.IO.Compression.FileSystem
[IO.Compression.ZipFile]::CreateFromDirectory($stage, $zip, [IO.Compression.CompressionLevel]::Optimal, $false)
Remove-Item -Recurse -Force -LiteralPath $stage

$hash = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLowerInvariant()
# LF, so sha256sum --check reads it on any platform
[IO.File]::WriteAllText((Join-Path $OutputDirectory 'SHA256SUMS'), "$hash  $zipName`n")
[pscustomobject]@{ Version = $version; Zip = $zip; Sha256 = $hash }
