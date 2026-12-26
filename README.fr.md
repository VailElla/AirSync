<p align="center">
  <a href="./README.md">English</a> &nbsp;·&nbsp; <a href="./README.zh-CN.md">简体中文</a> &nbsp;·&nbsp; <a href="./README.zh-TW.md">繁體中文</a> &nbsp;·&nbsp; <a href="./README.ja.md">日本語</a> &nbsp;·&nbsp; <a href="./README.ko.md">한국어</a><br>
  <a href="./README.es.md">Español</a> &nbsp;·&nbsp; <strong>Français</strong> &nbsp;·&nbsp; <a href="./README.de.md">Deutsch</a> &nbsp;·&nbsp; <a href="./README.ru.md">Русский</a> &nbsp;·&nbsp; <a href="./README.pt-BR.md">Português</a>
</p>

[![AirSync for Mac and HomePod](docs/images/airsync.jpg)](https://github.com/VailElla/AirSync/releases/tag/v1.3.0)

# AirSync

Jouez la même chanson à travers **vos haut-parleurs Mac et HomePod ensemble**. AirSync se trouve dans la barre de menu macOS et utilise votre connexion AirPlay existante. Ajustez les deux haut-parleurs avec les touches de volume, ou baissez uniquement celui qui se trouve le plus près de vous.

**[Télécharger pour Mac](https://github.com/VailElla/AirSync/releases/download/v1.3.0/AirSync-1.3.0-macOS-universal.zip)** · [démon de 24 secondes en chinois (MP4)](https://github.com/VailElla/AirSync/releases/download/v1.3.0/AirSync-24s-zh-CN.mp4) · [Notes de sortie et checksum](https://github.com/VailElla/AirSync/releases/tag/v1.3.0) · [Construire à partir du code source](#construction-et-installation)

[![macOS](https://img.shields.io/badge/macOS-15%2B-blue.svg)](#exigences)
[![Swift](https://img.shields.io/badge/Swift-6.0%2B-orange.svg)](#construction-et-installation)
[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)

## Première lecture

1. Dézipplez le téléchargement, déplacez **AirSync** dans Applications et ouvrez-le. Cherchez l’icône ordinateur portable et haut-parleur dans la barre de menu de votre Mac.
2. Sélectionnez votre HomePod dans **Centre de contrôle → Son**. Par défaut, AirSync démarre lorsque vous passez à AirPlay. Vous pouvez également choisir **Synchronisation** dans la barre de menu. Autorisez l’enregistrement audio système lorsque cela est demandé.
3. Choisissez **Synchrone** pour contrôler les deux haut-parleurs avec les touches de volume, ou **Indépendante** pour ajuster chaque haut-parleur indépendamment.

Si les battements sonnent légèrement écartés, pausez la musique et le vidéo, puis choisissez **Calibrer le micro**. La lecture normale laisse le micro désactivé. AirSync retarde la lecture locale pour qu’elle corresponde à AirPlay, de sorte que la latence propre à AirPlay reste inchangée.

> Le téléchargement universel prend en charge Apple Silicon et les Mac Intel. Il est signé ad hoc et n’a pas été notarié par Apple. macOS peut le bloquer. Vous pouvez également compiler depuis le code source ci-dessous. La démo utilise des contrôles animés et des formes d’onde. Consultez le [résumé de validation](#résumé-de-validation) pour le statut des tests de dispositif physique.

## Caractéristiques clés

- **Lecture automatique et multiples sorties (barre de menu)**
  - **Synchronisation automatique lorsque AirPlay est par défaut** est activée par défaut. AirSync vérifie la sortie multimédia par défaut au démarrage et lorsqu’elle change. Arrêter manuellement supprime le redémarrage automatique pour cette connexion. Sélectionnez à nouveau AirPlay ou faites défiler le commutateur pour la réarmer. Activez le démarrage au démarrage de l’utilisation pour garder l’écouteur disponible.
  - Dans **Synchroniser vers**, cochez toute combinaison de haut-parleurs compatibles et de sorties filaires, USB ou Bluetooth. Supprimez tout pour ne garder que AirPlay. Les choix sont mémorisés par l’UID du dispositif. Les dispositifs déconnectés restent cochés jusqu’à ce que vous les supprimiez. La latence Bluetooth peut varier selon le profil.
  - Les deux modes P1 prennent en charge plusieurs sorties. Chaque sortie active dispose de ses propres curseurs de volume et de retard. Ajustez le retard en pas de 0,5 ms. **Auto** calcule uniquement le retard de cet appareil et efface son trim et sa calibration sauvegardée. Sélectionnez uniquement une sortie locale pour la calibration du microphone ou P2.
  - Le filtre à côté de **Sync to** affiche les appareils virtuels et agrégés. Les appareils sélectionnés restent visibles. Passez le curseur sur les titres de section pour obtenir de l’aide. Développez **Diagnostics** pour les options de routage, les statistiques en direct et les journaux.
  - D’autres récepteurs AirPlay déclenchent également une lecture automatique. Les routes non identifiées utilisent les paramètres de retard uniquement pour la session et laissent les profils HomePod nommés inchangés.

- **Lecture double alignée temporellement acoustiquement (`P1-B` / `P1-A` / `P2`)**
  - Maintient le HomePod sur le chemin d’émission natif d’Apple ; la configuration historique macOS 27.2 indiquait un moteur en temps réel tamponné à 48 kHz (`128f` / `2.67 ms`).
  - Relie l’audio aux haut-parleurs Mac via un **Tap de processus Core Audio spécifique au dispositif HomePod** (`stream = 0`, excluant le PID propre) afin d’éviter de dupliquer les alertes système provenant d’autres sorties.
  - Un tampon annulaire SPSC non bloquant, des réservations de callback protégées, un contrôle PI lent et un ASRC Hermite cubique compensent le dérive du chronomètre indépendante. Les preuves simulées et physiques actuelles disposent de portes d’acceptation distinctes.
  - Suivre automatiquement les décalages adaptatifs de `kAudioStreamPropertyLatency` de macOS 27.2 (`15,600f ↔ 17,760f`) avec des crossfade en raised-cosine sans clic.
- **Contrôle synchronisé et indépendant du volume système**
  - Pendant la synchronisation, le contrôle Master et le mute master désactivent AirPlay et toutes les sorties locales actives. Chaque sortie dispose également de contrôles individuels. **Match** réglage les sorties réglables sur le volume AirPlay.
  - En mode **Synced**, les touches de volume système ajustent les sorties actives ensemble tout en préservant leurs niveaux relatifs. En mode **Separate**, les touches de volume ajustent uniquement la sortie par défaut.
- **Trois modes d’écoute sur une seule connexion AirPlay**
  - Après avoir connecté un HomePod, choisissez **Mac Only**, **Sync** ou **HomePod**. Mac Only confirme le désactivateur audio du matériel sur HomePod et contourne le retard d’alignement. P1-B conserve son tampon annulaire d’environ 25 ms ainsi que la latence normale du dispositif. Le mode HomePod arrête le pont local et rétablit le désactivateur audio précédent, tandis que la même route reste active.
  - Start Sync suit, en un clic, une sortie AirPlay d’un système déjà connecté. AirSync lit optionnellement le contexte audio système AVFoundation non documenté pour correspondre un ID récepteur physique à Bonjour. Lorsque cette requête n’est pas disponible et que HAL ne renvoie que « AirPlay », il démarre avec un retard HAL automatique. La calibration acoustique et le réglage sur une connexion non identifiée s’appliquent uniquement à cette session. Les profils de périphériques nommés sont conservés séparément.
  - **Déconnecter HomePod** ramène la sortie système aux haut-parleurs locaux sélectionnés.
- **Calibration acoustique de micro en un clic optionnelle**
  - Pause musique et vidéo avant la calibration. AirSync vérifie l’entrée sélectionnée pour lecture avant d’ouvrir le microphone. Si l’un des haut-parleurs indique un volume inférieur à 10 %, il identifie le haut-parleur à régler. Pendant la mesure, il vérifie la lecture supplémentaire entre les chirps et le signal supplémentaire que le chirp ne peut pas absorber. Des mesures répétées du microphone faibles vous incitent à augmenter légèrement le haut-parleur moins bruyant ou à rapprocher le microphone. Une mesure rejetée conserve votre délai précédent.
  - Sur demande, AirSync joue deux petits chuchotements silencieux à chacun des trois offsets de retard vérifiés (+75, +125 et +170 ms). Il réessaye un groupe une fois si les arrivées répétées sont contradictoires ou manquantes, et sauvegarde une correction uniquement lorsque les résultats identifient un retard cohérent. Si les arrivées parallèles correspondent aux trois offsets avec le même interlocuteur en premier, AirSync peut inverser l’ordre d’arrivée à un quatrième offset réalisable et répéter la mesure pour distinguer le son direct d’une réflexion ultérieure. Le microphone se ferme après la mesure. La calibration et le réglage manuel sont spécifiés pour le HomePod physique ; les UIDs, le mode et le format audio de l’appareil expirent après 30 jours, et sont invalidés en cas de déconnexion, de veille ou de changement de format. Les valeurs globales legacy inconnues ne sont pas réutilisées.
  - Les diagnostics de la barre de menu sont ajoutés à `~/Library/Logs/AirSync/AirSync-YYYY-MM-DD.log` en utilisant la date, l’heure locale et l’offset UTC du Mac. Les diagnostics de calibration contiennent des horodatages et des statistiques de signal. Les échantillons microphone restent en mémoire.
  - **Auto HAL** vérifie les sorties actuelles et réinitialise l’offset acoustique sauvegardé et le réglage manuel lorsque l’alignement résultant est pris en charge.
- **Détection automatique de la langue du système (i18n)**
  - Détecte automatiquement la langue du système macOS dans **English**, **Simplified Chinese**, **Traditional Chinese**, **Japanese** et **Korean** (y compris les dialogues de permission TCC du système macOS localisés via `.lproj/InfoPlist.strings`), avec un changement de langue intégré à l’application (`Follow System` par défaut).

---

## Aperçu de l'architecture

AirSync utilise un Core Audio Process Tap pour la lecture locale. macOS gère AirPlay. Il n’y a pas de pilote audio virtuel à installer, et la System Integrity Protection reste activée.

```text
                        macOS System Audio
                                │
                 ┌──────────────┴──────────────┐
                 │ (untouched Default Output)  │ (HomePod device-scoped tap,
                 ▼                              │  stream=0, excluding own PID)
    Apple Native HomePod Path                  ▼
  (48 kHz, 128f, macOS 27.2          AirSync Local Bridge (P1)
   buffered realtime engine)         ├─ P1-B (Default): Tap-only -> Lock-Free SPSC Ring
                 │                   │     + Seqlock Timestamp Fill + Slow PI + Cubic ASRC
                 │                   │     + FractionalDelayLine + GainSmoother
                 │                   └─ P1-A: Single-Aggregate (HAL drift)
                 │                         + FractionalDelayLine + GainSmoother
                 ▼                             ▼
              HomePod                 MacBook Pro Speakers
                 └──── Acoustic Time Alignment ────┘
```

La route de fallback **P2** (`--mode p2`, tap silencieux + agrégat `BuiltIn + AirPlay` non empilé) est également incluse pour les environnements où le chemin local est plus lent que HomePod (`L_local > L_homepod`), où P1 ne peut pas physiquement appliquer un retard négatif.

---

## Exigences

- **macOS 15.0+** (mesures historiques sur appareils utilisant macOS 27.2 Build `26B118`, Apple Silicon M4 Pro ; voir le résumé de validation ci-dessous)
- **Xcode 16+ / Swift 6.0+** uniquement pour les builds source
- **HomePod / HomePod mini** sur la même couche Wi-Fi
- **Permissions macOS** (demandées de manière transparente via les invites standard de macOS — AirSync ne contourne jamais TCC) :
  - **Enregistrement audio système** *(requis pour la synchronisation à double sortie)* : capture l’audio système local pour le bridge Mac.
  - **Réseau local** : découvre les identités HomePod via Bonjour `_airplay._tcp`.
  - Pour une sortie AirPlay générique, vérifiez le récepteur réel dans le centre de contrôle et passez explicitement `--confirm-current-homepod` à la CLI en direct ou au driver soak.
  - **Microphone** *(optionnel)* : utilisé strictement lors des commandes **Calibrage du micro** explicites ou de test acoustique, et jamais lors de la lecture normale. Les invites de permission peuvent prolonger le temps de calibration.

---

## Construction et installation

```bash
# 1. Clone repository
git clone https://github.com/VailElla/AirSync.git
cd AirSync

# 2. Build all targets & run the full test suite (release)
swift build -c release
swift test -c release

# 3. Build & install AirSync.app into /Applications (optional: pass --sign "<Apple Development Identity>")
./tools/build-app-bundle.sh --install
open /Applications/AirSync.app
```

> **Conseil** : L’option `--sign "<Your Apple Development Identity>"` maintient les permissions TCC de macOS stables entre les reconstructions, au lieu de répeter les demandes de confirmation de manière ponctuelle.

---

## Utilisation CLI

### 1. HAL à lecture seule et sonde de référence horloge

```bash
.build/release/route-probe --outputs-only --processes
.build/release/route-probe --watch 15
```

### 2. CLI à double sortie (`airsync`)

```bash
# List physical HomePod IDs, then select the intended device explicitly
.build/release/airsync --list-homepods
export AIRSYNC_HOMEPOD_ID="AA:BB:CC:DD:EE:FF" # replace with the selected device ID

# Recommended P1-B (decoupled lock-free SPSC ring + slow PI + cubic Hermite ASRC)
.build/release/airsync --homepod-device-id "$AIRSYNC_HOMEPOD_ID" --mode p1-ring --delay-ms auto --calibrate

# Alternative P1-A (single-aggregate with HAL drift correction; software ASRC disabled)
.build/release/airsync --homepod-device-id "$AIRSYNC_HOMEPOD_ID" --mode p1-single --delay-ms auto

# Fine acoustic trim (ms), custom local gain & JSONL telemetry
.build/release/airsync --homepod-device-id "$AIRSYNC_HOMEPOD_ID" --mode p1-ring --delay-ms auto --trim-ms -0.5 --gain 0.85 --telemetry-jsonl /tmp/airsync.jsonl

# Fallback P2 (muted tap + dual-slot aggregate; supports delaying HomePod if L_local > L_homepod)
.build/release/airsync --homepod-device-id "$AIRSYNC_HOMEPOD_ID" --mode p2 --delay-ms auto

# Accelerated 60-minute DSP drift / jitter / reconnect simulation
.build/release/airsync --simulate-60m --json-out /tmp/m2-sim-60m.json
```

### 3. Calibration acoustique & outillage de trempage

```bash
# Single-device acoustic baselines
.build/release/acoustic-bench --target builtin --reps 5 --amplitude 0.25
.build/release/acoustic-bench --target airplay --reps 5 --amplitude 0.30

# Reproducible continuous real-device soak with periodic non-restarting acoustic checks
caffeinate -i python3 tools/soak-driver.py --homepod-device-id "$AIRSYNC_HOMEPOD_ID" --mode p1-ring --duration-sec 3660 \
    --probe-interval-sec 600 --calibrate \
    --out-json /tmp/soak-60m.json --telemetry-jsonl /tmp/soak-60m.jsonl
```

---

## Résumé de validation

[GitHub Actions](https://github.com/VailElla/AirSync/actions/workflows/ci.yml) enregistre les builds et les tests de régression par commit. Les mesures historiques à un seul décalage ne permettent pas d’établir le signe de l’erreur d’arrivée. L’outil actuel vérifie trois décalages.

Les preuves spécifiques à la révision et les étapes de reproduction sont conservées dans [docs/PR1_AUDIT.md](docs/PR1_AUDIT.md). Les mesures historiques du dispositif et les recherches sur l’architecture restent dans [docs/VALIDATION.md](docs/VALIDATION.md) et [docs/RESEARCH.md](docs/RESEARCH.md).

| Catégorie de preuves | Portée |
|---|---|
| `MACOS_CI` | Builds de sortie/tests, Thread Sanitizer, signature du bundle, timing de simulation interlignée ; voir le commit exact et les Actions exécutées dans le rapport de revue. |
| `SIMULATED` | Modèles d’identité/révocation de routage, tests de régression DSP sur cycle de vie et en concurrence, charges de travail de drift/jitter déterministes, cas négatifs de la porte preuve. |
| `REAL_DEVICE` | Seulement enregistrements historiques ; routage de la révision actuelle, alignement acoustique, CPU/RSS, reconnexion et sommeil/éveil restent `NOT_VERIFIED`. |

L’outil de saturation nécessite désormais une télémétrie continue et fraîche, avance les appels de rappel entrée/sortie, tous les essais demandés, des offsets de sonde confirmés à 80/120/160 ms, ainsi que des résidus signés cohérents sur les trois offsets. Chaque capture conserve jusqu’à six pics avec une séparation de 5 ms. Lorsque plusieurs trajets s’ajustent, l’outil demande une étape inversée d’une durée maximale de 80 ms, vérifie son délai rendu, et inclut les essais inversés dans la distribution des résidus. Les échos non résolus échouent la vérification. Les preuves manquantes ou échouées renvoient un statut non nul. Les résumés historiques à un offset ne peuvent remplacer cette validation.

---

## Limites connues

- **La latence de base AirPlay est inhérente à AirPlay :** AirSync aligne les haut-parleurs Mac pour correspondre à la latence tamponnée native du HomePod (`~325–370 ms` sur macOS 27.2 + HomePod 2). Idéal pour la musique et la vidéo compensant la latence, non destiné au jeu en direct ou à la surveillance en temps réel d’instruments.
- **Streams DRM FairPlay :** La lecture protégée par DRM (par ex. Apple TV+) peut entraîner un silence dû à Core Audio Process Taps, en raison de la conception de macOS.
- **HomePod en veille :** Sélectionnez-le dans le Centre de contrôle → Son.

---

## Licence

Réalisé sous la [Licence MIT](LICENSE). Tout le code source dans `Sources/` est Swift clean-room.
