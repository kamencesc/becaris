<#
.SYNOPSIS
    Standalone Frida Session Log Analyzer (JSON & XML) in Windows Forms with Per-Monitor DPI Awareness V2.
.DESCRIPTION
    Single-file PowerShell GUI application to load, filter, sort, inspect, and export Frida session logs.
#>

# =============================================================================
# 1. Enable Native Per-Monitor DPI Awareness V2 (Must run before Forms load)
# =============================================================================
$DpiNativeCode = @"
using System;
using System.Runtime.InteropServices;

public static class NativeDpi {
    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool SetProcessDpiAwarenessContext(IntPtr dpiFlag);

    [DllImport("shcore.dll", SetLastError = true)]
    public static extern int SetProcessDpiAwareness(int awareness);

    [DllImport("user32.dll")]
    public static extern bool SetProcessDPIAware();

    public static void EnablePerMonitorV2() {
        try {
            // DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 = -4
            if (!SetProcessDpiAwarenessContext(new IntPtr(-4))) {
                // Fallback: PROCESS_PER_MONITOR_DPI_AWARE = 2
                SetProcessDpiAwareness(2);
            }
        } catch {
            try { SetProcessDPIAware(); } catch { }
        }
    }
}
"@

Add-Type -TypeDefinition $DpiNativeCode -Language CSharp
[NativeDpi]::EnablePerMonitorV2()

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

# =============================================================================
# 2. Custom ListViewColumnSorter for Clicking Any Column Header to Sort
# =============================================================================
$SorterCode = @"
using System;
using System.Collections;
using System.Windows.Forms;

public class ListViewColumnSorter : IComparer {
    public int SortColumn { get; set; }
    public SortOrder Order { get; set; }

    public ListViewColumnSorter() {
        SortColumn = 0;
        Order = SortOrder.None;
    }

    public int Compare(object x, object y) {
        if (Order == SortOrder.None) return 0;

        ListViewItem itemX = (ListViewItem)x;
        ListViewItem itemY = (ListViewItem)y;

        string textX = itemX.SubItems.Count > SortColumn ? itemX.SubItems[SortColumn].Text : "";
        string textY = itemY.SubItems.Count > SortColumn ? itemY.SubItems[SortColumn].Text : "";

        int result;
        if (SortColumn == 0) {
            int numX, numY;
            if (int.TryParse(textX, out numX) && int.TryParse(textY, out numY)) {
                result = numX.CompareTo(numY);
            } else {
                result = String.Compare(textX, textY, StringComparison.OrdinalIgnoreCase);
            }
        } else {
            result = String.Compare(textX, textY, StringComparison.OrdinalIgnoreCase);
        }

        return (Order == SortOrder.Ascending) ? result : -result;
    }
}
"@
Add-Type -TypeDefinition $SorterCode -ReferencedAssemblies System.Windows.Forms -Language CSharp

# =============================================================================
# 3. Application State
# =============================================================================
$Script:CurrentFilePath = $null
$Script:AllRecords      = [System.Collections.Generic.List[PSCustomObject]]::new()
$Script:FilteredRecords = [System.Collections.Generic.List[PSCustomObject]]::new()
$Script:SuppressEvents  = $false
$Script:ColumnSorter    = New-Object ListViewColumnSorter

# Color palette for categories
$ColorErrorBg  = [System.Drawing.Color]::FromArgb(253, 237, 236)
$ColorErrorFg  = [System.Drawing.Color]::FromArgb(120, 40, 31)
$ColorAgentBg  = [System.Drawing.Color]::FromArgb(232, 248, 245)
$ColorAgentFg  = [System.Drawing.Color]::FromArgb(14, 98, 81)
$ColorSystemBg = [System.Drawing.Color]::FromArgb(242, 244, 244)
$ColorSystemFg = [System.Drawing.Color]::FromArgb(66, 73, 73)

# =============================================================================
# 4. Build Main Form & Controls (DPI-Aware Layout)
# =============================================================================
$Form = New-Object System.Windows.Forms.Form
$Form.Text = "Frida Session Log Analyzer"
$Form.ClientSize = New-Object System.Drawing.Size(1340, 800)
$Form.MinimumSize = New-Object System.Drawing.Size(960, 560)
$Form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
$Form.AutoScaleDimensions = New-Object System.Drawing.SizeF(96, 96)
$Form.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::Dpi
$Form.Font = New-Object System.Drawing.Font("Segoe UI", 9.5)
$Form.AllowDrop = $true

