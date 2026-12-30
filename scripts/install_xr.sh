#!/bin/sh
# ============================================================================
# Xray VLESS REALITY + nftables TPROXY gateway - full setup script
#
# Target : OpenStick ufi001c (msm8916, Debian 13 arm64) as LAN router
#          LAN bridge = br0 (usb0 + Wi-Fi AP uap0), WAN = wlan0
# Run    : sh install.sh              (asks for the vless:// URI interactively)
#          sh install.sh 'vless://...' (or VLESS_URI=... sh install.sh)
#          (as root on the stick)
#
# What it does:
#   1. installs the latest Xray-core release (or XRAY_VERSION=vX.Y.Z; sha256
#      verified against the release .dgst) to /usr/local/bin/xray
#      and geoip.dat/geosite.dat to /usr/local/share/xray
#   2. downloads zkeen lists: zkeen.dat, zkeenip.dat and plain 'ru' CIDR list
#      (https://github.com/jameszeroX/zkeen-domains, .../zkeen-ip)
#   3. asks for a VLESS URI (vless://UUID@host:port?...&security=reality...),
#      parses uuid/server/port/flow/sni/fp/pbk/sid/spx, resolves the server
#      address and writes /etc/xray/config.json:
#        - outbound "proxy": VLESS REALITY (the URI)
#        - zkeen domains (domains/other/politic/youtube) -> proxy
#        - zkeenip.dat:ru and geoip:private              -> direct
#        - everything else (tcp,udp)                     -> proxy
#        - client DNS -> built-in DNS -> DoH 1.1.1.1/8.8.8.8 via proxy
#   4. writes nftables rules (/etc/xray/xray.nft + /etc/xray/ru.nft):
#        - TPROXY only for traffic from br0 (LAN), bypass private/proxy IP/RU IPs
#        - QUIC (udp/443) rejected -> browsers fall back to TCP through proxy
#        - LAN DNS (:53) redirected to Xray :7874
#        - policy routing: fwmark 0x1 -> table 100 (local default dev lo)
#   5. systemd unit xray.service (enabled) + weekly cron update
#      (/etc/cron.d/xray-update-lists, Sundays 05:17 UTC)
#
# Supported URI format (what subscription links usually contain):
#   vless://UUID@HOST:PORT?encryption=none&flow=xtls-rprx-vision&fp=firefox
#         &pbk=<reality-public-key>&security=reality&sid=<short-id>
#         &sni=<server-name>&spx=%2F<path>&type=tcp#name
# Only security=reality + type=tcp is supported by this script.
#
# To change server/credentials later: edit /etc/xray/config.json
# (outbound "proxy" -> settings + streamSettings.realitySettings, dns.hosts)
# and update "set proxy_servers" in /etc/xray/xray.nft to the new server IP,
# then: systemctl restart xray
# ============================================================================
set -eu
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# Xray-core release: "latest" (resolved through the GitHub API) or a pinned
# tag, e.g. XRAY_VERSION=v26.12.22 sh install.sh
XRAY_VERSION="${XRAY_VERSION:-latest}"
XRAY_ASSET="Xray-linux-arm64-v8a.zip"
ZKEEN_DAT_URL="https://github.com/jameszeroX/zkeen-domains/releases/latest/download/zkeen.dat"
ZKEENIP_DAT_URL="https://github.com/jameszeroX/zkeen-ip/releases/latest/download/zkeenip.dat"
ZKEEN_RU_URL="https://github.com/jameszeroX/zkeen-ip/releases/latest/download/ru"

log() { echo "[install] $*"; }
die() { echo "[install] ERROR: $*" >&2; exit 1; }

[ "$(id -u)" = 0 ] || die "run as root"
[ "$(uname -m)" = aarch64 ] || die "this package is for arm64 (aarch64), got $(uname -m)"
for b in wget sha256sum nft awk install systemctl getent; do
	command -v "$b" >/dev/null 2>&1 || die "required tool not found: $b"
done

# --- 1. VLESS URI: argument, environment or interactive prompt -------------
VLESS_URI="${VLESS_URI:-}"
if [ $# -ge 1 ] && [ -n "${1:-}" ]; then
	VLESS_URI="$1"
fi
if [ -z "$VLESS_URI" ]; then
	if ( : </dev/tty ) 2>/dev/null; then
		TTY=/dev/tty
	else
		TTY=/dev/stdin
	fi
	i=0
	while [ "$i" -lt 3 ]; do
		i=$((i + 1))
		printf 'Paste VLESS URI (vless://...): ' >&2
		if ! IFS= read -r VLESS_URI <"$TTY"; then
			VLESS_URI=""
		fi
		case "$VLESS_URI" in
			vless://*) break ;;
			*) VLESS_URI=""; echo "Not a vless:// URI, try again" >&2 ;;
		esac
	done
