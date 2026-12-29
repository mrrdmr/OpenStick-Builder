#!/bin/sh -e

export DEBIAN_FRONTEND=noninteractive
export DEBCONF_NONINTERACTIVE_SEEN=true

# ==============================================================================
# Default user settings (can be changed later via net-ctl.sh or /etc/net-ctl.conf)
# ==============================================================================
MODEM_APN="internet"          # Carrier APN ("" = let the network choose; many operators need internet)
DEFAULT_LTE_MODE="on"         # Default LTE state on first boot: on | off
DEFAULT_USB_MODE="lan"        # Default USB mode on first boot: lan | wan

WIFI_SSID="OpenStick"      # Stick Wi-Fi AP SSID
WIFI_PASS="12345678"          # Stick Wi-Fi AP password (min 8 chars)
WIFI_CHANNEL="6"              # Default Wi-Fi AP channel (1-11)

STA_SSID="Home-WiFi"          # Upstream router SSID (for sta / ap+sta modes)
STA_PASS="HomePassword"       # Upstream router password
STA_BSSID=""               # Optional: pin station to one AP BSSID (empty = NM picks)
DEFAULT_WIFI_MODE="ap"        # Default Wi-Fi mode on first boot: ap | sta | ap+sta | off

# ==============================================================================
# 1. Prevent doc/man bloat and configure locale/timezone (Debian stable)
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
    locales \
    modemmanager \
    network-manager \
    openssh-sftp-server \
    procps \
    qrtr-tools \
    rmtfs \
    sudo \
    systemd-sysv \
    systemd-timesyncd \
    tzdata \
    udev \
    wpasupplicant

# The image replaces the daemon of the distro modemmanager package with a
# patched build (scripts/build_modemmanager.sh): the stock binary asks the
# UFI001C firmware for the preferred networks and the modem stops answering
# QMI. dpkg does not know about that replacement, so a distro update of the
# package would silently put the stock daemon back and break LTE. Hold it and
# pin it out of candidate selection.
apt-mark hold modemmanager
mkdir -p /etc/apt/preferences.d
cat << 'EOF' > /etc/apt/preferences.d/modemmanager
# /usr/sbin/ModemManager is replaced by the patched build, see
# scripts/build_modemmanager.sh; keep the distro package out of upgrades.
Package: modemmanager
Pin: version *
Pin-Priority: -1
EOF

