param(
    [switch]$AutoRun,         # Executa directament sense obrir el formulari
    [string]$ProfileName = "" # Opcional amb -AutoRun: nom del perfil (per defecte el predefinit o l'últim usat)
)

# --- Un sol bloc C# (High-DPI + Detecció de consola + Execució asíncrona sense finestra) ---
if (-not ("RcloneHostHelper" -as [type])) {
    Add-Type -ReferencedAssemblies @("System.dll") -TypeDefinition @"
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;

public static class RcloneHostHelper {
    [DllImport("user32.dll")]
    private static extern bool SetProcessDpiAwarenessContext(IntPtr dpiContext);

    [DllImport("user32.dll")]
    private static extern bool SetProcessDPIAware();

    [DllImport("kernel32.dll")]
    private static extern IntPtr GetConsoleWindow();

    public static void EnableDpiAwareness() {
        try {
            if (!SetProcessDpiAwarenessContext(new IntPtr(-4))) {
                SetProcessDPIAware();
            }
        } catch {
            try { SetProcessDPIAware(); } catch { }
        }
    }

    public static bool HasConsole() {
        try {
            return GetConsoleWindow() != IntPtr.Zero;
        } catch {
            return false;
        }
    }

    public static string RunCapture(string fileName, string arguments, out int exitCode) {
        var psi = new ProcessStartInfo();
        psi.FileName = fileName;
        psi.Arguments = arguments;
        psi.UseShellExecute = false;
        psi.CreateNoWindow = true;
        psi.RedirectStandardOutput = true;
        psi.RedirectStandardError = true;
        psi.StandardOutputEncoding = Encoding.UTF8;
        psi.StandardErrorEncoding = Encoding.UTF8;

        using (var p = new Process()) {
            p.StartInfo = psi;
            p.Start();
            string stdout = p.StandardOutput.ReadToEnd();
            string stderr = p.StandardError.ReadToEnd();
            p.WaitForExit();
            exitCode = p.ExitCode;
            return string.IsNullOrEmpty(stdout) ? stderr : stdout;
        }
    }
}

public class RcloneRunner {
    private Process _proc;
    private readonly ConcurrentQueue<string> _queue = new ConcurrentQueue<string>();
    private volatile bool _outDone = true;
    private volatile bool _errDone = true;

    public bool IsRunning {
        get { return _proc != null && !_proc.HasExited; }
    }

    public bool IsCompleted {
        get { return _proc != null && _proc.HasExited && _outDone && _errDone; }
    }

    public int ExitCode {
        get { return (_proc != null && _proc.HasExited) ? _proc.ExitCode : -1; }
    }

    public void Start(string fileName, string arguments) {
        if (IsRunning) throw new InvalidOperationException("Ja hi ha un procés en execució.");
        string dummy;
        while (_queue.TryDequeue(out dummy)) { }

        _outDone = false;
        _errDone = false;

        var psi = new ProcessStartInfo();
        psi.FileName = fileName;
        psi.Arguments = arguments;
        psi.UseShellExecute = false;
        psi.CreateNoWindow = true;
        psi.RedirectStandardOutput = true;
        psi.RedirectStandardError = true;
        psi.StandardOutputEncoding = Encoding.UTF8;
        psi.StandardErrorEncoding = Encoding.UTF8;

        _proc = new Process();
        _proc.StartInfo = psi;

        _proc.OutputDataReceived += delegate(object s, DataReceivedEventArgs e) {
            if (e.Data == null) _outDone = true;
            else _queue.Enqueue(e.Data);
        };
        _proc.ErrorDataReceived += delegate(object s, DataReceivedEventArgs e) {
            if (e.Data == null) _errDone = true;
            else _queue.Enqueue(e.Data);
        };

        _proc.Start();
        _proc.BeginOutputReadLine();
        _proc.BeginErrorReadLine();
    }

    public string[] DrainLines() {
        var list = new List<string>();
        string line;
        while (_queue.TryDequeue(out line)) {
            list.Add(line);
        }
        return list.ToArray();
    }

    public void Stop() {
        try {
            if (_proc != null && !_proc.HasExited) _proc.Kill();
        } catch { }
    }

    public void DisposeProcess() {
        try {
            if (_proc != null) {
                _proc.Dispose();
                _proc = null;
            }
        } catch { }
    }
}
"@
}
[RcloneHostHelper]::EnableDpiAwareness()

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
try { [System.Windows.Forms.Application]::EnableVisualStyles() } catch { }

