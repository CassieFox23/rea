#!/usr/bin/env bash
set -uo pipefail
export LC_ALL=C

out=${1:?usage: macos-env-probe.sh OUTPUT_DIR}
mkdir -p "$out"
work=$(mktemp -d)
sleeper="${RUNNER_TEMP:-$work}/rea-probe-sleeper"
tag=dev.rea.probe
fixture="$HOME/Downloads/rea-probe-fixture.txt"
system_tcc="/Library/Application Support/com.apple.TCC/TCC.db"
user_tcc="$HOME/Library/Application Support/com.apple.TCC/TCC.db"
idle_windows=${PROBE_IDLE_WINDOWS:-5}
idle_seconds=${PROBE_IDLE_SECONDS:-30}
hash_max_bytes=10485760
paths=(
  "$HOME/Library/Preferences"
  "$HOME/Library/LaunchAgents"
  "$HOME/Library/Application Support"
  "$HOME/Library/Caches"
  "$HOME/Library/Keychains"
  "$HOME/Downloads"
  /Library/LaunchAgents
  /Library/LaunchDaemons
  /Library/Preferences
)
categories="files files-hash processes launchctl defaults-domains keychain-services tcc-system tcc-user quarantine"
own_pgid=$(ps -o pgid= -p $$ | tr -d ' ')

count() { grep -c . "$1" 2>/dev/null || true; }

environment_record() {
  {
    echo "date_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    sw_vers | sed -E 's/:[[:space:]]+/=/'
    echo "arch=$(uname -m)"
    echo "kernel=$(uname -r)"
    echo "image_os=${ImageOS:-unknown}"
    echo "image_version=${ImageVersion:-unknown}"
    echo "hv_vmm_present=$(sysctl -n kern.hv_vmm_present 2>/dev/null || echo unknown)"
    echo "hw_model=$(sysctl -n hw.model 2>/dev/null || echo unknown)"
    echo "boottime=$(sysctl -n kern.boottime 2>/dev/null | sed -E 's/^\{ sec = ([0-9]+),.*/\1/')"
    echo "sip=$(csrutil status 2>&1 | tr '\n' ' ')"
    echo "gatekeeper=$(spctl --status 2>&1 | tr '\n' ' ')"
    echo "xcode=$(xcode-select -p 2>&1)"
    echo "node=$(node --version 2>&1)"
    echo "user=$(id -un) uid=$(id -u)"
    echo "bash=$BASH_VERSION"
    echo "idle_windows=$idle_windows"
    echo "idle_seconds=$idle_seconds"
    echo "hash_max_bytes=$hash_max_bytes"
  } > "$out/environment.txt"
}

tcc_rows() {
  local rows
  if rows=$(sqlite3 -readonly "$1" "SELECT service, client, auth_value, IFNULL(indirect_object_identifier, '') FROM access;" 2>&1); then
    [ -n "$rows" ] && printf '%s\n' "$rows" | sort
  elif rows=$(sqlite3 -readonly "$1" 'SELECT service, client, auth_value FROM access;' 2>&1); then
    [ -n "$rows" ] && printf '%s\n' "$rows" | sed 's/$/|?/' | sort
  else
    printf 'unreadable|%s\n' "$(printf '%s' "$rows" | head -1)"
  fi
}

hash_files() {
  local d=$1 f size h
  cut -d'|' -f1,2 "$d/files-detail.txt" |
    while IFS='|' read -r f size; do
      { [ -f "$f" ] && [ ! -L "$f" ] && [ "$size" -le "$hash_max_bytes" ]; } || continue
      h=$(shasum -a 256 < "$f" 2>/dev/null) || continue
      printf '%s|%s\n' "$f" "${h%% *}"
    done | sort > "$d/files-hash.txt"
}

scan() {
  local d="$out/scan-$1" p f
  mkdir -p "$d"
  date -u +%s > "$d/captured-at.txt"
  for p in "${paths[@]}"; do
    [ -d "$p" ] || continue
    find "$p" -maxdepth 4 \( -type f -o -type l \) -print0 2>/dev/null |
      xargs -0 stat -f '%N|%z|%m' 2>/dev/null
  done | sort > "$d/files-detail.txt"
  cut -d'|' -f1 "$d/files-detail.txt" | sort -u > "$d/files.txt"
  hash_files "$d"
  ps -axo pid=,ppid=,pgid=,user=,comm= |
    awk -v g="$own_pgid" '$3 != g { printf "%s %s %s %s", $1, $2, $3, $4; for (i = 5; i <= NF; i++) printf " %s", $i; printf "\n" }' |
    sort -n > "$d/processes-tree.txt"
  cut -d' ' -f4- "$d/processes-tree.txt" | sort > "$d/processes.txt"
  launchctl list 2>/dev/null | awk 'NR > 1 { print $3 }' | sort > "$d/launchctl.txt"
  defaults domains 2>/dev/null | tr ',' '\n' | sed 's/^ *//' | sort > "$d/defaults-domains.txt"
  security dump-keychain 2>/dev/null | sed -n 's/^ *"svce"<blob>=//p' | sort > "$d/keychain-services.txt"
  tcc_rows "$system_tcc" > "$d/tcc-system.txt"
  tcc_rows "$user_tcc" > "$d/tcc-user.txt"
  find "$HOME/Downloads" -maxdepth 2 -type f 2>/dev/null | sort |
    while IFS= read -r f; do
      printf '%s|%s\n' "$f" "$(xattr -p com.apple.quarantine "$f" 2>/dev/null || echo none)"
    done > "$d/quarantine.txt"
}

