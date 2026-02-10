#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'USAGE'
Usage:
  scripts/fetch-tabs.sh --app "Google Chrome"
  scripts/fetch-tabs.sh --bundle com.google.Chrome
  scripts/fetch-tabs.sh --prompt --bundle com.google.Chrome
  scripts/fetch-tabs.sh --list

Output (TSV per tab):
  windowTitle<TAB>tabTitle<TAB>tabURL<TAB>isActive<TAB>windowIndex<TAB>tabIndex<TAB>tabID

Notes:
  - Running this will trigger Automation permission prompts if needed.
  - Use --prompt to only trigger permission (minimal query).
USAGE
}

TARGET_ID=""
PROMPT_ONLY=0

normalize_target() {
  local input="${1:-}"
  local lowered
  lowered="$(echo "$input" | tr '[:upper:]' '[:lower:]')"
  case "$lowered" in
    safari|com.apple.safari) echo "com.apple.Safari" ;;
    "google chrome"|chrome|com.google.chrome) echo "com.google.Chrome" ;;
    "google chrome canary"|chrome-canary|com.google.chrome.canary) echo "com.google.Chrome.canary" ;;
    "microsoft edge"|edge|com.microsoft.edgemac) echo "com.microsoft.Edge" ;;
    brave|com.brave.browser) echo "com.brave.Browser" ;;
    vivaldi|com.vivaldi.vivaldi) echo "com.vivaldi.Vivaldi" ;;
    opera|com.operasoftware.opera) echo "com.operasoftware.Opera" ;;
    arc|com.thebrowser.company|company.thebrowser.browser) echo "company.thebrowser.Browser" ;;
    *) echo "$input" ;;
  esac
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --app)
      TARGET_ID="$(normalize_target "${2:-}")"
      shift 2
      ;;
    --bundle)
      TARGET_ID="$(normalize_target "${2:-}")"
      shift 2
      ;;
    --prompt)
      PROMPT_ONLY=1
      shift
      ;;
    --list)
      cat <<'LIST'
Supported bundle IDs:
  com.apple.Safari
  com.google.Chrome
  com.google.Chrome.canary
  com.microsoft.Edge
  com.brave.Browser
  com.vivaldi.Vivaldi
  com.operasoftware.Opera
  company.thebrowser.Browser (Arc)
LIST
      exit 0
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

if [[ -z "$TARGET_ID" ]]; then
  echo "Missing --app or --bundle." >&2
  usage >&2
  exit 1
fi

tmp_err="$(mktemp)"
cleanup() { rm -f "$tmp_err"; }
trap cleanup EXIT

if [[ "$PROMPT_ONLY" -eq 1 ]]; then
  if ! osascript - "$TARGET_ID" 2>"$tmp_err" <<'APPLESCRIPT'
on run argv
  set targetId to item 1 of argv
  if targetId is "com.apple.Safari" then
    tell application id targetId
      try
        set _url to URL of current tab of front window
      end try
    end tell
  else
    tell application id targetId
      try
        set _url to URL of active tab of front window
      end try
    end tell
  end if
end run
APPLESCRIPT
  then
    cat "$tmp_err" >&2
    exit 1
  fi
  exit 0
fi

if ! output="$(osascript - "$TARGET_ID" 2>"$tmp_err" <<'APPLESCRIPT')"; then
on run argv
  set targetId to item 1 of argv
  set isSafari to (targetId is "com.apple.Safari")
  set output to ""
  if isSafari then
    tell application id targetId
      repeat with w in windows
        set wIndex to index of w
        set winTitle to name of w
        set activeIndex to index of current tab of w
        repeat with t in tabs of w
          set tIndex to index of t
          set tabTitle to name of t
          set tabURL to URL of t
          set tabID to ""
          try
            set tabID to id of t
          end try
          set isActive to (tIndex = activeIndex)
          set output to output & winTitle & "\t" & tabTitle & "\t" & tabURL & "\t" & (isActive as string) & "\t" & wIndex & "\t" & tIndex & "\t" & tabID & "\n"
        end repeat
      end repeat
    end tell
  else
    tell application id targetId
      set winList to {}
      try
        set winList to windows
      end try
      set wCounter to 0
      repeat with w in winList
        set wCounter to wCounter + 1
        set wIndex to wCounter
        set winTitle to ""
        try
          set winTitle to title of active tab of w
        on error
          try
            set winTitle to name of w
          end try
        end try
        set tabList to {}
        try
          set tabList to tabs of w
        end try
        set activeIndex to 0
        try
          set activeIndex to index of active tab of w
        end try
        set activeURL to ""
        try
          set activeURL to URL of active tab of w
        end try
        set tCounter to 0
        repeat with t in tabList
          set tCounter to tCounter + 1
          set tIndex to tCounter
          set tabTitle to ""
          set tabURL to ""
          try
            set tabTitle to title of t
          end try
          try
            set tabURL to URL of t
          end try
          set tabID to ""
          try
            set tabID to id of t
          end try
          set isActive to false
          if activeIndex is not 0 then
            set isActive to (tIndex = activeIndex)
          end if
          if isActive is false then
            if activeURL is not "" then
              set isActive to (tabURL = activeURL)
            end if
          end if
          set output to output & winTitle & "\t" & tabTitle & "\t" & tabURL & "\t" & (isActive as string) & "\t" & wIndex & "\t" & tIndex & "\t" & tabID & "\n"
        end repeat
      end repeat
    end tell
  end if
  return output
end run
APPLESCRIPT
  cat "$tmp_err" >&2
  exit 1
fi

printf "%s" "$output"
