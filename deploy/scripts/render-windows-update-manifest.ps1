param(
    [Parameter(Mandatory = $true)][string]$Version,
    [Parameter(Mandatory = $true)][string]$TagName,
    [Parameter(Mandatory = $true)][string]$DistDir,
    [Parameter(Mandatory = $true)][string]$ArtifactPrefix,
    [string]$OutputPath = "",
    [string]$PublishedAt = "",
    [string]$MinimumSourceVersion = "",
    [switch]$RequireWindowsTagPrefix,
    [switch]$ValidateOnly
)

$ErrorActionPreference = "Stop"
if (Get-Variable -Name PSNativeCommandUseErrorActionPreference -ErrorAction SilentlyContinue) {
    $PSNativeCommandUseErrorActionPreference = $true
}

$SemVerPattern = '^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-((?:0|[1-9]\d*|\d*[a-zA-Z-][0-9a-zA-Z-]*)(?:\.(?:0|[1-9]\d*|\d*[a-zA-Z-][0-9a-zA-Z-]*))*))?(?:\+([0-9a-zA-Z-]+(?:\.[0-9a-zA-Z-]+)*))?$'
$LowerSha256Pattern = '^[0-9a-f]{64}$'
$Rfc3339UtcPattern = '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z$'

function Read-Sha256Sums {
    param([Parameter(Mandatory = $true)][string]$SumsPath)

    if (-not (Test-Path -LiteralPath $SumsPath)) {
        throw "Missing SHA256SUMS file: $SumsPath"
    }
    $map = @{}
    $lines = @(Get-Content -LiteralPath $SumsPath | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($lines.Count -lt 2) {
        throw "Expected at least 2 entries in SHA256SUMS, got $($lines.Count)"
    }
    foreach ($line in $lines) {
        $sepIdx = $line.IndexOf('  ', [System.StringComparison]::Ordinal)
        if ($sepIdx -ne 64) {
            throw "Malformed SHA256SUMS line: $line"
        }
        $hash = $line.Substring(0, 64).ToLowerInvariant()
        if ($hash -notmatch $LowerSha256Pattern) {
            throw "Invalid SHA256 hex digest in SHA256SUMS: $line"
        }
        $fileName = $line.Substring(66).Trim()
        if ([string]::IsNullOrWhiteSpace($fileName)) {
            throw "Empty file name in SHA256SUMS line: $line"
        }
        if ($map.ContainsKey($fileName)) {
            throw "Duplicate file name in SHA256SUMS: $fileName"
        }
        $map[$fileName] = $hash
    }
    return $map
}

function Confirm-ReleaseInputs {
    param(
        [string]$Ver,
        [string]$Tag,
        [string]$MinSourceVer,
        [string]$Timestamp,
        [bool]$StrictTag
    )

    if ([string]::IsNullOrWhiteSpace($Ver)) {
        throw "Version must not be empty."
    }
    if ([string]::IsNullOrWhiteSpace($Tag)) {
        throw "TagName must not be empty."
    }
    if ($StrictTag) {
        if (-not $Tag.StartsWith("windows-v", [System.StringComparison]::Ordinal)) {
            throw "TagName '$Tag' must start with 'windows-v'."
        }
        if ($Ver -notmatch $SemVerPattern) {
            throw "Version '$Ver' is not a valid SemVer 2.0 string."
        }
    }
    if ($Tag.StartsWith("windows-v", [System.StringComparison]::Ordinal)) {
        $derived = $Tag.Substring("windows-v".Length)
        if ($derived -cne $Ver) {
            throw "Version '$Ver' must match TagName '$Tag' without 'windows-v' prefix (got '$derived')."
        }
    }
    if (-not [string]::IsNullOrEmpty($MinSourceVer) -and ($MinSourceVer -notmatch $SemVerPattern)) {
        throw "MinimumSourceVersion '$MinSourceVer' must be empty or a valid SemVer 2.0 string."
    }
    if ($Timestamp -notmatch $Rfc3339UtcPattern) {
        throw "PublishedAt '$Timestamp' must be an RFC 3339 UTC timestamp ending with 'Z'."
    }
    $parsedTime = [DateTimeOffset]::MinValue
    if (-not [DateTimeOffset]::TryParse($Timestamp, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal, [ref]$parsedTime)) {
        throw "PublishedAt '$Timestamp' could not be parsed as a valid timestamp."
    }
}

function Confirm-UpdateManifest {
    param(
        [Parameter(Mandatory = $true)][string]$ManifestPath,
        [Parameter(Mandatory = $true)][string]$DistRoot,
        [Parameter(Mandatory = $true)][hashtable]$SumsMap,
        [Parameter(Mandatory = $true)][string]$ExpectedVersion,
        [Parameter(Mandatory = $true)][string]$ExpectedTagName,
        [Parameter(Mandatory = $true)][string]$ExpectedPrefix,
        [bool]$StrictTag
    )

    if (-not (Test-Path -LiteralPath $ManifestPath) -or (Get-Item -LiteralPath $ManifestPath).Length -le 0) {
        throw "Missing or empty Windows update manifest: $ManifestPath"
    }

    $rawBytes = [System.IO.File]::ReadAllBytes($ManifestPath)
    if ($rawBytes.Length -ge 3 -and $rawBytes[0] -eq 0xEF -and $rawBytes[1] -eq 0xBB -and $rawBytes[2] -eq 0xBF) {
        throw "Windows update manifest must be UTF-8 without BOM: $ManifestPath"
    }

    $rawText = [System.Text.UTF8Encoding]::new($false, $true).GetString($rawBytes)
    $jsonDoc = [System.Text.Json.JsonDocument]::Parse($rawText)
    try {
        $root = $jsonDoc.RootElement
        if ($root.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) {
            throw "Windows update manifest root must be a JSON object."
        }

        $schemaElem = [System.Text.Json.JsonElement]::new()
        $schemaVal = 0
        if (-not $root.TryGetProperty("schema_version", [ref]$schemaElem) -or
            $schemaElem.ValueKind -ne [System.Text.Json.JsonValueKind]::Number -or
            -not $schemaElem.TryGetInt32([ref]$schemaVal) -or
            $schemaVal -ne 1) {
            throw "Manifest schema_version must be integer 1."
        }

        $productElem = [System.Text.Json.JsonElement]::new()
        if (-not $root.TryGetProperty("product", [ref]$productElem) -or
            $productElem.ValueKind -ne [System.Text.Json.JsonValueKind]::String -or
            $productElem.GetString() -cne "tsubasax-windows") {
            throw "Manifest product must be string 'tsubasax-windows'."
        }

        $versionElem = [System.Text.Json.JsonElement]::new()
        if (-not $root.TryGetProperty("version", [ref]$versionElem) -or
            $versionElem.ValueKind -ne [System.Text.Json.JsonValueKind]::String) {
            throw "Manifest version must be a string."
        }
        $manifestVersion = $versionElem.GetString()
        if ($manifestVersion -cne $ExpectedVersion) {
            throw "Manifest version '$manifestVersion' does not match expected '$ExpectedVersion'."
        }

        $tagElem = [System.Text.Json.JsonElement]::new()
        if (-not $root.TryGetProperty("tag_name", [ref]$tagElem) -or
            $tagElem.ValueKind -ne [System.Text.Json.JsonValueKind]::String) {
            throw "Manifest tag_name must be a string."
        }
        $manifestTag = $tagElem.GetString()
        if ($manifestTag -cne $ExpectedTagName) {
            throw "Manifest tag_name '$manifestTag' does not match expected '$ExpectedTagName'."
        }
        if ($StrictTag -and ($manifestVersion -notmatch $SemVerPattern)) {
            throw "Manifest version '$manifestVersion' is not valid SemVer 2.0."
        }
        if ($manifestTag.StartsWith("windows-v", [System.StringComparison]::Ordinal)) {
            $stripped = $manifestTag.Substring("windows-v".Length)
            if ($stripped -cne $manifestVersion) {
                throw "Manifest version '$manifestVersion' mismatches tag_name '$manifestTag'."
            }
        }

        $preElem = [System.Text.Json.JsonElement]::new()
        if (-not $root.TryGetProperty("prerelease", [ref]$preElem) -or
            ($preElem.ValueKind -ne [System.Text.Json.JsonValueKind]::True -and $preElem.ValueKind -ne [System.Text.Json.JsonValueKind]::False)) {
            throw "Manifest prerelease must be a boolean."
        }
        $expectedPre = $ExpectedVersion.Contains("-")
        if ($preElem.GetBoolean() -ne $expectedPre) {
            throw "Manifest prerelease '$($preElem.GetBoolean())' must be $expectedPre."
        }

        $pubElem = [System.Text.Json.JsonElement]::new()
        if (-not $root.TryGetProperty("published_at", [ref]$pubElem) -or
            $pubElem.ValueKind -ne [System.Text.Json.JsonValueKind]::String) {
            throw "Manifest published_at must be a string."
        }
        $publishedStr = $pubElem.GetString()
        if ($publishedStr -notmatch $Rfc3339UtcPattern) {
            throw "Manifest published_at '$publishedStr' is not a valid RFC 3339 UTC string."
        }

        $minVerElem = [System.Text.Json.JsonElement]::new()
        if (-not $root.TryGetProperty("minimum_source_version", [ref]$minVerElem) -or
            $minVerElem.ValueKind -ne [System.Text.Json.JsonValueKind]::String) {
            throw "Manifest minimum_source_version must be a string."
        }
        $minVerStr = $minVerElem.GetString()
        if (-not [string]::IsNullOrEmpty($minVerStr) -and ($minVerStr -notmatch $SemVerPattern)) {
            throw "Manifest minimum_source_version '$minVerStr' is not valid SemVer 2.0."
        }

        $assetsElem = [System.Text.Json.JsonElement]::new()
        if (-not $root.TryGetProperty("assets", [ref]$assetsElem) -or
            $assetsElem.ValueKind -ne [System.Text.Json.JsonValueKind]::Array) {
            throw "Manifest assets must be a JSON array."
        }
        if ($assetsElem.GetArrayLength() -ne 2) {
            throw "Manifest assets must contain exactly 2 entries (portable_zip and setup_exe), got $($assetsElem.GetArrayLength())."
        }

        $expectedAssets = @{
            "portable_zip" = "$ExpectedPrefix-portable.zip"
            "setup_exe"    = "$ExpectedPrefix-setup.exe"
        }
        $seenKinds = @{}

        foreach ($asset in $assetsElem.EnumerateArray()) {
            if ($asset.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) {
                throw "Manifest asset entry must be a JSON object."
            }

            $kindElem = [System.Text.Json.JsonElement]::new()
            if (-not $asset.TryGetProperty("kind", [ref]$kindElem) -or $kindElem.ValueKind -ne [System.Text.Json.JsonValueKind]::String) {
                throw "Manifest asset kind must be a string."
            }
            $kind = $kindElem.GetString()
            if (-not $expectedAssets.ContainsKey($kind)) {
                throw "Unexpected asset kind in manifest: '$kind'."
            }
            if ($seenKinds.ContainsKey($kind)) {
                throw "Duplicate asset kind in manifest: '$kind'."
            }
            $seenKinds[$kind] = $true

            $nameElem = [System.Text.Json.JsonElement]::new()
            if (-not $asset.TryGetProperty("name", [ref]$nameElem) -or $nameElem.ValueKind -ne [System.Text.Json.JsonValueKind]::String) {
                throw "Manifest asset '$kind' name must be a string."
            }
            $expectedName = $expectedAssets[$kind]
            if ($nameElem.GetString() -cne $expectedName) {
                throw "Manifest asset '$kind' name '$($nameElem.GetString())' does not match expected '$expectedName'."
            }

            $assetPath = Join-Path $DistRoot $expectedName
            if (-not (Test-Path -LiteralPath $assetPath)) {
                throw "Manifest asset file not found: $assetPath"
            }
            $actualSize = (Get-Item -LiteralPath $assetPath).Length
            if ($actualSize -le 0) {
                throw "Manifest asset file is empty: $assetPath"
            }

            $sizeElem = [System.Text.Json.JsonElement]::new()
            $manifestSize = [int64]0
            if (-not $asset.TryGetProperty("size", [ref]$sizeElem) -or
                $sizeElem.ValueKind -ne [System.Text.Json.JsonValueKind]::Number -or
                -not $sizeElem.TryGetInt64([ref]$manifestSize) -or
                $manifestSize -ne $actualSize) {
                throw "Manifest asset '$kind' size does not match actual file size $actualSize."
            }

            $shaElem = [System.Text.Json.JsonElement]::new()
            if (-not $asset.TryGetProperty("sha256", [ref]$shaElem) -or $shaElem.ValueKind -ne [System.Text.Json.JsonValueKind]::String) {
                throw "Manifest asset '$kind' sha256 must be a string."
            }
            $manifestHash = $shaElem.GetString()
            if ($manifestHash -notmatch $LowerSha256Pattern) {
                throw "Manifest asset '$kind' sha256 '$manifestHash' must be 64 lowercase hex characters."
            }
            if (-not $SumsMap.ContainsKey($expectedName)) {
                throw "SHA256SUMS is missing entry for '$expectedName'."
            }
            if ($manifestHash -cne $SumsMap[$expectedName]) {
                throw "Manifest asset '$kind' sha256 '$manifestHash' does not match SHA256SUMS '$($SumsMap[$expectedName])'."
            }
            $actualHash = (Get-FileHash -LiteralPath $assetPath -Algorithm SHA256).Hash.ToLowerInvariant()
            if ($manifestHash -cne $actualHash) {
                throw "Manifest asset '$kind' sha256 '$manifestHash' does not match computed hash '$actualHash'."
            }
        }

        foreach ($reqKind in $expectedAssets.Keys) {
            if (-not $seenKinds.ContainsKey($reqKind)) {
                throw "Manifest assets missing required kind '$reqKind'."
            }
        }
    } finally {
        $jsonDoc.Dispose()
    }
}

$ResolvedDistDir = (Resolve-Path -LiteralPath $DistDir).Path
$SumsFile = Join-Path $ResolvedDistDir "SHA256SUMS"
$TargetPath = if ([string]::IsNullOrWhiteSpace($OutputPath)) {
    Join-Path $ResolvedDistDir "tsubasax-windows-update.json"
} else {
    $OutputPath
}
$TimestampUtc = if ([string]::IsNullOrWhiteSpace($PublishedAt)) {
    [DateTimeOffset]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ssZ", [System.Globalization.CultureInfo]::InvariantCulture)
} else {
    $PublishedAt.Trim()
}

$Sums = Read-Sha256Sums -SumsPath $SumsFile

if (-not $ValidateOnly) {
    Confirm-ReleaseInputs -Ver $Version -Tag $TagName -MinSourceVer $MinimumSourceVersion -Timestamp $TimestampUtc -StrictTag $RequireWindowsTagPrefix.IsPresent

    $portableName = "$ArtifactPrefix-portable.zip"
    $setupName = "$ArtifactPrefix-setup.exe"
    $assetEntries = foreach ($spec in @(
        @{ kind = "portable_zip"; name = $portableName },
        @{ kind = "setup_exe"; name = $setupName }
    )) {
        $filePath = Join-Path $ResolvedDistDir $spec.name
        if (-not (Test-Path -LiteralPath $filePath)) {
            throw "Release artifact not found: $filePath"
        }
        $size = (Get-Item -LiteralPath $filePath).Length
        if ($size -le 0) {
            throw "Release artifact is empty: $filePath"
        }
        if (-not $Sums.ContainsKey($spec.name)) {
            throw "SHA256SUMS missing entry for $($spec.name)"
        }
        $actualHash = (Get-FileHash -LiteralPath $filePath -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($actualHash -cne $Sums[$spec.name]) {
            throw "SHA256 mismatch for $($spec.name): SHA256SUMS=$($Sums[$spec.name]), actual=$actualHash"
        }
        [ordered]@{
            kind   = $spec.kind
            name   = $spec.name
            size   = [int64]$size
            sha256 = $actualHash
        }
    }

    $manifestObj = [ordered]@{
        schema_version         = 1
        product                = "tsubasax-windows"
        version                = $Version
        tag_name               = $TagName
        prerelease             = [bool]$Version.Contains("-")
        published_at           = $TimestampUtc
        minimum_source_version = $MinimumSourceVersion
        assets                 = @($assetEntries)
    }

    $parentDir = Split-Path -Parent $TargetPath
    if (-not [string]::IsNullOrWhiteSpace($parentDir)) {
        New-Item -ItemType Directory -Force -Path $parentDir | Out-Null
    }
    $jsonText = ($manifestObj | ConvertTo-Json -Depth 4) -replace "`r`n", "`n"
    [System.IO.File]::WriteAllText($TargetPath, "$jsonText`n", [System.Text.UTF8Encoding]::new($false))
    Write-Host "Wrote Windows update manifest: $TargetPath"
}

Confirm-UpdateManifest `
    -ManifestPath $TargetPath `
    -DistRoot $ResolvedDistDir `
    -SumsMap $Sums `
    -ExpectedVersion $Version `
    -ExpectedTagName $TagName `
    -ExpectedPrefix $ArtifactPrefix `
    -StrictTag $RequireWindowsTagPrefix.IsPresent

Write-Host "Validated Windows update manifest: $TargetPath"