apt-get autoremove -qqy
apt-get clean
rm -rf /var/lib/apt/lists/* /var/cache/debconf/*-old /usr/share/doc/* /usr/share/man/* /usr/share/info/*

update-locale LC_TIME=C.UTF-8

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
# build, and again whenever a setting changes): lan-bridge = br0, shared
# 192.168.5.1/24, usb-port = usb0 as a port of that bridge, usb-wan = usb0 as an
# uplink, wifi-sta = uplink client, lte = gsm call through ModemManager.
# "shared" lets NM run its own DHCP server and NAT, so there is no dnsmasq unit
# and no hand-written networkd config.
#
# The LAN is one L2 network: usb0 and the access-point interface are ports of
# br0, so USB and Wi-Fi clients share one DHCP pool and one 192.168.5.1 gateway.
# The AP interface itself is hostapd's in both ap and ap+sta mode (NM cannot
# activate an AP profile on this driver - see the long note in net-ctl.sh), and
# hostapd is what attaches it to br0.

systemctl enable NetworkManager.service

# ==============================================================================

# ==============================================================================
# 6. Unified Network Control (Wi-Fi, USB LAN/WAN & LTE QMI)
# ==============================================================================
# NetworkManager runs its own wpa_supplicant for the station and picks the
# profiles up through `nmcli connection reload`, so the image ships no
# wpa_supplicant configuration of its own.  wpa_supplicant.service must stay
# enabled: NM activates it over D-Bus, and a masked unit leaves every wifi
# device "unavailable" (net-ctl.sh unmasks it defensively).
#
# The access point needs hostapd (installed above), because NM cannot activate
# an AP profile on this driver.  net-ctl.sh writes a throwaway hostapd.conf
# under /run/net-ctl with `bridge=br0`, so the AP interface becomes a port of the
# LAN bridge, and starts hostapd for both ap and ap+sta.  There is still no
# hostapd unit - the AP is part of net-ctl.sh's own mode handling and is stopped
# again by `wifi ap|sta|off`.
#
# The package ships hostapd.service enabled, and that unit is skipped only
# because /etc/hostapd/hostapd.conf does not exist (ConditionFileNotEmpty).  Left
# enabled it is a trap: the moment that file appears, the unit starts a second
# hostapd on wlan0 next to the one net-ctl.sh owns.  Turn it off explicitly
# instead of relying on a file being absent.
systemctl disable hostapd.service 2>/dev/null || true

# Persistent configuration file for net-ctl.sh
cat << EOF > /etc/net-ctl.conf
WIFI_MODE='${DEFAULT_WIFI_MODE}'
WIFI_SSID='${WIFI_SSID}'
WIFI_PASS='${WIFI_PASS}'
WIFI_CHANNEL='${WIFI_CHANNEL}'
STA_SSID='${STA_SSID}'
STA_PASS='${STA_PASS}'
STA_BSSID='${STA_BSSID}'
USB_MODE='${DEFAULT_USB_MODE}'
LTE_MODE='${DEFAULT_LTE_MODE}'
MODEM_APN='${MODEM_APN}'
EOF
chmod 0600 /etc/net-ctl.conf

# Translations: this is a single-user appliance that generates only the en_US
# locale, so the message catalogs of the other 100 locales are dead weight (39 MiB
# of /usr/share/locale on a 3.3 GiB rootfs).  Keep English, drop the rest; an
# explicit LC_ALL/LANG in another language still works, it just falls back to
# English messages.
if [ -d /usr/share/locale ]; then
    find /usr/share/locale -mindepth 1 -maxdepth 1 -type d \
        ! -name 'en' ! -name 'en_*' ! -name 'C' -exec rm -rf {} +
fi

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
#   - the exception is the access point: NetworkManager cannot own the AP
#     interface of this driver, so both ap and ap+sta run hostapd, and this
#     script owns the vif, its MAC and the hostapd process (see the long
#     comment above ap_run)
CONF_FILE="/etc/net-ctl.conf"
NM_DIR=/etc/NetworkManager/system-connections

# The LAN is one bridge, not two networks: USB and Wi-Fi clients share a single
# broadcast domain, a single DHCP server and a single 192.168.5.1 gateway.  The
# bridge belongs to NetworkManager ("shared" = built-in DHCP + NAT), so the USB
# side of the LAN comes up during boot even before this script runs.
BR=br0
LAN_ADDR=192.168.5.1
LAN_NET=192.168.5.0/24

# AP interface in ap+sta mode, and the station/uplink interface
VIF=uap0
UPLINK=wlan0

AP_NM_CONF=/etc/NetworkManager/conf.d/99-net-ctl-ap.conf
RUN_DIR=/run/net-ctl
HOSTAPD_CONF=$RUN_DIR/hostapd.conf
HOSTAPD_PID=$RUN_DIR/hostapd.pid
HOSTAPD_LOG=$RUN_DIR/hostapd.log

# Defaults if config is missing
WIFI_MODE="ap"
WIFI_SSID="OpenStick"
WIFI_PASS="12345678"
WIFI_CHANNEL="6"
STA_SSID="Home-WiFi"
STA_PASS="HomePassword"
# Optional: pin the station to one AP BSSID (empty = NetworkManager picks).
STA_BSSID=""
USB_MODE="lan"
LTE_MODE="on"
# Empty = let the network choose the APN. Some operators answer that request
# with a call that connects, gets an address and passes no traffic at all (see
# the LTE notes in the README); "set-apn <apn>" pins a specific one.
MODEM_APN=""

[ -f "$CONF_FILE" ] && . "$CONF_FILE"

print_help() {
    cat << 'HELP'
net-ctl.sh - Wi-Fi, USB & LTE control
  wifi <ap|sta|ap+sta|off>   (ap/ap+sta: access point via hostapd, bridged)
  set-ap <ssid> <pass> [ch]
  set-sta <ssid> <pass>
  set-sta-bssid <bssid|->    pin the station to one AP BSSID (- clears; default: any)
  usb <lan|wan>
  lte <on|off>
  set-apn [apn|auto]
  repair                     re-assert the saved setup after a NetworkManager restart
  watchdog                   (timer) restart Wi-Fi if the firmware stopped passing frames
  status | help

The LAN is the bridge br0 (192.168.5.1/24): usb0 and the AP are its ports, so
USB and Wi-Fi clients get addresses from the same DHCP server.

The station can be pinned to one access point (STA_BSSID=<bssid> in
/etc/net-ctl.conf, or set-sta-bssid <bssid>): useful when several APs share
the same SSID. Empty BSSID lets NetworkManager pick the strongest one.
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
        printf 'STA_BSSID=%s\n' "$(quote_sh "$STA_BSSID")"
        printf 'USB_MODE=%s\n' "$(quote_sh "$USB_MODE")"
        printf 'LTE_MODE=%s\n' "$(quote_sh "$LTE_MODE")"
        printf 'MODEM_APN=%s\n' "$(quote_sh "$MODEM_APN")"
    # Written to a temporary file and renamed: a power cut or a full disk in the
    # middle of an in-place rewrite would otherwise leave a truncated config, and
    # the next boot would silently fall back to the defaults.
    } > "$CONF_FILE.new"
    chmod 0600 "$CONF_FILE.new"
    mv -f "$CONF_FILE.new" "$CONF_FILE"
}

# Connection profiles (NetworkManager keyfile).
#   lan-bridge = br0, shared 192.168.5.1/24: NM runs the DHCP server and NAT for
#                everything in the LAN, USB and Wi-Fi clients alike
#   usb-port   = usb0 as a port of br0 (usb lan mode)
#   usb-wan    = usb0 alone as an uplink (usb wan mode); exactly one of the two
#                usb profiles is active at a time
#   wifi-sta   = wlan0 as a station (the uplink)
#   lte        = gsm call through ModemManager
# There is no hotspot profile: NetworkManager cannot activate an AP profile on
# this driver, so the access point is hostapd's in both ap and ap+sta.
write_profiles() {
    mkdir -p "$NM_DIR"
    chmod 0700 "$NM_DIR"

    # The mode is always on, so the call has to come up whenever the modem is
    # ready, not only at the boot step that starts it (at boot the modem is
    # usually still registering, or the SIM is inserted later).  "lte off"
    # flips this back to false, otherwise NM would re-activate the call right
    # after "nmcli connection down lte".
    if [ "${LTE_MODE:-on}" = "on" ]; then
        LTE_AUTOCONNECT=true
    else
        LTE_AUTOCONNECT=false
    fi

    # The same for the two usb0 profiles: exactly one of them is the mode, and
    # the one that is not must stay inactive.  With autoconnect fixed to true on
    # usb-port (as it was) a device saved in "usb wan" would come back from a
    # reboot as "usb lan" and nobody would notice.
    if [ "${USB_MODE:-lan}" = "wan" ]; then
        USB_PORT_AUTOCONNECT=false
        USB_WAN_AUTOCONNECT=true
    else
        USB_PORT_AUTOCONNECT=true
        USB_WAN_AUTOCONNECT=false
    fi

    cat << NMEOF > "$NM_DIR/lan-bridge.nmconnection"
[connection]
id=lan-bridge
type=bridge
interface-name=$BR
autoconnect=true

[bridge]
stp=false

[ipv4]
address1=$LAN_ADDR/24
method=shared

[ipv6]
addr-gen-mode=default
method=disabled

[proxy]
NMEOF

    cat << NMEOF > "$NM_DIR/usb-port.nmconnection"
[connection]
id=usb-port
type=ethernet
interface-name=usb0
master=$BR
slave-type=bridge
autoconnect=$USB_PORT_AUTOCONNECT

[ethernet]

[bridge-port]

[ipv4]
method=disabled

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
autoconnect=$USB_WAN_AUTOCONNECT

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
interface-name=$UPLINK
autoconnect=false

[wifi]
mode=infrastructure
ssid=${STA_SSID}
${STA_BSSID:+bssid=${STA_BSSID}}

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

    cat << NMEOF > "$NM_DIR/lte.nmconnection"
[connection]
id=lte
type=gsm
autoconnect=$LTE_AUTOCONNECT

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

    # Profiles of the previous layout must go: a standalone "shared" usb0
    # profile and an NM hotspot would both claim 192.168.5.1 and fight the
    # bridge (and NM cannot drive the AP of this driver at all).
    rm -f "$NM_DIR/usb.nmconnection" "$NM_DIR/hotspot.nmconnection"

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
# AP is started. It is also the only way to remove a vif: the driver implements
# no del_virtual_intf, so "ip link del uap0" says "Operation not supported" and
# the interface stays until the module is reloaded.
# Bounded with timeout: a wedged firmware must not hang net-ctl.
reload_wcn36xx() {
    [ -d /sys/module/wcn36xx ] || return 0
    stop_hostapd
    nmcli connection down wifi-sta 2>/dev/null || true
    # Never let NetworkManager bring wlan0 up while the module is being
    # removed: wcn36xx_start() then races wcn36xx_remove() and crashes in
    # wcn36xx_smd_load_nv (seen on this stick: "Unable to handle kernel paging
    # request" in NetworkManager, the modprobe stays in D state holding
    # rtnl_lock and the only way out is a reboot).  Take the device away from
    # NetworkManager and put the interfaces down first; put it back afterwards -
    # the modes that need it unmanaged (ap, ap+sta vif) say so themselves.
    nmcli device set "$UPLINK" managed no 2>/dev/null || true
    ip link set "$UPLINK" down 2>/dev/null || true
    [ -d "/sys/class/net/$VIF" ] && ip link set "$VIF" down 2>/dev/null || true
    sleep 1
    timeout 20 modprobe -r wcn36xx 2>/dev/null || true
    sleep 2
    modprobe wcn36xx 2>/dev/null || true
    sleep 4
    nmcli device set "$UPLINK" managed yes 2>/dev/null || true
}

# Both AP and station modes need wpa_supplicant: NetworkManager starts it over
# D-Bus.  A masked unit makes every wifi device "unavailable", and activation
# then fails with "No suitable device found for this connection (device usb0 not
# available because profile is not compatible with device (mismatching
# interface name))" - a message about the *other* devices that says nothing
# about the real cause.  One cheap check saves an hour of that.
ensure_supplicant() {
    ST=$(systemctl is-enabled wpa_supplicant.service 2>/dev/null || true)
    if [ "$ST" = "masked" ]; then
        echo "Wi-Fi: wpa_supplicant.service was masked, unmasking it" >&2
        systemctl unmask wpa_supplicant.service >/dev/null 2>&1 || true
        systemctl start wpa_supplicant.service >/dev/null 2>&1 || true
    fi
}

# The NetworkManager dispatcher, the watchdog timer and a manual command can
# overlap; whoever is about to restart hostapd or reload the driver takes this
# lock first and skips its turn when another one is already working.  Every
# hostapd start closes fd 9 ("9>&-"): hostapd daemonizes and would otherwise
# inherit the lock and hold it for as long as the AP runs, and the dispatcher
# would never get the lock again.
NET_LOCKED=""
lock_net() {
    # Already holding it (watchdog/dispatcher -> apply_wifi -> ensure_ap_channel):
    # opening the file again on fd 9 would release the lock we hold.
    [ -n "$NET_LOCKED" ] && return 0
    command -v flock >/dev/null 2>&1 || return 0
    mkdir -p "$RUN_DIR"
    exec 9>"$RUN_DIR/net-ctl.lock"
    flock -n 9 || return 1
    NET_LOCKED=1
    return 0
}

# hostapd puts its interface into br0 when the AP comes up, but that membership
# belongs to the kernel bridge, and NetworkManager re-creates the bridge when it
# re-activates lan-bridge (after "systemctl restart NetworkManager" while the AP
# runs, for example). The AP keeps beaconing and simply stops being part of the
# LAN, which is invisible from the Wi-Fi side. Re-attach it instead of restarting
# the AP: one rtnetlink call, no driver reload.
ensure_ap_bridged() {
    for apif in "$VIF" "$UPLINK"; do
        [ -d "/sys/class/net/$apif" ] || continue
        # Only an interface in AP mode may be added: a station in br0 would have
        # its frames forwarded into the LAN instead of being an uplink.
        iw dev "$apif" info 2>/dev/null | grep -q 'type AP' || continue
        if [ ! -e "/sys/class/net/$BR/brif/$apif" ]; then
            if ip link set "$apif" master "$BR" 2>/dev/null; then
                echo "net: re-attached the access point $apif to $BR" >&2
            fi
        fi
    done
}

# The LAN bridge is NetworkManager's: bring it up if it is not, without touching
# the ports that are already attached.
#
# "connected (externally)" must not count as up: it means the bridge exists in
# the kernel but NetworkManager does not own it, so it has no address, no DHCP
# server and no NAT - exactly the state after a NetworkManager restart in AP
# mode. The boot step used to accept it (the prefix matched) and left the LAN
# dead, so require the exact state and then the address itself.
ensure_bridge() {
    if ! nmcli -t -f NAME connection show 2>/dev/null | grep -qx 'lan-bridge'; then
        write_profiles
    fi
    if ! nmcli -t -f DEVICE,STATE device 2>/dev/null | grep -qx "${BR}:connected"; then
        nmcli connection up lan-bridge ||
            { echo "net: could not bring up the LAN bridge $BR" >&2; return 1; }
    fi
    if ! ip -4 addr show "$BR" 2>/dev/null | grep -q "inet ${LAN_ADDR}/"; then
        nmcli connection up lan-bridge 2>/dev/null || true
        if ! ip -4 addr show "$BR" 2>/dev/null | grep -q "inet ${LAN_ADDR}/"; then
            echo "net: $BR has no ${LAN_ADDR}/24 address" >&2
            return 1
        fi
    fi
    ensure_ap_bridged
}

pid_alive() {
    [ -f "$1" ] && kill -0 "$(cat "$1" 2>/dev/null)" 2>/dev/null
}

# hostapd must go first and only ever with SIGTERM: killing it while a client is
# associated wedges the firmware (hal_delete_bss err=16, after which no new vif
# can be created: EMFILE).
stop_hostapd() {
    # Collect the daemon from the pid file and from the process table: if the
    # pid file is missing or stale (another net-ctl action removed it while this
    # hostapd was still alive) the daemon would survive, keep the interface in
    # AP mode and the next hostapd could never start ("Match already configured").
    PIDS=""
    if pid_alive "$HOSTAPD_PID"; then
        PIDS=$(cat "$HOSTAPD_PID" 2>/dev/null || true)
    fi
    for P in $(pgrep -f "^hostapd .* ${HOSTAPD_CONF}\$" 2>/dev/null || true); do
        case " $PIDS " in *" $P "*) ;; *) PIDS="$PIDS $P" ;; esac
    done
    for P in $PIDS; do
        # A reused pid of an unrelated process must not be touched.
        tr "\000" " " < "/proc/$P/cmdline" 2>/dev/null | grep -q "^hostapd " || continue
        kill -TERM "$P" 2>/dev/null || true
    done
    i=0
    while [ "$i" -lt 20 ]; do
        ALIVE=""
        for P in $PIDS; do
            kill -0 "$P" 2>/dev/null && ALIVE=1
        done
        [ -z "$ALIVE" ] && break
        sleep 0.5
        i=$((i + 1))
    done
    for P in $PIDS; do
        kill -0 "$P" 2>/dev/null && echo "Wi-Fi: hostapd (pid $P) did not exit" >&2
    done
    rm -f "$HOSTAPD_PID"
}

# --- the access point is hostapd's, in both ap and ap+sta -------------------
# The driver advertises "AP<=1 + managed<=1, total<=2, #channels<=1" and
# mac80211 enforces a combination over the interfaces that are *open*:
#
#   - with the station already up, a second interface opened as a station is
#     refused with EBUSY ("ip link set uap0 up" -> Device or resource busy).
#   - "iw ... interface add uap0 type __ap" does not create an AP interface
#     either: iw 6.9 rejects "type ap" and creates __ap as *managed*, so the
#     interface is a second station and dies on the rule above.
#   - wpa_supplicant, the supplicant NetworkManager uses, brings an interface
#     up as a station first and switches to AP mode afterwards, so an NM AP
#     profile can never be activated on that second interface (the log shows
#     "Could not set interface uap0 flags (UP): Device or resource busy" and
#     then "Failed to initialize driver interface").
#
# hostapd does the opposite order: it sets the interface type to AP while the
# interface is still down and only then brings it up, which fits the
# combination.  Verified on the stick: hostapd reached AP-ENABLED on the
# station's channel while wlan0 stayed associated to its AP.
#
# hostapd is also what puts the AP interface into the LAN bridge, so a Wi-Fi
# client ends up in the same broadcast domain (and the same DHCP pool) as the
# USB host.
hw_mode_for_channel() {
    CH="$1"
    case "$CH" in
        ''|*[!0-9]*) echo "g" ; return 0 ;;
    esac
    if [ "$CH" -le 13 ]; then
        echo "g"
    else
        echo "a"
    fi
}

# Wait until hostapd has switched the interface to AP mode (it does that while
# the interface is still down, which is the only order the driver accepts).
wait_ap_mode() {
    i=0
    while [ "$i" -lt 30 ]; do
        iw dev "$1" info 2>/dev/null | grep -q 'type AP' && return 0
        sleep 0.5
        i=$((i + 1))
    done
    return 1
}

ap_run() {
    AP_IFACE="$1"
    AP_HW="$2"
    AP_CH="$3"

    ensure_bridge || return 1

    mkdir -p "$RUN_DIR"
    cat > "$HOSTAPD_CONF" << HAPEOF
interface=$AP_IFACE
bridge=$BR
driver=nl80211
ssid=$WIFI_SSID
hw_mode=$AP_HW
channel=$AP_CH
ieee80211n=1
wpa=2
wpa_passphrase=$WIFI_PASS
wpa_key_mgmt=WPA-PSK
rsn_pairwise=CCMP
HAPEOF
    chmod 0600 "$HOSTAPD_CONF"
    rm -f "$HOSTAPD_PID"
    if ! hostapd -B -P "$HOSTAPD_PID" -f "$HOSTAPD_LOG" "$HOSTAPD_CONF" 9>&-; then
        echo "Wi-Fi: hostapd failed to start (see $HOSTAPD_LOG)" >&2
        return 1
    fi

    if ! wait_ap_mode "$AP_IFACE"; then
        echo "Wi-Fi: $AP_IFACE did not reach AP mode (see $HOSTAPD_LOG)" >&2
        return 1
    fi
    return 0
}

# uap0 created by hand is unknown to NM, which would try to manage it, fail on
# the supplicant and leave the device unavailable next to hostapd's vif.
ensure_ap_unmanaged() {
    mkdir -p "$(dirname "$AP_NM_CONF")"
    if ! grep -q "interface-name:${VIF}" "$AP_NM_CONF" 2>/dev/null; then
        cat > "$AP_NM_CONF" << NMCMEOF
# Written by net-ctl.sh: the ap+sta vif belongs to hostapd.
[keyfile]
unmanaged-devices=interface-name:${VIF}
NMCMEOF
        chmod 0644 "$AP_NM_CONF"
        nmcli general reload conf >/dev/null 2>&1 || systemctl reload NetworkManager >/dev/null 2>&1 || true
        sleep 1
    fi
}

# "hw_mode channel" of the current station link, or failure.  The single radio
# allows AP and STA on one channel only, so the AP has to follow the station.
sta_channel() {
    FREQ=$(iw dev "$UPLINK" link 2>/dev/null | sed -n 's/.*freq: *\([0-9]*\).*/\1/p')
    [ -n "$FREQ" ] || return 1
    if [ "$FREQ" -ge 2400 ] && [ "$FREQ" -le 2500 ]; then
        echo "g $(( (FREQ - 2407) / 5 ))"
    elif [ "$FREQ" -ge 4900 ] && [ "$FREQ" -le 5900 ]; then
        echo "a $(( (FREQ - 5000) / 5 ))"
    else
        return 1
    fi
}