# --- 1. Top Toolbar (FlowLayoutPanel) ---
$Toolbar = New-Object System.Windows.Forms.FlowLayoutPanel
$Toolbar.Dock = [System.Windows.Forms.DockStyle]::Top
$Toolbar.AutoSize = $true
$Toolbar.AutoSizeMode = [System.Windows.Forms.AutoSizeMode]::GrowAndShrink
$Toolbar.Padding = New-Object System.Windows.Forms.Padding(8, 6, 8, 6)
$Toolbar.BackColor = [System.Drawing.Color]::FromArgb(248, 249, 250)
$Toolbar.WrapContents = $true

$BtnOpen = New-Object System.Windows.Forms.Button
$BtnOpen.Text = "Open Log File (JSON/XML)"
$BtnOpen.AutoSize = $true
$BtnOpen.Padding = New-Object System.Windows.Forms.Padding(6, 2, 6, 2)
$BtnOpen.Margin = New-Object System.Windows.Forms.Padding(0, 2, 6, 2)
$BtnOpen.UseVisualStyleBackColor = $true

$BtnReload = New-Object System.Windows.Forms.Button
$BtnReload.Text = "Reload Current File"
$BtnReload.AutoSize = $true
$BtnReload.Enabled = $false
$BtnReload.Padding = New-Object System.Windows.Forms.Padding(6, 2, 6, 2)
$BtnReload.Margin = New-Object System.Windows.Forms.Padding(0, 2, 12, 2)
$BtnReload.UseVisualStyleBackColor = $true

$LblCat = New-Object System.Windows.Forms.Label
$LblCat.Text = "Category:"
$LblCat.AutoSize = $true
$LblCat.Margin = New-Object System.Windows.Forms.Padding(4, 8, 2, 2)

$CmbCategory = New-Object System.Windows.Forms.ComboBox
$CmbCategory.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
$CmbCategory.Width = 105
$CmbCategory.Margin = New-Object System.Windows.Forms.Padding(0, 4, 10, 2)
[void]$CmbCategory.Items.AddRange(@("All", "agent", "system", "error"))
$CmbCategory.SelectedIndex = 0

$LblApi = New-Object System.Windows.Forms.Label
$LblApi.Text = "API / Event:"
$LblApi.AutoSize = $true
$LblApi.Margin = New-Object System.Windows.Forms.Padding(4, 8, 2, 2)

$CmbApiEvent = New-Object System.Windows.Forms.ComboBox
$CmbApiEvent.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
$CmbApiEvent.Width = 175
$CmbApiEvent.Margin = New-Object System.Windows.Forms.Padding(0, 4, 10, 2)
[void]$CmbApiEvent.Items.Add("All")
$CmbApiEvent.SelectedIndex = 0

$LblSearch = New-Object System.Windows.Forms.Label
$LblSearch.Text = "Search:"
$LblSearch.AutoSize = $true
$LblSearch.Margin = New-Object System.Windows.Forms.Padding(4, 8, 2, 2)

$TxtSearch = New-Object System.Windows.Forms.TextBox
$TxtSearch.Width = 220
$TxtSearch.Margin = New-Object System.Windows.Forms.Padding(0, 4, 6, 2)

$ChkRegex = New-Object System.Windows.Forms.CheckBox
$ChkRegex.Text = "Regex"
$ChkRegex.AutoSize = $true
$ChkRegex.Margin = New-Object System.Windows.Forms.Padding(2, 6, 12, 2)

$BtnExport = New-Object System.Windows.Forms.Button
$BtnExport.Text = "Export Filtered View to CSV"
$BtnExport.AutoSize = $true
$BtnExport.Padding = New-Object System.Windows.Forms.Padding(6, 2, 6, 2)
$BtnExport.Margin = New-Object System.Windows.Forms.Padding(0, 2, 0, 2)
$BtnExport.UseVisualStyleBackColor = $true

$Toolbar.Controls.AddRange(@(
    $BtnOpen, $BtnReload,
    $LblCat, $CmbCategory,
    $LblApi, $CmbApiEvent,
    $LblSearch, $TxtSearch, $ChkRegex,
    $BtnExport
))

# --- 2. Bottom Status Bar (StatusStrip) ---
$StatusStrip = New-Object System.Windows.Forms.StatusStrip
$StatusStrip.SizingGrip = $true