fi
case "$VLESS_URI" in
	vless://*) ;;
	*) die "invalid VLESS URI: must start with vless://" ;;
esac

# --- 2. parse the URI -------------------------------------------------------
urldecode() {
	printf '%s' "$1" | awk '{
		s = $0; out = "";
		while ((i = index(s, "%")) > 0) {
			out = out substr(s, 1, i - 1);
			h = substr(s, i + 1, 2); s = substr(s, i + 3);
			n = index("0123456789abcdef", tolower(substr(h, 1, 1))) - 1;
			m = index("0123456789abcdef", tolower(substr(h, 2, 1))) - 1;
			if (n < 0 || m < 0) out = out "%" h; else out = out sprintf("%c", n * 16 + m);
		}
		printf "%s", out s;
	}'
}
json_escape() {
	printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

body="${VLESS_URI#vless://}"
body="${body%%#*}"
query=""
case "$body" in
	*\?*) query="${body#*\?}"; body="${body%%\?*}" ;;
esac
case "$body" in
	*@*) userinfo="${body%@*}"; hostport="${body##*@}" ;;
	*) die "bad VLESS URI: no @ (expected vless://UUID@host:port?...) " ;;
esac
UUID="${userinfo%%:*}"
case "$hostport" in
	\[*\]:*) HOST="${hostport#[}"; HOST="${HOST%%]*}"; PORT="${hostport##*]:}" ;;
	*:*) HOST="${hostport%:*}"; PORT="${hostport##*:}" ;;
	*) die "bad VLESS URI: no port in '$hostport'" ;;
esac
[ -n "$UUID" ] || die "bad VLESS URI: empty UUID"
[ -n "$HOST" ] || die "bad VLESS URI: empty host"
case "$PORT" in
	''|*[!0-9]*) die "bad VLESS URI: bad port '$PORT'" ;;
esac

ENCRYPTION="none"; FLOW=""; SECURITY=""; TYPE="tcp"; SNI=""; FP=""; PBK=""; SID=""; SPX=""
while IFS= read -r kv; do
	[ -n "$kv" ] || continue
	k="${kv%%=*}"; v="${kv#*=}"
	if [ "$kv" = "$k" ]; then v=""; fi
	case "$k" in
		encryption) ENCRYPTION="$v" ;;
		flow) FLOW="$v" ;;
		security) SECURITY="$v" ;;
		type) TYPE="$v" ;;
		sni|peer) SNI="$v" ;;
		fp) FP="$v" ;;
		pbk) PBK="$v" ;;
		sid) SID="$v" ;;
		spx) SPX="$v" ;;
	esac
done <<EOF_QUERY
$(printf '%s' "$query" | tr '&' '\n')
EOF_QUERY

UUID="$(urldecode "$UUID")"
HOST="$(urldecode "$HOST")"
ENCRYPTION="$(urldecode "${ENCRYPTION:-none}")"
FLOW="$(urldecode "$FLOW")"
SNI="$(urldecode "${SNI:-$HOST}")"
FP="$(urldecode "${FP:-firefox}")"
PBK="$(urldecode "$PBK")"
SID="$(urldecode "$SID")"
SPX="$(urldecode "${SPX:-/}")"

[ "$SECURITY" = "reality" ] || die "only security=reality is supported by this installer (got: '${SECURITY:-none}')"
[ "$TYPE" = "tcp" ] || die "only type=tcp is supported by this installer (got: '$TYPE')"
[ -n "$PBK" ] || die "VLESS URI has no pbk= (REALITY public key)"

case "$HOST" in
	*[!A-Za-z0-9.:-]*) die "bad host name in VLESS URI: '$HOST'" ;;
esac
case "$HOST" in
	*[A-Za-z-]*) SERVER_IP="$(getent ahostsv4 "$HOST" 2>/dev/null | awk 'NR==1{print $1}')" ;;
	*) SERVER_IP="$HOST" ;;
esac
[ -n "$SERVER_IP" ] || die "cannot resolve '$HOST' to IPv4 (check network/DNS)"
log "VLESS: ${UUID%%-*}...@${HOST}:${PORT}, sni=${SNI}, fp=${FP}, flow=${FLOW:-none}, server IP=${SERVER_IP}, spx=${SPX}"

