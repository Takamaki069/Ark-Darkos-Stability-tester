#!/bin/bash
# Stability Tester by AnubisWithCoffee
# 10-minute CPU and RAM stability tests with live countdown & Pass/Fail

if grep -q $'\r' "$0" 2>/dev/null; then
  sed -i 's/\r$//' "$0" 2>/dev/null
  exec bash "$0" "$@"
fi
chmod +x "$0" 2>/dev/null

ESUDO="sudo"
CUR_TTY="/dev/tty0"
[ ! -w "$CUR_TTY" ] && CUR_TTY="/dev/tty1"

LOG_FILE="/roms/stability_error.log"
DURATION=600 # 10 minutes in seconds

if [ "$EUID" -ne 0 ]; then
  exec $ESUDO bash "$0" "$@"
fi

export TERM=linux
export LC_ALL=C
$ESUDO chmod 666 "$CUR_TTY" 2>/dev/null
printf "\033c" > "$CUR_TTY"

BLUE_BG=$'\033[44m'
WHITE_FG=$'\033[37m\033[1m'
RED_FG=$'\033[31m\033[1m'
RESET_CLR=$'\033[0m'
WARN_TEXT="This tests stress on your hardware, though highly extremely unlikely to lead to hardware damage, run at your own risk!"

cleanup() {
  pkill -P $$ 2>/dev/null
  killall -9 sha256sum memtester glmark2-es2-drm-legacy glmark2-es2-drm 2>/dev/null
  printf "\033[0m\033c" > "$CUR_TTY" 2>/dev/null
  $ESUDO systemctl restart oga_events >/dev/null 2>&1 &
}
trap cleanup EXIT

get_temp() {
  if [ -f /sys/class/thermal/thermal_zone0/temp ]; then
    awk '{printf "%.1f°C", $1/1000}' /sys/class/thermal/thermal_zone0/temp
  else
    echo "N/A"
  fi
}

get_cpu_clk() {
  local FREQ_FILE=""
  for p in /sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq /sys/devices/system/cpu/cpu0/cpufreq/cpuinfo_cur_freq; do
    if [ -r "$p" ]; then
      FREQ_FILE="$p"
      break
    fi
  done
  if [ -n "$FREQ_FILE" ]; then
    awk '{printf "%d MHz", $1/1000}' "$FREQ_FILE" 2>/dev/null || echo "N/A"
  else
    echo "N/A"
  fi
}

get_ram_clk() {
  local RAM_FILE=""
  for p in /sys/class/devfreq/*dmc*/cur_freq /sys/class/devfreq/*ddr*/cur_freq /sys/devices/platform/*dmc*/devfreq/*/cur_freq /sys/devices/platform/*ddr*/devfreq/*/cur_freq; do
    if [ -r "$p" ]; then
      RAM_FILE="$p"
      break
    fi
  done
  if [ -n "$RAM_FILE" ]; then
    awk '{val=$1; if (val > 1000000) printf "%d MHz", val/1000000; else if (val > 1000) printf "%d MHz", val/1000; else printf "%d MHz", val}' "$RAM_FILE" 2>/dev/null || echo "N/A"
  else
    echo "N/A"
  fi
}

check_kernel_errors() {
  dmesg | tail -n 50 | grep -iE "gpu fault|mali.*error|oom-killer|segfault|kernel panic|unable to handle kernel|hardware error|rcu_sched"
}

wait_for_continue() {
  if command -v python3 >/dev/null 2>&1; then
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
    printf "%b\n" "${RED_FG}${WARN_TEXT}${RESET_CLR}"
    echo ""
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

  mkdir -p /roms 2>/dev/null || true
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
    local CLK_LINE
    TIME_STR=$(printf "%02d:%02d" "$MINS" "$SECS")
    TEMP=$(get_temp)
    if [ "$MONITOR_MODE" = "CPU" ]; then
      CLK_LINE="  CPU Clock      : $(get_cpu_clk)"
    else
      CLK_LINE="  RAM Clock      : $(get_ram_clk)"
    fi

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
      echo "$CLK_LINE"
      echo ""
      echo "  10-minute test in progress..."
      echo ""
      printf "%b\n" "${RED_FG}${WARN_TEXT}${RESET_CLR}"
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
    show_message "RESULT: FAIL" "[ FAIL ] $TEST_NAME Failed!\n\nReason:\n$FAIL_REASON\n\nFinal Temp: $FINAL_TEMP\nSaved to: /roms/stability_error.log"
  fi
}

test_cpu() {
  local PIDS=""
  for _ in 1 2 3 4; do
    ( while true; do dd if=/dev/zero bs=1M count=64 2>/dev/null | sha256sum >/dev/null; done ) &
    PIDS="$PIDS $!"
  done
  run_countdown_monitor "CPU (4 Cores)" "$PIDS" "CPU"
}

test_ram() {
  local PIDS=""
  if command -v memtester >/dev/null 2>&1; then
    ( while true; do memtester 256M 1 >/dev/null 2>&1 || exit 1; done ) &
    PIDS="$!"
  elif command -v python3 >/dev/null 2>&1; then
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
    PIDS="$!"
  else
    echo "[RAM ERROR] $(date): Neither memtester nor python3 found." >> "$LOG_FILE"
    show_message "ERROR" "Neither memtester nor python3 was found."
    return
  fi
  run_countdown_monitor "RAM (Memory)" "$PIDS" "RAM"
}

prompt_menu_choice() {
  local SELECTED="$1"
  if command -v python3 >/dev/null 2>&1; then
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
    printf "%b\n" "${RED_FG}${WARN_TEXT}${RESET_CLR}"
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
