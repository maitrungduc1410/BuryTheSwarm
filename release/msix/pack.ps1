param(
    [Parameter(Mandatory)] [string] $Version,
    [Parameter(Mandatory)] [string] $WindowsZip,
    [Parameter(Mandatory)] [string] $OutputPath
)

$ErrorActionPreference = 'Stop'

if ($Version -notmatch '\A[1-9][0-9]{0,4}\.(0|[1-9][0-9]{0,4})\.(0|[1-9][0-9]{0,4})\z' -or
    ($Version.Split('.') | Where-Object { [int] $_ -gt 65535 })) {
    throw 'MSIX requires a stable major.minor.patch version with major 1 to 65535 and minor and patch 0 to 65535.'
}
$packageVersion = "$Version.0"

foreach ($name in 'MSSTORE_IDENTITY_NAME', 'MSSTORE_PUBLISHER', 'MSSTORE_PUBLISHER_DISPLAY_NAME') {
    if ([string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($name))) {
        throw "Set the public repository variable $name in GitHub Actions."
    }
}

$sdkBin = Join-Path ${env:ProgramFiles(x86)} 'Windows Kits/10/bin'
$sdk = Get-ChildItem -LiteralPath $sdkBin -Directory |
    Where-Object {
        $_.Name -match '^10\.\d+\.\d+\.\d+$' -and
        (Test-Path (Join-Path $_.FullName 'x64/MakeAppx.exe')) -and
        (Test-Path (Join-Path $_.FullName 'x64/MakePri.exe'))
    } | Sort-Object { [version] $_.Name } -Descending | Select-Object -First 1
if (!$sdk) { throw 'The x64 MakeAppx.exe and MakePri.exe tools are required from the Windows SDK.' }
$makeAppx = Join-Path $sdk.FullName 'x64/MakeAppx.exe'
$makePri = Join-Path $sdk.FullName 'x64/MakePri.exe'

if (!(Test-Path -LiteralPath $WindowsZip -PathType Leaf)) {
    throw 'The build draft is missing BuryTheSwarm-windows.zip. Add a production Windows build first.'
}
$work = Join-Path $env:RUNNER_TEMP "msix-$([guid]::NewGuid())"
Expand-Archive -LiteralPath $WindowsZip -DestinationPath $work
$root = Join-Path $work 'BuryTheSwarm'
foreach ($file in 'BuryTheSwarm.exe', 'UnityCrashHandler64.exe', 'MonoBleedingEdge', 'BuryTheSwarm_Data') {
    if (!(Test-Path -LiteralPath (Join-Path $root $file))) {
        throw "The Windows build archive is missing BuryTheSwarm/$file."
    }
}
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'Logos') -Destination $root -Recurse

# Assign the XML fields through the DOM so publisher names and DNs are escaped.
[xml] $manifest = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'AppxManifest.xml') -Raw
$manifest.Package.Identity.SetAttribute('Name', $env:MSSTORE_IDENTITY_NAME)
$manifest.Package.Identity.SetAttribute('Publisher', $env:MSSTORE_PUBLISHER)
$manifest.Package.Identity.SetAttribute('Version', $packageVersion)
$manifest.Package.Properties.PublisherDisplayName = $env:MSSTORE_PUBLISHER_DISPLAY_NAME
$manifestPath = Join-Path $root 'AppxManifest.xml'
$manifest.Save($manifestPath)

# Index the scale-qualified logos together in a single package.
$priConfigPath = Join-Path $work 'priconfig.xml'
& $makePri createconfig /cf $priConfigPath /dq en-US
if ($LASTEXITCODE -ne 0) { throw "MakePri createconfig failed (exit $LASTEXITCODE)." }
[xml] $priConfig = Get-Content -LiteralPath $priConfigPath -Raw
[void] $priConfig.DocumentElement.RemoveChild($priConfig.SelectSingleNode('/resources/packaging'))
$priConfig.SelectSingleNode('/resources/index').SetAttribute('startIndexAt', 'Logos')
$priConfig.Save($priConfigPath)
& $makePri new /pr $root /cf $priConfigPath /mn $manifestPath /of (Join-Path $root 'resources.pri')
if ($LASTEXITCODE -ne 0) { throw "MakePri new failed (exit $LASTEXITCODE)." }

# Pack with the SDK's default validation. The Store signs the package.
& $makeAppx pack /d $root /p $OutputPath /o
if ($LASTEXITCODE -ne 0) { throw "MakeAppx pack failed (exit $LASTEXITCODE)." }
$size = (Get-Item -LiteralPath $OutputPath).Length
if ($size -ge 2GB) { throw "The MSIX is $size bytes. GitHub release assets must be smaller than 2 GiB." }

Write-Output "MSIX identity $env:MSSTORE_IDENTITY_NAME, version $packageVersion, $size bytes"
if ($env:GITHUB_OUTPUT) {
    "version=$packageVersion" >> $env:GITHUB_OUTPUT
}
