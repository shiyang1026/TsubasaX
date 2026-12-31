param(
    [Parameter(Mandatory = $true)][string]$Version,
    [Parameter(Mandatory = $true)][string]$TagName,
    [Parameter(Mandatory = $true)][string]$DistDir,
    [Parameter(Mandatory = $true)][string]$ArtifactPrefix,
    [Parameter(Mandatory = $true)][string]$OutDir,
    [string]$TemplateDir = "",
    [string]$Repository = "shiyang1026/TsubasaX",
    [string]$ReleaseDate = "",
    [switch]$WithoutTsubasa,
    [switch]$SkipWingetValidate
)

$ErrorActionPreference = "Stop"
if (Get-Variable -Name PSNativeCommandUseErrorActionPreference -ErrorAction SilentlyContinue) {
    $PSNativeCommandUseErrorActionPreference = $true
}

$ExpectedPackageId = "shiyang1026.TsubasaX"
$ExpectedSchemaVersion = "1.28.0"
$ExpectedLocale = "en-US"
$Sha256HexPattern = '^[0-9A-Fa-f]{64}$'
$UpperSha256Pattern = '^[0-9A-F]{64}$'
$DatePattern = '^\d{4}-\d{2}-\d{2}$'

function Test-SafeLineValue {
    param([string]$Value, [string]$Label)
    if ([string]::IsNullOrWhiteSpace($Value)) {
        throw "$Label must not be empty."
    }
    if ($Value.IndexOfAny([char[]]@("`r", "`n", "`t")) -ge 0) {
        throw "$Label contains disallowed control characters."
    }
}

