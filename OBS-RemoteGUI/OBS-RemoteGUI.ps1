#requires -Version 5.1
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# ==============================================================================
# 1. C# EMBEDDED ENGINE (WebSocket Async + Auth SHA256 + Per-Monitor V2 DPI)
# ==============================================================================
$csharpCode = @'
using System;
using System.Collections.Concurrent;
using System.IO;
using System.Net.WebSockets;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

public class ObsWsClient : IDisposable
{
    [DllImport("user32.dll")]
    private static extern bool SetProcessDpiAwarenessContext(IntPtr value);

    public static void EnableDpiAwareness()
    {
        try { SetProcessDpiAwarenessContext(new IntPtr(-4)); } catch { }
    }

    private ClientWebSocket _ws;
    private CancellationTokenSource _cts;
    private readonly SemaphoreSlim _sendLock = new SemaphoreSlim(1, 1);

    public ConcurrentQueue<string> Incoming { get; private set; }
    public bool IsConnected { get { return _ws != null && _ws.State == WebSocketState.Open; } }

    public ObsWsClient()
    {
        Incoming = new ConcurrentQueue<string>();
    }

    public static string ComputeAuth(string password, string salt, string challenge)
    {
        using (SHA256 sha = SHA256.Create())
        {
            byte[] secretHash = sha.ComputeHash(Encoding.UTF8.GetBytes((password ?? "") + (salt ?? "")));
            string base64Secret = Convert.ToBase64String(secretHash);
            byte[] authHash = sha.ComputeHash(Encoding.UTF8.GetBytes(base64Secret + (challenge ?? "")));
            return Convert.ToBase64String(authHash);
        }
    }

    public void Connect(string uriString)
    {
        Disconnect();
        _cts = new CancellationTokenSource();
        _ws = new ClientWebSocket();
        CancellationToken token = _cts.Token;

        Task.Run(async () =>
        {
            try
            {
                await _ws.ConnectAsync(new Uri(uriString), token).ConfigureAwait(false);
                byte[] buffer = new byte[16384];

                while (_ws != null && _ws.State == WebSocketState.Open && !token.IsCancellationRequested)
                {
                    using (MemoryStream ms = new MemoryStream())
                    {
                        WebSocketReceiveResult result;
                        do
                        {
                            result = await _ws.ReceiveAsync(new ArraySegment<byte>(buffer), token).ConfigureAwait(false);
                            if (result.MessageType == WebSocketMessageType.Close)
                            {
                                Incoming.Enqueue("{\"_internal\":\"disconnected\",\"reason\":\"Servidor tancat (Code " + (int?)result.CloseStatus + ")\"}");
                                return;
                            }
                            ms.Write(buffer, 0, result.Count);
                        }
                        while (!result.EndOfMessage);

                        if (result.MessageType == WebSocketMessageType.Text)
                        {
                            Incoming.Enqueue(Encoding.UTF8.GetString(ms.ToArray()));
                        }
                    }
                }
            }
            catch (OperationCanceledException) { }
            catch (Exception ex)
            {
                string safeMsg = ex.Message.Replace("\\", "\\\\").Replace("\"", "'").Replace("\r", "").Replace("\n", " ");
                Incoming.Enqueue("{\"_internal\":\"disconnected\",\"reason\":\"" + safeMsg + "\"}");
            }
        });
    }

    public void Send(string json)
    {
        if (!IsConnected || _cts == null || _cts.IsCancellationRequested) return;
        byte[] data = Encoding.UTF8.GetBytes(json);
        CancellationToken token = _cts.Token;

        Task.Run(async () =>
        {
            await _sendLock.WaitAsync().ConfigureAwait(false);
            try
            {
                if (_ws != null && _ws.State == WebSocketState.Open)
                {
                    await _ws.SendAsync(new ArraySegment<byte>(data), WebSocketMessageType.Text, true, token).ConfigureAwait(false);
                }
            }
            catch { }
            finally
            {
                _sendLock.Release();
            }
        });
    }

    public void Disconnect()
    {
        try { if (_cts != null) _cts.Cancel(); } catch { }
        try
        {
            if (_ws != null && _ws.State == WebSocketState.Open)
            {
                _ws.CloseOutputAsync(WebSocketCloseStatus.NormalClosure, "Bye", CancellationToken.None).Wait(300);
            }
        }
        catch { }
        try { if (_ws != null) _ws.Dispose(); } catch { }
        try { if (_cts != null) _cts.Dispose(); } catch { }
        _ws = null;
        _cts = null;
    }

    public void Dispose()
    {
        Disconnect();
        _sendLock.Dispose();
    }
}
'@

