<#
.SYNOPSIS
  Specter V8 public beta (v1.0.0-v8.2-beta.2) - flash script for Windows (PowerShell 5.1+)
  Target hardware: Marauder V8 / ESP32-C5 ONLY

.DESCRIPTION
  Safety rules enforced by this script:
  - Requires esptool >= 5.1.0. Older esptool 4.x cannot drive the ESP32-C5
    and is refused, never silently used.
  - Requires the connected chip to report as an ESP32-C5.
  - Requires a detected flash size; there is NO silent "assume 8 MB"
    fallback (that bug truncated backups on the V8's 16 MB chip).
  - Saves a FULL backup of the 16 MB physical flash (16,777,216 bytes)
    before any write, verifies the backup byte count (partial reads are
    deleted) and writes a SHA-256 checksum sidecar next to it.
  - Survives flaky USB-serial adapters: the backup read automatically
    retries at halved baud rates and, if needed, falls back to a chunked
    4 MiB-block read. Any read that comes back short is discarded - a
    truncated backup is never kept, never flashed.

  - Auto-locates the bundled full-flash image (firmware\*flash-all*.bin)
  - Writes the whole 8 MB image in one pass (bootloader + partitions + app)
  - Can also restore a previous backup with -WritePath
  esptool >= 5.1.0 is installed automatically via pip if missing.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\flash_windows.ps1
  Backup current firmware, then flash with auto-detected COM port.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\flash_windows.ps1 -Port COM5
  Flash to a specific port.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\flash_windows.ps1 -BackupOnly
  Only read and save the current firmware (rollback point), no writing.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\flash_windows.ps1 -WritePath .\backups\firmware_backup_20260101_120000_ab12cd.bin
  Restore a previously saved backup.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\flash_windows.ps1 -Erase -Baud 460800 -NoBackup
  Full chip erase first, lower baud, skip the backup.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\flash_windows.ps1 -FlashSizeMB 0
  Trust the detected flash size instead of requiring 16 MB (unusual units only).
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
  [string]$Port,
  [string]$Baud = '460800',
  [string]$Offset = '0x0',
  [string]$WritePath,
  [int]$FlashSizeMB = 16,
  [switch]$Erase,
  [switch]$Yes,
  [switch]$Monitor,
  [switch]$NoBackup,
  [switch]$BackupOnly
)

$FwGlob = '*flash-all*.bin'
$BackupDir = Join-Path $PSScriptRoot 'backups'
$MinEsptoolVersion = [version]'5.1.0'   # older 4.x cannot drive the ESP32-C5
$script:Esptool = $null
$script:EsptoolVer = $null
$script:ChipOk = $false
$script:FlashSize = 0
$script:ChipFlag = 'auto'    # flipped to esp32-c5 after the probe verifies the chip
$script:ReadBaud = $null     # baud at which the backup read actually succeeded

function Info  { param($m) Write-Host "[+] $m" -ForegroundColor Green }
function Warn2 { param($m) Write-Host "[!] $m" -ForegroundColor Yellow }
function Fail  { param($m) Write-Host "[x] $m" -ForegroundColor Red }

if ($FlashSizeMB -lt 0) {
  Fail "-FlashSizeMB expects a size in MB (e.g. 16, or 0 to trust detection)."
  exit 1
}

