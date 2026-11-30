#!/bin/bash
# iwlwifi LAR off - v2 (Manjaro 7.4.0-rc4)
#
# Neutralise les deux push de regdomain FW vers cfg80211 dans mvm/nvm.c :
#   1) iwl_mvm_init_mcc()        : regulatory_set_wiphy_regd_sync()  <- le WARN reg.c:4106
#   2) iwl_mvm_rx_chub_update_mcc(): regulatory_set_wiphy_regd()     <- meme classe de bug
#
# Le FW continue de recevoir son MCC (iwl_mvm_get_current_regdomain / MCC_SOURCE_BIOS),
# mvm->mcc_src et lar_regdom_set sont toujours renseignes ; simplement le regdomain
# renvoye par le FW n'est plus impose a cfg80211 -> wireless-regdb fait foi.
#
# A lancer depuis drivers/net/wireless/intel/iwlwifi
#   bash patch-nvm-v2.sh
set -e

F=mvm/nvm.c
[ -f "$F" ] || { echo "ERREUR: lance-moi depuis drivers/net/wireless/intel/iwlwifi" >&2; exit 1; }

if grep -q 'PATCH-LAR(nvm)' "$F"; then
	echo "deja patche, rien a faire"
else
	[ -e "$F.orig-lar" ] || cp "$F" "$F.orig-lar"

	# 1) iwl_mvm_init_mcc : push synchrone
	perl -0pi -e 's/^(\s*)retval = regulatory_set_wiphy_regd_sync\(mvm->hw->wiphy, regd\);/$1retval = 0; \/* PATCH-LAR(nvm): regd FW non pousse a cfg80211 *\//m' "$F"

	# 2) iwl_mvm_rx_chub_update_mcc : push ignore (valeur de retour deja ignoree)
	perl -0pi -e 's/^(\s*)regulatory_set_wiphy_regd\(mvm->hw->wiphy, regd\);/$1\/* PATCH-LAR(nvm): regd FW ignore *\//m' "$F"
fi

echo "--- marqueurs:"
grep -n 'PATCH-LAR(nvm)' "$F"
echo "--- occurrences restantes de regulatory_set_wiphy_regd dans $F (doit etre 0):"
grep -c 'regulatory_set_wiphy_regd' "$F" || true
echo "--- fin de iwl_mvm_init_mcc():"
sed -n '/^int iwl_mvm_init_mcc/,/^}/p' "$F" | tail -6
echo "--- sauvegarde d'origine: $F.orig-lar"