if (-not ("ObsWsClient" -as [type])) {
    Add-Type -TypeDefinition $csharpCode
}
[ObsWsClient]::EnableDpiAwareness()
[System.Windows.Forms.Application]::EnableVisualStyles()

# ==============================================================================
# 2. CONFIGURACIÓ LOCAL I ESTAT GLOBAL
# ==============================================================================
function Get-AppBaseDir {
    if ($PSScriptRoot) { return $PSScriptRoot }
    $exePath = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
    if ($exePath -and ($exePath -notmatch 'powershell\.exe$|pwsh\.exe$')) {
        return Split-Path -Parent $exePath
    }
    return (Get-Location).Path
}

$ConfigPath = Join-Path (Get-AppBaseDir) "obs_remote_config.json"
$Config = [PSCustomObject]@{
    Host       = "127.0.0.1"
    Port       = 4455
    Password   = ""
    Fps        = 4
    Resolution = "640x360"
    Quality    = 60
}

if (Test-Path $ConfigPath) {
    try {
        $loaded = Get-Content $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($loaded.Host) { $Config.Host = $loaded.Host }
        if ($loaded.Port) { $Config.Port = [int]$loaded.Port }
        if ($null -ne $loaded.Password) { $Config.Password = $loaded.Password }
        if ($loaded.Fps) { $Config.Fps = [int]$loaded.Fps }
        if ($loaded.Resolution) { $Config.Resolution = $loaded.Resolution }
    } catch { }
}

$script:Ws = New-Object ObsWsClient
$script:IsIdentified = $false
$script:CurrentScene = ""
$script:UpdatingScenes = $false
$script:ScreenshotInFlight = $false
$script:ScreenshotSentAt = [DateTime]::MinValue
$script:LastFrameAt = [DateTime]::MinValue
$script:PendingRequests = @{}
$script:AudioControls = @{}
$script:ReqCounter = 0

# Paleta fosca tipus OBS
$C_Bg      = [System.Drawing.Color]::FromArgb(30, 32, 38)
$C_Panel   = [System.Drawing.Color]::FromArgb(42, 45, 54)
$C_Input   = [System.Drawing.Color]::FromArgb(24, 26, 31)
$C_Text    = [System.Drawing.Color]::FromArgb(235, 238, 245)
$C_SubText = [System.Drawing.Color]::FromArgb(155, 162, 178)
$C_Accent  = [System.Drawing.Color]::FromArgb(56, 128, 255)
$C_Active  = [System.Drawing.Color]::FromArgb(215, 58, 73)
$C_Green   = [System.Drawing.Color]::FromArgb(46, 160, 67)
$C_Btn     = [System.Drawing.Color]::FromArgb(58, 63, 75)

# ==============================================================================
# 3. CONSTRUCCIÓ DE LA INTERFÍCIE (WinForms)
# ==============================================================================
$form = New-Object System.Windows.Forms.Form
$form.Text = "OBS WebSocket Remote & Preview"
$form.Size = New-Object System.Drawing.Size(1200, 600)
$form.MinimumSize = New-Object System.Drawing.Size(880, 580)
$form.StartPosition = "CenterScreen"
$form.BackColor = $C_Bg
$form.ForeColor = $C_Text
$form.Font = New-Object System.Drawing.Font("Segoe UI", 9.5)

# --- Barra superior de connexió ---
$pnlTop = New-Object System.Windows.Forms.Panel
$pnlTop.Dock = "Top"
$pnlTop.Height = 52
$pnlTop.BackColor = $C_Panel
$pnlTop.Padding = New-Object System.Windows.Forms.Padding(10, 10, 10, 10)
$form.Controls.Add($pnlTop)

function New-Label($text, $x, $y, $w, $color = $C_Text) {
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $text
    $l.Location = New-Object System.Drawing.Point($x, $y)
    $l.Size = New-Object System.Drawing.Size($w, 24)
    $l.ForeColor = $color
    $l.TextAlign = "MiddleLeft"
    return $l
}

function New-StyledButton($text, $x, $y, $w, $h, $bg = $C_Btn) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $text
    $b.Location = New-Object System.Drawing.Point($x, $y)
    $b.Size = New-Object System.Drawing.Size($w, $h)
    $b.FlatStyle = "Flat"
    $b.FlatAppearance.BorderSize = 0
    $b.BackColor = $bg
    $b.ForeColor = $C_Text
    $b.Cursor = "Hand"
    return $b
}

