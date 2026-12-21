param(
    [string]$Drive = (Join-Path $PSScriptRoot '..\basic_drive'),
    [int]$Port = 6809,
    [switch]$BridgeOnly
)

$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$quartusCommand = Get-Command quartus_pgm.exe -ErrorAction SilentlyContinue
$quartusBin = if ($quartusCommand) {
    Split-Path $quartusCommand.Source
} else {
    'C:\altera_lite\25.1std\quartus\bin64'
}
$python = 'C:\ProgramData\anaconda3\python.exe'
if (-not (Test-Path -LiteralPath $python)) {
    $python = (Get-Command python.exe -ErrorAction Stop).Source
}
$bitstream = Join-Path $repo 'quartus\output_files\deca_coco.sof'
if (-not $BridgeOnly -and -not (Test-Path -LiteralPath $bitstream)) {
    throw "Bitstream missing: $bitstream. Compile the Quartus project first."
}

# Wait for Windows to enumerate the USB-Blaster II and the MAX 10 device.
$cable = $null
for ($attempt = 0; $attempt -lt 15; $attempt++) {
    $scan = (& (Join-Path $quartusBin 'jtagconfig.exe') 2>$null) -join "`n"
    if ($scan -match '(?m)^\s*\d+\)\s+(Arrow MAX 10 DECA \[[^\r\n]+\])\s*\r?\n\s+[0-9A-Fa-f]+\s+10M50DA') {
        $cable = $Matches[1]
        break
    }
    Start-Sleep -Seconds 2
}
if (-not $cable) {
    throw 'DECA MAX 10 was not detected. Check the J10 (UB2) USB data cable and board power.'
}
Write-Host "Detected $cable"

# Release the JTAG UART only if the listener is our existing TCP bridge.
$listeners = @(Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue)
foreach ($listener in $listeners) {
    $bridgeProcess = Get-CimInstance Win32_Process -Filter "ProcessId=$($listener.OwningProcess)"
    if ($bridgeProcess.CommandLine -notmatch '(?i)tools[\\/]jtag_tcp\.py') {
        throw "TCP port $Port is occupied by another process. Choose a different -Port."
    }
    Stop-Process -Id $listener.OwningProcess
    Wait-Process -Id $listener.OwningProcess -ErrorAction SilentlyContinue
}

if (-not $BridgeOnly) {
    & (Join-Path $quartusBin 'quartus_pgm.exe') -c $cable -m jtag -o "p;$bitstream"
    if ($LASTEXITCODE -ne 0) {
        throw "Quartus programming failed (exit code $LASTEXITCODE)."
    }
}

$logDir = Join-Path $repo 'quartus\output_files'
New-Item -ItemType Directory -Force -Path $logDir | Out-Null
$bridgeScript = Join-Path $repo 'tools\jtag_tcp.py'
$drivePath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Drive)
$arguments = @(('"' + $bridgeScript + '"'), '--port', "$Port", '--drive', ('"' + $drivePath + '"'))
$log = Join-Path $logDir 'jtag_tcp.log'
$errorLog = Join-Path $logDir 'jtag_tcp.err.log'
$started = Start-Process -FilePath $python -ArgumentList $arguments -WorkingDirectory $repo `
    -WindowStyle Hidden -RedirectStandardOutput $log -RedirectStandardError $errorLog -PassThru
for ($attempt = 0; $attempt -lt 20; $attempt++) {
    Start-Sleep -Milliseconds 250
    if ($started.HasExited) {
        Get-Content -LiteralPath $errorLog -ErrorAction SilentlyContinue
        throw 'The TCP bridge exited during startup.'
    }
    if (Get-NetTCPConnection -LocalPort $Port -State Listen -OwningProcess $started.Id -ErrorAction SilentlyContinue) {
        if ((Get-Content -LiteralPath $log -ErrorAction SilentlyContinue) -match 'DECA raw TCP terminal listening') {
            Write-Host "Ready: Raw TCP 127.0.0.1:$Port"
            Write-Host "BASIC drive: $drivePath"
            exit 0
        }
    }
}
throw "The TCP bridge did not report readiness. Check $errorLog."
