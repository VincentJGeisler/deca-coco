param(
    [string]$QuestaBin = "C:/altera_lite/25.1std/questa_fse/win64",
    [string]$QuartusRoot = "C:/altera_lite/25.1std/quartus",
    [switch]$SkipBoot
)
$ErrorActionPreference = "Stop"
$projectRoot = Split-Path $PSScriptRoot -Parent
$simPath = Join-Path $projectRoot "sim/work/native_tests"
New-Item -ItemType Directory -Force -Path $simPath | Out-Null
$lockPath = Join-Path ([IO.Path]::GetTempPath()) "deca-coco3-questa.lock"
$lock = [IO.File]::Open($lockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
$owner = [Text.Encoding]::UTF8.GetBytes((@{pid=$PID;worktree=$projectRoot;started=[DateTime]::UtcNow.ToString("o")} | ConvertTo-Json -Compress))
$lock.SetLength(0); $lock.Write($owner,0,$owner.Length); $lock.Flush()
function Invoke-Questa([string]$tool,[string[]]$toolArgs,[string]$logName) {
    & (Join-Path $QuestaBin ($tool + ".exe")) @toolArgs 2>&1 | Out-File -Encoding utf8 (Join-Path $simPath $logName)
    if($LASTEXITCODE -ne 0){ throw "$tool failed; see $simPath/$logName" }
}
Push-Location $projectRoot
try {
    Invoke-Questa "vlib" @("sim/work/native_tests/library") "vlib.log"
    $sources = @("$QuartusRoot/eda/sim_lib/altera_mf.v", "$QuartusRoot/eda/sim_lib/220model.v",
        "sim/altera_avalon_jtag_uart.sv", "rtl/coco_wd1793.sv", "rtl/coco_fdc.sv", "rtl/coco_gime.sv",
        "rtl/coco_pia.sv", "rtl/coco_keyboard.sv", "rtl/coco_serial_bridge.sv", "rtl/coco_native_video.sv", "rtl/coco_native.sv",
        "sim/tb_coco_pia_cart.sv", "sim/tb_coco_serial_cursor.sv", "sim/tb_coco_text_fetch.sv", "sim/tb_native_cpu_boot.sv", "sim/tb_native_divider_regression.sv")
    Invoke-Questa "vlog" (@("-work","sim/work/native_tests/library") + $sources) "compile.log"
    Invoke-Questa "vcom" @("-work","sim/work/native_tests/library","third_party/CoCo3_MiSTer/rtl/CPU09/cpu09l_128a.vhd",
        "third_party/AtomGodilVideo/src/MC6847/mc6847_ntsc.vhd") "vcom.log"
    $cases = @(
        @("tb_native_divider_regression","DIVIDER_REGRESSION_PASS"),
        @("tb_pia_cart","PIA_CART_EDGE_TEST_PASS"),
        @("tb_coco_text_fetch","COCO_TEXT_FETCH_PASS"),
        @("tb_coco_serial_cursor","SERIAL_CURSOR_FILTER_PASS"))
    if(!$SkipBoot){ $cases += ,@("tb_native_cpu_boot","NATIVE_CPU_BOOT_PASS") }
    foreach($case in $cases){
        Invoke-Questa "vsim" @("-c","-lic_noqueue","-lib","sim/work/native_tests/library",$case[0],"-do","run -all; quit -f") ($case[0]+".log")
        $result = Get-Content (Join-Path $simPath ($case[0]+".log")) -Raw
        if($result -notmatch $case[1] -or $result -match "\*\* (Fatal|Error):"){ throw "$($case[0]) failed; see $simPath" }
        Write-Output $case[1]
    }
} finally {
    Pop-Location
    $lock.Dispose()
}
