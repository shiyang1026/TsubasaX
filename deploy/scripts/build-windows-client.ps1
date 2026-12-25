param(
    [string]$Version = "0.1.0",
    [string]$OutDir = "dist",
    [switch]$WithoutTsubasa,
    [switch]$SkipCoreBuild,
    [switch]$RequireInstaller
)

$ErrorActionPreference = "Stop"
if (Get-Variable -Name PSNativeCommandUseErrorActionPreference -ErrorAction SilentlyContinue) {
    $PSNativeCommandUseErrorActionPreference = $true
}

function Test-AsciiAlnum {
    param([char]$Ch)
    return ($Ch -ge '0' -and $Ch -le '9') -or ($Ch -ge 'A' -and $Ch -le 'Z') -or ($Ch -ge 'a' -and $Ch -le 'z')
}

function Test-SafeVersionToken {
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value) -or $Value.Contains("..")) {
        return $false
    }
    if (-not (Test-AsciiAlnum $Value[0])) {
        return $false
    }
    foreach ($ch in $Value.ToCharArray()) {
        if (-not ((Test-AsciiAlnum $ch) -or $ch -eq '.' -or $ch -eq '_' -or $ch -eq '-')) {
            return $false
        }
    }
    return $true
}

if (-not (Test-SafeVersionToken $Version)) {
    throw "Invalid -Version value '$Version'. Allowed characters: ASCII letters, digits, '.', '_', '-' (starting with alphanumeric, no '..')."
}

function Invoke-Checked {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [Parameter(Mandatory = $true)][string[]]$Arguments
    )
    & $FilePath @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "Command failed with exit code ${LASTEXITCODE}: $FilePath $($Arguments -join ' ')"
    }
}

function Resolve-NumericVersion {
    param([string]$SemVer)
    $clean = $SemVer.Trim()
    if ($clean.StartsWith("v", [System.StringComparison]::OrdinalIgnoreCase)) {
        $clean = $clean.Substring(1)
    }
    $core = $clean.Split('-', 2)[0].Split('+', 2)[0]
    $parsed = $null
    if ([Version]::TryParse($core, [ref]$parsed) -and $parsed.Major -ge 0 -and $parsed.Minor -ge 0) {
        $build = if ($parsed.Build -ge 0) { $parsed.Build } else { 0 }
        if ($parsed.Major -gt 65535 -or $parsed.Minor -gt 65535 -or $build -gt 65535) {
            throw "Numeric version components in '$SemVer' exceed Win32 uint16 limit (65535)."
        }
        return "$($parsed.Major).$($parsed.Minor).$build.0"
    }
    return "0.1.0.0"
}

function Find-Iscc {
    $cmd = Get-Command "ISCC.exe" -ErrorAction SilentlyContinue
    if ($cmd) {
        return $cmd.Source
    }
    $candidates = @(
        "C:\Program Files (x86)\Inno Setup 6\ISCC.exe",
        "C:\Program Files\Inno Setup 6\ISCC.exe"
    )
    if ($env:LOCALAPPDATA) {
        $candidates += (Join-Path $env:LOCALAPPDATA "Programs\Inno Setup 6\ISCC.exe")
    }
    foreach ($candidate in $candidates) {
        if (Test-Path $candidate) {
            return $candidate
        }
    }
    return $null
}

function Find-SignTool {
    $cmd = Get-Command "signtool.exe" -ErrorAction SilentlyContinue
    if ($cmd) {
        return $cmd.Source
    }
    $kitsRoot = "C:\Program Files (x86)\Windows Kits\10\bin"
    if (Test-Path $kitsRoot) {
        $found = Get-ChildItem -Path $kitsRoot -Filter "signtool.exe" -Recurse -ErrorAction SilentlyContinue |
            Where-Object { $_.Directory.Name -eq "x64" } |
            Sort-Object FullName -Descending |
            Select-Object -First 1
        if ($found) {
            return $found.FullName
        }
    }
    return $null
}