# --- 1. target firmware -----------------------------------------------------
# Search order: folder of this script, then firmware\, then ..\firmware\
# (in -BackupOnly mode the bundled firmware file is not required)
$Target = $null
$TargetName = ''
if ($WritePath) {
  if (-not (Test-Path -LiteralPath $WritePath)) {
    Fail "Write target not found: $WritePath"
    exit 1
  }
  $Target = (Resolve-Path -LiteralPath $WritePath).Path
  $TargetName = Split-Path $Target -Leaf
} elseif (-not $BackupOnly) {
  $cands = @()
  foreach ($dir in @($PSScriptRoot, (Join-Path $PSScriptRoot 'firmware'), (Join-Path $PSScriptRoot '..\firmware'))) {
    if (Test-Path -LiteralPath $dir) {
      $cands += @(Get-ChildItem -LiteralPath $dir -Filter $FwGlob -File -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
    }
  }
  $cands = @($cands | Sort-Object -Unique)
  if ($cands.Count -eq 0) {
    Fail "No full-flash image ($FwGlob) found."
    Fail "Looked in: this folder, .\firmware\, ..\firmware\"
    Fail "Extract the full release kit and run this script from inside it."
    exit 1
  } elseif ($cands.Count -gt 1) {
    Fail "Multiple full-flash images found - pass one explicitly with -WritePath FILE:"
    foreach ($c in $cands) { Fail "  $c" }
    exit 1
  }
  $Target = $cands[0]
  $TargetName = Split-Path $Target -Leaf
}
$TargetSize = 0
if (-not $BackupOnly -and $Target) {
  $TargetSize = (Get-Item -LiteralPath $Target).Length
}
if ($BackupOnly) {
  Info "Mode: BACKUP ONLY - saving the current chip content, nothing will be written"
} elseif ($WritePath) {
  Info ("Firmware to write: {0} ({1:N0} bytes)  [restore mode]" -f $TargetName, $TargetSize)
} else {
  Info ("Firmware to write: {0} ({1:N0} bytes)" -f $TargetName, $TargetSize)
}

# --- 2. esptool (>= 5.1.0 required for the ESP32-C5) -------------------------
function Get-EsptoolVersion {
  param([string[]]$CmdWords)
  $prevEap = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    $exe = $CmdWords[0]
    $rest = @($CmdWords | Select-Object -Skip 1)
    $out = (& $exe @rest 'version' 2>&1 | Out-String)
    if ($LASTEXITCODE -ne 0) { return $null }
    $m = [regex]::Match($out, 'v?(\d+)\.(\d+)(?:\.(\d+))?')
    if (-not $m.Success) { return $null }
    $patch = if ($m.Groups[3].Value) { $m.Groups[3].Value } else { '0' }
    return [version]("{0}.{1}.{2}" -f $m.Groups[1].Value, $m.Groups[2].Value, $patch)
  } catch {
    return $null
  } finally {
    $ErrorActionPreference = $prevEap
  }
}

function Resolve-EsptoolCommand {
  $cands = New-Object System.Collections.Generic.List[object]
  foreach ($name in 'esptool', 'esptool.py') {
    $c = Get-Command $name -ErrorAction SilentlyContinue
    if ($c) { $cands.Add(@($c.Source)) }
  }
  foreach ($py in 'python', 'py') {
    $c = Get-Command $py -ErrorAction SilentlyContinue
    if ($c) { $cands.Add(@($c.Source, '-m', 'esptool')) }
  }
  foreach ($pat in @(
      (Join-Path $env:APPDATA 'Python\Python3*\Scripts\esptool.exe'),
      (Join-Path $env:LOCALAPPDATA 'Programs\Python\Python3*\Scripts\esptool.exe'))) {
    if ($pat -and (Test-Path $pat)) {
      Get-Item $pat | ForEach-Object { $cands.Add(@($_.FullName)) }
    }
  }
  foreach ($cand in $cands) {
    $v = Get-EsptoolVersion -CmdWords $cand
    if ($null -ne $v -and $v -ge $MinEsptoolVersion) {
      $script:Esptool = $cand
      $script:EsptoolVer = $v
      return
    }
  }
}

function Find-StaleEsptoolInfo {
  foreach ($name in 'esptool', 'esptool.py') {
    $c = Get-Command $name -ErrorAction SilentlyContinue
    if ($c) {
      $v = Get-EsptoolVersion -CmdWords @($c.Source)
      if ($v) { return ("{0} (version {1})" -f $c.Source, $v) }
      return ("{0} (unknown version)" -f $c.Source)
    }
  }
  return $null
}

function Install-Esptool {
  foreach ($py in 'python', 'py') {
    $c = Get-Command $py -ErrorAction SilentlyContinue
    if ($c) {
      Info "Installing esptool >= $MinEsptoolVersion with pip (this can take a minute) ..."
      & $c.Source -m pip install --upgrade "esptool>=$MinEsptoolVersion"
      return $true
    }
  }
  return $false
}

