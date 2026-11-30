#!/bin/bash
# drive-watchdog: keeps Matt's Umbrel bind mounts, fstab lines and nightly
# Seagate mirror in place, stops apps before they write to the main SSD, and
# keeps qBittorrent's Mullvad VPN settings in place after app updates.
#
# The Drive Stats app's "watchdog" container runs "run" at boot and every
# minute, so this keeps working after umbrelOS resets /etc. The systemd timer
# below is a second trigger; a lock stops the two overlapping.
#
#   sudo bash drive-watchdog.sh install   install/repair (also re-run after umbrelOS updates)
#   sudo bash drive-watchdog.sh run       one check-and-fix pass (what the timer runs)
#   bash drive-watchdog.sh status         read-only report, no sudo needed
#   sudo bash drive-watchdog.sh views     what each app actually sees at each mount
#   bash drive-watchdog.sh login          quiet login check (prints only when broken)
#
# It never deletes anything. If an app wrote into a mount point while the drive
# was missing, that data is moved aside to <folder>.local-<timestamp>, not removed.
#
# It also checks what each running app actually sees, not just the host: a
# container started before its drive was bound keeps writing to the main SSD
# even after the host mount is fixed (Nov 2026: bitcoind resynced 264G onto
# the main SSD that way). Such a container is stopped and restarted; if it
# still sees the wrong disk after the restart, it stays stopped until reboot.

set -u

HOMEDIR="${DW_HOME:-/home/umbrel}"
U="${DW_UMBREL:-$HOMEDIR/umbrel}"
ETC="${DW_ETC:-/etc}"
DOCKER="${DW_DOCKER:-docker}"
SYSTEMCTL="${DW_SYSTEMCTL:-systemctl}"
SELF="$HOMEDIR/drive-watchdog.sh"
LOG="$HOMEDIR/drive-watchdog.log"
LOCK="${DW_LOCK:-/run/drive-watchdog.lock}"
FSTAB="$ETC/fstab"
UNITDIR="$ETC/systemd/system"
UMBRELD="${DW_UMBRELD:-umbreld}"
QBT_COMPOSE="$U/app-data/qbittorrent/docker-compose.yml"
QBT_WG="$U/app-data/qbittorrent/data/config/wireguard/wg0.conf"
QBT_CONTAINER="qbittorrent_server_1"
REINSTALL="curl -fsSL https://raw.githubusercontent.com/amplastictech/umbrel-drive-stats/main/watchdog/drive-watchdog.sh -o ~/drive-watchdog.sh && sudo bash ~/drive-watchdog.sh install"

# name | bind source | bind target | drive mount point | containers that write there
MOUNTS=(
  "bitcoin|$U/external/btc-node/bitcoin|$U/app-data/bitcoin/data/bitcoin|$U/external/btc-node|bitcoin_app_1"
  "shows|$U/external/Seagate1/Media/Shows|$U/home/Downloads/Shows|$U/external/Seagate1|qbittorrent_server_1 jellyfin_server_1"
  "movies|$U/external/Seagate1/Media/Movies|$U/home/Downloads/Movies|$U/external/Seagate1|qbittorrent_server_1 jellyfin_server_1"
)

log() { echo "$(date '+%F %T') $*" | tee -a "$LOG" >&2; }

trim_log() { [ -f "$LOG" ] && [ "$(wc -l <"$LOG")" -gt 2000 ] && tail -n 1000 "$LOG" >"$LOG.tmp" && mv "$LOG.tmp" "$LOG"; return 0; }

fstab_line() { # $1 source  $2 target  $3 drive mount point
  echo "$1 $2 none bind,nofail,x-systemd.requires-mounts-for=$3 0 0"
}

running() { [ "$($DOCKER inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" = "true" ]; }

PENDING="$HOMEDIR/.drive-watchdog-stopped"   # containers the watchdog stopped and owes a restart

# True if every mount that container $1 writes to is in place.
all_mounts_ok_for() {
  local entry name src dst drive apps
  for entry in "${MOUNTS[@]}"; do
    IFS='|' read -r name src dst drive apps <<<"$entry"
    [[ " $apps " == *" $1 "* ]] && ! mountpoint -q "$dst" && return 1
  done
  return 0
}