function Invoke-OptionalCodeSign {
    param([Parameter(Mandatory = $true)][string[]]$Targets)
    if ([string]::IsNullOrWhiteSpace($env:WIN_SIGN_CERT_PFX)) {
        return
    }
    $signTool = Find-SignTool
    if (-not $signTool) {
        throw "WIN_SIGN_CERT_PFX is set, but signtool.exe was not found on this host."
    }
    $timestampUrl = if ($env:WIN_SIGN_TIMESTAMP_URL) {
        $env:WIN_SIGN_TIMESTAMP_URL
    } else {
        "http://timestamp.digicert.com"
    }

    $tempRoot = if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { [System.IO.Path]::GetTempPath() }
    $tempPfx = Join-Path $tempRoot ("tsubasax-sign-" + [Guid]::NewGuid().ToString("N") + ".pfx")
    $importedThumbprint = $null

    try {
        $pfxBytes = [Convert]::FromBase64String($env:WIN_SIGN_CERT_PFX)
        [System.IO.File]::WriteAllBytes($tempPfx, $pfxBytes)
        try {
            $acl = New-Object System.Security.AccessControl.FileSecurity
            $acl.SetAccessRuleProtection($true, $false)
            $currentUser = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
            $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
                $currentUser,
                [System.Security.AccessControl.FileSystemRights]::FullControl,
                [System.Security.AccessControl.AccessControlType]::Allow
            )
            $acl.SetAccessRule($rule)
            Set-Acl -Path $tempPfx -AclObject $acl
        } catch {
            Write-Warning "Failed to tighten ACL on temporary PFX file; proceeding with immediate store import and cleanup."
        }

        $importParams = @{
            FilePath = $tempPfx
            CertStoreLocation = "Cert:\CurrentUser\My"
        }
        if (-not [string]::IsNullOrWhiteSpace($env:WIN_SIGN_CERT_PASSWORD)) {
            $importParams.Password = ConvertTo-SecureString -String $env:WIN_SIGN_CERT_PASSWORD -AsPlainText -Force
        }
        $cert = Import-PfxCertificate @importParams
        Remove-Item -Force $tempPfx -ErrorAction SilentlyContinue
        $importedThumbprint = $cert.Thumbprint

        foreach ($file in $Targets) {
            if (-not (Test-Path $file)) {
                continue
            }
            & $signTool sign /fd SHA256 /tr $timestampUrl /td SHA256 /sha1 $importedThumbprint $file
            if ($LASTEXITCODE -ne 0) {
                throw "signtool.exe failed with exit code $LASTEXITCODE while signing $(Split-Path -Leaf $file)"
            }
        }
    } finally {
        if (Test-Path $tempPfx) {
            Remove-Item -Force $tempPfx -ErrorAction SilentlyContinue
        }
        if ($importedThumbprint) {
            Remove-Item -Path "Cert:\CurrentUser\My\$importedThumbprint" -Force -ErrorAction SilentlyContinue
        }
    }
}

