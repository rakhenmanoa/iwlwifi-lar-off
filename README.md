# iwlwifi LAR off — AP 5 GHz sur Intel AX1650x sous Manjaro (FR)

Patch hors arbre pour `iwlwifi`/`iwlmvm` : il empêche le firmware Intel d'imposer son
propre domaine réglementaire à cfg80211, afin que **wireless-regdb** (`country FR`) fasse
foi. Objectif concret : monter un AP 5 GHz avec `hostapd` sur une carte AX1650x, et pouvoir
garder la connexion STA (mode « AP + STA » simultanés) sur la même radio.

Testé sur : Manjaro, noyau `linux74`, Intel Killer AX1650x (`iwlwifi`, PCI `0000:09:00.0`,
firmware `cc-a0-77.ucode`), regdomain `country FR: DFS-ETSI`.

---

## 1. Le problème

Les cartes Intel AX200/AX201/AX210/AX1650 utilisent **LAR** (*Location Aware Regulatory*) :
au démarrage, le firmware lit son MCC (OTP/NVM ou hint BIOS) et pousse le domaine
réglementaire correspondant dans cfg80211. Le wiphy devient `self-managed` : cfg80211
n'applique plus la base réglementaire du système pour ce phy, mais celle du firmware.

Conséquences observées :

- `iw reg get` affiche un bloc par `phy#N` avec le domaine du FW, et plus le domaine pays ;
- `hostapd` refuse les canaux 5 GHz (`Frequency 5260 (secondary) not allowed for AP mode,
  flags: 0x50979 RADAR`) ou sort en `AP-DISABLED` ;
- un `WARN` dans `net/wireless/reg.c` (`regulatory_set_wiphy_regd_sync`) apparaît au chargement.

## 2. Ce que font les patchs

Deux patchs indépendants, **à appliquer tous les deux** :

| Fichier | Cible | Effet |
|---|---|---|
| `iwlwifi-lar-off-7.4rc3.patch` | `mvm/mac80211.c`, `mvm/ops.c` | `iwl_mvm_update_changed_regdom()` devient vide ; plus de `REGULATORY_WIPHY_SELF_MANAGED` (les cartes sans LAR gardent leur `CUSTOM_REG`/`DISABLE_BEACON_HINTS` d'origine) ; plus de self-managed ni d'`iwl_mvm_init_mcc()` au démarrage. |
| `iwlwifi-lar-off-v2-nvm.patch` (ou `patch-nvm-v2.sh`) | `mvm/nvm.c` | Les deux `regulatory_set_wiphy_regd*()` — init MCC synchrone et mise à jour CHUB — ne poussent plus rien vers cfg80211. |

Ce qui **reste** intact : le firmware reçoit toujours son MCC, `mvm->mcc_src` et
`lar_regdom_set` sont toujours renseignés, la SAR/le WGDS sont toujours lus. On ne
désactive que la propagation du domaine FW vers la pile réseau.

**Limites** (vérifiées sur les sources Linux 7.4-rc5) :

- le LAR n'est pas coupé *dans le firmware* : il peut encore refuser d'émettre sur un canal que
  cfg80211 autorise. Le patch aligne le pilote sur `wireless-regdb`, il ne déverrouille rien ;
- seul `iwlmvm` est patché. `iwlmld` (cartes récentes, `mld/mcc.c`) ne l'est pas ;
- au réveil d'une veille WoWLAN, `iwl_mvm_init_fw_regd()` renvoie `-ENOENT` (wiphy non
  self-managed) : le pilote journalise `Failed to initialize D3 LAR information`. C'est sans
  conséquence, la reprise continue.

Ce qui change : c'est `wireless-regdb` qui décide, donc `iw reg set FR` (ou l'option module
`ieee80211_regdom=FR`) est réellement appliqué — y compris les canaux DFS autorisés en AP.

