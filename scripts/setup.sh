#!/bin/sh -e

export DEBIAN_FRONTEND=noninteractive
export DEBCONF_NONINTERACTIVE_SEEN=true

# ==============================================================================
# Default user settings (can be changed later via net-ctl.sh or /etc/net-ctl.conf)
# ==============================================================================
MODEM_APN=""                  # Carrier APN (empty = automatic)
DEFAULT_LTE_MODE="on"         # Default LTE state on first boot: on | off
DEFAULT_USB_MODE="lan"        # Default USB mode on first boot: lan | wan

WIFI_SSID="OpenStick"      # Stick Wi-Fi AP SSID
WIFI_PASS="12345678"          # Stick Wi-Fi AP password (min 8 chars)
WIFI_CHANNEL="6"              # Default Wi-Fi AP channel (1-11)

STA_SSID="Home-WiFi"          # Upstream router SSID (for sta / ap+sta modes)
STA_PASS="HomePassword"       # Upstream router password
DEFAULT_WIFI_MODE="ap"        # Default Wi-Fi mode on first boot: ap | sta | ap+sta | off

# ==============================================================================
# 1. Prevent doc/man bloat and configure locale/timezone (Debian 13 / Trixie)
# ==============================================================================
mkdir -p /etc/dpkg/dpkg.cfg.d
cat << 'EOF' > /etc/dpkg/dpkg.cfg.d/01_nodoc
path-exclude=/usr/share/doc/*
path-exclude=/usr/share/man/*
path-exclude=/usr/share/info/*
path-exclude=/usr/share/locale/*
path-include=/usr/share/locale/en*
EOF

echo 'tzdata tzdata/Areas select Etc' | debconf-set-selections
echo 'tzdata tzdata/Zones/Etc select UTC' | debconf-set-selections
echo "locales locales/default_environment_locale select en_US.UTF-8" | debconf-set-selections
echo "locales locales/locales_to_be_generated multiselect en_US.UTF-8 UTF-8" | debconf-set-selections
rm -f "/etc/locale.gen"

apt-get update -qqy
apt-get upgrade -qqy
apt-get install -qqy --no-install-recommends \
    ca-certificates \
    dnsmasq-base \
    dropbear \
    iproute2 \
    iptables \
    iw \
    kmod \
    libconfig11 \
    locales \
    modemmanager \
    network-manager \
    procps \
    qrtr-tools \
    rmtfs \
    sudo \
    systemd-sysv \
    systemd-timesyncd \
    tzdata \
    udev \
    wpasupplicant

apt-get autoremove -qqy
apt-get clean
rm -rf /var/lib/apt/lists/* /var/cache/debconf/*-old /usr/share/doc/* /usr/share/man/* /usr/share/info/*

# Disable background maintenance timers that cause CPU/RAM spikes and eMMC wear
systemctl disable apt-daily.timer apt-daily-upgrade.timer man-db.timer e2scrub_all.timer 2>/dev/null || true

# ==============================================================================
# 2. Dropbear SSH server and user configuration
# ==============================================================================
if grep -q '^#*DROPBEAR_EXTRA_ARGS=' /etc/default/dropbear 2>/dev/null; then
    sed -i 's/^#*DROPBEAR_EXTRA_ARGS=.*/DROPBEAR_EXTRA_ARGS="-B"/' /etc/default/dropbear
else
    echo 'DROPBEAR_EXTRA_ARGS="-B"' >> /etc/default/dropbear
fi
systemctl enable dropbear

passwd -d root
id -u user >/dev/null 2>&1 || useradd -m -s /bin/bash user
echo "user:1" | chpasswd
echo 'user ALL=(ALL:ALL) NOPASSWD: ALL' > /etc/sudoers.d/user
chmod 0440 /etc/sudoers.d/user

# ==============================================================================
# 3. Keep systemd journal in RAM (protect eMMC flash from wear)
# ==============================================================================
mkdir -p /etc/systemd/journald.conf.d
cat << 'EOF' > /etc/systemd/journald.conf.d/volatile.conf
[Journal]
Storage=volatile
RuntimeMaxUse=12M
EOF