$StatusTotal = New-Object System.Windows.Forms.ToolStripStatusLabel
$StatusTotal.Text = "Total Loaded: 0"
$StatusTotal.BorderSides = [System.Windows.Forms.ToolStripStatusLabelBorderSides]::Right

$StatusFiltered = New-Object System.Windows.Forms.ToolStripStatusLabel
$StatusFiltered.Text = "Filtered: 0"
$StatusFiltered.BorderSides = [System.Windows.Forms.ToolStripStatusLabelBorderSides]::Right

$StatusTimeSpan = New-Object System.Windows.Forms.ToolStripStatusLabel
$StatusTimeSpan.Text = "Time Span: N/A"
$StatusTimeSpan.BorderSides = [System.Windows.Forms.ToolStripStatusLabelBorderSides]::Right

$StatusUniqueApis = New-Object System.Windows.Forms.ToolStripStatusLabel
$StatusUniqueApis.Text = "Unique APIs: 0"
$StatusUniqueApis.Spring = $true
$StatusUniqueApis.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft

[void]$StatusStrip.Items.AddRange(@($StatusTotal, $StatusFiltered, $StatusTimeSpan, $StatusUniqueApis))

# --- 3. Main Split Workspace (SplitContainer) ---
$MainSplit = New-Object System.Windows.Forms.SplitContainer
$MainSplit.Dock = [System.Windows.Forms.DockStyle]::Fill
$MainSplit.Orientation = [System.Windows.Forms.Orientation]::Vertical
$MainSplit.SplitterDistance = 780
$MainSplit.SplitterWidth = 6

# Left Pane: Main Log ListView (Treeview-equivalent Table)
$LvLogs = New-Object System.Windows.Forms.ListView
$LvLogs.Dock = [System.Windows.Forms.DockStyle]::Fill
$LvLogs.View = [System.Windows.Forms.View]::Details
$LvLogs.FullRowSelect = $true
$LvLogs.GridLines = $true
$LvLogs.HideSelection = $false
$LvLogs.MultiSelect = $false
$LvLogs.ListViewItemSorter = $Script:ColumnSorter

# Enable DoubleBuffering on ListView to prevent flicker on high-DPI displays
$LvType = $LvLogs.GetType()
$PropInfo = $LvType.GetProperty("DoubleBuffered", [System.Reflection.BindingFlags]::Instance -bor [System.Reflection.BindingFlags]::NonPublic)
if ($null -ne $PropInfo) { $PropInfo.SetValue($LvLogs, $true, $null) }

[void]$LvLogs.Columns.Add("#", 55)
[void]$LvLogs.Columns.Add("Timestamp", 175)
[void]$LvLogs.Columns.Add("Category", 85)
[void]$LvLogs.Columns.Add("Event / API", 165)
[void]$LvLogs.Columns.Add("Summary / Message", 420)

$MainSplit.Panel1.Controls.Add($LvLogs)
$MainSplit.Panel1.Padding = New-Object System.Windows.Forms.Padding(8, 6, 2, 6)

# Right Pane: Detail Inspector (Nested Horizontal SplitContainer)
$RightSplit = New-Object System.Windows.Forms.SplitContainer
$RightSplit.Dock = [System.Windows.Forms.DockStyle]::Fill
$RightSplit.Orientation = [System.Windows.Forms.Orientation]::Horizontal
$RightSplit.SplitterDistance = 360
$RightSplit.SplitterWidth = 6

# Right Top: Structured Property / Value Table
$GrpProps = New-Object System.Windows.Forms.GroupBox
$GrpProps.Text = "Structured Payload (Data / Payload Fields)"
$GrpProps.Dock = [System.Windows.Forms.DockStyle]::Fill
$GrpProps.Padding = New-Object System.Windows.Forms.Padding(6)

$LvProps = New-Object System.Windows.Forms.ListView
$LvProps.Dock = [System.Windows.Forms.DockStyle]::Fill
$LvProps.View = [System.Windows.Forms.View]::Details
$LvProps.FullRowSelect = $true
$LvProps.GridLines = $true
$LvProps.HideSelection = $false
$LvProps.MultiSelect = $false
if ($null -ne $PropInfo) { $PropInfo.SetValue($LvProps, $true, $null) }

[void]$LvProps.Columns.Add("Property", 145)
[void]$LvProps.Columns.Add("Value", 320)

