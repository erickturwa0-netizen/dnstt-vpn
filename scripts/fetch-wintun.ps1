param(
    [Parameter(Mandatory = $true)]
    [ValidateSet("i686-pc-windows-msvc", "x86_64-pc-windows-msvc", "aarch64-pc-windows-msvc")]
    [string]$Target
)

$ErrorActionPreference = "Stop"
$version = "0.14.1"
$expectedSha256 = "07c256185d6ee3652e09fa55c0b673e2624b565e02c4b9091c79ca7d2f24ef51"
$downloadUrl = "https://www.wintun.net/builds/wintun-$version.zip"
$tempRoot = Join-Path $env:RUNNER_TEMP "etuza-wintun"
$archive = Join-Path $tempRoot "wintun-$version.zip"
$extractRoot = Join-Path $tempRoot "extracted"
$destination = Join-Path $PSScriptRoot "..\desktop\windows\src-tauri\wintun.dll"
$licenseDestination = Join-Path $PSScriptRoot "..\desktop\windows\src-tauri\wintun-LICENSE.txt"

New-Item -ItemType Directory -Force -Path $tempRoot, $extractRoot | Out-Null
Invoke-WebRequest -Uri $downloadUrl -OutFile $archive

$actualSha256 = (Get-FileHash -Path $archive -Algorithm SHA256).Hash.ToLowerInvariant()
if ($actualSha256 -ne $expectedSha256) {
    throw "Wintun archive SHA-256 mismatch. Expected $expectedSha256, received $actualSha256."
}

Expand-Archive -Path $archive -DestinationPath $extractRoot -Force

$architectureFolders = switch ($Target) {
    "i686-pc-windows-msvc" { @("x86", "i386") }
    "x86_64-pc-windows-msvc" { @("amd64", "x64", "x86_64") }
    "aarch64-pc-windows-msvc" { @("arm64", "aarch64") }
}

$dllFiles = @(Get-ChildItem -Path $extractRoot -Filter "wintun.dll" -File -Recurse)
$selectedDll = $null
foreach ($folder in $architectureFolders) {
    $selectedDll = $dllFiles | Where-Object {
        $segments = $_.FullName -split '[\\/]'
        $segments -contains $folder
    } | Select-Object -First 1
    if ($null -ne $selectedDll) { break }
}

if ($null -eq $selectedDll) {
    $found = ($dllFiles | ForEach-Object { $_.FullName }) -join [Environment]::NewLine
    throw "Could not find the Wintun DLL for $Target. Found DLLs: $found"
}

New-Item -ItemType Directory -Force -Path (Split-Path -Parent $destination) | Out-Null
Copy-Item -Path $selectedDll.FullName -Destination $destination -Force

$licenseFile = Get-ChildItem -Path $extractRoot -Filter "LICENSE.txt" -File -Recurse | Select-Object -First 1
if ($null -eq $licenseFile) {
    throw "Wintun license file was not found in the official archive."
}
Copy-Item -Path $licenseFile.FullName -Destination $licenseDestination -Force

if (!(Test-Path -Path $destination -PathType Leaf)) {
    throw "Wintun DLL copy failed for $Target."
}
Write-Host "Prepared signed Wintun $version for $Target at $destination"
Write-Host "DLL SHA-256: $((Get-FileHash -Path $destination -Algorithm SHA256).Hash.ToLowerInvariant())"