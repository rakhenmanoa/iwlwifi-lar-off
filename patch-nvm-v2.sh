#!/bin/bash
# iwlwifi LAR off - v2 (Linux 7.4)
#
# Neutralise les deux push de regdomain FW vers cfg80211 dans mvm/nvm.c :
#   1) iwl_mvm_init_mcc()          : regulatory_set_wiphy_regd_sync()  <- le WARN reg.c
#   2) iwl_mvm_rx_chub_update_mcc(): regulatory_set_wiphy_regd()       <- meme classe de bug
#
# Le FW continue de recevoir son MCC (iwl_mvm_get_current_regdomain / MCC_SOURCE_BIOS),
# mvm->mcc_src et lar_regdom_set sont toujours renseignes ; simplement le regdomain
# renvoye par le FW n'est plus impose a cfg80211 -> wireless-regdb fait foi.
#
# Equivalent a iwlwifi-lar-off-v2-nvm.patch, mais tolerant aux decalages de lignes.
# Chaque substitution est verifiee separement : si l'une ne trouve plus sa cible
# (code amont modifie), le script echoue au lieu de se declarer "deja patche".
#
# A lancer depuis drivers/net/wireless/intel/iwlwifi :
#   bash patch-nvm-v2.sh
set -euo pipefail

F=mvm/nvm.c
[ -f "$F" ] || { echo "ERREUR: lance-moi depuis drivers/net/wireless/intel/iwlwifi" >&2; exit 1; }

M1='PATCH-LAR(nvm): regd FW non pousse a cfg80211'
M2='PATCH-LAR(nvm): regd FW ignore'
T1='regulatory_set_wiphy_regd_sync(mvm->hw->wiphy, regd);'
T2='regulatory_set_wiphy_regd(mvm->hw->wiphy, regd);'

[ -e "$F.orig-lar" ] || cp "$F" "$F.orig-lar"

# $1 = marqueur, $2 = cible (chaine fixe), $3 = expression perl de remplacement
apply_step() {
	local marker=$1 target=$2 expr=$3
	if grep -qF "$marker" "$F"; then
		echo "deja applique : $marker"
		return 0
	fi
	if [ "$(grep -cF "$target" "$F")" != 1 ]; then
		echo "ERREUR: cible attendue 1 fois dans $F, trouvee $(grep -cF "$target" "$F") fois : $target" >&2
		echo "        le code amont a change : adapte le patch a la main." >&2
		exit 1
	fi
	perl -pi -e "$expr" "$F"
	grep -qF "$marker" "$F" || { echo "ERREUR: substitution sans effet : $marker" >&2; exit 1; }
	echo "applique      : $marker"
}

apply_step "$M1" "$T1" 's{^([ \t]*)retval = regulatory_set_wiphy_regd_sync\(mvm->hw->wiphy, regd\);}{$1retval = 0; /* PATCH-LAR(nvm): regd FW non pousse a cfg80211 */}'
apply_step "$M2" "$T2" 's{^([ \t]*)regulatory_set_wiphy_regd\(mvm->hw->wiphy, regd\);}{$1/* PATCH-LAR(nvm): regd FW ignore */}'

echo "--- marqueurs:"
grep -n 'PATCH-LAR(nvm)' "$F"

LEFT=$(grep -c 'regulatory_set_wiphy_regd' "$F" || true)
echo "--- occurrences restantes de regulatory_set_wiphy_regd dans $F (doit etre 0): $LEFT"
[ "$LEFT" = 0 ] || { echo "ERREUR: il reste des appels a cfg80211 dans $F" >&2; exit 1; }

echo "--- fin de iwl_mvm_init_mcc():"
sed -n '/^int iwl_mvm_init_mcc/,/^}/p' "$F" | tail -6
echo "--- sauvegarde d'origine: $F.orig-lar"