$GrpProps.Controls.Add($LvProps)
$RightSplit.Panel1.Controls.Add($GrpProps)

# Right Bottom: Full Raw Message + Copy Value Button
$GrpRaw = New-Object System.Windows.Forms.GroupBox
$GrpRaw.Text = "Full Raw Message & Structured Payload"
$GrpRaw.Dock = [System.Windows.Forms.DockStyle]::Fill
$GrpRaw.Padding = New-Object System.Windows.Forms.Padding(6)

$PnlRawTop = New-Object System.Windows.Forms.Panel
$PnlRawTop.Dock = [System.Windows.Forms.DockStyle]::Top
$PnlRawTop.Height = 32

$LblCopyHint = New-Object System.Windows.Forms.Label
$LblCopyHint.Text = "Copies selected Property Value (or full raw message if none selected)"
$LblCopyHint.ForeColor = [System.Drawing.Color]::DimGray
$LblCopyHint.AutoSize = $true
$LblCopyHint.Location = New-Object System.Drawing.Point(2, 7)

$BtnCopyValue = New-Object System.Windows.Forms.Button
$BtnCopyValue.Text = "Copy Value"
$BtnCopyValue.AutoSize = $true
$BtnCopyValue.Dock = [System.Windows.Forms.DockStyle]::Right
$BtnCopyValue.UseVisualStyleBackColor = $true

$PnlRawTop.Controls.Add($LblCopyHint)
$PnlRawTop.Controls.Add($BtnCopyValue)

$TxtRaw = New-Object System.Windows.Forms.TextBox
$TxtRaw.Dock = [System.Windows.Forms.DockStyle]::Fill
$TxtRaw.Multiline = $true
$TxtRaw.ReadOnly = $true
$TxtRaw.ScrollBars = [System.Windows.Forms.ScrollBars]::Both
$TxtRaw.WordWrap = $true
$TxtRaw.Font = New-Object System.Drawing.Font("Consolas", 9.5)
$TxtRaw.BackColor = [System.Drawing.Color]::FromArgb(250, 250, 250)

$GrpRaw.Controls.Add($TxtRaw)
$GrpRaw.Controls.Add($PnlRawTop)
$RightSplit.Panel2.Controls.Add($GrpRaw)

$MainSplit.Panel2.Controls.Add($RightSplit)
$MainSplit.Panel2.Padding = New-Object System.Windows.Forms.Padding(2, 6, 8, 6)

# Add Controls in correct Z-order so Dock=Fill works properly
$Form.Controls.Add($MainSplit)
$Form.Controls.Add($Toolbar)
$Form.Controls.Add($StatusStrip)

# =============================================================================
# 5. Core Parsing & Filtering Functions
# =============================================================================
function New-UnifiedLogRecord {
    param(
        [int]$Index,
        [string]$Timestamp,
        [string]$Category,
        [string]$Message,
        [System.Collections.Specialized.OrderedDictionary]$DataDict
    )

    $catNorm = if ([string]::IsNullOrWhiteSpace($Category)) { "system" } else { $Category.Trim().ToLowerInvariant() }
    $tsNorm  = if ($null -ne $Timestamp) { $Timestamp.Trim() } else { "" }
    $msgNorm = if ($null -ne $Message)   { $Message } else { "" }

    $apiVal = if ($DataDict.Contains("api"))   { [string]$DataDict["api"] }   else { "" }
    $evtVal = if ($DataDict.Contains("event")) { [string]$DataDict["event"] } else { "" }

    if ($evtVal -and $apiVal) {
        $eventApi = "$evtVal | $apiVal"
    } elseif ($apiVal) {
        $eventApi = $apiVal
    } elseif ($evtVal) {
        $eventApi = $evtVal
    } else {
        $eventApi = "N/A"
    }

    $flatPairs = foreach ($entry in $DataDict.GetEnumerator()) {
        "$($entry.Key)=$($entry.Value)"
    }
    $flatPayload = $flatPairs -join " "

    return [PSCustomObject]@{
        Index      = $Index
        Timestamp  = $tsNorm
        Category   = $catNorm
        EventApi   = $eventApi
        Api        = $apiVal
        Event      = $evtVal
        Message    = $msgNorm
        DataDict   = $DataDict
        SearchBlob = "$tsNorm $catNorm $msgNorm $flatPayload"
    }
}

