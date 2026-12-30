# ==========================================
# CONFIGURATION
# ==========================================
$repoDir    = "$(pwd)"
$configRoot = [System.IO.Path]::GetFullPath($repoDir)

$ZMK_ROOT   = $null
$cand       = $configRoot
while ($true) {
    $p  = [System.IO.Path]::GetDirectoryName($cand)
    if ($p -eq $cand) { break }
    $zm = [System.IO.Path]::Combine($p, 'zmk')
    if (Test-Path "$zm\.venv\Scripts\Activate.ps1") {
        $ZMK_ROOT = (Get-Item $zm).FullName
        break
    }
    $cand = $p
}
$ZMK_DIR      = "$ZMK_ROOT\app"
$CONFIG_DIR   = [System.IO.Path]::Combine($configRoot, 'config')
$OUTPUT_DIR   = [System.IO.Path]::Combine($configRoot, 'build_artifacts')
$YAML_FILE    = [System.IO.Path]::Combine($configRoot, 'build.yaml')

# Build ALL_MODULES: config root + sibling module dirs from config/west.yml projects
# (project name = sibling folder name; skip 'zmk' since it is already ZMK_ROOT)
$parentDir  = [System.IO.Path]::GetDirectoryName($configRoot)
$ALL_MODULES= "$([System.IO.Path]::GetFullPath($configRoot))"
$WEST_YML   = [System.IO.Path]::Combine($CONFIG_DIR, 'west.yml')
if (Test-Path $WEST_YML) {
    $westText = Get-Content $WEST_YML -Raw
    if ($westText -match '(?ms)^\s*projects:\s*\n(.*?)(?=^\S|\z)') {
        $projBlock = $matches[1]
        foreach ($pm in [regex]::Matches($projBlock, '(?m)^\s*-\s*name:\s*([^\r\n]+)')) {
            $m = $pm.Groups[1].Value.Trim().Trim('"').Trim("'")
            if (-not $m -or $m -eq 'zmk') { continue }
            $mpath = [System.IO.Path]::Combine($parentDir, $m)
            if (Test-Path $mpath) { $ALL_MODULES += ";$((Get-Item $mpath).FullName)" } else { $ALL_MODULES += ";$mpath" }
        }
    }
} else {
    Write-Host "WARNING: west.yml not found at $WEST_YML; modules not discovered" -ForegroundColor Yellow
}

Write-Host "======================================================="
Write-Host "  ZMK Parallel Builder "
Write-Host "======================================================="

if (-not (Test-Path $YAML_FILE)) {
    Write-Host "ERROR: build.yaml not found at $YAML_FILE" -ForegroundColor Red
    Exit
}

if (-not (Test-Path $OUTPUT_DIR)) {
    New-Item -ItemType Directory -Path $OUTPUT_DIR -Force | Out-Null
}

# ==========================================
# VIRTUAL ENVIRONMENT ACTIVATION
# ==========================================
Write-Host "[1/3] Activating Python Virtual Environment..." -ForegroundColor Cyan
$VENV_ACTIVATE = "$ZMK_ROOT\.venv\Scripts\Activate.ps1"

if (Test-Path $VENV_ACTIVATE) {
    . $VENV_ACTIVATE
    Write-Host "Virtual environment activated successfully." -ForegroundColor Green
} else {
    Write-Host "ERROR: Virtual environment not found at $ZMK_ROOT\.venv" -ForegroundColor Red
    Write-Host "Please check your ZMK_ROOT variable path configuration."
    Exit
}

Write-Host ""
Write-Host "[2/3] Spawning background compilation tasks..." -ForegroundColor Cyan
Write-Host "-------------------------------------------------------" -ForegroundColor Cyan

$yaml = Get-Content $YAML_FILE -Raw
$blocks = $yaml -split '(?m)^\s*-\s*'
$jobs = @()
$widePtpProbe = $env:SWEPT_PTP_USB_PROBE -eq 'wide'
$buildPtpProbe = $widePtpProbe -or $env:SWEPT_PTP_USB_PROBE -eq '1'

