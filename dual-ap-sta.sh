#!/bin/bash
# iwlwifi LAR off - AP + STA simultanes ("dual AP + wifi") sur AX1650x.
#
# Contrainte iwlwifi/AX200 : "#channels <= 1" -> l'AP doit etre sur le MEME
# canal que la connexion STA en cours. Le script lit le canal de l'uplink et
# genere la conf hostapd en consequence.
#
# Usage :  sudo bash dual-ap-sta.sh [uplink] [ssid] [passphrase]
#          sudo bash dual-ap-sta.sh --down [uplink]
#
#   - sans passphrase (3e argument ou variable AP_PSK), un mot de passe aleatoire
#     est genere et affiche (un argument de ligne de commande est visible dans `ps`).
#   - Ctrl-C / arret de hostapd : tout est demonte automatiquement.
#
# Log hostapd : /tmp/hostapd-dual.log (lisible par root seulement).
#
# Prerequis : modules iwlwifi/iwlmvm patches charges, rfkill debloque,
#             dnsmasq installe (pacman -S dnsmasq), hostapd installe.
set -e

APDEV=ap0
APIP=10.10.10.1
CONF=/etc/hostapd/hostapd-dual.conf
DNSMASQ_PID=/run/dnsmasq-$APDEV.pid
HOSTAPD_PID=/run/hostapd-$APDEV.pid
IPFWD_SAVE=/run/dual-ap-sta.ip_forward
NM_CONF=/etc/NetworkManager/conf.d/99-unmanaged-$APDEV.conf

DOWN=0
if [ "${1:-}" = "--down" ]; then
	DOWN=1
	UP=${2:-wlp9s0}
else
	UP=${1:-wlp9s0}
	SSID=${2:-test-lar-off}
	PSK=${3:-${AP_PSK:-}}
fi

cleanup() {
	trap - EXIT INT TERM
	pkill -F "$DNSMASQ_PID" 2>/dev/null || true
	pkill -F "$HOSTAPD_PID" 2>/dev/null || true
	iptables -t nat -D POSTROUTING -o "$UP" -j MASQUERADE 2>/dev/null || true
	iptables -D FORWARD -i "$APDEV" -o "$UP" -j ACCEPT 2>/dev/null || true
	iptables -D FORWARD -i "$UP" -o "$APDEV" -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || true
	# restaure ip_forward tel qu'il etait avant le lancement
	if [ -f "$IPFWD_SAVE" ]; then
		sysctl -qw net.ipv4.ip_forward="$(cat "$IPFWD_SAVE")" 2>/dev/null || true
		rm -f "$IPFWD_SAVE"
	fi
	ip addr flush dev "$APDEV" 2>/dev/null || true
	iw dev "$APDEV" del 2>/dev/null || true
	rm -f "$DNSMASQ_PID" "$HOSTAPD_PID"
	# rendre le vif a NetworkManager (sinon il reste ignore au prochain boot)
	rm -f "$NM_CONF" 2>/dev/null || true
	if systemctl is-active --quiet NetworkManager; then
		nmcli general reload >/dev/null 2>&1 || true
	fi
	echo "AP $APDEV demonte."
}

[ "$(id -u)" = 0 ] || { echo "root requis" >&2; exit 1; }

if [ "$DOWN" = 1 ]; then
	cleanup
	exit 0
fi

command -v hostapd >/dev/null || { echo "hostapd manquant" >&2; exit 1; }
command -v dnsmasq >/dev/null || { echo "dnsmasq manquant (pacman -S dnsmasq)" >&2; exit 1; }
ip link show "$UP" >/dev/null 2>&1 || { echo "uplink $UP introuvable" >&2; exit 1; }

if [ -z "$PSK" ]; then
	PSK=$(head -c 12 /dev/urandom | base64 | tr -d '/+=')
	echo "passphrase generee : $PSK"
fi
if [ "${#PSK}" -lt 8 ] || [ "${#PSK}" -gt 63 ]; then
	echo "la passphrase WPA2 doit faire 8 a 63 caracteres" >&2
	exit 1
fi

# Demontage automatique a la sortie (Ctrl-C, erreur, fin de hostapd).
trap cleanup EXIT INT TERM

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
CH=$(echo "$INFO" | awk '/^[[:space:]]*channel/{print $2; exit}')
if [ -z "$CH" ]; then
	echo "$UP n'est associe a aucun canal -> tentative de reconnexion (NetworkManager)" >&2
	nmcli dev set "$UP" managed yes >/dev/null 2>&1 || true
	systemctl is-active --quiet NetworkManager || systemctl start NetworkManager || true
	nmcli dev connect "$UP" >/dev/null 2>&1 || true
	sleep 8
	INFO=$(iw dev "$UP" info)
	CH=$(echo "$INFO" | awk '/^[[:space:]]*channel/{print $2; exit}')
fi
[ -n "$CH" ] || {
	echo "$UP toujours sans canal. Verifiez :" >&2
	echo "  nmcli dev status                 # $UP doit etre 'connected'" >&2
	echo "  nmcli dev set $UP managed yes; nmcli dev connect $UP" >&2
	echo "  ou, si NetworkManager est arrete : wpa_supplicant + dhcpcd" >&2
	exit 1
}
FREQ=$(echo "$INFO" | sed -n 's/.*channel [0-9]* (\([0-9]*\) MHz).*/\1/p' | head -1)
WIDTH=$(echo "$INFO" | sed -n 's/.*width: \([0-9]*\) MHz.*/\1/p' | head -1); WIDTH=${WIDTH:-20}
CENTER=$(echo "$INFO" | sed -n 's/.*center1: \([0-9]*\) MHz.*/\1/p' | head -1)
echo "uplink $UP : canal $CH, ${WIDTH} MHz${CENTER:+, centre $CENTER MHz}"

