<#
.SYNOPSIS
    Stage the Python engine for a release installer and (optionally) build it.

.DESCRIPTION
    A release install must run with no Python or R on the machine. This script
    stages, under desktop/src-tauri/bundle-resources/:

      python/<platform>/   a relocatable CPython from python-build-standalone,
                           with engine/requirements.txt installed into it
      engine/              the engine sources and data (no .venv, tests, R
                           runtime, caches or local DuckDB files)

    desktop/src-tauri/tauri.bundle.conf.json maps these, and the generated
    tauri.r-resources.conf.json maps engine/r/<platform>, into the
    installer's resource directory, where the Tauri shell finds them
    (lib.rs::engine_layout). A full interpreter is shipped, not a frozen exe,
    because the script runner launches user code with sys.executable.

    The bundled R runtime must already exist (scripts/build_r_bundle.ps1).

.PARAMETER PythonUrl
    URL of a python-build-standalone "install_only" archive for the target,
    e.g. cpython-3.14.<n>+<date>-x86_64-pc-windows-msvc-install_only.tar.gz from
    https://github.com/astral-sh/python-build-standalone/releases

.PARAMETER PythonSha256
    Expected SHA-256 of that archive (published next to it as .sha256).

.PARAMETER Platform
    Bundle platform key. Defaults to win-x64.

.PARAMETER SkipInstaller
    Only stage resources; do not run `tauri build`.

.EXAMPLE
    ./scripts/build_engine_bundle.ps1 -PythonUrl <url> -PythonSha256 <hash>
#>
param(
    [Parameter(Mandatory = $true)][string]$PythonUrl,
    [Parameter(Mandatory = $true)][string]$PythonSha256,
    [string]$Platform = "win-x64",
    [switch]$SkipInstaller
)

$ErrorActionPreference = "Stop"
$repoRoot = Split-Path -Parent $PSScriptRoot
$engineSrc = Join-Path $repoRoot "engine"
$tauriDir = Join-Path $repoRoot "desktop/src-tauri"
$stage = Join-Path $tauriDir "bundle-resources"
$pyTarget = Join-Path $stage ("python/" + $Platform)
$engineTarget = Join-Path $stage "engine"

if (-not (Test-Path (Join-Path $engineSrc ("r/" + $Platform)))) {
    throw "Bundled R runtime missing: engine/r/$Platform (run scripts/build_r_bundle.ps1 first)"
}
# Tauri's resource copy skips junctions and symbolic links without a warning, which
# silently drops R from the installer.
foreach ($d in Get-ChildItem (Join-Path $engineSrc "r") -Directory) {
    if ($d.LinkType) { throw "engine/r/$($d.Name) is a $($d.LinkType); copy it instead (Tauri does not follow links)" }
}

Write-Host "==> Cleaning $stage"
if (Test-Path $stage) { Remove-Item -Recurse -Force $stage }
New-Item -ItemType Directory -Force $pyTarget, $engineTarget | Out-Null

# ── 1. Relocatable CPython ────────────────────────────────────────────────
$archive = Join-Path ([IO.Path]::GetTempPath()) ([IO.Path]::GetFileName(([Uri]$PythonUrl).LocalPath))
Write-Host "==> Downloading $PythonUrl"
Invoke-WebRequest -Uri $PythonUrl -OutFile $archive -UseBasicParsing
$actual = (Get-FileHash -Algorithm SHA256 $archive).Hash.ToLowerInvariant()
if ($actual -ne $PythonSha256.Trim().ToLowerInvariant()) {
    throw "SHA-256 mismatch for $archive (expected $PythonSha256, got $actual)"
}
$extract = Join-Path ([IO.Path]::GetTempPath()) ("sd-python-" + [Guid]::NewGuid())
New-Item -ItemType Directory -Force $extract | Out-Null
tar -xzf $archive -C $extract
if ($LASTEXITCODE -ne 0) { throw "failed to extract $archive" }
# install_only archives unpack to a single python/ folder.
Get-ChildItem (Join-Path $extract "python") | Move-Item -Destination $pyTarget
Remove-Item -Recurse -Force $extract