$pnlTop.Controls.Add((New-Label "Host:" 10 13 40 $C_SubText))
$txtHost = New-Object System.Windows.Forms.TextBox
$txtHost.Text = $Config.Host
$txtHost.Location = New-Object System.Drawing.Point(52, 13)
$txtHost.Size = New-Object System.Drawing.Size(130, 24)
$txtHost.BackColor = $C_Input; $txtHost.ForeColor = $C_Text; $txtHost.BorderStyle = "FixedSingle"
$pnlTop.Controls.Add($txtHost)

$pnlTop.Controls.Add((New-Label "Port:" 192 13 38 $C_SubText))
$txtPort = New-Object System.Windows.Forms.TextBox
$txtPort.Text = $Config.Port.ToString()
$txtPort.Location = New-Object System.Drawing.Point(232, 13)
$txtPort.Size = New-Object System.Drawing.Size(58, 24)
$txtPort.BackColor = $C_Input; $txtPort.ForeColor = $C_Text; $txtPort.BorderStyle = "FixedSingle"
$pnlTop.Controls.Add($txtPort)

$pnlTop.Controls.Add((New-Label "Password:" 300 13 68 $C_SubText))
$txtPass = New-Object System.Windows.Forms.TextBox
$txtPass.Text = $Config.Password
$txtPass.UseSystemPasswordChar = $true
$txtPass.Location = New-Object System.Drawing.Point(370, 13)
$txtPass.Size = New-Object System.Drawing.Size(150, 24)
$txtPass.BackColor = $C_Input; $txtPass.ForeColor = $C_Text; $txtPass.BorderStyle = "FixedSingle"
$pnlTop.Controls.Add($txtPass)

$btnConnect = New-StyledButton "Connectar" 532 11 110 28 $C_Accent
$pnlTop.Controls.Add($btnConnect)

$lblStatus = New-Label "Desconnectat" 655 13 ($pnlTop.ClientSize.Width - 665) $C_SubText
$lblStatus.Anchor = "Top,Left,Right"
$lblStatus.AutoEllipsis = $true
$pnlTop.Controls.Add($lblStatus)

# --- Layout Principal (Esquerra: Preview + Controls | Dreta: Escenes + Àudio) ---
$pnlRight = New-Object System.Windows.Forms.Panel
$pnlRight.Dock = "Right"
$pnlRight.Width = 310
$pnlRight.Padding = New-Object System.Windows.Forms.Padding(8)
$form.Controls.Add($pnlRight)

$pnlLeft = New-Object System.Windows.Forms.Panel
$pnlLeft.Dock = "Fill"
$pnlLeft.Padding = New-Object System.Windows.Forms.Padding(10, 10, 4, 10)
$form.Controls.Add($pnlLeft)

# Fix Z-Order: Top reserva primer, Right segon, i Left (Fill) només l'espai restant
$pnlTop.SendToBack()
$pnlLeft.BringToFront()

# --- Barra inferior del Preview (FPS, Resolució, Stats) ---
$pnlPreviewBar = New-Object System.Windows.Forms.Panel
$pnlPreviewBar.Dock = "Bottom"
$pnlPreviewBar.Height = 44
$pnlPreviewBar.BackColor = $C_Panel
$pnlLeft.Controls.Add($pnlPreviewBar)

$chkPreview = New-Object System.Windows.Forms.CheckBox
$chkPreview.Text = "Preview Vídeo"
$chkPreview.Checked = $true
$chkPreview.Location = New-Object System.Drawing.Point(10, 11)
$chkPreview.Size = New-Object System.Drawing.Size(115, 22)
$pnlPreviewBar.Controls.Add($chkPreview)

$pnlPreviewBar.Controls.Add((New-Label "FPS:" 132 10 34 $C_SubText))
$cmbFps = New-Object System.Windows.Forms.ComboBox
$cmbFps.DropDownStyle = "DropDownList"
$cmbFps.Items.AddRange(@("1", "2", "4", "6", "10"))
$cmbFps.SelectedItem = $Config.Fps.ToString()
if (-not $cmbFps.SelectedItem) { $cmbFps.SelectedIndex = 2 }
$cmbFps.Location = New-Object System.Drawing.Point(168, 10)
$cmbFps.Size = New-Object System.Drawing.Size(55, 24)
$cmbFps.BackColor = $C_Input; $cmbFps.ForeColor = $C_Text
$pnlPreviewBar.Controls.Add($cmbFps)

$pnlPreviewBar.Controls.Add((New-Label "Res:" 235 10 34 $C_SubText))
$cmbRes = New-Object System.Windows.Forms.ComboBox
$cmbRes.DropDownStyle = "DropDownList"
$cmbRes.Items.AddRange(@("480x270", "640x360", "960x540"))
$cmbRes.SelectedItem = $Config.Resolution
if (-not $cmbRes.SelectedItem) { $cmbRes.SelectedIndex = 1 }
$cmbRes.Location = New-Object System.Drawing.Point(270, 10)
$cmbRes.Size = New-Object System.Drawing.Size(92, 24)
$cmbRes.BackColor = $C_Input; $cmbRes.ForeColor = $C_Text
$pnlPreviewBar.Controls.Add($cmbRes)