J_UUID="$(json_escape "$UUID")"
J_HOST="$(json_escape "$HOST")"
J_ENCRYPTION="$(json_escape "$ENCRYPTION")"
J_FLOW="$(json_escape "$FLOW")"
J_SNI="$(json_escape "$SNI")"
J_FP="$(json_escape "$FP")"
J_PBK="$(json_escape "$PBK")"
J_SID="$(json_escape "$SID")"
J_SPX="$(json_escape "$SPX")"
J_SERVER_IP="$(json_escape "$SERVER_IP")"

# --- 3. unzip is needed only to unpack the Xray release -------------------
if ! command -v unzip >/dev/null 2>&1; then
	log "installing unzip via apt-get"
	DEBIAN_FRONTEND=noninteractive apt-get update -qq
	DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends unzip
fi

install -d -m 0755 /usr/local/bin /usr/local/sbin /usr/local/share/xray /etc/xray
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# --- 4. Xray-core ----------------------------------------------------------
if [ "$XRAY_VERSION" = "latest" ]; then
	log "resolving latest Xray release"
	wget -q -O "$TMP/xray-release.json" "https://api.github.com/repos/XTLS/Xray-core/releases/latest" 		|| die "cannot fetch Xray release info from GitHub API"
	XRAY_VERSION="$(awk -F'"' '/"tag_name"/{print $4; exit}' "$TMP/xray-release.json")"
fi
case "$XRAY_VERSION" in
	v[0-9]*.[0-9]*) ;;
	*) die "cannot resolve Xray version (got: '$XRAY_VERSION')" ;;
esac
XRAY_URL="https://github.com/XTLS/Xray-core/releases/download/${XRAY_VERSION}/${XRAY_ASSET}"
log "downloading Xray ${XRAY_VERSION}"
wget -q -O "$TMP/xray.zip" "$XRAY_URL"
wget -q -O "$TMP/xray.zip.dgst" "${XRAY_URL}.dgst" || die "cannot download Xray checksum (.dgst)"
	XRAY_SHA256="$(sed -n 's/^SHA2-256=[[:space:]]*//p' "$TMP/xray.zip.dgst" | head -1 | cut -c1-64)"
[ -n "$XRAY_SHA256" ] || die "no SHA2-256 line in Xray .dgst"
echo "${XRAY_SHA256}  $TMP/xray.zip" | sha256sum -c - >/dev/null || die "Xray zip sha256 mismatch"
unzip -q -o "$TMP/xray.zip" -d "$TMP/xray"
install -m 0755 "$TMP/xray/xray" /usr/local/bin/xray
install -m 0644 "$TMP/xray/geoip.dat" "$TMP/xray/geosite.dat" /usr/local/share/xray/

# --- 5. zkeen lists --------------------------------------------------------
log "downloading zkeen lists"
wget -q -O "$TMP/zkeen.dat" "$ZKEEN_DAT_URL"
wget -q -O "$TMP/zkeenip.dat" "$ZKEENIP_DAT_URL"
wget -q -O "$TMP/ru.txt" "$ZKEEN_RU_URL"
[ -s "$TMP/zkeen.dat" ] || die "zkeen.dat is empty"
[ -s "$TMP/zkeenip.dat" ] || die "zkeenip.dat is empty"
[ "$(grep -cE '^[0-9]{1,3}(\.[0-9]{1,3}){3}/[0-9]{1,2}$' "$TMP/ru.txt")" -gt 1000 ] || die "ru list looks invalid"
install -m 0644 "$TMP/zkeen.dat" "$TMP/zkeenip.dat" /usr/local/share/xray/
awk '{printf "%s%s", (NR%100==1?"add element inet xray ru { ":", "), $0} NR%100==0{print " }"} END{if(NR%100) print " }"}' "$TMP/ru.txt" > "$TMP/ru.nft"
install -m 0644 "$TMP/ru.nft" /etc/xray/ru.nft

# --- 6. configs, helpers, units, cron --------------------------------------
log "writing configs and helpers"

