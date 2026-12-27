[CmdletBinding()]
param(
    [string]$InstallDir = (Join-Path $env:LOCALAPPDATA "Programs\DevCentr\agent-bus"),
    [switch]$WithGrokBotCli,
    [switch]$Offline,
    [string]$OfflineBundle = ""
)

$ErrorActionPreference = "Stop"
$repoRoot = Split-Path -Parent $PSScriptRoot
$env:Path = [System.Environment]::GetEnvironmentVariable("Path", "Machine") + ";" + [System.Environment]::GetEnvironmentVariable("Path", "User")

New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null

foreach ($f in @("agent-bus.exe", "sqlite3.dll", "LICENSE", "README.md")) {
    $src = Join-Path $repoRoot $f
    if (Test-Path $src) {
        Copy-Item -LiteralPath $src -Destination (Join-Path $InstallDir $f) -Force
    }
}
$profilesSrc = Join-Path $repoRoot "profiles"
if (Test-Path $profilesSrc) {
    Copy-Item -LiteralPath $profilesSrc -Destination $InstallDir -Recurse -Force
}

$stagedBundle = if ($OfflineBundle) { $OfflineBundle } else { Join-Path $repoRoot "vendor\grok-bot-cli.tgz" }
if ($stagedBundle -and (Test-Path $stagedBundle)) {
    $vendorDst = Join-Path $InstallDir "vendor"
    New-Item -ItemType Directory -Force -Path $vendorDst | Out-Null
    Copy-Item -LiteralPath $stagedBundle -Destination (Join-Path $vendorDst "grok-bot-cli.tgz") -Force
}

$exeDst = Join-Path $InstallDir "agent-bus.exe"
if (Get-Command ibex -ErrorAction SilentlyContinue) {
    & ibex shim add agent-bus $exeDst --owner agent-bus --package DevCentr.AgentBus --version 0.5.1 --scope user --force
} else {
    Write-Warning "ibex is not on PATH; run 'ibex shim add agent-bus $exeDst' to register the canonical FreeCLI shim."
}

if ($WithGrokBotCli) {
    $depArgs = @("--profiles", (Join-Path $InstallDir "profiles"), "deps", "install", "grok-bot-cli")
    if ($Offline) { $depArgs += "--offline" }
    $instBundle = Join-Path $InstallDir "vendor\grok-bot-cli.tgz"
    if (Test-Path $instBundle) {
        $depArgs += @("--offline-bundle", $instBundle)
    }
    Write-Host "Installing optional grok-bot-cli fallback..."
    & $exeDst @depArgs
    if ($LASTEXITCODE -ne 0) {
        Write-Warning "Optional grok-bot-cli install did not complete (agent-bus native ipc/gateway doors still work)."
    }
} else {
    $hint = & $exeDst --profiles (Join-Path $InstallDir "profiles") deps install-cmd grok-bot-cli
    Write-Host "Optional Grok Bot CLI fallback not installed. To install later: $hint"
    Write-Host "Or re-run this script with -WithGrokBotCli."
}
