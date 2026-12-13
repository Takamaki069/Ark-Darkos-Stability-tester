#!/bin/bash
# Stability Tester v2 by AnubisWithCoffee
# CPU + RAM + GPU stability tests for ArkOS / dArkOS handhelds
# Dialog + gptokeyb input patterned after dArkOSen tools (djparent)

if grep -q $'\r' "$0" 2>/dev/null; then
  sed -i 's/\r$//' "$0" 2>/dev/null
  exec bash "$0" "$@"
fi
chmod +x "$0" 2>/dev/null

# =======================================================
# Root
# =======================================================
if [ "$(id -u)" -ne 0 ]; then
  exec sudo -- "$0" "$@"
fi

export TERM=linux
export LC_ALL=C

# =======================================================
# Paths / variables
# =======================================================
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG_FILE="$SCRIPT_DIR/stability_test.log"
CURR_TTY="/dev/tty1"
[ ! -w "$CURR_TTY" ] && CURR_TTY="/dev/tty0"

GPTOKEYB_PID=""
TMP_KEYS="/tmp/stability_tester.gptk.$$"
WORKER_PIDS=()
DURATION=600
BACKTITLE="Stability Tester v2"

# Prefer the known working binary location from dArkOSen/inttools
GPTKB_BIN=""
for c in /opt/inttools/gptokeyb /opt/inttools/gptokeyb2 gptokeyb gptokeyb2; do
  if command -v "$c" >/dev/null 2>&1 || [ -x "$c" ]; then
    GPTKB_BIN="$c"
    break
  fi
done

USE_DIALOG=0
command -v dialog >/dev/null 2>&1 && USE_DIALOG=1

# =======================================================
# Console prep
# =======================================================
chmod 666 "$CURR_TTY" 2>/dev/null || true
chmod 666 /dev/uinput 2>/dev/null || true

ORIGINAL_FONT=$(setfont -v 2>&1 | grep -o '/.*\.psf.*' || true)
if [ -f /usr/share/consolefonts/Lat7-TerminusBold22x11.psf.gz ]; then
  setfont /usr/share/consolefonts/Lat7-TerminusBold22x11.psf.gz 2>/dev/null || true
fi

printf "\e[?25l" > "$CURR_TTY"
printf "\033[H\033[2J" > "$CURR_TTY"

# SDL controller DB used by gptokeyb on these images
if [ -f /opt/inttools/gamecontrollerdb.txt ]; then
  export SDL_GAMECONTROLLERCONFIG_FILE="/opt/inttools/gamecontrollerdb.txt"
fi

# =======================================================
# Gamepad (gptokeyb) – same approach as the working video tool
# =======================================================
Start_GPTKeyb() {
  pkill -9 -f gptokeyb 2>/dev/null || true
  if [ -n "${GPTOKEYB_PID:-}" ]; then
    kill "$GPTOKEYB_PID" 2>/dev/null || true
  fi
  sleep 0.1

  # Prefer stock keys profile, then patch A/B for dialog
  if [ -f /opt/inttools/keys.gptk ]; then
    cp /opt/inttools/keys.gptk "$TMP_KEYS"
  else
    cat > "$TMP_KEYS" << 'GPTKEOF'
back = esc
start = enter
a = enter
b = esc
x = enter
y = esc
l1 = enter
r1 = esc
up = up
down = down
left = left
right = right
left_analog_up = up
left_analog_down = down
left_analog_left = left
left_analog_right = right
GPTKEOF
  fi
  # Ensure dialog-friendly bindings
  if grep -q '^b = ' "$TMP_KEYS" 2>/dev/null; then
    sed -i 's/^b = .*/b = esc/' "$TMP_KEYS"
  else
    echo "b = esc" >> "$TMP_KEYS"
  fi
  if grep -q '^a = ' "$TMP_KEYS" 2>/dev/null; then
    sed -i 's/^a = .*/a = enter/' "$TMP_KEYS"
  else
    echo "a = enter" >> "$TMP_KEYS"
  fi
  if grep -q '^start = ' "$TMP_KEYS" 2>/dev/null; then
    sed -i 's/^start = .*/start = enter/' "$TMP_KEYS"
  else
    echo "start = enter" >> "$TMP_KEYS"
  fi
  if grep -q '^back = ' "$TMP_KEYS" 2>/dev/null; then
    sed -i 's/^back = .*/back = esc/' "$TMP_KEYS"
  else
    echo "back = esc" >> "$TMP_KEYS"
  fi

  if [ -n "$GPTKB_BIN" ]; then
    "$GPTKB_BIN" -1 "$0" -c "$TMP_KEYS" > /dev/null 2>&1 &
    GPTOKEYB_PID=$!
    sleep 0.2
  fi
}

