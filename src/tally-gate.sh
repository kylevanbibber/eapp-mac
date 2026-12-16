# Tally subscription gate for eApp for Mac. Sourced by the installer and by the eApp launcher.
# The decision is made by the Tally server (personal subscription OR active team). The server also
# issues the offline allowance: eApp keeps opening until "expiresAt", then needs to be online once.
TALLY_API="${TALLY_API:-https://api.callwithtally.com}"
GATE_SERVICE="eApp Mac (Tally)"
GATE_STATE="${GATE_STATE:-$EAPP_HOME/tally-gate.state}"   # non-secret: email|expires_epoch|via
GATE_VERSION="${GATE_VERSION:-1.7}"

gate_dialog_text()   { osascript -e 'on run argv' -e 'tell application "System Events"' -e 'activate' -e 'set r to display dialog (item 1 of argv) default answer (item 2 of argv) with title "eApp for Mac" buttons {"Cancel", "OK"} default button "OK"' -e 'return text returned of r' -e 'end tell' -e 'end run' "$1" "$2" 2>/dev/null; }
gate_dialog_secret() { osascript -e 'on run argv' -e 'tell application "System Events"' -e 'activate' -e 'set r to display dialog (item 1 of argv) default answer "" with hidden answer with title "eApp for Mac" buttons {"Cancel", "OK"} default button "OK"' -e 'return text returned of r' -e 'end tell' -e 'end run' "$1" 2>/dev/null; }
gate_tell()          { osascript -e 'on run argv' -e 'tell application "System Events"' -e 'activate' -e 'display dialog (item 1 of argv) with title "eApp for Mac" buttons {"OK"} default button "OK"' -e 'end tell' -e 'end run' "$1" >/dev/null 2>&1; }

GATE_REASON=""
GATE_NOBETA_MSG="eApp for Mac is in beta and is not turned on for this Tally account yet.

Ask Tally support to add you to the eApp for Mac beta, then try again."
gate_json_str() { sed -nE "s/.*\"$1\" *: *\"([^\"]*)\".*/\1/p" | head -1; }
gate_json_num() { sed -nE "s/.*\"$1\" *: *([0-9]+).*/\1/p" | head -1; }
gate_json_esc() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }

gate_token_get() { security find-generic-password -s "$GATE_SERVICE" -w 2>/dev/null; }
gate_token_set() { security add-generic-password -U -s "$GATE_SERVICE" -a "$1" -w "$2" >/dev/null 2>&1; }
gate_state_get() { cat "$GATE_STATE" 2>/dev/null; }
gate_state_set() { printf '%s|%s|%s\n' "$1" "$2" "$3" > "$GATE_STATE"; }

# Device identity: a hash of the machine's platform UUID. The UUID itself never leaves the Mac.
gate_device_hash() { ioreg -rd1 -c IOPlatformExpertDevice 2>/dev/null | awk -F'"' '/IOPlatformUUID/{print $4}' | tr -d '\n' | shasum -a 256 | cut -c1-64; }
gate_device_headers() {   # fills the array GATE_DEV_HDRS (bash arrays: no word-splitting surprises)
  GATE_DEV_HDRS=( -H "X-EApp-Device: $(gate_device_hash)"
                  -H "X-EApp-Name: $(scutil --get ComputerName 2>/dev/null | LC_ALL=C tr -cd 'A-Za-z0-9 ._-' | cut -c1-80)"
                  -H "X-EApp-Model: $(sysctl -n hw.model 2>/dev/null)"
                  -H "X-EApp-OS: $(sw_vers -productVersion 2>/dev/null)"
                  -H "X-EApp-Version: $GATE_VERSION"
                  -H "X-EApp-Addin: $(gate_addin_version)" )
}

