param(
    [switch]$Test
)

$ErrorActionPreference = "Stop"

$lml = Get-Command lml -ErrorAction SilentlyContinue
if (-not $lml) {
    throw "lml not found in PATH. Build and install lml first (https://github.com/lml-pkg/lml)."
}

Push-Location $PSScriptRoot
try {
    if ($Test) {
        & $lml.Source test
    } else {
        & $lml.Source build
    }
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
} finally {
    Pop-Location
}
