#Requires -Version 5.1
<#
.SYNOPSIS
    Interfície gràfica (WinForms) per compilar scripts .ps1 a .exe amb ps2exe,
    gestió automàtica de versions, configuració persistent en JSON per projecte,
    sortida opcional a subcarpeta /dist, detector i auto-correcció de rutes
    incompatibles (AST), actualització de .gitignore i assistent de ps2exe.
#>

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# ==============================================================================
# 1. COMPATIBILITAT HIGH-DPI (Per-Monitor V2 amb fallback)
# ==============================================================================
$dpiCode = @"
using System;
using System.Runtime.InteropServices;

public static class DpiHelper {
    [DllImport("user32.dll")]
    private static extern bool SetProcessDpiAwarenessContext(IntPtr dpiFlag);

    [DllImport("user32.dll")]
    private static extern bool SetProcessDPIAware();

    public static void Enable() {
        try {
            // DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 = -4
            if (!SetProcessDpiAwarenessContext(new IntPtr(-4))) {
                SetProcessDPIAware();
            }
        } catch {
            try { SetProcessDPIAware(); } catch { }
        }
    }
}
"@
if (-not ([System.Management.Automation.PSTypeName]'DpiHelper').Type) {
    Add-Type -TypeDefinition $dpiCode -Language CSharp
}
[DpiHelper]::Enable()
[System.Windows.Forms.Application]::EnableVisualStyles()

# ==============================================================================
# 2. FUNCIONS AUXILIARS (Versions, Rutes AST, JSON, /dist i .gitignore)
# ==============================================================================
function Normalize-Version {
    param([string]$Ver)
    if ([string]::IsNullOrWhiteSpace($Ver)) { return "1.0.0.0" }
    $clean = ($Ver -replace '[^0-9\.]', '').Trim('.')
    $parts = $clean -split '\.' | Where-Object { $_ -ne '' }
    $nums = @(0, 0, 0, 0)
    for ($i = 0; $i -lt [Math]::Min(4, $parts.Count); $i++) {
        $parsed = 0
        if ([int]::TryParse($parts[$i], [ref]$parsed)) {
            $nums[$i] = [Math]::Max(0, $parsed)
        }
    }
    return "$($nums[0]).$($nums[1]).$($nums[2]).$($nums[3])"
}

function Get-BumpedVersion {
    param(
        [string]$CurrentVersion,
        [string]$BumpMode
    )
    $norm = Normalize-Version $CurrentVersion
    $p = $norm -split '\.' | ForEach-Object { [int]$_ }

    switch ($BumpMode) {
        "Major (+1.0.0.0)" { return "$($p[0] + 1).0.0.0" }
        "Minor (+0.1.0.0)" { return "$($p[0]).$($p[1] + 1).0.0" }
        "Patch (+0.0.1.0)" { return "$($p[0]).$($p[1]).$($p[2] + 1).0" }
        "Build (+0.0.0.1)" { return "$($p[0]).$($p[1]).$($p[2]).$($p[3] + 1)" }
        default            { return $norm }
    }
}

function Get-Ps2ExePathWarnings {
    param([string]$Ps1Path)

    $warnings = [System.Collections.Generic.List[string]]::new()
    try {
        $lines = Get-Content -LiteralPath $Ps1Path -Encoding UTF8 -ErrorAction Stop
        $fullText = $lines -join "`n"

        # Comprova si l'script ja implementa un fallback compatible amb ps2exe
        $hasSafeFallback = $fullText -match 'BaseDirectory|MainModule\.FileName|GetCommandLineArgs\(\)\[0\]|CommandType\s+-eq\s+[''"]ExternalScript[''"]'

        $patterns = @(
            @{ Regex = '\$PSScriptRoot\b';                        Name = '$PSScriptRoot' },
            @{ Regex = '\$PSCommandPath\b';                       Name = '$PSCommandPath' },
            @{ Regex = '\$MyInvocation\.MyCommand\.Path\b';       Name = '$MyInvocation.MyCommand.Path' },
            @{ Regex = '\$MyInvocation\.MyCommand\.Definition\b'; Name = '$MyInvocation.MyCommand.Definition' }
        )

        $inBlockComment = $false
        for ($i = 0; $i -lt $lines.Count; $i++) {
            $line = $lines[$i]

            if ($line -match '<#') { $inBlockComment = $true }
            if ($inBlockComment) {
                if ($line -match '#>') { $inBlockComment = $false }
                continue
            }

            $codeOnly = $line -replace '(?<!["''])#.*$', ''
            if ([string]::IsNullOrWhiteSpace($codeOnly)) { continue }

            foreach ($p in $patterns) {
                if ($codeOnly -match $p.Regex) {
                    $lineNum = $i + 1
                    if ($hasSafeFallback) {
                        $warnings.Add("INFO [Línia $lineNum]: S'ha detectat $($p.Name), però l'script sembla tenir un fallback per a EXE.")
                    } else {
                        $warnings.Add("AVÍS [Línia $lineNum]: S'ha detectat $($p.Name) sense fallback per a ps2exe (pot retornar buit en compilar).")
                    }
                }
            }
        }
    } catch {
        $warnings.Add("AVÍS: No s'ha pogut analitzar la compatibilitat de rutes ($($_.Exception.Message)).")
    }

    return $warnings
}

function New-PatchedPs1TempCopy {
    param([string]$Ps1Path)

    $tokens = $null
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Ps1Path, [ref]$tokens, [ref]$parseErrors)

    if ($parseErrors.Count -gt 0) {
        return [PSCustomObject]@{ TempPath = $null; Count = 0; Error = "L'script té errors de sintaxi ($($parseErrors[0].Message))" }
    }

    $exeFileExpr = '[System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName'
    $exeDirExpr  = "[System.IO.Path]::GetDirectoryName($exeFileExpr)"

    $replacements = [System.Collections.Generic.List[PSCustomObject]]::new()

    # 1. Cerca $PSScriptRoot i $PSCommandPath
    $varNodes = $ast.FindAll({
        param($n)
        $n -is [System.Management.Automation.Language.VariableExpressionAst] -and
        $n.VariablePath.UserPath -in @('PSScriptRoot', 'PSCommandPath')
    }, $true)

    foreach ($node in $varNodes) {
        $baseExpr = if ($node.VariablePath.UserPath -ieq 'PSScriptRoot') { $exeDirExpr } else { $exeFileExpr }
        $isInExpandableStr = ($node.Parent -is [System.Management.Automation.Language.ExpandableStringExpressionAst])
        $newCode = if ($isInExpandableStr) { "`$($baseExpr)" } else { "($baseExpr)" }

        $replacements.Add([PSCustomObject]@{
            Start = $node.Extent.StartOffset
            End   = $node.Extent.EndOffset
            Code  = $newCode
        })
    }

    # 2. Cerca $MyInvocation.MyCommand.Path i $MyInvocation.MyCommand.Definition
    $memberNodes = $ast.FindAll({
        param($n)
        $n -is [System.Management.Automation.Language.MemberExpressionAst] -and
        $n.Extent.Text -match '^\$MyInvocation\.MyCommand\.(Path|Definition)$'
    }, $true)

    foreach ($node in $memberNodes) {
        $replacements.Add([PSCustomObject]@{
            Start = $node.Extent.StartOffset
            End   = $node.Extent.EndOffset
            Code  = "($exeFileExpr)"
        })
    }

    if ($replacements.Count -eq 0) {
        return [PSCustomObject]@{ TempPath = $null; Count = 0; Error = $null }
    }

    # Aplica els canvis del final cap al principi per no desplaçar els índexs
    $sourceText = $ast.Extent.Text
    $sorted = $replacements | Sort-Object Start -Descending

    foreach ($r in $sorted) {
        $sourceText = $sourceText.Remove($r.Start, $r.End - $r.Start).Insert($r.Start, $r.Code)
    }

    $baseName = [System.IO.Path]::GetFileNameWithoutExtension($Ps1Path)
    $tempFile = Join-Path ([System.IO.Path]::GetTempPath()) "${baseName}_ps2exe_$([Guid]::NewGuid().ToString('N').Substring(0,8)).ps1"

    # Escriu en UTF-8 amb BOM perquè Windows PowerShell 5.1 / ps2exe conservi accents
    $utf8Bom = New-Object System.Text.UTF8Encoding($true)
    [System.IO.File]::WriteAllText($tempFile, $sourceText, $utf8Bom)

    return [PSCustomObject]@{ TempPath = $tempFile; Count = $replacements.Count; Error = $null }
}

