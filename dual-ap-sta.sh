#!/bin/bash
# iwlwifi LAR off - AP + STA simultanes ("dual AP + wifi") sur AX1650x.
#
# Contrainte iwlwifi/AX200 : "#channels <= 1" -> l'AP doit etre sur le MEME
# canal que la connexion STA en cours. Le script lit le canal de l'uplink et
# genere la conf hostapd en consequence.
#
# Usage :  sudo bash dual-ap-sta.sh [uplink] [ssid] [passphrase]
#          sudo bash dual-ap-sta.sh --down
#
# Prerequis : modules iwlwifi/iwlmvm patches charges, rfkill debloque,
#             dnsmasq installe (pacman -S dnsmasq), hostapd installe.
set -e

UP=${1:-wlp9s0}
SSID=${2:-test-lar-off}
PSK=${3:-testtest1234}
APDEV=ap0
APIP=10.10.10.1
CONF=/etc/hostapd/hostapd-dual.conf
DNSMASQ_PID=/run/dnsmasq-$APDEV.pid

cleanup() {
	pkill -F "$DNSMASQ_PID" 2>/dev/null || true
	pkill -F /run/hostapd-$APDEV.pid 2>/dev/null || true
	iptables -t nat -D POSTROUTING -o "$UP" -j MASQUERADE 2>/dev/null || true
	iptables -D FORWARD -i "$APDEV" -o "$UP" -j ACCEPT 2>/dev/null || true
	iptables -D FORWARD -i "$UP" -o "$APDEV" -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || true
	ip addr flush dev "$APDEV" 2>/dev/null || true
	iw dev "$APDEV" del 2>/dev/null || true
	# rendre le vif a NetworkManager (sinon il reste ignore au prochain boot)
	rm -f /etc/NetworkManager/conf.d/99-unmanaged-$APDEV.conf 2>/dev/null || true
	if systemctl is-active --quiet NetworkManager; then
		nmcli general reload >/dev/null 2>&1 || true
	fi
	echo "AP $APDEV demonte."
}

if [ "$1" = "--down" ]; then
	cleanup
	exit 0
fi

[ "$(id -u)" = 0 ] || { echo "root requis" >&2; exit 1; }
command -v hostapd >/dev/null || { echo "hostapd manquant" >&2; exit 1; }
command -v dnsmasq >/dev/null || { echo "dnsmasq manquant (pacman -S dnsmasq)" >&2; exit 1; }
ip link show "$UP" >/dev/null 2>&1 || { echo "uplink $UP introuvable" >&2; exit 1; }

# --- 1) etat radio : seul le WLAN nous interesse (pas le Bluetooth)
if rfkill list wlan 2>/dev/null | grep -q 'Soft blocked: yes'; then
	rfkill unblock wlan
fi
if rfkill list wlan 2>/dev/null | grep -q 'Soft blocked: yes'; then
	echo "rfkill: WLAN encore soft-blocked" >&2
	rfkill list wlan >&2
	# NetworkManager re-bloque s'il est en wireless-enabled=disabled
	nmcli radio wifi on 2>/dev/null || true
	rfkill unblock wlan
	if rfkill list wlan | grep -q 'Soft blocked: yes'; then
		echo "rfkill: toujours bloque apres nmcli radio wifi on -> 'nmcli radio all on' puis relancer" >&2
		exit 1
	fi
fi
if rfkill list wlan 2>/dev/null | grep -q 'Hard blocked: yes'; then
	echo "rfkill: HARD block (interrupteur physique / BIOS / Fn+Wifi)" >&2
	rfkill list wlan >&2
	exit 1
fi

# --- 1bis) NetworkManager doit lacher ap0 AVANT de le monter.
# Sinon: "ip link set ap0 up" -> RTNETLINK answers: Device or resource busy.
# NE PAS arreter NetworkManager: il porte le wpa_supplicant de l'uplink, donc
# l'arreter coupe la connexion STA (et Internet) qu'on veut justement garder.
NM_CONF=/etc/NetworkManager/conf.d/99-unmanaged-$APDEV.conf
if ! grep -qs "interface-name:$APDEV" "$NM_CONF"; then
	mkdir -p /etc/NetworkManager/conf.d
	printf '[keyfile]\nunmanaged-devices=interface-name:%s\n' "$APDEV" > "$NM_CONF"
	if systemctl is-active --quiet NetworkManager; then
		nmcli general reload >/dev/null 2>&1 || true
		sleep 2
	fi
fi

# --- 2) canal et largeur de l'uplink (contrainte #channels <= 1)
INFO=$(iw dev "$UP" info)
CH=$(echo "$INFO" | awk '/channel/{print $2}')
if [ -z "$CH" ]; then
	echo "$UP n'est associe a aucun canal -> tentative de reconnexion (NetworkManager)" >&2
	nmcli dev set "$UP" managed yes >/dev/null 2>&1 || true
	systemctl is-active --quiet NetworkManager || systemctl start NetworkManager || true
	nmcli dev connect "$UP" >/dev/null 2>&1 || true
	sleep 8
	INFO=$(iw dev "$UP" info)
	CH=$(echo "$INFO" | awk '/channel/{print $2}')
