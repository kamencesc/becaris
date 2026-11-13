# Frida Controller & Process Monitor

![Platform](https://img.shields.io/badge/Platform-Windows%20%7C%20Linux-lightgrey)
![Python](https://img.shields.io/badge/Python-3.11%2B-3776AB?logo=python&logoColor=white)
![GUI](https://img.shields.io/badge/GUI-Tkinter-blue)
![Frida](https://img.shields.io/badge/Frida-16.x%20%7C%2017.x%2B-EF6456)
![Instrumentation](https://img.shields.io/badge/Agent-JavaScript-F7DF1E?logo=javascript&logoColor=white)
![Export](https://img.shields.io/badge/Export-JSON%20%7C%20XML%20%7C%20TXT-informational)
![License](https://img.shields.io/badge/License-MIT-green)

A lightweight, cross-platform desktop GUI built with Python 3 and Tkinter for Debian 13 (Trixie) to connect to local, USB, or remote `frida-server` instances (including Windows and Linux targets). It provides process spawning/attaching, live JavaScript instrumentation, module/export inspection, memory scanning, a hex viewer, and structured JSON/XML/TXT telemetry export.

## Features

* **Multi-Target Connectivity:** Connect to remote TCP `frida-server` instances (`Host:Port`), USB-attached devices, or the local system.
* **Spawn & Attach Controls:** Spawn suspended executables with early entrypoint instrumentation or attach directly to running PIDs with live process filtering.
* **Frida 16 & 17+ Compatible:** Built-in JavaScript presets and RPC helpers handle API differences across Frida 16 and Frida 17+ (`Process.enumerateModules()`, `NativePointer.readByteArray()`, case-insensitive module lookups).
* **External Script Management:** Load external `.js` files from disk, reload changes on the fly with one click, save custom hooks, or switch between built-in presets (**File I/O Monitor** and **HTTP/HTTPS & Socket Monitor**).
* **Modules & Exports Browser:** Enumerate loaded shared libraries (`.dll` / `.so`), filter exported functions and symbols, and double-click any export to auto-generate a structured `Interceptor.attach` hook template.
* **Memory Scanner & Live Hex Viewer:** Scan readable memory ranges for ASCII strings or hexadecimal byte patterns (with wildcard support) and inspect target addresses in an aligned 16-byte Hex + ASCII viewer.
* **Structured Log Export:** Export session events, timestamps, and structured `send()` payloads directly to **JSON**, **XML**, or **Plain Text** for downstream analysis.

## Prerequisites (Debian 13)

Debian 13 enforces **PEP 668** (`externally-managed-environment`), so Python packages should be installed inside a virtual environment that inherits the system `python3-tk` package:

```bash
sudo apt update
sudo apt install -y python3-tk python3-venv python3-pip

# Create a virtual environment with access to system packages (python3-tk)
python3 -m venv --system-site-packages ~/frida-gui-env

# Install Frida Python bindings
~/frida-gui-env/bin/pip install frida frida-tools

```

> **Important:** Ensure the `frida` Python client version in your virtual environment matches the exact `frida-server` version running on your target machine (`frida --version` vs. `frida-server --version`). Version mismatches can cause `spawn()` or `attach()` calls to hang.

## Usage

1. Start `frida-server` on your target machine (run as Administrator/root if inspecting privileged processes):
```bash
# Example on remote target listening on all interfaces
./frida-server -l 0.0.0.0:27042

```


2. Launch the GUI on Debian 13 using the virtual environment's Python interpreter:
```bash
~/frida-gui-env/bin/python3 frida_gui.py

```


3. Enter your target's `Host:Port` (or choose **Connect USB** / **Use Local System**).
4. Either enter an executable path in **Executable / Args** and click **Spawn & Monitor**, or select a running process from the left pane and click **Attach Selected PID**.
5. Use the **Monitor Console** tab to view live output and export logs via **Export JSON**, **Export XML**, or **Export TXT**.

## Included Telemetry Script (`omni_monitor.js`)

The repository includes a configurable master instrumentation script (`omni_monitor.js`) with top-level `CONFIG` toggles for:

* Startup process metadata (`PID`, architecture, base address, loaded modules)
* File system operations (`CreateFileW`, `open`, `open64`)
* Windows Registry access (`RegOpenKeyExW`, `RegQueryValueExW`)
* Child process execution (`CreateProcessW`, `execve`)
* Dynamic library loads (`LoadLibraryExW`, `dlopen`)
* Network & TLS traffic (`GetAddrInfoW`, `WinHttpConnect`, `WinHttpOpenRequest`, SChannel `EncryptMessage`, OpenSSL `SSL_read`/`SSL_write`, raw `send`/`recv`)
* Optional symbolicated call-stack backtraces (`INCLUDE_BACKTRACE`)

## Project Structure

```text
.
├── frida_gui.py        # Main Tkinter GUI controller and RPC client
├── omni_monitor.js     # Configurable Frida 16/17+ multi-category telemetry script
├── LICENSE             # Apache License 2.0
└── README.md           # Project documentation

```

## Disclaimer

This tool is intended for authorized software debugging, reverse engineering, interoperability analysis, and security research on systems and applications you own or have explicit permission to inspect.

## License

MIT License
```text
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