function Get-DistDirForPs1 {
    param([string]$Ps1Path)
    return (Join-Path ([System.IO.Path]::GetDirectoryName($Ps1Path)) "dist")
}

function Ensure-DistFolder {
    param([string]$Ps1Path)
    $distDir = Get-DistDirForPs1 $Ps1Path
    if (-not (Test-Path -LiteralPath $distDir)) {
        New-Item -ItemType Directory -Path $distDir -Force | Out-Null
        Write-Log "Subcarpeta creada: $distDir"
    }
    return $distDir
}

function Get-JsonPathForPs1 {
    param(
        [string]$Ps1Path,
        [bool]$UseDist = $false
    )
    $dir  = if ($UseDist) { Get-DistDirForPs1 $Ps1Path } else { [System.IO.Path]::GetDirectoryName($Ps1Path) }
    $base = [System.IO.Path]::GetFileNameWithoutExtension($Ps1Path)
    return (Join-Path $dir "$base.ps2exe.json")
}

function Get-ExePathForPs1 {
    param(
        [string]$Ps1Path,
        [bool]$UseDist = $false
    )
    $dir  = if ($UseDist) { Get-DistDirForPs1 $Ps1Path } else { [System.IO.Path]::GetDirectoryName($Ps1Path) }
    $base = [System.IO.Path]::GetFileNameWithoutExtension($Ps1Path)
    return (Join-Path $dir "$base.exe")
}

function Resolve-IconPath {
    param([string]$IconValue, [string]$Ps1Path)
    if ([string]::IsNullOrWhiteSpace($IconValue)) { return "" }
    if ([System.IO.Path]::IsPathRooted($IconValue)) { return $IconValue }
    $dir = [System.IO.Path]::GetDirectoryName($Ps1Path)
    return (Join-Path $dir $IconValue)
}

function Format-IconPathForJson {
    param([string]$IconFullPath, [string]$Ps1Path)
    if ([string]::IsNullOrWhiteSpace($IconFullPath)) { return "" }
    $ps1Dir  = [System.IO.Path]::GetDirectoryName($Ps1Path)
    $iconDir = [System.IO.Path]::GetDirectoryName($IconFullPath)
    if ($ps1Dir -ieq $iconDir) {
        return [System.IO.Path]::GetFileName($IconFullPath)
    }
    return $IconFullPath
}

function Update-GitIgnore {
    param(
        [string]$Ps1Path,
        [string]$JsonPath,
        [bool]$UseDist = $false
    )
    $dir = [System.IO.Path]::GetDirectoryName($Ps1Path)
    $gitIgnorePath = Join-Path $dir ".gitignore"

    if (-not (Test-Path -LiteralPath $gitIgnorePath)) { return }

    try {
        $lines = [System.IO.File]::ReadAllLines($gitIgnorePath, [System.Text.Encoding]::UTF8)
        $raw = [System.IO.File]::ReadAllText($gitIgnorePath, [System.Text.Encoding]::UTF8)
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)

        if ($UseDist) {
            $entriesToAdd = [System.Collections.Generic.List[string]]::new()
            $hasDistDir = $false
            $hasDistContent = $false

            foreach ($line in $lines) {
                $trimmed = $line.Trim()
                if ($trimmed -ieq "dist/" -or $trimmed -ieq "/dist/" -or $trimmed -ieq "dist" -or $trimmed -ieq "/dist") {
                    $hasDistDir = $true
                }
                if ($trimmed -ieq "dist/*" -or $trimmed -ieq "/dist/*") {
                    $hasDistContent = $true
                }
            }

            if (-not $hasDistDir)     { $entriesToAdd.Add("dist/") }
            if (-not $hasDistContent) { $entriesToAdd.Add("dist/*") }

            if ($entriesToAdd.Count -gt 0) {
                $prefix = if ($raw.Length -gt 0 -and -not $raw.EndsWith("`n")) { "`r`n" } else { "" }
                $block = ($entriesToAdd -join "`r`n") + "`r`n"
                [System.IO.File]::AppendAllText($gitIgnorePath, "${prefix}${block}", $utf8NoBom)
                Write-Log "Afegit a .gitignore: $($entriesToAdd -join ', ')."
            }
        } else {
            $jsonName = [System.IO.Path]::GetFileName($JsonPath)
            $alreadyIgnored = $false
            foreach ($line in $lines) {
                $trimmed = $line.Trim()
                if ($trimmed -ieq $jsonName -or $trimmed -ieq "*.ps2exe.json") {
                    $alreadyIgnored = $true
                    break
                }
            }

            if (-not $alreadyIgnored) {
                $prefix = if ($raw.Length -gt 0 -and -not $raw.EndsWith("`n")) { "`r`n" } else { "" }
                [System.IO.File]::AppendAllText($gitIgnorePath, "${prefix}${jsonName}`r`n", $utf8NoBom)
                Write-Log "Afegit '$jsonName' a .gitignore."
            }
        }
    } catch {
        Write-Log "AVÍS: No s'ha pogut actualitzar .gitignore ($($_.Exception.Message))."
    }
}

# ==============================================================================
# 3. CONSTRUCCIÓ DEL FORMULARI (REDIMENSIONABLE I HIGH-DPI)
# ==============================================================================
$form = New-Object System.Windows.Forms.Form
$form.Text = "PS2EXE Builder & Gestor de Versions"
$form.Size = New-Object System.Drawing.Size(780, 780)
$form.MinimumSize = New-Object System.Drawing.Size(660, 680)
$form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
$form.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::Dpi
$form.AutoScaleDimensions = New-Object System.Drawing.SizeF(96, 96)
$form.Font = New-Object System.Drawing.Font("Segoe UI", 9.5)
$form.AllowDrop = $true
$form.Padding = New-Object System.Windows.Forms.Padding(12)

$mainLayout = New-Object System.Windows.Forms.TableLayoutPanel
$mainLayout.Dock = [System.Windows.Forms.DockStyle]::Fill
$mainLayout.ColumnCount = 1
$mainLayout.RowCount = 6
[void]$mainLayout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
[void]$mainLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize))) # 0: Fitxer PS1
[void]$mainLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize))) # 1: Control Versions
[void]$mainLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize))) # 2: Metadades
[void]$mainLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize))) # 3: Opcions ps2exe
[void]$mainLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100))) # 4: Log
[void]$mainLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize))) # 5: Botons
$form.Controls.Add($mainLayout)

# --- SECCIÓ 0: FITXER D'ENTRADA ---
$grpInput = New-Object System.Windows.Forms.GroupBox
$grpInput.Text = " Script PowerShell (.ps1) — Arrossega aquí un .ps1 o un .ico "
$grpInput.Dock = [System.Windows.Forms.DockStyle]::Fill
$grpInput.AutoSize = $true
$grpInput.Padding = New-Object System.Windows.Forms.Padding(8)

$tblInput = New-Object System.Windows.Forms.TableLayoutPanel
$tblInput.Dock = [System.Windows.Forms.DockStyle]::Fill
$tblInput.AutoSize = $true
$tblInput.ColumnCount = 2
$tblInput.RowCount = 2
[void]$tblInput.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
[void]$tblInput.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))

$txtPs1 = New-Object System.Windows.Forms.TextBox
$txtPs1.Dock = [System.Windows.Forms.DockStyle]::Fill
$txtPs1.ReadOnly = $true
$txtPs1.BackColor = [System.Drawing.SystemColors]::Window
$txtPs1.Margin = New-Object System.Windows.Forms.Padding(3, 4, 6, 3)