fi
[ -n "$CH" ] || {
	echo "$UP toujours sans canal. Verifiez :" >&2
	echo "  nmcli dev status                 # $UP doit etre 'connected'" >&2
	echo "  nmcli dev set $UP managed yes; nmcli dev connect $UP" >&2
	echo "  ou, si NetworkManager est arrete : wpa_supplicant + dhcpcd" >&2
	exit 1
}
WIDTH=$(echo "$INFO" | sed -n 's/.*width: \([0-9]*\) MHz.*/\1/p'); WIDTH=${WIDTH:-20}
CENTER=$(echo "$INFO" | sed -n 's/.*center1: \([0-9]*\) MHz.*/\1/p')
echo "uplink $UP : canal $CH, ${WIDTH} MHz${CENTER:+, centre $CENTER MHz}"

HT40=""
if [ "$CH" -le 14 ]; then
	HWMODE=g
	VHT=""
	if [ "$CH" -le 7 ]; then HT40="ht_capab=[HT40+]"; else HT40="ht_capab=[HT40-]"; fi
else
	HWMODE=a
	VHT=""
	# hostapd refuse VHT80/HT40 sans offset de canal secondaire :
	# "80/80+80 MHz: no second channel offset" (src/common/hw_features_common.c)
	if [ "$CH" -lt 149 ]; then
		HT40="ht_capab=[HT40+]"
	elif [ "$CH" -le 161 ]; then
		HT40="ht_capab=[HT40-]"
	fi
	# 80 MHz seulement dans les blocs 36-48 / 52-64 / 100-112 / 116-128 / 132-144
	if [ "$WIDTH" = 80 ] && [ -n "$CENTER" ]; then
		case "$CENTER" in
			5210) SEG0=42 ;; 5290) SEG0=58 ;; 5490) SEG0=106 ;;
			5530) SEG0=122 ;; 5610) SEG0=138 ;; 5690) SEG0=155 ;;
			5775) SEG0=171 ;; *) SEG0="" ;;
		esac
		[ -n "$SEG0" ] && VHT=$'ieee80211ac=1\nvht_oper_chwidth=1\nvht_oper_centr_freq_seg0_idx='"$SEG0"
	fi
fi

# --- 3) interface AP (repartir d'un etat propre)
if iw dev | grep -q "Interface $APDEV"; then
	echo "$APDEV existait deja -> suppression" >&2
	ip link set "$APDEV" down 2>/dev/null || true
	iw dev "$APDEV" del 2>/dev/null || true
	sleep 1
fi
PHY=$(iw dev "$UP" info | awk '/wiphy/{print "phy"$2}')
echo "phy uplink : $PHY"
iw phy "$PHY" interface add "$APDEV" type __ap || {
	echo "echec: iw phy $PHY interface add $APDEV type __ap" >&2
	dmesg | tail -15 >&2; exit 1
}
nmcli dev set "$APDEV" managed no 2>/dev/null || true
if ! ip link set "$APDEV" up; then
	echo "echec: ip link set $APDEV up" >&2
	echo "--- etat ---" >&2
	ip -d link show "$APDEV" >&2 || true
	iw dev >&2
	echo "--- dmesg ---" >&2
	dmesg | tail -25 >&2
	exit 1
fi
echo "$APDEV monte"

# --- 4) conf hostapd
mkdir -p /etc/hostapd
cat > "$CONF" <<EOF
interface=$APDEV
driver=nl80211
ssid=$SSID
hw_mode=$HWMODE
channel=$CH
country_code=FR
ieee80211d=1
ieee80211n=1
$HT40
$VHT
wpa=2
wpa_passphrase=$PSK
wpa_key_mgmt=WPA-PSK
rsn_pairwise=CCMP
EOF

# --- 5) adressage + DHCP
ip addr flush dev "$APDEV"
ip addr add "$APIP/24" dev "$APDEV"
pkill -F "$DNSMASQ_PID" 2>/dev/null || true
dnsmasq --conf-file=/dev/null --pid-file="$DNSMASQ_PID" \
	--interface="$APDEV" --bind-interfaces --except-interface=lo \
	--dhcp-range=10.10.10.50,10.10.10.200,255.255.255.0,12h \
	--dhcp-option=3,"$APIP" --dhcp-option=6,"$APIP"

# --- 6) routage / NAT vers l'uplink
sysctl -qw net.ipv4.ip_forward=1
iptables -t nat -C POSTROUTING -o "$UP" -j MASQUERADE 2>/dev/null || \
	iptables -t nat -A POSTROUTING -o "$UP" -j MASQUERADE
iptables -C FORWARD -i "$APDEV" -o "$UP" -j ACCEPT 2>/dev/null || \
	iptables -A FORWARD -i "$APDEV" -o "$UP" -j ACCEPT
iptables -C FORWARD -i "$UP" -o "$APDEV" -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || \
	iptables -A FORWARD -i "$UP" -o "$APDEV" -m state --state RELATED,ESTABLISHED -j ACCEPT

# ---- 7) hostapd en avant-plan (tee du log)
echo "--- demarrage hostapd sur $APDEV, canal $CH ---"
hostapd -d "$CONF" 2>&1 | tee /tmp/hostapd-dual.log