# Resol la carpeta real tant en .ps1 com compilat amb ps2exe
function Get-AppDirectory {
    if (-not [string]::IsNullOrWhiteSpace($PSScriptRoot)) {
        return $PSScriptRoot
    }
    if ($MyInvocation.MyCommand -and $MyInvocation.MyCommand.CommandType -eq "ExternalScript" -and $MyInvocation.MyCommand.Definition) {
        return (Split-Path -Parent -Path $MyInvocation.MyCommand.Definition)
    }
    try {
        $procPath = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
        if (-not [string]::IsNullOrWhiteSpace($procPath)) {
            $exeName = [System.IO.Path]::GetFileNameWithoutExtension($procPath)
            if ($exeName -notmatch '^(powershell|pwsh|powershell_ise)$') {
                return [System.IO.Path]::GetDirectoryName($procPath)
            }
        }
    } catch { }
    try {
        $baseDir = [System.AppDomain]::CurrentDomain.BaseDirectory
        if (-not [string]::IsNullOrWhiteSpace($baseDir)) {
            return $baseDir.TrimEnd('\', '/')
        }
    } catch { }
    return (Get-Location).Path
}

$ScriptDir = Get-AppDirectory
$ConfigPath = Join-Path $ScriptDir "rclone_config.json"
$script:LoadWarning = ""

function New-DefaultProfile ([string]$name = "Per defecte") {
    return [PSCustomObject]@{
        Name          = $name
        Tipus         = "SFTP"          # SFTP | Local
        CarpetaLocal  = ""
        Servidor      = ""
        Port          = "22"
        Usuari        = ""
        ClauSSH       = ""
        PassObscured  = ""
        CarpetaRemota = "/ruta/remota"  # En mode Local s'usa com a Carpeta B
        Mode          = "sync"
        Direccio      = "LocalToRemote" # LocalToRemote (A -> B) | RemoteToLocal (B -> A)
        Exclusions    = ".git/**, node_modules/**"
        Simulacio     = $true
    }
}

function Normalize-Profile ($prof, [string]$fallbackName = "Per defecte") {
    $def = New-DefaultProfile $fallbackName
    foreach ($prop in $def.PSObject.Properties) {
        if ($null -eq $prof.PSObject.Properties[$prop.Name]) {
            $prof | Add-Member -NotePropertyName $prop.Name -NotePropertyValue $prop.Value
        }
    }
    if ([string]::IsNullOrWhiteSpace($prof.Name)) { $prof.Name = $fallbackName }
    if ($prof.Tipus -ne "Local") { $prof.Tipus = "SFTP" }
    if ($prof.Direccio -ne "RemoteToLocal") { $prof.Direccio = "LocalToRemote" }
    if ($prof.Mode -ne "copy") { $prof.Mode = "sync" }
    return $prof
}

function Load-AppConfig {
    $profilesList = New-Object System.Collections.ArrayList
    $rclonePath = ""
    $defaultProfile = ""
    $lastProfile = "Per defecte"

    if (Test-Path -LiteralPath $ConfigPath -PathType Leaf) {
        try {
            $jsonText = [System.IO.File]::ReadAllText($ConfigPath, [System.Text.Encoding]::UTF8)
            $raw = $jsonText | ConvertFrom-Json

            if ($null -ne $raw.PSObject.Properties["Profiles"]) {
                $rclonePath = [string]$raw.RclonePath
                if ($null -ne $raw.PSObject.Properties["DefaultProfile"]) {
                    $defaultProfile = [string]$raw.DefaultProfile
                }
                if ($null -ne $raw.PSObject.Properties["LastProfile"]) {
                    $lastProfile = [string]$raw.LastProfile
                }
                foreach ($p in @($raw.Profiles)) {
                    if ($null -ne $p) {
                        [void]$profilesList.Add((Normalize-Profile $p))
                    }
                }
            } elseif ($null -ne $raw.PSObject.Properties["Servidor"]) {
                $rclonePath = [string]$raw.RclonePath
                $migrated = New-DefaultProfile "Per defecte"
                foreach ($prop in $migrated.PSObject.Properties) {
                    if ($prop.Name -ne "Name" -and $null -ne $raw.PSObject.Properties[$prop.Name]) {
                        $migrated.$($prop.Name) = $raw.$($prop.Name)
                    }
                }
                [void]$profilesList.Add((Normalize-Profile $migrated "Per defecte"))
                $lastProfile = "Per defecte"
            }
        } catch {
            $script:LoadWarning = "Avís: no s'ha pogut llegir rclone_config.json. S'ha carregat una configuració nova."
        }
    }

    if ($profilesList.Count -eq 0) {
        [void]$profilesList.Add((New-DefaultProfile "Per defecte"))
        $lastProfile = "Per defecte"
    }

    return [PSCustomObject]@{
        RclonePath     = $rclonePath
        DefaultProfile = $defaultProfile
        LastProfile    = $lastProfile
        Profiles       = $profilesList
    }
}

function Save-AppConfigToDisk ($appCfg) {
    $payload = [PSCustomObject]@{
        RclonePath     = $appCfg.RclonePath
        DefaultProfile = $appCfg.DefaultProfile
        LastProfile    = $appCfg.LastProfile
        Profiles       = @($appCfg.Profiles.ToArray())
    }
    $jsonText = $payload | ConvertTo-Json -Depth 5
    [System.IO.File]::WriteAllText($ConfigPath, $jsonText, (New-Object System.Text.UTF8Encoding($false)))
}

function Get-StartupProfileName ($appCfg) {
    if (-not [string]::IsNullOrWhiteSpace($appCfg.DefaultProfile)) {
        $matchDef = $appCfg.Profiles | Where-Object { $_.Name -ieq $appCfg.DefaultProfile } | Select-Object -First 1
        if ($matchDef) { return $matchDef.Name }
    }
    if (-not [string]::IsNullOrWhiteSpace($appCfg.LastProfile)) {
        $matchLast = $appCfg.Profiles | Where-Object { $_.Name -ieq $appCfg.LastProfile } | Select-Object -First 1
        if ($matchLast) { return $matchLast.Name }
    }
    return $appCfg.Profiles[0].Name
}

function Get-DirectionLabel ($prof) {
    if ($prof.Tipus -eq "Local") {
        if ($prof.Direccio -eq "RemoteToLocal") { return "Carpeta B -> Carpeta A" }
        return "Carpeta A -> Carpeta B"
    }
    if ($prof.Direccio -eq "RemoteToLocal") { return "Servidor -> Local (Baixar)" }
    return "Local -> Servidor (Pujar)"
}

function Format-WinArg ([string]$arg) {
    if ([string]::IsNullOrEmpty($arg)) { return '""' }
    $escaped = $arg -replace '(\\*)"', '$1$1\"'
    $escaped = $escaped -replace '(\\+)$', '$1$1'
    return '"' + $escaped + '"'
}

function Build-RcloneArgs ($prof, [switch]$ForGui) {
    if ($prof.Tipus -eq "Local") {
        if ($prof.Direccio -eq "RemoteToLocal") {
            $src = $prof.CarpetaRemota
            $dst = $prof.CarpetaLocal
        } else {
            $src = $prof.CarpetaLocal
            $dst = $prof.CarpetaRemota
        }

        $list = @(
            $prof.Mode,
            $src,
            $dst
        )
    } else {
        $remoteSpec = ":sftp:$($prof.CarpetaRemota)"
        if ($prof.Direccio -eq "RemoteToLocal") {
            $src = $remoteSpec
            $dst = $prof.CarpetaLocal
        } else {
            $src = $prof.CarpetaLocal
            $dst = $remoteSpec
        }

        $list = @(
            $prof.Mode,
            $src,
            $dst,
            "--sftp-host", $prof.Servidor,
            "--sftp-user", $prof.Usuari,
            "--sftp-port", $prof.Port
        )

        if (-not [string]::IsNullOrWhiteSpace($prof.ClauSSH)) {
            $list += @("--sftp-key-file", $prof.ClauSSH)
        } elseif (-not [string]::IsNullOrWhiteSpace($prof.PassObscured)) {
            $list += @("--sftp-pass", $prof.PassObscured)
        }
    }

    if ($ForGui) {
        $list += @("--stats", "1s", "--stats-one-line", "-v")
    } else {
        $list += "--progress"
    }

    if (-not [string]::IsNullOrWhiteSpace($prof.Exclusions)) {
        foreach ($item in ($prof.Exclusions -split ",")) {
            $clean = $item.Trim()
            if ($clean) { $list += @("--exclude", $clean) }
        }
    }

    if ($prof.Simulacio) { $list += "--dry-run" }
    return $list
}

$script:AppConfig = Load-AppConfig

# Mode desatès (-AutoRun [-ProfileName "Nom"]) compatible amb consola i -noConsole
if ($AutoRun) {
    $hasConsole = [RcloneHostHelper]::HasConsole()
    $targetName = if ($ProfileName) { $ProfileName } else { Get-StartupProfileName $script:AppConfig }
    $prof = $script:AppConfig.Profiles | Where-Object { $_.Name -ieq $targetName } | Select-Object -First 1

    if (-not $prof) {
        if ($hasConsole) { Write-Error "No s'ha trobat el perfil '$targetName' a $ConfigPath." }
        exit 1
    }
    if (-not (Test-Path -LiteralPath $script:AppConfig.RclonePath -PathType Leaf)) {
        if ($hasConsole) { Write-Error "No s'ha trobat rclone.exe a: $($script:AppConfig.RclonePath)" }
        exit 1
    }

    if ($hasConsole) {
        $argsList = Build-RcloneArgs $prof
        & $script:AppConfig.RclonePath @argsList
        exit $LASTEXITCODE
    } else {
        $argsList = Build-RcloneArgs $prof -ForGui
        $argString = ($argsList | ForEach-Object { Format-WinArg $_ }) -join " "
        $code = 0
        $null = [RcloneHostHelper]::RunCapture($script:AppConfig.RclonePath, $argString, [ref]$code)
        exit $code
    }
}

# Diàleg auxiliar High-DPI per crear o renombrar un perfil
function Show-ProfileNameDialog ([string]$title, [string]$prompt, [string]$defaultText = "") {
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.SuspendLayout()
    $dlg.Text = $title
    $dlg.StartPosition = "CenterParent"
    $dlg.FormBorderStyle = "FixedDialog"
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false
    $dlg.Font = New-Object System.Drawing.Font("Segoe UI", 9)

    $tlp = New-Object System.Windows.Forms.TableLayoutPanel
    $tlp.Dock = "Fill"
    $tlp.Padding = New-Object System.Windows.Forms.Padding(14, 12, 14, 12)
    $tlp.ColumnCount = 1
    $tlp.RowCount = 3
    [void]$tlp.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    [void]$tlp.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
    [void]$tlp.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
    [void]$tlp.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))

    $lbl = New-Object System.Windows.Forms.Label
    $lbl.Text = $prompt
    $lbl.AutoSize = $true
    $lbl.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 6)
    $tlp.Controls.Add($lbl, 0, 0)

    $txt = New-Object System.Windows.Forms.TextBox
    $txt.Text = $defaultText
    $txt.Anchor = "Left, Right"
    $txt.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 12)
    $tlp.Controls.Add($txt, 0, 1)

    $flp = New-Object System.Windows.Forms.FlowLayoutPanel
    $flp.FlowDirection = "RightToLeft"
    $flp.AutoSize = $true
    $flp.Dock = "Fill"
    $flp.Margin = New-Object System.Windows.Forms.Padding(0)

    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Text = "Cancel·lar"
    $btnCancel.AutoSize = $true
    $btnCancel.Padding = New-Object System.Windows.Forms.Padding(8, 2, 8, 2)
    $btnCancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $flp.Controls.Add($btnCancel)

    $btnOk = New-Object System.Windows.Forms.Button
    $btnOk.Text = "Acceptar"
    $btnOk.AutoSize = $true
    $btnOk.Padding = New-Object System.Windows.Forms.Padding(8, 2, 8, 2)
    $btnOk.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $flp.Controls.Add($btnOk)

    $tlp.Controls.Add($flp, 0, 2)
    $dlg.Controls.Add($tlp)

    $dlg.AcceptButton = $btnOk
    $dlg.CancelButton = $btnCancel
    $dlg.AutoScaleDimensions = New-Object System.Drawing.SizeF(96, 96)
    $dlg.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::Dpi
    $dlg.ClientSize = New-Object System.Drawing.Size(380, 122)
    $dlg.ResumeLayout($false)
    $dlg.PerformLayout()

    $dlg.Add_Shown({
        [void]$txt.Focus()
        $txt.SelectAll()
    })

    $res = $dlg.ShowDialog($form)
    $val = $null
    if ($res -eq [System.Windows.Forms.DialogResult]::OK) {
        $val = $txt.Text.Trim()
    }
    $dlg.Dispose()
    return $val
}