function Read-InstallerSha256 {
    param(
        [Parameter(Mandatory = $true)][string]$SumsPath,
        [Parameter(Mandatory = $true)][string]$InstallerFileName
    )

    if (-not (Test-Path -LiteralPath $SumsPath)) {
        throw "Missing SHA256SUMS file: $SumsPath"
    }
    $lines = @(Get-Content -LiteralPath $SumsPath | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    foreach ($line in $lines) {
        $sepIdx = $line.IndexOf('  ', [System.StringComparison]::Ordinal)
        if ($sepIdx -ne 64) {
            throw "Malformed SHA256SUMS line: $line"
        }
        $hash = $line.Substring(0, 64)
        $name = $line.Substring(66).Trim()
        if ($name -cne $InstallerFileName) {
            continue
        }
        if ($hash -notmatch $Sha256HexPattern) {
            throw "Invalid SHA256 hex digest for $InstallerFileName in SHA256SUMS."
        }
        return $hash.ToUpperInvariant()
    }
    throw "Installer '$InstallerFileName' not found in $SumsPath"
}

function ConvertFrom-StructuredYaml {
    param([Parameter(Mandatory = $true)][string]$FilePath)

    $rawBytes = [System.IO.File]::ReadAllBytes($FilePath)
    if ($rawBytes.Length -ge 3 -and $rawBytes[0] -eq 0xEF -and $rawBytes[1] -eq 0xBB -and $rawBytes[2] -eq 0xBF) {
        throw "YAML manifest must be UTF-8 without BOM: $FilePath"
    }
    $text = [System.Text.UTF8Encoding]::new($false, $true).GetString($rawBytes)
    if ($text -match '\{\{[^}]+\}\}') {
        throw "Unresolved template placeholder found in $FilePath"
    }

    $lines = $text -split "`n"
    $schemaComment = ""
    $root = [ordered]@{}
    $currentKey = $null
    $currentMode = "none" # none | map | seq | block
    $blockIndent = -1
    $blockLines = [System.Collections.Generic.List[string]]::new()

    for ($idx = 0; $idx -lt $lines.Length; $idx++) {
        $lineNum = $idx + 1
        $line = $lines[$idx].TrimEnd("`r")

        if ($line.Contains("`t")) {
            throw "${FilePath}:${lineNum}: Tab characters are not valid in YAML indentation."
        }

        if ($currentMode -eq "block") {
            if ($line.Length -eq 0) {
                $blockLines.Add("")
                continue
            }
            $leading = $line.Length - $line.TrimStart(' ').Length
            if ($leading -gt 0) {
                if ($blockIndent -lt 0) {
                    $blockIndent = $leading
                }
                if ($leading -lt $blockIndent) {
                    throw "${FilePath}:${lineNum}: Inconsistent block scalar indentation."
                }
                $blockLines.Add($line.Substring($blockIndent))
                continue
            }
            $root[$currentKey] = ($blockLines -join "`n").TrimEnd("`n")
            $blockLines.Clear()
            $blockIndent = -1
            $currentKey = $null
            $currentMode = "none"
        }

        if ([string]::IsNullOrWhiteSpace($line)) {
            continue
        }
        if ($line.TrimStart().StartsWith("#", [System.StringComparison]::Ordinal)) {
            if ($idx -eq 0) {
                $schemaComment = $line.Trim()
            }
            continue
        }

        $indent = $line.Length - $line.TrimStart(' ').Length

        if ($indent -eq 0 -and $line -match '^([A-Za-z][A-Za-z0-9]*):(?:\s+(.*))?$') {
            $key = $Matches[1]
            $val = if ($Matches.ContainsKey(2) -and $null -ne $Matches[2]) { $Matches[2].Trim() } else { "" }
            if ($root.Contains($key)) {
                throw "${FilePath}:${lineNum}: Duplicate top-level key '$key'."
            }
            if ($val -eq "|-" -or $val -eq "|") {
                $currentKey = $key
                $currentMode = "block"
                $blockIndent = -1
                $blockLines.Clear()
                $root[$key] = ""
            } elseif ($val -eq "") {
                $currentKey = $key
                $currentMode = "pending"
                $root[$key] = $null
            } else {
                $currentKey = $null
                $currentMode = "none"
                $root[$key] = $val
            }
            continue
        }

        if ($indent -eq 0 -and $line -match '^-\s+(.*)$') {
            if ($null -eq $currentKey -or ($currentMode -ne "pending" -and $currentMode -ne "seq")) {
                throw "${FilePath}:${lineNum}: Unexpected sequence item at column 0."
            }
            if ($currentMode -eq "pending") {
                $root[$currentKey] = [System.Collections.Generic.List[object]]::new()
                $currentMode = "seq"
            }
            $itemText = $Matches[1].Trim()
            if ($itemText -match '^([A-Za-z][A-Za-z0-9]*):\s*(.*)$') {
                $itemMap = [ordered]@{}
                $itemMap[$Matches[1]] = $Matches[2].Trim()
                $root[$currentKey].Add($itemMap)
            } else {
                $root[$currentKey].Add($itemText)
            }
            continue
        }

        if ($indent -eq 2 -and $line -match '^\s{2}([A-Za-z][A-Za-z0-9]*):\s*(.*)$') {
            $subKey = $Matches[1]
            $subVal = $Matches[2].Trim()
            if ($currentMode -eq "pending") {
                $root[$currentKey] = [ordered]@{}
                $currentMode = "map"
            }
            if ($currentMode -eq "map") {
                if ($root[$currentKey].Contains($subKey)) {
                    throw "${FilePath}:${lineNum}: Duplicate nested key '$subKey' under '$currentKey'."
                }
                $root[$currentKey][$subKey] = $subVal
                continue
            }
            if ($currentMode -eq "seq" -and $root[$currentKey].Count -gt 0) {
                $lastItem = $root[$currentKey][$root[$currentKey].Count - 1]
                if ($lastItem -is [System.Collections.Specialized.OrderedDictionary]) {
                    if ($lastItem.Contains($subKey)) {
                        throw "${FilePath}:${lineNum}: Duplicate key '$subKey' in sequence item under '$currentKey'."
                    }
                    $lastItem[$subKey] = $subVal
                    continue
                }
            }
            throw "${FilePath}:${lineNum}: Unexpected indented mapping line."
        }

        throw "${FilePath}:${lineNum}: Unsupported or malformed YAML line: $line"
    }

    if ($currentMode -eq "block" -and $null -ne $currentKey) {
        $root[$currentKey] = ($blockLines -join "`n").TrimEnd("`n")
    }

    return [pscustomobject]@{
        SchemaComment = $schemaComment
        Data          = $root
    }
}

function Confirm-WingetManifestSet {
    param(
        [Parameter(Mandatory = $true)][string]$ManifestDir,
        [Parameter(Mandatory = $true)][string]$ExpectedVersion,
        [Parameter(Mandatory = $true)][string]$ExpectedUrl,
        [Parameter(Mandatory = $true)][string]$ExpectedSha256Upper,
        [Parameter(Mandatory = $true)][string]$ExpectedReleaseDate,
        [Parameter(Mandatory = $true)][string]$ExpectedLicense
    )

    $versionFile = Join-Path $ManifestDir "$ExpectedPackageId.yaml"
    $installerFile = Join-Path $ManifestDir "$ExpectedPackageId.installer.yaml"
    $localeFile = Join-Path $ManifestDir "$ExpectedPackageId.locale.$ExpectedLocale.yaml"

    foreach ($path in @($versionFile, $installerFile, $localeFile)) {
        if (-not (Test-Path -LiteralPath $path)) {
            throw "Missing rendered Winget manifest file: $path"
        }
    }

    $verDoc = ConvertFrom-StructuredYaml -FilePath $versionFile
    $instDoc = ConvertFrom-StructuredYaml -FilePath $installerFile
    $locDoc = ConvertFrom-StructuredYaml -FilePath $localeFile

    $expectedVersionSchema = "# yaml-language-server: `$schema=https://aka.ms/winget-manifest.version.$ExpectedSchemaVersion.schema.json"
    $expectedInstallerSchema = "# yaml-language-server: `$schema=https://aka.ms/winget-manifest.installer.$ExpectedSchemaVersion.schema.json"
    $expectedLocaleSchema = "# yaml-language-server: `$schema=https://aka.ms/winget-manifest.defaultLocale.$ExpectedSchemaVersion.schema.json"

    if ($verDoc.SchemaComment -cne $expectedVersionSchema) {
        throw "Version manifest schema comment mismatch: $($verDoc.SchemaComment)"
    }
    if ($instDoc.SchemaComment -cne $expectedInstallerSchema) {
        throw "Installer manifest schema comment mismatch: $($instDoc.SchemaComment)"
    }
    if ($locDoc.SchemaComment -cne $expectedLocaleSchema) {
        throw "Locale manifest schema comment mismatch: $($locDoc.SchemaComment)"
    }

    $v = $verDoc.Data
    $i = $instDoc.Data
    $l = $locDoc.Data

    foreach ($pair in @(
        @{ doc = $v; type = "version" },
        @{ doc = $i; type = "installer" },
        @{ doc = $l; type = "defaultLocale" }
    )) {
        $d = $pair.doc
        if ($d["PackageIdentifier"] -cne $ExpectedPackageId) {
            throw "$($pair.type) manifest PackageIdentifier mismatch: $($d['PackageIdentifier'])"
        }
        if ($d["PackageVersion"] -cne $ExpectedVersion) {
            throw "$($pair.type) manifest PackageVersion mismatch: $($d['PackageVersion'])"
        }
        if ($d["ManifestType"] -cne $pair.type) {
            throw "$($pair.type) manifest ManifestType mismatch: $($d['ManifestType'])"
        }
        if ($d["ManifestVersion"] -cne $ExpectedSchemaVersion) {
            throw "$($pair.type) manifest ManifestVersion mismatch: $($d['ManifestVersion'])"
        }
    }

    if ($v["DefaultLocale"] -cne $ExpectedLocale) {
        throw "Version manifest DefaultLocale must be '$ExpectedLocale'."
    }
    if ($l["PackageLocale"] -cne $v["DefaultLocale"]) {
        throw "Locale manifest PackageLocale must match DefaultLocale."
    }

    if ($i["InstallerType"] -cne "inno") {
        throw "Installer manifest InstallerType must be 'inno', got '$($i['InstallerType'])'."
    }
    if ($i["Scope"] -cne "machine") {
        throw "Installer manifest Scope must be 'machine', got '$($i['Scope'])'."
    }
    if ($i["UpgradeBehavior"] -cne "install") {
        throw "Installer manifest UpgradeBehavior must be 'install'."
    }
    if ($i["ReleaseDate"] -cne $ExpectedReleaseDate -or ($i["ReleaseDate"] -notmatch $DatePattern)) {
        throw "Installer manifest ReleaseDate invalid: '$($i['ReleaseDate'])'."
    }

    $switches = $i["InstallerSwitches"]
    if ($null -eq $switches -or ($switches -isnot [System.Collections.Specialized.OrderedDictionary])) {
        throw "Installer manifest missing InstallerSwitches map."
    }
    if ($switches.Contains("Silent") -or $switches.Contains("SilentWithProgress")) {
        throw "InstallerSwitches must not declare Silent or SilentWithProgress while deploy/windows/tsubasax.iss launches the interactive wizard."
    }
    if ($switches["InstallLocation"] -cne '/DIR="<INSTALLPATH>"') {
        throw "InstallerSwitches.InstallLocation must be '/DIR=`"<INSTALLPATH>`"' to match deploy/windows/tsubasax.iss."
    }

    $modes = @($i["InstallModes"])
    if ($modes.Count -ne 1 -or $modes[0] -cne "interactive") {
        throw "InstallModes must only declare 'interactive' to match deploy/windows/tsubasax.iss."
    }

    $protocols = @($i["Protocols"])
    foreach ($reqProto in @("tsubasa", "tsubasax")) {
        if ($protocols -notcontains $reqProto) {
            throw "Protocols missing '$reqProto'."
        }
    }

    $arpEntries = @($i["AppsAndFeaturesEntries"])
    if ($arpEntries.Count -ne 1) {
        throw "AppsAndFeaturesEntries must contain 1 entry."
    }
    if ($arpEntries[0]["DisplayName"] -cne "TsubasaX" -or $arpEntries[0]["Publisher"] -cne "TsubasaX" -or $arpEntries[0]["DisplayVersion"] -cne $ExpectedVersion) {
        throw "AppsAndFeaturesEntries metadata mismatch."
    }

    $installers = @($i["Installers"])
    if ($installers.Count -ne 1) {
        throw "Installers must contain exactly 1 entry, got $($installers.Count)."
    }
    $entry = $installers[0]
    if ($entry["Architecture"] -cne "x64") {
        throw "Installers[0].Architecture must be 'x64'."
    }
    if ($entry["InstallerUrl"] -cne $ExpectedUrl -or (-not $entry["InstallerUrl"].StartsWith("https://", [System.StringComparison]::Ordinal))) {
        throw "Installers[0].InstallerUrl mismatch: $($entry['InstallerUrl'])"
    }
    if ($entry["InstallerSha256"] -cne $ExpectedSha256Upper -or ($entry["InstallerSha256"] -notmatch $UpperSha256Pattern)) {
        throw "Installers[0].InstallerSha256 mismatch: $($entry['InstallerSha256'])"
    }

    foreach ($reqLocaleKey in @("Publisher", "PublisherUrl", "PublisherSupportUrl", "PackageName", "PackageUrl", "License", "LicenseUrl", "ShortDescription", "Description", "ReleaseNotesUrl")) {
        if ([string]::IsNullOrWhiteSpace([string]$l[$reqLocaleKey])) {
            throw "Locale manifest missing required key '$reqLocaleKey'."
        }
    }
    if ($l["License"] -cne $ExpectedLicense) {
        throw "Locale manifest License mismatch: expected '$ExpectedLicense', got '$($l['License'])'."
    }
    if (([string]$l["ShortDescription"]).Length -gt 256) {
        throw "Locale manifest ShortDescription exceeds 256 characters."
    }
}

function Invoke-OptionalWingetValidate {
    param([Parameter(Mandatory = $true)][string]$ManifestDir)

    $wingetCmd = Get-Command "winget" -ErrorAction SilentlyContinue
    if ($null -eq $wingetCmd) {
        Write-Host "winget CLI not found; structural YAML validation passed."
        return
    }

    $wingetRunnable = $false
    try {
        $null = & $wingetCmd.Source --version 2>&1
        if ($LASTEXITCODE -eq 0) {
            $wingetRunnable = $true
        }
    } catch {
        Write-Warning "winget CLI is present at $($wingetCmd.Source) but could not be executed in this environment ($($_.Exception.Message)); falling back to structural YAML validation."
    }

    if (-not $wingetRunnable) {
        Write-Host "winget CLI unavailable; structural YAML validation passed."
        return
    }

    Write-Host "Running winget validate --manifest $ManifestDir ..."
    & $wingetCmd.Source validate --manifest $ManifestDir
    if ($LASTEXITCODE -ne 0) {
        throw "winget validate failed with exit code $LASTEXITCODE"
    }
}

Test-SafeLineValue -Value $Version -Label "Version"
Test-SafeLineValue -Value $TagName -Label "TagName"
Test-SafeLineValue -Value $ArtifactPrefix -Label "ArtifactPrefix"
Test-SafeLineValue -Value $Repository -Label "Repository"

$RepoRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot "..\..")).Path
$ResolvedTemplateDir = if ([string]::IsNullOrWhiteSpace($TemplateDir)) {
    Join-Path $RepoRoot "deploy\winget"
} else {
    (Resolve-Path -LiteralPath $TemplateDir).Path
}
$ResolvedDistDir = (Resolve-Path -LiteralPath $DistDir).Path
$EffectiveDate = if ([string]::IsNullOrWhiteSpace($ReleaseDate)) {
    [DateTimeOffset]::UtcNow.ToString("yyyy-MM-dd", [System.Globalization.CultureInfo]::InvariantCulture)
} else {
    $ReleaseDate.Trim()
}
if ($EffectiveDate -notmatch $DatePattern) {
    throw "ReleaseDate '$EffectiveDate' must follow YYYY-MM-DD format."
}

$InstallerFileName = "$ArtifactPrefix-setup.exe"
$SumsPath = Join-Path $ResolvedDistDir "SHA256SUMS"
$InstallerSha256Upper = Read-InstallerSha256 -SumsPath $SumsPath -InstallerFileName $InstallerFileName
$InstallerUrl = "https://github.com/$Repository/releases/download/$TagName/$InstallerFileName"
$LicenseName = if ($WithoutTsubasa) { "GPL-3.0" } else { "GPL-3.0 AND PolyForm-Noncommercial-1.0.0" }
$LicenseUrl = "https://github.com/$Repository/blob/$TagName/LICENSE"
$ReleaseNotesUrl = "https://github.com/$Repository/releases/tag/$TagName"

$Replacements = [ordered]@{
    "{{VERSION}}"           = $Version
    "{{RELEASE_DATE}}"      = $EffectiveDate
    "{{INSTALLER_URL}}"     = $InstallerUrl
    "{{INSTALLER_SHA256}}"  = $InstallerSha256Upper
    "{{LICENSE}}"           = $LicenseName
    "{{LICENSE_URL}}"       = $LicenseUrl
    "{{RELEASE_NOTES_URL}}" = $ReleaseNotesUrl
}

New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$ResolvedOutDir = (Resolve-Path -LiteralPath $OutDir).Path

$TemplateFiles = @(
    "$ExpectedPackageId.yaml",
    "$ExpectedPackageId.installer.yaml",
    "$ExpectedPackageId.locale.$ExpectedLocale.yaml"
)

foreach ($fileName in $TemplateFiles) {
    $srcPath = Join-Path $ResolvedTemplateDir $fileName
    if (-not (Test-Path -LiteralPath $srcPath)) {
        throw "Missing Winget template file: $srcPath"
    }
    $content = [System.IO.File]::ReadAllText($srcPath, [System.Text.UTF8Encoding]::new($false, $true))
    $content = $content.Replace("`r`n", "`n").Replace("`r", "`n")
    foreach ($token in $Replacements.Keys) {
        $content = $content.Replace($token, $Replacements[$token])
    }
    $dstPath = Join-Path $ResolvedOutDir $fileName
    [System.IO.File]::WriteAllText($dstPath, $content, [System.Text.UTF8Encoding]::new($false))
}

Confirm-WingetManifestSet `
    -ManifestDir $ResolvedOutDir `
    -ExpectedVersion $Version `
    -ExpectedUrl $InstallerUrl `
    -ExpectedSha256Upper $InstallerSha256Upper `
    -ExpectedReleaseDate $EffectiveDate `
    -ExpectedLicense $LicenseName

if (-not $SkipWingetValidate) {
    Invoke-OptionalWingetValidate -ManifestDir $ResolvedOutDir
}

Write-Host "Rendered and validated Winget manifests in: $ResolvedOutDir"
