<#
.SYNOPSIS
  在本机编译 Nekogram 的 release/play APK。

.DESCRIPTION
  自动设置构建环境并运行 Gradle：
    - JDK 用 Android Studio 自带的 JBR 21（项目要求 Java 21）
    - PATH 前置 SDK 自带的 CMake 3.22.1\ninja（Windows 原生，避免 MSYS2 ninja
      吞掉路径反斜杠；该版本也仍带 AndroidNdkModules.cmake）
    - 没有 sentry token 时自动排除 3 个 Sentry 上传任务（否则 401 失败）
  构建完成后列出 build\outputs\apk\<variant> 下的 APK 及大小。

.PARAMETER Variant
  构建变体：release（默认）或 play。

.PARAMETER Clean
  构建前先执行 clean。

.PARAMETER KeepSentry
  不排除 Sentry 上传任务（当 local.properties 里有真实 sentryDsn / 有 sentry.properties token 时使用）。

.PARAMETER Tasks
  覆盖默认的 Gradle 任务列表（高级用法，例如 -Tasks bundleRelease）。

.EXAMPLE
  .\build-release.ps1                 # 增量编译 release
  .\build-release.ps1 -Clean          # clean 后全量编译 release
  .\build-release.ps1 -Variant play   # 编译 play 变体
  .\build-release.ps1 -Tasks bundleRelease
#>
[CmdletBinding()]
param(
    [ValidateSet('release', 'play')]
    [string]$Variant = 'release',

    [switch]$Clean,

    [switch]$KeepSentry,

    [string[]]$Tasks
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
Set-Location $root

# ---------- 探测 Android SDK ----------
function Find-SdkDir {
    $lp = Join-Path $root 'local.properties'
    if (Test-Path $lp) {
        foreach ($line in Get-Content $lp) {
            if ($line -match '^\s*sdk\.dir\s*=\s*(.+?)\s*$') { return $Matches[1] }
        }
    }
    foreach ($c in @("$env:LOCALAPPDATA\Android\Sdk", "$env:USERPROFILE\AppData\Local\Android\Sdk", 'C:\Android\Sdk')) {
        if ($c -and (Test-Path $c)) { return $c }
    }
    throw '未找到 Android SDK：请在 local.properties 设置 sdk.dir，或设置 ANDROID_HOME。'
}

# ---------- 探测 JDK 21 ----------
function Find-JavaHome {
    $jbr = 'C:\Program Files\Android\Android Studio\jbr'
    if (Test-Path "$jbr\bin\java.exe") { return $jbr }
    if ($env:JAVA_HOME -and (Test-Path "$env:JAVA_HOME\bin\java.exe")) {
        $v = & "$env:JAVA_HOME\bin\java.exe" -version 2>&1 | Select-Object -First 1
        if ($v -match '"(\d+)') { if ([int]$Matches[1] -ge 21) { return $env:JAVA_HOME } }
    }
    $jdk = Get-ChildItem 'C:\Program Files\Java' -Directory -ErrorAction SilentlyContinue |
        Where-Object { Test-Path "$($_.FullName)\bin\java.exe" } |
        Sort-Object Name -Descending | Select-Object -First 1
    if ($jdk) { return $jdk.FullName }
    throw '未找到 JDK 21（项目要求 Java 21）。请安装 Android Studio 或 JDK 21，或设置 JAVA_HOME。'
}

$sdk      = Find-SdkDir
$javaHome = Find-JavaHome

# SDK 自带 CMake 3.22.1 同时提供 Windows 原生 ninja 和 AndroidNdkModules.cmake
$cmakeNinjaDir = Join-Path $sdk 'cmake\3.22.1\bin'
if (-not (Test-Path "$cmakeNinjaDir\ninja.exe")) {
    Write-Warning "未找到 SDK CMake 3.22.1（$cmakeNinjaDir）。native 构建可能因 MSYS2 ninja 或缺失 AndroidNdkModules.cmake 而失败。"
}

# 环境变量
$env:JAVA_HOME         = $javaHome
$env:PATH              = "$cmakeNinjaDir;$javaHome\bin;$env:PATH"
$env:JAVA_TOOL_OPTIONS = '-Dfile.encoding=UTF-8'
$env:GRADLE_OPTS       = '-Dorg.gradle.daemon=true -Dorg.gradle.caching=true -Dorg.gradle.parallel=true -Dorg.gradle.jvmargs=-Xmx8192m'
$env:_JAVA_OPTIONS     = '-Xmx8192m'

Write-Host '== 构建环境 ==' -ForegroundColor Cyan
Write-Host "  SDK      : $sdk"
Write-Host "  JAVA_HOME: $javaHome"
Write-Host "  ninja    : $cmakeNinjaDir\ninja.exe"
Write-Host "  Variant  : $Variant"
Write-Host ''

# ---------- 组装 Gradle 任务 ----------
$cap = $Variant.Substring(0,1).ToUpper() + $Variant.Substring(1)   # release->Release
if (-not $Tasks) { $Tasks = @(":TMessagesProj_App:assemble$cap") }
if ($Clean) { $Tasks = @('clean') + $Tasks }

# 无真实 sentry token 时排除 3 个上传任务（逐行解析，避免 \s 跨行误判空值）
$lp = Join-Path $root 'local.properties'
$hasRealSentry = $false
if (Test-Path $lp) {
    foreach ($line in Get-Content $lp) {
        if ($line -match '^\s*sentryDsn\s*=\s*\S') { $hasRealSentry = $true; break }
    }
}
$skipSentry = -not $KeepSentry -and -not $hasRealSentry
if ($skipSentry) {
    $Tasks += @(
        '-x', "uploadSentryProguardMappings$cap",
        '-x', "uploadSentryNativeSymbolsForRelease",   # 此任务名固定带 Release
        '-x', "sentryUploadSourceBundle$cap"
    )
    Write-Host '已排除 Sentry 上传任务（local.properties 无 sentryDsn）。' -ForegroundColor Yellow
}
$Tasks += '--console=plain'

Write-Host "== gradlew $($Tasks -join ' ') ==" -ForegroundColor Cyan
$start = Get-Date
& .\gradlew.bat @Tasks
$code = $LASTEXITCODE
Write-Host ("`n构建耗时 {0:mm\:ss}" -f ((Get-Date) - $start)) -ForegroundColor Cyan

if ($code -ne 0) { Write-Error "构建失败（exit $code）。"; exit $code }

# ---------- 列出产物 ----------
$outDir = Join-Path $root "TMessagesProj_App\build\outputs\apk\$Variant"
Write-Host "`n== 产物（$Variant）==" -ForegroundColor Green
if (Test-Path $outDir) {
    Get-ChildItem $outDir -Filter *.apk | Sort-Object Name | ForEach-Object {
        '{0,-50} {1,8:N1} MB' -f $_.Name, ($_.Length / 1MB)
    }
} else {
    Write-Warning "未找到 APK 目录：$outDir"
}