Resolve-EsptoolCommand
if (-not $script:Esptool) {
  $stale = Find-StaleEsptoolInfo
  if ($stale) {
    Fail "Found esptool: $stale - but esptool >= $MinEsptoolVersion is required for the ESP32-C5."
    Fail "Older esptool 4.x cannot drive the C5 and would mis-back-up this 16 MB board."
  } else {
    Warn2 "esptool >= $MinEsptoolVersion was not found."
  }
  $ans = Read-Host "  Try installing esptool >= $MinEsptoolVersion with pip now? [y/N]"
  if ($ans -match '^[Yy]') {
    $ok = Install-Esptool
    if (-not $ok) {
      Fail "Python was not found. Install Python 3 from python.org (tick 'Add python.exe to PATH'), then re-run."
      exit 1
    }
    Resolve-EsptoolCommand
    if (-not $script:Esptool) {
      Fail "No esptool >= $MinEsptoolVersion found after install - reopen the terminal so PATH refreshes, then re-run."
      exit 1
    }
  } else {
    Fail "esptool >= $MinEsptoolVersion is required. Install it and re-run this script."
    exit 1
  }
}
Info ("Using esptool {0}: {1}" -f $script:EsptoolVer, ($script:Esptool -join ' '))

# --- 3. serial port ---------------------------------------------------------
function Get-SerialPortList {
  $ports = @()
  $prevEap = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    Get-CimInstance -ClassName Win32_PnPEntity -ErrorAction SilentlyContinue |
      Where-Object { $_.Name -match '\(COM\d+\)' } |
      ForEach-Object {
        if ($_.Name -match '\((COM\d+)\)') {
          $ports += [PSCustomObject]@{
            Port        = $Matches[1]
            Description = ($_.Name -replace '\s*\(COM\d+\)\s*', '')
          }
        }
      }
  } catch { }
  finally { $ErrorActionPreference = $prevEap }
  if ($ports.Count -eq 0) {
    foreach ($p in [System.IO.Ports.SerialPort]::GetPortNames()) {
      $ports += [PSCustomObject]@{ Port = $p; Description = '' }
    }
  }
  return ,@($ports | Sort-Object Port -Unique)
}

if (-not $Port) {
  $ports = Get-SerialPortList
  if ($ports.Count -eq 0) {
    Fail "No COM ports found. Is the board plugged in with a DATA usb cable?"
    Warn2 "If it shows as an unknown device, install the USB-serial driver (CH340 / CP210x / FTDI - depends on the board)."
    exit 1
  } elseif ($ports.Count -eq 1) {
    $Port = $ports[0].Port
    Info ("Port: {0}  ({1})" -f $Port, $ports[0].Description)
  } else {
    Warn2 "Multiple COM ports found:"
    for ($i = 0; $i -lt $ports.Count; $i++) {
      Write-Host ("  {0}) {1,-6} {2}" -f ($i + 1), $ports[$i].Port, $ports[$i].Description)
    }
    $sel = Read-Host ("  Select port [1-{0}]" -f $ports.Count)
    if ($sel -match '^\d+$' -and [int]$sel -ge 1 -and [int]$sel -le $ports.Count) {
      $Port = $ports[[int]$sel - 1].Port
    } else {
      Fail "Invalid selection."
      exit 1
    }
  }
} else {
  Info "Port: $Port"
}

# --- 4. device probe: chip type + flash size (strict, no fallbacks) ---------
function Invoke-DeviceProbe {
  $prevEap = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    $cmd = @($script:Esptool) + @('--chip', 'auto', '--port', $Port, '--baud', $Baud, 'flash-id')
    $exe = $cmd[0]
    $rest = @($cmd | Select-Object -Skip 1)
    $out = (& $exe @rest 2>&1 | Out-String)
  } catch {
    $out = ''
  }
  finally { $ErrorActionPreference = $prevEap }
  if ($out -match 'ESP32[-_ ]?C5') { $script:ChipOk = $true }
  $m = [regex]::Match($out, 'Detected flash size:\s*(\d+)\s*(KB|MB|GB)')
  if ($m.Success) {
    $num = [int64]$m.Groups[1].Value
    switch ($m.Groups[2].Value) {
      'KB' { $script:FlashSize = $num * 1KB }
      'GB' { $script:FlashSize = $num * 1GB }
      default { $script:FlashSize = $num * 1MB }
    }
  }
}