HELD="$HOMEDIR/.drive-watchdog-held"   # "<boot id> <container>": restart didn't fix its view, left stopped
BOOT_ID="$(cat "${DW_BOOT_ID_FILE:-/proc/sys/kernel/random/boot_id}" 2>/dev/null)"
PROC="${DW_PROC:-/proc}"

is_held() { [ -s "$HELD" ] && grep -qx "$BOOT_ID $1" "$HELD"; }

# Path inside container $1 where host path $2 shows up ("" if it isn't mounted in).
inner_path() {
  local best="" bestlen=0 src dest
  while IFS='|' read -r src dest; do
    [ -n "$src" ] || continue
    if [ "$2" = "$src" ] || [[ "$2" == "$src"/* ]]; then
      if [ ${#src} -gt $bestlen ]; then best="$dest${2#"$src"}"; bestlen=${#src}; fi
    fi
  done < <($DOCKER inspect -f '{{range .Mounts}}{{.Source}}|{{.Destination}}{{"\n"}}{{end}}' "$1" 2>/dev/null)
  printf '%s' "$best"
}

# False only when running container $1 provably sees host path $2 on a
# different filesystem than drive folder $3 (i.e. it is writing to the main
# SSD). Anything that can't be checked counts as fine.
container_sees_drive() {
  local pid inner want got
  pid="$($DOCKER inspect -f '{{.State.Pid}}' "$1" 2>/dev/null)"
  [ -n "$pid" ] && [ "$pid" != 0 ] || return 0
  inner="$(inner_path "$1" "$2")"
  [ -n "$inner" ] || return 0
  want="$(stat -c %d "$3" 2>/dev/null)" || return 0
  got="$(stat -c %d "$PROC/$pid/root$inner" 2>/dev/null)" || return 0
  [ "$want" = "$got" ]
}

# True if running container $1 sees the right drive for every mount it uses.
container_view_ok() {
  local entry name src dst drive apps
  for entry in "${MOUNTS[@]}"; do
    IFS='|' read -r name src dst drive apps <<<"$entry"
    [[ " $apps " == *" $1 "* ]] || continue
    container_sees_drive "$1" "$dst" "$src" || return 1
  done
  return 0
}

# ---------- one check-and-fix pass ----------
run_once() {
  local entry name src dst drive apps c broken=() to_stop="" owed=""

  for entry in "${MOUNTS[@]}"; do
    IFS='|' read -r name src dst drive apps <<<"$entry"
    mountpoint -q "$dst" || { broken+=("$entry"); to_stop="$to_stop $apps"; }
  done

  # 1. Stop every app that writes to any broken mount, before touching anything.
  for c in $(echo $to_stop | tr ' ' '\n' | sort -u); do
    if running "$c" && $DOCKER stop "$c" >/dev/null 2>&1; then
      echo "$c" >>"$PENDING"; log "stopped $c (a mount it uses is missing)"
    fi
  done

  # 1b. Host mounts can be fine while a container still sees the old folder on
  # the main SSD (it started before the bind). Stop those too.
  for c in $(for entry in "${MOUNTS[@]}"; do IFS='|' read -r name src dst drive apps <<<"$entry"; echo $apps; done | tr ' ' '\n' | sort -u); do
    running "$c" || continue
    all_mounts_ok_for "$c" || continue   # handled by step 1
    container_view_ok "$c" && continue
    if $DOCKER stop "$c" >/dev/null 2>&1; then
      echo "$c" >>"$PENDING"
      log "stopped $c: it sees the main SSD instead of its drive (started before the bind)"
    fi
  done

  # 2. Re-bind each broken mount whose drive is present.
  for entry in "${broken[@]}"; do
    IFS='|' read -r name src dst drive apps <<<"$entry"
    if ! mountpoint -q "$drive" || [ ! -d "$src" ]; then
      log "$name: drive $drive not mounted (or $src missing) - its apps stay stopped, will retry"
      continue
    fi
    # Anything written into the mount point while the drive was missing is
    # moved aside, never deleted.
    if [ -d "$dst" ] && [ -n "$(ls -A "$dst" 2>/dev/null)" ]; then
      local aside="$dst.local-$(date +%Y%m%d-%H%M%S)"
      mv "$dst" "$aside" && log "$name: moved stray local data to $aside (review and delete it yourself)"
    fi
    mkdir -p "$dst" && chown 1000:1000 "$dst"
    if mount --bind "$src" "$dst" && mountpoint -q "$dst"; then
      log "$name: re-bound $src -> $dst"
    else
      log "$name: ERROR bind mount failed - its apps stay stopped"
    fi
  done

  # 3. Restart owed containers only once ALL of their mounts are back, then
  # check what the restarted container really sees. If it still sees the main
  # SSD, stop it again and hold it until the next boot (no stop/start loop).
  if [ -s "$PENDING" ]; then
    for c in $(sort -u "$PENDING"); do
      if is_held "$c"; then
        owed="$owed $c"
      elif all_mounts_ok_for "$c"; then
        $DOCKER start "$c" >/dev/null 2>&1 || { owed="$owed $c"; continue; }
        if container_view_ok "$c"; then
          log "restarted $c"
        else
          $DOCKER stop "$c" >/dev/null 2>&1
          echo "$BOOT_ID $c" >>"$HELD"; owed="$owed $c"
          log "$c: ERROR still sees the main SSD after restart - left stopped; reboot the Umbrel"
        fi
      else
        owed="$owed $c"
      fi
    done
    # Holds from earlier boots no longer apply.
    if [ -s "$HELD" ]; then grep "^$BOOT_ID " "$HELD" >"$HELD.tmp"; mv "$HELD.tmp" "$HELD"; [ -s "$HELD" ] || rm -f "$HELD"; fi
    if [ -n "$owed" ]; then echo $owed | tr ' ' '\n' >"$PENDING"; else rm -f "$PENDING"; fi
  fi

  repair_config
  repair_qbt_vpn
  write_status
  trim_log
}

# ---------- status file for the Drive Stats app (read-only mount there) ----------
STATUS_DIR="$U/drive-watchdog"
write_status() {
  local p mres mts mepoch mstate
  mkdir -p "$STATUS_DIR"
  p="$(problems)"
  mres="$($SYSTEMCTL show seagate-mirror.service -p Result --value 2>/dev/null)"
  mstate="$($SYSTEMCTL show seagate-mirror.service -p ActiveState --value 2>/dev/null)"
  mts="$($SYSTEMCTL show seagate-mirror.service -p ExecMainExitTimestamp --value 2>/dev/null)"
  mepoch="$(date -d "$mts" +%s 2>/dev/null || echo 0)"
  {
    printf '{"last_run": %s, "mirror_result": "%s", "mirror_state": "%s", "mirror_last": %s, "problems": [' \
      "$(date +%s)" "${mres:-unknown}" "${mstate:-unknown}" "${mepoch:-0}"
    local first=1 line
    while IFS= read -r line; do
      [ -z "$line" ] && continue
      [ $first = 1 ] || printf ', '
      first=0
      printf '"%s"' "$(printf '%s' "$line" | sed 's/\\/\\\\/g; s/"/\\"/g')"
    done <<<"$p"
    printf ']}\n'
  } >"$STATUS_DIR/status.json.tmp" && chmod 644 "$STATUS_DIR/status.json.tmp" && mv "$STATUS_DIR/status.json.tmp" "$STATUS_DIR/status.json"
}

# ---------- restore fstab lines and timers wiped by updates ----------
repair_config() {
  local entry name src dst drive apps line
  for entry in "${MOUNTS[@]}"; do
    IFS='|' read -r name src dst drive apps <<<"$entry"
    line="$(fstab_line "$src" "$dst" "$drive")"
    # Any existing line for this target counts (don't duplicate older variants).
    if ! awk -v t="$dst" '$2==t && $0 !~ /^[[:space:]]*#/ {f=1} END{exit !f}' "$FSTAB" 2>/dev/null; then
      [ -s "$FSTAB" ] && [ -n "$(tail -c1 "$FSTAB")" ] && echo >>"$FSTAB"
      echo "$line" >>"$FSTAB" && log "fstab: restored line for $name"
    fi
  done

  local changed=0
  write_unit() { # $1 file  $2 content
    if [ ! -f "$UNITDIR/$1" ] || [ "$(cat "$UNITDIR/$1")" != "$2" ]; then
      mkdir -p "$UNITDIR" && printf '%s\n' "$2" >"$UNITDIR/$1" && changed=1 && log "systemd: wrote $1"
    fi
  }

  write_unit drive-watchdog.service "[Unit]
Description=Umbrel drive watchdog (bind mounts, fstab, mirror timer)
[Service]
Type=oneshot
ExecStart=/bin/bash $SELF run"

  write_unit drive-watchdog.timer "[Unit]
Description=Run the Umbrel drive watchdog at boot and every 2 minutes
[Timer]
OnBootSec=45s
OnUnitActiveSec=2min
[Install]
WantedBy=timers.target"

  if [ -f "$HOMEDIR/mirror-seagate.sh" ]; then
    write_unit seagate-mirror.service "[Unit]
Description=Mirror Seagate1 to Seagate2
[Service]
Type=oneshot
ExecStart=/bin/sh $HOMEDIR/mirror-seagate.sh"

    write_unit seagate-mirror.timer "[Unit]
Description=Nightly Seagate mirror
[Timer]
OnCalendar=*-*-* 03:30 America/Los_Angeles
Persistent=true
[Install]
WantedBy=timers.target"
  fi

  if [ "$changed" = 1 ]; then
    $SYSTEMCTL daemon-reload
  fi
  for t in drive-watchdog.timer seagate-mirror.timer; do
    [ -f "$UNITDIR/$t" ] || continue
    if [ "$($SYSTEMCTL is-enabled "$t" 2>/dev/null)" != "enabled" ] || ! $SYSTEMCTL is-active -q "$t"; then
      $SYSTEMCTL enable --now "$t" >/dev/null 2>&1 && log "systemd: enabled $t"
    fi
  done
}

# ---------- qBittorrent Mullvad VPN (hotio built-in WireGuard) ----------
# A qBittorrent app update replaces its compose file and drops the VPN lines.
# qBittorrent is bound to wg0, so it can't leak meanwhile; this puts the lines
# back and restarts the app through umbreld so the VPN comes back on.
# Only active once wg0.conf exists, so it does nothing on Umbrels without it.

qbt_vpn_enabled() { grep -q 'VPN_ENABLED=true' "$QBT_COMPOSE" 2>/dev/null; }

# True if the running container was started without the VPN settings.
qbt_running_without_vpn() {
  running "$QBT_CONTAINER" || return 1
  ! $DOCKER inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$QBT_CONTAINER" 2>/dev/null | grep -qx 'VPN_ENABLED=true'
}

repair_qbt_vpn() {
  [ -f "$QBT_COMPOSE" ] && [ -s "$QBT_WG" ] || return 0
  # Leave a file Umbrel changed in the last minute alone: an app update may be in progress.
  [ $(( $(date +%s) - $(stat -c %Y "$QBT_COMPOSE") )) -ge 60 ] || return 0

  if ! qbt_vpn_enabled; then
    sed -i -E -e '/^ *server:/,${s#^( *)- PGID=1000$#&\n\1- VPN_ENABLED=true\n\1- VPN_CONF=wg0\n\1- VPN_PROVIDER=generic\n\1- VPN_NAMESERVERS=wg#}' "$QBT_COMPOSE"
    grep -q 'NET_ADMIN' "$QBT_COMPOSE" ||
      sed -i -E -e '/^ *server:/,${s#^( *)restart: on-failure$#&\n\1cap_add:\n\1- NET_ADMIN\n\1sysctls:\n\1- net.ipv4.conf.all.src_valid_mark=1\n\1- net.ipv6.conf.all.disable_ipv6=1#}' "$QBT_COMPOSE"
    if qbt_vpn_enabled && grep -q 'NET_ADMIN' "$QBT_COMPOSE"; then
      log "qbittorrent: re-added Mullvad VPN settings (an app update had removed them)"
    else
      log "qbittorrent: ERROR could not re-add VPN settings - the app's compose layout changed"
      return 0
    fi
  fi

  # Apply the settings by restarting through umbreld, but only when the
  # app's drives are in place (otherwise the mount logic above owns it).
  if qbt_running_without_vpn && all_mounts_ok_for "$QBT_CONTAINER"; then
    if $UMBRELD client apps.restart.mutate --appId qbittorrent >/dev/null 2>&1; then
      log "qbittorrent: restarted so the Mullvad VPN is on again"
    else
      log "qbittorrent: ERROR restart failed - restart it from the Umbrel homepage"
    fi
  fi
}

# ---------- reporting ----------
problems() { # prints one line per problem; no root needed
  local entry name src dst drive apps line
  for entry in "${MOUNTS[@]}"; do
    IFS='|' read -r name src dst drive apps <<<"$entry"
    mountpoint -q "$dst" || echo "$name mount missing ($dst)"
    awk -v t="$dst" '$2==t && $0 !~ /^[[:space:]]*#/ {f=1} END{exit !f}' "$FSTAB" 2>/dev/null || echo "$name fstab line missing"
  done
  [ -f "$UNITDIR/drive-watchdog.timer" ] || echo "watchdog timer missing (wiped by an update?)"
  [ -f "$UNITDIR/seagate-mirror.timer" ] || echo "nightly mirror timer missing"
  [ -s "$PENDING" ] && echo "stopped by the watchdog, waiting for a drive: $(sort -u "$PENDING" | tr '\n' ' ')"
  if [ -s "$HELD" ]; then
    local h
    for h in $(grep "^$BOOT_ID " "$HELD" | cut -d' ' -f2 | sort -u); do
      echo "$h left stopped: it still saw the main SSD after a restart - reboot the Umbrel"
    done
  fi
  if [ -f "$QBT_COMPOSE" ] && [ -s "$QBT_WG" ]; then
    qbt_vpn_enabled || echo "qbittorrent VPN settings missing (watchdog will re-add them)"
    qbt_running_without_vpn && echo "qbittorrent is running without its VPN (torrents are blocked until it restarts)"
  fi
  local d
  for d in "$U"/app-data/bitcoin/data/bitcoin.local-* "$U"/home/Downloads/*.local-*; do
    [ -e "$d" ] && echo "stray local data moved aside, review and delete: $d"
  done
  return 0
}

status() {
  local p
  p="$(problems)"
  if [ -z "$p" ]; then echo "drive-watchdog: all OK"; else echo "drive-watchdog problems:"; echo "$p" | sed 's/^/  - /'; fi
  echo "Recent log:"; tail -n 5 "$LOG" 2>/dev/null | sed 's/^/  /' || echo "  (none)"
}

# What each running app sees at each mount, vs. the drive it should see.
views() {
  local entry name src dst drive apps c pid inner want got
  for entry in "${MOUNTS[@]}"; do
    IFS='|' read -r name src dst drive apps <<<"$entry"
    want="$(stat -c %d "$src" 2>/dev/null)"
    for c in $apps; do
      if ! running "$c"; then echo "$name  $c: not running"; continue; fi
      pid="$($DOCKER inspect -f '{{.State.Pid}}' "$c" 2>/dev/null)"
      inner="$(inner_path "$c" "$dst")"
      if [ -z "$inner" ]; then echo "$name  $c: can't map $dst into the container (not checked)"; continue; fi
      got="$(stat -c %d "$PROC/$pid/root$inner" 2>/dev/null)"
      if [ -z "$got" ] || [ -z "$want" ]; then echo "$name  $c: $inner can't be read (not checked)"
      elif [ "$got" = "$want" ]; then echo "$name  $c: OK ($inner is on the drive)"
      else echo "$name  $c: WRONG ($inner is on the main SSD, not the drive)"; fi
    done
  done
}

login_check() {
  local p
  p="$(problems)"
  [ -z "$p" ] && return 0
  printf '\033[1;31m*** drive-watchdog: %s\033[0m\n' "attention needed"
  echo "$p" | sed 's/^/  - /'
  echo "  Fix: $REINSTALL"
}

install() {
  [ "$(id -u)" = 0 ] || { echo "run with sudo"; exit 1; }
  local here; here="$(readlink -f "$0")"
  [ "$here" != "$(readlink -f "$SELF" 2>/dev/null)" ] && cp "$here" "$SELF"
  chown 1000:1000 "$SELF"; chmod 755 "$SELF"
  touch "$LOG"; chown 1000:1000 "$LOG"

  # Login backstop lives in the home folder, which survives updates.
  local hook='[ -x ~/drive-watchdog.sh ] && ~/drive-watchdog.sh login'
  grep -qF "$hook" "$HOMEDIR/.bashrc" 2>/dev/null || echo "$hook" >>"$HOMEDIR/.bashrc"

  run_once
  echo
  status
}

case "${1:-}" in
  install) install ;;
  run)
    exec 9>"$LOCK"; flock -n 9 || exit 0
    [ "$(id -u)" = 0 ] || { echo "run with sudo"; exit 1; }
    run_once ;;
  status) status ;;
  views)
    [ "$(id -u)" = 0 ] || { echo "run with sudo"; exit 1; }
    views ;;
  login) login_check ;;
  *) sed -n '2,14p' "$0" ;;
esac