$lblPreviewStats = New-Label "-- FPS | -- ms" 375 10 220 $C_SubText
$pnlPreviewBar.Controls.Add($lblPreviewStats)

# --- Caixa de Preview de Vídeo ---
$picPreview = New-Object System.Windows.Forms.PictureBox
$picPreview.Dock = "Fill"
$picPreview.BackColor = [System.Drawing.Color]::Black
$picPreview.SizeMode = "Zoom"
$pnlLeft.Controls.Add($picPreview)
$picPreview.BringToFront()

# --- Panell dret: Controls d'emissió ---
$pnlControls = New-Object System.Windows.Forms.Panel
$pnlControls.Dock = "Top"
$pnlControls.Height = 148
$pnlControls.BackColor = $C_Panel
$pnlRight.Controls.Add($pnlControls)

$lblCtrlTitle = New-Label "CONTROLS OBS" 10 6 260 $C_SubText
$lblCtrlTitle.Font = New-Object System.Drawing.Font("Segoe UI", 8.5, [System.Drawing.FontStyle]::Bold)
$pnlControls.Controls.Add($lblCtrlTitle)

$btnStream = New-StyledButton "Iniciar Stream" 10 32 274 32
$btnRecord = New-StyledButton "Iniciar Gravació" 10 70 180 32
$btnPause  = New-StyledButton "Pausa" 196 70 88 32
$btnPause.Enabled = $false
$btnVcam   = New-StyledButton "Càmera Virtual: OFF" 10 108 274 28

$pnlControls.Controls.AddRange(@($btnStream, $btnRecord, $btnPause, $btnVcam))

# --- Panell dret: Escenes ---
$pnlScenes = New-Object System.Windows.Forms.Panel
$pnlScenes.Dock = "Top"
$pnlScenes.Height = 200
$pnlScenes.Padding = New-Object System.Windows.Forms.Padding(0, 8, 0, 8)
$pnlRight.Controls.Add($pnlScenes)
$pnlScenes.BringToFront()

$pnlScenesBox = New-Object System.Windows.Forms.Panel
$pnlScenesBox.Dock = "Fill"
$pnlScenesBox.BackColor = $C_Panel
$pnlScenesBox.Padding = New-Object System.Windows.Forms.Padding(8)
$pnlScenes.Controls.Add($pnlScenesBox)

$lblScenesTitle = New-Label "ESCENES" 8 6 200 $C_SubText
$lblScenesTitle.Font = New-Object System.Drawing.Font("Segoe UI", 8.5, [System.Drawing.FontStyle]::Bold)
$pnlScenesBox.Controls.Add($lblScenesTitle)

$lstScenes = New-Object System.Windows.Forms.ListBox
$lstScenes.Location = New-Object System.Drawing.Point(8, 30)
$lstScenes.Size = New-Object System.Drawing.Size(276, 145)
$lstScenes.Anchor = "Top,Bottom,Left,Right"
$lstScenes.BackColor = $C_Input
$lstScenes.ForeColor = $C_Text
$lstScenes.BorderStyle = "None"
$lstScenes.IntegralHeight = $false
$pnlScenesBox.Controls.Add($lstScenes)

# --- Panell dret: Mesclador d'Àudio (VU Meters + Mute) ---
$pnlAudioBox = New-Object System.Windows.Forms.Panel
$pnlAudioBox.Dock = "Fill"
$pnlAudioBox.BackColor = $C_Panel
$pnlAudioBox.Padding = New-Object System.Windows.Forms.Padding(8)
$pnlRight.Controls.Add($pnlAudioBox)
$pnlAudioBox.BringToFront()

$lblAudioTitle = New-Label "ÀUDIO (VU METERS EN VIU)" 8 6 260 $C_SubText
$lblAudioTitle.Font = New-Object System.Drawing.Font("Segoe UI", 8.5, [System.Drawing.FontStyle]::Bold)
$pnlAudioBox.Controls.Add($lblAudioTitle)

$flpAudio = New-Object System.Windows.Forms.FlowLayoutPanel
$flpAudio.Location = New-Object System.Drawing.Point(8, 30)
$flpAudio.Size = New-Object System.Drawing.Size(276, 200)
$flpAudio.Anchor = "Top,Bottom,Left,Right"
$flpAudio.AutoScroll = $true
$flpAudio.FlowDirection = "TopDown"
$flpAudio.WrapContents = $false
$flpAudio.BackColor = $C_Input
$pnlAudioBox.Controls.Add($flpAudio)