# --- Construcció del formulari amb TableLayoutPanel ---
$anchorLR = [System.Windows.Forms.AnchorStyles]::Left -bor [System.Windows.Forms.AnchorStyles]::Right
$isStaThread = ([System.Threading.Thread]::CurrentThread.GetApartmentState() -eq [System.Threading.ApartmentState]::STA)

$form = New-Object System.Windows.Forms.Form
$form.SuspendLayout()
$form.Text = "Rclone Sync - SFTP i Carpetes Locals"
$form.StartPosition = "CenterScreen"
$form.FormBorderStyle = "Sizable"
$form.MaximizeBox = $true
$form.Font = New-Object System.Drawing.Font("Segoe UI", 9)

$fontRegular = New-Object System.Drawing.Font("Segoe UI", 9, [System.Drawing.FontStyle]::Regular)
$fontBold    = New-Object System.Drawing.Font("Segoe UI", 9, [System.Drawing.FontStyle]::Bold)

$inputControls = New-Object System.Collections.ArrayList
$sshControls   = New-Object System.Collections.ArrayList

function Enable-PathDrop ($textBox, [bool]$foldersOnly = $false) {
    if (-not $isStaThread) { return }
    $textBox.Tag = $foldersOnly
    $textBox.AllowDrop = $true
    $textBox.Add_DragEnter({
        param($s, $e)
        if ($e.Data.GetDataPresent([System.Windows.Forms.DataFormats]::FileDrop)) {
            $e.Effect = [System.Windows.Forms.DragDropEffects]::Copy
        }
    })
    $textBox.Add_DragDrop({
        param($s, $e)
        $dropped = $e.Data.GetData([System.Windows.Forms.DataFormats]::FileDrop)
        if ($dropped -and $dropped.Length -gt 0) {
            $path = $dropped[0]
            if ([bool]$s.Tag -and (Test-Path -LiteralPath $path -PathType Leaf)) {
                $path = Split-Path -Parent -Path $path
            }
            $s.Text = $path
        }
    })
}

function New-RowLabel ([string]$text, [bool]$isBold = $false) {
    $lbl = New-Object System.Windows.Forms.Label
    $lbl.Text = $text
    $lbl.AutoSize = $true
    $lbl.Anchor = [System.Windows.Forms.AnchorStyles]::Left
    $lbl.Margin = New-Object System.Windows.Forms.Padding(0, 5, 10, 5)
    if ($isBold) { $lbl.Font = $fontBold }
    return $lbl
}

function New-InlineGrid ([int]$cols) {
    $g = New-Object System.Windows.Forms.TableLayoutPanel
    $g.ColumnCount = $cols
    $g.RowCount = 1
    $g.AutoSize = $true
    $g.AutoSizeMode = [System.Windows.Forms.AutoSizeMode]::GrowAndShrink
    $g.Anchor = $anchorLR
    $g.Margin = New-Object System.Windows.Forms.Padding(0)
    $g.Padding = New-Object System.Windows.Forms.Padding(0)
    [void]$g.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
    return $g
}

# Graella principal (19 files: formulari AutoSize, consola fila 16 al 100%)
$tlpRoot = New-Object System.Windows.Forms.TableLayoutPanel
$tlpRoot.SuspendLayout()
$tlpRoot.Dock = [System.Windows.Forms.DockStyle]::Fill
$tlpRoot.Padding = New-Object System.Windows.Forms.Padding(16, 12, 16, 12)
$tlpRoot.ColumnCount = 2
$tlpRoot.RowCount = 19
[void]$tlpRoot.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$tlpRoot.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))

for ($r = 0; $r -lt 19; $r++) {
    if ($r -eq 16) {
        [void]$tlpRoot.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    } else {
        [void]$tlpRoot.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
    }
}

function Add-FieldRow ([int]$row, [string]$labelText, [string]$defaultValue, [bool]$withBrowse = $false, [bool]$isPassword = $false) {
    $lbl = New-RowLabel $labelText
    $tlpRoot.Controls.Add($lbl, 0, $row)

    $txt = New-Object System.Windows.Forms.TextBox
    $txt.Text = $defaultValue
    $txt.Anchor = $anchorLR
    if ($isPassword) { $txt.UseSystemPasswordChar = $true }
    [void]$inputControls.Add($txt)

    $btn = $null
    if ($withBrowse) {
        $g = New-InlineGrid 2
        [void]$g.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
        [void]$g.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))

        $txt.Margin = New-Object System.Windows.Forms.Padding(0, 3, 6, 3)
        $g.Controls.Add($txt, 0, 0)

        $btn = New-Object System.Windows.Forms.Button
        $btn.Text = "Examinar..."
        $btn.AutoSize = $true
        $btn.Padding = New-Object System.Windows.Forms.Padding(6, 1, 6, 1)
        $btn.Anchor = [System.Windows.Forms.AnchorStyles]::Left
        $btn.Margin = New-Object System.Windows.Forms.Padding(0, 2, 0, 2)
        $g.Controls.Add($btn, 1, 0)
        [void]$inputControls.Add($btn)

        $tlpRoot.Controls.Add($g, 1, $row)
    } else {
        $txt.Margin = New-Object System.Windows.Forms.Padding(0, 3, 0, 3)
        $tlpRoot.Controls.Add($txt, 1, $row)
    }

    return @{ Label = $lbl; TextBox = $txt; Button = $btn }
}

# Fila 0: Selector de perfils + Nou / Renombrar / Eliminar
$tlpRoot.Controls.Add((New-RowLabel "Perfil:" $true), 0, 0)
$gProf = New-InlineGrid 4
[void]$gProf.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
[void]$gProf.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$gProf.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$gProf.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))

$cmbProfile = New-Object System.Windows.Forms.ComboBox
$cmbProfile.Anchor = $anchorLR
$cmbProfile.DropDownStyle = "DropDownList"
$cmbProfile.Margin = New-Object System.Windows.Forms.Padding(0, 3, 6, 3)
$gProf.Controls.Add($cmbProfile, 0, 0)
[void]$inputControls.Add($cmbProfile)

