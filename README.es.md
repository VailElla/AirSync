<p align="center">
  <a href="./README.md">English</a> &nbsp;·&nbsp; <a href="./README.zh-CN.md">简体中文</a> &nbsp;·&nbsp; <a href="./README.zh-TW.md">繁體中文</a> &nbsp;·&nbsp; <a href="./README.ja.md">日本語</a> &nbsp;·&nbsp; <a href="./README.ko.md">한국어</a><br>
  <strong>Español</strong> &nbsp;·&nbsp; <a href="./README.fr.md">Français</a> &nbsp;·&nbsp; <a href="./README.de.md">Deutsch</a> &nbsp;·&nbsp; <a href="./README.ru.md">Русский</a> &nbsp;·&nbsp; <a href="./README.pt-BR.md">Português</a>
</p>

[![AirSync for Mac and HomePod](docs/images/airsync.jpg)](https://github.com/VailElla/AirSync/releases/tag/v1.3.0)

# AirSync

Reproduce la misma canción a través de **tus altavoces Mac y HomePod juntos**. AirSync está en la barra de menús de macOS y utiliza tu conexión AirPlay existente. Ajusta ambos altavoces con las teclas de volumen o baja solo el que está más cerca de ti.

**[Descargar para Mac](https://github.com/VailElla/AirSync/releases/download/v1.3.0/AirSync-1.3.0-macOS-universal.zip)** · [demostración de 24 segundos en chino (MP4)](https://github.com/VailElla/AirSync/releases/download/v1.3.0/AirSync-24s-zh-CN.mp4) · [notas de lanzamiento y checksums](https://github.com/VailElla/AirSync/releases/tag/v1.3.0) · [Construir desde el código fuente](#construcción-e-instalación)

[![macOS](https://img.shields.io/badge/macOS-15%2B-blue.svg)](#requisitos)
[![Swift](https://img.shields.io/badge/Swift-6.0%2B-orange.svg)](#construcción-e-instalación)
[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)

## Primera reproducción

1. Descomprime la descarga, mueve **AirSync** a Aplicaciones y ábrelo. Busca el icono del portátil y del altavoz en la barra de menús de tu Mac.
2. Selecciona tu HomePod en **Centro de control → Sonido**. Por defecto, AirSync se inicia cuando cambias a AirPlay. También puedes elegir **Sincronizar** en la barra de menús. Permite la grabación de audio del sistema cuando se te solicite.
3. Elige **Sincronizado** para controlar ambos altavoces con las teclas de volumen, o **Separado** para ajustar cada altavoz de forma independiente.

Si los ritmos suenan ligeramente separados, pausa la música y el video, luego elige **Calibrar micrófono**. La reproducción normal deja el micrófono desactivado. AirSync retrasa la reproducción local para que coincida con AirPlay, por lo que se mantiene la latencia propia de AirPlay.

> La descarga universal es compatible con Apple Silicon y Macs Intel. Está firmada de forma ad hoc y no ha sido notariada por Apple. macOS puede bloquearla. También puedes construirlo desde el código fuente a continuación. La demostración utiliza controles animados y formas de onda. Consulta el [resumen de validación](#resumen-de-validación) para conocer el estado de las pruebas de dispositivos físicos.

## Características clave

- **Reproducción automática y múltiples salidas (barra de menú)**
  - **Sincronizar automáticamente cuando AirPlay es la opción predeterminada** está activado por defecto. AirSync comprueba la salida de medios predeterminada al iniciar y cuando cambia. Detenerlo manualmente suprime el reinicio automático de esa conexión. Seleccione de nuevo AirPlay o cambie el interruptor para rearmarlo. Habilitar inicio al iniciar sesión para mantener el escucha disponible.
  - En **Sincronizar con**, seleccione cualquier combinación de altavoces compatibles y salidas por cable, USB o Bluetooth. Borrar todo para dejar solo AirPlay. Las opciones se memorizan mediante UID del dispositivo. Los dispositivos desconectados permanecen seleccionados hasta que los elimine. La latencia de Bluetooth puede variar según el perfil.
  - Ambos modos P1 admiten múltiples salidas. Cada salida activa tiene sus propios controles deslizantes de volumen y retardo. Ajusta el retardo en pasos de 0,5 ms. **Auto** recalcula únicamente el retardo de ese dispositivo y limpia su ajuste de tono y su calibración guardada. Selecciona solo una salida local para la calibración del micrófono o P2.
  - El filtro junto a **Sync to** muestra dispositivos virtuales y agregados. Los dispositivos seleccionados permanecen visibles. Pasa el cursor sobre los títulos de sección para obtener ayuda. Expande **Diagnósticos** para ver opciones de enrutamiento, estadísticas en vivo y registros.
  - Otros receptores AirPlay también activan reproducción automática. Las rutas no identificadas usan ajustes de retardo solo para la sesión y dejan intactos los perfiles HomePod nombrados.

- **Reproducción dual alineada temporalmente acústicamente (`P1-B` / `P1-A` / `P2`)**
  - Mantiene el HomePod en la ruta de salida nativa de Apple; la configuración histórica de macOS 27.2 informó un motor en tiempo real con búfer de 48 kHz (`128f` / `2.67 ms`).
  - Conecta el audio a los altavoces de Mac mediante un **tap de proceso Core Audio del dispositivo HomePod** (`stream = 0`, excluyendo el propio PID) para evitar duplicar alertas del sistema provenientes de otras salidas.
  - Un búfer anillo SPSC no bloqueante, reservas de llamadas protegidas, control PI lento y ASRC cúbico Hermite compensan el desfase del reloj independiente. Las pruebas simuladas y físicas actuales tienen puertas de aceptación separadas.
  - Registra automáticamente los desplazamientos adaptativos de `kAudioStreamPropertyLatency` en macOS 27.2 (`15,600f ↔ 17,760f`) con crossfade de raised-cosine sin clic.
- **Control sincronizado e independiente del volumen del sistema**
  - Durante la sincronización, el control de volumen principal y el mute principal silencian AirPlay y todas las salidas locales activas. Cada salida también tiene controles individuales. **Match** ajusta las salidas configurables al volumen de AirPlay.
  - En el modo **Sincronizado**, las teclas de volumen del sistema ajustan las salidas activas juntas, preservando sus niveles relativos. En el modo **Separado**, las teclas de volumen ajustan solo la salida predeterminada.
- **Tres modos de escucha en una conexión AirPlay**
  - Después de conectar un HomePod, seleccione **Solo Mac**, **Sincronización** o **HomePod**. Solo Mac confirma el silenciamiento del hardware en HomePod y evita el retraso de alineación. P1-B conserva su búfer anular de aproximadamente 25 ms más la latencia normal del dispositivo. El modo HomePod detiene el puente local y restaura el silenciamiento anterior mientras la misma ruta siga activa.
  - Start Sync sigue la salida AirPlay de un sistema ya conectado con un solo clic. AirSync, opcionalmente, lee el contexto de audio del sistema AVFoundation no documentado para emparejar un ID de receptor físico con Bonjour. Cuando esa consulta no está disponible y HAL solo reporta “AirPlay”, se inicia con un retraso automático de HAL. La calibración acústica y el ajuste en una conexión no identificada se aplican únicamente a esa sesión. Los perfiles de dispositivo nombrados se mantienen por separado.
  - **Desconectar HomePod** devuelve la salida del sistema a los altavoces locales seleccionados.
- **Calibración acústica del micrófono de un solo clic opcional**
  - Pausa música y video antes de calibrar. AirSync comprueba la salida seleccionada para reproducción antes de abrir el micrófono. Si cualquiera de los altavoces indica un volumen inferior al 10%, identifica el altavoz que debe ajustarse. Durante la medición, comprueba si hay reproducción adicional entre chirps y si hay más señal de lo que puede explicar un chirp. Mediciones repetidas del micrófono débil te indican que levantes ligeramente el altavoz más silencioso o que acerques el micrófono. Una medición rechazada mantiene tu retardo anterior.
  - A petición, AirSync reproduce dos chirridos silenciosos en cada uno de tres desplazamientos de retraso verificados (+75, +125 y +170 ms). Reintenta un grupo una vez si las llegadas repetidas son inconsistentes o faltan, y guarda una corrección solo cuando los resultados identifican un retraso consistente. Si las llegadas paralelas encajan en los tres desplazamientos con el mismo emisor primero, AirSync puede invertir el orden de llegada en un cuarto desplazamiento realizable y repetir la medición para distinguir el sonido directo de una reflexión posterior. El micrófono se cierra tras la medición. La calibración y el ajuste manual están limitados al HomePod físico; ambos UID del dispositivo, modo y formato de audio caducan después de 30 días, y se invalidan al desconectarse, al dormir o al cambiar de formato. Los valores globales heredados desconocidos no se reutilizan.
  - Los diagnósticos de la barra de menú se añaden a `~/Library/Logs/AirSync/AirSync-YYYY-MM-DD.log` utilizando la fecha, hora local y desplazamiento UTC del Mac. Los diagnósticos de calibración contienen tiempos y estadísticas de señal. Las muestras de micrófono permanecen en la memoria.
  - **Auto HAL** comprueba las salidas actuales y restablece el desplazamiento acústico guardado y el ajuste manual cuando el alineamiento resultante es compatible.
- **Detección automática del idioma del sistema (i18n)**
  - Detecta automáticamente el idioma del sistema macOS en **Inglés**, **Chino simplificado**, **Chino tradicional**, **Japonés** y **Coreano** (incluidos los diálogos de permisos TCC del sistema macOS localizados mediante `.lproj/InfoPlist.strings`), con un cambiador de idioma dentro de la aplicación (`Follow System` por defecto).

---

## Visión general de la arquitectura

AirSync utiliza un Core Audio Process Tap para reproducción local. macOS gestiona AirPlay. No hay controlador de audio virtual que instalar, y System Integrity Protection permanece activado.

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

La ruta de fallback **P2** (`--mode p2`, toque silenciado + agregado `BuiltIn + AirPlay` no apilado) también está incluida para entornos en los que la ruta local es más lenta que HomePod (`L_local > L_homepod`), donde P1 físicamente no puede aplicar retraso negativo.

---

## Requisitos

- **macOS 15.0+** (mediciones históricas del dispositivo utilizaron macOS 27.2 Build `26B118`, Apple Silicon M4 Pro; véase el resumen de validación a continuación)
- **Xcode 16+ / Swift 6.0+** solo para compilaciones de fuente
- **HomePod / HomePod mini** en la misma red Wi-Fi
- **Permisos de macOS** (solicitados de forma transparente mediante los prompts estándar de macOS — AirSync nunca bypassa TCC):
  - **Grabación de audio del sistema** *(necesario para la sincronización de salidas duales)*: captura el audio del sistema local para el puente del Mac.
  - **Red local**: descubre las identidades de HomePod mediante Bonjour `_airplay._tcp`.
  - Para una salida AirPlay genérica, verifique el receptor real en el Centro de control y, explícitamente, pase `--confirm-current-homepod` a la CLI en tiempo real o al driver soak.
  - **Micrófono** *(opcional)*: se utiliza estrictamente durante los comandos explícitos **Calibración del micrófono** o de prueba acústica y nunca durante la reproducción normal. Los mensajes de permiso pueden prolongar el tiempo de calibración.

---

## Construcción e instalación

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

> **Consejo:** Pasar `--sign "<Your Apple Development Identity>"` mantiene estables los permisos TCC de macOS a lo largo de las reconstrucciones, en lugar de reintentarlos de forma ad hoc.

---

## Uso de CLI

### 1. HAL de solo lectura y sonda de referencia de reloj

```bash
.build/release/route-probe --outputs-only --processes
.build/release/route-probe --watch 15
```

### 2. CLI de salida dual (`airsync`)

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

### 3. Calibración acústica y pruebas prolongadas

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

## Resumen de validación

[GitHub Actions](https://github.com/VailElla/AirSync/actions/workflows/ci.yml) informa sobre compilaciones y pruebas de regresión por commit. Las mediciones históricas de desplazamiento individual no pueden determinar el signo del error de llegada. La herramienta actual comprueba tres desplazamientos.

La evidencia específica de la revisión y los pasos de reproducción se mantienen en [docs/PR1_AUDIT.md](docs/PR1_AUDIT.md). Las mediciones históricas del dispositivo y la investigación sobre arquitectura permanecen en [docs/VALIDATION.md](docs/VALIDATION.md) y [docs/RESEARCH.md](docs/RESEARCH.md).

| Clase de evidencia | Alcance |
|---|---|
| `MACOS_CI` | Construcción de lanzamiento/pruebas, Thread Sanitizer, firma del paquete, temporización de simulación intercalada; véase el commit exacto y las Acciones ejecutadas en el informe de revisión. |
| `SIMULATED` | Modelos de identidad/cancelación de enrutamiento, pruebas de regresión de DSP de ciclo de vida y concurrente, cargas de trabajo de deriva/ritmo determinista, casos negativos de puerta de evidencia. |
| `REAL_DEVICE` | Solo grabaciones históricas; enrutamiento de revisión actual, alineación acústica, CPU/RSS, reconexión y sueño/despertar siguen siendo `NOT_VERIFIED`. |

La herramienta de pruebas prolongadas ahora requiere telemetría continua y fresca, avanza los llamados de retorno de entrada/salida, todos los ensayos solicitados, los desplazamientos de sonda confirmados de 80/120/160 ms, y residuos signados consistentes en los tres desplazamientos. Cada captura conserva hasta seis picos con una separación de 5 ms. Cuando múltiples trayectorias coinciden, la herramienta solicita un paso inverso de hasta 80 ms, comprueba su retraso renderizado y incluye los ensayos inversos en la distribución de residuos. Los ecos no resueltos fallan la verificación. Las pruebas faltantes o fallidas devuelven un estado no nulo. Los resúmenes históricos de un solo desplazamiento no pueden sustituir esta validación.

---

## Limitaciones conocidas

- **La latencia base de AirPlay es inherente a AirPlay:** AirSync alinea los altavoces de Mac para que coincidan con la latencia con buffer nativa del HomePod (`~325–370 ms` en macOS 27.2 + HomePod 2). Ideal para música y video compensado por latencia, no está diseñado para juegos en tiempo real ni monitoreo de instrumentos en vivo.
- **Transmisiones DRM de FairPlay:** La reproducción protegida por DRM (por ejemplo, Apple TV+) puede producir silencio debido a los Taps del Core Audio Process de diseño de macOS.
- **HomePod inactivo:** Selecciónalo en Centro de control → Sonido.

---

## Licencia

Liberado bajo la [Licencia MIT](LICENSE). Todo el código fuente en `Sources/` es Swift de clean-room.