Info "Probing device (chip type + flash size) ..."
Invoke-DeviceProbe
if (-not $script:ChipOk) {
  Fail "The connected device did not report as an ESP32-C5."
  Warn2 "These tools only support the Marauder V8. If this IS a V8 and the connection failed:"
  Warn2 "hold BOOT while connecting, try -Baud 115200, close any program using the port,"
  Warn2 "and check that esptool >= $MinEsptoolVersion is used."
  exit 1
}
if ($script:FlashSize -le 0) {
  Fail "Could not detect the flash size - refusing to guess."
  Fail "Older tooling silently assumed 8 MB here, which truncates backups on the V8's 16 MB chip."
  exit 1
}
$ExpectSize = $FlashSizeMB * 1MB
if ($FlashSizeMB -gt 0 -and $script:FlashSize -ne $ExpectSize) {
  Fail ("Chip reports {0:N0} bytes, but a Marauder V8 has 16,777,216 (16 MB)." -f $script:FlashSize)
  Warn2 "If this is intentional, re-run with -FlashSizeMB 0 to trust the detected size."
  exit 1
}
Info ("Device: ESP32-C5, flash size {0:N0} bytes" -f $script:FlashSize)
$script:ChipFlag = 'esp32-c5'   # every esptool call from here on is pinned to the C5

# --- 5. resilient full-chip read ---------------------------------------------
# The full-chip read is the step most likely to die on cheap USB-serial
# adapters (CH340/CH341: 'Corrupt data, expected 0x1000 bytes but received
# 0xffa bytes', timeouts, or the port vanishing mid-read). The strategy:
#   stage 1 - single-pass read, 2 tries at the chosen baud, then halved bauds
#   stage 2 - chunked read (4 MiB blocks) at 230400/115200, --no-stub last
# Every result is size-checked; anything short is deleted, never kept.

function Get-BaudChain {
  # BAUD, BAUD/2, ... down to 115200
  param([string]$Start)
  $chain = @()
  $b = [int]$Start
  while ($true) {
    $chain += [string]$b
    if ($b -le 115200) { break }
    $b = [math]::Floor($b / 2)
    if ($b -lt 115200) { $b = 115200 }
  }
  return ,$chain
}

function Test-PortAlive {
  try { return (@([System.IO.Ports.SerialPort]::GetPortNames()) -contains $Port) }
  catch { return $true }
}

function Invoke-EsptoolRead {
  # one read-flash invocation; returns $true on exit code 0
  param([string]$B, [string]$Addr, [string]$Size, [string]$OutFile, [string[]]$Extra = @())
  $all = @($script:Esptool) + @('--chip', $script:ChipFlag, '--port', $Port, '--baud', $B) + $Extra +
         @('read-flash', $Addr, $Size, $OutFile)
  $exe = $all[0]
  $rest = @($all | Select-Object -Skip 1)
  & $exe @rest
  return ($LASTEXITCODE -eq 0)
}