cat > /etc/xray/config.json <<EOF_XRAY_CONFIG
{
  "log": {
    "loglevel": "warning"
  },
  "dns": {
    "tag": "dns-module",
    "hosts": {
      "${J_HOST}": "${J_SERVER_IP}"
    },
    "queryStrategy": "UseIPv4",
    "servers": [
      "https://1.1.1.1/dns-query",
      "https://8.8.8.8/dns-query"
    ]
  },
  "inbounds": [
    {
      "tag": "tproxy-in",
      "listen": "127.0.0.1",
      "port": 1181,
      "protocol": "tunnel",
      "settings": {
        "allowedNetwork": "tcp,udp",
        "followRedirect": true
      },
      "streamSettings": {
        "sockopt": {
          "tproxy": "tproxy"
        }
      },
      "sniffing": {
        "enabled": true,
        "routeOnly": true,
        "destOverride": [
          "http",
          "tls",
          "quic"
        ]
      }
    },
    {
      "tag": "dns-in",
      "listen": "0.0.0.0",
      "port": 7874,
      "protocol": "tunnel",
      "settings": {
        "allowedNetwork": "tcp,udp"
      }
    }
  ],
  "outbounds": [
    {
      "tag": "proxy",
      "protocol": "vless",
      "settings": {
        "address": "${J_HOST}",
        "port": ${PORT},
        "id": "${J_UUID}",
        "encryption": "${J_ENCRYPTION}",
        "flow": "${J_FLOW}"
      },
      "streamSettings": {
        "network": "tcp",
        "security": "reality",
        "realitySettings": {
          "serverName": "${J_SNI}",
          "fingerprint": "${J_FP}",
          "publicKey": "${J_PBK}",
          "shortId": "${J_SID}",
          "spiderX": "${J_SPX}"
        },
        "sockopt": {
          "mark": 2
        }
      }
    },
    {
      "tag": "direct",
      "protocol": "freedom",
      "streamSettings": {
        "sockopt": {
          "mark": 2
        }
      }
    },
    {
      "tag": "dns-out",
      "protocol": "dns"
    }
  ],
  "routing": {
    "domainStrategy": "AsIs",
    "rules": [
      {
        "inboundTag": [
          "dns-module"
        ],
        "outboundTag": "proxy"
      },
      {
        "inboundTag": [
          "dns-in"
        ],
        "outboundTag": "dns-out"
      },
      {
        "domain": [
          "ext:zkeen.dat:domains",
          "ext:zkeen.dat:other",
          "ext:zkeen.dat:politic",
          "ext:zkeen.dat:youtube"
        ],
        "outboundTag": "proxy"
      },
      {
        "ip": [
          "geoip:private"
        ],
        "outboundTag": "direct"
      },
      {
        "ip": [
          "ext:zkeenip.dat:ru"
        ],
        "outboundTag": "direct"
      },
      {
        "network": "tcp,udp",
        "outboundTag": "proxy"
      }
    ]
  }
}
EOF_XRAY_CONFIG

cat > /etc/xray/xray.nft <<EOF_XRAY_NFT
table inet xray {
	set private {
		type ipv4_addr
		flags interval
		auto-merge
		elements = {
			0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8,
			169.254.0.0/16, 172.16.0.0/12, 192.0.0.0/24, 192.0.2.0/24,
			192.88.99.0/24, 192.168.0.0/16, 198.51.100.0/24,
			203.0.113.0/24, 224.0.0.0/4, 240.0.0.0/4, 255.255.255.255/32
		}
	}
	set proxy_servers {
		type ipv4_addr
		elements = { ${J_SERVER_IP} }
	}
	set ru {
		type ipv4_addr
		flags interval
		auto-merge
	}

	chain mangle {
		type filter hook prerouting priority mangle; policy accept;
		ct status dnat return
		meta mark 0x2 return
		meta nfproto != ipv4 return
		iifname != "br0" return
		meta l4proto { tcp, udp } th dport { 53, 1181, 7874 } return
		fib daddr type local return
		ip daddr @private return
		ip daddr @proxy_servers return
		ip daddr @ru return
		udp dport 443 reject
		tcp dport { 80, 443, 2197, 5222, 5223, 5228, 5229, 5230, 3478, 8080, 8443, 45395 } meta mark set 0x1
		udp dport { 5222, 5223, 3478, 45395 } meta mark set 0x1
	}

	chain tproxy_in {
		type filter hook prerouting priority dstnat; policy accept;
		meta mark 0x1 meta l4proto tcp tproxy ip to 127.0.0.1:1181
		meta mark 0x1 meta l4proto udp tproxy ip to 127.0.0.1:1181
	}

	chain dns_redirect {
		type nat hook prerouting priority dstnat; policy accept;
		iifname != "br0" return
		meta nfproto ipv4 meta l4proto { tcp, udp } th dport 53 redirect to :7874
	}
}
EOF_XRAY_NFT

cat > /usr/local/sbin/xray-nft-start.sh <<'EOF_XRAY_START'
#!/bin/sh
set -e
nft delete table inet xray 2>/dev/null || true
nft -f /etc/xray/xray.nft
if [ -s /etc/xray/ru.nft ]; then
	nft -f /etc/xray/ru.nft
fi
ip rule del fwmark 0x1 lookup 100 2>/dev/null || true
ip rule add fwmark 0x1 lookup 100 pref 1000
ip route replace local default dev lo table 100
EOF_XRAY_START

