# 📦 Friendbox

A fully automated, menu-driven Docker media server stack for Ubuntu 26.04 LTS and newer. **Version 3.9.0**

**Includes:** Traefik · Portainer · Plex · Jellyfin · Sonarr · Radarr · Prowlarr · Bazarr · Lidarr · qBittorrent · qBittorrentVPN · DelugeVPN · NZBGet · Seerr · Ombi · Home Assistant · Heimdall · FileZilla · Doplarr · UniFi Network · Actual Budget · WireGuard Easy · Fail2ban · TeamSpeak 6 · Mumble · AMP (game servers) · NetbootXYZ

---

## ⚙️ System Requirements

| Requirement | Details |
|---|---|
| **OS** | Ubuntu 26.04 LTS (Resolute Raccoon) or newer — required |
| **Architecture** | x86_64 (amd64). If UniFi is selected the CPU must support AVX (MongoDB 7 requirement); on a VM set the CPU type to `host`. |
| **RAM** | 16 GB or more. Friendbox 3.6 is sized for it: two 4 GiB RAM-backed transcode folders, 1 GiB memory reservations for Plex/Jellyfin, and zram swap. It still runs on less, but warns at launch and will see memory pressure. |
| **Disk** | 20 GB minimum for OS + config; separate drives recommended for media |
| **Domain** | A registered domain or free DuckDNS subdomain (e.g. `myhome.duckdns.org`) |

> Friendbox 3.x **refuses to run** on anything older than Ubuntu 26.04 (including 24.04 LTS) and on non-Ubuntu systems. There is no override. It is built for Linux 7.0+, cgroup v2, Docker 29 and amd64: Full Install **warns** (it does not stop) if the kernel is older than 7.0, cgroup v2 is off, Docker is older than 29 or the architecture is not amd64. On an older Ubuntu, upgrade first with `sudo do-release-upgrade`.

---

## 🆕 What's new in 3.9.0

Desktop hosts and a way to check the machine. Nothing here changes an existing install until you use it.

| Change | Details |
|---|---|
| **`friendbox --status`** | A read-only report you can run any time, with or without `sudo`, over ssh or locally: OS and kernel, desktop or server, swap state, auto-update and rollback state, media root filesystem, Docker version and daemon settings, running / healthy / unhealthy container counts, and the boot self-check below. Exit code 1 if anything needs attention. Also main menu option 21. |
| **Boot self-check** | Runs `systemd-analyze verify` on the default boot target and looks for *ordering cycles* (the fault behind the 3.8.3 desktop login loop), reads this boot's journal for the same, verifies Friendbox's own systemd units and lists failed units. Read-only. It runs at the end of Full Install and inside `--status`. The detector was tested against the pre-3.8.3 zram unit (flagged) and the fixed one (clean). |
| **Desktop hosts** | On a machine that boots to a graphical login, Full Install explains that Ubuntu Desktop suspends itself when idle (which takes Jellyfin, downloads and every other service offline) and offers, default No, to disable suspend and hibernate. It masks `sleep.target`, `suspend.target`, `hibernate.target` and `hybrid-sleep.target`; screen blanking and the lock screen still work. Change it later in *System performance tuning → option 6*. Friendbox only ever unmasks what it masked itself, and Full Reset restores it. |

> **Desktop hosts are a supported setup, but not one the author could test on real hardware.** The sleep guard and the status report were tested with stubbed `systemctl` output and with `systemd-analyze` against a model of the boot order, not on a GNOME session. If something behaves differently on your desktop, send the output of `friendbox --status`.

---

## 🆕 What's new in 3.8.4

Configuration clean-up. Nothing here needs action on an existing install, except what is noted in the first row.

| Change | Details |
|---|---|
| **Jellyfin memory limit raised from 6 GB to 10 GB** | Jellyfin keeps a 4 GB RAM-backed transcode folder, and files in a tmpfs are charged to the container's memory when they fill. With a 6 GB cap a full transcode scratch left the app about 2 GB and risked an out-of-memory kill. 10 GB leaves room for both. Existing installs pick it up at the next redeploy of Jellyfin; to keep a different value set `JELLYFIN_MEM_LIMIT` in `.env`. Plex has no limit and is unchanged. |
| **Bridge MTU only drops to 1420 when a VPN client is used** | The `medianet` network was always created with MTU 1420, which exists to avoid fragmentation through a VPN tunnel, so hosts with no VPN were sending smaller packets than needed between containers. A **new** install now writes `MEDIANET_MTU` to `.env`: 1420 if qBittorrent VPN or Deluge VPN is selected, otherwise 1500. **Existing installs are unchanged** (an unset value still means 1420, which is what their network already has, so nothing is recreated). To move an existing install to 1500: set `MEDIANET_MTU=1500` in `.env`, then run `cd /opt/friendbox && sudo docker compose $(sed 's/^/--profile /' .selected_containers \| tr '\n' ' ') down` followed by menu 12 → 1. This stops and recreates every container (settings and data are kept); do it when nothing is streaming. If you add a VPN client later to a 1500 network and downloads stall or web UIs hang over the VPN, set `MEDIANET_MTU=1420` the same way. |
| **Healthchecks on more containers** | Added to Lidarr, Bazarr, Ombi, NZBGet, Heimdall, FileZilla, netboot.xyz, Home Assistant, UniFi, qBittorrent VPN and Deluge VPN (19 of 28 services now have one, so `redeploy.sh --health` shows real health for them). Same rule as before: healthy means the web port answers with any HTTP status. The VPN clients, Home Assistant and UniFi get a long start period (3 to 5 minutes). Not added: Portainer, Mumble, TeamSpeak, AMP, Doplarr, Actual Budget, WireGuard Easy and Fail2ban, because their images either have no `curl`/`wget` or have no web port to test. Plex is left alone. |
| **Jellyfin no longer mounts the downloads folder** | Jellyfin only reads `tv` and `movies`; the `downloads` mount at `/data/media/downloads` was never used. If you added that folder as a Jellyfin library on purpose, add the mount back in `docker-compose.override.yml` (see *Customising the stack*). |

> **Testing status:** `docker compose config` was run for every profile, and the rendered result checked for the Jellyfin limit and mounts, the MTU default (1420) and override (1500), and the new healthcheck commands. The MTU choice (VPN selected, not selected, never overwritten, no `.env`) was tested in a sandbox. Not tested on live containers: that the new healthchecks report healthy (they assume `curl` exists in those images, which holds for the LinuxServer and Binhex images used here), and the network recreation procedure for existing installs.

---

## 🆕 What's new in 3.8.3

**Fix: boot-order loop from the zram service (all versions since zram was added).** On Ubuntu 26.04, where `/tmp` is a tmpfs, the `friendbox-zram.service` unit was ordered *after* `local-fs.target` and *before* `swap.target`. `tmp.mount` is ordered after `swap.target`, and `local-fs.target` waits for `tmp.mount`, so the three formed a loop. systemd breaks such a loop by dropping a start job; the boot log then shows `Found ordering cycle: tmp.mount/start after swap.target/start after friendbox-zram.service/start after local-fs.target/start - after tmp.mount`. On a machine with a desktop this was reported to leave `/tmp` unmounted at the wrong time, and the GNOME login failed with `Wrong ownership for directory "/tmp/.X11-unix"`. Servers without a desktop would only see the log line and, possibly, no zram swap.