function Invoke-ChunkedRead {
  # returns 'ok', 'fail' or 'fatal' (port vanished)
  param([string]$OutFile)
  $chunk = 4194304
  $offset = 0
  $i = 0
  $parts = @()
  $leaf = Split-Path $OutFile -Leaf
  if (Test-Path -LiteralPath $OutFile) { Remove-Item -LiteralPath $OutFile -Force }
  Get-ChildItem -Path $BackupDir -Filter ($leaf + '.part*') -File -ErrorAction SilentlyContinue |
    Remove-Item -Force -ErrorAction SilentlyContinue
  while ($offset -lt $script:FlashSize) {
    $size = $script:FlashSize - $offset
    if ($size -gt $chunk) { $size = $chunk }
    $pf = "$OutFile.part$i"
    $doneChunk = $false
    $specs = @(
      @{ B = '230400'; Stub = $false },
      @{ B = '115200'; Stub = $false },
      @{ B = '115200'; Stub = $true }
    )
    foreach ($s in $specs) {
      $extra = @()
      if ($s.Stub) { $extra = @('--no-stub') }
      $desc = ''
      if ($s.Stub) { $desc = ' (ROM loader, no stub)' }
      Info ("  Chunk at 0x{0:X6} ({1:N0} bytes) - attempt at {2} baud{3} ..." -f $offset, $size, $s.B, $desc)
      if (Invoke-EsptoolRead -B $s.B -Addr ([string]$offset) -Size ([string]$size) -OutFile $pf -Extra $extra) {
        $got = 0
        if (Test-Path -LiteralPath $pf) { $got = (Get-Item -LiteralPath $pf).Length }
        if ($got -eq $size) { $doneChunk = $true; break }
        Warn2 ("  Chunk came back short ({0:N0} of {1:N0} bytes) - retrying." -f $got, $size)
      }
      if (Test-Path -LiteralPath $pf) { Remove-Item -LiteralPath $pf -Force }
      if (-not (Test-PortAlive)) { return 'fatal' }
    }
    if (-not $doneChunk) {
      Warn2 ("  Chunk at 0x{0:X6} failed after all attempts." -f $offset)
      Get-ChildItem -Path $BackupDir -Filter ($leaf + '.part*') -File -ErrorAction SilentlyContinue |
        Remove-Item -Force -ErrorAction SilentlyContinue
      return 'fail'
    }
    $parts += $pf
    $offset += $size
    $i++
  }
  Info ("  Assembling {0} chunks into the final image ..." -f $parts.Count)
  $fs = [System.IO.File]::Create($OutFile)
  try {
    foreach ($p in $parts) {
      $in = [System.IO.File]::OpenRead($p)
      try { $in.CopyTo($fs) } finally { $in.Close() }
    }
  } finally { $fs.Close() }
  Get-ChildItem -Path $BackupDir -Filter ($leaf + '.part*') -File -ErrorAction SilentlyContinue |
    Remove-Item -Force -ErrorAction SilentlyContinue
  $got = (Get-Item -LiteralPath $OutFile).Length
  if ($got -ne $script:FlashSize) { return 'fail' }
  return 'ok'
}

# --- 6. backup ---------------------------------------------------------------
function Get-RandomSuffix {
  $chars = 'abcdefghijklmnopqrstuvwxyz0123456789'
  -join (1..6 | ForEach-Object { $chars[(Get-Random -Maximum $chars.Length)] })
}

