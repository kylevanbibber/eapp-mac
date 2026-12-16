# Form fix for eApp for Mac. Sourced by the installer and by the eApp launcher.
#
# On this engine a form page that was scrolled keeps its fields a few units too high, on screen and
# in the pages that go to DocuSign and to the home office. A small add-in that runs inside eApp
# (AtlasEappAddin) puts the fields back. The add-in is copied into the .NET assembly cache of
# eApp's environment and named in EappMain.exe.config, which is how .NET loads it.
#
# eApp's own update can replace that config file, so the launcher runs apply_form_fix on every
# start. If the add-in files are not in place, the config is put back to plain, so eApp always starts.
#
# Needs: EAPP_HOME.
FORM_FIX_VER="0.1.46"
FORM_FIX_TOKEN="6ff452385eecd907"

# apply_form_fix -> 0 the add-in is wired in, 1 it is not (eApp still starts, without the fix)
apply_form_fix() {
  local C="$EAPP_HOME/prefix/drive_c"
  local SRC="$EAPP_HOME/addin"
  local NET="$C/windows/Microsoft.NET/assembly"
  local G32="$NET/GAC_32/AtlasEappAddin/v4.0_${FORM_FIX_VER}.0__${FORM_FIX_TOKEN}"
  local GH="$NET/GAC_MSIL/0Harmony/v4.0_2.2.2.0__${FORM_FIX_TOKEN}"
  local CFG="$C/Program Files (x86)/AIL/eApp/EappMain.exe.config"
  [ -f "$CFG" ] || return 1
  if [ -s "$SRC/AtlasEappAddin.dll" ] && [ -s "$SRC/0Harmony.dll" ] && [ -d "$NET" ]; then
    mkdir -p "$G32" "$GH" 2>/dev/null
    cmp -s "$SRC/AtlasEappAddin.dll" "$G32/AtlasEappAddin.dll" || cp -f "$SRC/AtlasEappAddin.dll" "$G32/AtlasEappAddin.dll"
    cmp -s "$SRC/0Harmony.dll" "$GH/0Harmony.dll" || cp -f "$SRC/0Harmony.dll" "$GH/0Harmony.dll"
    if [ -s "$SRC/atlas-toolbar-icons.ttf" ] && [ -d "$C/windows/Fonts" ]; then
      cmp -s "$SRC/atlas-toolbar-icons.ttf" "$C/windows/Fonts/atlas-toolbar-icons.ttf" || cp -f "$SRC/atlas-toolbar-icons.ttf" "$C/windows/Fonts/atlas-toolbar-icons.ttf"
    fi
  fi
  local WANT="AtlasEappAddin, Version=${FORM_FIX_VER}.0, Culture=neutral, PublicKeyToken=${FORM_FIX_TOKEN}"
  if [ -s "$G32/AtlasEappAddin.dll" ] && [ -s "$GH/0Harmony.dll" ]; then
    grep -q "$WANT" "$CFG" 2>/dev/null && return 0
    cp -f "$CFG" "$CFG.form-fix.tmp" || return 1
    FF_WANT="$WANT" /usr/bin/perl -0pi -e '
      s/[ \t]*<appDomainManager(?:Assembly|Type)\b[^>]*>[ \t]*\r?\n//g;
      s/(<runtime>[^\n]*\n)/$1 . "    <appDomainManagerAssembly value=\"$ENV{FF_WANT}\" \/>\n    <appDomainManagerType value=\"AtlasEappAddin.AtlasAppDomainManager\" \/>\n"/e;
    ' "$CFG.form-fix.tmp" 2>/dev/null
    if grep -q "$WANT" "$CFG.form-fix.tmp" 2>/dev/null && grep -q "</configuration>" "$CFG.form-fix.tmp" 2>/dev/null; then
      mv -f "$CFG.form-fix.tmp" "$CFG" && return 0
    fi
    rm -f "$CFG.form-fix.tmp"
    return 1
  fi
  # The add-in is not in place: a config that names it would stop eApp from starting.
  if grep -q "appDomainManager" "$CFG" 2>/dev/null; then
    /usr/bin/perl -0pi -e 's/[ \t]*<appDomainManager(?:Assembly|Type)\b[^>]*>[ \t]*\r?\n//g' "$CFG" 2>/dev/null
  fi
  return 1
}

