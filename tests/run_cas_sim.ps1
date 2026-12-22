param(
    [string]$QuestaBin = "",
    [string]$LicenseFile = "",
    [string]$Python = "",
    [int]$TimeoutSeconds = 120,
    [string[]]$Tests = @(
        "tb_coco_cas_buffer",
        "tb_coco_cas_playback",
        "tb_coco_cas_transport",
        "tb_coco_cas_rom_poll",
        "tb_coco_cas_integration"
    )
)

$ErrorActionPreference = "Stop"
if ($TimeoutSeconds -le 0) { throw "TimeoutSeconds must be positive" }
$projectRoot = Split-Path $PSScriptRoot -Parent
$projectRootFull = [IO.Path]::GetFullPath($projectRoot)
$runRel = "sim/work/cas"
$libRel = "sim/work/cas/library"
$runDir = [IO.Path]::GetFullPath((Join-Path $projectRootFull $runRel))
$libDir = [IO.Path]::GetFullPath((Join-Path $projectRootFull $libRel))
$summaryLog = Join-Path $runDir "run_cas_sim.log"

if (-not $QuestaBin) {
    $QuestaBin = if ($env:QUESTA_BIN) { $env:QUESTA_BIN } else { "C:/altera_lite/25.1std/questa_fse/win64" }
}
if (-not (Test-Path -LiteralPath (Join-Path $QuestaBin "vsim.exe"))) {
    throw "Questa binary not found: $QuestaBin"
}
if (-not (Test-Path -LiteralPath (Join-Path $QuestaBin "vlib.exe")) -or
    -not (Test-Path -LiteralPath (Join-Path $QuestaBin "vlog.exe"))) {
    throw "Questa vlib/vlog not found in: $QuestaBin"
}
if (-not $Python) {
    $pythonCommand = Get-Command python -ErrorAction SilentlyContinue
    if (-not $pythonCommand) {
        throw "Python not found: pass -Python or add python to PATH"
    }
    $Python = $pythonCommand.Source
}
if (-not (Test-Path -LiteralPath $Python)) {
    throw "Python not found: $Python"
}
# Process-only license selection; never modify LM_LICENSE_FILE or print license contents.
if ($LicenseFile) {
    if (-not (Test-Path -LiteralPath $LicenseFile)) {
        throw "Simulator license file not found: $LicenseFile"
    }
    $env:SALT_LICENSE_SERVER = $LicenseFile
} elseif (-not $env:SALT_LICENSE_SERVER -and -not $env:LM_LICENSE_FILE) {
    throw "Simulator license not configured: pass -LicenseFile or set SALT_LICENSE_SERVER or LM_LICENSE_FILE"
}

function Format-Argument([string]$value) {
    if ($value -match '[\s"]') {
        return '"' + ($value -replace '"', '\"') + '"'
    }
    return $value
}

function Invoke-Process {
    param(
        [string]$Exe,
        [string[]]$Arguments,
        [string]$LogName
    )
    $logFile = Join-Path $runDir $LogName
    $argString = ($Arguments | ForEach-Object { Format-Argument $_ }) -join " "
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Exe
    $psi.Arguments = $argString
    $psi.WorkingDirectory = $projectRoot
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    if (-not $proc.Start()) {
        throw "Failed to start $Exe"
    }
    $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
    $stderrTask = $proc.StandardError.ReadToEndAsync()
    $start = [DateTime]::UtcNow
    $timedOut = $false
    while (-not $proc.HasExited) {
        if (([DateTime]::UtcNow - $start).TotalSeconds -gt $TimeoutSeconds) {
            $timedOut = $true
            break
        }
        Start-Sleep -Milliseconds 100
    }
    if ($timedOut) {
        try { & taskkill.exe /PID $proc.Id /T /F *> $null } catch { }
        try { if (-not $proc.HasExited) { $proc.Kill() } } catch { }
        try { $proc.WaitForExit(5000) | Out-Null } catch { }
    } else {
        $proc.WaitForExit()
    }
    $outText = ""
    $errText = ""
    try { if ($stdoutTask.Wait(5000)) { $outText = $stdoutTask.Result } } catch { }
    try { if ($stderrTask.Wait(5000)) { $errText = $stderrTask.Result } } catch { }
    $combined = $outText
    if ($errText.Length -gt 0) {
        if ($combined.Length -gt 0 -and -not $combined.EndsWith("`n")) { $combined += "`n" }
        $combined += $errText
    }
    [IO.File]::WriteAllText($logFile, $combined, [Text.Encoding]::UTF8)
    if ($timedOut) {
        throw "$LogName timed out after ${TimeoutSeconds}s; see $logFile"
    }
    return @{ ExitCode = $proc.ExitCode; Output = $combined; Log = $logFile }
}

