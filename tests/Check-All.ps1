<#
.SYNOPSIS
  Runs every check in the repo, so one command says whether a change broke something:
  ShellCheck on the TV scripts (if installed), a parse of every PowerShell script, the Wallhaven Shuffle service,
  Windows app and TV plugin tests. With -Device, also the TV's own self-check (read-only) and, with -Behaviour,
  the on-TV behaviour checks (they use the screen: only while the TV is idle on the home screen).

.EXAMPLE  .\tests\Check-All.ps1
.EXAMPLE  .\tests\Check-All.ps1 -Device <tv-ip>:5555 -Behaviour
#>
param([string]$Device, [switch]$Behaviour)
$ErrorActionPreference = 'Continue'
$root = Split-Path -Parent $PSScriptRoot
$failed = @()
function Step($name, [scriptblock]$run) {
    Write-Host "== $name" -ForegroundColor Cyan
    & $run
    if ($LASTEXITCODE -ne 0) { $script:failed += $name; Write-Host "   FAILED ($name)" -ForegroundColor Red }
}

$sc = Get-Command shellcheck -ErrorAction SilentlyContinue
if ($sc) {
    $sh = @(git -C $root ls-files '*.sh' | ForEach-Object { Join-Path $root $_ })
    Step 'ShellCheck (TV scripts, mksh)' { & $sc.Source -s ksh -S warning $sh; if ($LASTEXITCODE -eq 0) { Write-Host "   clean ($($sh.Count) scripts)" } }
} else { Write-Host '== ShellCheck not installed: skipped (pip install shellcheck-py)' -ForegroundColor Yellow }

Step 'PowerShell parse' {
    $bad = 0
    Get-ChildItem -Recurse -Include *.ps1, *.psm1 -Path (Join-Path $root 'setup'), (Join-Path $root 'scripts'), (Join-Path $root 'tests') | ForEach-Object {
        $e = $null; [void][System.Management.Automation.Language.Parser]::ParseFile($_.FullName, [ref]$null, [ref]$e)
        if ($e.Count) { $bad++; Write-Host "   $($_.Name): $($e[0].Message)" }
    }
    $global:LASTEXITCODE = $bad
}
$whs = Join-Path $root 'scripts\wallhaven-shuffle'
Step 'Wallhaven service tests' { Push-Location $whs; node --test test/sync.test.mjs 2>&1 | Select-Object -Last 3; Pop-Location }
Step 'Windows app tests' { powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $whs 'windows\build.ps1') -Test 2>&1 | Select-Object -Last 2 }
Step 'TV plugin tests' { powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $whs 'projectivy-plugin\build.ps1') -Test 2>&1 | Select-Object -Last 2 }

if ($Device) {
    $adb = (Get-Command adb -ErrorAction Stop).Source
    Step 'TV self-check (read-only)' {
        & $adb -s $Device push (Join-Path $root 'scripts\device\tv-check.sh') /data/local/tmp/tv-check.sh | Out-Null
        & $adb -s $Device shell sh /data/local/tmp/tv-check.sh
    }
    if ($Behaviour) {
        Step 'TV behaviour (uses the screen)' {
            & $adb -s $Device push (Join-Path $root 'tests\tv-behaviour.sh') /data/local/tmp/tv-behaviour.sh | Out-Null
            & $adb -s $Device shell 'sh /data/local/tmp/tv-behaviour.sh; r=$?; rm -f /data/local/tmp/tv-behaviour.sh; exit $r'
        }
    }
}

if ($failed.Count) { Write-Host "`nFAILED: $($failed -join ', ')" -ForegroundColor Red; exit 1 }
Write-Host "`nALL PASSED" -ForegroundColor Green