# ==============================================================================
# 4. NetworkManager owns all interfaces (usb, wifi, wwan)
#
# The connection profiles are written by net-ctl.sh (--init-configs during the
# build, and again whenever a setting changes): usb = shared 192.168.5.1/24,
# hotspot = AP on a shared 192.168.4.0/24, wifi-sta = uplink client, usb-wan =
# usb0 as an uplink, lte = gsm call through ModemManager. "shared" lets NM run
# its own DHCP server and NAT, so there is no bridge, no dnsmasq unit and no
# hand-written networkd config.

systemctl enable NetworkManager.service

# ==============================================================================

# ==============================================================================
# 6. Unified Network Control (Wi-Fi, USB LAN/WAN & LTE QMI)
# ==============================================================================
# NetworkManager runs its own wpa_supplicant (station and AP mode) and picks
# the profiles up through `nmcli connection reload`, so the image ships no
# hostapd/wpa_supplicant configuration of its own.

# Persistent configuration file for net-ctl.sh
cat << EOF > /etc/net-ctl.conf
WIFI_MODE='${DEFAULT_WIFI_MODE}'
WIFI_SSID='${WIFI_SSID}'
WIFI_PASS='${WIFI_PASS}'
WIFI_CHANNEL='${WIFI_CHANNEL}'
STA_SSID='${STA_SSID}'
STA_PASS='${STA_PASS}'
USB_MODE='${DEFAULT_USB_MODE}'
LTE_MODE='${DEFAULT_LTE_MODE}'
MODEM_APN='${MODEM_APN}'
EOF
chmod 0600 /etc/net-ctl.conf

# Keep the modem's A2 power domain up.  Without this, bam-dmux votes A2 down one
# second after the last TX; the modem power-collapses, bam_dmux_pm_quiesce()
# disarms the RX ring, and the PC line on this board never asserts again, so the
# ring is never re-armed: wwan0 keeps its IP address but receives zero packets.
# Writing "on" to power/control is the same pm_runtime_forbid() that the driver's
# qcom,a2-pin DT property performs on boards which set it (uf896 and ufi003 do,
# thwc,ufi001c does not).
mkdir -p /etc/udev/rules.d
cat << 'UDEV_A2' > /etc/udev/rules.d/50-bam-dmux-a2.rules
SUBSYSTEM=="platform", KERNEL=="4080000.remoteproc:bam-dmux", ATTR{power/control}="on"
UDEV_A2

# ModemManager is the only QMI client: NetworkManager's gsm connection makes
# the data call through it, and nothing else may open the QMI port while it
# runs, or two readers take each other's replies. The unit ships with the
# package; make sure it is enabled.
systemctl unmask ModemManager.service 2>/dev/null || true
systemctl enable ModemManager.service


cat << 'EOF' > /usr/local/bin/net-ctl.sh
#!/bin/sh -e
# net-ctl.sh is also used by hand, so do not hide it in /usr/local/sbin (not in a
# normal user's PATH) and do not fail with half-applied changes on permission
# errors: re-exec through sudo, which is passwordless for the user in this image.
# systemd starts the unit as root and skips the branch below.
if [ "$(id -u)" -ne 0 ] && command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
    exec sudo -n "$0" "$@"
fi

# Rules of engagement, so that this script cannot break NetworkManager (NM) or
# ModemManager (MM):
#   - every interface change goes through NM: profiles are written and then
#     "nmcli connection up/down" activates or deactivates them; the script never
#     changes addresses, routes or DHCP on an interface NM manages
#   - ModemManager is the only QMI client: nothing here opens the QMI port;
#     the LTE call is NM's gsm connection, modem state is read through mmcli
#   - the exceptions are the things NM does not do itself: the wcn36xx driver
#     reload (firmware quirk), creating the extra uap0 AP interface, uap0's MAC
#     address (NM keeps it: cloned-mac-address=preserve) and rfkill
CONF_FILE="/etc/net-ctl.conf"
NM_DIR=/etc/NetworkManager/system-connections