# ------------------------------------------------------------------ session watcher
# eApp's own updater (online sign-in) replaces EappMain.exe.config with AIL's copy, which does not name the
# add-in, and starts eApp a few seconds later. A check once a minute missed that gap: Nour's eApp ran from
# 12-14 to 12-15 without the add-in and its apps printed fields hundreds of units off. So the launcher runs
# form_fix_watch in the background for the whole session:
#   - every 2 s, put the add-in lines back if the config lost them;
#   - 45 s after each start of eApp's main program, check that the add-in started (it rewrites
#     addin-version.txt on every start). If it did not, tell the user to quit and reopen eApp, and leave
#     $EAPP_HOME/formfix-off so the launcher reports the add-in as "off" to Tally on the next start.
ff_addin_dir() { local d; for d in "$EAPP_HOME"/prefix/drive_c/users/*/AppData/Local/AtlasEappAddin; do [ -d "$d" ] && { printf '%s' "$d"; return 0; }; done; return 1; }
ff_eapp_running() { pgrep -if 'eappmain\.exe|eapp\.exe' >/dev/null 2>&1; }
ff_main_pid() { pgrep -if 'eappmain\.exe' 2>/dev/null | head -1; }
ff_start_epoch() {   # start time of a process, in seconds since 1970
  local s; s=$(LC_ALL=C ps -o lstart= -p "$1" 2>/dev/null | sed 's/  */ /g; s/^ //'); [ -n "$s" ] || return 1
  LC_ALL=C date -j -f "%a %b %d %T %Y" "$s" +%s 2>/dev/null
}
ff_addin_started_since() {   # 0 when the add-in wrote addin-version.txt at or after epoch $1 (10 s grace)
  local d m; d=$(ff_addin_dir) || return 1
  m=$(stat -f %m "$d/addin-version.txt" 2>/dev/null) || return 1
  [ "$m" -ge $(( $1 - 10 )) ]
}
ff_warn_off() {
  osascript -e 'display alert "The form page fix is off in this eApp session" message "Fields on scrolled pages can print in the wrong place on the application.\n\nQuit eApp and open it again from the eApp icon before you write or send an application. If this message comes back, run the eApp for Mac installer again." as critical buttons {"OK"} default button "OK"' >/dev/null 2>&1 &
}
form_fix_watch() {
  local C="$EAPP_HOME/prefix/drive_c"
  local CFG="$C/Program Files (x86)/AIL/eApp/EappMain.exe.config"
  local WANT="AtlasEappAddin, Version=${FORM_FIX_VER}.0, Culture=neutral, PublicKeyToken=${FORM_FIX_TOKEN}"
  local i=0 gone=0 pid seen="" t0=0 checked=1 now
  while [ $i -lt 300 ] && ! ff_eapp_running; do sleep 2; i=$((i+1)); done   # eApp starting: up to 10 min
  while [ $gone -lt 15 ]; do                                                # stop 30 s after eApp is gone
    if [ -f "$CFG" ] && ! grep -q "$WANT" "$CFG" 2>/dev/null; then apply_form_fix; fi
    if ff_eapp_running; then gone=0; else gone=$((gone+1)); fi
    pid=$(ff_main_pid)
    if [ -n "$pid" ] && [ "$pid" != "$seen" ]; then
      seen="$pid"; t0=$(ff_start_epoch "$pid") || t0=$(date +%s); checked=""
    fi
    now=$(date +%s)
    if [ -z "$checked" ] && [ -n "$seen" ] && [ $(( now - t0 )) -ge ${FF_CHECK_AFTER:-45} ]; then
      checked=1
      if kill -0 "$seen" 2>/dev/null; then
        if ff_addin_started_since "$t0"; then rm -f "$EAPP_HOME/formfix-off"
        else : > "$EAPP_HOME/formfix-off"; ff_warn_off; fi
      fi
    fi
    sleep 2
  done
}