cat > /usr/local/sbin/xray-nft-stop.sh <<'EOF_XRAY_STOP'
#!/bin/sh
nft delete table inet xray 2>/dev/null || true
ip rule del fwmark 0x1 lookup 100 2>/dev/null || true
ip route flush table 100 2>/dev/null || true
EOF_XRAY_STOP

cat > /usr/local/sbin/xray-update-lists.sh <<'EOF_XRAY_UPDATE'
#!/bin/sh
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
set -e
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
wget -q -O "$TMP/zkeen.dat" https://github.com/jameszeroX/zkeen-domains/releases/latest/download/zkeen.dat
wget -q -O "$TMP/zkeenip.dat" https://github.com/jameszeroX/zkeen-ip/releases/latest/download/zkeenip.dat
wget -q -O "$TMP/ru.txt" https://github.com/jameszeroX/zkeen-ip/releases/latest/download/ru
[ -s "$TMP/zkeen.dat" ] || { echo "zkeen.dat empty" >&2; exit 1; }
[ -s "$TMP/zkeenip.dat" ] || { echo "zkeenip.dat empty" >&2; exit 1; }
[ "$(grep -cE '^[0-9]{1,3}(\.[0-9]{1,3}){3}/[0-9]{1,2}$' "$TMP/ru.txt")" -gt 1000 ] || { echo "ru list invalid" >&2; exit 1; }
install -m 0644 "$TMP/zkeen.dat" /usr/local/share/xray/zkeen.dat
install -m 0644 "$TMP/zkeenip.dat" /usr/local/share/xray/zkeenip.dat
awk '{printf "%s%s", (NR%100==1?"add element inet xray ru { ":", "), $0} NR%100==0{print " }"} END{if(NR%100) print " }"}' "$TMP/ru.txt" > "$TMP/ru.nft"
install -m 0644 "$TMP/ru.nft" /etc/xray/ru.nft
if nft list set inet xray ru >/dev/null 2>&1; then
	nft flush set inet xray ru
	nft -f /etc/xray/ru.nft
fi
systemctl restart xray.service
EOF_XRAY_UPDATE

cat > /etc/systemd/system/xray.service <<'EOF_XRAY_SERVICE'
[Unit]
Description=Xray (VLESS REALITY, nftables TPROXY gateway)
Documentation=https://github.com/XTLS/Xray-core
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
Environment=XRAY_LOCATION_ASSET=/usr/local/share/xray
ExecStartPre=/usr/local/sbin/xray-nft-start.sh
ExecStart=/usr/local/bin/xray run -config /etc/xray/config.json
ExecStopPost=/usr/local/sbin/xray-nft-stop.sh
Restart=on-failure
RestartSec=3
LimitNOFILE=65536
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF_XRAY_SERVICE

cat > /etc/cron.d/xray-update-lists <<'EOF_XRAY_CRON'
# Weekly update of zkeen lists (domains/IP) + rebuild nft ru set + restart xray
SHELL=/bin/sh
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
17 5 * * 0 root /usr/local/sbin/xray-update-lists.sh >> /var/log/xray-update.log 2>&1
EOF_XRAY_CRON

chmod 0755 /usr/local/bin/xray /usr/local/sbin/xray-nft-start.sh /usr/local/sbin/xray-nft-stop.sh /usr/local/sbin/xray-update-lists.sh
chmod 0644 /etc/xray/config.json /etc/xray/xray.nft /etc/xray/ru.nft /etc/systemd/system/xray.service /etc/cron.d/xray-update-lists

# --- 7. validate & start ---------------------------------------------------
log "validating config"
XRAY_LOCATION_ASSET=/usr/local/share/xray /usr/local/bin/xray run -test -config /etc/xray/config.json >/dev/null || die "xray config test failed"
nft -c -f /etc/xray/xray.nft || die "nftables rules syntax error"

log "enabling and starting xray.service"
systemctl daemon-reload
systemctl enable xray.service >/dev/null 2>&1 || true
systemctl restart xray.service
sleep 2
if ! systemctl is-active --quiet xray.service; then
	journalctl -u xray.service -n 30 --no-pager || true
	die "xray.service failed to start"
fi

log "OK: $(/usr/local/bin/xray version | head -1)"
log "nft tables: $(nft list tables | tr '\n' ' ')"
log "service:    $(systemctl is-active xray.service) ($(systemctl is-enabled xray.service))"
log "updates:    weekly cron /etc/cron.d/xray-update-lists (Sun 05:17 UTC), log /var/log/xray-update.log"
log "check:      nslookup www.google.com 192.168.5.1 && wget -qO- https://api.ipify.org"