# ==============================================================================
# 4. FUNCIONS DE PROTOCOL OBS WEBSOCKET v5 I UI HELPERS
# ==============================================================================
$DoubleBufProp = [System.Windows.Forms.Control].GetProperty("DoubleBuffered", [System.Reflection.BindingFlags]"Instance,NonPublic")

function Send-ObsRequest {
    param(
        [string]$RequestType,
        [hashtable]$RequestData = $null,
        [hashtable]$Meta = $null
    )
    if (-not $script:IsIdentified) { return }
    $script:ReqCounter++
    $reqId = "req_$($script:ReqCounter)"

    if ($Meta) { $script:PendingRequests[$reqId] = $Meta }

    $d = @{
        requestType = $RequestType
        requestId   = $reqId
    }
    if ($RequestData) { $d.requestData = $RequestData }

    $payload = @{ op = 6; d = $d } | ConvertTo-Json -Compress -Depth 6
    $script:Ws.Send($payload)
}

function Get-OrCreateAudioRow {
    param([string]$InputName)
    if ($script:AudioControls.ContainsKey($InputName)) {
        return $script:AudioControls[$InputName]
    }

    $row = New-Object System.Windows.Forms.Panel
    $row.Size = New-Object System.Drawing.Size(252, 46)
    $row.BackColor = $C_Panel
    $row.Margin = New-Object System.Windows.Forms.Padding(4, 4, 4, 2)

    $lbl = New-Object System.Windows.Forms.Label
    $lbl.Text = $InputName
    $lbl.Location = New-Object System.Drawing.Point(6, 4)
    $lbl.Size = New-Object System.Drawing.Size(172, 18)
    $lbl.ForeColor = $C_Text
    $lbl.Font = New-Object System.Drawing.Font("Segoe UI", 8.5)
    $lbl.AutoEllipsis = $true
    $row.Controls.Add($lbl)

    $btnMute = New-StyledButton "MUTE" 184 8 60 28 $C_Btn
    $btnMute.Font = New-Object System.Drawing.Font("Segoe UI", 8, [System.Drawing.FontStyle]::Bold)
    $btnMute.Tag = $InputName
    $btnMute.Add_Click({
        param($s, $e)
        Send-ObsRequest -RequestType "ToggleInputMute" -RequestData @{ inputName = $s.Tag } -Meta @{ InputName = $s.Tag }
    })
    $row.Controls.Add($btnMute)

    $meter = New-Object System.Windows.Forms.Panel
    $meter.Location = New-Object System.Drawing.Point(6, 26)
    $meter.Size = New-Object System.Drawing.Size(170, 12)
    $meter.BackColor = [System.Drawing.Color]::FromArgb(18, 20, 24)
    $meter.Tag = 0.0
    $DoubleBufProp.SetValue($meter, $true, $null)

    $meter.Add_Paint({
        param($s, $e)
        $g = $e.Graphics
        $lvl = [double]$s.Tag
        $w = $s.Width
        $h = $s.Height
        $fillW = [int]([Math]::Round($w * $lvl))
        if ($fillW -le 0) { return }

        $gEnd = [int]($w * 0.70)
        $yEnd = [int]($w * 0.88)

        $w1 = [Math]::Min($fillW, $gEnd)
        if ($w1 -gt 0) { $g.FillRectangle([System.Drawing.Brushes]::LimeGreen, 0, 0, $w1, $h) }
        if ($fillW -gt $gEnd) {
            $w2 = [Math]::Min($fillW, $yEnd) - $gEnd
            if ($w2 -gt 0) { $g.FillRectangle([System.Drawing.Brushes]::Gold, $gEnd, 0, $w2, $h) }
        }
        if ($fillW -gt $yEnd) {
            $w3 = $fillW - $yEnd
            if ($w3 -gt 0) { $g.FillRectangle([System.Drawing.Brushes]::Crimson, $yEnd, 0, $w3, $h) }
        }
    })
    $row.Controls.Add($meter)
    $flpAudio.Controls.Add($row)

    $entry = @{ Row = $row; Meter = $meter; MuteBtn = $btnMute; Muted = $false }
    $script:AudioControls[$InputName] = $entry

    Send-ObsRequest -RequestType "GetInputMute" -RequestData @{ inputName = $InputName } -Meta @{ InputName = $InputName }
    return $entry
}

