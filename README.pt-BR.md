<p align="center">
  <a href="./README.md">English</a> &nbsp;·&nbsp; <a href="./README.zh-CN.md">简体中文</a> &nbsp;·&nbsp; <a href="./README.zh-TW.md">繁體中文</a> &nbsp;·&nbsp; <a href="./README.ja.md">日本語</a> &nbsp;·&nbsp; <a href="./README.ko.md">한국어</a><br>
  <a href="./README.es.md">Español</a> &nbsp;·&nbsp; <a href="./README.fr.md">Français</a> &nbsp;·&nbsp; <a href="./README.de.md">Deutsch</a> &nbsp;·&nbsp; <a href="./README.ru.md">Русский</a> &nbsp;·&nbsp; <strong>Português</strong>
</p>

[![AirSync for Mac and HomePod](docs/images/airsync.jpg)](https://github.com/VailElla/AirSync/releases/tag/v1.3.0)

# AirSync

Toque a mesma música através dos **altifonos do seu Mac e do HomePod juntos**. AirSync fica na barra de menu do macOS e usa sua conexão AirPlay existente. Ajuste ambos os altifones com as teclas de volume ou diminua apenas o que estiver mais próximo de você.

**[Baixar para Mac](https://github.com/VailElla/AirSync/releases/download/v1.3.0/AirSync-1.3.0-macOS-universal.zip)** · [Demo de 24 segundos em chinês (MP4)](https://github.com/VailElla/AirSync/releases/download/v1.3.0/AirSync-24s-zh-CN.mp4) · [Notas de lançamento e checksums](https://github.com/VailElla/AirSync/releases/tag/v1.3.0) · [Construir a partir da fonte](#compilação-e-instalação)

[![macOS](https://img.shields.io/badge/macOS-15%2B-blue.svg)](#requisitos)
[![Swift](https://img.shields.io/badge/Swift-6.0%2B-orange.svg)](#compilação-e-instalação)
[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)

## Primeira reprodução

1. Descompacte o download, mova **AirSync** para Aplicativos e abra-o. Procure o ícone de laptop e alto-falante na barra de menu do seu Mac.
2. Selecione o HomePod em **Centro de Controle → Som**. Por padrão, o AirSync começa quando você passa para AirPlay. Você também pode escolher **Sincronizar** na barra de menu. Permita a Gravação de Áudio do Sistema quando solicitado.
3. Escolha **Sincronizado** para controlar ambos os alto-falantes com as teclas de volume ou **Separado** para ajustar cada alto-falante independentemente.

Se os batimentos parecem um pouco separados, pause a música e o vídeo, depois escolha **Calibrar Microfone**. A reprodução normal deixa o microfone desligado. O AirSync atrasa a reprodução local para corresponder ao AirPlay, de modo que a própria latência do AirPlay permanece.

> A download universal suporta Apple Silicon e Macs Intel. É assinado ad hoc e não foi notariado pela Apple. O macOS pode bloqueá-lo. Você também pode construir a partir da fonte abaixo. A demonstração usa controles animados e formas de onda. Veja o [resumo de validação](#resumo-de-validação) para o status dos testes de dispositivo físico.

## Principais Recursos

- **Reprodução automática e múltiplas saídas (barra de menu)**
  - **Sincronizar automaticamente quando o AirPlay é padrão** está ativado por padrão. O AirSync verifica a saída de mídia padrão ao iniciar e quando ela muda. Parar manualmente suprime o reinício automático para essa conexão. Selecione AirPlay novamente ou gire o interruptor para rearmá-lo. Ative inicialização ao login para manter o ouvinte disponível.
  - Em **Sincronizar com**, marque qualquer combinação de alto-falantes compatíveis e saídas com fio, USB ou Bluetooth. Limpar tudo para deixar apenas AirPlay. As opções são memorizadas pelo UID do dispositivo. Dispositivos desconectados permanecem marcados até que você os remova. A latência Bluetooth pode variar conforme o perfil.
  - Ambos os modos P1 suportam múltiplas saídas. Cada saída ativa tem seus próprios controles deslizantes de volume e atraso. Ajuste o atraso em passos de 0,5 ms. **Auto** recalcula apenas o atraso daquele dispositivo e limpa seu ajuste de trim e calibração salva. Selecione apenas uma saída local para calibração de microfone ou P2.
  - O filtro ao lado de **Sync to** revela dispositivos virtuais e agregados. Os dispositivos selecionados permanecem visíveis. Passe o cursor sobre os títulos das seções para obter ajuda. Expanda **Diagnósticos** para opções de roteamento, estatísticas ao vivo e logs.
  - Outros receptores AirPlay também acionam reprodução automática. Rotas não identificadas usam configurações de atraso apenas para sessão e deixam os perfis HomePod nomeados intactos.

- **Reprodução Dupla Alinhada Temporalmente Acusticamente (`P1-B` / `P1-A` / `P2`)**
  - Mantém o HomePod no caminho de saída nativo da Apple; a configuração histórica do macOS 27.2 relatou um motor em tempo real com buffer de 48 kHz (`128f` / `2.67 ms`).
  - Conecta áudio aos alto-falantes do Mac por meio de um **Tap do Processo Core Audio delimitado pelo dispositivo HomePod** (`stream = 0`, excluindo o próprio PID) para evitar duplicar alertas do sistema provenientes de outras saídas.
  - Um buffer aninhado SPSC não bloqueante, reservas de chamadas protegidas, controle PI lento e ASRC cúbico de Hermite compensam o desvio independente do relógio. As evidências simuladas e físicas atuais têm portas de aceitação separadas.
  - Rastreia automaticamente as mudanças adaptativas de `kAudioStreamPropertyLatency` do macOS 27.2 (`15,600f ↔ 17,760f`) com crossfade de cosseno elevado sem clique.
- **Controle sincronizado e independente de volume do sistema**
  - Durante a sincronização, o controle Master e mute do Master silencia AirPlay e todas as saídas locais ativas. Cada saída também tem controles individuais. **Match** ajusta as saídas ajustáveis ao volume de AirPlay.
  - No modo **Sincronizado**, as teclas de volume do sistema ajustam as saídas ativas juntas, preservando seus níveis relativos. No modo **Separado**, as teclas de volume ajustam apenas a saída padrão.
- **Três modos de escuta em uma única conexão AirPlay**
  - Após conectar um HomePod, escolha **Mac Only**, **Sync** ou **HomePod**. Mac Only confirma o silenciamento de hardware no HomePod e ignora o atraso de alinhamento. P1-B mantém seu buffer de anel de aproximadamente 25 ms, além da latência normal do dispositivo. O modo HomePod interrompe a ponte local e restaura o silenciamento anterior enquanto a mesma rota ainda estiver ativa.
  - Start Sync segue a saída AirPlay de um sistema já conectado em um clique. AirSync, opcionalmente, lê o contexto de áudio do sistema AVFoundation não documentado para corresponder um ID de receptor físico com Bonjour. Quando essa consulta não está disponível e o HAL relata apenas “AirPlay”, ele começa com atraso automático do HAL. Calibração acústica e ajuste em uma conexão não identificada se aplicam apenas a essa sessão. Perfis de dispositivo nomeados são mantidos separadamente.
  - **Desconectar HomePod** devolve a saída do sistema aos alto-falantes locais selecionados.
- **Calibração acústica do microfone de um clique opcional**
  - Pausar música e vídeo antes de calibrar. AirSync verifica a saída selecionada para reprodução antes de abrir o microfone. Se qualquer alto-falante indicar um volume abaixo de 10%, ele identifica o alto-falante a ser ajustado. Durante a medição, ele verifica se há reprodução extra entre os chirps e se há mais sinal do que o chirp consegue absorver. Medições repetidas do microfone fracas incentivam você a elevar levemente o alto-falante mais silencioso ou a aproximar o microfone. Uma medição rejeitada mantém o atraso anterior.
  - A pedido, o AirSync reproduz dois chiados silenciosos em cada um dos três offsets de atraso verificados (+75, +125 e +170 ms). Ele tenta novamente um grupo uma vez se as chegadas repetidas forem inconsistentes ou ausentes, e salva uma correção somente quando os resultados identificam um atraso consistente. Se as chegadas paralelas se encaixam em todos os três offsets com o mesmo locutor primeiro, o AirSync pode inverter a ordem de chegada em um quarto offset realizável e repetir a medição para distinguir o som direto de uma reflexão posterior. O microfone fecha após a medição. A calibração e o ajuste manual são limitados ao HomePod físico; ambos os UIDs do dispositivo, modo e formato de áudio expiram após 30 dias, e são invalidados ao desconectar, dormir ou mudança de formato. Valores globais legados desconhecidos não são reutilizados.
  - Diagnósticos da barra de menu são anexados a `~/Library/Logs/AirSync/AirSync-YYYY-MM-DD.log` usando a data, hora local e deslocamento UTC do Mac. Diagnósticos de calibração contêm tempos e estatísticas de sinal. Amostras de microfone permanecem na memória.
  - **Auto HAL** verifica as saídas atuais e reinicia o deslocamento acústico salvo e o ajuste manual quando a alinhamento resultante é suportado.
- **Detecção Automática da Linguagem do Sistema (i18n)**
  - Detecta automaticamente a linguagem do sistema macOS em **Inglês**, **Chinês Simplificado**, **Chinês Tradicional**, **Japonês** e **Coreano** (incluindo diálogos de permissão TCC do sistema macOS localizados por meio de `.lproj/InfoPlist.strings`), com um trocador de idiomas dentro do aplicativo (`Follow System` padrão).

---

## Visão Geral da Arquitetura

AirSync usa um Core Audio Process Tap para reprodução local. O macOS lida com o AirPlay. Não há driver de áudio virtual para instalar, e a System Integrity Protection permanece ativada.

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

A rota de fallback **P2** (`--mode p2`, toque silenciado + agregação `BuiltIn + AirPlay` não empilhada) também está incluída para ambientes em que o caminho local é mais lento que o HomePod (`L_local > L_homepod`), onde P1 fisicamente não pode aplicar atraso negativo.

---

## Requisitos

- **macOS 15.0+** (medições históricas de dispositivo usaram macOS 27.2 Build `26B118`, Apple Silicon M4 Pro; veja o resumo de validação abaixo)
- **Xcode 16+ / Swift 6.0+** apenas para builds de fonte
- **HomePod / HomePod mini** na mesma rede Wi-Fi
- **Permissões do macOS** (solicitadas transparentemente por meio de prompts padrão do macOS — AirSync nunca ignora o TCC):
  - **Gravação de Áudio do Sistema** *(necessária para sincronização de saídas duplas)*: captura áudio do sistema local para a ponte do Mac.
  - **Rede Local**: descobre identidades do HomePod via Bonjour `_airplay._tcp`.
  - Para uma saída AirPlay genérica, verifique o receptor real no Centro de Controle e passe explicitamente `--confirm-current-homepod` à CLI ao vivo ou ao driver soak.
  - **Microfone** *(opcional)*: usado estritamente durante comandos de **Calibração de Microfone** explícitos ou de teste acústico e nunca durante a reprodução normal. Os prompts de permissão podem prolongar o tempo de calibração.

---

## Compilação e instalação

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

> **Dica:** Passar `--sign "<Your Apple Development Identity>"` mantém as permissões TCC do macOS estáveis ao longo das reconstruções, em vez de reenviar o prompt de forma ad hoc.

---

## Uso CLI

### 1. HAL de leitura somente e sonda de referência de relógio

```bash
.build/release/route-probe --outputs-only --processes
.build/release/route-probe --watch 15
```

### 2. CLI de saída dupla (`airsync`)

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

### 3. Calibração Acústica & Ferramentas de Imersão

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

## Resumo de Validação

[GitHub Actions](https://github.com/VailElla/AirSync/actions/workflows/ci.yml) relata compilações e testes de regressão por commit. Medidas históricas de único deslocamento não podem estabelecer o sinal do erro de chegada. A ferramenta atual verifica três deslocamentos.

Evidências específicas da revisão e etapas de reprodução estão mantidas em [docs/PR1_AUDIT.md](docs/PR1_AUDIT.md). Medidas históricas do dispositivo e pesquisas de arquitetura permanecem em [docs/VALIDATION.md](docs/VALIDATION.md) e [docs/RESEARCH.md](docs/RESEARCH.md).

| Classe de evidência | Escopo |
|---|---|
| `MACOS_CI` | Build/ testes de lançamento, Thread Sanitizer, assinatura do bundle, temporização de simulação intercalada; veja o commit exato e as Ações executadas no relatório de revisão. |
| `SIMULATED` | Modelos de identidade/régua de roteamento, testes de regressão de DSP de ciclo de vida e concorrente, cargas de trabalho de deriva/atraso determinístico, casos negativos do portão de evidências. |
| `REAL_DEVICE` | Apenas gravações históricas; roteamento da revisão atual, alinhamento acústico, CPU/RSS, reconexão e sono/despertar permanecem `NOT_VERIFIED`. |

A ferramenta de imersão agora requer telemetria contínua e fresca, avançando os callbacks de entrada/saída, todos os testes solicitados, offsets de sonda confirmados de 80/120/160 ms, e resíduos assinados consistentes nos três offsets. Cada captura retém até seis picos com separação de 5 ms. Quando múltiplos caminhos se encaixam, a ferramenta solicita um passo inverso de até 80 ms, verifica seu atraso renderizado e inclui os testes inversos na distribuição de resíduos. Ecos não resolvidos falham na verificação. Evidências ausentes ou falhas retornam um status não nulo. Resumos históricos de único offset não podem substituir essa validação.

---

## Limitações conhecidas

- **Latência de base do AirPlay é inerente ao AirPlay:** AirSync alinha os alto-falantes do Mac para corresponder à latência buffer nativa do HomePod (`~325–370 ms` no macOS 27.2 + HomePod 2). Ótimo para música e vídeo com compensação de latência, não destinado para jogos Twitch ou monitoramento de instrumentos ao vivo.
- **Streams DRM FairPlay:** A reprodução protegida por DRM (por exemplo, Apple TV+) pode resultar em silêncio devido às Taps do Processo Core Audio, conforme o design do macOS.
- **HomePod inativo:** Selecione-o no Centro de Controle → Som.

---

## Licença

Lançado sob a [Licença MIT](LICENSE). Todo o código-fonte em `Sources/` é Swift clean-room.