> Ce patch n'ajoute aucun canal non autorisé et ne contourne pas le DFS : il aligne
> simplement le pilote sur la réglementation du pays choisi.

## 3. Prérequis

```bash
sudo pacman -S --needed base-devel bc libelf linux74-headers wireless-regdb iw hostapd dnsmasq
```

Adapte `linux74-headers` au paquet noyau réellement installé (`pacman -Q | grep '^linux'`).
`wireless-regdb` est indispensable : sans `/lib/firmware/regulatory.db`, cfg80211 reste en
`world` et aucun canal DFS n'est disponible, patch ou pas.

## 4. Récupérer les sources du bon noyau

Les `.ko` doivent être compilés avec **exactement** la version qui tourne (`uname -r`).

```bash
KREL=$(uname -r); KREL=${KREL%%-*}
mkdir -p ~/iwl-build && cd ~/iwl-build
# version finale : cdn.kernel.org ; pour une -rcN, prendre le snapshot git correspondant
# (ex. https://git.kernel.org/torvalds/t/linux-$KREL.tar.gz) et adapter la ligne ci-dessous
curl -LO https://cdn.kernel.org/pub/linux/kernel/v${KREL%%.*}.x/linux-$KREL.tar.xz
tar xf linux-$KREL.tar.xz
rm -rf iwlwifi && cp -r linux-$KREL/drivers/net/wireless/intel/iwlwifi iwlwifi
cd iwlwifi
```

## 5. Patcher

```bash
patch -p1 --dry-run < /chemin/iwlwifi-lar-off-7.4rc3.patch   # doit lister mvm/mac80211.c et mvm/ops.c
patch -p1           < /chemin/iwlwifi-lar-off-7.4rc3.patch
bash /chemin/patch-nvm-v2.sh
# attendu : 2 marqueurs "PATCH-LAR(nvm)" et 0 occurrence restante de regulatory_set_wiphy_regd
```

Le patch 0001 est régénéré contre Linux 7.4-rc5 (`patch` tolère les décalages de lignes).
`patch-nvm-v2.sh` fait la même chose que `iwlwifi-lar-off-v2-nvm.patch` en version
idempotente (elle sauvegarde `mvm/nvm.c.orig-lar`). Chaque substitution est vérifiée
séparément : si le code amont a changé, le script **échoue** au lieu de dire « déjà appliqué ». Les marqueurs `PATCH-LAR` dans
`mvm/mac80211.c`, `mvm/ops.c` et `mvm/nvm.c` sont vérifiés par le script de compilation, qui
contrôle aussi le `vermagic` des `.ko` produits. Pour vérifier que les sources correspondent au
noyau courant, écris leur version dans `~/iwl-build/.kernel-version` (ex. `7.4.0-rc4`).

## 6. Compiler et installer

```bash
SRC=~/iwl-build/iwlwifi bash /chemin/build-iwlwifi-manjaro.sh install
```

Le script compile contre les headers du noyau courant puis installe les `.ko` dans
`/usr/lib/modules/$(uname -r)/updates/`, lance `depmod -a` et recharge les modules.

À la main, c'est équivalent — **il suffit de déposer les `.ko`**, le patch est entièrement
contenu dans les modules compilés :

```bash
KVER=$(uname -r); MODDIR=/usr/lib/modules/$KVER/updates
modinfo -F vermagic ~/iwl-build/iwlwifi/iwlwifi.ko     # doit finir par $KVER
while IFS= read -r ko; do sudo install -D -m644 "$ko" "$MODDIR/$(basename "$ko")"; done \
  < <(find ~/iwl-build/iwlwifi -name '*.ko')
sudo depmod -a "$KVER"
sudo modprobe -r iwlmld iwlmvm iwlwifi; sudo modprobe iwlmvm
```

Règles :

- copier le **jeu complet** (`iwlwifi.ko` + `mvm/iwlmvm.ko`, et `mld/iwlmld.ko` s'il a été
  produit) : jamais un module patché avec un module stock ;
