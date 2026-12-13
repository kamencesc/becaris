# Sync-RcloneSFTP

[![PowerShell](https://img.shields.io/badge/PowerShell-5.1%2B-5391FE?style=for-the-badge&logo=powershell&logoColor=white)](https://learn.microsoft.com/powershell/)
[![Windows](https://img.shields.io/badge/Windows-10%20%2F%2011-0078D6?style=for-the-badge&logo=windows&logoColor=white)](https://www.microsoft.com/windows)
[![rclone](https://img.shields.io/badge/Engine-rclone-3766AB?style=for-the-badge&logo=rclone&logoColor=white)](https://rclone.org/)
[![High-DPI](https://img.shields.io/badge/UI-WinForms%20High--DPI%20V2-2EA44F?style=for-the-badge)](https://learn.microsoft.com/windows/win32/hidpi/high-dpi-desktop-application-development-on-windows)
[![ps2exe](https://img.shields.io/badge/Build-ps2exe%20Compatible-7A42BC?style=for-the-badge)](https://github.com/MScholtes/PS2EXE)
[![Zero Dependencies](https://img.shields.io/badge/Dependencies-Zero%20(Standalone)-009688?style=for-the-badge)](#requisits)
[![Built with Gemini](https://img.shields.io/badge/Built%20with-Google%20Gemini-8E75B2?style=for-the-badge&logo=googlegemini&logoColor=white)](https://gemini.google.com/)
[![License](https://img.shields.io/badge/License-MIT-F59E0B?style=for-the-badge)](#llicència)

Interfície gràfica lleugera, autònoma i sense dependències externes en **PowerShell + WinForms** per sincronitzar carpetes mitjançant **rclone**, tant amb servidors **SSH/SFTP** com entre **dues carpetes locals** (o unitats de xarxa/USB).

Pensada com una alternativa portable i visual a `rsync` a Windows, amb gestió multiperfil, consola integrada en temps real, compatibilitat nativa **Per-Monitor High-DPI V2** i suport complet per compilar-la a un executable `.exe` amb **`ps2exe`**.

---

## Característiques principals

* **Gestió multiperfil (`rclone_config.json`):** Crea, renombra i elimina perfils il·limitats desats en un únic JSON portable al costat del `.ps1` o `.exe`.
* **Perfil inicial configurable:** Fixa un perfil com a `[Predefinit]` a l'inici o deixa'l desmarcat perquè carregui automàticament l'últim perfil utilitzat.
* **Doble mode de treball:**
  * **`[SFTP]`:** Sincronització segura contra servidors SSH/SFTP amb autenticació per clau privada o contrasenya ofuscada mitjançant `rclone obscure` (mai en text pla).
  * **`[Local]`:** Sincronització entre dues carpetes locals, discs USB o rutes de xarxa (`\\servidor\recurs`), amb validació contra rutes duplicades.
* **Control bidireccional persistent:** Botons dedicats per triar el sentit (**Local → Servidor** / **Servidor → Local** o **Carpeta A ↔ Carpeta B**) que queden desats dins de cada perfil.
* **Modes `sync` i `copy` + Simulació:** Suport per a sincronització mirall (`sync`), còpia incremental sense esborrat (`copy`), exclusions per patrons i mode prova (`--dry-run`).
* **Execució asíncrona sense bloquejos:** Consola integrada amb tema fosc, barra de progrés real, velocitat/ETA a la barra d'estat, botó **Aturar** i confirmació de tancament segur.
* **Ergonomia High-DPI i Drag & Drop:** Escalat nítid en monitors 125%–200%/4K mitjançant `TableLayoutPanel` (sense solapaments) i arrossegar i deixar anar per a rutes de fitxers i carpetes.
* **Automatització per línia d'ordres (`-AutoRun`):** Executa qualsevol perfil en mode desatès des del Programador de tasques de Windows.

---

## Requisits

* **Windows 10** (1703+) o **Windows 11**.
* **Windows PowerShell 5.1** o **PowerShell 7+**.
* **`rclone.exe`** descarregat en qualsevol carpeta local ([rclone.org/downloads](https://rclone.org/downloads/) o `winget install Rclone.Rclone`).

---

## Ús

### 1. Mode gràfic (interactiu)

Executa el script des de PowerShell:

```powershell
.\Sync-RcloneSFTP.ps1
```

Per obrir-lo directament sense la finestra de consola de PowerShell de fons:

```powershell
powershell.exe -WindowStyle Hidden -ExecutionPolicy Bypass -File "C:\Ruta\Sync-RcloneSFTP.ps1"
```

1. Indica la ruta al teu **`rclone.exe`** (compartida per a tots els perfils).
2. Selecciona un perfil existent o prem **`Nou...`** per crear-ne un.
3. Tria el tipus (**`SFTP`** o **`Local`**), omple les rutes i credencials i escull el **Sentit**.
4. Marca **`Mode simulació (--dry-run)`** la primera vegada per verificar els canvis sense modificar cap fitxer.
5. Prem **`Desar i Sincronitzar`**.

### 2. Mode desatès (`-AutoRun`)

Un cop configurat el perfil al JSON, pots llançar la sincronització sense obrir la interfície gràfica:

```powershell
# Executa el perfil predefinit (o l'últim usat si no n'hi ha cap de predefinit)
.\Sync-RcloneSFTP.ps1 -AutoRun

# Executa un perfil específic respectant el seu mode, exclusions i sentit desats
.\Sync-RcloneSFTP.ps1 -AutoRun -ProfileName "Servidor Web"
```

---

## Sintaxi d'exclusions

El camp **Exclusions (comes)** admet patrons natius de `rclone` (`--exclude`) separats per comes:

```text
.git/**, node_modules/**, /temp/**, *.tmp, *.bak, Thumbs.db
```

| Objectiu | Patró | Descripció |
|---|---|---|
| Carpeta a qualsevol nivell | `cache/**` | Ignora qualsevol carpeta `cache` i tot el seu contingut. |
| Carpeta només a l'arrel | `/backups/**` | Ignora `backups` només si penja directament de l'arrel. |
| Fitxer a qualsevol nivell | `desktop.ini` | Ignora tots els `desktop.ini` a totes les subcarpetes. |
| Fitxer només a l'arrel | `/secrets.env` | Ignora `secrets.env` només a la carpeta arrel. |
| Fitxers per extensió | `*.log` | Ignora tots els fitxers `.log` a qualsevol nivell. |

> **Nota:** Les carpetes sempre han d'acabar amb `/**`. En mode `sync`, els elements exclosos s'ignoren a totes dues bandes i no s'esborren al destí.

---

## Estructura de `rclone_config.json`

El fitxer es genera i s'actualitza automàticament a la mateixa carpeta que el `.ps1` (o l'`.exe` compilat):

```json
{
  "RclonePath": "C:\\Eines\\rclone\\rclone.exe",
  "DefaultProfile": "Servidor Web",
  "LastProfile": "Servidor Web",
  "Profiles": [
    {
      "Name": "Servidor Web",
      "Tipus": "SFTP",
      "CarpetaLocal": "C:\\Projectes\\web",
      "Servidor": "192.168.1.50",
      "Port": "22",
      "Usuari": "deploy",
      "ClauSSH": "C:\\Users\\usuari\\.ssh\\id_ed25519",
      "PassObscured": "",
      "CarpetaRemota": "/var/www/web",
      "Mode": "sync",
      "Direccio": "LocalToRemote",
      "Exclusions": ".git/**, node_modules/**",
      "Simulacio": true
    },
    {
      "Name": "Còpia USB",
      "Tipus": "Local",
      "CarpetaLocal": "D:\\Documents",
      "Servidor": "",
      "Port": "22",
      "Usuari": "",
      "ClauSSH": "",
      "PassObscured": "",
      "CarpetaRemota": "E:\\Backup\\Documents",
      "Mode": "sync",
      "Direccio": "LocalToRemote",
      "Exclusions": "*.tmp, Thumbs.db",
      "Simulacio": false
    }
  ]
}
```

---

## Compilació a `.exe` autònom amb `ps2exe`

El script està preparat per compilar-se sense consola (`-noConsole`), resolent automàticament la ruta del binari per mantenir el JSON portable i sense generar finestres emergents residuals ni flaixos de consola en ofuscar contrasenyes.

1. Desa `Sync-RcloneSFTP.ps1` amb codificació **UTF-8 amb BOM** (per preservar accents i caràcters especials a PowerShell 5.1).
2. Executa `Invoke-PS2EXE`:

```powershell
Invoke-PS2EXE -inputFile ".\Sync-RcloneSFTP.ps1" `
              -outputFile ".\Sync-RcloneSFTP.exe" `
              -noConsole `
              -STA `
              -x64 `
              -winFormsDPIAware `
              -noOutput `
              -noError `
              -title "Rclone Sync"
```

* **`-STA`** és obligatori per als diàlegs del sistema i el *Drag & Drop*.
* **`-winFormsDPIAware`** requereix `ps2exe` 1.0.10+; en versions anteriors es pot ometre, ja que el script activa Per-Monitor DPI V2 internament.
* Opcionalment, afegeix `-iconFile ".\icona.ico"` per incrustar una icona personalitzada.

---

## Notes i resolució de problemes

* **Avís `No host key validation is being performed`:** És un missatge informatiu de `rclone` (no un error). Es pot gestionar passant `--sftp-known-hosts-file "$env:USERPROFILE\.ssh\known_hosts"` per validar el servidor o `--sftp-known-hosts-file "none"` per silenciar-lo en xarxes locals de confiança.
* **SSH funciona però SFTP falla:** Verifica al servidor que `Subsystem sftp internal-sftp` (o `sftp-server`) estigui actiu a `/etc/ssh/sshd_config` (`sudo sshd -T | grep -i subsystem`) i que `~/.bashrc` no imprimeixi text en sessions no interactives.

---

## Llicència

Aquest projecte es distribueix sota llicència **MIT**. Consulta el fitxer `LICENSE` per a més detalls.