function Parse-FridaLogFile {
    param([string]$FilePath)

    if (-not (Test-Path -LiteralPath $FilePath)) {
        throw "File not found: $FilePath"
    }

    $rawText = Get-Content -LiteralPath $FilePath -Raw -Encoding UTF8
    if ([string]::IsNullOrWhiteSpace($rawText)) {
        return [System.Collections.Generic.List[PSCustomObject]]::new()
    }

    $trimmed = $rawText.TrimStart()
    $ext = [System.IO.Path]::GetExtension($FilePath).ToLowerInvariant()

    $isXml  = ($ext -eq ".xml") -or $trimmed.StartsWith("<")
    $isJson = (($ext -eq ".json") -or $trimmed.StartsWith("[") -or $trimmed.StartsWith("{")) -and (-not $trimmed.StartsWith("<"))

    $records = [System.Collections.Generic.List[PSCustomObject]]::new()
    $idx = 1

    if ($isJson) {
        # Strip inline // comments if sample JSON includes them outside strings
        $cleanedJson = [regex]::Replace($rawText, '(?m)(?<=^([^"]|"[^"]*")*)\s*//.*$', '')
        $parsedJson = $cleanedJson | ConvertFrom-Json
        if ($parsedJson -isnot [System.Collections.IEnumerable] -or $parsedJson -is [string]) {
            $parsedJson = @($parsedJson)
        }

        foreach ($item in $parsedJson) {
            if ($null -eq $item) { continue }
            $ts  = [string]$item.timestamp
            $cat = [string]$item.category
            $msg = [string]$item.message

            $dict = New-Object System.Collections.Specialized.OrderedDictionary
            $dataObj = $item.data
            if ($null -ne $dataObj) {
                if ($dataObj -is [string] -or $dataObj -is [ValueType]) {
                    $dict["value"] = [string]$dataObj
                } elseif ($dataObj -is [System.Collections.IDictionary]) {
                    foreach ($k in $dataObj.Keys) {
                        $dict[[string]$k] = [string]$dataObj[$k]
                    }
                } else {
                    foreach ($prop in $dataObj.PSObject.Properties) {
                        $dict[$prop.Name] = [string]$prop.Value
                    }
                }
            }

            $records.Add((New-UnifiedLogRecord -Index $idx -Timestamp $ts -Category $cat -Message $msg -DataDict $dict))
            $idx++
        }
    }
    elseif ($isXml) {
        [xml]$xmlDoc = $rawText
        $nodes = $xmlDoc.SelectNodes("//LogEntry")
        foreach ($node in $nodes) {
            $ts  = [string]$node.GetAttribute("timestamp")
            $cat = [string]$node.GetAttribute("category")
            $msg = if ($null -ne $node.DisplayMessage) { [string]$node.DisplayMessage } else { "" }

            $dict = New-Object System.Collections.Specialized.OrderedDictionary
            $payloadNode = $node.SelectSingleNode("Payload")
            if ($null -ne $payloadNode) {
                $childElements = @($payloadNode.ChildNodes | Where-Object { $_.NodeType -eq [System.Xml.XmlNodeType]::Element })
                if ($childElements.Count -gt 0) {
                    foreach ($child in $childElements) {
                        $dict[$child.Name] = [string]$child.InnerText
                    }
                } else {
                    $plainText = [string]$payloadNode.InnerText
                    if (-not [string]::IsNullOrWhiteSpace($plainText)) {
                        $dict["value"] = $plainText.Trim()
                    }
                }
            }

            $records.Add((New-UnifiedLogRecord -Index $idx -Timestamp $ts -Category $cat -Message $msg -DataDict $dict))
            $idx++
        }
    }
    else {
        throw "Unsupported file format. Please select a valid Frida JSON or XML log file."
    }

    return $records
}

function Update-DynamicApiDropdown {
    $Script:SuppressEvents = $true
    $prevSelected = [string]$CmbApiEvent.SelectedItem

    $uniqueValues = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($rec in $Script:AllRecords) {
        if (-not [string]::IsNullOrWhiteSpace($rec.Api))   { [void]$uniqueValues.Add($rec.Api) }
        if (-not [string]::IsNullOrWhiteSpace($rec.Event)) { [void]$uniqueValues.Add($rec.Event) }
    }

    $CmbApiEvent.BeginUpdate()
    $CmbApiEvent.Items.Clear()
    [void]$CmbApiEvent.Items.Add("All")
    foreach ($val in $uniqueValues) {
        [void]$CmbApiEvent.Items.Add($val)
    }

    if ($CmbApiEvent.Items.Contains($prevSelected)) {
        $CmbApiEvent.SelectedItem = $prevSelected
    } else {
        $CmbApiEvent.SelectedIndex = 0
    }
    $CmbApiEvent.EndUpdate()
    $Script:SuppressEvents = $false
}

