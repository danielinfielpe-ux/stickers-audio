$ErrorActionPreference = "Stop"

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$androidMainDir = Resolve-Path (Join-Path $scriptDir "..\app\src\main")
$jniLibsDir = Join-Path $androidMainDir "jniLibs"

$ndkRoot = "$env:LOCALAPPDATA\Android\Sdk\ndk"
$ndkVersionDir = Get-ChildItem $ndkRoot | Sort-Object Name -Descending | Select-Object -First 1
if (-not $ndkVersionDir) {
    throw "No Android NDK found in $ndkRoot"
}
$ndkBin = Join-Path $ndkVersionDir.FullName "toolchains\llvm\prebuilt\windows-x86_64\bin"

if (-not (Get-Command go -ErrorAction SilentlyContinue)) {
    $env:Path = "C:\go\bin;$env:Path"
}

$targets = @(
    @{ Abi = "arm64-v8a";   GoArch = "arm64"; GoArm = "";  Cc = (Join-Path $ndkBin "aarch64-linux-android24-clang.cmd") },
    @{ Abi = "armeabi-v7a"; GoArch = "arm";   GoArm = "7"; Cc = (Join-Path $ndkBin "armv7a-linux-androideabi24-clang.cmd") },
    @{ Abi = "x86_64";      GoArch = "amd64"; GoArm = "";  Cc = (Join-Path $ndkBin "x86_64-linux-android24-clang.cmd") }
)

Push-Location $scriptDir
try {
    Write-Host "Tidying Go modules..."
    go mod tidy
    if ($LASTEXITCODE -ne 0) { throw "go mod tidy failed" }

    Write-Host "Running Go unit tests..."
    go test ./...
    if ($LASTEXITCODE -ne 0) { throw "go test failed" }

    foreach ($t in $targets) {
        if (-not (Test-Path $t.Cc)) {
            throw "NDK compiler not found: $($t.Cc)"
        }
        $outDir = Join-Path $jniLibsDir $t.Abi
        New-Item -ItemType Directory -Force -Path $outDir | Out-Null
        $outSo = Join-Path $outDir "libwa_native.so"
        $outHdr = Join-Path $outDir "libwa_native.h"

        Write-Host "Building $($t.Abi) -> $outSo"
        $env:GOOS = "android"
        $env:GOARCH = $t.GoArch
        if ($t.GoArm -ne "") { $env:GOARM = $t.GoArm } else { Remove-Item Env:GOARM -ErrorAction SilentlyContinue }
        $env:CGO_ENABLED = "1"
        $env:CC = $t.Cc
        $env:CGO_LDFLAGS = "-Wl,-z,max-page-size=16384"

        go build -buildmode=c-shared -trimpath "-ldflags=-s -w" -o $outSo .
        if ($LASTEXITCODE -ne 0) { throw "go build failed for $($t.Abi)" }

        if (Test-Path $outHdr) { Remove-Item $outHdr -Force }
    }
} finally {
    Remove-Item Env:GOOS -ErrorAction SilentlyContinue
    Remove-Item Env:GOARCH -ErrorAction SilentlyContinue
    Remove-Item Env:GOARM -ErrorAction SilentlyContinue
    Remove-Item Env:CGO_ENABLED -ErrorAction SilentlyContinue
    Remove-Item Env:CC -ErrorAction SilentlyContinue
    Remove-Item Env:CGO_LDFLAGS -ErrorAction SilentlyContinue
    Pop-Location
}

Write-Host "All Android ABIs built successfully."