$btnNewProf = New-Object System.Windows.Forms.Button
$btnNewProf.Text = "Nou..."
$btnNewProf.AutoSize = $true
$btnNewProf.Padding = New-Object System.Windows.Forms.Padding(6, 1, 6, 1)
$btnNewProf.Margin = New-Object System.Windows.Forms.Padding(0, 2, 6, 2)
$gProf.Controls.Add($btnNewProf, 1, 0)
[void]$inputControls.Add($btnNewProf)

$btnRenProf = New-Object System.Windows.Forms.Button
$btnRenProf.Text = "Renombrar..."
$btnRenProf.AutoSize = $true
$btnRenProf.Padding = New-Object System.Windows.Forms.Padding(6, 1, 6, 1)
$btnRenProf.Margin = New-Object System.Windows.Forms.Padding(0, 2, 6, 2)
$gProf.Controls.Add($btnRenProf, 2, 0)
[void]$inputControls.Add($btnRenProf)

$btnDelProf = New-Object System.Windows.Forms.Button
$btnDelProf.Text = "Eliminar"
$btnDelProf.AutoSize = $true
$btnDelProf.Padding = New-Object System.Windows.Forms.Padding(6, 1, 6, 1)
$btnDelProf.Margin = New-Object System.Windows.Forms.Padding(0, 2, 0, 2)
$gProf.Controls.Add($btnDelProf, 3, 0)
[void]$inputControls.Add($btnDelProf)
$tlpRoot.Controls.Add($gProf, 1, 0)

# Fila 1: Perfil predefinit vs. últim usat
$chkDefaultProfile = New-Object System.Windows.Forms.CheckBox
$chkDefaultProfile.Text = "Carregar aquest perfil per defecte a l'inici (si cap està marcat, obre l'últim usat)"
$chkDefaultProfile.AutoSize = $true
$chkDefaultProfile.Anchor = [System.Windows.Forms.AnchorStyles]::Left
$chkDefaultProfile.Margin = New-Object System.Windows.Forms.Padding(0, 1, 0, 6)
$tlpRoot.Controls.Add($chkDefaultProfile, 1, 1)
[void]$inputControls.Add($chkDefaultProfile)

# Fila 2: Ruta rclone.exe
$fRclone = Add-FieldRow 2 "Ruta rclone.exe:" $script:AppConfig.RclonePath $true

# Fila 3: Tipus de perfil (SFTP vs Local)
$tlpRoot.Controls.Add((New-RowLabel "Tipus:"), 0, 3)
$cmbType = New-Object System.Windows.Forms.ComboBox
$cmbType.Anchor = $anchorLR
$cmbType.DropDownStyle = "DropDownList"
$cmbType.Margin = New-Object System.Windows.Forms.Padding(0, 3, 0, 3)
[void]$cmbType.Items.Add("SFTP (SSH remot)")
[void]$cmbType.Items.Add("Local (dues carpetes locals o de xarxa)")
$cmbType.SelectedIndex = 0
$tlpRoot.Controls.Add($cmbType, 1, 3)
[void]$inputControls.Add($cmbType)

# Fila 4: Carpeta local (A)
$fLocal = Add-FieldRow 4 "Carpeta local:" "" $true

# Fila 5: Servidor + Port SSH
$lblHost = New-RowLabel "Servidor (Host/IP):"
$tlpRoot.Controls.Add($lblHost, 0, 5)
$gHost = New-InlineGrid 3
[void]$gHost.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
[void]$gHost.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$gHost.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))

$txtHost = New-Object System.Windows.Forms.TextBox
$txtHost.Anchor = $anchorLR
$txtHost.Margin = New-Object System.Windows.Forms.Padding(0, 3, 10, 3)
$gHost.Controls.Add($txtHost, 0, 0)
[void]$inputControls.Add($txtHost)
[void]$sshControls.Add($txtHost)

$lblPort = New-Object System.Windows.Forms.Label
$lblPort.Text = "Port:"
$lblPort.AutoSize = $true
$lblPort.Anchor = [System.Windows.Forms.AnchorStyles]::Left
$lblPort.Margin = New-Object System.Windows.Forms.Padding(0, 5, 6, 5)
$gHost.Controls.Add($lblPort, 1, 0)

$txtPort = New-Object System.Windows.Forms.TextBox
$txtPort.Width = 72
$txtPort.Anchor = [System.Windows.Forms.AnchorStyles]::Left
$txtPort.Margin = New-Object System.Windows.Forms.Padding(0, 3, 0, 3)
$gHost.Controls.Add($txtPort, 2, 0)
[void]$inputControls.Add($txtPort)
[void]$sshControls.Add($txtPort)
$tlpRoot.Controls.Add($gHost, 1, 5)

# Files 6 a 9: Usuari, Clau SSH, Contrasenya, Carpeta remota / Carpeta B
$fUser   = Add-FieldRow 6 "Usuari:"             ""
$fKey    = Add-FieldRow 7 "Clau SSH privada:"   "" $true
$fPass   = Add-FieldRow 8 "Contrasenya (opc.):" "" $false $true
$fRemote = Add-FieldRow 9 "Carpeta remota:"     "" $true

[void]$sshControls.Add($fUser.TextBox)
[void]$sshControls.Add($fKey.TextBox)
[void]$sshControls.Add($fKey.Button)
[void]$sshControls.Add($fPass.TextBox)

Enable-PathDrop $fRclone.TextBox $false
Enable-PathDrop $fLocal.TextBox  $true
Enable-PathDrop $fKey.TextBox    $false

# Arrossegar i deixar anar a Carpeta B (només actiu en mode Local)
if ($isStaThread) {
    $fRemote.TextBox.AllowDrop = $true
    $fRemote.TextBox.Add_DragEnter({
        param($s, $e)
        if ($cmbType.SelectedIndex -eq 1 -and $e.Data.GetDataPresent([System.Windows.Forms.DataFormats]::FileDrop)) {
            $e.Effect = [System.Windows.Forms.DragDropEffects]::Copy
        }
    })
    $fRemote.TextBox.Add_DragDrop({
        param($s, $e)
        if ($cmbType.SelectedIndex -ne 1) { return }
        $dropped = $e.Data.GetData([System.Windows.Forms.DataFormats]::FileDrop)
        if ($dropped -and $dropped.Length -gt 0) {
            $path = $dropped[0]
            if (Test-Path -LiteralPath $path -PathType Leaf) {
                $path = Split-Path -Parent -Path $path
            }
            $s.Text = $path
        }
    })
}

# Fila 10: Mode sync / copy
$tlpRoot.Controls.Add((New-RowLabel "Mode:"), 0, 10)
$cmbMode = New-Object System.Windows.Forms.ComboBox
$cmbMode.Anchor = $anchorLR
$cmbMode.DropDownStyle = "DropDownList"
$cmbMode.Margin = New-Object System.Windows.Forms.Padding(0, 3, 0, 3)
[void]$cmbMode.Items.Add("sync (mirall: esborra al destí el que no existeix a l'origen)")
[void]$cmbMode.Items.Add("copy (només copia fitxers nous o modificats, no esborra res)")
$cmbMode.SelectedIndex = 0
$tlpRoot.Controls.Add($cmbMode, 1, 10)
[void]$inputControls.Add($cmbMode)

# Fila 11: Exclusions
$fExcl = Add-FieldRow 11 "Exclusions (comes):" ""

# Fila 12: Botons de sentit (50% / 50%)
$tlpRoot.Controls.Add((New-RowLabel "Sentit:"), 0, 12)
$gDir = New-InlineGrid 2
$gDir.Margin = New-Object System.Windows.Forms.Padding(0, 4, 0, 4)
[void]$gDir.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 50)))
[void]$gDir.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 50)))