foreach ($block in $blocks) {
    if ([string]::IsNullOrWhiteSpace($block) -or $block -notmatch 'board:') { continue }
    if ($block -match '\[|\]|\{|\}') { continue }

    $board = $null
    $shield = ""
    $artifactName = $null
    $snippet = $null

    if ($block -match 'board:\s*([^\r\n]+)') {
        $board = $matches[1].Trim('"').Trim("'").Trim()
    }
    if ($block -match 'shield:\s*([^\r\n]+)') {
        $shield = $matches[1].Trim('"').Trim("'").Trim()
    }
    if ($block -match 'artifact-name:\s*([^\r\n]+)') {
        $artifactName = $matches[1].Trim('"').Trim("'").Trim()
    }

    if ($block -match 'snippet:\s*([^\r\n]+)') {
        $snippet = $matches[1].Trim('"').Trim("'").Trim()
    }

    if (-not $board) { continue }
    if ($buildPtpProbe -and $shield -notmatch '(^|\s)swept_dongle(\s|$)') { continue }

    $safeBoardName  = $board.Replace("/", "_").Replace("\", "_")
    $safeShieldName = $shield.Replace(" ", "_")

    if ($artifactName) {
        $fileName = $artifactName + ".uf2"
    } elseif ($shield) {
        $fileName = $safeShieldName + "_" + $safeBoardName + ".uf2"
    } else {
        $fileName = $safeBoardName + ".uf2"
    }

    if ($buildPtpProbe) {
        $snippet = 'ptp-usb-probe'
        $fileName = if ($widePtpProbe) { 'dongle-ptp-usb-probe-wide.uf2' } else { 'dongle-ptp-usb-probe.uf2' }
    }

    $displayName = if ($shield) { "$shield ($board)" } else { $board }
    Write-Host "[Spawned] Build for $displayName" -ForegroundColor Yellow

    $uniqueBuildDir = if ($shield) { "build/${safeShieldName}_${safeBoardName}" } else { "build/$safeBoardName" }
    if ($buildPtpProbe) { $uniqueBuildDir += '_ptp_usb_probe' }
    # The wide variant is a synthetic USB geometry test, separate from the TPS43 profile.
    $probeGeometryArg = ''
    if ($widePtpProbe) {
        $uniqueBuildDir += '_wide'
        $probeGeometryArg = '-DDTS_EXTRA_CPPFLAGS=-DSWEPT_PTP_PROBE_WIDTH=700'
    }
    $shieldArg = if ($shield) { "-DSHIELD='$shield'" } else { "" }

    $snippetArg = if ($snippet) { "-S '$snippet'" } else { "" }

    # Script block modifications: We redirect 2>&1 (error streams) into variables inside the job
    # and return a structured object carrying success/fail state and the raw compilation log log.
    $sb = "Set-Location '$ZMK_DIR'; `$log = west build -d '$uniqueBuildDir' -p always -b '$board' $snippetArg -- $shieldArg $probeGeometryArg -DZMK_CONFIG='$CONFIG_DIR' -DSHIELD_DIRS='$CONFIG_DIR' -DZMK_EXTRA_MODULES='$ALL_MODULES' 2>&1; if (`$LASTEXITCODE -eq 0) { Copy-Item '$uniqueBuildDir/zephyr/zmk.uf2' '$OUTPUT_DIR\$fileName' -Force; return [PSCustomObject]@{ Status='SUCCESS'; Display='$displayName'; File='$fileName'; Log='' } } else { return [PSCustomObject]@{ Status='FAILED'; Display='$displayName'; File='$fileName'; Log=(`$log | Out-String) } }"
    $scriptBlock = [scriptblock]::Create($sb)

    $jobs += Start-Job -ScriptBlock $scriptBlock
}

if ($jobs.Count -eq 0) {
    Write-Host "No valid build targets found in build.yaml" -ForegroundColor Red
} else {
    Write-Host "`n[3/3] Waiting for compilation to finish..." -ForegroundColor Cyan

    # Hide the live background output streams entirely while waiting
    $results = $jobs | Wait-Job | Receive-Job

    Write-Host "`n================ BUILD RESULTS ================" -ForegroundColor Cyan
    foreach ($res in $results) {
        if ($res.Status -eq "SUCCESS") {
            Write-Host "SUCCESS: Generated $($res.File)" -ForegroundColor Green
        } else {
            Write-Host "FAILED: $($res.Display)" -ForegroundColor Red
            Write-Host "------------------- ERROR LOG -------------------" -ForegroundColor DarkRed
            Write-Host $res.Log -ForegroundColor DarkGray
            Write-Host "-------------------------------------------------" -ForegroundColor DarkRed
        }
    }
}