function Assert-ProcessSuccess {
    param([hashtable]$Result, [string]$Name)
    if ($Result.ExitCode -ne 0) {
        throw "$Name failed with exit code $($Result.ExitCode); see $($Result.Log)"
    }
    if ($Result.Output -match '(?im)\*\*\s*(Error|Fatal)\b' -or
        $Result.Output -match '(?im)^FAIL:' -or
        $Result.Output -match '(?i)License checkout.*disallowed') {
        throw "$Name reported errors; see $($Result.Log)"
    }
}

function Write-Summary([string]$Message) {
    $line = "$(Get-Date -Format 'HH:mm:ss') $Message"
    Add-Content -LiteralPath $summaryLog -Value $line -Encoding UTF8
    Write-Output $line
}

$lockPath = Join-Path ([IO.Path]::GetTempPath()) "deca-coco3-questa.lock"
$lock = $null
try {
    try {
        $lock = [IO.File]::Open($lockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    } catch {
        throw "Cannot acquire exclusive Questa lock $lockPath (another simulator may be active). $($_.Exception.Message)"
    }
    $owner = [Text.Encoding]::UTF8.GetBytes((@{
        pid = $PID
        worktree = $projectRootFull
        started = [DateTime]::UtcNow.ToString("o")
    } | ConvertTo-Json -Compress))
    $lock.SetLength(0)
    $lock.Write($owner, 0, $owner.Length)
    $lock.Flush()

    New-Item -ItemType Directory -Force -Path $runDir | Out-Null
    Set-Content -LiteralPath $summaryLog -Value "CAS simulation run starting; worktree=$projectRootFull; timeout=${TimeoutSeconds}s" -Encoding UTF8
    if (Test-Path -LiteralPath $libDir) {
        $resolvedLib = [IO.Path]::GetFullPath((Resolve-Path -LiteralPath $libDir).Path)
        $projectPrefix = $projectRootFull.TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
        $runPrefix = $runDir.TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
        if (-not $resolvedLib.StartsWith($projectPrefix, [StringComparison]::OrdinalIgnoreCase) -or
            -not $resolvedLib.StartsWith($runPrefix, [StringComparison]::OrdinalIgnoreCase) -or
            $resolvedLib -ine $libDir) {
            throw "Refusing recursive removal of unexpected library path: $resolvedLib"
        }
        Remove-Item -LiteralPath $resolvedLib -Recurse -Force
    }

    $fixture = Invoke-Process -Exe $Python -Arguments @(
        "tests/cas/gen_rom_poll_fixture.py", "--out-dir", "sim/work/cas"
    ) -LogName "fixture.log"
    Assert-ProcessSuccess $fixture "fixture generator"
    foreach ($fixtureFile in @("rom_poll_image.hex", "rom_poll_params.vh")) {
        if (-not (Test-Path -LiteralPath (Join-Path $runDir $fixtureFile))) {
            throw "fixture generator did not create $fixtureFile"
        }
    }
    Write-Summary "fixture generated in sim/work/cas"

    $vlib = Invoke-Process -Exe (Join-Path $QuestaBin "vlib.exe") `
        -Arguments @($libRel) -LogName "vlib.log"
    Assert-ProcessSuccess $vlib "vlib"
    Write-Summary "vlib created $libRel"

    $sources = @(
        "rtl/coco_cas_playback.sv",
        "rtl/coco_cas_buffer.sv",
        "rtl/coco_cas_transport.sv",
        "tb/tb_coco_cas_buffer.sv",
        "tb/tb_coco_cas_playback.sv",
        "tb/tb_coco_cas_transport.sv",
        "tb/tb_coco_cas_rom_poll.sv",
        "tb/tb_coco_cas_integration.sv"
    )
    $vlogArgs = @("-sv", "-work", $libRel, "+incdir+sim/work/cas") + $sources
    $vlog = Invoke-Process -Exe (Join-Path $QuestaBin "vlog.exe") `
        -Arguments $vlogArgs -LogName "vlog.log"
    Assert-ProcessSuccess $vlog "vlog"
    Write-Summary "vlog compiled CAS RTL and benches"

    foreach ($test in $Tests) {
        $logName = "$test.log"
        Write-Summary "running $test"
        $result = Invoke-Process -Exe (Join-Path $QuestaBin "vsim.exe") `
            -Arguments @("-c", "-lib", $libRel, $test, "-do", "run -all; quit -f") `
            -LogName $logName
        Assert-ProcessSuccess $result $test
        $marker = "ALL $test TESTS PASSED"
        if (-not $result.Output.Contains($marker)) {
            throw "$test did not report marker '$marker'; see $($result.Log)"
        }
        Write-Summary "PASS: $test"
    }
    Write-Summary "ALL CAS SIMULATIONS PASSED"
} catch {
    if (Test-Path -LiteralPath $summaryLog) {
        Add-Content -LiteralPath $summaryLog -Value "$(Get-Date -Format 'HH:mm:ss') FAILED: $_" -Encoding UTF8
    }
    throw
} finally {
    if ($null -ne $lock) {
        try { $lock.Dispose() } catch { }
    }
}