# In ap+sta the AP has to stay on the station's channel: one radio, one channel.
# ap_run derives the channel when it creates the AP, but the station can come
# back on another channel afterwards (the home AP picked a new one, the station
# was reconnected by hand).  hostapd cannot use the channel-switch command on
# this driver (wcn36xx does not set WIPHY_FLAG_HAS_CHANNEL_SWITCH, so hostapd_cli
# chan_switch is refused), but rewriting "channel=" in the config and restarting
# hostapd on the existing vif works: verified on the stick, the AP moved 6 -> 1
# -> 6 without a driver reload and stayed in the bridge.  If the AP does not
# come back after the restart, fall back to the full mode re-apply, which is the
# path the watchdog already uses.
ensure_ap_channel() {
    [ "$WIFI_MODE" = "ap+sta" ] || return 0
    [ -d "/sys/class/net/$VIF" ] || return 0
    pid_alive "$HOSTAPD_PID" || return 0
    iw dev "$VIF" info 2>/dev/null | grep -q 'type AP' || return 0
    STA_CH_INFO=$(sta_channel) || return 0
    set -- $STA_CH_INFO
    NEW_HW="$1"
    NEW_CH="$2"
    NOW_CH=$(iw dev "$VIF" info 2>/dev/null | awk '/channel/ {print $2; exit}')
    [ -n "$NOW_CH" ] || NOW_CH=$(sed -n 's/^channel=//p' "$HOSTAPD_CONF" 2>/dev/null | head -n 1)
    [ "$NEW_CH" = "$NOW_CH" ] && return 0
    echo "net: the station is on channel $NEW_CH, the AP on $NOW_CH: moving the AP to channel $NEW_CH" >&2
    if [ -f "$HOSTAPD_CONF" ]; then
        sed -e "s/^channel=.*/channel=$NEW_CH/" -e "s/^hw_mode=.*/hw_mode=$NEW_HW/" \
            "$HOSTAPD_CONF" > "$HOSTAPD_CONF.new"
        chmod 0600 "$HOSTAPD_CONF.new" 2>/dev/null || true
        mv -f "$HOSTAPD_CONF.new" "$HOSTAPD_CONF"
    fi
    stop_hostapd
    if hostapd -B -P "$HOSTAPD_PID" -f "$HOSTAPD_LOG" "$HOSTAPD_CONF" 9>&- &&
       wait_ap_mode "$VIF"; then
        ensure_ap_bridged
        return 0
    fi
    echo "net: the AP did not come back on channel $NEW_CH, re-applying $WIFI_MODE" >&2
    apply_wifi "$WIFI_MODE"
}

