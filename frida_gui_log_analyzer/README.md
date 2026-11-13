# Frida Session Log Analyzer

![PowerShell](https://img.shields.io/badge/PowerShell-5.1%2B%20%7C%207%2B-5391FE?logo=powershell&logoColor=white)
![Python](https://img.shields.io/badge/Python-3.10%2B-3776AB?logo=python&logoColor=white)
![Platform](https://img.shields.io/badge/Platform-Windows%20%7C%20Linux-lightgrey)
![License](https://img.shields.io/badge/License-MIT-green)

A standalone, zero-dependency desktop GUI utility for loading, filtering, inspecting, and exporting **Frida** instrumentation session logs exported in **JSON** or **XML** format.

Available in two single-file implementations:
* **`FridaLogAnalyzer.ps1`** — Native Windows PowerShell (`System.Windows.Forms`) application with P/Invoke **Per-Monitor DPI Awareness V2** and drag-and-drop file loading.
* **`frida_log_analyzer.py`** — Cross-platform Python (`tkinter` / `ttk`) application for Windows and Linux environments.

---

## Key Features

* **Unified Multi-Format Parser:** Automatically detects and normalizes `.json` and `.xml` Frida session logs into a unified internal record structure (supporting both structured key-value dictionary payloads and plain-string payloads).
* **Native High-DPI Scaling:** Uses `SetProcessDpiAwarenessContext` (`DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2`) with automatic fallback to `SetProcessDpiAwareness` and `SetProcessDPIAware` for crisp rendering on 4K and multi-monitor setups.
* **Real-Time Filtering & Search:**
  * Filter by log category (`All`, `agent`, `system`, `error`).
  * Dynamic **API / Event** dropdown populated automatically from unique `data.api` and `data.event` fields in the active session file.
  * Instant live search across timestamps, display messages, and flattened payload keys/values with a **Case-Insensitive Substring / Regex** toggle.
* **Color-Coded Split Workspace:**
  * **Main Log Table:** Color-coded rows by category (`error` in red tint, `agent` in green/teal tint, `system` in neutral gray) with interactive column-header sorting (`#`, `Timestamp`, `Category`, `Event / API`, `Summary / Message`).
  * **Detail Inspector:** Displays nested `<Payload>` / `data` key-value pairs in a two-column `Property / Value` table above a read-only raw message and formatted JSON viewer, complete with one-click **Copy Value** clipboard support.
* **Session Telemetry Status Bar:** Displays total records loaded, active filtered count, elapsed session time span between the first and last entry, and total unique APIs triggered.
* **CSV Export:** Exports the currently filtered view (including compressed JSON payloads) directly to a UTF-8 `.csv` file for spreadsheet or external SIEM analysis.

---

## Supported Input Schemas

The parser automatically detects the format by file extension or content header and normalizes both structures into a unified schema.

### 1. JSON Format (`.json`)
Expects a JSON array of objects where `data` can be either a dictionary of key-value pairs or a plain string:

```json
[
  {
    "timestamp": "2026-11-11T19:50:12.410",
    "category": "agent",
    "message": "[JS] event=api_call | api=CreateFileW | path=C:\\test.txt | retval=0x124",
    "data": {
      "event": "api_call",
      "api": "CreateFileW",
      "path": "C:\\test.txt",
      "retval": "0x124"
    }
  }
]

```

### 2. XML Format (`.xml`)

Expects a `<FridaSessionLogs>` root containing `<LogEntry>` elements where `<Payload>` can hold child tags for dictionary keys or plain text:

```xml
<FridaSessionLogs>
  <LogEntry category="agent" timestamp="2026-11-11T19:50:12.410">
    <DisplayMessage>[JS] event=api_call | api=CreateFileW | path=C:\test.txt | retval=0x124</DisplayMessage>
    <Payload>
      <event>api_call</event>
      <api>CreateFileW</api>
      <path>C:\test.txt</path>
      <retval>0x124</retval>
    </Payload>
  </LogEntry>
</FridaSessionLogs>

```

---

## Getting Started

### Prerequisites

* **PowerShell Edition (`FridaLogAnalyzer.ps1`):**
* Windows 10 / 11
* Windows PowerShell 5.1 or PowerShell 7+ (`.NET Framework` / `System.Windows.Forms`)


* **Python Edition (`frida_log_analyzer.py`):**
* Python 3.10+ with standard library `tkinter` installed (`sudo apt install python3-tk` on Debian/Ubuntu)



### Running the PowerShell Application

Run directly from a PowerShell terminal or create a desktop shortcut:

```powershell
powershell.exe -ExecutionPolicy Bypass -File .\FridaLogAnalyzer.ps1

```

> **Tip:** You can also drag and drop `.json` or `.xml` log files directly onto the PowerShell application window to load them immediately.

### Running the Python Application

```bash
python3 frida_log_analyzer.py

```

---

## Usage Guide

1. **Load a Session Log:** Click **Open Log File (JSON/XML)** (or drag and drop a file into the window in the PowerShell version).
2. **Refresh Live Captures:** If your Frida instrumentation control panel appends new events to the active file on disk, click **Reload Current File** to re-parse and preserve your current filter selections.
3. **Filter & Search:**
* Select a **Category** (`agent`, `system`, `error`) or specific hooked function under **API / Event**.
* Type into the **Search** box to filter across all fields in real time. Check **Regex** to evaluate regular expressions (e.g., `CreateFileW|RegOpenKeyExW` or `retval=0x[0-9a-fA-F]+`). Invalid regex patterns highlight the search box in red without crashing.


4. **Inspect Payloads:**
* Click any row in the main table to populate the right-hand **Structured Payload** inspector.
* Select a specific property row in the inspector and click **Copy Value** to copy just that property's value, or click **Copy Value** with no property selected to copy the full raw message.


5. **Sort & Export:**
* Click any column header in the main log view to toggle ascending/descending sort order (`#` sorts numerically; other columns sort lexicographically).
* Click **Export Filtered View to CSV** to save the currently visible subset of logs.



---

## License

Released under the [MIT License](https://www.google.com/search?q=LICENSE).

```

<FollowUp label="Want a PowerShell script to generate sample JSON and XML log files for your repo?" query="Create a PowerShell script that generates sample Frida JSON and XML session log files with realistic API hooks, system events, and error entries to include in an examples/ folder in the repository."/>

```