# L'AP doit reprendre la meme largeur que l'uplink : un AP en 40 MHz sur une STA
# en 20 MHz (ou l'inverse) donne deux contextes de canal incompatibles.
HT40=""
VHT=""
if [ "$CH" -le 14 ]; then
	HWMODE=g
	if [ "$WIDTH" -ge 40 ]; then
		# centre au-dessus du canal primaire -> secondaire au-dessus (HT40+)
		if [ -n "$CENTER" ] && [ -n "$FREQ" ]; then
			if [ "$CENTER" -gt "$FREQ" ]; then HT40="ht_capab=[HT40+]"; else HT40="ht_capab=[HT40-]"; fi
		elif [ "$CH" -le 7 ]; then
			HT40="ht_capab=[HT40+]"
		else
			HT40="ht_capab=[HT40-]"
		fi
	fi
else
	HWMODE=a
	if [ "$WIDTH" -ge 40 ]; then
		# hostapd refuse HT40/VHT80 sans offset de canal secondaire
		# ("80/80+80 MHz: no second channel offset", src/common/hw_features_common.c).
		# Paires 5 GHz : 36/40, 44/48, ... puis 149/153, 157/161 -> le canal de rang
		# pair dans sa tranche est le primaire bas (HT40+), l'impair le haut (HT40-).
		if [ "$CH" -le 144 ]; then BASE=36; elif [ "$CH" -le 161 ]; then BASE=149; else BASE=""; fi
		if [ -n "$BASE" ] && [ "$CH" -ge "$BASE" ]; then
			if [ $(( (CH - BASE) / 4 % 2 )) -eq 0 ]; then
				HT40="ht_capab=[HT40+]"
			else
				HT40="ht_capab=[HT40-]"
			fi
		fi
	fi
	# 80 MHz seulement dans les blocs 36-48 / 52-64 / 100-112 / 116-128 / 132-144 / 149-161 :
	# index du centre = (centre_MHz - 5000) / 5  (5210->42, 5290->58, 5530->106,
	# 5610->122, 5690->138, 5775->155)
	if [ "$WIDTH" = 80 ] && [ -n "$CENTER" ] && [ -n "$HT40" ]; then
		case "$CENTER" in
			5210|5290|5530|5610|5690|5775)
				SEG0=$(( (CENTER - 5000) / 5 ))
				VHT=$'ieee80211ac=1\nvht_oper_chwidth=1\nvht_oper_centr_freq_seg0_idx='"$SEG0"
				;;
			*) echo "centre 80 MHz $CENTER non gere : AP en HT40 seulement" >&2 ;;
		esac
	fi
fi

# --- 3) interface AP (repartir d'un etat propre)
if iw dev | grep -q "Interface $APDEV"; then
	echo "$APDEV existait deja -> suppression" >&2
	ip link set "$APDEV" down 2>/dev/null || true
	iw dev "$APDEV" del 2>/dev/null || true
	sleep 1
fi
PHY=$(echo "$INFO" | awk '/wiphy/{print "phy"$2}')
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

# --- 4) conf hostapd (contient la passphrase -> lisible par root seulement)
mkdir -p /etc/hostapd
(
	umask 077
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
)
chmod 600 "$CONF"

# --- 5) adressage + DHCP
ip addr flush dev "$APDEV"
ip addr add "$APIP/24" dev "$APDEV"
pkill -F "$DNSMASQ_PID" 2>/dev/null || true
dnsmasq --conf-file=/dev/null --pid-file="$DNSMASQ_PID" \
	--interface="$APDEV" --bind-interfaces --except-interface=lo \
	--dhcp-range=10.10.10.50,10.10.10.200,255.255.255.0,12h \
	--dhcp-option=3,"$APIP" --dhcp-option=6,"$APIP"

# --- 6) routage / NAT vers l'uplink
[ -f "$IPFWD_SAVE" ] || sysctl -n net.ipv4.ip_forward > "$IPFWD_SAVE"
sysctl -qw net.ipv4.ip_forward=1
iptables -t nat -C POSTROUTING -o "$UP" -j MASQUERADE 2>/dev/null || \
	iptables -t nat -A POSTROUTING -o "$UP" -j MASQUERADE
iptables -C FORWARD -i "$APDEV" -o "$UP" -j ACCEPT 2>/dev/null || \
	iptables -A FORWARD -i "$APDEV" -o "$UP" -j ACCEPT
iptables -C FORWARD -i "$UP" -o "$APDEV" -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || \
	iptables -A FORWARD -i "$UP" -o "$APDEV" -m state --state RELATED,ESTABLISHED -j ACCEPT

# --- 7) hostapd en arriere-plan avec pidfile (pour --down), log suivi a l'ecran.
# Le trap EXIT/INT/TERM demonte tout quand hostapd s'arrete ou sur Ctrl-C.
LOG=/tmp/hostapd-dual.log
install -m 600 /dev/null "$LOG"
echo "--- demarrage hostapd sur $APDEV, canal $CH (SSID $SSID) ---"
hostapd -d "$CONF" >"$LOG" 2>&1 &
HPID=$!
echo "$HPID" > "$HOSTAPD_PID"
tail -n +1 -f --pid="$HPID" "$LOG" &
wait "$HPID" || true
