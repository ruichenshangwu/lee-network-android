param(
    [string]$RepositoryPath
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$ExpectedBranch = 'lee/android-release-signing-v0.1'
$ExpectedSourceCommit = 'e1b3efe55b249d67141fe5b8b8540c539d07345a'
$ExpectedMihomoCommit = 'e26714a181ac0e2fa803453c0a8e9a9ce94e31cb'
$ExpectedPackage = 'com.github.metacubex.clash.alpha'
$ExpectedVersionCode = '211032'
$ExpectedCertificateSha256 = 'e29eef51db790981fd8aa114356ed663465e279c4e7c00e5da3b53bb346eef4d'
$AndroidDebugCertificateSha256 = 'd0b72f524e1d05315dd65c2c159c5cce146d4108bf1dbfc9d09fc0d79fd92ab0'
$AllowedTrackedDifference = 'scripts/build-verified-release.ps1'

function Invoke-Git {
    param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Arguments)
    $output = @(& git -C $script:RepositoryRoot @Arguments 2>&1)
    if ($LASTEXITCODE -ne 0) {
        throw "Git command failed: git $($Arguments -join ' ')"
    }
    return $output
}

function Get-PropertyMap {
    param([string]$Path)
    $map = @{}
    foreach ($line in [IO.File]::ReadAllLines($Path)) {
        if ($line -match '^\s*([^#!][^=]*)=(.*)$') {
            $map[$matches[1].Trim()] = $matches[2].Trim()
        }
    }
    return $map
}

if ([string]::IsNullOrWhiteSpace($RepositoryPath)) {
    $RepositoryPath = Split-Path -Parent $PSScriptRoot
}
$script:RepositoryRoot = (Resolve-Path -LiteralPath $RepositoryPath).Path