compare() {
  local a="$out/scan-$1" b="$out/scan-$2" d="$out/diff-$3" c
  mkdir -p "$d"
  for c in $categories; do
    {
      comm -13 "$a/$c.txt" "$b/$c.txt" | sed 's/^/+ /'
      comm -23 "$a/$c.txt" "$b/$c.txt" | sed 's/^/- /'
    } > "$d/$c.txt"
  done
  comm -12 "$a/files.txt" "$b/files.txt" > "$work/common"
  comm -3 "$a/files-detail.txt" "$b/files-detail.txt" |
    sed 's/^[[:space:]]*//' | cut -d'|' -f1 | sort -u |
    comm -12 - "$work/common" | sed 's/^/~ /' >> "$d/files.txt"
}

plant() {
  {
    defaults write "$tag" touched -bool true
    echo "defaults_write_exit=$?"
    mkdir -p "$HOME/Library/LaunchAgents"
    printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>' \
      '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">' \
      '<plist version="1.0"><dict><key>Label</key><string>dev.rea.probe</string><key>ProgramArguments</key><array><string>/usr/bin/true</string></array></dict></plist>' \
      > "$HOME/Library/LaunchAgents/$tag.plist"
    echo "launch_agent_file_exit=$?"
    cp /bin/sleep "$sleeper"
    perl -MPOSIX -e 'POSIX::setsid(); exec @ARGV or die "exec: $!"' "$sleeper" 900 </dev/null >/dev/null 2>&1 &
    sleep 1
    if pgrep -f "$sleeper" >/dev/null; then echo "sleeper_running=yes"; else echo "sleeper_running=no"; fi
    security add-generic-password -s "$tag" -a probe -w not-a-secret
    echo "keychain_add_exit=$?"
    mkdir -p "$HOME/Downloads"
    printf 'fixture\n' > "$fixture"
    xattr -w com.apple.quarantine "0081;$(printf '%x' "$(date +%s)");rea-probe;" "$fixture"
    echo "quarantine_write_exit=$?"
    tccutil reset Microphone
    echo "tccutil_reset_microphone_exit=$?"
    killall cfprefsd 2>/dev/null
    sleep 5
  } > "$out/plant.txt" 2>&1
}

cleanup() {
  {
    defaults delete "$tag"
    echo "defaults_delete_exit=$?"
    rm -f "$HOME/Library/Preferences/$tag.plist" "$HOME/Library/LaunchAgents/$tag.plist" "$fixture"
    echo "rm_exit=$?"
    pkill -f "$sleeper"
    echo "pkill_exit=$?"
    security delete-generic-password -s "$tag" -a probe >/dev/null
    echo "keychain_delete_exit=$?"
    echo "tcc_microphone=not restored, tccutil can only reset"
    killall cfprefsd 2>/dev/null
    sleep 5
  } > "$out/cleanup.txt" 2>&1
}

idle_keys() {
  local d=$1 c
  for c in $categories; do
    case $c in
      files-hash|quarantine) sed 's/^[-+~] //' "$d/$c.txt" | cut -d'|' -f1 ;;
      *) sed 's/^[-+~] //' "$d/$c.txt" ;;
    esac | sed "s/^/$c: /"
  done | sort -u
}

summary() {
  local c i changed new
  : > "$work/seen"
  {
    echo "## macOS environment probe"
    echo
    echo '```'
    cat "$out/environment.txt"
    echo '```'
    echo
    echo "| Category | First idle window | After planting | Left after cleanup |"
    echo "|---|---|---|---|"
    for c in $categories; do
      echo "| $c | $(count "$out/diff-noise-1/$c.txt") | $(count "$out/diff-planted/$c.txt") | $(count "$out/diff-left/$c.txt") |"
    done
    echo
    echo "Idle windows ($idle_windows x $idle_seconds s): changed items per window, and how many no earlier window had changed:"
    echo
    echo "| Window | Changed | New |"
    echo "|---|---|---|"
    i=1
    while [ "$i" -le "$idle_windows" ]; do
      idle_keys "$out/diff-noise-$i" > "$work/window"
      changed=$(count "$work/window")
      new=$(comm -23 "$work/window" "$work/seen" | grep -c . || true)
      sort -u "$work/seen" "$work/window" -o "$work/seen"
      echo "| $i | $changed | $new |"
      i=$((i + 1))
    done
    echo
    echo "TCC rows by service at baseline:"
    echo '```'
    cut -d'|' -f1 "$out/scan-0/tcc-system.txt" | sort | uniq -c | sed 's/^/system /'
    cut -d'|' -f1 "$out/scan-0/tcc-user.txt" | sort | uniq -c | sed 's/^/user /'
    echo '```'
    echo
    echo "Planted items seen after planting, and left after cleanup:"
    echo '```'
    grep -h -E "dev\.rea\.probe|rea-probe|kTCCServiceMicrophone" "$out"/diff-planted/*.txt | sed 's/^/planted /'
    grep -h -E "dev\.rea\.probe|rea-probe|kTCCServiceMicrophone" "$out"/diff-left/*.txt | sed 's/^/left /'
    echo '```'
  } > "$out/summary.md"
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then cat "$out/summary.md" >> "$GITHUB_STEP_SUMMARY"; fi
  cat "$out/summary.md"
}

environment_record
scan 0
i=1
while [ "$i" -le "$idle_windows" ]; do
  sleep "$idle_seconds"
  scan "$i"
  compare $((i - 1)) "$i" "noise-$i"
  i=$((i + 1))
done
base=$idle_windows
plant
scan $((base + 1))
cleanup
scan $((base + 2))
compare "$base" $((base + 1)) planted
compare "$base" $((base + 2)) left
compare 0 "$base" idle-total
summary
rm -rf "$work"