$btnBrowsePs1 = New-Object System.Windows.Forms.Button
$btnBrowsePs1.Text = "Examinar..."
$btnBrowsePs1.AutoSize = $true
$btnBrowsePs1.Padding = New-Object System.Windows.Forms.Padding(8, 2, 8, 2)

$lblStatus = New-Object System.Windows.Forms.Label
$lblStatus.Text = "Arrossega un fitxer .ps1 a la finestra o fes clic a Examinar."
$lblStatus.AutoSize = $true
$lblStatus.ForeColor = [System.Drawing.Color]::DimGray
$lblStatus.Margin = New-Object System.Windows.Forms.Padding(3, 4, 3, 2)

$tblInput.Controls.Add($txtPs1, 0, 0)
$tblInput.Controls.Add($btnBrowsePs1, 1, 0)
$tblInput.Controls.Add($lblStatus, 0, 1)
$tblInput.SetColumnSpan($lblStatus, 2)
$grpInput.Controls.Add($tblInput)
$mainLayout.Controls.Add($grpInput, 0, 0)

# --- SECCIÓ 1: CONTROL DE VERSIONS ---
$grpVer = New-Object System.Windows.Forms.GroupBox
$grpVer.Text = " Control de Versions "
$grpVer.Dock = [System.Windows.Forms.DockStyle]::Fill
$grpVer.AutoSize = $true
$grpVer.Padding = New-Object System.Windows.Forms.Padding(8)

$tblVer = New-Object System.Windows.Forms.TableLayoutPanel
$tblVer.Dock = [System.Windows.Forms.DockStyle]::Fill
$tblVer.AutoSize = $true
$tblVer.ColumnCount = 5
$tblVer.RowCount = 1
[void]$tblVer.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$tblVer.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Absolute, 110)))
[void]$tblVer.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$tblVer.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Absolute, 165)))
[void]$tblVer.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))

$lblCurVer = New-Object System.Windows.Forms.Label
$lblCurVer.Text = "Versió actual:"
$lblCurVer.AutoSize = $true
$lblCurVer.Anchor = [System.Windows.Forms.AnchorStyles]::Left

$txtVersion = New-Object System.Windows.Forms.TextBox
$txtVersion.Text = "1.0.0.0"
$txtVersion.Dock = [System.Windows.Forms.DockStyle]::Fill

$lblBump = New-Object System.Windows.Forms.Label
$lblBump.Text = "Increment en compilar:"
$lblBump.AutoSize = $true
$lblBump.Anchor = [System.Windows.Forms.AnchorStyles]::Left
$lblBump.Margin = New-Object System.Windows.Forms.Padding(12, 3, 3, 3)

$cmbBump = New-Object System.Windows.Forms.ComboBox
$cmbBump.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
$cmbBump.Dock = [System.Windows.Forms.DockStyle]::Fill
[void]$cmbBump.Items.AddRange(@(
    "Patch (+0.0.1.0)",
    "Build (+0.0.0.1)",
    "Minor (+0.1.0.0)",
    "Major (+1.0.0.0)",
    "Sense canvis"
))
$cmbBump.SelectedIndex = 0

$lblNextVer = New-Object System.Windows.Forms.Label
$lblNextVer.Text = "Propera: 1.0.1.0"
$lblNextVer.AutoSize = $true
$lblNextVer.Font = New-Object System.Drawing.Font("Segoe UI", 9.5, [System.Drawing.FontStyle]::Bold)
$lblNextVer.ForeColor = [System.Drawing.Color]::FromArgb(0, 102, 204)
$lblNextVer.Anchor = [System.Windows.Forms.AnchorStyles]::Left
$lblNextVer.Margin = New-Object System.Windows.Forms.Padding(12, 3, 3, 3)

$tblVer.Controls.Add($lblCurVer, 0, 0)
$tblVer.Controls.Add($txtVersion, 1, 0)
$tblVer.Controls.Add($lblBump, 2, 0)
$tblVer.Controls.Add($cmbBump, 3, 0)
$tblVer.Controls.Add($lblNextVer, 4, 0)
$grpVer.Controls.Add($tblVer)
$mainLayout.Controls.Add($grpVer, 0, 1)

# --- SECCIÓ 2: METADADES I ICONA ---
$grpMeta = New-Object System.Windows.Forms.GroupBox
$grpMeta.Text = " Metadades i Icona "
$grpMeta.Dock = [System.Windows.Forms.DockStyle]::Fill
$grpMeta.AutoSize = $true
$grpMeta.Padding = New-Object System.Windows.Forms.Padding(8)

$tblMeta = New-Object System.Windows.Forms.TableLayoutPanel
$tblMeta.Dock = [System.Windows.Forms.DockStyle]::Fill
$tblMeta.AutoSize = $true
$tblMeta.ColumnCount = 4
$tblMeta.RowCount = 4
[void]$tblMeta.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$tblMeta.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 50)))
[void]$tblMeta.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$tblMeta.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 50)))

function New-MetaLabel([string]$text) {
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $text
    $l.AutoSize = $true
    $l.Anchor = [System.Windows.Forms.AnchorStyles]::Left
    $l.Margin = New-Object System.Windows.Forms.Padding(3, 5, 6, 3)
    return $l
}

$txtTitle       = New-Object System.Windows.Forms.TextBox; $txtTitle.Dock = 'Fill'
$txtProduct     = New-Object System.Windows.Forms.TextBox; $txtProduct.Dock = 'Fill'
$txtDescription = New-Object System.Windows.Forms.TextBox; $txtDescription.Dock = 'Fill'
$txtCompany     = New-Object System.Windows.Forms.TextBox; $txtCompany.Dock = 'Fill'
$txtCopyright   = New-Object System.Windows.Forms.TextBox; $txtCopyright.Dock = 'Fill'

$tblMeta.Controls.Add((New-MetaLabel "Títol:"), 0, 0)
$tblMeta.Controls.Add($txtTitle, 1, 0)
$tblMeta.Controls.Add((New-MetaLabel "Producte:"), 2, 0)
$tblMeta.Controls.Add($txtProduct, 3, 0)

$tblMeta.Controls.Add((New-MetaLabel "Descripció:"), 0, 1)
$tblMeta.Controls.Add($txtDescription, 1, 1)
$tblMeta.SetColumnSpan($txtDescription, 3)

$tblMeta.Controls.Add((New-MetaLabel "Empresa/Autor:"), 0, 2)
$tblMeta.Controls.Add($txtCompany, 1, 2)
$tblMeta.Controls.Add((New-MetaLabel "Copyright:"), 2, 2)
$tblMeta.Controls.Add($txtCopyright, 3, 2)

# Fila Icona
$tblIcon = New-Object System.Windows.Forms.TableLayoutPanel
$tblIcon.Dock = [System.Windows.Forms.DockStyle]::Fill
$tblIcon.AutoSize = $true
$tblIcon.Margin = New-Object System.Windows.Forms.Padding(0)
$tblIcon.ColumnCount = 3
[void]$tblIcon.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
[void]$tblIcon.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$tblIcon.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))

$txtIcon = New-Object System.Windows.Forms.TextBox
$txtIcon.Dock = [System.Windows.Forms.DockStyle]::Fill
$txtIcon.Margin = New-Object System.Windows.Forms.Padding(3, 4, 4, 3)

$btnBrowseIcon = New-Object System.Windows.Forms.Button
$btnBrowseIcon.Text = "Icona..."
$btnBrowseIcon.AutoSize = $true

$btnClearIcon = New-Object System.Windows.Forms.Button
$btnClearIcon.Text = "Netejar"
$btnClearIcon.AutoSize = $true

$tblIcon.Controls.Add($txtIcon, 0, 0)
$tblIcon.Controls.Add($btnBrowseIcon, 1, 0)
$tblIcon.Controls.Add($btnClearIcon, 2, 0)

$tblMeta.Controls.Add((New-MetaLabel "Icona (.ico):"), 0, 3)
$tblMeta.Controls.Add($tblIcon, 1, 3)
$tblMeta.SetColumnSpan($tblIcon, 3)