function Invoke-Backup {
  $ts = Get-Date -Format 'yyyyMMdd_HHmmss'
  if (-not (Test-Path -LiteralPath $BackupDir)) {
    New-Item -ItemType Directory -Path $BackupDir -Force | Out-Null
  }
  $bak = Join-Path $BackupDir ("firmware_backup_{0}_{1}.bin" -f $ts, (Get-RandomSuffix))
  Info ("Reading FULL flash chip ({0:N0} bytes) for backup ..." -f $script:FlashSize)
  Info "This takes several minutes - do not unplug the board."
  Info "Serial errors are retried automatically; nothing short of the full size is kept."

  $chain = Get-BaudChain -Start $Baud
  $script:ReadBaud = $null
  $ok = $false
  $fatal = $false
  $tries = 0

  # Stage 1 - single-pass reads: 2 tries at the chosen baud, then halved bauds
  for ($ci = 0; $ci -lt $chain.Count; $ci++) {
    $maxTries = 1
    if ($ci -eq 0) { $maxTries = 2 }
    for ($a = 1; $a -le $maxTries; $a++) {
      $tries++
      Warn2 ("Read attempt {0} of the full chip at {1} baud ..." -f $tries, $chain[$ci])
      if (Test-Path -LiteralPath $bak) { Remove-Item -LiteralPath $bak -Force }
      if (Invoke-EsptoolRead -B $chain[$ci] -Addr '0x0' -Size ([string]$script:FlashSize) -OutFile $bak) {
        $got = 0
        if (Test-Path -LiteralPath $bak) { $got = (Get-Item -LiteralPath $bak).Length }
        if ($got -eq $script:FlashSize) {
          $ok = $true
          $script:ReadBaud = $chain[$ci]
          break
        }
        Warn2 ("Read finished but came back short: {0:N0} of {1:N0} bytes - discarded." -f $got, $script:FlashSize)
      }
      if (Test-Path -LiteralPath $bak) { Remove-Item -LiteralPath $bak -Force }
      if (-not (Test-PortAlive)) { $fatal = $true; break }
    }
    if ($ok -or $fatal) { break }
  }

  # Stage 2 - chunked rescue read (only when single-pass reads keep failing)
  if (-not $ok -and -not $fatal) {
    Warn2 "Single-pass reads keep failing - falling back to a chunked read."
    Warn2 "(4 MiB blocks, slower baud, automatic retries - tolerates flaky USB-serial adapters.)"
    $res = Invoke-ChunkedRead -OutFile $bak
    if ($res -eq 'ok') {
      $ok = $true
      $script:ReadBaud = '230400'
    } elseif ($res -eq 'fatal') {
      $fatal = $true
    }
  }

  if ($fatal) {
    Fail "Backup FAILED: the serial port vanished mid-read (USB unplug or adapter reset)."
    Fail "Re-plug the board, wait 5 seconds, then re-run this script."
    return $null
  }
  if (-not $ok) {
    Fail "Backup FAILED - refusing to flash."
    Fail "Every read attempt came back short or corrupt, including the slower fallbacks."
    Fail "Typical causes: flaky CH340/CP2102 adapter, a long/unshielded USB cable,"
    Fail "a unpowered hub, or a front-panel USB port with noisy power."
    Fail "Try a short data cable straight into the PC, then re-run (add -Baud 115200 if needed)."
    return $null
  }

  # sanity check: ESP image magic 0xE9 at the C5 bootloader offset 0x2000
  try {
    $fs = [System.IO.File]::OpenRead($bak)
    $null = $fs.Seek(0x2000, [System.IO.SeekOrigin]::Begin)
    $magic = $fs.ReadByte()
    $fs.Close()
    if ($magic -ne 0xE9) {
      Warn2 ("Backup header check: byte @0x2000 = 0x{0:X2} (expected 0xE9)." -f $magic)
      Warn2 "The chip may be blank or contain a non-standard layout. Backup kept anyway."
    }
  } catch { }
  $hash = (Get-FileHash -LiteralPath $bak -Algorithm SHA256).Hash
  Set-Content -LiteralPath ($bak + '.sha256') -Encoding ASCII -Value ($hash + '  ' + (Split-Path $bak -Leaf))
  Info ("Backup saved: {0} ({1:N0} bytes, SHA-256 sidecar written)" -f $bak, $script:FlashSize)
  Info ("Backup read succeeded via: {0} baud" -f $script:ReadBaud)
  return $bak
}

# --- 7. confirm --------------------------------------------------------------
if (-not $BackupOnly -and -not $Yes) {
  Write-Host ""
  Write-Host "  About to flash:"
  Write-Host ("    firmware : {0} ({1:N0} bytes)" -f $TargetName, $TargetSize)
  Write-Host ("    device   : ESP32-C5 verified, flash {0:N0} bytes" -f $script:FlashSize)
  Write-Host ("    port     : {0}" -f $Port)
  Write-Host ("    baud     : {0}" -f $Baud)
  Write-Host ("    offset   : {0}  (image includes bootloader + partitions + app)" -f $Offset)
  if ($NoBackup) {
    Write-Host "    backup   : SKIPPED (-NoBackup)"
  } else {
    Write-Host ("    backup   : YES - full {0:N0}-byte chip read saved to backups\ first" -f $script:FlashSize)
  }
  if ($Erase) { Write-Host "    erase    : YES - full chip erase first" }
  $ans = Read-Host "  Continue? [y/N]"
  if ($ans -notmatch '^[Yy]') { Warn2 "Aborted."; exit 0 }
}
Write-Host ""

# --- 8. backup ---------------------------------------------------------------
$BakFile = $null
if (-not $NoBackup) {
  $BakFile = Invoke-Backup
  if (-not $BakFile) { exit 1 }
  Write-Host ""
  # If the chip read only survived at a lower baud, do not gamble the write
  # on the higher one.
  if ($script:ReadBaud -and ($script:ReadBaud -ne $Baud)) {
    Warn2 ("Serial link proved unstable at {0} baud during the backup - flashing at {1} instead." -f $Baud, $script:ReadBaud)
    $Baud = $script:ReadBaud
  }
} else {
  Warn2 "Pre-flash backup skipped (-NoBackup). No rollback point will be created."
}

