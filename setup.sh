#!/usr/bin/env bash
# =============================================================================
#  Friendbox Setup — Interactive Menu
#  curl -fsSL https://raw.githubusercontent.com/xkronusx/friendbox/main/setup.sh | bash
#
#  Requires: Ubuntu 26.04 LTS (Resolute Raccoon) or newer
# =============================================================================

# Note: set -e / set -u intentionally omitted — this is an interactive menu
# script where non-zero exits from grep, [[ tests, and optional commands are
# normal and must not crash the session.

# ── Colours ───────────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; DIM='\033[2m'; RESET='\033[0m'

# ── Paths ─────────────────────────────────────────────────────────────────────
REPO_URL="https://raw.githubusercontent.com/xkronusx/friendbox/main"
INSTALL_DIR="/opt/friendbox"
ENV_FILE="${INSTALL_DIR}/.env"
COMPOSE_FILE="${INSTALL_DIR}/docker-compose.yml"
# Optional user overrides, merged on top of COMPOSE_FILE by every compose call. Auto-update
# replaces docker-compose.yml wholesale but never touches this file.
COMPOSE_OVERRIDE="${INSTALL_DIR}/docker-compose.override.yml"
STATE_FILE="${INSTALL_DIR}/.state"
SELECTED_FILE="${INSTALL_DIR}/.selected_containers"
MERGERFS_MODES_FILE="${INSTALL_DIR}/.mergerfs_modes"
MERGERFS_POOL_FILE="${INSTALL_DIR}/.mergerfs_pool"
DNS_STATE_FILE="${INSTALL_DIR}/.dns_config"
INSTALL_FLAG="${INSTALL_DIR}/.installed"
MEDIA_ROOT="/mnt/media"

# ── Version ───────────────────────────────────────────────────────────────────
FRIENDBOX_VERSION="3.11.0"

# ── Helpers ───────────────────────────────────────────────────────────────────
info()    { echo -e "${CYAN}[INFO]${RESET}  $*"; }
success() { echo -e "${GREEN}[OK]${RESET}    $*"; }
warn()    { echo -e "${YELLOW}[WARN]${RESET}  $*"; }
error()   { echo -e "${RED}[ERROR]${RESET} $*" >&2; }
die()     { error "$*"; exit 1; }

# menu_die is used inside menu-callable functions — shows error but returns to menu
menu_die() { error "$*"; return 1; }

require_root() {
  if [[ $EUID -ne 0 ]]; then
    error "This action must be run as root. Use: sudo friendbox"
    return 1
  fi
}

pause() {
  echo ""
  read -rp "Press [Enter] to return to the menu..."
}

# ── Install state ─────────────────────────────────────────────────────────────
is_installed() {
  [[ -f "$INSTALL_FLAG" ]]
}

mark_installed() {
  _ensure_install_dir
  echo "installed=$(date '+%Y-%m-%d %H:%M:%S')" > "$INSTALL_FLAG"
  _own "$INSTALL_FLAG"
}

mark_uninstalled() {
  rm -f "$INSTALL_FLAG"
}

# chown a path to PUID:PGID (from .env, defaulting to 1000:1000).
# No-ops silently when not root.
_own() {
  [[ $EUID -ne 0 ]] && return 0
  local uid gid
  uid=$(grep '^PUID=' "$ENV_FILE" 2>/dev/null | cut -d= -f2- || true) ; uid="${uid:-1000}"
  gid=$(grep '^PGID=' "$ENV_FILE" 2>/dev/null | cut -d= -f2- || true) ; gid="${gid:-1000}"
  chown "${uid}:${gid}" "$@"
}

# Create the INSTALL_DIR tree and set ownership on every subdirectory.
_ensure_install_dir() {
  mkdir -p "${INSTALL_DIR}"/{config/traefik,scripts}
  _own "${INSTALL_DIR}" \
       "${INSTALL_DIR}/config" \
       "${INSTALL_DIR}/config/traefik" \
       "${INSTALL_DIR}/scripts"
}

# Recursively fix ownership of everything in INSTALL_DIR to PUID:PGID.
# Safe to call on every launch — fast no-op if already correct.
_fix_install_dir_ownership() {   # [--deep]
  [[ $EUID -ne 0 ]] && return 0
  [[ ! -d "$INSTALL_DIR" ]] && return 0
  local deep=false
  [[ "${1:-}" == "--deep" ]] && deep=true

  local uid gid
  uid=$(grep '^PUID=' "$ENV_FILE" 2>/dev/null | cut -d= -f2- || true) ; uid="${uid:-1000}"
  gid=$(grep '^PGID=' "$ENV_FILE" 2>/dev/null | cut -d= -f2- || true) ; gid="${gid:-1000}"

  # Launch-time fixes stay shallow: the state files and scripts (small), and the top of config/.
  # backups/ is root:root 600 by design and is left alone. The recursive pass over the container
  # config folders (which can hold hundreds of thousands of Plex/Jellyfin files) only runs with
  # --deep (provisioning, restore), and only touches files whose owner is actually wrong.
  # config/unifi-db is never touched: MongoDB runs as its own user (999) and the mongo image fixes
  # that folder itself when the container starts; re-owning it under a running mongod breaks writes.
  local _e
  chown "${uid}:${gid}" "${INSTALL_DIR}"
  for _e in "${INSTALL_DIR}"/* "${INSTALL_DIR}"/.[!.]*; do
    [[ -e "$_e" ]] || continue
    case "${_e##*/}" in
      backups|.prev) continue ;;
      config)  chown "${uid}:${gid}" "$_e"; continue ;;
    esac
    chown -R "${uid}:${gid}" "$_e"
  done
  if [[ "$deep" == "true" && -d "${INSTALL_DIR}/config" ]]; then
    find "${INSTALL_DIR}/config" -xdev -path "${INSTALL_DIR}/config/unifi-db" -prune -o \
      \( ! -uid "$uid" -o ! -gid "$gid" \) -exec chown -h "${uid}:${gid}" {} + 2>/dev/null || true
  fi

  # acme.json must be root:root 600 — Traefik v3 runs as root inside the
  # container and needs write access. Exclude it from the PUID:PGID chown.
  local acme="${INSTALL_DIR}/config/traefik/acme.json"
  if [[ -f "$acme" ]]; then
    chown root:root "$acme"
    chmod 600 "$acme"
  fi

  # .env and .dns_config contain API keys and credentials — keep permissions tight
  local dns_cfg="${INSTALL_DIR}/.dns_config"
  [[ -f "$dns_cfg" ]] && chmod 600 "$dns_cfg"
  [[ -f "$ENV_FILE" ]] && chmod 600 "$ENV_FILE"
}

ensure_media_root() {
  # Create MEDIA_ROOT on every interactive launch so it always exists as a
  # mount point for MergerFS, or as a plain directory for single-drive setups.
  # Sets ownership of /mnt and MEDIA_ROOT to PUID:PGID (default 1000:1000).
  # Requires root — silently skipped otherwise.
  [[ $EUID -ne 0 ]] && return 0

  # Read PUID/PGID from .env if it exists, fall back to 1000:1000
  local uid="1000" gid="1000"
  if [[ -f "$ENV_FILE" ]]; then
    local env_uid env_gid
    env_uid=$(grep '^PUID=' "$ENV_FILE" 2>/dev/null | cut -d= -f2- || true)
    env_gid=$(grep '^PGID=' "$ENV_FILE" 2>/dev/null | cut -d= -f2- || true)
    [[ -n "$env_uid" ]] && uid="$env_uid"
    [[ -n "$env_gid" ]] && gid="$env_gid"
  fi

  if [[ ! -d "$MEDIA_ROOT" ]]; then
    mkdir -p "$MEDIA_ROOT"
    success "Created media root directory: ${MEDIA_ROOT}"
  fi

  # Own only MEDIA_ROOT — chowning /mnt itself is too broad and can
  # break other filesystem mounts that rely on root ownership of /mnt.
  chown "${uid}:${gid}" "$MEDIA_ROOT"
}

# Returns 0 (true) if the stack appears to have active containers
is_running() {
  # Must use compose_selected (not bare docker compose) so that profile-gated
  # containers are included — every service in this project is profile-gated,
  # so a call without --profile args would always see nothing and return false.
  compose_selected ps --status running 2>/dev/null | grep -q "running" || return 1
}

# ── Platform helpers ──────────────────────────────────────────────────────────
# Friendbox 3.x requires Ubuntu 26.04 LTS or newer (Linux 7.0+, cgroup v2 only,
# Docker 29). Older releases are rejected, not warned about.
MIN_UBUNTU_VERSION="26.04"

# _kernel_at_least MAJOR MINOR — true when the running kernel is >= MAJOR.MINOR.
# Used to gate features that only exist on newer kernels (e.g. FUSE passthrough
# needs 6.9+). Pure shell, so it behaves the same with GNU or Rust coreutils.
_kernel_at_least() {
  local want_maj="$1" want_min="$2" maj min _rest
  IFS=. read -r maj min _rest <<< "$(uname -r)"
  maj="${maj//[^0-9]/}"; min="${min//[^0-9]/}"
  [[ -n "$maj" ]] || return 1
  [[ -n "$min" ]] || min=0
  (( maj > want_maj || (maj == want_maj && min >= want_min) ))
}

# True when the host runs the unified cgroup v2 hierarchy. Ubuntu 26.04 only
# supports v2 (systemd 259 removed v1).
_cgroup_v2() {
  [[ "$(stat -fc %T /sys/fs/cgroup 2>/dev/null)" == "cgroup2fs" ]]
}

# ── OS requirement ────────────────────────────────────────────────────────────
# True only for Ubuntu >= MIN_UBUNTU_VERSION. Version comparison is done by dpkg,
# so 26.10, 28.04 etc. pass and 24.04 / 25.10 do not.
_os_supported() {
  [[ -f /etc/os-release ]] || return 1
  (
    # shellcheck source=/dev/null
    . /etc/os-release 2>/dev/null || exit 1
    [[ "${ID:-}" == "ubuntu" && -n "${VERSION_ID:-}" ]] || exit 1
    dpkg --compare-versions "$VERSION_ID" ge "$MIN_UBUNTU_VERSION"
  )
}

_os_reject() {
  local os_pretty
  os_pretty=$( . /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-unknown OS}" )
  echo "" >&2
  echo -e "${RED}╔══════════════════════════════════════════════════════════════╗${RESET}" >&2
  echo -e "${RED}║  ✖  Unsupported Operating System                            ║${RESET}" >&2
  echo -e "${RED}╚══════════════════════════════════════════════════════════════╝${RESET}" >&2
  echo "" >&2
  echo -e "  ${BOLD}Detected:${RESET}  ${os_pretty}" >&2
  echo -e "  ${BOLD}Required:${RESET}  Ubuntu ${MIN_UBUNTU_VERSION} LTS (Resolute Raccoon) or newer" >&2
  echo "" >&2
  echo -e "  Friendbox ${FRIENDBOX_VERSION} relies on Linux 7.0+ features (FUSE passthrough, cgroup v2" >&2
  echo -e "  resource controls) and Docker 29, and no longer supports earlier releases." >&2
  echo -e "  Upgrade first:  ${BOLD}sudo do-release-upgrade${RESET}" >&2
  echo "" >&2
  exit 1
}

# Silent when the OS is acceptable; exits otherwise. Runs on every interactive launch.
_os_gate() { _os_supported || _os_reject; }

check_os() {
  _os_supported || _os_reject
  success "OS check passed: $( . /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-Ubuntu}" )"

  # Ubuntu 26.04 only supports the unified cgroup v2 hierarchy, which Docker resource
  # controls and the health report rely on.
  if _cgroup_v2; then
    info "Kernel $(uname -r) · cgroup v2"
  else
    warn "Kernel $(uname -r) is not using cgroup v2 — Docker resource priorities and the"
    warn "health report will not work. Remove 'systemd.unified_cgroup_hierarchy=0' from the"
    warn "kernel command line (/etc/default/grub) and reboot."
  fi

  local _arch
  _arch=$(dpkg --print-architecture 2>/dev/null || uname -m)
  if [[ "$_arch" != "amd64" ]]; then
    warn "Architecture is ${_arch}; Friendbox is written and tested for amd64 (x86_64)."
    warn "Some steps (GPU acceleration, upstream mergerfs, UniFi's database) may not work."
  fi
  if ! _kernel_at_least 7 0; then
    warn "Kernel $(uname -r) is older than 7.0, the kernel Ubuntu 26.04 ships; Friendbox is tuned for 7.0+."
    warn "It will run, but FUSE passthrough needs 6.9+ and is skipped on older kernels."
  fi

  # Friendbox 3.6 is sized for hosts with 16 GB of RAM or more (2 x 4 GiB RAM-backed transcode
  # directories, 1 GiB memory reservations for the media servers, zram swap at 50% of RAM).
  local mem_kib
  mem_kib=$(awk '/^MemTotal:/{print $2}' /proc/meminfo 2>/dev/null || echo 0)
  if [[ "$mem_kib" =~ ^[0-9]+$ ]] && (( mem_kib > 0 && mem_kib < 15 * 1024 * 1024 )); then
    warn "This system has $(awk -v k="$mem_kib" 'BEGIN{printf "%.1f", k/1048576}') GiB of RAM; Friendbox ${FRIENDBOX_VERSION} is sized for 16 GB or more."
    warn "It will run, but expect memory pressure during transcodes and large unpacks."
  fi
  echo ""
}

# ── Container catalogue ───────────────────────────────────────────────────────
CONTAINER_ORDER=(
  traefik portainer
  plex jellyfin
  sonarr radarr prowlarr bazarr lidarr
  qbittorrent qbittorrentvpn delugevpn nzbget
  seerr ombi doplarr
  heimdall
  homeassistant actual
  unifi wgeasy fail2ban filezilla netbootxyz
  teamspeak6 mumble
  ampmc
)

declare -A CONTAINER_NAMES=(
  [traefik]="Traefik"
  [portainer]="Portainer"
  [plex]="Plex"
  [jellyfin]="Jellyfin"
  [sonarr]="Sonarr"
  [radarr]="Radarr"
  [prowlarr]="Prowlarr (nightly)"
  [bazarr]="Bazarr"
  [lidarr]="Lidarr"
  [qbittorrent]="qBittorrent"
  [qbittorrentvpn]="qBittorrentVPN"
  [delugevpn]="DelugeVPN"
  [nzbget]="NZBGet"
  [seerr]="Seerr"
  [ombi]="Ombi"

  [teamspeak6]="TeamSpeak 6"
  [mumble]="Mumble Server"
  [ampmc]="AMP (Game Server Panel)"
  [netbootxyz]="NetbootXYZ"
  [homeassistant]="Home Assistant"
  [filezilla]="FileZilla"
  [heimdall]="Heimdall"
  [fail2ban]="Fail2ban"
  [doplarr]="Doplarr"
  [unifi]="UniFi Network"
  [actual]="Actual Budget"
  [wgeasy]="WireGuard Easy"
)

declare -A CONTAINER_DESC=(
  [traefik]="Reverse proxy + automatic HTTPS (recommended)"
  [portainer]="Docker management UI (recommended)"
  [plex]="Plex media server & player"
  [jellyfin]="Open-source media server (jellyfin/jellyfin)"
  [sonarr]="TV show library manager"
  [radarr]="Movie library manager"
  [prowlarr]="Indexer manager for Sonarr/Radarr/Lidarr"
  [bazarr]="Automatic subtitle downloader"
  [lidarr]="Music library manager"
  [qbittorrent]="Torrent client — no VPN"
  [qbittorrentvpn]="Torrent client — routed through VPN (binhex)"
  [delugevpn]="Deluge torrent client — routed through VPN (binhex)"
  [nzbget]="Usenet download client"
  [seerr]="Media request & discovery manager (Jellyfin, Plex, Emby)"
  [ombi]="Media request manager for Plex, Emby, and Jellyfin"

  [teamspeak6]="TeamSpeak 6 voice server"
  [mumble]="Open-source Mumble voice server"
  [ampmc]="Game server management panel (Minecraft etc.)"
  [netbootxyz]="PXE/network boot server"
  [homeassistant]="Home automation platform (linuxserver)"
  [filezilla]="FTP/SFTP client with browser-based GUI"
  [heimdall]="Simple application dashboard"
  [fail2ban]="Log-based intrusion prevention — bans abusive IPs"
  [doplarr]="Discord bot for media requests via Seerr/Sonarr/Radarr"
  [unifi]="Ubiquiti UniFi network controller"
  [actual]="Local-first personal finance / budgeting"
  [wgeasy]="Self-hosted WireGuard VPN server (inbound — for remote access to your network)"
)

declare -A CONTAINER_CATEGORY=(
  [traefik]="── Core Infrastructure"
  [plex]="── Media Servers"
  [sonarr]="── Library Management"
  [qbittorrent]="── Download Clients"
  [seerr]="── Request Managers"
  [heimdall]="── Dashboards"
  [homeassistant]="── Home Automation & Finance"
  [unifi]="── Network & Security"
  [teamspeak6]="── Voice / Communication"
  [ampmc]="── Game Servers"
)

# ── VPN containers (referenced by service credential menu) ────────────────────
VPN_CONTAINERS=(qbittorrentvpn delugevpn)

# ── Load / save selected containers ──────────────────────────────────────────
load_selected() {
  # Guard: if SELECTED is already populated in this shell session, skip the
  # disk read. get_profile_args calls load_selected on every compose_selected
  # invocation — without this guard, sequential compose calls (pull + up -d)
  # each re-read .selected_containers unnecessarily.
  # save_selected wipes SELECTED before rewriting, which invalidates the cache.
  [[ "${#SELECTED[@]}" -gt 0 ]] && return 0
  declare -gA SELECTED=()
  if [[ -f "$SELECTED_FILE" ]]; then
    local line
    while IFS= read -r line; do
      [[ -n "$line" ]] && SELECTED[$line]=1
    done < "$SELECTED_FILE"
  else
    # No saved selection yet — default traefik + portainer selected
    SELECTED[traefik]=1
    SELECTED[portainer]=1
  fi
}

save_selected() {
  _ensure_install_dir
  local key
  {
    for key in "${CONTAINER_ORDER[@]}"; do
      [[ -n "${SELECTED[$key]+_}" ]] && echo "$key"
    done
  } > "$SELECTED_FILE"
  _own "$SELECTED_FILE"
}

# ── Container selection UI ────────────────────────────────────────────────────
select_containers() {
  load_selected

  while true; do
    clear
    echo -e "${BOLD}${CYAN}"
    echo "╔══════════════════════════════════════════════════════════════════╗"
    echo "║                   📦  Container Selection                       ║"
    echo "╚══════════════════════════════════════════════════════════════════╝"
    echo -e "${RESET}"
    echo -e "  ${DIM}Traefik and Portainer are recommended but optional.${RESET}"
    echo -e "  ${DIM}Without Traefik, services are accessible via direct port only.${RESET}"
    echo -e "  Toggle with the item number. ${BOLD}a${RESET}=all  ${BOLD}n${RESET}=none  ${BOLD}d${RESET}=done"
    echo ""

    local i=1
    declare -A IDX_MAP=()
    local key
    for key in "${CONTAINER_ORDER[@]}"; do
      if [[ -n "${CONTAINER_CATEGORY[$key]+_}" ]]; then
        echo -e "  ${BOLD}${CYAN}${CONTAINER_CATEGORY[$key]}${RESET}"
      fi
      local name="${CONTAINER_NAMES[$key]}"
      local desc="${CONTAINER_DESC[$key]}"
      local chosen=""
      [[ -n "${SELECTED[$key]+_}" ]] && chosen="1"

      if [[ -n "$chosen" ]]; then
        printf "  ${GREEN}[✔]${RESET} ${BOLD}%2d) %-24s${RESET} — %s\n" "$i" "$name" "$desc"
      else
        printf "  [ ] %2d) %-24s — %s\n" "$i" "$name" "$desc"
      fi

      IDX_MAP[$i]=$key
      i=$((i + 1))
    done

    echo ""
    echo -e "  ${BOLD}a)${RESET} Select all   ${BOLD}n)${RESET} Select none   ${BOLD}d)${RESET} Done"
    echo ""
    read -rp "  Choice: " choice

    case "$choice" in
      d|D) break ;;
      a|A)
        for key in "${CONTAINER_ORDER[@]}"; do SELECTED[$key]=1; done ;;
      n|N)
        for key in "${CONTAINER_ORDER[@]}"; do
          unset "SELECTED[$key]" 2>/dev/null || true
        done ;;
      ''|*[!0-9]*)
        warn "Enter a number, a, n, or d."; sleep 1 ;;
      *)
        if [[ -n "${IDX_MAP[$choice]+_}" ]]; then
          local k="${IDX_MAP[$choice]}"
          if [[ -n "${SELECTED[$k]+_}" ]]; then
            unset "SELECTED[$k]"
            # Warn if deselecting Traefik — services won't get HTTPS
            if [[ "$k" == "traefik" ]]; then
              warn "Traefik deselected — services will use direct port access only (no HTTPS)."
              sleep 2
            fi
          else
            SELECTED[$k]=1
          fi
        else
          warn "Invalid number."; sleep 1
        fi ;;
    esac
  done

  save_selected

  echo ""
  info "Selected containers:"
  local key
  for key in "${CONTAINER_ORDER[@]}"; do
    [[ -n "${SELECTED[$key]+_}" ]] && echo "    ✔ ${CONTAINER_NAMES[$key]}"
  done
  # Reminder if no Traefik
  if [[ -z "${SELECTED[traefik]+_}" ]]; then
    echo ""
    warn "Traefik is not selected — services will be accessible via direct port only."
  fi
  # Reminder if VPN containers selected but not yet configured
  local vpn_selected=false
  local k
  for k in "${VPN_CONTAINERS[@]}"; do
    [[ -n "${SELECTED[$k]+_}" ]] && vpn_selected=true
  done
  if [[ "$vpn_selected" == "true" ]]; then
    echo ""
    info "VPN client container(s) selected — use menu option 5 (Service credentials) to set provider credentials (username, password, LAN CIDR) before deploying."
  fi
  # Reminder if Doplarr selected — it requires a Discord bot token and at least
  # one API key (Seerr) to function. Without them it starts but ignores all
  # Discord commands with no useful error in the logs.
  if [[ -n "${SELECTED[doplarr]+_}" ]]; then
    echo ""
    info "Doplarr selected — use menu option 5 (Service credentials) to set the Discord bot token and Seerr API key before deploying."
  fi
  echo ""
  success "Selection saved."

  # Update USE_TRAEFIK and derived URL vars in .env to match the new selection.
  # This ensures Jellyfin and Plex don't reject direct connections when
  # Traefik is not selected.
  if [[ -f "$ENV_FILE" ]]; then
    source "$ENV_FILE" 2>/dev/null || true
    local _use_traefik="false"
    [[ -n "${SELECTED[traefik]+_}" ]] && _use_traefik="true"
    # Inline _env_set since we're outside configure_env here
    _env_set_inline() { _env_put "$1" "$2"; }
    _env_set_inline USE_TRAEFIK "$_use_traefik"

    # Set ROOT_REDIRECT_HOST and ROOT_REDIRECT_PORT — which container serves https://DOMAIN.
    # Priority: portainer > heimdall > jellyfin > plex > seerr > sonarr > first selected.
    # Maps container key → [container_name, internal_port]
    declare -A _RNAME=([portainer]=portainer [heimdall]=heimdall
      [jellyfin]=jellyfin [plex]=plex [seerr]=seerr [sonarr]=sonarr)
    declare -A _RPORT=([portainer]=9000 [heimdall]=80
      [jellyfin]=8096 [plex]=32400 [seerr]=5055 [sonarr]=8989)
    declare -A _RNAME_ALL=(
      [traefik]=traefik     [portainer]=portainer [plex]=plex
      [jellyfin]=jellyfin   [sonarr]=sonarr       [radarr]=radarr
      [prowlarr]=prowlarr   [bazarr]=bazarr       [lidarr]=lidarr
      [qbittorrent]=qbittorrent
      [qbittorrentvpn]=qbittorrentvpn [delugevpn]=delugevpn [nzbget]=nzbget
      [seerr]=seerr [ombi]=ombi
      [heimdall]=heimdall       [filezilla]=filezilla
      [unifi]=unifi         [actual]=actual       [wgeasy]=wgeasy
      [ampmc]=ampmc         [netbootxyz]=netbootxyz)
    declare -A _RPORT_ALL=(
      [traefik]=8080     [portainer]=9000  [plex]=32400
      [jellyfin]=8096    [sonarr]=8989     [radarr]=7878
      [prowlarr]=9696    [bazarr]=6767     [lidarr]=8686
      [qbittorrent]=8080
      [qbittorrentvpn]=8080 [delugevpn]=8112 [nzbget]=6789
      [seerr]=5055   [ombi]=3579
      [heimdall]=80    [filezilla]=3000
      [unifi]=8443       [actual]=5006    [wgeasy]=51821
      [ampmc]=8080       [netbootxyz]=3000)
    local _redir_name="" _redir_port=""
    local _redir_set=false
    for _cand in portainer heimdall jellyfin plex seerr sonarr; do
      if [[ -n "${SELECTED[$_cand]+_}" ]]; then
        _redir_name="${_RNAME[$_cand]}"
        _redir_port="${_RPORT[$_cand]}"
        _redir_set=true
        break
      fi
    done
    if [[ "$_redir_set" == "false" ]]; then
      local _k
      for _k in "${CONTAINER_ORDER[@]}"; do
        if [[ -n "${SELECTED[$_k]+_}" && -n "${_RNAME_ALL[$_k]+_}" ]]; then
          _redir_name="${_RNAME_ALL[$_k]}"
          _redir_port="${_RPORT_ALL[$_k]}"
          break
        fi
      done
    fi
    _env_set_inline ROOT_REDIRECT_HOST "$_redir_name"
    _env_set_inline ROOT_REDIRECT_PORT "$_redir_port"
  fi

  _remove_leftover_containers
}

# ── Profile args for docker compose ──────────────────────────────────────────
get_profile_args() {
  load_selected
  local args=()
  local key
  for key in "${CONTAINER_ORDER[@]}"; do
    [[ -n "${SELECTED[$key]+_}" ]] && args+=(--profile "$key")
  done
  printf '%s\n' "${args[@]}"
}

compose_selected() {
  # Build profile args directly from the already-loaded SELECTED array,
  # avoiding a get_profile_args subshell + read-back loop on every Docker call.
  load_selected
  local profile_args=() key
  for key in "${CONTAINER_ORDER[@]}"; do
    [[ -n "${SELECTED[$key]+_}" ]] && profile_args+=(--profile "$key")
  done
  _compose_file_args
  docker compose "${_CF[@]}" --env-file "$ENV_FILE" "${profile_args[@]}" "$@"
}

# Sets _CF to the compose file arguments: the stack file plus the user's override when present.
_compose_file_args() {
  _CF=(-f "$COMPOSE_FILE")
  [[ -f "$COMPOSE_OVERRIDE" ]] && _CF+=(-f "$COMPOSE_OVERRIDE")
  return 0
}

# ── Fetch helper ──────────────────────────────────────────────────────────────
fetch_remote() {
  local path="$1" dest="$2"
  if ! curl -fsSL "${REPO_URL}/${path}" -o "${dest}"; then
    error "Failed to fetch ${path} from repo."
    return 1
  fi
  return 0
}

# ── Update rollback ───────────────────────────────────────────────────────────
# Before an update replaces /usr/local/bin/friendbox or docker-compose.yml, the files being
# replaced are kept in ${INSTALL_DIR}/.prev (root-only: a root script must never be run from a
# folder another user can write). Taken once per run and only when something actually differs,
# so a "nothing changed" sync never overwrites the saved copy with the current one.
PREV_DIR="${INSTALL_DIR}/.prev"
_snapshot_prev() {
  [[ -n "${_PREV_SNAPPED:-}" ]] && return 0
  [[ $EUID -eq 0 && -d "$INSTALL_DIR" ]] || return 0
  [[ -f /usr/local/bin/friendbox || -f "$COMPOSE_FILE" ]] || return 0
  mkdir -p "$PREV_DIR" 2>/dev/null || return 0
  chown root:root "$PREV_DIR"; chmod 700 "$PREV_DIR"
  [[ -f /usr/local/bin/friendbox ]] && cp -p /usr/local/bin/friendbox "${PREV_DIR}/friendbox"
  [[ -f "$COMPOSE_FILE" ]]          && cp -p "$COMPOSE_FILE" "${PREV_DIR}/docker-compose.yml"
  printf '%s\n' "$FRIENDBOX_VERSION" > "${PREV_DIR}/version"
  _PREV_SNAPPED=1
  return 0
}

# Menu 20. Swaps the saved copy with the live files (so running it twice returns to the newer
# version), turns auto-update off so the next launch does not undo it, then relaunches.
rollback_update() {
  require_root || return 1
  local pf="${PREV_DIR}/friendbox" pc="${PREV_DIR}/docker-compose.yml" pv
  if [[ ! -f "$pf" && ! -f "$pc" ]]; then
    warn "No earlier version is saved yet."
    info "A copy is kept automatically the next time an update changes setup.sh or docker-compose.yml."
    return 0
  fi
  pv=$(cat "${PREV_DIR}/version" 2>/dev/null || echo unknown)
  local s_diff=false c_diff=false
  [[ -f "$pf" ]] && ! cmp -s "$pf" /usr/local/bin/friendbox && s_diff=true
  [[ -f "$pc" ]] && ! cmp -s "$pc" "$COMPOSE_FILE" && c_diff=true
  if [[ "$s_diff" == "false" && "$c_diff" == "false" ]]; then
    info "The saved copy is identical to the current files — nothing to roll back."
    return 0
  fi
  # Validate the saved files before touching anything live.
  if [[ "$s_diff" == "true" ]]; then
    if [[ "$(wc -c < "$pf" 2>/dev/null || echo 0)" -lt 1000 ]] || ! grep -q '^FRIENDBOX_VERSION=' "$pf" || ! bash -n "$pf" 2>/dev/null; then
      error "The saved script copy is damaged — not rolling back."; return 1
    fi
  fi
  if [[ "$c_diff" == "true" ]]; then
    if [[ "$(wc -c < "$pc" 2>/dev/null || echo 0)" -lt 1000 ]]; then
      error "The saved compose file copy is damaged — not rolling back."; return 1
    fi
    if python3 -c "import yaml" 2>/dev/null && ! python3 -c "import yaml,sys; yaml.safe_load(open(sys.argv[1]))" "$pc" 2>/dev/null; then
      error "The saved compose file copy is not valid YAML — not rolling back."; return 1
    fi
  fi
  echo ""
  echo -e "${BOLD}Roll back the last update${RESET}"
  echo "  Current version : ${FRIENDBOX_VERSION}"
  echo "  Saved version   : ${pv}"
  echo "  Will restore    : $([[ "$s_diff" == "true" ]] && echo -n 'script  ')$([[ "$c_diff" == "true" ]] && echo -n 'docker-compose.yml')"
  echo ""
  warn "Auto-update will be switched OFF (AUTO_UPDATE=0 in .env) so the next launch does not undo this."
  if [[ "$s_diff" == "true" ]] && ! grep -q 'AUTO_UPDATE' "$pf"; then
    warn "The saved script (${pv}) predates the AUTO_UPDATE switch, so it will update itself again at its next"
    warn "launch. Start it with: sudo friendbox --skip-update"
  fi
  info "Containers keep running as they are; use Redeploy (option 12) to apply a restored compose file."
  read -rp "Roll back? [y/N] " _yn
  [[ "$_yn" =~ ^[Yy]$ ]] || { info "Aborted."; return 0; }

  local tmp; tmp=$(mktemp -d "${INSTALL_DIR}/.rollback.XXXXXX") || { error "Could not create a temp folder."; return 1; }
  [[ -f /usr/local/bin/friendbox ]] && cp -p /usr/local/bin/friendbox "${tmp}/friendbox"
  [[ -f "$COMPOSE_FILE" ]]          && cp -p "$COMPOSE_FILE" "${tmp}/docker-compose.yml"
  if [[ "$s_diff" == "true" ]]; then
    cp -p "$pf" /usr/local/bin/friendbox.rb && chmod 755 /usr/local/bin/friendbox.rb \
      && mv -f /usr/local/bin/friendbox.rb /usr/local/bin/friendbox || { error "Could not restore the script."; rm -rf "$tmp"; return 1; }
  fi
  if [[ "$c_diff" == "true" ]]; then
    cp -p "$pc" "${COMPOSE_FILE}.rb" && mv -f "${COMPOSE_FILE}.rb" "$COMPOSE_FILE" \
      || { error "Could not restore the compose file."; rm -rf "$tmp"; return 1; }
    _own "$COMPOSE_FILE"
  fi
  # Newer files become the saved copy (so a second rollback undoes this one).
  [[ -f "${tmp}/friendbox" ]]            && mv -f "${tmp}/friendbox" "$pf"
  [[ -f "${tmp}/docker-compose.yml" ]]   && mv -f "${tmp}/docker-compose.yml" "$pc"
  printf '%s\n' "$FRIENDBOX_VERSION" > "${PREV_DIR}/version"
  rm -rf "$tmp"
  _env_put AUTO_UPDATE 0
  success "Rolled back to ${pv}. Auto-update is off."
  info "Run this option again to return to ${FRIENDBOX_VERSION}; set AUTO_UPDATE=1 in .env to resume updates."
  if [[ "$c_diff" == "true" && -f "$ENV_FILE" ]]; then
    ( source "$ENV_FILE" 2>/dev/null || true
      [[ -n "${TRAEFIK_ACME_PROVIDER:-}" ]] && _traefik_write_config 2>/dev/null
      [[ -n "${JELLYFIN_HW_ACCEL:-}" && "${JELLYFIN_HW_ACCEL}" != "none" ]] && _jellyfin_hw_apply "${JELLYFIN_HW_ACCEL}" 2>/dev/null
      true )
  fi
  if [[ "$s_diff" == "true" ]]; then
    info "Relaunching the restored script..."
    pause
    exec /usr/local/bin/friendbox --skip-update
  fi
  return 0
}

# ── Startup auto-update ───────────────────────────────────────────────────────
# Called once at launch (before the menu). Downloads the latest versions of all
# repo-managed files, then re-execs the updated friendbox script so the rest of
# the session runs on fresh code. Passes --skip-update to the new process so it
# doesn't loop.  Skipped entirely when not root or when offline.
auto_update() {
  [[ $EUID -ne 0 ]] && return 0
  # Skip on first-time runs — nothing is installed yet, the compose file and
  # .env don't exist, so there's nothing useful to update or re-apply.
  is_installed || return 0

  # Opt-out: AUTO_UPDATE=0 in .env stops the launch-time download of setup.sh
  # and docker-compose.yml from the repo's main branch (which runs as root).
  # Read with grep, never sourced, so a bad .env line cannot run code here.
  local _au
  _au=$(grep -m1 '^AUTO_UPDATE=' "$ENV_FILE" 2>/dev/null | cut -d= -f2- | tr -d '"'"'"' \r')
  case "${_au,,}" in
    0|false|no|off)
      echo -e "${DIM}[INFO]  Auto-update is off (AUTO_UPDATE=${_au} in ${ENV_FILE}).${RESET}"
      return 0 ;;
  esac

  # Rate-limit GitHub checks to once per hour. If the cache file exists and
  # is less than 3600 seconds old, skip the network calls entirely.
  # The cache is invalidated immediately whenever an update is actually applied.
  local _update_cache="${INSTALL_DIR}/.last_update_check"
  if [[ -f "$_update_cache" ]]; then
    local _now _last _age
    _now=$(date +%s 2>/dev/null || echo 0)
    _last=$(cat "$_update_cache" 2>/dev/null || echo 0)
    _age=$(( _now - _last ))
    if [[ "$_age" -lt 3600 ]]; then
      return 0
    fi
  fi

  echo -e "${CYAN}[INFO]${RESET}  Checking for updates..."
  _ensure_install_dir

  # Download both files in parallel — they are independent, so there is no
  # reason to wait for the first before starting the second. Halves the
  # worst-case download time from ~20s to ~10s on slow connections.
  local script_pid compose_pid script_rc=0 compose_rc=0
  curl -fsSL --max-time 10 "${REPO_URL}/setup.sh" \
      -o "/usr/local/bin/friendbox.new" 2>/dev/null &
  script_pid=$!
  curl -fsSL --max-time 10 "${REPO_URL}/docker-compose.yml" \
      -o "${COMPOSE_FILE}.new" 2>/dev/null &
  compose_pid=$!
  wait "$script_pid"  || script_rc=$?
  wait "$compose_pid" || compose_rc=$?

  if [[ $script_rc -ne 0 || $compose_rc -ne 0 ]]; then
    echo -e "${YELLOW}[WARN]${RESET}  Could not reach GitHub - running with local files."
    rm -f "/usr/local/bin/friendbox.new" "${COMPOSE_FILE}.new"
    # Back off instead of waiting up to 10s on every launch while offline: stamp the
    # cache as if the last check was 50 minutes ago, so the next attempt is in ~10 min.
    echo $(( $(date +%s 2>/dev/null || echo 0) - 3000 )) > "$_update_cache" 2>/dev/null || true
    return 0
  fi

  # Validate downloads before replacing live files
  local compose_size script_size
  compose_size=$(wc -c < "${COMPOSE_FILE}.new" 2>/dev/null || echo 0)
  script_size=$(wc -c < "/usr/local/bin/friendbox.new" 2>/dev/null || echo 0)
  if [[ "$compose_size" -lt 1000 || "$script_size" -lt 1000 ]]; then
    echo -e "${YELLOW}[WARN]${RESET}  Downloaded files too small — possible truncated download. Skipping update."
    rm -f "/usr/local/bin/friendbox.new" "${COMPOSE_FILE}.new"
    return 0
  fi
  if ! bash -n /usr/local/bin/friendbox.new 2>/dev/null; then
    echo -e "${YELLOW}[WARN]${RESET}  Downloaded script failed syntax check — skipping update."
    rm -f "/usr/local/bin/friendbox.new" "${COMPOSE_FILE}.new"
    return 0
  fi
  if python3 -c "import yaml" 2>/dev/null; then
    if ! python3 -c "import yaml, sys; yaml.safe_load(open(sys.argv[1]))" \
        "${COMPOSE_FILE}.new" 2>/dev/null; then
      echo -e "${YELLOW}[WARN]${RESET}  Downloaded docker-compose.yml failed YAML parse — skipping update."
      rm -f "/usr/local/bin/friendbox.new" "${COMPOSE_FILE}.new"
      return 0
    fi
  fi

  # Check script version — if identical, no re-exec needed for the script itself.
  local new_ver
  new_ver=$(grep '^FRIENDBOX_VERSION=' /usr/local/bin/friendbox.new 2>/dev/null \
    | cut -d= -f2 | tr -d '"' || echo "unknown")
  local script_changed=true
  [[ -n "$new_ver" && "$new_ver" != "unknown" && "$new_ver" == "$FRIENDBOX_VERSION" ]] \
    && script_changed=false

  # Check compose file independently — it can change without a version bump
  # (e.g. image pin updates, label fixes). Compare checksums to detect real changes.
  local compose_changed=true
  if [[ -f "$COMPOSE_FILE" ]]; then
    local old_sum new_sum
    old_sum=$(md5sum "$COMPOSE_FILE"       2>/dev/null | cut -d' ' -f1)
    new_sum=$(md5sum "${COMPOSE_FILE}.new" 2>/dev/null | cut -d' ' -f1)
    [[ -n "$old_sum" && "$old_sum" == "$new_sum" ]] && compose_changed=false
  fi

  # If neither file changed, skip everything — no re-exec, no update notice.
  if [[ "$script_changed" == "false" && "$compose_changed" == "false" ]]; then
    rm -f /usr/local/bin/friendbox.new "${COMPOSE_FILE}.new"
    # Record the timestamp so the next launch skips the network check
    date +%s > "$_update_cache" 2>/dev/null || true
    echo -e "${CYAN}[INFO]${RESET}  Already up to date (v${FRIENDBOX_VERSION})."
    return 0
  fi
  # An update was found — invalidate the cache so the new version is checked
  # on the next launch after re-exec (avoids a stale 1-hour window post-update).
  rm -f "$_update_cache"

  _snapshot_prev   # keep the files about to be replaced, for menu option 20

  # Apply compose file if it changed; otherwise discard the download.
  if [[ "$compose_changed" == "true" ]]; then
    mv "${COMPOSE_FILE}.new" "${COMPOSE_FILE}"
    _own "${COMPOSE_FILE}"
  else
    rm -f "${COMPOSE_FILE}.new"
  fi

  # Re-apply Traefik/Jellyfin patches whenever the compose file changed.
  # A fresh compose from GitHub resets certresolver labels and HW accel blocks.
  if [[ "$compose_changed" == "true" && -f "$ENV_FILE" ]]; then
    source "$ENV_FILE" 2>/dev/null || true
    if [[ -n "${TRAEFIK_ACME_PROVIDER:-}" ]]; then
      _traefik_write_config 2>/dev/null || true
    fi
    if [[ -n "${JELLYFIN_HW_ACCEL:-}" && "${JELLYFIN_HW_ACCEL}" != "none" ]]; then
      _jellyfin_hw_apply "${JELLYFIN_HW_ACCEL}" 2>/dev/null || true
    fi
  fi

  # Script re-exec is only needed when the script itself changed.
  # If only the compose changed, the running script is already current —
  # patches have been applied above and the session can continue without restart.
  if [[ "$script_changed" == "false" ]]; then
    if [[ "$compose_changed" == "true" ]]; then
      printf 'docker-compose.yml\n' > "${INSTALL_DIR}/.update_notice"
      _own "${INSTALL_DIR}/.update_notice"
      # Regenerate redeploy.sh even on compose-only updates — the heredoc
      # in the running script is authoritative and may have diverged from disk.
      if [[ -f "${INSTALL_DIR}/scripts/redeploy.sh" ]]; then
        generate_redeploy_sh 2>/dev/null || true
      fi
    fi
    # Record check timestamp — compose was updated, script is current
    date +%s > "$_update_cache" 2>/dev/null || true
    return 0
  fi

  # Script changed — write update notice, replace binary, and re-exec.
  local notice_items="docker-compose.yml\n/usr/local/bin/friendbox\n"
  [[ "$compose_changed" == "false" ]] && notice_items="/usr/local/bin/friendbox\n"
  printf "$notice_items" > "${INSTALL_DIR}/.update_notice"
  # new_ver already set above — append it so the menu shows which version was just pulled
  [[ -n "$new_ver" && "$new_ver" != "unknown" ]] && printf 'Version: %s\n' "$new_ver" >> "${INSTALL_DIR}/.update_notice"
  _own "${INSTALL_DIR}/.update_notice"

  mv /usr/local/bin/friendbox.new /usr/local/bin/friendbox
  chmod +x /usr/local/bin/friendbox

  # Regenerate the standalone redeploy helper from the new script's embedded
  # heredoc before re-exec — otherwise the old on-disk copy persists until the
  # next full_install or ensure_acme call.
  if [[ -f "${INSTALL_DIR}/scripts/redeploy.sh" ]]; then
    generate_redeploy_sh 2>/dev/null || true
  fi

  exec /usr/local/bin/friendbox --skip-update "$@"
}

sync_repo() {
  require_root
  echo ""
  echo -e "${BOLD}Syncing latest files from GitHub...${RESET}"
  echo ""
  _ensure_install_dir

  local script_ok=0 compose_ok=0

  printf "  %-34s " "friendbox script"
  if fetch_remote "setup.sh" "/usr/local/bin/friendbox.new" 2>/dev/null; then
    if ! bash -n /usr/local/bin/friendbox.new 2>/dev/null; then
      rm -f /usr/local/bin/friendbox.new
      echo -e "${RED}[FAILED]${RESET} (syntax check failed — file may be corrupt)"
    else
      cmp -s /usr/local/bin/friendbox.new /usr/local/bin/friendbox || _snapshot_prev
      mv /usr/local/bin/friendbox.new /usr/local/bin/friendbox
      chmod +x /usr/local/bin/friendbox
      echo -e "${GREEN}[OK]${RESET}"
      script_ok=1
    fi
  else
    rm -f /usr/local/bin/friendbox.new
    echo -e "${RED}[FAILED]${RESET}"
  fi

  printf "  %-34s " "docker-compose.yml"
  if fetch_remote "docker-compose.yml" "${COMPOSE_FILE}.new" 2>/dev/null; then
    local _csize; _csize=$(wc -c < "${COMPOSE_FILE}.new" 2>/dev/null || echo 0)
    if [[ "$_csize" -lt 1000 ]]; then
      rm -f "${COMPOSE_FILE}.new"
      echo -e "${RED}[FAILED]${RESET} (download too small — likely truncated)"
    elif python3 -c "import yaml" 2>/dev/null && \
         ! python3 -c "import yaml, sys; yaml.safe_load(open(sys.argv[1]))" \
             "${COMPOSE_FILE}.new" 2>/dev/null; then
      rm -f "${COMPOSE_FILE}.new"
      echo -e "${RED}[FAILED]${RESET} (YAML parse failed — file may be corrupt)"
    else
      cmp -s "${COMPOSE_FILE}.new" "$COMPOSE_FILE" || _snapshot_prev
      mv "${COMPOSE_FILE}.new" "${COMPOSE_FILE}"
      _own "${COMPOSE_FILE}"
      echo -e "${GREEN}[OK]${RESET}"
      compose_ok=1
    fi
  else
    rm -f "${COMPOSE_FILE}.new"
    echo -e "${RED}[FAILED]${RESET}"
  fi
  echo ""
  if [[ $script_ok -eq 1 && $compose_ok -eq 1 ]]; then
    success "Sync complete. Run option 12 (Redeploy) to apply any image changes."
  elif [[ $script_ok -eq 0 && $compose_ok -eq 0 ]]; then
    warn "Sync failed. Check your internet connection."
    return 1
  else
    warn "Partial sync - check your internet connection."
  fi

  # Re-apply Traefik config patches if the compose file was replaced.
  # A fresh docker-compose.yml from GitHub has all certresolver labels intact —
  # for DuckDNS installs those labels must be stripped again, and for all providers
  # TRAEFIK_CERT_RESOLVER must be set to "letsencrypt".  Calling _traefik_write_config
  # here ensures the compose file and .env stay in sync after every sync.
  if [[ $compose_ok -eq 1 && -f "$ENV_FILE" ]]; then
    source "$ENV_FILE" 2>/dev/null || true
    if [[ -n "${TRAEFIK_ACME_PROVIDER:-}" ]]; then
      _traefik_write_config && info "Traefik config re-applied to updated docker-compose.yml."
    fi
    # Re-apply Jellyfin HW accel patch if one was previously configured.
    # A fresh compose file from GitHub resets the jellyfin service to software
    # transcoding — re-patching here keeps the user's HW accel setting intact.
    if [[ -n "${JELLYFIN_HW_ACCEL:-}" && "${JELLYFIN_HW_ACCEL}" != "none" ]]; then
      _jellyfin_hw_apply "${JELLYFIN_HW_ACCEL}" \
        && info "Jellyfin HW accel (${JELLYFIN_HW_ACCEL}) re-applied to updated docker-compose.yml."
    fi
  fi
  # Regenerate the standalone redeploy helper so it stays in sync with the
  # updated setup script — the helper is embedded as a heredoc in setup.sh and
  # can change between releases.
  if [[ -f "${INSTALL_DIR}/scripts/redeploy.sh" ]]; then
    generate_redeploy_sh 2>/dev/null || true
    info "redeploy.sh regenerated."
  fi
}

# ── Docker apt repository ─────────────────────────────────────────────────────
# Writes Docker's repo as a deb822 .sources file (the format Docker documents for
# Ubuntu) using the current release codename. Also removes the
# legacy docker.list / docker.gpg pair that earlier Friendbox versions created.
_docker_repo_write() {
  local codename arch
  codename=$(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}")
  arch=$(dpkg --print-architecture)
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc || return 1
  chmod a+r /etc/apt/keyrings/docker.asc
  cat > /etc/apt/sources.list.d/docker.sources << DOCKERSRC
Types: deb
URIs: https://download.docker.com/linux/ubuntu
Suites: ${codename}
Components: stable
Architectures: ${arch}
Signed-By: /etc/apt/keyrings/docker.asc
DOCKERSRC
  rm -f /etc/apt/sources.list.d/docker.list /etc/apt/keyrings/docker.gpg
}

# After an in-place release upgrade (24.04 -> 26.04) third-party apt sources are
# normally disabled, or still point at the old codename. If this machine used
# Docker's repo before and its source is not valid for THIS release, rewrite it.
# Does nothing when Docker came from Ubuntu's own archive.
_docker_repo_repair() {
  [[ $EUID -eq 0 ]] || return 0
  command -v docker &>/dev/null || return 0
  local dir="/etc/apt/sources.list.d" codename
  codename=$(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}")

  # Any leftover Docker source file (current, legacy, or a release-upgrade backup)?
  local had_repo=false f
  for f in "$dir"/docker.sources "$dir"/docker.list "$dir"/docker.list.* "$dir"/docker.sources.*; do
    [[ -e "$f" ]] && had_repo=true
  done
  [[ "$had_repo" == "true" ]] || return 0

  # Already correct? (new-format file, this codename, not disabled)
  if [[ -f "$dir/docker.sources" ]] \
     && grep -qE "^Suites:[[:space:]]*${codename}[[:space:]]*$" "$dir/docker.sources" \
     && ! grep -qiE '^Enabled:[[:space:]]*no' "$dir/docker.sources" \
     && [[ ! -f "$dir/docker.list" ]]; then
    return 0
  fi

  info "Docker apt source is missing or not valid for ${codename} — rewriting it..."
  if _docker_repo_write; then
    apt-get update -qq 2>/dev/null || true
    success "Docker apt source now targets '${codename}'."
  else
    warn "Could not refresh Docker's apt source (no network?). Docker updates via apt may be unavailable."
  fi
}

# ── Dependency checks ─────────────────────────────────────────────────────────
check_deps() {
  _docker_repo_repair
  local missing=()
  local cmd
  for cmd in docker curl; do
    command -v "$cmd" &>/dev/null || missing+=("$cmd")
  done
  if ! docker compose version &>/dev/null 2>&1; then
    missing+=("docker-compose-plugin")
  fi
  command -v htpasswd &>/dev/null || missing+=("apache2-utils")

  if [[ ${#missing[@]} -gt 0 ]]; then
    warn "Missing dependencies: ${missing[*]}"
    read -rp "Install them now? [y/N] " yn
    [[ "$yn" =~ ^[Yy]$ ]] || die "Cannot continue without dependencies."

    apt-get update -qq

    # Install docker-ce (official) rather than docker.io (Ubuntu-packaged)
    if ! command -v docker &>/dev/null; then
      info "Installing Docker CE (official)..."
      apt-get install -y ca-certificates curl gnupg
      if _docker_repo_write; then
        apt-get update -qq
        apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
      else
        warn "Could not reach download.docker.com — falling back to Ubuntu's docker.io packages."
        apt-get install -y docker.io docker-compose-v2
      fi
    fi

    # Install remaining missing packages
    local pkgs=()
    command -v curl     &>/dev/null || pkgs+=(curl)
    command -v htpasswd &>/dev/null || pkgs+=(apache2-utils)
    [[ ${#pkgs[@]} -gt 0 ]] && apt-get install -y "${pkgs[@]}"

    success "Dependencies installed."
  else
    success "All dependencies satisfied."
  fi

  # ── Diagnostic tools — installed unconditionally so they are present on
  #    existing installs that already had Docker/curl/htpasswd. ─────────────────
  # pciutils  → lspci  — GPU detection in Jellyfin HW accel checks.
  # vainfo               — VA-API capability verification (Intel/AMD).
  #   Package name varies by Ubuntu release: 'vainfo' on 22.04+, 'libva-utils'
  #   on some systems. We check dpkg (not command -v) to avoid re-running on
  #   every call if the binary is installed to a non-standard path.
  local _diag_pkgs=()
  dpkg -l pciutils  2>/dev/null | grep -q '^ii' || _diag_pkgs+=(pciutils)
  # Accept either vainfo or libva-utils as satisfying the vainfo requirement
  if ! dpkg -l vainfo     2>/dev/null | grep -q '^ii' && \
     ! dpkg -l libva-utils 2>/dev/null | grep -q '^ii'; then
    # Try 'vainfo' first (Ubuntu 22.04+); fall back to 'libva-utils' (older/Debian)
    if apt-cache show vainfo &>/dev/null 2>&1; then
      _diag_pkgs+=(vainfo)
    else
      _diag_pkgs+=(libva-utils)
    fi
  fi
  if [[ ${#_diag_pkgs[@]} -gt 0 ]]; then
    info "Installing diagnostic tools: ${_diag_pkgs[*]}..."
    apt-get update -qq
    apt-get install -y "${_diag_pkgs[@]}" \
      && success "Diagnostic tools installed." \
      || warn "Could not install ${_diag_pkgs[*]} — HW accel detection may be limited."
  fi

  # ── MergerFS — optional, only needed for storage pool feature ────────────────
  if command -v mergerfs &>/dev/null; then
    local mfs_ver
    mfs_ver=$(mergerfs --version 2>&1 | awk '{print $NF}' | head -1)
    success "mergerfs installed (${mfs_ver:-unknown version})."
  else
    info "mergerfs not installed — only required for the MergerFS storage pool (menu option 7)."
    info "It will be installed automatically when you run the pool setup."
  fi
}

# =============================================================================
#  MergerFS Storage Manager
# =============================================================================

_mergerfs_load_modes() {
  declare -gA DISK_MODES=()
  [[ -f "$MERGERFS_MODES_FILE" ]] || return 0
  local path mode
  while IFS='=' read -r path mode; do
    [[ -n "$path" && -n "$mode" ]] && DISK_MODES[$path]="$mode"
  done < "$MERGERFS_MODES_FILE"
}

_mergerfs_save_modes() {
  _ensure_install_dir
  local path
  {
    for path in "${!DISK_MODES[@]}"; do
      echo "${path}=${DISK_MODES[$path]}"
    done
  } > "$MERGERFS_MODES_FILE"
  _own "$MERGERFS_MODES_FILE"
}

_mergerfs_load_pool() {
  MERGERFS_POOL=""
  [[ -f "$MERGERFS_POOL_FILE" ]] && MERGERFS_POOL=$(cat "$MERGERFS_POOL_FILE") || true
}

_mergerfs_save_pool() {
  _ensure_install_dir
  echo "$1" > "$MERGERFS_POOL_FILE"
  _own "$MERGERFS_POOL_FILE"
}

# minfreespace for the pool. With category.create=ff, mergerfs fills the first
# branch until its free space drops below this value, then moves on. If NO
# branch has at least this much free space, every create fails with ENOSPC — so
# the value is scaled to the smallest writable (RW) disk: 5%, clamped to 4G-50G.
# Override with MERGERFS_MINFREESPACE=<size> (e.g. 100G) in /opt/friendbox/.env.
_mergerfs_minfreespace() {
  if [[ -n "${MERGERFS_MINFREESPACE:-}" ]]; then
    echo "$MERGERFS_MINFREESPACE"
    return 0
  fi
  local smallest=0 p sz want
  for p in "${!DISK_MODES[@]}"; do
    [[ "${DISK_MODES[$p]}" == "RW" && -d "$p" ]] || continue
    sz=$(df -BG --output=size "$p" 2>/dev/null | awk 'NR==2{gsub(/[^0-9]/,"",$1); print $1}')
    [[ "$sz" =~ ^[0-9]+$ ]] || continue
    if [[ "$sz" -gt 0 ]] && { [[ "$smallest" -eq 0 ]] || [[ "$sz" -lt "$smallest" ]]; }; then
      smallest="$sz"
    fi
  done
  want=$(( smallest / 20 ))
  if [[ "$want" -lt 4 ]];  then want=4;  fi
  if [[ "$want" -gt 50 ]]; then want=50; fi
  echo "${want}G"
}

# Keeps Docker from starting unless the pool is mounted. Without this, a slow or
# failed pool mount at boot lets containers start against the bare /mnt/media
# directory and write straight onto the OS disk. Opt out with
# MERGERFS_DOCKER_GUARD=0 in /opt/friendbox/.env.
_mergerfs_docker_guard() {
  local pool_path="$1"
  local dropin_dir="/etc/systemd/system/docker.service.d"
  local dropin="${dropin_dir}/friendbox-mergerfs.conf"
  command -v systemctl &>/dev/null || return 0

  if [[ "${MERGERFS_DOCKER_GUARD:-1}" == "0" ]]; then
    if [[ -f "$dropin" ]]; then
      rm -f "$dropin"
      rmdir "$dropin_dir" 2>/dev/null || true
      info "Docker mount guard removed (MERGERFS_DOCKER_GUARD=0)."
    fi
    return 0
  fi

  local want
  want=$(printf '%s\n' \
    "# Managed by Friendbox. Docker will not start unless the MergerFS pool is mounted," \
    "# so containers can never write into the empty mount point on the OS disk." \
    "# Disable with MERGERFS_DOCKER_GUARD=0 in ${ENV_FILE}." \
    "[Unit]" \
    "RequiresMountsFor=${pool_path}")
  if [[ "$(cat "$dropin" 2>/dev/null)" != "$want" ]]; then
    mkdir -p "$dropin_dir"
    printf '%s\n' "$want" > "$dropin"
    success "Docker mount guard written: ${dropin}"
  fi
}

# Running containers keep the bind mounts they were started with. After the pool
# is (re)mounted they still point at the old mergerfs instance — or at the bare
# directory underneath it — until restarted. Offer to restart the affected ones.
_mergerfs_restart_pool_containers() {
  local pool_path="${1%/}"
  command -v docker &>/dev/null || return 0
  local ids=() names=() id src hit
  while IFS= read -r id; do
    [[ -n "$id" ]] || continue
    hit=0
    while IFS= read -r src; do
      if [[ "$src" == "$pool_path" || "$src" == "$pool_path/"* ]]; then hit=1; break; fi
    done < <(docker inspect -f '{{range .Mounts}}{{println .Source}}{{end}}' "$id" 2>/dev/null)
    if [[ "$hit" -eq 1 ]]; then
      ids+=("$id")
      names+=("$(docker inspect -f '{{.Name}}' "$id" 2>/dev/null | sed 's|^/||')")
    fi
  done < <(docker ps -q 2>/dev/null)

  [[ ${#ids[@]} -gt 0 ]] || return 0
  echo ""
  warn "These running containers still hold the previous mount of ${pool_path}:"
  local n
  for n in "${names[@]}"; do echo -e "    ${YELLOW}${n}${RESET}"; done
  echo ""
  read -rp "  Restart them now so they see the new mount? [Y/n] " yn
  if [[ "$yn" =~ ^[Nn]$ ]]; then
    warn "Not restarted — restart them (or run option 9, redeploy) before relying on the pool."
    return 0
  fi
  if docker restart "${ids[@]}" >/dev/null 2>&1; then
    success "Restarted ${#ids[@]} container(s)."
  else
    warn "Some containers could not be restarted — check: docker ps -a"
  fi
}

_mergerfs_build_branch_list() {
  # For fstab: mergerfs v2 parses path=MODE in the source/device field.
  # RW/NC branches first, then RO. Format: /mnt/disk1=RW:/mnt/disk2=RO
  # Paths are sorted (natural order: disk2 before disk10). With category.create=ff
  # the branch order IS the fill order, and bash associative arrays have no
  # defined iteration order — so without sorting it could change between mounts.
  local rw_parts=() ro_parts=() path
  while IFS= read -r path; do
    [[ -n "$path" ]] || continue
    case "${DISK_MODES[$path]}" in
      RW) rw_parts+=("${path}=RW") ;;
      RO) ro_parts+=("${path}=RO") ;;
      NC) rw_parts+=("${path}=NC") ;;
    esac
  done < <(printf '%s\n' "${!DISK_MODES[@]}" | sort -V)
  local all=()
  [[ ${#rw_parts[@]} -gt 0 ]] && all+=("${rw_parts[@]}")
  [[ ${#ro_parts[@]} -gt 0 ]] && all+=("${ro_parts[@]}")
  local IFS=:
  echo "${all[*]-}"
}

# ── Kernel FUSE passthrough (Linux 6.9+, mergerfs 2.41+) ──────────────────────
# With passthrough, file data I/O on the pool goes straight to the underlying
# disk inside the kernel instead of being proxied through the userspace mergerfs
# process — large media reads/writes stop being CPU-bound on a single FUSE path.
#   Needs: kernel >= 6.9 (Ubuntu 26.04's 7.0 qualifies), and a
#   mergerfs build that supports it. Ubuntu 26.04's repo ships mergerfs 2.40.2,
#   which does NOT; upstream 2.41+ does. The option was spelled passthrough.io in
#   2.41/2.42, and a mis-spelled option is silently ignored by 2.42, so support is
#   verified by reading the live setting back — never assumed from a version string.
#   ON by default (mode "rw"). Because Ubuntu's mergerfs is too old, Friendbox installs
#   upstream mergerfs automatically when it needs to (MERGERFS_AUTO_UPSTREAM=0 stops that).
#   Override with MERGERFS_PASSTHROUGH=rw|ro|off in .env (or the menu).
#   Caveat: mergerfs' moveonenospc cannot rescue writes that use passthrough; "ro"
#   (reads only) keeps it working. minfreespace already keeps disks from filling.
_MFS_PT_USED=""
_MFS_FORCE_NO_PT=""
_MFS_UPSTREAM_TRIED=""

_mfs_read_xattr() {   # _mfs_read_xattr MOUNTPOINT OPTION → prints the live value
  python3 -c 'import os,sys; print(os.getxattr(sys.argv[1]+"/.mergerfs","user.mergerfs."+sys.argv[2]).decode())' \
    "$1" "$2" 2>/dev/null
}

# Prints the passthrough option name the installed mergerfs really honours
# (passthrough.io or passthrough); returns 1 if unsupported. Uses a throw-away
# probe mount in /run, so it works before the real pool exists.
_mergerfs_passthrough_name() {
  command -v mergerfs &>/dev/null || return 1
  command -v python3  &>/dev/null || return 1
  _kernel_at_least 6 9            || return 1
  [[ -e /dev/fuse ]]              || return 1
  local t name got found=""
  t=$(mktemp -d /run/friendbox-mfsprobe.XXXXXX 2>/dev/null) || return 1
  mkdir -p "$t/a" "$t/b" "$t/mp"
  for name in passthrough.io passthrough; do
    if mergerfs -o "cache.files=partial,${name}=ro,fsname=friendbox-probe" "$t/a:$t/b" "$t/mp" 2>/dev/null; then
      got=$(_mfs_read_xattr "$t/mp" "$name")
      umount "$t/mp" 2>/dev/null || umount -l "$t/mp" 2>/dev/null || true
      if [[ "$got" == "ro" ]]; then found="$name"; break; fi
    fi
  done
  mountpoint -q "$t/mp" 2>/dev/null || rm -rf "$t"
  [[ -n "$found" ]] && { echo "$found"; return 0; }
  return 1
}

# Prints the fstab option fragment for the configured mode (e.g. passthrough.io=ro),
# or nothing. Records what was applied in _MFS_PT_USED for verification/fallback.
_mergerfs_passthrough_opt() {
  _MFS_PT_USED=""
  [[ -z "$_MFS_FORCE_NO_PT" ]] || return 0
  local mode="${MERGERFS_PASSTHROUGH:-rw}"
  [[ "$mode" == "off" ]] && return 0
  case "$mode" in
    ro|rw) ;;
    *) warn "Invalid MERGERFS_PASSTHROUGH='${mode}' (use rw, ro or off) — passthrough left off." >&2; return 0 ;;
  esac
  local name
  if ! name=$(_mergerfs_passthrough_name); then
    warn "FUSE passthrough is enabled but the installed mergerfs can't use it" >&2
    warn "  (needs mergerfs 2.41+ and kernel 6.9+; you have kernel $(uname -r))." >&2
    warn "  Continuing without it. Fix: MergerFS menu → Kernel I/O passthrough → option 1." >&2
    return 0
  fi
  _MFS_PT_USED="${name}=${mode}"
  echo "${_MFS_PT_USED}"
}

_mergerfs_verify_passthrough() {   # after a successful mount
  [[ -n "$_MFS_PT_USED" ]] || return 0
  local name="${_MFS_PT_USED%%=*}" want="${_MFS_PT_USED#*=}" got
  got=$(_mfs_read_xattr "$1" "$name")
  if [[ "$got" == "$want" ]]; then
    success "FUSE passthrough active (${name}=${got}, kernel $(uname -r))."
  else
    warn "Passthrough was requested but mergerfs reports '${got:-unknown}' — it is not active."
  fi
}

_env_put() {   # _env_put KEY VALUE — set/replace a key in .env
  _ensure_install_dir
  [[ -f "$ENV_FILE" ]] || { touch "$ENV_FILE"; chmod 600 "$ENV_FILE"; }
  if grep -q "^${1}=" "$ENV_FILE" 2>/dev/null; then
    # Escape what sed treats specially in a replacement (\ & and the | delimiter), so a value
    # such as a path or URL containing one of them is stored literally.
    local esc="${2//\\/\\\\}"; esc="${esc//&/\\&}"; esc="${esc//|/\\|}"
    sed -i "s|^${1}=.*|${1}=${esc}|" "$ENV_FILE"
  else
    echo "${1}=${2}" >> "$ENV_FILE"
  fi
}

# ── .env value safety ───────────────────────────────────────────────────────────
# .env is read by bash (`source`) AND by Docker Compose's own parser, and the two disagree on
# quoting. A single quote or line break inside a value breaks both: bash stops loading the file
# (every later variable silently goes missing, and text after the quote is executed as a command),
# and Compose refuses the file. So such values are rejected up front.
_cred_ok() {   # _cred_ok LABEL VALUE — for values written inside '...'
  case "$2" in
    *\'*|*$'\n'*|*$'\r'*)
      error "${1} contains a single quote (') or a line break, which would corrupt .env. Please use a value without them."
      return 1 ;;
  esac
  return 0
}
_env_plain_ok() {   # _env_plain_ok LABEL VALUE — for values written UNQUOTED (domain, paths, ...)
  if [[ ! "$2" =~ ^[A-Za-z0-9._@:/+,=%-]*$ ]]; then
    error "${1} contains characters that are not supported (spaces, quotes, \$ ; & | < > ( ) \` or \\)."
    error "Use letters, digits and . _ @ : / + , = - only."
    return 1
  fi
  return 0
}
# Escape ' for a value written inside '...' in a file that only bash reads (.dns_config).
_sq() { printf '%s' "${1//\'/\'\\\'\'}"; }

# Installs upstream mergerfs from GitHub (only way to get 2.41+ on Ubuntu 26.04).
_mergerfs_install_upstream() {
  local codename arch ver url tmp
  codename=$(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}")
  arch=$(dpkg --print-architecture)
  ver="${MERGERFS_UPSTREAM_VERSION:-2.42.0}"
  url="https://github.com/trapexit/mergerfs/releases/download/${ver}/mergerfs_${ver}.ubuntu-${codename}_${arch}.deb"
  info "Downloading ${url##*/} ..."
  tmp=$(mktemp -d)
  if ! curl -fsSL --max-time 180 -o "$tmp/mergerfs.deb" "$url"; then
    warn "Download failed. Upstream may not publish a build for ${codename}/${arch} at version ${ver}."
    warn "Releases: https://github.com/trapexit/mergerfs/releases"
    rm -rf "$tmp"; return 1
  fi
  if apt-get install -y "$tmp/mergerfs.deb"; then
    success "Installed: $(mergerfs --version 2>/dev/null | head -1)"
    rm -rf "$tmp"
  else
    warn "apt could not install the package."; rm -rf "$tmp"; return 1
  fi
}

_mergerfs_passthrough_menu() {
  _mergerfs_load_pool
  [[ -f "$ENV_FILE" ]] && source "$ENV_FILE" 2>/dev/null || true
  while true; do
    echo ""
    echo -e "${BOLD}Kernel I/O passthrough (FUSE passthrough)${RESET}"
    echo -e "${DIM}  Lets the kernel serve pool file I/O directly instead of via the mergerfs process.${RESET}"
    echo ""
    local kern="no" name="" live=""
    _kernel_at_least 6 9 && kern="yes"
    name=$(_mergerfs_passthrough_name) || name=""
    echo -e "  Kernel $(uname -r) supports it (6.9+) : ${kern}"
    echo -e "  Installed mergerfs supports it       : $([[ -n "$name" ]] && echo "yes (${name})" || echo "no — $(mergerfs --version 2>/dev/null | head -1)")"
    echo -e "  Configured mode (.env)               : ${MERGERFS_PASSTHROUGH:-rw (default)}"
    if [[ -n "${MERGERFS_POOL:-}" ]] && mountpoint -q "$MERGERFS_POOL" 2>/dev/null; then
      live=$(_mfs_read_xattr "$MERGERFS_POOL" "passthrough.io"; true)
      [[ -z "$live" ]] && live=$(_mfs_read_xattr "$MERGERFS_POOL" "passthrough")
      echo -e "  Live on mounted pool                 : ${live:-n/a}"
    fi
    echo ""
    echo "  1) Install / update upstream mergerfs (done automatically; Ubuntu's repo has 2.40.2)"
    echo "  2) Full passthrough  (rw — default; moveonenospc cannot rescue these writes)"
    echo "  3) Read-only passthrough  (ro — keeps moveonenospc working for writes)"
    echo "  4) Disable passthrough"
    echo "  5) Back"
    echo ""
    read -rp "  Choice: " c
    case "$c" in
      1) _mergerfs_install_upstream || true ;;
      2|3|4)
         local m="rw"; [[ "$c" == "3" ]] && m="ro"; [[ "$c" == "4" ]] && m="off"
         if [[ "$m" != "off" && -z "$name" ]]; then
           warn "The installed mergerfs can't do passthrough yet (mergerfs 2.41+ required)."
           warn "Use option 1 first."
         else
           _env_put MERGERFS_PASSTHROUGH "$m"; MERGERFS_PASSTHROUGH="$m"
           success "MERGERFS_PASSTHROUGH=${m} saved."
           if [[ -n "${MERGERFS_POOL:-}" ]]; then
             read -rp "  Remount the pool now to apply it? [y/N] " yn
             [[ "$yn" =~ ^[Yy]$ ]] && { _mergerfs_remount "$MERGERFS_POOL" || true; }
           fi
         fi ;;
      5) return ;;
      *) warn "Invalid choice." ;;
    esac
  done
}

# Make sure a passthrough-capable mergerfs is installed (Ubuntu 26.04's repo ships
# 2.40.2, which is not). Runs at most once per session and never aborts the caller:
# on any failure the pool is simply mounted without passthrough.
_mergerfs_ensure_passthrough() {
  [[ "${MERGERFS_PASSTHROUGH:-rw}" == "off" ]] && return 0
  [[ "${MERGERFS_AUTO_UPSTREAM:-1}" == "0" ]] && return 0
  _kernel_at_least 6 9 || return 0
  _mergerfs_passthrough_name >/dev/null 2>&1 && return 0
  [[ -z "$_MFS_UPSTREAM_TRIED" ]] || return 0
  _MFS_UPSTREAM_TRIED=1
  info "FUSE passthrough needs mergerfs 2.41+ (Ubuntu's package is older) — installing the upstream build..."
  _mergerfs_install_upstream || warn "Upstream mergerfs not installed — the pool will mount without passthrough."
  return 0
}

_mergerfs_write_fstab() {
  local pool_path="$1"
  [[ -f "$ENV_FILE" ]] && source "$ENV_FILE" 2>/dev/null || true
  _mergerfs_ensure_passthrough
  local branch_list
  branch_list=$(_mergerfs_build_branch_list)

  if [[ -z "$branch_list" ]]; then
    warn "No disks configured — fstab not updated."
    return 1
  fi

  # allow_other in FUSE requires user_allow_other in /etc/fuse.conf.
  # Without it, non-root processes (including Docker containers running as PUID)
  # are denied access to the MergerFS pool — writes fail with ENXIO ("No such device").
  if [[ -f /etc/fuse.conf ]]; then
    if ! grep -q '^user_allow_other' /etc/fuse.conf 2>/dev/null; then
      sed -i 's/^#\s*user_allow_other/user_allow_other/' /etc/fuse.conf 2>/dev/null \
        && success "fuse.conf: user_allow_other enabled." \
        || { echo "user_allow_other" >> /etc/fuse.conf; success "fuse.conf: user_allow_other added."; }
    else
      info "fuse.conf: user_allow_other already enabled."
    fi
  else
    echo "user_allow_other" > /etc/fuse.conf
    success "fuse.conf: created with user_allow_other."
  fi

  # Keep a copy of fstab as it was before this change.
  cp -a /etc/fstab /etc/fstab.friendbox.bak 2>/dev/null || true

  # Remove any existing mergerfs entry for exactly this mount point
  # (matches on the mount-point and fstype fields, not a loose substring).
  local _tmp
  _tmp=$(mktemp)
  awk -v p="$pool_path" '!($1 !~ /^#/ && $2 == p && $3 == "fuse.mergerfs")' /etc/fstab > "$_tmp" \
    && cat "$_tmp" > /etc/fstab
  rm -f "$_tmp"

  # mergerfs v2 fstab format — uid/gid makes the pool report ownership as PUID:PGID
  # to Docker containers.
  # minfreespace: see _mergerfs_minfreespace (0 would fill disks to 100%).
  # cache.statfs=10: cache each branch's free-space lookup for 10 s. Without it every
  #   free-space query (Sonarr/Radarr poll constantly) and every file creation under
  #   minfreespace asks every disk, which wakes idle HDDs. minfreespace is 4G or more, so a
  #   decision based on 10-second-old numbers is safe.
  # statfs_ignore=ro: free space reported by the pool ignores RO and NC branches,
  #   so Sonarr/Radarr/qBittorrent don't see space they can never write to.
  # nofail + x-systemd.requires-mounts-for: fstab-only options. nofail keeps a
  #   failed pool mount from blocking boot; requires-mounts-for makes systemd mount
  #   every branch disk BEFORE the pool, so it is never built from empty directories.
  local uid="${PUID:-1000}" gid="${PGID:-1000}"
  local minfree
  minfree=$(_mergerfs_minfreespace)
  local opts="defaults,allow_other,use_ino,uid=${uid},gid=${gid},cache.files=partial,cache.readdir=true,cache.attr=1,cache.entry=1,cache.symlinks=true,cache.statfs=10,func.getattr=newest,dropcacheonclose=true,category.create=ff,minfreespace=${minfree},moveonenospc=true,statfs_ignore=ro,fsname=mergerpool,nofail"
  local _pt
  _pt=$(_mergerfs_passthrough_opt)
  _MFS_PT_USED="$_pt"   # $(...) ran in a subshell — record the result here
  [[ -n "$_pt" ]] && opts+=",${_pt}"
  # With passthrough there is no FUSE-side cache to de-duplicate, so dropping the backing
  # file's page cache on every close only discards useful cache (measured: repeat reads
  # ~2.3x slower). Keep it on for the non-passthrough (FUSE-cached) case.
  [[ -n "$_pt" ]] && opts="${opts/dropcacheonclose=true/dropcacheonclose=false}"
  local _bp
  while IFS= read -r _bp; do
    [[ -n "$_bp" ]] && opts+=",x-systemd.requires-mounts-for=${_bp}"
  done < <(printf '%s\n' "${!DISK_MODES[@]}" | sort -V)
  echo "${branch_list}  ${pool_path}  fuse.mergerfs  ${opts}  0  0" >> /etc/fstab

  _mergerfs_docker_guard "$pool_path"
  command -v systemctl &>/dev/null && systemctl daemon-reload 2>/dev/null || true
  success "fstab updated (minfreespace=${minfree}${_pt:+, ${_pt}}; previous fstab saved to /etc/fstab.friendbox.bak)."
}

# Fix ownership on a branch without rewriting every inode. chown -R re-chowns
# every file on the disk even when it is already correct, which is very slow on
# multi-TB disks; this only touches entries whose owner/group actually differ.
# -xdev stays on the branch's own filesystem; lost+found is skipped.
_mergerfs_fix_owner() {
  local dir="${1%/}" uid="$2" gid="$3"
  find "$dir" -xdev -path "${dir}/lost+found" -prune -o \
    \( ! -uid "$uid" -o ! -gid "$gid" \) -exec chown -h "${uid}:${gid}" {} + 2>/dev/null || true
}

_mergerfs_provision_branches() {
  # Creates the standard media subdirectory structure on every branch disk
  # and fixes ownership recursively. Must be called before/after mounting so
  # mergerfs can union-merge the directories across all drives.
  [[ -f "$ENV_FILE" ]] && source "$ENV_FILE" 2>/dev/null || true
  local uid="${PUID:-1000}" gid="${PGID:-1000}"
  _mergerfs_load_modes

  if [[ ${#DISK_MODES[@]} -eq 0 ]]; then
    warn "No disks configured — nothing to provision."
    return 1
  fi

  load_selected
  local subdirs=("movies" "tv")
  # Include music dir when Lidarr is selected
  [[ -n "${SELECTED[lidarr]+_}" ]] && subdirs+=("music")
  # Include downloads if any download client OR any arr that uses it is selected
  local _dl
  for _dl in qbittorrent qbittorrentvpn delugevpn nzbget sonarr radarr lidarr; do
    if [[ -n "${SELECTED[$_dl]+_}" ]]; then
      subdirs+=("downloads")
      break
    fi
  done
  # DelugeVPN uses /data/incomplete for in-progress downloads
  [[ -n "${SELECTED[delugevpn]+_}" ]] && subdirs+=("downloads/incomplete")
  local _p created=0

  for _p in "${!DISK_MODES[@]}"; do
    local _mode="${DISK_MODES[$_p]}"
    [[ ! -d "$_p" ]] && mkdir -p "$_p"

    if [[ "$_mode" == "RO" ]]; then
      # RO branch — only fix ownership on existing content, never create new dirs.
      # Creating subdirs on a RO branch would give mergerfs a writable-looking
      # directory entry and break RO semantics.
      _mergerfs_fix_owner "$_p" "$uid" "$gid"
      success "  ${_p}  [${uid}:${gid}] (RO — ownership fixed, no subdirs created)"
    else
      # RW/NC branch — create the standard subdirectory structure
      local sub
      for sub in "${subdirs[@]}"; do
        mkdir -p "${_p}/${sub}"
      done
      _mergerfs_fix_owner "$_p" "$uid" "$gid"
      success "  ${_p}  [${uid}:${gid}] (${_mode} — subdirs created, ownership fixed)"
    fi
    created=$((created + 1))
  done

  success "Branch provisioning complete (${created} disk(s), owner ${uid}:${gid})."
}

_mergerfs_remount() {
  local pool_path="$1"
  [[ -f "$ENV_FILE" ]] && source "$ENV_FILE" 2>/dev/null || true
  local uid="${PUID:-1000}" gid="${PGID:-1000}"

  # branch_list (with =MODE) is only checked here; the actual mount below goes
  # through the fstab entry that _mergerfs_write_fstab generates.
  local branch_list
  branch_list=$(_mergerfs_build_branch_list)

  if [[ -z "$branch_list" ]]; then
    warn "No disks configured — cannot mount pool."
    return 1
  fi

  # Always update fstab to match current mount options before mounting.
  # This keeps the fstab entry in sync so reboots use the same options
  # as the live mount — without this, old fstab options persist across reboots.
  _mergerfs_write_fstab "$pool_path"

  mkdir -p "$pool_path"

  # Ensure user_allow_other is set in /etc/fuse.conf — required for Docker
  # containers (non-root) to access the FUSE mount without ENXIO errors.
  if [[ -f /etc/fuse.conf ]]; then
    grep -q '^user_allow_other' /etc/fuse.conf 2>/dev/null \
      || sed -i 's/^#\s*user_allow_other/user_allow_other/' /etc/fuse.conf 2>/dev/null \
      || echo "user_allow_other" >> /etc/fuse.conf
  else
    echo "user_allow_other" > /etc/fuse.conf
  fi

  # Unmount first if already mounted
  if mountpoint -q "$pool_path" 2>/dev/null; then
    umount "$pool_path" 2>/dev/null || {
      warn "Could not unmount ${pool_path} — it may be in use."
      return 1
    }
  fi

  # Mount through the fstab entry written above, so the live mount always uses
  # exactly the options a reboot would use (one source of truth).
  local mount_out mount_rc=0
  mount_out=$(mount "$pool_path" 2>&1) || mount_rc=$?
  if [[ $mount_rc -ne 0 && -n "$_MFS_PT_USED" ]]; then
    warn "Mount failed with ${_MFS_PT_USED} — retrying without passthrough..."
    _MFS_FORCE_NO_PT=1
    _mergerfs_write_fstab "$pool_path"
    _MFS_FORCE_NO_PT=""
    mount_rc=0
    mount_out=$(mount "$pool_path" 2>&1) || mount_rc=$?
  fi
  if [[ $mount_rc -eq 0 ]]; then
    success "Pool mounted at ${pool_path}."
    _mergerfs_verify_passthrough "$pool_path"
  else
    warn "mergerfs mount failed (exit ${mount_rc}):"
    warn "  ${mount_out}"
    warn "  Branch list: ${branch_list}"
    warn "  Mount point: ${pool_path}"
    return 1
  fi

  # Fix ownership of pool root after mounting
  chown "${uid}:${gid}" "$pool_path" 2>/dev/null || true

  # Running containers still hold the previous mount — offer to restart them.
  _mergerfs_restart_pool_containers "$pool_path"
}

_mergerfs_show_status() {
  _mergerfs_load_modes
  _mergerfs_load_pool
  echo ""
  echo -e "${BOLD}MergerFS Pool: ${CYAN}${MERGERFS_POOL:-not configured}${RESET}"

  # Check if mergerfs is installed
  if ! command -v mergerfs &>/dev/null; then
    echo -e "  ${YELLOW}mergerfs is not installed. Use option 1 to install and configure.${RESET}"
    echo ""
    return 0
  fi

  echo "─────────────────────────────────────────────────────────────"
  printf "  ${BOLD}%-30s %-6s %-12s %-10s${RESET}\n" "Mount Point" "Mode" "Size" "Used"
  echo "─────────────────────────────────────────────────────────────"
  if [[ ${#DISK_MODES[@]} -eq 0 ]]; then
    echo -e "  ${DIM}No disks configured yet.${RESET}"
  else
    local path mode col size used
    for path in $(printf '%s\n' "${!DISK_MODES[@]}" | sort); do
      mode="${DISK_MODES[$path]}"
      size="n/a"; used="n/a"
      if [[ -d "$path" ]]; then
        read -r size used _ < <(df -h "$path" 2>/dev/null | awk 'NR==2{print $2, $5}')
        size="${size:-n/a}"; used="${used:-n/a}"
      fi
      case "$mode" in
        RW) col="${GREEN}" ;; RO) col="${YELLOW}" ;; NC) col="${CYAN}" ;; *) col="${RESET}" ;;
      esac
      printf "  ${col}%-30s %-6s %-12s %-10s${RESET}\n" "$path" "$mode" "$size" "$used"
    done
  fi
  echo "─────────────────────────────────────────────────────────────"
  echo -e "  ${DIM}RW = Read/Write  |  RO = Read-Only  |  NC = No-Create (reads only, no new files)${RESET}"
  echo ""
}

_mergerfs_add_disk() {
  _mergerfs_load_modes; _mergerfs_load_pool
  echo ""
  echo -e "${BOLD}Add Disk to Pool${RESET}"
  read -rp "Disk mount path (e.g. /mnt/disk3): " disk
  [[ -z "$disk" ]] && { warn "No path entered."; return; }
  if [[ ! -d "$disk" ]]; then
    warn "${disk} does not exist. Creating it..."
    mkdir -p "$disk"
  fi
  chown "${PUID:-1000}:${PGID:-1000}" "$disk" 2>/dev/null || true
  echo ""
  echo "  Mode for ${disk}:"
  echo "  1) RW — Read/Write  (normal, files can be created here)"
  echo "  2) NC — No-Create   (reads fine, no new files written here)"
  echo "  3) RO — Read-Only   (existing files readable, no writes at all)"
  read -rp "  Mode (press Enter for default) [1]: " msel
  local mode
  case "${msel:-1}" in
    1) mode="RW" ;; 2) mode="NC" ;; 3) mode="RO" ;; *) warn "Defaulting to RW."; mode="RW" ;;
  esac
  DISK_MODES[$disk]="$mode"
  _mergerfs_save_modes
  [[ -n "$MERGERFS_POOL" ]] && { _mergerfs_write_fstab "$MERGERFS_POOL"; _mergerfs_remount "$MERGERFS_POOL"; }
  success "Disk ${disk} added as ${mode}."
}

_mergerfs_change_mode() {
  _mergerfs_load_modes; _mergerfs_load_pool
  [[ ${#DISK_MODES[@]} -eq 0 ]] && { warn "No disks configured yet."; return; }
  echo ""
  echo -e "${BOLD}Change Disk Mode${RESET}"
  local i=1
  declare -A IDX=()
  local path
  for path in $(printf '%s\n' "${!DISK_MODES[@]}" | sort); do
    echo "  ${i}) ${path}  [${DISK_MODES[$path]}]"
    IDX[$i]=$path; i=$((i + 1))
  done
  echo ""
  read -rp "Select disk number: " sel
  [[ -z "${IDX[$sel]+_}" ]] && { warn "Invalid selection."; return; }
  local chosen="${IDX[$sel]}"
  echo ""
  echo "  1) RW — Read/Write  2) NC — No-Create  3) RO — Read-Only"
  read -rp "  New mode [current: ${DISK_MODES[$chosen]}]: " msel
  case "${msel:-}" in
    1) DISK_MODES[$chosen]="RW" ;;
    2) DISK_MODES[$chosen]="NC" ;;
    3) DISK_MODES[$chosen]="RO" ;;
    *) warn "No change made."; return ;;
  esac
  _mergerfs_save_modes
  [[ -n "$MERGERFS_POOL" ]] && { _mergerfs_write_fstab "$MERGERFS_POOL"; _mergerfs_remount "$MERGERFS_POOL"; }
  success "${chosen} is now ${DISK_MODES[$chosen]}."
}

_mergerfs_remove_disk() {
  _mergerfs_load_modes; _mergerfs_load_pool
  [[ ${#DISK_MODES[@]} -eq 0 ]] && { warn "No disks configured yet."; return; }
  echo ""
  echo -e "${BOLD}Remove Disk from Pool${RESET}"
  local i=1
  declare -A IDX=()
  local path
  for path in $(printf '%s\n' "${!DISK_MODES[@]}" | sort); do
    echo "  ${i}) ${path}  [${DISK_MODES[$path]}]"
    IDX[$i]=$path; i=$((i + 1))
  done
  echo ""
  read -rp "Select disk number to remove: " sel
  [[ -z "${IDX[$sel]+_}" ]] && { warn "Invalid selection."; return; }
  local chosen="${IDX[$sel]}"
  if [[ ${#DISK_MODES[@]} -le 1 ]]; then
    warn "${chosen} is the last disk in the pool. Removing it would leave the pool empty and"
    warn "every file would disappear from ${MERGERFS_POOL:-the media root}. Add another disk first."
    return
  fi
  echo ""
  warn "Removing ${chosen} from the pool. Nothing is deleted from the disk itself, but"
  warn "every file stored on it VANISHES from ${MERGERFS_POOL:-the pool} until the disk is added back."
  warn "Sonarr/Radarr/Lidarr will see those titles as missing and Jellyfin will drop them"
  warn "on its next scan (the *arr apps may also remove the library entries)."
  local _media_svcs="sonarr radarr lidarr bazarr jellyfin plex qbittorrent qbittorrentvpn delugevpn nzbget"
  local _running=() _svc _ans _do_stop=0
  for _svc in $_media_svcs; do
    docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "$_svc" && _running+=("$_svc")
  done
  if [[ ${#_running[@]} -gt 0 ]]; then
    read -rp "Stop running media containers first (${_running[*]})? [Y/n] " _ans
    [[ "$_ans" =~ ^[Nn]$ ]] || _do_stop=1
  fi
  read -rp "Remove ${chosen} from the pool? [y/N] " yn
  [[ "$yn" =~ ^[Yy]$ ]] || { info "Aborted."; return; }
  if [[ $_do_stop -eq 1 ]]; then
    docker stop "${_running[@]}" >/dev/null 2>&1 && info "Stopped: ${_running[*]}"
  fi
  unset "DISK_MODES[$chosen]"
  _mergerfs_save_modes
  [[ -n "$MERGERFS_POOL" ]] && { _mergerfs_write_fstab "$MERGERFS_POOL"; _mergerfs_remount "$MERGERFS_POOL"; }
  success "${chosen} removed from pool."
  [[ $_do_stop -eq 1 ]] && info "Containers were left stopped. Start them again (menu: Launch / redeploy) once the pool looks right."
}

_mergerfs_initial_setup() {
  # ── Already-configured guard ─────────────────────────────────────────────────
  _mergerfs_load_pool
  if [[ -n "$MERGERFS_POOL" && ${#DISK_MODES[@]} -gt 0 ]] 2>/dev/null; then
    _mergerfs_load_modes
    if [[ ${#DISK_MODES[@]} -gt 0 ]]; then
      echo ""
      warn "A MergerFS pool is already configured at: ${BOLD}${MERGERFS_POOL}${RESET}"
      warn "Re-running initial setup will replace the existing pool configuration."
      echo ""
      read -rp "  Reconfigure the pool from scratch? [y/N] " yn
      [[ "$yn" =~ ^[Yy]$ ]] || { info "Aborted — use options 2–5 to modify the existing pool."; return 0; }
      echo ""
    fi
  fi

  info "Installing mergerfs..."
  if ! apt-get install -y mergerfs 2>/dev/null; then
    warn "Could not install mergerfs automatically."
    warn "Install it manually: sudo apt-get install mergerfs"
    warn "Then return to this menu to configure the pool."
    return
  fi
  _mergerfs_load_modes
  _ensure_install_dir
  echo ""
  echo -e "${BOLD}MergerFS Pool Configuration${RESET}"
  echo "Enter each disk path you want to pool, one at a time."
  echo "Press Enter with no input when done adding disks."
  echo -e "${DIM}  For mode selection, press Enter to accept the default [1].${RESET}"
  echo ""
  local added=0 disk mode
  while true; do
    read -rp "Disk mount path (or Enter to finish): " disk
    [[ -z "$disk" ]] && break
    if [[ ! -d "$disk" ]]; then
      warn "${disk} does not exist. Creating it..."
      mkdir -p "$disk"
    fi
    chown "${PUID:-1000}:${PGID:-1000}" "$disk" 2>/dev/null || true
    echo "  1) RW — Read/Write (default)  2) NC — No-Create  3) RO — Read-Only"
    read -rp "  Mode [1]: " msel
    case "${msel:-1}" in
      1) mode="RW" ;; 2) mode="NC" ;; 3) mode="RO" ;; *) warn "Defaulting to RW."; mode="RW" ;;
    esac
    DISK_MODES[$disk]="$mode"
    success "  → ${disk} added as ${mode}"
    added=$((added + 1))
    echo ""
  done

  if [[ $added -eq 0 ]]; then
    warn "No disks entered — pool setup cancelled."
    return
  fi

  # Source .env so MEDIA_ROOT reflects any value already configured
  [[ -f "$ENV_FILE" ]] && source "$ENV_FILE" 2>/dev/null || true
  local current_media="${MEDIA_ROOT:-/mnt/media}"
  echo ""
  read -rp "Pool mount path [${current_media}]: " pool_input
  local pool_path="${pool_input:-${current_media}}"
  mkdir -p "$pool_path"
  chown "${PUID:-1000}:${PGID:-1000}" "$pool_path" 2>/dev/null || true

  _mergerfs_save_modes
  _mergerfs_save_pool "$pool_path"
  _mergerfs_write_fstab "$pool_path"
  _mergerfs_remount "$pool_path"

  # Keep MEDIA_ROOT in .env in sync with the actual pool path so containers
  # mount the right directory.
  if [[ -f "$ENV_FILE" ]]; then
    if grep -q "^MEDIA_ROOT=" "$ENV_FILE" 2>/dev/null; then
      sed -i "s|^MEDIA_ROOT=.*|MEDIA_ROOT=${pool_path}|" "$ENV_FILE"
    else
      echo "MEDIA_ROOT=${pool_path}" >> "$ENV_FILE"
    fi
    MEDIA_ROOT="$pool_path"
    success "MEDIA_ROOT updated to ${pool_path} in .env"
  fi

  success "MergerFS pool configured at ${pool_path}."
}

_mergerfs_show_pool_detail() {
  _mergerfs_load_modes
  _mergerfs_load_pool

  echo ""
  echo -e "${BOLD}${CYAN}MergerFS Pool Detail${RESET}"
  echo "══════════════════════════════════════════════════════════════"

  # ── Installation status ──────────────────────────────────────────────────────
  if command -v mergerfs &>/dev/null; then
    local mfs_ver
    mfs_ver=$(mergerfs --version 2>&1 | awk '{print $NF}' | head -1)
    echo -e "  ${BOLD}mergerfs version :${RESET} ${GREEN}${mfs_ver:-installed}${RESET}"
  else
    echo -e "  ${BOLD}mergerfs         :${RESET} ${YELLOW}not installed${RESET}"
  fi

  # ── Pool mount point ─────────────────────────────────────────────────────────
  echo -e "  ${BOLD}Pool path        :${RESET} ${MERGERFS_POOL:-${YELLOW}not configured${RESET}}"

  if [[ -n "$MERGERFS_POOL" ]]; then
    if mountpoint -q "$MERGERFS_POOL" 2>/dev/null; then
      echo -e "  ${BOLD}Pool mounted     :${RESET} ${GREEN}yes${RESET}"
      local pool_size pool_used pool_avail pool_pct
      read -r pool_size pool_used pool_avail pool_pct _ < <(
        df -h "$MERGERFS_POOL" 2>/dev/null | awk 'NR==2{print $2, $3, $4, $5}'
      )
      pool_size="${pool_size:-n/a}"; pool_used="${pool_used:-n/a}"
      pool_avail="${pool_avail:-n/a}"; pool_pct="${pool_pct:-n/a}"
      echo -e "  ${BOLD}Pool size        :${RESET} ${pool_size}  used: ${pool_used}  free: ${pool_avail}  (${pool_pct} full)"
    else
      echo -e "  ${BOLD}Pool mounted     :${RESET} ${YELLOW}no — run option 1 or reboot to mount${RESET}"
    fi
  fi

  # ── Configured drives ────────────────────────────────────────────────────────
  echo ""
  echo "──────────────────────────────────────────────────────────────"
  printf "  ${BOLD}%-32s %-6s %-10s %-10s %-8s${RESET}\n" "Drive Path" "Mode" "Size" "Used" "Avail"
  echo "──────────────────────────────────────────────────────────────"

  if [[ ${#DISK_MODES[@]} -eq 0 ]]; then
    echo -e "  ${DIM}No drives configured yet. Use option 1 to set up the pool.${RESET}"
  else
    local path mode col size used avail mounted_marker
    for path in $(printf '%s\n' "${!DISK_MODES[@]}" | sort); do
      mode="${DISK_MODES[$path]}"
      size="n/a"; used="n/a"; avail="n/a"; mounted_marker=""

      if [[ -d "$path" ]]; then
        # Use findmnt to check if a filesystem is mounted at exactly this path.
        # mountpoint -q fails for paths that are directories but not mount roots.
        # findmnt also lets us show what device is mounted there.
        local fmnt_dev
        fmnt_dev=$(findmnt -n -o SOURCE "$path" 2>/dev/null)
        if [[ -n "$fmnt_dev" ]]; then
          mounted_marker=" ${GREEN}● ${fmnt_dev}${RESET}"
          # Only use df on confirmed-mounted paths for accurate per-drive stats
          read -r size used avail _ < <(
            df -h "$path" 2>/dev/null | awk 'NR==2{print $2, $3, $4}'
          )
          size="${size:-n/a}"; used="${used:-n/a}"; avail="${avail:-n/a}"
        else
          mounted_marker=" ${YELLOW}○ not mounted${RESET}"
          size="n/a"; used="n/a"; avail="n/a"
        fi
      else
        mounted_marker=" ${RED}? path missing${RESET}"
      fi

      case "$mode" in
        RW) col="${GREEN}" ;; RO) col="${YELLOW}" ;; NC) col="${CYAN}" ;; *) col="${RESET}" ;;
      esac

      printf "  ${col}%-32s %-6s %-10s %-10s %-8s${RESET}" "$path" "$mode" "$size" "$used" "$avail"
      echo -e "${mounted_marker}"
    done
  fi

  echo "──────────────────────────────────────────────────────────────"
  echo -e "  ${DIM}${GREEN}●${RESET}${DIM} = drive mounted   ${DIM}○${RESET}${DIM} = not mounted   ${YELLOW}?${RESET}${DIM} = path not found${RESET}"
  echo -e "  ${DIM}RW = Read/Write  |  NC = No-Create  |  RO = Read-Only${RESET}"

  # ── Live mount info from the kernel ─────────────────────────────────────────
  if [[ -n "$MERGERFS_POOL" ]] && command -v findmnt &>/dev/null; then
    local fstab_line
    fstab_line=$(findmnt -n -o SOURCE,TARGET,FSTYPE,OPTIONS "$MERGERFS_POOL" 2>/dev/null)
    if [[ -n "$fstab_line" ]]; then
      echo ""
      echo -e "  ${BOLD}Live mount entry:${RESET}"
      echo -e "  ${DIM}${fstab_line}${RESET}"
    fi
  fi
  echo ""
}


_mergerfs_mount_pool() {
  _mergerfs_load_modes
  _mergerfs_load_pool
  echo ""
  echo -e "${BOLD}Mount / Remount MergerFS Pool${RESET}"
  echo ""
  if [[ -z "$MERGERFS_POOL" ]]; then
    warn "No pool configured. Run option 1 (Initial pool setup) first."
    return 1
  fi
  if [[ ${#DISK_MODES[@]} -eq 0 ]]; then
    warn "No disks in pool. Run option 1 or 2 to add disks first."
    return 1
  fi
  echo -e "  Pool path : ${CYAN}${MERGERFS_POOL}${RESET}"
  echo -e "  Disks     : ${#DISK_MODES[@]}"
  echo ""
  if mountpoint -q "$MERGERFS_POOL" 2>/dev/null; then
    info "Pool is currently mounted. Remounting..."
  else
    info "Pool is not mounted. Mounting now..."
  fi
  info "(Run option 7 to create subdirs and fix ownership on branch disks.)"
  _mergerfs_remount "$MERGERFS_POOL"
}

_mergerfs_clear_mountpoint() {
  _mergerfs_load_pool
  local pool_path="${MERGERFS_POOL:-/mnt/media}"
  echo ""
  echo -e "${BOLD}Unmount MergerFS Pool${RESET}"
  echo -e "${DIM}  Cleanly unmounts ${pool_path} without touching data on any branch disk.${RESET}"
  echo ""

  # ── Guard: not mounted ───────────────────────────────────────────────────────
  if ! mountpoint -q "$pool_path" 2>/dev/null; then
    info "${pool_path} is not currently mounted — nothing to unmount."
    return 0
  fi

  # ── Show what is mounted ─────────────────────────────────────────────────────
  local fstype; fstype=$(findmnt -no FSTYPE "$pool_path" 2>/dev/null)
  local source;  source=$(findmnt -no SOURCE "$pool_path" 2>/dev/null)
  echo -e "  Mount point : ${CYAN}${pool_path}${RESET}"
  echo -e "  FS type     : ${fstype:-unknown}"
  echo -e "  Source      : ${source:-unknown}"
  echo ""

  # ── Check for processes with open file handles ───────────────────────────────
  local open_procs=""
  if command -v lsof &>/dev/null; then
    # Naming the mount point lists open files on that filesystem. (lsof +D would
    # recursively walk the entire pool — minutes on a large library.)
    open_procs=$(timeout 30 lsof "$pool_path" 2>/dev/null | awk 'NR>1 {print $1, $2}' | sort -u)
  fi

  if [[ -n "$open_procs" ]]; then
    warn "The following processes have open files on ${pool_path}:"
    echo "$open_procs" | while IFS= read -r line; do
      echo -e "    ${YELLOW}${line}${RESET}"
    done
    echo ""
    warn "Unmounting while these are running may interrupt them."
    echo ""
    echo "  Options:"
    echo "  1) Stop Docker containers using the pool first, then unmount"
    echo "  2) Force unmount now (lazy — detaches immediately, safe for data)"
    echo "  3) Abort"
    echo ""
    read -rp "  Choice [1/2/3]: " choice
    case "$choice" in
      1)
        echo ""
        info "Stopping all running Docker containers..."
        local _running=()
        mapfile -t _running < <(docker ps -q 2>/dev/null)
        [[ ${#_running[@]} -gt 0 ]] && docker stop "${_running[@]}" 2>/dev/null || true
        sleep 2
        ;;
      2)
        echo ""
        warn "Proceeding with lazy unmount..."
        ;;
      3|*)
        info "Aborted — pool remains mounted."
        return 0
        ;;
    esac
  else
    echo ""
    read -rp "  Unmount ${pool_path}? [y/N] " yn
    [[ "$yn" =~ ^[Yy]$ ]] || { info "Aborted — pool remains mounted."; return 0; }
    echo ""
  fi

  # ── Attempt clean unmount, fall back to lazy ─────────────────────────────────
  info "Unmounting ${pool_path}..."
  if umount "$pool_path" 2>/dev/null; then
    success "Pool unmounted cleanly."
  else
    info "Clean unmount busy — trying lazy unmount (umount -l)..."
    if umount -l "$pool_path" 2>/dev/null; then
      success "Pool detached (lazy unmount). Processes will finish with existing handles."
    else
      warn "Could not unmount ${pool_path}."
      warn "Still in use — check with: lsof ${pool_path}"
      return 1
    fi
  fi

  # ── Confirm no longer mounted ────────────────────────────────────────────────
  if mountpoint -q "$pool_path" 2>/dev/null; then
    warn "${pool_path} still appears mounted after unmount attempt."
    return 1
  fi

  echo ""
  success "${pool_path} is now unmounted. Branch disks are untouched."
  info "Run option 6 (Mount / remount pool) to mount again."
}

setup_mergerfs() {
  require_root
  while true; do
    clear
    echo -e "${BOLD}${CYAN}"
    echo "╔══════════════════════════════════════════════════════════╗"
    echo "║               💾  MergerFS Storage Manager              ║"
    echo "╚══════════════════════════════════════════════════════════╝"
    echo -e "${RESET}"
    _mergerfs_show_status
    echo "  1) Initial pool setup (first time)"
    echo "  2) Add a disk to the pool"
    echo "  3) Change a disk's mode (RW / NC / RO)"
    echo "  4) Remove a disk from the pool"
    echo "  5) Show pool & drive details"
    echo "  6) Mount / remount pool"
    echo "  7) Fix ownership & create subdirs on all drives"
    echo "  8) Unmount pool"
    echo "  9) Kernel I/O passthrough (FUSE passthrough) settings"
    echo "  10) Back to main menu"
    echo ""
    read -rp "  Choice: " choice
    case "$choice" in
      1) _mergerfs_initial_setup      || true; pause ;;
      2) _mergerfs_add_disk           || true; pause ;;
      3) _mergerfs_change_mode        || true; pause ;;
      4) _mergerfs_remove_disk        || true; pause ;;
      5) _mergerfs_show_pool_detail   || true; pause ;;
      6) _mergerfs_mount_pool         || true; pause ;;
      7) _mergerfs_provision_branches || true; pause ;;
      8) _mergerfs_clear_mountpoint   || true; pause ;;
      9) _mergerfs_passthrough_menu   || true; pause ;;
      10) return ;;
      *) warn "Invalid choice."; sleep 1 ;;
    esac
  done
}

# =============================================================================
#  Environment & Network
# =============================================================================

configure_env() {
  echo ""
  echo -e "${BOLD}Environment Configuration${RESET}"
  echo -e "${DIM}  Press Enter to keep the value shown in [brackets].${RESET}"
  echo ""
  [[ -f "$ENV_FILE" ]]   && source "$ENV_FILE"   2>/dev/null || true
  [[ -f "$STATE_FILE" ]] && source "$STATE_FILE" 2>/dev/null || true

  read -rp "Your domain (e.g. yourdomain.com) [${DOMAIN:-}]: " input
  DOMAIN="${input:-${DOMAIN:-}}"
  DOMAIN="${DOMAIN//[[:space:]]/}"    # strip any accidental whitespace
  if [[ -z "$DOMAIN" || "$DOMAIN" == "example.com" ]]; then
    warn "Domain is not set or still set to example.com."
    warn "Traefik will fail to obtain certificates until a real domain is configured."
    warn "Re-run option 3 (Configure .env) to set it before deploying."
    DOMAIN="${DOMAIN:-example.com}"
  fi
  _env_plain_ok "Domain" "$DOMAIN" || return 1
  read -rp "ACME/Let's Encrypt email [${ACME_EMAIL:-}]: " input
  ACME_EMAIL="${input:-${ACME_EMAIL:-}}"
  ACME_EMAIL="${ACME_EMAIL//[[:space:]]/}"  # strip any accidental whitespace
  if [[ -z "$ACME_EMAIL" || "$ACME_EMAIL" == *"example.com"* ]]; then
    warn "ACME email is not set or still uses example.com."
    warn "Let's Encrypt requires a real email address for certificate issuance."
    ACME_EMAIL="${ACME_EMAIL:-admin@example.com}"
  fi
  _env_plain_ok "ACME email" "$ACME_EMAIL" || return 1
  read -rp "Config root path [${CONFIG_ROOT:-/opt/friendbox/config}]: " input
  CONFIG_ROOT="${input:-${CONFIG_ROOT:-/opt/friendbox/config}}"
  read -rp "Media root path [${MEDIA_ROOT:-/mnt/media}]: " input
  MEDIA_ROOT="${input:-${MEDIA_ROOT:-/mnt/media}}"
  _env_plain_ok "Config root path" "$CONFIG_ROOT" || return 1
  _env_plain_ok "Media root path"  "$MEDIA_ROOT"  || return 1
  read -rp "PUID [${PUID:-1000}]: " input; PUID="${input:-${PUID:-1000}}"
  read -rp "PGID [${PGID:-1000}]: " input; PGID="${input:-${PGID:-1000}}"
  if ! [[ "$PUID" =~ ^[0-9]+$ ]] || ! [[ "$PGID" =~ ^[0-9]+$ ]]; then
    warn "PUID and PGID must be integers. Defaulting to 1000:1000."
    PUID=1000; PGID=1000
  fi
  read -rp "Timezone [${TZ:-America/Toronto}]: " input
  TZ="${input:-${TZ:-America/Toronto}}"
  _env_plain_ok "Timezone" "$TZ" || return 1
  # Derive USE_TRAEFIK from saved container selection — no prompts here.
  # Traefik dashboard credentials are configured separately via menu option 4.
  load_selected
  local USE_TRAEFIK="false"
  [[ -n "${SELECTED[traefik]+_}" ]] && USE_TRAEFIK="true"

  # Only prompt for and persist PLEX_CLAIM when Plex is selected AND not yet
  # claimed. Once the container has run and been claimed, the token is consumed
  # and the env var is no longer needed. Also skip if Plex isn't selected at all.
  local plex_running=false
  if docker inspect plex --format '{{.State.Status}}' 2>/dev/null | grep -q "running"; then
    plex_running=true
  fi
  if [[ -n "${SELECTED[plex]+_}" && "$plex_running" == "false" ]]; then
    echo ""
    echo -e "  ${BOLD}Plex Claim Token${RESET}"
    echo -e "  ${DIM}Get a fresh token from: https://www.plex.tv/claim  (expires in ~4 minutes)${RESET}"
    echo -e "  ${DIM}Enter it right before completing setup so it doesn't expire.${RESET}"
    echo -e "  ${DIM}Leave blank to skip — you can claim via the Plex web UI after first start.${RESET}"
    echo ""
    read -rp "  Plex claim token [${PLEX_CLAIM:-none}]: " input
    PLEX_CLAIM="${input:-${PLEX_CLAIM:-}}"
    _env_plain_ok "Plex claim token" "$PLEX_CLAIM" || return 1
  fi

  # Preserve existing TRAEFIK_AUTH by reading it raw from the file —
  # NOT from the bash-eval'd environment. Bcrypt hashes contain $$ sequences
  # that get unescaped when .env is sourced, corrupting the hash if written back.
  local existing_auth
  existing_auth=$(grep '^TRAEFIK_AUTH=' "$ENV_FILE" 2>/dev/null | cut -d= -f2- || true)
  existing_auth="${existing_auth:-disabled}"

  _ensure_install_dir

  # Write base keys — preserve any extra keys (provider creds, DNS config, etc.)
  # that were appended by other menu functions.
  _env_set() { _env_put "$1" "$2"; }

  # Seed the file if it doesn't exist yet
  if [[ ! -f "$ENV_FILE" ]]; then
    touch "$ENV_FILE"
    chmod 600 "$ENV_FILE"   # contains API keys, VPN creds, hashed passwords
  fi

  _env_set PUID         "${PUID}"
  _env_set PGID         "${PGID}"
  _env_set TZ           "${TZ}"
  _env_set DOMAIN       "${DOMAIN}"
  _env_set ACME_EMAIL   "${ACME_EMAIL}"
  _env_set CONFIG_ROOT  "${CONFIG_ROOT}"
  _env_set MEDIA_ROOT   "${MEDIA_ROOT}"
  _env_set USE_TRAEFIK  "${USE_TRAEFIK}"
  _env_set TRAEFIK_AUTH "${existing_auth}"
  [[ -n "${SELECTED[plex]+_}" && "$plex_running" == "false" ]] && _env_set PLEX_CLAIM "${PLEX_CLAIM:-}"
  # Seed ROOT_REDIRECT_PORT if not yet set — ensures the compose label
  # ${ROOT_REDIRECT_PORT:-9000} expands to the correct port for the selected
  # root target, not always portainer's 9000 fallback.
  if ! grep -q '^ROOT_REDIRECT_PORT=' "$ENV_FILE" 2>/dev/null; then
    [[ -n "${_redir_port:-}" ]] && _env_set ROOT_REDIRECT_PORT "${_redir_port}"
  fi

  _own "$ENV_FILE"
  success ".env updated (${ENV_FILE})"
  if [[ "$USE_TRAEFIK" == "true" ]]; then
    info "Traefik is selected — use menu option 4 (Traefik configuration) to set dashboard credentials."
  fi
}

# =============================================================================
#  Traefik Configuration
# =============================================================================

# Generates /opt/friendbox/config/traefik/traefik.yml from current .env values.
# Must be called after any Traefik setting changes and before containers start.
# Removes any directory that may exist at the file path before writing.
_traefik_write_config() {
  [[ -f "$ENV_FILE" ]] && source "$ENV_FILE" 2>/dev/null || true
  # TRAEFIK_CERT_RESOLVER must be set in .env so docker-compose.yml labels expand
  # correctly.  For DuckDNS we strip those labels from the compose file entirely
  # (wildcard cert via entrypoint, not per-router); for all other providers the
  # labels stay and the var must equal the resolver name ("letsencrypt").
  local _provider="${TRAEFIK_ACME_PROVIDER:-http}"
  sed -i '/^TRAEFIK_CERT_RESOLVER=/d' "$ENV_FILE" 2>/dev/null || true
  if [[ "$_provider" != "duckdns" ]]; then
    echo "TRAEFIK_CERT_RESOLVER=letsencrypt" >> "$ENV_FILE"
  fi

  local traefik_dir="${INSTALL_DIR}/config/traefik"
  local traefik_cfg="${traefik_dir}/traefik.yml"

  mkdir -p "$traefik_dir"

  # If a directory was accidentally created at the file path, remove it
  if [[ -d "$traefik_cfg" ]]; then
    rm -rf "$traefik_cfg"
    warn "Removed directory at ${traefik_cfg} — replacing with config file."
  fi

  local provider="${TRAEFIK_ACME_PROVIDER:-http}"
  local email="${ACME_EMAIL:-admin@example.com}"

  # Staging CA has much higher rate limits — use for testing until certs work.
  # Switch to production once you confirm the full ACME flow succeeds.
  local ca_server
  if [[ "${ACME_STAGING:-false}" == "true" ]]; then
    ca_server="https://acme-staging-v02.api.letsencrypt.org/directory"
    warn "ACME staging CA active — certs will be issued but NOT trusted by browsers."
    warn "Set ACME_STAGING=false and clear acme.json when ready for production."
  else
    ca_server="https://acme-v02.api.letsencrypt.org/directory"
  fi

  # ── Build the certificatesResolvers block based on provider ─────────────────
  local resolvers_block
  case "$provider" in
    cloudflare)
      # delayBeforeChecks: wait for the TXT record to propagate to all of
      # Let's Encrypt's secondary validation servers before they poll.
      # Without this, secondary validators hit resolvers that haven't
      # propagated the _acme-challenge record yet → 403 "Incorrect TXT record".
      # 30 seconds is sufficient for Cloudflare's typically fast propagation.
      # propagation.delayBeforeChecks is the Traefik v3 field name.
      # The old flat delayBeforeChecks field was removed in v3 and crashes Traefik.
      resolvers_block="  letsencrypt:
    acme:
      email: ${email}
      storage: /etc/traefik/acme.json
      caServer: ${ca_server}
      dnsChallenge:
        provider: cloudflare
        propagation:
          delayBeforeChecks: 30s
        resolvers:
          - \"1.1.1.1:53\"
          - \"1.0.0.1:53\"
          - \"8.8.8.8:53\""
      ;;
    duckdns)
      # DuckDNS can only set TXT records on the root domain, not sub-subdomains.
      # Per-host cert requests (traefik.domain.duckdns.org) always fail because
      # lego looks for _acme-challenge.traefik.domain.duckdns.org which DuckDNS
      # cannot create. The only working approach is a single wildcard cert
      # (*.domain.duckdns.org) requested at the entrypoint level.
      resolvers_block="  letsencrypt:
    acme:
      email: ${email}
      storage: /etc/traefik/acme.json
      caServer: ${ca_server}
      dnsChallenge:
        provider: duckdns
        propagation:
          delayBeforeChecks: 60s
        resolvers:
          - \"1.1.1.1:53\"
          - \"8.8.8.8:53\""
      ;;
    godaddy)
      resolvers_block="  letsencrypt:
    acme:
      email: ${email}
      storage: /etc/traefik/acme.json
      caServer: ${ca_server}
      dnsChallenge:
        provider: godaddy
        resolvers:
          - \"8.8.8.8:53\""
      ;;
    namecheap)
      resolvers_block="  letsencrypt:
    acme:
      email: ${email}
      storage: /etc/traefik/acme.json
      caServer: ${ca_server}
      dnsChallenge:
        provider: namecheap
        resolvers:
          - \"8.8.8.8:53\""
      ;;
    http|*)
      resolvers_block="  letsencrypt:
    acme:
      email: ${email}
      storage: /etc/traefik/acme.json
      caServer: ${ca_server}
      httpChallenge:
        entryPoint: web"
      ;;
  esac

  # For DuckDNS: declare the wildcard domain on the entrypoint so Traefik requests
  # *.domain.duckdns.org once. Individual routers must have tls=true but NO
  # certresolver label — an empty certresolver value still triggers per-router
  # ACME attempts. We patch the compose file directly to strip or restore the
  # certresolver label lines depending on the provider.
  local tls_block=""
  # For DuckDNS: the entrypoint-level certResolver+domains approach is broken in
  # Traefik v3 (confirmed bug: github.com/traefik/traefik/issues/12109).
  # Workaround: inject tls.certresolver and tls.domains labels onto the dashboard
  # router. Traefik issues the wildcard cert for that router; all other routers
  # with tls=true and no certresolver inherit the wildcard cert automatically.
  if [[ "$provider" == "duckdns" ]]; then
    # DuckDNS only: inject wildcard cert labels onto the dashboard router.
    # DuckDNS cannot set _acme-challenge TXT records on sub-subdomains, so
    # per-router individual certs are impossible. The wildcard-on-one-router
    # approach is the only option for DuckDNS.
    # Cloudflare does NOT use this path — it uses per-router certresolver labels
    # (same as GoDaddy/Namecheap). Traefik deduplicates cert requests so the
    # wildcard is issued once and reused for all routers automatically.
    sed -i '/traefik\.http\.routers\.[^.]*\.tls\.certresolver=/d' "$COMPOSE_FILE"
    python3 - "$COMPOSE_FILE" "$DOMAIN" << 'PYEOF'
import re, sys
path   = sys.argv[1]
domain = sys.argv[2]
with open(path) as f:
    content = f.read()
tls_label     = 'traefik.http.routers.dashboard.tls=true'
certres_label = 'traefik.http.routers.dashboard.tls.certresolver=letsencrypt'
domain_main   = 'traefik.http.routers.dashboard.tls.domains[0].main=' + domain
domain_sans   = 'traefik.http.routers.dashboard.tls.domains[0].sans=*.' + domain
if tls_label in content and certres_label not in content:
    old_str = '- "' + tls_label + '"'
    new_str = (
        '- "' + tls_label + '"\n'
        '      - "' + certres_label + '"\n'
        '      - "' + domain_main + '"\n'
        '      - "' + domain_sans + '"'
    )
    content = content.replace(old_str, new_str, 1)
    with open(path, 'w') as f:
        f.write(content)
    print('Wildcard cert labels injected onto dashboard router (' + domain + ').')
else:
    print('Wildcard labels already present or tls=true not found.')
PYEOF
    info "DuckDNS: wildcard cert labels injected onto dashboard router."
  else
    tls_block=""
    # Restore per-router certresolver labels + remove any wildcard labels
    # left by a prior DuckDNS config or a misconfigured Cloudflare setup.
    python3 - "$COMPOSE_FILE" "$DOMAIN" "$TRAEFIK_CERT_RESOLVER" << 'PYEOF'
import re, sys
path      = sys.argv[1]
domain    = sys.argv[2]
certres   = sys.argv[3]   # e.g. "letsencrypt"
with open(path) as f:
    content = f.read()

# Remove wildcard labels injected by duckdns/cloudflare wildcard mode.
for wildcard_label in [
    '\n      - "traefik.http.routers.dashboard.tls.certresolver=letsencrypt"',
    '\n      - "traefik.http.routers.dashboard.tls.domains[0].main=' + domain + '"',
    '\n      - "traefik.http.routers.dashboard.tls.domains[0].sans=*.' + domain + '"',
]:
    content = content.replace(wildcard_label, '')

# Add certresolver to all routers that have tls=true but no certresolver.
# certres is passed as argv[3] — the heredoc is single-quoted so bash
# variables are not expanded inside it; we use a Python variable instead.
routers = re.findall(r'traefik\.http\.routers\.([^.]+)\.tls=true', content)
for router in routers:
    certresolver_label = 'traefik.http.routers.' + router + '.tls.certresolver=' + certres
    tls_label = 'traefik.http.routers.' + router + '.tls=true'
    if certresolver_label not in content:
        content = content.replace(
            '- "' + tls_label + '"',
            '- "' + tls_label + '"\n      - "' + certresolver_label + '"'
        )
with open(path, 'w') as f:
    f.write(content)
print("certresolver labels restored.")
PYEOF
  fi
  cat > "$traefik_cfg" <<EOF
# traefik.yml — generated by friendbox
# Provider: ${provider}
# Do not edit manually — regenerated by 'sudo friendbox' → option 4.

api:
  dashboard: true
  insecure: true

ping: {}

log:
  level: INFO

accessLog:
  filters:
    statusCodes:
      - "400-599"

entryPoints:
  web:
    address: ":80"
    http:
      redirections:
        entryPoint:
          to: websecure
          scheme: https
  websecure:
    address: ":443"
    http3: {}
    forwardedHeaders:
      trustedIPs:
        - "127.0.0.1/32"
        - "172.16.0.0/12"
${tls_block:+${tls_block}
}
  traefik:
    address: ":8080"

providers:
  docker:
    endpoint: "unix:///var/run/docker.sock"
    exposedByDefault: false
  file:
    directory: /etc/traefik/dynamic
    watch: false

certificatesResolvers:
${resolvers_block}
EOF

  _own "$traefik_cfg"

  # ── Write dynamic config — security headers middleware ───────────────────────
  local dynamic_dir="${traefik_dir}/dynamic"
  mkdir -p "$dynamic_dir"
  # Only write headers.yml when it does not already exist — preserves any
  # user customisations to CSP, frame options, or custom headers.
  # To reset to defaults: rm ${CONFIG_ROOT}/traefik/dynamic/headers.yml
  _traefik_write_tls "$dynamic_dir"
  if [[ ! -f "${dynamic_dir}/headers.yml" ]]; then
    cat > "${dynamic_dir}/headers.yml" <<'HDEOF'
http:
  middlewares:
    secHeaders:
      headers:
        stsSeconds: 31536000
        stsIncludeSubdomains: true
        stsPreload: true
        forceSTSHeader: true
        customFrameOptionsValue: "SAMEORIGIN"
        contentTypeNosniff: true
        referrerPolicy: "strict-origin-when-cross-origin"
        permissionsPolicy: "camera=(), microphone=(), geolocation=(), payment=()"
        customResponseHeaders:
          X-Robots-Tag: "noindex,nofollow,nosnippet,noarchive,notranslate,noimageindex"
    # Gzip/brotli compression — applied to arr apps, request managers, and admin UIs.
    # Not applied to Plex or Jellyfin (they manage their own compression internally).
    compress:
      compress: {}
HDEOF
  fi
  _own "$dynamic_dir"

  success "traefik.yml written (provider: ${provider})."
}

_traefik_show_status() {
  [[ -f "$ENV_FILE" ]] && source "$ENV_FILE" 2>/dev/null || true
  load_selected
  echo ""
  local auth_set="not set"
  [[ -n "${TRAEFIK_AUTH:-}" && "${TRAEFIK_AUTH:-}" != "disabled" ]] && auth_set="configured"

  local provider_label="${TRAEFIK_ACME_PROVIDER:-not set}"
  # Annotate providers that use wildcard cert mode
  case "${TRAEFIK_ACME_PROVIDER:-}" in
    duckdns|cloudflare) provider_label="${TRAEFIK_ACME_PROVIDER} ${DIM}(wildcard *.${DOMAIN:-domain})${RESET}" ;;
  esac

  if [[ -n "${SELECTED[traefik]+_}" ]]; then
    echo -e "  ${BOLD}Status        :${RESET} ${GREEN}selected (will deploy)${RESET}"
  else
    echo -e "  ${BOLD}Status        :${RESET} ${YELLOW}not selected${RESET}"
  fi
  local traefik_cfg="${INSTALL_DIR}/config/traefik/traefik.yml"
  if [[ -f "$traefik_cfg" ]]; then
    echo -e "  ${BOLD}traefik.yml   :${RESET} ${GREEN}exists${RESET}"
  else
    echo -e "  ${BOLD}traefik.yml   :${RESET} ${RED}MISSING — save any setting below to generate${RESET}"
  fi
  if [[ -z "${DOMAIN:-}" || "${DOMAIN:-}" == "example.com" ]]; then
    echo -e "  ${BOLD}Domain        :${RESET} ${RED}${DOMAIN:-not set}  ← set via option 2${RESET}"
  else
    echo -e "  ${BOLD}Domain        :${RESET} ${DOMAIN}"
  fi
  if [[ -z "${ACME_EMAIL:-}" || "${ACME_EMAIL:-}" == "admin@example.com" ]]; then
    echo -e "  ${BOLD}ACME email    :${RESET} ${RED}${ACME_EMAIL:-not set}  ← set via option 2${RESET}"
  else
    echo -e "  ${BOLD}ACME email    :${RESET} ${ACME_EMAIL}"
  fi
  echo -e "  ${BOLD}ACME provider :${RESET} ${provider_label}"
  echo -e "  ${BOLD}Dashboard     :${RESET} ${auth_set}"
  if [[ "${ACME_STAGING:-false}" == "true" ]]; then
    echo -e "  ${BOLD}ACME CA       :${RESET} ${YELLOW}STAGING (untrusted certs — use option 4 to switch to production)${RESET}"
  else
    echo -e "  ${BOLD}ACME CA       :${RESET} ${GREEN}production${RESET}"
  fi
  local _redir_host="${ROOT_REDIRECT_HOST:-portainer}"
  local _redir_port="${ROOT_REDIRECT_PORT:-9000}"
  echo -e "  ${BOLD}Root domain   :${RESET} ${CYAN}${_redir_host}:${_redir_port}${RESET}  ${DIM}serves https://${DOMAIN:-yourdomain.com} (option 4 → 8 to change)${RESET}"

  # Per-provider credential summary
  case "${TRAEFIK_ACME_PROVIDER:-}" in
    cloudflare)
      echo -e "  ${BOLD}CF email      :${RESET} ${CF_API_EMAIL:-not set}"
      if [[ -n "${CF_API_KEY:-}" ]]; then
        echo -e "  ${BOLD}CF auth       :${RESET} Global API Key [set]"
      elif [[ -n "${CF_DNS_API_TOKEN:-}" ]]; then
        echo -e "  ${BOLD}CF auth       :${RESET} Scoped API Token [set]"
      else
        echo -e "  ${BOLD}CF auth       :${RESET} ${RED}not set — configure via option 3${RESET}"
      fi
      ;;
    duckdns)
      if [[ -n "${DUCKDNS_TOKEN:-}" ]]; then
        echo -e "  ${BOLD}DuckDNS token :${RESET} [set]"
      else
        echo -e "  ${BOLD}DuckDNS token :${RESET} not set"
      fi
      ;;
    godaddy)
      echo -e "  ${BOLD}GoDaddy key   :${RESET} ${GODADDY_API_KEY:-not set}"
      if [[ -n "${GODADDY_API_SECRET:-}" ]]; then
        echo -e "  ${BOLD}GoDaddy secret:${RESET} [set]"
      else
        echo -e "  ${BOLD}GoDaddy secret:${RESET} not set"
      fi
      ;;
    namecheap)
      echo -e "  ${BOLD}NC API user   :${RESET} ${NAMECHEAP_API_USER:-not set}"
      if [[ -n "${NAMECHEAP_API_KEY:-}" ]]; then
        echo -e "  ${BOLD}NC API key    :${RESET} [set]"
      else
        echo -e "  ${BOLD}NC API key    :${RESET} not set"
      fi
      ;;
    http|"")
      echo -e "  ${DIM}  HTTP challenge — no extra credentials needed.${RESET}"
      ;;
  esac
  echo ""
}


_traefik_validate() {
  [[ -f "$ENV_FILE" ]] && source "$ENV_FILE" 2>/dev/null || true
  local pass=0 fail=0

  _chk() {
    # _chk "label" 0|1 "detail"
    local label="$1" ok="$2" detail="${3:-}"
    if [[ "$ok" == "1" ]]; then
      echo -e "  ${GREEN}[PASS]${RESET} ${label}${detail:+  ${DIM}${detail}${RESET}}"
      pass=$((pass + 1))
    else
      echo -e "  ${RED}[FAIL]${RESET} ${label}${detail:+  ${DIM}${detail}${RESET}}"
      fail=$((fail + 1))
    fi
  }

  echo ""
  echo -e "${BOLD}Traefik Pre-flight Checks${RESET}"
  echo ""

  # ── 1. traefik.yml exists ────────────────────────────────────────────────────
  local cfg="${INSTALL_DIR}/config/traefik/traefik.yml"
  if [[ -f "$cfg" ]]; then
    _chk "traefik.yml exists" 1 "$cfg"
  else
    _chk "traefik.yml exists" 0 "run option 2 or 3 to generate it"
  fi

  # ── 2. acme.json exists and has correct permissions ──────────────────────────
  local acme="${INSTALL_DIR}/config/traefik/acme.json"
  if [[ -f "$acme" ]]; then
    local perms; perms=$(stat -c "%a" "$acme" 2>/dev/null)
    local owner; owner=$(stat -c "%U:%G" "$acme" 2>/dev/null)
    if [[ "$perms" == "600" && "$owner" == "root:root" ]]; then
      _chk "acme.json exists (root:root 600)" 1 "$acme"
    elif [[ "$perms" != "600" ]]; then
      _chk "acme.json permissions" 0 "got ${perms}, need 600 — run: chmod 600 $acme"
    else
      _chk "acme.json ownership" 0 "got ${owner}, need root:root — run: chown root:root $acme"
    fi
  else
    _chk "acme.json exists" 0 "run option 8 (Provision / fix directory ownership) to create it"
  fi

  # ── 3. Domain is set and not placeholder ─────────────────────────────────────
  if [[ -n "${DOMAIN:-}" && "${DOMAIN:-}" != "example.com" ]]; then
    _chk "Domain configured" 1 "${DOMAIN}"
  else
    _chk "Domain configured" 0 "set a real domain via option 2"
  fi

  # ── 4. ACME email is set and not placeholder ─────────────────────────────────
  if [[ -n "${ACME_EMAIL:-}" && "${ACME_EMAIL:-}" != "admin@example.com" ]]; then
    _chk "ACME email configured" 1 "${ACME_EMAIL}"
  else
    _chk "ACME email configured" 0 "set a real email via option 2"
  fi

  # ── 5. ACME provider is set ───────────────────────────────────────────────────
  local provider="${TRAEFIK_ACME_PROVIDER:-}"
  if [[ -n "$provider" ]]; then
    _chk "ACME provider set" 1 "${provider}"
  else
    _chk "ACME provider set" 0 "configure via option 3"
  fi

  # ── 6. Provider credentials present ──────────────────────────────────────────
  case "$provider" in
    cloudflare)
      [[ -n "${CF_API_EMAIL:-}" ]] \
        && _chk "Cloudflare email" 1 "${CF_API_EMAIL}" \
        || _chk "Cloudflare email" 0 "set via option 3"
      if [[ -n "${CF_API_KEY:-}" ]]; then
        _chk "Cloudflare auth method" 1 "Global API Key"
      elif [[ -n "${CF_DNS_API_TOKEN:-}" ]]; then
        _chk "Cloudflare auth method" 1 "Scoped API Token"
      else
        _chk "Cloudflare auth method" 0 "no token or key set — configure via option 3"
      fi
      ;;
    duckdns)
      [[ -n "${DUCKDNS_TOKEN:-}" ]] \
        && _chk "DuckDNS token" 1 \
        || _chk "DuckDNS token" 0 "set via option 3"
      ;;
    godaddy)
      [[ -n "${GODADDY_API_KEY:-}" ]] \
        && _chk "GoDaddy API key" 1 "${GODADDY_API_KEY}" \
        || _chk "GoDaddy API key" 0 "set via option 3"
      [[ -n "${GODADDY_API_SECRET:-}" ]] \
        && _chk "GoDaddy API secret" 1 \
        || _chk "GoDaddy API secret" 0 "set via option 3"
      ;;
    namecheap)
      [[ -n "${NAMECHEAP_API_USER:-}" ]] \
        && _chk "Namecheap API user" 1 "${NAMECHEAP_API_USER}" \
        || _chk "Namecheap API user" 0 "set via option 3"
      [[ -n "${NAMECHEAP_API_KEY:-}" ]] \
        && _chk "Namecheap API key" 1 \
        || _chk "Namecheap API key" 0 "set via option 3"
      [[ -n "${NAMECHEAP_API_IP:-}" ]] \
        && _chk "Namecheap API source IP" 1 "${NAMECHEAP_API_IP}" \
        || _chk "Namecheap API source IP" 0 "required by Namecheap API — set via option 3"
      ;;
    http)
      _chk "HTTP challenge (no creds needed)" 1
      ;;
    *)
      _chk "Provider credentials" 0 "unknown provider: ${provider:-not set}"
      ;;
  esac

  # ── 7. traefik image selected ─────────────────────────────────────────────────
  load_selected
  if [[ -n "${SELECTED[traefik]+_}" ]]; then
    _chk "Traefik selected for deploy" 1
  else
    _chk "Traefik selected for deploy" 0 "select Traefik via main menu option 2"
  fi

  # ── 8. Dashboard auth configured ─────────────────────────────────────────────
  if [[ -n "${TRAEFIK_AUTH:-}" && "${TRAEFIK_AUTH:-}" != "disabled" ]]; then
    _chk "Dashboard auth configured" 1
  else
    _chk "Dashboard auth configured" 0 "set credentials via option 1 (optional but recommended)"
  fi

  # ── 9. DNS: domain resolves ───────────────────────────────────────────────────
  echo ""
  echo -e "  ${DIM}── Network checks (require internet) ──────────────${RESET}"
  if [[ -n "${DOMAIN:-}" && "${DOMAIN:-}" != "example.com" ]]; then
    if command -v dig &>/dev/null; then
      local resolved; resolved=$(dig +short "${DOMAIN}" A 2>/dev/null | head -1)
      [[ -n "$resolved" ]] \
        && _chk "Domain resolves (DNS)" 1 "${DOMAIN} → ${resolved}" \
        || _chk "Domain resolves (DNS)" 0 "${DOMAIN} returned no A record"
    elif command -v nslookup &>/dev/null; then
      local resolved; resolved=$(nslookup "${DOMAIN}" 2>/dev/null | awk '/^Address:/{print $2}' | tail -1)
      [[ -n "$resolved" ]] \
        && _chk "Domain resolves (DNS)" 1 "${DOMAIN} → ${resolved}" \
        || _chk "Domain resolves (DNS)" 0 "${DOMAIN} returned no A record"
    else
      echo -e "  ${DIM}[SKIP] DNS resolution — dig/nslookup not available${RESET}"
    fi
  else
    echo -e "  ${DIM}[SKIP] DNS resolution — domain not configured${RESET}"
  fi

  # ── 10. HTTP challenge: ports 80/443 reachable ───────────────────────────────
  if [[ "${provider:-}" == "http" ]]; then
    for port in 80 443; do
      if command -v nc &>/dev/null; then
        if nc -z -w3 0.0.0.0 "$port" 2>/dev/null; then
          _chk "Port ${port} listening" 1
        else
          _chk "Port ${port} listening" 0 "Traefik may not be running or port is blocked"
        fi
      elif ss -tlnp 2>/dev/null | grep -q ":${port} "; then
        _chk "Port ${port} listening" 1
      else
        _chk "Port ${port} listening" 0 "Traefik may not be running or port is blocked"
      fi
    done
  fi

  # ── 11. DuckDNS token reachability test ──────────────────────────────────────
  if [[ "${provider:-}" == "duckdns" && -n "${DUCKDNS_TOKEN:-}" ]]; then
    local subdomain="${DOMAIN%%.*}"
    local duck_resp
    duck_resp=$(curl -fsSL --max-time 5 \
      "https://www.duckdns.org/update?domains=${subdomain}&token=${DUCKDNS_TOKEN}&ip=" 2>/dev/null)
    if [[ "$duck_resp" == "OK" ]]; then
      _chk "DuckDNS token valid (API ping)" 1
    else
      _chk "DuckDNS token valid (API ping)" 0 "got: ${duck_resp:-no response} — check token"
    fi
  fi

  # ── 12. Cloudflare credential reachability test ─────────────────────────────
  # Two auth methods are supported:
  #   Scoped API Token: CF_DNS_API_TOKEN — verified via /user/tokens/verify (Bearer)
  #   Global API Key:   CF_API_KEY + CF_API_EMAIL — verified via /user (X-Auth-Key)
  # The /user/tokens/verify endpoint rejects Global API Keys (they are not Bearer
  # tokens), which was the cause of the "token rejected" false failure.
  if [[ "${provider:-}" == "cloudflare" ]]; then
    if [[ -n "${CF_API_KEY:-}" && -n "${CF_API_EMAIL:-}" ]]; then
      # Global API Key path — verify via /user endpoint
      local cf_resp
      cf_resp=$(curl -fsSL --max-time 5 \
        -H "X-Auth-Email: ${CF_API_EMAIL}" \
        -H "X-Auth-Key: ${CF_API_KEY}" \
        "https://api.cloudflare.com/client/v4/user" 2>/dev/null)
      if echo "$cf_resp" | grep -q '"success":true'; then
        _chk "Cloudflare credentials valid (Global API Key)" 1
      else
        _chk "Cloudflare credentials valid (Global API Key)" 0 "key rejected or unreachable"
      fi
    elif [[ -n "${CF_DNS_API_TOKEN:-}" ]]; then
      # Scoped API Token path — verify via /user/tokens/verify endpoint
      local cf_resp
      cf_resp=$(curl -fsSL --max-time 5 \
        -H "Authorization: Bearer ${CF_DNS_API_TOKEN}" \
        "https://api.cloudflare.com/client/v4/user/tokens/verify" 2>/dev/null)
      if echo "$cf_resp" | grep -q '"success":true'; then
        _chk "Cloudflare credentials valid (Scoped Token)" 1
      else
        _chk "Cloudflare credentials valid (Scoped Token)" 0 "token rejected or unreachable"
      fi
    else
      _chk "Cloudflare credentials" 0 "neither CF_DNS_API_TOKEN nor CF_API_KEY is set"
    fi
  fi

  # ── 13. traefik.yml YAML structure sanity ────────────────────────────────────
  if [[ -f "$cfg" ]]; then
    if grep -q "^certificatesResolvers:" "$cfg" && grep -q "letsencrypt:" "$cfg"; then
      _chk "traefik.yml has certificatesResolvers" 1
    else
      _chk "traefik.yml has certificatesResolvers" 0 "regenerate via option 2 or 3"
    fi
    if grep -q "^entryPoints:" "$cfg"; then
      _chk "traefik.yml has entryPoints" 1
    else
      _chk "traefik.yml has entryPoints" 0 "regenerate via option 2 or 3"
    fi
    local acme_storage; acme_storage=$(grep "storage:" "$cfg" 2>/dev/null | awk '{print $2}')
    if [[ "$acme_storage" == "/etc/traefik/acme.json" ]]; then
      _chk "acme.json storage path correct" 1 "${acme_storage}"
    else
      _chk "acme.json storage path correct" 0 "got: ${acme_storage:-missing} — regenerate config"
    fi
    # DuckDNS wildcard: entrypoint tls block must have certResolver set
    if grep -q "domains:" "$cfg" 2>/dev/null; then
      if grep -q "certResolver:" "$cfg" 2>/dev/null; then
        _chk "DuckDNS wildcard certResolver set" 1
      else
        _chk "DuckDNS wildcard certResolver set" 0 "traefik.yml missing certResolver in tls block — run option 7 (Emergency recovery) to fix"
      fi
    fi
  fi

  # ── 14. Let's Encrypt rate limit check (crt.sh CT logs) ───────────────────
  # LE limit: 5 duplicate certs per registered domain per rolling 7 days.
  # Skipped when ACME_STAGING=true — rate limits only apply to the production CA.
  if [[ "${ACME_STAGING:-false}" == "true" ]]; then
    echo ""
    echo -e "  ${DIM}[SKIP] LE rate limit check — not applicable when using staging CA${RESET}"
  elif [[ -n "${DOMAIN:-}" && "${DOMAIN:-}" != "example.com" ]]; then
    echo ""
    echo -e "  ${DIM}── Let's Encrypt rate limit check ─────────────────${RESET}"
    local _le_resp
    _le_resp=$(curl -fsSL --max-time 10 \
      "https://crt.sh/?q=%.${DOMAIN}&output=json" 2>/dev/null)
    if [[ -z "$_le_resp" || "$_le_resp" == "[]" || "$_le_resp" == "null" ]]; then
      echo -e "  ${DIM}[SKIP] crt.sh unreachable or no certs found yet for ${DOMAIN}${RESET}"
    else
      local _le_json _le_py
      _le_json=$(mktemp /tmp/crtsh_XXXXXX.json)
      _le_py=$(mktemp /tmp/crtsh_XXXXXX.py)
      echo "$_le_resp" > "$_le_json"
      cat > "$_le_py" << 'PYEOF'
import json, sys, datetime
tmpfile  = sys.argv[1]
week_ago = int(sys.argv[2])
try:
    with open(tmpfile) as f: certs = json.load(f)
except Exception:
    print("parse_error"); sys.exit(0)
recent = []
for c in certs:
    issuer = (c.get("issuer_name") or "").lower()
    if "let's encrypt" not in issuer and "letsencrypt" not in issuer:
        continue
    nb = (c.get("not_before") or c.get("entry_timestamp") or "").replace(" ","T").rstrip("Z")
    try:
        ts = int(datetime.datetime.strptime(nb[:19], "%Y-%m-%dT%H:%M:%S")
                 .replace(tzinfo=datetime.timezone.utc).timestamp())
    except Exception:
        continue
    if ts >= week_ago:
        recent.append((ts, c.get("common_name",""), nb[:10]))
recent.sort(reverse=True)
print(len(recent))
if recent:
    oldest_ts = recent[-1][0]
    reset_dt  = datetime.datetime.utcfromtimestamp(oldest_ts + 7*86400)
    print(reset_dt.strftime("%Y-%m-%d %H:%M UTC"))
    for ts, cn, d in recent[:5]:
        print(f"  {d}  {cn}")
PYEOF
      local _le_week_ago=$(( $(date +%s) - 7 * 86400 ))
      local _le_out
      _le_out=$(python3 "$_le_py" "$_le_json" "$_le_week_ago" 2>/dev/null)
      rm -f "$_le_json" "$_le_py"
      if [[ "$_le_out" == "parse_error" || -z "$_le_out" ]]; then
        echo -e "  ${DIM}[SKIP] Could not parse crt.sh response${RESET}"
      else
        local _le_count _le_reset _le_lines
        _le_count=$(echo "$_le_out" | head -1)
        _le_reset=$(echo "$_le_out" | sed -n '2p')
        _le_lines=$(echo "$_le_out" | tail -n +3)
        if [[ "$_le_count" -ge 5 ]]; then
          _chk "LE rate limit (${_le_count}/5 this week)" 0 \
            "RATE LIMITED — ${_le_count} certs in last 7 days (max: 5)"
          [[ -n "$_le_reset" ]] && \
            echo -e "  ${DIM}  Limit resets: ${_le_reset}${RESET}"
          echo -e "  ${DIM}  Recent certificates issued:${RESET}"
          while IFS= read -r _ln; do
            [[ -n "$_ln" ]] && echo -e "  ${DIM}${_ln}${RESET}"
          done <<< "$_le_lines"
        elif [[ "$_le_count" -ge 3 ]]; then
          _chk "LE rate limit (${_le_count}/5 this week)" 1 \
            "approaching limit — use remaining slots carefully"
          [[ -n "$_le_reset" ]] && \
            echo -e "  ${DIM}  Earliest slot reopens: ${_le_reset}${RESET}"
        else
          _chk "LE rate limit (${_le_count}/5 this week)" 1 "well within limit"
        fi
      fi
    fi
  else
    echo -e "  ${DIM}[SKIP] LE rate limit — domain not configured${RESET}"
  fi

  # ── Summary ───────────────────────────────────────────────────────────────────
  echo ""
  if [[ $fail -eq 0 ]]; then
    success "All checks passed (${pass}/${pass}) — Traefik should be able to obtain certificates."
  else
    warn "${fail} check(s) failed, ${pass} passed — fix the issues above before deploying."
  fi
  echo ""
}

# Returns days remaining on the cert in acme.json, or -1 if no cert/unreadable.
_acme_cert_days_remaining() {
  local acme="${CONFIG_ROOT:-/opt/friendbox/config}/traefik/acme.json"
  [[ ! -f "$acme" || ! -s "$acme" ]] && echo -1 && return
  python3 - "$acme" << 'PYEOF'
import json, base64, sys, subprocess, datetime
try:
    with open(sys.argv[1]) as f:
        data = json.load(f)
    certs = (data.get("letsencrypt") or {}).get("Certificates") or []
    if not certs:
        print(-1); sys.exit(0)
    cert_b64 = certs[0].get("certificate", "")
    if not cert_b64:
        print(-1); sys.exit(0)
    pem = base64.b64decode(cert_b64)
    result = subprocess.run(
        ["openssl", "x509", "-noout", "-enddate"],
        input=pem, capture_output=True
    )
    # Output: notAfter=Mar 15 12:00:00 2026 GMT
    line = result.stdout.decode().strip()
    date_str = line.split("=", 1)[1]
    expiry = datetime.datetime.strptime(date_str, "%b %d %H:%M:%S %Y %Z").replace(
        tzinfo=datetime.timezone.utc)
    days = (expiry - datetime.datetime.now(datetime.timezone.utc)).days
    print(days)
except Exception:
    print(-1)
PYEOF
}

_traefik_live_diag() {
  [[ -f "$ENV_FILE" ]] && source "$ENV_FILE" 2>/dev/null || true
  local api="http://localhost:8080/api"
  echo ""
  echo -e "${BOLD}${CYAN}Traefik Live Routing Diagnostics${RESET}"
  echo "══════════════════════════════════════════════════════════════"

  # ── Check if the traefik container is actually running first ─────────────────
  local traefik_state
  traefik_state=$(docker inspect traefik --format '{{.State.Status}}' 2>/dev/null || echo "missing")
  case "$traefik_state" in
    running)
      success "Traefik container is running"
      ;;
    missing)
      error "Traefik container does not exist — deploy it first:"
      error "  Main menu → option 12 → option 1 (or ensure Traefik is selected)"
      return 1
      ;;
    exited|dead)
      error "Traefik container has exited. Last logs:"
      docker logs traefik --tail=20 2>/dev/null | sed 's/^/  /'
      echo ""
      error "To restart: docker start traefik"
      error "If it keeps crashing, the config may be invalid — regenerate via option 4 → option 3."
      return 1
      ;;
    restarting)
      warn "Traefik container is restarting — it may be crash-looping."
      warn "Check logs: docker logs traefik --tail=30"
      return 1
      ;;
    *)
      warn "Traefik container state: ${traefik_state}"
      ;;
  esac

  # ── Is the API port actually reachable? ──────────────────────────────────────
  if ! curl -fs --max-time 3 "${api}/overview" >/dev/null 2>&1; then
    echo ""
    error "Traefik is running but the API is not responding on localhost:8080."
    echo ""
    echo -e "  ${BOLD}Possible causes:${RESET}"
    echo -e "  ${DIM}1. traefik.yml is missing 'api: insecure: true' — regenerate it:${RESET}"
    echo -e "  ${DIM}   option 4 → option 3 (re-select your ACME provider to regenerate)${RESET}"
    echo -e "  ${DIM}2. The 'traefik' entrypoint on :8080 is missing from traefik.yml${RESET}"
    echo -e "  ${DIM}3. traefik.yml on disk is outdated — regenerate and restart Traefik${RESET}"
    echo ""
    echo -e "  ${BOLD}Current traefik.yml api section:${RESET}"
    local cfg="${INSTALL_DIR}/config/traefik/traefik.yml"
    if [[ -f "$cfg" ]]; then
      grep -A3 "^api:" "$cfg" 2>/dev/null | sed 's/^/  /' || echo "  (could not read)"
    else
      echo -e "  ${RED}traefik.yml not found at ${cfg}${RESET}"
      echo -e "  ${DIM}Run option 4 → option 3 to generate it.${RESET}"
    fi
    echo ""
    echo -e "  ${BOLD}Last 20 Traefik log lines:${RESET}"
    docker logs traefik --tail=20 2>/dev/null | sed 's/^/  /' || echo "  (no logs)"
    return 1
  fi
  success "Traefik API reachable at localhost:8080"

  # ── Registered routers ───────────────────────────────────────────────────────
  echo ""
  echo -e "${BOLD}HTTP Routers:${RESET}"
  local routers_json
  routers_json=$(curl -fs --max-time 5 "${api}/http/routers" 2>/dev/null)
  if [[ -z "$routers_json" || "$routers_json" == "[]" ]]; then
    warn "No HTTP routers registered — Traefik has not picked up any container labels."
    warn "Check: docker inspect <container> | grep traefik"
  else
    echo "$routers_json" | python3 -c "
import json, sys
routers = json.load(sys.stdin)
for r in sorted(routers, key=lambda x: x.get('name','')):
    name   = r.get('name','?')
    rule   = r.get('rule','?')
    status = r.get('status','?')
    ep     = ','.join(r.get('using', r.get('entryPoints',[])))
    err    = r.get('err','') or r.get('error','') or ''
    marker = '✓' if status == 'enabled' else '✗'
    print(f'  {marker} {name:<30} {rule}')
    if err:
        print(f'    ERROR: {err}')
" 2>/dev/null || echo "$routers_json" | python3 -m json.tool | grep -E '"name"|"rule"|"status"|"error"'
  fi

  # ── Services and backend health ──────────────────────────────────────────────
  echo ""
  echo -e "${BOLD}HTTP Services (backend health):${RESET}"
  local services_json
  services_json=$(curl -fs --max-time 5 "${api}/http/services" 2>/dev/null)
  if [[ -n "$services_json" && "$services_json" != "[]" ]]; then
    echo "$services_json" | python3 -c "
import json, sys
services = json.load(sys.stdin)
for s in sorted(services, key=lambda x: x.get('name','')):
    name = s.get('name','?')
    if '@internal' in name: continue
    status = s.get('status','?')
    servers = s.get('loadBalancer',{}).get('servers',[]) or []
    urls = [srv.get('url','?') for srv in servers]
    server_statuses = s.get('serverStatus',{}) or {}
    marker = '✓' if status == 'enabled' else '✗'
    print(f'  {marker} {name:<35} {status}')
    for url, st in server_statuses.items():
        health_marker = '✓' if st == 'UP' else '✗'
        print(f'      {health_marker} {url}  [{st}]')
    if not server_statuses and urls:
        for u in urls: print(f'      → {u}')
" 2>/dev/null || true
  fi

  # ── Container network check ──────────────────────────────────────────────────
  echo ""
  echo -e "${BOLD}Container → medianet IP addresses:${RESET}"
  load_selected
  local cname
  # Check all selected containers, not just a hardcoded subset
  for cname in "${CONTAINER_ORDER[@]}"; do
    [[ -z "${SELECTED[$cname]+_}" ]] && continue
    if docker inspect "$cname" &>/dev/null 2>&1; then
      local ip
      ip=$(docker inspect "$cname" \
        --format '{{range $k,$v := .NetworkSettings.Networks}}{{if eq $k "medianet"}}{{$v.IPAddress}}{{end}}{{end}}' \
        2>/dev/null)
      if [[ -n "$ip" ]]; then
        echo -e "  ${GREEN}✓${RESET} ${cname}: ${ip}"
      else
        echo -e "  ${YELLOW}○${RESET} ${cname}: not on medianet (or not running)"
      fi
    fi
  done

  # ── DOMAIN sanity check ──────────────────────────────────────────────────────
  echo ""
  echo -e "${BOLD}DOMAIN sanity:${RESET}"
  local raw_domain
  raw_domain=$(grep '^DOMAIN=' "$ENV_FILE" 2>/dev/null | cut -d= -f2-)
  local trimmed_domain="${raw_domain// /}"   # strip spaces
  trimmed_domain="${trimmed_domain//[$'\t\r\n']/}"  # strip whitespace
  if [[ "$raw_domain" != "$trimmed_domain" ]]; then
    warn "DOMAIN in .env has trailing whitespace: '${raw_domain}'"
    warn "This breaks Host() rules — run option 2 to resave it."
  else
    echo -e "  ${GREEN}✓${RESET} DOMAIN='${trimmed_domain}' (no whitespace)"
  fi

  # ── acme.json cert check ─────────────────────────────────────────────────────
  echo ""
  echo -e "${BOLD}Certificates in acme.json:${RESET}"
  local acme_file="${INSTALL_DIR}/config/traefik/acme.json"
  if [[ -f "$acme_file" && -s "$acme_file" ]]; then
    python3 - "$acme_file" << 'PYEOF'
import json, base64, sys, subprocess, datetime
try:
    with open(sys.argv[1]) as f:
        data = json.load(f)
    certs = (data.get("letsencrypt") or {}).get("Certificates") or []
    if not certs:
        print("  No certificates stored yet — ACME has not completed successfully")
    else:
        for c in certs:
            domain   = c.get("domain", {})
            main     = domain.get("main", "?")
            sans     = domain.get("sans", [])
            cert_b64 = c.get("certificate", "")
            days_str = "unknown"
            if cert_b64:
                try:
                    pem = base64.b64decode(cert_b64)
                    r = subprocess.run(["openssl","x509","-noout","-enddate"],
                                       input=pem, capture_output=True)
                    line = r.stdout.decode().strip()
                    date_str = line.split("=",1)[1]
                    expiry = datetime.datetime.strptime(
                        date_str, "%b %d %H:%M:%S %Y %Z"
                    ).replace(tzinfo=datetime.timezone.utc)
                    days = (expiry - datetime.datetime.now(datetime.timezone.utc)).days
                    days_str = f"{days} days (expires {expiry.strftime('%Y-%m-%d')})"
                except Exception:
                    pass
            print(f"  ✓ {main}  SANs: {sans}  Valid: {days_str}")
except Exception as e:
    print(f"  Could not parse acme.json: {e}")
PYEOF
  else
    warn "acme.json is empty or missing — no certs issued yet"
  fi

  echo ""
  echo "══════════════════════════════════════════════════════════════"
  echo -e "${DIM}Full router list: curl -s http://localhost:8080/api/http/routers | python3 -m json.tool${RESET}"
  echo ""
}

_traefik_emergency_recover() {
  require_root || return 1
  [[ -f "$ENV_FILE" ]] && source "$ENV_FILE" 2>/dev/null || true
  echo ""
  echo -e "${BOLD}${YELLOW}Traefik Emergency Recovery${RESET}"
  echo ""
  echo -e "  Use this when Traefik is stuck, crashed, or the dashboard is unreachable."
  echo -e "  It will:"
  echo -e "  ${DIM}  1. Stop the Traefik container${RESET}"
  echo -e "  ${DIM}  2. Clear acme.json (removes all stored certificates)${RESET}"
  echo -e "  ${DIM}  3. Regenerate traefik.yml from current settings${RESET}"
  echo -e "  ${DIM}  4. Restart Traefik${RESET}"
  echo ""
  warn "All stored TLS certificates will be cleared."
  warn "Traefik will request new ones on restart — this may take a few minutes."
  echo ""
  read -rp "  Proceed? [y/N] " yn
  [[ "$yn" =~ ^[Yy]$ ]] || { info "Aborted."; return 0; }

  echo ""

  # Stop Traefik
  local traefik_state
  traefik_state=$(docker inspect traefik --format '{{.State.Status}}' 2>/dev/null || echo "missing")
  if [[ "$traefik_state" == "missing" ]]; then
    warn "Traefik container does not exist — skipping stop."
  else
    info "Stopping Traefik..."
    docker stop traefik 2>/dev/null || true
    success "Traefik stopped."
  fi

  # Clear acme.json — but warn first if a valid cert exists to avoid
  # burning a Let's Encrypt rate limit slot unnecessarily.
  local acme="${CONFIG_ROOT:-/opt/friendbox/config}/traefik/acme.json"
  local _days_left
  _days_left=$(_acme_cert_days_remaining)
  if [[ "$_days_left" -gt 30 ]] 2>/dev/null; then
    echo ""
    warn "A valid certificate exists with ${_days_left} days remaining."
    warn "Clearing it will use one of your 5 weekly Let's Encrypt slots."
    warn "Only proceed if you are changing CA (staging ↔ production) or the cert is wrong."
    echo ""
    read -rp "  Clear the existing valid certificate? [y/N] " _cert_yn
    if [[ ! "${_cert_yn:-n}" =~ ^[Yy]$ ]]; then
      info "Keeping existing certificate — skipping acme.json clear."
    fi
  fi
  if [[ "${_cert_yn:-y}" =~ ^[Yy]$ || ! "$_days_left" -gt 30 ]] 2>/dev/null; then
    if [[ -f "$acme" ]]; then
      truncate -s 0 "$acme" \
        && { chown root:root "$acme"; chmod 600 "$acme"; } \
        && success "acme.json cleared (${acme})." \
        || warn "Could not clear acme.json at ${acme}."
    else
      mkdir -p "$(dirname "$acme")"
      touch "$acme" && chown root:root "$acme" && chmod 600 "$acme" \
        && success "acme.json created fresh (${acme})." \
        || warn "Could not create acme.json at ${acme}."
    fi
  fi

  # Regenerate traefik.yml
  _traefik_write_config

  # Self-heal: ensure certResolver is present in the DuckDNS tls block.
  # Older script versions omitted this line, causing Traefik v3 to silently
  # skip the wildcard cert request. Patch the file directly if missing.
  local tcfg="${CONFIG_ROOT:-/opt/friendbox/config}/traefik/traefik.yml"
  [[ ! -f "$tcfg" ]] && tcfg="${INSTALL_DIR}/config/traefik/traefik.yml"
  if [[ -f "$tcfg" ]] && grep -q "domains:" "$tcfg" && ! grep -q "certResolver:" "$tcfg"; then
    sed -i '/^      tls:$/a\        certResolver: letsencrypt' "$tcfg"
    success "traefik.yml patched: added missing certResolver for DuckDNS wildcard cert."
  fi

  # Redeploy ALL containers — Docker bakes labels into container metadata at
  # creation time. Running containers keep their old labels until recreated.
  # Redeploying only Traefik would leave other containers with stale labels.
  if [[ "$traefik_state" != "missing" ]]; then
    info "Redeploying containers whose labels changed..."
    compose_selected up -d
    # traefik.yml / acme.json are bind-mounted files: Compose cannot see their contents
    # change, so Traefik itself must always be recreated to re-read them.
    compose_selected up -d --force-recreate traefik
    success "Containers with changed labels and Traefik were redeployed."
    echo ""
    local _dbind
    _dbind=$(grep -m1 '^TRAEFIK_DASHBOARD_BIND=' "$ENV_FILE" 2>/dev/null | cut -d= -f2- | tr -d '"'"'"' \r')
    if [[ -z "$_dbind" || "$_dbind" == "127.0.0.1" ]]; then
      info "Dashboard (this server only): http://localhost:8080/dashboard/  — or https://dashboard.${DOMAIN:-yourdomain} with your login."
      info "To open the plain-HTTP dashboard to your LAN: set TRAEFIK_DASHBOARD_BIND=0.0.0.0 in .env, then redeploy traefik."
    else
      info "Dashboard should be reachable at: http://$(hostname -I 2>/dev/null | awk '{print $1}'):8080/dashboard/"
    fi
    info "Watch cert request: option 14 → traefik → follow live logs"
    info "If HTTPS cert renewal still fails, run: option 4 → option 5 (pre-flight checks)"
  else
    info "Traefik container was not found — deploy the full stack first:"
    info "  Main menu → option 12 → option 1"
  fi
}

_traefik_set_redirect() {
  [[ -f "$ENV_FILE" ]] && source "$ENV_FILE" 2>/dev/null || true
  load_selected

  # Map container key → [container_name, internal_port]
  # Excludes host-network containers (homeassistant, fail2ban) and
  # non-web services (teamspeak6, mumble, doplarr).
  declare -A _NAME=(
    [traefik]=traefik         [portainer]=portainer     [plex]=plex
    [jellyfin]=jellyfin       [sonarr]=sonarr           [radarr]=radarr
    [prowlarr]=prowlarr       [bazarr]=bazarr           [lidarr]=lidarr
    [qbittorrent]=qbittorrent
    [qbittorrentvpn]=qbittorrentvpn [delugevpn]=delugevpn [nzbget]=nzbget
    [seerr]=seerr     [ombi]=ombi
    [heimdall]=heimdall           [filezilla]=filezilla
    [unifi]=unifi             [actual]=actual           [wgeasy]=wgeasy
    [ampmc]=ampmc             [netbootxyz]=netbootxyz
  )
  declare -A _PORT=(
    [traefik]=8080            [portainer]=9000          [plex]=32400
    [jellyfin]=8096           [sonarr]=8989             [radarr]=7878
    [prowlarr]=9696           [bazarr]=6767             [lidarr]=8686
    [qbittorrent]=8080
    [qbittorrentvpn]=8080     [delugevpn]=8112          [nzbget]=6789
    [seerr]=5055          [ombi]=3579
    [heimdall]=80             [filezilla]=3000
    [unifi]=8443              [actual]=5006             [wgeasy]=51821
    [ampmc]=8080              [netbootxyz]=3000
  )

  local keys=() labels=()
  local k
  for k in "${CONTAINER_ORDER[@]}"; do
    [[ -n "${SELECTED[$k]+_}" && -n "${_NAME[$k]+_}" ]] || continue
    keys+=("$k")
    labels+=("${CONTAINER_NAMES[$k]:-$k}  (${_NAME[$k]}:${_PORT[$k]})")
  done

  local current_host="${ROOT_REDIRECT_HOST:-portainer}"
  local current_port="${ROOT_REDIRECT_PORT:-9000}"
  local d="${DOMAIN:-yourdomain.com}"

  echo ""
  echo -e "${BOLD}Root Domain Target${RESET}"
  echo -e "${DIM}  Visiting https://${d} serves content directly from the selected container.${RESET}"
  echo -e "${DIM}  The URL stays as https://${d} — no redirect.${RESET}"
  echo -e "${DIM}  Current: ${CYAN}${current_host}:${current_port}${RESET}"
  echo ""

  if [[ ${#keys[@]} -eq 0 ]]; then
    warn "No containers with a web UI are selected."
    warn "Select containers first (option 2), then return here."
    return 1
  fi

  local i
  for i in "${!keys[@]}"; do
    local _green=$'\e[0;32m' _reset=$'\e[0m' _dim=$'\e[2m'
    local marker="  "
    [[ "${_NAME[${keys[$i]}]}" == "$current_host" ]] && marker="${_green}▶${_reset} "
    printf "  %s%2d) %s\n" "$marker" "$((i+1))" "${labels[$i]}"
  done
  echo ""
  echo -e "   q) Cancel"
  echo ""

  local ROOT_REDIRECT_HOST ROOT_REDIRECT_PORT
  while true; do
    read -rp "  Choice: " sel
    case "$sel" in
      q|Q) info "Cancelled — root target unchanged."; return 0 ;;
      *)
        if [[ "$sel" =~ ^[0-9]+$ ]] && (( sel >= 1 && sel <= ${#keys[@]} )); then
          local chosen="${keys[$((sel-1))]}"
          ROOT_REDIRECT_HOST="${_NAME[$chosen]}"
          ROOT_REDIRECT_PORT="${_PORT[$chosen]}"
        else
          warn "Invalid choice."
          continue
        fi
        ;;
    esac
    break
  done

  # Persist both host and port to .env
  if grep -q '^ROOT_REDIRECT_HOST=' "$ENV_FILE" 2>/dev/null; then
    sed -i "s|^ROOT_REDIRECT_HOST=.*|ROOT_REDIRECT_HOST=${ROOT_REDIRECT_HOST}|" "$ENV_FILE"
  else
    echo "ROOT_REDIRECT_HOST=${ROOT_REDIRECT_HOST}" >> "$ENV_FILE"
  fi
  if grep -q '^ROOT_REDIRECT_PORT=' "$ENV_FILE" 2>/dev/null; then
    sed -i "s|^ROOT_REDIRECT_PORT=.*|ROOT_REDIRECT_PORT=${ROOT_REDIRECT_PORT}|" "$ENV_FILE"
  else
    echo "ROOT_REDIRECT_PORT=${ROOT_REDIRECT_PORT}" >> "$ENV_FILE"
  fi

  echo ""
  success "Root domain target set to: ${CYAN}${ROOT_REDIRECT_HOST}:${ROOT_REDIRECT_PORT}${RESET}"
  success "Visiting https://${d} will serve ${ROOT_REDIRECT_HOST} directly."
  info "Redeploy Traefik (option 12) to apply the change."
}

configure_traefik() {
  while true; do
    clear
    echo -e "${BOLD}${CYAN}"
    echo "╔══════════════════════════════════════════════════════════╗"
    echo "║             🔀  Traefik Configuration                   ║"
    echo "╚══════════════════════════════════════════════════════════╝"
    echo -e "${RESET}"
    _traefik_show_status

    echo "  1) Set dashboard credentials (username + password)"
    echo "  2) Update domain / ACME email"
    echo "  3) Configure ACME challenge provider"
    echo "  4) Toggle staging / production CA"
    echo "  5) Run pre-flight checks"
    echo "  6) Live routing diagnostics"
    echo "  7) Emergency recovery (clear certs + restart Traefik)"
    echo "  8) Set root domain target (current: ${ROOT_REDIRECT_HOST:-portainer})"
    echo "  9) Back to main menu"
    echo ""
    read -rp "  Choice: " choice
    case "$choice" in
      1) _traefik_set_auth           || true; pause ;;
      2) _traefik_set_domain         || true; pause ;;
      3) _traefik_set_provider       || true; pause ;;
      4) _traefik_toggle_staging     || true; pause ;;
      5) _traefik_validate           || true; pause ;;
      6) _traefik_live_diag          || true; pause ;;
      7) _traefik_emergency_recover  || true; pause ;;
      8) _traefik_set_redirect       || true; pause ;;
      9) return ;;
      *) warn "Invalid choice."; sleep 1 ;;
    esac
  done
}

_traefik_toggle_staging() {
  [[ -f "$ENV_FILE" ]] && source "$ENV_FILE" 2>/dev/null || true
  echo ""
  echo -e "${BOLD}ACME Staging / Production CA${RESET}"
  echo ""
  local current="${ACME_STAGING:-false}"

  if [[ "$current" == "true" ]]; then
    echo -e "  Current mode : ${YELLOW}STAGING${RESET} (Let's Encrypt staging CA — certs not trusted by browsers)"
    echo ""
    echo "  Staging certs confirm the ACME flow works without burning production quota."
    echo "  Switch to production once you see a successful certificate in the logs."
    echo ""
    read -rp "  Switch to PRODUCTION CA? [y/N] " yn
    if [[ "$yn" =~ ^[Yy]$ ]]; then
      sed -i 's/^ACME_STAGING=.*/ACME_STAGING=false/' "$ENV_FILE"
      success "Switched to PRODUCTION CA."
    else
      info "Staying on staging CA."
      return 0
    fi
  else
    echo -e "  Current mode : ${GREEN}PRODUCTION${RESET} (Let's Encrypt production CA)"
    echo ""
    warn "Rate limit reached or testing? Switch to staging to verify your config."
    warn "Staging certs are signed by a fake CA — browsers will warn, but the"
    warn "ACME flow is identical so you can confirm everything works."
    echo ""
    read -rp "  Switch to STAGING CA? [y/N] " yn
    if [[ "$yn" =~ ^[Yy]$ ]]; then
      if grep -q '^ACME_STAGING=' "$ENV_FILE" 2>/dev/null; then
        sed -i 's/^ACME_STAGING=.*/ACME_STAGING=true/' "$ENV_FILE"
      else
        echo "ACME_STAGING=true" >> "$ENV_FILE"
      fi
      success "Switched to STAGING CA."
    else
      info "Staying on production CA."
      return 0
    fi
  fi

  # Regenerate traefik.yml with the new CA server URL
  _traefik_write_config
  success "traefik.yml regenerated."

  # Self-heal: ensure certResolver is present in the DuckDNS tls block.
  # Older script versions omitted this line, causing Traefik v3 to silently
  # skip the wildcard cert request. Patch the file directly if missing.
  local tcfg="${CONFIG_ROOT:-/opt/friendbox/config}/traefik/traefik.yml"
  [[ ! -f "$tcfg" ]] && tcfg="${INSTALL_DIR}/config/traefik/traefik.yml"
  if [[ -f "$tcfg" ]] && grep -q "domains:" "$tcfg" && ! grep -q "certResolver:" "$tcfg"; then
    sed -i '/^      tls:$/a\        certResolver: letsencrypt' "$tcfg"
    success "traefik.yml patched: added missing certResolver for DuckDNS wildcard cert."
  fi

  # Clear acme.json so Traefik requests a fresh cert from the new CA.
  # Keeping a cert issued by the old CA causes Traefik to loop trying to
  # renew it against a CA that won't accept it.
  # Exception: if switching TO staging, warn if a valid production cert exists
  # so the user doesn't accidentally burn a rate limit slot.
  local acme="${CONFIG_ROOT:-/opt/friendbox/config}/traefik/acme.json"
  local _days_left
  _days_left=$(_acme_cert_days_remaining)
  if [[ "${ACME_STAGING:-false}" == "false" && "$_days_left" -gt 30 ]] 2>/dev/null; then
    echo ""
    warn "You have a valid production certificate with ${_days_left} days remaining."
    warn "Switching to staging will clear it and use a Let's Encrypt rate limit slot when you switch back."
    echo ""
    read -rp "  Continue and clear the existing certificate? [y/N] " _cert_yn
    [[ "${_cert_yn:-n}" =~ ^[Yy]$ ]] || { info "Aborted — certificate preserved."; return 0; }
  fi
  if [[ -f "$acme" ]]; then
    truncate -s 0 "$acme"
    success "acme.json cleared."
  fi

  # Redeploy all containers — labels (including DuckDNS wildcard cert labels)
  # are baked into container metadata at creation time. Redeploying only Traefik
  # would leave other containers with stale cert labels from the previous CA.
  local traefik_state
  traefik_state=$(docker inspect traefik --format '{{.State.Status}}' 2>/dev/null || echo "missing")
  if [[ "$traefik_state" == "running" || "$traefik_state" == "exited" ]]; then
    info "Redeploying containers whose labels changed (CA change)..."
    compose_selected up -d
    compose_selected up -d --force-recreate traefik   # re-read traefik.yml / cleared acme.json
    success "Containers with changed labels and Traefik were redeployed."
  else
    info "Traefik is not running — start it with: sudo friendbox → option 12"
  fi
}

_traefik_set_auth() {
  [[ -f "$ENV_FILE" ]] && source "$ENV_FILE" 2>/dev/null || true
  echo ""
  echo -e "${BOLD}Traefik Dashboard Credentials${RESET}"
  echo -e "${DIM}Secures the Traefik dashboard at https://traefik.${DOMAIN:-yourdomain.com}${RESET}"
  echo -e "${DIM}  Press Enter on username to keep the value shown in [brackets].${RESET}"
  echo ""

  if ! command -v htpasswd &>/dev/null; then
    warn "htpasswd not found. Installing apache2-utils..."
    apt-get install -y apache2-utils || { error "Could not install apache2-utils."; return 1; }
  fi

  echo -n "Dashboard username [${TRAEFIK_USER:-admin}]: "
  read -r input
  local dash_user="${input:-${TRAEFIK_USER:-admin}}"
  _env_plain_ok "Username" "$dash_user" || return 1
  [[ "$dash_user" != *:* ]] || { error "Username cannot contain ':' (it separates user and password in basic auth)."; return 1; }
  echo -n "Dashboard password (press Enter to keep existing): "
  read -rs dash_pass; echo ""
  if [[ -z "$dash_pass" ]]; then
    if [[ -n "${TRAEFIK_AUTH:-}" && "${TRAEFIK_AUTH:-}" != "disabled" ]]; then
      info "Password unchanged — keeping existing credentials."
      sed -i '/^TRAEFIK_USER=/d' "$ENV_FILE" 2>/dev/null || true
      echo "TRAEFIK_USER=${dash_user}" >> "$ENV_FILE"
      success "Traefik username updated."
      return 0
    else
      warn "No existing password set — please enter a password."
      return 1
    fi
  fi

  local new_auth
  new_auth=$(htpasswd -nbB "$dash_user" "$dash_pass" | sed 's/\$/\$\$/g')

  sed -i '/^TRAEFIK_AUTH=/d;/^TRAEFIK_USER=/d' "$ENV_FILE" 2>/dev/null || true
  printf 'TRAEFIK_USER=%s\nTRAEFIK_AUTH=%s\n' "$dash_user" "$new_auth" >> "$ENV_FILE"
  success "Traefik dashboard credentials saved."
  info "Redeploy Traefik (menu option 12 → option 2 → select Traefik) to apply changes."
}

_traefik_set_domain() {
  [[ -f "$ENV_FILE" ]] && source "$ENV_FILE" 2>/dev/null || true
  echo ""
  echo -e "${BOLD}Traefik Domain / ACME Email${RESET}"
  echo -e "${DIM}These are used by Traefik for automatic HTTPS certificate issuance.${RESET}"
  echo -e "${DIM}  Press Enter to keep the value shown in [brackets].${RESET}"
  echo ""
  echo -n "Domain (e.g. example.com) [${DOMAIN:-}]: "
  read -r input
  local new_domain="${input:-${DOMAIN:-}}"
  new_domain="${new_domain//[[:space:]]/}"  # strip any accidental whitespace
  [[ -z "$new_domain" ]] && { warn "Domain cannot be empty."; return 1; }
  echo -n "ACME email [${ACME_EMAIL:-}]: "
  read -r input
  local new_email="${input:-${ACME_EMAIL:-}}"
  new_email="${new_email//[[:space:]]/}"  # strip any accidental whitespace
  [[ -z "$new_email" ]] && { warn "ACME email cannot be empty."; return 1; }
  _env_plain_ok "Domain" "$new_domain" || return 1
  _env_plain_ok "ACME email" "$new_email" || return 1

  sed -i '/^DOMAIN=/d;/^ACME_EMAIL=/d' "$ENV_FILE" 2>/dev/null || true
  printf 'DOMAIN=%s\nACME_EMAIL=%s\n' "$new_domain" "$new_email" >> "$ENV_FILE"
  success "Domain and ACME email updated."
  warn "If Traefik is already running, delete acme.json and redeploy Traefik to re-issue certificates."
  _traefik_write_config
}

_traefik_set_provider() {
  [[ -f "$ENV_FILE" ]] && source "$ENV_FILE" 2>/dev/null || true
  echo ""
  echo -e "${BOLD}ACME Challenge Provider${RESET}"
  echo -e "${DIM}Traefik uses ACME to get automatic HTTPS certificates from Let's Encrypt.${RESET}"
  echo -e "${DIM}HTTP challenge is simplest. DNS challenge is required for wildcard certs${RESET}"
  echo -e "${DIM}or if port 80 is blocked on your network.${RESET}"
  echo ""
  echo -e "  1) HTTP challenge  ${DIM}(default — ports 80/443 must be open)${RESET}"
  echo -e "  2) Cloudflare      ${DIM}(DNS challenge via Cloudflare API)${RESET}"
  echo -e "  3) DuckDNS         ${DIM}(DNS challenge via DuckDNS token)${RESET}"
  echo -e "  4) GoDaddy         ${DIM}(DNS challenge via GoDaddy API)${RESET}"
  echo -e "  5) Namecheap       ${DIM}(DNS challenge via Namecheap API)${RESET}"
  echo ""
  echo -n "  Select provider [current: ${TRAEFIK_ACME_PROVIDER:-http}]: "
  read -r sel

  local provider
  case "${sel:-}" in
    1) provider="http"       ;;
    2) provider="cloudflare" ;;
    3) provider="duckdns"    ;;
    4) provider="godaddy"    ;;
    5) provider="namecheap"  ;;
    "") provider="${TRAEFIK_ACME_PROVIDER:-http}" ;;
    *)  warn "Invalid selection."; return 1 ;;
  esac

  # Clear all provider-specific vars so switching providers leaves no stale keys
  sed -i '/^TRAEFIK_ACME_PROVIDER=/d
          /^CF_DNS_API_TOKEN=/d
          /^CF_API_EMAIL=/d
          /^CF_API_KEY=/d
          /^DUCKDNS_TOKEN=/d
          /^GODADDY_API_KEY=/d
          /^GODADDY_API_SECRET=/d
          /^NAMECHEAP_API_USER=/d
          /^NAMECHEAP_API_KEY=/d' "$ENV_FILE" 2>/dev/null || true

  echo "TRAEFIK_ACME_PROVIDER=${provider}" >> "$ENV_FILE"

  # Branch to provider-specific credential prompts
  case "$provider" in
    http)
      success "ACME provider set to HTTP challenge."
      info "Ensure ports 80 and 443 are open and forwarded to this machine."
      ;;
    cloudflare) _traefik_provider_cloudflare ;;
    duckdns)    _traefik_provider_duckdns    ;;
    godaddy)    _traefik_provider_godaddy    ;;
    namecheap)  _traefik_provider_namecheap  ;;
  esac
  _traefik_write_config
}

_traefik_provider_cloudflare() {
  [[ -f "$ENV_FILE" ]] && source "$ENV_FILE" 2>/dev/null || true
  echo ""
  echo -e "${BOLD}Cloudflare DNS Challenge Credentials${RESET}"
  echo ""
  echo -e "  Cloudflare supports two authentication methods:"
  echo -e "  ${BOLD}1) Scoped API Token${RESET} ${DIM}(recommended — least privilege)${RESET}"
  echo -e "  ${DIM}     dash.cloudflare.com → My Profile → API Tokens → Create Token${RESET}"
  echo -e "  ${DIM}     Required permissions: Zone / DNS / Edit  +  Zone / Zone / Read${RESET}"
  echo -e "  ${DIM}     Only email + token needed; no API key.${RESET}"
  echo ""
  echo -e "  ${BOLD}2) Global API Key${RESET} ${DIM}(simpler — full account access)${RESET}"
  echo -e "  ${DIM}     dash.cloudflare.com → My Profile → API Tokens → Global API Key${RESET}"
  echo -e "  ${DIM}     Requires email + Global API Key (not a scoped token).${RESET}"
  echo ""

  # Detect existing auth method to show the right default
  local _existing_method=1
  [[ -n "${CF_API_KEY:-}" ]] && _existing_method=2

  echo -e "  ${DIM}Press Enter to keep existing values.${RESET}"
  echo ""

  read -rp "  Auth method [1=Scoped Token / 2=Global API Key] (${_existing_method}): " _method_input
  local _method="${_method_input:-${_existing_method}}"

  echo ""
  echo -n "  Cloudflare account email [${CF_API_EMAIL:-}]: "
  read -r input
  local cf_email="${input:-${CF_API_EMAIL:-}}"
  [[ -z "$cf_email" ]] && { warn "Email required."; return 1; }
  _cred_ok "Cloudflare email" "$cf_email" || return 1

  if [[ "$_method" == "2" ]]; then
    # ── Global API Key ─────────────────────────────────────────────────────────
    echo -n "  Global API Key (press Enter to keep existing): "
    read -rs input; echo ""
    local cf_key
    if [[ -n "$input" ]]; then
      cf_key="$input"
    elif [[ -n "${CF_API_KEY:-}" ]]; then
      cf_key="$CF_API_KEY"
      info "  Global API Key unchanged."
    else
      warn "  Global API Key is required."; return 1
    fi
    _cred_ok "Cloudflare Global API Key" "$cf_key" || return 1
    # Clear all CF credential vars from .env only now that every value is validated
    sed -i '/^CF_API_EMAIL=/d;/^CF_DNS_API_TOKEN=/d;/^CF_API_KEY=/d' "$ENV_FILE" 2>/dev/null || true
    printf "CF_API_EMAIL='%s'\n" "$cf_email" >> "$ENV_FILE"
    printf "CF_API_KEY='%s'\n" "$cf_key" >> "$ENV_FILE"
    success "Cloudflare credentials saved (Global API Key method)."
    info "  Traefik will authenticate using CF_API_EMAIL + CF_API_KEY."
  else
    # ── Scoped API Token ────────────────────────────────────────────────────────
    echo -n "  Scoped API Token (press Enter to keep existing): "
    read -rs input; echo ""
    local cf_token
    if [[ -n "$input" ]]; then
      cf_token="$input"
    elif [[ -n "${CF_DNS_API_TOKEN:-}" ]]; then
      cf_token="$CF_DNS_API_TOKEN"
      info "  API token unchanged."
    else
      warn "  Scoped API token is required."; return 1
    fi
    _cred_ok "Cloudflare API token" "$cf_token" || return 1
    sed -i '/^CF_API_EMAIL=/d;/^CF_DNS_API_TOKEN=/d;/^CF_API_KEY=/d' "$ENV_FILE" 2>/dev/null || true
    printf "CF_API_EMAIL='%s'\n" "$cf_email" >> "$ENV_FILE"
    printf "CF_DNS_API_TOKEN='%s'\n" "$cf_token" >> "$ENV_FILE"
    success "Cloudflare credentials saved (Scoped API Token method)."
    info "  Traefik will authenticate using CF_DNS_API_TOKEN."
  fi
}

_traefik_provider_duckdns() {
  [[ -f "$ENV_FILE" ]] && source "$ENV_FILE" 2>/dev/null || true
  echo ""
  echo -e "${BOLD}DuckDNS DNS Challenge Credentials${RESET}"
  echo -e "${DIM}  Find your token at: www.duckdns.org (shown after login)${RESET}"
  echo -e "${DIM}  Press Enter to keep current value. Leave blank to clear.${RESET}"
  echo ""

  echo -n "DuckDNS token [${DUCKDNS_TOKEN:-}]: "
  read -r input
  local duck_token
  if [[ -n "$input" ]]; then
    duck_token="$input"
  elif [[ -n "${DUCKDNS_TOKEN:-}" ]]; then
    duck_token="$DUCKDNS_TOKEN"
    info "Token unchanged."
  else
    warn "Token is required."; return 1
  fi

  _cred_ok "DuckDNS token" "$duck_token" || return 1
  sed -i '/^DUCKDNS_TOKEN=/d' "$ENV_FILE" 2>/dev/null || true
  # Single-quote value — token could contain special characters.
  printf "DUCKDNS_TOKEN='%s'\n" "$duck_token" >> "$ENV_FILE"
  success "DuckDNS credentials saved."
}

_traefik_provider_godaddy() {
  [[ -f "$ENV_FILE" ]] && source "$ENV_FILE" 2>/dev/null || true
  echo ""
  echo -e "${BOLD}GoDaddy DNS Challenge Credentials${RESET}"
  echo -e "${DIM}  Create a Production API key at: developer.godaddy.com → Keys${RESET}"
  echo -e "${DIM}  Press Enter to keep the value shown in [brackets].${RESET}"
  echo ""

  echo -n "GoDaddy API key [${GODADDY_API_KEY:-}]: "
  read -r input
  local gd_key="${input:-${GODADDY_API_KEY:-}}"
  [[ -z "$gd_key" ]] && { warn "API key required."; return 1; }

  echo -n "GoDaddy API secret (press Enter to keep existing): "
  read -rs input; echo ""
  local gd_secret
  if [[ -n "$input" ]]; then
    gd_secret="$input"
  elif [[ -n "${GODADDY_API_SECRET:-}" ]]; then
    gd_secret="$GODADDY_API_SECRET"
    info "Secret unchanged."
  else
    warn "API secret is required."; return 1
  fi

  _cred_ok "GoDaddy API key"    "$gd_key"    || return 1
  _cred_ok "GoDaddy API secret" "$gd_secret" || return 1
  sed -i '/^GODADDY_API_KEY=/d;/^GODADDY_API_SECRET=/d;/^GODDADDY_API_SECRET=/d' "$ENV_FILE" 2>/dev/null || true
  # Single-quote values — API secrets can contain $ which bash expands on source.
  printf "GODADDY_API_KEY='%s'\nGODADDY_API_SECRET='%s'\n" "$gd_key" "$gd_secret" >> "$ENV_FILE"
  success "GoDaddy credentials saved."
}

_traefik_provider_namecheap() {
  [[ -f "$ENV_FILE" ]] && source "$ENV_FILE" 2>/dev/null || true
  echo ""
  echo -e "${BOLD}Namecheap DNS Challenge Credentials${RESET}"
  echo -e "${DIM}  Enable API access at: ap.www.namecheap.com → Profile → Tools → API Access${RESET}"
  echo -e "${DIM}  Your IP must be whitelisted in Namecheap's API settings.${RESET}"
  echo -e "${DIM}  Press Enter to keep the value shown in [brackets].${RESET}"
  echo ""

  echo -n "Namecheap API username [${NAMECHEAP_API_USER:-}]: "
  read -r input
  local nc_user="${input:-${NAMECHEAP_API_USER:-}}"
  [[ -z "$nc_user" ]] && { warn "API username required."; return 1; }

  echo -n "Namecheap API key (press Enter to keep existing): "
  read -rs input; echo ""
  local nc_key
  if [[ -n "$input" ]]; then
    nc_key="$input"
  elif [[ -n "${NAMECHEAP_API_KEY:-}" ]]; then
    nc_key="$NAMECHEAP_API_KEY"
    info "API key unchanged."
  else
    warn "API key is required."; return 1
  fi

  echo -n "Namecheap API source IP (press Enter to auto-detect, must be whitelisted in NC API settings) [${NAMECHEAP_API_IP:-}]: "
  read -r input
  local nc_ip
  if [[ -n "$input" ]]; then
    nc_ip="$input"
  elif [[ -n "${NAMECHEAP_API_IP:-}" ]]; then
    nc_ip="$NAMECHEAP_API_IP"
    info "Source IP unchanged: ${nc_ip}"
  else
    info "Detecting public IP..."
    nc_ip=$(curl -fsSL --max-time 5 https://api.ipify.org 2>/dev/null) || nc_ip=""
    if [[ -n "$nc_ip" ]]; then
      info "Detected: ${nc_ip}"
      warn "Ensure this IP is whitelisted in Namecheap API settings before deploying."
    else
      warn "Could not detect public IP. Enter it manually or whitelist your IP at Namecheap."
      nc_ip=""
    fi
  fi

  _cred_ok "Namecheap API user" "$nc_user" || return 1
  _cred_ok "Namecheap API key"  "$nc_key"  || return 1
  _cred_ok "Namecheap source IP" "$nc_ip"  || return 1
  sed -i '/^NAMECHEAP_API_USER=/d;/^NAMECHEAP_API_KEY=/d;/^NAMECHEAP_API_IP=/d' "$ENV_FILE" 2>/dev/null || true
  # Single-quote values — API keys can contain $ which bash expands on source.
  printf "NAMECHEAP_API_USER='%s'\nNAMECHEAP_API_KEY='%s'\n" "$nc_user" "$nc_key" >> "$ENV_FILE"
  [[ -n "$nc_ip" ]] && printf "NAMECHEAP_API_IP='%s'\n" "$nc_ip" >> "$ENV_FILE"
  success "Namecheap credentials saved."
}

# =============================================================================
#  Service Credentials (VPN clients, AMP, Mumble)
# =============================================================================

_creds_show_status() {
  [[ -f "$ENV_FILE" ]] && source "$ENV_FILE" 2>/dev/null || true
  load_selected
  echo ""

  # Jellyfin HW accel status
  if [[ -n "${SELECTED[jellyfin]+_}" ]]; then
    local _jf_hw="${JELLYFIN_HW_ACCEL:-none}"
    local _jf_col="${DIM}"
    [[ "$_jf_hw" != "none" ]] && _jf_col="${GREEN}"
    echo -e "  ${BOLD}Jellyfin HW accel :${RESET} ${_jf_col}${_jf_hw}${RESET}"
    echo ""
  fi

  # VPN
  local vpn_containers=()
  local k
  for k in "${VPN_CONTAINERS[@]}"; do
    [[ -n "${SELECTED[$k]+_}" ]] && vpn_containers+=("${CONTAINER_NAMES[$k]}")
  done
  if [[ ${#vpn_containers[@]} -gt 0 ]]; then
    echo -e "  ${BOLD}VPN client containers :${RESET} ${vpn_containers[*]}"
    echo -e "  ${DIM}  (External provider credentials — unrelated to WireGuard Easy)${RESET}"
    echo -e "  ${BOLD}VPN provider   :${RESET} ${VPN_PROV:-not set}"
    echo -e "  ${BOLD}VPN client     :${RESET} ${VPN_CLIENT:-not set}"
    echo -e "  ${BOLD}Strict port fwd:${RESET} ${STRICT_PORT_FORWARD:-yes (default)}"
    echo -e "  ${BOLD}VPN user       :${RESET} ${VPN_USER:-not set}"
    echo -e "  ${BOLD}VPN password   :${RESET} ${VPN_PASS:+[set]}"
    echo -e "  ${BOLD}LAN CIDR       :${RESET} ${LAN_NETWORK:-not set}"
  else
    echo -e "  ${DIM}No VPN client containers selected.${RESET}"
  fi
  echo ""

  # AMP
  if [[ -n "${SELECTED[ampmc]+_}" ]]; then
    echo -e "  ${BOLD}AMP username   :${RESET} ${AMP_USER:-not set}"
    echo -e "  ${BOLD}AMP password   :${RESET} ${AMP_PASS:+[set]}"
    echo ""
  fi

  # Mumble
  if [[ -n "${SELECTED[mumble]+_}" ]]; then
    echo -e "  ${BOLD}Mumble superuser password :${RESET} ${MUMBLE_SUPERUSER_PASSWORD:+[set]}"
    echo ""
  fi

  # Doplarr
  if [[ -n "${SELECTED[doplarr]+_}" ]]; then
    echo -e "  ${BOLD}Doplarr Discord token  :${RESET} ${DOPLARR_DISCORD_TOKEN:+[set]}"
    echo -e "  ${BOLD}Doplarr Seerr API      :${RESET} ${DOPLARR_OVERSEERR_API:+[set]}"
    echo -e "  ${BOLD}Doplarr Radarr API     :${RESET} ${DOPLARR_RADARR_API:+[set]}"
    echo -e "  ${BOLD}Doplarr Sonarr API     :${RESET} ${DOPLARR_SONARR_API:+[set]}"
    echo ""
  fi

  # WireGuard Easy
  if [[ -n "${SELECTED[wgeasy]+_}" ]]; then
    local _wg_init="${WGEASY_INIT_ENABLED:-false}"
    if [[ "$_wg_init" == "true" ]]; then
      echo -e "  ${BOLD}WG-Easy init username  :${RESET} ${WGEASY_INIT_USERNAME:-admin}"
      echo -e "  ${BOLD}WG-Easy init password  :${RESET} ${WGEASY_INIT_PASSWORD:+[set]}"
      echo -e "  ${BOLD}WG-Easy init host      :${RESET} ${WGEASY_INIT_HOST:-not set}"
      echo -e "  ${DIM}  (INIT_* vars used on first start only — configure via web UI after deploy)${RESET}"
    else
      echo -e "  ${BOLD}WG-Easy unattended init:${RESET} ${DIM}disabled — setup wizard will run on first visit${RESET}"
    fi
    echo ""
  fi
}

configure_service_credentials() {
  while true; do
    clear
    echo -e "${BOLD}${CYAN}"
    echo "╔══════════════════════════════════════════════════════════╗"
    echo "║           🔑  Service Credentials                       ║"
    echo "╚══════════════════════════════════════════════════════════╝"
    echo -e "${RESET}"
    _creds_show_status

    # Build menu dynamically based on what's selected
    load_selected
    local opt_num=1
    declare -A CRED_OPTS=()

    local vpn_needed=false
    local k
    for k in "${VPN_CONTAINERS[@]}"; do
      [[ -n "${SELECTED[$k]+_}" ]] && vpn_needed=true
    done

    if [[ "$vpn_needed" == "true" ]]; then
      echo "  ${opt_num}) Configure VPN client credentials (qBittorrentVPN / DelugeVPN)"
      CRED_OPTS[$opt_num]="vpn"
      opt_num=$((opt_num + 1))
    fi

    if [[ -n "${SELECTED[ampmc]+_}" ]]; then
      echo "  ${opt_num}) Configure AMP credentials"
      CRED_OPTS[$opt_num]="amp"
      opt_num=$((opt_num + 1))
    fi

    if [[ -n "${SELECTED[mumble]+_}" ]]; then
      echo "  ${opt_num}) Configure Mumble superuser password"
      CRED_OPTS[$opt_num]="mumble"
      opt_num=$((opt_num + 1))
    fi

    if [[ -n "${SELECTED[jellyfin]+_}" ]]; then
      echo "  ${opt_num}) Jellyfin — configure hardware acceleration"
      CRED_OPTS[$opt_num]="jellyfin_hw_setup"
      opt_num=$((opt_num + 1))
      echo "  ${opt_num}) Jellyfin — run hardware acceleration diagnostic"
      CRED_OPTS[$opt_num]="jellyfin_hw_check"
      opt_num=$((opt_num + 1))
    fi

    if [[ -n "${SELECTED[doplarr]+_}" ]]; then
      echo "  ${opt_num}) Configure Doplarr credentials (Discord + API tokens)"
      CRED_OPTS[$opt_num]="doplarr"
      opt_num=$((opt_num + 1))
    fi

    if [[ -n "${SELECTED[wgeasy]+_}" ]]; then
      echo "  ${opt_num}) Configure WireGuard Easy first-start setup"
      CRED_OPTS[$opt_num]="wgeasy"
      opt_num=$((opt_num + 1))
    fi

    if [[ $opt_num -eq 1 ]]; then
      echo -e "  ${DIM}No services requiring configuration are currently selected.${RESET}"
      echo -e "  ${DIM}Select VPN containers, AMP, Mumble, Jellyfin, Doplarr, or WireGuard Easy first (option 2).${RESET}"
      echo -e "  ${DIM}(WireGuard Easy v15 can also be configured via its web UI without using this wizard.)${RESET}"
    fi

    echo "  ${opt_num}) Back to main menu"
    CRED_OPTS[$opt_num]="back"
    echo ""
    read -rp "  Choice: " choice

    if [[ -z "${CRED_OPTS[$choice]+_}" ]]; then
      warn "Invalid choice."; sleep 1; continue
    fi

    case "${CRED_OPTS[$choice]}" in
      vpn)              _creds_configure_vpn    || true; pause ;;
      amp)              _creds_configure_amp    || true; pause ;;
      mumble)           _creds_configure_mumble || true; pause ;;
      jellyfin_hw_setup) _jellyfin_hw_setup             ;;   # has its own loop+return
      jellyfin_hw_check) _jellyfin_hw_check     || true; pause ;;
      doplarr)          _creds_configure_doplarr || true; pause ;;
      wgeasy)           _creds_configure_wgeasy  || true; pause ;;
      back)             return ;;
    esac
  done
}

# --- PIA + WireGuard region -------------------------------------------------------------------
# The binhex VPN images read the PIA WireGuard server from the Endpoint line of
# <CONFIG_ROOT>/<client>/wireguard/wg0.conf (the VPN_REMOTE_SERVER variable is ignored for PIA
# WireGuard). The name must be the "<region>.pvt.site" form: the port-forward check matches that
# form, and the "<region>.privacy.network" names resolve to a mix of live and dead servers, so the
# key request fails at random. _PIA_ROOT is a test hook that prefixes every path.
_pia_wg_confs() {
  local root c; root=$(_envget CONFIG_ROOT); root="${root:-/opt/friendbox/config}"
  for c in delugevpn qbittorrentvpn; do
    [[ -f "${_PIA_ROOT:-}${root}/${c}/wireguard/wg0.conf" ]] && echo "${_PIA_ROOT:-}${root}/${c}/wireguard/wg0.conf"
  done
  return 0
}

# Normalise "CA Toronto", "ca-toronto", "ca-toronto.privacy.network" to "ca-toronto.pvt.site"; fails on junk.
_pia_wg_region_name() {
  local r="${1,,}"; r="${r// /-}"
  r="${r%.privacy.network}"; r="${r%.pvt.site}"
  [[ "$r" =~ ^[a-z][a-z0-9-]{1,40}$ ]] || return 1
  echo "${r}.pvt.site"
}

_pia_wg_endpoint() { grep -m1 '^Endpoint' "$1" 2>/dev/null | sed 's/^Endpoint[[:space:]]*=[[:space:]]*//; s/:[0-9]*$//' || true; }

# Prints one "<path> <endpoint>" line per wg0.conf whose Endpoint is not a .pvt.site name.
_pia_wg_endpoint_bad() {
  local c e
  for c in $(_pia_wg_confs); do
    e=$(_pia_wg_endpoint "$c")
    [[ -n "$e" && "$e" != *.pvt.site ]] && echo "${c} ${e}"
  done
  return 0
}

_pia_wg_region_set() {
  local confs c cur host input
  confs=$(_pia_wg_confs)
  echo ""
  echo -e "${DIM}  PIA with WireGuard: the region is the Endpoint line in wireguard/wg0.conf. Use a region that${RESET}"
  echo -e "${DIM}  forwards ports, written as <region>.pvt.site (for example ca-toronto, ca-montreal, ca-ontario,${RESET}"
  echo -e "${DIM}  ca-vancouver, netherlands, austria). nl-amsterdam does not forward ports.${RESET}"
  if [[ -z "$confs" ]]; then
    echo -e "${DIM}  No wg0.conf yet. Start the VPN client once so it creates the file, then open this menu again${RESET}"
    echo -e "${DIM}  to choose the region.${RESET}"
    return 0
  fi
  for c in $confs; do
    cur=$(_pia_wg_endpoint "$c")
    echo "    ${c%/wireguard/wg0.conf}: ${cur:-unknown}"
  done
  read -rp "PIA region (Enter to keep): " input
  [[ -z "$input" ]] && return 0
  host=$(_pia_wg_region_name "$input") || { warn "Not a valid region name (letters, digits and dashes, e.g. ca-toronto)."; return 0; }
  for c in $confs; do
    cp -p "$c" "${c}.bak" 2>/dev/null || true
    sed -i "s|^Endpoint[[:space:]]*=.*|Endpoint = ${host}:1337|" "$c"
  done
  success "Region set to ${host}. Redeploy the VPN client (menu 12) so it takes effect."
}

_creds_configure_vpn() {
  [[ -f "$ENV_FILE" ]] && source "$ENV_FILE" 2>/dev/null || true
  echo ""
  echo -e "${BOLD}VPN Client Credentials${RESET}"
  echo -e "${DIM}Used by qBittorrentVPN and/or DelugeVPN to route download traffic through an${RESET}"
  echo -e "${DIM}external VPN provider (e.g. PIA, Mullvad). Unrelated to WireGuard Easy.${RESET}"
  echo -e "${DIM}  Press Enter to keep the value shown in [brackets].${RESET}"
  echo ""

  read -rp "VPN provider (pia, airvpn, mullvad, custom) [${VPN_PROV:-pia}]: " input
  VPN_PROV="${input:-${VPN_PROV:-pia}}"
  read -rp "VPN client (openvpn, wireguard) [${VPN_CLIENT:-openvpn}]: " input
  VPN_CLIENT="${input:-${VPN_CLIENT:-openvpn}}"
  if [[ "${VPN_PROV,,}" == "pia" ]]; then
    echo ""
    echo -e "${DIM}  PIA forwards ports only on some regions (for example ca-toronto, ca-montreal, ca-ontario,${RESET}"
    echo -e "${DIM}  ca-vancouver, de-frankfurt, netherlands; not nl-amsterdam). OpenVPN takes the region from the${RESET}"
    echo -e "${DIM}  .ovpn file in <CONFIG_ROOT>/<client>/openvpn/. With strict mode on, the client does not start on a${RESET}"
    echo -e "${DIM}  region without port forwarding. Off: it starts, but without incoming connections.${RESET}"
    local _sp_cur="${STRICT_PORT_FORWARD:-yes}" _sp_def="Y/n"
    [[ "${_sp_cur,,}" == "no" ]] && _sp_def="y/N"
    read -rp "Strict port forwarding (refuse to start without a forwarded port)? [${_sp_def}]: " input
    case "${input,,}" in
      y|yes) STRICT_PORT_FORWARD=yes ;;
      n|no)  STRICT_PORT_FORWARD=no ;;
      *)     STRICT_PORT_FORWARD="${_sp_cur,,}" ;;
    esac
    [[ "${VPN_CLIENT,,}" == "wireguard" ]] && { _pia_wg_region_set || true; }
    echo ""
  fi
  read -rp "VPN username [${VPN_USER:-}]: " input
  VPN_USER="${input:-${VPN_USER:-}}"
  read -srp "VPN password (press Enter to keep existing): " input; echo ""
  if [[ -n "$input" ]]; then
    VPN_PASS="$input"
  elif [[ -z "${VPN_PASS:-}" ]]; then
    warn "VPN password is required."; return 1
  else
    info "VPN password unchanged."
  fi
  # Include both your LAN subnet AND the Docker bridge subnet.
  # The bridge subnet lets Traefik reach the VPN container for health checks
  # and reverse proxying despite the VPN tunnel being active.
  # Detect the actual medianet subnet Docker assigned — it varies per install.
  local docker_subnet
  docker_subnet=$(docker network inspect medianet --format '{{range .IPAM.Config}}{{.Subnet}}{{end}}' 2>/dev/null || true)
  local lan_default="192.168.1.0/24${docker_subnet:+,${docker_subnet}}"
  read -rp "LAN network CIDR [${LAN_NETWORK:-${lan_default}}]: " input
  LAN_NETWORK="${input:-${LAN_NETWORK:-${lan_default}}}"

  local var
  STRICT_PORT_FORWARD="${STRICT_PORT_FORWARD:-yes}"
  for var in VPN_PROV VPN_CLIENT VPN_USER VPN_PASS LAN_NETWORK STRICT_PORT_FORWARD; do
    _cred_ok "$var" "${!var}" || return 1
  done
  for var in VPN_PROV VPN_CLIENT VPN_USER VPN_PASS LAN_NETWORK STRICT_PORT_FORWARD; do
    sed -i "/^${var}=/d" "$ENV_FILE" 2>/dev/null || true
    # Single-quote the value so special characters (e.g. $ in passwords) are
    # written literally and not expanded when .env is later sourced by bash.
    printf "%s='%s'\n" "$var" "${!var}" >> "$ENV_FILE"
  done
  success "VPN credentials saved."
}

_creds_configure_amp() {
  [[ -f "$ENV_FILE" ]] && source "$ENV_FILE" 2>/dev/null || true
  echo ""
  echo -e "${BOLD}AMP (Game Server Panel) Credentials${RESET}"
  echo -e "${DIM}  Press Enter to keep the value shown in [brackets].${RESET}"
  echo ""
  read -rp "AMP admin username [${AMP_USER:-admin}]: " input
  AMP_USER="${input:-${AMP_USER:-admin}}"
  read -srp "AMP admin password (press Enter to keep existing): " input; echo ""
  if [[ -n "$input" ]]; then
    AMP_PASS="$input"
  elif [[ -z "${AMP_PASS:-}" ]]; then
    warn "AMP password is required."; return 1
  else
    info "AMP password unchanged."
  fi
  _cred_ok "AMP username" "$AMP_USER" || return 1
  _cred_ok "AMP password" "$AMP_PASS" || return 1
  sed -i '/^AMP_USER=/d;/^AMP_PASS=/d' "$ENV_FILE" 2>/dev/null || true
  # Single-quote values to protect special characters on bash source.
  printf "AMP_USER='%s'\nAMP_PASS='%s'\n" "$AMP_USER" "$AMP_PASS" >> "$ENV_FILE"
  success "AMP credentials saved."
}

_creds_configure_mumble() {
  [[ -f "$ENV_FILE" ]] && source "$ENV_FILE" 2>/dev/null || true
  echo ""
  echo -e "${BOLD}Mumble Superuser Password${RESET}"
  echo -e "${DIM}  Press Enter to keep the value shown in [brackets].${RESET}"
  echo ""
  read -srp "Mumble superuser password [${MUMBLE_SUPERUSER_PASSWORD:-changeme}]: " input
  MUMBLE_SUPERUSER_PASSWORD="${input:-${MUMBLE_SUPERUSER_PASSWORD:-changeme}}"
  echo ""
  if [[ "$MUMBLE_SUPERUSER_PASSWORD" == "changeme" ]]; then
    warn "Password is still set to 'changeme' — change this before exposing Mumble to the internet."
  fi
  _cred_ok "Mumble password" "$MUMBLE_SUPERUSER_PASSWORD" || return 1
  sed -i '/^MUMBLE_SUPERUSER_PASSWORD=/d' "$ENV_FILE" 2>/dev/null || true
  # Single-quote value to protect special characters on bash source.
  printf "MUMBLE_SUPERUSER_PASSWORD='%s'\n" "$MUMBLE_SUPERUSER_PASSWORD" >> "$ENV_FILE"
  success "Mumble password saved."
}

_creds_configure_doplarr() {
  [[ -f "$ENV_FILE" ]] && source "$ENV_FILE" 2>/dev/null || true
  echo ""
  echo -e "${BOLD}Doplarr — Discord Bot Credentials${RESET}"
  echo -e "${DIM}Doplarr connects Discord to Seerr, Radarr, and Sonarr for media requests.${RESET}"
  echo -e "${DIM}  Discord token  : discord.com/developers → Your App → Bot → Token${RESET}"
  echo -e "${DIM}  Seerr API      : Seerr web UI → Settings → General → API Key${RESET}"
  echo -e "${DIM}  Radarr API     : Radarr web UI → Settings → General → API Key${RESET}"
  echo -e "${DIM}  Sonarr API     : Sonarr web UI → Settings → General → API Key${RESET}"
  echo -e "${DIM}  Press Enter to keep the value shown in [brackets].${RESET}"
  echo ""

  read -srp "Discord bot token (press Enter to keep existing): " input; echo ""
  if [[ -n "$input" ]]; then
    DOPLARR_DISCORD_TOKEN="$input"
  elif [[ -z "${DOPLARR_DISCORD_TOKEN:-}" || "${DOPLARR_DISCORD_TOKEN:-}" == "changeme" ]]; then
    warn "Discord token is required — Doplarr will not start without it."
    return 1
  else
    info "Discord token unchanged."
  fi

  read -srp "Seerr API key (press Enter to keep existing): " input; echo ""
  if [[ -n "$input" ]]; then
    DOPLARR_OVERSEERR_API="$input"
  elif [[ -z "${DOPLARR_OVERSEERR_API:-}" || "${DOPLARR_OVERSEERR_API:-}" == "changeme" ]]; then
    warn "Seerr API key is required."
    return 1
  else
    info "Seerr API key unchanged."
  fi

  echo -e "  ${DIM}Radarr and Sonarr API keys are optional — leave blank to skip.${RESET}"
  echo ""
  read -srp "Radarr API key (press Enter to keep existing / skip): " input; echo ""
  if [[ -n "$input" ]]; then
    DOPLARR_RADARR_API="$input"
  else
    DOPLARR_RADARR_API="${DOPLARR_RADARR_API:-}"
    info "Radarr API key unchanged."
  fi

  read -srp "Sonarr API key (press Enter to keep existing / skip): " input; echo ""
  if [[ -n "$input" ]]; then
    DOPLARR_SONARR_API="$input"
  else
    DOPLARR_SONARR_API="${DOPLARR_SONARR_API:-}"
    info "Sonarr API key unchanged."
  fi

  _cred_ok "Discord token"   "$DOPLARR_DISCORD_TOKEN"  || return 1
  _cred_ok "Seerr API key"   "$DOPLARR_OVERSEERR_API"  || return 1
  _cred_ok "Radarr API key"  "$DOPLARR_RADARR_API"     || return 1
  _cred_ok "Sonarr API key"  "$DOPLARR_SONARR_API"     || return 1
  sed -i '/^DOPLARR_DISCORD_TOKEN=/d;/^DOPLARR_OVERSEERR_API=/d' "$ENV_FILE" 2>/dev/null || true
  sed -i '/^DOPLARR_RADARR_API=/d;/^DOPLARR_SONARR_API=/d'       "$ENV_FILE" 2>/dev/null || true
  # Single-quote values to protect special characters on bash source.
  printf "DOPLARR_DISCORD_TOKEN='%s'\nDOPLARR_OVERSEERR_API='%s'\n" \
    "$DOPLARR_DISCORD_TOKEN" "$DOPLARR_OVERSEERR_API" >> "$ENV_FILE"
  printf "DOPLARR_RADARR_API='%s'\nDOPLARR_SONARR_API='%s'\n" \
    "$DOPLARR_RADARR_API" "$DOPLARR_SONARR_API" >> "$ENV_FILE"
  success "Doplarr credentials saved."
  info "Redeploy Doplarr (option 12) to apply changes."
}

_creds_configure_wgeasy() {
  [[ -f "$ENV_FILE" ]] && source "$ENV_FILE" 2>/dev/null || true
  echo ""
  echo -e "${BOLD}WireGuard Easy — First-Start Configuration${RESET}"
  echo -e "${DIM}WireGuard Easy v15 is configured through its web UI after first deploy.${RESET}"
  echo -e "${DIM}Optionally enable unattended setup to pre-configure it without visiting${RESET}"
  echo -e "${DIM}the setup wizard. These values are only used on the very first container${RESET}"
  echo -e "${DIM}start — after that they are ignored and settings live in the container DB.${RESET}"
  echo ""
  echo -e "${DIM}Leave unattended init disabled to run the setup wizard manually at:${RESET}"
  echo -e "${DIM}  https://wg.${DOMAIN:-yourdomain.com}  (or  http://IP:51821  if no Traefik)${RESET}"
  echo ""

  local _enable_init
  read -rp "Enable unattended first-start init? [y/N]: " _enable_init
  if [[ ! "${_enable_init}" =~ ^[Yy]$ ]]; then
    # Ensure INIT_ENABLED is false so the setup wizard runs on first visit
    sed -i '/^WGEASY_INIT_ENABLED=/d;/^WGEASY_INIT_USERNAME=/d' "$ENV_FILE" 2>/dev/null || true
    sed -i '/^WGEASY_INIT_PASSWORD=/d;/^WGEASY_INIT_HOST=/d;/^WGEASY_INIT_PORT=/d' "$ENV_FILE" 2>/dev/null || true
    printf "WGEASY_INIT_ENABLED='false'\n" >> "$ENV_FILE"
    info "Unattended init disabled — setup wizard will run on first visit to the web UI."
    info "Redeploy WireGuard Easy (option 12) to apply."
    return 0
  fi

  echo ""
  echo -e "${DIM}  Press Enter to keep the value shown in [brackets].${RESET}"
  echo ""

  read -rp "Admin username [${WGEASY_INIT_USERNAME:-admin}]: " input
  local wg_user="${input:-${WGEASY_INIT_USERNAME:-admin}}"

  local wg_pass
  read -srp "Admin password (press Enter to keep existing): " wg_pass; echo ""
  if [[ -z "$wg_pass" ]]; then
    if [[ -n "${WGEASY_INIT_PASSWORD:-}" ]]; then
      info "Password unchanged."
      wg_pass="${WGEASY_INIT_PASSWORD}"
    else
      warn "Password is required for unattended init."; return 1
    fi
  fi

  # INIT_HOST is the public hostname or IP that WireGuard clients connect to.
  # Defaults to DOMAIN (the root domain, not wg.DOMAIN — clients need the raw host).
  read -rp "WireGuard host for clients [${WGEASY_INIT_HOST:-${DOMAIN:-}}]: " input
  local wg_host="${input:-${WGEASY_INIT_HOST:-${DOMAIN:-}}}"
  [[ -z "$wg_host" ]] && { warn "Host is required (e.g. vpn.example.com or your public IP)."; return 1; }

  read -rp "WireGuard listen port [${WGEASY_INIT_PORT:-51820}]: " input
  local wg_port="${input:-${WGEASY_INIT_PORT:-51820}}"

  _cred_ok "WireGuard username" "$wg_user" || return 1
  _cred_ok "WireGuard password" "$wg_pass" || return 1
  _cred_ok "WireGuard host"     "$wg_host" || return 1
  _cred_ok "WireGuard port"     "$wg_port" || return 1
  sed -i '/^WGEASY_INIT_ENABLED=/d;/^WGEASY_INIT_USERNAME=/d' "$ENV_FILE" 2>/dev/null || true
  sed -i '/^WGEASY_INIT_PASSWORD=/d;/^WGEASY_INIT_HOST=/d;/^WGEASY_INIT_PORT=/d' "$ENV_FILE" 2>/dev/null || true
  printf "WGEASY_INIT_ENABLED='true'\n" >> "$ENV_FILE"
  printf "WGEASY_INIT_USERNAME='%s'\n" "$wg_user" >> "$ENV_FILE"
  # Single-quote to protect special characters on bash source
  printf "WGEASY_INIT_PASSWORD='%s'\n" "$wg_pass" >> "$ENV_FILE"
  printf "WGEASY_INIT_HOST='%s'\n"     "$wg_host" >> "$ENV_FILE"
  printf "WGEASY_INIT_PORT='%s'\n"     "$wg_port" >> "$ENV_FILE"

  success "WireGuard Easy unattended init configured."
  warn "INIT_PASSWORD is stored in plaintext in .env and should be removed once"
  warn "WireGuard Easy has completed its first-start setup (i.e. the web UI loads"
  warn "and you can log in). To remove it: run option 5 → WireGuard Easy → disable"
  warn "unattended init. This clears all INIT_* vars from .env."
  info "Redeploy WireGuard Easy (option 12) to apply the initial configuration."
}

# NOTE: the heredoc below is the copy that actually gets INSTALLED (and regenerated on
# every update). Keep it byte-identical to redeploy.sh in the repo — edits made only to
# the standalone file never reach users. Verify with:
#   awk '/<<.REDEPLOY.$/{f=1;next} /^REDEPLOY$/{f=0} f' setup.sh | cmp - redeploy.sh
generate_redeploy_sh() {
  local dest="${INSTALL_DIR}/scripts/redeploy.sh"
  _ensure_install_dir

  cat > "$dest" <<'REDEPLOY'
#!/usr/bin/env bash
# =============================================================================
#  redeploy.sh — Standalone container redeploy helper
#  sudo /opt/friendbox/scripts/redeploy.sh [service|--restart|--health]
# =============================================================================

set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; RESET='\033[0m'

INSTALL_DIR="/opt/friendbox"
COMPOSE_FILE="${INSTALL_DIR}/docker-compose.yml"
OVERRIDE_FILE="${INSTALL_DIR}/docker-compose.override.yml"   # optional, never touched by updates
ENV_FILE="${INSTALL_DIR}/.env"
SELECTED_FILE="${INSTALL_DIR}/.selected_containers"

info()    { echo -e "${CYAN}[INFO]${RESET}  $*"; }
success() { echo -e "${GREEN}[OK]${RESET}    $*"; }
warn()    { echo -e "${YELLOW}[WARN]${RESET}  $*"; }
error()   { echo -e "${RED}[ERROR]${RESET} $*" >&2; }

[[ -f "$COMPOSE_FILE" ]] || { error "Compose file not found. Run sudo friendbox first."; exit 1; }
[[ -f "$ENV_FILE" ]]     || { error ".env not found. Run sudo friendbox first."; exit 1; }
[[ $EUID -ne 0 ]]        && { error "Run as root: sudo $0 $*"; exit 1; }

get_profile_args() {
  local args=()
  if [[ -f "$SELECTED_FILE" ]]; then
    while IFS= read -r line; do
      [[ -n "$line" ]] && args+=(--profile "$line")
    done < "$SELECTED_FILE"
  fi
  printf '%s\n' "${args[@]}"
}

compose() {
  local profile_args=()
  while IFS= read -r line; do
    [[ -n "$line" ]] && profile_args+=("$line")
  done < <(get_profile_args)
  local files=(-f "$COMPOSE_FILE")
  [[ -f "$OVERRIDE_FILE" ]] && files+=(-f "$OVERRIDE_FILE")
  docker compose "${files[@]}" --env-file "$ENV_FILE" "${profile_args[@]}" "$@"
}

# Kernel-level resource report (cgroup v2 + PSI — Ubuntu 26.04 is cgroup v2 only).
#  • PSI: how long tasks stalled waiting for CPU / memory / IO over the last 10s.
#    Sustained memory or IO pressure is the early warning before streams buffer.
#  • OOM kills: per-container count from the container's own cgroup, so a download
#    client being killed for memory is visible even though it auto-restarts.
CGROUP_ROOT="${CGROUP_ROOT:-/sys/fs/cgroup}"
PSI_ROOT="${PSI_ROOT:-/proc/pressure}"

resource_report() {
  local r line avg col shown=false
  if [[ -r "${PSI_ROOT}/memory" ]]; then
    echo ""
    echo -e "${BOLD}Host pressure (PSI, 10s avg — % of time tasks were stalled)${RESET}"
    for r in cpu memory io; do
      [[ -r "${PSI_ROOT}/${r}" ]] || continue
      line=$(grep '^some' "${PSI_ROOT}/${r}")
      avg=${line#*avg10=}; avg=${avg%% *}
      col="${GREEN}"
      # whole-number compare: >=10% memory/io stall or >=50% cpu stall is notable
      case "$r" in
        cpu) (( ${avg%.*} >= 50 )) && col="${YELLOW}" ;;
        *)   (( ${avg%.*} >= 10 )) && col="${YELLOW}" ;;
      esac
      printf "  ${col}%-8s %s%%${RESET}\\n" "$r" "$avg"
    done
  fi

  [[ $# -gt 0 && -d "${CGROUP_ROOT}/system.slice" ]] || return 0
  # Arguments are "name|containerId" pairs taken from health_check's single
  # `docker inspect` call — no extra docker invocations here.
  local pair name id ev kills
  for pair in "$@"; do
    name="${pair%%|*}"; id="${pair#*|}"
    ev="${CGROUP_ROOT}/system.slice/docker-${id}.scope/memory.events"
    [[ -r "$ev" ]] || continue
    kills=$(awk '$1=="oom_kill"{print $2}' "$ev")
    if [[ "${kills:-0}" -gt 0 ]]; then
      if [[ "$shown" == "false" ]]; then
        echo ""; warn "Containers killed by the kernel for running out of memory:"; shown=true
      fi
      echo "  • ${name}: ${kills} OOM kill(s) since it last started"
    fi
  done
  [[ "$shown" == "true" ]] && echo -e "  ${DIM:-}Consider raising memory, adding swap, or lowering concurrent downloads.${RESET}"
  return 0
}

# MEDIA_ROOT under /mnt or /media that is only a folder on the OS disk usually means the drive
# it should live on is not mounted (containers would then write to the OS disk). Silenced
# once Full Install recorded that this is intended (.media_on_os_disk_ok).
media_root_check() {
  local m p
  m=$(grep -m1 '^MEDIA_ROOT=' "$ENV_FILE" 2>/dev/null | cut -d= -f2-)
  m="${m//\'/}"
  [[ -n "$m" && ! -f "${INSTALL_DIR}/.media_on_os_disk_ok" ]] || return 0
  case "$m" in /mnt|/mnt/*|/media|/media/*) ;; *) return 0 ;; esac
  mountpoint -q "$m" 2>/dev/null && return 0
  p="$m"; while [[ ! -e "$p" && "$p" != "/" ]]; do p=$(dirname "$p"); done
  [[ "$(stat -c %d / 2>/dev/null)" == "$(stat -c %d "$p" 2>/dev/null)" ]] || return 0
  echo ""
  warn "MEDIA_ROOT (${m}) is a plain folder on the OS disk, not a mounted drive or pool."
  echo -e "  ${DIM:-}If it should be a separate drive, it is not mounted: containers are writing to the OS disk.${RESET}"
  echo -e "  ${DIM:-}If this is intended, run: sudo touch ${INSTALL_DIR}/.media_on_os_disk_ok${RESET}"
}

health_check() {
  echo ""
  echo -e "${BOLD}Container Health Report${RESET}"
  echo "─────────────────────────────────────────────────────"
  printf "%-24s %-15s %-20s\n" "NAME" "STATUS" "HEALTH"
  echo "─────────────────────────────────────────────────────"

  # Collect container names first
  local names=()
  while IFS= read -r name; do
    [[ -n "$name" ]] && names+=("$name")
  done < <(compose ps --format '{{.Name}}' 2>/dev/null)

  local pairs=()
  if [[ ${#names[@]} -gt 0 ]]; then
    # ONE docker inspect call for every container, formatted with a Go template
    # (no python, no per-container subprocesses): name|status|health|id
    local name status health id col
    while IFS='|' read -r name status health id; do
      name="${name#/}"
      case "$status" in
        running)  col="${GREEN}" ;;
        exited)   col="${RED}"   ;;
        *)        col="${YELLOW}" ;;
      esac
      printf "${col}%-24s %-15s %-20s${RESET}\n" "$name" "$status" "$health"
      pairs+=("${name}|${id}")
    done < <(docker inspect --format '{{.Name}}|{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{else}}n/a{{end}}|{{.Id}}' "${names[@]}" 2>/dev/null || true)
  fi

  echo "─────────────────────────────────────────────────────"

  resource_report "${pairs[@]}"
  media_root_check

  local bad
  bad=$(docker ps --filter "network=medianet" --filter "status=exited" --format "{{.Names}}" 2>/dev/null || true)
  if [[ -n "$bad" ]]; then
    echo ""
    warn "The following containers are not running:"
    echo "$bad" | while read -r c; do echo "  • $c"; done
    echo ""
    read -rp "Attempt to restart them? [y/N] " yn || true
    if [[ "$yn" =~ ^[Yy]$ ]]; then
      echo "$bad" | while read -r c; do
        info "Restarting ${c}..."
        docker start "$c" && success "${c} started." || warn "Could not start ${c}."
      done
    fi
  else
    success "All active containers are running."
  fi
}

case "${1:-all}" in
  --health|-h)
    health_check ;;
  --restart|-r)
    info "Restarting all active containers..."
    compose restart
    success "Done." ;;
  all)
    info "Pulling latest images..."
    compose pull
    # Plain 'up -d' recreates only containers whose image or configuration changed, so
    # unchanged containers (and their streams / VPN tunnels) keep running.
    info "Recreating containers with a new image or changed configuration..."
    compose up -d
    success "Redeploy complete. (Force a full recreate with: docker compose up -d --force-recreate)" ;;
  *)
    svc="$1"
    info "Pulling image for ${svc}..."
    compose pull "$svc"
    info "Recreating ${svc}..."
    compose up -d --force-recreate "$svc"
    success "${svc} redeployed." ;;
esac
REDEPLOY

  chmod +x "$dest"
  _own "$dest"
}

# =============================================================================
#  Backup & Restore
# =============================================================================

BACKUP_DIR="${INSTALL_DIR}/backups"

# Regenerable data left out of backups (paths are relative to CONFIG_ROOT). Plex/Jellyfin
# rebuild these on demand; leaving them out shortens the window the stack is stopped and
# shrinks the archive. Plex Metadata/Media (posters, preview thumbnails) are NOT excluded —
# they take days to rebuild.
_BACKUP_EXCLUDES=(
  "plex/Library/Application Support/Plex Media Server/Cache"
  "plex/Library/Application Support/Plex Media Server/Logs"
  "plex/Library/Application Support/Plex Media Server/Crash Reports"
  "plex/Library/Application Support/Plex Media Server/Codecs"
  "jellyfin-cache"
  "jellyfin/log"
  "jellyfin/data/transcodes"
)

# Archive extension: zstd when available (measured ~7x faster than gzip -6 on a mixed
# config tree, at equal or smaller size), gzip as a fallback. Restore reads both.
_backup_ext() {
  if command -v zstd &>/dev/null || apt-get install -y zstd >/dev/null 2>&1; then
    echo "tar.zst"
  else
    echo "tar.gz"
  fi
}

# _backup_make_archive ARCHIVE CFG [STATE_FILE_REL...] — tar + compress the config tree
# (stored relative to /). Compression is chosen from ARCHIVE's extension.
# Fills _BSF with the state files (paths relative to /) stored alongside the config in every
# backup, including the pre-restore safety copy.
_backup_collect_state() {
  _BSF=()
  local sf
  for sf in "$ENV_FILE" "$SELECTED_FILE" "$DNS_STATE_FILE" \
            "$MERGERFS_MODES_FILE" "$MERGERFS_POOL_FILE" \
            "$INSTALL_FLAG" "$STATE_FILE" "$COMPOSE_OVERRIDE"; do
    [[ -f "$sf" ]] && _BSF+=("${sf#/}")
  done
  return 0
}

# _backup_verify ARCHIVE — read the whole archive back (decompress + list); catches a truncated
# or corrupt file that tar reported success for (full disk, I/O error).
_backup_verify() {
  tar -tf "$1" >/dev/null 2>&1
}

# _backup_copy_offsite ARCHIVE — optional second copy to BACKUP_COPY_DIR (.env). The folder must
# already exist (never created, so an unmounted NFS/USB path cannot silently fill the OS disk).
# Never fails the backup: a problem is a warning.
_backup_copy_offsite() {
  local archive="$1" dest="${BACKUP_COPY_DIR:-}" name
  [[ -z "$dest" ]] && return 0
  name=$(basename "$archive")
  if [[ ! -d "$dest" ]]; then
    warn "Second backup copy skipped: ${dest} does not exist (is the drive/share mounted?)."
    return 0
  fi
  if [[ "$(realpath "$dest" 2>/dev/null)" == "$(realpath "$BACKUP_DIR" 2>/dev/null)" ]]; then
    warn "BACKUP_COPY_DIR is the same folder as the backups — no second copy made."
    return 0
  fi
  if [[ "$(stat -c %d "$dest" 2>/dev/null)" == "$(stat -c %d "$BACKUP_DIR" 2>/dev/null)" ]]; then
    warn "${dest} is on the same disk as ${BACKUP_DIR}: a disk failure would lose both copies."
  fi
  if cp -p "$archive" "${dest}/${name}.part" 2>/dev/null \
     && cmp -s "$archive" "${dest}/${name}.part" \
     && mv -f "${dest}/${name}.part" "${dest}/${name}"; then
    success "Second copy stored: ${dest}/${name}"
    local old o
    old=$(ls -1t "${dest}"/friendbox_backup_*.tar.* 2>/dev/null | tail -n +11)
    if [[ -n "$old" ]]; then
      while IFS= read -r o; do rm -f "$o"; done <<< "$old"
    fi
  else
    rm -f "${dest}/${name}.part" 2>/dev/null
    warn "Could not copy the backup to ${dest} (full, read-only or unwritable). The local backup is fine."
  fi
}

# Menu: backup → 4. Stores BACKUP_COPY_DIR in .env, or clears it on empty input.
_backup_set_copy_dir() {
  local cur d
  cur=$(grep -m1 '^BACKUP_COPY_DIR=' "$ENV_FILE" 2>/dev/null | cut -d= -f2- | tr -d '"'"'"' \r')
  echo ""
  echo -e "${BOLD}Second backup destination${RESET}"
  echo "  Every backup is also copied here (checked byte-for-byte, newest 10 kept)."
  echo "  Use a different disk or a mounted network share; the folder must already exist."
  echo -e "  ${DIM}Current: ${cur:-not set}${RESET}"
  echo ""
  read -rp "  Folder path (Enter with a current value = clear it): " d
  if [[ -z "$d" ]]; then
    if [[ -n "$cur" ]]; then
      sed -i '/^BACKUP_COPY_DIR=/d' "$ENV_FILE"; success "Second backup destination cleared."
    else
      info "Nothing changed."
    fi
    return 0
  fi
  [[ "$d" == /* ]] || { error "Use an absolute path (starting with /)."; return 1; }
  _env_plain_ok "Backup folder" "$d" || return 1
  [[ -d "$d" ]] || { error "${d} does not exist. Mount the drive/share first."; return 1; }
  if ! touch "${d}/.friendbox_write_test" 2>/dev/null; then
    error "${d} is not writable by root."; return 1
  fi
  rm -f "${d}/.friendbox_write_test"
  if [[ "$(stat -c %d "$d" 2>/dev/null)" == "$(stat -c %d "$BACKUP_DIR" 2>/dev/null)" ]]; then
    warn "${d} is on the same disk as ${BACKUP_DIR}. That protects against deleted files, not a disk failure."
  fi
  _env_put BACKUP_COPY_DIR "$d"
  success "Backups will also be copied to ${d}."
}

_backup_make_archive() {
  local archive="$1" cfg="$2"; shift 2
  local base="${cfg#/}" excl=() p
  excl+=(--exclude="${base}/traefik/acme.json")      # env-specific; regenerated on restore
  for p in "${_BACKUP_EXCLUDES[@]}"; do excl+=(--exclude="${base}/${p}"); done
  local comp=(-z)
  [[ "$archive" == *.zst ]] && comp=(--use-compress-program="zstd -T0 -3 -q")
  tar -c "${comp[@]}" -f "$archive" "${excl[@]}" -C / "$base" "$@" 2>/dev/null
}

backup_config() {
  require_root || return 1
  [[ -f "$ENV_FILE" ]] && source "$ENV_FILE" 2>/dev/null || true

  local cfg="${CONFIG_ROOT:-/opt/friendbox/config}"
  if [[ ! -d "$cfg" ]]; then
    warn "Config directory not found: ${cfg}"
    warn "Run option 8 (Provision / fix directory ownership) first."
    return 1
  fi

  mkdir -p "$BACKUP_DIR"
  _own "$BACKUP_DIR"

  local timestamp archive_name archive_path
  timestamp=$(date '+%Y%m%d_%H%M%S')
  archive_name="friendbox_backup_${timestamp}.$(_backup_ext)"
  archive_path="${BACKUP_DIR}/${archive_name}"

  echo ""
  echo -e "${BOLD}Creating backup...${RESET}"
  echo -e "  ${DIM}Config : ${cfg}${RESET}"
  echo -e "  ${DIM}Archive: ${archive_path}${RESET}"
  echo ""

  # Check disk space BEFORE stopping anything, so a full disk costs no downtime.
  local cfg_kb free_kb
  cfg_kb=$(du -sk "$cfg" 2>/dev/null | awk '{print $1}') || cfg_kb=0
  free_kb=$(df -k "$BACKUP_DIR" 2>/dev/null | awk 'NR==2{print $4}') || free_kb=0
  if [[ "$cfg_kb" -gt 0 && "$free_kb" -gt 0 && "$cfg_kb" -gt "$free_kb" ]]; then
    warn "Not enough disk space — config is ~${cfg_kb}KB, free is ${free_kb}KB."
    return 1
  fi

  # Stop containers before backing up so database files are in a consistent state.
  # SQLite databases (Sonarr, Radarr, Prowlarr, etc.) can be mid-write while running,
  # producing a corrupt or inconsistent backup if snapshotted live.
  local _was_running=false
  if is_running 2>/dev/null; then
    _was_running=true
    info "Stopping containers for a consistent backup..."
    compose_selected stop 2>/dev/null || true
    success "Containers stopped."
    echo ""
  fi

  # Collect state files alongside the config dir
  _backup_collect_state
  local state_files=("${_BSF[@]}")

  info "Excluding regenerable caches (Plex Cache/Logs/Codecs, Jellyfin cache) — see _BACKUP_EXCLUDES."
  if _backup_make_archive "$archive_path" "$cfg" "${state_files[@]}" \
     && { info "Verifying the archive..."; _backup_verify "$archive_path"; }; then
    local size
    size=$(du -sh "$archive_path" 2>/dev/null | awk '{print $1}')
    chown root:root "$archive_path"
    chmod 600 "$archive_path"
    success "Backup created: ${archive_name} (${size:-?})"
    success "Archive verified (reads back cleanly)."
    info "Location: ${archive_path}"
    _backup_copy_offsite "$archive_path"
    # Keep only the 10 most recent
    local old
    old=$(ls -1t "${BACKUP_DIR}"/friendbox_backup_*.tar.* 2>/dev/null | tail -n +11)
    if [[ -n "$old" ]]; then
      local pruned=0
      while IFS= read -r o; do rm -f "$o"; pruned=$((pruned+1)); done <<< "$old"
      info "Pruned ${pruned} old backup(s) — keeping 10 most recent."
    fi
  else
    rm -f "$archive_path"
    error "Backup failed or the archive could not be read back — check disk space and permissions."
    # Restart containers even on failure so we don't leave them stopped
    if [[ "$_was_running" == "true" ]]; then
      info "Restarting containers..."
      compose_selected up -d 2>/dev/null || true
    fi
    return 1
  fi

  # Restart containers that were stopped for the backup.
  # Use up -d rather than start — start silently skips containers that were
  # in an error or restart-loop state before the backup, leaving them stopped.
  if [[ "$_was_running" == "true" ]]; then
    echo ""
    info "Restarting containers..."
    compose_selected up -d 2>/dev/null || true
    success "Containers restarted."
  fi
}

restore_config() {
  require_root || return 1
  [[ -f "$ENV_FILE" ]] && source "$ENV_FILE" 2>/dev/null || true

  echo ""
  echo -e "${BOLD}Restore — Config Snapshot${RESET}"
  echo ""

  local backups=() f
  while IFS= read -r f; do backups+=("$f"); done \
    < <(ls -1t "${BACKUP_DIR}"/friendbox_backup_*.tar.* 2>/dev/null)

  if [[ ${#backups[@]} -eq 0 ]]; then
    warn "No backups found in ${BACKUP_DIR}."
    info "Create one first with option 1."
    return 1
  fi

  echo "  Available backups (newest first):"
  echo ""
  local i=1
  for f in "${backups[@]}"; do
    local size ts
    size=$(du -sh "$f" 2>/dev/null | awk '{print $1}')
    ts=$(basename "$f" | sed 's/friendbox_backup_//;s/\.tar\.[a-z0-9]*//' | sed 's/_/ /')
    printf "  %2d) %s  ${DIM}(%s)${RESET}\n" "$i" "$ts" "${size:-?}"
    i=$((i+1))
  done
  echo ""
  read -rp "  Select backup to restore [1]: " sel
  sel="${sel:-1}"
  if ! [[ "$sel" =~ ^[0-9]+$ ]] || [[ "$sel" -lt 1 || "$sel" -gt "${#backups[@]}" ]]; then
    warn "Invalid selection."; return 1
  fi

  local chosen="${backups[$((sel-1))]}"
  echo ""
  echo -e "  Restoring: ${CYAN}$(basename "$chosen")${RESET}"
  echo ""
  # GNU tar auto-detects gzip and zstd; zstd must be present to read .tar.zst archives.
  if [[ "$chosen" == *.zst ]] && ! command -v zstd &>/dev/null; then
    apt-get install -y zstd >/dev/null 2>&1 || warn "Could not install zstd — cannot read ${chosen##*/}."
  fi
  # Read the whole archive first: a damaged file must be refused BEFORE anything is overwritten.
  info "Checking the archive..."
  if ! _backup_verify "$chosen"; then
    error "${chosen##*/} is damaged or unreadable — nothing was changed. Pick another backup."
    return 1
  fi
  success "Archive reads back cleanly."
  echo ""
  warn "This will OVERWRITE current config files with the selected backup."
  info "Running containers are stopped first (so their databases are not written to mid-restore),"
  info "your current config is saved as a safety backup, and containers are restarted afterwards."
  echo ""
  read -rp "  Proceed? [y/N] " yn
  [[ "$yn" =~ ^[Yy]$ ]] || { info "Aborted."; return 0; }

  local cfg_now="${CONFIG_ROOT:-/opt/friendbox/config}" _was_running=false
  # Room for the safety backup, checked before anything is stopped.
  if [[ -d "$cfg_now" ]]; then
    local _ckb _fkb
    _ckb=$(du -sk "$cfg_now" 2>/dev/null | awk '{print $1}') || _ckb=0
    _fkb=$(df -k "$BACKUP_DIR" 2>/dev/null | awk 'NR==2{print $4}') || _fkb=0
    if [[ "$_ckb" -gt 0 && "$_fkb" -gt 0 && "$_ckb" -gt "$_fkb" ]]; then
      warn "Not enough disk space for the safety backup — config is ~${_ckb}KB, free is ${_fkb}KB. Nothing was changed."
      return 1
    fi
  fi
  if is_running 2>/dev/null; then
    _was_running=true
    info "Stopping containers..."
    compose_selected stop 2>/dev/null || true
  fi

  # Safety backup of what is there now. Named like a normal backup so it appears in the list and
  # can itself be restored to undo this restore.
  local safety=""
  if [[ -d "$cfg_now" ]]; then
    safety="${BACKUP_DIR}/friendbox_backup_$(date '+%Y%m%d_%H%M%S')_prerestore.$(_backup_ext)"
    _backup_collect_state
    info "Saving the current config first..."
    if _backup_make_archive "$safety" "$cfg_now" "${_BSF[@]}" && _backup_verify "$safety"; then
      chown root:root "$safety"; chmod 600 "$safety"
      success "Safety backup: ${safety##*/}  (restore it from this menu to undo)"
    else
      rm -f "$safety"
      error "Could not make the safety backup — nothing was changed."
      [[ "$_was_running" == "true" ]] && { info "Restarting containers..."; compose_selected up -d 2>/dev/null || true; }
      return 1
    fi
  fi

  echo ""
  info "Extracting archive..."
  if tar -xf "$chosen" -C / 2>/dev/null; then
    # Re-source .env so restored values are active for the steps below
    [[ -f "$ENV_FILE" ]] && source "$ENV_FILE" 2>/dev/null || true
    # acme.json must always be root:root 600 — recreate it fresh if absent
    local acme="${CONFIG_ROOT:-/opt/friendbox/config}/traefik/acme.json"
    mkdir -p "$(dirname "$acme")"
    [[ ! -f "$acme" ]] && touch "$acme"
    chown root:root "$acme"; chmod 600 "$acme"
    # Fix ownership of all restored files
    _fix_install_dir_ownership --deep
    # Regenerate traefik.yml from restored .env so it matches current provider settings
    if [[ -n "${TRAEFIK_ACME_PROVIDER:-}" ]]; then
      _traefik_write_config && info "traefik.yml regenerated from restored settings."
    fi
    # Re-apply Jellyfin HW accel patch if it was configured in the restored .env.
    # The docker-compose.yml on disk may be newer than the backup and won't have
    # the HW-ACCEL block — re-patching ensures the configured method is active.
    if [[ -n "${JELLYFIN_HW_ACCEL:-}" && "${JELLYFIN_HW_ACCEL}" != "none" ]]; then
      _jellyfin_hw_apply "${JELLYFIN_HW_ACCEL}" \
        && info "Jellyfin HW accel (${JELLYFIN_HW_ACCEL}) re-applied from restored settings."
    fi
    success "Restore complete."
    echo ""
    local _rd_yn="y"
    # Containers we stopped must come back; only ask when nothing was running before.
    [[ "$_was_running" == "true" ]] || read -rp "  Redeploy all containers now to apply restored config? [Y/n] " _rd_yn
    if [[ ! "${_rd_yn:-y}" =~ ^[Nn]$ ]]; then
      info "Redeploying containers..."
      _jellyfin_fix_markers
      # Deliberately a FULL recreate: restore replaced config files under running
      # containers, which Compose's change detection cannot see.
      compose_selected up -d --force-recreate
      success "Containers redeployed with restored config."
    else
      info "Containers were not redeployed — do it when ready: option 12"
    fi
  else
    error "Extraction failed part-way (disk full or a permissions problem)."
    if [[ -n "$safety" && -f "$safety" ]]; then
      warn "Putting your previous config back from the safety backup..."
      if tar -xf "$safety" -C / 2>/dev/null; then
        success "Previous config restored. Safety copy kept: ${safety##*/}"
      else
        error "Could not put it back automatically. Restore ${safety##*/} from this menu."
      fi
    fi
    [[ "$_was_running" == "true" ]] && { info "Restarting containers..."; compose_selected up -d 2>/dev/null || true; }
    return 1
  fi
}

_backup_list_delete() {
  echo ""
  local backups=() f
  while IFS= read -r f; do backups+=("$f"); done \
    < <(ls -1t "${BACKUP_DIR}"/friendbox_backup_*.tar.* 2>/dev/null)

  if [[ ${#backups[@]} -eq 0 ]]; then
    warn "No backups found in ${BACKUP_DIR}."; return
  fi

  echo -e "${BOLD}Stored Backups${RESET}"
  echo "──────────────────────────────────────────────────────"
  printf "  %-4s %-22s %-8s\n" "No." "Timestamp" "Size"
  echo "──────────────────────────────────────────────────────"
  local i=1
  for f in "${backups[@]}"; do
    local size ts
    size=$(du -sh "$f" 2>/dev/null | awk '{print $1}')
    ts=$(basename "$f" | sed 's/friendbox_backup_//;s/\.tar\.[a-z0-9]*//' | sed 's/_/ /')
    printf "  %-4s %-22s %-8s\n" "${i})" "$ts" "${size:-?}"
    i=$((i+1))
  done
  echo "──────────────────────────────────────────────────────"
  echo ""
  echo "  Enter a number to delete, or press Enter to go back."
  echo ""
  read -rp "  Choice: " sel
  [[ -z "$sel" ]] && return
  if ! [[ "$sel" =~ ^[0-9]+$ ]] || [[ "$sel" -lt 1 || "$sel" -gt "${#backups[@]}" ]]; then
    warn "Invalid selection."; return
  fi
  local target="${backups[$((sel-1))]}"
  read -rp "  Delete $(basename "$target")? [y/N] " yn
  [[ "$yn" =~ ^[Yy]$ ]] \
    && rm -f "$target" && success "Deleted $(basename "$target")." \
    || info "Aborted."
}

setup_backup() {
  require_root || return 1
  while true; do
    clear
    echo -e "${BOLD}${CYAN}"
    echo "╔══════════════════════════════════════════════════════════╗"
    echo "║               💾  Backup & Restore                      ║"
    echo "╚══════════════════════════════════════════════════════════╝"
    echo -e "${RESET}"
    local count newest
    count=$(ls -1 "${BACKUP_DIR}"/friendbox_backup_*.tar.* 2>/dev/null | wc -l) || count=0
    newest=$(ls -1t "${BACKUP_DIR}"/friendbox_backup_*.tar.* 2>/dev/null | head -1)
    if [[ "$count" -gt 0 && -n "$newest" ]]; then
      local newest_ts
      newest_ts=$(basename "$newest" | sed 's/friendbox_backup_//;s/\.tar\.[a-z0-9]*//' | sed 's/_/ /')
      echo -e "  ${BOLD}Backups stored :${RESET} ${count}  ${DIM}(max 10 kept)${RESET}"
      echo -e "  ${BOLD}Most recent    :${RESET} ${newest_ts}"
    else
      echo -e "  ${BOLD}Backups stored :${RESET} ${YELLOW}none${RESET}"
    fi
    echo -e "  ${BOLD}Backup location:${RESET} ${BACKUP_DIR}"
    echo ""
    local _bcd
    _bcd=$(grep -m1 '^BACKUP_COPY_DIR=' "$ENV_FILE" 2>/dev/null | cut -d= -f2- | tr -d '"'"'"' \r')
    echo -e "  ${BOLD}Second copy to :${RESET} ${_bcd:-${DIM}not set${RESET}}"
    echo ""
    echo "  1) Create backup now"
    echo "  2) Restore from backup"
    echo "  3) List / delete backups"
    echo "  4) Set / clear second backup destination (another disk or network share)"
    echo "  5) Back to main menu"
    echo ""
    read -rp "  Choice: " choice
    case "$choice" in
      1) backup_config        || true; pause ;;
      2) restore_config       || true; pause ;;
      3) _backup_list_delete  || true; pause ;;
      4) _backup_set_copy_dir || true; pause ;;
      5) return ;;
      *) warn "Invalid choice."; sleep 1 ;;
    esac
  done
}

# MongoDB 5+ (so unifi-db, mongo:7) needs the AVX instruction set. True on non-x86 hosts, where
# the flag does not exist (Friendbox targets amd64, so this is only a safe default).
# Friendbox targets Docker 29 (Ubuntu 26.04). Older versions usually work, but are untested.
_check_docker_version() {
  local v major
  v=$(docker version --format '{{.Server.Version}}' 2>/dev/null) || return 0
  major="${v%%.*}"
  [[ "$major" =~ ^[0-9]+$ ]] || return 0
  if (( major < 29 )); then
    warn "Docker ${v} is older than 29, which Friendbox targets. It will probably work but is untested."
    warn "Update with: sudo apt update && sudo apt upgrade"
  fi
  return 0
}

_unifi_cpu_ok() {
  [[ "$(uname -m)" != "x86_64" ]] && return 0
  grep -qm1 -w avx /proc/cpuinfo 2>/dev/null
}

# True when any process in an `ss -p` "users:((\"name\",pid=N,fd=M))" string belongs to Docker:
# the docker-proxy helper, or a process whose cgroup is a container scope (this also covers
# host-network containers such as Home Assistant). Judging by name was wrong: any process with
# "proxy" in its name, such as haproxy, was skipped as if it were Docker.
_PROC_ROOT="${_PROC_ROOT:-/proc}"
_ss_holder_is_docker() {
  local name pid
  while IFS=, read -r name pid; do
    [[ -n "$pid" ]] || continue
    [[ "$name" == "docker-proxy" ]] && return 0
    grep -qE 'docker-[0-9a-f]{12,}\.scope|/docker/[0-9a-f]{12,}' "${_PROC_ROOT}/${pid}/cgroup" 2>/dev/null && return 0
  done < <(printf '%s' "$1" | grep -oE '\("[^"]+",pid=[0-9]+' | sed -E 's/^\("([^"]+)",pid=([0-9]+)$/\1,\2/')
  return 1
}

# Free space where Docker stores images. A full stack pulls tens of GB, so a small disk fails
# halfway through `pull`. Returns 1 if the user chooses to stop.
_check_docker_disk() {
  local root avail_kb need_gb=20 yn
  root=$(docker info --format '{{.DockerRootDir}}' 2>/dev/null) || root=""
  [[ -n "$root" && -d "$root" ]] || root=/var/lib/docker
  [[ -d "$root" ]] || root=/var/lib
  avail_kb=$(df -Pk "$root" 2>/dev/null | awk 'NR==2{print $4}')
  [[ "$avail_kb" =~ ^[0-9]+$ ]] || return 0
  if (( avail_kb < need_gb * 1024 * 1024 )); then
    echo ""
    warn "Only $(awk -v k="$avail_kb" 'BEGIN{printf "%.1f", k/1048576}') GiB free where Docker stores images (${root}); a full stack can need ${need_gb} GiB or more."
    warn "Image pulls will fail partway if the disk fills. Free up space or move Docker's data directory first."
    read -rp "  Continue anyway? [y/N] " yn
    [[ "$yn" =~ ^[Yy]$ ]] || return 1
  fi
  return 0
}

# True when MEDIA_ROOT sits under /mnt or /media, is not itself a mount point, and lives on the
# same filesystem as / — i.e. a drive that should be mounted there probably is not.
_media_root_on_os_disk() {
  local m="${1:-}" p
  [[ -n "$m" ]] || return 1
  case "$m" in /mnt|/mnt/*|/media|/media/*) ;; *) return 1 ;; esac
  mountpoint -q "$m" 2>/dev/null && return 1
  p="$m"; while [[ ! -e "$p" && "$p" != "/" ]]; do p=$(dirname "$p"); done
  [[ -n "$(stat -c %d / 2>/dev/null)" && "$(stat -c %d / 2>/dev/null)" == "$(stat -c %d "$p" 2>/dev/null)" ]]
}

# Full Install: asked once; the answer is remembered in .media_on_os_disk_ok. Returns 1 to abort.
_check_media_root_mount() {
  local yn marker="${INSTALL_DIR}/.media_on_os_disk_ok"
  [[ -f "$marker" ]] && return 0
  _media_root_on_os_disk "${MEDIA_ROOT:-}" || return 0
  echo ""
  warn "Media root (${MEDIA_ROOT}) is a plain folder on the OS disk, not a separate drive or pool."
  warn "If your media lives on another drive or a MergerFS pool, mount it BEFORE continuing:"
  warn "otherwise containers will fill the OS disk, and if that drive is ever unmounted they will"
  warn "silently write there instead."
  read -rp "  The OS disk is where I want my media. Continue and don't ask again? [y/N] " yn
  [[ "$yn" =~ ^[Yy]$ ]] || return 1
  _ensure_install_dir
  touch "$marker" 2>/dev/null || true
  return 0
}

# Containers created by this stack whose service is no longer selected. Compose only ever sees
# the selected profiles, so such containers are invisible to redeploy/teardown/backup/health yet
# keep running and restart on reboot. Prints "container|service" lines.
_leftover_containers() {
  command -v docker &>/dev/null || return 0
  load_selected
  local name svc key
  while IFS='|' read -r name svc; do
    [[ -n "$name" ]] || continue
    key="$svc"; [[ "$svc" == "unifi-db" ]] && key="unifi"
    [[ -n "${SELECTED[$key]+_}" ]] && continue
    echo "${name}|${svc}"
  done < <(docker ps -a --filter "label=com.docker.compose.project.working_dir=${INSTALL_DIR}" \
             --format '{{.Names}}|{{index .Labels "com.docker.compose.service"}}' 2>/dev/null)
}

# Offers to remove them (their config data is kept). Pass "yes" to remove without asking.
_remove_leftover_containers() {
  local auto="${1:-}" lines=() names=() l yn
  while IFS= read -r l; do [[ -n "$l" ]] && lines+=("$l"); done < <(_leftover_containers)
  [[ ${#lines[@]} -gt 0 ]] || return 0
  for l in "${lines[@]}"; do names+=("${l%%|*}"); done
  echo ""
  warn "These containers are no longer part of your selection but still exist (and restart on reboot):"
  for l in "${lines[@]}"; do echo "    • ${l%%|*}  (service: ${l#*|})"; done
  if [[ "$auto" != "yes" ]]; then
    read -rp "  Remove them now? Their config data is kept. [y/N] " yn
    [[ "$yn" =~ ^[Yy]$ ]] || { info "Left in place. Remove later with: docker rm -f ${names[*]}"; return 0; }
  fi
  if docker rm -f "${names[@]}" >/dev/null 2>&1; then
    success "Removed: ${names[*]}"
  else
    warn "Could not remove some containers — try: docker rm -f ${names[*]}"
  fi
}

# One-line launch notice (never prompts).
_leftover_notice() {
  is_installed || return 0
  local out
  out=$(_leftover_containers | cut -d'|' -f1 | tr '\n' ' ')
  [[ -n "${out// }" ]] || return 0
  warn "Containers from an earlier selection still exist: ${out}"
  echo -e "  ${DIM}Open option 2 and press d to review and remove them.${RESET}"
}

# Launch-time version of the Full Install media-root check: after a reboot with the drive or pool
# unmounted, ensure_media_root has just created an empty MEDIA_ROOT on the OS disk, which is
# exactly where containers would then write. Silenced by .media_on_os_disk_ok.
_launch_media_warning() {
  is_installed || return 0
  [[ -f "${INSTALL_DIR}/.media_on_os_disk_ok" ]] && return 0
  [[ -f "$ENV_FILE" ]] && source "$ENV_FILE" 2>/dev/null || true
  _media_root_on_os_disk "${MEDIA_ROOT:-}" || return 0
  warn "Media root (${MEDIA_ROOT}) is a plain folder on the OS disk, not a mounted drive or pool."
  echo -e "  ${DIM}If it should be a separate drive, mount it before starting containers. If this is intended: sudo touch ${INSTALL_DIR}/.media_on_os_disk_ok${RESET}"
}

check_port_conflicts() {
  # Warn if ports needed by selected containers are already bound by a non-Docker process.
  # Pass --interactive to prompt the user whether to continue after showing conflicts.
  # Without the flag, just report and return 0 (informational mode for menu option 15).
  local _interactive=false
  [[ "${1:-}" == "--interactive" ]] && _interactive=true
  load_selected
  [[ -f "$ENV_FILE" ]] && source "$ENV_FILE" 2>/dev/null || true

  declare -A _PM=(
    [traefik]="80/tcp:HTTP 443/tcp:HTTPS 443/udp:HTTP3-QUIC 8080/tcp:Traefik-dashboard"
    [portainer]="9000/tcp:Portainer"
    [plex]="32400/tcp:Plex 32410/udp:Plex-GDM1 32412/udp:Plex-GDM2 32413/udp:Plex-GDM3 32414/udp:Plex-GDM4"
    [jellyfin]="8096/tcp:Jellyfin"
    [sonarr]="8989/tcp:Sonarr"
    [radarr]="7878/tcp:Radarr"
    [prowlarr]="9696/tcp:Prowlarr"
    [bazarr]="6767/tcp:Bazarr"
    [lidarr]="8686/tcp:Lidarr"
    [qbittorrent]="8082/tcp:qBittorrent 6881/tcp:qBT-peer 6881/udp:qBT-peer-UDP"
    [qbittorrentvpn]="8181/tcp:qBittorrentVPN"
    [delugevpn]="8112/tcp:DelugeVPN 58846/tcp:Deluge-daemon"
    [nzbget]="6789/tcp:NZBGet"
    [seerr]="5055/tcp:Seerr"
    [ombi]="3579/tcp:Ombi"

    [ampmc]="8085/tcp:AMP 25565/tcp:Minecraft"
    [netbootxyz]="69/udp:TFTP 3000/tcp:NetbootXYZ 8083/tcp:NetbootXYZ-assets"
    [mumble]="64738/tcp:Mumble-TCP 64738/udp:Mumble-UDP"
    [teamspeak6]="9987/udp:TS6-voice 10011/tcp:TS6-query 30033/tcp:TS6-filetransfer"
    [homeassistant]="8123/tcp:HomeAssistant"
    [filezilla]="3300/tcp:FileZilla-web 3301/tcp:FileZilla-web-HTTPS"
    [heimdall]="8091/tcp:Heimdall 8092/tcp:Heimdall-HTTPS"
    [fail2ban]=""
    [doplarr]="8787/tcp:Doplarr"
    [unifi]="8443/tcp:UniFi-UI 8880/tcp:UniFi-inform 6790/tcp:UniFi-speedtest 3478/udp:UniFi-STUN 10001/udp:UniFi-discovery"
    [actual]="5006/tcp:ActualBudget"
    [wgeasy]="51820/udp:WireGuard 51821/tcp:WG-Easy-UI"
  )

  local conflicts=0 key entry port proto label
  # Snapshot ss output once per protocol — avoids 2 ss forks per port entry
  local _ss_tcp _ss_udp
  _ss_tcp=$(ss -tlnp 2>/dev/null)
  _ss_udp=$(ss -ulnp 2>/dev/null)
  for key in "${CONTAINER_ORDER[@]}"; do
    [[ -z "${SELECTED[$key]+_}" ]] && continue
    [[ -z "${_PM[$key]+_}" ]] && continue
    for entry in ${_PM[$key]}; do
      port="${entry%%/*}"
      proto="${entry##*/}"; proto="${proto%%:*}"
      label="${entry##*:}"
      local ss_out; [[ "$proto" == "udp" ]] && ss_out="$_ss_udp" || ss_out="$_ss_tcp"
      # Every socket bound to this local port (IPv4 and IPv6); the first one that does not
      # belong to Docker is the conflict. Ownership is decided by cgroup, not by process name.
      local holder="" h
      while IFS= read -r h; do
        [[ -z "$h" ]] && continue
        _ss_holder_is_docker "$h" && continue
        holder="$h"; break
      done < <(printf '%s\n' "$ss_out" | awk -v p="$port" '$4 ~ (":" p "$") {print $NF}')
      [[ -z "$holder" ]] && continue
      local who
      who=$(printf '%s' "$holder" | grep -oE '\("[^"]+",pid=[0-9]+' | head -1 \
            | sed -E 's/^\("([^"]+)",pid=([0-9]+)$/\1 (pid \2)/')
      warn "Port ${port}/${proto} (${label}) is already in use by: ${who:-an unknown process}"
      conflicts=$((conflicts + 1))
    done
  done

  if [[ $conflicts -gt 0 ]]; then
    echo ""
    warn "${conflicts} port conflict(s) found — affected containers may fail to start silently."
    echo ""
    if [[ "$_interactive" == "true" ]]; then
      read -rp "  Continue anyway? [y/N] " yn
      [[ "$yn" =~ ^[Yy]$ ]] || return 1
    fi
  else
    success "No port conflicts detected."
  fi
}

# Bridge MTU for a NEW medianet network: 1420 only when a VPN client is selected (the tunnel's
# encapsulation overhead is what the lower MTU is for), 1500 otherwise. Written to .env once and
# never overwritten. Installs that already have the network never reach this (the compose default,
# 1420, matches the network they already have, so nothing is recreated).
_mtu_ensure() {
  [[ -f "$ENV_FILE" ]] || return 0
  grep -q '^MEDIANET_MTU=' "$ENV_FILE" 2>/dev/null && return 0
  load_selected
  local mtu=1500
  if [[ -n "${SELECTED[qbittorrentvpn]+_}" || -n "${SELECTED[delugevpn]+_}" ]]; then mtu=1420; fi
  _env_put MEDIANET_MTU "$mtu"
  info "Network MTU set to ${mtu} (MEDIANET_MTU in .env)."
}

ensure_network() {
  if ! docker info &>/dev/null; then
    die "Docker daemon is not running. Start it with: sudo systemctl start docker"
  fi

  # Find ALL Docker networks whose name contains "medianet" — catches both
  # "medianet" (current) and "friendbox_medianet" (created by older Compose
  # versions that prefixed the name with the project directory).
  local stale_nets
  stale_nets=$(docker network ls --format '{{.Name}}' | grep -i "medianet" || true)

  if [[ -z "$stale_nets" ]]; then
    success "No existing medianet network — will be created on first start."
    _mtu_ensure
    return 0
  fi

  local net
  for net in $stale_nets; do
    if [[ "$net" == "medianet" ]]; then
      success "Docker network 'medianet' already exists."
      return 0
    fi

    # Stale variant (e.g. friendbox_medianet) — remove it
    warn "Found stale network '${net}' — removing so Compose can recreate as 'medianet'..."
    local attached
    attached=$(docker network inspect "$net" --format '{{range .Containers}}{{.Name}} {{end}}' 2>/dev/null || true)
    if [[ -n "$attached" ]]; then
      info "Stopping containers attached to ${net}: ${attached}"
      _compose_file_args
      docker compose "${_CF[@]}" --env-file "$ENV_FILE" down 2>/dev/null || true
    fi
    if docker network rm "$net" 2>/dev/null; then
      success "Removed stale network '${net}'."
    else
      error "Could not remove network '${net}'. Try manually: docker network rm ${net}"
      return 1
    fi
  done
}

ensure_acme() {
  # Only needed when Traefik is selected
  load_selected
  if [[ -z "${SELECTED[traefik]+_}" ]]; then
    info "Traefik not selected — skipping acme.json setup."
    return
  fi
  _quic_buffers_ensure
  local acme_path="${INSTALL_DIR}/config/traefik/acme.json"
  mkdir -p "$(dirname "$acme_path")"
  [[ -f "$acme_path" ]] || touch "$acme_path"
  # Traefik v3 runs as root inside the container — acme.json must be root:root 600.
  # If owned by another user, Traefik can read but not write it, causing the
  # "Testing certificate renew" loop.
  chown root:root "$acme_path"
  chmod 600 "$acme_path"
  success "acme.json ready (owner: root:root, permissions: 600)."
  # Always (re)generate traefik.yml from current settings before deploying
  _traefik_write_config
  # Always (re)generate the standalone redeploy helper before deploying
  generate_redeploy_sh
}

# ── Directory provisioning ────────────────────────────────────────────────────

# =============================================================================
#  Jellyfin — Hardware Acceleration
# =============================================================================
# Supported acceleration methods:
#
#   vaapi  — Intel iGPU (Quick Sync) and AMD GPU.
#            Host requirements:
#              • i915, xe (Intel), or amdgpu (AMD) kernel module loaded
#              • /dev/dri/renderD128 and /dev/dri/card0 device nodes present
#              • 'render' group exists (created automatically by the driver)
#            Compose requirements:
#              • devices: /dev/dri mounts
#              • group_add: render GID (so the container can open renderD128)
#
#   nvenc  — NVIDIA GPU via NVENC hardware encoder.
#            Host requirements:
#              • NVIDIA proprietary driver installed
#              • nvidia-container-toolkit installed
#              • Docker nvidia runtime registered
#                (sudo nvidia-ctk runtime configure --runtime=docker
#                 then: sudo systemctl restart docker)
#            Compose requirements:
#              • runtime: nvidia
#              • NVIDIA_VISIBLE_DEVICES / NVIDIA_DRIVER_CAPABILITIES env vars
#
#   none   — Software (CPU) transcoding. No special host or compose changes.
#
# _jellyfin_hw_apply() surgically patches docker-compose.yml, fenced by
# "# HW-ACCEL-START" / "# HW-ACCEL-END" markers. Safe to call multiple times;
# previous patches are removed before the new one is inserted.
# =============================================================================

_jellyfin_detect_gpu() {
  # Probe available GPU hardware.
  # Each detected device is emitted as one pipe-separated line:
  #   TYPE|DEVICE_NAME|DRIVER_STATUS|NOTE
  # TYPE: intel | amd | nvidia | unknown
  #
  # lspci default output format:
  #   "00:02.0 VGA compatible controller: Intel Corporation UHD Graphics 630 (rev 02)"
  #   "01:00.0 3D controller: NVIDIA Corporation GP107M [GeForce GTX 1050 Ti Mobile]"
  #   "00:08.1 VGA compatible controller: Advanced Micro Devices, Inc. [AMD/ATI] Radeon 680M"
  # The class keyword (VGA/3D/Display) appears BEFORE the vendor name.
  # We match on the class first, then identify vendor from the same line.

  if command -v lspci &>/dev/null; then
    while IFS= read -r _line; do
      local _name _type _drv
      # Strip the PCI address prefix and class label to get a clean device name
      _name=$(echo "$_line" | sed 's/^[0-9a-fA-F.:]*[[:space:]]*//' \
                            | sed 's/^[^:]*: //')

      # Identify vendor from the device description.
      # virtio-gpu must be checked first — its lspci line may contain "[AMD/ATI]"
      # as the subsystem vendor, which would otherwise trigger the AMD branch.
      if echo "$_line" | grep -qi 'virtio'; then
        _type="virtio"
        # virtio-gpu uses the virtio_gpu kernel module (present when /dev/dri exists)
        if lsmod 2>/dev/null | grep -qE '^virtio_gpu[[:space:]]|^virtio-gpu[[:space:]]'; then
          _drv="virtio_gpu loaded (VM display adapter — no HW transcoding)"
        elif [[ -d /dev/dri ]]; then
          _drv="virtio_gpu active (/dev/dri present — no HW transcoding)"
        else
          _drv="NO DRIVER — try: sudo modprobe virtio-gpu"
        fi
      elif echo "$_line" | grep -qi 'intel'; then
        _type="intel"
        if lsmod 2>/dev/null | grep -q '^i915[[:space:]]'; then
          _drv="i915 loaded"
        elif lsmod 2>/dev/null | grep -q '^xe[[:space:]]'; then
          _drv="xe loaded (Arc / Xe-generation Intel)"
        else
          _drv="NO DRIVER — try: sudo modprobe i915 (older Intel) or xe (Arc, Lunar Lake and newer)"
        fi
      elif echo "$_line" | grep -qiE 'AMD|Advanced Micro Devices|ATI'; then
        _type="amd"
        if lsmod 2>/dev/null | grep -q '^amdgpu[[:space:]]'; then
          _drv="amdgpu loaded"
        else
          _drv="NO DRIVER — try: sudo modprobe amdgpu"
        fi
      elif echo "$_line" | grep -qi 'NVIDIA'; then
        _type="nvidia"
        if lsmod 2>/dev/null | grep -q '^nvidia[[:space:]]'; then
          _drv="nvidia module loaded"
        else
          _drv="NO DRIVER — install NVIDIA driver"
        fi
      else
        _type="unknown"
        _drv="unknown"
      fi

      echo "${_type}|${_name}|${_drv}|GPU"
    done < <(lspci 2>/dev/null \
      | grep -iE '(VGA compatible controller|3D controller|Display controller)' \
      || true)
  fi

  # ── Fallback when pciutils not installed ──────────────────────────────────
  if ! command -v lspci &>/dev/null; then
    if [[ -d /dev/dri ]]; then
      echo "unknown|/dev/dri present (GPU type unclear)|unknown|install pciutils for GPU details"
    fi
    if [[ -e /dev/nvidia0 ]]; then
      local _drv
      lsmod 2>/dev/null | grep -q '^nvidia[[:space:]]' \
        && _drv="nvidia module loaded" || _drv="NO DRIVER"
      echo "nvidia|/dev/nvidia0 device node found|${_drv}|NVIDIA GPU"
    fi
  fi
}

_jellyfin_hw_check() {
  # Full hardware acceleration diagnostic. Reads the live host state.
  # Safe to call at any time — makes no changes.
  [[ -f "$ENV_FILE" ]] && source "$ENV_FILE" 2>/dev/null || true

  echo ""
  echo -e "${BOLD}${CYAN}Jellyfin Hardware Acceleration Diagnostics${RESET}"
  echo "══════════════════════════════════════════════════════════════"
  local _cur="${JELLYFIN_HW_ACCEL:-none}"
  echo -e "  ${BOLD}Configured method :${RESET} ${_cur}"
  echo ""

  # ── 1. GPU detection via lspci / device nodes ────────────────────────────
  echo -e "  ${BOLD}── Detected GPUs ──────────────────────────────────────────${RESET}"
  local _gpus=() _g
  while IFS= read -r _g; do
    [[ -n "$_g" ]] && _gpus+=("$_g")
  done < <(_jellyfin_detect_gpu)

  local _virtio_found=false
  if [[ ${#_gpus[@]} -eq 0 ]]; then
    if ! command -v lspci &>/dev/null; then
      echo -e "  ${YELLOW}[WARN]${RESET}  No GPU detected — lspci not available."
      echo -e "         ${DIM}Install pciutils for GPU detection: sudo apt install pciutils${RESET}"
    else
      echo -e "  ${YELLOW}[WARN]${RESET}  No display/GPU device found via lspci."
      echo -e "         ${DIM}This may be a headless or virtual machine with no GPU passthrough.${RESET}"
    fi
  else
    for _g in "${_gpus[@]}"; do
      local _type _name _drv _note
      IFS='|' read -r _type _name _drv _note <<< "$_g"
      local _col="${CYAN}"
      [[ "$_drv" == *"NO DRIVER"* ]] && _col="${RED}"
      [[ "$_type" == "virtio" ]] && _col="${YELLOW}"
      echo -e "  ${_col}[${_type^^}]${RESET}  ${_name}"
      echo -e "         ${DIM}Driver : ${_drv}${RESET}"
      [[ "$_type" == "virtio" ]] && _virtio_found=true
    done
    if [[ "$_virtio_found" == "true" ]]; then
      echo ""
      echo -e "  ${YELLOW}[NOTE]${RESET}  virtio-gpu is a paravirtual display adapter for VMs."
      echo -e "         ${DIM}It provides /dev/dri nodes but does NOT support hardware video${RESET}"
      echo -e "         ${DIM}encode/decode (VA-API transcoding). Jellyfin should be configured${RESET}"
      echo -e "         ${DIM}to use software (CPU) transcoding on this host.${RESET}"
    fi
  fi
  echo ""

  # ── 2. /dev/dri device nodes ────────────────────────────────────────────
  echo -e "  ${BOLD}── /dev/dri Device Nodes (VA-API) ─────────────────────────${RESET}"
  if [[ -d /dev/dri ]]; then
    local _node _found_render=false
    for _node in /dev/dri/card* /dev/dri/renderD*; do
      [[ -e "$_node" ]] || continue
      local _perms _owner
      _perms=$(stat -c "%a" "$_node" 2>/dev/null)
      _owner=$(stat -c "%U:%G" "$_node" 2>/dev/null)
      echo -e "  ${GREEN}[FOUND]${RESET}  ${_node}  ${DIM}(perms ${_perms}  owner ${_owner})${RESET}"
      [[ "$_node" == */renderD* ]] && _found_render=true
    done
    if [[ "$_found_render" == "false" ]]; then
      echo -e "  ${YELLOW}[WARN]${RESET}  /dev/dri exists but no renderD* node found."
      echo -e "         ${DIM}renderD128 is required for VA-API transcoding.${RESET}"
    fi
  else
    echo -e "  ${YELLOW}[NONE]${RESET}   /dev/dri directory not present on this host."
    echo -e "         ${DIM}Normal on NVIDIA-only or CPU-only systems.${RESET}"
    echo -e "         ${DIM}Intel iGPU: sudo modprobe i915   AMD: sudo modprobe amdgpu${RESET}"
  fi
  echo ""

  # ── 3. render / video groups ─────────────────────────────────────────────
  echo -e "  ${BOLD}── Device Groups ──────────────────────────────────────────${RESET}"
  local _rgid _vgid
  _rgid=$(getent group render 2>/dev/null | cut -d: -f3 || true)
  _vgid=$(getent group video  2>/dev/null | cut -d: -f3 || true)
  if [[ -n "$_rgid" ]]; then
    echo -e "  ${GREEN}[OK]${RESET}    render group  GID ${_rgid}"
    echo -e "         ${DIM}Containers in this group can open /dev/dri/renderD* nodes.${RESET}"
  else
    echo -e "  ${YELLOW}[WARN]${RESET}  render group not found."
    echo -e "         ${DIM}Created automatically when the GPU driver module loads.${RESET}"
    echo -e "         ${DIM}Manual fix if needed: sudo groupadd -r render${RESET}"
  fi
  if [[ -n "$_vgid" ]]; then
    echo -e "  ${GREEN}[OK]${RESET}    video group   GID ${_vgid}"
  else
    echo -e "  ${DIM}[INFO]  video group not found (optional for most setups)${RESET}"
  fi
  echo ""

  # ── 4. NVIDIA toolkit / runtime ─────────────────────────────────────────
  echo -e "  ${BOLD}── NVIDIA Stack ───────────────────────────────────────────${RESET}"
  local _nvidia_gpu=false
  if command -v nvidia-smi &>/dev/null; then
    local _smi
    _smi=$(nvidia-smi --query-gpu=name,driver_version,memory.total \
      --format=csv,noheader 2>/dev/null | head -4)
    if [[ -n "$_smi" ]]; then
      _nvidia_gpu=true
      echo -e "  ${GREEN}[OK]${RESET}    nvidia-smi — GPU(s) detected:"
      while IFS= read -r _l; do
        echo -e "         ${DIM}${_l}${RESET}"
      done <<< "$_smi"
    else
      echo -e "  ${YELLOW}[WARN]${RESET}  nvidia-smi present but returned no GPU."
    fi
  else
    echo -e "  ${DIM}[SKIP]  nvidia-smi not found — no NVIDIA GPU or driver missing.${RESET}"
  fi

  local _nctk=false
  if command -v nvidia-ctk &>/dev/null \
     || dpkg -l nvidia-container-toolkit &>/dev/null 2>&1; then
    _nctk=true
    echo -e "  ${GREEN}[OK]${RESET}    nvidia-container-toolkit installed"
  else
    if [[ "$_nvidia_gpu" == "true" ]]; then
      echo -e "  ${RED}[FAIL]${RESET}  nvidia-container-toolkit NOT installed"
      echo -e "         ${DIM}Required for Docker GPU passthrough. Install guide:${RESET}"
      echo -e "         ${DIM}https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/${RESET}"
    else
      echo -e "  ${DIM}[SKIP]  nvidia-container-toolkit — not applicable${RESET}"
    fi
  fi

  if docker info 2>/dev/null | grep -q "nvidia"; then
    echo -e "  ${GREEN}[OK]${RESET}    Docker nvidia runtime registered"
  else
    if [[ "$_nvidia_gpu" == "true" ]]; then
      echo -e "  ${RED}[FAIL]${RESET}  Docker nvidia runtime NOT registered"
      echo -e "         ${DIM}sudo nvidia-ctk runtime configure --runtime=docker${RESET}"
      echo -e "         ${DIM}sudo systemctl restart docker${RESET}"
    else
      echo -e "  ${DIM}[SKIP]  Docker nvidia runtime — not applicable${RESET}"
    fi
  fi
  echo ""

  # ── 5. VA-API userspace check ───────────────────────────────────────────
  echo -e "  ${BOLD}── VA-API Userspace (Intel / AMD) ─────────────────────────${RESET}"
  # Locate vainfo — it may live at /usr/bin/vainfo or be installed but not in PATH
  local _vainfo_bin
  _vainfo_bin=$(command -v vainfo 2>/dev/null     || { [[ -x /usr/bin/vainfo ]] && echo /usr/bin/vainfo; }     || true)
  if [[ -n "$_vainfo_bin" ]]; then
    # vainfo requires XDG_RUNTIME_DIR. When running as root under sudo this is
    # typically unset, causing "XDG_RUNTIME_DIR is invalid or not set" errors
    # that have nothing to do with VA-API support. Set a temporary dir if needed.
    local _xdg_tmp=""
    if [[ -z "${XDG_RUNTIME_DIR:-}" ]]; then
      _xdg_tmp="/tmp/.va-diag-$$"
      mkdir -p "$_xdg_tmp"
      export XDG_RUNTIME_DIR="$_xdg_tmp"
    fi
    local _va
    # Capture full output (not head -8) so we can count profiles from it without
    # a second invocation. The temp XDG dir is cleaned up immediately after, so
    # any second vainfo call would point to a deleted directory.
    _va=$(XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR}" "$_vainfo_bin" 2>&1)
    [[ -n "$_xdg_tmp" ]] && { rm -rf "$_xdg_tmp"; unset XDG_RUNTIME_DIR; }
    if echo "$_va" | grep -q "vainfo: Supported"; then
      local _cnt
      _cnt=$(echo "$_va" | grep -c "VAProfile" || true)
      echo -e "  ${GREEN}[OK]${RESET}    vainfo — VA-API available (${_cnt} profiles)"
    elif echo "$_va" | grep -qiE "XDG_RUNTIME_DIR|can.t connect to X"; then
      echo -e "  ${YELLOW}[WARN]${RESET}  vainfo: XDG_RUNTIME_DIR error (display not accessible as root)"
      echo -e "         ${DIM}VA-API library is present; run vainfo as a normal user to verify.${RESET}"
    else
      echo -e "  ${YELLOW}[WARN]${RESET}  vainfo reported an error:"
      echo -e "         ${DIM}$(echo "$_va" | head -3)${RESET}"
    fi
  elif dpkg -l vainfo 2>/dev/null | grep -q '^ii'     || dpkg -l libva-utils 2>/dev/null | grep -q '^ii'; then
    echo -e "  ${YELLOW}[WARN]${RESET}  vainfo package is installed but binary not found in PATH."
    echo -e "         ${DIM}Try: /usr/bin/vainfo  or reinstall: sudo apt install --reinstall vainfo${RESET}"
  else
    echo -e "  ${DIM}[INFO]  vainfo not installed — optional deeper VA-API capability check.${RESET}"
    echo -e "         ${DIM}Install: sudo apt install vainfo${RESET}"
  fi
  echo ""

  # ── 6. Compose patch state ──────────────────────────────────────────────
  echo -e "  ${BOLD}── docker-compose.yml Patch State ─────────────────────────${RESET}"
  if [[ -f "$COMPOSE_FILE" ]]; then
    if grep -q "HW-ACCEL-VAAPI" "$COMPOSE_FILE" 2>/dev/null; then
      echo -e "  ${GREEN}[ACTIVE]${RESET} VA-API (Intel/AMD) device passthrough applied"
      # Check whether the GID in the file still matches the live system
      local _live_rgid
      _live_rgid=$(getent group render 2>/dev/null | cut -d: -f3 || true)
      if [[ -n "$_live_rgid" ]]; then
        if grep -q "\"${_live_rgid}\"  # render" "$COMPOSE_FILE" 2>/dev/null; then
          echo -e "         ${DIM}render GID ${_live_rgid} matches compose group_add — OK${RESET}"
        else
          echo -e "  ${YELLOW}[STALE]${RESET} render GID in compose does not match live GID ${_live_rgid}"
          echo -e "         ${DIM}Re-run option 5 → Jellyfin HW accel to refresh.${RESET}"
        fi
      fi
    elif grep -q "HW-ACCEL-NVENC" "$COMPOSE_FILE" 2>/dev/null; then
      echo -e "  ${GREEN}[ACTIVE]${RESET} NVIDIA NVENC passthrough applied"
    else
      echo -e "  ${DIM}[NONE]${RESET}   No HW accel patch in compose (software transcoding)"
    fi
  else
    echo -e "  ${DIM}[SKIP]  compose file not found — install first${RESET}"
  fi
  echo ""
  echo -e "  ${DIM}To configure: option 5 → Jellyfin hardware acceleration${RESET}"
  echo -e "  ${DIM}To apply:     option 12 → redeploy single container → select Jellyfin${RESET}"
  echo ""
}

# _hwaccel_pick_nodes — print "RENDER_NODE CARD_NODE" for the real GPU.
# Newer kernels (6.x/7.x) can expose several DRM devices (simpledrm/virtio
# framebuffers, iGPU + dGPU, i915 vs xe), so renderD128 / card0 are not reliable.
# Choose the first render node bound to a real GPU driver and the card node that
# belongs to the SAME PCI device; fall back to the first node present.
_hwaccel_pick_nodes() {
  local r drv dev c best_r="" best_c=""
  for r in /sys/class/drm/renderD[0-9]*; do
    [[ -e "$r" ]] || continue
    drv=$(basename "$(readlink -f "$r/device/driver" 2>/dev/null)")
    case "$drv" in i915|xe|amdgpu|radeon|nouveau|nvidia) ;; *) continue ;; esac
    best_r="/dev/dri/$(basename "$r")"
    dev=$(readlink -f "$r/device" 2>/dev/null)
    for c in /sys/class/drm/card[0-9]*; do
      [[ "$(readlink -f "$c/device" 2>/dev/null)" == "$dev" ]] && { best_c="/dev/dri/$(basename "$c")"; break; }
    done
    break
  done
  if [[ -z "$best_r" ]]; then
    for r in /dev/dri/renderD[0-9]*; do [[ -e "$r" ]] && { best_r="$r"; break; }; done
  fi
  if [[ -z "$best_c" ]]; then
    for c in /dev/dri/card[0-9]*; do [[ -e "$c" ]] && { best_c="$c"; break; }; done
  fi
  echo "${best_r:-/dev/dri/renderD128} ${best_c:-/dev/dri/card0}"
}

_jellyfin_hw_apply() {
  # Patch docker-compose.yml to configure hardware acceleration for Jellyfin.
  # Argument: vaapi | nvenc | none
  # Uses Python to surgically modify only the jellyfin service block.
  # Fenced with "# HW-ACCEL-START" / "# HW-ACCEL-END" — safe to call repeatedly.
  local _method="${1:-none}"

  [[ -f "$COMPOSE_FILE" ]] \
    || { warn "compose file not found — run Full Install (option 1) first."; return 1; }
  [[ -f "$ENV_FILE" ]] && source "$ENV_FILE" 2>/dev/null || true

  # Collect live group IDs for the group_add block
  local _rgid _vgid
  _rgid=$(getent group render 2>/dev/null | cut -d: -f3 || echo "")
  _vgid=$(getent group video  2>/dev/null | cut -d: -f3 || echo "")

  info "Patching docker-compose.yml for Jellyfin HW accel: ${_method}..."

  # Pick the render + card device nodes of the real GPU (see _hwaccel_pick_nodes).
  local _render_dev _card_dev
  read -r _render_dev _card_dev <<< "$(_hwaccel_pick_nodes)"
  info "Using GPU nodes: ${_render_dev} (render), ${_card_dev} (card)"

  python3 - "$COMPOSE_FILE" "$_method" "$_rgid" "$_vgid" "$_card_dev" "$_render_dev" << 'PYEOF'
import sys, re

path     = sys.argv[1]
method   = sys.argv[2]   # vaapi | nvenc | none
rgid     = sys.argv[3]   # render group GID (may be empty string)
vgid     = sys.argv[4]   # video  group GID (may be empty string)
card_dev = sys.argv[5]   # /dev/dri/card* — detected at runtime
render_dev = sys.argv[6] # host render node; always exposed to the container as /dev/dri/renderD128

with open(path) as f:
    content = f.read()

# ── Step 1: Strip any previous HW-ACCEL fenced block ─────────────────────────
lines   = content.split('\n')
cleaned = []
inside  = False
for ln in lines:
    if '# HW-ACCEL-START' in ln:
        inside = True
        continue
    if '# HW-ACCEL-END' in ln:
        inside = False
        continue
    if not inside:
        cleaned.append(ln)
content = '\n'.join(cleaned)

# ── Step 2: Build the new fenced block ───────────────────────────────────────
# The bare environment block that the original compose has (3 lines of indent).
BARE_ENV = (
    '    environment:\n'
    '      - PUID=${PUID}\n'
    '      - PGID=${PGID}\n'
    '      - TZ=${TZ}'
)

if method == 'vaapi':
    grp = ''
    if rgid:
        grp += f'      - "{rgid}"  # render — allows container to open /dev/dri/renderD*\n'
    if vgid:
        grp += f'      - "{vgid}"  # video\n'
    if not grp:
        grp  =  '      # render group not found on this host; add GID manually if needed\n'
    block = (
        '    # HW-ACCEL-START\n'
        '    # HW-ACCEL-VAAPI — managed by friendbox (option 5 → Jellyfin HW accel)\n'
        '    # VA-API hardware transcoding — Intel iGPU (Quick Sync) and AMD GPU.\n'
        '    # Requires: GPU driver loaded, /dev/dri/renderD128 present, render group exists.\n'
        '    # To disable: option 5 → Jellyfin HW accel → None.\n'
        '    devices:\n'
        '      - ' + render_dev + ':/dev/dri/renderD128\n'
        f'      - {card_dev}:{card_dev}\n'
        '    group_add:\n'
        + grp
        + '    environment:\n'
        '      - PUID=${PUID}\n'
        '      - PGID=${PGID}\n'
        '      - TZ=${TZ}\n'
        '      - JELLYFIN_HW_ACCEL=vaapi\n'
        '    # HW-ACCEL-END'
    )
elif method == 'nvenc':
    block = (
        '    # HW-ACCEL-START\n'
        '    # HW-ACCEL-NVENC — managed by friendbox (option 5 → Jellyfin HW accel)\n'
        '    # NVIDIA NVENC hardware transcoding.\n'
        '    # Requires: NVIDIA driver, nvidia-container-toolkit, Docker nvidia runtime.\n'
        '    # To disable: option 5 → Jellyfin HW accel → None.\n'
        '    runtime: nvidia\n'
        '    environment:\n'
        '      - PUID=${PUID}\n'
        '      - PGID=${PGID}\n'
        '      - TZ=${TZ}\n'
        '      - NVIDIA_VISIBLE_DEVICES=all\n'
        '      - NVIDIA_DRIVER_CAPABILITIES=compute,video,utility\n'
        '      - JELLYFIN_HW_ACCEL=nvenc\n'
        '    # HW-ACCEL-END'
    )
else:
    block = None  # none — just restore bare environment:

# ── Step 3: Locate the jellyfin service block ─────────────────────────────────
jf_start = content.find('\n  jellyfin:\n')
if jf_start == -1:
    print('ERROR: jellyfin service not found in compose file', file=sys.stderr)
    sys.exit(1)

# End of jellyfin block = start of the next top-level service key (2-space indent)
nxt = re.search(r'\n  [a-zA-Z]', content[jf_start + 1:])
jf_end = (jf_start + 1 + nxt.start()) if nxt else len(content)
jf_section = content[jf_start:jf_end]

# ── Step 4: Splice the block in / restore bare env ───────────────────────────
if block is not None:
    # Replace the bare environment block with our new fenced block.
    if BARE_ENV in jf_section:
        jf_section = jf_section.replace(BARE_ENV, block, 1)
    else:
        # Bare env was already replaced by a previous patch (which we just stripped).
        # Insert before the volumes: key.
        jf_section = re.sub(
            r'(\n    volumes:)',
            '\n' + block + r'\1',
            jf_section, count=1
        )
else:
    # Restore bare environment if it is missing after stripping the old block.
    if BARE_ENV not in jf_section:
        jf_section = jf_section.replace(
            '\n    volumes:',
            '\n' + BARE_ENV + '\n    volumes:',
            1
        )

content = content[:jf_start] + jf_section + content[jf_end:]

with open(path, 'w') as f:
    f.write(content)

print(f'compose patched: {method}')
PYEOF

  local _rc=$?
  if [[ $_rc -eq 0 ]]; then
    # Record the chosen method in .env so other functions can read it
    sed -i '/^JELLYFIN_HW_ACCEL=/d' "$ENV_FILE" 2>/dev/null || true
    echo "JELLYFIN_HW_ACCEL=${_method}" >> "$ENV_FILE"
    _own "$COMPOSE_FILE"
    success "docker-compose.yml updated — Jellyfin HW accel: ${_method}"
    info "Redeploy Jellyfin to activate: option 12 → option 2 → select Jellyfin"
  else
    warn "Compose patch failed — file is unchanged."
    return 1
  fi
}

_jellyfin_hw_setup() {
  # Interactive wizard to select and apply hardware acceleration for Jellyfin.
  # The detection summary and menu are printed at the top of every loop iteration
  # so that returning from the full diagnostic (option 4) always shows the full menu.
  local _has_dri=false _has_nvidia=false _has_intel=false _has_amd=false _rgid _nctk _cur _yn _sel

  while true; do
    clear
    echo ""
    echo -e "${BOLD}Jellyfin — Hardware Acceleration${RESET}"
    echo -e "${DIM}  Offloads video transcoding to a GPU, dramatically reducing CPU"
    echo -e "  usage for 4K, HDR, and HEVC streams.${RESET}"
    echo ""

    # Re-probe live state on every iteration so display stays accurate
    _has_dri=false; _has_nvidia=false; _has_intel=false; _has_amd=false
    [[ -d /dev/dri ]] && _has_dri=true
    if [[ "$_has_dri" == "true" ]]; then
      lsmod 2>/dev/null | grep -qE '^i915[[:space:]]|^xe[[:space:]]' && _has_intel=true
      lsmod 2>/dev/null | grep -q '^amdgpu[[:space:]]'               && _has_amd=true
    fi
    command -v nvidia-smi &>/dev/null && nvidia-smi &>/dev/null 2>&1 && _has_nvidia=true

    # Show hardware found via lspci, then layer driver/runtime status on top
    local _gpu_line _gpu_shown=false
    while IFS= read -r _gpu_line; do
      local _gtype _gname _gdrv
      IFS='|' read -r _gtype _gname _gdrv _ <<< "$_gpu_line"
      local _gcol="${CYAN}"
      [[ "$_gdrv" == *"NO DRIVER"* ]] && _gcol="${YELLOW}"
      echo -e "  ${_gcol}[${_gtype^^}]${RESET}  ${_gname}"
      echo -e "         ${DIM}Driver : ${_gdrv}${RESET}"
      _gpu_shown=true
      [[ "$_gtype" == "intel" || "$_gtype" == "amd" ]] && _has_dri=true
      if [[ "$_gtype" == "virtio" ]]; then
        echo -e "  ${YELLOW}[NOTE]${RESET}   virtio-gpu detected — paravirtual adapter, no HW transcoding"
        echo -e "           ${DIM}VA-API is not available on virtio-gpu. Use option 3 (None).${RESET}"
      fi
    done < <(_jellyfin_detect_gpu)

    if [[ "$_gpu_shown" == "false" ]]; then
      echo -e "  ${DIM}[INFO]  No GPU detected via lspci / device nodes${RESET}"
    fi
    echo ""

    # VA-API readiness (Intel/AMD)
    if [[ "$_has_dri" == "true" ]]; then
      echo -e "  ${GREEN}[VA-API]${RESET}  /dev/dri present"
    else
      echo -e "  ${DIM}[VA-API]  /dev/dri not found — Intel/AMD hardware acceleration unavailable${RESET}"
    fi

    # NVIDIA readiness
    if [[ "$_has_nvidia" == "true" ]]; then
      echo -e "  ${GREEN}[NVIDIA]${RESET}  nvidia-smi OK"
      _nctk=false
      { command -v nvidia-ctk &>/dev/null \
        || dpkg -l nvidia-container-toolkit &>/dev/null 2>&1; } && _nctk=true
      if [[ "$_nctk" == "false" ]]; then
        echo -e "  ${RED}[NVIDIA]${RESET}  nvidia-container-toolkit missing — required for Docker GPU passthrough"
        echo -e "           ${DIM}Install: https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/${RESET}"
      fi
      if ! docker info 2>/dev/null | grep -q "nvidia"; then
        echo -e "  ${RED}[NVIDIA]${RESET}  Docker nvidia runtime not registered"
        echo -e "           ${DIM}Fix: sudo nvidia-ctk runtime configure --runtime=docker && sudo systemctl restart docker${RESET}"
      fi
    fi

    _rgid=$(getent group render 2>/dev/null | cut -d: -f3 || true)
    if [[ "$_has_dri" == "true" && -z "$_rgid" ]]; then
      echo -e "  ${YELLOW}[WARN]${RESET}    render group not found — VA-API access may fail"
      echo -e "           ${DIM}Fix: sudo groupadd -r render${RESET}"
    fi

    [[ -f "$ENV_FILE" ]] && source "$ENV_FILE" 2>/dev/null || true
    _cur="${JELLYFIN_HW_ACCEL:-none}"
    echo ""
    echo -e "  Current : ${BOLD}${_cur}${RESET}"
    echo ""
    echo "  1) VA-API  — Intel iGPU (Quick Sync) / AMD  [needs /dev/dri]"
    echo "  2) NVENC   — NVIDIA GPU                     [needs nvidia-container-toolkit]"
    echo "  3) None    — Software transcoding            [no GPU required]"
    echo "  4) Run full diagnostic"
    echo "  q) Cancel"
    echo ""

    read -rp "  Choice: " _sel
    case "$_sel" in
      1)
        if [[ "$_has_dri" == "false" ]]; then
          echo ""
          warn "/dev/dri not found — VA-API requires Intel/AMD GPU with driver loaded."
          warn "The compose patch can still be applied; the container will fail to"
          warn "start until the GPU driver is installed and /dev/dri appears."
          echo ""
          read -rp "  Apply VA-API patch anyway? [y/N] " _yn
          [[ "${_yn}" =~ ^[Yy]$ ]] || continue
        fi
        _jellyfin_hw_apply vaapi || return 1
        echo ""
        echo -e "  ${BOLD}After redeploying, finish setup in the Jellyfin web UI:${RESET}"
        echo -e "  ${DIM}  Admin → Playback → Transcoding${RESET}"
        echo -e "  ${DIM}  Hardware acceleration : VA-API${RESET}"
        echo -e "  ${DIM}  VA-API device         : /dev/dri/renderD128${RESET}"
        echo -e "  ${DIM}  Enable the codec checkboxes your GPU supports.${RESET}"
        return 0 ;;
      2)
        if [[ "$_has_nvidia" == "false" ]]; then
          echo ""
          warn "NVIDIA GPU not confirmed via nvidia-smi."
          read -rp "  Apply NVENC patch anyway? [y/N] " _yn
          [[ "${_yn}" =~ ^[Yy]$ ]] || continue
        fi
        _jellyfin_hw_apply nvenc || return 1
        echo ""
        echo -e "  ${BOLD}After redeploying, finish setup in the Jellyfin web UI:${RESET}"
        echo -e "  ${DIM}  Admin → Playback → Transcoding${RESET}"
        echo -e "  ${DIM}  Hardware acceleration : NVENC${RESET}"
        echo -e "  ${DIM}  Enable NVENC encoder and relevant codec checkboxes.${RESET}"
        return 0 ;;
      3)
        _jellyfin_hw_apply none || return 1
        return 0 ;;
      4)
        _jellyfin_hw_check
        echo -e "  ${DIM}Press Enter to return to the menu...${RESET}"
        read -r _dummy || true ;;
      q|Q) info "Cancelled."; return 0 ;;
      *) warn "Invalid choice."; sleep 1 ;;
    esac
  done
}

_jellyfin_fix_markers() {
  # Jellyfin writes path-marker files on first start (.jellyfin-config, .jellyfin-data,
  # etc.) to identify how each directory is being used. If the config directory was
  # previously mounted as a different Jellyfin path, the wrong marker causes an
  # unhandled exception crash-loop on every subsequent start.
  # Run this before every compose up to catch the problem before it occurs.
  [[ -f "$ENV_FILE" ]] && source "$ENV_FILE" 2>/dev/null || true
  local jf_dir="${CONFIG_ROOT:-/opt/friendbox/config}/jellyfin"
  [[ -d "$jf_dir" ]] || return 0

  local conflict=false
  for marker in "${jf_dir}/.jellyfin-data" "${jf_dir}/.jellyfin-metadata" "${jf_dir}/.jellyfin-plugins"; do
    if [[ -f "$marker" ]]; then
      rm -f "$marker"
      warn "Removed conflicting Jellyfin marker: $(basename "$marker")"
      conflict=true
    fi
  done
  [[ "$conflict" == "true" ]] && success "Jellyfin markers cleared — container will start cleanly."
  return 0
}

provision_directories() {
  [[ -f "$ENV_FILE" ]] && source "$ENV_FILE" 2>/dev/null || true
  load_selected

  local uid="${PUID:-1000}"
  local gid="${PGID:-1000}"
  local cfg="${CONFIG_ROOT:-/opt/friendbox/config}"
  local media="${MEDIA_ROOT:-/mnt/media}"

  info "Provisioning directories (owner ${uid}:${gid})..."

  # Create system user/group if they don't exist
  if ! getent group "$gid" &>/dev/null; then
    groupadd --gid "$gid" friendbox 2>/dev/null \
      && info "Created group GID ${gid}." \
      || warn "Could not create group GID ${gid} — may already exist."
  fi
  if ! getent passwd "$uid" &>/dev/null; then
    useradd --uid "$uid" --gid "$gid" --no-create-home \
      --shell /usr/sbin/nologin friendbox 2>/dev/null \
      && info "Created user UID ${uid}." \
      || warn "Could not create user UID ${uid} — may already exist."
  fi

  # Create INSTALL_DIR tree and fix ownership of all existing files in it
  _ensure_install_dir
  _fix_install_dir_ownership --deep
  success "  ${INSTALL_DIR}  [${uid}:${gid}] (recursive)"

  # Always-on config dirs
  mkdir -p "${cfg}/traefik" "${cfg}/traefik/dynamic" "${cfg}/portainer"
  chown -R "${uid}:${gid}" "${cfg}/traefik" "${cfg}/portainer"

  # traefik.yml and acme.json must exist as FILES before Traefik starts.
  # Docker auto-creates missing host paths as root:root directories — a dir at
  # either path breaks Traefik silently. Create them here so option 8 is safe.
  if [[ -n "${SELECTED[traefik]+_}" ]]; then
    local _yml="${cfg}/traefik/traefik.yml"
    local _acme="${cfg}/traefik/acme.json"
    # Remove accidental directories at these paths
    [[ -d "$_yml" ]]  && rm -rf "$_yml"  && warn "Removed dir at ${_yml} — replacing with file."
    [[ -d "$_acme" ]] && rm -rf "$_acme" && warn "Removed dir at ${_acme} — replacing with file."
    # Generate traefik.yml if missing or empty
    if [[ ! -s "$_yml" ]]; then
      _traefik_write_config
      success "  ${_yml}  (generated)"
    fi
    # Only write headers.yml when it does not already exist — preserves any
    # user customisations to CSP, frame options, or custom headers.
    # To reset to defaults: rm ${CONFIG_ROOT}/traefik/dynamic/headers.yml
    local _headers="${cfg}/traefik/dynamic/headers.yml"
    mkdir -p "${cfg}/traefik/dynamic"
    _traefik_write_tls "${cfg}/traefik/dynamic"
    if [[ ! -f "$_headers" ]]; then
    cat > "$_headers" <<'HDEOF'
http:
  middlewares:
    secHeaders:
      headers:
        stsSeconds: 31536000
        stsIncludeSubdomains: true
        stsPreload: true
        forceSTSHeader: true
        customFrameOptionsValue: "SAMEORIGIN"
        contentTypeNosniff: true
        referrerPolicy: "strict-origin-when-cross-origin"
        permissionsPolicy: "camera=(), microphone=(), geolocation=(), payment=()"
        customResponseHeaders:
          X-Robots-Tag: "noindex,nofollow,nosnippet,noarchive,notranslate,noimageindex"
    # Gzip/brotli compression — applied to arr apps, request managers, and admin UIs.
    # Not applied to Plex or Jellyfin (they manage their own compression internally).
    compress:
      compress: {}
HDEOF
    success "  ${_headers}  (written)"
    else
      info "  ${_headers}  (exists — preserved)"
    fi
    # Create acme.json as an empty file with correct ownership if missing
    if [[ ! -f "$_acme" ]]; then
      touch "$_acme"
      success "  ${_acme}  (created)"
    fi
    chown root:root "$_acme"
    chmod 600 "$_acme"
  fi

  # Media root — do NOT chown /mnt itself; it is a system directory
  # that may contain other mounts which rely on root ownership.
  mkdir -p "$media"
  chown "${uid}:${gid}" "$media"

  # Media subdirs — create on every mergerfs branch so the union shows them all.
  # If mergerfs is not configured, fall back to creating directly on the pool path.
  _mergerfs_load_modes
  if [[ ${#DISK_MODES[@]} -gt 0 ]]; then
    _mergerfs_provision_branches
  else
    # Collect all media subdirs, create them all, then fix ownership once.
    # Only inodes whose owner actually differs are touched (chown -R rewrites every
    # inode, and with Rust coreutils on 26.04 is ~2x slower on large libraries), and
    # -xdev keeps it from crossing into other mounts below $media.
    local _need_downloads=false _need_incomplete=false
    local _dl_client
    for _dl_client in qbittorrent qbittorrentvpn delugevpn nzbget sonarr radarr lidarr; do
      [[ -n "${SELECTED[$_dl_client]+_}" ]] && { _need_downloads=true; break; }
    done
    [[ -n "${SELECTED[delugevpn]+_}" ]] && _need_incomplete=true

    mkdir -p "${media}/movies" "${media}/tv"
    [[ -n "${SELECTED[lidarr]+_}" ]] && mkdir -p "${media}/music"
    [[ "$_need_downloads"   == "true" ]] && mkdir -p "${media}/downloads"
    [[ "$_need_incomplete"  == "true" ]] && mkdir -p "${media}/downloads/incomplete"

    # Fix ownership across the media tree (mismatches only)
    _mergerfs_fix_owner "${media}" "${uid}" "${gid}"

    # downloads dirs need group-write so containers running as different UIDs
    # (e.g. binhex VPN containers) can write completed downloads there.
    [[ "$_need_downloads"  == "true" ]] && chmod 775 "${media}/downloads"
    [[ "$_need_incomplete" == "true" ]] && chmod 775 "${media}/downloads/incomplete"
  fi

  # Per-selected-container config dirs
  declare -A CFG_DIRS=(
    [plex]="plex"               [jellyfin]="jellyfin"
    [sonarr]="sonarr"           [radarr]="radarr"
    [prowlarr]="prowlarr"       [bazarr]="bazarr"
    [lidarr]="lidarr"
    [qbittorrent]="qbittorrent" [qbittorrentvpn]="qbittorrentvpn"
    [delugevpn]="delugevpn"     [nzbget]="nzbget"
    [seerr]="seerr"     [ombi]="ombi"
    [teamspeak6]="teamspeak6"
    [mumble]="mumble"           [ampmc]="ampmc"
    [netbootxyz]="netbootxyz"
    [homeassistant]="homeassistant" [filezilla]="filezilla"
    [heimdall]="heimdall"           [fail2ban]="fail2ban"
    [doplarr]="doplarr"             [unifi]="unifi"
    [actual]="actual"
    [wgeasy]="wgeasy"
  )

  local created=0 key dir
  for key in "${CONTAINER_ORDER[@]}"; do
    [[ -z "${SELECTED[$key]+_}" ]]  && continue
    [[ -z "${CFG_DIRS[$key]+_}" ]]  && continue
    dir="${cfg}/${CFG_DIRS[$key]}"
    mkdir -p "$dir"
    _mergerfs_fix_owner "$dir" "$uid" "$gid"      # only files whose owner is wrong
    success "  ${dir}  [${uid}:${gid}]"
    created=$((created + 1))
    # UniFi ships with a MongoDB sidecar (unifi-db) on the same profile. Create its data dir,
    # but leave its ownership alone: MongoDB runs as its own user (999) and the mongo image
    # sets that up when the container starts. Owning it as PUID:PGID would break MongoDB.
    if [[ "$key" == "unifi" ]]; then
      local _udb="${cfg}/unifi-db"
      mkdir -p "$_udb"
      success "  ${_udb}  (unifi-db — owned by MongoDB's own user)"
    fi
    # Seerr migration — auto-copy Overseerr or Jellyseerr config on first run.
    # Seerr migrates data automatically on first start, but it needs the data
    # to be present at its config path. If the seerr dir is empty/new and an
    # old config exists, copy it in so the migration runs on first container start.
    if [[ "$key" == "seerr" ]]; then
      local _seerr_cfg="${cfg}/seerr"
      local _migrated=false
      # Only migrate if seerr config dir is empty (fresh install)
      if [[ -z "$(ls -A "$_seerr_cfg" 2>/dev/null)" ]]; then
        for _src_name in overseerr jellyseerr; do
          local _src_cfg="${cfg}/${_src_name}"
          if [[ -d "$_src_cfg" && -n "$(ls -A "$_src_cfg" 2>/dev/null)" ]]; then
            info "  Migrating ${_src_name} config to seerr..."
            cp -a "${_src_cfg}/." "${_seerr_cfg}/"
            chown -R "${uid}:${gid}" "${_seerr_cfg}"
            success "  Copied ${_src_name} → seerr config. Seerr will migrate data on first start."
            info "  Old ${_src_name} config preserved at ${_src_cfg} — remove manually once verified."
            _migrated=true
            break
          fi
        done
        if [[ "$_migrated" == "false" ]]; then
          info "  No existing Overseerr/Jellyseerr config found — fresh Seerr install."
        fi
      fi
    fi
  done

  # Plex transcode is a tmpfs mount (defined in docker-compose.yml) — no host dir needed.

  # Jellyfin cache dir — must be a persistent host mount or cache is lost on every
  # container recreate, forcing a full metadata/thumbnail regeneration
  if [[ -n "${SELECTED[jellyfin]+_}" ]]; then
    mkdir -p "${cfg}/jellyfin-cache"
    chown -R "${uid}:${gid}" "${cfg}/jellyfin-cache"
    success "  ${cfg}/jellyfin-cache  [${uid}:${gid}]"

    # Verify HW accel prerequisites if a method is configured
    local _jf_hw="${JELLYFIN_HW_ACCEL:-none}"
    if [[ "$_jf_hw" == "vaapi" ]]; then
      if compgen -G "/dev/dri/renderD*" >/dev/null; then
        success "  $(read -r _r _ <<< "$(_hwaccel_pick_nodes)"; echo "$_r")  [VA-API device present]"
      else
        warn "Jellyfin VA-API is configured but /dev/dri/renderD128 is missing."
        warn "Verify GPU driver is loaded: lsmod | grep -E 'i915|amdgpu|xe'"
        warn "Reconfigure via option 5 → Jellyfin hardware acceleration."
      fi
      local _jf_rgid
      _jf_rgid=$(getent group render 2>/dev/null | cut -d: -f3 || true)
      if [[ -z "$_jf_rgid" ]]; then
        warn "render group not found — VA-API /dev/dri access may be denied."
        warn "Auto-fix: sudo groupadd -r render  then redeploy Jellyfin."
      fi
    elif [[ "$_jf_hw" == "nvenc" ]]; then
      if command -v nvidia-smi &>/dev/null && nvidia-smi &>/dev/null 2>&1; then
        success "  NVIDIA GPU  [nvidia-smi OK — NVENC ready]"
      else
        warn "Jellyfin NVENC is configured but nvidia-smi reports no GPU."
        warn "Check NVIDIA driver and nvidia-container-toolkit."
        warn "Run option 5 → Jellyfin hardware acceleration for full diagnostics."
      fi
    fi

    # Jellyfin writes marker files (.jellyfin-config, .jellyfin-data, etc.) to
    # whichever directories it uses on first start. If the same host directory
    # was previously used as a different path (e.g. mounted as /data then later
    # as /config), Jellyfin's sanity check throws an unhandled exception and the
    # container crash-loops with "Expected to find only .jellyfin-config but found
    # marker for .jellyfin-data". Detect and remove conflicting markers now, before
    # the container starts, so the user gets a clear message instead of a crash loop.
    local jf_dir="${cfg}/jellyfin"
    if [[ -d "$jf_dir" ]]; then
      local conflict=false
      # A config-mount should contain .jellyfin-config, not .jellyfin-data or others
      for marker in "${jf_dir}/.jellyfin-data" "${jf_dir}/.jellyfin-metadata" "${jf_dir}/.jellyfin-plugins"; do
        if [[ -f "$marker" ]]; then
          warn "Conflicting Jellyfin marker found: ${marker}"
          rm -f "$marker"
          success "Removed conflicting marker: $(basename "$marker")"
          conflict=true
        fi
      done
      if [[ "$conflict" == "true" ]]; then
        info "Conflicting markers removed. Jellyfin will start cleanly."
        info "If Jellyfin was previously working, your config is preserved."
        info "If it still crashes, wipe the config dir:"
        info "  sudo rm -rf ${jf_dir} && sudo friendbox (option 8)"
      fi
    fi
  fi

  if [[ -n "${SELECTED[netbootxyz]+_}" ]]; then
    mkdir -p "${media}/netboot/assets"
    chown -R "${uid}:${gid}" "${media}/netboot"
  fi

  # DelugeVPN: inject a default core.conf if one doesn't exist yet.
  # MergerFS does not support fallocate() — Deluge's default pre-allocation
  # setting calls fallocate on every download start, which returns ENXIO
  # ("No such device") on MergerFS. Disabling it here prevents the error
  # before the user ever opens the Deluge web UI.
  # If core.conf already exists (user has configured Deluge), leave it alone.
  if [[ -n "${SELECTED[delugevpn]+_}" ]]; then
    local _deluge_cfg="${cfg}/delugevpn/core.conf"
    if [[ ! -f "$_deluge_cfg" ]]; then
      cat > "$_deluge_cfg" << 'DELUGEEOF'
{
  "file": 1,
  "format": 1
}{
  "pre_allocate_storage": false,
  "download_location": "/data/media/downloads",
  "move_completed": false,
  "move_completed_path": "/data/media/downloads",
  "torrentfiles_location": "/data/media/downloads",
  "autoadd_enable": false
}
DELUGEEOF
      chown "${uid}:${gid}" "$_deluge_cfg"
      chmod 600 "$_deluge_cfg"
      success "  ${_deluge_cfg}  (pre_allocate_storage disabled — MergerFS compatibility)"
    else
      info "  ${_deluge_cfg}  (exists — preserved)"
    fi
  fi

  # acme.json must be root:root 600 — Traefik v3 runs as root inside the container
  local acme="${cfg}/traefik/acme.json"
  if [[ -f "$acme" ]]; then
    chown root:root "$acme"
    chmod 600 "$acme"
    success "  ${acme}  [root:root 600]"
  fi

  echo ""
  success "✅ Provisioned ${created} container config dirs + media subdirs."
  echo -e "   ${DIM}Owner: ${uid}:${gid}${RESET}"
}

# =============================================================================
#  DNS A Record Manager
# =============================================================================

_dns_load() {
  DNS_PROVIDER="" DNS_DOMAIN=""
  DNS_CF_EMAIL="" DNS_CF_API_KEY="" DNS_CF_ZONE_ID=""
  DNS_DUCKDNS_TOKEN="" DNS_DUCKDNS_SUBDOMAIN=""
  DNS_GODADDY_KEY="" DNS_GODADDY_SECRET=""
  DNS_NAMECHEAP_USER="" DNS_NAMECHEAP_API_KEY="" DNS_NAMECHEAP_SOURCE_IP=""
  [[ -f "$DNS_STATE_FILE" ]] && source "$DNS_STATE_FILE" 2>/dev/null || true
}

_dns_save() {
  _ensure_install_dir
  # Use printf "%s" for each value so special characters ($, \, spaces) in
  # credentials are written literally and not expanded or truncated.
  # A double-quoted heredoc would expand $VAR sequences inside API keys.
  # Single-quote all values so special characters (e.g. $ in API keys/secrets)
  # are written literally and not expanded when .dns_config is sourced by bash.
  {
    printf "DNS_PROVIDER='%s'\n"          "$(_sq "$DNS_PROVIDER")"
    printf "DNS_DOMAIN='%s'\n"            "$(_sq "$DNS_DOMAIN")"
    printf "DNS_CF_EMAIL='%s'\n"          "$(_sq "$DNS_CF_EMAIL")"
    printf "DNS_CF_API_KEY='%s'\n"        "$(_sq "$DNS_CF_API_KEY")"
    printf "DNS_CF_ZONE_ID='%s'\n"        "$(_sq "$DNS_CF_ZONE_ID")"
    printf "DNS_DUCKDNS_TOKEN='%s'\n"     "$(_sq "$DNS_DUCKDNS_TOKEN")"
    printf "DNS_DUCKDNS_SUBDOMAIN='%s'\n" "$(_sq "$DNS_DUCKDNS_SUBDOMAIN")"
    printf "DNS_GODADDY_KEY='%s'\n"       "$(_sq "$DNS_GODADDY_KEY")"
    printf "DNS_GODADDY_SECRET='%s'\n"    "$(_sq "$DNS_GODADDY_SECRET")"
    printf "DNS_NAMECHEAP_USER='%s'\n"    "$(_sq "$DNS_NAMECHEAP_USER")"
    printf "DNS_NAMECHEAP_API_KEY='%s'\n" "$(_sq "$DNS_NAMECHEAP_API_KEY")"
    printf "DNS_NAMECHEAP_SOURCE_IP='%s'\n" "$(_sq "$DNS_NAMECHEAP_SOURCE_IP")"
  } > "$DNS_STATE_FILE"
  _own "$DNS_STATE_FILE"
  chmod 600 "$DNS_STATE_FILE"
}

_dns_get_public_ip() {
  local ip
  ip=$(curl -fsSL --max-time 5 https://api.ipify.org 2>/dev/null) \
    || ip=$(curl -fsSL --max-time 5 https://ifconfig.me 2>/dev/null) \
    || ip=$(curl -fsSL --max-time 5 https://icanhazip.com 2>/dev/null) \
    || { warn "Could not detect public IP."; return 1; }
  echo "$ip"
}

_dns_get_subdomains() {
  load_selected 2>/dev/null || true
  declare -A SUB_MAP=(
    [traefik]="traefik"       [portainer]="portainer"
    [plex]="plex"             [jellyfin]="jellyfin"
    [sonarr]="sonarr"         [radarr]="radarr"
    [prowlarr]="prowlarr"     [bazarr]="bazarr"
    [lidarr]="lidarr"
    [qbittorrent]="qbt"       [qbittorrentvpn]="qbtvpn"
    [delugevpn]="deluge"      [nzbget]="nzbget"
    [seerr]="seerr"   [ombi]="ombi"
    [teamspeak6]="ts6"
    [mumble]="mumble"         [ampmc]="amp"
    [netbootxyz]="netboot"    [filezilla]="filezilla"
    [heimdall]="heimdall"
    [doplarr]="doplarr"       [unifi]="unifi"
    [actual]="actual"         [wgeasy]="wg"
  )
  # Note: homeassistant and fail2ban use host networking — no subdomain routing
  local key
  for key in "${CONTAINER_ORDER[@]}"; do
    [[ -n "${SELECTED[$key]+_}" && -n "${SUB_MAP[$key]+_}" ]] && echo "${SUB_MAP[$key]}"
  done
}

_dns_show_status() {
  _dns_load
  echo ""
  echo -e "  ${BOLD}Provider :${RESET} ${DNS_PROVIDER:-${YELLOW}not configured${RESET}}"
  echo -e "  ${BOLD}Domain   :${RESET} ${DNS_DOMAIN:-${YELLOW}not configured${RESET}}"
  if [[ -n "$DNS_PROVIDER" ]]; then
    case "$DNS_PROVIDER" in
      cloudflare)
        echo -e "  ${BOLD}CF Email :${RESET} ${DNS_CF_EMAIL:-—}"
        echo -e "  ${BOLD}Zone ID  :${RESET} ${DNS_CF_ZONE_ID:-—}"
        echo -e "  ${BOLD}API Key  :${RESET} ${DNS_CF_API_KEY:+[set]}"
        ;;
      duckdns)
        echo -e "  ${BOLD}Subdomain:${RESET} ${DNS_DUCKDNS_SUBDOMAIN:-—}"
        echo -e "  ${BOLD}Token    :${RESET} ${DNS_DUCKDNS_TOKEN:+[set]}"
        ;;
      godaddy)
        echo -e "  ${BOLD}API Key  :${RESET} ${DNS_GODADDY_KEY:+[set]}"
        echo -e "  ${BOLD}Secret   :${RESET} ${DNS_GODADDY_SECRET:+[set]}"
        ;;
      namecheap)
        echo -e "  ${BOLD}Username :${RESET} ${DNS_NAMECHEAP_USER:-—}"
        echo -e "  ${BOLD}API Key  :${RESET} ${DNS_NAMECHEAP_API_KEY:+[set]}"
        echo -e "  ${BOLD}Source IP:${RESET} ${DNS_NAMECHEAP_SOURCE_IP:-—}"
        ;;
    esac
  fi
  echo ""
}

_dns_configure_cloudflare() {
  _dns_load
  echo ""
  echo -e "${BOLD}Cloudflare — DNS A Record Setup${RESET}"
  echo -e "${DIM}Credentials: dash.cloudflare.com → domain → Overview → API section${RESET}"
  echo -e "${DIM}  Press Enter to keep the value shown in [brackets].${RESET}"
  echo ""
  read -rp "Domain (e.g. example.com) [${DNS_DOMAIN:-}]: " input
  DNS_DOMAIN="${input:-${DNS_DOMAIN:-}}"
  [[ -z "$DNS_DOMAIN" ]] && { warn "Domain required."; return; }
  read -rp "Cloudflare account email [${DNS_CF_EMAIL:-}]: " input
  DNS_CF_EMAIL="${input:-${DNS_CF_EMAIL:-}}"
  read -srp "Global API Key or API Token (press Enter to keep existing): " input; echo ""
  if [[ -n "$input" ]]; then
    DNS_CF_API_KEY="$input"
  elif [[ -z "${DNS_CF_API_KEY:-}" ]]; then
    warn "API key required."; return
  else
    info "API key unchanged."
  fi

  echo ""
  info "Looking up Zone ID for ${DNS_DOMAIN}..."
  local zone_resp zone_id
  zone_resp=$(curl -fsSL --max-time 10 \
    -H "X-Auth-Email: ${DNS_CF_EMAIL}" \
    -H "X-Auth-Key: ${DNS_CF_API_KEY}" \
    -H "Content-Type: application/json" \
    "https://api.cloudflare.com/client/v4/zones?name=${DNS_DOMAIN}&status=active" 2>/dev/null) || zone_resp=""
  zone_id=$(echo "$zone_resp" | grep -o '"id":"[^"]*"' | head -1 | cut -d'"' -f4)

  if [[ -n "$zone_id" ]]; then
    success "Zone ID found: ${zone_id}"
    DNS_CF_ZONE_ID="$zone_id"
  else
    warn "Could not auto-detect Zone ID."
    read -rp "Enter Zone ID manually (press Enter to keep existing) [${DNS_CF_ZONE_ID:-}]: " input
    DNS_CF_ZONE_ID="${input:-${DNS_CF_ZONE_ID:-}}"
  fi
  DNS_PROVIDER="cloudflare"
  _dns_save
  success "Cloudflare config saved."
}

_dns_update_cloudflare() {
  # Optional first arg: pre-fetched public IP (avoids a redundant detection call
  # when invoked from _dns_update_now, which already fetched the IP once).
  local ip="${1:-}"
  _dns_load
  [[ -z "$DNS_CF_API_KEY" || -z "$DNS_CF_ZONE_ID" || -z "$DNS_DOMAIN" ]] \
    && { error "Cloudflare not fully configured."; return 1; }
  [[ -z "$ip" ]] && { ip=$(_dns_get_public_ip) || return 1; }
  info "Public IP: ${ip}"

  local subdomains=()
  while IFS= read -r sub; do subdomains+=("$sub"); done < <(_dns_get_subdomains)
  subdomains+=("@")

  # Fetch all existing A records for the zone in a single API call, then look
  # up record IDs in memory — avoids one GET per subdomain (was ~2N curl calls,
  # now N+1).
  local existing_json
  existing_json=$(curl -fsSL --max-time 15 \
    -H "X-Auth-Email: ${DNS_CF_EMAIL}" -H "X-Auth-Key: ${DNS_CF_API_KEY}" \
    -H "Content-Type: application/json" \
    "https://api.cloudflare.com/client/v4/zones/${DNS_CF_ZONE_ID}/dns_records?type=A&per_page=100" \
    2>/dev/null) || existing_json=""

  local updated=0 failed=0 sub name existing_id payload result
  for sub in "${subdomains[@]}"; do
    [[ "$sub" == "@" ]] && name="${DNS_DOMAIN}" || name="${sub}.${DNS_DOMAIN}"
    # Extract the record ID for this name from the bulk response
    existing_id=$(printf '%s' "$existing_json" \
      | grep -o "\"id\":\"[^\"]*\"[^}]*\"name\":\"${name}\"" \
      | grep -o '"id":"[^"]*"' | head -1 | cut -d'"' -f4)
    # Also try the reverse field order that the CF API sometimes returns
    if [[ -z "$existing_id" ]]; then
      existing_id=$(printf '%s' "$existing_json" \
        | grep -o "\"name\":\"${name}\"[^}]*\"id\":\"[^\"]*\"" \
        | grep -o '"id":"[^"]*"' | head -1 | cut -d'"' -f4)
    fi
    payload="{\"type\":\"A\",\"name\":\"${name}\",\"content\":\"${ip}\",\"ttl\":120,\"proxied\":false}"
    if [[ -n "$existing_id" ]]; then
      result=$(curl -fsSL --max-time 10 -X PUT \
        -H "X-Auth-Email: ${DNS_CF_EMAIL}" -H "X-Auth-Key: ${DNS_CF_API_KEY}" \
        -H "Content-Type: application/json" --data "$payload" \
        "https://api.cloudflare.com/client/v4/zones/${DNS_CF_ZONE_ID}/dns_records/${existing_id}" 2>/dev/null)
    else
      result=$(curl -fsSL --max-time 10 -X POST \
        -H "X-Auth-Email: ${DNS_CF_EMAIL}" -H "X-Auth-Key: ${DNS_CF_API_KEY}" \
        -H "Content-Type: application/json" --data "$payload" \
        "https://api.cloudflare.com/client/v4/zones/${DNS_CF_ZONE_ID}/dns_records" 2>/dev/null)
    fi
    if echo "$result" | grep -q '"success":true'; then
      success "  ${name} → ${ip}"; updated=$((updated + 1))
    else
      warn "  Failed: ${name}"; failed=$((failed + 1))
    fi
  done
  echo ""
  success "Cloudflare: ${updated} records set, ${failed} failed."
}

_dns_configure_duckdns() {
  _dns_load
  echo ""
  echo -e "${BOLD}DuckDNS — DNS Update Setup${RESET}"
  echo -e "${DIM}Free dynamic DNS — token at duckdns.org/account${RESET}"
  echo -e "${DIM}  Press Enter to keep the value shown in [brackets].${RESET}"
  echo ""
  read -rp "DuckDNS subdomain prefix (e.g. 'myhome') [${DNS_DUCKDNS_SUBDOMAIN:-}]: " input
  DNS_DUCKDNS_SUBDOMAIN="${input:-${DNS_DUCKDNS_SUBDOMAIN:-}}"
  [[ -z "$DNS_DUCKDNS_SUBDOMAIN" ]] && { warn "Subdomain required."; return; }
  DNS_DOMAIN="${DNS_DUCKDNS_SUBDOMAIN}.duckdns.org"
  read -srp "DuckDNS token (press Enter to keep existing): " input; echo ""
  if [[ -n "$input" ]]; then
    DNS_DUCKDNS_TOKEN="$input"
  elif [[ -z "${DNS_DUCKDNS_TOKEN:-}" ]]; then
    warn "Token required."; return
  else
    info "Token unchanged."
  fi
  DNS_PROVIDER="duckdns"
  _dns_save
  success "DuckDNS config saved. Domain: ${DNS_DOMAIN}"
}

_dns_update_duckdns() {
  local ip="${1:-}"
  _dns_load
  [[ -z "$DNS_DUCKDNS_TOKEN" || -z "$DNS_DUCKDNS_SUBDOMAIN" ]] \
    && { error "DuckDNS not fully configured."; return 1; }
  [[ -z "$ip" ]] && { ip=$(_dns_get_public_ip) || return 1; }
  info "Public IP: ${ip}"
  local result
  result=$(curl -fsSL --max-time 10 \
    "https://www.duckdns.org/update?domains=${DNS_DUCKDNS_SUBDOMAIN}&token=${DNS_DUCKDNS_TOKEN}&ip=${ip}" 2>/dev/null)
  if [[ "$result" == "OK" ]]; then
    success "DuckDNS updated: ${DNS_DUCKDNS_SUBDOMAIN}.duckdns.org → ${ip}"
    warn "DuckDNS supports one hostname — use Traefik routing for multiple services."
  else
    error "DuckDNS update failed: ${result}"
  fi
}

_dns_configure_godaddy() {
  _dns_load
  echo ""
  echo -e "${BOLD}GoDaddy — DNS A Record Setup${RESET}"
  echo -e "${DIM}API keys: developer.godaddy.com → API Keys (use Production, not OTE)${RESET}"
  echo -e "${DIM}  Press Enter to keep the value shown in [brackets].${RESET}"
  echo ""
  read -rp "Domain (e.g. example.com) [${DNS_DOMAIN:-}]: " input
  DNS_DOMAIN="${input:-${DNS_DOMAIN:-}}"
  [[ -z "$DNS_DOMAIN" ]] && { warn "Domain required."; return; }
  read -rp "GoDaddy API Key [${DNS_GODADDY_KEY:-}]: " input
  DNS_GODADDY_KEY="${input:-${DNS_GODADDY_KEY:-}}"
  read -srp "GoDaddy API Secret (press Enter to keep existing): " input; echo ""
  if [[ -n "$input" ]]; then
    DNS_GODADDY_SECRET="$input"
  elif [[ -z "${DNS_GODADDY_SECRET:-}" ]]; then
    warn "Key and secret required."; return
  else
    info "API secret unchanged."
  fi
  [[ -z "$DNS_GODADDY_KEY" ]] && { warn "API key required."; return; }
  DNS_PROVIDER="godaddy"
  _dns_save
  success "GoDaddy config saved."
}

_dns_update_godaddy() {
  local ip="${1:-}"
  _dns_load
  [[ -z "$DNS_GODADDY_KEY" || -z "$DNS_GODADDY_SECRET" || -z "$DNS_DOMAIN" ]] \
    && { error "GoDaddy not fully configured."; return 1; }
  [[ -z "$ip" ]] && { ip=$(_dns_get_public_ip) || return 1; }
  info "Public IP: ${ip}"
  local subdomains=()
  while IFS= read -r sub; do subdomains+=("$sub"); done < <(_dns_get_subdomains)
  subdomains+=("@")
  local updated=0 failed=0 payload auth sub http_code label
  payload="[{\"data\":\"${ip}\",\"ttl\":600}]"
  auth="sso-key ${DNS_GODADDY_KEY}:${DNS_GODADDY_SECRET}"
  for sub in "${subdomains[@]}"; do
    http_code=$(curl -fsSL --max-time 10 -o /dev/null -w "%{http_code}" -X PUT \
      -H "Authorization: ${auth}" -H "Content-Type: application/json" \
      --data "$payload" \
      "https://api.godaddy.com/v1/domains/${DNS_DOMAIN}/records/A/${sub}" 2>/dev/null) || http_code="000"
    [[ "$sub" == "@" ]] && label="${DNS_DOMAIN}" || label="${sub}.${DNS_DOMAIN}"
    if [[ "$http_code" == "200" ]]; then
      success "  ${label} → ${ip}"; updated=$((updated + 1))
    else
      warn "  Failed: ${label} (HTTP ${http_code})"; failed=$((failed + 1))
    fi
  done
  echo ""
  success "GoDaddy: ${updated} records set, ${failed} failed."
}

_dns_configure_namecheap() {
  _dns_load
  echo ""
  echo -e "${BOLD}Namecheap — Dynamic DNS Setup${RESET}"
  echo -e "${DIM}Enable Dynamic DNS: Domain List → Manage → Advanced DNS${RESET}"
  echo -e "${DIM}⚠ Namecheap DDNS updates one host at a time via their Dynamic DNS endpoint.${RESET}"
  echo -e "${DIM}  Press Enter to keep the value shown in [brackets].${RESET}"
  echo ""
  read -rp "Namecheap username [${DNS_NAMECHEAP_USER:-}]: " input
  DNS_NAMECHEAP_USER="${input:-${DNS_NAMECHEAP_USER:-}}"
  read -rp "Domain (e.g. example.com) [${DNS_DOMAIN:-}]: " input
  DNS_DOMAIN="${input:-${DNS_DOMAIN:-}}"
  [[ -z "$DNS_DOMAIN" ]] && { warn "Domain required."; return; }
  read -srp "Dynamic DNS Password (press Enter to keep existing): " input; echo ""
  if [[ -n "$input" ]]; then
    DNS_NAMECHEAP_API_KEY="$input"
  elif [[ -z "${DNS_NAMECHEAP_API_KEY:-}" ]]; then
    warn "Password required."; return
  else
    info "Password unchanged."
  fi
  info "Detecting public IP..."
  local pub_ip; pub_ip=$(_dns_get_public_ip 2>/dev/null) || pub_ip=""
  read -rp "Whitelisted public IP (press Enter to use detected) [${DNS_NAMECHEAP_SOURCE_IP:-${pub_ip}}]: " input
  DNS_NAMECHEAP_SOURCE_IP="${input:-${DNS_NAMECHEAP_SOURCE_IP:-${pub_ip}}}"
  DNS_PROVIDER="namecheap"
  _dns_save
  success "Namecheap config saved."
}

_dns_update_namecheap() {
  local ip="${1:-}"
  _dns_load
  [[ -z "$DNS_NAMECHEAP_API_KEY" || -z "$DNS_DOMAIN" ]] \
    && { error "Namecheap not fully configured."; return 1; }
  [[ -z "$ip" ]] && { ip=$(_dns_get_public_ip) || return 1; }
  info "Public IP: ${ip}"
  local tld="${DNS_DOMAIN##*.}"
  local sld="${DNS_DOMAIN%.*}"
  local subdomains=()
  while IFS= read -r sub; do subdomains+=("$sub"); done < <(_dns_get_subdomains)
  subdomains+=("@")
  local updated=0 failed=0 sub result label err
  for sub in "${subdomains[@]}"; do
    result=$(curl -fsSL --max-time 10 \
      "https://dynamicdns.park-your-domain.com/update?host=${sub}&domain=${sld}.${tld}&password=${DNS_NAMECHEAP_API_KEY}&ip=${ip}" 2>/dev/null)
    [[ "$sub" == "@" ]] && label="${DNS_DOMAIN}" || label="${sub}.${DNS_DOMAIN}"
    if echo "$result" | grep -q "<ErrCount>0<"; then
      success "  ${label} → ${ip}"; updated=$((updated + 1))
    else
      err=$(echo "$result" | grep -o '<Err1>[^<]*</Err1>' | sed 's/<[^>]*>//g')
      warn "  Failed: ${label} ${err:+(${err})}"; failed=$((failed + 1))
    fi
  done
  echo ""
  success "Namecheap: ${updated} records set, ${failed} failed."
}

_dns_verify_propagation() {
  # After a DNS update, confirm the record is visible from a public resolver.
  # Tries 3 times with 10s gaps before giving up gracefully.
  # Optional first arg: pre-fetched public IP — avoids a redundant detection
  # call when invoked from _dns_update_now, which already has the IP.
  local expected_ip="${1:-}"
  _dns_load
  [[ -f "$ENV_FILE" ]] && source "$ENV_FILE" 2>/dev/null || true
  local domain="${DNS_DOMAIN:-${DOMAIN:-}}"
  [[ -z "$domain" ]] && return 0

  if [[ -z "$expected_ip" ]]; then
    expected_ip=$(_dns_get_public_ip 2>/dev/null) \
      || { info "Could not detect public IP — skipping propagation check."; return 0; }
  fi

  command -v dig &>/dev/null \
    || { info "dig not found — skipping propagation check (install dnsutils to enable)."; return 0; }

  # Also check a representative subdomain — subdomains propagate independently
  # of the root, so a passing root check doesn't guarantee subdomains are live.
  # load_selected must be called in the parent shell (not inside a subshell) so
  # that SELECTED is populated before _dns_get_subdomains reads it.
  load_selected 2>/dev/null || true
  local sample_sub sample_domain=""
  sample_sub=$(_dns_get_subdomains 2>/dev/null | head -1 || true)
  [[ -n "$sample_sub" ]] && sample_domain="${sample_sub}.${domain}"

  echo ""
  info "Verifying DNS propagation via 1.1.1.1..."
  local attempt resolved sub_resolved
  for attempt in 1 2 3; do
    resolved=$(dig +short "${domain}" A @1.1.1.1 2>/dev/null | head -1)
    [[ -n "$sample_domain" ]] &&       sub_resolved=$(dig +short "${sample_domain}" A @1.1.1.1 2>/dev/null | head -1)

    local root_ok=false sub_ok=false
    [[ "$resolved" == "$expected_ip" ]] && root_ok=true
    [[ -z "$sample_domain" || "$sub_resolved" == "$expected_ip" ]] && sub_ok=true

    if [[ "$root_ok" == "true" && "$sub_ok" == "true" ]]; then
      success "DNS propagated ✔  ${domain} → ${resolved}"
      [[ -n "$sample_domain" ]] &&         success "DNS propagated ✔  ${sample_domain} → ${sub_resolved}"
      return 0
    fi

    if [[ $attempt -lt 3 ]]; then
      [[ "$root_ok" == "false" ]] &&         info "  ${domain}: not yet visible (got '${resolved:-no record}') — waiting 10s... (${attempt}/3)"
      [[ -n "$sample_domain" && "$sub_ok" == "false" ]] &&         info "  ${sample_domain}: not yet visible (got '${sub_resolved:-no record}')"
      sleep 10
    fi
  done
  warn "DNS not fully propagated at 1.1.1.1 after 3 checks."
  [[ "$root_ok" == "false" ]] &&     warn "  ${domain}: expected ${expected_ip}, got '${resolved:-no record}'"
  [[ -n "$sample_domain" && "$sub_ok" == "false" ]] &&     warn "  ${sample_domain}: expected ${expected_ip}, got '${sub_resolved:-no record}'"
  warn "  Propagation can take a few minutes — Traefik will retry cert issuance automatically."
}

_dns_update_now() {
  _dns_load
  [[ -z "$DNS_PROVIDER" ]] && { error "No DNS provider configured."; return 1; }
  # Fetch the public IP once here and pass it to the provider function.
  # Each provider would otherwise make up to 3 sequential curl calls independently
  # (up to 15s). Fetching once avoids the redundant detection when called from
  # the interactive menu where the IP is already known from session startup.
  local _ip
  _ip=$(_dns_get_public_ip) || return 1
  case "$DNS_PROVIDER" in
    cloudflare) _dns_update_cloudflare "$_ip" ;;
    duckdns)    _dns_update_duckdns    "$_ip" ;;
    godaddy)    _dns_update_godaddy    "$_ip" ;;
    namecheap)  _dns_update_namecheap  "$_ip" ;;
    *)          error "Unknown provider: ${DNS_PROVIDER}" ;;
  esac
  # Pass the already-fetched IP so _dns_verify_propagation skips its own fetch.
  _dns_verify_propagation "$_ip"
}

_dns_show_subdomains() {
  _dns_load
  [[ -f "$ENV_FILE" ]] && source "$ENV_FILE" 2>/dev/null || true
  local d="${DNS_DOMAIN:-${DOMAIN:-yourdomain.com}}"
  echo ""
  echo -e "${BOLD}A Records that will be created/updated${RESET}"
  echo "─────────────────────────────────────────"
  echo -e "  ${GREEN}@${RESET}  ${d}  (root)"
  local sub
  while IFS= read -r sub; do
    echo -e "  ${GREEN}✔${RESET}  ${sub}.${d}"
  done < <(_dns_get_subdomains)
  echo "─────────────────────────────────────────"
  echo -e "  ${DIM}All records point to your current public IP.${RESET}"
  echo ""
}

_dns_install_cron() {
  local cron_script="/usr/local/bin/friendbox-dns-update"
  cat > "$cron_script" <<'CRONEOF'
#!/usr/bin/env bash
# Friendbox automatic DNS updater — managed by friendbox
INSTALL_DIR="/opt/friendbox"
# Load DNS state — provider and credentials saved by the DNS manager
source "${INSTALL_DIR}/.dns_config" 2>/dev/null || exit 0
# Also source .env as fallback — CF credentials are written there by the
# Traefik ACME provider config and may not be in .dns_config on all installs.
source "${INSTALL_DIR}/.env" 2>/dev/null || true
[[ -z "$DNS_PROVIDER" ]] && exit 0

IP=$(curl -fsSL --max-time 5 https://api.ipify.org 2>/dev/null) \
  || IP=$(curl -fsSL --max-time 5 https://ifconfig.me 2>/dev/null) \
  || IP=$(curl -fsSL --max-time 5 https://icanhazip.com 2>/dev/null) \
  || exit 1
CACHE_FILE="/tmp/.friendbox_dns_ip"
LAST_IP=$(cat "$CACHE_FILE" 2>/dev/null || true)
[[ "$IP" == "$LAST_IP" ]] && exit 0

_ok=false
case "$DNS_PROVIDER" in
  duckdns)
    _result=$(curl -fsSL --max-time 10 \
      "https://www.duckdns.org/update?domains=${DNS_DUCKDNS_SUBDOMAIN}&token=${DNS_DUCKDNS_TOKEN}&ip=${IP}" 2>/dev/null)
    [[ "$_result" == "OK" ]] && _ok=true
    ;;
  cloudflare)
    # Prefer .dns_config credentials; fall back to .env (CF_DNS_API_TOKEN / CF_API_EMAIL)
    _cf_key="${DNS_CF_API_KEY:-${CF_DNS_API_TOKEN:-}}"
    _cf_zone="${DNS_CF_ZONE_ID:-}"
    if [[ -n "$_cf_key" && -n "$_cf_zone" ]]; then
      /usr/local/bin/friendbox --dns-update >/dev/null 2>&1 && _ok=true || true
    fi
    ;;
  godaddy|namecheap)
    /usr/local/bin/friendbox --dns-update >/dev/null 2>&1 && _ok=true || true
    ;;
esac
# Only cache the IP on confirmed success — a failed update must retry next run
[[ "$_ok" == "true" ]] && echo "$IP" > "$CACHE_FILE"
CRONEOF
  chmod +x "$cron_script"
  local cron_file="/etc/cron.d/friendbox-dns"
  echo "*/5 * * * * root ${cron_script} >> /var/log/friendbox-dns.log 2>&1" > "$cron_file"
  chmod 644 "$cron_file"
  # /etc/cron.d is only read if the cron daemon exists and runs. It is not part
  # of minimal/cloud Ubuntu images (it is "standard" priority, not "required").
  if ! systemctl is-active --quiet cron 2>/dev/null; then
    info "cron is not running — installing/starting it so DNS auto-update can run..."
    if apt-get install -y cron >/dev/null 2>&1 && systemctl enable --now cron >/dev/null 2>&1; then
      success "cron service active."
    else
      warn "Could not start cron — DNS auto-update will not run until it is installed:"
      warn "  sudo apt install cron && sudo systemctl enable --now cron"
    fi
  fi

  # Install logrotate config so the cron log doesn't grow unbounded
  cat > /etc/logrotate.d/friendbox-dns << 'LREOF'
/var/log/friendbox-dns.log {
  weekly
  rotate 4
  compress
  missingok
  notifempty
  create 0644 root root
}
LREOF

  success "Cron job installed: ${cron_file}"
  success "Log rotation installed: /etc/logrotate.d/friendbox-dns"
  info "DNS checked/updated every 5 minutes. Logs: /var/log/friendbox-dns.log"
}

_dns_remove_cron() {
  local cron_file="/etc/cron.d/friendbox-dns"
  local cron_script="/usr/local/bin/friendbox-dns-update"
  local logrotate_file="/etc/logrotate.d/friendbox-dns"
  if [[ -f "$cron_file" ]]; then
    rm -f "$cron_file"
    success "Cron job removed."
    [[ -f "$cron_script"    ]] && rm -f "$cron_script"    && info "  Removed: ${cron_script}"
    [[ -f "$logrotate_file" ]] && rm -f "$logrotate_file" && info "  Removed: ${logrotate_file}"
  else
    warn "No cron job found."
  fi
}

_dns_srv_cloudflare() {
  # SRV record manager for Cloudflare.
  # SRV records are defined by RFC 2782 — service names MUST begin with an
  # underscore (e.g. _ts3, _minecraft). All known records are hardcoded with
  # correct service names, protocols, and ports. There is no freeform entry.
  # Records point to a hostname (target), not an IP — they never need updating
  # when your WAN IP changes. Create once; delete only if decommissioning.
  _dns_load
  if [[ "${DNS_PROVIDER:-}" != "cloudflare" ]]; then
    echo ""
    warn "SRV record management requires Cloudflare as your DNS provider."
    warn "Configure Cloudflare first via option 1 in the DNS manager."
    pause
    return 0
  fi
  if [[ -z "$DNS_CF_API_KEY" || -z "$DNS_CF_ZONE_ID" || -z "$DNS_DOMAIN" ]]; then
    echo ""
    error "Cloudflare credentials incomplete — API key, Zone ID, or domain is missing."
    error "Re-run option 1 (Cloudflare) in the DNS manager to complete setup."
    pause
    return 1
  fi
  load_selected 2>/dev/null || true

  # ── Helper: Cloudflare auth headers (reused throughout) ─────────────────────
  local _cf_h1="X-Auth-Email: ${DNS_CF_EMAIL}"
  local _cf_h2="X-Auth-Key: ${DNS_CF_API_KEY}"
  local _cf_ct="Content-Type: application/json"
  local _cf_api="https://api.cloudflare.com/client/v4/zones/${DNS_CF_ZONE_ID}/dns_records"

  # ── Helper: fetch all current SRV records from Cloudflare ───────────────────
  _srv_fetch_existing() {
    curl -fsSL --max-time 10 \
      -H "$_cf_h1" -H "$_cf_h2" -H "$_cf_ct" \
      "${_cf_api}?type=SRV&per_page=100" 2>/dev/null
  }

  # ── Helper: create or replace a single SRV record ───────────────────────────
  # Args: service proto priority weight port target
  # All service and proto values are hardcoded with required leading underscores.
  # e.g.: _srv_upsert "_ts3" "_udp" 1 1 9987 "teamspeak.example.com"
  _srv_upsert() {
    local svc="$1" proto="$2" pri="$3" wt="$4" port="$5" target="$6"
    # Full DNS record name: _ts3._udp.cooldog.club
    local record_name="${svc}.${proto}.${DNS_DOMAIN}"

    # Check for existing record by matching name
    local existing_json existing_id
    existing_json=$(_srv_fetch_existing)
    existing_id=$(echo "$existing_json" \
      | python3 -c "
import json,sys
data=json.load(sys.stdin)
for r in data.get('result',[]):
    if r.get('name','').lower() == '${record_name}'.lower():
        print(r['id']); break
" 2>/dev/null || true)

    # Modern Cloudflare API format (2024+):
    # - "name" is a top-level field set to the full record name (_svc._proto.domain)
    # - "data" contains only priority, weight, port, target
    # - service, proto, and name are NOT inside data{} (deprecated, removed from API)
    local payload
    payload=$(printf '{"type":"SRV","name":"%s","data":{"priority":%d,"weight":%d,"port":%d,"target":"%s"}}' \
      "$record_name" "$pri" "$wt" "$port" "$target")

    local result
    if [[ -n "$existing_id" ]]; then
      result=$(curl -fsSL --max-time 10 -X PUT \
        -H "$_cf_h1" -H "$_cf_h2" -H "$_cf_ct" \
        --data "$payload" \
        "${_cf_api}/${existing_id}" 2>/dev/null)
    else
      result=$(curl -fsSL --max-time 10 -X POST \
        -H "$_cf_h1" -H "$_cf_h2" -H "$_cf_ct" \
        --data "$payload" \
        "${_cf_api}" 2>/dev/null)
    fi

    if echo "$result" | grep -q '"success":true'; then
      [[ -n "$existing_id" ]] \
        && success "  Updated: ${record_name} → ${target}:${port}" \
        || success "  Created: ${record_name} → ${target}:${port}"
      return 0
    else
      local err
      err=$(echo "$result" | python3 -c \
        "import json,sys; d=json.load(sys.stdin); print(d.get('errors',[{}])[0].get('message','unknown'))" \
        2>/dev/null || echo "unknown error")
      warn "  Failed: ${record_name} — ${err}"
      return 1
    fi
  }

  # ── Helper: delete a SRV record by ID ───────────────────────────────────────
  _srv_delete_by_id() {
    local del_id="$1" del_name="$2"
    local result
    result=$(curl -fsSL --max-time 10 -X DELETE \
      -H "$_cf_h1" -H "$_cf_h2" -H "$_cf_ct" \
      "${_cf_api}/${del_id}" 2>/dev/null)
    if echo "$result" | grep -q '"success":true'; then
      success "  Deleted: ${del_name}"
    else
      warn "  Failed to delete: ${del_name}"
    fi
  }

  # ── Catalogue of all known SRV records (RFC 2782 compliant) ─────────────────
  # Format: "service|proto|port|target_subdomain|label"
  # service and proto MUST begin with _ per RFC 2782 — hardcoded here, no user input.
  declare -a _KNOWN_SRV=()
  [[ -n "${SELECTED[teamspeak6]+_}" ]] && \
    _KNOWN_SRV+=("_ts3|_udp|9987|teamspeak|TeamSpeak 6")
  [[ -n "${SELECTED[ampmc]+_}" ]] && \
    _KNOWN_SRV+=("_minecraft|_tcp|25565|mc|Minecraft (AMP)")
  [[ -n "${SELECTED[mumble]+_}" ]] && \
    _KNOWN_SRV+=("_mumble|_tcp|64738|mumble|Mumble")

  while true; do
    clear
    echo -e "${BOLD}${CYAN}"
    echo "╔══════════════════════════════════════════════════════════╗"
    echo "║           🗂  Cloudflare SRV Record Manager              ║"
    echo "╚══════════════════════════════════════════════════════════╝"
    echo -e "${RESET}"
    echo -e "  ${DIM}Domain: ${DNS_DOMAIN}${RESET}"
    echo -e "  ${DIM}SRV service names follow RFC 2782 — all use required leading underscores.${RESET}"
    echo ""

    # ── Show existing SRV records live from Cloudflare ───────────────────────
    echo -e "  ${BOLD}Current SRV records in Cloudflare:${RESET}"
    echo "  ──────────────────────────────────────────────────────────"
    local existing_json
    existing_json=$(_srv_fetch_existing)
    local srv_count
    srv_count=$(echo "$existing_json" \
      | python3 -c "
import json,sys
data=json.load(sys.stdin)
recs=[r for r in data.get('result',[]) if r.get('type')=='SRV']
print(len(recs))
for r in recs:
    d=r.get('data',{})
    print(r['id']+'|'+r.get('name','?')+'|'+str(d.get('port','?'))+'|'+d.get('target','?'))
" 2>/dev/null || echo "0")

    local _first_line=true
    local _has_records=false
    while IFS= read -r _line; do
      if [[ "$_first_line" == "true" ]]; then
        _first_line=false
        [[ "$_line" -gt 0 ]] 2>/dev/null && _has_records=true || true
        continue
      fi
      _has_records=true
      local _id _name _port _target
      IFS='|' read -r _id _name _port _target <<< "$_line"
      printf "  ${GREEN}✔${RESET}  %-36s port %-6s → %s\n" "$_name" "$_port" "$_target"
    done <<< "$srv_count"

    if [[ "$_has_records" == "false" ]]; then
      echo -e "  ${DIM}  No SRV records found.${RESET}"
    fi
    echo "  ──────────────────────────────────────────────────────────"
    echo ""

    # ── Menu ────────────────────────────────────────────────────────────────
    local _opt=1
    declare -A _OPT_MAP=()

    if [[ ${#_KNOWN_SRV[@]} -gt 0 ]]; then
      echo -e "  ${BOLD}── Create / Update (based on your selected containers) ─────${RESET}"
      local _entry
      for _entry in "${_KNOWN_SRV[@]}"; do
        local _svc _proto _port _sub _label
        IFS='|' read -r _svc _proto _port _sub _label <<< "$_entry"
        local _target="${_sub}.${DNS_DOMAIN}"
        printf "  %2d) %-18s  %s → %s:%s\n" \
          "$_opt" "$_label" "${_svc}.${_proto}.${DNS_DOMAIN}" "$_target" "$_port"
        _OPT_MAP[$_opt]="create|${_svc}|${_proto}|${_port}|${_target}"
        _opt=$((_opt + 1))
      done
      echo ""
      printf "  %2d) Create ALL of the above at once\n" "$_opt"
      _OPT_MAP[$_opt]="all"
      _opt=$((_opt + 1))
      echo ""
    else
      echo -e "  ${DIM}  No containers with known SRV records are currently selected.${RESET}"
      echo -e "  ${DIM}  Select TeamSpeak, AMP (Minecraft), or Mumble (main menu → option 2).${RESET}"
      echo ""
    fi

    if [[ "$_has_records" == "true" ]]; then
      echo -e "  ${BOLD}── Remove ──────────────────────────────────────────────────${RESET}"
      printf "  %2d) Delete a SRV record\n" "$_opt"
      _OPT_MAP[$_opt]="delete"
      _opt=$((_opt + 1))
      echo ""
    fi

    echo "   q) Back"
    echo ""
    read -rp "  Choice: " _sel

    case "${_sel}" in
      q|Q) return 0 ;;
    esac

    local _action="${_OPT_MAP[$_sel]:-}"
    if [[ -z "$_action" ]]; then
      warn "Invalid choice."; sleep 1; continue
    fi

    case "${_action%%|*}" in

      create)
        local _svc _proto _port _target
        IFS='|' read -r _ _svc _proto _port _target <<< "$_action"
        echo ""
        info "Creating SRV record: ${_svc}.${_proto}.${DNS_DOMAIN} → ${_target}:${_port}"
        _srv_upsert "$_svc" "$_proto" 1 1 "$_port" "$_target" || true
        pause
        ;;

      delete)
        echo ""
        echo -e "${BOLD}Delete SRV Record${RESET}"
        echo ""
        # Re-fetch and build numbered list
        local _del_json _del_lines=() _dl
        _del_json=$(_srv_fetch_existing)
        while IFS= read -r _dl; do
          [[ -n "$_dl" ]] && _del_lines+=("$_dl")
        done < <(echo "$_del_json" \
          | python3 -c "
import json,sys
data=json.load(sys.stdin)
for r in data.get('result',[]):
    if r.get('type')=='SRV':
        d=r.get('data',{})
        print(r['id']+'|'+r.get('name','?')+'|'+str(d.get('port','?'))+'|'+d.get('target','?'))
" 2>/dev/null || true)

        if [[ ${#_del_lines[@]} -eq 0 ]]; then
          warn "No SRV records found to delete."; pause; continue
        fi

        local _di
        for _di in "${!_del_lines[@]}"; do
          local _did _dname _dport _dtgt
          IFS='|' read -r _did _dname _dport _dtgt <<< "${_del_lines[$_di]}"
          printf "  %2d) %-36s port %-6s → %s\n" \
            "$((_di+1))" "$_dname" "$_dport" "$_dtgt"
        done
        echo ""
        read -rp "  Select record to delete (or Enter to cancel): " _dsel
        [[ -z "$_dsel" ]] && continue
        if ! [[ "$_dsel" =~ ^[0-9]+$ ]] || (( _dsel < 1 || _dsel > ${#_del_lines[@]} )); then
          warn "Invalid selection."; pause; continue
        fi
        local _chosen="${_del_lines[$((_dsel-1))]}"
        local _cid _cname
        IFS='|' read -r _cid _cname _ _ <<< "$_chosen"
        read -rp "  Delete ${_cname}? [y/N] " _dyn
        if [[ "$_dyn" =~ ^[Yy]$ ]]; then
          _srv_delete_by_id "$_cid" "$_cname"
        else
          info "Aborted."
        fi
        pause
        ;;

      all)
        echo ""
        if [[ ${#_KNOWN_SRV[@]} -eq 0 ]]; then
          warn "No containers with known SRV records are selected."
          warn "Select TeamSpeak, AMP (Minecraft), or Mumble first (main menu → option 2)."
          pause; continue
        fi
        info "Creating all suggested SRV records..."
        echo ""
        local _ae
        for _ae in "${_KNOWN_SRV[@]}"; do
          local _asvc _aproto _aport _asub _alabel
          IFS='|' read -r _asvc _aproto _aport _asub _alabel <<< "$_ae"
          _srv_upsert "$_asvc" "$_aproto" 1 1 "$_aport" "${_asub}.${DNS_DOMAIN}" || true
        done
        pause
        ;;

    esac
  done
}

configure_dns() {
  # Fetch the public IP once before entering the menu loop.
  # _dns_get_public_ip makes up to 3 sequential curl calls (max 15s total) —
  # calling it on every render iteration causes the menu to hang for several
  # seconds each time the loop restarts. Fetch once, reuse for the session.
  local _dns_cached_ip
  echo -e "  ${DIM}Detecting public IP...${RESET}"
  _dns_cached_ip=$(_dns_get_public_ip 2>/dev/null) || _dns_cached_ip="unknown"

  # Load DNS credentials once before the loop. Sub-functions (_dns_configure_*)
  # call _dns_save when they write new credentials, and they call _dns_load
  # themselves at the top. Re-calling _dns_load on every loop iteration is
  # redundant — it re-sources the same file that was just written.
  _dns_load

  while true; do
    clear
    echo -e "${BOLD}${CYAN}"
    echo "╔══════════════════════════════════════════════════════════╗"
    echo "║               🌐  DNS Record Manager                    ║"
    echo "╚══════════════════════════════════════════════════════════╝"
    echo -e "${RESET}"
    _dns_show_status
    echo -e "  ${DIM}Current public IP: ${_dns_cached_ip}${RESET}"
    echo ""
    echo "  ── Configure Provider ───────────────────────────────────"
    echo "  1) Cloudflare"
    echo "  2) DuckDNS"
    echo "  3) GoDaddy"
    echo "  4) Namecheap"
    echo ""
    echo "  ── A Records ────────────────────────────────────────────"
    echo "  5) Update DNS now (push current IP to all A records)"
    echo "  6) Show subdomains that will be managed"
    echo "  7) Install auto-update cron job (every 5 minutes)"
    echo "  8) Remove auto-update cron job"
    echo ""
    echo "  ── SRV Records (Cloudflare only) ────────────────────────"
    echo "  9) Manage SRV records (TeamSpeak, Minecraft, Mumble...)"
    echo ""
    echo "  10) Back to main menu"
    echo ""
    read -rp "  Choice: " choice
    case "$choice" in
      1) _dns_configure_cloudflare || true; pause ;;
      2) _dns_configure_duckdns    || true; pause ;;
      3) _dns_configure_godaddy    || true; pause ;;
      4) _dns_configure_namecheap  || true; pause ;;
      5) _dns_update_now           || true; pause ;;
      6) _dns_show_subdomains      || true; pause ;;
      7) _dns_install_cron         || true; pause ;;
      8) _dns_remove_cron          || true; pause ;;
      9) _dns_srv_cloudflare ;;
      10) return ;;
      *) warn "Invalid choice."; sleep 1 ;;
    esac
  done
}

# =============================================================================
#  Core Install & Operations
# =============================================================================

full_install() {
  require_root || return 1

  # ── Already-installed guard ──────────────────────────────────────────────────
  if is_installed; then
    local installed_at
    installed_at=$(grep '^installed=' "$INSTALL_FLAG" 2>/dev/null | cut -d= -f2- || true)
    echo -e "${YELLOW}╔══════════════════════════════════════════════════════════════╗${RESET}"
    echo -e "${YELLOW}║  ⚠  Friendbox is already installed                          ║${RESET}"
    echo -e "${YELLOW}╚══════════════════════════════════════════════════════════════╝${RESET}"
    echo ""
    echo -e "  Installed on: ${BOLD}${installed_at:-unknown}${RESET}"
    echo ""
    echo -e "  Running Full Install again will:"
    echo -e "  ${DIM}  • Re-download config files from GitHub${RESET}"
    echo -e "  ${DIM}  • Overwrite your current .env settings${RESET}"
    echo -e "  ${DIM}  • Re-run container selection and redeploy${RESET}"
    echo ""
    echo -e "  For most changes, use the individual menu options instead:"
    echo -e "  ${DIM}  • Options 2–5  — change containers / config / credentials${RESET}"
    echo -e "  ${DIM}  • Option 12    — redeploy containers${RESET}"
    echo -e "  ${DIM}  • Option 13    — pull latest images${RESET}"
    echo ""
    read -rp "  Re-run Full Install anyway? [y/N] " yn
    [[ "$yn" =~ ^[Yy]$ ]] || { info "Aborted — returning to menu."; return 0; }
    echo ""
  fi

  check_os
  check_deps
  _check_docker_version
  _zram_ensure
  sync_repo
  select_containers    # must run before configure_env so Plex/Traefik selections are known
  configure_env
  ensure_network
  ensure_acme
  _check_media_root_mount || { info "Aborted — mount your media drive or pool, then run option 1 again."; return 0; }
  provision_directories
  _jellyfin_fix_markers

  # ── Pre-flight check: warn if Traefik not fully configured ───────────────────
  load_selected
  if [[ -n "${SELECTED[traefik]+_}" ]]; then
    [[ -f "$ENV_FILE" ]] && source "$ENV_FILE" 2>/dev/null || true
    local _pf_warn=false
    if [[ -z "${DOMAIN:-}" || "${DOMAIN:-}" == "example.com" ]]; then
      warn "Domain is not configured — Traefik will not obtain HTTPS certificates."
      _pf_warn=true
    fi
    if [[ -z "${ACME_EMAIL:-}" || "${ACME_EMAIL:-}" == "admin@example.com" ]]; then
      warn "ACME email is not configured — required for Let's Encrypt."
      _pf_warn=true
    fi
    if [[ -z "${TRAEFIK_ACME_PROVIDER:-}" ]]; then
      warn "No ACME DNS provider configured — HTTPS certificates will not be issued."
      warn "Configure after install via: option 4 → option 3"
      _pf_warn=true
    fi
    if [[ "$_pf_warn" == "true" ]]; then
      echo ""
      echo -e "  ${DIM}These warnings won't stop the install. Fix them via option 4 after deploy.${RESET}"
      echo ""
      read -rp "  Continue anyway? [Y/n] " _pf_yn
      [[ "${_pf_yn:-y}" =~ ^[Nn]$ ]] && { info "Aborted — configure Traefik via option 4, then run option 1 again."; return 0; }
    fi
  fi

  _aa_wg_prompt

  # ── Port conflict check ───────────────────────────────────────────────────────
  check_port_conflicts --interactive || return 1

  # ── Disk space for image pulls ───────────────────────────────────────────────
  _check_docker_disk || { info "Aborted — free up disk space, then run option 1 again."; return 0; }

  # ── VPN credential pre-flight check ──────────────────────────────────────────
  # DelugeVPN and qBittorrentVPN crash-loop immediately on first start when VPN
  # credentials are missing. Warn clearly so the user knows what to fix after.
  [[ -f "$ENV_FILE" ]] && source "$ENV_FILE" 2>/dev/null || true
  local _vpn_warn=false
  local _vk
  for _vk in "${VPN_CONTAINERS[@]}"; do
    if [[ -n "${SELECTED[$_vk]+_}" && -z "${VPN_PASS:-}" ]]; then
      _vpn_warn=true; break
    fi
  done
  if [[ "$_vpn_warn" == "true" ]]; then
    echo ""
    warn "VPN container(s) selected but VPN credentials are not configured."
    warn "The VPN container will start but immediately crash-loop until"
    warn "credentials are set via option 5 (Service credentials) and it is redeployed."
    echo ""
  fi

  # ── UniFi: MongoDB 7 needs a CPU with AVX ────────────────────────────────────
  if [[ -n "${SELECTED[unifi]+_}" ]] && ! _unifi_cpu_ok; then
    echo ""
    warn "UniFi is selected, but this CPU does not report AVX, which its MongoDB 7 database requires."
    warn "The 'unifi-db' container will crash-loop. This is common on virtual machines whose CPU type"
    warn "hides AVX (for example Proxmox 'kvm64'). Set the VM's CPU type to 'host' and reboot it,"
    warn "or deselect UniFi (option 2)."
    echo ""
    read -rp "  Continue anyway? [y/N] " _avx_yn
    [[ "${_avx_yn:-n}" =~ ^[Yy]$ ]] || { info "Aborted — fix the CPU type or deselect UniFi, then run option 1 again."; return 0; }
  fi

  info "Starting selected containers..."
  # Pull images first, then start containers. Splitting these into two commands
  # prevents a hang that occurred in earlier versions where compose up -d would
  # block in its bar renderer if a container (e.g. DelugeVPN without credentials)
  # crashed immediately after "Started". With images already local, compose up -d
  # completes before the container has time to crash, so the bar closes cleanly.
  compose_selected pull
  compose_selected up -d
  echo ""
  success "✅ Friendbox is up!" 
  mark_installed
  echo ""
  echo -e "  ${DIM}──────────────────────────────────────────────────────────${RESET}"
  echo -e "  ${BOLD}Next steps if needed:${RESET}"
  echo -e "  ${DIM}  • Traefik dashboard password  → menu option  4${RESET}"
  echo -e "  ${DIM}  • VPN client / AMP / Mumble / Jellyfin HW / WireGuard Easy (optional) → menu option  5${RESET}"
  echo -e "  ${DIM}  • DNS record setup             → menu option  6${RESET}"
  echo -e "  ${DIM}  • MergerFS storage pool        → menu option  7${RESET}"
  echo -e "  ${DIM}  • Backup your config           → menu option 16${RESET}"
  echo -e "  ${DIM}  • System performance tuning    → menu option 19${RESET}"
  echo -e "  ${DIM}──────────────────────────────────────────────────────────${RESET}"

  # ── TeamSpeak 6: surface the admin token if TS6 was deployed ─────────────────
  load_selected
  if [[ -n "${SELECTED[teamspeak6]+_}" ]]; then
    echo ""
    info "Checking for TeamSpeak 6 admin privilege token..."
    local _ts_tok="" _ts_try
    for _ts_try in 1 2 3 4 5; do
      _ts_tok=$(docker logs teamspeak6 2>/dev/null \
        | grep -iE "token=|privilege" | grep -oE '[A-Za-z0-9+/]{40,}|token=[^ ]+' | head -1)
      [[ -n "$_ts_tok" ]] && break
      sleep 3
    done
    if [[ -n "$_ts_tok" ]]; then
      echo ""
      echo -e "  ${BOLD}${YELLOW}TeamSpeak 6 Admin Token${RESET}"
      echo -e "  ${CYAN}${_ts_tok}${RESET}"
      echo -e "  ${DIM}Use this in the TS6 client to claim server admin. It is only shown once.${RESET}"
    else
      echo ""
      info "TS6 admin token not yet in logs."
      info "Retrieve it manually: docker logs teamspeak6 | grep -i token"
    fi
  fi

  _config_disk_note
  _desktop_sleep_prompt
  echo ""
  info "Boot self-check:"
  _boot_selfcheck
  if (( _SELFCHECK_PROBLEMS > 0 )); then
    warn "${_SELFCHECK_PROBLEMS} item(s) above need attention — 'friendbox --status' repeats this check any time."
  fi
  echo ""
  print_urls
}

print_urls() {
  [[ -f "$ENV_FILE" ]] && source "$ENV_FILE" 2>/dev/null || true
  load_selected
  local d="${DOMAIN:-yourdomain.com}"
  local use_traefik="${USE_TRAEFIK:-}"
  # If USE_TRAEFIK not set in .env, infer from selection
  [[ -z "$use_traefik" ]] && { [[ -n "${SELECTED[traefik]+_}" ]] && use_traefik="true" || use_traefik="false"; }

  # ── Detect local IPv4 address ────────────────────────────────────────────────
  # Try ip route first (most reliable — picks the interface used for outbound
  # traffic), then fall back to hostname -I (first address), then give up with
  # a clear placeholder so the user knows what to fill in.
  local host_ip=""
  host_ip=$(ip route get 1.1.1.1 2>/dev/null | awk '/src/{for(i=1;i<=NF;i++) if($i=="src") print $(i+1)}' | head -1)
  if [[ -z "$host_ip" ]]; then
    host_ip=$(hostname -I 2>/dev/null | awk '{print $1}')
  fi
  if [[ -z "$host_ip" ]]; then
    host_ip="<server-ip>"
    warn "Could not detect local IP — replace <server-ip> in the URLs below."
  fi

  echo ""
  if [[ "$use_traefik" == "true" ]]; then
    echo -e "${BOLD}Active Service URLs${RESET} ${DIM}(via Traefik HTTPS)${RESET}"
    declare -A URL_MAP=(
      [traefik]="https://traefik.${d}"       [portainer]="https://portainer.${d}"
      [plex]="https://plex.${d}"             [jellyfin]="https://jellyfin.${d}"
      [sonarr]="https://sonarr.${d}"         [radarr]="https://radarr.${d}"
      [prowlarr]="https://prowlarr.${d}"     [bazarr]="https://bazarr.${d}"
      [lidarr]="https://lidarr.${d}"
      [qbittorrent]="https://qbt.${d}"       [qbittorrentvpn]="https://qbtvpn.${d}"
      [delugevpn]="https://deluge.${d}"      [nzbget]="https://nzbget.${d}"
      [seerr]="https://seerr.${d}"   [ombi]="https://ombi.${d}"
      [teamspeak6]="ts6.${d}:9987 (UDP)"
      [mumble]="mumble.${d}:64738"           [ampmc]="https://amp.${d}"
      [netbootxyz]="https://netboot.${d}"
      [homeassistant]="http://${host_ip}:8123  (host network — not routable via Traefik)"
      [filezilla]="https://filezilla.${d}"
      [heimdall]="https://heimdall.${d}"        [doplarr]="(no web UI — Discord bot only)"
      [unifi]="https://unifi.${d}"              [actual]="https://actual.${d}"
            [wgeasy]="https://wg.${d}"
      [fail2ban]="(no web UI — host network)"
    )
  else
    echo -e "${BOLD}Active Service URLs${RESET} ${DIM}(direct port access — no Traefik)${RESET}"
    echo -e "  ${DIM}Server IP: ${CYAN}${host_ip}${RESET}"
    declare -A URL_MAP=(
      [portainer]="http://${host_ip}:9000"
      [plex]="http://${host_ip}:32400/web"
      [jellyfin]="http://${host_ip}:8096"
      [sonarr]="http://${host_ip}:8989"
      [lidarr]="http://${host_ip}:8686"
      [radarr]="http://${host_ip}:7878"
      [prowlarr]="http://${host_ip}:9696"
      [bazarr]="http://${host_ip}:6767"
      [qbittorrent]="http://${host_ip}:8082"
      [qbittorrentvpn]="http://${host_ip}:8181"
      [delugevpn]="http://${host_ip}:8112"
      [nzbget]="http://${host_ip}:6789"
      [seerr]="http://${host_ip}:5055"
      [ombi]="http://${host_ip}:3579"

      [teamspeak6]="${host_ip}:9987 (UDP voice)"
      [mumble]="${host_ip}:64738"
      [ampmc]="http://${host_ip}:8085"
      [netbootxyz]="http://${host_ip}:3000"
      [homeassistant]="http://${host_ip}:8123"  [filezilla]="http://${host_ip}:3300"
      [heimdall]="http://${host_ip}:8091"       [doplarr]="http://${host_ip}:8787"
      [unifi]="https://${host_ip}:8443"         [actual]="http://${host_ip}:5006"
         [wgeasy]="http://${host_ip}:51821"
      [fail2ban]="(no web UI — host network)"
    )
  fi

  local key
  for key in "${CONTAINER_ORDER[@]}"; do
    [[ -n "${SELECTED[$key]+_}" && -n "${URL_MAP[$key]+_}" ]] \
      && printf "  %-26s : ${CYAN}%s${RESET}\n" "${CONTAINER_NAMES[$key]}" "${URL_MAP[$key]}"
  done
  echo ""
}

show_status() {
  echo ""
  echo -e "${BOLD}Container Status${RESET}"
  echo "──────────────────────────────────────────────────────────────────────────────"
  # Include uptime (Status) and port mappings so users can see at a glance
  # which containers are healthy and what ports are exposed, without needing
  # to run docker ps manually. Falls back to plain docker ps pre-install.
  if ! compose_selected ps \
       --format "table {{.Name}}\t{{.Status}}\t{{.Ports}}" 2>/dev/null; then
    docker ps --filter "network=medianet" \
      --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}" 2>/dev/null \
      || warn "No containers found on medianet — has Friendbox been installed yet?"
  fi
  echo "──────────────────────────────────────────────────────────────────────────────"
}

redeploy_menu() {
  while true; do
    echo ""
    echo -e "${BOLD}Redeploy Options${RESET}"
    echo "  1) Redeploy ALL active containers (pull latest images + recreate)"
    echo "  2) Redeploy a SINGLE container"
    echo "  3) Restart all active containers (no pull)"
    echo "  4) Change container selection then redeploy"
    echo "  5) Force-recreate ALL containers (even unchanged — e.g. after editing a mounted config file)"
    echo "  6) Back"
    echo ""
    read -rp "Choice: " choice
    case "$choice" in
      1)
        info "Pulling latest images and redeploying..."
        _jellyfin_fix_markers
        compose_selected pull
        # Plain 'up -d' recreates only containers whose image or configuration changed;
        # everything else keeps running (no dropped streams, no VPN reconnects).
        compose_selected up -d
        success "Redeploy complete — containers with a new image or changed config were recreated."
        pause
        ;;
      2)
        echo ""
        load_selected
        # Build a numbered list of currently selected containers
        local _svc_keys=() _i _k
        for _k in "${CONTAINER_ORDER[@]}"; do
          [[ -n "${SELECTED[$_k]+_}" ]] && _svc_keys+=("$_k")
        done
        if [[ ${#_svc_keys[@]} -eq 0 ]]; then
          warn "No containers are currently selected."; sleep 1; continue
        fi
        echo -e "${BOLD}Select container to redeploy:${RESET}"
        echo ""
        for _i in "${!_svc_keys[@]}"; do
          printf "  %2d) %s\n" "$((_i+1))" "${CONTAINER_NAMES[${_svc_keys[$_i]}]}"
        done
        echo ""
        read -rp "  Choice: " _sel
        if ! [[ "$_sel" =~ ^[0-9]+$ ]] || (( _sel < 1 || _sel > ${#_svc_keys[@]} )); then
          warn "Invalid selection."; sleep 1; continue
        fi
        local svc="${_svc_keys[$((_sel-1))]}"
        [[ "$svc" == "jellyfin" ]] && _jellyfin_fix_markers
        compose_selected pull "$svc"
        compose_selected up -d --force-recreate "$svc"
        success "${CONTAINER_NAMES[$svc]} redeployed."
        pause
        ;;
      3)
        _jellyfin_fix_markers
        compose_selected restart
        success "All containers restarted."
        pause
        ;;
      4)
        select_containers
        _jellyfin_fix_markers
        # Sync USE_TRAEFIK in .env to match the updated selection — print_urls
        # and _traefik_show_status read this key to decide what URLs to display.
        load_selected
        local _ut="false"; [[ -n "${SELECTED[traefik]+_}" ]] && _ut="true"
        if grep -q "^USE_TRAEFIK=" "$ENV_FILE" 2>/dev/null; then
          sed -i "s|^USE_TRAEFIK=.*|USE_TRAEFIK=${_ut}|" "$ENV_FILE"
        else
          echo "USE_TRAEFIK=${_ut}" >> "$ENV_FILE"
        fi
        # Re-provision acme.json and regenerate traefik.yml in case Traefik was
        # just added to (or removed from) the selection.
        ensure_acme
        # Re-apply Jellyfin HW accel patch — the container re-selection may have
        # added Jellyfin for the first time, or a prior sync_repo/auto_update may
        # have reset the compose file to software transcoding since the last deploy.
        [[ -f "$ENV_FILE" ]] && source "$ENV_FILE" 2>/dev/null || true
        if [[ -n "${JELLYFIN_HW_ACCEL:-}" && "${JELLYFIN_HW_ACCEL}" != "none" ]]; then
          _jellyfin_hw_apply "${JELLYFIN_HW_ACCEL}" \
            && info "Jellyfin HW accel (${JELLYFIN_HW_ACCEL}) re-applied."
        fi
        compose_selected up -d --remove-orphans
        success "Stack updated."
        pause
        ;;
      5)
        warn "This restarts every active container, including running streams and VPN tunnels."
        read -rp "  Continue? [y/N] " _fy
        if [[ "$_fy" =~ ^[Yy]$ ]]; then
          _jellyfin_fix_markers
          compose_selected pull
          compose_selected up -d --force-recreate
          success "All active containers force-recreated."
        fi
        pause
        ;;
      6) return ;;
      *) warn "Invalid choice."; sleep 1 ;;
    esac
  done
}

update_stack() {
  require_root
  sync_repo

  # Build profile args directly from SELECTED — same pattern as compose_selected,
  # avoids the get_profile_args subshell + read-back loop.
  [[ -f "$ENV_FILE" ]] && source "$ENV_FILE" 2>/dev/null || true
  load_selected
  local _prof=() _key
  for _key in "${CONTAINER_ORDER[@]}"; do
    [[ -n "${SELECTED[$_key]+_}" ]] && _prof+=(--profile "$_key")
  done

  # Capture the image list once — it doesn't change between before and after.
  local _images=()
  while IFS= read -r _img; do
    [[ -n "$_img" ]] && _images+=("$_img")
  done < <(_compose_file_args; docker compose "${_CF[@]}" --env-file "$ENV_FILE" \
    "${_prof[@]}" config --images 2>/dev/null)

  # Snapshot digests before pull — single batch inspect call instead of one per image.
  declare -A _before=()
  if [[ ${#_images[@]} -gt 0 ]]; then
    local _before_json _img
    _before_json=$(docker inspect "${_images[@]}" 2>/dev/null || true)
    for _img in "${_images[@]}"; do
      local _d
      _d=$(printf '%s' "$_before_json" | python3 -c "
import json, sys
data = json.load(sys.stdin)
name = sys.argv[1]
c = next((x for x in data if name in (x.get('RepoTags') or []) + (x.get('RepoDigests') or [])), None)
digests = c.get('RepoDigests', []) if c else []
print(digests[0] if digests else 'none')
" "$_img" 2>/dev/null || echo "none")
      _before[$_img]="${_d}"
    done
  fi

  _jellyfin_fix_markers
  compose_selected pull
  compose_selected up -d

  # Snapshot digests after pull — another single batch call.
  local _updated=0 _same=0
  echo ""
  echo -e "${BOLD}Image update summary:${RESET}"
  if [[ ${#_images[@]} -gt 0 ]]; then
    local _after_json
    _after_json=$(docker inspect "${_images[@]}" 2>/dev/null || true)
    for _img in "${_images[@]}"; do
      local _nd _lbl
      _nd=$(printf '%s' "$_after_json" | python3 -c "
import json, sys
data = json.load(sys.stdin)
name = sys.argv[1]
c = next((x for x in data if name in (x.get('RepoTags') or []) + (x.get('RepoDigests') or [])), None)
digests = c.get('RepoDigests', []) if c else []
print(digests[0] if digests else 'none')
" "$_img" 2>/dev/null || echo "none")
      _lbl="${_img##*/}"
      if [[ "${_before[$_img]:-none}" != "${_nd}" ]]; then
        echo -e "  ${GREEN}↑ updated${RESET}   ${_lbl}"
        _updated=$((_updated+1))
      else
        echo -e "  ${DIM}  current   ${_lbl}${RESET}"
        _same=$((_same+1))
      fi
    done
  fi
  echo ""
  [[ $_updated -gt 0 ]] \
    && success "${_updated} image(s) updated, ${_same} already current." \
    || success "All ${_same} image(s) already up to date."
}

teardown() {
  echo ""
  warn "This will STOP and REMOVE all containers (data/config is preserved)."
  read -rp "Are you sure? [y/N] " yn
  [[ "$yn" =~ ^[Yy]$ ]] || { info "Aborted."; return; }
  compose_selected down --remove-orphans
  _remove_leftover_containers yes
  # Remove the medianet network so a subsequent install doesn't hit a subnet
  # pool overlap error when Compose tries to recreate it.
  if docker network inspect medianet &>/dev/null 2>&1; then
    docker network rm medianet 2>/dev/null \
      && success "Removed Docker network 'medianet'." \
      || warn "Could not remove 'medianet' network — remove manually if reinstalling: docker network rm medianet"
  fi
  mark_uninstalled
  success "Containers removed. Run option 1 to reinstall."
}

# True only when CONFIG_ROOT is safe for Full Reset to delete recursively. Refuses system
# directories, anyone's home directory, a mount point, and anything that contains MEDIA_ROOT.
_config_root_safe() {   # _config_root_safe CFG [MEDIA_ROOT]
  local cfg media p h
  cfg=$(readlink -f -- "$1" 2>/dev/null) || return 1
  [[ -n "$cfg" && "$cfg" != "/" ]] || return 1
  for p in /bin /boot /dev /etc /home /lib /lib32 /lib64 /media /mnt /opt /proc /root /run /sbin /srv /sys /tmp /usr /var; do
    [[ "$cfg" == "$p" ]] && return 1
  done
  while IFS=: read -r _ _ _ _ _ h _; do
    [[ -n "$h" && "$cfg" == "$(readlink -f -- "$h" 2>/dev/null)" ]] && return 1
  done < <(getent passwd 2>/dev/null)
  mountpoint -q "$cfg" 2>/dev/null && return 1
  if [[ -n "${2:-}" ]]; then
    media=$(readlink -f -- "$2" 2>/dev/null || echo "$2")
    [[ "$media" == "$cfg" || "$media" == "$cfg"/* ]] && return 1
  fi
  return 0
}

full_reset() {
  require_root || return 1
  [[ -f "$ENV_FILE" ]] && source "$ENV_FILE" 2>/dev/null || true
  echo ""
  echo -e "${BOLD}${RED}⚠  Full Reset${RESET}"
  echo ""
  echo -e "  This will permanently delete:"
  echo -e "  ${RED}  • All Friendbox containers${RESET}"
  echo -e "  ${RED}  • All Docker images pulled by Friendbox${RESET}"
  echo -e "  ${RED}  • The medianet Docker network${RESET}"
  echo -e "  ${RED}  • All config data in ${CONFIG_ROOT:-/opt/friendbox/config}${RESET}"
  echo -e "  ${RED}  • All state files (.env, .selected_containers, etc.)${RESET}"
  echo -e "  ${RED}  • The /usr/local/bin/friendbox command${RESET}"
  echo -e "  ${RED}  • System performance tuning (sysctl + THP settings reverted)${RESET}"
  echo ""
  echo -e "  ${BOLD}Media files in ${MEDIA_ROOT:-/mnt/media} are NOT deleted.${RESET}"
  echo -e "  ${BOLD}Backups in ${BACKUP_DIR:-/opt/friendbox/backups} are NOT deleted.${RESET}"
  echo ""
  warn "This cannot be undone. Create a backup first (option 16) if needed."
  echo ""
  read -rp "  Type RESET to confirm: " confirm
  [[ "$confirm" == "RESET" ]] || { info "Aborted."; return 0; }
  echo ""

  info "Stopping and removing containers..."
  compose_selected down --remove-orphans 2>/dev/null || true
  _remove_leftover_containers yes

  info "Removing Docker images..."
  if [[ -f "$COMPOSE_FILE" ]]; then
    local img
    while IFS= read -r img; do
      [[ -z "$img" ]] && continue
      docker rmi "$img" 2>/dev/null && info "  Removed: ${img}" || true
    done < <(grep 'image:' "$COMPOSE_FILE" 2>/dev/null | awk '{print $2}' | sort -u)
  fi

  if docker network inspect medianet &>/dev/null 2>&1; then
    docker network rm medianet 2>/dev/null \
      && success "Removed Docker network 'medianet'." || true
  fi

  local cfg="${CONFIG_ROOT:-/opt/friendbox/config}"
  if [[ -d "$cfg" ]]; then
    if _config_root_safe "$cfg" "${MEDIA_ROOT:-}"; then
      rm -rf "$cfg"
      success "Removed config directory: ${cfg}"
    else
      warn "Config directory NOT removed: ${cfg}"
      warn "  CONFIG_ROOT points somewhere that is not safe to delete automatically."
      warn "  Remove the container config folders inside it yourself if you want them gone."
    fi
  fi

  local sf
  for sf in "$ENV_FILE" "$STATE_FILE" "$SELECTED_FILE" "$MERGERFS_MODES_FILE" \
            "$MERGERFS_POOL_FILE" "$DNS_STATE_FILE" "$INSTALL_FLAG" \
            "${INSTALL_DIR}/.update_notice" "${INSTALL_DIR}/.last_update_check" \
            "${INSTALL_DIR}/docker-compose.yml" "${INSTALL_DIR}/scripts/redeploy.sh" \
            "$COMPOSE_OVERRIDE" "${INSTALL_DIR}/.media_on_os_disk_ok" "${INSTALL_DIR}/.media_paths_notice"; do
    [[ -f "$sf" ]] && rm -f "$sf" && info "  Removed: ${sf}"
  done
  rm -rf "${INSTALL_DIR}/.prev" "${INSTALL_DIR}"/.rollback.* "${INSTALL_DIR}/.log_opts_set" "${INSTALL_DIR}/.zswap_notice" "${INSTALL_DIR}/.sleep_prompted" 2>/dev/null || true
  _sleep_guard_disable >/dev/null 2>&1 || true
  _cpu_perf_disable >/dev/null 2>&1 || true
  _hdd_tune_revert >/dev/null 2>&1 || true
  _aa_wg_restore >/dev/null 2>&1 || true
  rm -f "${INSTALL_DIR}/.apparmor_wg_prompted" "${INSTALL_DIR}/.apparmor_wg_notice" 2>/dev/null || true

  # Remove system tuning files if they exist
  local _tune_conf="/etc/sysctl.d/99-friendbox.conf"
  local _tune_svc="/etc/systemd/system/friendbox-thp.service"
  if [[ -f "$_tune_conf" ]]; then
    rm -f "$_tune_conf"
    info "  Removed: ${_tune_conf}"
    # Restore the pre-tuning values immediately so the running session is clean
    _tuning_restore
  fi
  rm -f "$_NET_MODLOAD"
  _zram_disable
  rm -f "$_QUIC_SYSCTL"
  # Remove max-concurrent-downloads from daemon.json if we set it
  local _daemon_json="/etc/docker/daemon.json"
  if [[ -f "$_daemon_json" ]] && grep -q '"max-concurrent-downloads"' "$_daemon_json" 2>/dev/null; then
    python3 - "$_daemon_json" "${INSTALL_DIR}/.userland_proxy_set" << 'DAEMONJSONEOF' 2>/dev/null || true
import json, sys, os
path = sys.argv[1]
try:
    with open(path) as f: cfg = json.load(f)
except Exception: cfg = {}
cfg.pop("max-concurrent-downloads", None)
if len(sys.argv) > 2 and os.path.exists(sys.argv[2]): cfg.pop("userland-proxy", None)
if cfg:
    with open(path, "w") as f: json.dump(cfg, f, indent=2); f.write("\n")
else:
    os.remove(path)
DAEMONJSONEOF
    rm -f "${INSTALL_DIR}/.userland_proxy_set"
    systemctl reload docker 2>/dev/null || true
    info "  Removed Friendbox settings from ${_daemon_json}"
  fi
  if [[ -f "$_tune_svc" ]]; then
    systemctl disable --now friendbox-thp.service 2>/dev/null || true
    rm -f "$_tune_svc"
    systemctl daemon-reload 2>/dev/null || true
    info "  Removed: ${_tune_svc}"
  fi

  # Remove DNS cron job and helper script if they exist
  local _dns_cron="/etc/cron.d/friendbox-dns"
  local _dns_script="/usr/local/bin/friendbox-dns-update"
  local _dns_logrotate="/etc/logrotate.d/friendbox-dns"
  [[ -f "$_dns_cron"     ]] && rm -f "$_dns_cron"     && info "  Removed: ${_dns_cron}"
  [[ -f "$_dns_script"   ]] && rm -f "$_dns_script"   && info "  Removed: ${_dns_script}"
  [[ -f "$_dns_logrotate" ]] && rm -f "$_dns_logrotate" && info "  Removed: ${_dns_logrotate}"

  # Remove the binary last — we're still executing from it in memory
  rm -f /usr/local/bin/friendbox
  success "Removed /usr/local/bin/friendbox"

  echo ""
  success "✅ Full reset complete. Friendbox has been removed."
  info "Media files in ${MEDIA_ROOT:-/mnt/media} are untouched."
  info "To reinstall: curl -fsSL https://raw.githubusercontent.com/xkronusx/friendbox/main/setup.sh | sudo bash"
  echo ""
  exit 0
}


view_logs() {
  load_selected
  # Build a numbered list of currently selected containers (matches the
  # redeploy single-container picker pattern for consistency).
  local _svc_keys=() _i _k
  for _k in "${CONTAINER_ORDER[@]}"; do
    [[ -n "${SELECTED[$_k]+_}" ]] && _svc_keys+=("$_k")
  done

  echo ""
  if [[ ${#_svc_keys[@]} -eq 0 ]]; then
    warn "No containers are currently selected — has Friendbox been deployed yet?"
    return
  fi

  echo -e "${BOLD}View Logs${RESET}"
  echo ""
  # Option 0 = all containers; options 1-N = individual containers
  printf "  %2d) %s\n" 0 "All active containers"
  for _i in "${!_svc_keys[@]}"; do
    printf "  %2d) %s\n" "$((_i+1))" "${CONTAINER_NAMES[${_svc_keys[$_i]}]}"
  done
  echo ""
  read -rp "  Container [0]: " _sel
  _sel="${_sel:-0}"

  local svc=""
  if [[ "$_sel" == "0" ]]; then
    svc=""
  elif [[ "$_sel" =~ ^[0-9]+$ ]] && (( _sel >= 1 && _sel <= ${#_svc_keys[@]} )); then
    svc="${_svc_keys[$((_sel-1))]}"
  else
    warn "Invalid selection."; return
  fi

  echo ""
  echo "  1) Follow live logs (Ctrl+C to stop)"
  echo "  2) Dump last 200 lines and return to menu"
  echo ""
  read -rp "  Mode [1]: " log_choice
  log_choice="${log_choice:-1}"
  echo ""
  if [[ "$log_choice" == "2" ]]; then
    if [[ -z "$svc" ]]; then compose_selected logs --tail=200 2>/dev/null
    else compose_selected logs --tail=200 "$svc" 2>/dev/null; fi
  else
    info "Following logs — press Ctrl+C to stop and return to the menu."
    # Trap SIGINT (Ctrl+C) so it returns cleanly to the menu instead of
    # killing the entire friendbox session.
    trap 'echo ""; info "Log follow stopped."' INT
    if [[ -z "$svc" ]]; then compose_selected logs --tail=100 -f
    else compose_selected logs --tail=100 -f "$svc"; fi
    trap - INT
  fi
}


# =============================================================================
#  System Performance Tuning
# =============================================================================
# Applies host-level kernel tunings optimised for a Docker media server
# workload. Writes to /etc/sysctl.d/99-friendbox.conf so settings survive
# reboots. Each parameter is reversible via the revert option.

_SYSCTL_CONF="/etc/sysctl.d/99-friendbox.conf"
_THP_SYSTEMD="/etc/systemd/system/friendbox-thp.service"
_NET_MODLOAD="/etc/modules-load.d/friendbox-net.conf"   # loads tcp_bbr / nf_conntrack before sysctl.d runs
_DOCKER_DAEMON="/etc/docker/daemon.json"
_USERLAND_MARK="${INSTALL_DIR}/.userland_proxy_set"   # present only if Friendbox set userland-proxy
_LOGOPTS_MARK="${INSTALL_DIR}/.log_opts_set"          # present only if Friendbox set log-driver/log-opts

_tuning_is_applied() {
  [[ -f "$_SYSCTL_CONF" ]]
}

_tuning_docker_is_applied() {
  [[ -f "$_DOCKER_DAEMON" ]] && grep -q '"max-concurrent-downloads"' "$_DOCKER_DAEMON" 2>/dev/null
}

_tuning_show_current() {
  echo ""
  echo -e "  ${BOLD}Current kernel values:${RESET}"
  echo ""

  local params=(
    "vm.swappiness"
    "vm.dirty_ratio"
    "vm.dirty_background_ratio"
    "vm.vfs_cache_pressure"
    "vm.overcommit_memory"
    "net.core.rmem_max"
    "net.core.wmem_max"
    "net.ipv4.tcp_fastopen"
    "net.ipv4.tcp_congestion_control"
    "net.core.default_qdisc"
    "net.ipv4.tcp_slow_start_after_idle"
    "net.netfilter.nf_conntrack_max"
    "fs.inotify.max_user_watches"
    "fs.inotify.max_user_instances"
  )

  local param val
  # Fetch all parameters in a single sysctl call instead of one per param
  local sysctl_out
  sysctl_out=$(sysctl "${params[@]}" 2>/dev/null)
  for param in "${params[@]}"; do
    val=$(printf '%s' "$sysctl_out" | awk -F' = ' "/^${param} /{print \$2; exit}")
    printf "    %-40s %s\n" "$param" "${val:-n/a}"
  done

  local thp
  thp=$(cat /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null \
    | grep -oP '(?<=\[)[^\]]+' || echo "n/a")
  printf "    %-40s %s\n" "transparent_hugepages" "$thp"

  # ── Docker daemon ──────────────────────────────────────────────────────────
  echo ""
  echo -e "  ${BOLD}Docker daemon:${RESET}"
  echo ""
  local _dl_val
  if [[ -f "$_DOCKER_DAEMON" ]]; then
    _dl_val=$(python3 -c "import json; d=json.load(open('$_DOCKER_DAEMON')); print(d.get('max-concurrent-downloads', '3 (default)'))" 2>/dev/null || echo "3 (default)")
  else
    _dl_val="3 (default — no daemon.json)"
  fi
  printf "    %-40s %s\n" "max-concurrent-downloads" "$_dl_val"
  local _up_val="true (default)"
  if [[ -f "$_DOCKER_DAEMON" ]]; then
    _up_val=$(python3 -c "import json; d=json.load(open('$_DOCKER_DAEMON')); print(str(d.get('userland-proxy', True)).lower() + ('' if 'userland-proxy' in d else ' (default)'))" 2>/dev/null || echo "true (default)")
  fi
  printf "    %-40s %s\n" "userland-proxy" "$_up_val"
  local _lo_val="not set (Docker default: unlimited json-file)"
  if [[ -f "$_DOCKER_DAEMON" ]]; then
    _lo_val=$(python3 -c "import json; d=json.load(open('$_DOCKER_DAEMON')); o=d.get('log-opts'); print((d.get('log-driver','json-file') + ' ' + ' '.join(k+'='+str(v) for k,v in o.items())) if o else 'not set (Docker default: unlimited json-file)')" 2>/dev/null || echo "unknown")
  fi
  printf "    %-40s %s\n" "log-driver / log-opts" "$_lo_val"

  # ── Swap ───────────────────────────────────────────────────────────────────
  echo ""
  echo -e "  ${BOLD}Swap:${RESET}"
  echo ""
  local swap_total swap_used
  swap_total=$(free -h 2>/dev/null | awk '/^Swap:/{print $2}')
  swap_used=$(free -h  2>/dev/null | awk '/^Swap:/{print $3}')
  if [[ -z "$swap_total" || "$swap_total" == "0B" || "$swap_total" == "0" ]]; then
    printf "    %-40s %s\n" "swap" "none"
    echo ""
    if grep -q '^ZRAM_ENABLED=0' "$ENV_FILE" 2>/dev/null; then
      warn "No swap, and zram is disabled (ZRAM_ENABLED=0). Without swap the OOM killer fires"
      warn "as soon as RAM is exhausted. Re-enable zram from this menu (option 5)."
    else
      info "No swap yet — Friendbox creates compressed-RAM (zram) swap automatically on its next launch."
    fi
  else
    printf "    %-40s %s used of %s total\n" "swap" "$swap_used" "$swap_total"
    if _zswap_on; then printf "    %-40s %s\n" "zswap" "ON (compresses pages before any swap device, including zram)"; fi
    if _zram_active; then
      local _z
      _z=$(zramctl --noheadings --output NAME,ALGORITHM,DISKSIZE,DATA,COMPR 2>/dev/null | head -1)
      [[ -n "$_z" ]] && printf "    %-40s %s\n" "zram (name algo size data compressed)" "$_z"
    fi
  fi
  echo ""
}

# =============================================================================
#  QUIC receive buffers + zram swap (both applied automatically)
# =============================================================================
_QUIC_SYSCTL="/etc/sysctl.d/98-friendbox-quic.conf"
_ZRAM_BIN="/usr/local/sbin/friendbox-zram"
_ZRAM_UNIT="/etc/systemd/system/friendbox-zram.service"
_ZRAM_SYSCTL="/etc/sysctl.d/98-friendbox-zram.conf"
_ZRAM_VERSION=2        # bump when the installed script/unit content changes

# Traefik serves HTTP/3 (UDP 443). quic-go wants a ~7 MiB UDP receive buffer; Linux caps it
# at 208 KiB by default, which throttles high-bandwidth QUIC transfers (and logs "failed to
# sufficiently increase receive buffer size"). This used to depend on the optional option-19
# tuning. Only the RECEIVE side is raised — a larger send cap has no justification.
# Traefik TLS options: refuse TLS 1.0/1.1 (Traefik's default minimum is TLS 1.2
# on current v3 builds, but pinning it makes the policy explicit and survives
# image changes). Separate file from headers.yml so existing installs get it
# too, and so user edits to headers.yml are never touched. Written only if
# absent. The file provider has watch:false, so it applies on Traefik restart.
_traefik_write_tls() {
  local dir="${1:-}" cfg uid gid
  if [[ -z "$dir" ]]; then
    # Launch path: nothing sourced .env yet, so read the values with grep.
    cfg=$(grep -m1 '^CONFIG_ROOT=' "$ENV_FILE" 2>/dev/null | cut -d= -f2- | tr -d '"'"'"' \r')
    dir="${cfg:-${CONFIG_ROOT:-${INSTALL_DIR}/config}}/traefik/dynamic"
  fi
  [[ -d "$dir" ]] || return 0
  [[ $EUID -eq 0 ]] || return 0
  uid=$(grep -m1 '^PUID=' "$ENV_FILE" 2>/dev/null | cut -d= -f2- | tr -d '"'"'"' \r'); uid="${uid:-${PUID:-1000}}"
  gid=$(grep -m1 '^PGID=' "$ENV_FILE" 2>/dev/null | cut -d= -f2- | tr -d '"'"'"' \r'); gid="${gid:-${PGID:-1000}}"
  [[ -f "${dir}/tls.yml" ]] && return 0
  cat > "${dir}/tls.yml" <<'TLSEOF'
# Friendbox: minimum TLS version for every HTTPS router.
# Delete this file to fall back to Traefik's built-in defaults.
tls:
  options:
    default:
      minVersion: VersionTLS12
TLSEOF
  chmod 644 "${dir}/tls.yml"
  chown "${uid}:${gid}" "${dir}/tls.yml" 2>/dev/null || true
  info "Wrote ${dir}/tls.yml (min TLS 1.2). Restart Traefik to apply."
}

_quic_buffers_ensure() {
  [[ $EUID -eq 0 ]] || return 0
  [[ -f "$SELECTED_FILE" ]] && grep -qx 'traefik' "$SELECTED_FILE" 2>/dev/null || return 0
  local cur
  cur=$(sysctl -n net.core.rmem_max 2>/dev/null || echo 0)
  [[ "$cur" =~ ^[0-9]+$ ]] || cur=0
  (( cur >= 7500000 )) && return 0          # already large enough (e.g. option 19 applied)
  cat > "$_QUIC_SYSCTL" << 'QUICEOF'
# Friendbox: UDP receive-buffer cap for Traefik's HTTP/3 (QUIC). Managed by friendbox.
net.core.rmem_max = 7500000
QUICEOF
  if sysctl -q -p "$_QUIC_SYSCTL" 2>/dev/null; then
    info "HTTP/3: raised the UDP receive-buffer cap to 7.5 MB (${_QUIC_SYSCTL}). Restart Traefik to use it."
  fi
  return 0
}

# Re-apply Friendbox's own small sysctl files (used after a tuning revert resets live values).
_reapply_friendbox_sysctls() {
  local f
  for f in "$_QUIC_SYSCTL" "$_ZRAM_SYSCTL"; do
    if [[ -f "$f" ]]; then sysctl -q -p "$f" 2>/dev/null || true; fi
  done
  return 0
}

# True when something other than Friendbox already provides zram swap — leave it alone.
# zram-generator only counts when it has a configuration (any of the places zram-generator.conf(5)
# reads): the package being installed without a config creates no zram device, so backing off
# there would leave the host with no compressed swap at all. _ZRAM_ROOT is a test hook.
_zram_external() {
  [[ -f "$_ZRAM_UNIT" ]] && return 1
  swapon --show=NAME --noheadings 2>/dev/null | grep -q '^/dev/zram' && return 0
  local _f
  for _f in "${_ZRAM_ROOT:-}"/etc/systemd/zram-generator.conf   "${_ZRAM_ROOT:-}"/run/systemd/zram-generator.conf \
            "${_ZRAM_ROOT:-}"/usr/lib/systemd/zram-generator.conf \
            "${_ZRAM_ROOT:-}"/etc/systemd/zram-generator.conf.d/*.conf \
            "${_ZRAM_ROOT:-}"/run/systemd/zram-generator.conf.d/*.conf \
            "${_ZRAM_ROOT:-}"/usr/lib/systemd/zram-generator.conf.d/*.conf; do
    [[ -f "$_f" ]] && return 0
  done
  systemctl is-enabled --quiet zramswap.service 2>/dev/null && return 0
  return 1
}

# True when the kernel's zswap is on. zswap compresses pages on their way to ANY swap device,
# including zram, so the two together compress everything twice (and zram then stores
# already-compressed data at a poor ratio).
_zswap_on() {
  local v
  v=$(cat "${_ZRAM_ROOT:-}/sys/module/zswap/parameters/enabled" 2>/dev/null) || return 1
  [[ "$v" =~ ^[YyTt1] ]]
}
# True when a swap device other than zram exists (Ubuntu Server's /swap.img, a swap partition).
_backing_swap_exists() {
  swapon --show=NAME --noheadings 2>/dev/null | grep -qv '^/dev/zram'
}

_zram_active() { swapon --show=NAME --noheadings 2>/dev/null | grep -q '^/dev/zram'; }

# With zram the swap is compressed RAM, so reclaiming anonymous pages is cheap: swappiness 10
# (tuned for disk swap) would leave it almost unused. Keep option-19's value consistent.
_zram_sync_swappiness() {
  if [[ -f "$_SYSCTL_CONF" ]]; then
    sed -i "s/^vm\.swappiness *=.*/vm.swappiness = $1/" "$_SYSCTL_CONF"
  fi
  sysctl -qw "vm.swappiness=$1" 2>/dev/null || true
  return 0
}

_zram_write_files() {
  cat > "$_ZRAM_BIN" << 'ZRAMBINEOF'
#!/usr/bin/env bash
# friendbox-zram — compressed-RAM swap (zram). Managed by Friendbox; do not edit.
# friendbox-zram-version: 2
set -u
ENV_FILE="/opt/friendbox/.env"
_cfg() { [[ -r "$ENV_FILE" ]] && grep -m1 "^$1=" "$ENV_FILE" | cut -d= -f2- | tr -d '"' || true; }
PERCENT=$(_cfg ZRAM_SIZE_PERCENT)
[[ "$PERCENT" =~ ^[0-9]+$ ]] && (( PERCENT >= 10 && PERCENT <= 100 )) || PERCENT=50
MAX_MIB=$(_cfg ZRAM_MAX_MIB)
[[ "$MAX_MIB" =~ ^[0-9]+$ ]] || MAX_MIB=16384
PRIORITY=100            # above any disk swap (negative priorities), so zram is used first

start() {
  swapon --show=NAME --noheadings | grep -q '^/dev/zram' && exit 0
  modprobe zram 2>/dev/null || true
  local mem_kib size_mib dev
  mem_kib=$(awk '/^MemTotal:/{print $2}' /proc/meminfo)
  size_mib=$(( mem_kib * PERCENT / 100 / 1024 ))
  (( size_mib > MAX_MIB )) && size_mib=$MAX_MIB
  dev=$(zramctl --find --size "${size_mib}M" --algorithm zstd 2>/dev/null) \
    || dev=$(zramctl --find --size "${size_mib}M" 2>/dev/null) \
    || { echo "friendbox-zram: could not allocate a zram device" >&2; exit 1; }
  mkswap -q "$dev" && swapon --discard --priority "$PRIORITY" "$dev"
}

stop() {
  local d
  for d in $(swapon --show=NAME --noheadings | grep '^/dev/zram'); do
    swapoff "$d" && zramctl --reset "$d"
  done
}

case "${1:-start}" in
  start) start ;;
  stop)  stop ;;
  *)     echo "usage: $0 start|stop" >&2; exit 2 ;;
esac
ZRAMBINEOF
  chmod 755 "$_ZRAM_BIN"
  cat > "$_ZRAM_UNIT" << 'ZRAMUNITEOF'
[Unit]
Description=Friendbox zram swap (compressed RAM)
DefaultDependencies=no
# Do NOT order this unit After=local-fs.target: tmp.mount is ordered After=swap.target and
# local-fs.target waits for tmp.mount, so that closes a loop (tmp.mount -> swap.target ->
# this unit -> local-fs.target -> tmp.mount) and systemd breaks it by dropping a start job,
# which can leave /tmp unmounted and break the desktop login. The script only needs the root
# filesystem (/usr/local/sbin, /opt/friendbox/.env), which RequiresMountsFor= covers.
After=systemd-modules-load.service systemd-remount-fs.service
RequiresMountsFor=/usr/local/sbin /opt/friendbox
Before=swap.target shutdown.target
Conflicts=shutdown.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/friendbox-zram start
ExecStop=/usr/local/sbin/friendbox-zram stop

[Install]
WantedBy=swap.target
ZRAMUNITEOF
  cat > "$_ZRAM_SYSCTL" << 'ZRAMSYSEOF'
# Friendbox: swap tuning for zram (compressed-RAM swap). Managed by friendbox.
# Swap is RAM-speed, so weigh reclaiming anonymous pages equally with dropping file cache.
vm.swappiness = 100
# Swap-in readahead is pointless when the swap device is RAM.
vm.page-cluster = 0
ZRAMSYSEOF
}

# Creates compressed-RAM swap (sized to 50% of RAM by default; ZRAM_SIZE_PERCENT / ZRAM_MAX_MIB
# in .env override) and makes it persistent. Idempotent and non-fatal; skipped when
# ZRAM_ENABLED=0 or when another zram setup already exists.
_zram_ensure() {
  [[ $EUID -eq 0 ]] || return 0
  if [[ -f "$ENV_FILE" ]] && grep -q '^ZRAM_ENABLED=0' "$ENV_FILE" 2>/dev/null; then return 0; fi
  _zram_external && return 0
  if ! command -v zramctl &>/dev/null; then
    warn "zramctl (util-linux) not found — compressed swap skipped. Install it: sudo apt install util-linux"
    return 0
  fi

  # zswap + zram would compress twice. If zswap is already compressing a real swap device, leave
  # that setup alone (a notice, once). If the user explicitly asked for zram (menu 19 → 5 sets
  # ZRAM_ENABLED=1), or there is no other swap for zswap to work with, create zram and say so.
  if _zswap_on && ! _zram_active; then
    if ! grep -q '^ZRAM_ENABLED=1' "$ENV_FILE" 2>/dev/null && _backing_swap_exists; then
      if [[ ! -f "${INSTALL_DIR}/.zswap_notice" ]]; then
        info "zswap is enabled and a disk swap exists, so Friendbox did not add zram (both would compress every page twice)."
        info "To use zram instead: add zswap.enabled=0 to the kernel command line, then choose menu 19 → option 5."
        touch "${INSTALL_DIR}/.zswap_notice" 2>/dev/null || true
      fi
      return 0
    fi
    warn "zswap is enabled; it will also compress pages headed for zram (double work, worse ratio)."
    warn "Turn it off with the kernel option zswap.enabled=0 (or: echo 0 | sudo tee /sys/module/zswap/parameters/enabled)."
  fi

  local changed=false
  if [[ ! -x "$_ZRAM_BIN" || ! -f "$_ZRAM_UNIT" ]] \
     || ! grep -q "^# friendbox-zram-version: ${_ZRAM_VERSION}$" "$_ZRAM_BIN" 2>/dev/null; then
    _zram_write_files; changed=true
  fi

  if [[ ! -e /sys/class/zram-control/hot_add ]]; then
    modprobe zram 2>/dev/null \
      || { apt-get install -y "linux-modules-extra-$(uname -r)" >/dev/null 2>&1 && modprobe zram 2>/dev/null; } \
      || { warn "zram kernel module not available — skipping compressed swap."; return 0; }
  fi

  if [[ "$changed" == "true" ]]; then systemctl daemon-reload 2>/dev/null || true; fi
  if ! _zram_active; then
    systemctl enable --now friendbox-zram.service >/dev/null 2>&1 \
      || "$_ZRAM_BIN" start 2>/dev/null \
      || { warn "Could not start zram swap."; return 0; }
    sysctl -q -p "$_ZRAM_SYSCTL" 2>/dev/null || true
    _zram_sync_swappiness 100
    if _zram_active; then
      success "zram swap enabled: $(swapon --show=SIZE --noheadings 2>/dev/null | head -1 | tr -d ' ') of compressed RAM (disable: ZRAM_ENABLED=0 in .env or option 19)."
    fi
  elif [[ "$changed" == "true" ]]; then
    systemctl enable friendbox-zram.service >/dev/null 2>&1 || true
  fi
  return 0
}

_zram_disable() {
  if [[ -f "$_ZRAM_UNIT" || -x "$_ZRAM_BIN" ]]; then
    systemctl disable --now friendbox-zram.service >/dev/null 2>&1 || true
    if [[ -x "$_ZRAM_BIN" ]]; then
      "$_ZRAM_BIN" stop 2>/dev/null || warn "Could not release zram swap (not enough free RAM to move its pages back?)."
    fi
    rm -f "$_ZRAM_UNIT" "$_ZRAM_BIN" "$_ZRAM_SYSCTL"
    systemctl daemon-reload 2>/dev/null || true
    _zram_sync_swappiness 10
    success "zram swap removed."
  fi
  return 0
}

_zram_toggle() {
  if grep -q '^ZRAM_ENABLED=0' "$ENV_FILE" 2>/dev/null || { ! _zram_active && [[ ! -f "$_ZRAM_UNIT" ]]; }; then
    _env_put ZRAM_ENABLED 1
    _zram_ensure
    _zram_active || warn "zram is not active (another zram setup, or the kernel module is unavailable)."
  else
    _env_put ZRAM_ENABLED 0
    _zram_disable
  fi
}

# Snapshot of the values that were live BEFORE Friendbox first tuned the system,
# so "Revert" restores what this host really had — kernel defaults differ between
# Ubuntu releases and builds, so hard-coded "defaults" are unreliable.
_TUNING_PREV="${INSTALL_DIR}/.tuning_prev"

_tuning_snapshot() {
  # Keep the ORIGINAL values across re-applies. If tuning was applied by an older
  # Friendbox (no snapshot, conf already live), the current values are already
  # tuned — don't capture those as "previous".
  [[ -n "${1:-}" ]] || return 0
  _ensure_install_dir
  local k v fresh=true
  [[ -f "$_TUNING_PREV" ]] && fresh=false
  # An existing snapshot keeps its original values, but a key added by a newer Friendbox
  # (never applied before, so still at the kernel default) is appended so Revert can restore it.
  $fresh && : > "$_TUNING_PREV"
  while IFS= read -r k; do
    if ! $fresh && grep -q "^sysctl ${k}=" "$_TUNING_PREV" 2>/dev/null; then continue; fi
    v=$(sysctl -n "$k" 2>/dev/null) && echo "sysctl ${k}=${v}" >> "$_TUNING_PREV"
  done < <(grep -oE '^[a-z0-9_.]+[[:space:]]*=' "$1" | tr -d ' =')
  if $fresh; then
    local thp
    for thp in enabled defrag; do
      v=$(sed -n 's/.*\[\([a-z]*\)\].*/\1/p' "/sys/kernel/mm/transparent_hugepage/${thp}" 2>/dev/null)
      [[ -n "$v" ]] && echo "thp_${thp} ${v}" >> "$_TUNING_PREV"
    done
  fi
  chmod 600 "$_TUNING_PREV"
}

_tuning_restore() {
  local line
  if [[ -f "$_TUNING_PREV" ]]; then
    while IFS= read -r line; do
      case "$line" in
        "sysctl "*)     sysctl -w "${line#sysctl }" &>/dev/null || true ;;
        "thp_enabled "*) echo "${line#thp_enabled }" > /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null || true ;;
        "thp_defrag "*)  echo "${line#thp_defrag }"  > /sys/kernel/mm/transparent_hugepage/defrag  2>/dev/null || true ;;
      esac
    done < "$_TUNING_PREV"
    rm -f "$_TUNING_PREV"
    success "Restored the values that were active before tuning."
  else
    # Tuned by an older Friendbox — no snapshot exists. Fall back to the common
    # kernel defaults. THP is left alone: its default depends on the kernel build,
    # and it returns to that default on the next reboot once the service is gone.
    sysctl vm.swappiness=60 vm.dirty_ratio=20 vm.dirty_background_ratio=10 \
           vm.vfs_cache_pressure=100 vm.overcommit_memory=0 \
           net.core.rmem_max=212992 net.core.wmem_max=212992 \
           net.ipv4.tcp_fastopen=0 fs.inotify.max_user_watches=8192 \
           fs.inotify.max_user_instances=128 &>/dev/null || true
    info "No pre-tuning snapshot found — applied common defaults. THP returns to its default on reboot."
  fi
  _reapply_friendbox_sysctls    # QUIC buffer + zram settings are independent of option 19
}

# Network sysctls that only exist when the kernel supports them. Appended to the conf (so they
# persist) and the needed modules are listed in modules-load.d, because systemd-sysctl runs at
# boot and a key whose module is not loaded yet would silently fail.
#   • BBR + fq: much better throughput than CUBIC for remote Plex/Jellyfin viewers on lossy or
#     high-latency links. default_qdisc applies to a NIC when it is next brought up (reboot).
#   • tcp_slow_start_after_idle=0: a stream that pauses and resumes keeps its congestion window.
#   • nf_conntrack_max: torrent clients with thousands of peers can fill the tracking table, and
#     the kernel then drops packets ("nf_conntrack: table full"). Raised only if currently lower.
_tuning_net_extras() {
  local conf="$1" mods=() cur
  modprobe tcp_bbr 2>/dev/null || true
  {
    echo ""
    echo "# ── Network congestion control and connection tracking ─────────────────────────"
    if grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
      mods+=(tcp_bbr)
      echo "net.core.default_qdisc = fq"
      echo "net.ipv4.tcp_congestion_control = bbr"
    fi
    echo "net.ipv4.tcp_slow_start_after_idle = 0"
    modprobe nf_conntrack 2>/dev/null || true
    if [[ -r /proc/sys/net/netfilter/nf_conntrack_max ]]; then
      mods+=(nf_conntrack)
      cur=$(cat /proc/sys/net/netfilter/nf_conntrack_max 2>/dev/null || echo 0)
      [[ "$cur" =~ ^[0-9]+$ ]] || cur=0
      (( cur < 524288 )) && echo "net.netfilter.nf_conntrack_max = 524288"
    fi
  } >> "$conf"
  if [[ ${#mods[@]} -gt 0 ]]; then
    mkdir -p /etc/modules-load.d
    { echo "# Friendbox: modules needed by /etc/sysctl.d/99-friendbox.conf"; printf '%s\n' "${mods[@]}"; } > "$_NET_MODLOAD"
  else
    rm -f "$_NET_MODLOAD"
  fi
}

_tuning_apply() {
  echo ""
  echo -e "${BOLD}Applying Friendbox system tunings...${RESET}"
  echo ""

  cat > "$_SYSCTL_CONF" << 'SYSCTLEOF'
# =============================================================================
#  Friendbox system performance tuning
#  Managed by: sudo friendbox → option 19
#  To remove: sudo friendbox → option 19 → Revert
# =============================================================================

# ── Memory management ─────────────────────────────────────────────────────────

# Reduce swap aggressiveness. Default 60 causes heavy swapping under moderate
# memory pressure, killing Plex/Jellyfin transcode performance. Value 10 means
# the kernel only swaps when RAM is nearly exhausted.
vm.swappiness = 10

# Reduce dirty page ratio before writes block applications. Default 20% means
# up to 20% of RAM can buffer unwritten data — on 16GB that is 3.2GB. Lower
# values mean more frequent small flushes, reducing write spikes that stall
# Sonarr/Radarr SQLite writes and torrent completion handling.
vm.dirty_ratio = 5

# % of RAM at which background writeback starts. Pairs with dirty_ratio.
# More proactive flushing reduces the chance of hitting dirty_ratio and
# causing application-blocking writes.
vm.dirty_background_ratio = 3

# Reduce kernel eagerness to reclaim dentry/inode cache. Default 100 treats
# directory metadata the same as file data for reclaim. Sonarr/Radarr scan
# media directories repeatedly — keeping dentries cached is a clear win.
vm.vfs_cache_pressure = 50

# Allow memory overcommit. Docker (and databases like MongoDB/Redis inside
# UniFi) rely on fork-based copy-on-write which requires overcommit. Value 1
# prevents spurious OOM kills on fork-heavy container workloads.
vm.overcommit_memory = 1

# ── Network buffers ───────────────────────────────────────────────────────────

# Maximum socket receive/send buffer sizes (16 MB). Traefik, torrent clients,
# and Docker overlay networking all benefit from larger socket buffers —
# reduces packet loss and retransmits on high-throughput connections.
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216

# Enable TCP Fast Open for both client (1) and server (2) roles.
# Reduces round-trip latency for repeated short-lived TCP connections —
# relevant for Traefik health checks, container-to-container HTTP calls.
net.ipv4.tcp_fastopen = 3

# ── File watching ─────────────────────────────────────────────────────────────

# Maximum inotify watches per user. Default 8192 is exhausted quickly when
# Home Assistant, Sonarr, Radarr, and other containers each monitor large
# directory trees. Memory cost is ~32 bytes per watch (16 MB total at max).
fs.inotify.max_user_watches = 524288

# Maximum inotify instances per user. Each container process that uses inotify
# consumes one instance. 128 is easily exhausted with 10+ active containers.
fs.inotify.max_user_instances = 512
SYSCTLEOF

  _tuning_net_extras "$_SYSCTL_CONF"

  # zram swap is compressed RAM — a disk-swap-style swappiness of 10 would leave it unused.
  if [[ -f "$_ZRAM_SYSCTL" ]]; then sed -i 's/^vm\.swappiness *=.*/vm.swappiness = 100/' "$_SYSCTL_CONF"; fi

  _tuning_snapshot "$_SYSCTL_CONF"   # record pre-tuning values before they change

  # Apply immediately (no reboot needed)
  if sysctl -p "$_SYSCTL_CONF" 2>/dev/null; then
    success "sysctl settings applied and written to ${_SYSCTL_CONF}"
  else
    warn "sysctl -p returned errors — some settings may not have applied."
    warn "Check: sudo sysctl -p ${_SYSCTL_CONF}"
  fi

  # ── Transparent Huge Pages ───────────────────────────────────────────────────
  # THP 'always' causes latency spikes during hugepage collapse in database
  # containers (MongoDB inside UniFi, SQLite in Sonarr/Radarr). MongoDB and
  # Redis both recommend disabling THP or using 'madvise'. 'madvise' lets apps
  # that genuinely benefit from THP opt in via madvise(MADV_HUGEPAGE).
  echo madvise > /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null || true
  echo madvise > /sys/kernel/mm/transparent_hugepage/defrag  2>/dev/null || true

  # Persist THP setting across reboots via a systemd one-shot service.
  # /sys/kernel/mm/... is a runtime interface that resets after reboot.
  cat > "$_THP_SYSTEMD" << 'SVCEOF'
[Unit]
Description=Friendbox — disable Transparent HugePages (madvise)
Documentation=https://github.com/xkronusx/friendbox
After=sysinit.target local-fs.target
DefaultDependencies=no

[Service]
Type=oneshot
ExecStart=/bin/sh -c "echo madvise > /sys/kernel/mm/transparent_hugepage/enabled; echo madvise > /sys/kernel/mm/transparent_hugepage/defrag"
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
SVCEOF

  systemctl daemon-reload 2>/dev/null || true
  systemctl enable --now friendbox-thp.service 2>/dev/null     && success "Transparent HugePages set to madvise (persistent via systemd)"     || warn "Could not enable THP service — THP set for this session only."

  # ── Docker daemon.json ─────────────────────────────────────────────────────
  # Increase max-concurrent-downloads from 3 (default) to 6.
  # Doubles the number of image layers pulled in parallel, visibly cutting
  # first-install time for large images like binhex/arch-delugevpn and Jellyfin.
  local _daemon_dir
  _daemon_dir=$(dirname "$_DOCKER_DAEMON")
  mkdir -p "$_daemon_dir"
  # userland-proxy=false: Docker otherwise starts a docker-proxy process per published port
  # (and per IP family — up to ~100 for the full stack). With it off, the kernel's iptables
  # DNAT forwards traffic directly. Only set when the user has not chosen a value themselves.
  # Unlike max-concurrent-downloads this option is NOT reloadable — it needs a restart.
  local _up_set=false _up_out _log_set=false
  if [[ -f "$_DOCKER_DAEMON" ]]; then
    # Merge into existing daemon.json using Python — preserve any user settings.
    if _up_out=$(python3 - "$_DOCKER_DAEMON" << 'DAEMONEOF'
import json, sys
path = sys.argv[1]
try:
    with open(path) as f:
        cfg = json.load(f)
except Exception:
    cfg = {}
cfg["max-concurrent-downloads"] = 6
if "userland-proxy" not in cfg:
    cfg["userland-proxy"] = False
    print("USERLAND_SET")
# Cap container logs for containers created outside the compose file (Portainer, docker run).
# Only when the user has not chosen a log driver/options themselves.
if "log-driver" not in cfg and "log-opts" not in cfg:
    cfg["log-driver"] = "json-file"
    cfg["log-opts"] = {"max-size": "10m", "max-file": "3"}
    print("LOGOPTS_SET")
with open(path, "w") as f:
    json.dump(cfg, f, indent=2)
    f.write("\n")
DAEMONEOF
    ); then
      success "daemon.json updated (max-concurrent-downloads=6, userland-proxy=false)"
      [[ "$_up_out" == *USERLAND_SET* ]] && _up_set=true
      [[ "$_up_out" == *LOGOPTS_SET*  ]] && _log_set=true
    else
      warn "Could not update ${_DOCKER_DAEMON} — Docker daemon settings not changed."
    fi
  else
    printf '{\n  "max-concurrent-downloads": 6,\n  "userland-proxy": false,\n  "log-driver": "json-file",\n  "log-opts": {\n    "max-size": "10m",\n    "max-file": "3"\n  }\n}\n' > "$_DOCKER_DAEMON"
    _up_set=true; _log_set=true
    success "daemon.json created (max-concurrent-downloads=6, userland-proxy=false)"
  fi
  if [[ "$_up_set" == "true" ]]; then touch "$_USERLAND_MARK" 2>/dev/null || true; fi
  if [[ "$_log_set" == "true" ]]; then touch "$_LOGOPTS_MARK" 2>/dev/null || true; fi
  # Reload picks up max-concurrent-downloads (no container restart needed).
  if ! systemctl reload docker 2>/dev/null; then
    warn "Could not reload the Docker daemon — settings will apply on the next Docker restart."
  fi
  if [[ "$_up_set" == "true" || "$_log_set" == "true" ]]; then
    echo ""
    [[ "$_up_set"  == "true" ]] && warn "userland-proxy=false only takes effect after Docker is restarted."
    [[ "$_log_set" == "true" ]] && warn "Log limits (10m x 3 files) apply to containers created after a Docker restart."
    warn "Restarting Docker restarts ALL containers (usually 30–60 s; they come back automatically)."
    read -rp "  Restart Docker now? [y/N] " _rd
    if [[ "${_rd:-n}" =~ ^[Yy]$ ]]; then
      systemctl restart docker 2>/dev/null \
        && success "Docker restarted — new daemon settings active." \
        || warn "Could not restart Docker — it will apply on the next restart or reboot."
    else
      info "Not restarting now — these settings apply at the next Docker restart or reboot."
    fi
  fi

  echo ""
  success "All tunings applied. Changes take effect immediately and persist across reboots."
  info "To review: sudo sysctl -a | grep -E 'swappiness|dirty|vfs_cache|overcommit|rmem|wmem|fastopen|inotify'"
  info "To revert: run this menu again and choose 'Revert to defaults'."
}

_tuning_revert() {
  echo ""
  info "Reverting Friendbox system tunings to kernel defaults..."

  if [[ -f "$_SYSCTL_CONF" ]]; then
    rm -f "$_SYSCTL_CONF"
    success "Removed ${_SYSCTL_CONF}"
  fi

  # Removing the conf only affects the next boot — restore the live values now.
  _tuning_restore
  rm -f "$_NET_MODLOAD"

  if [[ -f "$_THP_SYSTEMD" ]]; then
    systemctl disable --now friendbox-thp.service 2>/dev/null || true
    rm -f "$_THP_SYSTEMD"
    systemctl daemon-reload 2>/dev/null || true
    success "Removed THP systemd service"
  fi

  # Revert daemon.json — remove the max-concurrent-downloads key if we set it.
  if [[ -f "$_DOCKER_DAEMON" ]]; then
    if python3 - "$_DOCKER_DAEMON" "$_USERLAND_MARK" "$_LOGOPTS_MARK" << 'DAEMONEOF'
import json, sys, os
path = sys.argv[1]
try:
    with open(path) as f:
        cfg = json.load(f)
except Exception:
    cfg = {}
cfg.pop("max-concurrent-downloads", None)
if len(sys.argv) > 2 and os.path.exists(sys.argv[2]):
    cfg.pop("userland-proxy", None)      # only if Friendbox set it
if len(sys.argv) > 3 and os.path.exists(sys.argv[3]):
    cfg.pop("log-driver", None)          # only if Friendbox set them
    cfg.pop("log-opts", None)
if cfg:
    with open(path, "w") as f:
        json.dump(cfg, f, indent=2)
        f.write("\n")
else:
    os.remove(path)
DAEMONEOF
    then
      rm -f "$_USERLAND_MARK" "$_LOGOPTS_MARK"
      success "daemon.json reverted (Friendbox settings removed; userland-proxy reverts at the next Docker restart)"
    else
      warn "Could not revert ${_DOCKER_DAEMON}"
    fi
    systemctl reload docker 2>/dev/null || systemctl restart docker 2>/dev/null || true
  fi

  success "All tunings reverted to kernel defaults."
}

_tuning_docker_prune() {
  echo ""
  echo -e "${BOLD}Docker Image Prune${RESET}"
  echo ""

  # Show current disk usage before pruning
  local before
  before=$(docker system df 2>/dev/null || echo "  (docker system df unavailable)")
  echo -e "  ${BOLD}Current Docker disk usage:${RESET}"
  echo "$before" | while IFS= read -r line; do echo "    $line"; done
  echo ""

  # Dangling images = untagged layers left over after pulls and updates.
  # These are safe to remove — they are not referenced by any container.
  local dangling
  dangling=$(docker images -f "dangling=true" -q 2>/dev/null | wc -l || echo 0)
  if [[ "$dangling" -eq 0 ]]; then
    info "No dangling image layers to remove."
  else
    info "Found ${dangling} dangling image layer(s). Removing..."
    docker image prune -f 2>/dev/null && success "Dangling layers removed." || warn "Prune returned errors."
  fi

  # Unused images = pulled images not referenced by any container (running or stopped).
  # These are safe to remove for containers not currently selected in Friendbox,
  # but removing an image for a RUNNING container would cause issues.
  # We only prune dangling by default; unused requires explicit confirmation.
  echo ""
  local unused
  unused=$(docker images --filter "dangling=false" -q 2>/dev/null)
  local unused_count
  unused_count=$(echo "$unused" | grep -c . 2>/dev/null || echo 0)
  if [[ "$unused_count" -gt 0 ]]; then
    info "There are also ${unused_count} non-dangling image(s) that could be pruned."
    warn "WARNING: This includes images for containers that are currently stopped."
    warn "Pruning unused images means those containers must re-pull on next start."
    echo ""
    read -rp "  Also prune ALL unused images (not just dangling)? [y/N] " _prune_all
    if [[ "$_prune_all" =~ ^[Yy]$ ]]; then
      docker image prune -a -f 2>/dev/null \
        && success "All unused images removed." \
        || warn "Prune returned errors — some images may be in use."
    fi
  fi

  # Show reclaimed space
  echo ""
  echo -e "  ${BOLD}Docker disk usage after prune:${RESET}"
  docker system df 2>/dev/null | while IFS= read -r line; do echo "    $line"; done
}

setup_system_tuning() {
  require_root || return 1

  while true; do
    clear
    echo -e "${BOLD}${CYAN}"
    echo "╔══════════════════════════════════════════════════════════╗"
    echo "║          ⚡  System Performance Tuning                   ║"
    echo "╚══════════════════════════════════════════════════════════╝"
    echo -e "${RESET}"

    if _tuning_is_applied; then
      echo -e "  ${GREEN}✔ Kernel tunings APPLIED${RESET}"
    else
      echo -e "  ${YELLOW}○ Kernel tunings NOT applied (kernel defaults in use)${RESET}"
    fi
    if _zram_active; then
      echo -e "  ${GREEN}✔ zram swap ACTIVE${RESET}"
    else
      echo -e "  ${YELLOW}○ zram swap not active${RESET}"
    fi
    if _tuning_docker_is_applied; then
      echo -e "  ${GREEN}✔ Docker daemon tuning APPLIED${RESET}"
    else
      echo -e "  ${YELLOW}○ Docker daemon tuning NOT applied (default concurrency)${RESET}"
    fi

    echo ""
    echo -e "  ${DIM}Tunings optimised for a Docker media server workload:${RESET}"
    echo -e "  ${DIM}  vm.swappiness          60 → 10   (→ 100 while zram swap is active)${RESET}"
    echo -e "  ${DIM}  vm.dirty_ratio         20 → 5    (smaller write buffers, fewer spikes)${RESET}"
    echo -e "  ${DIM}  vm.dirty_background    10 → 3    (more proactive background flushing)${RESET}"
    echo -e "  ${DIM}  vm.vfs_cache_pressure 100 → 50   (keep directory metadata cached longer)${RESET}"
    echo -e "  ${DIM}  vm.overcommit_memory    0 → 1    (safer for Docker + MongoDB/Redis)${RESET}"
    echo -e "  ${DIM}  net.core.rmem/wmem_max 208KB→16MB (larger socket buffers for Traefik/torrents)${RESET}"
    echo -e "  ${DIM}  net.ipv4.tcp_fastopen   0 → 3    (lower TCP handshake latency)${RESET}"
    echo -e "  ${DIM}  tcp_congestion_control cubic → bbr + fq (better remote streaming on lossy links; if supported)${RESET}"
    echo -e "  ${DIM}  tcp_slow_start_after_idle 1 → 0   (paused streams keep their speed)${RESET}"
    echo -e "  ${DIM}  nf_conntrack_max       → 524288   (torrent peers can't fill the table; raised only if lower)${RESET}"
    echo -e "  ${DIM}  fs.inotify.max_watches 8K → 512K (needed for HA, Sonarr, Radarr watchers)${RESET}"
    echo -e "  ${DIM}  fs.inotify.max_instances 128→512 (more concurrent inotify users)${RESET}"
    echo -e "  ${DIM}  transparent_hugepages always→madvise (reduce DB latency spikes)${RESET}"
    echo -e "  ${DIM}  max-concurrent-downloads   3 → 6    (faster image pulls)${RESET}"
    echo -e "  ${DIM}  userland-proxy          true → false (no docker-proxy process per published port; needs a Docker restart)${RESET}"
    echo -e "  ${DIM}  log-opts          unlimited → 10m x 3 (caps logs of containers made outside compose; needs a Docker restart)${RESET}"
    echo -e "  ${DIM}                          ufw users: keep DEFAULT_FORWARD_POLICY=ACCEPT in /etc/default/ufw — with the proxy off, even${RESET}"
    echo -e "  ${DIM}                          connections from this host to a published port can depend on forwarding rules.${RESET}"
    echo ""
    echo "  1) Show current kernel values + swap + Docker status"
    echo "  2) Apply Friendbox tunings (persistent — survives reboot)"
    echo "  3) Revert to kernel defaults"
    echo "  4) Docker image prune (reclaim disk from unused layers)"
    echo "  5) zram swap: $(_zram_active && echo 'ACTIVE — choose to disable' || echo 'not active — choose to enable') (automatic by default)"
    if _is_desktop; then
      echo "  6) Desktop sleep: $(_sleep_masked && echo 'DISABLED — choose to restore' || echo 'enabled — choose to disable') (an idle desktop suspends and takes services offline)"
    else
      echo -e "  ${DIM}6) Desktop sleep: not a desktop host${RESET}"
    fi
    echo "  7) CPU performance mode: $(_cpu_perf_active && echo 'ON — choose to restore' || echo "off (now: $(_cpu_mode_current)) — choose to enable")"
    echo "  8) Spinning-disk tuning: $(_hdd_tune_active && echo 'ON — choose to remove' || echo 'off') (larger read-ahead on HDDs in the pool)"
    echo "  9) WireGuard AppArmor profiles: $(_aa_wg_state) (needed by wg-easy and VPN clients set to wireguard)"
    echo "  10) Back"
    echo ""
    read -rp "  Choice: " choice
    case "$choice" in
      1) _tuning_show_current          || true; pause ;;
      2) _tuning_apply                 || true; pause ;;
      3) _tuning_revert                || true; pause ;;
      4) _tuning_docker_prune          || true; pause ;;
      5) _zram_toggle                  || true; pause ;;
      6) if _is_desktop; then _sleep_guard_toggle || true; else warn "This host does not boot to a graphical login."; fi; pause ;;
      7) _cpu_perf_toggle              || true; pause ;;
      8) _hdd_tune_toggle              || true; pause ;;
      9) _aa_wg_toggle                 || true; pause ;;
      10) return ;;
      *) warn "Invalid choice."; sleep 1 ;;
    esac
  done
}

# =============================================================================
#  Desktop hosts, boot self-check and status report  (3.9.0)
# =============================================================================

# Read one KEY from .env without sourcing it (a bad line can never run code here).
_envget() {
  grep -m1 "^$1=" "${ENV_FILE}" 2>/dev/null | cut -d= -f2- | tr -d '"'"'"' \r'
}

# True on a host that boots to a graphical login (Ubuntu Desktop / GNOME). A desktop differs from
# a server in one way that matters here: it suspends itself when idle, which takes every service offline.
_is_desktop() {
  [[ "$(systemctl get-default 2>/dev/null)" == "graphical.target" ]] || return 1
  systemctl list-unit-files --no-legend 2>/dev/null | grep -qE '^(gdm3?|sddm|lightdm)\.service'
}

_SLEEP_UNITS=(sleep.target suspend.target hibernate.target hybrid-sleep.target)

_sleep_masked() {
  local u
  for u in "${_SLEEP_UNITS[@]}"; do
    [[ "$(systemctl is-enabled "$u" 2>/dev/null)" == "masked" ]] || return 1
  done
}

# Opt-in: stop the host suspending/hibernating. Screen blanking and the lock screen are unaffected.
# Only units Friendbox masked are ever unmasked again (marker file), so a mask the admin set
# themselves is never undone.
_sleep_guard_enable() {
  if _sleep_masked; then
    info "Sleep is already disabled on this host."
    return 0
  fi
  systemctl mask "${_SLEEP_UNITS[@]}" >/dev/null 2>&1 \
    || { warn "Could not mask the sleep targets."; return 1; }
  mkdir -p "$INSTALL_DIR" 2>/dev/null || true
  touch "${INSTALL_DIR}/.sleep_masked" 2>/dev/null || true
  success "Automatic suspend and hibernate are disabled — the server stays online while the desktop idles."
}

_sleep_guard_disable() {
  if [[ ! -f "${INSTALL_DIR}/.sleep_masked" ]]; then
    if _sleep_masked; then
      info "Sleep is masked, but not by Friendbox — leaving it as it is."
    else
      info "Friendbox has not disabled sleep on this host."
    fi
    return 0
  fi
  systemctl unmask "${_SLEEP_UNITS[@]}" >/dev/null 2>&1 || true
  rm -f "${INSTALL_DIR}/.sleep_masked"
  success "Sleep restored to the system default."
}

_sleep_guard_toggle() {
  require_root || return 1
  if _sleep_masked; then _sleep_guard_disable; else _sleep_guard_enable; fi
}

# Asked once during Full Install, desktop hosts only. Default is No: it changes how the machine behaves.
_desktop_sleep_prompt() {
  _is_desktop || return 0
  _sleep_masked && return 0
  [[ -f "${INSTALL_DIR}/.sleep_prompted" ]] && return 0
  touch "${INSTALL_DIR}/.sleep_prompted" 2>/dev/null || true
  echo ""
  echo -e "  ${BOLD}${YELLOW}Desktop detected${RESET}"
  echo -e "  ${DIM}Ubuntu Desktop suspends itself after a period of inactivity. While suspended, Jellyfin,${RESET}"
  echo -e "  ${DIM}downloads and every other service are unreachable until someone wakes the machine.${RESET}"
  echo -e "  ${DIM}Disabling suspend/hibernate keeps the server online (screen blanking still works).${RESET}"
  echo -e "  ${DIM}You can change this later: System performance tuning → option 6.${RESET}"
  local yn
  read -rp "  Disable automatic suspend/hibernate on this machine? [y/N] " yn
  if [[ "${yn:-n}" =~ ^[Yy]$ ]]; then _sleep_guard_enable || true; fi
}

# ── Disk, CPU and pressure helpers (3.10.0) ─────────────────────────────────

# Physical disks behind a path: prints "<disk> <rotational 0|1>" per disk. Follows partitions, LVM
# and RAID down to the real devices. Nothing is printed for tmpfs, network or FUSE mounts.
_base_disks_of() {
  local src
  src=$(findmnt -no SOURCE -T "$1" 2>/dev/null | head -1 | sed 's/\[.*\]$//')
  [[ -b "$src" ]] || return 1
  lsblk -snrbo NAME,TYPE,ROTA "$src" 2>/dev/null | awk '$2=="disk"{print $1, $3}'
}

# Where the *arr / Jellyfin databases live. SQLite on a spinning disk makes scans and the UI slow.
# Returns 0 = SSD or unknown disk type, 1 = reports as spinning, 2 = could not tell.
_config_disk_check() {
  local p; p=$(_envget CONFIG_ROOT); p="${p:-${CONFIG_ROOT:-/opt/friendbox/config}}"
  while [[ ! -e "$p" && "$p" != "/" ]]; do p=$(dirname "$p"); done
  local out; out=$(_base_disks_of "$p") || return 2
  [[ -n "$out" ]] || return 2
  if awk '$2==1{f=1} END{exit !f}' <<<"$out"; then _CFG_DISK=$(awk '$2==1{print $1; exit}' <<<"$out"); return 1; fi
  _CFG_DISK=$(awk 'NR==1{print $1}' <<<"$out"); return 0
}

_config_disk_note() {
  _config_disk_check; local rc=$?
  if [[ $rc -eq 1 ]]; then
    echo ""
    warn "The config folder sits on a disk that reports as spinning (${_CFG_DISK})."
    warn "Sonarr, Radarr, Prowlarr and Jellyfin keep databases there; on an HDD scans and the web UI are noticeably slower."
    warn "Best: put CONFIG_ROOT on an SSD (menu 3). Virtual machines often report SSDs as spinning — ignore this if that is you."
  fi
}

# ── CPU performance mode ──
_CPU_UNIT="/etc/systemd/system/friendbox-cpu.service"
_CPU_MARK="${INSTALL_DIR}/.cpu_perf_set"
_CPU_GOV_GLOB="/sys/devices/system/cpu/cpu*/cpufreq/scaling_governor"

# ppd = power-profiles-daemon (Ubuntu Desktop), governor = plain cpufreq, none = not adjustable (most VMs)
_cpu_mode_kind() {
  if command -v powerprofilesctl >/dev/null 2>&1 && powerprofilesctl list 2>/dev/null | grep -q 'performance:'; then echo ppd
  elif compgen -G "$_CPU_GOV_GLOB" >/dev/null; then echo governor
  else echo none; fi
}
_cpu_mode_current() {
  case "$(_cpu_mode_kind)" in
    ppd) powerprofilesctl get 2>/dev/null ;;
    governor) cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null ;;
    *) echo "n/a" ;;
  esac
}
_cpu_perf_active() { [[ -f "$_CPU_MARK" ]] && [[ "$(_cpu_mode_current)" == "performance" ]]; }

_cpu_perf_enable() {
  local kind prev; kind=$(_cpu_mode_kind)
  case "$kind" in
    none) warn "This host has no adjustable CPU frequency control (typical for a VM) — nothing to do."; return 1 ;;
    ppd)
      prev=$(_cpu_mode_current)
      [[ -f "$_CPU_MARK" ]] || { mkdir -p "$INSTALL_DIR"; printf 'kind=ppd\nprev=%s\n' "$prev" > "$_CPU_MARK"; }
      powerprofilesctl set performance >/dev/null 2>&1 || { rm -f "$_CPU_MARK"; warn "powerprofilesctl refused 'performance' (the hardware may not allow it)."; return 1; }
      ;;
    governor)
      grep -qw performance /sys/devices/system/cpu/cpu0/cpufreq/scaling_available_governors 2>/dev/null \
        || { warn "The 'performance' governor is not available with this CPU driver."; return 1; }
      prev=$(_cpu_mode_current)
      [[ -f "$_CPU_MARK" ]] || { mkdir -p "$INSTALL_DIR"; printf 'kind=governor\nprev=%s\n' "$prev" > "$_CPU_MARK"; }
      cat > "$_CPU_UNIT" <<'CPUUNITEOF'
[Unit]
Description=Friendbox CPU performance governor
# Default dependencies only: no explicit ordering against local-fs/swap/tmp targets, so this
# unit cannot take part in an ordering cycle.

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c 'for f in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do [ -w "$f" ] && echo performance > "$f"; done; true'

[Install]
WantedBy=multi-user.target
CPUUNITEOF
      systemctl daemon-reload >/dev/null 2>&1 || true
      systemctl enable --now friendbox-cpu.service >/dev/null 2>&1 || { warn "Could not start friendbox-cpu.service."; return 1; }
      ;;
  esac
  success "CPU performance mode on (was: ${prev:-unknown}). Faster response to transcodes and scans; slightly higher idle power."
}

_cpu_perf_disable() {
  [[ -f "$_CPU_MARK" ]] || { info "Friendbox has not changed the CPU mode on this host."; return 0; }
  local kind prev f
  kind=$(grep -m1 '^kind=' "$_CPU_MARK" | cut -d= -f2); prev=$(grep -m1 '^prev=' "$_CPU_MARK" | cut -d= -f2)
  if [[ "$kind" == "ppd" ]]; then
    [[ -n "$prev" ]] && powerprofilesctl set "$prev" >/dev/null 2>&1 || true
  else
    systemctl disable --now friendbox-cpu.service >/dev/null 2>&1 || true
    rm -f "$_CPU_UNIT"; systemctl daemon-reload >/dev/null 2>&1 || true
    if [[ -n "$prev" ]]; then
      for f in $_CPU_GOV_GLOB; do [[ -w "$f" ]] && echo "$prev" > "$f" 2>/dev/null || true; done
    fi
  fi
  rm -f "$_CPU_MARK"
  success "CPU mode restored to ${prev:-the system default}."
}
_cpu_perf_toggle() { require_root || return 1; if _cpu_perf_active; then _cpu_perf_disable; else _cpu_perf_enable; fi; }

# ── Spinning-disk read-ahead and scheduler ──
_HDD_RULES="/etc/udev/rules.d/60-friendbox-hdd.rules"
_HDD_PREV="${INSTALL_DIR}/.hdd_prev"

# "disk serial" for each spinning disk behind a pool branch (or MEDIA_ROOT on a single drive)
_hdd_targets() {
  local -a paths=() ; local k m
  _mergerfs_load_modes 2>/dev/null || true
  for k in "${!DISK_MODES[@]}"; do paths+=("$k"); done
  if [[ ${#paths[@]} -eq 0 ]]; then m=$(_envget MEDIA_ROOT); [[ -n "$m" ]] && paths+=("$m"); fi
  local p d r
  for p in "${paths[@]}"; do
    while read -r d r; do
      [[ "$r" == 1 ]] || continue
      echo "$d $(udevadm info -q property -n "/dev/$d" 2>/dev/null | sed -n 's/^ID_SERIAL=//p' | head -1)"
    done < <(_base_disks_of "$p")
  done | sort -u
}

_hdd_tune_active() { [[ -f "$_HDD_RULES" ]]; }

_hdd_tune_apply() {
  require_root || return 1
  local ra; ra=$(_envget HDD_READAHEAD_KB); ra="${ra:-2048}"
  [[ "$ra" =~ ^[0-9]+$ ]] && (( ra >= 128 && ra <= 16384 )) || { warn "HDD_READAHEAD_KB='${ra}' is not 128-16384; using 2048."; ra=2048; }
  local targets; targets=$(_hdd_targets)
  if [[ -z "$targets" ]]; then
    info "No spinning disks found behind the media pool — nothing to tune."
    return 0
  fi
  local d serial q rules="" n=0
  while read -r d serial; do
    [[ -n "$d" ]] || continue
    q="/sys/block/${d}/queue"
    [[ -d "$q" ]] || continue
    if ! grep -q "^${d} " "$_HDD_PREV" 2>/dev/null; then
      mkdir -p "$INSTALL_DIR"
      echo "${d} $(cat "$q/read_ahead_kb" 2>/dev/null) $(sed -n 's/.*\[\(.*\)\].*/\1/p' "$q/scheduler" 2>/dev/null)" >> "$_HDD_PREV"
    fi
    echo "$ra" > "$q/read_ahead_kb" 2>/dev/null || warn "Could not set read-ahead on ${d}."
    grep -qw mq-deadline "$q/scheduler" 2>/dev/null && { echo mq-deadline > "$q/scheduler" 2>/dev/null || true; }
    if [[ -n "$serial" ]]; then
      rules+="ACTION==\"add|change\", SUBSYSTEM==\"block\", ENV{DEVTYPE}==\"disk\", ENV{ID_SERIAL}==\"${serial}\", ATTR{queue/rotational}==\"1\", ATTR{queue/read_ahead_kb}=\"${ra}\", ATTR{queue/scheduler}=\"mq-deadline\""$'\n'
    else
      warn "${d} has no serial number, so the setting cannot be made permanent for it (applies until reboot)."
    fi
    n=$((n+1)); info "  ${d}: read-ahead ${ra} KB, scheduler mq-deadline"
  done <<<"$targets"
  if [[ -n "$rules" ]]; then
    printf '# Written by Friendbox: larger read-ahead for spinning pool disks\n%s' "$rules" > "$_HDD_RULES"
    udevadm control --reload >/dev/null 2>&1 || true
  fi
  success "Tuned ${n} spinning disk(s). Revert any time from the same menu entry."
}

_hdd_tune_revert() {
  require_root || return 1
  local d ra sched q
  if [[ -f "$_HDD_PREV" ]]; then
    while read -r d ra sched; do
      q="/sys/block/${d}/queue"; [[ -d "$q" ]] || continue
      [[ -n "$ra" ]] && echo "$ra" > "$q/read_ahead_kb" 2>/dev/null || true
      [[ -n "$sched" ]] && echo "$sched" > "$q/scheduler" 2>/dev/null || true
    done < "$_HDD_PREV"
  fi
  rm -f "$_HDD_RULES" "$_HDD_PREV"
  udevadm control --reload >/dev/null 2>&1 || true
  success "Spinning-disk tuning removed and the previous values restored."
}
_hdd_tune_toggle() { require_root || return 1; if _hdd_tune_active; then _hdd_tune_revert; else _hdd_tune_apply; fi; }

# Average pressure over the last 60 s from /proc/pressure/<res> (kernel PSI): "some" or "full".
_psi() { sed -n "s/^$2 .*avg60=\([0-9.]*\).*/\1/p" "${_PSI_ROOT:-}/proc/pressure/$1" 2>/dev/null | head -1; }
_psi_line() {  # label resource kind
  local v; v=$(_psi "$2" "$3"); [[ -n "$v" ]] || return 0
  if awk -v v="$v" 'BEGIN{exit !(v>=10)}'; then
    echo -e "    $1  ${YELLOW}${v}%${RESET}  (stalled over 10% of the last minute)"
  else
    echo "    $1  ${v}%"
  fi
}

# SSDs under the config folder and the media pool that can discard (TRIM). Prints "<disk>" per line.
# _TRIM_SYS is a test hook for /sys/block.
_ssd_disks() {
  local -a paths=(); local k m c p d r
  _mergerfs_load_modes 2>/dev/null || true
  for k in "${!DISK_MODES[@]}"; do paths+=("$k"); done
  if [[ ${#paths[@]} -eq 0 ]]; then m=$(_envget MEDIA_ROOT); [[ -n "$m" ]] && paths+=("$m"); fi
  c=$(_envget CONFIG_ROOT); paths+=("${c:-/opt/friendbox/config}")
  for p in "${paths[@]}"; do
    while [[ ! -e "$p" && "$p" != "/" && -n "$p" ]]; do p=$(dirname "$p"); done
    while read -r d r; do
      [[ "$r" == 0 ]] || continue
      [[ "$(cat "${_TRIM_SYS:-/sys/block}/${d}/queue/discard_max_bytes" 2>/dev/null || echo 0)" -gt 0 ]] && echo "$d"
    done < <(_base_disks_of "$p")
  done | sort -u
}

# 0 = fine (or nothing to trim), 1 = SSDs found but fstrim.timer is off. Sets _TRIM_DISKS.
_trim_check() {
  _TRIM_DISKS=$(_ssd_disks | tr '\n' ' '); _TRIM_DISKS="${_TRIM_DISKS% }"
  [[ -n "$_TRIM_DISKS" ]] || return 0
  systemctl is-enabled fstrim.timer >/dev/null 2>&1 && return 0
  return 1
}

_perf_report() {
  local v ok="${GREEN}✔${RESET}" no="${YELLOW}○${RESET}"
  echo -e "  ${BOLD}Performance${RESET}"

  _config_disk_check; case $? in
    0) echo -e "    Config disk  ${ok} ${_CFG_DISK} (not spinning)" ;;
    1) echo -e "    Config disk  ${no} ${_CFG_DISK} reports as spinning — databases will be slow (VMs often misreport)" ;;
    *) echo "    Config disk  could not be determined" ;;
  esac

  _trim_check; case $? in
    0) if [[ -n "$_TRIM_DISKS" ]]; then echo -e "    SSD TRIM     ${ok} fstrim.timer is on (${_TRIM_DISKS})"
       else echo "    SSD TRIM     no SSDs under the config folder or media pool"; fi ;;
    *) echo -e "    SSD TRIM     ${no} SSD(s) ${_TRIM_DISKS} but fstrim.timer is off — run: sudo systemctl enable --now fstrim.timer" ;;
  esac

  v=$(_cpu_mode_current)
  if _cpu_perf_active; then echo -e "    CPU mode     ${ok} performance (set by Friendbox)"
  elif [[ "$(_cpu_mode_kind)" == none ]]; then echo "    CPU mode     not adjustable on this host"
  else echo -e "    CPU mode     ${no} ${v} (menu 19 → 7 for performance)"; fi

  local nt; nt=$(_hdd_targets 2>/dev/null | grep -c . || true)
  if _hdd_tune_active; then echo -e "    HDD tuning   ${ok} read-ahead raised on spinning pool disks"
  elif (( nt > 0 )); then echo -e "    HDD tuning   ${no} ${nt} spinning pool disk(s) not tuned (menu 19 → 8)"
  else echo "    HDD tuning   no spinning pool disks found"; fi

  _psi_line "CPU pressure   " cpu some
  _psi_line "Memory pressure" memory some
  _psi_line "I/O pressure   " io some
  _psi_line "I/O stall (all)" io full
  v=$(awk '/^MemAvailable/{a=$2} /^MemTotal/{t=$2} /^SwapTotal/{st=$2} /^SwapFree/{sf=$2} END{printf "%.1f GiB free of %.1f GiB, swap used %.1f GiB", a/1048576, t/1048576, (st-sf)/1048576}' /proc/meminfo 2>/dev/null)
  [[ -n "$v" ]] && echo "    Memory       ${v}"
  echo "    Load average $(cut -d' ' -f1-3 /proc/loadavg 2>/dev/null) on $(nproc 2>/dev/null || echo '?') CPUs"
  local p
  for p in "$(_envget CONFIG_ROOT)" "$(_envget MEDIA_ROOT)"; do
    [[ -n "$p" && -d "$p" ]] && echo "    Disk use     $p  $(df -h --output=pcent,avail "$p" 2>/dev/null | tail -1 | awk '{print $1" used, "$2" free"}')"
  done
  if command -v docker >/dev/null 2>&1; then
    local top; top=$(timeout 15 docker stats --no-stream --format '{{.CPUPerc}}|{{.Name}}|{{.MemUsage}}' 2>/dev/null \
      | sed 's/%|/|/' | sort -t'|' -k1 -rn | head -3 || true)
    if [[ -n "$top" ]]; then
      echo "    Busiest      (CPU %, container, memory)"
      while IFS='|' read -r c n m; do printf '                 %5s%%  %-18s %s\n' "$c" "$n" "${m%% /*}"; done <<<"$top"
    fi
  fi
  echo ""
}

# ── WireGuard containers and the host's AppArmor profiles (3.10.1) ──────────
# Ubuntu ships an enforcing AppArmor profile for `wg-quick` (the separate `wg` profile was not seen to block anything). It attaches by program path, so they
# also confine the wg-quick inside a container, even an unconfined/privileged one. It only allows
# the host's /etc/wireguard, so the container cannot read /config/wireguard/wg0.conf and the tunnel never
# comes up ("wg-quick: line 40: /config/wireguard/wg0.conf: Permission denied" in the container log).
_AA_DIR="${_AA_ROOT:-}/etc/apparmor.d"
_AA_PROFILES="${_AA_ROOT:-}/sys/kernel/security/apparmor/profiles"
_AA_MARK="${INSTALL_DIR}/.apparmor_wg_disabled"

# True when a container that runs wg-quick is selected: wg-easy always, the VPN clients only on WireGuard.
_wg_container_selected() {
  [[ -f "$SELECTED_FILE" ]] || return 1
  grep -qx 'wgeasy' "$SELECTED_FILE" && return 0
  if grep -qxE 'qbittorrentvpn|delugevpn' "$SELECTED_FILE"; then
    local c; c=$(_envget VPN_CLIENT); [[ "${c,,}" == "wireguard" ]] && return 0
  fi
  return 1
}

# Name of the enforcing top-level wg-quick profile (its //ip, //nft, //sysctl children live in the same file). Needs root to read; empty output otherwise.
_aa_wg_enforcing() {
  [[ -r "$_AA_PROFILES" ]] || return 0
  awk '$1=="wg-quick" && $2=="(enforce)"{print $1}' "$_AA_PROFILES" | sort -u
}

# Running containers that need a restart after the profiles change.
_wg_running_containers() {
  command -v docker >/dev/null 2>&1 || return 0
  local c vc; vc=$(_envget VPN_CLIENT); vc="${vc,,}"
  for c in wgeasy qbittorrentvpn delugevpn; do
    [[ "$c" != wgeasy && "$vc" != wireguard ]] && continue
    docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "$c" && echo "$c"
  done
  return 0
}

_aa_wg_disable() {
  require_root || return 1
  local n f changed=() c
  for n in $(_aa_wg_enforcing); do
    f="${_AA_DIR}/${n}"
    if [[ ! -f "$f" ]]; then warn "Profile file ${f} not found — cannot turn off '${n}'."; continue; fi
    mkdir -p "${_AA_DIR}/disable"
    ln -sf "$f" "${_AA_DIR}/disable/${n}"
    if apparmor_parser -R "$f" >/dev/null 2>&1; then
      changed+=("$n")
    else
      rm -f "${_AA_DIR}/disable/${n}"; warn "Could not unload the '${n}' profile."
    fi
  done
  if [[ ${#changed[@]} -eq 0 ]]; then info "No enforcing wg-quick profile to turn off."; return 0; fi
  mkdir -p "$INSTALL_DIR"
  { [[ -f "$_AA_MARK" ]] && cat "$_AA_MARK"; printf '%s\n' "${changed[@]}"; } | sort -u > "${_AA_MARK}.new" && mv "${_AA_MARK}.new" "$_AA_MARK"
  success "Turned off the AppArmor profile(s): ${changed[*]} (host-wide, survives reboots; undo from the same menu entry)."
  for c in $(_wg_running_containers); do
    info "Restarting ${c} so it retries the tunnel..."; docker restart "$c" >/dev/null 2>&1 || warn "Could not restart ${c}."
  done
}

_aa_wg_restore() {
  [[ -f "$_AA_MARK" ]] || return 0
  local n f
  while read -r n; do
    [[ -n "$n" ]] || continue
    f="${_AA_DIR}/${n}"
    rm -f "${_AA_DIR}/disable/${n}"
    [[ -f "$f" ]] && apparmor_parser -r "$f" >/dev/null 2>&1 || true
  done < "$_AA_MARK"
  rm -f "$_AA_MARK"
  success "AppArmor wg-quick profiles restored."
}

_aa_wg_state() {
  if [[ -f "$_AA_MARK" ]]; then echo "OFF (turned off by Friendbox: $(tr '\n' ' ' < "$_AA_MARK"))"
  elif [[ ! -r "$_AA_PROFILES" ]]; then echo "unknown (needs root)"
  elif [[ -n "$(_aa_wg_enforcing)" ]]; then echo "ENFORCING ($(_aa_wg_enforcing | tr '\n' ' '))"
  else echo "not enforcing"; fi
}

_aa_wg_toggle() {
  require_root || return 1
  if [[ -f "$_AA_MARK" ]]; then _aa_wg_restore
  elif [[ -n "$(_aa_wg_enforcing)" ]]; then _aa_wg_disable
  else info "Nothing to do: no enforcing wg-quick AppArmor profile on this host."; fi
}

_aa_wg_explain() {
  echo -e "  ${BOLD}${YELLOW}WireGuard and AppArmor${RESET}"
  echo -e "  ${DIM}Ubuntu's AppArmor profile for wg-quick (${1}) is enforcing. It also applies inside containers and${RESET}"
  echo -e "  ${DIM}blocks them from reading their own WireGuard config, so the VPN tunnel never starts${RESET}"
  echo -e "  ${DIM}(log: 'wg-quick: ... wg0.conf: Permission denied'). Turning the profile off affects only the${RESET}"
  echo -e "  ${DIM}wg-quick program; the rest of AppArmor stays on. Undo: tuning menu → 9.${RESET}"
}

# Full Install: asked once, before any container starts. Default Yes — without it the WireGuard container cannot work.
_aa_wg_prompt() {
  _wg_container_selected || return 0
  local prof; prof=$(_aa_wg_enforcing | tr '\n' ' '); [[ -n "$prof" ]] || return 0
  [[ -f "${INSTALL_DIR}/.apparmor_wg_prompted" ]] && return 0
  mkdir -p "$INSTALL_DIR" 2>/dev/null || true; touch "${INSTALL_DIR}/.apparmor_wg_prompted" 2>/dev/null || true
  echo ""; _aa_wg_explain "${prof% }"
  local yn; read -rp "  Turn it off now? [Y/n] " yn
  [[ "${yn:-y}" =~ ^[Nn]$ ]] && { info "Skipped. Do it later from tuning menu → 9 if a WireGuard container fails."; return 0; }
  _aa_wg_disable || true
}

# Every launch: a one-time pointer for installs that selected a WireGuard container after Full Install.
_aa_wg_notice() {
  [[ $EUID -eq 0 ]] || return 0
  _wg_container_selected || return 0
  [[ -f "${INSTALL_DIR}/.apparmor_wg_notice" ]] && return 0
  local prof; prof=$(_aa_wg_enforcing | tr '\n' ' '); [[ -n "$prof" ]] || return 0
  touch "${INSTALL_DIR}/.apparmor_wg_notice" 2>/dev/null || true
  echo ""; _aa_wg_explain "${prof% }"
  echo -e "  ${DIM}Open: System performance tuning (19) → 9.${RESET}"; echo ""
}

# Boot self-check. Looks for the class of failure behind the 3.8.3 desktop login loop:
# an ordering cycle makes systemd silently drop a job at boot. Read-only.
# _BOOT_TARGET lets tests point it at a probe target.
_SELFCHECK_PROBLEMS=0
_boot_selfcheck() {
  _SELFCHECK_PROBLEMS=0
  local out

  if ! command -v systemd-analyze >/dev/null 2>&1; then
    echo -e "  ${DIM}○ systemd-analyze not found — boot check skipped${RESET}"
    return 0
  fi

  out=$(timeout 60 systemd-analyze verify "${_BOOT_TARGET:-default.target}" 2>&1 | grep -i 'ordering cycle' || true)
  if [[ -n "$out" ]]; then
    echo -e "  ${RED}✘ Ordering cycle in the boot configuration:${RESET}"
    echo "$out" | head -5 | sed 's/^/      /'
    _SELFCHECK_PROBLEMS=$((_SELFCHECK_PROBLEMS+1))
  else
    echo -e "  ${GREEN}✔ No ordering cycles in the boot configuration${RESET}"
  fi

  out=$(journalctl -b -p 4 --no-pager -q 2>/dev/null | grep -i 'ordering cycle' | head -3 || true)
  if [[ -n "$out" ]]; then
    echo -e "  ${RED}✘ This boot logged an ordering cycle:${RESET}"
    echo "$out" | cut -c1-160 | sed 's/^/      /'
    _SELFCHECK_PROBLEMS=$((_SELFCHECK_PROBLEMS+1))
  else
    echo -e "  ${GREEN}✔ No ordering cycle logged this boot${RESET}"
  fi

  local u uf
  for u in friendbox-zram.service friendbox-thp.service; do
    uf="/etc/systemd/system/${u}"
    [[ -f "$uf" ]] || continue
    out=$(timeout 30 systemd-analyze verify "$uf" 2>&1 | grep -v '^$' | head -4 || true)
    if [[ -n "$out" ]]; then
      echo -e "  ${YELLOW}! ${u} has warnings:${RESET}"
      echo "$out" | cut -c1-160 | sed 's/^/      /'
      _SELFCHECK_PROBLEMS=$((_SELFCHECK_PROBLEMS+1))
    fi
  done

  if _wg_container_selected; then
    if [[ ! -r "$_AA_PROFILES" ]]; then
      echo -e "  ${DIM}○ AppArmor check for WireGuard containers needs root${RESET}"
    else
      out=$(_aa_wg_enforcing | tr '\n' ' ')
      if [[ -n "$out" ]]; then
        echo -e "  ${RED}✘ AppArmor profile(s) enforcing: ${out}— a WireGuard container cannot read its config (tuning menu → 9)${RESET}"
        _SELFCHECK_PROBLEMS=$((_SELFCHECK_PROBLEMS+1))
      else
        echo -e "  ${GREEN}✔ No enforcing AppArmor profile blocks WireGuard containers${RESET}"
      fi
    fi
  fi

  if [[ -f "${SELECTED_FILE:-/nonexistent}" ]] && grep -qxE 'qbittorrentvpn|delugevpn' "$SELECTED_FILE" \
     && [[ "$(_envget VPN_PROV)" == "pia" && "$(_envget VPN_CLIENT)" == "wireguard" ]]; then
    out=$(_pia_wg_endpoint_bad)
    if [[ -n "$out" ]]; then
      echo -e "  ${YELLOW}! PIA WireGuard Endpoint is not a .pvt.site name (key requests fail at random, port-forward check can reject it):${RESET}"
      echo "$out" | sed 's/^/      /'
      echo -e "      ${DIM}Fix: Service credentials (menu 5) → VPN, then redeploy the client.${RESET}"
      _SELFCHECK_PROBLEMS=$((_SELFCHECK_PROBLEMS+1))
    fi
  fi

  if ! _trim_check; then
    echo -e "  ${YELLOW}! SSD(s) ${_TRIM_DISKS} are never trimmed: fstrim.timer is off (sudo systemctl enable --now fstrim.timer)${RESET}"
    _SELFCHECK_PROBLEMS=$((_SELFCHECK_PROBLEMS+1))
  fi

  out=$(systemctl --failed --no-legend --plain 2>/dev/null | awk '{print $1}' | head -8 || true)
  if [[ -n "$out" ]]; then
    echo -e "  ${YELLOW}! Failed units:${RESET}"
    echo "$out" | sed 's/^/      /'
    _SELFCHECK_PROBLEMS=$((_SELFCHECK_PROBLEMS+1))
  else
    echo -e "  ${GREEN}✔ No failed systemd units${RESET}"
  fi
  return 0
}

# Read-only report: `friendbox --status` or main menu option 21. Works without root or a terminal
# for everything except what Docker itself restricts.
status_report() {
  local ok="${GREEN}✔${RESET}" no="${YELLOW}○${RESET}" v

  echo -e "${BOLD}${CYAN}Friendbox ${FRIENDBOX_VERSION} — status${RESET}"
  echo ""
  echo -e "  ${BOLD}System${RESET}"
  v=$(. /etc/os-release 2>/dev/null && echo "${PRETTY_NAME:-unknown}")
  echo "    OS           ${v:-unknown}, kernel $(uname -r)"
  if _is_desktop; then echo "    Host type    desktop (graphical login)"; else echo "    Host type    server / headless"; fi
  if _is_desktop; then
    if _sleep_masked; then echo -e "    Sleep        ${ok} disabled (server stays online)"
    else echo -e "    Sleep        ${no} enabled — an idle desktop may suspend and take services offline (menu 19 → 6)"; fi
  fi
  if _zram_active; then echo -e "    Swap         ${ok} zram active"
  elif _zswap_on; then echo -e "    Swap         ${no} zswap on, zram not used"
  else echo -e "    Swap         ${no} zram not active"; fi

  echo ""
  echo -e "  ${BOLD}Friendbox${RESET}"
  if ! is_installed; then
    echo -e "    ${no} Not installed yet (run option 1)"
  else
    v=$(_envget AUTO_UPDATE)
    case "${v,,}" in 0|false|no|off) echo "    Auto-update  off" ;; *) echo "    Auto-update  on" ;; esac
    if [[ -f "${INSTALL_DIR}/.last_update_check" ]]; then
      local _t _n; _t=$(cat "${INSTALL_DIR}/.last_update_check" 2>/dev/null || echo 0); _n=$(date +%s)
      [[ "$_t" =~ ^[0-9]+$ ]] && echo "    Last check   $(( (_n - _t) / 60 )) min ago"
    fi
    if [[ -f "${INSTALL_DIR}/.prev/setup.sh" ]]; then
      v=$(grep -m1 '^FRIENDBOX_VERSION=' "${INSTALL_DIR}/.prev/setup.sh" 2>/dev/null | cut -d'"' -f2)
      echo "    Rollback     version ${v:-?} saved (menu 20)"
    else
      echo "    Rollback     nothing saved"
    fi
    v=$(_envget MEDIA_ROOT)
    if [[ -n "$v" ]]; then
      echo "    Media root   $v ($(findmnt -no FSTYPE "$v" 2>/dev/null || echo 'not a mount point'))"
    fi
    if [[ -f "${INSTALL_DIR}/traefik/dynamic/tls.yml" || -f "$(_envget CONFIG_ROOT)/traefik/dynamic/tls.yml" ]]; then
      echo -e "    TLS policy   ${ok} TLS 1.2 minimum"
    fi
    echo "    Network MTU  $(_envget MEDIANET_MTU | sed 's/^$/1420 (default)/')"
  fi

  echo ""
  echo -e "  ${BOLD}Docker${RESET}"
  if command -v docker >/dev/null 2>&1; then
    echo "    Version      $(docker --version 2>/dev/null | sed 's/Docker version //; s/,.*//')"
    if [[ -f /etc/docker/daemon.json ]]; then
      grep -q '"userland-proxy": *false' /etc/docker/daemon.json 2>/dev/null \
        && echo "    daemon.json  userland-proxy off" || echo "    daemon.json  userland-proxy default"
      grep -q '"log-opts"' /etc/docker/daemon.json 2>/dev/null && echo "    daemon.json  log rotation set"
    fi
    local _ps
    if _ps=$(docker ps --format '{{.Names}}|{{.Status}}' 2>/dev/null); then
      local _run _unh
      _run=$(grep -c . <<<"$_ps" || true)
      _unh=$(grep -c '(unhealthy)' <<<"$_ps" || true)
      echo "    Containers   ${_run} running, $(grep -c '(healthy)' <<<"$_ps" || true) healthy, ${_unh} unhealthy"
      if (( _unh > 0 )); then
        grep '(unhealthy)' <<<"$_ps" | cut -d'|' -f1 | sed 's/^/                 ✘ /'
      fi
    else
      echo "    Containers   (Docker not reachable — daemon stopped, or run with sudo)"
    fi
  else
    echo -e "    ${no} Docker not installed"
  fi

  echo ""
  _perf_report
  echo -e "  ${BOLD}Boot self-check${RESET}"
  _boot_selfcheck
  echo ""
  if (( _SELFCHECK_PROBLEMS > 0 )); then
    echo -e "  ${YELLOW}${_SELFCHECK_PROBLEMS} item(s) need attention.${RESET} See Troubleshooting in the README."
    return 1
  fi
  echo -e "  ${GREEN}All checks passed.${RESET}"
  return 0
}

# =============================================================================
#  Main Menu
# =============================================================================

main_menu() {
  require_root || exit 1

  # ── Show auto-update notice if files were just refreshed from GitHub ─────────
  local notice_file="${INSTALL_DIR}/.update_notice"
  if [[ -f "$notice_file" ]]; then
    echo ""
    echo -e "${GREEN}[OK]${RESET}    Files updated from GitHub:"
    while IFS= read -r line; do
      echo -e "        ${DIM}✔ ${line}${RESET}"
    done < "$notice_file"
    rm -f "$notice_file"
    echo ""
    pause
  fi

  while true; do
    clear
    echo -e "${BOLD}${CYAN}"
    echo "╔══════════════════════════════════════════╗"
    echo "║          📦  Friendbox Manager           ║"
    echo "╚══════════════════════════════════════════╝"
    echo -e "${RESET}${DIM}  v${FRIENDBOX_VERSION}${RESET}"
    load_selected
    local count="${#SELECTED[@]}"

    # ── Install status badge ─────────────────────────────────────────────────
    if is_installed; then
      local installed_at
      installed_at=$(grep '^installed=' "$INSTALL_FLAG" 2>/dev/null | cut -d= -f2- || true)
      echo -e "  ${GREEN}✔ INSTALLED${RESET}  ${DIM}${installed_at:+since ${installed_at}}${RESET}"
    else
      echo -e "  ${YELLOW}○ NOT YET INSTALLED${RESET}  ${DIM}Run option 1 to get started.${RESET}"
    fi
    echo -e "  ${DIM}Selected containers: ${count}${RESET}"
    echo ""

    echo "  ── Setup ────────────────────────────────"
    echo "   1) Full Install (first time setup)"
    echo "   2) Select containers"
    echo "   3) Configure .env (paths, PUID, timezone)"
    echo "   4) Traefik configuration"
    echo "   5) Service credentials & hardware acceleration"
    echo "   6) DNS record manager"
    echo "   7) MergerFS storage manager"
    echo ""
    echo "  ── Operations ───────────────────────────"
    echo "   8) Provision / fix directory ownership"
    echo "   9) Sync latest files from GitHub"
    echo "  10) Show container status"
    echo "  11) View service URLs"
    echo "  12) Redeploy containers"
    echo "  13) Update stack (sync from GitHub + pull latest images)"
    echo "  14) View logs"
    echo "  15) Check port conflicts"
    echo "  16) Backup & Restore"
    echo "  17) Teardown (stop & remove containers)"
    echo "  18) Full Reset (wipe everything)"
    echo "  19) System performance tuning"
    echo "  20) Roll back last update"
    echo "  21) Status & boot self-check"
    echo "   q) Quit"
    echo ""
    read -rp "Select option: " opt

    # ── Gate operations-section items when not installed ─────────────────────
    if ! is_installed && [[ "$opt" =~ ^(10|11|12|13|14|15|16|17)$ ]]; then
      echo ""
      warn "Friendbox has not been installed yet."
      warn "Run option 1 (Full Install) first, then use the operations menu."
      pause
      continue
    fi

    case "$opt" in
      1)  full_install                    || true; pause ;;
      2)  select_containers               || true; pause ;;
      3)  configure_env                   || true; pause ;;
      4)  configure_traefik                      ;;   # has its own loop+return
      5)  configure_service_credentials          ;;   # has its own loop+return
      6)  configure_dns                          ;;   # has its own loop+return
      7)  setup_mergerfs                         ;;   # has its own loop+return
      8)  provision_directories           || true; pause ;;
      9)  sync_repo                       || true; pause ;;
      10) show_status                     || true; pause ;;
      11) print_urls                      || true; pause ;;
      12) redeploy_menu                          ;;   # has its own loop+return
      13) update_stack                    || true; pause ;;
      14) view_logs                       || true; pause ;;
      15) check_port_conflicts            || true; pause ;;
      16) setup_backup                           ;;   # has its own loop+return
      17) teardown                        || true; pause ;;
      18) full_reset                      || true; pause ;;
      19) setup_system_tuning                    ;;   # has its own loop+return
      20) rollback_update                 || true; pause ;;
      21) status_report                   || true; pause ;;
      q|Q) echo "Goodbye!"; exit 0 ;;
      *) warn "Invalid option '$opt'"; sleep 1 ;;
    esac
  done
}

# ── One-time cleanups when upgrading to Friendbox 3.0.0 ───────────────────────
# 3.0.0 removed Homarr (its legacy image is archived). Clean saved state so the
# stack keeps working, and tell the user about anything left on the host.
_migrate_v3() {
  [[ $EUID -eq 0 && -d "$INSTALL_DIR" ]] || return 0
  if [[ -f "$SELECTED_FILE" ]] && grep -qx 'homarr' "$SELECTED_FILE"; then
    sed -i '/^homarr$/d' "$SELECTED_FILE"
    info "Homarr was removed in Friendbox 3.0.0 — dropped it from your container selection."
  fi
  if [[ -f "$ENV_FILE" ]] && grep -q '^ROOT_REDIRECT_HOST=homarr$' "$ENV_FILE"; then
    sed -i '/^ROOT_REDIRECT_HOST=/d;/^ROOT_REDIRECT_PORT=/d' "$ENV_FILE"
    warn "Your https://DOMAIN root redirect pointed at Homarr; it now falls back to Portainer."
    warn "Pick another target in: Traefik configuration."
  fi
  if command -v docker &>/dev/null && docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx 'homarr'; then
    warn "A Homarr container from an earlier version is still on this host (no longer managed)."
    warn "  Remove it:   sudo docker rm -f homarr"
    warn "  Its data is kept in the 'homarr' folder under your CONFIG_ROOT — delete it when you no longer need it."
  fi
}

# ── One-time notice when upgrading to the single-mount /data/media layout ────
# Sonarr/Radarr/Lidarr now see the library and downloads through ONE bind mount
# (${MEDIA_ROOT} -> /data/media) so hardlinks and instant moves work; separate bind mounts
# are different devices to the kernel and force a copy. Download clients keep a
# downloads-only mount, now at /data/media/downloads (was /data/downloads). (Jellyfin used to
# mount it too but never needed it; that mount was dropped in 3.8.4.)
# Fires only when a container still has the OLD mount (i.e. an existing install that has not
# been redeployed yet), so fresh installs never see it.
_migrate_media_paths() {
  [[ $EUID -eq 0 && -d "$INSTALL_DIR" ]] || return 0
  command -v docker &>/dev/null || return 0
  local marker="${INSTALL_DIR}/.media_paths_notice" names=() n old=false
  [[ -f "$marker" ]] && return 0
  while IFS= read -r n; do [[ -n "$n" ]] && names+=("$n"); done \
    < <(docker ps -a --format '{{.Names}}' 2>/dev/null)
  [[ ${#names[@]} -gt 0 ]] || return 0
  if docker inspect --format '{{range .Mounts}}{{.Destination}} {{end}}' "${names[@]}" 2>/dev/null \
       | tr ' ' '\n' | grep -qx '/data/downloads'; then
    old=true
  fi
  [[ "$old" == "true" ]] || return 0

  # Deluge: patch the default core.conf only if it still holds the untouched old defaults.
  local deluge_cfg="${CONFIG_ROOT:-${INSTALL_DIR}/config}/delugevpn/core.conf"
  if [[ -f "$deluge_cfg" ]] && grep -q '"download_location": "/data/downloads"' "$deluge_cfg" 2>/dev/null; then
    sed -i 's|"/data/downloads"|"/data/media/downloads"|g' "$deluge_cfg" \
      && info "Deluge core.conf: download paths updated to /data/media/downloads."
  fi

  echo ""
  warn "Media paths changed: the downloads folder is now /data/media/downloads (was /data/downloads)."
  warn "Sonarr, Radarr and Lidarr now use a single /data/media mount, so hardlinks work."
  echo -e "  ${DIM}After redeploying (menu 12 → 1), update these in each app:${RESET}"
  echo -e "  ${DIM}  • qBittorrent / Deluge / NZBGet: default save path → /data/media/downloads${RESET}"
  echo -e "  ${DIM}  • Sonarr / Radarr / Lidarr: download client category/path → /data/media/downloads${RESET}"
  echo -e "  ${DIM}  • Existing torrents: use \"Set location\" (qBittorrent) or \"Move storage\" (Deluge)${RESET}"
  echo -e "  ${DIM}  • Plex, Jellyfin, Bazarr and library root folders (/data/media/tv, /data/media/movies) are unchanged.${RESET}"
  touch "$marker" 2>/dev/null || true
  echo ""
  return 0
}

# =============================================================================
#  Entrypoint
# =============================================================================

# True when this script is being read from a pipe (`curl ... | sudo bash`) instead of from a file.
_script_is_piped() {
  local src="${BASH_SOURCE[0]:-}"
  [[ -z "$src" || ! -f "$src" ]]
}

# Installs the script as /usr/local/bin/friendbox. Checks root and the OS first, downloads to a
# temp file, validates it, then moves it into place, so a failed or truncated download can never
# replace a working copy, and failure is reported instead of "Done!".
_bootstrap_install() {
  local dest="/usr/local/bin/friendbox" tmp size
  if [[ $EUID -ne 0 ]]; then
    error "Run the bootstrap as root:  curl -fsSL ${REPO_URL}/setup.sh | sudo bash"
    return 1
  fi
  _os_supported || _os_reject
  info "Downloading setup script to ${dest} ..."
  tmp=$(mktemp "${dest}.XXXXXX" 2>/dev/null) || { error "Cannot write to $(dirname "$dest")."; return 1; }
  if ! curl -fsSL --max-time 60 "${REPO_URL}/setup.sh" -o "$tmp"; then
    rm -f "$tmp"; error "Download failed — nothing was installed. Check your connection and try again."; return 1
  fi
  size=$(wc -c < "$tmp" 2>/dev/null || echo 0)
  if [[ "$size" -lt 1000 ]] || ! grep -q '^FRIENDBOX_VERSION=' "$tmp" || ! bash -n "$tmp" 2>/dev/null; then
    rm -f "$tmp"; error "The downloaded file is incomplete or invalid — nothing was installed."; return 1
  fi
  chmod 755 "$tmp" && mv -f "$tmp" "$dest" || { rm -f "$tmp"; error "Could not install ${dest}."; return 1; }
  return 0
}

# ── Handle --dns-update BEFORE any terminal/bootstrap detection ─────────────
# The cron script calls `friendbox --dns-update` with stdin redirected from /dev/null.
# If checked after [[ ! -t 0 ]], the bootstrap branch would fire and overwrite the
# installed script every 5 minutes.  Intercept the flag here, unconditionally.
for _arg in "$@"; do
  if [[ "$_arg" == "--dns-update" ]]; then
    _dns_update_now
    exit $?
  fi
done

if [[ "${1:-}" == "--status" ]]; then
  # Read-only: no root, no terminal, no update check, no OS gate.
  status_report
  exit $?
elif _script_is_piped; then
  # Piped via `curl | bash` (the script is read from stdin, not from a file) — bootstrap only
  echo -e "${BOLD}${CYAN}Friendbox Setup — Bootstrap${RESET}"
  echo ""
  _bootstrap_install || exit 1
  success "Done! Run the interactive menu with:"
  echo ""
  echo -e "    ${BOLD}sudo friendbox${RESET}"
  echo ""
elif [[ ! -t 0 ]]; then
  # An installed copy run without a terminal (ssh without -t, piped answers, cron). Never
  # re-download here: that would silently overwrite the installed script.
  error "The Friendbox menu needs an interactive terminal."
  error "Over ssh use: ssh -t <host> sudo friendbox"
  exit 1
else
  # Interactive launch — check for --skip-update flag (set by auto_update after
  # re-exec so we don't loop) then run the menu.
  _os_gate
  SKIP_UPDATE=false
  for arg in "$@"; do
    [[ "$arg" == "--skip-update" ]] && SKIP_UPDATE=true
  done

  if [[ "$SKIP_UPDATE" == "false" ]]; then
    auto_update "$@"
    # auto_update either exec'd (and we never reach here) or skipped due to
    # no-root / offline — either way, fall through to the menu below.
  fi

  _migrate_v3
  _migrate_media_paths
  _quic_buffers_ensure
  if is_installed; then _zram_ensure; _traefik_write_tls; _aa_wg_notice; fi
  ensure_media_root
  _fix_install_dir_ownership
  _launch_media_warning
  _leftover_notice
  main_menu
fi