$grpMeta.Controls.Add($tblMeta)
$mainLayout.Controls.Add($grpMeta, 0, 2)

# --- SECCIÓ 3: OPCIONS PS2EXE ---
$grpOpts = New-Object System.Windows.Forms.GroupBox
$grpOpts.Text = " Opcions de ps2exe "
$grpOpts.Dock = [System.Windows.Forms.DockStyle]::Fill
$grpOpts.AutoSize = $true
$grpOpts.Padding = New-Object System.Windows.Forms.Padding(8)

$tblOpts = New-Object System.Windows.Forms.TableLayoutPanel
$tblOpts.Dock = [System.Windows.Forms.DockStyle]::Fill
$tblOpts.AutoSize = $true
$tblOpts.ColumnCount = 4
$tblOpts.RowCount = 4
for ($c = 0; $c -lt 4; $c++) {
    [void]$tblOpts.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 25)))
}

function New-OptionCheck([string]$text, [bool]$checked = $false) {
    $chk = New-Object System.Windows.Forms.CheckBox
    $chk.Text = $text
    $chk.Checked = $checked
    $chk.AutoSize = $true
    $chk.Margin = New-Object System.Windows.Forms.Padding(4, 3, 4, 3)
    return $chk
}

$chkNoConsole    = New-OptionCheck "-noConsole (GUI)" $false
$chkDPIAware     = New-OptionCheck "-DPIAware (High-DPI)" $false
$chkSTA          = New-OptionCheck "-STA (GUI / COM)" $true
$chkSupportOS    = New-OptionCheck "-supportOS (Win10/11)" $true
$chkRequireAdmin = New-OptionCheck "-requireAdmin (UAC)" $false
$chkX64          = New-OptionCheck "-x64 (Només 64-bit)" $false
$chkLongPaths    = New-OptionCheck "-longPaths" $false
$chkNoConfigFile = New-OptionCheck "-noConfigfile" $true
$chkAutoFixPaths = New-OptionCheck "Auto-corregir rutes incompatibles en còpia temporal (AST)" $false
$chkUseDist      = New-OptionCheck "Desar EXE i JSON a subcarpeta /dist (i ignorar-la a .gitignore)" $false

$tblOpts.Controls.Add($chkNoConsole, 0, 0)
$tblOpts.Controls.Add($chkDPIAware, 1, 0)
$tblOpts.Controls.Add($chkSTA, 2, 0)
$tblOpts.Controls.Add($chkSupportOS, 3, 0)
$tblOpts.Controls.Add($chkRequireAdmin, 0, 1)
$tblOpts.Controls.Add($chkX64, 1, 1)
$tblOpts.Controls.Add($chkLongPaths, 2, 1)
$tblOpts.Controls.Add($chkNoConfigFile, 3, 1)
$tblOpts.Controls.Add($chkAutoFixPaths, 0, 2)
$tblOpts.SetColumnSpan($chkAutoFixPaths, 4)
$tblOpts.Controls.Add($chkUseDist, 0, 3)
$tblOpts.SetColumnSpan($chkUseDist, 4)

$grpOpts.Controls.Add($tblOpts)
$mainLayout.Controls.Add($grpOpts, 0, 3)

# --- SECCIÓ 4: REGISTRE / SORTIDA ---
$grpLog = New-Object System.Windows.Forms.GroupBox
$grpLog.Text = " Registre de compilació "
$grpLog.Dock = [System.Windows.Forms.DockStyle]::Fill
$grpLog.Padding = New-Object System.Windows.Forms.Padding(8)

$txtLog = New-Object System.Windows.Forms.TextBox
$txtLog.Multiline = $true
$txtLog.ReadOnly = $true
$txtLog.ScrollBars = [System.Windows.Forms.ScrollBars]::Vertical
$txtLog.Dock = [System.Windows.Forms.DockStyle]::Fill
$txtLog.Font = New-Object System.Drawing.Font("Consolas", 9)
$txtLog.BackColor = [System.Drawing.Color]::FromArgb(248, 249, 250)

$grpLog.Controls.Add($txtLog)
$mainLayout.Controls.Add($grpLog, 0, 4)

# --- SECCIÓ 5: BOTONS D'ACCIÓ ---
$pnlButtons = New-Object System.Windows.Forms.TableLayoutPanel
$pnlButtons.Dock = [System.Windows.Forms.DockStyle]::Fill
$pnlButtons.AutoSize = $true
$pnlButtons.ColumnCount = 6
$pnlButtons.Margin = New-Object System.Windows.Forms.Padding(0, 6, 0, 0)
[void]$pnlButtons.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$pnlButtons.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$pnlButtons.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$pnlButtons.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$pnlButtons.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
[void]$pnlButtons.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))

$btnOpenFolder = New-Object System.Windows.Forms.Button
$btnOpenFolder.Text = "Obrir carpeta"
$btnOpenFolder.AutoSize = $true
$btnOpenFolder.Padding = New-Object System.Windows.Forms.Padding(8, 4, 8, 4)

$btnOpenJson = New-Object System.Windows.Forms.Button
$btnOpenJson.Text = "Obrir JSON"
$btnOpenJson.AutoSize = $true
$btnOpenJson.Padding = New-Object System.Windows.Forms.Padding(8, 4, 8, 4)

$btnSaveJson = New-Object System.Windows.Forms.Button
$btnSaveJson.Text = "Desar JSON (Ctrl+S)"
$btnSaveJson.AutoSize = $true
$btnSaveJson.Padding = New-Object System.Windows.Forms.Padding(8, 4, 8, 4)

$btnHelp = New-Object System.Windows.Forms.Button
$btnHelp.Text = "Ajuda (F1)"
$btnHelp.AutoSize = $true
$btnHelp.Padding = New-Object System.Windows.Forms.Padding(8, 4, 8, 4)

$btnCompile = New-Object System.Windows.Forms.Button
$btnCompile.Text = "Compilar EXE (F5)"
$btnCompile.AutoSize = $true
$btnCompile.Padding = New-Object System.Windows.Forms.Padding(18, 5, 18, 5)
$btnCompile.Font = New-Object System.Drawing.Font("Segoe UI", 9.5, [System.Drawing.FontStyle]::Bold)
$btnCompile.BackColor = [System.Drawing.Color]::FromArgb(0, 120, 215)
$btnCompile.ForeColor = [System.Drawing.Color]::White
$btnCompile.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
$btnCompile.FlatAppearance.BorderSize = 0

$pnlButtons.Controls.Add($btnOpenFolder, 0, 0)
$pnlButtons.Controls.Add($btnOpenJson, 1, 0)
$pnlButtons.Controls.Add($btnSaveJson, 2, 0)
$pnlButtons.Controls.Add($btnHelp, 3, 0)
$pnlButtons.Controls.Add($btnCompile, 5, 0)
$mainLayout.Controls.Add($pnlButtons, 0, 5)

# ==============================================================================
# 4. LÒGICA D'ESTAT, CÀRREGA I DESAT DE JSON
# ==============================================================================
function Write-Log {
    param([string]$Message)
    $ts = (Get-Date).ToString("HH:mm:ss")
    $txtLog.AppendText("[$ts] $Message`r`n")
}

function Update-NextVersionPreview {
    $next = Get-BumpedVersion -CurrentVersion $txtVersion.Text -BumpMode $cmbBump.SelectedItem
    $lblNextVer.Text = "Propera: $next"
}