- si `lsinitcpio /boot/initramfs-$KVER.img | grep -i iwlwifi` renvoie quelque chose, il faut
  `sudo mkinitcpio -P`, sinon la version de l'initrd gagne sur `updates/`.

## 7. Regdomain FR au démarrage

```bash
# a) au chargement de cfg80211 (pris en compte dès l'initrd)
echo 'options cfg80211 ieee80211_regdom=FR' | sudo tee /etc/modprobe.d/99-regdom-fr.conf
```

Si `cfg80211` est compilé en dur (`zgrep CONFIG_CFG80211= /proc/config.gz` → `y`), utiliser
la ligne de commande noyau à la place : `cfg80211.ieee80211_regdom=FR` dans
`GRUB_CMDLINE_LINUX_DEFAULT`, puis `sudo update-grub`.

```bash
# b) filet de sécurité, si un country IE d'AP étranger ou wpa_supplicant a rétréci le domaine
sudo tee /etc/systemd/system/regdom-fr.service >/dev/null <<'EOF'
[Unit]
Description=Force le regdomain Wi-Fi FR
After=NetworkManager.service
[Service]
Type=oneshot
ExecStart=/usr/bin/iw reg set FR
[Install]
WantedBy=multi-user.target
EOF
sudo systemctl enable --now regdom-fr.service
```

## 8. Vérifier

```bash
modinfo -F srcversion iwlwifi ; modinfo -F srcversion iwlmvm   # patch : 2339E7C5A08D39A222DB9FE
modinfo -n iwlwifi                       # doit pointer .../updates/iwlwifi.ko
iw reg get | head -3                     # country FR: DFS-ETSI
iw reg get | grep -i self-managed        # doit ne rien renvoyer
iw list | sed -n '/Frequencies/,/^$/p'    # canaux AP attendus, dont 36-48 et les DFS
```

`iw reg get` ne doit plus afficher de domaine propre par `phy#N` : c'est la signature que le
patch est actif.

## 9. AP + STA simultanés — `dual-ap-sta.sh`

Contrainte iwlwifi/AX200 : `#channels <= 1` — l'AP doit être sur **le même canal** que la
connexion STA en cours pour que les deux restent associés. Le script lit le canal de
l'uplink et génère la conf hostapd en conséquence (20/40/80 MHz, `ht_capab`, `seg0`).

```bash
sudo bash dual-ap-sta.sh [uplink] [ssid] [passphrase]   # défauts : wlp9s0 test-lar-off
sudo bash dual-ap-sta.sh --down [uplink]                # même uplink qu'au lancement
# passphrase absente (ou variable AP_PSK) : un mot de passe aléatoire est généré et affiché
```

Il crée `ap0` (`iw phy ... interface add ap0 type __ap`), le marque `unmanaged` dans
NetworkManager, écrit `/etc/hostapd/hostapd-dual.conf`, pose `10.10.10.1/24` + dnsmasq
(`/run/dnsmasq-ap0.pid`) et le NAT vers l'uplink, puis lance `hostapd -d`.

- Ne jamais arrêter/redémarrer NetworkManager : il porte le `wpa_supplicant` de l'uplink.
- Ne pas faire `nmcli radio wifi off` : rfkill soft-block, et l'AP tombe avec la STA.
- Démonter : Ctrl-C (démontage automatique) ou, depuis un autre terminal,
  `sudo bash dual-ap-sta.sh --down <uplink>` (arrête hostapd/dnsmasq, supprime `ap0` et les règles
  iptables, restaure `ip_forward`, retire le fichier `unmanaged`).
- La conf hostapd (qui contient la passphrase) et le log sont en mode 600.
- Largeur/offset : l'AP reprend la largeur de l'uplink ; `[HT40+]`/`[HT40-]` et `seg0` sont
  calculés à partir du canal (36→+, 40→−, 149→+, 153→− …) et du centre 80 MHz
  (`(centre−5000)/5`).