Stop_GPTKeyb() {
  if [ -n "$GPTOKEYB_PID" ]; then
    kill "$GPTOKEYB_PID" 2>/dev/null || true
    GPTOKEYB_PID=""
  fi
  pkill -9 -f gptokeyb 2>/dev/null || true
}

# =======================================================
# Exit / cleanup
# =======================================================
MAIN_PID=$$
Exit_Menu() {
  [ "$$" -ne "$MAIN_PID" ] && return 0
  trap - EXIT
  for pid in "${WORKER_PIDS[@]}"; do
    [ -n "$pid" ] && kill -9 "$pid" 2>/dev/null || true
  done
  WORKER_PIDS=()
  killall -9 stress-ng memtester 2>/dev/null || true
  Stop_GPTKeyb
  rm -f "$TMP_KEYS" 2>/dev/null || true
  printf "\033[H\033[2J" > "$CURR_TTY"
  printf "\e[?25h" > "$CURR_TTY"
  if [ -n "$ORIGINAL_FONT" ]; then
    setfont "$ORIGINAL_FONT" 2>/dev/null || true
  fi
  systemctl restart oga_events >/dev/null 2>&1 &
  exit 0
}
trap Exit_Menu EXIT

# =======================================================
# Hardware helpers
# =======================================================
get_ncores() {
  local n
  n=$(nproc 2>/dev/null) || n=$(grep -c ^processor /proc/cpuinfo 2>/dev/null) || n=4
  [ "$n" -lt 1 ] && n=4
  echo "$n"
}
NCORES=$(get_ncores)

get_temp() {
  local t best=0
  for z in /sys/class/thermal/thermal_zone*/temp; do
    [ -r "$z" ] || continue
    t=$(cat "$z" 2>/dev/null) || continue
    [ "$t" -gt "$best" ] 2>/dev/null && best=$t
  done
  if [ "$best" -gt 0 ]; then
    awk -v t="$best" 'BEGIN {printf "%.1f°C", t/1000}'
  else
    echo "N/A"
  fi
}

get_temp_raw() {
  local t best=0
  for z in /sys/class/thermal/thermal_zone*/temp; do
    [ -r "$z" ] || continue
    t=$(cat "$z" 2>/dev/null) || continue
    [ "$t" -gt "$best" ] 2>/dev/null && best=$t
  done
  echo "${best:-0}"
}

get_cpu_clock() {
  local f=""
  for candidate in \
    /sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq \
    /sys/devices/system/cpu/cpu0/cpufreq/cpuinfo_cur_freq
  do
    [ -r "$candidate" ] && f="$candidate" && break
  done
  if [ -n "$f" ]; then
    awk '{printf "%d MHz", ($1 + 500) / 1000}' "$f" 2>/dev/null || echo "N/A"
  else
    echo "N/A"
  fi
}

get_cpu_clock_raw() {
  local f=""
  for candidate in \
    /sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq \
    /sys/devices/system/cpu/cpu0/cpufreq/cpuinfo_cur_freq
  do
    [ -r "$candidate" ] && f="$candidate" && break
  done
  if [ -n "$f" ]; then
    awk '{printf "%d", ($1 + 500) / 1000}' "$f" 2>/dev/null || echo "0"
  else
    echo "0"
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
    [ -r "$candidate" ] && f="$candidate" && break
  done
  if [ -n "$f" ]; then
    awk '{val=$1; if (val > 10000000) printf "%d MHz", (val + 500000) / 1000000; else printf "%d MHz", (val + 500) / 1000}' "$f" 2>/dev/null || echo "N/A"
  else
    echo "N/A"
  fi
}