function Get-CurrentConfigObject {
    param([string]$Ps1Path, [string]$VersionOverride = $null)
    $ver = if ($VersionOverride) { Normalize-Version $VersionOverride } else { Normalize-Version $txtVersion.Text }
    return [ordered]@{
        version      = $ver
        bumpMode     = [string]$cmbBump.SelectedItem
        title        = $txtTitle.Text.Trim()
        product      = $txtProduct.Text.Trim()
        description  = $txtDescription.Text.Trim()
        company      = $txtCompany.Text.Trim()
        copyright    = $txtCopyright.Text.Trim()
        iconFile     = Format-IconPathForJson -IconFullPath $txtIcon.Text.Trim() -Ps1Path $Ps1Path
        options      = [ordered]@{
            noConsole     = $chkNoConsole.Checked
            DPIAware      = $chkDPIAware.Checked
            STA           = $chkSTA.Checked
            supportOS     = $chkSupportOS.Checked
            requireAdmin  = $chkRequireAdmin.Checked
            x64           = $chkX64.Checked
            longPaths     = $chkLongPaths.Checked
            noConfigfile  = $chkNoConfigFile.Checked
            autoFixPaths  = $chkAutoFixPaths.Checked
            useDistFolder = $chkUseDist.Checked
        }
        lastCompiled = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    }
}

function Save-ProjectJson {
    param([string]$Ps1Path, [string]$VersionOverride = $null)
    if ([string]::IsNullOrWhiteSpace($Ps1Path) -or -not (Test-Path -LiteralPath $Ps1Path)) { return }
    $useDist = $chkUseDist.Checked
    if ($useDist) {
        [void](Ensure-DistFolder -Ps1Path $Ps1Path)
    }
    $jsonPath = Get-JsonPathForPs1 -Ps1Path $Ps1Path -UseDist $useDist
    $cfg = Get-CurrentConfigObject -Ps1Path $Ps1Path -VersionOverride $VersionOverride
    $cfg | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $jsonPath -Encoding UTF8
    $displayPath = if ($useDist) { "dist\$([System.IO.Path]::GetFileName($jsonPath))" } else { [System.IO.Path]::GetFileName($jsonPath) }
    Write-Log "Configuració desada a: $displayPath"
    Update-GitIgnore -Ps1Path $Ps1Path -JsonPath $jsonPath -UseDist $useDist
}

function Load-Project {
    param([string]$Ps1Path)
    if (-not (Test-Path -LiteralPath $Ps1Path)) { return }

    $txtPs1.Text = $Ps1Path
    $dir          = [System.IO.Path]::GetDirectoryName($Ps1Path)
    $baseName     = [System.IO.Path]::GetFileNameWithoutExtension($Ps1Path)
    $distJsonPath = Get-JsonPathForPs1 -Ps1Path $Ps1Path -UseDist $true
    $rootJsonPath = Get-JsonPathForPs1 -Ps1Path $Ps1Path -UseDist $false
    $distExePath  = Get-ExePathForPs1  -Ps1Path $Ps1Path -UseDist $true
    $rootExePath  = Get-ExePathForPs1  -Ps1Path $Ps1Path -UseDist $false
    $icoPath      = Join-Path $dir "$baseName.ico"

    $jsonPath = $null
    $loadedFromDist = $false
    if (Test-Path -LiteralPath $distJsonPath) {
        $jsonPath = $distJsonPath
        $loadedFromDist = $true
    } elseif (Test-Path -LiteralPath $rootJsonPath) {
        $jsonPath = $rootJsonPath
    }

    $txtLog.Clear()
    Write-Log "Projecte carregat: $Ps1Path"

    if ($jsonPath) {
        try {
            $cfg = Get-Content -LiteralPath $jsonPath -Raw -Encoding UTF8 | ConvertFrom-Json
            $txtVersion.Text = Normalize-Version $cfg.version
            if ($cfg.bumpMode -and $cmbBump.Items.Contains($cfg.bumpMode)) {
                $cmbBump.SelectedItem = $cfg.bumpMode
            }
            $txtTitle.Text       = [string]$cfg.title
            $txtProduct.Text     = [string]$cfg.product
            $txtDescription.Text = [string]$cfg.description
            $txtCompany.Text     = [string]$cfg.company
            $txtCopyright.Text   = [string]$cfg.copyright
            $txtIcon.Text        = Resolve-IconPath -IconValue ([string]$cfg.iconFile) -Ps1Path $Ps1Path

            if ($null -ne $cfg.options) {
                $chkNoConsole.Checked    = [bool]$cfg.options.noConsole
                $chkDPIAware.Checked     = [bool]$cfg.options.DPIAware
                $chkSTA.Checked          = if ($null -ne $cfg.options.STA) { [bool]$cfg.options.STA } else { $true }
                $chkSupportOS.Checked    = [bool]$cfg.options.supportOS
                $chkRequireAdmin.Checked = [bool]$cfg.options.requireAdmin
                $chkX64.Checked          = [bool]$cfg.options.x64
                $chkLongPaths.Checked    = [bool]$cfg.options.longPaths
                $chkNoConfigFile.Checked = if ($null -ne $cfg.options.noConfigfile) { [bool]$cfg.options.noConfigfile } else { $true }
                $chkAutoFixPaths.Checked = [bool]$cfg.options.autoFixPaths
                $chkUseDist.Checked      = if ($null -ne $cfg.options.useDistFolder) { [bool]$cfg.options.useDistFolder } else { $loadedFromDist }
            } else {
                $chkUseDist.Checked = $loadedFromDist
            }

            $jsonDisplay = if ($loadedFromDist) { "dist\$([System.IO.Path]::GetFileName($jsonPath))" } else { [System.IO.Path]::GetFileName($jsonPath) }
            $lblStatus.Text = "Configuració carregada des de $jsonDisplay"
            $lblStatus.ForeColor = [System.Drawing.Color]::DarkGreen
            Write-Log "Carregat JSON existent des de $jsonDisplay ($($txtVersion.Text))."
        } catch {
            Write-Log "ERROR llegint el JSON: $($_.Exception.Message)"
            $lblStatus.Text = "Error llegint el JSON existent."
            $lblStatus.ForeColor = [System.Drawing.Color]::DarkRed
        }
    } else {
        $detectedNotes = @()
        $defaultUseDist = $false

        if (Test-Path -LiteralPath $distExePath) {
            $exeVer = (Get-Item -LiteralPath $distExePath).VersionInfo.FileVersion
            $txtVersion.Text = Normalize-Version $exeVer
            $defaultUseDist = $true
            $detectedNotes += "versió llegida de dist\$baseName.exe ($($txtVersion.Text))"
        } elseif (Test-Path -LiteralPath $rootExePath) {
            $exeVer = (Get-Item -LiteralPath $rootExePath).VersionInfo.FileVersion
            $txtVersion.Text = Normalize-Version $exeVer
            $detectedNotes += "versió llegida de l'EXE existent ($($txtVersion.Text))"
        } else {
            $txtVersion.Text = "1.0.0.0"
        }

        $txtTitle.Text       = $baseName
        $txtProduct.Text     = $baseName
        $txtDescription.Text = ""
        $txtCompany.Text     = ""
        $txtCopyright.Text   = "Copyright (c) $((Get-Date).Year)"

        if (Test-Path -LiteralPath $icoPath) {
            $txtIcon.Text = $icoPath
            $detectedNotes += "icona detectada ($baseName.ico)"
        } else {
            $txtIcon.Text = ""
        }

        $rawContent = Get-Content -LiteralPath $Ps1Path -Raw -ErrorAction SilentlyContinue

        $isGui      = ($rawContent -match 'System\.Windows\.Forms|PresentationFramework|WindowsBase|\.ShowDialog\s*\(|\[System\.Windows\.Forms\.Application\]::Run')
        $needsSta   = $isGui -or ($rawContent -match '-ComObject|Clipboard')
        $needsAdmin = ($rawContent -match '(?mi)^\s*#Requires\b.*-RunAsAdministrator\b')

        $chkNoConsole.Checked    = $isGui
        $chkDPIAware.Checked     = $isGui
        $chkSTA.Checked          = $needsSta
        $chkSupportOS.Checked    = $true
        $chkRequireAdmin.Checked = $needsAdmin
        $chkX64.Checked          = $false
        $chkLongPaths.Checked    = $false
        $chkNoConfigFile.Checked = $true
        $chkAutoFixPaths.Checked = $false
        $chkUseDist.Checked      = $defaultUseDist

        if ($isGui) {
            $detectedNotes += "GUI detectada (-noConsole, -DPIAware i -STA activats)"
        } elseif ($needsSta) {
            $detectedNotes += "consola amb COM/Clipboard (-STA activat)"
        } else {
            $detectedNotes += "script de consola detectat (-MTA)"
        }

        if ($needsAdmin) {
            $detectedNotes += "UAC detectat (-requireAdmin activat)"
        }

        $lblStatus.Text = "Nou projecte (sense JSON): " + ($detectedNotes -join " | ")
        $lblStatus.ForeColor = [System.Drawing.Color]::FromArgb(0, 102, 204)
        Write-Log "No s'ha trobat JSON. Inicialitzat automàticament: $($detectedNotes -join '; ')."
    }

    # Comprovació de compatibilitat de rutes amb ps2exe
    $pathWarnings = Get-Ps2ExePathWarnings -Ps1Path $Ps1Path
    if ($pathWarnings.Count -gt 0) {
        Write-Log "------------------------------------------------------------"
        foreach ($w in $pathWarnings) {
            Write-Log $w
        }
        if ($pathWarnings | Where-Object { $_ -like "AVÍS*" }) {
            Write-Log "RECOMANACIÓ: Activa 'Auto-corregir rutes incompatibles (AST)' o afegeix un fallback manual."
            $lblStatus.Text = "Atenció: s'han detectat rutes potencialment incompatibles amb ps2exe (revisa el registre)."
            $lblStatus.ForeColor = [System.Drawing.Color]::DarkOrange
        }
    } else {
        Write-Log "Compatibilitat de rutes: OK (no s'han detectat variables problemàtiques)."
    }

    Update-NextVersionPreview
}