# Called from the NetworkManager dispatcher script (90-net-ctl-ap) on "up"
# events, or by hand: net-ctl.sh dispatch br0 up
dispatch_event() {
    EVENT_IFACE="$1"
    EVENT_ACTION="$2"
    [ "$EVENT_ACTION" = "up" ] || return 0
    case "$EVENT_IFACE" in
        "$BR")
            # NetworkManager re-creates br0 when lan-bridge is activated; the AP
            # port does not survive that, so the SSID stays up while Wi-Fi
            # clients silently have no LAN.  One rtnetlink call, no driver
            # reload - the dispatcher runs right when it happens instead of
            # waiting up to a minute for the watchdog.
            if [ "$WIFI_MODE" != "sta" ]; then
                ensure_ap_bridged
            fi
            ;;
        "$UPLINK")
            # The station (re)connected; in ap+sta it may now be on another
            # channel than the AP.
            lock_net || return 0
            ensure_ap_channel
            ;;
    esac
    return 0
}

# Bringing the station up right after a driver reload or after the radio was
# soft-blocked by "wifi off" is racy: wpa_supplicant still gets
# CTRL-EVENT-SCAN-FAILED ret=-16 while the phy is being re-registered, the first
# activation then runs into its own timeout and NM gives up.  One retry is
# enough in practice, three cost nothing and cover a slow firmware start.
connect_sta() {
    i=1
    while :; do
        if nmcli connection up wifi-sta; then
            return 0
        fi
        [ "$i" -ge 3 ] && return 1
        echo "Wi-Fi: station activation failed, retrying ($i/3)" >&2
        sleep 3
        i=$((i + 1))
    done
}