function Update-StatusBarMetrics {
    $total = $Script:AllRecords.Count
    $filtered = $Script:FilteredRecords.Count

    $StatusTotal.Text    = "Total Loaded: $total"
    $StatusFiltered.Text = "Filtered: $filtered"

    $uniqueApis = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $timestamps = [System.Collections.Generic.List[datetime]]::new()

    foreach ($rec in $Script:AllRecords) {
        if (-not [string]::IsNullOrWhiteSpace($rec.Api)) {
            [void]$uniqueApis.Add($rec.Api)
        }
        $parsedDt = [datetime]::MinValue
        if ([datetime]::TryParse($rec.Timestamp, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$parsedDt)) {
            $timestamps.Add($parsedDt)
        }
    }

    $StatusUniqueApis.Text = "Unique APIs Triggered: $($uniqueApis.Count)"

    if ($timestamps.Count -ge 2) {
        $minDt = $timestamps[0]
        $maxDt = $timestamps[0]
        foreach ($dt in $timestamps) {
            if ($dt -lt $minDt) { $minDt = $dt }
            if ($dt -gt $maxDt) { $maxDt = $dt }
        }
        $span = $maxDt - $minDt
        $StatusTimeSpan.Text = ("Time Span: {0:hh\:mm\:ss\.fff} ({1:0.###}s)" -f $span, $span.TotalSeconds)
    }
    elseif ($timestamps.Count -eq 1) {
        $StatusTimeSpan.Text = "Time Span: 00:00:00.000 (Single Entry)"
    }
    else {
        $StatusTimeSpan.Text = "Time Span: N/A"
    }
}

