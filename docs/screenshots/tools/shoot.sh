#!/bin/sh
# Take the README's screenshots: start an Emacs with sample sessions,
# capture each scene in a light and a dark theme, and write them to
# docs/screenshots/.  See ../README.md.
#
#   docs/screenshots/tools/shoot.sh [SCENE...]
#
# With no SCENE, all of them.  macOS only: it captures with screencapture,
# which needs Screen Recording permission for your terminal.
set -eu

TOOLS=$(cd "$(dirname "$0")" && pwd)
OUT=$(dirname "$TOOLS")
EMACS=${SHOTS_EMACS:-emacs}
export SHOTS_PACKAGES=${SHOTS_PACKAGES:-$HOME/.config/emacs/.local/straight/build-$("$EMACS" --batch --eval '(princ emacs-version)')}
export SHOTS_WORK=${SHOTS_WORK:-$(mktemp -d -t switchboard-shots)}
mkdir -p "$SHOTS_WORK"
SCENES=${*:-overview helpers subagents new-session stages review next-step auto-fix menubar}

[ -d "$SHOTS_PACKAGES/ghostel" ] || {
  echo "shoot.sh: no ghostel in $SHOTS_PACKAGES; set SHOTS_PACKAGES" >&2; exit 1; }

# A window id for screencapture, from the Emacs's process id.
swiftc -O -o "$SHOTS_WORK/winid" "$TOOLS/winid.swift"
python3 "$TOOLS/make_tx.py" "$SHOTS_WORK/tx"
python3 "$TOOLS/make_tx.py" "$SHOTS_WORK/tx-dark" dark

"$EMACS" -Q -l "$TOOLS/setup.el" -l "$TOOLS/scenes.el" >"$SHOTS_WORK/emacs.log" 2>&1 &
PID=$!
trap 'kill $PID 2>/dev/null' EXIT
i=0
until emacsclient -s sbshots --eval t >/dev/null 2>&1; do
  i=$((i + 1)); [ $i -lt 60 ] || { echo "shoot.sh: Emacs didn't start; see $SHOTS_WORK/emacs.log" >&2; exit 1; }
  sleep 0.5
done

ev() { emacsclient -s sbshots --eval "$1"; }

# shot THEME SCENE FILE: build SCENE under THEME, let the terminals draw, capture.
shot() {
  emacsclient -s sbshots --eval "(progn (shots-theme '$1) (shots-scene-$2) t)" >/dev/null
  sleep 3
  screencapture -x -o -l"$("$SHOTS_WORK/winid" $PID)" "$OUT/$3"
  echo "$3"
}

# The menu bar app: its icon in each state, then its menu. Emacs builds it
# into SHOTS_WORK the first time, which takes a few seconds.
menubar() {
  ev "(progn (shots-theme 'modus-operandi) (switchboard-menubar-mode 1) t)" >/dev/null
  i=0
  until [ "$(ev '(and (process-live-p switchboard--menubar-proc) t)')" = t ]; do
    i=$((i + 1)); [ $i -lt 120 ] || { echo "shoot.sh: the menu bar app didn't start" >&2; exit 1; }
    sleep 1
  done
  app=$(ev '(process-id switchboard--menubar-proc)')
  for state in working to-fix needs-you; do
    ev "(progn (shots-menubar-$state) t)" >/dev/null
    sleep 1
    # macOS draws every icon in one menu bar window: capture the area the
    # app says its icon is in.
    ev '(progn (with-current-buffer " *switchboard-menubar-stderr*" (erase-buffer))
               (process-send-string switchboard--menubar-proc "frame\n") t)' >/dev/null
    sleep 0.5
    area=$(ev '(with-current-buffer " *switchboard-menubar-stderr*"
                 (string-replace " " "," (string-trim (buffer-string))))' | tr -d '"')
    screencapture -x -R"$area" "$OUT/menubar-$state.png"
    echo "menubar-$state.png"
  done
  ev "(progn (shots-menubar-menu) t)" >/dev/null
  sleep 1.5
  screencapture -x -o -l"$("$SHOTS_WORK/winid" "$app" 101)" "$OUT/menubar-menu.png"
  echo menubar-menu.png
  ev "(progn (switchboard-menubar-mode -1) t)" >/dev/null
}

for scene in $SCENES; do
  if [ "$scene" = menubar ]; then menubar; continue; fi
  shot modus-operandi "$scene" "$scene-light.png"
  shot modus-vivendi "$scene" "$scene-dark.png"
done