function Set-MuteButtonVisual {
    param([string]$InputName, [bool]$Muted)
    if ($script:AudioControls.ContainsKey($InputName)) {
        $btn = $script:AudioControls[$InputName].MuteBtn
        $script:AudioControls[$InputName].Muted = $Muted
        if ($Muted) {
            $btn.Text = "MUTED"
            $btn.BackColor = $C_Active
        } else {
            $btn.Text = "ON"
            $btn.BackColor = $C_Green
        }
    }
}

function Update-StreamUi([bool]$active) {
    if ($active) {
        $btnStream.Text = "Aturar Stream (EN DIRECTE)"
        $btnStream.BackColor = $C_Active
    } else {
        $btnStream.Text = "Iniciar Stream"
        $btnStream.BackColor = $C_Btn
    }
}

function Update-RecordUi([bool]$active, [bool]$paused) {
    if ($active) {
        $btnRecord.Text = "Aturar Gravació (REC)"
        $btnRecord.BackColor = $C_Active
        $btnPause.Enabled = $true
        $btnPause.Text = if ($paused) { "Reprendre" } else { "Pausa" }
        $btnPause.BackColor = if ($paused) { $C_Accent } else { $C_Btn }
    } else {
        $btnRecord.Text = "Iniciar Gravació"
        $btnRecord.BackColor = $C_Btn
        $btnPause.Enabled = $false
        $btnPause.Text = "Pausa"
        $btnPause.BackColor = $C_Btn
    }
}

function Update-VcamUi([bool]$active) {
    if ($active) {
        $btnVcam.Text = "Càmera Virtual: ON"
        $btnVcam.BackColor = $C_Green
    } else {
        $btnVcam.Text = "Càmera Virtual: OFF"
        $btnVcam.BackColor = $C_Btn
    }
}

function Reset-DisconnectedState([string]$reason = "Desconnectat") {
    $script:IsIdentified = $false
    $script:ScreenshotInFlight = $false
    $script:PendingRequests.Clear()
    $tmrPreview.Stop()
    $btnConnect.Text = "Connectar"
    $btnConnect.BackColor = $C_Accent
    $lblStatus.Text = $reason
    $lblStatus.ForeColor = $C_SubText
    $lblPreviewStats.Text = "-- FPS | -- ms"
    Update-StreamUi $false
    Update-RecordUi $false $false
    Update-VcamUi $false
}

function Save-Config {
    try {
        $obj = [PSCustomObject]@{
            Host       = $txtHost.Text.Trim()
            Port       = [int]($txtPort.Text.Trim())
            Password   = $txtPass.Text
            Fps        = [int]$cmbFps.SelectedItem
            Resolution = $cmbRes.SelectedItem.ToString()
            Quality    = $Config.Quality
        }
        $obj | ConvertTo-Json | Set-Content -Path $ConfigPath -Encoding UTF8
    } catch { }
}

# ==============================================================================
# 5. TIMERS (Polling WebSocket + Polling Captura de Vídeo)
# ==============================================================================
$tmrPoll = New-Object System.Windows.Forms.Timer
$tmrPoll.Interval = 30

$tmrPreview = New-Object System.Windows.Forms.Timer
$tmrPreview.Interval = [int](1000 / [Math]::Max(1, [int]$cmbFps.SelectedItem))

$tmrPreview.Add_Tick({
    if (-not $script:IsIdentified -or -not $chkPreview.Checked -or [string]::IsNullOrWhiteSpace($script:CurrentScene)) { return }

    # Evitar cua de peticions: només demanar nou frame quan l'anterior ha tornat (o timeout > 3s)
    if ($script:ScreenshotInFlight -and (([DateTime]::UtcNow - $script:ScreenshotSentAt).TotalSeconds -lt 3)) {
        return
    }

    $parts = $cmbRes.SelectedItem.ToString().Split("x")
    $script:ScreenshotInFlight = $true
    $script:ScreenshotSentAt = [DateTime]::UtcNow

    Send-ObsRequest -RequestType "GetSourceScreenshot" -RequestData @{
        sourceName              = $script:CurrentScene
        imageFormat             = "jpg"
        imageWidth              = [int]$parts[0]
        imageHeight             = [int]$parts[1]
        imageCompressionQuality = $Config.Quality
    }
})