function Apply-Filters {
    if ($Script:SuppressEvents) { return }

    $catFilter = [string]$CmbCategory.SelectedItem
    $apiFilter = [string]$CmbApiEvent.SelectedItem
    $searchTxt = $TxtSearch.Text
    $useRegex  = $ChkRegex.Checked

    $regexObj = $null
    if (-not [string]::IsNullOrEmpty($searchTxt) -and $useRegex) {
        try {
            $regexObj = [regex]::new($searchTxt, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
            $TxtSearch.BackColor = [System.Drawing.SystemColors]::Window
        } catch {
            $TxtSearch.BackColor = [System.Drawing.Color]::FromArgb(255, 220, 220)
            return
        }
    } else {
        $TxtSearch.BackColor = [System.Drawing.SystemColors]::Window
    }

    $Script:FilteredRecords.Clear()

    foreach ($rec in $Script:AllRecords) {
        if ($catFilter -and $catFilter -ne "All") {
            if ($rec.Category -ne $catFilter.ToLowerInvariant()) { continue }
        }

        if ($apiFilter -and $apiFilter -ne "All") {
            if ($rec.Api -ne $apiFilter -and $rec.Event -ne $apiFilter -and $rec.EventApi -ne $apiFilter) {
                continue
            }
        }

        if (-not [string]::IsNullOrEmpty($searchTxt)) {
            if ($useRegex -and $null -ne $regexObj) {
                if (-not $regexObj.IsMatch($rec.SearchBlob)) { continue }
            } else {
                if ($rec.SearchBlob.IndexOf($searchTxt, [System.StringComparison]::OrdinalIgnoreCase) -lt 0) {
                    continue
                }
            }
        }

        $Script:FilteredRecords.Add($rec)
    }

    # Populate Main ListView
    $LvLogs.BeginUpdate()
    $LvLogs.ListViewItemSorter = $null
    $LvLogs.Items.Clear()

    $itemsArray = [System.Collections.Generic.List[System.Windows.Forms.ListViewItem]]::new($Script:FilteredRecords.Count)
    foreach ($rec in $Script:FilteredRecords) {
        $lvi = New-Object System.Windows.Forms.ListViewItem([string]$rec.Index)
        [void]$lvi.SubItems.Add($rec.Timestamp)
        [void]$lvi.SubItems.Add($rec.Category)
        [void]$lvi.SubItems.Add($rec.EventApi)
        [void]$lvi.SubItems.Add($rec.Message)
        $lvi.Tag = $rec

        switch ($rec.Category) {
            "error" {
                $lvi.BackColor = $ColorErrorBg
                $lvi.ForeColor = $ColorErrorFg
            }
            "agent" {
                $lvi.BackColor = $ColorAgentBg
                $lvi.ForeColor = $ColorAgentFg
            }
            default {
                $lvi.BackColor = $ColorSystemBg
                $lvi.ForeColor = $ColorSystemFg
            }
        }
        $itemsArray.Add($lvi)
    }

    if ($itemsArray.Count -gt 0) {
        $LvLogs.Items.AddRange($itemsArray.ToArray())
    }
    $LvLogs.ListViewItemSorter = $Script:ColumnSorter
    if ($Script:ColumnSorter.Order -ne [System.Windows.Forms.SortOrder]::None) {
        $LvLogs.Sort()
    }
    $LvLogs.EndUpdate()

    Update-StatusBarMetrics
}

function Clear-DetailInspector {
    $LvProps.Items.Clear()
    $TxtRaw.Text = ""
}

function Load-FridaFile {
    param([string]$FilePath)

    try {
        $Form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
        $parsed = Parse-FridaLogFile -FilePath $FilePath
        $Script:CurrentFilePath = $FilePath
        $Script:AllRecords = $parsed
        $BtnReload.Enabled = $true
        $Form.Text = "Frida Session Log Analyzer - $([System.IO.Path]::GetFileName($FilePath))"

        Clear-DetailInspector
        Update-DynamicApiDropdown
        Apply-Filters
    } catch {
        [System.Windows.Forms.MessageBox]::Show(
            $Form,
            "Failed to parse log file:`r`n$($_.Exception.Message)",
            "Load Error",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Error
        ) | Out-Null
    } finally {
        $Form.Cursor = [System.Windows.Forms.Cursors]::Default
    }
}

# =============================================================================
# 6. Wire Up GUI Event Handlers
# =============================================================================
$BtnOpen.Add_Click({
    $ofd = New-Object System.Windows.Forms.OpenFileDialog
    $ofd.Title = "Open Frida Session Log File (JSON or XML)"
    $ofd.Filter = "Frida Log Files (*.json;*.xml)|*.json;*.xml|JSON Files (*.json)|*.json|XML Files (*.xml)|*.xml|All Files (*.*)|*.*"
    if ($ofd.ShowDialog($Form) -eq [System.Windows.Forms.DialogResult]::OK) {
        Load-FridaFile -FilePath $ofd.FileName
    }
})

$BtnReload.Add_Click({
    if ($Script:CurrentFilePath -and (Test-Path -LiteralPath $Script:CurrentFilePath)) {
        Load-FridaFile -FilePath $Script:CurrentFilePath
    }
})

# Native Drag-and-Drop File Support
$Form.Add_DragEnter({
    param($sender, $e)
    if ($e.Data.GetDataPresent([System.Windows.Forms.DataFormats]::FileDrop)) {
        $e.Effect = [System.Windows.Forms.DragDropEffects]::Copy
    } else {
        $e.Effect = [System.Windows.Forms.DragDropEffects]::None
    }
})

$Form.Add_DragDrop({
    param($sender, $e)
    $files = $e.Data.GetData([System.Windows.Forms.DataFormats]::FileDrop)
    if ($null -ne $files -and $files.Count -gt 0) {
        Load-FridaFile -FilePath $files[0]
    }
})

$CmbCategory.Add_SelectedIndexChanged({ Apply-Filters })
$CmbApiEvent.Add_SelectedIndexChanged({ Apply-Filters })
$TxtSearch.Add_TextChanged({ Apply-Filters })
$ChkRegex.Add_CheckedChanged({ Apply-Filters })

# Column Click Sorting
$LvLogs.Add_ColumnClick({
    param($sender, $e)
    if ($e.Column -eq $Script:ColumnSorter.SortColumn) {
        if ($Script:ColumnSorter.Order -eq [System.Windows.Forms.SortOrder]::Ascending) {
            $Script:ColumnSorter.Order = [System.Windows.Forms.SortOrder]::Descending
        } else {
            $Script:ColumnSorter.Order = [System.Windows.Forms.SortOrder]::Ascending
        }
    } else {
        $Script:ColumnSorter.SortColumn = $e.Column
        $Script:ColumnSorter.Order = [System.Windows.Forms.SortOrder]::Ascending
    }
    $LvLogs.Sort()
})

# Row Selection -> Populate Detail Inspector
$LvLogs.Add_SelectedIndexChanged({
    if ($LvLogs.SelectedItems.Count -eq 0) {
        Clear-DetailInspector
        return
    }

    $rec = $LvLogs.SelectedItems[0].Tag
    if ($null -eq $rec) { return }

    $LvProps.BeginUpdate()
    $LvProps.Items.Clear()
    foreach ($entry in $rec.DataDict.GetEnumerator()) {
        $pItem = New-Object System.Windows.Forms.ListViewItem([string]$entry.Key)
        [void]$pItem.SubItems.Add([string]$entry.Value)
        [void]$LvProps.Items.Add($pItem)
    }
    $LvProps.EndUpdate()

    $payloadJson = if ($rec.DataDict.Count -gt 0) {
        $rec.DataDict | ConvertTo-Json -Depth 5
    } else {
        "{}"
    }

    $TxtRaw.Text = (
        "Timestamp : $($rec.Timestamp)`r`n" +
        "Category  : $($rec.Category)`r`n" +
        "Event/API : $($rec.EventApi)`r`n" +
        ("-" * 64) + "`r`n" +
        "Raw Message:`r`n$($rec.Message)`r`n`r`n" +
        "Structured Payload:`r`n$payloadJson"
    )
})

# Copy Value Button (Copies selected Property Value, or raw message if none selected)
$BtnCopyValue.Add_Click({
    $textToCopy = $null

    if ($LvProps.SelectedItems.Count -gt 0) {
        $textToCopy = $LvProps.SelectedItems[0].SubItems[1].Text
    } elseif ($LvLogs.SelectedItems.Count -gt 0) {
        $rec = $LvLogs.SelectedItems[0].Tag
        $textToCopy = $rec.Message
    } elseif (-not [string]::IsNullOrWhiteSpace($TxtRaw.Text)) {
        $textToCopy = $TxtRaw.Text
    }

    if (-not [string]::IsNullOrEmpty($textToCopy)) {
        [System.Windows.Forms.Clipboard]::SetText($textToCopy)
    }
})

# Export Filtered View to CSV
$BtnExport.Add_Click({
    if ($Script:FilteredRecords.Count -eq 0) {
        [System.Windows.Forms.MessageBox]::Show(
            $Form,
            "No filtered records available to export.",
            "Export CSV",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Information
        ) | Out-Null
        return
    }

    $sfd = New-Object System.Windows.Forms.SaveFileDialog
    $sfd.Title = "Export Filtered Logs to CSV"
    $sfd.Filter = "CSV File (*.csv)|*.csv|All Files (*.*)|*.*"
    $sfd.FileName = "frida_filtered_logs.csv"

    if ($sfd.ShowDialog($Form) -eq [System.Windows.Forms.DialogResult]::OK) {
        try {
            $exportRows = foreach ($rec in $Script:FilteredRecords) {
                [PSCustomObject]@{
                    Index     = $rec.Index
                    Timestamp = $rec.Timestamp
                    Category  = $rec.Category
                    EventApi  = $rec.EventApi
                    Message   = $rec.Message
                    Payload   = ($rec.DataDict | ConvertTo-Json -Compress)
                }
            }
            $exportRows | Export-Csv -LiteralPath $sfd.FileName -NoTypeInformation -Encoding UTF8
            [System.Windows.Forms.MessageBox]::Show(
                $Form,
                "Successfully exported $($Script:FilteredRecords.Count) records to:`r`n$($sfd.FileName)",
                "Export Complete",
                [System.Windows.Forms.MessageBoxButtons]::OK,
                [System.Windows.Forms.MessageBoxIcon]::Information
            ) | Out-Null
        } catch {
            [System.Windows.Forms.MessageBox]::Show(
                $Form,
                "Failed to export CSV:`r`n$($_.Exception.Message)",
                "Export Error",
                [System.Windows.Forms.MessageBoxButtons]::OK,
                [System.Windows.Forms.MessageBoxIcon]::Error
            ) | Out-Null
        }
    }
})

# =============================================================================
# 7. Launch Application
# =============================================================================
[void][System.Windows.Forms.Application]::Run($Form)
