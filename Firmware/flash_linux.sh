#!/usr/bin/env bash
# ============================================================================
#  Specter V8 public beta (v1.0.0-v8.2-beta.2) - flash script for Linux/macOS
#  Target hardware: Marauder V8 / ESP32-C5 ONLY
#
#  Safety rules enforced by this script:
#  - Requires esptool >= 5.1.0. Distro esptool 4.x (e.g. Kali's esptool
#    4.7.0) cannot drive the ESP32-C5 and is refused, never silently used.
#  - Requires the connected chip to report as an ESP32-C5.
#  - Requires a detected flash size; there is NO silent "assume 8 MB"
#    fallback (that bug truncated backups on the V8's 16 MB chip).
#  - Saves a FULL backup of the 16 MB physical flash (16,777,216 bytes)
#    before any write, verifies the backup byte count (partial reads are
#    deleted) and writes a SHA-256 checksum sidecar next to it.
#  - Survives flaky USB-serial adapters: the backup read automatically
#    retries at halved baud rates and, if needed, falls back to a chunked
#    4 MiB-block read. Any read that comes back short is discarded - a
#    truncated backup is never kept, never flashed.
#
#  Usage:
#    ./flash_linux.sh                      auto-detect port, backup, flash
#    ./flash_linux.sh -p /dev/ttyUSB0      use a specific port
#    ./flash_linux.sh -r                   backup only (no flashing)
#    ./flash_linux.sh -w FILE              flash FILE instead (e.g. a backup)
#    ./flash_linux.sh -n                   skip the pre-flash backup
#    ./flash_linux.sh -e                   full chip erase before flashing
#    ./flash_linux.sh -b 230400            slower start baud (default 460800)
#    ./flash_linux.sh -s MB                expected flash size in MB
#                                          (default 16; 0 = trust detection)
#    ./flash_linux.sh -o 0x0               custom write offset (default 0x0)
#    ./flash_linux.sh -y                   skip confirmation prompt
#    ./flash_linux.sh -m                   open serial monitor after flashing
#
#  Requires: bash, python3. esptool >= 5.1.0 is installed automatically if
#  missing; older versions are refused.
# ============================================================================
set -u

FW_GLOB="*flash-all*.bin"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
BACKUP_DIR="$SCRIPT_DIR/backups"
ESPTOOL_MIN="5.1.0"
FLASH_SIZE_MB=16          # V8 physical flash: 16 MB (16,777,216 bytes)
                          # 0 = accept whatever the chip reports

PORT="" BAUD="460800" OFFSET="0x0"
TARGET="" TARGET_NAME="" TARGET_SIZE=0 WRITE_FILE=""
ERASE=0 YES=0 MONITOR=0 BACKUP=1 BACKUP_ONLY=0
BAK_FILE=""
FLASH_SIZE=0 CHIP_OK=0
CHIP_FLAG="auto"     # flipped to esp32-c5 after the probe verifies the chip
READ_BAUD_OK=""      # baud at which the backup read actually succeeded
BAUD_CHAIN=()

log()  { printf '\033[1;32m[+]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*"; }
err()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; }

usage() { sed -n '/^#  Usage:/,/^#  Requires:/p' "$0" | sed 's/^# \{0,2\}//'; exit 0; }

while getopts "p:b:o:w:s:eymnrh" opt; do
  case "$opt" in
    p) PORT="$OPTARG" ;;
    b) BAUD="$OPTARG" ;;
    o) OFFSET="$OPTARG" ;;
    w) WRITE_FILE="$OPTARG" ;;
    s) FLASH_SIZE_MB="$OPTARG" ;;
    e) ERASE=1 ;;
    y) YES=1 ;;
    m) MONITOR=1 ;;
    n) BACKUP=0 ;;
    r) BACKUP_ONLY=1 ;;
    h) usage ;;
    *) err "Unknown option. Use -h for help."; exit 1 ;;
  esac
done

