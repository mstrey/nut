# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Overview

Monitors an SMS (Alerta Brasil) UPS connected to a Raspberry Pi through a Prolific USB-serial adapter, and shuts down the other containers on the host when the battery is critical. All Bash + Docker. Code, logs and commit messages are in Portuguese.

## Commands

No linter or test suite. This is the live deployment: containers run from this directory.

```bash
docker compose up -d --build                      # first build compiles NUT from source (~2 min on a Pi 5)
docker compose up -d --build --no-deps nut-server # after changing config/ or entrypoint.sh (they are COPYed into the image)
docker restart ups-manager                        # after changing scripts/ups_manager.sh (bind-mounted)
docker exec nut-server upsc sms@localhost         # live UPS readings
docker logs ups-manager -f                        # power decisions (also in logs/, one file per hour, 7 days)
bash -n scripts/ups_manager.sh                    # syntax check
```

**Never test outage logic against the live stack**: `ups-manager` holds the Docker socket and really stops every container not in `IGNORED_CONTAINERS`, and sends real email. Instead run the script in a throwaway container (`docker run --rm --network none --entrypoint bash nut-nut-server`, no Docker socket) with stub `upsc`, `docker`, `curl`, `sleep`, `mount` and `umount` earlier in `PATH`. `upsc` is called twice per loop iteration.

## Architecture

Three parts, connected at runtime:

1. **`nut-server`** (`Dockerfile`, `entrypoint.sh`, `config/`): runs the `sms_ser` driver and `upsd`. The entrypoint replaces `${NUT_PASSWORD}` and `${UPS_PORT}` in the config files, waits for the adapter to appear, and then acts as a watchdog: if the driver or `upsd` dies, or the adapter vanishes or resolves to another tty, it exits 1 so `restart: always` starts over. `UPS_PORT` is a `/dev/serial/by-id/...` path (default in `docker-compose.yml`, overridable in `.env`) and the host's `/dev` is bind-mounted, because `ttyUSBn` numbers change on reconnect. Don't go back to a `ttyUSB0` device mapping.
2. **`ups-manager`** (`scripts/ups_manager.sh`): polls `upsc sms@nut-server`; starts only once `nut-server` is healthy. `sem_energia` decides whether mains is out: the driver publishes a single status and `BYPASS`/`BOOST`/`RB` hide `OB`, so for those it uses `battery.charger.status` (`discharging`/`floating` = on battery). It emails on power loss and return; during an outage, with `LB` or charge <= `THRESHOLD_HALT` (15), it stops the containers, and it restarts that same list when power returns. Transitions compare `EM_QUEDA` with `ESTAVA_EM_QUEDA`. Every reading goes to `logs/leituras-YYYYMMDD.csv` (90 days), but only once the kernel reports the clock as NTP-synced (`relogio_certo`, sticky per boot through `logs/relogio_acertado`), because the Pi has no RTC battery and boots with a stale time; power decisions never wait for the clock, and outage duration uses `/proc/uptime`; from 07:00 `relatorio_diario` summarizes the previous 24h into `logs/relatorio_diario.csv` (kept forever, evidence for the manufacturer) and emails it, retrying every 10 min until `logs/relatorio_enviado` has the date. The list is also saved (fsynced, before `docker stop`) to `logs/containers_parados`, because containers with `restart: unless-stopped` don't come back by themselves after a reboot: on startup the script reloads it and starts them once mains is on, retrying failures every 5 min. A new stop adds to the list instead of replacing it. `umount`/`mount -a` of `/mnt/storage` run inside the container and have no effect on the host.
3. **`host/`** (optional, runs on the host as systemd units, not in Docker): clean poweroff on critical battery with an RTC alarm to turn the Pi back on. **Inactive until `sudo host/ups-host.sh ativar`**, which requires an approved `teste-rtc` (this powers the Pi off). `ativar` installs copies in `/usr/local/lib/ups-host` and `/etc/systemd/system`, so rerun it after editing `host/`. Flow:
   - After stopping the containers, `ups-manager` writes their names to `logs/desligar.pedido`; the systemd path unit triggers `pedido`, which re-reads the UPS, arms the RTC and powers off.
   - On boot, `acordar` runs before Docker, reading the UPS with the driver binary copied from the container. Still critical: rearm and power off again. Otherwise boot continues and `religar` starts the saved containers.
   - Invariant: on any doubt (no reading, RTC not armed), leave the Pi on. A Pi that is halted while the UPS still supplies power doesn't turn on by itself when mains returns.

Separately, `host/copiar-evidencias.sh` (systemd timer `nut-evidencias`, active, 07:15, runs from this directory as `mstrey`) copies the CSVs and `logs/evidencias/` to `/mnt/storage/nut-evidencias`. It never deletes there and only runs with the disk mounted. Logs stay on the SD card on purpose: the external disk may lose power in an outage.

`CARGA_CRITICA` in `host/ups-host.sh` must match `THRESHOLD_HALT`, and `bateria_critica` there must follow the same rule as `sem_energia` (except that a missing battery indicator counts as an invalid reading).

NUT packages are also installed on the host, but their driver, enumerator and `nut-server` units are intentionally disabled or masked; only one process can use the serial port.
