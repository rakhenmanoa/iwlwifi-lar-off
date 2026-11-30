#!/usr/bin/env bash
# Compile iwlwifi / iwlmvm (et iwlmld si activé) hors arbre, contre les
# headers du noyau Manjaro courant. Patch LAR désactivé.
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
[ -f "$KDIR/include/config/kernel.release" ] || die "$KDIR ne ressemble pas à un arbre de build noyau"
[ -f "$SRC/Makefile" ]          || die "sources pilote absentes : $SRC"
grep -q 'PATCH-LAR' "$SRC/mvm/mac80211.c" || die "patch non appliqué : $SRC/mvm/mac80211.c"
grep -q 'PATCH-LAR' "$SRC/mvm/ops.c"      || die "patch non appliqué : $SRC/mvm/ops.c"

echo ">> noyau     : $KVER"
echo ">> headers   : $KDIR"
echo ">> release   : $(cat "$KDIR/include/config/kernel.release")"
echo ">> source    : $SRC"
echo

make -C "$KDIR" M="$SRC" modules -j"$(nproc)"

echo
echo ">> modules produits :"
find "$SRC" -name '*.ko' -printf '   %p\n'

if [ "${1:-}" = "install" ]; then
    echo
    echo ">> installation dans $MODDIR"
    while IFS= read -r ko; do
        sudo install -D -m644 "$ko" "$MODDIR/$(basename "$ko")"
    done < <(find "$SRC" -name '*.ko')
    sudo depmod -a "$KVER"
    echo ">> rechargement"
    sudo modprobe -r iwlmvm iwlwifi || true
    sudo modprobe iwlmvm
    echo
    echo ">> état :"
    iw reg get || true
else
    echo
    echo "installation manuelle :"
    echo "  sudo install -D -m644 $SRC/iwlwifi.ko        $MODDIR/iwlwifi.ko"
    echo "  sudo install -D -m644 $SRC/mvm/iwlmvm.ko     $MODDIR/iwlmvm.ko"
    echo "  [ -f $SRC/mld/iwlmld.ko ] && sudo install -D -m644 $SRC/mld/iwlmld.ko $MODDIR/iwlmld.ko"
    echo "  sudo depmod -a $KVER"
    echo "  sudo modprobe -r iwlmvm iwlwifi && sudo modprobe iwlmvm"
    echo
    echo "ou simplement : $0 install"
fi
