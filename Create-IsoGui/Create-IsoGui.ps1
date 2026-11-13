Add-Type -AssemblyName System.Windows.Forms;
Add-Type -AssemblyName System.Drawing;

# Enable High-DPI Awareness before initializing UI
if (-not ("DpiHelper" -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public class DpiHelper {
    [DllImport("shcore.dll")]
    public static extern int SetProcessDpiAwareness(int value);
    [DllImport("user32.dll")]
    public static extern bool SetProcessDPIAware();
    public static void EnableHighDpi() {
        try {
            SetProcessDpiAwareness(2);
        } catch {
            SetProcessDPIAware();
        }
    }
}
"@;
}
[DpiHelper]::EnableHighDpi();
[System.Windows.Forms.Application]::EnableVisualStyles();
[System.Windows.Forms.Application]::SetCompatibleTextRenderingDefault($false);

# --- Helper Functions: Format & Calculate Sizes ---
function Format-ByteSize {
    param ([long]$Bytes)
    if ($Bytes -ge 1GB) { return "{0:N2} GB" -f ($Bytes / 1GB); }
    if ($Bytes -ge 1MB) { return "{0:N2} MB" -f ($Bytes / 1MB); }
    if ($Bytes -ge 1KB) { return "{0:N2} KB" -f ($Bytes / 1KB); }
    return "$Bytes B";
}

function Get-PathSize {
    param ([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return [int64]0; }
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue;
    if (-not $item) { return [int64]0; }
    if (-not $item.PSIsContainer) { return [int64]$item.Length; }

    $sum = [int64]0;
    try {
        foreach ($f in [System.IO.Directory]::EnumerateFiles($item.FullName, "*", [System.IO.SearchOption]::AllDirectories)) {
            try { $sum += ([System.IO.FileInfo]$f).Length; } catch {}
        }
    } catch {
        # Fallback if a subfolder denies access during AllDirectories enumeration
        Get-ChildItem -LiteralPath $item.FullName -Recurse -File -Force -ErrorAction SilentlyContinue | ForEach-Object {
            $sum += $_.Length;
        }
    }
    return $sum;
}

# --- Core Function: Create ISO with Progress Callback ---
function New-IsoFile {
    param (
        [string[]]$SourcePaths,
        [string]$DestinationIso,
        [string]$VolumeTitle = "DVD_ROM",
        [scriptblock]$OnProgress
    )

    if ([string]::IsNullOrWhiteSpace($VolumeTitle)) { $VolumeTitle = "ARCHIVE"; }
    if ($VolumeTitle.Length -gt 16) { $VolumeTitle = $VolumeTitle.Substring(0, 16); }

    $fsi = $null;
    $resultImage = $null;

    try {
        $fsi = New-Object -ComObject IMAPI2FS.MsftFileSystemImage;
        $fsi.FileSystemsToCreate = 7;
        $fsi.VolumeName = $VolumeTitle;
        $fsi.FreeMediaBlocks = 20000000;

        foreach ($path in $SourcePaths) {
            if (Test-Path -LiteralPath $path) {
                $fsi.Root.AddTree($path, $false);
            }
        }

        $resultImage = $fsi.CreateResultImage();
        $iStream = $resultImage.ImageStream;
        $totalBytes = [int64]$resultImage.TotalBlocks * [int64]$resultImage.BlockSize;

        if (-not ("IsoStreamWriter2" -as [type])) {
            $csharp = @"
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;

public class IsoStreamWriter2 {
    public static void SaveStreamToFile(object comStream, string filePath, long totalBytes, Action<int> onProgress) {
        IStream stream = (IStream)comStream;
        using (FileStream fs = new FileStream(filePath, FileMode.Create, FileAccess.Write, FileShare.None)) {
            byte[] buffer = new byte[65536];
            IntPtr bytesReadPtr = Marshal.AllocHGlobal(sizeof(int));
            long totalRead = 0;
            int lastPercent = -1;
            try {
                while (true) {
                    stream.Read(buffer, buffer.Length, bytesReadPtr);
                    int bytesRead = Marshal.ReadInt32(bytesReadPtr);
                    if (bytesRead <= 0) break;
                    fs.Write(buffer, 0, bytesRead);
                    totalRead += bytesRead;
                    if (onProgress != null && totalBytes > 0) {
                        int percent = (int)((totalRead * 100L) / totalBytes);
                        if (percent > 100) percent = 100;
                        if (percent != lastPercent) {
                            lastPercent = percent;
                            onProgress(percent);
                        }
                    }
                }
            }
            finally {
                Marshal.FreeHGlobal(bytesReadPtr);
            }
        }
    }
}
"@;
            Add-Type -TypeDefinition $csharp;
        }

        $progressAction = $null;
        if ($OnProgress) {
            $progressAction = [System.Action[int]]{
                param([int]$pct)
                & $OnProgress $pct;
            };
        }

        [IsoStreamWriter2]::SaveStreamToFile($iStream, $DestinationIso, $totalBytes, $progressAction);
    }
    finally {
        if ($resultImage) { [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($resultImage); }
        if ($fsi) { [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($fsi); }
        [System.GC]::Collect();
        [System.GC]::WaitForPendingFinalizers();
    }
}

# --- High-DPI Aware GUI Construction ---
$form = New-Object System.Windows.Forms.Form;
$form.Text = "ISO Image Creator";
$form.AutoScaleDimensions = New-Object System.Drawing.SizeF(96, 96);
$form.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::Dpi;
$form.Font = New-Object System.Drawing.Font("Segoe UI", 9.5);
$form.ClientSize = New-Object System.Drawing.Size(620, 480);
$form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen;
$form.MinimumSize = New-Object System.Drawing.Size(600, 480);

$layout = New-Object System.Windows.Forms.TableLayoutPanel;
$layout.Dock = [System.Windows.Forms.DockStyle]::Fill;
$layout.Padding = New-Object System.Windows.Forms.Padding(12);
$layout.ColumnCount = 2;
$layout.RowCount = 6;
[void]$layout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)));
[void]$layout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)));

