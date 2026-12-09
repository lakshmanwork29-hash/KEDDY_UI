#!/usr/bin/env bash
# ==============================================================================
# get_logs.sh - zip the logs of the current run and print the zip for the
#               Windows test app (over the debug UART).
#
# Usage (run from the folder that holds HEADER, like the other scripts):
#   sudo -E ./get_logs.sh [KEDDY=<sn>] [DESER=<sn>] [SMCU=<sn>] TIME=<DD_MM_YYYY_HH_MM>
#
# What it does
#   1. zips everything in LOGS/CURRENT_LOGS (+ a small info.txt)  -> LOGS/<name>
#        name = <KEDDY>_<TIME>_LOGS.zip   (or <TIME>_LOGS.zip when no KEDDY given)
#   2. empties LOGS/CURRENT_LOGS (only after the zip was created and verified)
#   3. prints the zip as text between @@ZIP_BEGIN / @@ZIP_END lines (base64)
#
# Running it again with the same arguments just prints the existing zip again
# (used for retries), because CURRENT_LOGS is empty by then.
# ==============================================================================

source HEADER

SCRIPT_NAME=$(basename "$0")

fail() {
    echo "ERROR: $1"
    echo "$SCRIPT_NAME FAIL @@"
    exit 1
}

if [ "$(id -u)" -ne 0 ]; then
    fail "Root privileges required. Run with sudo -E"
fi

# ---- arguments (KEY=value words) ---------------------------------------------
KEDDY=""; DESER=""; SMCU=""; TIME_STR=""
for arg in "$@"; do
    case "$arg" in
        KEDDY=*) KEDDY="${arg#KEDDY=}" ;;
        DESER=*) DESER="${arg#DESER=}" ;;
        SMCU=*)  SMCU="${arg#SMCU=}" ;;
        TIME=*)  TIME_STR="${arg#TIME=}" ;;
        *) fail "Unknown argument '$arg'. Usage: ./get_logs.sh [KEDDY=sn] [DESER=sn] [SMCU=sn] TIME=DD_MM_YYYY_HH_MM" ;;
    esac
done

# Serial numbers end up in a file name -> letters, digits, '-' and '_' only.
for pair in "KEDDY:$KEDDY" "DESER:$DESER" "SMCU:$SMCU"; do
    key="${pair%%:*}"; val="${pair#*:}"
    if [ -n "$val" ] && ! [[ "$val" =~ ^[A-Za-z0-9_-]{1,32}$ ]]; then
        fail "Invalid $key serial number '$val' (use letters, digits, - and _ ; max 32)"
    fi
done
[[ "$TIME_STR" =~ ^[0-9]{2}_[0-9]{2}_[0-9]{4}_[0-9]{2}_[0-9]{2}$ ]] \
    || fail "TIME=DD_MM_YYYY_HH_MM is required (got '$TIME_STR')"

if [ -n "$KEDDY" ]; then
    ZIP_NAME="${KEDDY}_${TIME_STR}_LOGS.zip"
else
    ZIP_NAME="${TIME_STR}_LOGS.zip"
fi
ZIP_PATH="$LOGS_DIR/$ZIP_NAME"

command -v zip >/dev/null 2>&1       || fail "'zip' is not installed on the board"
command -v base64 >/dev/null 2>&1    || fail "'base64' is not installed on the board"
command -v sha256sum >/dev/null 2>&1 || fail "'sha256sum' is not installed on the board"

mkdir -p "$LOG_DIR" "$LOGS_DIR" || fail "Cannot create $LOG_DIR"

# ---- 1. zip the current logs --------------------------------------------------
if ls "$LOG_DIR"/*.log >/dev/null 2>&1; then
    {
        echo "KEDDY_SN=${KEDDY:-none}"
        echo "DESER_SN=${DESER:-none}"
        echo "SMCU_SN=${SMCU:-none}"
        echo "TIME=$TIME_STR"
        echo "BOARD_DATE=$(date)"
    } > "$LOG_DIR/info.txt"

    TMP_ZIP="$LOGS_DIR/.tmp_${ZIP_NAME}"
    rm -f "$TMP_ZIP"
    (cd "$LOG_DIR" && zip -q -r "$TMP_ZIP" .) || { rm -f "$TMP_ZIP"; fail "zip failed (CURRENT_LOGS left untouched)"; }
    zip -T -q "$TMP_ZIP" >/dev/null 2>&1    || { rm -f "$TMP_ZIP"; fail "zip verification failed (CURRENT_LOGS left untouched)"; }
    mv -f "$TMP_ZIP" "$ZIP_PATH"            || fail "Cannot create $ZIP_PATH (CURRENT_LOGS left untouched)"
    sync

    # ---- 2. zip is safe on disk -> now empty CURRENT_LOGS ----------------------
    rm -rf "${LOG_DIR:?}"/* "${LOG_DIR:?}"/.[!.]* 2>/dev/null
    echo "Zipped logs -> $ZIP_PATH"
elif [ -f "$ZIP_PATH" ]; then
    echo "CURRENT_LOGS is empty; re-sending existing $ZIP_PATH"
else
    fail "No logs found in $LOG_DIR and no existing $ZIP_NAME (run the tests first)"
fi

# ---- 3. print the zip as text ---------------------------------------------------
SIZE=$(stat -c %s "$ZIP_PATH")
SHA=$(sha256sum "$ZIP_PATH" | cut -d' ' -f1)
echo "@@ZIP_BEGIN name=$ZIP_NAME size=$SIZE sha256=$SHA"
base64 -w 76 "$ZIP_PATH" | sed 's/^/B64 /'
echo "@@ZIP_END"
echo "$SCRIPT_NAME SUCCESS @@"
exit 0