Push-Location $script:RepositoryRoot
$savedGoFlags = $env:GOFLAGS
try {
    if (-not (Test-Path -LiteralPath (Join-Path $script:RepositoryRoot '.git') -PathType Container)) {
        throw 'RepositoryPath is not a Git working tree.'
    }

    $branch = (Invoke-Git branch --show-current | Select-Object -First 1).Trim()
    if ($branch -ne $ExpectedBranch) {
        throw "Unexpected branch: $branch"
    }

    $head = (Invoke-Git rev-parse HEAD | Select-Object -First 1).Trim()
    & git -C $script:RepositoryRoot merge-base --is-ancestor $ExpectedSourceCommit HEAD
    if ($LASTEXITCODE -ne 0) {
        throw 'The required source baseline is not an ancestor of HEAD.'
    }

    $trackedDifferences = @(Invoke-Git diff --name-only $ExpectedSourceCommit HEAD --)
    $unexpectedDifferences = @($trackedDifferences | Where-Object {
        $_.Replace('\', '/') -ne $AllowedTrackedDifference
    })
    if ($unexpectedDifferences.Count -ne 0) {
        throw 'Tracked product source differs from the approved source baseline.'
    }

    $worktreeState = @(Invoke-Git status --porcelain=v1 --untracked-files=all)
    if ($worktreeState.Count -ne 0) {
        throw 'Git worktree is not clean.'
    }

    $mihomoCommit = (& git -C (Join-Path $script:RepositoryRoot 'core/src/foss/golang/clash') rev-parse HEAD).Trim()
    if ($LASTEXITCODE -ne 0 -or $mihomoCommit -ne $ExpectedMihomoCommit) {
        throw 'Mihomo submodule commit does not match the approved baseline.'
    }

    $signingPropertiesPath = Join-Path $script:RepositoryRoot 'signing.properties'
    if (-not (Test-Path -LiteralPath $signingPropertiesPath -PathType Leaf)) {
        throw 'signing.properties is missing.'
    }
    $trackedSigningProperties = @(Invoke-Git ls-files -- signing.properties)
    if ($trackedSigningProperties.Count -ne 0) {
        throw 'signing.properties is tracked by Git.'
    }
    & git -C $script:RepositoryRoot check-ignore -q -- signing.properties
    if ($LASTEXITCODE -ne 0) {
        throw 'signing.properties is not ignored by Git.'
    }

    $signingProperties = Get-PropertyMap $signingPropertiesPath
    foreach ($requiredProperty in @('keystore.path', 'keystore.password', 'key.alias', 'key.password')) {
        if (-not $signingProperties.ContainsKey($requiredProperty) -or
            [string]::IsNullOrWhiteSpace($signingProperties[$requiredProperty])) {
            throw "signing.properties is missing a required field: $requiredProperty"
        }
    }
    $keystorePath = $signingProperties['keystore.path']
    if (-not [IO.Path]::IsPathRooted($keystorePath) -or
        -not (Test-Path -LiteralPath $keystorePath -PathType Leaf)) {
        throw 'The external keystore path is invalid or missing.'
    }
    if ($keystorePath.StartsWith($script:RepositoryRoot, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'The release keystore must remain outside the repository.'
    }

    if ([string]::IsNullOrWhiteSpace($env:JAVA_HOME) -or
        -not (Test-Path -LiteralPath (Join-Path $env:JAVA_HOME 'bin/java.exe') -PathType Leaf)) {
        throw 'JAVA_HOME must point to the approved local JDK.'
    }
    if ($null -eq (Get-Command go -ErrorAction SilentlyContinue)) {
        throw 'Go is not available on PATH.'
    }

    $localPropertiesPath = Join-Path $script:RepositoryRoot 'local.properties'
    if (-not (Test-Path -LiteralPath $localPropertiesPath -PathType Leaf)) {
        throw 'local.properties is missing.'
    }
    $localProperties = Get-PropertyMap $localPropertiesPath
    if (-not $localProperties.ContainsKey('sdk.dir')) {
        throw 'local.properties does not define sdk.dir.'
    }
    $androidSdk = $localProperties['sdk.dir'].Replace('\:', ':').Replace('\\', '\')
    if (-not (Test-Path -LiteralPath $androidSdk -PathType Container)) {
        throw 'The configured Android SDK is unavailable.'
    }

    $buildToolsRoot = Join-Path $androidSdk 'build-tools'
    $buildTools = @(Get-ChildItem -LiteralPath $buildToolsRoot -Directory | Sort-Object Name -Descending | Where-Object {
        (Test-Path -LiteralPath (Join-Path $_.FullName 'aapt.exe')) -and
        (Test-Path -LiteralPath (Join-Path $_.FullName 'apksigner.bat'))
    } | Select-Object -First 1)
    if ($buildTools.Count -ne 1) {
        throw 'Android SDK build tools with aapt and apksigner are unavailable.'
    }
    $aapt = Join-Path $buildTools[0].FullName 'aapt.exe'
    $apksigner = Join-Path $buildTools[0].FullName 'apksigner.bat'

    $destinationRelativePath = 'dist/verified/lee-network-android-2.11.32-alpha-release-signed.apk'
    & git -C $script:RepositoryRoot check-ignore -q -- $destinationRelativePath
    if ($LASTEXITCODE -ne 0) {
        throw 'dist/verified must be excluded locally before building.'
    }

    $env:GOFLAGS = '-p=1'
    $gradleWrapper = Join-Path $script:RepositoryRoot 'gradlew.bat'
    & $gradleWrapper --no-daemon app:assembleAlphaRelease
    if ($LASTEXITCODE -ne 0) {
        throw 'AlphaRelease build failed.'
    }

    $sourceApk = Join-Path $script:RepositoryRoot 'app/build/outputs/apk/alpha/release/cmfa-2.11.32-alpha-universal-release.apk'
    if (-not (Test-Path -LiteralPath $sourceApk -PathType Leaf)) {
        throw 'Universal AlphaRelease APK is missing.'
    }

    $badging = @(& $aapt dump badging $sourceApk 2>&1)
    if ($LASTEXITCODE -ne 0) {
        throw 'aapt could not parse the Release APK.'
    }
    $packageLine = ($badging | Select-String '^package:' | Select-Object -First 1).Line
    $packageName = ([regex]::Match($packageLine, "name='([^']+)'")).Groups[1].Value
    $versionCode = ([regex]::Match($packageLine, "versionCode='([^']+)'")).Groups[1].Value
    $versionName = ([regex]::Match($packageLine, "versionName='([^']+)'")).Groups[1].Value
    $isDebuggable = @($badging | Select-String '^application-debuggable').Count -gt 0
    if ($packageName -ne $ExpectedPackage -or $versionCode -ne $ExpectedVersionCode -or $isDebuggable) {
        throw 'Release APK identity or debuggable validation failed.'
    }

    $signatureOutput = @(& $apksigner verify --verbose --print-certs $sourceApk 2>&1)
    if ($LASTEXITCODE -ne 0) {
        throw 'APK signature verification failed.'
    }
    $certificateLine = ($signatureOutput | Select-String 'Signer #1 certificate SHA-256 digest:' | Select-Object -First 1).Line
    $certificateSha256 = ([regex]::Match($certificateLine, 'digest:\s*([0-9a-fA-F]+)')).Groups[1].Value.ToLowerInvariant()
    $v2Line = ($signatureOutput | Select-String 'Verified using v2 scheme' | Select-Object -First 1).Line
    $hasV2Signature = $v2Line -match '(?i):\s*true\s*$'
    if ($certificateSha256 -ne $ExpectedCertificateSha256 -or
        $certificateSha256 -eq $AndroidDebugCertificateSha256 -or
        -not $hasV2Signature) {
        throw 'Release APK certificate or v2 signature validation failed.'
    }

    $apkSha256 = (Get-FileHash -LiteralPath $sourceApk -Algorithm SHA256).Hash.ToLowerInvariant()
    $destinationDirectory = Join-Path $script:RepositoryRoot 'dist/verified'
    if (-not (Test-Path -LiteralPath $destinationDirectory -PathType Container)) {
        New-Item -ItemType Directory -Path $destinationDirectory | Out-Null
    }
    $destinationApk = Join-Path $destinationDirectory 'lee-network-android-2.11.32-alpha-release-signed.apk'
    Copy-Item -LiteralPath $sourceApk -Destination $destinationApk -Force
    $destinationSha256 = (Get-FileHash -LiteralPath $destinationApk -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($destinationSha256 -ne $apkSha256) {
        throw 'Verified APK copy hash mismatch.'
    }

    $manifestPath = Join-Path $destinationDirectory 'RELEASE_MANIFEST.txt'
    $manifest = @(
        "SOURCE_COMMIT=$ExpectedSourceCommit"
        "MIHOMO_COMMIT=$mihomoCommit"
        'BUILD_TASK=app:assembleAlphaRelease'
        "PACKAGE=$packageName"
        "VERSION_NAME=$versionName"
        "VERSION_CODE=$versionCode"
        'DEBUGGABLE=NO'
        "APK_SHA256=$apkSha256"
        "CERT_SHA256=$certificateSha256"
        "BUILD_DATE=$((Get-Date).ToString('yyyy-MM-dd'))"
    ) -join [Environment]::NewLine
    [IO.File]::WriteAllText($manifestPath, $manifest + [Environment]::NewLine, [Text.UTF8Encoding]::new($false))

    $finalWorktreeState = @(Invoke-Git status --porcelain=v1 --untracked-files=all)
    if ($finalWorktreeState.Count -ne 0) {
        throw 'Build left the Git worktree dirty.'
    }

    Write-Output 'VERIFIED_RELEASE_BUILD=PASS'
    Write-Output "SOURCE_HEAD=$head"
    Write-Output "RELEASE_APK=$destinationApk"
    Write-Output "PACKAGE=$packageName"
    Write-Output "VERSION_CODE=$versionCode"
    Write-Output 'DEBUGGABLE=NO'
    Write-Output "APK_SHA256=$apkSha256"
    Write-Output "CERT_SHA256=$certificateSha256"
}
finally {
    $env:GOFLAGS = $savedGoFlags
    Pop-Location
}