wait_sta_link() {
    i=0
    while [ "$i" -lt 40 ]; do
        sta_channel >/dev/null 2>&1 && return 0
        sleep 1
        i=$((i + 1))
    done
    return 1
}

# Leftovers from the layout before the LAN bridge: a dnsmasq of this script on
# its own hotspot subnet and the NAT/forward rules that went with it.  Leaving
# them behind keeps a second DHCP server and a stale masquerade rule around, so
# clean them up whenever a mode is applied.
legacy_cleanup() {
    LEGACY_PID=$RUN_DIR/dnsmasq.pid
    if [ -f "$LEGACY_PID" ] && kill -0 "$(cat "$LEGACY_PID" 2>/dev/null)" 2>/dev/null; then
        kill -TERM "$(cat "$LEGACY_PID")" 2>/dev/null || true
        sleep 1
    fi
    rm -f "$LEGACY_PID" "$RUN_DIR/dnsmasq.conf" "$RUN_DIR/dnsmasq.log" "$RUN_DIR/dnsmasq.leases"
    for net in 10.42.0.0/24 192.168.4.0/24; do
        while iptables -t nat -C POSTROUTING -s "$net" -o "$UPLINK" -j MASQUERADE 2>/dev/null; do
            iptables -t nat -D POSTROUTING -s "$net" -o "$UPLINK" -j MASQUERADE 2>/dev/null || break
        done
    done
    while iptables -C FORWARD -i "$VIF" -o "$UPLINK" -j ACCEPT 2>/dev/null; do
        iptables -D FORWARD -i "$VIF" -o "$UPLINK" -j ACCEPT 2>/dev/null || break
    done
    while iptables -C FORWARD -i "$UPLINK" -o "$VIF" -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null; do
        iptables -D FORWARD -i "$UPLINK" -o "$VIF" -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || break
    done
}

apply_wifi() {
    MODE="$1"

    # A manual command must not overlap the watchdog or the dispatcher: both
    # stop and start hostapd and reload the driver.
    if ! lock_net; then
        echo "Wi-Fi: another net-ctl action is running, try again" >&2
        return 1
    fi

    # Any running AP belongs to hostapd: stop it before the mode changes.
    stop_hostapd
    ensure_supplicant
    legacy_cleanup

    case "$MODE" in
        off)
            reload_wcn36xx
            nmcli device set "$UPLINK" managed yes 2>/dev/null || true
            write_profiles
            set_rfkill_wifi 1
            WIFI_MODE="off"
            save_config
            echo "Wi-Fi: OFF"
            ;;
        ap)
            reload_wcn36xx
            wait_for_ifaces || { echo "Wi-Fi: AP mode not applied, wlan0 is unavailable" >&2; return 1; }
            # The station profile must not fight hostapd for wlan0: nothing else
            # in this image uses wlan0 as an AP-clients interface.
            nmcli device set "$UPLINK" managed no 2>/dev/null || true
            CH="$WIFI_CHANNEL"
            if ! ap_run "$UPLINK" "$(hw_mode_for_channel "$CH")" "$CH"; then
                nmcli device set "$UPLINK" managed yes 2>/dev/null || true
                echo "Wi-Fi: AP mode not applied" >&2
                return 1
            fi
            WIFI_MODE="ap"
            save_config
            echo "Wi-Fi: AP mode (SSID: ${WIFI_SSID}, ch: ${CH}, ${LAN_ADDR}/24 on ${BR} together with usb0)"
            ;;
        sta)
            # The station needs wlan0 back from hostapd, and a leftover uap0 can
            # only be removed by a driver reload (no del_virtual_intf).
            nmcli device set "$UPLINK" managed yes 2>/dev/null || true
            if [ -d "/sys/class/net/$VIF" ]; then
                reload_wcn36xx
            fi
            wait_for_ifaces || { echo "Wi-Fi: STA mode not applied, wlan0 is unavailable" >&2; return 1; }
            write_profiles
            connect_sta || { echo "Wi-Fi: station did not connect (wrong credentials or no network?)" >&2; return 1; }
            WIFI_MODE="sta"
            save_config
            echo "Wi-Fi: STA mode (connected to ${STA_SSID})"
            ;;
        ap+sta)
            reload_wcn36xx
            wait_for_ifaces || { echo "Wi-Fi: AP+STA mode not applied, wlan0 is unavailable" >&2; return 1; }
            ensure_ap_unmanaged
            nmcli device set "$UPLINK" managed yes 2>/dev/null || true
            write_profiles
            connect_sta || { echo "Wi-Fi: station did not connect (wrong credentials or no network?)" >&2; return 1; }

            if ! wait_sta_link; then
                echo "Wi-Fi: station has no link, the AP channel cannot be derived" >&2
                return 1
            fi
            set -- $(sta_channel)
            AP_HW=$1
            AP_CH=$2

            if ! iw dev "$UPLINK" interface add "$VIF" type __ap; then
                echo "Wi-Fi: could not create $VIF (firmware wedged? see the recover notes)" >&2
                return 1
            fi

            # wlan0 already carries a locally administered 02: address, so
            # rewriting the first octet kept it identical and the AP failed with
            # "Name not unique on network" (the driver hands the phy address to
            # the new interface).  Keep the vendor bytes, force the local bit and
            # give uap0 a distinct tail.
            ORIG_MAC=$(cat "/sys/class/net/$UPLINK/address" 2>/dev/null || true)
            if [ -z "$ORIG_MAC" ] || [ "$ORIG_MAC" = "00:00:00:00:00:00" ]; then
                AP_MAC="02:89:16:00:00:02"
            else
                AP_MAC="02:$(echo "$ORIG_MAC" | cut -d: -f2-4):00:02"
            fi
            case "$AP_MAC" in
                ??:??:??:??:??:??) ;;
                *) AP_MAC="02:89:16:00:00:02" ;;
            esac
            ip link set dev "$VIF" down 2>/dev/null || true
            if ! ip link set dev "$VIF" address "$AP_MAC"; then
                echo "Wi-Fi: could not give $VIF its own MAC ($AP_MAC)" >&2
                return 1
            fi
            # Deliberately no "ip link set uap0 up" here: as a station-type
            # interface it would be refused with EBUSY while wlan0 is open.
            # hostapd switches the type to AP first and brings it up itself.

            if ! ap_run "$VIF" "$AP_HW" "$AP_CH"; then
                echo "Wi-Fi: AP+STA not applied, the access point did not come up" >&2
                return 1
            fi
            WIFI_MODE="ap+sta"
            save_config
            echo "Wi-Fi: AP+STA mode (STA: ${STA_SSID} on ch ${AP_CH}, AP: ${WIFI_SSID} [${AP_MAC}] on ${VIF}, ${LAN_ADDR}/24 on ${BR})"
            ;;
        *)
            echo "Invalid Wi-Fi mode: $MODE (expected: ap | sta | ap+sta | off)" >&2
            exit 1
            ;;
    esac
}