[void]$layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)));
[void]$layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)));
[void]$layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)));
[void]$layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)));
[void]$layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)));
[void]$layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)));
$form.Controls.Add($layout);

# 1. Source Label & ListBox
$lblSource = New-Object System.Windows.Forms.Label;
$lblSource.Text = "Selected Files and Folders (Drag & Drop supported):";
$lblSource.AutoSize = $true;
$lblSource.Margin = New-Object System.Windows.Forms.Padding(3, 0, 3, 6);
$layout.Controls.Add($lblSource, 0, 0);

$listBox = New-Object System.Windows.Forms.ListBox;
$listBox.Dock = [System.Windows.Forms.DockStyle]::Fill;
$listBox.SelectionMode = [System.Windows.Forms.SelectionMode]::MultiExtended;
$listBox.HorizontalScrollbar = $true;
$listBox.IntegralHeight = $false;
$listBox.AllowDrop = $true;
$layout.Controls.Add($listBox, 0, 1);

# 2. Side Buttons Panel
$btnPanel = New-Object System.Windows.Forms.FlowLayoutPanel;
$btnPanel.FlowDirection = [System.Windows.Forms.FlowDirection]::TopDown;
$btnPanel.AutoSize = $true;
$btnPanel.Margin = New-Object System.Windows.Forms.Padding(6, 0, 0, 0);
$layout.Controls.Add($btnPanel, 1, 1);

$btnAddFiles = New-Object System.Windows.Forms.Button;
$btnAddFiles.Text = "Add Files...";
$btnAddFiles.AutoSize = $true;
$btnAddFiles.MinimumSize = New-Object System.Drawing.Size(130, 34);
$btnPanel.Controls.Add($btnAddFiles);

$btnAddFolder = New-Object System.Windows.Forms.Button;
$btnAddFolder.Text = "Add Folder...";
$btnAddFolder.AutoSize = $true;
$btnAddFolder.MinimumSize = New-Object System.Drawing.Size(130, 34);
$btnPanel.Controls.Add($btnAddFolder);

$btnRemove = New-Object System.Windows.Forms.Button;
$btnRemove.Text = "Remove Selected";
$btnRemove.AutoSize = $true;
$btnRemove.MinimumSize = New-Object System.Drawing.Size(130, 34);
$btnPanel.Controls.Add($btnRemove);

$btnClear = New-Object System.Windows.Forms.Button;
$btnClear.Text = "Clear All";
$btnClear.AutoSize = $true;
$btnClear.MinimumSize = New-Object System.Drawing.Size(130, 34);
$btnPanel.Controls.Add($btnClear);

# 3. Volume Label & Live Total Size Counter Row
$volPanel = New-Object System.Windows.Forms.FlowLayoutPanel;
$volPanel.AutoSize = $true;
$volPanel.WrapContents = $false;
$volPanel.Margin = New-Object System.Windows.Forms.Padding(0, 12, 0, 8);
$layout.Controls.Add($volPanel, 0, 2);
$layout.SetColumnSpan($volPanel, 2);