get_gpu_clock() {
  local f=""
  for candidate in \
    /sys/class/devfreq/*gpu*/cur_freq \
    /sys/class/devfreq/*mali*/cur_freq \
    /sys/devices/platform/*gpu*/devfreq/*/cur_freq \
    /sys/devices/platform/*mali*/devfreq/*/cur_freq
  do
    [ -r "$candidate" ] && f="$candidate" && break
  done
  if [ -n "$f" ]; then
    awk '{val=$1; if (val > 10000000) printf "%d MHz", (val + 500000) / 1000000; else printf "%d MHz", (val + 500) / 1000}' "$f" 2>/dev/null || echo "N/A"
  else
    echo "N/A"
  fi
}

get_free_ram_mb() {
  awk '/MemAvailable:/ {printf "%d", $2/1024; exit}' /proc/meminfo 2>/dev/null || \
  awk '/MemFree:/ {printf "%d", $2/1024; exit}' /proc/meminfo 2>/dev/null || echo "128"
}

check_kernel_errors() {
  dmesg 2>/dev/null | tail -n 80 | grep -iE \
    "gpu fault|mali.*error|mali.*fail|oom-killer|out of memory|segfault|kernel panic|unable to handle kernel|hardware error|rcu_sched|hung_task|thermal.*trip|undervoltage|throttl"
}

# =======================================================
# UI helpers (dialog-first, matching working tool style)
# =======================================================
show_message() {
  local TITLE="$1"
  local BODY="$2"
  if [ "$USE_DIALOG" -eq 1 ]; then
    dialog --backtitle "$BACKTITLE" --title "$TITLE" \
      --msgbox "\n$BODY" 12 50 > "$CURR_TTY" 2>&1
  else
    printf "\033[H\033[2J" > "$CURR_TTY"
    {
      echo "=========================================="
      echo "  $TITLE"
      echo "=========================================="
      echo -e "\n$BODY\n"
      echo "Press A / Start to continue..."
    } > "$CURR_TTY"
    sleep 3
  fi
}

show_warning() {
  local TITLE="$1"
  local BODY="$2"
  if [ "$USE_DIALOG" -eq 1 ]; then
    dialog --backtitle "$BACKTITLE" --title "$TITLE" \
      --msgbox "\n$BODY" 14 50 > "$CURR_TTY" 2>&1
  else
    show_message "$TITLE" "$BODY"
  fi
}

# =======================================================
# Live test monitor (plain TTY so it can refresh)
# =======================================================
run_countdown_monitor() {
  local TEST_NAME="$1"
  local DURATION="$2"
  local MONITOR_MODE="$3"
  shift 3
  local STRESS_PIDS=("$@")

  local START_TIME END_TIME STATUS="PASS" FAIL_REASON=""
  local MAX_TEMP=0 MIN_CPU_MHZ=99999 MAX_CPU_MHZ=0
  local CUR_TEMP_RAW CUR_CPU_MHZ

  # Stop mapper during live view (not needed; frees input noise)
  Stop_GPTKeyb

  START_TIME=$(date +%s)
  END_TIME=$((START_TIME + DURATION))
  WORKER_PIDS=("${STRESS_PIDS[@]}")

  echo "----------------------------------------" >> "$LOG_FILE"
  echo "[$TEST_NAME START] $(date)" >> "$LOG_FILE"
  echo "  Duration: ${DURATION}s | Cores: $NCORES | Mode: $MONITOR_MODE" >> "$LOG_FILE"
  echo "  PIDs: ${STRESS_PIDS[*]}" >> "$LOG_FILE"
  dmesg -C >/dev/null 2>&1 || true

  while true; do
    local NOW REMAINING
    NOW=$(date +%s)
    REMAINING=$((END_TIME - NOW))
    [ "$REMAINING" -le 0 ] && break

    for pid in "${STRESS_PIDS[@]}"; do
      if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
        STATUS="FAIL"
        FAIL_REASON="Stress worker stopped early (PID $pid)."
        break 2
      fi
    done

    local KERR
    KERR=$(check_kernel_errors 2>/dev/null || true)
    if [ -n "$KERR" ]; then
      STATUS="FAIL"
      FAIL_REASON="Kernel/Hardware fault detected"
      echo "  dmesg: $KERR" >> "$LOG_FILE"
      break
    fi

    CUR_TEMP_RAW=$(get_temp_raw)
    [ "$CUR_TEMP_RAW" -gt "$MAX_TEMP" ] 2>/dev/null && MAX_TEMP=$CUR_TEMP_RAW

    CUR_CPU_MHZ=$(get_cpu_clock_raw)
    if [ "$CUR_CPU_MHZ" -gt 0 ] 2>/dev/null; then
      [ "$CUR_CPU_MHZ" -lt "$MIN_CPU_MHZ" ] && MIN_CPU_MHZ=$CUR_CPU_MHZ
      [ "$CUR_CPU_MHZ" -gt "$MAX_CPU_MHZ" ] && MAX_CPU_MHZ=$CUR_CPU_MHZ
    fi

    local ELAPSED=$((DURATION - REMAINING))
    local PCT=0
    [ "$DURATION" -gt 0 ] && PCT=$(( (ELAPSED * 100) / DURATION ))
    local MINS=$((REMAINING / 60))
    local SECS=$((REMAINING % 60))
    local TIME_STR TEMP
    TIME_STR=$(printf "%02d:%02d" "$MINS" "$SECS")
    TEMP=$(get_temp)

    local EXTRA_LINES=""
    case "$MONITOR_MODE" in
      cpu)  EXTRA_LINES="  CPU Clock      : $(get_cpu_clock)" ;;
      ram)  EXTRA_LINES="  RAM Clock      : $(get_ram_clock)" ;;
      gpu)
        EXTRA_LINES="  GPU Clock      : $(get_gpu_clock)"
        EXTRA_LINES="$EXTRA_LINES"$'\n'"  CPU Clock      : $(get_cpu_clock)"
        ;;
      full)
        EXTRA_LINES="  CPU Clock      : $(get_cpu_clock)"
        EXTRA_LINES="$EXTRA_LINES"$'\n'"  GPU Clock      : $(get_gpu_clock)"
        EXTRA_LINES="$EXTRA_LINES"$'\n'"  RAM Clock      : $(get_ram_clock)"
        ;;
    esac

    printf "\033[H\033[2J" > "$CURR_TTY"
    {
      echo "=========================================="
      echo "   Stability Tester v2"
      echo "   TESTING: $TEST_NAME"
      echo "=========================================="
      echo ""
      echo "  Time Remaining : $TIME_STR"
      echo "  Progress       : $PCT%"
      echo "  SoC Temp       : $TEMP"
      printf "%s\n" "$EXTRA_LINES"
      echo ""
      echo "  Test in progress... do not power off"
    } > "$CURR_TTY"

    sleep 1
  done

  for pid in "${STRESS_PIDS[@]}"; do
    [ -n "$pid" ] && kill -9 "$pid" 2>/dev/null || true
  done
  wait 2>/dev/null || true
  WORKER_PIDS=()

  local FINAL_TEMP MAX_TEMP_C FREQ_INFO=""
  FINAL_TEMP=$(get_temp)
  MAX_TEMP_C=$(awk -v t="$MAX_TEMP" 'BEGIN {printf "%.1f°C", t/1000}')
  if [ "$MIN_CPU_MHZ" -lt 99999 ] && [ "$MAX_CPU_MHZ" -gt 0 ]; then
    FREQ_INFO="CPU freq range : ${MIN_CPU_MHZ}-${MAX_CPU_MHZ} MHz"
  fi

  # Restart mapper for result dialogs / menus
  Start_GPTKeyb

  if [ "$STATUS" = "PASS" ]; then
    echo "[$TEST_NAME PASS] $(date)" >> "$LOG_FILE"
    echo "  Final Temp: $FINAL_TEMP | Peak Temp: $MAX_TEMP_C" >> "$LOG_FILE"
    [ -n "$FREQ_INFO" ] && echo "  $FREQ_INFO" >> "$LOG_FILE"
    show_message "RESULT: PASS" \
      "[ PASS ] $TEST_NAME completed\n\nDuration    : $((DURATION/60)) min\nFinal Temp  : $FINAL_TEMP\nPeak Temp   : $MAX_TEMP_C\n$FREQ_INFO\nErrors      : 0 detected"
  else
    echo "[$TEST_NAME FAIL] $(date): $FAIL_REASON" >> "$LOG_FILE"
    echo "  Final Temp: $FINAL_TEMP | Peak Temp: $MAX_TEMP_C" >> "$LOG_FILE"
    show_message "RESULT: FAIL" \
      "[ FAIL ] $TEST_NAME failed\n\nReason:\n$FAIL_REASON\n\nFinal Temp  : $FINAL_TEMP\nPeak Temp   : $MAX_TEMP_C\n\nDetails saved to:\nstability_test.log"
  fi
}

# =======================================================
# Workers
# =======================================================
start_cpu_workers() {
  local pids=() i
  if command -v stress-ng >/dev/null 2>&1; then
    stress-ng --cpu "$NCORES" --cpu-method all --timeout 0 >/dev/null 2>&1 &
    pids+=($!)
  else
    for ((i=0; i<NCORES; i++)); do
      ( while true; do
          dd if=/dev/zero bs=1M count=32 2>/dev/null | sha256sum >/dev/null
        done ) </dev/null >/dev/null 2>&1 &
      pids+=($!)
    done
  fi
  printf "%s" "${pids[*]}"
}

start_ram_workers() {
  local free_mb test_mb
  free_mb=$(get_free_ram_mb)
  test_mb=$(( free_mb * 40 / 100 ))
  [ "$test_mb" -lt 64 ] && test_mb=64
  [ "$test_mb" -gt 256 ] && test_mb=256

  if command -v memtester >/dev/null 2>&1; then
    ( while true; do memtester "${test_mb}M" 1 >/dev/null 2>&1 || exit 1; done ) </dev/null >/dev/null 2>&1 &
    printf "%s" "$!"
    return 0
  elif command -v stress-ng >/dev/null 2>&1; then
    stress-ng --vm 1 --vm-bytes "${test_mb}M" --vm-method all --verify --timeout 0 >/dev/null 2>&1 &
    printf "%s" "$!"
    return 0
  elif command -v python3 >/dev/null 2>&1; then
    python3 -c "
import sys, random
size = ${test_mb} * 1024 * 1024
buf = bytearray(size)
patterns = (0x00, 0xFF, 0xAA, 0x55, 0xF0, 0x0F)
while True:
    for p in patterns:
        buf[:] = bytes([p]) * size
        for i in (0, size//4, size//2, size-1):
            if buf[i] != p: sys.exit(1)
    for _ in range(64):
        idx = random.randint(0, size-1)
        val = random.randint(0, 255)
        buf[idx] = val
        if buf[idx] != val: sys.exit(1)
" </dev/null >/dev/null 2>&1 &
    printf "%s" "$!"
    return 0
  else
    echo "[RAM ERROR] $(date): No memtester, stress-ng or python3 found" >> "$LOG_FILE"
    return 1
  fi
}

start_gpu_workers() {
  if [ -w /dev/fb0 ]; then
    echo "[GPU] Using /dev/fb0 framebuffer stress (screen will flicker)" >> "$LOG_FILE"
    ( while true; do
        dd if=/dev/zero of=/dev/fb0 bs=1M count=4 2>/dev/null || true
        sleep 0.05
      done ) </dev/null >/dev/null 2>&1 &
    printf "%s" "$!"
    return 0
  fi
  echo "[GPU ERROR] $(date): /dev/fb0 not writable" >> "$LOG_FILE"
  return 1
}

# =======================================================
# Menus
# =======================================================
select_duration() {
  local CHOICE RC
  if [ -z "$(pgrep -f gptokeyb)" ]; then
    Start_GPTKeyb
  fi
  CHOICE=$(dialog --clear --colors --no-collapse \
    --cancel-label "Back" \
    --backtitle "$BACKTITLE" \
    --title "Select Duration" \
    --menu "\nHow long should the test run?" 14 50 4 \
    1 "5 minutes" \
    2 "10 minutes" \
    3 "15 minutes" \
    4 "30 minutes" \
    2>&1 > "$CURR_TTY")
  RC=$?
  if [ $RC -ne 0 ]; then
    return 1   # user pressed Back / B
  fi
  case "$CHOICE" in
    1) DURATION=300 ;;
    2) DURATION=600 ;;
    3) DURATION=900 ;;
    4) DURATION=1800 ;;
    *) DURATION=600 ;;
  esac
  return 0
}

test_cpu() {
  select_duration || return 0
  local PIDS
  PIDS=$(start_cpu_workers)
  # shellcheck disable=SC2206
  local pid_arr=($PIDS)
  run_countdown_monitor "CPU ($NCORES cores)" "$DURATION" "cpu" "${pid_arr[@]}"
}

test_ram() {
  select_duration || return 0
  local PIDS
  if ! PIDS=$(start_ram_workers); then
    show_message "ERROR" "No suitable RAM stress tool found.\n\nInstall memtester or stress-ng,\nor ensure python3 is available."
    return 0
  fi
  # shellcheck disable=SC2206
  local pid_arr=($PIDS)
  run_countdown_monitor "RAM (Memory)" "$DURATION" "ram" "${pid_arr[@]}"
}

test_gpu() {
  show_warning "GPU TEST WARNING" \
    "The GPU test stresses the display pipeline\nby writing to the framebuffer.\n\nScreen flickering is NORMAL during this test.\nIt does not mean the device is broken.\n\nThe screen will return to normal when the\ntest finishes."
  select_duration || return 0
  local PIDS
  if ! PIDS=$(start_gpu_workers); then
    show_message "ERROR" "GPU stress unavailable.\n\n/dev/fb0 is not writable on this device."
    return 0
  fi
  # shellcheck disable=SC2206
  local pid_arr=($PIDS)
  run_countdown_monitor "GPU" "$DURATION" "gpu" "${pid_arr[@]}"
}

test_full() {
  show_warning "FULL SYSTEM TEST WARNING" \
    "This runs CPU + RAM + GPU stress together.\n\nScreen flickering is NORMAL because the\nGPU/framebuffer test is included.\n\nThe device will get warm. This is expected.\nDo not power off during the test."
  select_duration || return 0
  local cpu_pids ram_pids gpu_pids all_pids=()

  cpu_pids=$(start_cpu_workers)
  # shellcheck disable=SC2206
  all_pids+=($cpu_pids)

  if ram_pids=$(start_ram_workers); then
    # shellcheck disable=SC2206
    all_pids+=($ram_pids)
  fi

  if gpu_pids=$(start_gpu_workers); then
    # shellcheck disable=SC2206
    all_pids+=($gpu_pids)
  fi

  if [ ${#all_pids[@]} -eq 0 ]; then
    show_message "ERROR" "Could not start any stress workers."
    return 0
  fi

  run_countdown_monitor "FULL SYSTEM" "$DURATION" "full" "${all_pids[@]}"
}

Main_Menu() {
  while true; do
    if [ -z "$(pgrep -f gptokeyb)" ]; then
      Start_GPTKeyb
    fi

    local CHOICE RC
    CHOICE=$(dialog \
      --clear \
      --colors \
      --no-collapse \
      --cancel-label "Exit" \
      --backtitle "$BACKTITLE" \
      --title "Main Menu" \
      --menu "SoC Temp: $(get_temp)   |   Cores: $NCORES\n\nSelect a test:" \
      15 54 4 \
      1 "CPU Stability Test" \
      2 "RAM Stability Test" \
      3 "GPU Stability Test" \
      4 "Full System Test" \
      2>&1 > "$CURR_TTY")
    RC=$?

    # B / Cancel / Exit button -> leave the tool
    if [ $RC -ne 0 ]; then
      Exit_Menu
    fi

    case "$CHOICE" in
      1) test_cpu ;;
      2) test_ram ;;
      3) test_gpu ;;
      4) test_full ;;
    esac
  done
}

# =======================================================
# Main
# =======================================================
{
  echo "========================================"
  echo "Stability Tester v2 - $(date)"
  echo "Device cores: $NCORES | dialog: $USE_DIALOG | gptokeyb: ${GPTKB_BIN:-none}"
  echo "========================================"
} >> "$LOG_FILE"

printf "\033[H\033[2J" > "$CURR_TTY"
dialog --clear > "$CURR_TTY" 2>&1 || true

if [ "$USE_DIALOG" -ne 1 ]; then
  echo "dialog not found – cannot show UI" > "$CURR_TTY"
  sleep 3
  Exit_Menu
fi

Start_GPTKeyb
Main_Menu
