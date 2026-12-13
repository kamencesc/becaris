# PS2EXE Builder & Gestor de Versions

Interfície gràfica (WinForms) en PowerShell per compilar scripts `.ps1` a executables `.exe` mitjançant el mòdul **ps2exe**, amb control automàtic de versions, configuració persistent en JSON per projecte i anàlisi/correcció de rutes incompatibles.

## Requisits

*   **Windows PowerShell 5.1** (o superior en Windows).
*   Mòdul **ps2exe** instal·lat (`Install-Module -Name ps2exe -Scope CurrentUser`).
    *   *Nota:* L'aplicació inclou un assistent integrat (**Ajuda / F1**) per instal·lar o actualitzar `ps2exe` automàticament.

## Funcionalitats principals

*   **Drag & Drop:** Arrossega un `.ps1` a qualsevol punt de la finestra per carregar el projecte, o un `.ico` per assignar-li la icona. També pots arrossegar un `.ps1` directament sobre l'executable compilat.
*   **Compatibilitat High-DPI i redimensió fluida:** Escalat natiu (*Per-Monitor V2*) i disseny adaptable amb `TableLayoutPanel`.
*   **Control de versions (`Major.Minor.Patch.Build`):** Vista prèvia en directe de la propera versió i increment automàtic en compilar (`Patch`, `Build`, `Minor`, `Major` o sense canvis).
*   **Detecció intel·ligent (projectes nous):** Si no existeix el fitxer JSON:
    *   Llegeix la versió de l'`.exe` previ si ja existeix a la carpeta.
    *   Detecta automàticament una icona `<nom>.ico` a la mateixa carpeta.
    *   Analitza el codi per detectar WinForms/WPF i activa automàticament `-noConsole` i `-DPIAware`.
*   **Detector i auto-correcció de rutes (AST):** Avisa de l'ús de variables que retornen buit dins d'un `.exe` (`$PSScriptRoot`, `$PSCommandPath`, `$MyInvocation.MyCommand.Path/Definition`). Opcionalment, pot generar una còpia temporal corregida amb l'AST de PowerShell abans de compilar, deixant intacte el `.ps1` original.
*   **Compilació en procés fill ocult:** Evita finestres emergents innecessàries quan el propi builder s'executa compilat amb `-noConsole` i manté la interfície fluida.

## Ús

1.  Desa `Ps2Exe-Builder.ps1` amb codificació **UTF-8 amb BOM**.
2.  Executa'l des de PowerShell:
    ```powershell
    .\Ps2Exe-Builder.ps1
    ```
3.  *(Opcional)* Pots compilar el propi `Ps2Exe-Builder.ps1` a `.exe` activant `-noConsole`, `-DPIAware` i `-STA` per fer-lo servir com a aplicació d'escriptori.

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
  "lastCompiled": "2026-12-13 22:45:00"
}
```