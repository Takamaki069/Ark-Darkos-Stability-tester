#!/bin/bash
# Stability Tester by AnubisWithCoffee
# 10-minute CPU and RAM stability tests

if grep -q $'\r' "$0" 2>/dev/null; then
  sed -i 's/\r$//' "$0" 2>/dev/null
  exec bash "$0" "$@"
fi
chmod +x "$0" 2>/dev/null

ESUDO="sudo"
CUR_TTY="/dev/tty0"
[ ! -w "$CUR_TTY" ] && CUR_TTY="/dev/tty1"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG_FILE="$SCRIPT_DIR/stability_error.log"
DURATION=600 # 10 minutes in seconds

if [ "$EUID" -ne 0 ]; then
  exec $ESUDO bash "$0" "$@"
fi

export TERM=linux
export LC_ALL=C
$ESUDO chmod 666 "$CUR_TTY" 2>/dev/null
printf "\033c" > "$CUR_TTY"

cleanup() {
  pkill -P $$ 2>/dev/null
  killall -9 sha256sum memtester 2>/dev/null
  printf "\033[0m\033c" > "$CUR_TTY" 2>/dev/null
  $ESUDO systemctl restart oga_events >/dev/null 2>&1 &
}
trap cleanup EXIT

USE_DIALOG=0

get_temp() {
  if [ -f /sys/class/thermal/thermal_zone0/temp ]; then
    awk '{printf "%.1f°C", $1/1000}' /sys/class/thermal/thermal_zone0/temp
  else
    echo "N/A"
  fi
}

get_cpu_clock() {
  local f=""
  for candidate in \
    /sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq \
    /sys/devices/system/cpu/cpu0/cpufreq/cpuinfo_cur_freq
  do
    if [ -r "$candidate" ]; then
      f="$candidate"
      break
    fi
  done
  if [ -n "$f" ]; then
    awk '{printf "%d MHz", ($1 + 500) / 1000}' "$f" 2>/dev/null || echo "N/A"
  else
    echo "N/A"
  fi
}

