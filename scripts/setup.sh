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
    hostapd \
    iproute2 \
    iptables \
    iw \
    kmod \
    libconfig11 \
    libqmi-utils \
    locales \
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
# 4. Network bridge br0 (192.168.5.1/24), usb0 and wwan0 DHCP
# ==============================================================================
mkdir -p /etc/systemd/network

cat << 'EOF' > /etc/systemd/network/05-br0.netdev
[NetDev]
Name=br0
Kind=bridge
EOF

cat << 'EOF' > /etc/systemd/network/10-br0.network
[Match]
Name=br0

[Network]
Address=192.168.5.1/24
IPForward=yes
ConfigureWithoutCarrier=yes
EOF

cat << 'EOF' > /etc/systemd/network/20-usb0.network
[Match]
Name=usb0

[Network]
Bridge=br0
EOF

cat << 'EOF' > /etc/systemd/network/30-wwan0.network
[Match]
Name=wwan0

[Network]
DHCP=ipv4

[DHCPv4]
RouteMetric=300
EOF

systemctl enable systemd-networkd

# ==============================================================================
# 5. DHCP and DNS server on bridge br0 (dnsmasq)
# ==============================================================================
cat << 'EOF' > /etc/dnsmasq-br0.conf
interface=br0
bind-dynamic
dhcp-range=192.168.5.10,192.168.5.100,255.255.255.0,12h
dhcp-option=3,192.168.5.1
dhcp-option=6,192.168.5.1
cache-size=256
server=77.88.8.8
server=8.8.4.4
no-resolv
EOF

cat << 'EOF' > /etc/systemd/system/dnsmasq-br0.service
[Unit]
Description=DHCP and DNS server for br0
After=systemd-networkd.service
Wants=systemd-networkd.service

[Service]
ExecStart=/usr/sbin/dnsmasq -k -C /etc/dnsmasq-br0.conf
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

systemctl enable dnsmasq-br0.service

# ==============================================================================
# 6. Unified Network Control (Wi-Fi, USB LAN/WAN & LTE QMI)
# ==============================================================================
mkdir -p /etc/hostapd /etc/wpa_supplicant

if grep -q '^#*DAEMON_CONF=' /etc/default/hostapd 2>/dev/null; then
    sed -i 's|^#*DAEMON_CONF=.*|DAEMON_CONF="/etc/hostapd/hostapd.conf"|' /etc/default/hostapd
else
    echo 'DAEMON_CONF="/etc/hostapd/hostapd.conf"' >> /etc/default/hostapd
fi

systemctl unmask hostapd.service
systemctl disable hostapd.service 2>/dev/null || true
# net-ctl.sh runs wpa_supplicant@wlan0 when it needs a station link; the generic
# instance started at boot would keep wlan0 busy and make hostapd fail to start
systemctl mask wpa_supplicant.service 2>/dev/null || true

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

cat << 'EOF' > /usr/local/bin/qmi-connect.sh
#!/bin/sh
CONF_FILE="/etc/net-ctl.conf"
IFACE="wwan0"

[ -f "$CONF_FILE" ] && . "$CONF_FILE"
APN="${MODEM_APN:-}"

if [ "${LTE_MODE:-on}" = "off" ]; then
    exit 0
fi

# QMI transport: qcom bam-dmux exposes the modem as /dev/wwan0qmi0, while QRTR is
# only used on kernels that route QMI over the smd/qrtr bus. Pick whichever exists,
# a missing node is normal right after an SSR.
qmi_dev() {
    for d in /dev/wwan0qmi0 /dev/wwan0qmi1; do
        if [ -c "$d" ]; then
            printf '%s' "$d"
            return 0
        fi
    done
    printf '%s' "qrtr://0"
}

iptables -t nat -C POSTROUTING -o "$IFACE" -j MASQUERADE 2>/dev/null || \
    iptables -t nat -A POSTROUTING -o "$IFACE" -j MASQUERADE

RAW_IP_DONE=0
FOLLOW_PID=