if [[ ! "$FLASH_SIZE_MB" =~ ^[0-9]+$ ]]; then
  err "-s expects a flash size in MB (e.g. 16, or 0 to trust detection)."
  exit 1
fi
EXPECT_SIZE=$(( FLASH_SIZE_MB * 1048576 ))

# --- 1. target firmware -----------------------------------------------------
# Search order: folder of this script, then firmware/, then ../firmware/
# (in backup-only mode the bundled firmware file is not required)
find_bundled_fw() {
  # fills the global FW_CANDS array with matching full-flash images
  FW_CANDS=()
  local d f
  for d in "$SCRIPT_DIR" "$SCRIPT_DIR/firmware" "$SCRIPT_DIR/../firmware"; do
    for f in "$d"/$FW_GLOB; do
      [[ -f "$f" ]] && FW_CANDS+=("$f")
    done
  done
}

if [[ -n "$WRITE_FILE" ]]; then
  if [[ ! -f "$WRITE_FILE" ]]; then
    err "Write target not found: $WRITE_FILE"
    exit 1
  fi
  TARGET="$WRITE_FILE"
  TARGET_NAME="${WRITE_FILE##*/}"
elif [[ $BACKUP_ONLY -eq 0 ]]; then
  find_bundled_fw
  if [[ ${#FW_CANDS[@]} -eq 0 ]]; then
    err "No full-flash image ($FW_GLOB) found."
    err "Looked in: this folder, ./firmware/, ../firmware/"
    err "Extract the full release kit and run this script from inside it."
    exit 1
  elif [[ ${#FW_CANDS[@]} -gt 1 ]]; then
    err "Multiple full-flash images found - pass one explicitly with -w FILE:"
    for f in "${FW_CANDS[@]}"; do err "  $f"; done
    exit 1
  fi
  TARGET="${FW_CANDS[0]}"
  TARGET_NAME="${TARGET##*/}"
fi
[[ -f "$TARGET" ]] && TARGET_SIZE=$(stat -c '%s' "$TARGET")
if [[ $BACKUP_ONLY -eq 1 ]]; then
  log "Mode: BACKUP ONLY - saving the current chip content, nothing will be written"
elif [[ -n "$WRITE_FILE" ]]; then
  log "Firmware to write: $TARGET_NAME ($TARGET_SIZE bytes)  [restore mode]"
else
  log "Firmware to write: $TARGET_NAME ($TARGET_SIZE bytes)"
fi

# --- 2. esptool (>= 5.1.0 required for the ESP32-C5) -------------------------
ESPTOOL_CMD=()
ESPTOOL_VER=""

ver_ge() {  # ver_ge A B: returns true when version A >= version B
  awk -v a="${1#v}" -v b="${2#v}" 'BEGIN {
    split(a, A, "."); split(b, B, ".")
    for (i = 1; i <= 3; i++) {
      if ((A[i] + 0) > (B[i] + 0)) exit 0
      if ((A[i] + 0) < (B[i] + 0)) exit 1
    }
    exit 0
  }'
}

cand_ver() {  # cand_ver CMD... -> prints "X.Y.Z" or nothing
  local out
  out=$("$@" version 2>/dev/null || true)
  printf '%s' "$out" | grep -Eo '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -1
}

try_esptool() {  # try_esptool CMD... -> accepts the first candidate >= min
  [[ ${#ESPTOOL_CMD[@]} -gt 0 ]] && return 0
  local v
  v=$(cand_ver "$@") || true
  if [[ -n "$v" ]] && ver_ge "$v" "$ESPTOOL_MIN"; then
    ESPTOOL_CMD=("$@")
    ESPTOOL_VER="$v"
  fi
}

scan_esptool() {
  local c p
  for c in esptool esptool.py; do
    p=$(command -v "$c" 2>/dev/null || true)
    [[ -n "$p" ]] && try_esptool "$p"
  done
  for c in "$HOME/.local/bin/esptool" "$HOME/.esptool-venv/bin/esptool"; do
    [[ -x "$c" ]] && try_esptool "$c"
  done
  if python3 -c 'import esptool' >/dev/null 2>&1; then
    try_esptool python3 -m esptool
  fi
}

scan_esptool
if [[ ${#ESPTOOL_CMD[@]} -eq 0 ]]; then
  STALE=""
  for c in esptool esptool.py; do
    if command -v "$c" >/dev/null 2>&1; then
      STALE="$c ($(cand_ver "$c" 2>/dev/null || echo 'unknown version'))"
      break
    fi
  done
  if [[ -n "$STALE" ]]; then
    err "Found esptool: $STALE - but esptool >= $ESPTOOL_MIN is required for the ESP32-C5."
    err "Distro esptool 4.x (e.g. Kali's esptool 4.7.0) cannot drive the C5 and would"
    err "mis-back-up this 16 MB board. Upgrade it, or let this script install a 5.x one."
  else
    warn "esptool >= $ESPTOOL_MIN was not found."
  fi
  echo "  Install options:  pip3 install --user 'esptool>=$ESPTOOL_MIN'"
  echo "                    pipx install esptool"
  read -r -p "  Try installing esptool >= $ESPTOOL_MIN with pip3 now? [y/N] " ans
  if [[ "$ans" =~ ^[Yy]$ ]]; then
    if python3 -m pip install --user "esptool>=$ESPTOOL_MIN" 2>/dev/null \
       || python3 -m pip install --user --break-system-packages "esptool>=$ESPTOOL_MIN" 2>/dev/null; then
      export PATH="$HOME/.local/bin:$PATH"
      scan_esptool
    else
      warn "pip3 install failed (externally managed environment, or no network?)."
    fi
  fi
  if [[ ${#ESPTOOL_CMD[@]} -eq 0 ]]; then
    VENV="$HOME/.esptool-venv"
    read -r -p "  Create a dedicated venv at $VENV with esptool >= $ESPTOOL_MIN? [y/N] " ans
    if [[ "$ans" =~ ^[Yy]$ ]]; then
      if python3 -m venv "$VENV" 2>/dev/null \
         && "$VENV/bin/pip" install "esptool>=$ESPTOOL_MIN" >/dev/null 2>&1; then
        ESPTOOL_CMD=("$VENV/bin/esptool")
        ESPTOOL_VER=$(cand_ver "$VENV/bin/esptool")
      else
        err "venv setup failed. On Debian/Ubuntu: sudo apt install python3-venv python3-pip"
      fi
    fi
  fi
  [[ ${#ESPTOOL_CMD[@]} -gt 0 ]] || { err "No usable esptool >= $ESPTOOL_MIN. Install it and re-run."; exit 1; }
fi
log "Using esptool $ESPTOOL_VER: ${ESPTOOL_CMD[*]}"

# --- 3. serial port ---------------------------------------------------------
byid_for() {
  local l
  for l in /dev/serial/by-id/*; do
    [[ -e "$l" ]] || continue
    [[ "$(readlink -f "$l")" == "$1" ]] && { printf '%s' "${l##*/}"; return; }
  done
}

if [[ -z "$PORT" ]]; then
  PORTS=()
  for d in /dev/ttyUSB* /dev/ttyACM*; do [[ -e "$d" ]] && PORTS+=("$d"); done

  if [[ ${#PORTS[@]} -eq 0 ]]; then
    err "No serial ports found (/dev/ttyUSB*, /dev/ttyACM*)."
    warn "Is the board plugged in with a DATA usb cable?"
    warn "Check what appeared on plug-in:  sudo dmesg | tail -20"
    exit 1
  elif [[ ${#PORTS[@]} -eq 1 ]]; then
    PORT="${PORTS[0]}"
    n=$(byid_for "$PORT"); [[ -n "$n" ]] && n="  ($n)"
    log "Port: $PORT$n"
  else
    warn "Multiple serial ports found:"
    i=1
    for d in "${PORTS[@]}"; do
      n=$(byid_for "$d")
      echo "  $i) $d${n:+  ($n)}"
      i=$((i + 1))
    done
    read -r -p "Select port [1-${#PORTS[@]}]: " sel
    if [[ "$sel" =~ ^[0-9]+$ ]] && (( sel >= 1 && sel <= ${#PORTS[@]} )); then
      PORT="${PORTS[$((sel - 1))]}"
    else
      err "Invalid selection."; exit 1
    fi
  fi
else
  [[ -e "$PORT" ]] || { err "Port $PORT does not exist."; exit 1; }
  log "Port: $PORT"
fi

if [[ ! -r "$PORT" || ! -w "$PORT" ]]; then
  err "No permission to access $PORT."
  warn "Fix:  sudo usermod -aG dialout \"$USER\"   then log out and back in (or use sudo)."
  warn "On Ubuntu 22.04+, brltty can also grab the port:  sudo apt remove brltty"
  exit 1
fi

# --- 4. device probe: chip type + flash size (strict, no fallbacks) ---------
probe_device() {
  local out sz unit
  out=$("${ESPTOOL_CMD[@]}" --chip auto --port "$PORT" --baud "$BAUD" flash-id 2>&1 || true)
  if printf '%s' "$out" | grep -Eiq 'ESP32[-_ ]?C5'; then
    CHIP_OK=1
  fi
  sz=$(printf '%s' "$out" | sed -En 's/.*Detected flash size:[[:space:]]*([0-9]+)(KB|MB|GB).*/\1 \2/p' | tail -1)
  if [[ -n "$sz" ]]; then
    unit="${sz##* }"
    case "$unit" in
      KB) FLASH_SIZE=$(( ${sz%% *} * 1024 )) ;;
      MB) FLASH_SIZE=$(( ${sz%% *} * 1048576 )) ;;
      GB) FLASH_SIZE=$(( ${sz%% *} * 1073741824 )) ;;
    esac
  fi
}

log "Probing device (chip type + flash size) ..."
probe_device
if [[ $CHIP_OK -ne 1 ]]; then
  err "The connected device did not report as an ESP32-C5."
  err "These tools only support the Marauder V8. If this IS a V8 and the"
  err "connection itself failed: hold BOOT while connecting, try -b 115200,"
  err "close any program using the port, and check esptool >= $ESPTOOL_MIN."
  exit 1
fi
if [[ $FLASH_SIZE -le 0 ]]; then
  err "Could not detect the flash size - refusing to guess."
  err "Older tooling silently assumed 8 MB here, which truncates backups on"
  err "the V8's 16 MB chip. Upgrade esptool (>= $ESPTOOL_MIN) and retry."
  exit 1
fi
if [[ $EXPECT_SIZE -gt 0 && $FLASH_SIZE -ne $EXPECT_SIZE ]]; then
  err "Chip reports $FLASH_SIZE bytes, but a Marauder V8 has 16,777,216 (16 MB)."
  err "If this is intentional, re-run with -s 0 to trust the detected size."
  exit 1
fi
log "Device: ESP32-C5, flash size $FLASH_SIZE bytes"
CHIP_FLAG="esp32-c5"   # every esptool call from here on is pinned to the C5

# --- 5. backup ---------------------------------------------------------------
# The full-chip read is the step most likely to die on cheap USB-serial
# adapters (CH340/CH341: 'Corrupt data, expected 0x1000 bytes but received
# 0xffa bytes', timeouts, or the port vanishing mid-read). The strategy:
#   stage 1 - single-pass read, 2 tries at the chosen baud, then halved bauds
#   stage 2 - chunked read (4 MiB blocks) at 230400/115200, --no-stub last
# Every result is size-checked; anything short is deleted, never kept.
rand_suffix() {
  local s=""
  if [[ -r /dev/urandom ]]; then
    s=$(LC_ALL=C tr -dc 'a-z0-9' </dev/urandom 2>/dev/null | head -c 6)
  fi
  [[ ${#s} -eq 6 ]] || s="s$$_$(date +%M%S)"
  printf '%s' "$s"
}

build_baud_chain() {  # fills BAUD_CHAIN: BAUD, BAUD/2, ... down to 115200
  BAUD_CHAIN=()
  local b="$BAUD"
  while :; do
    BAUD_CHAIN+=("$b")
    (( b <= 115200 )) && break
    b=$(( b / 2 ))
    (( b < 115200 )) && b=115200
  done
}

port_alive() { [[ -e "$PORT" ]]; }

esptool_read_range() {  # esptool_read_range BAUD ADDR SIZE OUTFILE [--no-stub]
  local b="$1" addr="$2" sz="$3" out="$4"; shift 4
  "${ESPTOOL_CMD[@]}" --chip "$CHIP_FLAG" --port "$PORT" --baud "$b" \
    ${1+"$@"} read-flash "$addr" "$sz" "$out"
}

chunked_read() {  # chunked_read OUTFILE -> rc 0=ok 1=failed 2=port vanished
  local out="$1"
  local chunk=4194304 offset=0 i=0 ps pf sz done_chunk b extra spec crc
  local parts=()
  rm -f "$out" "$out".part*
  while (( offset < FLASH_SIZE )); do
    sz=$(( FLASH_SIZE - offset )); (( sz > chunk )) && sz=$chunk
    pf="$out.part$i"
    done_chunk=0
    for spec in "230400:" "115200:" "115200:--no-stub"; do
      b="${spec%%:*}"; extra="${spec#*:}"
      local extra_args=()
      [[ -n "$extra" ]] && extra_args=("$extra")
      log "  Chunk at 0x$(printf '%06x' "$offset") ($sz bytes) - attempt at ${b} baud${extra:+ (ROM loader, no stub)} ..."
      if esptool_read_range "$b" "$offset" "$sz" "$pf" ${extra_args[@]+"${extra_args[@]}"}; then
        ps=$(stat -c '%s' "$pf" 2>/dev/null || echo 0)
        if [[ "$ps" -eq "$sz" ]]; then done_chunk=1; break; fi
        warn "  Chunk came back short ($ps of $sz bytes) - retrying."
      fi
      rm -f "$pf"
      port_alive || return 2
    done
    if [[ $done_chunk -ne 1 ]]; then
      warn "  Chunk at 0x$(printf '%06x' "$offset") failed after all attempts."
      rm -f "$out".part*
      return 1
    fi
    parts+=("$pf")
    offset=$(( offset + sz ))
    i=$(( i + 1 ))
  done
  log "  Assembling ${#parts[@]} chunks into the final image ..."
  cat "${parts[@]}" > "$out"
  rm -f "$out".part*
  ps=$(stat -c '%s' "$out" 2>/dev/null || echo 0)
  [[ "$ps" -eq "$FLASH_SIZE" ]] || return 1
  return 0
}

do_backup() {
  local ts suf bak_name try_baud attempt max_tries rs magic crc ok fatal tries
  ts=$(date +%Y%m%d_%H%M%S)
  suf=$(rand_suffix)
  mkdir -p "$BACKUP_DIR"
  bak_name="firmware_backup_${ts}_${suf}.bin"
  BAK_FILE="$BACKUP_DIR/$bak_name"
  log "Reading FULL flash chip ($FLASH_SIZE bytes) for backup ..."
  log "This takes several minutes - do not unplug the board."
  log "Serial errors are retried automatically; nothing short of $FLASH_SIZE bytes is kept."

  build_baud_chain
  READ_BAUD_OK=""
  ok=0 fatal=0 tries=0

  # Stage 1 - single-pass reads: 2 tries at the chosen baud, then halved bauds
  for try_baud in "${BAUD_CHAIN[@]}"; do
    max_tries=1; [[ "$try_baud" == "${BAUD_CHAIN[0]}" ]] && max_tries=2
    for (( attempt=1; attempt<=max_tries; attempt++ )); do
      tries=$(( tries + 1 ))
      warn "Read attempt $tries of the full chip at ${try_baud} baud ..."
      rm -f "$BAK_FILE"
      if esptool_read_range "$try_baud" 0x0 "$FLASH_SIZE" "$BAK_FILE"; then
        rs=$(stat -c '%s' "$BAK_FILE" 2>/dev/null || echo 0)
        if [[ "$rs" -eq "$FLASH_SIZE" ]]; then
          ok=1; READ_BAUD_OK="$try_baud"; break 2
        fi
        warn "Read finished but came back short: $rs of $FLASH_SIZE bytes - discarded."
      fi
      rm -f "$BAK_FILE"
      if ! port_alive; then fatal=1; break 2; fi
    done
  done

  # Stage 2 - chunked rescue read (only when single-pass reads keep failing)
  if [[ $ok -ne 1 && $fatal -ne 1 ]]; then
    warn "Single-pass reads keep failing - falling back to a chunked read."
    warn "(4 MiB blocks, slower baud, automatic retries - tolerates flaky USB-serial adapters.)"
    chunked_read "$BAK_FILE"; crc=$?
    rm -f "$BAK_FILE".part*
    if [[ $crc -eq 0 ]]; then
      ok=1; READ_BAUD_OK="230400"
    elif [[ $crc -eq 2 ]]; then
      fatal=1
    fi
  fi

  if [[ $fatal -eq 1 ]]; then
    err "Backup FAILED: the serial port vanished mid-read (USB unplug or adapter reset)."
    err "Re-plug the board, wait 5 seconds, then re-run this script."
    return 1
  fi
  if [[ $ok -ne 1 ]]; then
    err "Backup FAILED - refusing to flash."
    err "Every read attempt came back short or corrupt, including the slower fallbacks."
    err "Typical causes: flaky CH340/CP2102 adapter, a long/unshielded USB cable,"
    err "a unpowered hub, or a front-panel USB port with noisy power."
    err "Try a short data cable straight into the PC, then re-run (add -b 115200 if needed)."
    return 1
  fi

  # sanity check: ESP image magic 0xE9 at the C5 bootloader offset 0x2000
  magic=$(od -An -tx1 -j 8192 -N 1 "$BAK_FILE" 2>/dev/null | tr -d ' \n')
  if [[ "$magic" != "e9" ]]; then
    warn "Backup header check: byte @0x2000 = 0x${magic:-??} (expected 0xE9)."
    warn "The chip may be blank or contain a non-standard layout. Backup kept anyway."
  fi
  ( cd "$BACKUP_DIR" && sha256sum -b "$bak_name" > "$bak_name.sha256" )
  log "Backup saved: $BAK_FILE ($FLASH_SIZE bytes, SHA-256 sidecar written)"
  log "Backup read succeeded via: ${READ_BAUD_OK} baud"
  return 0
}

# --- 6. confirm --------------------------------------------------------------
if [[ $BACKUP_ONLY -eq 0 && $YES -ne 1 ]]; then
  echo
  echo "  About to flash:"
  echo "    firmware : $TARGET_NAME ($TARGET_SIZE bytes)"
  echo "    device   : ESP32-C5 verified, flash $FLASH_SIZE bytes"
  echo "    port     : $PORT"
  echo "    baud     : $BAUD"
  echo "    offset   : $OFFSET  (image includes bootloader + partitions + app)"
  if [[ $BACKUP -eq 1 ]]; then
    echo "    backup   : YES - full $FLASH_SIZE-byte chip read saved to backups/ first"
  else
    echo "    backup   : SKIPPED (-n)"
  fi
  [[ $ERASE -eq 1 ]] && echo "    erase    : YES - full chip erase first"
  read -r -p "  Continue? [y/N] " ans
  [[ "$ans" =~ ^[Yy]$ ]] || { warn "Aborted."; exit 0; }
fi
echo

# --- 7. backup ---------------------------------------------------------------
BAK_HINT=""
if [[ $BACKUP -eq 1 ]]; then
  if ! do_backup; then
    exit 1
  fi
  BAK_HINT="  ./flash_linux.sh -w \"$BAK_FILE\""
  echo
  # If the chip read only survived at a lower baud, do not gamble the write
  # on the higher one - the write is verified by esptool, but a flaky line
  # just wastes time and increases the chance of a failed run.
  if [[ -n "$READ_BAUD_OK" && "$READ_BAUD_OK" != "$BAUD" ]]; then
    warn "Serial link proved unstable at $BAUD baud during the backup - flashing at $READ_BAUD_OK instead."
    BAUD="$READ_BAUD_OK"
  fi
else
  warn "Pre-flash backup skipped (-n). No rollback point will be created."
fi

# --- 8. backup-only mode exits here -----------------------------------------
if [[ $BACKUP_ONLY -eq 1 ]]; then
  log "Backup-only mode - nothing was written to the device."
  echo "  To restore this backup later:"
  echo "    $BAK_HINT"
  exit 0
fi

# --- 9. flash ----------------------------------------------------------------
build_baud_chain   # BAUD may have changed after the backup downgrade

fallback_baud() {  # prints the next baud below $1 from BAUD_CHAIN, or nothing
  local i
  for (( i=0; i<${#BAUD_CHAIN[@]}-1; i++ )); do
    [[ "${BAUD_CHAIN[i]}" == "$1" ]] && { printf '%s' "${BAUD_CHAIN[$((i+1))]}"; return; }
  done
}

if [[ $ERASE -eq 1 ]]; then
  log "Erasing entire flash chip ..."
  erase_ok=0
  for eb in "$BAUD" "$(fallback_baud "$BAUD")"; do
    [[ -z "$eb" ]] && continue
    if "${ESPTOOL_CMD[@]}" --chip "$CHIP_FLAG" --port "$PORT" --baud "$eb" erase-flash; then
      erase_ok=1; break
    fi
    [[ "$eb" == "$BAUD" ]] && warn "Erase failed at ${eb} baud - automatically retrying at a lower baud ..."
  done
  if [[ $erase_ok -ne 1 ]]; then
    err "Erase failed (also retried at a lower baud)."
    warn "Close any program using the port, try -b 115200, or hold the BOOT button on the board while it tries to connect."
    exit 1
  fi
fi

log "Flashing $TARGET_NAME at offset $OFFSET (takes ~2-4 minutes, do not unplug) ..."
flash_ok=0
for wb in "$BAUD" "$(fallback_baud "$BAUD")"; do
  [[ -z "$wb" ]] && continue
  if "${ESPTOOL_CMD[@]}" --chip "$CHIP_FLAG" --port "$PORT" --baud "$wb" write-flash "$OFFSET" "$TARGET"; then
    flash_ok=1; break
  fi
  [[ "$wb" == "$BAUD" ]] && warn "Write failed at ${wb} baud - automatically retrying at a lower baud ..."
done
if [[ $flash_ok -eq 1 ]]; then
  log "Flash complete - device has been reset."
  echo "  Serial console: 115200 8N1"
  if [[ -n "$BAK_FILE" ]]; then
    echo "  Rollback if ever needed:"
    echo "    $BAK_HINT"
  fi
  [[ $MONITOR -eq 0 ]] && echo "  Open a monitor with:  ./flash_linux.sh -m   (or: python3 -m serial.tools.miniterm $PORT 115200)"
else
  err "Flash FAILED (a lower-baud retry was attempted automatically)."
  warn "Tips: hold the BOOT button until 'Connecting...' succeeds, try -b 115200,"
  warn "use a different USB cable/port, and make sure no other program has the port open."
  if [[ -n "$BAK_FILE" ]]; then
    echo
    warn "To restore the backup you just made:"
    echo "    $BAK_HINT"
  fi
  exit 1
fi

# --- 10. optional monitor ----------------------------------------------------
if [[ $MONITOR -eq 1 ]]; then
  log "Opening serial monitor at 115200 baud (exit with Ctrl+]) ..."
  python3 -m serial.tools.miniterm "$PORT" 115200
fi

exit 0