# ==============================================================================
# 5. FINESTRA D'AJUDA I INSTAL·LACIÓ DE PS2EXE
# ==============================================================================
function Show-Ps2ExeHelpDialog {
    $helpForm = New-Object System.Windows.Forms.Form
    $helpForm.Text = "Ajuda — Instal·lació de ps2exe"
    $helpForm.Size = New-Object System.Drawing.Size(600, 460)
    $helpForm.MinimumSize = New-Object System.Drawing.Size(520, 400)
    $helpForm.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterParent
    $helpForm.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::Dpi
    $helpForm.AutoScaleDimensions = New-Object System.Drawing.SizeF(96, 96)
    $helpForm.Font = New-Object System.Drawing.Font("Segoe UI", 9.5)
    $helpForm.Padding = New-Object System.Windows.Forms.Padding(14)

    $layout = New-Object System.Windows.Forms.TableLayoutPanel
    $layout.Dock = [System.Windows.Forms.DockStyle]::Fill
    $layout.ColumnCount = 1
    $layout.RowCount = 4
    [void]$layout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
    [void]$layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
    [void]$layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
    $helpForm.Controls.Add($layout)

    $lblModStatus = New-Object System.Windows.Forms.Label
    $lblModStatus.AutoSize = $true
    $lblModStatus.Font = New-Object System.Drawing.Font("Segoe UI", 9.5, [System.Drawing.FontStyle]::Bold)
    $lblModStatus.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 10)

    $txtInfo = New-Object System.Windows.Forms.TextBox
    $txtInfo.Multiline = $true
    $txtInfo.ReadOnly = $true
    $txtInfo.TabStop = $false
    $txtInfo.ScrollBars = [System.Windows.Forms.ScrollBars]::Vertical
    $txtInfo.Dock = [System.Windows.Forms.DockStyle]::Fill
    $txtInfo.BackColor = [System.Drawing.SystemColors]::Window
    $txtInfo.Text = @"
Per compilar scripts .ps1 a .exe cal tenir instal·lat el mòdul 'ps2exe' de la PowerShell Gallery.

INSTAL·LACIÓ AUTOMÀTICA:
Prem el botó 'Instal·lar / Actualitzar ps2exe' de sota per obrir una consola de PowerShell i fer el procés automàticament. Quan la consola es tanqui, l'estat s'actualitzarà aquí mateix.

PASSOS MANUALS:
1. Obre una finestra de PowerShell (no cal ser administrador).
2. Executa la comanda d'instal·lació que tens a sota.
3. Si et pregunta per instal·lar 'NuGet' o confiar en 'PSGallery', respon 'S' (o 'Y').

POSSIBLE ERROR DE POLÍTICA D'EXECUCIÓ:
Si PowerShell bloqueja la càrrega del mòdul, executa primer:
Set-ExecutionPolicy -ExecutionPolicy RemoteSigned -Scope CurrentUser

DRECERES DE TECLAT:
- F5 o Ctrl+B : Compilar EXE
- Ctrl+S      : Desar JSON
- F1          : Obrir aquesta ajuda
- Esc         : Tancar la finestra
"@

    $txtCmd = New-Object System.Windows.Forms.TextBox
    $txtCmd.ReadOnly = $true
    $txtCmd.Dock = [System.Windows.Forms.DockStyle]::Fill
    $txtCmd.Font = New-Object System.Drawing.Font("Consolas", 10)
    $txtCmd.BackColor = [System.Drawing.Color]::FromArgb(242, 244, 247)
    $txtCmd.Margin = New-Object System.Windows.Forms.Padding(0, 10, 0, 10)

    $pnlBottom = New-Object System.Windows.Forms.FlowLayoutPanel
    $pnlBottom.Dock = [System.Windows.Forms.DockStyle]::Fill
    $pnlBottom.AutoSize = $true
    $pnlBottom.FlowDirection = [System.Windows.Forms.FlowDirection]::RightToLeft

    $btnClose = New-Object System.Windows.Forms.Button
    $btnClose.Text = "Tancar"
    $btnClose.AutoSize = $true
    $btnClose.Padding = New-Object System.Windows.Forms.Padding(12, 4, 12, 4)
    $btnClose.DialogResult = [System.Windows.Forms.DialogResult]::OK

    $btnCopy = New-Object System.Windows.Forms.Button
    $btnCopy.Text = "Copiar comanda"
    $btnCopy.AutoSize = $true
    $btnCopy.Padding = New-Object System.Windows.Forms.Padding(12, 4, 12, 4)

    $btnInstall = New-Object System.Windows.Forms.Button
    $btnInstall.AutoSize = $true
    $btnInstall.Padding = New-Object System.Windows.Forms.Padding(12, 4, 12, 4)
    $btnInstall.Font = New-Object System.Drawing.Font("Segoe UI", 9.5, [System.Drawing.FontStyle]::Bold)
    $btnInstall.BackColor = [System.Drawing.Color]::FromArgb(0, 120, 215)
    $btnInstall.ForeColor = [System.Drawing.Color]::White
    $btnInstall.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $btnInstall.FlatAppearance.BorderSize = 0

    $script:isPs2ExeInstalled = $false
    $refreshStatus = {
        $mod = Get-Module -ListAvailable -Name ps2exe | Sort-Object Version -Descending | Select-Object -First 1
        if ($mod) {
            $script:isPs2ExeInstalled = $true
            $lblModStatus.Text = "Estat actual: ps2exe està instal·lat (versió $($mod.Version))."
            $lblModStatus.ForeColor = [System.Drawing.Color]::DarkGreen
            $btnInstall.Text = "Actualitzar ps2exe"
            $txtCmd.Text = "Update-Module -Name ps2exe"
            Import-Module ps2exe -ErrorAction SilentlyContinue
        } else {
            $script:isPs2ExeInstalled = $false
            $lblModStatus.Text = "Estat actual: ps2exe NO està instal·lat en aquest equip."
            $lblModStatus.ForeColor = [System.Drawing.Color]::DarkRed
            $btnInstall.Text = "Instal·lar ps2exe"
            $txtCmd.Text = "Install-Module -Name ps2exe -Scope CurrentUser"
        }
        $btnCopy.Text = "Copiar comanda"
    }

    & $refreshStatus

    $btnCopy.Add_Click({
        [System.Windows.Forms.Clipboard]::SetText($txtCmd.Text)
        $btnCopy.Text = "Copiada!"
    })

    $btnInstall.Add_Click({
        $btnInstall.Enabled = $false
        $btnClose.Enabled = $false
        $helpForm.Cursor = [System.Windows.Forms.Cursors]::WaitCursor

        if ($script:isPs2ExeInstalled) {
            $psCommand = @'
Write-Host 'Actualitzant el mòdul ps2exe...' -ForegroundColor Cyan
try {
    Update-Module -Name ps2exe -ErrorAction Stop
    Write-Host 'Actualització completada correctament!' -ForegroundColor Green
} catch {
    Write-Host 'Provant instal·lació neta (Scope CurrentUser)...' -ForegroundColor Yellow
    Install-Module -Name ps2exe -Scope CurrentUser -Force
}
Write-Host ''
Read-Host "Prem Enter per tancar aquesta finestra i refrescar l'estat"
'@
        } else {
            $psCommand = @'
Write-Host 'Instal·lant el mòdul ps2exe (Scope CurrentUser)...' -ForegroundColor Cyan
try {
    Install-Module -Name ps2exe -Scope CurrentUser -AllowClobber -ErrorAction Stop
    Write-Host 'Instal·lació completada correctament!' -ForegroundColor Green
} catch {
    Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
}
Write-Host ''
Read-Host "Prem Enter per tancar aquesta finestra i refrescar l'estat"
'@
        }

        $encodedCmd = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($psCommand))

        try {
            $lblModStatus.Text = "Executant operació a la consola de PowerShell..."
            $lblModStatus.ForeColor = [System.Drawing.Color]::FromArgb(0, 102, 204)

            $proc = Start-Process -FilePath "powershell.exe" `
                -ArgumentList "-NoProfile -ExecutionPolicy Bypass -EncodedCommand $encodedCmd" `
                -PassThru

            while (-not $proc.HasExited) {
                [System.Windows.Forms.Application]::DoEvents()
                Start-Sleep -Milliseconds 150
            }
        } catch {
            [System.Windows.Forms.MessageBox]::Show(
                "No s'ha pogut obrir PowerShell:`n$($_.Exception.Message)",
                "Error", "OK", "Error"
            ) | Out-Null
        } finally {
            & $refreshStatus
            $btnInstall.Enabled = $true
            $btnClose.Enabled = $true
            $helpForm.Cursor = [System.Windows.Forms.Cursors]::Default
        }
    })

    $pnlBottom.Controls.Add($btnClose)
    $pnlBottom.Controls.Add($btnCopy)
    $pnlBottom.Controls.Add($btnInstall)

    $layout.Controls.Add($lblModStatus, 0, 0)
    $layout.Controls.Add($txtInfo, 0, 1)
    $layout.Controls.Add($txtCmd, 0, 2)
    $layout.Controls.Add($pnlBottom, 0, 3)

    $helpForm.AcceptButton = $btnClose
    $helpForm.CancelButton = $btnClose
    $helpForm.Add_Shown({
        $txtInfo.SelectionLength = 0
        $btnClose.Focus()
    })

    [void]$helpForm.ShowDialog($form)
    $helpForm.Dispose()
}