# Start the call through a long-lived client: without --wds-follow-network the
# PDP context is torn down as soon as qmicli exits, which is why the modem showed
# "connected" for a second and then dropped back to "disconnected".
start_call() {
    if [ -n "$APN" ]; then
        ARG="apn='${APN}',ip-type=4"
    else
        ARG="ip-type=4"
    fi
    qmicli -d "$DEV" --wds-start-network="$ARG" --wds-follow-network \
        --client-no-release-cid > /run/qmi-follow.log 2>&1 &
    FOLLOW_PID=$!
    echo "$FOLLOW_PID" > /run/qmi-follow.pid
}

# The address is only known once the call is up, so read it back from WDS and put
# it on the bam-dmux netdev ourselves (there is no DHCP server on this link).
apply_settings() {
    SET=$(qmicli -d "$DEV" --wds-get-current-settings 2>/dev/null) || return 1
    ADDR=$(printf '%s\n' "$SET" | sed -n 's/.*IPv4 address: *\([0-9.]*\).*/\1/p' | head -1)
    MASK=$(printf '%s\n' "$SET" | sed -n 's/.*IPv4 subnet mask: *\([0-9.]*\).*/\1/p' | head -1)
    GW=$(printf '%s\n' "$SET" | sed -n 's/.*IPv4 gateway address: *\([0-9.]*\).*/\1/p' | head -1)
    MTU=$(printf '%s\n' "$SET" | sed -n 's/.*IPv4 MTU: *\([0-9]*\).*/\1/p' | head -1)
    [ -n "$ADDR" ] && [ -n "$GW" ] || return 1
    case "$MASK" in
        255.255.255.252) PREFIX=30 ;;
        255.255.255.248) PREFIX=29 ;;
        255.255.255.240) PREFIX=28 ;;
        255.255.255.224) PREFIX=27 ;;
        255.255.255.192) PREFIX=26 ;;
        255.255.255.128) PREFIX=25 ;;
        255.255.255.0)   PREFIX=24 ;;
        *)               PREFIX=24 ;;
    esac
    ip addr replace "$ADDR/$PREFIX" dev "$IFACE" 2>/dev/null || \
        ip addr add "$ADDR/$PREFIX" dev "$IFACE" 2>/dev/null || true
    ip link set "$IFACE" up 2>/dev/null || true
    ip route replace default via "$GW" dev "$IFACE" metric 300 2>/dev/null || true
    case "$MTU" in
        ''|*[!0-9]*) MTU="" ;;
    esac
    if [ -n "$MTU" ] && [ "$MTU" -gt 576 ]; then
        ip link set "$IFACE" mtu "$MTU" 2>/dev/null || true
    fi
    echo "LTE: data call up, $ADDR/$PREFIX via $GW"
    return 0
}

while true; do
    DEV=$(qmi_dev)

    # The modem firmware returns from an SSR in 'shutting-down' and only accepts
    # NAS/WDS requests once it is back online, so nudge it every cycle.
    MODE=$(qmicli -d "$DEV" --dms-get-operating-mode 2>/dev/null | sed -n "s/.*Mode: '\([^']*\)'.*/\1/p" || true)
    if [ -n "$MODE" ] && [ "$MODE" != "online" ]; then
        qmicli -d "$DEV" --dms-set-operating-mode=online >/dev/null 2>&1 || true
    fi

    if [ "$RAW_IP_DONE" -eq 0 ] && [ -d "/sys/class/net/${IFACE}" ]; then
        if [ -f "/sys/class/net/${IFACE}/qmi/raw_ip" ]; then
            ip link set "$IFACE" down 2>/dev/null || true
            echo Y > "/sys/class/net/${IFACE}/qmi/raw_ip" 2>/dev/null || true
        fi
        ip link set "$IFACE" up 2>/dev/null || true
        RAW_IP_DONE=1
    fi

    # Fast check: skip QMI IPC calls if wwan0 already holds a global IPv4 lease
    if ip -4 -o addr show dev "$IFACE" scope global 2>/dev/null | grep -q 'inet '; then
        sleep 20
        continue
    fi

    if [ -z "$FOLLOW_PID" ] || ! kill -0 "$FOLLOW_PID" 2>/dev/null; then
        if qmicli -d "$DEV" --nas-get-serving-system >/dev/null 2>&1; then
            echo "Starting QMI network..."
            start_call
            sleep 3
        fi
    fi

    apply_settings || true
    sleep 10
