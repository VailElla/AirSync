<p align="center">
  <a href="./README.md">English</a> &nbsp;·&nbsp; <a href="./README.zh-CN.md">简体中文</a> &nbsp;·&nbsp; <a href="./README.zh-TW.md">繁體中文</a> &nbsp;·&nbsp; <a href="./README.ja.md">日本語</a> &nbsp;·&nbsp; <a href="./README.ko.md">한국어</a><br>
  <a href="./README.es.md">Español</a> &nbsp;·&nbsp; <a href="./README.fr.md">Français</a> &nbsp;·&nbsp; <strong>Deutsch</strong> &nbsp;·&nbsp; <a href="./README.ru.md">Русский</a> &nbsp;·&nbsp; <a href="./README.pt-BR.md">Português</a>
</p>

[![AirSync for Mac and HomePod](docs/images/airsync.jpg)](https://github.com/VailElla/AirSync/releases/tag/v1.3.0)

# AirSync

Spielen Sie dieselbe Song auf **Ihren Mac-Lautsprechern und dem HomePod gemeinsam**. AirSync befindet sich in der macOS-Menüleiste und nutzt Ihre bestehende AirPlay-Verbindung. Stellen Sie beide Lautsprecher mit den Lautstärke-Tasten ein oder senken Sie nur denjenigen, der Ihnen am nächsten ist.

**[Download für Mac](https://github.com/VailElla/AirSync/releases/download/v1.3.0/AirSync-1.3.0-macOS-universal.zip)** · [24-sekündiges Demo in Chinesisch (MP4)](https://github.com/VailElla/AirSync/releases/download/v1.3.0/AirSync-24s-zh-CN.mp4) · [Release-Notizen und Checksums](https://github.com/VailElla/AirSync/releases/tag/v1.3.0) · [Build aus Quellcode](#build--installation)

[![macOS](https://img.shields.io/badge/macOS-15%2B-blue.svg)](#anforderungen)
[![Swift](https://img.shields.io/badge/Swift-6.0%2B-orange.svg)](#build--installation)
[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)

## Erste Wiedergabe

1. Entpacken Sie die Datei, verschieben Sie **AirSync** in „Anwendungen“ und öffnen Sie es. Suchen Sie im Menüband Ihres Mac nach dem Symbol für Laptop und Lautsprecher.
2. Wählen Sie Ihren HomePod in **Control Center → Sound**. Standardmäßig startet AirSync, wenn Sie auf AirPlay umschalten. Sie können auch **Sync** im Menüband wählen. Erlauben Sie die System-Audio-Aufnahme, wenn gefragt.
3. Wählen Sie **Synced**, um beide Lautsprecher über die Lautstärke-Tasten zu steuern, oder **Separate**, um jeden Lautsprecher unabhängig anzupassen.

Wenn die Töne leicht auseinanderklaffen, pausieren Sie Musik und Video, dann wählen Sie **Mic Calibrate**. Die normale Wiedergabe lässt das Mikrofon ausgeschaltet. AirSync verschiebt die lokale Wiedergabe, um mit AirPlay zu übereinstimmen, sodass die eigene Latenz von AirPlay erhalten bleibt.

> Die Universalversion unterstützt Apple Silicon und Intel-Macs. Sie ist ad hoc signiert und wurde von Apple nicht notarisiert. macOS kann sie blockieren. Sie können auch unten aus Quellcode aufbauen. Die Demo verwendet animierte Steuerelemente und Wellenformen. Siehe [Validation Summary](#zusammenfassung-der-validierung) für den Status der Tests an physischen Geräten.

## Schlüsselfunktionen

- **Automatische Wiedergabe und mehrere Ausgänge (Menüleiste)**
  - **Automatische Synchronisation, wenn AirPlay standardmäßig ist**, ist standardmäßig aktiviert. AirSync prüft den standardmäßigen Medienausgang beim Start und bei Änderungen. Ein manueller Stopp unterdrückt die automatische Neustartung für diese Verbindung. Wählen Sie AirPlay erneut oder schalten Sie den Schalter um, um sie neu zu aktivieren. Aktivieren Sie Start beim Login, um den Listener verfügbar zu halten.
  - In **Synchronisieren mit** wählen Sie eine beliebige Kombination aus kompatiblen Lautsprechern sowie kabelgebundenen, USB- oder Bluetooth-Ausgängen. Alle löschen, um nur AirPlay zu belassen. Die Auswahlmöglichkeiten werden durch die Geräte-UID gespeichert. Verbindungsabgebrochene Geräte bleiben markiert, bis Sie sie entfernen. Die Bluetooth-Latenz kann je nach Profil variieren.
  - Beide P1-Modi unterstützen mehrere Ausgänge. Jeder aktive Ausgang hat eigene Lautstärke- und Verzögerungsschieberegler. Verzögerung in Schritten von 0,5 ms anpassen. **Auto** berechnet nur die Verzögerung dieses Geräts neu und löscht dessen Trim und gespeicherte Kalibrierung. Wählen Sie nur einen lokalen Ausgang für die Mikrofon-Kalibrierung oder P2.
  - Der Filter neben **Sync to** zeigt virtuelle und aggregierte Geräte an. Ausgewählte Geräte bleiben sichtbar. Bewegen Sie den Mauszeiger über Abschnitttitel für Hilfe. Erweitern Sie **Diagnostics**, um Routing-Optionen, Live-Statistiken und Logs anzuzeigen.
  - Andere AirPlay-Empfänger aktivieren ebenfalls automatische Wiedergabe. Unbekannte Routen verwenden nur für die Sitzung gültige Verzögerungseinstellungen und lassen benannte HomePod-Profile unberührt.

- **Akustisch zeitlich ausgerichtetes Duale Wiedergabe (`P1-B` / `P1-A` / `P2`)**
  - Halte HomePod auf Apples nativem Ausgabepfad; die historische macOS-27.2-Konfiguration berichtete über einen 48-kHz-bufferten Echtzeitmotor (`128f` / `2.67 ms`).
  - Verbindet Audio mit Mac-Lautsprechern über einen **HomePod-gerätespezifischen Core-Audio-Process-Tap** (`stream = 0`, ohne eigene PID), um doppelte Systembenachrichtigungen aus anderen Ausgaben zu vermeiden.
  - Ein nicht-blockierender SPSC-Ring-Buffer, geschützte Callback-Reservierungen, langsame PI-Kontrolle und cubic Hermite-ASRC kompensieren den unabhängigen Clock-Drift. Aktuelle simulierte und physische Belege haben separate Annahme-Gates.
  - Verfolgt die adaptiven `kAudioStreamPropertyLatency`-Verschiebungen von macOS 27.2 automatisch mit klickfreien, erhöhten-Cosinus-Crossfades (`15,600f ↔ 17,760f`).
- **Synchronisierte & unabhängige Systemlautstärkesteuerung**
  - Während der Synchronisation stellen Master- und Master-Mute-Kontrollen AirPlay sowie alle aktiven lokalen Ausgänge stumm. Jeder Ausgang verfügt außerdem über individuelle Steuerungen. **Match** stellt die einstellbaren Ausgänge auf die AirPlay-Lautstärke.
  - Im **Synchronisierten** Modus passen die Systemlautstärke-Tasten die aktiven Ausgänge gemeinsam an, wobei ihre relativen Pegel erhalten bleiben. Im **Separaten** Modus passen die Lautstärketasten nur die Standardausgabe an.
- **Drei Hörmodi an einer AirPlay-Verbindung**
  - Nach dem Anschließen eines HomePod wählen Sie **Mac Only**, **Sync** oder **HomePod**. Mac Only bestätigt die Hardware-Mute-Funktion auf dem HomePod und überwindet die Ausrichtungsverzögerung. P1-B behält seinen etwa 25 ms Ring-Buffer sowie die normale Geräte-Latenz bei. Der HomePod-Modus stoppt den lokalen Bridge und setzt die vorherige Mute-Funktion wieder ein, während dieselbe Route noch aktiv ist.
  - Start Sync folgt einem bereits verbundenen AirPlay-Ausgangssystem mit einem Klick. AirSync liest optional den dokumentierten AVFoundation-Systemtonkontext, um ein physisches Empfänger-ID mit Bonjour abzugleichen. Wenn diese Abfrage nicht verfügbar ist und HAL nur „AirPlay“ meldet, beginnt es mit automatischem HAL-Verzögerungszeitraum. Akustische Kalibrierung und Trimmen bei einer nicht identifizierten Verbindung gelten nur für diese Sitzung. Benannte Geräteprofile werden separat behalten.
  - **Disconnect HomePod** setzt das Systemausgangssignal auf die ausgewählten lokalen Lautsprecher zurück.
- **Optionaler One-Click-Akustischer Mikrofon-Kalibrierung**
  - Pause Musik und Video vor der Kalibrierung. AirSync prüft die ausgewählte Ausgabe für Wiedergabe, bevor das Mikrofon geöffnet wird. Wenn einer der Lautsprecher einen Lautstärkewert unter 10 % meldet, nennt AirSync den Lautsprecher, der angepasst werden muss. Während der Messung prüft es auf zusätzliche Wiedergabe zwischen Chirps und auf mehr Signal als ein Chirp verarbeiten kann. Wiederholt schwache Mikrofonmessungen laden Sie dazu ein, den leiseren Lautsprecher leicht höher zu stellen oder das Mikrofon näher zu rücken. Eine abgelehnte Messung behält Ihren vorherigen Verzögerungswert bei.
  - Auf Anfrage spielt AirSync zwei leise Chirps bei jeweils drei verifizierten Verzögerungspositionen (+75, +125 und +170 ms). Es wiederholt die Messung einmal für eine Gruppe, wenn die wiederholten Ankunftszeiten nicht übereinstimmen oder fehlen, und speichert eine Korrektur nur dann, wenn die Ergebnisse eine konsistente Verzögerung identifizieren. Wenn parallele Ankunftszeiten für alle drei Positionen mit demselben Sprecher zuerst passen, kann AirSync die Ankunftsreihenfolge bei einer realisierbaren vierten Position umkehren und die Messung wiederholen, um direkten Schall von einer späteren Reflexion zu unterscheiden. Das Mikrofon schließt nach der Messung. Kalibrierung und manuelle Anpassung sind auf den physischen HomePod begrenzt; beide Geräte-UIDs, Modus und Audioformat verfallen nach 30 Tagen und werden bei Trennung, Schlafmodus oder Formatänderung ungültig. Unbekannte Legacy-Globalwerte werden nicht wiederverwendet.
  - Diagnosen der Menüleiste werden an `~/Library/Logs/AirSync/AirSync-YYYY-MM-DD.log` angehängt, wobei die lokale Datums-, Zeit- und UTC-Offset-Einstellung des Macs verwendet wird. Kalibrierungsdiagnosen enthalten Zeitangaben und Signalstatistiken. Mikrofonproben bleiben im Speicher.
  - **Auto HAL** prüft die aktuellen Ausgaben und setzt das gespeicherte akustische Offset sowie die manuelle Trim auf Null zurück, wenn die resultierende Ausrichtung unterstützt wird.
- **Automatische Erkennung der Systemsprache (i18n)**
  - Erkennt automatisch die Sprache Ihres macOS-Systems für **Englisch**, **Simplified Chinese**, **Traditional Chinese**, **Japanese** und **Korean** (einschließlich lokalisierten macOS-System-TCC-Berechtigungsdialoge über `.lproj/InfoPlist.strings`), mit einem Sprachwechsler innerhalb der App (`Follow System` als Standard).

---

## Architekturübersicht

AirSync verwendet einen Core-Audio-Process-Tap für die lokale Wiedergabe. macOS handhabt AirPlay. Es gibt keinen virtuellen Audio-Treiber, der installiert werden muss, und System Integrity Protection bleibt aktiviert.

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

Die Fallback-Route **P2** (`--mode p2`, gedämpfter Tipp + nicht gestapelter `BuiltIn + AirPlay`-Aggregat) ist ebenfalls enthalten für Umgebungen, in denen der lokale Pfad langsamer ist als der HomePod (`L_local > L_homepod`), in denen P1 physisch keinen negativen Verzögerungseffekt anwenden kann.

---

## Anforderungen

- **macOS 15.0+** (historische Gerätemessungen unter macOS 27.2 Build `26B118`, Apple Silicon M4 Pro; siehe die Validierungssumme unten)
- **Xcode 16+ / Swift 6.0+** nur für Quellbuilds
- **HomePod / HomePod mini** auf derselben Wi-Fi-Netzwerkverbindung
- **macOS-Rechte** (angefordert transparent über standardmäßige macOS-Abfragen – AirSync überschreitet TCC niemals):
  - **System-Audio-Aufnahme** *(erforderlich für Dual-Output-Sync)*: erfasst lokales Systemaudio für die Mac-Bridge.
  - **Lokales Netzwerk**: erkennt HomePod-Identitäten über Bonjour `_airplay._tcp`.
  - Für eine generische AirPlay-Ausgabe prüfen Sie den tatsächlichen Empfänger im Control Center und geben Sie explizit `--confirm-current-homepod` an die Live-CLI oder den Soak-Driver weiter.
  - **Mikrofon** *(optional)*: ausschließlich während der expliziten **Mic Calibrate**- oder akustischen Testbefehle verwendet, niemals während normaler Wiedergabe. Erlaubnistitere können die Kalibrierungszeit verlängern.

---

## Build & Installation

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

> **Tipp:** Der Parameter `--sign "<Your Apple Development Identity>"` hält die macOS-TCC-Rechte bei Neubereitungen stabil, anstatt ad-hoc erneute Anfragen auszulösen.

---

## CLI-Nutzung

### 1. Nur-Lesbare HAL & Clock-Baseline-Probe

```bash
.build/release/route-probe --outputs-only --processes
.build/release/route-probe --watch 15
```

### 2. Dual-Output-CLI (`airsync`)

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

### 3. Akustische Kalibrierung & Soak-Tooling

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

## Zusammenfassung der Validierung

[GitHub Actions](https://github.com/VailElla/AirSync/actions/workflows/ci.yml) meldet Builds und Regressionstests pro Commit. Historische Einzelverschiebungsmessungen können das Vorzeichen des Ankunftfehlers nicht bestimmen. Das aktuelle Tooling prüft drei Verschiebungen.

Spezifische Belege für Revisionen und Reproduktionsschritte werden in [docs/PR1_AUDIT.md](docs/PR1_AUDIT.md) aufbewahrt. Historische Gerätemessungen und Architekturforschung bleiben in [docs/VALIDATION.md](docs/VALIDATION.md) und [docs/RESEARCH.md](docs/RESEARCH.md).

| Beweisklasse | Geltungsbereich |
|---|---|
| `MACOS_CI` | Release-Build/Tests, Thread Sanitizer, Bundle-Signatur, interleaved-Simulation-Timing; siehe den genauen Commit und die Actions im Review-Bericht. |
| `SIMULATED` | Routing-Identität/Annullierungsmodelle, Lebenszyklus- und konkurrierende DSP-Regressionstests, deterministische Drift/Jitter-Arbeitslasten, negative Fälle mit Evidence-Gate. |
| `REAL_DEVICE` | Nur historische Aufnahmen; Routing der aktuellen Revision, akustische Ausrichtung, CPU/RSS, Reconnect und Sleep/Wake bleiben `NOT_VERIFIED`. |

Das Soak-Tool benötigt nun frische kontinuierliche Telemetrie, vorantreibende Eingabe/Ausgabe-Callback, alle angeforderten Tests, bestätigte Probeverschiebungen von 80/120/160 ms sowie konsistente signed-Residuen über die drei Verschiebungen. Jede Aufnahme behält bis zu sechs Peaks mit einer Abstandsdifferenz von 5 ms bei. Wenn mehrere Pfade passen, fordert das Tool einen Reverse-Schritt von bis zu 80 ms an, prüft seine renderte Verzögerung und fügt die Reverse-Tests in die Residuenverteilung ein. Ungelöste Echoechos scheitern bei der Überprüfung. Fehlende oder fehlgeschlagene Belege liefern einen nicht-nullen Status zurück. Historische Einzelverschiebungszusammenfassungen können diese Validierung nicht ersetzen.

---

## Bekannte Einschränkungen

- **Baseline-Latenz von AirPlay ist bei AirPlay innewohnend:** AirSync passt Mac-Lautsprecher so an, dass sie der native, bufferbehafteten Latenz des HomePod entsprechen (`~325–370 ms` auf macOS 27.2 + HomePod 2). Gut für Musik und latenzkompensiertes Video; nicht für Twitch-Spiele oder Live-Instrumentüberwachung gedacht.
- **FairPlay-DRM-Streams:** Schutz-DRM-Wiedergabe (z. B. Apple TV+) kann aufgrund von macOS-Design durch Core Audio Process Taps Stille erzeugen.
- **Inaktiver HomePod:** Wählen Sie ihn im Control Center → Sound aus.

---

## Lizenz

Veröffentlicht unter der [MIT-Lizenz](LICENSE). Der gesamte Quellcode in `Sources/` ist Clean-room Swift.
