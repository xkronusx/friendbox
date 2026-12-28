# Changelog

All notable changes to Friendbox, newest first. The same notes are published on the [Releases page](https://github.com/xkronusx/friendbox/releases). Current status and configuration live in the [README](README.md).

## [3.11.0]

SSD TRIM check.

| Change | Details |
|---|---|
| **TRIM check** | `friendbox --status` (Performance section) and the boot self-check now look at the disks under the config folder and the media pool. If any is an SSD that supports discard and `fstrim.timer` is off, they warn and print `sudo systemctl enable --now fstrim.timer`. If the timer is on, status shows the disks it covers. Hard disks, disks without discard support and unknown devices are ignored. Ubuntu enables the timer by default, so most hosts see a green line. |
| **Read-only** | Friendbox never changes the timer; it only reports. |
| **README** | New *Storage* best-practice note, and the status description mentions TRIM. |

> **Testing status:** `_ssd_disks` and `_trim_check` were tested with a fake `/sys` and stubbed `systemctl` (SSD plus NVMe, a disk without discard, an HDD-only host, an unknown device, a MergerFS branch list, timer on and off). Not run against real disks here.

---

## [3.10.3]

PIA with WireGuard: choosing a port-forward region that actually works.

| Change | Details |
|---|---|
| **Region setting for PIA + WireGuard** | Menu 5 → VPN credentials now asks for the PIA region when the client is WireGuard. It writes the `Endpoint` line of `wireguard/wg0.conf` for Deluge VPN and qBittorrent VPN (a `wg0.conf.bak` is kept). The file only exists after the client's first start, so on a fresh install start the client once and open the menu again. |
| **What was wrong in 3.10.2** | The 3.10.2 README and changelog said the region comes from the `.ovpn` file "for WireGuard too". That is wrong: for PIA WireGuard the image reads the server from `wg0.conf`, and neither the `.ovpn` files nor a `VPN_REMOTE_SERVER` variable are used. Verified on a real host (container log: `VPN_REMOTE_SERVER not defined … defaulting to 'nl-amsterdam'` with the Toronto `.ovpn` files in place, and an environment override that the container received but the image ignored). The `.ovpn` steps remain correct for OpenVPN. |
| **Use `<region>.pvt.site` names** | On the same host, `<region>.privacy.network` names such as `ca-toronto` resolved to a mix of servers, about half of which do not answer on port 1337. The image's key request then failed at random and wrote an empty `PublicKey` (`Line unrecognized: 'PublicKey='`). The `.pvt.site` names resolved only to working servers, and the port-forward check matches that form. With `ca-toronto.pvt.site` the tunnel came up, a port was assigned and the container went healthy. |
| **Boot self-check** | Flags a PIA WireGuard `Endpoint` that is not a `.pvt.site` name. |
| **Docs** | README Troubleshooting entry rewritten with separate WireGuard and OpenVPN steps. The 3.2.0 note on NZBGet now says `DestDir`/`InterDir` and to leave `MainDir` at `/config`; the older text said `MainDir`, which would break NZBGet. |

> **Testing status:** the region setting and the Endpoint check function were tested with a fake config tree (name normalisation, rejects junk input, edits both clients, keeps a backup, keeps the key in place, handles a missing file). The region switch itself was run end to end on a real Ubuntu 26.04 host with Deluge VPN, PIA, WireGuard and `ca-toronto.pvt.site`. Not tested: qBittorrent VPN with WireGuard (same image scripts, same file layout), and regions other than Toronto.

---

## [3.10.2]

PIA port forwarding for the VPN download clients.

| Change | Details |
|---|---|
| **`STRICT_PORT_FORWARD` setting** | qBittorrent VPN had `STRICT_PORT_FORWARD=yes` hard-coded and Deluge VPN used the image default (also `yes`). Both now read `${STRICT_PORT_FORWARD:-yes}` from `.env`, so behaviour is unchanged until you set it. Menu 5 (VPN credentials) asks for it when the provider is PIA. `no` lets the client start on a region without port forwarding, at the cost of incoming connections. |
| **Why it matters** | PIA forwards ports on only some regions. On a region without it (found on a real host: `nl-amsterdam`), strict mode keeps the client from starting, so the container sits on `health: starting` and then unhealthy even though the VPN tunnel is up. |
| **README** | New Troubleshooting entry with the exact log line and the steps to switch region (download PIA's OpenVPN pack, swap the single `.ovpn` file; this is correct for OpenVPN only, see 3.10.3 for WireGuard), a configuration reference row and a best-practices note. |

> **Testing status:** the compose file validates for every profile and renders `STRICT_PORT_FORWARD` as `yes` by default and `no` when set; the menu-5 prompt (PIA only, keeps the current value on Enter, writes `.env`) was tested with scripted input. The region-switch steps follow the image's documented behaviour but were not run end to end here.

---

## [3.10.1]

Fixes WireGuard containers failing on Ubuntu 26.04.

| Change | Details |
|---|---|
| **WireGuard containers vs the host's AppArmor profile** | Ubuntu enforces an AppArmor profile for `wg-quick`. It attaches by program path, so it also confines the `wg-quick` inside containers, even privileged ones, and denies reading `/config/wireguard/wg0.conf` (and `/etc/passwd`, `/etc/nsswitch.conf`). The container log shows `wg-quick: line 40: /config/wireguard/wg0.conf: Permission denied` and the tunnel never starts; DelugeVPN and qBittorrent VPN on `VPN_CLIENT=wireguard`, and wg-easy, are affected. Found on a real host: the kernel log showed the denials, and removing the profile brought the tunnel up. |
| **Detection and one-prompt fix** | When a WireGuard container is selected and the profile is enforcing, Full Install asks once (default Yes) before any container starts, every launch shows a one-time pointer if you selected one later, `--status` and the boot self-check flag it, and *System performance tuning → 9* turns the profile off or back on. Friendbox only touches `wg-quick` (the `wg` profile was not seen to block anything), records what it changed, restarts running WireGuard containers, and restores only its own change (also on Full Reset). |
| **Troubleshooting entry** | README: how to recognise it in the log and kernel journal, with the manual commands. |

> **Testing status:** profile detection, the prompt (accept, decline, asked once), turn-off and restore, scoping to `wg-quick` only (other profiles such as `docker-default` are never touched), and the restart of running containers were tested against a stubbed `/sys`, `/etc/apparmor.d`, `apparmor_parser` and `docker`. The underlying cause was confirmed on a real Ubuntu 26.04 host by hand, not through the new menu code.

---

## [3.10.0]

Performance diagnostics and two opt-in tunings. Nothing changes on an existing install until you use it.

| Change | Details |
|---|---|
| **Config-disk check** | Sonarr, Radarr, Prowlarr, Bazarr, Lidarr and Jellyfin keep SQLite databases in `CONFIG_ROOT`; on a spinning disk scans and the web UIs are much slower. Full Install and `--status` now warn when the config folder is on a disk that reports as spinning (following partitions, LVM and RAID to the physical disk). Virtual machines often report SSDs as spinning, so the warning says so. Read-only. |
| **CPU performance mode** (tuning menu 7) | Opt-in. On desktops with `power-profiles-daemon` it sets the *performance* profile; on servers it sets the *performance* cpufreq governor through a small unit, `friendbox-cpu.service`, that uses default dependencies only, so it cannot take part in an ordering cycle (checked with `systemd-analyze verify`). The previous profile or governor is saved and restored when you switch it off or run Full Reset. Hosts with no CPU frequency control (most VMs) are told there is nothing to do. |
| **Spinning-disk tuning** (tuning menu 8) | Opt-in. Raises `read_ahead_kb` (default 2048, `HDD_READAHEAD_KB`) and selects the `mq-deadline` scheduler on the spinning disks behind the MergerFS pool (or `MEDIA_ROOT` on a single drive). Written as a udev rule keyed on the disk serial, so it survives reboots and device renaming. The old values are saved and restored on revert. SSDs and NVMe are never touched. |
| **Performance section in `--status`** | Config disk type, CPU mode, HDD tuning state, CPU / memory / I/O pressure over the last minute (kernel PSI, highlighted at 10% or more), memory and swap, load average, free space on the config and media folders, and the three busiest containers. |
| **README: best practices** | A new section on storage, host, network and operations, plus a configuration reference entry for `HDD_READAHEAD_KB`. |

> **Testing status:** the disk detection, CPU toggle (governor and power-profiles paths, including no-cpufreq hosts), spinning-disk apply / revert (including keeping the original values on a second apply and rejecting a bad read-ahead) and the pressure parsing were tested against stubbed `/sys`, `lsblk`, `findmnt`, `udevadm` and `systemctl`. The new unit was verified with `systemd-analyze`. Nothing was run on real spinning disks or a real governor, and the performance gains are expected, not measured.

---

## [3.9.0]

Desktop hosts and a way to check the machine. Nothing here changes an existing install until you use it.

| Change | Details |
|---|---|
| **`friendbox --status`** | A read-only report you can run any time, with or without `sudo`, over ssh or locally: OS and kernel, desktop or server, swap state, auto-update and rollback state, media root filesystem, Docker version and daemon settings, running / healthy / unhealthy container counts, and the boot self-check below. Exit code 1 if anything needs attention. Also main menu option 21. |
| **Boot self-check** | Runs `systemd-analyze verify` on the default boot target and looks for *ordering cycles* (the fault behind the 3.8.3 desktop login loop), reads this boot's journal for the same, verifies Friendbox's own systemd units and lists failed units. Read-only. It runs at the end of Full Install and inside `--status`. The detector was tested against the pre-3.8.3 zram unit (flagged) and the fixed one (clean). |
| **Desktop hosts** | On a machine that boots to a graphical login, Full Install explains that Ubuntu Desktop suspends itself when idle (which takes Jellyfin, downloads and every other service offline) and offers, default No, to disable suspend and hibernate. It masks `sleep.target`, `suspend.target`, `hibernate.target` and `hybrid-sleep.target`; screen blanking and the lock screen still work. Change it later in *System performance tuning → option 6*. Friendbox only ever unmasks what it masked itself, and Full Reset restores it. |

> **Desktop hosts are a supported setup, but not one the author could test on real hardware.** The sleep guard and the status report were tested with stubbed `systemctl` output and with `systemd-analyze` against a model of the boot order, not on a GNOME session. If something behaves differently on your desktop, send the output of `friendbox --status`.

---

## [3.8.4]

Configuration clean-up. Nothing here needs action on an existing install, except what is noted in the first row.

| Change | Details |
|---|---|
| **Jellyfin memory limit raised from 6 GB to 10 GB** | Jellyfin keeps a 4 GB RAM-backed transcode folder, and files in a tmpfs are charged to the container's memory when they fill. With a 6 GB cap a full transcode scratch left the app about 2 GB and risked an out-of-memory kill. 10 GB leaves room for both. Existing installs pick it up at the next redeploy of Jellyfin; to keep a different value set `JELLYFIN_MEM_LIMIT` in `.env`. Plex has no limit and is unchanged. |
| **Bridge MTU only drops to 1420 when a VPN client is used** | The `medianet` network was always created with MTU 1420, which exists to avoid fragmentation through a VPN tunnel, so hosts with no VPN were sending smaller packets than needed between containers. A **new** install now writes `MEDIANET_MTU` to `.env`: 1420 if qBittorrent VPN or Deluge VPN is selected, otherwise 1500. **Existing installs are unchanged** (an unset value still means 1420, which is what their network already has, so nothing is recreated). To move an existing install to 1500: set `MEDIANET_MTU=1500` in `.env`, then run `cd /opt/friendbox && sudo docker compose $(sed 's/^/--profile /' .selected_containers \| tr '\n' ' ') down` followed by menu 12 → 1. This stops and recreates every container (settings and data are kept); do it when nothing is streaming. If you add a VPN client later to a 1500 network and downloads stall or web UIs hang over the VPN, set `MEDIANET_MTU=1420` the same way. |
| **Healthchecks on more containers** | Added to Lidarr, Bazarr, Ombi, NZBGet, Heimdall, FileZilla, netboot.xyz, Home Assistant, UniFi, qBittorrent VPN and Deluge VPN (19 of 28 services now have one, so `redeploy.sh --health` shows real health for them). Same rule as before: healthy means the web port answers with any HTTP status. The VPN clients, Home Assistant and UniFi get a long start period (3 to 5 minutes). Not added: Portainer, Mumble, TeamSpeak, AMP, Doplarr, Actual Budget, WireGuard Easy and Fail2ban, because their images either have no `curl`/`wget` or have no web port to test. Plex is left alone. |
| **Jellyfin no longer mounts the downloads folder** | Jellyfin only reads `tv` and `movies`; the `downloads` mount at `/data/media/downloads` was never used. If you added that folder as a Jellyfin library on purpose, add the mount back in `docker-compose.override.yml` (see *Customising the stack*). |

> **Testing status:** `docker compose config` was run for every profile, and the rendered result checked for the Jellyfin limit and mounts, the MTU default (1420) and override (1500), and the new healthcheck commands. The MTU choice (VPN selected, not selected, never overwritten, no `.env`) was tested in a sandbox. Not tested on live containers: that the new healthchecks report healthy (they assume `curl` exists in those images, which holds for the LinuxServer and Binhex images used here), and the network recreation procedure for existing installs.

---

## [3.8.3]

**Fix: boot-order loop from the zram service (all versions since zram was added).** On Ubuntu 26.04, where `/tmp` is a tmpfs, the `friendbox-zram.service` unit was ordered *after* `local-fs.target` and *before* `swap.target`. `tmp.mount` is ordered after `swap.target`, and `local-fs.target` waits for `tmp.mount`, so the three formed a loop. systemd breaks such a loop by dropping a start job; the boot log then shows `Found ordering cycle: tmp.mount/start after swap.target/start after friendbox-zram.service/start after local-fs.target/start - after tmp.mount`. On a machine with a desktop this was reported to leave `/tmp` unmounted at the wrong time, and the GNOME login failed with `Wrong ownership for directory "/tmp/.X11-unix"`. Servers without a desktop would only see the log line and, possibly, no zram swap.

The unit no longer waits for `local-fs.target` (it uses `RequiresMountsFor=` for the two paths it needs). The loop was reproduced with `systemd-analyze verify` on a model of the `tmp.mount` ordering, and the fixed unit passes. The unit is rewritten and reloaded automatically the next time you launch `sudo friendbox` (the zram helper's version marker is now 2). Hosts affected already can fix themselves without waiting: see *Troubleshooting → Black screen or login loop after install*.

> **Testing status:** ordering checked with `systemd-analyze verify` (old unit: cycle, zram job deleted; new unit: no cycle). Not tested on a booted Ubuntu 26.04 machine.

---

## [3.8.2]

Restore safety. Backup menu → option 2 used to extract the chosen archive straight over the live config, with containers still running.

| Change | Details |
|---|---|
| **The archive is checked before anything is touched** | The whole archive is read back first. A truncated or corrupt file is refused with "nothing was changed", where before it could leave the config half-overwritten. |
| **Containers are stopped during the restore** | Running containers are stopped before extraction, so their SQLite databases are not written to while files are replaced underneath them, and are brought back (recreated) afterwards. If nothing was running, you are asked whether to redeploy, as before. |
| **A safety backup of your current config is made first** | It is saved as `friendbox_backup_<time>_prerestore.tar.*` in the backups folder, so it shows up in the list and can itself be restored to undo the restore. If it cannot be made (including not enough free space, checked before anything is stopped), the restore stops without changing anything and the containers are restarted. If extraction fails part-way, the previous config is put back from the safety backup automatically. Pre-restore copies count towards the 10 kept. |

> **Testing status:** restore was run in a sandbox with real archives: a normal restore with containers running, a corrupt archive (refused, config and containers untouched), nothing running (prompt shown, no stop), a failing safety backup (aborted, containers restarted, config untouched), and an extraction that fails part-way (previous config put back). Docker itself was stubbed, and nothing was run on an Ubuntu 26.04 host.

---

## [3.8.1]

Small fixes to the automatic zram swap. Ubuntu 26.04 does not enable zram by default, so Friendbox creates it (50% of RAM, capped at 16 GiB, `zstd`, priority above any disk swap, `vm.swappiness` 100 while active; turn it off with `ZRAM_ENABLED=0` in `.env` or menu 19 → 5).

| Change | Details |
|---|---|
| **`zram-generator` only counts when it is configured** | Friendbox leaves an existing zram setup alone, but used to treat the mere presence of the `zram-generator` program as one. If the package was installed with no configuration it creates no zram device, so the host ended up with no compressed swap. Now it backs off only when a `zram-generator.conf` (or a `.conf.d` drop-in under `/etc`, `/run` or `/usr/lib`) exists, zram swap is already active, or `zramswap.service` is enabled. |
| **Warning when `zramctl` is missing** | It used to skip zram silently. It now says so and gives the fix (`apt install util-linux`). |
| **zswap awareness** | zswap compresses pages on their way to any swap device, including zram, so using both compresses everything twice. If zswap is on **and** a disk swap exists (for example Ubuntu Server's `/swap.img`), Friendbox does not add zram and prints a notice once. If zswap is on and there is no other swap, or you chose zram explicitly in menu 19 → 5, it creates zram and warns, with the way to turn zswap off (`zswap.enabled=0` on the kernel command line). The tuning menu's "show current values" lists zswap when it is on. |

> **Testing status:** the detection logic was tested in a sandbox with stubbed `swapon`, `zramctl` and sysfs (generator without config, with a config, with a drop-in; `zramctl` missing; zswap on with disk swap, noticed once and then silent; zswap on with explicit opt-in; zswap on with no other swap; zswap off). Creating the zram device itself was not exercised, and nothing was run on an Ubuntu 26.04 host.

---

## [3.8.0]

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

## [3.7.0]

Safety and hardening release. No container paths change.

| Change | Details |
|---|---|
| **Removing a MergerFS disk now explains what happens** | The old prompt said only "data is not deleted". Files on that disk vanish from the pool the moment it is removed, so Sonarr/Radarr/Lidarr see those titles as missing (and may drop the library entries) and Jellyfin drops them on its next scan. The menu now says so, refuses to remove the last disk in the pool, and offers to stop the running media containers first (they are left stopped so you can check the pool before starting them again). |
| **Auto-update opt-out** | Every launch downloads `setup.sh` and `docker-compose.yml` from the repo's `main` branch and runs them as root, so you are trusting that branch. Add `AUTO_UPDATE=0` to `/opt/friendbox/.env` (also accepts `false`, `no`, `off`) to turn it off; launch then prints a one-line note instead of checking. To update by hand later, re-run the bootstrap one-liner from Quick Start. |
| **Traefik minimum TLS 1.2** | A new `dynamic/tls.yml` sets `minVersion: VersionTLS12` for every HTTPS router. It is a separate file from `headers.yml` so existing installs get it too (written at launch if missing, never overwritten; delete it to go back to Traefik's defaults). The file provider does not watch for changes, so restart Traefik once to apply it. |
| **More healthchecks** | Jellyfin, Sonarr, Radarr, Prowlarr and qBittorrent now have a healthcheck, so `redeploy.sh --health` and `docker ps` show real health for them. "Healthy" means the web port answers with any HTTP status, so a configured URL base or login does not make a working app look broken. They get a 90-second start period for first-run database setup. |

> **Testing status:** the `AUTO_UPDATE` values (`0`, `false`, `OFF`, quoted, `1`, empty), the one-time `tls.yml` write, and the remove-disk prompts (last disk blocked, stop-containers choice, decline leaves the pool unchanged) were tested in a sandbox with stubbed `docker` and MergerFS helpers. The compose file was validated with `docker compose config` for every profile. The healthchecks and the TLS minimum were not run against live containers: the checks assume `curl` exists in the LinuxServer images, which it does in current builds.

---

## [3.6.0]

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

## [3.5.0]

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

## [3.4.0]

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

## [3.3.0]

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

## [3.2.0]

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

### Upgrading the media paths (existing installs)

The compose change takes effect when containers are recreated (menu 12 → 1). On the first launch after the update Friendbox prints a one-time reminder if it finds containers still using the old `/data/downloads` mount. Then:

1. **Download clients:** set the default save path to `/data/media/downloads` (qBittorrent: Options → Downloads; Deluge: Preferences → Downloads; NZBGet: Settings → Paths → `DestDir` and `InterDir`, leaving `MainDir` at `/config`, which holds NZBGet's queue and scripts). A Deluge `core.conf` still holding Friendbox's untouched defaults is updated for you.
2. **Existing torrents:** point them at the new path (qBittorrent: right-click → *Set location*; Deluge: *Move storage*), otherwise they show missing files.
3. **Sonarr / Radarr / Lidarr:** update the download client path or category to `/data/media/downloads`. Library root folders (`/data/media/tv`, `/data/media/movies`, `/data/media/music`) do **not** change, and neither do Plex, Jellyfin or Bazarr.
4. Keep **Settings → Media Management → Use Hardlinks instead of Copy** ticked. On a MergerFS pool the hardlink is created on the same disk as the downloaded file (tested, including when the library folder did not yet exist on that disk), so no extra pool settings are needed. A hardlink can never span two physical disks: if a download and its library folder genuinely live on different filesystems, the import still copies.

---

## [3.0.0]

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