$lblVol = New-Object System.Windows.Forms.Label;
$lblVol.Text = "Volume Label (Max 16 chars):";
$lblVol.AutoSize = $true;
$lblVol.Anchor = [System.Windows.Forms.AnchorStyles]::Left;
$volPanel.Controls.Add($lblVol);

$txtVol = New-Object System.Windows.Forms.TextBox;
$txtVol.Text = "MY_DATA_DISC";
$txtVol.MaxLength = 16;
$txtVol.Width = 180;
$txtVol.Margin = New-Object System.Windows.Forms.Padding(8, 0, 16, 0);
$volPanel.Controls.Add($txtVol);

$lblTotalSize = New-Object System.Windows.Forms.Label;
$lblTotalSize.Text = "Total Size: 0 B (0 items)";
$lblTotalSize.Font = New-Object System.Drawing.Font("Segoe UI", 9.5, [System.Drawing.FontStyle]::Bold);
$lblTotalSize.ForeColor = [System.Drawing.Color]::FromArgb(0, 102, 204);
$lblTotalSize.AutoSize = $true;
$lblTotalSize.Anchor = [System.Windows.Forms.AnchorStyles]::Left;
$volPanel.Controls.Add($lblTotalSize);

# Cache sizes per path so recalculating is instant
$sizeCache = @{};
$updateTotalSize = {
    $lblTotalSize.Text = "Calculating size...";
    [System.Windows.Forms.Application]::DoEvents();
    $total = [int64]0;
    foreach ($item in $listBox.Items) {
        if (-not $sizeCache.ContainsKey($item)) {
            $sizeCache[$item] = Get-PathSize -Path $item;
        }
        $total += $sizeCache[$item];
    }
    $count = $listBox.Items.Count;
    $formatted = Format-ByteSize -Bytes $total;
    $lblTotalSize.Text = "Total Size: $formatted ($count items)";
};

# Wire up ListBox Drag & Drop and Button Events
$listBox.Add_DragEnter({
    param($sender, $e)
    if ($e.Data.GetDataPresent([System.Windows.Forms.DataFormats]::FileDrop)) {
        $e.Effect = [System.Windows.Forms.DragDropEffects]::Copy;
    } else {
        $e.Effect = [System.Windows.Forms.DragDropEffects]::None;
    }
});

$listBox.Add_DragDrop({
    param($sender, $e)
    $droppedItems = $e.Data.GetData([System.Windows.Forms.DataFormats]::FileDrop);
    $added = $false;
    foreach ($item in $droppedItems) {
        if (-not $listBox.Items.Contains($item)) {
            [void]$listBox.Items.Add($item);
            $added = $true;
        }
    }
    if ($added) { & $updateTotalSize; }
});

$btnAddFiles.Add_Click({
    $ofd = New-Object System.Windows.Forms.OpenFileDialog;
    $ofd.Multiselect = $true;
    $ofd.Title = "Select files to add to ISO";
    if ($ofd.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
        $added = $false;
        foreach ($file in $ofd.FileNames) {
            if (-not $listBox.Items.Contains($file)) {
                [void]$listBox.Items.Add($file);
                $added = $true;
            }
        }
        if ($added) { & $updateTotalSize; }
    }
});

$btnAddFolder.Add_Click({
    $fbd = New-Object System.Windows.Forms.FolderBrowserDialog;
    $fbd.Description = "Select a folder to add to ISO";
    if ($fbd.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
        if (-not $listBox.Items.Contains($fbd.SelectedPath)) {
            [void]$listBox.Items.Add($fbd.SelectedPath);
            & $updateTotalSize;
        }
    }
});

$btnRemove.Add_Click({
    $selected = @($listBox.SelectedItems);
    if ($selected.Count -gt 0) {
        foreach ($item in $selected) {
            $listBox.Items.Remove($item);
        }
        & $updateTotalSize;
    }
});

$btnClear.Add_Click({
    if ($listBox.Items.Count -gt 0) {
        $listBox.Items.Clear();
        $sizeCache.Clear();
        & $updateTotalSize;
    }
});

# 4. Output ISO Path
$lblOut = New-Object System.Windows.Forms.Label;
$lblOut.Text = "Output ISO File:";
$lblOut.AutoSize = $true;
$lblOut.Margin = New-Object System.Windows.Forms.Padding(3, 4, 3, 4);
$layout.Controls.Add($lblOut, 0, 3);

$txtOut = New-Object System.Windows.Forms.TextBox;
$txtOut.Dock = [System.Windows.Forms.DockStyle]::Fill;
$txtOut.Anchor = [System.Windows.Forms.AnchorStyles]::Left -bor [System.Windows.Forms.AnchorStyles]::Right;
$layout.Controls.Add($txtOut, 0, 4);