done
EOF
chmod +x /usr/local/bin/qmi-connect.sh

cat << 'EOF' > /etc/systemd/system/qmi-connect.service
[Unit]
Description=Lightweight QMI Modem Auto-Connect
After=rmtfs.service qrtr-ns.service systemd-networkd.service
Wants=rmtfs.service qrtr-ns.service

[Service]
Type=simple
ExecStart=/usr/local/bin/qmi-connect.sh
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

# Managed by net-ctl.service on boot
systemctl disable qmi-connect.service 2>/dev/null || true

cat << 'EOF' > /usr/local/bin/net-ctl.sh
#!/bin/sh -e
# net-ctl.sh is also used by hand, so do not hide it in /usr/local/sbin (not in a
# normal user's PATH) and do not fail with half-applied changes on permission
# errors: re-exec through sudo, which is passwordless for the user in this image.
# systemd starts the unit as root and skips the branch below.
if [ "$(id -u)" -ne 0 ] && command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
    exec sudo -n "$0" "$@"
fi

# br0 clients (Wi-Fi AP, USB LAN) need IPv4 forwarding to reach the uplink; without
# it they get a DHCP lease and then no route at all.
sysctl -q -w net.ipv4.ip_forward=1 2>/dev/null || echo 1 > /proc/sys/net/ipv4/ip_forward 2>/dev/null || true

CONF_FILE="/etc/net-ctl.conf"

# QMI transport: qcom bam-dmux exposes the modem as /dev/wwan0qmi0, while QRTR is
# only used on kernels that route QMI over the smd/qrtr bus. Pick whichever exists,
# a missing node is normal right after an SSR.
qmi_dev() {
    for d in /dev/wwan0qmi0 /dev/wwan0qmi1; do
        if [ -c "$d" ]; then
            printf '%s' "$d"
            return 0
        fi
    done
    printf '%s' "qrtr://0"
}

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

write_wifi_configs() {
    cat << HOSTAPD > /etc/hostapd/hostapd.conf
interface=wlan0
bridge=br0
driver=nl80211
ctrl_interface=/run/hostapd
ctrl_interface_group=0
ssid=${WIFI_SSID}
hw_mode=g
channel=${WIFI_CHANNEL}
ieee80211n=1
ht_capab=[SHORT-GI-20]
wmm_enabled=1
auth_algs=1
wpa=2
wpa_passphrase=${WIFI_PASS}
wpa_key_mgmt=WPA-PSK
rsn_pairwise=CCMP
HOSTAPD
    chmod 0600 /etc/hostapd/hostapd.conf

    cat << WPA > /etc/wpa_supplicant/wpa_supplicant-wlan0.conf
ctrl_interface=/run/wpa_supplicant
update_config=1

network={
    ssid="${STA_SSID}"
    psk="${STA_PASS}"
}
WPA
    chmod 0600 /etc/wpa_supplicant/wpa_supplicant-wlan0.conf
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
    i=0
    while [ "$i" -lt 30 ]; do
        if [ -d /sys/class/net/wlan0 ] && [ -d /sys/class/net/br0 ]; then
            set_rfkill_wifi 0
            ip link set wlan0 up 2>/dev/null || true
            return 0
        fi
        sleep 1
        i=$((i + 1))
    done
    MISSING=""
    [ -d /sys/class/net/br0 ] || MISSING="br0"
    [ -d /sys/class/net/wlan0 ] || MISSING="${MISSING:+${MISSING} }wlan0"
    echo "Warning: ${MISSING} not found after 30s (wcnss firmware still loading?)" >&2
    return 1
}