# Cheap re-assertion of the saved configuration without touching the driver,
# for the states that a NetworkManager restart leaves behind: the bridge keeps
# its kernel device but loses its ports (and, when NetworkManager re-creates the
# bridge, its address), the station does not come back because wifi-sta is not
# on autoconnect, and an AP that NetworkManager took over is gone for good.
repair_network() {
    ensure_bridge || true

    case "${WIFI_MODE}" in
        sta|ap+sta)
            if ! nmcli -t -f DEVICE,STATE device 2>/dev/null | grep -qx "${UPLINK}:connected"; then
                echo "net: the station $UPLINK is down, reconnecting" >&2
                ensure_supplicant
                connect_sta || echo "net: the station did not reconnect (wrong credentials or no network?)" >&2
            fi
            ensure_ap_bridged
            ;;
        ap)
            # In plain ap mode the AP lives on the station interface itself, so an
            # AP that NetworkManager took back can only be restored by re-applying
            # the mode (that is where the driver reload happens).
            if ! pid_alive "$HOSTAPD_PID" || ! iw dev "$UPLINK" info 2>/dev/null | grep -q 'type AP'; then
                echo "net: the access point on $UPLINK is gone, re-applying ap mode" >&2
                apply_wifi ap
            fi
            ;;
    esac

    if [ "${LTE_MODE}" = "on" ] && ! ip -4 addr show wwan0 2>/dev/null | grep -q 'inet '; then
        echo "net: the LTE call is down, reconnecting" >&2
        systemctl start ModemManager.service 2>/dev/null || true
        nmcli connection up lte 2>/dev/null || true
    fi
}

# The wcn36xx firmware can stop passing frames while hostapd still reports
# AP-ENABLED: the SSID stops being usable, and the kernel log shows failures.
# Only those failures are a signal, and some look like failures but are not:
#   - "BSS or STA with addr ... not found" appears in a perfectly healthy state
#     too (it spammed every 20 s for a client that was associated and passing
#     traffic);
#   - "hal_remove_stakey response failed err=5" is answered by the firmware on
#     EVERY normal AP client disconnect (pairwise key removal, traced on the
#     stick 2026-12-21); the following DELETE_STA succeeds and the same client
#     re-associates and passes traffic, so the firmware is not wedged;
#   - "hal_delete_bss ... failed err=16" appears whenever hostapd stops.
# The last two made the watchdog reload the driver (and kick every client) each
# time a phone with a rotating MAC left the AP.
FW_WEDGED_RE='Failed to flush hardware tx queues|Too many open files in system'

firmware_wedged() {
    # The window starts after the last recovery, not five minutes back: reloading
    # the driver logs key errors of its own, and they must not count as a new
    # failure (that made the watchdog recover in a loop, and it gave up with
    # "reboot recommended" while the AP was fine).
    SINCE="${WATCHDOG_SINCE:-}"
    if [ -z "$SINCE" ] && [ -f "$RUN_DIR/last-recovery" ]; then
        SINCE="@$(cat "$RUN_DIR/last-recovery" 2>/dev/null || echo 0)"
    fi
    journalctl -k -b --since "${SINCE:--5 min}" --no-pager 2>/dev/null | grep -qE "$FW_WEDGED_RE"
}

# Run from a timer: bring the Wi-Fi back when the AP is gone or the firmware has
# wedged, at most once per WATCHDOG_COOLDOWN seconds and at most three times in a
# row - a firmware that keeps dying needs a reboot, not another reload.
watchdog() {
    case "${WIFI_MODE}" in
        ap|sta|ap+sta) ;;
        *) return 0 ;;
    esac
    [ -d "/sys/class/net/$UPLINK" ] || return 0
    # The dispatcher may be moving the AP or re-applying the mode right now;
    # skip this tick instead of fighting over hostapd and the driver.
    lock_net || return 0

    AP_IFACE=$UPLINK
    [ "$WIFI_MODE" = "ap+sta" ] && AP_IFACE=$VIF

    REASON=""
    if [ "$WIFI_MODE" != "sta" ]; then
        if ! pid_alive "$HOSTAPD_PID"; then
            REASON="hostapd is not running"
        elif ! iw dev "$AP_IFACE" info 2>/dev/null | grep -q 'type AP'; then
            REASON="$AP_IFACE is not in AP mode"
        fi
    fi
    [ -n "$REASON" ] || { firmware_wedged && REASON="the firmware stopped passing frames"; }

    if [ -z "$REASON" ]; then
        # NetworkManager re-takes br0 whenever its lan-bridge activation completes,
        # which happens asynchronously: during boot it lands after the boot step
        # has started the AP, and the AP interface silently drops out of the
        # bridge - the SSID stays visible, but Wi-Fi clients are no longer in the
        # LAN and get no DHCP lease. The NM drop-in cannot catch this at boot (it
        # checks boot-ok only 5 s after NM started, long before the boot step
        # touches that marker), so re-attach the port here: one rtnetlink call,
        # no driver reload, and it does not count as a recovery - the AP is back
        # in the LAN at most one minute after the cause.
        if [ "$WIFI_MODE" != "sta" ]; then
            ensure_ap_bridged
        fi
        # Catch a station channel change that the dispatcher event missed, and
        # correct a mismatch after a failed manual attempt.
        ensure_ap_channel
        # Forget the failure history only after an hour of stable work: wiping it
        # on every healthy run (the AP looks fine between wedges - only the log
        # shows the failure) let a firmware that dies every minute be reloaded
        # forever instead of reaching the give-up limit.
        if [ -f "$RUN_DIR/last-recovery" ]; then
            NOW=$(date +%s)
            LAST=$(cat "$RUN_DIR/last-recovery" 2>/dev/null || echo 0)
            if [ $((NOW - LAST)) -gt 3600 ]; then
                rm -f "$RUN_DIR/recovery-count" "$RUN_DIR/last-recovery"
            fi
        fi
        return 0
    fi

    mkdir -p "$RUN_DIR"
    NOW=$(date +%s)
    if [ -f "$RUN_DIR/last-recovery" ]; then
        LAST=$(cat "$RUN_DIR/last-recovery" 2>/dev/null || echo 0)
        if [ $((NOW - LAST)) -lt "${WATCHDOG_COOLDOWN:-300}" ]; then
            return 0
        fi
    fi
    COUNT=$(cat "$RUN_DIR/recovery-count" 2>/dev/null || echo 0)
    if [ "$COUNT" -ge 3 ]; then
        echo "net-ctl: Wi-Fi failed again ($REASON); $COUNT recoveries in a row, reboot recommended" >&2
        return 0
    fi

    echo "net-ctl: recovering Wi-Fi ($REASON)" >&2
    echo $((COUNT + 1)) > "$RUN_DIR/recovery-count"
    apply_wifi "$WIFI_MODE"
    # Stamped after the recovery, so everything it logged is behind the window of
    # the next check.
    date +%s > "$RUN_DIR/last-recovery"
}

