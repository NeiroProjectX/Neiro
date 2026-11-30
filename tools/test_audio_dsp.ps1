param(
    [string]$Compiler,
    [ValidateSet('none', 'undefined')]
    [string]$Sanitizer = 'none'
)

$ErrorActionPreference = 'Stop'
$repoDirectory = Split-Path -Parent $PSScriptRoot
$buildDirectory = Join-Path $repoDirectory 'build/audio-dsp'
$compilerArguments = @()

if (-not $Compiler) {
    $localZig = Join-Path $repoDirectory 'build/audio-tools/ziglang/zig.exe'
    if (Test-Path -LiteralPath $localZig) {
        $Compiler = $localZig
    } else {
        $clangCommand = Get-Command clang -ErrorAction SilentlyContinue
        if (-not $clangCommand) {
            throw 'Provide -Compiler with a C11 compiler, or make clang available. This script does not install tools.'
        }
        $Compiler = $clangCommand.Source
    }
}
if ([System.IO.Path]::GetFileNameWithoutExtension($Compiler) -eq 'zig') {
    $compilerArguments += 'cc'
}

$compilerArguments += @('-std=c11', '-Wall', '-Wextra', '-Werror', '-O2')
if ($Sanitizer -ne 'none') {
    $compilerArguments += @('-g', "-fsanitize=$Sanitizer", '-fno-sanitize-recover=all')
}
$null = New-Item -ItemType Directory -Path $buildDirectory -Force
$executable = Join-Path $buildDirectory 'audio_dsp_tests.exe'
$compilerArguments += @(
    (Join-Path $repoDirectory 'NeiroApp/Sources/Services/AudioDSPCore.c'),
    (Join-Path $repoDirectory 'tools/audio_dsp_tests.c'),
    '-o', $executable
)

Write-Output 'Testing the portable coefficient/state verification backend. This does not validate Apple Accelerate or MTAudioProcessingTap.'
& $Compiler @compilerArguments
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
& $executable
exit $LASTEXITCODE
