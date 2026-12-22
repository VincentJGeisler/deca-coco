# Native cassette loading

The native Quartus revision includes an 8192-byte cassette image store and a
JTAG UART transport. Supply your own `.cas` image; ROMs and software are not
included. The host rejects images exceeding the store capacity.

## Mount and load

Enumerate the programmed design with `jtagconfig -n`. The verified build has
cassette UART instance 0 and console instance 1; enumerate again after changing
the design because the vendor IP assigns instance numbers automatically.

From the repository root, mount a machine-code cassette:

```powershell
python tools/cas_server.py mount "C:/path/to/program.cas" --instance 0
```

Start the console if it is not already running:

```powershell
python tools/jtag_tcp.py --instance 1 --bind 127.0.0.1 --port 6809
```

Connect a raw TCP terminal to `127.0.0.1:6809`. In BASIC, type `CLOADM` and wait
for the filename and `OK`. Use `EXEC` only when you want to run the loaded
machine-code program. For another attempt, rewind with:

```powershell
python tools/cas_server.py rewind --instance 0
```

Other commands are `status`, `eject`, and `serve`. `serve` keeps a single JTAG
handle open and accepts interactive mount/rewind/eject/status commands. Console
and cassette processes use different instances and can run together.

## Verification and limits

Native `CLOADM` loaded the supplied 1556-byte SG4 Fire image on the physical
DECA. The ROM displayed the filename and OK, stopped the motor, and RAM at
$1000 began with the expected bytes $1A, $50, $86. The user then confirmed on
hardware that `EXEC` runs the program over HDMI and that `KEY0` resets the
computer. The loaded cassette image is not included in this repository.

BASIC `CLOAD` and disk-image loading are not yet verified. `BREAK` may not stop
a loaded machine-code program reliably. A separate keyboard translation issue
currently maps `=` to `-` and `:` to `*`; this does not affect `CLOADM` or
`EXEC`, but it prevents typing some BASIC punctuation correctly.

The CPU defaults are 56/28 clock divisors for approximately 0.893/1.786 MHz.
The earlier 28/14 defaults prevented the stock ROM cassette calibration from
completing. Cassette waveform and motor timing use the 50 MHz fabric clock.

Host tests: `python tests/test_cas.py`. RTL regressions:
`powershell -File tests/run_cas_sim.ps1 -TimeoutSeconds 180` with a configured
Questa installation/license (`-QuestaBin`, `-LicenseFile` or an existing
license environment, and `-Python` are optional overrides). Synthetic polling
tests alone do not prove native ROM loading; the native checks and the hardware
results above establish the current supported path.