# gate_http <curl args...>  -> sets GATE_CODE and GATE_BODY
gate_http() {
  local out; out=$(curl -sS --max-time 20 -w '\n%{http_code}' "$@" 2>/dev/null)
  GATE_CODE=$(printf '%s' "$out" | tail -n1); GATE_BODY=$(printf '%s' "$out" | sed '$d')
  [ -z "$GATE_CODE" ] && GATE_CODE=000
}

# gate_entitle <token> -> 0 active (state + token stored), 1 inactive, 2 token rejected, 3 network
gate_entitle() {
  local token="$1"; gate_device_headers
  gate_http "${GATE_DEV_HDRS[@]}" -H "Authorization: Bearer $token" "$TALLY_API/api/eapp-mac/entitlement"
  GATE_REASON=$(printf '%s' "$GATE_BODY" | gate_json_str reason)
  case "$GATE_CODE" in
    000) return 3;;
    401) return 2;;
    403) return 1;;
    200) ;;
    *)   return 3;;
  esac
  local email via exp
  email=$(printf '%s' "$GATE_BODY" | gate_json_str email); via=$(printf '%s' "$GATE_BODY" | gate_json_str via)
  exp=$(printf '%s' "$GATE_BODY" | gate_json_num expiresAt)
  GATE_TRACE=$(printf '%s' "$GATE_BODY" | gate_json_str trace)
  [ -n "$exp" ] || return 3
  gate_token_set "${email:-tally}" "$token"; gate_state_set "${email:-tally}" "$exp" "${via:-personal}"; GATE_VIA="$via"; return 0
}

# gate_login <email> <password> -> 0 active, 1 inactive, 2 bad credentials, 3 network
gate_login() {
  local body; body=$(printf '{"email":"%s","password":"%s"}' "$(gate_json_esc "$1")" "$(gate_json_esc "$2")")
  gate_http -H 'Content-Type: application/json' -d "$body" "$TALLY_API/api/login"
  case "$GATE_CODE" in 000) return 3;; 200) ;; *) return 2;; esac
  local token; token=$(printf '%s' "$GATE_BODY" | gate_json_str token); [ -n "$token" ] || return 2
  gate_entitle "$token"; local rc=$?
  [ $rc -eq 2 ] && return 3   # a token we were just given cannot be "rejected" unless the server is confused
  return $rc
}

# gate_recheck -> 0 active, 1 inactive, 2 must sign in again, 3 offline
gate_recheck() {
  local token; token=$(gate_token_get); [ -n "$token" ] || return 2
  gate_http -X POST -H "Authorization: Bearer $token" "$TALLY_API/api/refresh-token"
  [ "$GATE_CODE" = "000" ] && return 3
  [ "$GATE_CODE" = "200" ] || return 2
  local new; new=$(printf '%s' "$GATE_BODY" | gate_json_str token); [ -n "$new" ] && token="$new"
  gate_entitle "$token"
}

# Server-issued offline allowance.
gate_within_grace() {
  local exp; exp=$(gate_state_get | cut -d'|' -f2)
  [ -n "$exp" ] && [ "$(date +%s)" -lt "$exp" ]
}

# gate_downloads -> exports DL_ENGINE DL_TEMPLATE DL_DOTNET40 DL_DOTNET48 (short-lived links); 0 ok, 2 refused (403), 1 other fail
gate_downloads() {
  local token; token=$(gate_token_get); [ -n "$token" ] || return 1
  gate_http -H "Authorization: Bearer $token" "$TALLY_API/api/eapp-mac/downloads"
  GATE_REASON=$(printf '%s' "$GATE_BODY" | gate_json_str reason)
  [ "$GATE_CODE" = "403" ] && return 2
  [ "$GATE_CODE" = "200" ] || return 1
  DL_ENGINE=$(printf '%s' "$GATE_BODY" | gate_json_str engine); DL_TEMPLATE=$(printf '%s' "$GATE_BODY" | gate_json_str template)
  DL_DOTNET40=$(printf '%s' "$GATE_BODY" | gate_json_str dotnet40); DL_DOTNET48=$(printf '%s' "$GATE_BODY" | gate_json_str dotnet48)
  DL_WIC=$(printf '%s' "$GATE_BODY" | gate_json_str wic)
  [ -n "$DL_ENGINE" ] && [ -n "$DL_TEMPLATE" ] && [ -n "$DL_DOTNET40" ] && [ -n "$DL_DOTNET48" ]
}