The unit no longer waits for `local-fs.target` (it uses `RequiresMountsFor=` for the two paths it needs). The loop was reproduced with `systemd-analyze verify` on a model of the `tmp.mount` ordering, and the fixed unit passes. The unit is rewritten and reloaded automatically the next time you launch `sudo friendbox` (the zram helper's version marker is now 2). Hosts affected already can fix themselves without waiting: see *Troubleshooting → Black screen or login loop after install*.

> **Testing status:** ordering checked with `systemd-analyze verify` (old unit: cycle, zram job deleted; new unit: no cycle). Not tested on a booted Ubuntu 26.04 machine.

---

## 🆕 What's new in 3.8.2

Restore safety. Backup menu → option 2 used to extract the chosen archive straight over the live config, with containers still running.

| Change | Details |
|---|---|
| **The archive is checked before anything is touched** | The whole archive is read back first. A truncated or corrupt file is refused with "nothing was changed", where before it could leave the config half-overwritten. |
| **Containers are stopped during the restore** | Running containers are stopped before extraction, so their SQLite databases are not written to while files are replaced underneath them, and are brought back (recreated) afterwards. If nothing was running, you are asked whether to redeploy, as before. |
| **A safety backup of your current config is made first** | It is saved as `friendbox_backup_<time>_prerestore.tar.*` in the backups folder, so it shows up in the list and can itself be restored to undo the restore. If it cannot be made (including not enough free space, checked before anything is stopped), the restore stops without changing anything and the containers are restarted. If extraction fails part-way, the previous config is put back from the safety backup automatically. Pre-restore copies count towards the 10 kept. |

> **Testing status:** restore was run in a sandbox with real archives: a normal restore with containers running, a corrupt archive (refused, config and containers untouched), nothing running (prompt shown, no stop), a failing safety backup (aborted, containers restarted, config untouched), and an extraction that fails part-way (previous config put back). Docker itself was stubbed, and nothing was run on an Ubuntu 26.04 host.

---

## 🆕 What's new in 3.8.1

Small fixes to the automatic zram swap. Ubuntu 26.04 does not enable zram by default, so Friendbox creates it (50% of RAM, capped at 16 GiB, `zstd`, priority above any disk swap, `vm.swappiness` 100 while active; turn it off with `ZRAM_ENABLED=0` in `.env` or menu 19 → 5).

| Change | Details |
|---|---|
| **`zram-generator` only counts when it is configured** | Friendbox leaves an existing zram setup alone, but used to treat the mere presence of the `zram-generator` program as one. If the package was installed with no configuration it creates no zram device, so the host ended up with no compressed swap. Now it backs off only when a `zram-generator.conf` (or a `.conf.d` drop-in under `/etc`, `/run` or `/usr/lib`) exists, zram swap is already active, or `zramswap.service` is enabled. |
| **Warning when `zramctl` is missing** | It used to skip zram silently. It now says so and gives the fix (`apt install util-linux`). |
| **zswap awareness** | zswap compresses pages on their way to any swap device, including zram, so using both compresses everything twice. If zswap is on **and** a disk swap exists (for example Ubuntu Server's `/swap.img`), Friendbox does not add zram and prints a notice once. If zswap is on and there is no other swap, or you chose zram explicitly in menu 19 → 5, it creates zram and warns, with the way to turn zswap off (`zswap.enabled=0` on the kernel command line). The tuning menu's "show current values" lists zswap when it is on. |

> **Testing status:** the detection logic was tested in a sandbox with stubbed `swapon`, `zramctl` and sysfs (generator without config, with a config, with a drop-in; `zramctl` missing; zswap on with disk swap, noticed once and then silent; zswap on with explicit opt-in; zswap on with no other swap; zswap off). Creating the zram device itself was not exercised, and nothing was run on an Ubuntu 26.04 host.

---

## 🆕 What's new in 3.8.0

Hardening and safety release. No container paths change. **Read the first row if you use the Traefik dashboard on port 8080 from other machines.**

| Change | Details |
|---|---|
| **Traefik dashboard on port 8080 is now local-only** | The plain-HTTP dashboard/API on `:8080` has no login and was open to your whole LAN, listing every route and hostname. It is now published on `127.0.0.1` only (`http://localhost:8080/dashboard/` on the server itself). From other machines use the HTTPS dashboard (`https://traefik.yourdomain.com`, Basic Auth). To restore LAN access, add `TRAEFIK_DASHBOARD_BIND=0.0.0.0` to `/opt/friendbox/.env` and redeploy Traefik (option 12). Other containers reach the API over the Docker network, so nothing else changes. |
| **Memory limits on the heaviest containers** | qBittorrent, qBittorrent VPN and Deluge VPN: 4 GB; Jellyfin: 6 GB (10 GB since 3.8.4); UniFi: 3 GB; AMP: 8 GB. A runaway container is now killed on its own instead of pushing the host into out-of-memory and taking Traefik or a database with it. Change a limit in `.env`: `DOWNLOADER_MEM_LIMIT`, `JELLYFIN_MEM_LIMIT`, `UNIFI_MEM_LIMIT`, `AMP_MEM_LIMIT` (for example `AMP_MEM_LIMIT=14g`), then redeploy that container. AMP hosts game servers, so raise its limit if your servers need more. |
| **Reduced privileges for three containers** | Actual Budget drops all Linux capabilities. Heimdall and netboot.xyz drop all but the six LinuxServer images use to start and switch to your PUID/PGID. If one fails to start after an update, delete its `cap_drop`/`cap_add` lines (or neutralise them in `docker-compose.override.yml`). |
| **Backups are verified and can be copied elsewhere** | After writing the archive, Friendbox reads it back (decompress and list) and treats an unreadable file as a failed backup, so the pruning of old backups never follows a bad one. Backup menu option 4 sets an optional second destination (another disk or a mounted share, stored as `BACKUP_COPY_DIR` in `.env`). Each backup is copied there, checked byte-for-byte, and the newest 10 are kept. The folder must already exist (it is never created, so an unmounted share cannot quietly fill the OS disk). A failed copy is a warning, never a failed backup. |
| **Roll back the last update (menu 20)** | Before an update replaces `setup.sh` or `docker-compose.yml`, the old files are saved in `/opt/friendbox/.prev` (root only). Option 20 restores them, checking that they are intact first, turns auto-update off (`AUTO_UPDATE=0`) so the next launch does not undo it, and relaunches. Running it again swaps forward to the newer version. Containers are not touched; use Redeploy (option 12) to apply a restored compose file. Only the last update is kept, and a sync that finds nothing new does not overwrite the saved copy. Rolling back to a version older than 3.7.0 cannot switch auto-update off (that switch did not exist); start it with `sudo friendbox --skip-update`. |
| **Docker log limits for every container** | Option 19 now also writes `log-driver: json-file` with `max-size 10m` and `max-file 3` to `/etc/docker/daemon.json`, but only if you have not set a log driver or options yourself. The compose stack already limits its own logs; this covers containers created outside it (Portainer, `docker run`). It needs a Docker restart, which option 19 offers; Revert removes it again. |

> **Testing status:** the compose file was validated with `docker compose config` for every profile, and the rendered result checked for the 127.0.0.1 binding, the `.env` overrides, the memory limits and the capability settings. Backup verification (good, truncated archive), the second copy (unset, missing folder, same folder, same disk, byte-check, keep-10), the destination prompt (relative, missing, unsupported characters, set, clear), snapshot and rollback (nothing saved, snapshot-once, unchanged sync, restore, restore forward, damaged copy refused, decline) and the `daemon.json` merge and revert (existing keys kept, run twice, user log settings kept) were tested in a sandbox. **Not run against live containers:** whether Heimdall and netboot.xyz start with the reduced capabilities, whether the memory limits suit your workload, and the Docker restart.

---

## 🆕 What's new in 3.7.0

Safety and hardening release. No container paths change.

| Change | Details |
|---|---|
| **Removing a MergerFS disk now explains what happens** | The old prompt said only "data is not deleted". Files on that disk vanish from the pool the moment it is removed, so Sonarr/Radarr/Lidarr see those titles as missing (and may drop the library entries) and Jellyfin drops them on its next scan. The menu now says so, refuses to remove the last disk in the pool, and offers to stop the running media containers first (they are left stopped so you can check the pool before starting them again). |
| **Auto-update opt-out** | Every launch downloads `setup.sh` and `docker-compose.yml` from the repo's `main` branch and runs them as root, so you are trusting that branch. Add `AUTO_UPDATE=0` to `/opt/friendbox/.env` (also accepts `false`, `no`, `off`) to turn it off; launch then prints a one-line note instead of checking. To update by hand later, re-run the bootstrap one-liner from Quick Start. |
| **Traefik minimum TLS 1.2** | A new `dynamic/tls.yml` sets `minVersion: VersionTLS12` for every HTTPS router. It is a separate file from `headers.yml` so existing installs get it too (written at launch if missing, never overwritten; delete it to go back to Traefik's defaults). The file provider does not watch for changes, so restart Traefik once to apply it. |
| **More healthchecks** | Jellyfin, Sonarr, Radarr, Prowlarr and qBittorrent now have a healthcheck, so `redeploy.sh --health` and `docker ps` show real health for them. "Healthy" means the web port answers with any HTTP status, so a configured URL base or login does not make a working app look broken. They get a 90-second start period for first-run database setup. |

> **Testing status:** the `AUTO_UPDATE` values (`0`, `false`, `OFF`, quoted, `1`, empty), the one-time `tls.yml` write, and the remove-disk prompts (last disk blocked, stop-containers choice, decline leaves the pool unchanged) were tested in a sandbox with stubbed `docker` and MergerFS helpers. The compose file was validated with `docker compose config` for every profile. The healthchecks and the TLS minimum were not run against live containers: the checks assume `curl` exists in the LinuxServer images, which it does in current builds.

---

## 🆕 What's new in 3.6.0

Stability release. No container paths change.

| Change | Details |
|---|---|
| **No more recursive `chown` of all config at every launch** | Opening the menu used to run `chown -R PUID:PGID /opt/friendbox`, which re-owned every container's config (slow on large Plex/Jellyfin metadata) and overrode containers that run as their own user. The clearest case was `unifi-db`: MongoDB runs as user 999 and the mongo image sets that folder up itself at container start, so re-owning it under a running database could cut off MongoDB's write access until the container restarted. Launch now fixes only the small state files and scripts; the recursive pass runs only during provisioning (option 8, Full Install) and restore, touches only files whose owner is wrong, and skips `config/unifi-db` entirely. `backups/` stays `root:root 600` as documented (it used to be re-owned to PUID). |
| **Safer bootstrap** | `curl … \| sudo bash` now checks root and the Ubuntu release first, downloads to a temporary file, validates it (size, version line, syntax) and only then moves it into place. A failed or truncated download leaves any working copy untouched and the command exits with an error instead of printing "Done!". |
| **No accidental self-overwrite** | Running the installed `friendbox` without a terminal (`ssh host sudo friendbox`, piped input, cron) used to re-download and overwrite itself. It now stops with "needs an interactive terminal; use `ssh -t`". Only a script piped from `curl` bootstraps. |
| **Deselected containers are cleaned up** | A container removed from your selection used to keep running and restart on reboot, invisible to redeploy, backup, health and Teardown. Option 2 now lists containers from an earlier selection (including leftovers such as `homarr` and the UniFi database when UniFi is deselected) and offers to remove them (config data is kept). Teardown and Full Reset remove them too, and launch prints a one-line notice while any exist. |
| **Backup checks disk space first** | The free-space check now runs before containers are stopped, so a full disk costs no downtime. |
| **Launch-time media-root warning** | The media-root warning from 3.5.0 (a plain folder on the OS disk where a drive should be mounted) now also appears at launch, silenced the same way by `.media_on_os_disk_ok`. |

> **Testing status:** the ownership behaviour (shallow launch pass, deep pass, `unifi-db`, `backups/` and `acme.json` left alone), the bootstrap (root, failed and invalid downloads, existing copy preserved, OS check before download), the three entry modes (piped, installed without a terminal, with a terminal), leftover detection and removal with a stubbed `docker`, the launch warning and the backup order were tested in a sandbox. The MongoDB permission problem is based on how the mongo image works and was not reproduced against a running database.

---

## 🆕 What's new in 3.5.0

Checks and safety release. No container paths change.

| Change | Details |
|---|---|
| **Port-conflict check is accurate** | It used to treat any process with "proxy" in its name (such as `haproxy`) as Docker and skip it, so a real conflict on 80/443 went unreported. It also flagged Friendbox's own host-network containers (Home Assistant on 8123) as conflicts when re-run. Ownership is now decided by the process's cgroup, so only non-Docker processes count. Traefik's `443/udp` (HTTP/3) and UniFi's `6790/tcp` are now checked too. With `userland-proxy: false` there is no `docker-proxy` socket, so conflicts with *other Docker containers* are not visible to this check (Docker itself refuses to start the container). |
| **Disk space before pulling images** | Full Install checks free space where Docker stores images and asks before continuing below 20 GiB, instead of failing halfway through the pull. |
| **Media root mount check** | If `MEDIA_ROOT` is under `/mnt` or `/media` but is only a folder on the OS disk (usually a drive that is not mounted), Full Install asks before creating anything, and `redeploy.sh --health` warns. Answer "yes, intended" once and it is remembered in `/opt/friendbox/.media_on_os_disk_ok`. |
| **Requirement warnings** | Full Install now warns about a kernel older than 7.0, a non-amd64 architecture and Docker older than 29, alongside the existing cgroup v2 and RAM warnings. |
| **`docker-compose.override.yml`** | Auto-update replaces `docker-compose.yml` whenever the project's copy changes, which erased hand edits. Put your changes in `/opt/friendbox/docker-compose.override.yml` instead: every Friendbox compose call (menu, `redeploy.sh`, update checks) merges it on top, updates never touch it, and it is included in backups. See *Customising the stack* below. |

> **Testing status (3.5.0):** the Docker-ownership test (container, host-network container, `docker-proxy`, `haproxy`, ordinary process, missing PID), port selection across IPv4/IPv6, the disk and Docker-version warnings, the media-root detection (existing and not-yet-created folders), the remembered answer in `redeploy.sh` and the override file arguments were tested in a sandbox with stubbed `ss`, `df` and `docker`. The override merge and the compose file were later validated with `docker compose config` (Compose v5.7.0): ports are appended, labels merged, `depends_on`/healthcheck/`command` accepted.

---

## 🆕 What's new in 3.4.0

Reliability release. No container paths change.

| Change | Details |
|---|---|
| **Credentials are validated before they are saved** | A single quote (`'`) or line break in a saved password, token or API key used to corrupt `.env`: bash stopped loading the file (every later variable went missing and text after the quote was run as a command) and Docker Compose refused it. Option 5, the DNS/ACME provider prompts and the WireGuard Easy wizard now reject such values with a clear message **before** touching `.env`, so your existing values are kept. Unquoted settings (domain, ACME email, config/media paths, timezone, Plex claim token, Traefik dashboard username) accept only letters, digits and `. _ @ : / + , = -`; paths with spaces are not supported. `.dns_config` escapes quotes instead. |
| **GoDaddy secret was saved under a misspelled name** | The API secret was written as `GODDADDY_API_SECRET`, but Traefik reads `GODADDY_API_SECRET`, so GoDaddy DNS challenges got an empty secret. Fixed. **GoDaddy users:** re-enter the credentials once (option 4 → option 3 → GoDaddy); the old misspelled line is removed. |
| **`.env` updates escape special characters** | The shared helper that edits `.env` values no longer misreads `|`, `&` or `\` in a value. The three copies of it are now one. |
| **Full Reset refuses unsafe `CONFIG_ROOT`** | It will not recursively delete `/`, a system directory, anyone's home directory, a mount point, or a folder that contains your media root. It says so and skips the deletion; the rest of the reset continues. |
| **UniFi: AVX check** | UniFi's MongoDB 7 needs a CPU with AVX. Full Install now warns (and asks) before starting UniFi on a CPU without it, which is typical of VMs using a generic CPU type such as Proxmox `kvm64`. Set the VM's CPU type to `host`, or deselect UniFi. |
| **UniFi waits for its database** | `unifi-db` has a healthcheck and `unifi` waits for it, so the first start no longer fails and restarts. Redeploying `unifi` on its own now also recreates `unifi-db` (its data is kept). |
| **ufw note for `userland-proxy: false`** | Option 19 now reminds ufw users to keep `DEFAULT_FORWARD_POLICY=ACCEPT`. |

> **Testing status:** the validation helpers, the `.env` escaping, quote-safe `.dns_config` round-trips, the AMP credential flow (a rejected value leaves the old ones intact) and the Full Reset guard (system dirs, home, mount, media root) were tested in a sandbox. The AVX warning path, the UniFi healthcheck/`depends_on` and the GoDaddy fix were not run against Docker or a real provider.

---

## 🆕 What's new in 3.3.0

Performance release. Nothing here changes container paths. Two items need a step on existing installs (marked below).

| Change | Details |
|---|---|
| **UniFi database memory cap** | `unifi-db` (MongoDB) sizes its cache at about 50% of host RAM, roughly 7 GB at 16 GB, unless told otherwise. It is now capped at 0.5 GB (`--wiredTigerCacheSizeGB 0.5`), leaving that memory to Plex and Jellyfin. **Existing installs:** applied the next time the container is recreated (menu 12 → 1). Data is untouched. |
| **BBR congestion control** | Option 19 now also sets `tcp_congestion_control=bbr`, `default_qdisc=fq` and `tcp_slow_start_after_idle=0` when the kernel supports BBR. This improves throughput for remote Plex/Jellyfin viewers on lossy or high-latency links and keeps a paused stream from restarting slowly. The queue discipline applies to the network card at its next bring-up (reboot); BBR applies to new connections immediately. Needed modules are listed in `/etc/modules-load.d/friendbox-net.conf` so they load before sysctl at boot. **Existing installs:** re-run option 19 → 2. |
| **Connection-tracking headroom** | `nf_conntrack_max` is raised to 524288 if it is lower. Torrent clients with thousands of peers can otherwise fill the table, after which the kernel silently drops packets (`nf_conntrack: table full` in `dmesg`). Costs kernel memory only as entries are used. Same step to apply. |
| **MergerFS free-space cache** | The pool is mounted with `cache.statfs=10`: each disk's free-space lookup is cached for 10 seconds, so Sonarr/Radarr polling and file creation no longer query (and wake) every disk each time. `minfreespace` is at least 4 GB, so 10-second-old numbers are safe. **Existing installs:** MergerFS → option 6 (Mount / remount pool). |

Revert (option 19 → 3) restores the original BBR/qdisc/conntrack values and removes the module-load file.

> **Testing status:** the sysctl generation (with and without kernel support), the module-load file and the incremental snapshot used by Revert were tested in a sandbox. The MergerFS `cache.statfs` option, the MongoDB flag and BBR on a real 26.04 host were not tested (no mergerfs or Docker in the sandbox).

---

## 🆕 What's new in 3.2.0

Performance release. **One change affects existing installs:** the downloads path moves from `/data/downloads` to `/data/media/downloads` (see the *Hardlinks and instant moves* row and *Upgrading the media paths* below).

| Change | Details |
|---|---|
| **16 GB baseline** | Requirement raised from 4 GB. Plex/Jellyfin memory reservations went from 512 MB to 1 GB; the 4 GiB transcode tmpfs caps stay (25% of RAM each, only used when written). |
| **Automatic zram swap** | Compressed-RAM swap is created on launch (50% of RAM, capped at 16 GiB, `zstd` when the kernel supports it, priority above any disk swap) and `vm.swappiness` is raised to 100 while it is active, because swapping to RAM is cheap. Skipped if another zram setup exists. Controls in `/opt/friendbox/.env`: `ZRAM_ENABLED=0` (disable), `ZRAM_SIZE_PERCENT` (10–100), `ZRAM_MAX_MIB`. Toggle from option 19 → 5. |
| **Redeploy only what changed** | "Redeploy ALL" and `redeploy.sh` now run `pull` then `up -d`, which recreates only containers whose image or config changed, so streams and VPN tunnels on unchanged containers keep running. Menu option 12 → 5 force-recreates everything. Restore still does a full recreate on purpose, and the Traefik/CA flows always recreate Traefik itself. |
| **Faster backups** | Backups use `zstd` (about 7x faster than gzip in a benchmark on one core, similar size); restore reads both `.tar.zst` and older `.tar.gz`. Regenerable Plex/Jellyfin caches, logs and codecs are excluded (`_BACKUP_EXCLUDES` in `setup.sh`); Plex metadata is kept. |
| **Passthrough + page cache** | When FUSE passthrough is active, `dropcacheonclose` is set to `false` (it discarded useful cache on every close; repeat reads were about 2.3x slower in testing). |
| **HTTP/3 buffer** | When Traefik is selected, the UDP receive-buffer cap is raised to 7.5 MB automatically (`/etc/sysctl.d/98-friendbox-quic.conf`) instead of depending on option 19. Only the receive side is raised. |
| **Docker `userland-proxy: false`** | Added by option 19 unless you already set a value. The kernel forwards published ports directly instead of one `docker-proxy` process per port. It needs a Docker restart (the menu asks first; that restarts all containers). Revert removes it only if Friendbox set it. |
| **Hardlinks and instant moves** | Sonarr, Radarr and Lidarr now see `${MEDIA_ROOT}` through **one** mount at `/data/media`. Before, `downloads` and the library were separate bind mounts, which the kernel treats as different devices, so every import was a full copy (and a torrent still seeding kept a second copy on disk). Download clients get a downloads-only mount at `/data/media/downloads` (**was `/data/downloads`**; Jellyfin also had one until 3.8.4 but never used it). Plex and Bazarr are unchanged. See *Upgrading the media paths* below. |
| **Offline launches** | If GitHub is unreachable, the update check backs off for about 10 minutes instead of waiting up to 10 seconds on every launch. |
| **Ownership fixes** | Single-drive provisioning only changes mismatched ownership instead of `chown -R` over the whole library. |

> **Testing status:** backup/restore (both formats), the zram start/stop script, QUIC sysctl logic, `daemon.json` merge/revert, passthrough option handling and the ownership helper were tested in a sandbox. The `zstd` zram algorithm path and the `userland-proxy` change on a live Docker host were not (the sandbox kernel lacks zstd for zram and has no Docker).

---

## 🆕 Friendbox 3.0.0

Version 3.0.0 is a major release built around Ubuntu 26.04 LTS ("Resolute Raccoon": Linux 7.0, systemd 259, cgroup v2 only, Rust `coreutils`, `sudo-rs`, Docker 29).

**Breaking changes**

| Change | Details |
|---|---|
| **Ubuntu 26.04+ only** | Older releases and non-Ubuntu systems are rejected at every interactive launch and during Full Install. |
| **FUSE passthrough is on by default** | MergerFS pools now use kernel passthrough (mode `rw`) and Friendbox installs upstream mergerfs automatically, because Ubuntu's own package is too old. See below. |

**Upgrading from 2.x**

1. Upgrade the OS first: `sudo do-release-upgrade`. Ubuntu normally disables third-party apt sources during the upgrade.
2. After the reboot, run `sudo friendbox`. On launch it:
   - rewrites a stale Docker apt source for `resolute` (then `sudo apt update && sudo apt upgrade` updates Docker),
   - removes `homarr` from your saved container selection, clears a root redirect that pointed at it, and tells you how to remove the old container (`sudo docker rm -f homarr`; its config folder under `CONFIG_ROOT` is left for you to delete).
3. Confirm the pool is mounted (`findmnt /mnt/media`). The Docker mount guard keeps Docker down if it is not.
4. Apply passthrough to an existing pool: **MergerFS → option 6 (Mount / remount pool)**. This installs upstream mergerfs, rewrites the fstab entry and remounts. Nothing changes on a running pool until you remount it.
5. Run `sudo /opt/friendbox/scripts/redeploy.sh` to recreate containers on the new Docker and pick up the resource priorities below.

**Kernel features Friendbox uses**

| Feature | What it does |
|---|---|
| **FUSE passthrough** (default) | The kernel serves pool file I/O directly instead of proxying it through the mergerfs process. Needs Linux 6.9+ (met by 26.04) and mergerfs 2.41+. |
| **cgroup v2 priorities** | `cpu_shares`, `mem_reservation` and `oom_score_adj` in `docker-compose.yml`: Plex, Jellyfin and Traefik get 4× the CPU weight of the arr apps and download clients under contention, memory protection for the media servers, and download clients are the first OOM-kill candidates. |
| **Health report** | `redeploy.sh --health` shows host CPU/memory/IO pressure (PSI) and any container the kernel OOM-killed. |
| **GPU node detection** | Picks the render/card nodes of the real GPU (Intel `i915` or `xe`, AMD, NVIDIA) rather than assuming `renderD128`/`card0`, which can be a framebuffer device on newer kernels. |

**FUSE passthrough in detail**

- **Automatic setup:** when the pool is mounted or remounted, Friendbox checks whether the installed mergerfs supports passthrough. If not, it downloads and installs upstream mergerfs from `github.com/trapexit/mergerfs` (default `2.42.0`, override with `MERGERFS_UPSTREAM_VERSION`). If the download fails, the pool mounts normally without passthrough.
- **Verified, not assumed:** some mergerfs versions silently ignore an option name they don't recognise, so Friendbox reads the setting back from the live mount and reports whether passthrough is really active. If the pool fails to mount with passthrough, it is remounted without it.
- **Mode:** `rw` by default. `ro` accelerates reads only and keeps mergerfs' `moveonenospc` working for writes. With `rw`, `moveonenospc` cannot rescue a write that runs out of space on a disk; `minfreespace` already keeps disks from filling.
- **Controls** (in `/opt/friendbox/.env`, apply with MergerFS → option 6, or use MergerFS → option 9):

| Variable | Default | Purpose |
|---|---|---|
| `MERGERFS_PASSTHROUGH` | `rw` | `rw`, `ro` or `off`. |
| `MERGERFS_AUTO_UPSTREAM` | `1` | `0` stops Friendbox installing upstream mergerfs (passthrough then stays off unless you install it yourself). |
| `MERGERFS_UPSTREAM_VERSION` | `2.42.0` | Upstream release to install. |

**Compatibility notes for 26.04**

| Area | Result |
|---|---|
| Rust `coreutils` (uutils 0.8) | Every coreutils command Friendbox runs (`df`, `sort -V`, `stat`, `du`, `ls`, `tail`) was tested against the 26.04 build and behaves the same. `findutils` stays GNU. |
| `sudo-rs` | Friendbox never calls `sudo` internally, so nothing changes. |
| Docker | Docker's apt repo publishes `resolute`. Friendbox writes it in the deb822 format (`docker.sources`) and repairs it after an OS upgrade. |
| Docker 29 | Docker 29 raised its minimum API version to 1.44. Traefik (pinned `v3.6.10`) already includes the fix. |
| `cron` | The DNS auto-update uses `/etc/cron.d`. `cron` is not on every minimal/cloud image, so Friendbox installs and starts it when needed. |
| System tuning (option 19) | "Revert" restores the values that were live *before* tuning (saved to `/opt/friendbox/.tuning_prev`) instead of assuming hard-coded defaults. |

> **Testing status:** the pieces above were tested individually against the real 26.04 packages (coreutils, mergerfs 2.40.2) and upstream mergerfs 2.42.0 on a 6.18 kernel, including shared-`mmap` writes (the libtorrent pattern) with `rw` passthrough. A full end-to-end install on a physical 26.04 machine has not been run.


### Upgrading the media paths (existing installs)

The compose change takes effect when containers are recreated (menu 12 → 1). On the first launch after the update Friendbox prints a one-time reminder if it finds containers still using the old `/data/downloads` mount. Then:

1. **Download clients:** set the default save path to `/data/media/downloads` (qBittorrent: Options → Downloads; Deluge: Preferences → Downloads; NZBGet: `MainDir`). A Deluge `core.conf` still holding Friendbox's untouched defaults is updated for you.
2. **Existing torrents:** point them at the new path (qBittorrent: right-click → *Set location*; Deluge: *Move storage*), otherwise they show missing files.
3. **Sonarr / Radarr / Lidarr:** update the download client path or category to `/data/media/downloads`. Library root folders (`/data/media/tv`, `/data/media/movies`, `/data/media/music`) do **not** change, and neither do Plex, Jellyfin or Bazarr.
4. Keep **Settings → Media Management → Use Hardlinks instead of Copy** ticked. On a MergerFS pool the hardlink is created on the same disk as the downloaded file (tested, including when the library folder did not yet exist on that disk), so no extra pool settings are needed. A hardlink can never span two physical disks: if a download and its library folder genuinely live on different filesystems, the import still copies.

---

## ⚡ Quick Start

### 1. Bootstrap (run once)

```bash
curl -fsSL https://raw.githubusercontent.com/xkronusx/friendbox/main/setup.sh | sudo bash
```

This installs the `friendbox` command to `/usr/local/bin/friendbox` after checking that you are root and on Ubuntu 26.04+, and validating the download. It does **not** install Docker or start any containers.

### 2. Launch the menu

```bash
sudo friendbox
```

The menu needs an interactive terminal (over ssh use `ssh -t <host> sudo friendbox`). Every launch automatically pulls the latest files from GitHub before opening the menu. If GitHub is unreachable, it falls back to the local copy silently. Auto-update only runs after Full Install (option 1) has been completed — on a fresh machine it is skipped.

### 3. Run Full Install

At the menu, select **option 1 — Full Install**. This walks you through every setup step in sequence: environment config, container selection, Docker install, network creation, directory provisioning, and starting your containers.

> See [First-Time Setup — Step by Step](#️-first-time-setup--step-by-step) below for what to prepare before running it.

---

## 🗂 First-Time Setup — Step by Step

**Full Install (option 1) handles the entire sequence automatically** — it calls environment configuration and container selection itself as part of its flow. You don't need to run options 2 and 3 separately before running option 1.

The steps below explain what happens during that flow and what to prepare in advance. Steps marked *(skip if not applicable)* are optional.

---

### Step 1 — MergerFS storage pool *(skip if using a single drive)*
**`sudo friendbox` → option 7** — run this *before* Full Install if applicable

If you have multiple physical drives to pool into a single path, set this up first — before configuring your environment — so the pool path can be used as your media root.

**Before running:**
- Mount each drive to its own path (e.g. `/mnt/disk1`, `/mnt/disk2`)
- Format drives as ext4 and add them to `/etc/fstab` for persistence across reboots

**During setup, assign each disk a mode:**

| Mode | Meaning |
|---|---|
| `RW` | Read/Write — new files can be created here |
| `NC` | No-Create — existing files readable, no new files written here. Useful for an almost-full drive you want to drain gradually |
| `RO` | Read-Only — no writes at all |

MergerFS writes an `/etc/fstab` entry and mounts the pool live at `/mnt/media`. No reboot needed. The live mount is made from that same fstab entry, so it always uses exactly the options a reboot would. The previous fstab is saved to `/etc/fstab.friendbox.bak` each time Friendbox changes it.

**If you skip MergerFS**, ensure your media root exists before continuing:
```bash
mkdir -p /mnt/media && chown 1000:1000 /mnt/media
```

**MergerFS sub-menu (option 7):**

| Sub-option | Function |
|---|---|
| 1 | Initial pool setup (first time) |
| 2 | Add a disk to the pool |
| 3 | Change a disk's mode (RW / NC / RO) |
| 4 | Remove a disk from the pool |
| 5 | Show pool & drive details (size, used, free, mount status per disk) |
| 6 | Mount / remount pool |
| 7 | Fix ownership & create subdirs on all drives |
| 8 | Unmount pool |
| 9 | Kernel I/O passthrough settings (rw / ro / off) and upstream mergerfs install |

> **Drive details (option 5)** uses `findmnt` to detect whether a real filesystem is mounted at each drive path — not just whether the directory exists. It shows the device name (e.g. `● /dev/sdb1`) in green when mounted, `○ not mounted` in yellow when not, and `? path missing` in red when the directory is absent entirely.

> **Subdirectory creation (option 7)** writes `movies/`, `tv/`, and `downloads/` (if any download client, Sonarr, or Radarr is selected) directly on each RW/NC branch disk. RO branches never get new directories (their file ownership is still corrected). Subdirs are never created through the mounted pool path.

> **MergerFS caching:** besides `cache.files=partial`, the pool uses `cache.readdir=true`, `cache.attr=1`, `cache.entry=1` and `cache.statfs=10` (per-disk free space is cached for 10 seconds, so polling doesn't wake idle drives). Existing pools pick up changes with option 6 (remount).

> **MergerFS and libtorrent:** Friendbox mounts the pool with `cache.files=partial`, which lets libtorrent-based clients (Deluge, qBittorrent) use memory-mapped I/O on the pool. Without file caching, `mmap()` on a FUSE filesystem fails with "No such device". This is applied automatically on every remount.

**MergerFS safety defaults** (set automatically):

| Setting | What it does |
|---|---|
| `nofail` and `x-systemd.requires-mounts-for` (one per disk) | A missing or slow drive can't block boot, and the pool is only mounted after every one of its disks is, so it is never built from empty directories. |
| Docker mount guard | A systemd drop-in (`/etc/systemd/system/docker.service.d/friendbox-mergerfs.conf`) stops Docker from starting unless the pool is mounted, so containers can never write into the empty mount point on your OS disk. If the pool fails to mount at boot, Docker stays down until you fix it. |
| `minfreespace` | A disk counts as full once its free space drops below this value and new files go to the next RW disk. This stops disks being filled to 100%. If **every** RW disk is below it, writes fail with "No space left on device". |
| `statfs_ignore=ro` | Free space reported by the pool ignores RO and NC disks, so Sonarr, Radarr and qBittorrent don't count space they can never write to. |
| Disk order | Disks are ordered naturally (`disk2` before `disk10`), RW/NC first, then RO. New files go to the first RW disk with enough free space, so lower-numbered disks fill first. |

Optional overrides in `/opt/friendbox/.env` (apply with option 7 → option 6):

| Variable | Default | Purpose |
|---|---|---|
| `MERGERFS_MINFREESPACE` | 5% of your smallest RW disk, clamped between `4G` and `50G` | Set a fixed size such as `100G`. Make it larger than the biggest single file you write; lower it if the pool reports no space while disks still have a little left. |
| `MERGERFS_DOCKER_GUARD` | `1` | Set to `0` to remove the Docker drop-in and let Docker start without the pool. |
| `MERGERFS_PASSTHROUGH` | `rw` | FUSE passthrough mode: `rw`, `ro` or `off`. See *Friendbox 3.0.0* above. |

> **After a remount:** running containers keep the mount they started with, so they don't see the new pool until restarted. Friendbox lists the running containers that use the pool and offers to restart them right after a successful mount.

---

### Step 2 — Configure your environment
**Handled automatically by Full Install** — or run manually via `sudo friendbox` → option 3

Sets core variables in `/opt/friendbox/.env`. All other steps depend on this.

| Prompt | Description |
|---|---|
| **Domain** | Your domain (e.g. `myhome.duckdns.org`). Must be a domain you control. |
| **ACME email** | Used by Let's Encrypt for certificate notifications. Use a real address. |
| **Config root** | Where container config data lives (default: `/opt/friendbox/config`) |
| **Media root** | Where media files live (default: `/mnt/media`). Set to your MergerFS pool path if applicable. |
| **PUID / PGID** | Linux user/group ID containers run as. Default `1000:1000` is correct for the first non-root user. Run `id` to confirm. |
| **Timezone** | e.g. `America/Toronto` |
| **Plex claim token** | Optional. Get one at [plex.tv/claim](https://plex.tv/claim) — valid for 4 minutes. Lets Plex auto-link to your account on first start. Leave blank to claim manually later. |

Press **Enter** on any prompt to keep the current value.

> **Allowed characters:** the domain, ACME email, config/media paths, timezone and Plex claim token accept letters, digits and `. _ @ : / + , = -` only (no spaces or quotes), because these values are stored unquoted in `.env`. Anything else is rejected with a message before `.env` is changed.

---

### Step 3 — Select containers
**Handled automatically by Full Install** — or run manually via `sudo friendbox` → option 2

Toggle services with their number, press `d` when done. Your selection persists between runs.

**Available containers:**

| Container | Description |
|---|---|
| `traefik` | Reverse proxy with automatic HTTPS via Let's Encrypt |
| `portainer` | Docker management web UI |
| `plex` | Media server (requires Plex account) |
| `jellyfin` | Open-source media server (no account required) |
| `sonarr` | TV show library manager |
| `radarr` | Movie library manager |
| `prowlarr` | Indexer manager for Sonarr/Radarr/Lidarr |
| `bazarr` | Automatic subtitle downloader |
| `qbittorrent` | BitTorrent download client |
| `qbittorrentvpn` | qBittorrent with built-in VPN kill switch |
| `delugevpn` | Deluge with built-in VPN kill switch |
| `nzbget` | Usenet download client |
| `seerr` | Media request & discovery manager (Jellyfin, Plex, Emby) |
| `ombi` | Media request manager for Plex, Emby, and Jellyfin |
| `homeassistant` | Home automation platform — uses host networking for device discovery |
| `heimdall` | Simple application dashboard |
| `filezilla` | FTP/SFTP client with browser-based GUI |
| `doplarr` | Discord bot for Seerr/Sonarr/Radarr media requests |
| `unifi` | Ubiquiti UniFi network controller (includes MongoDB sidecar) |
| `actual` | Local-first personal finance and budgeting |
| `wgeasy` | Self-hosted WireGuard VPN server — inbound remote access to your network (not a client VPN for download traffic) |
| `fail2ban` | Log-based intrusion prevention — bans abusive IPs (host network, no web UI) |
| `netbootxyz` | Network boot server |
| `teamspeak6` | TeamSpeak 6 voice server — connect via TS6 client on UDP 9987 |
| `mumble` | Mumble voice server — connect via Mumble client on port 64738 |
| `ampmc` | AMP game server management panel |

**Recommended minimum for a media server:**
- Plex or Jellyfin
- Sonarr + Radarr + Prowlarr
- qBittorrent or a VPN download client

---

### Step 4 — Full Install
**`sudo friendbox` → option 1**

Runs the complete first-time setup in sequence:

1. OS compatibility check (Ubuntu 26.04+, 16 GB RAM advisory)
2. Installs Docker CE, curl, apache2-utils, and sets up zram swap
3. Pulls latest `docker-compose.yml` and config files from GitHub
4. Opens container selection (selection is needed before environment prompts)
5. Prompts to confirm environment settings (Plex claim token is skipped if Plex not selected)
6. Creates the `medianet` Docker bridge network
7. Creates `acme.json` with correct permissions (`root:root 600`)
8. Provisions config and media directories (creates `traefik.yml`, `acme.json`, all config and media dirs)
9. Pre-flight checks: Traefik/ACME settings, port conflicts, free disk space for images, VPN credentials, and an AVX check if UniFi is selected (a media-root mount check runs just before step 8)
10. Starts all selected containers (`docker compose pull`, then `up -d`)

If Friendbox is already installed, option 1 warns before proceeding.

---

### Step 5 — Configure Traefik *(required if Traefik is selected)*
**`sudo friendbox` → option 4**

| Sub-option | Function |
|---|---|
| 1 | Set dashboard credentials (username + bcrypt password) |
| 2 | Update domain / ACME email |
| 3 | Configure ACME challenge provider |
| 4 | Toggle staging / production CA |
| 5 | Run pre-flight checks |
| 6 | Live routing diagnostics |
| 7 | Emergency recovery (clear certs + redeploy all containers) |
| 8 | Set root domain redirect target |

**ACME challenge providers:**

| Provider | Challenge type | Notes |
|---|---|---|
| `http` | HTTP-01 | Requires ports 80/443 forwarded to this machine |
| `cloudflare` | DNS-01 | Requires CF API token with Zone:DNS:Edit permission |
| `duckdns` | DNS-01 | Requires DuckDNS token. Wildcard cert only — see note below |
| `godaddy` | DNS-01 | Requires GoDaddy API key + secret |
| `namecheap` | DNS-01 | Requires Namecheap Dynamic DNS credentials |

> **DuckDNS note:** The DuckDNS API can only set TXT records on the root subdomain — not on sub-subdomains. Per-host certificates (e.g. `portainer.myhome.duckdns.org`) cannot be validated individually. Friendbox automatically requests a single wildcard cert (`*.yourdomain.duckdns.org`) that covers all subdomains at once. The cert request is placed on the Traefik dashboard router label — all other routers inherit it automatically.

**Staging CA (option 4):**

Use the Let's Encrypt staging CA while testing. Staging has much higher rate limits — the production CA allows only 5 duplicate certs per week per domain. Staging certs are signed by a fake CA so browsers show an untrusted cert warning, but the full ACME flow is identical to production. Switch to production once you confirm cert issuance works end-to-end.

When staging is active, the Traefik status line shows:
```
ACME CA : STAGING (untrusted certs — use option 4 to switch to production)
```

**Emergency recovery (option 7):**

Redeploys **all** containers, not just Traefik. This is required because Docker bakes Traefik labels into container metadata at creation time — a running container carries its old labels until it is recreated. Always use option 7 (not a manual `docker restart traefik`) when recovering from cert issues.

**Live routing diagnostics (option 6):**

Queries the Traefik API at `localhost:8080` and shows:
- All registered HTTP routers with rules and enabled/error status
- All service backends with health (UP/DOWN) and resolved IP:port
- Container IP addresses on `medianet`
- `DOMAIN` whitespace check (trailing spaces silently break `Host()` rules)
- Certificates currently stored in `acme.json` with expiry date and days remaining

**Cert validity checks:**

Before clearing `acme.json` (in both emergency recovery and staging toggle), Friendbox checks whether a valid certificate exists with more than 30 days remaining. If one does, it warns you and asks for confirmation — this prevents accidentally consuming one of your 5 weekly Let's Encrypt slots when it isn't necessary.

**Traefik dashboard access:**

Port 8080 is bound to the server itself (`127.0.0.1`) — the dashboard is reachable from the host machine at `http://localhost:8080/dashboard/`, or over SSH with `ssh -L 8080:localhost:8080 you@server`. This is useful when HTTPS isn't working yet and you need to inspect routing. To open it to your LAN, set `TRAEFIK_DASHBOARD_BIND=0.0.0.0` in `.env` and redeploy Traefik. The secured HTTPS dashboard at `https://traefik.yourdomain.com` requires a valid cert and the credentials set in option 1.

> ⚠️ Port 8080 has no authentication. Keep it on `127.0.0.1`; if you set `TRAEFIK_DASHBOARD_BIND=0.0.0.0`, never forward it through your router to the internet.

---

### Step 6 — Set service credentials *(required for VPN clients, AMP, Mumble, Doplarr — optional for WireGuard Easy)*
**`sudo friendbox` → option 5**

Only shows options for services you have selected.

| Service | What is configured |
|---|---|
| **qBittorrentVPN / DelugeVPN** | External VPN provider credentials — provider name, client type (openvpn/wireguard), username, password, LAN CIDR. Unrelated to WireGuard Easy. |
| **AMP** | Admin username and password |
| **Mumble** | Superuser password |
| **Jellyfin** | Hardware acceleration method (VA-API / NVENC / None) + full diagnostic tool |
| **Doplarr** | Discord bot token, Seerr API key (required), Radarr and Sonarr API keys (optional) |
| **WireGuard Easy** | Optional unattended first-start setup (username, password, host, port). If skipped, a setup wizard runs on first visit to the web UI. |

> **Credential characters:** passwords, tokens and API keys may contain any character **except a single quote (`'`) or a line break**. Those would corrupt `.env`, so they are rejected before anything is saved and your existing values are kept.

> **VPN LAN CIDR note:** The default value includes your home LAN subnet (`192.168.1.0/24`) and the Docker bridge subnet assigned to `medianet` (detected automatically from the live network). Both are required — the home subnet allows your LAN devices through the VPN firewall, and the Docker bridge subnet allows Traefik to reverse-proxy the VPN container while the tunnel is active. If your home network uses a different subnet (e.g. `192.168.0.0/24`), update the first entry accordingly.

> **WireGuard Easy note:** WireGuard Easy v15 stores all configuration (users, password, host, VPN settings) in its internal database, not in environment variables. The option 5 wizard lets you optionally pre-configure the first-start setup so the container deploys without requiring a manual visit to the setup wizard. If you skip the wizard, visit `https://wg.yourdomain.com` (or `http://IP:51821`) after first deploy to complete setup. The `INIT_PASSWORD` stored in `.env` is plaintext and only used once — run the wizard again after first deploy to disable unattended init and remove it.

> **Doplarr note:** Doplarr connects to Seerr, Sonarr, and Radarr by container name on the internal `medianet` network. API keys are found in each service's web UI under Settings → General → API Key.

**UniFi setup:**

UniFi requires a MongoDB password set in `.env`:
```
UNIFI_MONGO_PASS=yourpassword
```
The UniFi controller and its MongoDB sidecar (`unifi-db`) start together under the `[unifi]` profile; UniFi waits for the database to report healthy. MongoDB 7 needs a CPU with AVX, so on a VM set the CPU type to `host` (Full Install warns if AVX is missing). The web UI is at `https://unifi.yourdomain.com` or `https://IP:8443`.

---

### Step 7 — Configure DNS records *(required for HTTPS)*
**`sudo friendbox` → option 6**

Each selected container gets its own subdomain (e.g. `portainer.yourdomain.com`, `sonarr.yourdomain.com`). Your domain must resolve to your server's public IP before Let's Encrypt can issue certificates.

| Sub-option | Function |
|---|---|
| 1–4 | Configure Cloudflare / DuckDNS / GoDaddy / Namecheap credentials |
| 5 | Update DNS now (push current public IP to all A records, then verify propagation via 1.1.1.1) |
| 6 | Show subdomains that will be managed |
| 7 | Install auto-update cron job (runs every 5 minutes) |
| 8 | Remove auto-update cron job |
| 9 | Manage SRV records — TeamSpeak, Minecraft, Mumble (Cloudflare only) |
| 10 | Back to main menu |

> DNS propagation can take minutes to hours. Traefik retries certificate issuance automatically — no restart needed.

---

### Step 8 — Verify everything is running
**`sudo friendbox` → option 10 and option 11**

```
sudo friendbox  →  option 10   (Show container status)
sudo friendbox  →  option 11   (View service URLs)
```

Option 11 shows your full URL list. With Traefik selected it shows HTTPS subdomain addresses; without Traefik it shows direct `http://ip:port` addresses.

> **Pre-flight warnings:** Full Install (option 1) runs a pre-flight check before starting containers. If your domain, ACME email, or ACME provider look incomplete, it will list the issues and ask whether to continue. These are warnings — you can proceed and fix them afterward via option 4. Port conflicts are also checked automatically before any `compose up`.

**First-time login reference:**

| Service | Default URL | First login |
|---|---|---|
| Traefik dashboard | `http://localhost:8080/dashboard/` (on the server) | No auth — local only by default. `TRAEFIK_DASHBOARD_BIND=0.0.0.0` opens it to the LAN; never expose port 8080 to the internet. |
| Traefik (HTTPS) | `https://traefik.yourdomain.com` | Credentials set in option 4 → option 1 |
| Portainer | `https://portainer.yourdomain.com` | Create admin account on first visit |
| Plex | `https://plex.yourdomain.com` | Sign in with Plex account, set library paths to `/data/media/movies`, `/data/media/tv` |
| Jellyfin | `https://jellyfin.yourdomain.com` | Create admin account, set library paths to `/data/media/tv`, `/data/media/movies` |
| Sonarr | `https://sonarr.yourdomain.com` | Add root folder `/data/media/tv`, connect Prowlarr + download client. **Enable hardlinks:** Settings → Media Management → tick *Use Hardlinks instead of Copy* |
| Radarr | `https://radarr.yourdomain.com` | Add root folder `/data/media/movies`, connect Prowlarr + download client. **Enable hardlinks:** Settings → Media Management → tick *Use Hardlinks instead of Copy* |
| Prowlarr | `https://prowlarr.yourdomain.com` | Add indexers, sync to Sonarr/Radarr |
| Lidarr | `https://lidarr.yourdomain.com` (`http://IP:8686` direct) | No default credentials — set up auth in Settings → General |
| Bazarr | `https://bazarr.yourdomain.com` | Connect Sonarr + Radarr, configure subtitle providers |
| qBittorrent | `https://qbt.yourdomain.com` (`http://IP:8082` direct) | Default: `admin` / `adminadmin` — **change immediately** |
| qBittorrentVPN | `https://qbtvpn.yourdomain.com` (`http://IP:8181` direct) | Same default credentials — **change immediately** |
| DelugeVPN | `https://deluge.yourdomain.com` (`http://IP:8112` direct) | Default password: `deluge` — **change immediately**. Pre-allocation is disabled by default (MergerFS incompatibility) — verify in Preferences → Downloads → *Allocate disk space before downloading* is unchecked |
| NZBGet | `https://nzbget.yourdomain.com` (`http://IP:6789` direct) | Default: `nzbget` / `tegbzn6789` — **change immediately** |
| Seerr | `https://seerr.yourdomain.com` | Sign in with Jellyfin, Plex, or Emby account |
| Ombi | `https://ombi.yourdomain.com` (`http://IP:3579` direct) | Create admin account on first visit |
| Home Assistant | `http://IP:8123` (host network — not routable via Traefik) | Create admin account on first visit |
| Heimdall | `https://heimdall.yourdomain.com` (`http://IP:8091` direct) | No auth by default — add apps from the dashboard |
| FileZilla | `https://filezilla.yourdomain.com` (`http://IP:3300` direct) | No auth by default — add site manager entries for your servers |
| Doplarr | No web UI — Discord bot only | Invite bot to your server, use slash commands |
| UniFi | `https://unifi.yourdomain.com` (`https://IP:8443` direct) | Create admin account on first visit. Inform port for devices: `IP:8880` |
| Actual Budget | `https://actual.yourdomain.com` (`http://IP:5006` direct) | Create account on first visit |
| WireGuard Easy | `https://wg.yourdomain.com` (`http://IP:51821` direct) | Username and password set via setup wizard on first visit, or via option 5 unattended init |
| Fail2ban | No web UI — host network | Monitor via `docker logs fail2ban` or logs in `${CONFIG_ROOT}/fail2ban/` |
| AMP | `https://amp.yourdomain.com` (`http://IP:8085` direct) | Credentials set in option 5 |
| NetbootXYZ | `https://netboot.yourdomain.com` (`http://IP:3000` direct) | No auth by default |
| TeamSpeak 6 | No web UI — connect with the TS6 client to `yourserver:9987` (UDP) | Server admin token printed in container logs on first start: `docker logs teamspeak6` |
| Mumble | No web UI — connect with a Mumble client to `yourserver:64738` | Superuser password set in option 5 |

---

### Step 9 — Connect Sonarr / Radarr / Prowlarr

All containers share the `medianet` Docker bridge and communicate by container name. Use these internal addresses when connecting services to each other — not external domains or host IPs:

| Service | Internal address |
|---|---|
| Prowlarr | `http://prowlarr:9696` |
| Sonarr | `http://sonarr:8989` |
| Radarr | `http://radarr:7878` |
| Bazarr | `http://bazarr:6767` |
| Plex | `http://plex:32400` |
| Jellyfin | `http://jellyfin:8096` |
| qBittorrent | `http://qbittorrent:8080` |
| qBittorrentVPN | `http://qbittorrentvpn:8080` |
| DelugeVPN | `http://delugevpn:8112` |
| NZBGet | `http://nzbget:6789` |
| Seerr | `http://seerr:5055` |
| Ombi | `http://ombi:3579` |
| Heimdall | `http://heimdall:80` |
| UniFi | `https://unifi:8443` |
| Actual Budget | `http://actual:5006` |



> Note: Home Assistant and Fail2ban use host networking and are not reachable by container name from other containers. Access Home Assistant via `http://HOST_IP:8123`.

**Recommended connection order:**
1. Prowlarr → add your indexers
2. Sonarr → Settings → Download Clients → add qBittorrent at `http://qbittorrent:8080`, set download category path to `/data/media/downloads`
3. Sonarr → Settings → Apps → connect Prowlarr at `http://prowlarr:9696`
4. Sonarr → Settings → Media Management → tick **Use Hardlinks instead of Copy** (prevents file duplication on import)
5. Radarr → repeat the same steps as Sonarr
6. Seerr → connect to Plex, Jellyfin, or Emby, then Sonarr and Radarr
7. Doplarr → configure via Discord slash commands, pointing to Seerr at `http://seerr:5055`

---

## 📋 Full Menu Reference

### Setup

| Option | Function | Notes |
|---|---|---|
| 1 | Full Install | Runs all setup steps in sequence. Warns if already installed. |
| 2 | Select containers | Toggle which services to deploy. Offers to remove containers you deselected that still exist. |
| 3 | Configure .env | Domain, paths, PUID/PGID, timezone. |
| 4 | Traefik configuration | Credentials, domain, ACME provider, staging toggle, pre-flight checks, live diagnostics, emergency recovery, root redirect target. |
| 5 | Service credentials & hardware acceleration | VPN client credentials (qBittorrentVPN / DelugeVPN), AMP, Mumble, Doplarr, WireGuard Easy + Jellyfin hardware acceleration setup and diagnostics. Only shows options for selected services. |
| 6 | DNS record manager | Cloudflare / DuckDNS / GoDaddy / Namecheap. A records + SRV records (Cloudflare). |
| 7 | MergerFS storage manager | Pool setup, disk management, drive details, ownership fix. |

### Operations

| Option | Function | Notes |
|---|---|---|
| 8 | Provision / fix directory ownership | Creates config and media dirs and fixes ownership of files that have the wrong owner. `config/unifi-db` and `backups/` keep their own ownership. |
| 9 | Sync latest files from GitHub | Re-downloads compose file and setup script. Validates both before applying. |
| 10 | Show container status | Runs `docker compose ps` for selected containers. |
| 11 | View service URLs | HTTPS URLs (Traefik) or `ip:port` URLs (no Traefik). |
| 12 | Redeploy containers | Pull latest images, redeploy all or single container, restart, change selection. |
| 13 | Update stack | Sync files from GitHub, pull latest images, restart. Reports which images actually changed versus already current. |
| 14 | View logs | Follow live logs or dump last 200 lines for all containers or a specific one. |
| 15 | Check port conflicts | Checks whether any ports needed by selected containers are already held by a non-Docker process (Friendbox's own containers are not counted). |
| 16 | Backup & Restore | Create (verified by reading it back), restore, and delete timestamped config backups; optionally copy each one to a second disk or share. Backups stored in `/opt/friendbox/backups/`. |
| 17 | Teardown | Stops and removes containers (including ones you deselected earlier), removes Docker network. Config and data preserved. |
| 18 | Full Reset | Uninstalls everything — containers, images, configs, tuning, zram swap and the `friendbox` binary. Media files and backups are NOT deleted. Requires typing `RESET` to confirm. The config folder is not deleted if `CONFIG_ROOT` is `/`, a system directory, a home directory, a mount point or contains your media root. |
| 19 | System performance tuning | Apply or revert host kernel tunings optimised for a Docker media server workload (swappiness, dirty ratios, socket buffers, BBR congestion control, connection-tracking limit, inotify limits, THP, Docker pull concurrency). Shows current values, swap/zram status and Docker daemon settings; option 5 toggles zram swap; option 6 (desktop hosts only) disables or restores automatic suspend. Revert restores the values that were active before tuning. |
| 20 | Roll back last update | Restores the `setup.sh` and `docker-compose.yml` that the last update replaced (saved in `/opt/friendbox/.prev`), switches auto-update off and relaunches. Run it again to go forward. |
| 21 | Status & boot self-check | Same read-only report as `friendbox --status`: versions, desktop/server, sleep and swap state, Docker settings, container health and the boot self-check. |

> **Options 10–17 are blocked until Full Install has been completed.** The menu header shows `✔ INSTALLED` or `○ NOT YET INSTALLED`.

---

## 🔒 Traefik & HTTPS Details

### How routing works

- `exposedByDefault: false` — only containers with `traefik.enable=true` get routes
- Every container has `traefik.enable=true` and `traefik.docker.network=medianet` hardcoded in its labels
- The Docker `profiles:` key controls whether a container starts — a stopped container is simply not routed
- Each router has `tls=true` — Traefik requests and renews certs automatically
- Home Assistant and Fail2ban use `network_mode: host` — they are not routable through Traefik and do not have Traefik labels
- All containers also expose direct host ports for LAN access without Traefik

### DuckDNS wildcard certificate

When DuckDNS is selected as the ACME provider, Friendbox injects `tls.certresolver` and `tls.domains` labels onto the Traefik dashboard router. This is a workaround for a confirmed Traefik v3 bug where entrypoint-level cert requests do not generate wildcard certificates. The dashboard router requests the wildcard — all other routers inherit it automatically.

```
traefik.http.routers.dashboard.tls.certresolver=letsencrypt
traefik.http.routers.dashboard.tls.domains[0].main=yourdomain.duckdns.org
traefik.http.routers.dashboard.tls.domains[0].sans=*.yourdomain.duckdns.org
```

### acme.json permissions

`acme.json` must be `root:root 600`. Traefik v3 runs as root inside the container — if the file is owned by another user, Traefik can read existing certs but cannot write renewals, causing an endless `Testing certificate renew` loop in the logs.

### Testing behind a firewall (LAN-only HTTPS)

If ports 80/443 on your router point to a different machine, you can still test HTTPS internally by adding DNS overrides in OPNsense (or your local DNS resolver):

**Services → Unbound DNS → Host Overrides — add two entries:**

| Host | Domain | IP |
|---|---|---|
| `*` | `yourdomain.duckdns.org` | Friendbox LAN IP |
| `yourdomain` | `duckdns.org` | Friendbox LAN IP |

This makes `*.yourdomain.duckdns.org` resolve to your Friendbox machine from inside the LAN only. Internet traffic is unaffected. DNS-01 cert acquisition still works because it uses the DuckDNS API directly and requires no inbound connections.

### Running alongside another reverse proxy (OPNsense HAProxy SNI routing)

If another reverse proxy is already handling ports 80/443 on your LAN for a different domain, use OPNsense HAProxy with SNI passthrough:

- HAProxy reads the TLS SNI hostname before decryption and routes accordingly
- `*.yourdomain.duckdns.org` → Friendbox machine port 443
- `*.otherdomain.com` → other machine port 443
- Each machine handles its own certificates independently with no conflicts

Enable HAProxy via: **System → Firmware → Plugins → `os-haproxy`**

---

## 🔁 Updating and Redeploying

### Auto-update on launch

Every `sudo friendbox` launch downloads the latest `docker-compose.yml` and `setup.sh` from GitHub. Both files are validated (syntax check for the script, YAML parse for the compose file) before replacing the live copies. If an update is found the script re-executes itself automatically. No manual sync needed. To opt out, set `AUTO_UPDATE=0` in `.env`. Auto-update only runs after Full Install (option 1) has been completed — on a fresh machine before install it is skipped.

### Roll back an update

Menu option 20 undoes the last update that changed `setup.sh` or `docker-compose.yml`. The replaced files are kept in `/opt/friendbox/.prev` (root only) and checked before use. It switches auto-update off (`AUTO_UPDATE=0` in `.env`); remove that line to resume updates. Running the option again returns to the newer version. Containers are not touched, so use Redeploy (option 12) afterwards to apply a restored compose file. Only one earlier version is kept.

### Check the machine

`friendbox --status` prints a read-only health report (no root needed) and exits 1 if the boot self-check finds an ordering cycle, a failed systemd unit or a unit warning. Use it first when something looks wrong after a reboot.

### Pull latest container images

```bash
sudo friendbox  →  option 13
```

### Backup and restore config

```bash
sudo friendbox  →  option 16
```

Option 16 opens the Backup & Restore menu. It creates a timestamped `.tar.zst` (or `.tar.gz` if zstd cannot be installed) of all container config directories plus key state files (`docker-compose.override.yml` if you have one, `.env`, `.selected_containers`, `.dns_config`). `acme.json` is intentionally excluded — it is environment-specific and will be regenerated — as are regenerable Plex/Jellyfin caches, logs and codecs. Before archiving, running containers are automatically stopped so that SQLite databases (Sonarr, Radarr, Prowlarr, etc.) are in a consistent state; they are restarted automatically once the archive is written. Backups are stored in `/opt/friendbox/backups/` (root:root 600) and the 10 most recent are kept automatically.

To restore: option 16 → option 2 → select an archive. The archive is checked first (a damaged one is refused), running containers are stopped, your current config is saved as a `…_prerestore` backup (restore that one to undo), and the chosen archive is extracted over the config. Correct acme.json permissions are re-applied and the containers are recreated so the restored config takes effect.

### Full uninstall

```bash
sudo friendbox  →  option 18
```

Removes all containers, pulled images, the `medianet` network, all config data, state files, and the `friendbox` binary. Requires typing `RESET` to confirm. Media files in your media root and any existing backups in `/opt/friendbox/backups/` are **not** touched.

### Customising the stack

Do not edit `/opt/friendbox/docker-compose.yml`: it is replaced whenever the project's copy changes. Put your changes in **`/opt/friendbox/docker-compose.override.yml`** instead. Every Friendbox compose call merges it on top of the stack file (lists such as `ports` and `labels` are added to, other keys replace), updates never touch it, backups include it, and Full Reset removes it. Example, enabling TeamSpeak 6 WebAuth and Jellyfin DLNA:

```yaml
services:
  teamspeak6:
    ports:
      - "10080:10080"
    labels:
      - "traefik.http.routers.ts6.rule=Host(`ts6.${DOMAIN}`)"
      - "traefik.http.routers.ts6.entrypoints=websecure"
      - "traefik.http.routers.ts6.tls=true"
      - "traefik.http.services.ts6.loadbalancer.server.port=10080"
  jellyfin:
    ports:
      - "7359:7359/udp"
      - "1900:1900/udp"      # conflicts with avahi-daemon; stop it first
```

Then redeploy the affected container (option 12 → option 2). Check the merged result with `docker compose -f /opt/friendbox/docker-compose.yml -f /opt/friendbox/docker-compose.override.yml --env-file /opt/friendbox/.env config`.

### Redeploy a single container

```bash
sudo friendbox  →  option 12  →  option 2  →  select from numbered list
```

### Redeploy via helper script

```bash
sudo /opt/friendbox/scripts/redeploy.sh              # pull + recreate only containers that changed
sudo /opt/friendbox/scripts/redeploy.sh sonarr        # redeploy one
sudo /opt/friendbox/scripts/redeploy.sh --restart     # restart without pulling
sudo /opt/friendbox/scripts/redeploy.sh --health      # health check + CPU/memory/IO pressure + OOM kills
```

---

## 📁 File Layout

```
/usr/local/bin/friendbox              # The friendbox command (auto-updated on launch)

/opt/friendbox/
├── .env                              # Environment variables (domain, paths, UID/GID)
├── backups/                          # Config backups created by option 16 (root:root 600)
│   └── friendbox_backup_YYYYMMDD_HHMMSS.tar.zst   # (.tar.gz also accepted)
├── .state                            # Internal state
├── .installed                        # Written by Full Install, cleared by Teardown
├── .selected_containers              # Active container selection
├── .mergerfs_modes                   # Per-disk MergerFS mode (RW/NC/RO)
├── .mergerfs_pool                    # MergerFS pool mount path
├── .tuning_prev                      # Values active before option 19 tuning (used by Revert)
├── .log_opts_set                     # Present only if Friendbox set Docker's log-driver/log-opts (so Revert removes only those)
├── .prev/                            # Files replaced by the last update (root:root 700) — used by option 20
├── .userland_proxy_set               # Present only if Friendbox set Docker's userland-proxy (so Revert removes only that)
├── .media_paths_notice               # One-time /data/downloads → /data/media/downloads reminder already shown
├── .dns_config                       # DNS provider credentials (chmod 600)
├── docker-compose.yml                # Full service stack (replaced by updates — do not edit)
├── docker-compose.override.yml       # Your own changes, merged on top (optional; never touched by updates)
├── .media_on_os_disk_ok              # Present once you confirmed MEDIA_ROOT is meant to be on the OS disk
├── config/
│   ├── traefik/
│   │   ├── traefik.yml               # Generated by Friendbox — do not edit manually
│   │   ├── acme.json                 # Let's Encrypt certificates (root:root 600)
│   │   └── dynamic/
│   │       ├── headers.yml           # Security headers middleware (HSTS, X-Frame, etc)
│   │       └── tls.yml               # Minimum TLS version (1.2); restart Traefik to apply
│   ├── portainer/
│   ├── plex/
│   ├── sonarr/
│   └── ...                           # One folder per container
└── scripts/
    └── redeploy.sh                   # Standalone redeploy helper

/etc/fstab.friendbox.bak              # fstab as it was before Friendbox's last MergerFS change
/etc/systemd/system/docker.service.d/
└── friendbox-mergerfs.conf           # Docker mount guard (requires the pool to be mounted)

# Host tuning (options 19 and automatic setup; removed by Revert / Full Reset)
/etc/sysctl.d/99-friendbox.conf       # Option 19 kernel settings (memory, TCP/BBR, conntrack, inotify)
/etc/sysctl.d/98-friendbox-quic.conf  # UDP receive buffer for Traefik HTTP/3
/etc/sysctl.d/98-friendbox-zram.conf  # swappiness while zram swap is active
/etc/modules-load.d/friendbox-net.conf  # loads tcp_bbr / nf_conntrack before sysctl at boot
/etc/systemd/system/friendbox-thp.service   # Transparent HugePages = madvise
/etc/systemd/system/friendbox-zram.service  # zram swap (script: /usr/local/sbin/friendbox-zram)
/etc/docker/daemon.json               # max-concurrent-downloads, userland-proxy and log-opts (keys Friendbox set)

# DNS auto-update (option 6 → 7)
/usr/local/bin/friendbox-dns-update   # cron job script (/etc/cron.d/friendbox-dns, every 5 minutes)
/var/log/friendbox-dns.log            # its log (rotated weekly)
```

> `traefik.yml` is fully generated from your `.env` settings and ACME provider selection. Do not edit manually — it will be regenerated when you run option 4. Use option 4 to make changes.

---

## 🔒 Security Notes

- `acme.json` is always `root:root 600` — required for Traefik v3 to write cert renewals
- `.env` is `chmod 600` — contains VPN credentials, DNS provider API keys, and hashed dashboard passwords. Do not share or commit it
- Mumble and AMP fall back to the password `changeme`, and UniFi's database to `unifipass`, if you skip option 5. Set real credentials before exposing those services
- Auto-update downloads and runs code from the repo's `main` branch as root. Set `AUTO_UPDATE=0` in `.env` if you would rather review and update manually
- The Traefik plain-HTTP dashboard (port 8080, no login) listens on `127.0.0.1` only; `TRAEFIK_DASHBOARD_BIND=0.0.0.0` opens it to the LAN
- Heavy containers have memory limits and three run with reduced Linux capabilities (see *What's new in 3.8.0*)
- Traefik refuses TLS 1.0 and 1.1 (`dynamic/tls.yml`, minimum TLS 1.2)
- `.dns_config` is `chmod 600` — contains DNS provider API keys
- WireGuard Easy v15 stores credentials in its internal database — `INIT_PASSWORD` in `.env` is plaintext and only consumed on first start; remove it after first deploy
- The Traefik HTTPS dashboard requires bcrypt Basic Auth credentials (option 4 → option 1)
- The Traefik API at `:8080` has no authentication — it is accessible from any machine on your LAN. Do not forward port 8080 through your router to the internet
- qBittorrent default credentials (`admin` / `adminadmin`) must be changed immediately after first login
- `exposedByDefault: false` — only explicitly labeled containers get Traefik routes
- Home Assistant and Fail2ban use host networking — they bypass the `medianet` bridge entirely and bind directly to the host network stack
- All inter-container traffic uses the `medianet` bridge — containers communicate with each other by name rather than host IP
- qBittorrent binds host port `8082` (not 8080) to avoid conflicting with Traefik's API on port 8080

- UniFi binds host port `8880` for device inform (not 8080) to avoid conflicting with Traefik
- TeamSpeak 6 WebAuth port `10080` is off by default — enable it (see *Customising the stack*) only if needed and with appropriate firewall rules

---

## 🐛 Troubleshooting

**`Testing certificate renew` loop in Traefik logs**
- `acme.json` is owned by the wrong user. Fix: `sudo chown root:root /opt/friendbox/config/traefik/acme.json && sudo chmod 600 /opt/friendbox/config/traefik/acme.json`
- Clear stale data and restart: option 4 → option 7 (emergency recovery — redeploys all containers)

**Hit Let's Encrypt rate limit (5 certs/week)**
- Switch to staging CA to continue testing: option 4 → option 4
- The pre-flight check (option 4 → option 5) queries crt.sh and shows remaining slots and reset time
- Friendbox warns before clearing `acme.json` if a valid cert with more than 30 days remaining exists

**404 on HTTPS subdomain after accepting cert warning**
- Run live routing diagnostics: option 4 → option 6
- Check all routers are registered and backends show UP
- Confirm `DOMAIN` in `.env` has no trailing whitespace — the diagnostics check will flag this
- Restart containers to apply latest labels: option 4 → option 7 (emergency recovery)

**Subdomain accessible via IP:port but not via HTTPS**
- Confirm container is on `medianet`: `docker inspect <container> --format '{{json .NetworkSettings.Networks}}'`
- Check Traefik sees the backend: `curl -s http://localhost:8080/api/http/services/<n>@docker | python3 -m json.tool`
- Confirm DNS resolves correctly: `nslookup portainer.yourdomain.com`

**MergerFS: writes appearing on RO drive**
- RO branches must never have subdirectories created on them
- Run option 7 → option 7 to fix ownership and recreate subdirs only on RW/NC branches
- Remount pool to apply current mode settings: option 7 → option 6

**FUSE passthrough is not active after enabling it**
- Check the MergerFS menu → option 9: it shows whether the kernel and the installed mergerfs support it. Ubuntu's own mergerfs (2.40.2) does not; Friendbox installs upstream automatically when the pool is mounted, unless `MERGERFS_AUTO_UPSTREAM=0` is set or the download failed. Option 1 retries the install.
- Live value: `python3 -c "import os;print(os.getxattr('/mnt/media/.mergerfs','user.mergerfs.passthrough.io').decode())"`

**MergerFS pool not mounted after reboot (or Docker not running)**
- Docker will not start while the pool is unmounted (the mount guard). Check: `findmnt /mnt/media` and `systemctl status docker`
- See why the mount failed: `journalctl -b -u mnt-media.mount` (the unit name follows your pool path)
- Check fstab entry: `grep mergerfs /etc/fstab`
- Check that every branch drive is mounted: option 7 → option 5
- Manually remount: option 7 → option 6, then restart the containers when prompted
- To let Docker start without the pool: set `MERGERFS_DOCKER_GUARD=0` in `/opt/friendbox/.env`, then option 7 → option 6

**Download clients getting "No such device" errors on MergerFS**
- This is caused by libtorrent's memory-mapped I/O (`mmap()`) on a FUSE filesystem. MergerFS needs file caching enabled (`cache.files=partial`) for mmap to work — without it, every write attempt fails with ENXIO.
- Fix: option 7 → option 6 (remount pool). The remount applies the correct options and updates fstab. Accept the prompt to restart containers — a running client keeps the old mount until it is restarted.
- For DelugeVPN specifically, ensure pre-allocation is disabled: Deluge web UI → Preferences → Downloads → uncheck *Allocate disk space before downloading*

**"No space left on device" on the MergerFS pool while disks still show free space**
- Every RW disk has less free space than `minfreespace` (see *MergerFS safety defaults* above), so none is eligible for new files. Free up space, add a disk, or set a smaller `MERGERFS_MINFREESPACE` in `/opt/friendbox/.env` and run option 7 → option 6.
- Disks set to NC or RO never receive new files, however much space they have.

**Containers running but ports unreachable (127.0.0.1:9000, LAN IP:port refused)**
- This is most commonly Ubuntu's `ufw` firewall conflicting with Docker. ufw's default `FORWARD` policy is `DROP`, which blocks Docker's iptables DNAT rules even for connections on localhost.
- Fix: set `DEFAULT_FORWARD_POLICY=ACCEPT` in `/etc/default/ufw` and run `sudo ufw reload`
- Verify after fix: `curl -s http://localhost:9000` (Portainer) or `curl -s http://localhost:8096` (Jellyfin)
- This matters more with `userland-proxy: false` (option 19), because connections from the host itself to a published port can then depend on the forwarding rules too.

**Container fails to start, port already in use**
- Full Install automatically runs a port conflict check before `compose up`. If a conflict was detected and you chose to continue, the conflicting process needs to be stopped.
- Find what's using a port: `sudo ss -tlnp | grep :<port>`
- If the holder is a prior Docker process: `docker ps -a` then `docker rm -f <n>`

**Permission errors in container logs**
- Run option 8 to fix all directory ownership
- Confirm PUID/PGID match your media files: `ls -lan /mnt/media`

**VPN containers not connecting**
- Confirm credentials are saved: option 5
- Check required vars are present: `grep -E "VPN_PROV|VPN_CLIENT|VPN_USER|VPN_PASS|LAN_NETWORK" /opt/friendbox/.env`
- Check logs: option 14 → `qbittorrentvpn` or `delugevpn`

**VPN container Traefik backend shows DOWN**
- The binhex VPN images use `LAN_NETWORK` to build iptables rules for traffic allowed through the VPN firewall. If the `medianet` Docker bridge subnet is not included in `LAN_NETWORK`, Traefik's reverse proxy traffic to the container is silently dropped.
- Fix: option 5 → VPN credentials → ensure `LAN_NETWORK` includes the Docker bridge subnet alongside your home subnet. The correct subnet is shown as the default when you run the VPN credentials prompt — it is detected automatically from the live `medianet` network.
- After saving, redeploy the VPN container: option 12 → option 2 → select your VPN container

**VPN download speeds lower than expected**
- On installs with a VPN client selected (and on installs from before 3.8.4), the `medianet` bridge uses MTU 1420 (below the Ethernet default of 1500); new installs without a VPN client use 1500 (`MEDIANET_MTU` in `.env`). This prevents packet fragmentation through the VPN tunnel, which adds overhead when container MTU exceeds tunnel MTU. If you ever recreate the `medianet` network manually, the MTU setting will be lost unless the network is recreated via `docker compose down && docker compose up -d`.
- If you suspect MTU is not applied, verify in Portainer: Networks → medianet → Options → `com.docker.network.driver.mtu` should show `1420`.

**Home Assistant not accessible via Traefik subdomain**
- Home Assistant uses `network_mode: host` — it binds directly to the host network stack and cannot be reached through the `medianet` bridge. Traefik cannot route to host-networked containers. Access it directly at `http://IP:8123`.

**UniFi controller can't adopt devices**
- Devices need to reach the inform URL at `http://SERVER_IP:8880`. Port 8880 on the host maps to UniFi's internal port 8080 (remapped to avoid conflict with Traefik). Set the inform URL in device SSH: `set-inform http://SERVER_IP:8880/inform`
- If devices were previously adopted by a different controller, factory reset them first.

**WireGuard Easy web UI accessible but clients can't connect**
- Confirm the host entered during setup (or `WGEASY_INIT_HOST` if using unattended init) matches your public-facing hostname — WireGuard Easy uses this as the endpoint address in generated client configs.
- Ensure UDP port 51820 is forwarded on your router to the Friendbox server.
- Regenerate client configs after changing any settings.

**Black screen or login loop on a desktop install (log shows `Found ordering cycle … friendbox-zram.service`)**

Run `friendbox --status` first: its boot self-check reports any ordering cycle on the machine.

- Affects Friendbox 3.8.2 and earlier on Ubuntu 26.04. `journalctl -b -p 3 --no-pager` shows `local-fs.target: Found ordering cycle: tmp.mount/start after swap.target/start after friendbox-zram.service/start …` and GNOME fails with `Wrong ownership for directory "/tmp/.X11-unix"`.
- Switch to a text console (Ctrl+Alt+F3) or SSH in, then fix the unit and clear the stale directory:
  ```bash
  sudo sed -i 's/^After=systemd-modules-load.service local-fs.target$/After=systemd-modules-load.service systemd-remount-fs.service/' /etc/systemd/system/friendbox-zram.service
  sudo systemctl daemon-reload
  sudo rm -rf /tmp/.X11-unix
  sudo reboot
  ```
- Or run `sudo friendbox` once (it updates to 3.8.3 and rewrites the unit), then `sudo rm -rf /tmp/.X11-unix` and reboot. If you would rather not use zram at all: menu 19 → option 5 turns it off.
- `KHO: Failed to reserve lowmem scratch buffer` in the same log is a separate kernel (kexec handover) message and is harmless here.

**Fail2ban not banning IPs**
- Fail2ban reads logs from `/var/log` on the host (mounted read-only). Confirm your services are writing logs there.
- Check active jails: `docker exec fail2ban fail2ban-client status`
- Check a specific jail: `docker exec fail2ban fail2ban-client status sshd`

**TeamSpeak 6 WebAuth (port 10080) not accessible**
- Port 10080 is off by default. Enable it in `/opt/friendbox/docker-compose.override.yml` (example under *Customising the stack*), then redeploy: option 12 → option 2 → select TeamSpeak 6

**TeamSpeak 6 admin token not showing after install**
- Option 1 automatically checks container logs and displays the token in the post-install summary. If it didn't appear, the container may not have started yet when the check ran.
- Retrieve it manually: `docker logs teamspeak6 | grep -i token`
- The token is only printed once on first start. Once used it is consumed and will not appear again.

**"contains a single quote" / value rejected when saving credentials or settings**
- A single quote or line break in a password, token or API key would corrupt `.env` (bash would stop loading it and Docker Compose would refuse it), so it is refused and your old values are kept. Use a value without them. Unquoted settings (domain, email, paths, timezone) allow only letters, digits and `. _ @ : / + , = -`.
- If `.env` was already damaged by an older version, open `/opt/friendbox/.env`, fix or delete the broken line, and re-enter the value from the menu.

**`unifi-db` restarts constantly**
- MongoDB 7 needs a CPU with AVX. Check: `grep -c avx /proc/cpuinfo` (0 means unsupported). On a VM set the CPU type to `host` (Proxmox: Hardware → Processors → Type) and reboot it, or deselect UniFi.
- Check the log: option 14 → `unifi-db`.

**GoDaddy DNS challenge fails with an empty secret (installs before 3.4.0)**
- Older versions saved the API secret under a misspelled name. Re-enter it: option 4 → option 3 → GoDaddy.

**Script not updating on launch**
- Always use `sudo friendbox` — auto-update requires root
- Manually trigger sync: option 9