$btnBrowseOut = New-Object System.Windows.Forms.Button;
$btnBrowseOut.Text = "Browse...";
$btnBrowseOut.AutoSize = $true;
$btnBrowseOut.MinimumSize = New-Object System.Drawing.Size(130, 32);
$btnBrowseOut.Margin = New-Object System.Windows.Forms.Padding(9, 0, 3, 0);
$btnBrowseOut.Add_Click({
    $sfd = New-Object System.Windows.Forms.SaveFileDialog;
    $sfd.Filter = "ISO Image (*.iso)|*.iso";
    $sfd.Title = "Save ISO Image As";
    $sfd.FileName = "$($txtVol.Text).iso";
    if ($sfd.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
        $txtOut.Text = $sfd.FileName;
    }
});
$layout.Controls.Add($btnBrowseOut, 1, 4);

# 5. Progress Bar, Status Label & Create Button
$statusPanel = New-Object System.Windows.Forms.TableLayoutPanel;
$statusPanel.Dock = [System.Windows.Forms.DockStyle]::Fill;
$statusPanel.ColumnCount = 1;
$statusPanel.RowCount = 2;
$statusPanel.Margin = New-Object System.Windows.Forms.Padding(3, 12, 3, 0);
[void]$statusPanel.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)));
[void]$statusPanel.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)));
[void]$statusPanel.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)));
$layout.Controls.Add($statusPanel, 0, 5);

$progressBar = New-Object System.Windows.Forms.ProgressBar;
$progressBar.Dock = [System.Windows.Forms.DockStyle]::Fill;
$progressBar.Minimum = 0;
$progressBar.Maximum = 100;
$progressBar.Value = 0;
$progressBar.Height = 22;
$statusPanel.Controls.Add($progressBar, 0, 0);

$lblStatus = New-Object System.Windows.Forms.Label;
$lblStatus.Text = "Ready.";
$lblStatus.ForeColor = [System.Drawing.Color]::DarkSlateGray;
$lblStatus.AutoSize = $true;
$lblStatus.Margin = New-Object System.Windows.Forms.Padding(0, 4, 0, 0);
$statusPanel.Controls.Add($lblStatus, 0, 1);

$btnCreate = New-Object System.Windows.Forms.Button;
$btnCreate.Text = "Create ISO";
$btnCreate.Font = New-Object System.Drawing.Font("Segoe UI", 9.5, [System.Drawing.FontStyle]::Bold);
$btnCreate.AutoSize = $true;
$btnCreate.MinimumSize = New-Object System.Drawing.Size(130, 48);
$btnCreate.Margin = New-Object System.Windows.Forms.Padding(9, 12, 3, 0);
$btnCreate.Add_Click({
    if ($listBox.Items.Count -eq 0) {
        [System.Windows.Forms.MessageBox]::Show("Please add at least one file or folder.", "Warning", "OK", "Warning");
        return;
    }
    if ([string]::IsNullOrWhiteSpace($txtOut.Text)) {
        [System.Windows.Forms.MessageBox]::Show("Please specify an output ISO file path.", "Warning", "OK", "Warning");
        return;
    }

    $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor;
    $btnCreate.Enabled = $false;
    $progressBar.Value = 0;
    $lblStatus.Text = "Preparing file system tree...";
    [System.Windows.Forms.Application]::DoEvents();

    try {
        $sources = @($listBox.Items);
        New-IsoFile -SourcePaths $sources -DestinationIso $txtOut.Text -VolumeTitle $txtVol.Text -OnProgress {
            param($pct)
            $progressBar.Value = $pct;
            $lblStatus.Text = "Writing ISO image... $pct%";
            [System.Windows.Forms.Application]::DoEvents();
        };
        $progressBar.Value = 100;
        $lblStatus.Text = "ISO created successfully (100%)!";
        [System.Windows.Forms.MessageBox]::Show("ISO successfully created at:`n$($txtOut.Text)", "Success", "OK", "Information");
    }
    catch {
        $lblStatus.Text = "Error creating ISO.";
        [System.Windows.Forms.MessageBox]::Show("Failed to create ISO:`n$($_.Exception.Message)", "Error", "OK", "Error");
    }
    finally {
        $form.Cursor = [System.Windows.Forms.Cursors]::Default;
        $btnCreate.Enabled = $true;
    }
});
$layout.Controls.Add($btnCreate, 1, 5);

# Launch GUI
[void]$form.ShowDialog();