gate_signin_interactive() {
  local last; last=$(gate_state_get | cut -d'|' -f1)
  local email pass rc
  email=$(gate_dialog_text "Sign in with your Tally account to use eApp on this Mac.

Email:" "$last") || return 1
  [ -n "$email" ] || return 1
  pass=$(gate_dialog_secret "Tally password for $email:") || return 1
  gate_login "$email" "$pass"; rc=$?
  case $rc in
    0) return 0;;
    1) [ "$GATE_REASON" = "not-beta" ] && { gate_tell "$GATE_NOBETA_MSG"; return 1; }
       gate_tell "This Tally account does not have an active subscription.

eApp for Mac is included with Tally. Subscribe or renew at callwithtally.com, then try again."; return 1;;
    2) gate_tell "That email or password is not right. Try again."; gate_signin_interactive; return $?;;
    *) gate_tell "Could not reach Tally. Check your internet connection and try again."; return 1;;
  esac
}

# ---- form-page trace (Tally turns it on per user; see services/eappMacTrace.js in tally) ----
# The add-in inside eApp writes trace files only while trace.on exists in its folder. The launcher sets
# or clears that file from the subscription check, uploads finished files (trace-*.ready), and every
# 30 s sends the file eApp is writing now (trace.log) when it changed, so an admin can watch live.
# The files hold control names, numbers and event names only, never field values.
gate_addin_dir() {   # the add-in's folder in eApp's environment (created if eApp never ran)
  local d u
  for d in "$EAPP_HOME"/prefix/drive_c/users/*/AppData/Local/AtlasEappAddin; do [ -d "$d" ] && { printf '%s' "$d"; return 0; }; done
  for u in "$EAPP_HOME"/prefix/drive_c/users/*/AppData/Local; do
    case "$u" in */Public/*) continue;; esac
    [ -d "$u" ] && mkdir -p "$u/AtlasEappAddin" 2>/dev/null && { printf '%s' "$u/AtlasEappAddin"; return 0; }
  done
  return 1
}
gate_addin_version() {   # the add-in eApp really loaded last session; "off" when the launcher saw eApp run without it
  [ -f "$EAPP_HOME/formfix-off" ] && { echo off; return 0; }
  local d; d=$(gate_addin_dir) || return 0; head -1 "$d/addin-version.txt" 2>/dev/null | LC_ALL=C tr -cd '0-9A-Za-z.-' | cut -c1-20; }
gate_trace_log() { echo "$(date '+%m-%d %H:%M:%S') $*" >> "$EAPP_HOME/trace-upload.log" 2>/dev/null; }
gate_trace_apply() {   # after gate_check_or_signin: GATE_TRACE is "on", "off", or empty (offline: leave as is)
  local d; d=$(gate_addin_dir) || return 0
  case "$GATE_TRACE" in on) : > "$d/trace.on";; off) rm -f "$d/trace.on";; esac
  return 0
}
gate_trace_upload() {   # send each finished trace file; delete it when Tally has it (or does not want it)
  local d tok f code; d=$(gate_addin_dir) || return 0
  tok=$(gate_token_get); [ -n "$tok" ] || return 0
  gate_device_headers
  for f in "$d"/trace-*.ready; do
    [ -f "$f" ] || continue
    code=$(curl -sS --max-time 60 -o /dev/null -w '%{http_code}' -X POST "${GATE_DEV_HDRS[@]}" -H "Authorization: Bearer $tok" \
             -H 'Content-Type: text/plain; charset=utf-8' --data-binary @"$f" "$TALLY_API/api/eapp-mac/trace" 2>/dev/null)
    gate_trace_log "upload $(basename "$f") -> ${code:-none}"
    case "$code" in
      200|400|413) rm -f "$f";;
      403) rm -f "$d"/trace-*.ready "$d/trace.on"; return 0;;   # the trace was turned off for this user
      *) return 0;;   # offline or signed out: try again later
    esac
  done
  return 0
}
gate_trace_live() {   # the file eApp is writing now, when it changed (Tally keeps one live copy per Mac)
  local d tok f h code; d=$(gate_addin_dir) || return 0; f="$d/trace.log"
  [ -s "$f" ] || return 0
  h=$(md5 -q "$f" 2>/dev/null); [ -n "$h" ] && [ "$h" = "$GATE_TRACE_LIVE_MD5" ] && return 0
  tok=$(gate_token_get); [ -n "$tok" ] || { gate_trace_log "live: no token"; return 0; }
  gate_device_headers
  code=$(curl -sS --max-time 30 -o /dev/null -w '%{http_code}' -X POST "${GATE_DEV_HDRS[@]}" -H "Authorization: Bearer $tok" \
           -H 'Content-Type: text/plain; charset=utf-8' --data-binary @"$f" "$TALLY_API/api/eapp-mac/trace?live=1" 2>/dev/null)
  gate_trace_log "live $(wc -c < "$f" | tr -d ' ') bytes -> ${code:-none}"
  case "$code" in 200) GATE_TRACE_LIVE_MD5="$h";; 403) rm -f "$d/trace.on";; esac
  return 0
}
gate_eapp_running() { pgrep -if 'eappmain\.exe|eapp\.exe' >/dev/null 2>&1; }
gate_trace_session() {   # right before eApp starts: upload old files, then keep uploading while eApp runs
  local d; d=$(gate_addin_dir) || return 0
  # A trace.log left by an eApp that did not close normally is finished too.
  gate_eapp_running || { [ -s "$d/trace.log" ] && mv -f "$d/trace.log" "$d/trace-$(date +%Y%m%d-%H%M%S)-left.ready"; }
  [ -f "$d/trace.on" ] || ls "$d"/trace-*.ready >/dev/null 2>&1 || return 0
  ( gate_trace_upload
    # eApp = its sign-in program (eAPP.exe) or the main program (EappMain.exe). eAPP.exe starts EappMain
    # briefly before the AIL sign-in, so wait up to 10 minutes and stop only after 90 s with neither.
    i=0; while [ $i -lt 60 ] && ! gate_eapp_running; do sleep 10; i=$((i+1)); done
    gone=0; n=0; while [ $gone -lt 3 ]; do
      sleep 30; if gate_eapp_running; then gone=0; else gone=$((gone+1)); fi
      gate_trace_live; n=$((n+1)); [ $((n % 4)) -eq 0 ] && gate_trace_upload
    done
    # eApp is gone. If it was killed, its last trace.log was never closed: it is finished now.
    gate_eapp_running || { [ -s "$d/trace.log" ] && mv -f "$d/trace.log" "$d/trace-$(date +%Y%m%d-%H%M%S)-end.ready"; }
    gate_trace_upload ) >/dev/null 2>&1 &
  return 0
}

# gate_check_or_signin -> 0 allowed to run, 1 blocked (user already told why)
gate_check_or_signin() {
  gate_recheck; local rc=$?
  case $rc in
    0) return 0;;
    1) [ "$GATE_REASON" = "not-beta" ] && { gate_tell "$GATE_NOBETA_MSG"; return 1; }
       gate_tell "Your Tally subscription is no longer active.

eApp for Mac is included with Tally. Renew at callwithtally.com, then open eApp again."; return 1;;
    3) gate_within_grace && return 0
       gate_tell "eApp needs to confirm your Tally subscription, and this Mac is offline. Connect to the internet and open eApp again."; return 1;;
    *) gate_signin_interactive; return $?;;
  esac
}