# Defaults if config is missing
WIFI_MODE="ap"
WIFI_SSID="OpenStick"
WIFI_PASS="12345678"
WIFI_CHANNEL="6"
STA_SSID="Home-WiFi"
STA_PASS="HomePassword"
USB_MODE="lan"
LTE_MODE="on"
MODEM_APN=""

[ -f "$CONF_FILE" ] && . "$CONF_FILE"

print_help() {
    cat << 'HELP'
net-ctl.sh - Wi-Fi, USB & LTE control
  wifi <ap|sta|ap+sta|off>
  set-ap <ssid> <pass> [ch]
  set-sta <ssid> <pass>
  usb <lan|wan>
  lte <on|off>
  set-apn [apn]
  status | help
HELP
}

quote_sh() {
    printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

save_config() {
    {
        printf 'WIFI_MODE=%s\n' "$(quote_sh "$WIFI_MODE")"
        printf 'WIFI_SSID=%s\n' "$(quote_sh "$WIFI_SSID")"
        printf 'WIFI_PASS=%s\n' "$(quote_sh "$WIFI_PASS")"
        printf 'WIFI_CHANNEL=%s\n' "$(quote_sh "$WIFI_CHANNEL")"
        printf 'STA_SSID=%s\n' "$(quote_sh "$STA_SSID")"
        printf 'STA_PASS=%s\n' "$(quote_sh "$STA_PASS")"
        printf 'USB_MODE=%s\n' "$(quote_sh "$USB_MODE")"
        printf 'LTE_MODE=%s\n' "$(quote_sh "$LTE_MODE")"
        printf 'MODEM_APN=%s\n' "$(quote_sh "$MODEM_APN")"
    } > "$CONF_FILE"
    chmod 0600 "$CONF_FILE"
}

# Connection profiles (NetworkManager keyfile). "shared" makes NM run its own
# DHCP server and NAT, so clients of the hotspot and of the USB port each get
# their own subnet. Hotspot address is 192.168.4.1, USB is 192.168.5.1.
write_profiles() {
    AP_IF="${AP_IF:-wlan0}"
    mkdir -p "$NM_DIR"
    chmod 0700 "$NM_DIR"

    cat << NMEOF > "$NM_DIR/usb.nmconnection"
[connection]
id=usb
type=ethernet
interface-name=usb0
autoconnect=${USB_AUTOCONNECT:-true}

[ethernet]

[ipv4]
address1=192.168.5.1/24
method=shared

[ipv6]
addr-gen-mode=default
method=disabled

[proxy]
NMEOF

    cat << NMEOF > "$NM_DIR/usb-wan.nmconnection"
[connection]
id=usb-wan
type=ethernet
interface-name=usb0
autoconnect=false

[ethernet]

[ipv4]
method=auto
route-metric=100

[ipv6]
addr-gen-mode=default
method=disabled

[proxy]
NMEOF

    cat << NMEOF > "$NM_DIR/wifi-sta.nmconnection"
[connection]
id=wifi-sta
type=wifi
interface-name=wlan0
autoconnect=false

[wifi]
mode=infrastructure
ssid=${STA_SSID}

[wifi-security]
key-mgmt=wpa-psk
psk=${STA_PASS}

[ipv4]
method=auto
route-metric=200

[ipv6]
addr-gen-mode=default
method=disabled

[proxy]
NMEOF

    # AP_CHANNEL is set only in plain ap mode: in ap+sta the single radio must
    # keep following the station's channel, so the profile leaves it open.
    # cloned-mac-address=preserve keeps the MAC address that was assigned to
    # uap0 (or the interface's own in plain ap mode) instead of restoring the
    # permanent one, which would collide with the station interface.
    cat << NMEOF > "$NM_DIR/hotspot.nmconnection"
[connection]
id=hotspot
type=wifi
interface-name=${AP_IF}
autoconnect=false

[wifi]
band=bg
mode=ap
${AP_CHANNEL:+channel=${AP_CHANNEL}}
ssid=${WIFI_SSID}
cloned-mac-address=preserve

[wifi-security]
group=ccmp;
key-mgmt=wpa-psk
pairwise=ccmp;
proto=rsn;
psk=${WIFI_PASS}

[ipv4]
address1=192.168.4.1/24
method=shared

[ipv6]
addr-gen-mode=default
method=disabled

[proxy]
NMEOF

    cat << NMEOF > "$NM_DIR/lte.nmconnection"
[connection]
id=lte
type=gsm
autoconnect=false

[gsm]
${MODEM_APN:+apn=${MODEM_APN}}

[ipv4]
method=auto
route-metric=300

[ipv6]
addr-gen-mode=default
method=disabled

[proxy]
NMEOF

    chmod 0600 "$NM_DIR"/*.nmconnection
    nmcli connection reload 2>/dev/null || true
}

set_rfkill_wifi() {
    VAL="$1" # 0 = unblock, 1 = soft block
    for rf in /sys/class/rfkill/rfkill*; do
        [ -f "$rf/type" ] || continue
        if [ "$(cat "$rf/type" 2>/dev/null)" = "wlan" ]; then
            echo "$VAL" > "$rf/soft" 2>/dev/null || true
        fi
    done
}

wait_for_ifaces() {
    # Only the rfkill soft-unblock is done by hand: NetworkManager owns the
    # link state of every interface it manages, so net-ctl.sh never runs
    # "ip link set wlan0 up" or similar behind its back.
    i=0
    while [ "$i" -lt 30 ]; do
        if [ -d /sys/class/net/wlan0 ]; then
            set_rfkill_wifi 0
            return 0
        fi
        sleep 1
        i=$((i + 1))
    done
    echo "Warning: wlan0 not found after 30s (wcnss firmware still loading?)" >&2
    return 1
}

# wcn36xx comes up from a cold boot in a state where a BSS created afterwards
# never starts beaconing, and a later stop fails with "hal_delete_bss ...
# err=16". Reloading the driver is the only reliable reset, so do it before the
# AP interface is created (also when leaving ap/ap+sta: "iw dev uap0 del" hangs
# inside the driver on a firmware whose BSS delete already failed).
# Bounded with timeout: a wedged firmware must not hang net-ctl.
reload_wcn36xx() {
    [ -d /sys/module/wcn36xx ] || return 0
    nmcli connection down hotspot 2>/dev/null || true
    nmcli connection down wifi-sta 2>/dev/null || true
    sleep 1
    timeout 20 modprobe -r wcn36xx 2>/dev/null || true
    sleep 2
    modprobe wcn36xx 2>/dev/null || true
    sleep 4
}

apply_wifi() {
    MODE="$1"

    # Leaving a running AP for sta/off goes through a driver reload as well: on
    # a firmware whose BSS delete already failed, "iw dev uap0 del" hangs inside
    # the driver and "net-ctl.sh wifi off" never returned.
    if [ "$MODE" = "sta" ] || [ "$MODE" = "off" ]; then
        if [ -d /sys/class/net/uap0 ] || nmcli -t -f NAME,DEVICE connection show --active 2>/dev/null | grep -q '^hotspot:'; then
            reload_wcn36xx
        fi
    fi

    case "$MODE" in
        off)
            # Both profiles are already down (reload_wcn36xx above took care of
            # that); blocking the radio through rfkill is the one switch NM
            # respects and never overrides by itself.
            write_profiles
            set_rfkill_wifi 1
            WIFI_MODE="off"
            save_config
            echo "Wi-Fi: OFF"
            ;;
        ap)
            reload_wcn36xx
            wait_for_ifaces || { echo "Wi-Fi: AP mode not applied, wlan0 is unavailable" >&2; return 1; }
            AP_IF=wlan0
            AP_CHANNEL="$WIFI_CHANNEL"
            write_profiles
            nmcli connection up hotspot || { echo "Wi-Fi: hotspot failed to activate" >&2; return 1; }
            WIFI_MODE="ap"
            save_config
            echo "Wi-Fi: AP mode (SSID: ${WIFI_SSID}, ch: ${WIFI_CHANNEL}, 192.168.4.1/24)"
            ;;
        sta)
            wait_for_ifaces || { echo "Wi-Fi: STA mode not applied, wlan0 is unavailable" >&2; return 1; }
            write_profiles
            nmcli connection up wifi-sta || { echo "Wi-Fi: station did not connect (wrong credentials or no network?)" >&2; return 1; }
            WIFI_MODE="sta"
            save_config
            echo "Wi-Fi: STA mode (connected to ${STA_SSID})"
            ;;
        ap+sta)
            reload_wcn36xx
            wait_for_ifaces || { echo "Wi-Fi: AP+STA mode not applied, wlan0 is unavailable" >&2; return 1; }
            AP_IF=uap0
            AP_CHANNEL=""
            write_profiles
            nmcli connection up wifi-sta || { echo "Wi-Fi: station did not connect (wrong credentials or no network?)" >&2; return 1; }

            iw dev wlan0 interface add uap0 type __ap || { echo "Wi-Fi: could not create uap0" >&2; return 1; }
            # wlan0 already carries a 02: address, so rewriting the first octet kept
            # it identical and the AP failed with "Name not unique on network" (the
            # driver hands the phy address to the new AP interface). Keep the vendor
            # bytes, force the locally-administered bit and give uap0 a distinct tail.
            ORIG_MAC=$(cat /sys/class/net/wlan0/address 2>/dev/null || true)
            if [ -z "$ORIG_MAC" ] || [ "$ORIG_MAC" = "00:00:00:00:00:00" ]; then
                AP_MAC="02:89:16:00:00:02"
            else
                AP_MAC="02:$(echo "$ORIG_MAC" | cut -d: -f2-4):00:02"
            fi
            case "$AP_MAC" in
                ??:??:??:??:??:??) ;;
                *) AP_MAC="02:89:16:00:00:02" ;;
            esac
            ip link set dev uap0 down
            if ! ip link set dev uap0 address "$AP_MAC"; then
                echo "Wi-Fi: could not give uap0 its own MAC ($AP_MAC)" >&2
                ip link del uap0 2>/dev/null || true
                return 1
            fi

            # The single radio keeps following the station's channel; the hotspot
            # profile leaves the channel open for exactly that reason.
            nmcli connection up hotspot || { echo "Wi-Fi: hotspot failed to activate on uap0" >&2; ip link del uap0 2>/dev/null || true; return 1; }
            CHAN=$(iw dev wlan0 info 2>/dev/null | awk '/channel/ {print $2}')
            WIFI_MODE="ap+sta"
            save_config
            echo "Wi-Fi: AP+STA mode (STA: ${STA_SSID}, AP: ${WIFI_SSID} [${AP_MAC}] on ch ${CHAN:-sta})"
            ;;
        *)
            echo "Invalid Wi-Fi mode: $MODE (expected: ap | sta | ap+sta | off)" >&2
            exit 1
            ;;
    esac
}

apply_usb() {
    STATE="$1"
    case "$STATE" in
        lan)
            write_profiles
            nmcli connection down usb-wan 2>/dev/null || true
            nmcli connection up usb 2>/dev/null || true
            USB_MODE="lan"
            save_config
            echo "USB: LAN mode (usb0 shared 192.168.5.1/24, the host gets an address)"
            ;;
        wan)
            write_profiles
            nmcli connection down usb 2>/dev/null || true
            nmcli connection up usb-wan 2>/dev/null || true
            USB_MODE="wan"
            save_config
            echo "USB: WAN mode (usb0 is an uplink, address by DHCP from the host)"
            ;;
        *)
            echo "Invalid USB mode: $STATE (expected: lan | wan)" >&2
            exit 1
            ;;
    esac
}

apply_lte() {
    STATE="$1"
    case "$STATE" in
        on)
            write_profiles
            nmcli connection up lte || { echo "LTE: connection failed (no network, SIM or signal?)" >&2; return 1; }
            LTE_MODE="on"
            save_config
            echo "LTE: ON (APN: ${MODEM_APN:-auto})"
            ;;
        off)
            nmcli connection down lte 2>/dev/null || true
            LTE_MODE="off"
            save_config
            echo "LTE: OFF"
            ;;
        *)
            echo "Invalid LTE state: $STATE (expected: on | off)" >&2
            exit 1
            ;;
    esac
}

# Index of the first modem ModemManager lists, or nothing
find_modem() {
    mmcli -L 2>/dev/null | grep -oE '/Modem/[0-9]+' | head -n 1 | cut -d/ -f3
}

# Value of one "key : value" line from `mmcli -K`; empty when unknown
mm_value() {
    KEY="$1"
    shift
    mmcli "$@" -K 2>/dev/null | awk -F ' *: *' -v k="$KEY" '$1 == k { print $2; exit }'
}

show_status() {
    echo "=== Network Status ==="
    echo "Wi-Fi mode : ${WIFI_MODE} (AP: '${WIFI_SSID}' ch ${WIFI_CHANNEL}, STA: '${STA_SSID}')"
    echo "USB mode   : ${USB_MODE}"
    echo "LTE mode   : ${LTE_MODE} (APN: '${MODEM_APN:-auto}')"
    echo "--- Interfaces ---"
    for i in usb0 wlan0 uap0 wwan0; do
        [ -d "/sys/class/net/$i" ] || continue
        ip -br addr show dev "$i" 2>/dev/null || true
    done
    echo "--- NetworkManager connections ---"
    nmcli -t -f NAME,TYPE,DEVICE connection show --active 2>/dev/null | sed 's/^/  /'
    echo "--- Modem (ModemManager) ---"
    MODEM=$(find_modem)
    if [ -z "$MODEM" ]; then
        echo "  no modem listed (ModemManager still starting, or modem not found)"
    else
        echo "  state      : $(mm_value modem.generic.state -m "$MODEM")"
        echo "  operator   : $(mm_value modem.3gpp.operator-name -m "$MODEM")"
        echo "  network    : $(mm_value 'modem.generic.access-technologies.value[1]' -m "$MODEM")"
        echo "  signal     : $(mm_value modem.generic.signal-quality.value -m "$MODEM") %"
        echo "  IMEI       : $(mm_value modem.generic.equipment-identifier -m "$MODEM")"
        echo "  SIM        : $(mm_value sim.properties.operator-name -i "$(mm_value modem.generic.sim -m "$MODEM")")"
        echo "--- LTE data call ---"
        N=$(mm_value modem.generic.bearers.length -m "$MODEM")
        i=1
        while [ "$i" -le "${N:-0}" ] 2>/dev/null; do
            b=$(mm_value "modem.generic.bearers.value[$i]" -m "$MODEM" | grep -o '[0-9]*$')
            if [ "$(mm_value bearer.status.connected -b "$b")" = "yes" ]; then
                echo "  bearer $b, $(mm_value bearer.ipv4-config.address -b "$b")/$(mm_value bearer.ipv4-config.prefix -b "$b") via $(mm_value bearer.ipv4-config.gateway -b "$b")"
            fi
            i=$((i + 1))
        done
    fi
}

# Boot-time helper: one failing subsystem must not abort the whole network setup
run_step() {
    STEP="$1"; shift
    "$@" || echo "net-ctl: '${STEP}' step failed, continuing" >&2
}

case "$1" in
    --init-configs)
        write_profiles
        ;;
    --boot)
        run_step usb apply_usb "${USB_MODE}"
        run_step lte apply_lte "${LTE_MODE}"
        run_step wifi apply_wifi "${WIFI_MODE}"
        ;;
    wifi)
        [ -n "$2" ] || { print_help >&2; exit 1; }
        apply_wifi "$2"
        ;;
    set-ap)
        [ -n "$2" ] && [ -n "$3" ] || { print_help >&2; exit 1; }
        [ ${#3} -ge 8 ] || { echo "Error: AP password must be at least 8 characters" >&2; exit 1; }
        WIFI_SSID="$2"
        WIFI_PASS="$3"
        [ -n "$4" ] && WIFI_CHANNEL="$4"
        save_config
        if [ "$WIFI_MODE" != "off" ]; then
            apply_wifi "$WIFI_MODE"
        else
            write_profiles
        fi
        ;;
    set-sta)
        [ -n "$2" ] && [ -n "$3" ] || { print_help >&2; exit 1; }
        STA_SSID="$2"
        STA_PASS="$3"
        save_config
        if [ "$WIFI_MODE" = "sta" ] || [ "$WIFI_MODE" = "ap+sta" ]; then
            apply_wifi "$WIFI_MODE"
        else
            write_profiles
        fi
        ;;
    usb)
        [ -n "$2" ] || { print_help >&2; exit 1; }
        apply_usb "$2"
        ;;
    lte)
        [ -n "$2" ] || { print_help >&2; exit 1; }
        apply_lte "$2"
        ;;
    set-apn)
        MODEM_APN="${2:-}"
        save_config
        if [ "$LTE_MODE" = "on" ]; then
            apply_lte "off"
            apply_lte "on"
        else
            write_profiles
            echo "APN updated to '${MODEM_APN:-auto}' (LTE currently OFF)"
        fi
        ;;
    status)
        show_status
        ;;
    help|-h|--help)
        print_help
        ;;
    *)
        print_help >&2
        exit 1
        ;;
esac
EOF
chmod +x /usr/local/bin/net-ctl.sh

# Generate the initial NetworkManager connection profiles (no interface is touched)
/usr/local/bin/net-ctl.sh --init-configs

cat << 'EOF' > /etc/systemd/system/net-ctl.service
[Unit]
Description=Unified Wi-Fi, USB and LTE Network Controller
After=NetworkManager.service msm-firmware-loader.service rmtfs.service qrtr-ns.service network.target
Wants=NetworkManager.service rmtfs.service qrtr-ns.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/bin/net-ctl.sh --boot

[Install]
WantedBy=multi-user.target
EOF

systemctl enable net-ctl.service

# ==============================================================================
# 7. Fast compressed swap in RAM (zram0: 100% RAM, lz4 via sysfs)
# ==============================================================================
cat << 'EOF' > /usr/local/bin/zram-setup.sh
#!/bin/sh -e
modprobe zram num_devices=1 2>/dev/null || true
[ -e /sys/block/zram0 ] || exit 0
MEM_BYTES=$(awk '/MemTotal/ {print $2 * 1024}' /proc/meminfo)
echo lz4 > /sys/block/zram0/comp_algorithm
echo "$MEM_BYTES" > /sys/block/zram0/disksize
mkswap /dev/zram0 >/dev/null
swapon -p 100 /dev/zram0
EOF
chmod +x /usr/local/bin/zram-setup.sh

cat << 'EOF' > /etc/systemd/system/zram-swap.service
[Unit]
Description=Configure zram swap device (100% RAM, lz4)
After=local-fs.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/bin/zram-setup.sh
ExecStop=/bin/sh -c 'swapoff /dev/zram0 2>/dev/null || true; echo 1 > /sys/block/zram0/reset 2>/dev/null || true'

[Install]
WantedBy=multi-user.target
EOF

systemctl enable zram-swap.service

mkdir -p /etc/sysctl.d
cat << 'EOF' > /etc/sysctl.d/99-net-ctl.conf
net.ipv4.ip_forward=1
EOF

cat << 'EOF' > /etc/sysctl.d/99-zram.conf
vm.swappiness=100
vm.page-cluster=0
vm.vfs_cache_pressure=100
vm.dirty_background_ratio=5
vm.dirty_ratio=10
EOF