# wcn36xx comes up from a cold boot in a state where a BSS created afterwards
# never starts beaconing: hostapd logs "AP-ENABLED", clients never see the SSID,
# and a later stop fails with "hal_delete_bss ... err=16".  Reloading the driver
# is the only reliable reset, so do it before the AP interface is created.
# Bounded with timeout: a wedged firmware must not hang net-ctl.
reload_wcn36xx() {
    [ -d /sys/module/wcn36xx ] || return 0
    systemctl stop hostapd 2>/dev/null || true
    systemctl stop wpa_supplicant@wlan0 2>/dev/null || true
    sleep 1
    timeout 20 modprobe -r wcn36xx 2>/dev/null || true
    sleep 2
    modprobe wcn36xx 2>/dev/null || true
    sleep 4
}

cleanup_wifi() {
    systemctl stop hostapd 2>/dev/null || true
    systemctl stop wpa_supplicant@wlan0 2>/dev/null || true
    # Bounded: this request hangs in the driver on a firmware whose BSS delete
    # already failed (see the note in apply_wifi()).
    timeout 10 iw dev uap0 del 2>/dev/null || true
    ip link set wlan0 nomaster 2>/dev/null || true
    rm -f /etc/systemd/network/25-wlan0-sta.network
    while iptables -t nat -C POSTROUTING -o wlan0 -j MASQUERADE 2>/dev/null; do
        iptables -t nat -D POSTROUTING -o wlan0 -j MASQUERADE
    done
}

enable_sta_network() {
    cat << 'NET' > /etc/systemd/network/25-wlan0-sta.network
[Match]
Name=wlan0

[Network]
DHCP=ipv4

[DHCPv4]
RouteMetric=200
NET
    iptables -t nat -C POSTROUTING -o wlan0 -j MASQUERADE 2>/dev/null || \
        iptables -t nat -A POSTROUTING -o wlan0 -j MASQUERADE
    networkctl reload 2>/dev/null || true
    networkctl reconfigure wlan0 2>/dev/null || true
}

# networkd can run its first DHCP attempt before wpa_supplicant finished the
# association, leaving wlan0 without a lease while the AP is already up. Nudge
# it once and wait, otherwise the hotspot has no uplink after a reboot.
wait_sta_address() {
    i=0
    while [ "$i" -lt 20 ]; do
        if ip -4 -o addr show dev wlan0 scope global 2>/dev/null | grep -q 'inet '; then
            return 0
        fi
        if [ "$i" -eq 4 ]; then
            networkctl reconfigure wlan0 >/dev/null 2>&1 || true
        fi
        sleep 1
        i=$((i + 1))
    done
    echo "Warning: wlan0 has no IPv4 lease, the uplink may be unusable" >&2
    return 1
}