$py = if ($Platform -like "win-*") { Join-Path $pyTarget "python.exe" } else { Join-Path $pyTarget "bin/python3" }
Write-Host "==> Installing engine requirements into $py"
& $py -m pip install --no-cache-dir --no-warn-script-location -r (Join-Path $engineSrc "requirements.txt") `
    -c (Join-Path $engineSrc "requirements.lock")
if ($LASTEXITCODE -ne 0) { throw "pip install failed" }

# ── 2. Engine sources ─────────────────────────────────────────────────────
Write-Host "==> Staging engine sources"
$excludeDirs = @(".venv", "tests_auto", "__pycache__", ".pytest_cache") +
    (Get-ChildItem (Join-Path $engineSrc "r") -Directory | ForEach-Object { $_.FullName })
robocopy $engineSrc $engineTarget /E /NFL /NDL /NJH /NJS /NP `
    /XD @excludeDirs /XF *.pyc *.duckdb *.duckdb.wal *.log | Out-Null
if ($LASTEXITCODE -ge 8) { throw "robocopy failed ($LASTEXITCODE)" }
$global:LASTEXITCODE = 0
# Files the engine reads from the repository's shared/ folder at run time
# (summary_input.py looks in engine/shared/ first).
New-Item -ItemType Directory -Force (Join-Path $engineTarget "shared") | Out-Null
Copy-Item (Join-Path $repoRoot "shared/summary_tests.json") (Join-Path $engineTarget "shared/")

# Record the source revision: an installed app has no git checkout to ask.
$sha = (git -C $repoRoot rev-parse --short HEAD).Trim()
if (git -C $repoRoot status --porcelain) { $sha += "-dirty" }
@{ git_sha = $sha } | ConvertTo-Json | Set-Content -Encoding utf8 (Join-Path $engineTarget "build_info.json")

# ── 3. Smoke test: the staged interpreter can import the engine ──────────
Write-Host "==> Smoke test"
Push-Location $engineTarget
try {
    & $py -I -c "import sys; sys.path.insert(0, '.'); import main, analyzer; n = len(analyzer.list_tests()); print('engine OK:', n, 'analyses listed')"
    if ($LASTEXITCODE -ne 0) { throw "staged engine failed to import" }
} finally { Pop-Location }

# ── 4. Installer ──────────────────────────────────────────────────────────
if (-not $SkipInstaller) {
    Write-Host "==> Building installer"
    # Only this platform's R goes in: anything else under engine/r (another
    # platform, an old copy kept while rebuilding) would ship too, and an MSI
    # holds at most 65,535 files.
    $rResources = [ordered]@{
        ("../../engine/r/" + $Platform) = "r/" + $Platform
        "../../engine/r/licenses"      = "r/licenses"
        "../../engine/r/manifest.json" = "r/manifest.json"
        "../../engine/r/r-lock.json"   = "r/r-lock.json"
    }
    # Without a byte-order mark, which Windows PowerShell's utf8 would add.
    [IO.File]::WriteAllText((Join-Path $tauriDir "tauri.r-resources.conf.json"),
        (@{ bundle = @{ resources = $rResources } } | ConvertTo-Json -Depth 5))
    Push-Location (Join-Path $repoRoot "desktop")
    try {
        npm run tauri -- build --config src-tauri/tauri.bundle.conf.json --config src-tauri/tauri.r-resources.conf.json
        if ($LASTEXITCODE -ne 0) { throw "tauri build failed" }
    } finally { Pop-Location }
    # The installer is made from the resources staged next to the release binary:
    # check that R, Python and the engine all reached it.
    $rel = Join-Path $tauriDir "target/release"
    $rscript = if ($Platform -like "win-*") { "r/$Platform/bin/Rscript.exe" } else { "r/$Platform/bin/Rscript" }
    $pyexe = if ($Platform -like "win-*") { "python/$Platform/python.exe" } else { "python/$Platform/bin/python3" }
    foreach ($need in @($rscript, $pyexe, "engine/main.py", "engine/build_info.json", "engine/shared/summary_tests.json")) {
        if (-not (Test-Path (Join-Path $rel $need))) { throw "installer resources incomplete: $need missing" }
    }
    Write-Host "==> Installer resources verified (R, Python, engine)"
}

$size = (Get-ChildItem -Recurse -File $stage | Measure-Object -Property Length -Sum).Sum / 1MB
Write-Host ("==> Staged {0:N0} MB in {1}" -f $size, $stage)