$rbLocalToRemote = New-Object System.Windows.Forms.RadioButton
$rbLocalToRemote.Appearance = [System.Windows.Forms.Appearance]::Button
$rbLocalToRemote.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
$rbLocalToRemote.FlatAppearance.BorderSize = 1
$rbLocalToRemote.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
$rbLocalToRemote.Text = "Local -> Servidor (Pujar)"
$rbLocalToRemote.AutoSize = $false
$rbLocalToRemote.Height = 30
$rbLocalToRemote.Anchor = $anchorLR
$rbLocalToRemote.Margin = New-Object System.Windows.Forms.Padding(0, 0, 4, 0)
$gDir.Controls.Add($rbLocalToRemote, 0, 0)
[void]$inputControls.Add($rbLocalToRemote)

$rbRemoteToLocal = New-Object System.Windows.Forms.RadioButton
$rbRemoteToLocal.Appearance = [System.Windows.Forms.Appearance]::Button
$rbRemoteToLocal.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
$rbRemoteToLocal.FlatAppearance.BorderSize = 1
$rbRemoteToLocal.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
$rbRemoteToLocal.Text = "Servidor -> Local (Baixar)"
$rbRemoteToLocal.AutoSize = $false
$rbRemoteToLocal.Height = 30
$rbRemoteToLocal.Anchor = $anchorLR
$rbRemoteToLocal.Margin = New-Object System.Windows.Forms.Padding(4, 0, 0, 0)
$gDir.Controls.Add($rbRemoteToLocal, 1, 0)
[void]$inputControls.Add($rbRemoteToLocal)

$tlpRoot.Controls.Add($gDir, 1, 12)

function Update-DirectionVisuals {
    if ($rbRemoteToLocal.Checked) {
        $rbRemoteToLocal.BackColor = [System.Drawing.Color]::FromArgb(255, 236, 204)
        $rbRemoteToLocal.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(196, 124, 0)
        $rbRemoteToLocal.Font = $fontBold

        $rbLocalToRemote.BackColor = [System.Drawing.SystemColors]::Control
        $rbLocalToRemote.FlatAppearance.BorderColor = [System.Drawing.Color]::Gray
        $rbLocalToRemote.Font = $fontRegular
    } else {
        $rbLocalToRemote.BackColor = [System.Drawing.Color]::FromArgb(215, 235, 255)
        $rbLocalToRemote.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(0, 102, 204)
        $rbLocalToRemote.Font = $fontBold

        $rbRemoteToLocal.BackColor = [System.Drawing.SystemColors]::Control
        $rbRemoteToLocal.FlatAppearance.BorderColor = [System.Drawing.Color]::Gray
        $rbRemoteToLocal.Font = $fontRegular
    }
}

function Update-TypeVisuals {
    $isLocal = ($cmbType.SelectedIndex -eq 1)
    foreach ($ctrl in $sshControls) { $ctrl.Enabled = -not $isLocal }
    $fRemote.Button.Enabled = $isLocal

    if ($isLocal) {
        $fLocal.Label.Text  = "Carpeta A (local):"
        $fRemote.Label.Text = "Carpeta B (local):"
        $rbLocalToRemote.Text = "Carpeta A -> Carpeta B"
        $rbRemoteToLocal.Text = "Carpeta B -> Carpeta A"
        if ($fRemote.TextBox.Text.Trim() -eq "/ruta/remota") {
            $fRemote.TextBox.Text = ""
        }
    } else {
        $fLocal.Label.Text  = "Carpeta local:"
        $fRemote.Label.Text = "Carpeta remota:"
        $rbLocalToRemote.Text = "Local -> Servidor (Pujar)"
        $rbRemoteToLocal.Text = "Servidor -> Local (Baixar)"
    }
}

$rbLocalToRemote.Add_CheckedChanged({ Update-DirectionVisuals })
$rbRemoteToLocal.Add_CheckedChanged({ Update-DirectionVisuals })

# Fila 13: Checkbox de simulació
$chkDryRun = New-Object System.Windows.Forms.CheckBox
$chkDryRun.Text = "Mode simulació (--dry-run: comprova els canvis sense modificar res)"
$chkDryRun.AutoSize = $true
$chkDryRun.Anchor = [System.Windows.Forms.AnchorStyles]::Left
$chkDryRun.Margin = New-Object System.Windows.Forms.Padding(0, 4, 0, 6)
$tlpRoot.Controls.Add($chkDryRun, 1, 13)
[void]$inputControls.Add($chkDryRun)

# Fila 14: Botons d'acció
$gActions = New-InlineGrid 5
$gActions.Margin = New-Object System.Windows.Forms.Padding(0, 2, 0, 6)
[void]$gActions.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$gActions.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$gActions.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$gActions.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
[void]$gActions.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))

$btnSave = New-Object System.Windows.Forms.Button
$btnSave.Text = "Desar perfil"
$btnSave.AutoSize = $true
$btnSave.Padding = New-Object System.Windows.Forms.Padding(8, 3, 8, 3)
$btnSave.Margin = New-Object System.Windows.Forms.Padding(0, 0, 8, 0)
$gActions.Controls.Add($btnSave, 0, 0)
[void]$inputControls.Add($btnSave)

$btnRun = New-Object System.Windows.Forms.Button
$btnRun.Text = "Desar i Sincronitzar"
$btnRun.Font = $fontBold
$btnRun.AutoSize = $true
$btnRun.Padding = New-Object System.Windows.Forms.Padding(10, 3, 10, 3)
$btnRun.Margin = New-Object System.Windows.Forms.Padding(0, 0, 8, 0)
$gActions.Controls.Add($btnRun, 1, 0)
[void]$inputControls.Add($btnRun)

$btnStop = New-Object System.Windows.Forms.Button
$btnStop.Text = "Aturar"
$btnStop.AutoSize = $true
$btnStop.Padding = New-Object System.Windows.Forms.Padding(8, 3, 8, 3)
$btnStop.Margin = New-Object System.Windows.Forms.Padding(0, 0, 8, 0)
$btnStop.Enabled = $false
$gActions.Controls.Add($btnStop, 2, 0)

$btnClear = New-Object System.Windows.Forms.Button
$btnClear.Text = "Netejar"
$btnClear.AutoSize = $true
$btnClear.Padding = New-Object System.Windows.Forms.Padding(8, 3, 8, 3)
$btnClear.Margin = New-Object System.Windows.Forms.Padding(0)
$gActions.Controls.Add($btnClear, 4, 0)

$tlpRoot.Controls.Add($gActions, 1, 14)

# Fila 15: Etiqueta de sortida
$lblLog = New-Object System.Windows.Forms.Label
$lblLog.Text = "Sortida de rclone:"
$lblLog.AutoSize = $true
$lblLog.Anchor = [System.Windows.Forms.AnchorStyles]::Left
$lblLog.Margin = New-Object System.Windows.Forms.Padding(0, 4, 0, 2)
$tlpRoot.Controls.Add($lblLog, 0, 15)
$tlpRoot.SetColumnSpan($lblLog, 2)

# Fila 16: Consola integrada
$txtLog = New-Object System.Windows.Forms.TextBox
$txtLog.Dock = [System.Windows.Forms.DockStyle]::Fill
$txtLog.Multiline = $true
$txtLog.ReadOnly = $true
$txtLog.ScrollBars = "Vertical"
$txtLog.WordWrap = $true
$txtLog.Margin = New-Object System.Windows.Forms.Padding(0, 2, 0, 8)
$txtLog.BackColor = [System.Drawing.Color]::FromArgb(24, 24, 24)
$txtLog.ForeColor = [System.Drawing.Color]::FromArgb(225, 225, 225)
$txtLog.Font = New-Object System.Drawing.Font("Consolas", 9)
$tlpRoot.Controls.Add($txtLog, 0, 16)
$tlpRoot.SetColumnSpan($txtLog, 2)