Débits mesurés dans cette configuration (80 MHz, canal 36, client ath11k QCNFA765) :
297 Mbit/s client→PC, 576 Mbit/s PC→client, STA à `866.7 Mbit/s VHT-MCS9 80 MHz NSS2`,
`signal avg -47 dBm`.

## 10. 160 MHz : impossible en France sur cette carte

Résultat du test, à garder en tête avant de retenter :

- En France, la seule allocation 160 MHz est **5470–5725 MHz**, entièrement DFS → CAC
  obligatoire avant émission.
- hostapd accepte le canal si `ieee80211h=1` **et** `ieee80211d=1` (+ `country_code=FR`)
  sont présents, sinon : `Frequency 5260 (secondary) not allowed for AP mode, flags: … RADAR`.
  Ensuite : `DFS start CAC on 5180 MHz`, `width=2, seg0=50, cac_time=60s`.
- Puis `nl80211: Failed to start radar detection: -2 (No such file or directory)` et
  `AP-DISABLED`.

La cause n'est pas une erreur de configuration : `ieee80211_start_radar_detection()` passe
par `ieee80211_link_use_channel()`, qui échoue dans `ieee80211_check_combinations()` parce
que `iwl_mvm_iface_combinations[]` n'annonce aucun `radar_detect_widths` (le firmware ne
sait pas faire de détection radar en AP). L'erreur remonte masquée en `-ENOENT` par
`ieee80211_try_nan_chan_evacuation()` — d'où le « No such file or directory » trompeur.

Conséquence : **aucun canal DFS n'est utilisable en AP** avec iwlwifi, donc pas de 160 MHz
en FR, et pas de 80 MHz sur 52-64 / 100-144 non plus. Ne pas patcher `radar_detect_widths`
pour forcer le DFS : émettre sans CAC est non conforme, et le firmware n'a pas la détection
radar de toute façon.

Optimum retenu sur cette machine : **80 MHz, canal 36, 23 dBm, sans CAC**. Pour du 160 MHz,
il faut une radio dont le pilote annonce la détection radar jusqu'à 160 MHz (ath11k/ath12k,
mt7915/mt7996).

### Et dans un autre pays ?

Les blocs 160 MHz sont par construction au nombre de trois : 5170–5330 (centre idx 50),
5490–5650 (idx 114) et 5735–5895 (idx 163). Le 5 GHz non-DFS mondial se limite à
5150–5250 et 5725–5850 : un bloc 160 n'échappe donc au DFS que si le pays autorise
5250–5330 ou 5470–5725 sans DFS.

Analyse de `db.txt` (wireless-regdb courant, 183 pays) : seules 5 règles accordent `@160`
sans drapeau DFS.

| Pays | Plage @160 non-DFS | Puissance | Bloc utilisable |
|---|---|---|---|
| `PA` Panama | 5470–5725 | 30 | 5490–5650, primaire 100, centre 114 |
| `GT` Guatemala | 5470–5725 (NO-OUTDOOR) | 250 mW | idem |
| `ID` Indonésie | 5150–5350 (NO-OUTDOOR) | 200 mW | 5170–5330, primaire 36, centre 50 |
| `RU` Russie | 5150–5350 et 5650–5850 | 100 / 200 mW | idem, ou 5735–5850 partiel |

Avec un de ces domaines il n'y a pas de CAC : `params->radar_detect` vaut 0, la condition
`params->radar_detect != (c->radar_detect_widths & params->radar_detect)` devient `0 != 0`,
et l'appel qui échouait en `-ENOENT` passe. C'est le seul cas où le patch LAR + un
`country_code` étranger débloquent le 160 en AP.

Trois réserves :

