[CmdletBinding()]
param(
    [switch]$BundleGrokBotCli,
    [switch]$Slim,
    [switch]$SkipBuild,
    [switch]$DebugBuild
)

$ErrorActionPreference = "Stop"
$repoRoot = Split-Path -Parent $PSScriptRoot
Push-Location $repoRoot
try {
    $env:Path = [System.Environment]::GetEnvironmentVariable("Path", "Machine") + ";" + [System.Environment]::GetEnvironmentVariable("Path", "User")
    $doBundle = (-not $Slim) -or $BundleGrokBotCli

    if (-not $SkipBuild) {
        $buildMode = if ($DebugBuild) { "debug" } else { "release" }
        Write-Host "Building agent-bus ($buildMode, ldc2)..."
        & dub build --compiler=ldc2 "--build=$buildMode"
        if ($LASTEXITCODE -ne 0) {
            throw "dub build failed with exit code $LASTEXITCODE"
        }
    }

    $vendorDir = Join-Path $repoRoot "vendor"
    $bundlePath = Join-Path $vendorDir "grok-bot-cli.tgz"
    $expectedUrl = "https://registry.npmjs.org/grok-bot-cli/-/grok-bot-cli-0.12.5.tgz"
    $expectedSha512 = "NkEvKmbCaPf3T4zvRVyqcS1ONgwcLSskec0zhn7thzOuoHhASgg/gIn/vMAF6P+WQ8P4RjSXzrXVCcgSxlcysg=="

    if ($doBundle) {
        New-Item -ItemType Directory -Force -Path $vendorDir | Out-Null
        if (-not (Test-Path $bundlePath)) {
            Write-Host "Downloading offline bundle grok-bot-cli 0.12.5..."
            Invoke-WebRequest -Uri $expectedUrl -OutFile $bundlePath -UseBasicParsing
        }
        $bytes = [System.IO.File]::ReadAllBytes($bundlePath)
        $sha = [System.Security.Cryptography.SHA512]::Create()
        try {
            $actualB64 = [Convert]::ToBase64String($sha.ComputeHash($bytes))
        } finally {
            $sha.Dispose()
        }
        if ($actualB64 -ne $expectedSha512) {
            throw "SHA-512 mismatch for grok-bot-cli.tgz! Expected $expectedSha512, got $actualB64"
        }
        Write-Host ("Verified offline bundle: " + $bundlePath + " (" + [Math]::Round($bytes.Length / 1MB, 2) + " MB, SHA-512 OK)")
    } elseif (Test-Path $bundlePath) {
        Write-Host "Slim build requested: removing staged vendor/grok-bot-cli.tgz"
        Remove-Item $bundlePath -Force
    }

    if (-not $env:OSH_SHIM_STUB) {
        $siblingStub = Join-Path (Split-Path -Parent $repoRoot) "ibex-install-builder\osh-shim.exe"
        if (Test-Path $siblingStub) {
            $env:OSH_SHIM_STUB = $siblingStub
        } elseif ($ibexCmd = Get-Command ibex -ErrorAction SilentlyContinue) {
            $binStub = Join-Path (Split-Path -Parent $ibexCmd.Source) "osh-shim.exe"
            if (Test-Path $binStub) {
                $env:OSH_SHIM_STUB = $binStub
            }
        }
    }

    Write-Host "Building Windows installer with Ibex..."
    & ibex build .
    if ($LASTEXITCODE -ne 0) {
        throw "ibex build failed with exit code $LASTEXITCODE"
    }

    $setup = Join-Path $repoRoot "dist\agent-bus-0.5.1-windows-x64-setup.exe"
    if (Test-Path $setup) {
        $info = Get-Item $setup
        Write-Host ("Built installer: " + $info.FullName + " (" + [Math]::Round($info.Length / 1MB, 2) + " MB)")
    }
} finally {
    Pop-Location
}