# Fila 17: Barra de progrés
$progressBar = New-Object System.Windows.Forms.ProgressBar
$progressBar.Anchor = $anchorLR
$progressBar.Height = 16
$progressBar.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 6)
$progressBar.Minimum = 0
$progressBar.Maximum = 100
$progressBar.Value = 0
$tlpRoot.Controls.Add($progressBar, 0, 17)
$tlpRoot.SetColumnSpan($progressBar, 2)

# Fila 18: Barra d'estat
$lblStatus = New-Object System.Windows.Forms.Label
$lblStatus.Text = if ($script:LoadWarning) { $script:LoadWarning } else { "Llest. Selecciona un perfil, tria el sentit i prem 'Desar i Sincronitzar'." }
$lblStatus.AutoSize = $false
$lblStatus.Height = 20
$lblStatus.Anchor = $anchorLR
$lblStatus.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
$lblStatus.AutoEllipsis = $true
$lblStatus.Margin = New-Object System.Windows.Forms.Padding(0)
$tlpRoot.Controls.Add($lblStatus, 0, 18)
$tlpRoot.SetColumnSpan($lblStatus, 2)

$form.Controls.Add($tlpRoot)

# --- Gestió de perfils a la UI ---
$script:SuppressProfileEvent = $false
$script:SuppressDefaultEvent = $false
$script:SuppressTypeEvent    = $false
$script:ActiveProfile = $null

function Get-ProfileDisplayName ($prof) {
    $typeTag = if ($prof.Tipus -eq "Local") { "[Local] " } else { "[SFTP] " }
    $defTag  = if (-not [string]::IsNullOrWhiteSpace($script:AppConfig.DefaultProfile) -and ($prof.Name -ieq $script:AppConfig.DefaultProfile)) { " [Predefinit]" } else { "" }
    return "$typeTag$($prof.Name)$defTag"
}

function Update-ProfileDropdownLabels {
    $script:SuppressProfileEvent = $true
    $currentIdx = $cmbProfile.SelectedIndex
    for ($i = 0; $i -lt $script:AppConfig.Profiles.Count; $i++) {
        $display = Get-ProfileDisplayName $script:AppConfig.Profiles[$i]
        if ($i -lt $cmbProfile.Items.Count) {
            $cmbProfile.Items[$i] = $display
        }
    }
    if ($currentIdx -ge 0 -and $currentIdx -lt $cmbProfile.Items.Count) {
        $cmbProfile.SelectedIndex = $currentIdx
    }
    $script:SuppressProfileEvent = $false
}

function Load-ProfileIntoForm ($prof) {
    $script:ActiveProfile = $prof

    $script:SuppressTypeEvent = $true
    $cmbType.SelectedIndex = if ($prof.Tipus -eq "Local") { 1 } else { 0 }
    $script:SuppressTypeEvent = $false

    $fLocal.TextBox.Text   = [string]$prof.CarpetaLocal
    $txtHost.Text          = [string]$prof.Servidor
    $txtPort.Text          = if ($prof.Port) { [string]$prof.Port } else { "22" }
    $fUser.TextBox.Text    = [string]$prof.Usuari
    $fKey.TextBox.Text     = [string]$prof.ClauSSH
    $fPass.TextBox.Text    = ""
    $fPass.Label.Text      = if ($prof.PassObscured) { "Contrasenya (desada):" } else { "Contrasenya (opc.):" }
    $fRemote.TextBox.Text  = [string]$prof.CarpetaRemota
    $cmbMode.SelectedIndex = if ($prof.Mode -eq "copy") { 1 } else { 0 }
    $fExcl.TextBox.Text    = [string]$prof.Exclusions
    $chkDryRun.Checked     = [bool]$prof.Simulacio

    if ($prof.Direccio -eq "RemoteToLocal") {
        $rbRemoteToLocal.Checked = $true
    } else {
        $rbLocalToRemote.Checked = $true
    }
    Update-TypeVisuals
    Update-DirectionVisuals

    $script:SuppressDefaultEvent = $true
    $chkDefaultProfile.Checked = (-not [string]::IsNullOrWhiteSpace($script:AppConfig.DefaultProfile)) -and ($prof.Name -ieq $script:AppConfig.DefaultProfile)
    $script:SuppressDefaultEvent = $false
}

function Refresh-ProfileDropdown ([string]$selectName) {
    $script:SuppressProfileEvent = $true
    $cmbProfile.Items.Clear()
    $idxToSelect = 0
    for ($i = 0; $i -lt $script:AppConfig.Profiles.Count; $i++) {
        $prof = $script:AppConfig.Profiles[$i]
        [void]$cmbProfile.Items.Add((Get-ProfileDisplayName $prof))
        if ($prof.Name -ieq $selectName) { $idxToSelect = $i }
    }
    $cmbProfile.SelectedIndex = $idxToSelect
    $script:SuppressProfileEvent = $false
    Load-ProfileIntoForm $script:AppConfig.Profiles[$idxToSelect]
}

function Save-CurrentProfile {
    $rcloneExe = $fRclone.TextBox.Text.Trim()
    $prof = $script:ActiveProfile
    $isLocal = ($cmbType.SelectedIndex -eq 1)
    $passObscured = $prof.PassObscured

    if (-not $isLocal -and -not [string]::IsNullOrEmpty($fPass.TextBox.Text)) {
        if (-not (Test-Path -LiteralPath $rcloneExe -PathType Leaf)) {
            [void][System.Windows.Forms.MessageBox]::Show($form, "Indica una ruta vàlida a rclone.exe abans de desar la contrasenya.", "Error", "OK", "Warning")
            return $null
        }
        $obsCode = 0
        $obsArgs = "obscure " + (Format-WinArg $fPass.TextBox.Text)
        $obsOut = ([RcloneHostHelper]::RunCapture($rcloneExe, $obsArgs, [ref]$obsCode)).Trim()
        if ($obsCode -ne 0 -or [string]::IsNullOrWhiteSpace($obsOut)) {
            [void][System.Windows.Forms.MessageBox]::Show($form, "No s'ha pogut ofuscar la contrasenya amb rclone.exe.", "Error", "OK", "Error")
            return $null
        }
        $passObscured = $obsOut
        $fPass.TextBox.Text = ""
        $fPass.Label.Text = "Contrasenya (desada):"
    }

    $prof.Tipus         = if ($isLocal) { "Local" } else { "SFTP" }
    $prof.CarpetaLocal  = $fLocal.TextBox.Text.Trim()
    $prof.Servidor      = $txtHost.Text.Trim()
    $prof.Port          = if ($txtPort.Text.Trim()) { $txtPort.Text.Trim() } else { "22" }
    $prof.Usuari        = $fUser.TextBox.Text.Trim()
    $prof.ClauSSH       = $fKey.TextBox.Text.Trim()
    $prof.PassObscured  = $passObscured
    $prof.CarpetaRemota = $fRemote.TextBox.Text.Trim()
    $prof.Mode          = if ($cmbMode.SelectedIndex -eq 1) { "copy" } else { "sync" }
    $prof.Direccio      = if ($rbRemoteToLocal.Checked) { "RemoteToLocal" } else { "LocalToRemote" }
    $prof.Exclusions    = $fExcl.TextBox.Text.Trim()
    $prof.Simulacio     = $chkDryRun.Checked

    $script:AppConfig.RclonePath  = $rcloneExe
    $script:AppConfig.LastProfile = $prof.Name
    try {
        Save-AppConfigToDisk $script:AppConfig
    } catch {
        [void][System.Windows.Forms.MessageBox]::Show($form, "No s'ha pogut escriure $ConfigPath :`n$($_.Exception.Message)", "Error desant JSON", "OK", "Error")
        return $null
    }
    Update-ProfileDropdownLabels
    return $prof
}