# ==============================================================================
# 6. ESDEVENIMENTS I DRECERES DE TECLAT
# ==============================================================================
$txtVersion.Add_TextChanged({ Update-NextVersionPreview })
$cmbBump.Add_SelectedIndexChanged({ Update-NextVersionPreview })

$form.KeyPreview = $true
$form.Add_KeyDown({
    if ($_.KeyCode -eq [System.Windows.Forms.Keys]::Escape) {
        $form.Close()
    }
    elseif ($_.KeyCode -eq [System.Windows.Forms.Keys]::F5 -or ($_.Control -and $_.KeyCode -eq [System.Windows.Forms.Keys]::B)) {
        $_.SuppressKeyPress = $true
        if ($btnCompile.Enabled) { $btnCompile.PerformClick() }
    }
    elseif ($_.Control -and $_.KeyCode -eq [System.Windows.Forms.Keys]::S) {
        $_.SuppressKeyPress = $true
        $btnSaveJson.PerformClick()
    }
    elseif ($_.KeyCode -eq [System.Windows.Forms.Keys]::F1) {
        $_.SuppressKeyPress = $true
        $btnHelp.PerformClick()
    }
})

$form.Add_DragEnter({
    if ($_.Data.GetDataPresent([System.Windows.Forms.DataFormats]::FileDrop)) {
        $files = $_.Data.GetData([System.Windows.Forms.DataFormats]::FileDrop)
        $ext = [System.IO.Path]::GetExtension($files[0]).ToLowerInvariant()
        if ($ext -eq ".ps1" -or $ext -eq ".ico") {
            $_.Effect = [System.Windows.Forms.DragDropEffects]::Copy
            return
        }
    }
    $_.Effect = [System.Windows.Forms.DragDropEffects]::None
})

$form.Add_DragDrop({
    $files = $_.Data.GetData([System.Windows.Forms.DataFormats]::FileDrop)
    foreach ($f in $files) {
        $ext = [System.IO.Path]::GetExtension($f).ToLowerInvariant()
        if ($ext -eq ".ps1") {
            Load-Project -Ps1Path $f
        } elseif ($ext -eq ".ico") {
            $txtIcon.Text = $f
            Write-Log "Icona assignada per Drag & Drop: $f"
        }
    }
})

$btnBrowsePs1.Add_Click({
    $ofd = New-Object System.Windows.Forms.OpenFileDialog
    $ofd.Filter = "Scripts PowerShell (*.ps1)|*.ps1|Tots els fitxers (*.*)|*.*"
    $ofd.Title = "Selecciona l'script PowerShell"
    if ($ofd.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
        Load-Project -Ps1Path $ofd.FileName
    }
})

$btnBrowseIcon.Add_Click({
    $ofd = New-Object System.Windows.Forms.OpenFileDialog
    $ofd.Filter = "Icones (*.ico)|*.ico"
    $ofd.Title = "Selecciona la icona de l'executable"
    if (-not [string]::IsNullOrWhiteSpace($txtPs1.Text)) {
        $ofd.InitialDirectory = [System.IO.Path]::GetDirectoryName($txtPs1.Text)
    }
    if ($ofd.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
        $txtIcon.Text = $ofd.FileName
    }
})

$btnClearIcon.Add_Click({ $txtIcon.Text = "" })

