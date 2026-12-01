#!/usr/bin/env bash
# Compile iwlwifi / iwlmvm (et iwlmld si active) hors arbre, contre les
# headers du noyau Manjaro courant. Patch LAR desactive.
#
#   SRC=~/iwl-build/iwlwifi ./build-iwlwifi-manjaro.sh          # compile
#   SRC=~/iwl-build/iwlwifi ./build-iwlwifi-manjaro.sh install  # compile + installe + recharge
set -euo pipefail

KVER="$(uname -r)"
KDIR="${KDIR:-/lib/modules/$KVER/build}"     # /lib -> /usr/lib sur Arch/Manjaro
SRC="${SRC:-$PWD/iwlwifi}"
MODDIR="${MODDIR:-/usr/lib/modules/$KVER/updates}"

die() { printf '!! %s\n' "$*" >&2; exit 1; }

[ -d "$KDIR" ]                  || die "headers absents : $KDIR  (sudo pacman -S --needed base-devel bc libelf linux74-headers)"
[ -f "$KDIR/Module.symvers" ]   || die "Module.symvers absent dans $KDIR : paquet headers incomplet"
[ -f "$KDIR/include/config/kernel.release" ] || die "$KDIR ne ressemble pas a un arbre de build noyau"
[ -f "$SRC/Makefile" ]          || die "sources pilote absentes : $SRC"
grep -q 'PATCH-LAR'      "$SRC/mvm/mac80211.c" || die "patch non applique : $SRC/mvm/mac80211.c"
grep -q 'PATCH-LAR'      "$SRC/mvm/ops.c"      || die "patch non applique : $SRC/mvm/ops.c"
grep -q 'PATCH-LAR(nvm)' "$SRC/mvm/nvm.c"      || die "patch nvm non applique : $SRC/mvm/nvm.c  (bash patch-nvm-v2.sh)"
if grep -q 'regulatory_set_wiphy_regd' "$SRC/mvm/nvm.c"; then
    die "$SRC/mvm/nvm.c appelle encore regulatory_set_wiphy_regd* : patch nvm incomplet"
fi

if grep -q 'PATCH-LAR(mcc)' "$SRC/mvm/nvm.c"; then
    echo ">> patch 0003 (lar_mcc) present : option 'options iwlmvm lar_mcc=XX' disponible"
else
    echo "?? patch 0003 (lar_mcc) absent : le firmware garde son propre pays (voir README, section 14)" >&2
fi

# Les sources doivent correspondre au noyau qui tourne (sinon vermagic/ABI incoherents).
SRC_VER_FILE="$SRC/../.kernel-version"          # optionnel : ecrit par l'utilisateur (ex. 7.4.0-rc4)
if [ -f "$SRC_VER_FILE" ]; then
    want="$(tr -d '[:space:]' < "$SRC_VER_FILE")"
    case "$KVER" in
        "$want"*) ;;
        *) die "sources prevues pour '$want' mais noyau courant '$KVER'" ;;
    esac
else
    echo "?? aucune verification de version des sources (cree $SRC_VER_FILE avec ex. 7.4.0-rc4 pour l'activer)" >&2
fi

echo ">> noyau     : $KVER"
echo ">> headers   : $KDIR"
echo ">> release   : $(cat "$KDIR/include/config/kernel.release")"
echo ">> source    : $SRC"
echo

make -C "$KDIR" M="$SRC" modules -j"$(nproc)"

echo
echo ">> modules produits :"
find "$SRC" -name '*.ko' -printf '   %p\n'

# vermagic : un module qui ne finit pas par $KVER sera refuse au chargement
while IFS= read -r ko; do
    vm="$(modinfo -F vermagic "$ko" | awk '{print $1}')"
    [ "$vm" = "$KVER" ] || die "vermagic '$vm' != '$KVER' pour $ko"
done < <(find "$SRC" -name '*.ko')

if [ "${1:-}" = "install" ]; then
    echo
    echo ">> installation dans $MODDIR"
    while IFS= read -r ko; do
        sudo install -D -m644 "$ko" "$MODDIR/$(basename "$ko")"
    done < <(find "$SRC" -name '*.ko')
    sudo depmod -a "$KVER"

    echo ">> rechargement : la connexion Wi-Fi va tomber quelques secondes"
    sleep 2
    # iwlmld/iwlmvm dependent tous deux de iwlwifi : les decharger d'abord
    for m in iwlmld iwlmvm iwlwifi; do
        if lsmod | awk '{print $1}' | grep -qx "$m"; then
            sudo modprobe -r "$m" || die "impossible de decharger $m (utilise-le encore ?) : redemarre pour charger les nouveaux modules"
        fi
    done
    sudo modprobe iwlmvm
    echo
    echo ">> etat :"
    iw reg get || true
    echo ">> modules actifs (doivent pointer vers $MODDIR) :"
    modinfo -n iwlwifi iwlmvm
else
    echo
    echo "installation manuelle :"
    echo "  sudo install -D -m644 $SRC/iwlwifi.ko        $MODDIR/iwlwifi.ko"
    echo "  sudo install -D -m644 $SRC/mvm/iwlmvm.ko     $MODDIR/iwlmvm.ko"
    echo "  [ -f $SRC/mld/iwlmld.ko ] && sudo install -D -m644 $SRC/mld/iwlmld.ko $MODDIR/iwlmld.ko"
    echo "  sudo depmod -a $KVER"
    echo "  sudo modprobe -r iwlmld iwlmvm iwlwifi; sudo modprobe iwlmvm"
    echo
    echo "ou simplement : $0 install"
fi