apply_usb() {
    STATE="$1"
    legacy_cleanup
    case "$STATE" in
        lan|wan)
            # Both branches are the same three steps: store the mode, write the
            # profiles (which sets autoconnect on exactly one of usb-port and
            # usb-wan), then let NM switch to it.
            USB_MODE="$STATE"
            write_profiles
            save_config
            if [ "$STATE" = "lan" ]; then
                nmcli connection down usb-wan 2>/dev/null || true
                ensure_bridge || return 1
                nmcli connection up usb-port 2>/dev/null || true
                echo "USB: LAN mode (usb0 is a port of ${BR}, ${LAN_ADDR}/24, the host gets an address)"
            else
                nmcli connection down usb-port 2>/dev/null || true
                nmcli connection up usb-wan 2>/dev/null || true
                ensure_bridge || true
                echo "USB: WAN mode (usb0 is an uplink; LAN clients are NATed to it)"
            fi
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
            write_profiles
            save_config
            # ModemManager is unloaded while LTE is off (see "off" below); the
            # gsm connection needs it, so start it before asking NM to connect.
            # A freshly started ModemManager takes a while to re-probe the
            # modem, so wait for it to appear - but only when we started it
            # ourselves: at boot (--boot) MM is already running and the modem
            # may have no SIM, and the boot must not stall behind that.
            WAIT=0
            if ! systemctl is-active --quiet ModemManager.service; then
                systemctl start ModemManager.service 2>/dev/null || true
                WAIT=45
                echo "LTE: starting ModemManager, waiting for the modem..." >&2
            fi
            MODEM=""
            STATE=""
            REASON=""
            i=0
            while :; do
                MODEM=$(find_modem)
                if [ -n "$MODEM" ]; then
                    STATE=$(mm_value modem.generic.state -m "$MODEM")
                    REASON=$(mm_value modem.generic.state-failed-reason -m "$MODEM")
                    break
                fi
                [ "$i" -ge "$WAIT" ] && break
                i=$((i + 1))
                sleep 1
            done
            if [ "$STATE" = "failed" ]; then
                # e.g. failed reason sim-missing: nothing to connect yet, the
                # profile is on autoconnect and the SIM is picked up when it
                # is inserted.
                echo "LTE: on, but the modem is not usable (state failed: ${REASON:-unknown}); autoconnect will start the call when it recovers" >&2
            elif nmcli connection up lte 2>/dev/null; then
                if [ -n "$MODEM_APN" ]; then
                    echo "LTE: ON (APN: ${MODEM_APN})"
                else
                    echo "LTE: ON (APN: auto; if the call connects but passes no traffic, pin one with 'set-apn <apn>')"
                fi
            else
                # Normal at boot or right after "lte on": the modem is still
                # registering and the SIM may not be seen yet.  The profile now
                # has autoconnect=true, so NM starts the call as soon as the
                # modem reports a network.
                echo "LTE: modem is not ready yet (state: ${STATE:-unknown}); autoconnect will start the call when it registers" >&2
            fi
            ;;
        off)
            LTE_MODE="off"
            write_profiles
            nmcli connection down lte 2>/dev/null || true
            save_config
            # With the call down ModemManager has nothing to do: it is the only
            # QMI client, NetworkManager drops wwan0qmi0 when it goes away, and
            # stopping it frees ~10 MiB (the modem itself stays powered; the
            # A2 pin is kept up by udev). Nothing restarts it on D-Bus access
            # (mmcli only reports "couldn't find the ModemManager process"),
            # and net-ctl.service runs apply_lte at boot, so the stopped state
            # survives a reboot as long as LTE_MODE is off in the config.
            # Never stop it while the call is up: NM would lose the modem.
            systemctl stop ModemManager.service 2>/dev/null || true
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
    # In ap+sta the AP has no channel of its own: the single radio follows the
    # station, so WIFI_CHANNEL (which only plain ap mode uses) would be a lie.
    AP_DESC="ch ${WIFI_CHANNEL}"
    if [ "$WIFI_MODE" = "ap+sta" ]; then
        AP_CH_NOW=$(iw dev "$VIF" info 2>/dev/null | awk '/channel/ {print $2}')
        AP_DESC="follows STA, ch ${AP_CH_NOW:-?}"
    fi
    echo "Wi-Fi mode : ${WIFI_MODE} (AP: '${WIFI_SSID}' ${AP_DESC}, STA: '${STA_SSID}')"
    echo "USB mode   : ${USB_MODE}"
    echo "LTE mode   : ${LTE_MODE} (APN: '${MODEM_APN:-auto}')"
    echo "--- Interfaces ---"
    for i in "$BR" usb0 wlan0 uap0 wwan0; do
        [ -d "/sys/class/net/$i" ] || continue
        ip -br addr show dev "$i" 2>/dev/null || true
    done
    if [ -d "/sys/class/net/$BR" ]; then
        echo "--- LAN bridge ($BR) ---"
        echo "  ports   : $(ls /sys/class/net/$BR/brif 2>/dev/null | tr '\n' ' ')"
        echo "  clients : $(ip neigh show dev "$BR" 2>/dev/null | grep -c 'REACHABLE\|STALE\|DELAY')"
    fi
    AP_IF_NOW="$VIF"
    nmcli -t -f DEVICE,STATE device 2>/dev/null | grep -q "^${UPLINK}:connected$" || AP_IF_NOW="$UPLINK"
    if [ -d "/sys/class/net/$VIF" ] || iw dev "$UPLINK" info 2>/dev/null | grep -q 'type AP'; then
        echo "--- Access point (hostapd) ---"
        echo "  iface   : $AP_IF_NOW"
        echo "  radio   : $(iw dev "$AP_IF_NOW" info 2>/dev/null | awk '/ssid/ {s=$2} /type/ {t=$2} /channel/ {c=$2} END {printf "type=%s ssid=%s ch=%s", t, (s ? s : "-"), (c ? c : "-")}')"
        echo "  hostapd : $(pid_alive "$HOSTAPD_PID" && echo "running (pid $(cat "$HOSTAPD_PID"))" || echo "not running")"
        echo "  clients : $(iw dev "$AP_IF_NOW" station dump 2>/dev/null | grep -c '^Station')"
    fi
    echo "--- NetworkManager connections ---"
    nmcli -t -f NAME,TYPE,DEVICE connection show --active 2>/dev/null | sed 's/^/  /'
    echo "--- Modem (ModemManager) ---"
    MODEM=$(find_modem)
    if [ -z "$MODEM" ]; then
        if [ "${LTE_MODE}" = "off" ] && ! systemctl is-active --quiet ModemManager.service; then
            echo "  ModemManager is stopped (LTE is off; 'net-ctl.sh lte on' starts it)"
        else
            echo "  no modem listed (ModemManager still starting, or modem not found)"
        fi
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
        mkdir -p "$RUN_DIR"
        run_step usb apply_usb "${USB_MODE}"
        run_step lte apply_lte "${LTE_MODE}"
        run_step wifi apply_wifi "${WIFI_MODE}"
        # Marks the boot step as done.  The NetworkManager drop-in uses it so that
        # "net-ctl.sh repair" does not run beside the boot step itself (that would
        # apply ap mode twice, with two driver reloads).
        touch "$RUN_DIR/boot-ok"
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
    set-sta-bssid)
        [ -n "$2" ] || { print_help >&2; exit 1; }
        if [ "$2" = "-" ] || [ "$2" = "any" ]; then
            STA_BSSID=""
        else
            case "$2" in
                [0-9A-Fa-f][0-9A-Fa-f]:[0-9A-Fa-f][0-9A-Fa-f]:[0-9A-Fa-f][0-9A-Fa-f]:[0-9A-Fa-f][0-9A-Fa-f]:[0-9A-Fa-f][0-9A-Fa-f]:[0-9A-Fa-f][0-9A-Fa-f]) ;;
                *) echo "net-ctl.sh: bad BSSID (want aa:bb:cc:dd:ee:ff or -): $2" >&2; exit 1 ;;
            esac
            STA_BSSID="$2"
        fi
        save_config
        if [ "$WIFI_MODE" = "sta" ] || [ "$WIFI_MODE" = "ap+sta" ]; then
            apply_wifi "$WIFI_MODE"
        else
            write_profiles
        fi
        echo "Wi-Fi: STA BSSID ${STA_BSSID:-any}"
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
        # "auto" (or no argument) hands the APN choice back to the network.
        case "${2:-}" in
            auto|"") MODEM_APN="" ;;
            *) MODEM_APN="$2" ;;
        esac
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
    repair)
        repair_network
        ;;
    watchdog)
        watchdog
        ;;
    dispatch)
        # NetworkManager dispatcher hook, see 90-net-ctl-ap (not shown in help:
        # it is an internal entry point, the same for ap/ap+sta and sta).
        dispatch_event "$2" "$3"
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
After=NetworkManager.service ModemManager.service msm-firmware-loader.service rmtfs.service qrtr-ns.service network.target
Wants=NetworkManager.service rmtfs.service qrtr-ns.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/bin/net-ctl.sh --boot