1. **Inutilisable légalement depuis la France** : émettre sur 5470–5725 sans CAC, ou sur
   5150–5350 aux limites indonésiennes, sort du domaine autorisé, et les beacons
   annonceraient un country IE `PA`/`GT`/`ID`. Le patch ne change rien à cela.
2. **Le firmware n'est pas garanti capable de 160 en AP** : `hw vht capab` n'a pas le bit
   VHT160, seul le HE (`ieee80211ax=1`, `he_oper_chwidth=2`) peut porter la largeur.
   hostapd l'accepte (il est allé jusqu'au CAC) mais la partie 160 n'a jamais été
   franchie.
3. La base analysée est le `db.txt` courant du dépôt ; la version du paquet
   `wireless-regdb` installé peut différer (règles RU et PA modifiées plusieurs fois).

Test qui tranche (AP seul, quelques secondes) : `iw reg set PA`, conf hostapd avec
`country_code=PA`, `channel=100`, `ieee80211ax=1`, `he_oper_chwidth=2`,
`he_oper_centr_freq_seg0_idx=114`, **sans** `ieee80211h`/`ieee80211d`. Soit `AP-ENABLED`
(le 160 n'était bloqué que par le CAC), soit `Could not set channel for kernel driver` /
`-EINVAL` (le FW ne sait pas faire d'AP 160, définitif quel que soit le pays).

## 11. Erreurs connues

| Message | Cause / solution |
|---|---|
| `Frequency 5260 … not allowed for AP mode, flags: … RADAR` | ajouter `ieee80211h=1` + `ieee80211d=1` + `country_code=FR` |
| `80/80+80 MHz: no second channel offset` | hostapd exige `ht_capab=[HT40±]` et `vht_oper_centr_freq_seg0_idx` |
| `Failed to start radar detection: -2` | DFS impossible en AP avec iwlwifi (voir §10) |
| `RTNETLINK answers: Device or resource busy` sur `ap0` | interface non `unmanaged` dans NetworkManager |
| `rfkill` : `Soft blocked: yes` | `nmcli radio wifi on` puis `rfkill unblock wlan` |
| `version magic … should be …` | `.ko` compilé pour un autre `uname -r` → recompiler |
| `iw reg get` reste en `world` | `wireless-regdb` absent (`/lib/firmware/regulatory.db`) |
| `WARN … regulatory_set_wiphy_regd_sync` | patch 0002 non appliqué |

## 12. Imposer le pays au firmware — patch 0003 (`lar_mcc`)

**Constat (testé à Madagascar, Linux 7.4-rc4, AX1650x, `cc-a0-77`)** : avec les patchs 0001/0002,
cfg80211 suit `wireless-regdb`, mais le **firmware garde sa propre table** pour le pays qu'il
détecte. Ici `iw reg get` (modules stock) donnait `phy#N (self-managed) country MG` avec **tous
les canaux 5 GHz en `PASSIVE-SCAN`** et seul le 2,4 GHz émettant. Conséquences :

- modules stock : hostapd abandonne sur 5 GHz (canal passif) ;
- modules patchés : `Beacon set failed: -5` et, dans `dmesg`, `FW error in SYNC CMD
  LINK_CONFIG_CMD` puis `Device error - SW reset` (le firmware plante), sur 5 GHz, quel que
  soit le domaine cfg80211 (`FR`, `PA`) ou la largeur (80/160 MHz) ;
- un AP en **2,4 GHz** démarre normalement (`AP-ENABLED`, canal 1).

Le firmware ne reçoit jamais de pays de la part du pilote (il ne demande que `"ZZ"` = « pays
actuel »). Le patch 0003 ajoute un paramètre de module qui lui envoie un MCC explicite, par le
même chemin que le MCC fourni par le BIOS :

```bash
cd ~/iwl-build/iwlwifi
patch -p1 --dry-run < /chemin/iwlwifi-lar-off-v3-mcc.patch
patch -p1           < /chemin/iwlwifi-lar-off-v3-mcc.patch
```

```bash
# compiler/installer comme au §6, puis choisir le pays :
echo 'options iwlmvm lar_mcc=FR' | sudo tee /etc/modprobe.d/98-iwlmvm-mcc.conf
sudo modprobe -r iwlmld iwlmvm iwlwifi; sudo modprobe iwlmvm
sudo dmesg | grep 'LAR:'            # attendu : "LAR: MCC impose au firmware : FR"
```

Sans le paramètre, le comportement est inchangé. Un code invalide ou refusé par le firmware est
journalisé et **n'est jamais fatal** (le regdomain précédent est conservé).

> **Responsabilité.** Ce paramètre fait appliquer au firmware les règles d'un autre pays que
> celui où la carte émet. Il ne rend pas légal ce qui ne l'est pas là où tu es : vérifie la
> réglementation locale (puissance, bandes, usage intérieur). Pour `FR` : 5150-5250 MHz en
> intérieur uniquement ; les canaux DFS restent inutilisables en AP car le firmware n'a pas de
> détection radar (§10) ; ne force pas ces canaux.

**Résultat du test (AX1650x, firmware `cc-a0-77`, à Madagascar) : échec.** Le patch 0004
(`iwlwifi-lar-off-v4-diag.patch`) journalise la réponse brute du firmware :

```
LAR: pays courant du firmware avant demande : 00
LAR: reponse brute FW : status=4 mcc=0x3030 source=7 canaux=51 cap=0x0000003f
LAR: MCC demande FR (source 0) -> le firmware repond 00
```

`status=4` = `MCC_RESP_ILLEGAL` : le firmware **refuse** le pays demandé et retombe sur le
domaine monde `00` (`source=7` = `MCC_SOURCE_DEFAULT`), où le 5 GHz reste passif. Même
résultat avec `lar_mcc_src=2` (BIOS), `9` (API) et `0`. Le choix du pays reste donc sous le
contrôle du firmware : le pilote ne peut pas l'imposer.

Conclusion pour ce matériel, hors d'un pays où le firmware autorise l'émission 5 GHz :
**AP 2,4 GHz uniquement**. Pour un AP 5 GHz, utiliser une radio dont le pays détecté autorise
l'émission, ou faire corriger la règle à la source (Intel / `wireless-regdb`) si la
réglementation locale l'autorise. Ce dépôt ne cherche pas à contourner le firmware.

## 13. Mise à jour du noyau

`uname -r` change → `/usr/lib/modules/<nouveau>/updates/` est vide et le `iwlwifi` stock
revient : refaire §4 à §8 (et le patch 0003 si utilisé). Le regdomain, lui, persiste (`/etc/modprobe.d` et l'unité systemd).

## 14. Retour arrière

```bash
KVER=$(uname -r)
sudo rm -f /usr/lib/modules/$KVER/updates/{iwlwifi,iwlmvm,iwlmld}.ko
sudo depmod -a $KVER
sudo mkinitcpio -P          # si iwlwifi était dans l'initramfs
sudo modprobe -r iwlmld iwlmvm iwlwifi; sudo modprobe iwlmvm
```

## Fichiers

```
iwlwifi-lar-off-7.4rc3.patch    patch 0001 — mac80211.c + ops.c (fin du self-managed)
iwlwifi-lar-off-v2-nvm.patch    patch 0002 — nvm.c (fin des push de regd FW)
patch-nvm-v2.sh                 application idempotente et vérifiée du patch 0002
iwlwifi-lar-off-v3-mcc.patch    patch 0003 — paramètre lar_mcc=XX (demande de pays au firmware ; refusée ici)
iwlwifi-lar-off-v4-diag.patch   patch 0004 — diagnostic : réponse brute du firmware au MCC
build-iwlwifi-manjaro.sh        compilation hors arbre + installation dans updates/
dual-ap-sta.sh                  AP + STA simultanés (même canal que l'uplink) + NAT
```