# --- 9. backup-only mode exits here -----------------------------------------
if ($BackupOnly) {
  Info "Backup-only mode - nothing was written to the device."
  Write-Host "  To restore this backup later:"
  Write-Host ("    powershell -ExecutionPolicy Bypass -File .\flash_windows.ps1 -WritePath \"{0}\"" -f $BakFile)
  exit 0
}

# --- 10. flash ---------------------------------------------------------------
function Get-NextBaud {
  # next lower baud in the fallback chain, or $null when already at the floor
  param([string]$B)
  $chain = Get-BaudChain -Start $Baud
  for ($i = 0; $i -lt ($chain.Count - 1); $i++) {
    if ($chain[$i] -eq $B) { return $chain[$i + 1] }
  }
  return $null
}

if ($Erase) {
  Info "Erasing entire flash chip ..."
  $eraseOk = $false
  foreach ($b in @($Baud, (Get-NextBaud -B $Baud))) {
    if (-not $b) { continue }
    $cmd = @($script:Esptool) + @('--chip', $script:ChipFlag, '--port', $Port, '--baud', $b, 'erase-flash')
    $exe = $cmd[0]
    $rest = @($cmd | Select-Object -Skip 1)
    & $exe @rest
    if ($LASTEXITCODE -eq 0) { $eraseOk = $true; break }
    if ($b -eq $Baud) { Warn2 "Erase failed at $b baud - automatically retrying at a lower baud ..." }
  }
  if (-not $eraseOk) {
    Fail "Erase failed (a lower-baud retry was attempted automatically)."
    Warn2 "Close any program using the port, try -Baud 115200, or hold the BOOT button on the board while it tries to connect."
    exit 1
  }
}

Info ("Flashing {0} at offset {1} (takes ~2-4 minutes, do not unplug) ..." -f $TargetName, $Offset)
$flashOk = $false
foreach ($b in @($Baud, (Get-NextBaud -B $Baud))) {
  if (-not $b) { continue }
  $cmd = @($script:Esptool) + @('--chip', $script:ChipFlag, '--port', $Port, '--baud', $b, 'write-flash', $Offset, $Target)
  $exe = $cmd[0]
  $rest = @($cmd | Select-Object -Skip 1)
  & $exe @rest
  if ($LASTEXITCODE -eq 0) { $flashOk = $true; break }
  if ($b -eq $Baud) { Warn2 "Write failed at $b baud - automatically retrying at a lower baud ..." }
}

if ($flashOk) {
  Info "Flash complete - device has been reset."
  Write-Host "  Serial console: 115200 8N1"
  if ($BakFile) {
    Write-Host "  Rollback if ever needed:"
    Write-Host ("    powershell -ExecutionPolicy Bypass -File .\flash_windows.ps1 -WritePath \"{0}\"" -f $BakFile)
  }
} else {
  Fail "Flash FAILED (a lower-baud retry was attempted automatically)."
  Warn2 "Tips: hold the BOOT button until 'Connecting...' succeeds, try -Baud 115200,"
  Warn2 "use a different USB cable/port, and make sure no other program has the COM port open."
  if ($BakFile) {
    Write-Host ""
    Warn2 "To restore the backup you just made:"
    Write-Host ("    powershell -ExecutionPolicy Bypass -File .\flash_windows.ps1 -WritePath \"{0}\"" -f $BakFile)
  }
  exit 1
}

# --- 11. optional monitor ----------------------------------------------------
if ($Monitor) {
  $py = $null
  foreach ($p in 'python', 'py') {
    $c = Get-Command $p -ErrorAction SilentlyContinue
    if ($c) { $py = $c.Source; break }
  }
  if ($py) {
    Info "Opening serial monitor at 115200 baud (exit with Ctrl+]) ..."
    & $py -m serial.tools.miniterm $Port 115200
  }
}

exit 0
