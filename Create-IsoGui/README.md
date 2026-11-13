# PowerShell ISO Image Creator GUI

![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)
![Platform: Windows](https://img.shields.io/badge/Platform-Windows%2010%20%7C%2011-0078D6.svg)
![PowerShell: 5.1+](https://img.shields.io/badge/PowerShell-5.1%2B-5391FE.svg)

A lightweight, zero-dependency Windows Forms GUI utility written in PowerShell to package files and folders into standard `.iso` disc images using the native Windows Image Mastering API (`IMAPI2FS`).

## Features

- **Zero Third-Party Dependencies**: Uses native Windows COM objects (`IMAPI2FS.MsftFileSystemImage`) and embedded C# stream handlers.
- **High-DPI Aware Interface**: Crisp Per-Monitor DPI scaling with dynamic table layouts that adapt cleanly to 125%, 150%, and 4K displays.
- **Drag-and-Drop Support**: Drag files and folders directly from Windows File Explorer into the queue.
- **Live Size Calculator**: Automatically calculates and caches directory tree sizes as items are added or removed.
- **Real-Time Progress Bar**: Tracks exact sector-by-sector byte output during ISO image generation.
- **Cross-Platform Compatibility**: Formats images with combined **ISO9660**, **Joliet**, and **UDF** file systems (`FileSystemsToCreate = 7`) to preserve long filenames and deep folder structures across Windows, Linux, and macOS.
- **Large File Support**: Streams image data in 64 KB chunks directly to a `.NET FileStream`, bypassing the 2 GB memory limit of legacy `ADODB.Stream` methods and supporting images up to ~40 GB.

## Requirements

- **OS**: Windows 10 or Windows 11
- **Runtime**: Windows PowerShell 5.1 (pre-installed on Windows) or PowerShell 7+
- **.NET Framework**: 4.5 or newer (included with Windows)

## Installation & Usage

1. Clone this repository or download `Create-IsoGui.ps1`.
2. Right-click `Create-IsoGui.ps1` and select **Run with PowerShell**, or launch it from a terminal:

```powershell
powershell.exe -ExecutionPolicy Bypass -File .\Create-IsoGui.ps1

```

### Creating an ISO Image

1. **Add Content**: Click **Add Files...**, **Add Folder...**, or drag and drop items directly from File Explorer into the list box.
2. **Set Volume Label**: Enter a custom disc label (up to 16 characters, e.g., `MY_DATA_DISC`).
3. **Choose Output Path**: Click **Browse...** to select where the `.iso` file will be saved.
4. **Build**: Click **Create ISO** and monitor the progress bar until completion.

> **Note on Drag-and-Drop & UAC**: Windows User Interface Privilege Isolation (UIPI) blocks drag-and-drop between standard user windows and elevated (Administrator) processes. Run the script under your standard user account to drag files directly from File Explorer.

## How It Works

The script initializes the `IMAPI2FS.MsftFileSystemImage` COM object, attaches selected files and directory trees to the root volume, and generates an unmanaged COM `IStream`. An inline C# helper class (`IsoStreamWriter2`) reads the COM stream in 64 KB buffers, writes directly to disk via `System.IO.FileStream`, and reports percentage completion back to the Windows Forms UI thread.

## License

This project is licensed under the **MIT License**:

```text
MIT License

Copyright (c) 2026

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.

```
