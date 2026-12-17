# OBS-RemoteGUI

![PowerShell](https://img.shields.io/badge/PowerShell-5.1%20%7C%207%2B-5391FE?style=flat&logo=powershell&logoColor=white)
![OBS WebSocket](https://img.shields.io/badge/OBS%20WebSocket-v5-302E31?style=flat&logo=obsstudio&logoColor=white)
![Platform](https://img.shields.io/badge/Platform-Windows-0078D6?style=flat&logo=windows&logoColor=white)
![License](https://img.shields.io/badge/License-MIT-green?style=flat)

Client gràfic lleuger en **PowerShell (WinForms)** amb motor **C# embegut** per controlar **OBS Studio** en remot mitjançant el protocol **OBS WebSocket v5**, amb previsualització de vídeo 16:9 i vúmetres d'àudio en temps real, sense dependències ni llibreries externes.

## Característiques

* **Connexió WebSocket v5 nativa:** Client `ClientWebSocket` asíncron en segon pla que no bloqueja la interfície i implementa l'autenticació estàndard (doble SHA-256 + Base64).
* **Preview de vídeo 16:9 adaptable:** Captura periòdica de l'escena activa (`GetSourceScreenshot` en JPEG) amb escalat automàtic proporcional al formulari, control de flux (evita cues de frames), selector d'FPS (`1`, `2`, `4`, `6`, `10`), resolució (`480x270`, `640x360`, `960x540`) i estadístiques en directe (FPS reals, latència en ms i mida del frame en KB).
* **Controls d'emissió i escenes:** Canvi d'escenes bidireccional sincronitzat amb OBS, control d'Stream, Gravació (amb Pausa/Represa) i Càmera Virtual.
* **Mesclador d'àudio en viu:** Lectura en temps real dels esdeveniments `InputVolumeMeters` amb barres VU logarítmiques (escala de -60 dB a 0 dB) i botons individuals de `ON` / `MUTED` per a cada font activa.
* **Disseny High-DPI i portable:** Activació nativa de **Per-Monitor V2 DPI Awareness**, tema fosc inspirat en OBS i configuració desada en un fitxer local (`obs_remote_config.json`) al costat de l'script o executable.

## Requisits

* **Windows 10 / 11**
* **Windows PowerShell 5.1** o **PowerShell 7+**
* **OBS Studio 28 o superior** (inclou el servidor WebSocket v5 integrat de sèrie)

## Configuració prèvia a OBS Studio

1. Obre **OBS Studio** i ves a **Eines ? Configuració del servidor WebSocket**.
2. Marca l'opció **Habilita el servidor WebSocket** (port per defecte: `4455`).
3. Obre **Mostra la informació de connexió** per copiar la contrasenya (o desactiva l'autenticació si treballes en una xarxa local de confiança).
4. Si et connectes des d'un altre equip de la xarxa local, assegura't de permetre el port TCP `4455` al tallafoc de l'equip on corre OBS.

## Ús

Executa l'script directament des de PowerShell:

```powershell
powershell -ExecutionPolicy Bypass -File .\OBS-RemoteGUI.ps1
```

Un cop oberta la finestra:
1. Introdueix el **Host** (`127.0.0.1` en local o la IP de l'equip amb OBS), el **Port** (`4455`) i la **Password**.
2. Fes clic a **Connectar**.
3. Ajusta els **FPS** i la **Resolució** a la barra inferior segons l'amplada de banda de la xarxa i la càrrega de CPU desitjada.

### Configuració local (`obs_remote_config.json`)

En connectar o tancar l'aplicació, es genera automàticament el fitxer `obs_remote_config.json` al mateix directori de l'script (sense utilitzar `%APPDATA%`):

```json
{
  "Host": "127.0.0.1",
  "Port": 4455,
  "Password": "",
  "Fps": 4,
  "Resolution": "640x360",
  "Quality": 60
}
```

> **Nota de seguretat:** La contrasenya es desa en text pla dins de `obs_remote_config.json`. Assegura't d'excloure aquest fitxer al `.gitignore` abans de pujar canvis a un repositori públic.

### Compilació opcional a `.exe`

L'script detecta automàticament la ruta base quan s'executa compilat amb [`ps2exe`](https://github.com/MScholtes/PS2EXE):

```powershell
Invoke-PS2EXE -inputFile .\OBS-RemoteGUI.ps1 -outputFile .\OBS-RemoteGUI.exe -noConsole -STA
```

## Limitacions conegudes

* **Monitoratge d'àudio:** El protocol OBS WebSocket v5 no transporta flux d'àudio PCM ni comprimit. La interfície permet verificar visualment els nivells d'entrada amb els VU meters i silenciar fonts, però no reprodueix el so en remot. Si necessites escoltar l'àudio per LAN, cal complementar-ho amb un transport paral·lel (com VBAN, NDI o SRT).

## Llicència

Distribuït sota llicència **MIT**. Consulta el fitxer `LICENSE` per a més informació.