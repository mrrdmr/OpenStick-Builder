# OpenStick Image Builder
Image builder for MSM8916 based 4G modem dongles

The kernel, modules and device trees are not built here: they come from the `linux-image` **deb** package of the [linux-MSM8916](https://github.com/mrrdmr/linux-MSM8916/releases) releases. The newest release that ships a kernel deb is used; set `KERNEL_TAG` (e.g. `0.0.7`) in `scripts/debootstrap.sh` to pin one.

## Build Instructions

### On the cloud using GitHub Actions
1. Fork this repo
2. Run the [Build workflow](../../actions/workflows/build.yml) and download the artifacts:

   | artifact | contents |
   | --- | --- |
   | `openstick-debian` | `boot.bin`, `rootfs.bin` (sparse fastboot images), `gpt_both0.bin`, the bootloader images |
   | `openstick-full-emmc` | `openstick-full_emmc.bin` (see [one-shot flash](#alternative-one-shot-flash-of-a-full-emmc-image)) |
   | `modemmanager-deb` | `modemmanager-openstick_<version>_arm64.deb` |

### Locally
On a Debian/Ubuntu host, as root — `install_deps.sh` installs the build packages (including the cross compilers and `qemu-user` for the arm64 `chroot`):

```shell
sudo ./build.sh
```

`build.sh` runs the same steps as the workflow. The outputs are the same as the workflow artifacts: `files/` (fastboot images `boot.bin`, `rootfs.bin`, `gpt_both0.bin`, bootloader images), `debs/` `modemmanager-openstick`, `out/openstick-full_emmc.bin` (with `.sha256`) and `rootfs.tgz`.

## Customizations
Edit [`scripts/setup.sh`](scripts/setup.sh) to add or remove packages. The script runs inside the arm64 `chroot`.

What the image deliberately leaves out:

- the message catalogs of every locale except English (`/usr/share/locale`, 39 MiB). Only `en_US.UTF-8` is generated; other locales fall back to English messages
- `hostapd.service`: the access point is started by `net-ctl.sh` from its own configuration under `/run/net-ctl`. With the package unit enabled, an `/etc/hostapd/hostapd.conf` appearing later would start a second hostapd on the same interface

## Firmware Installation
> [!WARNING]
> The following commands can brick your device. Proceed at your own risk!

> [!IMPORTANT]
> Back up the original firmware first: `edl rf orig_fw.bin`

### Prerequisites
- [EDL](https://github.com/bkerler/edl)
- Android fastboot tool: `sudo apt install fastboot`

### Steps
- Enter Qualcomm EDL mode using this [guide](https://wiki.postmarketos.org/wiki/Zhihe_series_LTE_dongles_(generic-zhihe)#How_to_enter_flash_mode)
- Back up the calibration partitions. They are required from the original firmware and carry the IMEI and the RF calibration of your stick:

  ```shell
  for n in fsc fsg modem modemst1 modemst2 persist sec; do
      edl r ${n} ${n}.bin
  done
  ```

- Install `aboot` and reboot to fastboot:

  ```shell
  edl w aboot aboot.mbn
  edl e boot
  edl reset
  ```

- Flash the firmware

  > [!CAUTION]
  > **`gpt_both0.bin` is not a disk image.** It is a 67 sector fragment of a partition table template, and only `fastboot flash partition` may write it: lk2nd then patches the table to the real eMMC size. Written as a raw image it leaves a partition table that points past the data it describes and the stick no longer boots. Use `openstick-full_emmc.bin` for raw EDL flashing.

  ```shell
  fastboot flash partition gpt_both0.bin
  fastboot flash aboot aboot.mbn
  fastboot flash hyp hyp.mbn
  fastboot flash rpm rpm.mbn
  fastboot flash sbl1 sbl1.mbn
  fastboot flash tz tz.mbn
  fastboot flash boot boot.bin
  fastboot flash rootfs rootfs.bin
  ```

- Restore the calibration partitions and reboot:

  ```shell
  for n in fsc fsg modem modemst1 modemst2 persist sec; do
      fastboot flash ${n} ${n}.bin
  done
  fastboot reboot
  ```

### Alternative: one-shot flash of a full eMMC image
`scripts/build_images.sh` also builds `out/openstick-full_emmc.bin`: a raw image of the whole stick with the bootloaders, the `boot` partition (kernel, device trees, `extlinux.conf`) and a `rootfs` that already fills its partition, under a GPT for a 3.5 GiB disk. The calibration partitions are left empty on purpose.

- flash it directly:

  ```shell
  unzip openstick-full-emmc.zip
  edl wf openstick-full_emmc.bin
  ```

  This wipes the calibration unless you write it back afterwards (`edl w <partition> <file>`).

- or use [openstick-installer](https://github.com/mrrdmr/openstick-installer), which backs up the calibration, refuses to flash when a critical partition would stay blank, injects the partition files in place and reads the image back to verify the write. Drop `openstick-full-emmc.zip` into its `dist/` folder as is, and put `fsc.bin`, `fsg.bin`, `modemst1.bin`, `modemst2.bin`, `persist.bin` and `sec.bin` (`modem.bin` optional) into its `calibration/` folder.

The image is built for **UFI001C** (`thwc,ufi001c`): `aboot` and the device tree are board specific, a stick of another board needs a rebuild (see [Other boards](#other-boards)). Its size is `FULL_EMMC_SECTORS` (default `7340032`, 3.5 GiB); set it to the sector count of a larger eMMC (`blockdev --getsz /dev/mmcblk0`), but keep it below the device size.

## Post-Install
### USB gadget
The default scheme is [`ncm-acm.scheme`](configs/templates/ncm-acm.scheme), loaded by `usb-gadget.service`:

- `usb0`: NCM network interface, a port of the LAN bridge `br0`
- `ttyGS0`: CDC ACM serial console (115200 baud) with root auto-login

The other schemes from `configs/templates` are installed to `/etc/gt/templates`. To switch on the device:

```shell
gt rm -rf ncm-acm
gt load rndis-os-desc.scheme rndis
```

Edit `/etc/systemd/system/usb-gadget.service` to keep the change after a reboot.

### Network
[NetworkManager](https://networkmanager.dev) owns the interfaces, and [`net-ctl.sh`](scripts/setup.sh) writes its connection profiles from `/etc/net-ctl.conf`.

The LAN is **one bridge, `br0`, `192.168.5.1/24`**, shared by NetworkManager (built-in DHCP server and NAT). `usb0` and the access-point interface are its ports, so USB and Wi-Fi clients are in the same broadcast domain and can reach each other.

| LAN `br0` | |
| --- | --- |
| ip addr | 192.168.5.1/24 |
| ports | `usb0` (`usb lan`), `wlan0` (plain `ap`) or `uap0` (`ap+sta`) |
| client addresses | `192.168.5.10 - 192.168.5.254` |

| Wi-Fi hotspot | |
| --- | --- |
| ssid / password | OpenStick / 12345678 |
| channel | 6 in `ap`; in `ap+sta` the AP follows the station's channel |
| interface | `wlan0` in `ap`, `uap0` in `ap+sta` |

**The access point is run by hostapd, not by NetworkManager**, in both AP modes. The wcn36xx driver allows `AP<=1 + managed<=1, total<=2, #channels<=1`, and mac80211 checks that combination over the interfaces that are *open*. `wpa_supplicant` (which NetworkManager uses) brings an interface up as a station first and switches to AP mode afterwards, so a second AP interface always fails with `Device or resource busy`. `hostapd` sets the AP type while the interface is still down, which fits the combination. hostapd also puts the AP interface into `br0` (`bridge=br0` in `/run/net-ctl/hostapd.conf`), so the LAN needs one DHCP server and no NAT rules of its own. NetworkManager is kept away from the AP interface (`/etc/NetworkManager/conf.d/99-net-ctl-ap.conf`).

Things worth knowing:

- **Logs of the AP**: `/run/net-ctl/hostapd.log`; `journalctl -u net-ctl` only shows the boot step. Stop the AP with `net-ctl.sh wifi ap|sta|off`, never with `pkill hostapd`: hostapd is stopped with SIGTERM first and only then the driver is reloaded.
- **Do not run `net-ctl.sh` from a `systemd-run` transient unit.** `hostapd -B` stays in that unit's cgroup, and systemd kills the AP when the unit finishes (`AP-ENABLED` followed by `CTRL-EVENT-TERMINATING`). An ssh session or `net-ctl.service` is fine.
- **Driver reload**: `ap` and `ap+sta` reload the wcn36xx driver before the AP is created, because a BSS created on a firmware that came up with the boot never starts beaconing (hostapd still reports the AP as enabled). `wifi sta` and `wifi off` reload it first whenever an AP is running.
- **NetworkManager restart** (a package upgrade, `systemctl restart NetworkManager`) re-creates `br0`: the AP interface silently drops out of the bridge, so the SSID is visible but Wi-Fi clients are no longer in the LAN. `net-ctl.sh repair` restores everything; a drop-in (`NetworkManager.service.d/net-ctl-repair.conf`) runs it automatically after the boot step, and the Wi-Fi watchdog re-attaches the port on its own within a minute (the drop-in misses the boot window, because the boot step finishes far later than its 5 s check). `br0` can also survive as `connected (externally)` - present in the kernel but without an address, DHCP server or NAT; `net-ctl.sh` treats that as down and re-activates it.

| what | owner |
| ---- | ----- |
| `/etc/net-ctl.conf` | `net-ctl.sh`: the source of truth for modes, SSID, APN and credentials |
| NM connection profiles | `net-ctl.sh` (generated): `nmcli connection modify` is overwritten by the next run - change the config instead |
| `br0` and its address/DHCP/NAT | NetworkManager (`lan-bridge`, `method=shared`) |
| `usb0` | NetworkManager: `usb-port` (a port of `br0`) or `usb-wan` (an uplink) |
| AP interface (`wlan0`/`uap0`) | `hostapd`, started by `net-ctl.sh` |
| modem, bearers | ModemManager: `status` only reads with `mmcli`; the call is always requested through NM's `lte` profile, never with `qmicli` or `mmcli --connect` |
| 802.11 driver reload, rfkill | `net-ctl.sh`: the only places a mode change touches hardware directly |

### net-ctl.sh
`net-ctl.sh` lives in `/usr/local/bin` and is the single entry point for Wi-Fi, USB and LTE. `net-ctl.service` runs `net-ctl.sh --boot` once at startup to apply the saved configuration; a step that fails there (no uplink found, for example) does not stop the other steps. The commands store their result in `/etc/net-ctl.conf`, so the setting survives a reboot:

| key | meaning | default |
| --- | --- | --- |
| `WIFI_MODE` | `ap`, `sta`, `ap+sta` or `off` | `ap` |
| `WIFI_SSID`, `WIFI_PASS`, `WIFI_CHANNEL` | hotspot name, password (at least 8 characters), channel | `OpenStick`, `12345678`, `6` |
| `STA_SSID`, `STA_PASS` | network the station uses as uplink | `Home-WiFi`, `HomePassword` |
| `USB_MODE` | `lan` or `wan` | `lan` |
| `LTE_MODE`, `MODEM_APN` | LTE state and APN; empty (or `set-apn auto`) leaves the choice to the network | `on`, empty |

| command | effect |
| --- | --- |
| `net-ctl.sh wifi ap` | hotspot only: hostapd on `wlan0` with the configured channel |
| `net-ctl.sh wifi sta` | uplink only: `wlan0` associates with `STA_SSID` and gets an address by DHCP |
| `net-ctl.sh wifi ap+sta` | both on the single radio: hostapd runs the AP on `uap0` (own MAC, the station's channel) |
| `net-ctl.sh wifi off` | stops hotspot and uplink and blocks the radio; the device comes up with Wi-Fi off after a reboot |
| `net-ctl.sh set-ap <ssid> <password> [channel]` | new hotspot settings, applied at once unless Wi-Fi is off |
| `net-ctl.sh set-sta <ssid> <password>` | new uplink credentials, applied at once in `sta` and `ap+sta` mode |
| `net-ctl.sh usb lan` | `usb0` becomes a port of `br0`: the host gets an address from the stick and reaches it at `192.168.5.1` |
| `net-ctl.sh usb wan` | `usb0` leaves the bridge and becomes an uplink: the stick gets an address from the host by DHCP |
| `net-ctl.sh lte on` | activates the `lte` connection and keeps it on autoconnect |
| `net-ctl.sh lte off` | deactivates the connection and its autoconnect, ending the data call |
| `net-ctl.sh set-apn [apn]` | stores the APN and reconnects when LTE is on |
| `net-ctl.sh repair` | re-asserts the saved setup after a NetworkManager restart |
| `net-ctl.sh watchdog` | run by a timer: restarts Wi-Fi when the firmware stopped passing frames or the AP is gone |
| `net-ctl.sh status` | modes, interfaces and modem state (operator, network, signal, IMEI, SIM, data call) |
| `net-ctl.sh help` | usage |

Each mode owns its autoconnect flag: the `lte` profile and exactly one of `usb-port`/`usb-wan` are written with `autoconnect=true` for the mode that is stored, the others with `false`. That is what makes a saved configuration come back after a reboot.

`net-ctl.sh` re-executes itself through `sudo` when started as a normal user, so no full path and no manual `sudo` are needed.

### LTE
The data call is made by ModemManager: NetworkManager's `lte` connection (type `gsm`) asks it to connect, applies the address of the connected bearer to `wwan0` with route metric 300, and NATs the LAN to it. With `LTE_MODE=on` the profile is on autoconnect, so the call comes up by itself as soon as the modem is registered.

LTE is a *backup* uplink next to the station: `wlan0` has route metric 200 and `wwan0` 300, so Wi-Fi wins while it works, and the LAN keeps its internet through the modem when the station goes away.

**If LTE connects, gets an address, but no traffic passes** (`RX: 0` on `ip -s link show wwan0`), the APN is empty and your operator does not answer the automatic APN request (MegaFon RUS does). Pin it with `net-ctl.sh set-apn internet`.

ModemManager is the only user of the modem's QMI port: some MSM8916 firmware only passes IP packets for a call whose WDS client was bound to the data port (`a2-mux-rmnet0`, raw-ip) before the call started. `qmicli` cannot combine that binding with `--wds-start-network` in one process, so a call made with qmicli comes up and passes no data.

`net-ctl.sh lte off` also stops ModemManager, which has nothing to do while the call is down: that frees about 10 MiB, NetworkManager drops `wwan0qmi0`, and the modem itself stays powered. Nothing starts it on D-Bus access (`mmcli` only says it cannot find the process). `net-ctl.sh lte on` starts it again; the stopped state follows `LTE_MODE` across a reboot (`net-ctl.service` applies it after `ModemManager.service`).

The distro `modemmanager` package provides the data files (udev rules, D-Bus policy, `mmcli`, the unit). Its daemon is replaced by [`scripts/build_modemmanager.sh`](scripts/build_modemmanager.sh):

- the release is the newest one with an even minor version in the Debian source pool (odd minors such as 1.25.x are development snapshots; set `MM_VERSION` to pin one), checked against the sha256 in its Debian `.dsc`
- it is built **inside** the arm64 chroot through qemu, so the compiler and the libc are the ones of the image. A cross build links the host's libc instead, which is how an image once shipped a daemon that required `GLIBC_2.42` and could not start. [`scripts/check-glibc.sh`](scripts/check-glibc.sh) fails the build in that case, and the daemon is executed in the chroot before it is packaged
- the UFI001C firmware never answers the NAS "Get Preferred Networks" request, and while it is outstanding it stops answering every other QMI request as well. The build removes the two `load_preferred_networks` assignments from `src/mm-sim-qmi.c` with `sed`, and fails if they are not found
- the result is the package `modemmanager-openstick_<version>+openstick1` (only `/usr/sbin/ModemManager`, all plugins built in). `scripts/setup.sh` holds and pins the distro package so that `apt upgrade` cannot put the stock daemon back

The `.deb` is published as the `modemmanager-deb` artifact, for installing on a running device: `sudo dpkg -i modemmanager-openstick_*_arm64.deb`.

The udev rule `/etc/udev/rules.d/50-bam-dmux-a2.rules` pins `power/control=on` on `4080000.remoteproc:bam-dmux`. Without it the driver suspends one second after the last TX, `bam_dmux_pm_quiesce()` disarms the RX ring, and the PC line on this board never asserts again: `dmesg` repeats `RX watchdog: quiesced (rx=held, ring disarmed)` and the interface cannot receive at all. The rule is the same `pm_runtime_forbid()` that `qcom,a2-pin` performs on boards whose DT sets it (`uf896`, `ufi003` do; `thwc,ufi001c` does not).

`ssreqd` (a single-file C daemon using raw `AF_QIPCRTR`) provides the QMI SSREQ service (`0x35`, instance `0x10`, v1) early at boot (`DefaultDependencies=no`, before `sysinit.target`). It handles graceful modem restart requests (`0x22` via `4080000.remoteproc` sysfs) as well as shutdown/reboot (`0x20`/`0x21`), preventing the stock firmware's 5 s timeout crash (`ERR_FATAL("THIS IS INTENTIONAL RESET, NO RAMDUMP EXPECTED")`) when LTE is enabled.

### Web UI
The image optionally ships `net-web`, a small self-contained static web server that wraps `net-ctl.sh` at `http://192.168.5.1/`: status, Wi-Fi/USB/LTE modes, AP and uplink credentials, APN and repair, with the command output shown live. It listens on the LAN bridge address only (`br0`), so the uplink interfaces never see it. There is no login: the LAN already has ssh with a passwordless sudo account, and the page can do exactly what `net-ctl.sh` can. The forms are prefilled from `/etc/net-ctl.conf`, passwords included. Skip it with `NET_WEB=0 ./build.sh` or the `net_web=false` workflow input.

### Troubleshooting
- **The AP stays "enabled" but nobody can join or pass traffic** (wedged Wi-Fi firmware). hostapd says `AP-ENABLED`, `iw` reports `type AP`, the SSID may still be visible. The kernel log is the only place that shows it:

  ```text
  wcn36xx: ERROR hal_remove_stakey response failed err=5
  wcn36xx: ERROR Failed to flush hardware tx queues
  ```

  `net-ctl.sh` watches for those lines (and for `hal_delete_bss ... failed`, `Too many open files in system`) once a minute from `net-wifi-watchdog.timer` and re-applies the saved Wi-Fi mode, which is the driver reload. A recovery is allowed at most once per five minutes and three times in a row; after that it stops and asks for a reboot. By hand: `net-ctl.sh wifi ap|ap+sta`.

  `wcn36xx: WARNING BSS or STA with addr <mac> not found` every 20 seconds is **not** this failure: it appears in a healthy state too (a client with a rotated MAC). The watchdog ignores it, and it only looks at what was logged *after* the previous recovery.

- **Hotspot up, but no client can join.** Run `net-ctl.sh wifi ap+sta` again. The wcn36xx firmware can end up in a state where a BSS neither beacons nor can be deleted (`hal_delete_bss ... err=16`, `hal_delete_sta_self response failed err=7`), after which every new vif fails with `Too many open files in system (-23)` (a driver error, not a file limit). `uap0` cannot be removed through rtnetlink either (wcn36xx implements no `del_virtual_intf`: `ip link del uap0` returns `Operation not supported`), so the vif only goes away with the reload. If the firmware is really wedged, `echo stop > /sys/class/remoteproc/remoteproc0/state` and `echo start` into the same file reset it without a reboot.

- **`Wi-Fi: station did not connect` right after `wifi off` or a driver reload.** The phy needs a moment to come back: wpa_supplicant logs `CTRL-EVENT-SCAN-FAILED ret=-16` for a few seconds. `net-ctl.sh` retries the activation three times, so the message means what it says: check the credentials.

- **LTE connects, has an address, but no traffic passes.** See the APN note in [LTE](#lte).

### Default user
| | |
| --- | --- |
| username | user |
| password | 1 |

`ssh user@192.168.5.1` over the USB link (dropbear). `root` has an empty password on purpose, so `ssh root@192.168.5.1` works too; set one with `passwd` if the stick is reachable by others.

### Other boards
The image is built for **UFI001C** (`thwc,ufi001c`). For a stick of another board, point `/boot/extlinux/extlinux.conf` at the right devicetree:

```shell
sed -i 's/thwc-ufi001c/<BOARD>/' /boot/extlinux/extlinux.conf
```

`<BOARD>` is the name without `.dtb` of a devicetree under `/boot/dtbs/<kernel-version>/qcom/`. The MSM8916 modem dongles derive from `msm8916-ufi.dtsi` in the [linux-MSM8916](https://github.com/mrrdmr/linux-msm8916/tree/wip/msm8916/7.3/arch/arm64/boot/dts/qcom) tree (`wip/msm8916/7.3`):

| `<BOARD>` | `compatible` |
| --- | --- |
| `msm8916-thwc-ufi001c` | `thwc,ufi001c` (default) |
| `msm8916-thwc-uf896` | `thwc,uf896` (UF896) |
| `msm8916-generic-uf896` | `uf896,v1.1` (UF896) |
| `msm8916-generic-ufi001b` | `ufi001b,250605v0s` (UFI001B) |
| `msm8916-generic-uf02` | `uf02,250605v0s` (UF02) |
| `msm8916-generic-hmuf02v5` | `hmuf02v5,250605v0s` (HMUF02-V05) |
| `msm8916-generic-mf800` | `mf800,generic` (MF800) |
| `msm8916-generic-mf800b` | `mf800b,generic` (MF800B) |
| `msm8916-generic-ufi003_mb_v02` | `ufi003,mb-v02` |
| `msm8916-yiming-uz801v3` | `yiming,uz801-v3` (UZ801 v3) |
| `msm8916-generic-jz0145` | `jz0145,v33` |
| `msm8916-xiaoxun-jz0145-v33` | `xiaoxun,jz0145-v33` |
| `msm8916-generic-jz02` | `jz02,generic` |
| `msm8916-generic-jz08c-v50` | `jz08c-v50,generic` |
| `msm8916-generic-mifib-v12` | `mifib-v12,generic` |
| `msm8916-generic-mifid` | `mifid,generic` |

All of them are in the compatible property of their devicetree followed by qcom,msm8916. A different device tree is not the whole story: board-specific bootloader features (such as the recovery/EDL button mapped to KEY_HOME on GPIO 37, or reset/WPS buttons) need an aboot.mbn (specifically lk1st) built with the matching LK2ND_COMPATIBLE and LK2ND_BUNDLE_DTB="msm8916-512mb-mtp.dtb" in scripts/build_hyp_aboot.sh.
Because boards like the UFI-001B/C, UFI003, and MF601 share an identical cmdline (mdss_mdp.panel=1:spi:0:qcom,mdss_spi_st7735s_128128_cmd), lk2nd cannot automatically tell them apart and falls back to a generic zhihe,various profile. Additionally, on some models (like the uz801 v3.0), the stock aboot firmware is incompatible with qhypstub and tz firmware from db410c. Therefore, flashing a board-specific lk1st build is required to force the correct compatible string and enable automatic kernel DTB selection (lk2nd,dtb-files):

• thwc,ufi001c (UFI-001C/B) — loads msm8916-thwc-ufi001c, configures GPIO 37 (ACTIVE_LOW) for recovery/EDL.

• yiming,uz801-v3 (UZ801 v3.0) — loads msm8916-yiming-uz801v3 (matches st7735s or jdi_1080p panel cmdline).

• xiaoxun,jz0145-v33 (JZ0145 v33) — loads msm8916-xiaoxun-jz0145-v33 (matches st7796s_320p panel cmdline), configures GPIO 37 (ACTIVE_LOW) for recovery/EDL.

### Maintenance

- Update the kernel with the deb from the [releases](https://github.com/mrrdmr/linux-MSM8916/releases) page:

  ```shell
  wget https://github.com/mrrdmr/linux-MSM8916/releases/download/<tag>/linux-image-<version>-msm8916_<debversion>_arm64.deb
  sudo dpkg -i linux-image-<version>-msm8916_<debversion>_arm64.deb
  ```

  `<tag>` is the release tag and `<version>` the kernel version, e.g. `0.0.7` and `7.3.9`. The package installs `/boot/vmlinuz`, picks the devicetree matching the running board from `/proc/device-tree/compatible`, rewrites `/boot/extlinux/extlinux.conf` and runs `depmod`. The previous kernel stays available as `/boot/vmlinuz-<old-version>` for rollback.
