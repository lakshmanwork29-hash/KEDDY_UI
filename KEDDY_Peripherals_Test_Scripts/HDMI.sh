#!/bin/bash
 
source HEADER
 
SCRIPT_NAME=$(basename "$0")
LOG_DIR="${LOG_DIR:-/tmp}"
mkdir -p "$LOG_DIR"
LOGFILE="$LOG_DIR/${SCRIPT_NAME}.txt"
GSTLOG="$LOG_DIR/${SCRIPT_NAME}.gst.txt"   # raw gst-launch output (kept apart so other messages don't trigger the error check)
START_TIMEOUT=5     # seconds to wait for the video to start playing
GST_ERR_RE="ERROR|WARNING: from element|authorization|protocol specified|cannot open display"
 
export DISPLAY="${DISPLAY:-:1}"
 
FAIL_FLAG=0
 
echo "$SCRIPT_NAME $(date)" > "$LOGFILE"
echo "===== HDMI VIDEO TEST STARTED: $1 =====" | tee -a "$LOGFILE"
 
# Returns 0 only if a HDMI connector is "connected" AND returns a valid EDID
check_hdmi_connected() {
        local c st edid
        for c in /sys/class/drm/card*-HDMI-A-*; do
                [[ -e "$c/status" ]] || continue
                # force the board to re-check the port (status is stale otherwise)
                echo detect | sudo tee "$c/status" >/dev/null 2>&1
                sleep 1
                st=$(cat "$c/status" 2>/dev/null)
                edid=$(wc -c < "$c/edid" 2>/dev/null)
                edid=${edid:-0}
                echo "HDMI $c: status=$st, EDID=${edid} bytes" >> "$LOGFILE"
                if [[ "$st" == "connected" && "$edid" -ge 128 ]]; then
                        return 0
                fi
        done
        return 1
}
 
# Give / remove root permission to draw on the desktop (xhost must run as the desktop user)
run_xhost() {
        if [[ "$(id -u)" -eq 0 ]]; then
                sudo -u "${SUDO_USER:-nvidia}" env DISPLAY="$DISPLAY" ${XAUTHORITY:+XAUTHORITY="$XAUTHORITY"} xhost "$@" >> "$LOGFILE" 2>&1
        else
                xhost "$@" >> "$LOGFILE" 2>&1
        fi
}
 
if [[ $1 == "OFF" ]]
then
        if sudo killall gst-launch-1.0 >> "$LOGFILE" 2>&1
        then
                echo "Video test stopped successfully" | tee -a "$LOGFILE"
        else
                echo "ERROR: Video test is not running" | tee -a "$LOGFILE"
                FAIL_FLAG=1
        fi
        run_xhost -si:localuser:root
 
elif [[ $1 == "ON" ]]
then
        if ! check_hdmi_connected
        then
                echo "ERROR: HDMI display not connected" | tee -a "$LOGFILE"
                FAIL_FLAG=1
        else
                echo "HDMI display detected" | tee -a "$LOGFILE"
                run_xhost +si:localuser:root
 
                : > "$GSTLOG"
                gst-launch-1.0 videotestsrc pattern=smpte75 ! autovideosink > "$GSTLOG" 2>&1 &
                PID=$!
 
                # wait up to START_TIMEOUT seconds; stop early once playing, or on a crash / error
                STARTED=1
                for ((i = 1; i <= START_TIMEOUT; i++)); do
                        sleep 1
                        if ! kill -0 "$PID" 2>/dev/null; then STARTED=0; break; fi
                        if grep -qiE "$GST_ERR_RE" "$GSTLOG"; then STARTED=0; break; fi
                        if grep -q "New clock" "$GSTLOG"; then break; fi
                done
 
                # one last look: it must still be alive and error-free after it started playing
                if [[ "$STARTED" -eq 1 ]]; then
                        sleep 1
                        kill -0 "$PID" 2>/dev/null || STARTED=0
                        grep -qiE "$GST_ERR_RE" "$GSTLOG" && STARTED=0
                fi
 
                # keep the gst output in the main log for debugging
                {
                        echo "----- gst-launch-1.0 output -----"
                        cat "$GSTLOG"
                        echo "---------------------------------"
                } >> "$LOGFILE"
 
                if [[ "$STARTED" -eq 1 ]]
                then
                        echo "Video test started successfully" | tee -a "$LOGFILE"
                else
                        echo "ERROR: Video test failed to start" | tee -a "$LOGFILE"
                        kill "$PID" 2>/dev/null
                        run_xhost -si:localuser:root
                        FAIL_FLAG=1
                fi
        fi
 
else
        echo "ERROR: Invalid argument. Use ON or OFF" | tee -a "$LOGFILE"
        FAIL_FLAG=1
fi
 
# ==========================================================
# FINAL RESULT
# ==========================================================
echo "===== FINAL RESULT =====" | tee -a "$LOGFILE"
 
if [[ "$FAIL_FLAG" -eq 0 ]]
then
        echo "$SCRIPT_NAME SUCCESS @@" | tee -a "$LOGFILE"
        exit 0
else
        echo "$SCRIPT_NAME FAIL @@" | tee -a "$LOGFILE"
        exit 1
fi
 