$cmbType.Add_SelectedIndexChanged({
    if ($script:SuppressTypeEvent) { return }
    Update-TypeVisuals
})

$cmbProfile.Add_SelectedIndexChanged({
    if ($script:SuppressProfileEvent -or $cmbProfile.SelectedIndex -lt 0) { return }
    $selected = $script:AppConfig.Profiles[$cmbProfile.SelectedIndex]
    Load-ProfileIntoForm $selected
    $script:AppConfig.LastProfile = $selected.Name
    if (Test-Path -LiteralPath $ConfigPath -PathType Leaf) {
        try { Save-AppConfigToDisk $script:AppConfig } catch { }
    }
    $lblStatus.Text = "Perfil carregat: '$($selected.Name)' ($(Get-DirectionLabel $selected))"
})

$chkDefaultProfile.Add_CheckedChanged({
    if ($script:SuppressDefaultEvent -or $null -eq $script:ActiveProfile) { return }
    if ($chkDefaultProfile.Checked) {
        $script:AppConfig.DefaultProfile = $script:ActiveProfile.Name
        $lblStatus.Text = "Perfil '$($script:ActiveProfile.Name)' establert com a predefinit a l'inici."
    } else {
        $script:AppConfig.DefaultProfile = ""
        $lblStatus.Text = "Sense perfil predefinit: a l'inici es carregarà l'últim perfil utilitzat."
    }
    try { Save-AppConfigToDisk $script:AppConfig } catch { }
    Update-ProfileDropdownLabels
})

$btnNewProf.Add_Click({
    $newName = Show-ProfileNameDialog "Nou perfil" "Introdueix un nom per a la nova configuració:"
    if ([string]::IsNullOrWhiteSpace($newName)) { return }

    $exists = $script:AppConfig.Profiles | Where-Object { $_.Name -ieq $newName }
    if ($exists) {
        [void][System.Windows.Forms.MessageBox]::Show($form, "Ja existeix un perfil anomenat '$newName'.", "Nom duplicat", "OK", "Warning")
        return
    }

    $newProf = New-DefaultProfile $newName
    [void]$script:AppConfig.Profiles.Add($newProf)
    $script:AppConfig.RclonePath  = $fRclone.TextBox.Text.Trim()
    $script:AppConfig.LastProfile = $newName
    Save-AppConfigToDisk $script:AppConfig
    Refresh-ProfileDropdown $newName
    $lblStatus.Text = "Perfil '$newName' creat. Tria el tipus (SFTP o Local), omple les dades i desa."
})

$btnRenProf.Add_Click({
    if ($null -eq $script:ActiveProfile) { return }
    $oldName = $script:ActiveProfile.Name
    $newName = Show-ProfileNameDialog "Renombrar perfil" "Nou nom per al perfil '$oldName':" $oldName
    if ([string]::IsNullOrWhiteSpace($newName) -or $newName -ceq $oldName) { return }

    $exists = $script:AppConfig.Profiles | Where-Object { $_ -ne $script:ActiveProfile -and $_.Name -ieq $newName }
    if ($exists) {
        [void][System.Windows.Forms.MessageBox]::Show($form, "Ja existeix un altre perfil anomenat '$newName'.", "Nom duplicat", "OK", "Warning")
        return
    }

    $script:ActiveProfile.Name = $newName
    if ($script:AppConfig.DefaultProfile -ieq $oldName) {
        $script:AppConfig.DefaultProfile = $newName
    }
    if ($script:AppConfig.LastProfile -ieq $oldName) {
        $script:AppConfig.LastProfile = $newName
    }
    Save-AppConfigToDisk $script:AppConfig
    Update-ProfileDropdownLabels
    $lblStatus.Text = "Perfil renombrat: '$oldName' -> '$newName'."
})

$btnDelProf.Add_Click({
    if ($script:AppConfig.Profiles.Count -le 1) {
        [void][System.Windows.Forms.MessageBox]::Show($form, "Ha de quedar com a mínim un perfil.", "No es pot eliminar", "OK", "Information")
        return
    }
    $nameToDel = $script:ActiveProfile.Name
    $res = [System.Windows.Forms.MessageBox]::Show(
        $form,
        "Segur que vols eliminar el perfil '$nameToDel'?",
        "Eliminar perfil", "YesNo", "Question"
    )
    if ($res -ne [System.Windows.Forms.DialogResult]::Yes) { return }

    $script:AppConfig.Profiles.Remove($script:ActiveProfile)
    if ($script:AppConfig.DefaultProfile -ieq $nameToDel) {
        $script:AppConfig.DefaultProfile = ""
    }
    $nextName = $script:AppConfig.Profiles[0].Name
    $script:AppConfig.LastProfile = $nextName
    Save-AppConfigToDisk $script:AppConfig
    Refresh-ProfileDropdown $nextName
    $lblStatus.Text = "Perfil '$nameToDel' eliminat."
})

# Esdeveniments dels botons "Examinar..."
$fRclone.Button.Add_Click({
    $dlg = New-Object System.Windows.Forms.OpenFileDialog
    $dlg.Filter = "rclone.exe|rclone.exe|Executables (*.exe)|*.exe"
    if ($dlg.ShowDialog($form) -eq [System.Windows.Forms.DialogResult]::OK) {
        $fRclone.TextBox.Text = $dlg.FileName
    }
    $dlg.Dispose()
})

$fLocal.Button.Add_Click({
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    if ($fLocal.TextBox.Text -and (Test-Path -LiteralPath $fLocal.TextBox.Text -PathType Container)) {
        $dlg.SelectedPath = $fLocal.TextBox.Text
    }
    if ($dlg.ShowDialog($form) -eq [System.Windows.Forms.DialogResult]::OK) {
        $fLocal.TextBox.Text = $dlg.SelectedPath
    }
    $dlg.Dispose()
})

$fRemote.Button.Add_Click({
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    if ($fRemote.TextBox.Text -and (Test-Path -LiteralPath $fRemote.TextBox.Text -PathType Container)) {
        $dlg.SelectedPath = $fRemote.TextBox.Text
    }
    if ($dlg.ShowDialog($form) -eq [System.Windows.Forms.DialogResult]::OK) {
        $fRemote.TextBox.Text = $dlg.SelectedPath
    }
    $dlg.Dispose()
})

$fKey.Button.Add_Click({
    $dlg = New-Object System.Windows.Forms.OpenFileDialog
    $dlg.Filter = "Tots els fitxers (*.*)|*.*"
    if ($dlg.ShowDialog($form) -eq [System.Windows.Forms.DialogResult]::OK) {
        $fKey.TextBox.Text = $dlg.FileName
    }
    $dlg.Dispose()
})

function Set-UiRunning ([bool]$running) {
    foreach ($ctrl in $inputControls) { $ctrl.Enabled = -not $running }
    $btnStop.Enabled = $running
    if (-not $running) {
        Update-TypeVisuals
    }
}

# Gestor de procés i temporitzador asíncron
$runner = New-Object RcloneRunner
$script:UserCancelled = $false