get_ram_clock() {
  local f=""
  for candidate in \
    /sys/class/devfreq/dmc/cur_freq \
    /sys/class/devfreq/*dmc*/cur_freq \
    /sys/class/devfreq/*ddr*/cur_freq \
    /sys/devices/platform/*dmc*/devfreq/*/cur_freq
  do
    if [ -r "$candidate" ]; then
      f="$candidate"
      break
    fi
  done
  if [ -n "$f" ]; then
    awk '{val=$1; if (val > 10000000) printf "%d MHz", (val + 500000) / 1000000; else printf "%d MHz", (val + 500) / 1000}' "$f" 2>/dev/null || echo "N/A"
  else
    echo "N/A"
  fi
}

check_kernel_errors() {
  dmesg | tail -n 50 | grep -iE "gpu fault|mali.*error|oom-killer|segfault|kernel panic|unable to handle kernel|hardware error|rcu_sched"
}

wait_for_continue() {
  if command -v python3 >/dev/null 2>&1; then
    export LOG_FILE
    python3 -c '
import glob, select, struct, sys

FMT = "16sHHi"
SZ = struct.calcsize(FMT)
EV_KEY = 1
EV_ABS = 3

devs = []
for p in sorted(glob.glob("/dev/input/event*")):
    try:
        devs.append(open(p, "rb"))
    except OSError:
        pass

if not devs:
    sys.exit(0)

while True:
    r, _, _ = select.select(devs, [], [], 0.2)
    for f in r:
        try:
            data = f.read(SZ)
        except OSError:
            continue
        while len(data) == SZ:
            _, t, c, v = struct.unpack(FMT, data)
            if t == EV_KEY and v == 1 and c in (304, 305, 307, 308, 314, 315, 28, 96):
                sys.exit(0)
            if t == EV_ABS and c == 17 and v != 0:
                sys.exit(0)
            try:
                data = f.read(SZ)
            except OSError:
                break
' 2>/dev/null || sleep 4
  else
    read -t 5 -r _ <"$CUR_TTY" 2>/dev/null || sleep 4
  fi
}

confirm_risk_disclaimer() {
  local TEST_LABEL="$1"
  local RED=$'\033[31m\033[1m'
  local RESET=$'\033[0m'

  printf "\033c" > "$CUR_TTY" 2>/dev/null || true
  {
    echo "=========================================="
    echo "   Stability Tester by AnubisWithCoffee"
    echo "   DISCLAIMER: $TEST_LABEL"
    echo "=========================================="
    echo ""
    printf "%b\n" "${RED}This stress tests your hardware, though highly unlikely to lead to hardware damage, run at your own risk!${RESET}"
    echo ""
    echo "  Press A to confirm and start"
    echo "  Press B to cancel and exit to menu"
  } > "$CUR_TTY"

  local rc=0
  if command -v python3 >/dev/null 2>&1; then
    export LOG_FILE
    python3 -c '
import fcntl, glob, os, select, struct, sys

FMT = "16sHHi"
SZ = struct.calcsize(FMT)
EV_KEY = 1
LOG_PATH = os.environ.get("LOG_FILE", "stability_error.log")

devs = []
for p in sorted(glob.glob("/dev/input/event*")):
    try:
        fd = os.open(p, os.O_RDONLY | os.O_NONBLOCK)
        # Drain any stale events left over from menu selection
        while True:
            try:
                chunk = os.read(fd, SZ * 32)
                if not chunk:
                    break
            except BlockingIOError:
                break
            except OSError:
                break
        flags = fcntl.fcntl(fd, fcntl.F_GETFL)
        fcntl.fcntl(fd, fcntl.F_SETFL, flags & ~os.O_NONBLOCK)
        devs.append((p, os.fdopen(fd, "rb", buffering=0)))
    except OSError:
        pass

if not devs:
    sys.exit(0)

fobjs = [f for _, f in devs]
path_by_fileno = {f.fileno(): p for p, f in devs}

while True:
    r, _, _ = select.select(fobjs, [], [], 0.2)
    for f in r:
        try:
            data = f.read(SZ)
        except OSError:
            continue
        while len(data) == SZ:
            _, t, c, v = struct.unpack(FMT, data)
            if t == EV_KEY and v in (1, 2):
                try:
                    with open(LOG_PATH, "a") as lf:
                        lf.write(f"[INPUT DEBUG] dev={path_by_fileno.get(f.fileno())} type={t} code={c} val={v}\n")
                except OSError:
                    pass
                # On R36S/dArkOSen, physical A often maps to 305 (BTN_EAST) and B to 304 (BTN_SOUTH) or 306/307/308
                if c in (304, 315, 28, 96):
                    sys.exit(1)
                if c in (305, 306, 307, 308, 314):
                    sys.exit(0)
            try:
                data = f.read(SZ)
            except OSError:
                break
' 2>/dev/null
    rc=$?
  else
    local key=""
    IFS= read -rsn1 key <"$CUR_TTY" 2>/dev/null || rc=0
    case "$key" in
      b|B) rc=1 ;;
      *) rc=0 ;;
    esac
  fi

  if [ "$rc" -eq 0 ]; then
    return 0
  else
    return 1
  fi
}

show_message() {
  local TITLE="$1"
  local BODY="$2"
  printf "\033c" > "$CUR_TTY" 2>/dev/null || true
  {
    echo "=========================================="
    echo "   Stability Tester by AnubisWithCoffee"
    echo "   $TITLE"
    echo "=========================================="
    echo -e "\n$BODY\n"
    echo "Press A / B / Start to continue..."
  } >"$CUR_TTY"
  wait_for_continue
}

run_countdown_monitor() {
  local TEST_NAME="$1"
  local STRESS_PIDS="$2"
  local MONITOR_MODE="$3"
  local START_TIME
  local END_TIME
  local STATUS="PASS"
  local FAIL_REASON=""

  START_TIME=$(date +%s)
  END_TIME=$((START_TIME + DURATION))

  echo "[$TEST_NAME START] $(date) PIDs:$STRESS_PIDS" >> "$LOG_FILE"
  dmesg -C 2>/dev/null || true

  while true; do
    local NOW
    local REMAINING
    NOW=$(date +%s)
    REMAINING=$((END_TIME - NOW))

    if [ "$REMAINING" -le 0 ]; then
      break
    fi

    for pid in $STRESS_PIDS; do
      if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
        STATUS="FAIL"
        FAIL_REASON="Stress worker process stopped early (PID $pid)."
        break 2
      fi
    done

    local KERR
    KERR=$(check_kernel_errors 2>/dev/null || true)
    if [ -n "$KERR" ]; then
      STATUS="FAIL"
      FAIL_REASON="Kernel/Hardware fault: $KERR"
      break
    fi

    local ELAPSED=$((DURATION - REMAINING))
    local PCT=$(( (ELAPSED * 100) / DURATION ))
    local MINS=$((REMAINING / 60))
    local SECS=$((REMAINING % 60))
    local TIME_STR
    local TEMP
    TIME_STR=$(printf "%02d:%02d" "$MINS" "$SECS")
    TEMP=$(get_temp)

    local CLOCK_LINES=""
    case "$MONITOR_MODE" in
      cpu)
        CLOCK_LINES="  CPU Clock      : $(get_cpu_clock)"
        ;;
      ram)
        CLOCK_LINES="  RAM Clock      : $(get_ram_clock)"
        ;;
    esac

    printf "\033c" > "$CUR_TTY" 2>/dev/null || true
    {
      echo "=========================================="
      echo "   Stability Tester by AnubisWithCoffee"
      echo "   TESTING: $TEST_NAME"
      echo "=========================================="
      echo ""
      echo "  Time Remaining : $TIME_STR"
      echo "  Progress       : $PCT%"
      echo "  SoC Temp       : $TEMP"
      printf "%s\n" "$CLOCK_LINES"
      echo ""
      echo "  10-minute test in progress..."
    } > "$CUR_TTY"

    sleep 1
  done

  for pid in $STRESS_PIDS; do
    [ -n "$pid" ] && kill -9 "$pid" 2>/dev/null || true
  done
  wait 2>/dev/null || true

  local FINAL_TEMP
  FINAL_TEMP=$(get_temp)
  if [ "$STATUS" = "PASS" ]; then
    echo "[$TEST_NAME PASS] $(date) Temp:$FINAL_TEMP" >> "$LOG_FILE"
    show_message "RESULT: PASS" "[ PASS ] $TEST_NAME Completed!\n\nDuration: 10 Minutes\nFinal Temp: $FINAL_TEMP\nErrors: 0 detected"
  else
    echo "[$TEST_NAME FAIL] $(date): $FAIL_REASON" >> "$LOG_FILE"
    show_message "RESULT: FAIL" "[ FAIL ] $TEST_NAME Failed!\n\nReason:\n$FAIL_REASON\n\nFinal Temp: $FINAL_TEMP\nSaved to: stability_error.log"
  fi
}

start_cpu_workers() {
  local out=""
  for _ in 1 2 3 4; do
    ( while true; do dd if=/dev/zero bs=1M count=64 2>/dev/null | sha256sum >/dev/null; done ) &
    out="$out $!"
  done
  printf "%s" "$out"
}

start_ram_workers() {
  if command -v memtester >/dev/null 2>&1; then
    ( while true; do memtester 256M 1 >/dev/null 2>&1 || exit 1; done ) &
    printf "%s" "$!"
    return 0
  elif command -v python3 >/dev/null 2>&1; then
    export LOG_FILE
    python3 -c '
import sys
size = 256 * 1024 * 1024
buf = bytearray(size)
while True:
    for pattern in (0xAA, 0x55, 0xFF, 0x00):
        buf[:] = bytes([pattern]) * size
        if buf[0] != pattern or buf[-1] != pattern or buf[size//2] != pattern:
            sys.exit(1)
' >/dev/null 2>&1 &
    printf "%s" "$!"
    return 0
  else
    echo "[RAM ERROR] $(date): Neither memtester nor python3 found." >> "$LOG_FILE"
    return 1
  fi
}

test_cpu() {
  if ! confirm_risk_disclaimer "CPU Stability Test"; then
    return 0
  fi
  local PIDS
  PIDS=$(start_cpu_workers)
  run_countdown_monitor "CPU (4 Cores)" "$PIDS" "cpu"
  return 0
}

test_ram() {
  if ! confirm_risk_disclaimer "RAM Stability Test"; then
    return 0
  fi
  local PIDS
  if ! PIDS=$(start_ram_workers); then
    show_message "ERROR" "Neither memtester nor python3 was found."
    return 0
  fi
  run_countdown_monitor "RAM (Memory)" "$PIDS" "ram"
  return 0
}

prompt_menu_choice() {
  local SELECTED="$1"
  if command -v python3 >/dev/null 2>&1; then
    export LOG_FILE
    python3 -c '
import glob, select, struct, sys

selected = int(sys.argv[1]) if len(sys.argv) > 1 else 1
FMT = "16sHHi"
SZ = struct.calcsize(FMT)
EV_KEY = 1
EV_ABS = 3

devs = []
for p in sorted(glob.glob("/dev/input/event*")):
    try:
        devs.append(open(p, "rb"))
    except OSError:
        pass

if not devs:
    print("PICK:3", flush=True)
    sys.exit(0)

while True:
    r, _, _ = select.select(devs, [], [], 0.2)
    for f in r:
        try:
            data = f.read(SZ)
        except OSError:
            continue
        while len(data) == SZ:
            _, t, c, v = struct.unpack(FMT, data)
            if t == EV_KEY and v == 1:
                if c in (544, 103):
                    selected = selected - 1 if selected > 1 else 3
                    print(f"SEL:{selected}", flush=True)
                elif c in (545, 108):
                    selected = selected + 1 if selected < 3 else 1
                    print(f"SEL:{selected}", flush=True)
                elif c in (304, 305, 307, 308, 314, 315, 28, 96):
                    print(f"PICK:{selected}", flush=True)
                    sys.exit(0)
            elif t == EV_ABS and c == 17:
                if v < 0:
                    selected = selected - 1 if selected > 1 else 3
                    print(f"SEL:{selected}", flush=True)
                elif v > 0:
                    selected = selected + 1 if selected < 3 else 1
                    print(f"SEL:{selected}", flush=True)
            try:
                data = f.read(SZ)
            except OSError:
                break
' "$SELECTED" 2>/dev/null
  else
    echo "PICK:3"
  fi
}

draw_menu_screen() {
  local SEL="$1"
  printf "\033c" > "$CUR_TTY" 2>/dev/null || true
  {
    echo "=========================================="
    echo "   Stability Tester by AnubisWithCoffee"
    echo "   SoC Temp: $(get_temp)"
    echo "=========================================="
    echo ""
    [ "$SEL" -eq 1 ] && echo " > [1] CPU Stability Test (All 4 Cores)" || echo "   [1] CPU Stability Test (All 4 Cores)"
    [ "$SEL" -eq 2 ] && echo " > [2] RAM Stability Test (Bit-Pattern Verify)" || echo "   [2] RAM Stability Test (Bit-Pattern Verify)"
    [ "$SEL" -eq 3 ] && echo " > [3] Exit" || echo "   [3] Exit"
    echo ""
    echo "Use D-Pad Up/Down and press A / B / Start"
  } > "$CUR_TTY"
}

SELECTED=1
while true; do
  draw_menu_screen "$SELECTED"

  CHOICE=""
  while IFS= read -r EV_LINE; do
    case "$EV_LINE" in
      SEL:*)
        SELECTED="${EV_LINE#SEL:}"
        draw_menu_screen "$SELECTED"
        ;;
      PICK:*)
        CHOICE="${EV_LINE#PICK:}"
        break
        ;;
    esac
  done < <(prompt_menu_choice "$SELECTED")

  case "$CHOICE" in
    1) test_cpu ;;
    2) test_ram ;;
    3|"") break ;;
  esac
done
