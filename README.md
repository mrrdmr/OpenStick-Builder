# OpenStick Image Builder
Image builder for MSM8916 based 4G modem dongles

This builder uses the precompiled kernel, modules and device trees from the `linux-image` **deb** package of the [linux-MSM8916](https://github.com/mrrdmr/linux-MSM8916/releases) releases for Qualcomm MSM8916 devices. The newest release that ships a kernel deb is installed automatically; set `KERNEL_TAG` in `scripts/debootstrap.sh` (e.g. `0.02`) to pin a specific release.

> [!NOTE]
> This branch generates a `debian` image, use the [alpine branch](https://github.com/kinsamanka/OpenStick-Builder/tree/alpine) for an `alpine` image.

## Build Instructions
### Build locally
This has been tested to work on **Ubuntu 22.04** and on the GitHub Actions `ubuntu-latest` (**Ubuntu 26.04**) runner
- clone
  ```shell
  git clone --recurse-submodules https://github.com/mrrdmr/OpenStick-Builder.git
  cd OpenStick-Builder/
  ```
#### Quick
- build
  ```shell
  cd OpenStick-Builder/
  sudo ./build.sh
  ```
#### Detailed
- install dependencies
  ```shell
  sudo scripts/install_deps.sh
  ```
- build hyp and lk2nd

  these custom bootloader allows basic support for `extlinux.conf` file, similar to u-boot and depthcharge.
  It is built for the default board (**UFI001C**), other boards need the matching `LK2ND_COMPATIBLE` (see the script).
  ```shell
  sudo scripts/build_hyp_aboot.sh
  ```
- extract Qualcomm firmware

  extracts the bootloader and creates a new partition table that utilizes the full emmc space
  ```shell
  sudo scripts/extract_fw.sh
  ```
- create rootfs using debootstrap
  ```shell
  sudo scripts/debootstrap.sh
  ```

- build gadget-tools
  ```shell
  sudo scripts/build_gt.sh
  ```
- build ModemManager

  upstream ModemManager with the UFI001C patch (skip the preferred-networks
  request, which the modem firmware never answers). The release is the newest one
  with an even minor version in the Debian source pool (e.g. 1.24.2; odd minors
  such as 1.25.x are development snapshots and are skipped; set `MM_VERSION` to
  pin one), checked against the sha256 in its Debian `.dsc`. It is built **inside** the arm64
  chroot through qemu, so the compiler and the libc are the ones of the image.
  A cross build links the host's libc instead: that is how an image once shipped a
  `ModemManager` that required `GLIBC_2.42` while Debian stable provided 2.41, and the
  binary could not start at all. Both `build_gt.sh` and `build_modemmanager.sh` now
  run [`scripts/check-glibc.sh`](scripts/check-glibc.sh), which fails the build when
  a staged binary needs a newer glibc than the chroot has, and the ModemManager
  build additionally executes the binary in the chroot before staging it.
  ```shell
  sudo scripts/build_modemmanager.sh
  ```
- create images

  builds the sparse fastboot images (`files/boot.bin`, `files/rootfs.bin`) and the raw
  `out/openstick-full_emmc.bin` used for flashing over EDL
  ```shell
  sudo scripts/build_images.sh
  ```

The generated firmware files will be stored under the `files` directory

### On the cloud using Github Actions
1. Fork this repo
2. Run the [Build workflow](../../actions/workflows/build.yml)
   - click and run ***Run workflow***
   - once the workflow is done, click on the workflow summary and then download the resulting artifact

## Customizations
Edit [`scripts/setup.sh`](scripts/setup.sh) to add/remove packages. Note that this script is running inside the `chroot` environment.

What the image deliberately leaves out, to keep it small and its boot deterministic:

- the message catalogs of every locale except English (`/usr/share/locale`, 39 MiB);
  the image generates only `en_US.UTF-8`, other locales still work but fall back to
  English messages;
- `hostapd.service` is disabled: the access point belongs to `net-ctl.sh`, which runs
  hostapd on its own configuration under `/run/net-ctl`. With the package unit left
  enabled, an `/etc/hostapd/hostapd.conf` appearing later would start a second hostapd
  on the same interface.

## Firmware Installation
> [!WARNING]  
> The following commands can potentially brick your device, making it unbootable. Proceed with caution and at your own risk!

> [!IMPORTANT]  
> Make sure to perform a backup of the original firmware using the command `edl rf orig_fw.bin`

### Prerequisites
- [EDL](https://github.com/bkerler/edl)
- Android fastboot tool
  ```
  sudo apt install fastboot
  ```

### Steps
- Enter Qualcom EDL mode using this [guide](https://wiki.postmarketos.org/wiki/Zhihe_series_LTE_dongles_(generic-zhihe)#How_to_enter_flash_mode)
- Backup required partitions

  The following files are required from the original firmware:
  
     - `fsc.bin`
     - `fsg.bin`
     - `modem.bin`
     - `modemst1.bin`
     - `modemst2.bin`
     - `persist.bin`
     - `sec.bin`

  Skip this step if these files are already present
  ```shell
  for n in fsc fsg modem modemst1 modemst2 persist sec; do
      edl r ${n} ${n}.bin
  done
  ```
- Install `aboot`
  ```shell
  edl w aboot aboot.mbn
  ```
- Reboot to fastboot
  ```shell
  edl e boot
  edl reset
  ```
- Flash firmware

  > [!CAUTION]
  > **`gpt_both0.bin` is not a disk image.** It is a 67 sector fragment (34 primary + 32 partition entries + 1 backup header) of a 171 MiB template, and only `fastboot flash partition` may write it: lk2nd then patches the table to the real eMMC size. Writing it as a raw image (`edl w gpt_both0 ...`, or inside a `full_emmc.bin`) leaves a partition table whose partitions point past the data it describes and the stick no longer boots. Use the `full_emmc.bin` from the section below for raw EDL flashing.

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
- Restore original partitions
  ```shell
  for n in fsc fsg modem modemst1 modemst2 persist sec; do
      fastboot flash ${n} ${n}.bin
  done
  ```
- Reboot
  ```shell
  fastboot reboot
  ```

### Alternative: one-shot flash of a full eMMC image

`scripts/build_images.sh` also builds `out/openstick-full_emmc.bin` (checksum in `out/openstick-full_emmc.bin.sha256`): a complete raw image of the stick with

- a GPT for a 3.5 GiB disk, so it fits the 4 GB eMMC of a UFI001C with ~46 MiB to spare
- the bootloaders (`hyp`, `rpm`, `sbl1`, `tz`, `aboot`)
- the `boot` partition with the kernel, the device trees and `extlinux.conf`
- the `rootfs`, already grown to the size of its partition

The calibration partitions (`fsc`, `fsg`, `modem`, `modemst1`, `modemst2`, `persist`, `sec`) are left empty on purpose: they carry the IMEI and the RF calibration of one individual stick.

- flash it directly
  ```shell
  unzip openstick-full-emmc.zip
  edl wf openstick-full_emmc.bin
  ```

  this wipes the calibration of the stick unless you write it back afterwards (`edl w <partition> <file>`) or inject it before flashing, see below
- or use [openstick-installer](https://github.com/Basistiy/openstick-installer), which backs up the calibration, refuses to flash when a critical partition would stay blank, injects the partition files in place and reads the image back to verify the write
  - download the **`openstick-full-emmc`** artifact of the Actions run: it is served as `openstick-full-emmc.zip` and holds `openstick-full_emmc.bin` plus its `.sha256`, so it can be dropped into the installer's `dist/` folder as is, or extracted and picked with *Custom image*
  - the image is built for **UFI001C** (`thwc,ufi001c`): `aboot` and the device tree are board specific, a stick of another board needs a rebuild with the matching `LK2ND_COMPATIBLE` and `<BOARD>`
  - put `fsc.bin`, `fsg.bin`, `modemst1.bin`, `modemst2.bin`, `persist.bin` and `sec.bin` (`modem.bin` optional) into the installer's `calibration/` folder first
- the image size is `FULL_EMMC_SECTORS` (default `7340032` sectors, 3.5 GiB); set it to the sector count of a larger eMMC (`blockdev --getsz /dev/mmcblk0` on the stick) when building, but keep it below the device size: the installer rejects an image whose last partition ends past the backup GPT of the device
- unlike the fastboot flow, nothing has to be resized on the device: the rootfs already fills its partition

## Post-Install
- USB gadget: the default scheme is [`ncm-acm.scheme`](configs/templates/ncm-acm.scheme) (loaded by `usb-gadget.service`)
  - `usb0`: NCM network interface, a port of the LAN bridge `br0`, so the host gets its address from the same DHCP server as the Wi-Fi clients and reaches the stick at `192.168.5.1`
  - `ttyGS0`: CDC ACM serial console (115200 baud) with root auto-login
  - the other schemes from `configs/templates` are installed to `/etc/gt/templates`; to switch on the device
    ```shell
    gt rm -rf ncm-acm
    gt load rndis-os-desc.scheme rndis
    ```
    and edit `/etc/systemd/system/usb-gadget.service` to keep the change after a reboot

- Network configuration: [NetworkManager](https://networkmanager.dev) owns every interface. The connection profiles are written by [`net-ctl.sh`](scripts/setup.sh) from `/etc/net-ctl.conf`.

  The LAN is **one bridge, `br0`, `192.168.5.1/24`**, shared by NetworkManager (built-in DHCP server and NAT), and `usb0` plus the access-point interface are its ports. USB and Wi-Fi clients are therefore in the same broadcast domain: one DHCP pool, one gateway, `192.168.5.1`, and they can reach each other. Because the bridge belongs to NetworkManager, the USB side of the LAN comes up during boot even if `net-ctl.service` failed.

  | LAN `br0` | |
  | ----- | ---- |
  | ip addr | 192.168.5.1/24 |
  | ports | `usb0` (`usb lan` mode) and `wlan0` (plain `ap`) or `uap0` (`ap+sta`) |
  | client addresses | `192.168.5.10 - 192.168.5.254`, handed out by NetworkManager's built-in DHCP server |

  | Wi-Fi hotspot (`wlan0` in `ap` mode, `uap0` in `ap+sta` mode) | |
  | ----- | ---- |
  | ip addr | none of its own - the AP is a port of `br0`, so clients see `192.168.5.1` |
  | ssid | OpenStick |
  | password | 12345678 |
  | channel | 6 in `ap`; in `ap+sta` the AP follows the station's channel |
  | DHCP / NAT | NetworkManager's built-in server and masquerade on `br0` |

  `wifi ap+sta` runs the hotspot and the uplink on the single wcn36xx radio: the
  AP on `uap0` gets its own MAC address and follows the channel the station
  associated on, so `channel` above only applies to plain `ap`. The AP is a port
  of `br0`, exactly like the AP on `wlan0` in plain `ap` mode, so a Wi-Fi client
  ends up in the same `192.168.5.0/24` network as the USB host. Both interfaces
  share the same key table, so a client that keeps failing to join is worth a
  retry after `net-ctl.sh wifi ap+sta`.

  The two halves are run by different daemons, because NetworkManager cannot
  own the AP side of this driver:

  - the driver advertises `AP<=1 + managed<=1, total<=2, #channels<=1`, and
    mac80211 checks a combination over the interfaces that are *open*. With the
    station up, a second interface opened as a station is refused with `EBUSY`;
  - `iw` cannot create an AP interface to avoid that: `type ap` is rejected and
    `type __ap` is created as *managed*, i.e. exactly a second station;
  - `wpa_supplicant` (what NetworkManager uses) brings an interface up as a
    station first and switches to AP mode afterwards, so an AP profile on that
    second interface always dies with `Could not set interface uap0 flags (UP):
    Device or resource busy`.

  `hostapd` does the opposite order - it sets the type to AP while the interface
  is still down and only then brings it up - which fits the combination. That is
  why the access point is hostapd's in *both* AP modes, and it is also what puts
  the AP interface into `br0` (`bridge=br0` in `/run/net-ctl/hostapd.conf`), so
  the LAN needs no second DHCP server and no NAT rules of its own. NetworkManager
  keeps doing what it does well: `br0` (DHCP and NAT for the whole LAN) and, in
  `ap+sta`, the station on `wlan0`.

  What `net-ctl.sh` does for the AP: in `ap` mode it hands `wlan0` to hostapd
  (unmanaging it in NetworkManager first), in `ap+sta` it creates `uap0` with its
  own MAC and the station's channel; `uap0` is kept outside NetworkManager
  through `/etc/NetworkManager/conf.d/99-net-ctl-ap.conf`.

  Logs of the AP side: `/run/net-ctl/hostapd.log` (`journalctl -u net-ctl` only
  shows the one-shot boot step). Stop the AP with `net-ctl.sh wifi ap|sta|off`,
  never with `pkill hostapd`: hostapd is stopped with SIGTERM first and only then
  the driver is reloaded.

  One caveat when driving the stick by hand: do not start `net-ctl.sh` from a
  `systemd-run` transient unit. `hostapd -B` stays in that unit's cgroup, so when
  the unit finishes systemd kills the AP right after it came up (the log then
  shows `AP-ENABLED` followed by `CTRL-EVENT-TERMINATING`). A plain ssh session
  or `net-ctl.service` is fine - both keep the cgroup alive.

  `ap` and `ap+sta` reload the wcn36xx driver before the interface is brought
  up (`reload_wcn36xx` in `net-ctl.sh`). A BSS created on a firmware that came
  up with the boot never starts beaconing: hostapd still reports the AP as
  enabled, but no client sees the SSID, and tearing it down later fails with
  `hal_delete_bss failed`. The reload costs a few seconds and is what makes the
  hotspot work reliably on the first boot.

- `net-ctl.sh`: the network control script of the image

  `net-ctl.sh` lives in `/usr/local/bin` (already in `PATH`) and is the single
  entry point for Wi-Fi, USB and LTE. It is generated by
  [`scripts/setup.sh`](scripts/setup.sh), and `net-ctl.service` runs
  `net-ctl.sh --boot` once at startup to apply the saved configuration. A step
  that fails there (no uplink found, for example) does not stop the other steps.

  The commands store their result in `/etc/net-ctl.conf`, so the setting
  survives a reboot:

  | key | meaning | default |
  | --- | --- | --- |
  | `WIFI_MODE` | `ap`, `sta`, `ap+sta` or `off` | `ap` |
  | `WIFI_SSID`, `WIFI_PASS`, `WIFI_CHANNEL` | hotspot name, password (at least 8 characters), channel | `OpenStick`, `12345678`, `6` |
  | `STA_SSID`, `STA_PASS` | network the station uses as uplink | `Home-WiFi`, `HomePassword` |
  | `USB_MODE` | `lan` or `wan` | `lan` |
  | `LTE_MODE`, `MODEM_APN` | LTE state and APN; empty (or `set-apn auto`) leaves the choice to the network | `on`, empty |

  Change these on the device instead of editing the image:

  | command | effect |
  | --- | --- |
  | `net-ctl.sh wifi ap` | hotspot only: hostapd on `wlan0` with the configured channel, added to `br0` |
  | `net-ctl.sh wifi sta` | uplink only: `wlan0` associates with `STA_SSID` and gets an address by DHCP |
  | `net-ctl.sh wifi ap+sta` | both on the single radio: hostapd runs the AP on `uap0` (own MAC, the station's channel) and `uap0` is a port of `br0`, so Wi-Fi and USB clients share one LAN |
  | `net-ctl.sh wifi off` | stops hotspot and uplink and blocks the radio (details below) |
  | `net-ctl.sh set-ap <ssid> <password> [channel]` | new hotspot settings, applied at once unless Wi-Fi is off |
  | `net-ctl.sh set-sta <ssid> <password>` | new uplink credentials, applied at once in `sta` and `ap+sta` mode |
  | `net-ctl.sh usb lan` | `usb0` becomes a port of `br0` (`192.168.5.1/24`): the host gets an address from the stick and reaches it at `192.168.5.1` |
  | `net-ctl.sh usb wan` | `usb0` leaves the bridge and becomes an uplink: the stick gets an address from the host by DHCP and NATs its LAN clients to it |
  | `net-ctl.sh lte on` | activates the `lte` connection and keeps it on autoconnect, so it also comes up when the modem registers later |
  | `net-ctl.sh lte off` | deactivates the connection and its autoconnect, ending the data call and clearing `wwan0` |
  | `net-ctl.sh set-apn [apn]` | stores the APN and reconnects when LTE is on |
  | `net-ctl.sh repair` | re-asserts the saved setup after a NetworkManager restart: the bridge's address and ports, the station, the AP membership of `br0`, the data call |
  | `net-ctl.sh watchdog` | done by a timer: restarts the Wi-Fi when the firmware stopped passing frames or the AP is gone (see the firmware section) |
  | `net-ctl.sh status` | shows the modes, the interfaces and the modem state (operator, network, signal, IMEI, SIM, data call) |
  | `net-ctl.sh help` | prints the usage |

  Each mode owns its autoconnect flag: the `lte` profile and exactly one of the
  `usb-port`/`usb-wan` pair are written with `autoconnect=true` for the mode that
  is stored, the others with `false`. That is what makes a saved configuration
  come back after a reboot instead of silently falling back to the defaults -
  previously `usb wan` returned as `usb lan`, and the LTE call was dropped
  because it was only started by the boot step, before the modem registers.

- Who owns which setting

  | what | owner | note |
  | ---- | ----- | ---- |
  | `/etc/net-ctl.conf` | `net-ctl.sh` | the source of truth for modes, SSID, APN and credentials; edited by the commands above |
  | NM connection profiles | `net-ctl.sh` (generated) | rewritten from the config on every mode change, so `nmcli connection modify` is overwritten by the next `net-ctl.sh` run - change the config instead |
  | `br0` and its address/DHCP/NAT | NetworkManager | `lan-bridge`, `method=shared`; NM only creates it, `net-ctl.sh` never configures addressing |
  | `usb0` | NetworkManager | `usb-port` (a port of `br0`) or `usb-wan` (an uplink), whichever the saved `USB_MODE` is |
  | AP interface (`wlan0`/`uap0`) | `hostapd`, started by `net-ctl.sh` | NM is kept away from it (`unmanaged`), so the two never configure the same interface |
  | modem, bearers | ModemManager | only `mmcli` *reads* are used for `status`; the call is always requested through NM's `lte` profile, never with `qmicli`/`mmcli --connect` (see the QMI note below) |
  | 802.11 driver reload, rfkill | `net-ctl.sh` | the only places a mode change touches hardware directly |

  Two failure modes are worth knowing because the state looks healthy otherwise:

  - a NetworkManager restart (a package upgrade, or `systemctl restart
    NetworkManager`) re-creates `br0`: the AP interface silently drops out of the
    bridge, so the SSID is still visible but Wi-Fi clients are no longer in the
    LAN, and the station does not come back because its profile is not on
    autoconnect. `net-ctl.sh repair` restores all of it, and a drop-in from
    `scripts/setup.sh` (`NetworkManager.service.d/net-ctl-repair.conf`) runs that
    automatically once the boot step has completed;
  - the bridge can also survive as `connected (externally)` - present in the
    kernel, not owned by NetworkManager, so without an address, DHCP server or
    NAT. `net-ctl.sh` treats that as down and re-activates `lan-bridge`.

  `net-ctl.sh` re-executes itself through `sudo` when started as a normal user,
  so no full path and no manual `sudo` are needed. The same applies to
  `zram-setup.sh`, which is started by systemd as root.

- LTE

  The data call is made by ModemManager: NetworkManager's `lte` connection
  (type `gsm`) asks it to connect, applies the address of the connected bearer
  to `wwan0` with route metric 300, and NATs the shared networks to it.
  `net-ctl.sh lte on\|off` and `set-apn` activate and deactivate that
  connection, and `net-ctl.sh status` reports operator, network, signal and
  the call.

  With `LTE_MODE=on` the `lte` connection is written with `autoconnect=true`, so
  the call comes up by itself as soon as the modem is registered - not only from
  the boot step, which usually runs while the modem is still registering, and not
  only when the SIM was already inserted at boot. That is why `lte on` does not
  fail when the modem is not ready yet; it reports that instead. `lte off` writes
  `autoconnect=false` before it drops the call, otherwise NetworkManager would
  bring it straight back.

  LTE is a *backup* uplink next to the station: `wlan0` gets route metric 200 and
  `wwan0` 300, so Wi-Fi wins while it works. When the station goes away (out of
  range, `wifi off`) the `wwan0` default route stays and the LAN keeps its
  internet through the modem - no extra routing rule is needed, because
  NetworkManager masquerades `192.168.5.0/24` to whatever default route exists.

  The APN is empty by default, which asks the network to choose (`set-apn auto`
  returns to that). Some operators do not answer that request: the call then
  connects, `wwan0` gets an address, and **no packet comes back** (`RX: 0` on the
  interface, `ping -I wwan0` at 100% loss) while the modem and the bearer both
  look healthy - MegaFon RUS behaves that way. There the fix is to pin the value:
  `net-ctl.sh set-apn internet` (it is stored in `/etc/net-ctl.conf` as
  `MODEM_APN` and survives a reboot). `net-ctl.sh lte on` prints a reminder of
  that when the APN is empty.

  ModemManager is the only user of the modem's QMI port on purpose. The UFI001C
  modem firmware only passes IP packets for a data call whose WDS client was
  bound to the data port (`a2-mux-rmnet0`) with the link layer set to raw-ip
  before the call started. qmicli cannot combine that binding with
  `--wds-start-network` in one process, so a call made with qmicli comes up,
  gets an address and passes no data at all. ModemManager does the binding
  itself; keeping the port to a single reader also avoids two clients taking
  each other's replies.

  The distro package is used as-is for its data files (udev rules, D-Bus
  policy, mmcli) but its daemon is replaced during the build by a patched
  build of the upstream source: [`scripts/build_modemmanager.sh`](scripts/build_modemmanager.sh).
  The modem firmware never answers the NAS "Get Preferred Networks" request
  that ModemManager sends while loading the SIM, and while that request is
  outstanding it stops answering every other QMI request as well, so an
  unpatched ModemManager marks the modem invalid a few seconds after start.
  The patch leaves the preferred-networks feature reported as unsupported,
  the way other plugins already do: `sed` drops the two
  `load_preferred_networks` vfunc assignments from `src/mm-sim-qmi.c`, so the
  edit does not depend on the line numbers of a particular release (the build
  fails if the two assignments are not found).
  The patched daemon is packaged as its own Debian package,
  `modemmanager-openstick_<version>+openstick1` (only `/usr/sbin/ModemManager`;
  the build uses `-Dbuiltin_plugins=true`, so all plugins are compiled into
  the daemon and no plugin directory is shipped. udev rules, D-Bus policy,
  `mmcli` and the unit stay owned by the distro package, which remains
  installed as a dependency) and installed into the rootfs by the same
  script, so dpkg owns the file. The `.deb` is also published as the
  `modemmanager-deb` artifact (built in `debs/`), for installing on a running
  device: `sudo dpkg -i modemmanager-openstick_*_arm64.deb`.
  `scripts/setup.sh` additionally holds and pins the `modemmanager` package
  (`apt-mark hold`, `Pin-Priority: -1` in `/etc/apt/preferences.d/modemmanager`)
  so that a later `apt upgrade` cannot replace it with the stock daemon.

### AmneziaWG

The image ships the AmneziaWG userspace tools: [`scripts/build_awg_tools.sh`](scripts/build_awg_tools.sh)
builds `awg` and `awg-quick` from the newest
[amnezia-vpn/amneziawg-tools](https://github.com/amnezia-vpn/amneziawg-tools)
release (the release zips there are x86-only, so the tag source tarball is
used) inside the rootfs chroot, packages them as
`amneziawg-tools_<version>_arm64.deb`, installs that package into the image
(`Depends: bash, iproute2`, configs in `/etc/amnezia/amneziawg/`) and
publishes the `.deb` as the `amneziawg-deb` artifact (built in `debs/`).
The matching kernel module `amneziawg.ko` comes from the
[linux-MSM8916](https://github.com/mrrdmr/linux-MSM8916) kernel deb
(`kernel-deb` workflow, `awg_version` input), not from this repository.

  The udev rule `/etc/udev/rules.d/50-bam-dmux-a2.rules` pins
  `power/control=on` on `4080000.remoteproc:bam-dmux`. Without it the driver
  suspends one second after the last TX, `bam_dmux_pm_quiesce()` disarms the RX
  ring, and the PC line on this board never asserts again, so the ring is never
  re-armed: `dmesg` repeats `RX watchdog: quiesced (rx=held, ring disarmed)` and
  the interface cannot receive at all. The rule is the same
  `pm_runtime_forbid()` that `qcom,a2-pin` performs on boards whose DT sets it
  (`uf896`, `ufi003` do; `thwc,ufi001c` does not). With the rule the ring stays
  armed: `rx_tearing_down=0`, 32 slots submitted, `pc_state=1`,
  `pm_suspend_attempts=0`.


- The AP stays "enabled" but stops working (wedged Wi-Fi firmware)

  This one looks healthy from every angle but the clients: hostapd says
  `AP-ENABLED`, `iw` reports `type AP`, the SSID may still be visible, and yet
  nobody can join or pass traffic. The kernel log is the only place that shows
  it:

  ```
  wcn36xx: ERROR hal_remove_stakey response failed err=5
  wcn36xx: ERROR Failed to flush hardware tx queues
  ```

  `net-ctl.sh` watches for exactly those lines (and for `hal_delete_bss ...
  failed`, `Too many open files in system`) once a minute from
  `net-wifi-watchdog.timer`, and re-applies the saved Wi-Fi mode - which is the
  driver reload described below - when they show up or when hostapd/the AP
  interface is gone. A recovery is allowed at most once per five minutes and at
  most three times in a row; after that it stops and says a reboot is needed,
  because a firmware that dies this often is not going to be cured by another
  reload. Nothing is lost if the timer is late: `net-ctl.sh wifi ap|ap+sta`
  does the same thing by hand.

  Two details that cost time when reading the logs:

  - `wcn36xx: WARNING BSS or STA with addr <mac> not found` every 20 seconds is
    **not** this failure. It appears in a perfectly healthy state too (observed
    for 20 minutes for a MAC that belonged to no associated client: the client,
    a phone, had rotated its randomized MAC). The watchdog deliberately ignores
    it;
  - the reload itself logs key errors, so the watchdog looks only at what was
    logged *after* the previous recovery. Without that it recovered on its own
    log lines and escalated to "reboot recommended" while the AP was fine.

- Hotspot up but no client can join

  `net-ctl.sh wifi ap|ap+sta` reloads the driver before the AP is created, so
  a fresh boot comes up with a working hotspot. `wifi sta` and `wifi off` reload
  it first whenever an AP is running. There are two reasons for the reload:

  - the wcn36xx firmware can end up in a state where a BSS neither beacons nor
    can be deleted (`hal_delete_bss ... err=16`, `hal_delete_sta_self response
    failed err=7`), and after that every new vif fails with `Too many open files
    in system (-23)` (a driver error, not a file limit);
  - `uap0` cannot be removed at all through rtnetlink: wcn36xx implements no
    `del_virtual_intf`, so `ip link del uap0` returns `Operation not supported`
    and the vif only goes away with the reload.

  If the hotspot stops beaconing after the AP was killed by hand
  (`pkill hostapd`, `kill -9`), run `net-ctl.sh wifi ap+sta` again: a BSS left
  behind by a killed hostapd may need the reload (or, if the firmware is really
  wedged, `echo stop > /sys/class/remoteproc/remoteproc0/state` and `echo start`
  into the same file, which resets the Wi-Fi firmware without a reboot).

  `wifi off` deactivates the hotspot and station connections — reloading the
  wcn36xx driver first when an AP was running, because a firmware whose BSS
  delete already failed hangs on interface removal — and then soft-blocks the
  radio through rfkill and saves `WIFI_MODE='off'`, so the device comes up with
  Wi-Fi off after a reboot. Any `wifi ap|sta|ap+sta` unblocks it again.

- `Wi-Fi: station did not connect` right after `wifi off` or a driver reload

  The phy needs a moment to come back after the reload and the rfkill unblock:
  wpa_supplicant logs `CTRL-EVENT-SCAN-FAILED ret=-16` (busy) for a few seconds,
  and an activation that starts in that window runs into its own timeout. This
  is a race, not a wrong password - `net-ctl.sh` retries the activation three
  times a few seconds apart (`connect_sta`), so the message now means what it
  says. Re-running the same command is still harmless.

- LTE connects, has an address, but no traffic passes

  See the APN note in the LTE section: check `ip -s link show wwan0` for
  `RX: 0` and set the operator's APN with `net-ctl.sh set-apn`.

- Default user
  
  | | |
  | ----- | ---- |
  | username | user |
  | password | 1 |

  `ssh user@192.168.5.1` over the USB link (dropbear). The `root` account has an empty password on purpose, so `ssh root@192.168.5.1` works too; set one with `passwd` if the stick is reachable by others.

- The image is built for **UFI001C** (`thwc,ufi001c`) by default. If your device is based on another board, modify `/boot/extlinux/extlinux.conf` to use the correct devicetree
  ```shell
  sed -i 's/thwc-ufi001c/<BOARD>/' /boot/extlinux/extlinux.conf
  ```

  where `<BOARD>` is (the kernel deb ships its dtbs under `/dtbs/<kernel-version>/qcom/`)
     - `yiming-uz801v3` for **UZ801 v3** boards
     - `thwc-uf896` for **UF896** boards
     - `generic-ufi001b` for **UFI001B** boards
     - `generic-uf02` for **UF02** boards
     - `generic-hmuf02v5` for **HMUF02-V05** boards
     - `generic-mf800b` for **MF800** boards
     - `jz01-45-v33` (from this repo's `dtbs/`) for **JZxxx** boards
     - `fy-mf800` (from this repo's `dtbs/`) for older **MF800** boards

  Board specific bootloader features (e.g. the recovery button) require an `aboot.mbn` built with the matching `LK2ND_COMPATIBLE` in `scripts/build_hyp_aboot.sh`.

- To maximize the `rootfs` partition
  ```shell
  resize2fs /dev/disk/by-partlabel/rootfs
  ```

- To update the kernel of the `debian` image, install the deb from the [releases](https://github.com/mrrdmr/linux-MSM8916/releases) page
  ```shell
  wget https://github.com/mrrdmr/linux-MSM8916/releases/download/<tag>/linux-image-<version>-msm8916_<debversion>_arm64.deb
  sudo dpkg -i linux-image-<version>-msm8916_<debversion>_arm64.deb
  ```

  `<tag>` is the release tag and `<version>` the kernel version, e.g. `0.02` and `7.3.8`.
  The package installs `/boot/vmlinuz`, picks the devicetree matching the running board from
  `/proc/device-tree/compatible`, rewrites `/boot/extlinux/extlinux.conf` and runs `depmod`.
  The previous kernel stays available as `/boot/vmlinuz-<old-version>` for rollback.