[Install]
WantedBy=multi-user.target
EOF

# A NetworkManager restart re-creates br0 (the AP interface then drops out of the
# bridge) and does not bring back the station, whose profile is not on
# autoconnect - the LAN ends up without DHCP and the AP without a LAN.  Re-assert
# the saved setup once NetworkManager is back; the guard keeps this out of the
# first boot, where net-ctl.service applies the same configuration itself.
mkdir -p /etc/systemd/system/NetworkManager.service.d
cat << 'EOF' > /etc/systemd/system/NetworkManager.service.d/net-ctl-repair.conf
[Service]
ExecStartPost=-/bin/sh -c 'sleep 5; [ -f /run/net-ctl/boot-ok ] && timeout 90 /usr/local/bin/net-ctl.sh repair || true'
EOF

# The same two events are handled instantly by the NetworkManager dispatcher:
# br0 "up" (lan-bridge was activated, which re-creates the bridge and drops the
# AP port out of it) re-attaches the AP right away, and wlan0 "up" (the station
# reconnected, perhaps on another channel) moves the AP to the station channel.
# The dispatcher unit is D-Bus activated by NetworkManager; the script only
# forwards the two events to net-ctl.sh, which keeps the logic in one place.
mkdir -p /etc/NetworkManager/dispatcher.d
cat << 'EOF' > /etc/NetworkManager/dispatcher.d/90-net-ctl-ap
#!/bin/sh
# Written by setup.sh: hand bridge and station "up" events to net-ctl.sh.
[ "$2" = "up" ] || exit 0
case "$1" in
    br0|wlan0) ;;
    *) exit 0 ;;
esac
exec /usr/local/bin/net-ctl.sh dispatch "$1" "$2"
EOF
chmod 0755 /etc/NetworkManager/dispatcher.d/90-net-ctl-ap
systemctl enable NetworkManager-dispatcher.service >/dev/null 2>&1 || true

# The wcn36xx firmware can stop passing frames while hostapd still reports
# AP-ENABLED: the SSID stays visible but nobody can join, and only the kernel log
# shows key/BSS failures.  Nothing in the AP path notices that, so a timer checks
# for it and restarts the Wi-Fi (net-ctl.sh watchdog handles the cooldown and
# gives up after three recoveries in a row).
cat << 'EOF' > /etc/systemd/system/net-wifi-watchdog.service
[Unit]
Description=Recover the Wi-Fi firmware if the AP stops passing frames
After=net-ctl.service NetworkManager.service

[Service]
Type=oneshot
# The recovery starts hostapd with "-B" from inside this unit.  With the default
# KillMode=control-group systemd terminates every process left in the unit cgroup
# as soon as the oneshot exits, so the freshly started hostapd got SIGTERM right
# away: after one recovery the AP stayed down until the next one (5 minutes
# later, cooldown), and after three the watchdog gave up with "reboot
# recommended" (observed on the stick 2026-12-21).  Kill only the main process.
KillMode=process
ExecStart=/usr/local/bin/net-ctl.sh watchdog
EOF

cat << 'EOF' > /etc/systemd/system/net-wifi-watchdog.timer
[Unit]
Description=Check the Wi-Fi firmware once a minute

[Timer]
OnBootSec=3min
OnUnitActiveSec=60s
AccuracySec=10s

[Install]
WantedBy=timers.target
EOF

systemctl enable net-ctl.service
systemctl enable net-wifi-watchdog.timer

# The stock modem firmware asks the APSS for a graceful modem restart through
# the SSREQ QMI service (0x35/0x10); without a server it does
# ERR_FATAL("THIS IS INTENTIONAL RESET") after a 5 s timeout and the modem only
# comes back via crash recovery.  ssreqd (built by scripts/build_ssreqd.sh)
# answers the request and restarts the modem itself.  It must be up before the
# mpss boots, hence DefaultDependencies=no + sysinit.target.
cat << 'EOF' > /etc/systemd/system/ssreqd.service
[Unit]
Description=QMI SSREQ (subsystem_request) server for the modem
Documentation=https://github.com/mrrdmr/OpenStick-Builder
DefaultDependencies=no
After=systemd-journald.socket
Before=sysinit.target

[Service]
Type=simple
ExecStart=/usr/sbin/ssreqd
Restart=always
RestartSec=1

[Install]
WantedBy=sysinit.target
EOF
systemctl enable ssreqd.service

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

# Resize the root filesystem to its partition once, on the first boot.
#
# The fastboot images leave the root filesystem at the size of rootfs.raw
# (1.5 GiB) inside a partition that lk2nd extends to the end of the eMMC, so
# the rest of the partition is unused until the filesystem is grown. The
# root partition is mounted at that point; resize2fs performs an online
# resize, which ext4 supports while mounted. On an image whose filesystem
# already fills the partition (the full eMMC image) resize2fs reports
# "Nothing to do". Run it once, gated by a marker file that ExecStartPost
# creates: ConditionFirstBoot cannot be used because the image already has
# /etc/machine-id (systemd-machine-id-setup runs while the package is
# installed in the chroot), so that condition is never met.
cat << 'EOF' > /etc/systemd/system/rootfs-resize.service
[Unit]
Description=Resize the root filesystem to its partition (first boot)
ConditionPathExists=!/var/lib/rootfs-resized
After=local-fs.target
Before=systemd-user-sessions.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/resize2fs /dev/disk/by-partlabel/rootfs
ExecStartPost=/usr/bin/touch /var/lib/rootfs-resized
StandardOutput=journal+console

[Install]
WantedBy=local-fs.target
EOF

systemctl enable rootfs-resize.service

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

# ==============================================================================
# 8. Enable TCP BBR congestion control
# ==============================================================================
mkdir -p /etc/modules-load.d
cat << 'EOF' > /etc/modules-load.d/bbr.conf
tcp_bbr
sch_fq
EOF

cat << 'EOF' > /etc/sysctl.d/99-bbr.conf
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
EOF