$tmrPoll.Add_Tick({
    $msgText = $null
    $processed = 0

    while ($processed -lt 25 -and $script:Ws.Incoming.TryDequeue([ref]$msgText)) {
        $processed++
        try { $msg = $msgText | ConvertFrom-Json } catch { continue }

        if ($msg._internal -eq "disconnected") {
            Reset-DisconnectedState "Desconnectat: $($msg.reason)"
            continue
        }

        switch ($msg.op) {
            # Op 0: Hello -> enviar Identify (Op 1)
            0 {
                $identifyData = @{
                    rpcVersion         = 1
                    # 511 (events bàsics) + 65536 (InputVolumeMeters en temps real)
                    eventSubscriptions = 66047
                }
                if ($msg.d.authentication) {
                    $identifyData.authentication = [ObsWsClient]::ComputeAuth(
                        $txtPass.Text,
                        $msg.d.authentication.salt,
                        $msg.d.authentication.challenge
                    )
                }
                $idPayload = @{ op = 1; d = $identifyData } | ConvertTo-Json -Compress -Depth 4
                $script:Ws.Send($idPayload)
            }

            # Op 2: Identified -> demanar estat inicial
            2 {
                $script:IsIdentified = $true
                $btnConnect.Text = "Desconnectar"
                $btnConnect.BackColor = $C_Active
                $lblStatus.Text = "Connectat a $($txtHost.Text):$($txtPort.Text)"
                $lblStatus.ForeColor = $C_Green
                Save-Config

                $flpAudio.Controls.Clear()
                $script:AudioControls.Clear()

                Send-ObsRequest -RequestType "GetSceneList"
                Send-ObsRequest -RequestType "GetStreamStatus"
                Send-ObsRequest -RequestType "GetRecordStatus"
                Send-ObsRequest -RequestType "GetVirtualCamStatus"
                $tmrPreview.Start()
            }

            # Op 5: Events en temps real
            5 {
                $ev = $msg.d
                switch ($ev.eventType) {
                    "CurrentProgramSceneChanged" {
                        $script:CurrentScene = $ev.eventData.sceneName
                        $script:UpdatingScenes = $true
                        $idx = $lstScenes.Items.IndexOf($script:CurrentScene)
                        if ($idx -ge 0) { $lstScenes.SelectedIndex = $idx }
                        $script:UpdatingScenes = $false
                    }
                    "SceneListChanged" {
                        Send-ObsRequest -RequestType "GetSceneList"
                    }
                    "StreamStateChanged" {
                        Update-StreamUi ([bool]$ev.eventData.outputActive)
                    }
                    "RecordStateChanged" {
                        $st = $ev.eventData.outputState
                        $isPaused = ($st -eq "OBS_WEBSOCKET_OUTPUT_PAUSED")
                        Update-RecordUi ([bool]$ev.eventData.outputActive) $isPaused
                    }
                    "VirtualcamStateChanged" {
                        Update-VcamUi ([bool]$ev.eventData.outputActive)
                    }
                    "InputMuteStateChanged" {
                        Set-MuteButtonVisual -InputName $ev.eventData.inputName -Muted ([bool]$ev.eventData.inputMuted)
                    }
                    "InputVolumeMeters" {
                        foreach ($inp in $ev.eventData.inputs) {
                            $entry = Get-OrCreateAudioRow -InputName $inp.inputName
                            $maxMul = 0.0
                            if ($inp.inputLevelsMul) {
                                foreach ($ch in $inp.inputLevelsMul) {
                                    if ($ch.Count -ge 2 -and [double]$ch[1] -gt $maxMul) {
                                        $maxMul = [double]$ch[1]
                                    }
                                }
                            }
                            # Conversió logarítmica (-60 dB .. 0 dB -> 0.0 .. 1.0)
                            $norm = 0.0
                            if ($maxMul -gt 0.0001) {
                                $db = 20.0 * [Math]::Log10($maxMul)
                                $norm = ($db + 60.0) / 60.0
                                if ($norm -lt 0.0) { $norm = 0.0 }
                                if ($norm -gt 1.0) { $norm = 1.0 }
                            }
                            if ([Math]::Abs(([double]$entry.Meter.Tag) - $norm) -gt 0.008) {
                                $entry.Meter.Tag = $norm
                                $entry.Meter.Invalidate()
                            }
                        }
                    }
                }
            }

            # Op 7: Respostes a peticions
            7 {
                $resp = $msg.d
                $meta = $null
                if ($script:PendingRequests.ContainsKey($resp.requestId)) {
                    $meta = $script:PendingRequests[$resp.requestId]
                    $script:PendingRequests.Remove($resp.requestId)
                }

                if (-not $resp.requestStatus.result) {
                    if ($resp.requestType -eq "GetSourceScreenshot") { $script:ScreenshotInFlight = $false }
                    continue
                }

                switch ($resp.requestType) {
                    "GetSceneList" {
                        $script:UpdatingScenes = $true
                        $lstScenes.Items.Clear()
                        $scenes = @($resp.responseData.scenes)
                        [Array]::Reverse($scenes)
                        foreach ($s in $scenes) { [void]$lstScenes.Items.Add($s.sceneName) }
                        $script:CurrentScene = $resp.responseData.currentProgramSceneName
                        $idx = $lstScenes.Items.IndexOf($script:CurrentScene)
                        if ($idx -ge 0) { $lstScenes.SelectedIndex = $idx }
                        $script:UpdatingScenes = $false
                    }
                    "GetStreamStatus" {
                        Update-StreamUi ([bool]$resp.responseData.outputActive)
                    }
                    "GetRecordStatus" {
                        Update-RecordUi ([bool]$resp.responseData.outputActive) ([bool]$resp.responseData.outputPaused)
                    }
                    "GetVirtualCamStatus" {
                        Update-VcamUi ([bool]$resp.responseData.outputActive)
                    }
                    "GetInputMute" {
                        if ($meta -and $meta.InputName) {
                            Set-MuteButtonVisual -InputName $meta.InputName -Muted ([bool]$resp.responseData.inputMuted)
                        }
                    }
                    "ToggleInputMute" {
                        if ($meta -and $meta.InputName) {
                            Set-MuteButtonVisual -InputName $meta.InputName -Muted ([bool]$resp.responseData.inputMuted)
                        }
                    }
                    "GetSourceScreenshot" {
                        $script:ScreenshotInFlight = $false
                        $imgData = $resp.responseData.imageData
                        if ($imgData -and $imgData.Contains(",")) {
                            try {
                                $b64 = $imgData.Split(",")[1]
                                $bytes = [Convert]::FromBase64String($b64)
                                $ms = New-Object System.IO.MemoryStream(,$bytes)
                                $tmp = [System.Drawing.Image]::FromStream($ms)
                                $bmp = New-Object System.Drawing.Bitmap($tmp)
                                $tmp.Dispose()
                                $ms.Dispose()

                                $old = $picPreview.Image
                                $picPreview.Image = $bmp
                                if ($old) { $old.Dispose() }

                                $now = [DateTime]::UtcNow
                                $latMs = [int](($now - $script:ScreenshotSentAt).TotalMilliseconds)
                                $fpsTxt = if ($script:LastFrameAt -ne [DateTime]::MinValue) {
                                    $dt = ($now - $script:LastFrameAt).TotalSeconds
                                    if ($dt -gt 0) { "{0:N1}" -f (1.0 / $dt) } else { "--" }
                                } else { "--" }
                                $script:LastFrameAt = $now
                                $lblPreviewStats.Text = "$fpsTxt FPS | $latMs ms | $([int]($bytes.Length / 1024)) KB"
                            } catch { }
                        }
                    }
                }
            }
        }
    }
})