$pollTimer = New-Object System.Windows.Forms.Timer
$pollTimer.Interval = 120
$pollTimer.Add_Tick({
    $lines = $runner.DrainLines()
    if ($lines.Length -gt 0) {
        $sb = New-Object System.Text.StringBuilder
        foreach ($line in $lines) {
            [void]$sb.AppendLine($line)
            if ($line -match '/\s*[^,]+,\s*(\d+)%') {
                $pct = [Math]::Max(0, [Math]::Min(100, [int]$Matches[1]))
                if ($progressBar.Style -ne [System.Windows.Forms.ProgressBarStyle]::Continuous) {
                    $progressBar.Style = [System.Windows.Forms.ProgressBarStyle]::Continuous
                }
                $progressBar.Value = $pct
                $cleanStats = ($line -replace '^\d{4}/\d{2}/\d{2}\s+\d{2}:\d{2}:\d{2}\s+\w+\s*:\s*', '').Trim()
                $lblStatus.Text = "Sincronitzant: $cleanStats"
            }
        }
        $txtLog.AppendText($sb.ToString())
    }

    if ($runner.IsCompleted) {
        $pollTimer.Stop()
        $lastLines = $runner.DrainLines()
        if ($lastLines.Length -gt 0) {
            $txtLog.AppendText(($lastLines -join "`r`n") + "`r`n")
        }

        $code = $runner.ExitCode
        $runner.DisposeProcess()
        Set-UiRunning $false
        $progressBar.Style = [System.Windows.Forms.ProgressBarStyle]::Continuous

        if ($script:UserCancelled) {
            $progressBar.Value = 0
            $lblStatus.Text = "Sincronització aturada per l'usuari."
            $txtLog.AppendText("`r`n--- Procés aturat per l'usuari ---`r`n")
        } elseif ($code -eq 0) {
            $progressBar.Value = 100
            $lblStatus.Text = "Sincronització completada correctament."
            $txtLog.AppendText("`r`n--- Completat correctament (codi 0) ---`r`n")
        } else {
            $progressBar.Value = 0
            $lblStatus.Text = "Error en la sincronització (codi de sortida: $code)."
            $txtLog.AppendText("`r`n--- Finalitzat amb error (codi $code) ---`r`n")
        }
    }
})

$btnSave.Add_Click({
    $saved = Save-CurrentProfile
    if ($saved) {
        $lblStatus.Text = "Perfil '$($saved.Name)' desat ($(Get-DirectionLabel $saved)) a $ConfigPath"
    }
})

$btnClear.Add_Click({ $txtLog.Clear() })

$btnStop.Add_Click({
    if ($runner.IsRunning) {
        $script:UserCancelled = $true
        $lblStatus.Text = "Aturant rclone..."
        $runner.Stop()
    }
})

$btnRun.Add_Click({
    $saved = Save-CurrentProfile
    if (-not $saved) { return }

    $rcloneExe = $script:AppConfig.RclonePath
    if (-not (Test-Path -LiteralPath $rcloneExe -PathType Leaf)) {
        [void][System.Windows.Forms.MessageBox]::Show($form, "No s'ha trobat rclone.exe a la ruta indicada.", "Error", "OK", "Warning")
        return
    }

    if ($saved.Tipus -eq "Local") {
        if ([string]::IsNullOrWhiteSpace($saved.CarpetaLocal) -or [string]::IsNullOrWhiteSpace($saved.CarpetaRemota)) {
            [void][System.Windows.Forms.MessageBox]::Show($form, "Indica tant la Carpeta A com la Carpeta B.", "Falten dades", "OK", "Warning")
            return
        }
        try {
            $normA = [System.IO.Path]::GetFullPath($saved.CarpetaLocal).TrimEnd('\', '/')
            $normB = [System.IO.Path]::GetFullPath($saved.CarpetaRemota).TrimEnd('\', '/')
            if ($normA -ieq $normB) {
                [void][System.Windows.Forms.MessageBox]::Show($form, "La Carpeta A i la Carpeta B no poden ser la mateixa ruta.", "Error", "OK", "Warning")
                return
            }
        } catch { }

        $srcLocal = if ($saved.Direccio -eq "RemoteToLocal") { $saved.CarpetaRemota } else { $saved.CarpetaLocal }
        $dstLocal = if ($saved.Direccio -eq "RemoteToLocal") { $saved.CarpetaLocal } else { $saved.CarpetaRemota }

        if (-not (Test-Path -LiteralPath $srcLocal -PathType Container)) {
            [void][System.Windows.Forms.MessageBox]::Show($form, "La carpeta d'origen no existeix:`n$srcLocal", "Error", "OK", "Warning")
            return
        }
        $flowLine = "$srcLocal  -->  $dstLocal"
    } else {
        if ([string]::IsNullOrWhiteSpace($saved.CarpetaLocal)) {
            [void][System.Windows.Forms.MessageBox]::Show($form, "Indica una carpeta local.", "Falten dades", "OK", "Warning")
            return
        }
        if ($saved.Direccio -eq "LocalToRemote" -and -not (Test-Path -LiteralPath $saved.CarpetaLocal -PathType Container)) {
            [void][System.Windows.Forms.MessageBox]::Show($form, "La carpeta local d'origen no existeix.", "Error", "OK", "Warning")
            return
        }
        if (-not $saved.Servidor -or -not $saved.Usuari -or -not $saved.CarpetaRemota) {
            [void][System.Windows.Forms.MessageBox]::Show($form, "Omple servidor, usuari i carpeta remota.", "Falten dades", "OK", "Warning")
            return
        }

        $remoteLabel = "$($saved.Usuari)@$($saved.Servidor):$($saved.CarpetaRemota)"
        if ($saved.Direccio -eq "RemoteToLocal") {
            $flowLine = "$remoteLabel  -->  $($saved.CarpetaLocal)"
        } else {
            $flowLine = "$($saved.CarpetaLocal)  -->  $remoteLabel"
        }
    }

    $argsArray = Build-RcloneArgs $saved -ForGui
    $argString = ($argsArray | ForEach-Object { Format-WinArg $_ }) -join " "

    $script:UserCancelled = $false
    $txtLog.Clear()

    $dirLabel = Get-DirectionLabel $saved
    $modeTag  = if ($saved.Simulacio) { " [SIMULACIÓ]" } else { "" }

    $txtLog.AppendText("Perfil: $($saved.Name) [$($saved.Tipus)] | Mode: $($saved.Mode) | Sentit: $dirLabel$modeTag`r`n")
    $txtLog.AppendText("Transferència: $flowLine`r`n`r`n")

    $progressBar.Style = [System.Windows.Forms.ProgressBarStyle]::Marquee
    $progressBar.MarqueeAnimationSpeed = 30
    $lblStatus.Text = "Executant [$($saved.Name) - $dirLabel]..."
    Set-UiRunning $true

    try {
        $runner.Start($rcloneExe, $argString)
        $pollTimer.Start()
    } catch {
        Set-UiRunning $false
        $progressBar.Style = [System.Windows.Forms.ProgressBarStyle]::Continuous
        $progressBar.Value = 0
        $lblStatus.Text = "Error iniciant rclone."
        $txtLog.AppendText("ERROR: $($_.Exception.Message)`r`n")
    }
})

$form.Add_FormClosing({
    param($sender, $e)
    if ($runner.IsRunning) {
        $res = [System.Windows.Forms.MessageBox]::Show(
            $form,
            "Hi ha una sincronització en curs. Vols aturar-la i sortir?",
            "Sincronització activa", "YesNo", "Question"
        )
        if ($res -ne [System.Windows.Forms.DialogResult]::Yes) {
            $e.Cancel = $true
            return
        }
        $runner.Stop()
    }
    $pollTimer.Stop()
    $pollTimer.Dispose()
    $runner.DisposeProcess()
})

# Inicialització del perfil i escalat High-DPI
$startupName = Get-StartupProfileName $script:AppConfig
Refresh-ProfileDropdown $startupName

$form.AutoScaleDimensions = New-Object System.Drawing.SizeF(96, 96)
$form.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::Dpi
$form.ClientSize = New-Object System.Drawing.Size(700, 740)
$tlpRoot.ResumeLayout($false)
$tlpRoot.PerformLayout()
$form.ResumeLayout($false)
$form.PerformLayout()

$form.Add_Load({
    $tlpRoot.PerformLayout()
    $form.PerformLayout()
})
$form.Add_Shown({ $form.MinimumSize = $form.Size })

[void]$form.ShowDialog()
$fontRegular.Dispose()
$fontBold.Dispose()
$form.Dispose()