$btnOpenFolder.Add_Click({
    if ([string]::IsNullOrWhiteSpace($txtPs1.Text) -or -not (Test-Path -LiteralPath $txtPs1.Text)) { return }
    if ($chkUseDist.Checked) {
        $distExe = Get-ExePathForPs1 -Ps1Path $txtPs1.Text -UseDist $true
        $distDir = Get-DistDirForPs1 $txtPs1.Text
        if (Test-Path -LiteralPath $distExe) {
            Start-Process explorer.exe -ArgumentList "/select,`"$distExe`""
            return
        } elseif (Test-Path -LiteralPath $distDir) {
            Start-Process explorer.exe -ArgumentList "`"$distDir`""
            return
        }
    }
    Start-Process explorer.exe -ArgumentList "/select,`"$($txtPs1.Text)`""
})

$btnOpenJson.Add_Click({
    if ([string]::IsNullOrWhiteSpace($txtPs1.Text)) { return }
    $jp = Get-JsonPathForPs1 -Ps1Path $txtPs1.Text -UseDist $chkUseDist.Checked
    if (-not (Test-Path -LiteralPath $jp)) {
        $altJp = Get-JsonPathForPs1 -Ps1Path $txtPs1.Text -UseDist (-not $chkUseDist.Checked)
        if (Test-Path -LiteralPath $altJp) { $jp = $altJp }
    }
    if (Test-Path -LiteralPath $jp) {
        Start-Process -FilePath $jp
    } else {
        [System.Windows.Forms.MessageBox]::Show("Encara no existeix el fitxer JSON. Prem 'Desar JSON' o compila el projecte.", "Informació", "OK", "Information") | Out-Null
    }
})

$btnSaveJson.Add_Click({
    if ([string]::IsNullOrWhiteSpace($txtPs1.Text)) { return }
    Save-ProjectJson -Ps1Path $txtPs1.Text
})

$btnHelp.Add_Click({ Show-Ps2ExeHelpDialog })

# COMPILAR EXE (en procés fill ocult + filtre CLIXML + còpia temporal AST + /dist opcional)
$btnCompile.Add_Click({
    $ps1Path = $txtPs1.Text.Trim()
    if ([string]::IsNullOrWhiteSpace($ps1Path) -or -not (Test-Path -LiteralPath $ps1Path)) {
        [System.Windows.Forms.MessageBox]::Show("Selecciona primer un fitxer .ps1 vàlid.", "Atenció", "OK", "Warning") | Out-Null
        return
    }

    if (-not (Get-Module -ListAvailable -Name ps2exe)) {
        Write-Log "ERROR: No s'ha trobat el mòdul 'ps2exe'. Obre 'Ajuda (F1)' per instal·lar-lo."
        $res = [System.Windows.Forms.MessageBox]::Show(
            "El mòdul 'ps2exe' no està instal·lat.`n`nVols obrir ara l'assistent d'ajuda per instal·lar-lo?",
            "Mòdul no trobat", "YesNo", "Warning"
        )
        if ($res -eq [System.Windows.Forms.DialogResult]::Yes) {
            Show-Ps2ExeHelpDialog
        }
        return
    }

    $useDist = $chkUseDist.Checked
    if ($useDist) {
        [void](Ensure-DistFolder -Ps1Path $ps1Path)
    }

    $exePath    = Get-ExePathForPs1 -Ps1Path $ps1Path -UseDist $useDist
    $exeDisplay = if ($useDist) { "dist\$([System.IO.Path]::GetFileName($exePath))" } else { [System.IO.Path]::GetFileName($exePath) }
    $targetVer  = Get-BumpedVersion -CurrentVersion $txtVersion.Text -BumpMode $cmbBump.SelectedItem

    Write-Log "------------------------------------------------------------"
    Write-Log "Iniciant compilació v$targetVer -> $exeDisplay"

    $inputForCompile = $ps1Path
    $tempPatchedPath = $null

    if ($chkAutoFixPaths.Checked) {
        $patchResult = New-PatchedPs1TempCopy -Ps1Path $ps1Path
        if ($patchResult.Error) {
            Write-Log "AVÍS AST: $($patchResult.Error). Es compilarà el fitxer original."
        } elseif ($patchResult.Count -gt 0) {
            $inputForCompile = $patchResult.TempPath
            $tempPatchedPath = $patchResult.TempPath
            Write-Log "AST: Corregides $($patchResult.Count) referència(es) de ruta a la còpia temporal."
        } else {
            Write-Log "AST: No s'han trobat rutes per corregir; es compila l'original."
        }
    }

    $params = @{
        inputFile  = $inputForCompile
        outputFile = $exePath
        version    = $targetVer
    }

    if (-not [string]::IsNullOrWhiteSpace($txtTitle.Text))       { $params['title']       = $txtTitle.Text.Trim() }
    if (-not [string]::IsNullOrWhiteSpace($txtProduct.Text))     { $params['product']     = $txtProduct.Text.Trim() }
    if (-not [string]::IsNullOrWhiteSpace($txtDescription.Text)) { $params['description'] = $txtDescription.Text.Trim() }
    if (-not [string]::IsNullOrWhiteSpace($txtCompany.Text))     { $params['company']     = $txtCompany.Text.Trim() }
    if (-not [string]::IsNullOrWhiteSpace($txtCopyright.Text))   { $params['copyright']   = $txtCopyright.Text.Trim() }

    $resolvedIcon = Resolve-IconPath -IconValue $txtIcon.Text.Trim() -Ps1Path $ps1Path
    if (-not [string]::IsNullOrWhiteSpace($resolvedIcon)) {
        if (Test-Path -LiteralPath $resolvedIcon) {
            $params['iconFile'] = $resolvedIcon
        } else {
            Write-Log "AVÍS: La icona indicada no existeix ($resolvedIcon). Es compilarà sense icona."
        }
    }

    if ($chkNoConsole.Checked)    { $params['noConsole']    = $true }
    if ($chkDPIAware.Checked)     { $params['DPIAware']     = $true }
    if ($chkSTA.Checked)          { $params['STA']          = $true } else { $params['MTA'] = $true }
    if ($chkSupportOS.Checked)    { $params['supportOS']    = $true }
    if ($chkRequireAdmin.Checked) { $params['requireAdmin'] = $true }
    if ($chkX64.Checked)          { $params['x64']          = $true }
    if ($chkLongPaths.Checked)    { $params['longPaths']    = $true }
    if ($chkNoConfigFile.Checked) { $params['noConfigfile'] = $true }

    $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
    $btnCompile.Enabled = $false
    [System.Windows.Forms.Application]::DoEvents()

    try {
        $paramsJson = $params | ConvertTo-Json -Compress
        $runnerScript = @"
`$ProgressPreference = 'SilentlyContinue'
`$ErrorActionPreference = 'Stop'
`$raw = ConvertFrom-Json @'
$paramsJson
'@
`$splat = @{}
foreach (`$prop in `$raw.PSObject.Properties) {
    `$splat[`$prop.Name] = `$prop.Value
}
Invoke-ps2exe @splat
"@
        $encodedRunner = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($runnerScript))

        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = "powershell.exe"
        $psi.Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $encodedRunner"
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true

        $proc = [System.Diagnostics.Process]::Start($psi)
        while (-not $proc.HasExited) {
            [System.Windows.Forms.Application]::DoEvents()
            Start-Sleep -Milliseconds 100
        }

        $stdOut = $proc.StandardOutput.ReadToEnd()
        $stdErr = $proc.StandardError.ReadToEnd()

        if (-not [string]::IsNullOrWhiteSpace($stdOut)) {
            foreach ($line in ($stdOut -split "`r?`n")) {
                if ($line.Trim()) { Write-Log $line }
            }
        }
        if (-not [string]::IsNullOrWhiteSpace($stdErr)) {
            foreach ($line in ($stdErr -split "`r?`n")) {
                $cleanLine = $line.Trim()
                if (-not $cleanLine -or $cleanLine -eq '#< CLIXML' -or ($cleanLine -like '<Objs*' -and $cleanLine -notmatch 'S="Error"')) {
                    continue
                }
                Write-Log "ERROR: $cleanLine"
            }
        }

        if ($proc.ExitCode -eq 0 -and (Test-Path -LiteralPath $exePath)) {
            $txtVersion.Text = $targetVer
            Update-NextVersionPreview
            Save-ProjectJson -Ps1Path $ps1Path -VersionOverride $targetVer
            $lblStatus.Text = "Compilat correctament: v$targetVer ($exeDisplay)"
            $lblStatus.ForeColor = [System.Drawing.Color]::DarkGreen
            Write-Log "ÈXIT: Executable generat a $exePath"
        } else {
            Write-Log "ERROR: La compilació ha fallat (codi de sortida: $($proc.ExitCode))."
            $lblStatus.Text = "Error durant la compilació."
            $lblStatus.ForeColor = [System.Drawing.Color]::DarkRed
        }
    } catch {
        Write-Log "EXCEPCIÓ: $($_.Exception.Message)"
        $lblStatus.Text = "Error durant la compilació."
        $lblStatus.ForeColor = [System.Drawing.Color]::DarkRed
    } finally {
        if ($tempPatchedPath -and (Test-Path -LiteralPath $tempPatchedPath)) {
            Remove-Item -LiteralPath $tempPatchedPath -Force -ErrorAction SilentlyContinue
            Write-Log "Còpia temporal eliminada."
        }
        $btnCompile.Enabled = $true
        $form.Cursor = [System.Windows.Forms.Cursors]::Default
    }
})

# Permet obrir-lo arrossegant un .ps1 sobre l'EXE o passant-lo per argument
if ($args.Count -gt 0 -and (Test-Path -LiteralPath $args[0])) {
    $script:initialPs1 = $args[0]
    $form.Add_Shown({ Load-Project -Ps1Path $script:initialPs1 })
}

[void]$form.ShowDialog()