$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
$RawOutPath = if ([System.IO.Path]::IsPathRooted($OutDir)) { $OutDir } else { Join-Path $RepoRoot $OutDir }
$OutPath = [System.IO.Path]::GetFullPath($RawOutPath).TrimEnd('\', '/')
$StagingDir = Join-Path $OutPath "windows-staging"
$PortableDir = Join-Path $OutPath "windows-portable"
$NumericVersion = Resolve-NumericVersion $Version

New-Item -ItemType Directory -Force -Path $OutPath, $StagingDir, $PortableDir | Out-Null

$WithTsubasa = -not $WithoutTsubasa
$ArtifactPrefix = if ($WithTsubasa) {
    "tsubasax-tsubasa-noncommercial-$Version-windows-amd64"
} else {
    "tsubasax-$Version-windows-amd64"
}

if (-not $SkipCoreBuild) {
    Write-Host "[1/4] Building tsubasax-core (windows/amd64, tsubasa=$WithTsubasa)..."
    Push-Location (Join-Path $RepoRoot "core")
    try {
        $tsFlag = if ($WithTsubasa) { "-tsubasa=true" } else { "-tsubasa=false" }
        Invoke-Checked "go" @("run", "./cmd/build-libtsubasax", "-target", "desktop", "-platform", "windows/amd64", "-version", $Version, $tsFlag)
    } finally {
        Pop-Location
    }
}

Write-Host "[2/4] Building tsubasax-helper and tsubasax-windows-ui (release, version=$Version)..."
$prevAppVersion = $env:TSUBASAX_APP_VERSION
$env:TSUBASAX_APP_VERSION = $Version
Push-Location (Join-Path $RepoRoot "desktop")
try {
    Invoke-Checked "cargo" @("build", "--release", "-p", "tsubasax-helper", "-p", "tsubasax-windows-ui")
} finally {
    Pop-Location
    if ($null -eq $prevAppVersion) {
        Remove-Item Env:TSUBASAX_APP_VERSION -ErrorAction SilentlyContinue
    } else {
        $env:TSUBASAX_APP_VERSION = $prevAppVersion
    }
}

$CoreExe = Join-Path $RepoRoot "core\dist\tsubasax-core-windows-amd64.exe"
$HelperExe = Join-Path $RepoRoot "desktop\target\release\tsubasax-helper.exe"
$UiExe = Join-Path $RepoRoot "desktop\target\release\tsubasax-windows-ui.exe"

foreach ($bin in @($CoreExe, $HelperExe, $UiExe)) {
    if (-not (Test-Path $bin)) {
        throw "Expected binary not found: $bin"
    }
}

$coreVersionMeta = @(& go version -m $CoreExe)
if ($LASTEXITCODE -ne 0) {
    throw "Failed to inspect Go module metadata of $CoreExe (exit code $LASTEXITCODE)."
}
$depLines = [System.Collections.Generic.List[string]]::new()
$hasTsubasaDep = $false
foreach ($metaLine in $coreVersionMeta) {
    $cols = $metaLine.Trim().Split([char[]]@(' ', "`t"), [System.StringSplitOptions]::RemoveEmptyEntries)
    if ($cols.Length -ge 2 -and $cols[0] -eq "dep") {
        $depLines.Add($metaLine)
        if ($cols[1] -eq "github.com/AFK-in-RL/tsubasa") {
            $hasTsubasaDep = $true
        }
    }
}
if ($WithTsubasa -and -not $hasTsubasaDep) {
    throw "Noncommercial tsubasa bundle expected github.com/AFK-in-RL/tsubasa in $CoreExe, but it was not found."
}
if (-not $WithTsubasa -and $hasTsubasaDep) {
    throw "Commercial-clean build (-WithoutTsubasa) detected github.com/AFK-in-RL/tsubasa inside $CoreExe; aborting to preserve PolyForm-Noncommercial isolation."
}

Write-Host "[3/4] Staging Installer and Portable ZIP..."
Remove-Item -Force -Recurse (Join-Path $StagingDir "*") -ErrorAction SilentlyContinue
Copy-Item -Force $CoreExe (Join-Path $StagingDir "tsubasax-core.exe")
Copy-Item -Force $HelperExe (Join-Path $StagingDir "tsubasax-helper.exe")
Copy-Item -Force $UiExe (Join-Path $StagingDir "tsubasax-windows-ui.exe")
$BrandIco = Join-Path $RepoRoot "assets\brand\tsubasax.ico"
if (Test-Path $BrandIco) {
    Copy-Item -Force $BrandIco (Join-Path $StagingDir "tsubasax.ico")
}

Invoke-OptionalCodeSign @(
    (Join-Path $StagingDir "tsubasax-core.exe"),
    (Join-Path $StagingDir "tsubasax-helper.exe"),
    (Join-Path $StagingDir "tsubasax-windows-ui.exe")
)

if ($WithTsubasa) {
    Push-Location (Join-Path $RepoRoot "core")
    try {
        $rawTsDir = (& go list -m -f "{{.Dir}}" github.com/AFK-in-RL/tsubasa)
        if ($LASTEXITCODE -ne 0 -or $null -eq $rawTsDir) {
            throw "Failed to locate upstream github.com/AFK-in-RL/tsubasa module directory for PolyForm license bundling."
        }
        $tsDir = ($rawTsDir | Out-String).Trim()
        if ([string]::IsNullOrWhiteSpace($tsDir)) {
            throw "Upstream github.com/AFK-in-RL/tsubasa module directory was empty."
        }
        $tsLicense = Join-Path $tsDir "LICENSE"
        $tsNotice = Join-Path $tsDir "NOTICE"
        if (-not (Test-Path $tsLicense) -or -not (Test-Path $tsNotice)) {
            throw "Upstream tsubasa module is missing LICENSE or NOTICE at $tsDir"
        }
        Copy-Item -Force $tsLicense (Join-Path $StagingDir "LICENSE-TSUBASA.txt")
        Copy-Item -Force $tsNotice (Join-Path $StagingDir "NOTICE.txt")

        $thirdParty = @(
            "Third-party notices for TsubasaX Windows Client v$Version (noncommercial tsubasa bundle)",
            "",
            "This bundle includes github.com/AFK-in-RL/tsubasa under PolyForm-Noncommercial-1.0.0.",
            "See LICENSE-TSUBASA.txt and NOTICE.txt in this directory.",
            "",
            "==== Go module dependencies in tsubasax-core.exe ===="
        ) + $depLines.ToArray()
        Set-Content -Path (Join-Path $StagingDir "THIRD-PARTY-LICENSES.txt") -Value $thirdParty -Encoding UTF8
    } finally {
        Pop-Location
    }
} else {
    $NoticeContent = @"
TsubasaX Windows Client v$Version (Commercial-clean build without tsubasa)

This build excludes github.com/AFK-in-RL/tsubasa.
"@
    Set-Content -Path (Join-Path $StagingDir "NOTICE.txt") -Value $NoticeContent -Encoding UTF8
}

Remove-Item -Force -Recurse (Join-Path $PortableDir "*") -ErrorAction SilentlyContinue
Get-ChildItem -LiteralPath $StagingDir -Force | ForEach-Object {
    Copy-Item -Force -LiteralPath $_.FullName -Destination $PortableDir
}
New-Item -ItemType File -Force -Path (Join-Path $PortableDir ".portable") | Out-Null

$PortableZip = Join-Path $OutPath "$ArtifactPrefix-portable.zip"
if (Test-Path $PortableZip) {
    Remove-Item -Force $PortableZip
}
Add-Type -AssemblyName System.IO.Compression.FileSystem
[System.IO.Compression.ZipFile]::CreateFromDirectory(
    $PortableDir,
    $PortableZip,
    [System.IO.Compression.CompressionLevel]::Optimal,
    $false
)

$Artifacts = @($PortableZip)

$IsccPath = Find-Iscc
if ($IsccPath) {
    Write-Host "[4/4] Compiling Inno Setup self-extracting installer ($IsccPath)..."
    $IssFile = Join-Path $RepoRoot "deploy\windows\tsubasax.iss"
    $SetupBaseName = "$ArtifactPrefix-setup"
    $WithTsubasaFlag = if ($WithTsubasa) { "1" } else { "0" }
    Invoke-Checked $IsccPath @(
        "/DMyAppVersion=$Version",
        "/DMyNumericVersion=$NumericVersion",
        "/DMyWithTsubasa=$WithTsubasaFlag",
        "/DMyOutputName=$SetupBaseName",
        "/DMyStagingDir=$StagingDir",
        "/O$OutPath",
        $IssFile
    )
    $InstallerExe = Join-Path $OutPath "$SetupBaseName.exe"
    if (-not (Test-Path $InstallerExe)) {
        throw "ISCC completed without producing expected installer: $InstallerExe"
    }
    Invoke-OptionalCodeSign @($InstallerExe)
    $Artifacts += $InstallerExe
} elseif ($RequireInstaller) {
    throw "Inno Setup (ISCC.exe) not found and -RequireInstaller was specified."
} else {
    Write-Host "[4/4] Inno Setup (ISCC.exe) not found; skipped installer .exe generation."
}

$SumsPath = Join-Path $OutPath "SHA256SUMS"
$SumLines = foreach ($item in $Artifacts) {
    $hash = (Get-FileHash -Path $item -Algorithm SHA256).Hash.ToLowerInvariant()
    "$hash  $(Split-Path -Leaf $item)"
}
Set-Content -Path $SumsPath -Value $SumLines -Encoding ASCII
Write-Host "Build completed. Artifacts:"
foreach ($item in $Artifacts) {
    Write-Host "  - $(Split-Path -Leaf $item) ($([math]::Round((Get-Item $item).Length / 1MB, 2)) MiB)"
}
Write-Host "Checksums written to $SumsPath"
