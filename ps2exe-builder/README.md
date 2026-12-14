# PS2EXE Builder & Gestor de Versions

Interfície gràfica (WinForms) en PowerShell per compilar scripts `.ps1` a executables `.exe` mitjançant el mòdul **ps2exe**, amb control automàtic de versions, configuració persistent en JSON per projecte i anàlisi/correcció de rutes incompatibles.

## Requisits

* **Windows PowerShell 5.1** (o superior en Windows).
* Mòdul **ps2exe** instal·lat (`Install-Module -Name ps2exe -Scope CurrentUser`).
  * *Nota:* L'aplicació inclou un assistent integrat (**Ajuda / F1**) per instal·lar o actualitzar `ps2exe` automàticament.

## Funcionalitats principals

* **Drag & Drop:** Arrossega un `.ps1` a qualsevol punt de la finestra per carregar el projecte, o un `.ico` per assignar-li la icona. També pots arrossegar un `.ps1` directament sobre l'executable compilat.
* **Compatibilitat High-DPI i redimensió fluida:** Escalat natiu (*Per-Monitor V2*) i disseny adaptable amb `TableLayoutPanel`.
* **Control de versions (`Major.Minor.Patch.Build`):** Vista prèvia en directe de la propera versió i increment automàtic en compilar (`Patch`, `Build`, `Minor`, `Major` o sense canvis).
* **Detector i auto-correcció de rutes (AST):** Avisa de l'ús de variables que retornen buit dins d'un `.exe` (`$PSScriptRoot`, `$PSCommandPath`, `$MyInvocation.MyCommand.Path/Definition`). Opcionalment, pot generar una còpia temporal corregida amb l'AST de PowerShell abans de compilar, deixant intacte el `.ps1` original.
* **Compilació en procés fill ocult:** Evita finestres emergents innecessàries quan el propi builder s'executa compilat amb `-noConsole` i manté la interfície fluida.

## Autodetecció vs. Revisió manual

### Què autodetecta (projectes nous sense JSON)
* **Configuració prèvia:** Si troba `<nom>.ps2exe.json` a la mateixa carpeta, el carrega directament i restaura totes les opcions.
* **Versió inicial:** Si ja existeix `<nom>.exe` a la carpeta, en llegeix la `FileVersion` per continuar la numeració; si no, comença a `1.0.0.0`.
* **Icona (`.ico`):** Assigna automàticament `<nom>.ico` si existeix a la mateixa carpeta.
* **Interfície gràfica (GUI vs. Consola):** Analitza el codi buscant WinForms/WPF i activa automàticament **`-noConsole`** i **`-DPIAware`** si en detecta.
* **Model de fils (`-STA` / `-MTA`):** Activa **`-STA`** si l'script fa servir formularis (GUI), objectes COM (`-ComObject`) o el porta-retalls (`Clipboard`). Per a scripts de consola purs, el deixa desmarcat (compila amb **`-MTA`**).
* **Permisos d'administrador (`-requireAdmin`):** S'activa automàticament si detecta la directiva `#Requires -RunAsAdministrator` al codi.
* **Metadades i flags base:** Omple *Títol* i *Producte* amb el nom del fitxer, *Copyright* amb l'any actual, i activa **`-supportOS`** i **`-noConfigfile`**.

### Què ha de tenir en compte l'usuari
* **Auto-correcció de rutes (AST):** El detector avisa al registre en color taronja, però la casella *Auto-corregir rutes incompatibles (AST)* comença desmarcada; cal activar-la manualment si es vol aplicar el pegat temporal.
* **Arquitectura (`-x64`) i `-longPaths`:** Vénen desactivats per defecte. Marca `-x64` si l'script depèn de DLLs o mòduls exclusius de 64 bits.
* **Salt de versió:** Per defecte puja `Patch (+0.0.1.0)`. Si fas proves ràpides sense voler alterar la versió, selecciona *Sense canvis*.
* **Metadades opcionals:** *Descripció* i *Empresa/Autor* es deixen en blanc fins que les omplis (un cop desat el JSON, es recorden).
* **Executable en ús:** Assegura't que l'`.exe` destí no estigui obert abans de recompilar, ja que Windows en bloquejarà la sobreescriptura.

## Ús

1. Desa `Ps2Exe-Builder.ps1` amb codificació **UTF-8 amb BOM**.
2. Executa'l des de PowerShell:
   ```powershell
   .\Ps2Exe-Builder.ps1
   ```
3. *(Opcional)* Pots compilar el propi `Ps2Exe-Builder.ps1` a `.exe` activant `-noConsole`, `-DPIAware` i `-STA` per fer-lo servir com a aplicació d'escriptori.

## Dreceres de teclat

| Drecera | Acció |
| :--- | :--- |
| **`F5`** o **`Ctrl+B`** | Compilar l'executable (`.exe`) |
| **`Ctrl+S`** | Desar la configuració actual al fitxer JSON |
| **`F1`** | Obrir la finestra d'ajuda i instal·lació de `ps2exe` |
| **`Esc`** | Tancar la finestra activa |

## Format del fitxer JSON (`<nom>.ps2exe.json`)

Cada projecte desa automàticament un fitxer `<nom>.ps2exe.json` al costat del `.ps1` per mantenir la consistència entre compilacions. Si la icona es troba a la mateixa carpeta, la ruta es guarda de forma relativa per facilitar la portabilitat.

```json
{
  "version": "1.0.1.0",
  "bumpMode": "Patch (+0.0.1.0)",
  "title": "ElMeuScript",
  "product": "ElMeuScript",
  "description": "Descripció breu de l'eina",
  "company": "Autor o Empresa",
  "copyright": "Copyright (c) 2026",
  "iconFile": "ElMeuScript.ico",
  "options": {
    "noConsole": true,
    "DPIAware": true,
    "STA": true,
    "supportOS": true,
    "requireAdmin": false,
    "x64": false,
    "longPaths": false,
    "noConfigfile": true,
    "autoFixPaths": false
  },
  "lastCompiled": "2026-12-14 13:54:00"
}
```