apply_wifi() {
    MODE="$1"
    write_wifi_configs

    # Leaving a running AP for sta/off goes through a driver reload as well: on
    # a firmware whose BSS delete already failed, "iw dev uap0 del" hangs inside
    # the driver and "net-ctl.sh wifi off" never returned. Unloading the module
    # removes uap0 without sending that request.
    if [ "$MODE" = "sta" ] || [ "$MODE" = "off" ]; then
        if [ -d /sys/class/net/uap0 ] || systemctl is-active --quiet hostapd 2>/dev/null; then
            reload_wcn36xx
        fi
    fi

    case "$MODE" in
        off)
            cleanup_wifi
            ip link set wlan0 down 2>/dev/null || true
            set_rfkill_wifi 1
            networkctl reload 2>/dev/null || true
            WIFI_MODE="off"
            save_config
            echo "Wi-Fi: OFF"
            ;;
        ap)
            reload_wcn36xx
            wait_for_ifaces || { echo "Wi-Fi: AP mode not applied, wlan0 is unavailable" >&2; return 1; }
            cleanup_wifi
            sed -i 's/^interface=.*/interface=wlan0/' /etc/hostapd/hostapd.conf
            networkctl reload 2>/dev/null || true
            networkctl reconfigure br0 2>/dev/null || true
            sleep 1
            systemctl start hostapd || { echo "Wi-Fi: hostapd failed to start" >&2; return 1; }
            WIFI_MODE="ap"
            save_config
            echo "Wi-Fi: AP mode (SSID: ${WIFI_SSID}, ch: ${WIFI_CHANNEL} -> br0)"
            ;;
        sta)
            wait_for_ifaces || { echo "Wi-Fi: STA mode not applied, wlan0 is unavailable" >&2; return 1; }
            cleanup_wifi
            enable_sta_network
            systemctl start wpa_supplicant@wlan0 || true
            WIFI_MODE="sta"
            save_config
            wait_sta_address || true
            echo "Wi-Fi: STA mode (connecting to ${STA_SSID})"
            ;;
        ap+sta)
            reload_wcn36xx
            wait_for_ifaces || { echo "Wi-Fi: AP+STA mode not applied, wlan0 is unavailable" >&2; return 1; }
            # wcn36xx runs both roles on one radio, so the AP has to follow the STA
            # channel; the channel from the config is ignored in this mode.
            cleanup_wifi
            enable_sta_network
            systemctl start wpa_supplicant@wlan0 || true

            echo "Waiting for STA (wlan0) to connect and lock channel..."
            CHAN=""
            i=0
            while [ "$i" -lt 15 ]; do
                CHAN=$(iw dev wlan0 info 2>/dev/null | awk '/channel/ {print $2}')
                [ -n "$CHAN" ] && break
                sleep 1
                i=$((i + 1))
            done

            if [ -z "$CHAN" ] || [ "$CHAN" -lt 1 ] || [ "$CHAN" -gt 11 ] 2>/dev/null; then
                echo "Warning: STA channel '${CHAN:-none}' unsupported for 2.4GHz AP, using channel ${WIFI_CHANNEL}"
                CHAN="${WIFI_CHANNEL}"
            fi

            wait_sta_address || true

            iw dev wlan0 interface add uap0 type __ap || { echo "Wi-Fi: could not create uap0" >&2; return 1; }
            # wlan0 already carries a 02: address, so rewriting the first octet kept
            # it identical and hostapd failed with "Name not unique on network" (the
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

            sed -i 's/^interface=.*/interface=uap0/' /etc/hostapd/hostapd.conf
            sed -i "s/^channel=.*/channel=${CHAN}/" /etc/hostapd/hostapd.conf
            if ! systemctl start hostapd; then
                echo "Wi-Fi: hostapd failed to start on uap0, dropping the AP interface" >&2
                ip link del uap0 2>/dev/null || true
                return 1
            fi
            ip link set dev uap0 master br0 2>/dev/null || true
            WIFI_MODE="ap+sta"
            save_config
            echo "Wi-Fi: AP+STA mode (STA: ${STA_SSID}, AP: ${WIFI_SSID} [$AP_MAC] -> br0 on ch ${CHAN})"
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
            ip link set usb0 nomaster 2>/dev/null || true
            cat << 'NET' > /etc/systemd/network/20-usb0.network
[Match]
Name=usb0

[Network]
Bridge=br0
NET
            while iptables -t nat -C POSTROUTING -o usb0 -j MASQUERADE 2>/dev/null; do
                iptables -t nat -D POSTROUTING -o usb0 -j MASQUERADE
            done
            ip addr flush dev usb0 2>/dev/null || true
            networkctl reload 2>/dev/null || true
            networkctl reconfigure usb0 br0 2>/dev/null || true
            USB_MODE="lan"
            save_config
            echo "USB: LAN mode (usb0 -> br0 192.168.5.1/24)"
            ;;
        wan)
            ip link set usb0 nomaster 2>/dev/null || true
            cat << 'NET' > /etc/systemd/network/20-usb0.network
[Match]
Name=usb0

[Network]
DHCP=ipv4