# ==============================================================================
# 6. ESDEVENIMENTS D'USUARI
# ==============================================================================
$btnConnect.Add_Click({
    if ($script:Ws.IsConnected -or $script:IsIdentified) {
        $script:Ws.Disconnect()
        Reset-DisconnectedState "Desconnectat manualment"
    } else {
        $h = $txtHost.Text.Trim()
        $p = $txtPort.Text.Trim()
        $lblStatus.Text = "Connectant a ws://$h`:$p ..."
        $lblStatus.ForeColor = [System.Drawing.Color]::Gold
        $script:Ws.Connect("ws://$h`:$p")
    }
})

$cmbFps.Add_SelectedIndexChanged({
    $fps = [int]$cmbFps.SelectedItem
    if ($fps -gt 0) { $tmrPreview.Interval = [int](1000 / $fps) }
})

$chkPreview.Add_CheckedChanged({
    if (-not $chkPreview.Checked) {
        $lblPreviewStats.Text = "Preview pausat"
    }
})

$lstScenes.Add_SelectedIndexChanged({
    if ($script:UpdatingScenes -or -not $script:IsIdentified -or -not $lstScenes.SelectedItem) { return }
    $target = $lstScenes.SelectedItem.ToString()
    if ($target -ne $script:CurrentScene) {
        Send-ObsRequest -RequestType "SetCurrentProgramScene" -RequestData @{ sceneName = $target }
    }
})

$btnStream.Add_Click({ Send-ObsRequest -RequestType "ToggleStream" })
$btnRecord.Add_Click({ Send-ObsRequest -RequestType "ToggleRecord" })
$btnPause.Add_Click({  Send-ObsRequest -RequestType "ToggleRecordPause" })
$btnVcam.Add_Click({   Send-ObsRequest -RequestType "ToggleVirtualCam" })

$form.Add_FormClosing({
    $tmrPoll.Stop()
    $tmrPreview.Stop()
    Save-Config
    $script:Ws.Dispose()
    if ($picPreview.Image) { $picPreview.Image.Dispose() }
})

$tmrPoll.Start()
[void]$form.ShowDialog()