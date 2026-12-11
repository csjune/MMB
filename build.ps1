param(
    [switch]$Test
)

$ErrorActionPreference = "Stop"

function Resolve-Tool($name, $fallbackDirs) {
    $cmd = Get-Command $name -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    foreach ($dir in $fallbackDirs) {
        if (-not $dir) { continue }
        $p = Join-Path $dir $name
        if (Test-Path $p) { return $p }
    }
    throw "Required tool '$name' not found on PATH or in standard LLVM directories"
}

$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$llvmFallbackDirs = @(
    (Join-Path $env:USERPROFILE "scoop\apps\llvm\current\bin"),
    "C:\Program Files\LLVM\bin",
    "C:\Program Files (x86)\LLVM\bin"
)
$vsLlvmDirs = Get-ChildItem "C:\Program Files\Microsoft Visual Studio\*\*\VC\Tools\Llvm\x64\bin" -Directory -ErrorAction SilentlyContinue |
    Select-Object -ExpandProperty FullName
if ($vsLlvmDirs) { $llvmFallbackDirs += $vsLlvmDirs }

$clang = Resolve-Tool "clang.exe" $llvmFallbackDirs
$lldLink = Resolve-Tool "lld-link.exe" $llvmFallbackDirs

$kitsRoot = "C:\Program Files (x86)\Windows Kits\10"
$sdkVersion = Get-ChildItem (Join-Path $kitsRoot "Lib") -Directory |
    Where-Object {
        (Test-Path (Join-Path $_.FullName "um\x64\kernel32.lib")) -and
        (Test-Path (Join-Path $kitsRoot "bin\$($_.Name)\x64\rc.exe"))
    } |
    Sort-Object Name -Descending |
    Select-Object -First 1 -ExpandProperty Name
if (-not $sdkVersion) { throw "Windows 10/11 SDK x64 tools/libraries not found under $kitsRoot" }

$rcExe = Join-Path $kitsRoot "bin\$sdkVersion\x64\rc.exe"
$sdkLib = Join-Path $kitsRoot "Lib\$sdkVersion\um\x64"

$buildDir = Join-Path $root "build"
New-Item -ItemType Directory -Path $buildDir -Force | Out-Null

# 1. Compile Windows resources (app + tray icons + version info)
$resFile = Join-Path $buildDir "mmb.res"
& $rcExe /nologo /fo $resFile (Join-Path $root "mmb.rc")
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

# 2. Assemble each .ll module into LLVM bitcode (.bc)
$irDir = Join-Path $root "ir"
$appModules = Get-ChildItem $irDir -Filter "*.ll" | Where-Object { $_.Name -notlike "test_*.ll" } | Sort-Object Name
$bcFiles = New-Object System.Collections.Generic.List[string]

foreach ($mod in $appModules) {
    $bcPath = Join-Path $buildDir ($mod.BaseName + ".bc")
    Write-Host ("  BC   " + $mod.Name)
    & $clang -target x86_64-pc-windows-msvc -c -emit-llvm -Oz -Wno-override-module $mod.FullName -o $bcPath
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    $bcFiles.Add($bcPath)
}

$winLibs = @(
    "kernel32.lib",
    "user32.lib",
    "gdi32.lib",
    "shell32.lib",
    "advapi32.lib",
    "dwmapi.lib",
    "shcore.lib",
    "dxva2.lib",
    "ole32.lib",
    "oleaut32.lib"
)

if ($Test) {
    $testModules = Get-ChildItem $irDir -Filter "test_*.ll" | Sort-Object Name
    $testBcFiles = New-Object System.Collections.Generic.List[string]
    foreach ($bc in $bcFiles) {
        if ([System.IO.Path]::GetFileName($bc) -ne "07_tray_main.bc") {
            $testBcFiles.Add($bc)
        }
    }
    foreach ($mod in $testModules) {
        $bcPath = Join-Path $buildDir ($mod.BaseName + ".bc")
        Write-Host ("  BC   " + $mod.Name)
        & $clang -target x86_64-pc-windows-msvc -c -emit-llvm -Oz -Wno-override-module $mod.FullName -o $bcPath
        if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
        $testBcFiles.Add($bcPath)
    }

    $testExe = Join-Path $buildDir "mmb_test.exe"
    $testArgs = @(
        "/NOLOGO",
        "/SUBSYSTEM:CONSOLE",
        "/ENTRY:mainCRTStartup",
        "/NODEFAULTLIB",
        "/OPT:REF",
        "/OPT:ICF",
        "/LIBPATH:$sdkLib",
        "/OUT:$testExe"
    ) + $testBcFiles + @($resFile) + $winLibs
    & $lldLink @testArgs
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    Write-Host "Running LLVM IR tests..." -ForegroundColor Cyan
    & $testExe
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    exit 0
}

# 3. Link all bitcode modules via LLD full LTO into native Windows PE
$outExe = Join-Path $buildDir "mmb.exe"
$linkArgs = @(
    "/NOLOGO",
    "/SUBSYSTEM:WINDOWS",
    "/ENTRY:WinMainCRTStartup",
    "/NODEFAULTLIB",
    "/OPT:REF",
    "/OPT:ICF",
    "/OPT:LLDTAILMERGE",
    "/MERGE:.rdata=.text",
    "/LIBPATH:$sdkLib",
    "/OUT:$outExe"
) + $bcFiles + @($resFile) + $winLibs

Write-Host "  LINK build\mmb.exe (LTO from .bc)"
& $lldLink @linkArgs
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

$info = Get-Item $outExe
Write-Host ("Built {0}: {1:N0} bytes ({2:N1} KB)" -f $outExe, $info.Length, ($info.Length / 1KB)) -ForegroundColor Green