[DHCPv4]
RouteMetric=100
NET
            iptables -t nat -C POSTROUTING -o usb0 -j MASQUERADE 2>/dev/null || \
                iptables -t nat -A POSTROUTING -o usb0 -j MASQUERADE
            networkctl reload 2>/dev/null || true
            networkctl reconfigure usb0 2>/dev/null || true
            USB_MODE="wan"
            save_config
            echo "USB: WAN mode (usb0 DHCP client + NAT)"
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
            LTE_MODE="on"
            save_config
            systemctl restart qmi-connect.service
            echo "LTE: ON (APN: ${MODEM_APN:-auto})"
            ;;
        off)
            LTE_MODE="off"
            save_config
            systemctl stop qmi-connect.service 2>/dev/null || true
            if [ -f /run/qmi-pdh ]; then
                PDH=$(cat /run/qmi-pdh 2>/dev/null || true)
                [ -n "$PDH" ] && qmicli -d "$(qmi_dev)" --wds-stop-network="$PDH" >/dev/null 2>&1 || true
                rm -f /run/qmi-pdh
            fi
            ip addr flush dev wwan0 2>/dev/null || true
            ip link set wwan0 down 2>/dev/null || true
            while iptables -t nat -C POSTROUTING -o wwan0 -j MASQUERADE 2>/dev/null; do
                iptables -t nat -D POSTROUTING -o wwan0 -j MASQUERADE
            done
            echo "LTE: OFF"
            ;;
        *)
            echo "Invalid LTE state: $STATE (expected: on | off)" >&2
            exit 1
            ;;
    esac
}

show_status() {
    echo "=== Network Status ==="
    echo "Wi-Fi mode : ${WIFI_MODE} (AP: '${WIFI_SSID}' ch ${WIFI_CHANNEL}, STA: '${STA_SSID}')"
    echo "USB mode   : ${USB_MODE}"
    echo "LTE mode   : ${LTE_MODE} (APN: '${MODEM_APN:-auto}')"
    echo "--- Interfaces ---"
    # One missing interface (uap0 in plain AP mode, usb0 without a host) makes
    # `ip addr show a b c` fail as a whole, so query them one by one.
    for i in br0 usb0 wlan0 uap0 wwan0; do
        [ -d "/sys/class/net/$i" ] || continue
        ip -br addr show dev "$i" 2>/dev/null || true
    done
    DEV=$(qmi_dev)
    echo "--- Modem (${DEV}) ---"
    qmicli -d "$DEV" --dms-get-operating-mode 2>/dev/null \
        | sed -n "s/.*Mode: '\(.*\)'/  mode       : \1/p" || true
    qmicli -d "$DEV" --dms-get-ids 2>/dev/null \
        | sed -n "s/.*IMEI: '\(.*\)'/  imei       : \1/p" || true
    qmicli -d "$DEV" --uim-get-card-status 2>/dev/null \
        | sed -n "s/.*Card state: '\(.*\)'/  sim        : \1/p" || true
    echo "--- QMI Packet Status ---"
    qmicli -d "$DEV" --wds-get-packet-service-status 2>/dev/null || echo "Modem QMI unavailable"
}

# Boot-time helper: one failing subsystem must not abort the whole network setup
run_step() {
    STEP="$1"; shift
    "$@" || echo "net-ctl: '${STEP}' step failed, continuing" >&2
}

case "$1" in
    --init-configs)
        write_wifi_configs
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
        [ "$WIFI_MODE" != "off" ] && apply_wifi "$WIFI_MODE" || write_wifi_configs
        ;;
    set-sta)
        [ -n "$2" ] && [ -n "$3" ] || { print_help >&2; exit 1; }
        STA_SSID="$2"
        STA_PASS="$3"
        save_config
        if [ "$WIFI_MODE" = "sta" ] || [ "$WIFI_MODE" = "ap+sta" ]; then
            apply_wifi "$WIFI_MODE"
        else
            write_wifi_configs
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

# Generate initial hostapd and wpa_supplicant configs during build without touching interfaces
/usr/local/bin/net-ctl.sh --init-configs

cat << 'EOF' > /etc/systemd/system/net-ctl.service
[Unit]
Description=Unified Wi-Fi, USB and LTE Network Controller
After=systemd-networkd.service msm-firmware-loader.service rmtfs.service qrtr-ns.service network.target
Wants=systemd-networkd.service rmtfs.service qrtr-ns.service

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
