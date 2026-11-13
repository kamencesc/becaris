#!/usr/bin/env python3
import os
import json
import shlex
import threading
from datetime import datetime
import xml.etree.ElementTree as ET
from xml.dom import minidom
import tkinter as tk
from tkinter import ttk, scrolledtext, messagebox, filedialog
import frida

# --- Built-in Script Presets ---
FILE_MONITOR_SCRIPT = """// Cross-platform File Monitor (sends structured JSON payloads for easy export)
send({
    event: "agent_init",
    preset: "File I/O Monitor",
    frida_version: Frida.version,
    platform: Process.platform,
    arch: Process.arch
});

function findExportCaseInsensitive(modName, expName) {
    var mods = Process.enumerateModules();
    for (var i = 0; i < mods.length; i++) {
        if (!modName || mods[i].name.toLowerCase() === modName.toLowerCase()) {
            var p = mods[i].findExportByName(expName);
            if (p) return p;
        }
    }
    return null;
}

if (Process.platform === 'windows') {
    var target = findExportCaseInsensitive('kernelbase.dll', 'CreateFileW') ||
                 findExportCaseInsensitive('kernel32.dll', 'CreateFileW');

    if (target) {
        Interceptor.attach(target, {
            onEnter: function (args) {
                try {
                    this.path = args[0].readUtf16String();
                } catch (e) {
                    this.path = "<unreadable>";
                }
            },
            onLeave: function (retval) {
                if (this.path) {
                    send({
                        event: "api_call",
                        api: "CreateFileW",
                        path: this.path,
                        retval: retval.toString()
                    });
                }
            }
        });
        send({ event: "hook_status", status: "attached", api: "CreateFileW", address: target.toString() });
    } else {
        send({ event: "hook_status", status: "missing", api: "CreateFileW" });
    }
} else {
    var openPtr = findExportCaseInsensitive(null, 'open') || findExportCaseInsensitive(null, 'open64');
    if (openPtr) {
        Interceptor.attach(openPtr, {
            onEnter: function (args) {
                try {
                    this.path = args[0].readUtf8String();
                } catch (e) {
                    this.path = null;
                }
            },
            onLeave: function (retval) {
                if (this.path) {
                    send({
                        event: "api_call",
                        api: "open",
                        path: this.path,
                        retval: retval.toString()
                    });
                }
            }
        });
        send({ event: "hook_status", status: "attached", api: "open", address: openPtr.toString() });
    } else {
        send({ event: "hook_status", status: "missing", api: "open" });
    }
}
"""

NET_MONITOR_SCRIPT = """// HTTP / HTTPS & Socket Traffic Monitor (Frida 16 & 17+ compatible)
send({
    event: "agent_init",
    preset: "HTTP/HTTPS Monitor",
    frida_version: Frida.version,
    platform: Process.platform,
    arch: Process.arch
});

function findExportCI(modName, expName) {
    var mods = Process.enumerateModules();
    for (var i = 0; i < mods.length; i++) {
        if (!modName || mods[i].name.toLowerCase() === modName.toLowerCase()) {
            var p = mods[i].findExportByName(expName);
            if (p) return p;
        }
    }
    return null;
}

function readSafeAscii(ptr, maxLen) {
    if (!ptr || ptr.isNull()) return "";
    var len = Math.min(maxLen, 512);
    try {
        var bytes = ptr.readByteArray(len);
        if (!bytes) return "";
        var u8 = new Uint8Array(bytes);
        var out = "";
        for (var i = 0; i < u8.length; i++) {
            var c = u8[i];
            if (c === 13 || c === 10 || (c >= 32 && c <= 126)) {
                out += String.fromCharCode(c);
            } else {
                out += ".";
            }
        }
        return out;
    } catch (e) {
        return "<unreadable>";
    }
}

var winHttpConnect = findExportCI("winhttp.dll", "WinHttpConnect");
if (winHttpConnect) {
    Interceptor.attach(winHttpConnect, {
        onEnter: function (args) {
            var server = args[1].readUtf16String();
            var port = args[2].toInt32() & 0xFFFF;
            send({ event: "http_connect", api: "WinHttpConnect", host: server, port: port });
        }
    });
}

var winHttpOpenReq = findExportCI("winhttp.dll", "WinHttpOpenRequest");
if (winHttpOpenReq) {
    Interceptor.attach(winHttpOpenReq, {
        onEnter: function (args) {
            var verb = args[1].isNull() ? "GET" : args[1].readUtf16String();
            var path = args[2].isNull() ? "/" : args[2].readUtf16String();
            send({ event: "http_request", api: "WinHttpOpenRequest", method: verb, path: path });
        }
    });
}

var httpOpenReqW = findExportCI("wininet.dll", "HttpOpenRequestW");
if (httpOpenReqW) {
    Interceptor.attach(httpOpenReqW, {
        onEnter: function (args) {
            var verb = args[1].isNull() ? "GET" : args[1].readUtf16String();
            var path = args[2].isNull() ? "/" : args[2].readUtf16String();
            send({ event: "http_request", api: "HttpOpenRequestW", method: verb, path: path });
        }
    });
}

["SSL_write", "SSL_read"].forEach(function (fnName) {
    var fnPtr = findExportCI(null, fnName);
    if (fnPtr) {
        Interceptor.attach(fnPtr, {
            onEnter: function (args) {
                this.buf = args[1];
                this.len = args[2].toInt32();
            },
            onLeave: function (retval) {
                var bytesProcessed = retval.toInt32();
                if (bytesProcessed > 0) {
                    send({
                        event: fnName === "SSL_write" ? "https_send" : "https_recv",
                        api: fnName,
                        length: bytesProcessed,
                        preview: readSafeAscii(this.buf, bytesProcessed)
                    });
                }
            }
        });
    }
});

var sendPtr = findExportCI("ws2_32.dll", "send") || findExportCI(null, "send");
if (sendPtr) {
    Interceptor.attach(sendPtr, {
        onEnter: function (args) {
            var len = args[2].toInt32();
            if (len > 0) {
                var preview = readSafeAscii(args[1], len);
                if (preview.indexOf("HTTP/") !== -1 || preview.indexOf("GET ") !== -1 || preview.indexOf("POST ") !== -1) {
                    send({ event: "http_raw_send", api: "send", length: len, preview: preview });
                }
            }
        }
    });
}
"""

SCRIPT_PRESETS = {
    "File I/O Monitor (Default)": FILE_MONITOR_SCRIPT,
    "HTTP / HTTPS & Socket Monitor": NET_MONITOR_SCRIPT,
}

RPC_HELPER_SCRIPT = """
rpc.exports = {
    listModules: function () {
        return Process.enumerateModules().map(function (m) {
            return { name: m.name, base: m.base.toString(), size: m.size, path: m.path };
        });
    },
    listExports: function (modName) {
        var mod = Process.findModuleByName(modName);
        if (!mod) {
            var mods = Process.enumerateModules();
            for (var i = 0; i < mods.length; i++) {
                if (mods[i].name.toLowerCase() === modName.toLowerCase()) {
                    mod = mods[i];
                    break;
                }
            }
        }
        if (!mod) return [];
        return mod.enumerateExports().map(function (e) {
            return { type: e.type, name: e.name, address: e.address.toString() };
        });
    },
    scanMemory: function (pattern, maxResults) {
        var results = [];
        var ranges = Process.enumerateRanges('r--');
        for (var i = 0; i < ranges.length; i++) {
            var r = ranges[i];
            try {
                var matches = Memory.scanSync(r.base, r.size, pattern);
                for (var j = 0; j < matches.length; j++) {
                    results.push({
                        address: matches[j].address.toString(),
                        size: matches[j].size,
                        protection: r.protection,
                        file: r.file ? r.file.path : ""
                    });
                    if (results.length >= maxResults) {
                        return results;
                    }
                }
            } catch (e) {}
        }
        return results;
    },
    readMemory: function (addressStr, length) {
        var ptrAddr = ptr(addressStr);
        var buf = (typeof ptrAddr.readByteArray === 'function')
            ? ptrAddr.readByteArray(length)
            : Memory.readByteArray(ptrAddr, length);
        if (!buf) return [];
        return Array.from(new Uint8Array(buf));
    }
};
"""


class FridaMonitorGUI:
    def __init__(self, root):
        self.root = root
        self.root.title(f"Frida Controller & Process Monitor (Client v{frida.__version__})")
        self.root.geometry("1180x760")

        self.device = None
        self.session = None
        self.script = None
        self.rpc_script = None

        self.cached_processes = []
        self.cached_modules = []
        self.cached_exports = []
        self.selected_module_name = None

        # External script path tracking
        self.current_script_path = None

        # Structured log storage for JSON / XML / TXT export
        self.log_records = []

        self._build_ui()
        self.log(f"[*] Local Frida Python Client Version: {frida.__version__}", category="system")

    def _build_ui(self):
        # --- 1. Connection Bar ---
        conn_frame = ttk.LabelFrame(self.root, text="1. Server Connection", padding=8)
        conn_frame.pack(fill="x", padx=10, pady=5)

        ttk.Label(conn_frame, text="Host:Port:").pack(side="left", padx=5)
        self.host_var = tk.StringVar(value="127.0.0.1:27042")
        ttk.Entry(conn_frame, textvariable=self.host_var, width=22).pack(side="left", padx=5)

        ttk.Button(conn_frame, text="Connect Remote", command=self.connect_remote).pack(side="left", padx=5)
        ttk.Button(conn_frame, text="Connect USB", command=self.connect_usb).pack(side="left", padx=5)
        ttk.Button(conn_frame, text="Use Local System", command=self.connect_local).pack(side="left", padx=5)

        self.status_lbl = ttk.Label(conn_frame, text="Status: Disconnected", foreground="red")
        self.status_lbl.pack(side="right", padx=10)

        # --- 2. Target Control & Spawn Bar ---
        target_frame = ttk.LabelFrame(self.root, text="2. Run or Attach to Executable", padding=8)
        target_frame.pack(fill="x", padx=10, pady=5)

        ttk.Label(target_frame, text="Executable / Args:").pack(side="left", padx=5)
        self.spawn_var = tk.StringVar(value=r"C:\Windows\System32\notepad.exe")
        ttk.Entry(target_frame, textvariable=self.spawn_var, width=42).pack(side="left", padx=5)

        ttk.Button(target_frame, text="Spawn & Monitor", command=self.spawn_target).pack(side="left", padx=5)
        ttk.Button(target_frame, text="Attach Selected PID", command=self.attach_selected).pack(side="left", padx=5)
        ttk.Button(target_frame, text="Detach / Stop", command=self.detach_session).pack(side="left", padx=5)

        # --- 3. Split Workspace ---
        paned = ttk.PanedWindow(self.root, orient="horizontal")
        paned.pack(fill="both", expand=True, padx=10, pady=5)

        # Left Pane: Process List
        proc_frame = ttk.Frame(paned, padding=5)
        paned.add(proc_frame, weight=1)

        proc_top = ttk.Frame(proc_frame)
        proc_top.pack(fill="x", pady=(0, 5))
        ttk.Label(proc_top, text="Filter:").pack(side="left")
        self.filter_var = tk.StringVar()
        self.filter_var.trace_add("write", lambda *args: self.populate_process_tree())
        ttk.Entry(proc_top, textvariable=self.filter_var, width=15).pack(side="left", padx=5, fill="x", expand=True)
        ttk.Button(proc_top, text="Refresh", command=self.refresh_processes).pack(side="right")

        self.proc_tree = ttk.Treeview(proc_frame, columns=("PID", "Name"), show="headings", selectmode="browse")
        self.proc_tree.heading("PID", text="PID")
        self.proc_tree.heading("Name", text="Process Name")
        self.proc_tree.column("PID", width=70, anchor="center")
        self.proc_tree.column("Name", width=160, anchor="w")
        self.proc_tree.pack(side="left", fill="both", expand=True)

        proc_scroll = ttk.Scrollbar(proc_frame, orient="vertical", command=self.proc_tree.yview)
        self.proc_tree.configure(yscroll=proc_scroll.set)
        proc_scroll.pack(side="right", fill="y")

        # Right Pane: Notebook
        self.right_notebook = ttk.Notebook(paned)
        paned.add(self.right_notebook, weight=3)

        # Tab 1: JS Instrumentation Script (with External File Load/Reload & Presets)
        script_tab = ttk.Frame(self.right_notebook, padding=5)
        self.right_notebook.add(script_tab, text="Instrumentation Script (JS)")

        # Top Row: Action & File Buttons
        btn_bar = ttk.Frame(script_tab)
        btn_bar.pack(fill="x", pady=(0, 4))

        ttk.Button(btn_bar, text="Inject Editor Script", command=self.load_script).pack(side="left", padx=(0, 4))
        ttk.Button(btn_bar, text="Load .js File...", command=self.open_external_script).pack(side="left", padx=4)
        ttk.Button(btn_bar, text="Reload File from Disk", command=self.reload_external_script).pack(side="left", padx=4)
        ttk.Button(btn_bar, text="Save .js As...", command=self.save_external_script).pack(side="left", padx=4)

        ttk.Label(btn_bar, text="Preset:").pack(side="left", padx=(12, 4))
        self.preset_var = tk.StringVar(value="File I/O Monitor (Default)")
        preset_cb = ttk.Combobox(
            btn_bar, textvariable=self.preset_var,
            values=list(SCRIPT_PRESETS.keys()),
            state="readonly", width=25
        )
        preset_cb.pack(side="left")
        preset_cb.bind("<<ComboboxSelected>>", self.on_preset_selected)

        # Second Row: Active File Path Indicator
        self.script_file_lbl = ttk.Label(
            script_tab, text="Active Source: [Built-in Preset: File I/O Monitor]", foreground="#555555"
        )
        self.script_file_lbl.pack(fill="x", pady=(0, 4))

        self.js_editor = scrolledtext.ScrolledText(script_tab, wrap="none", font=("Monospace", 10))
        self.js_editor.pack(fill="both", expand=True)
        self.js_editor.insert("1.0", FILE_MONITOR_SCRIPT)

        # Tab 2: Modules & Exports Browser
        mod_tab = ttk.Frame(self.right_notebook, padding=5)
        self.right_notebook.add(mod_tab, text="Modules & Exports")
        self._build_modules_tab(mod_tab)

        # Tab 3: Memory Scanner & Hex Viewer
        mem_tab = ttk.Frame(self.right_notebook, padding=5)
        self.right_notebook.add(mem_tab, text="Memory Scanner & Hex Viewer")
        self._build_memory_tab(mem_tab)

        # Tab 4: Monitor Output Log + Export Controls
        log_tab = ttk.Frame(self.right_notebook, padding=5)
        self.right_notebook.add(log_tab, text="Monitor Console")

        log_btn_bar = ttk.Frame(log_tab)
        log_btn_bar.pack(fill="x", pady=(0, 5))

        ttk.Button(log_btn_bar, text="Export JSON", command=lambda: self.export_logs("json")).pack(side="left", padx=(0, 5))
        ttk.Button(log_btn_bar, text="Export XML", command=lambda: self.export_logs("xml")).pack(side="left", padx=5)
        ttk.Button(log_btn_bar, text="Export TXT", command=lambda: self.export_logs("txt")).pack(side="left", padx=5)
        ttk.Button(log_btn_bar, text="Clear Console", command=self.clear_console).pack(side="right")

        self.log_area = scrolledtext.ScrolledText(log_tab, wrap="word", font=("Monospace", 10), bg="#1e1e1e", fg="#d4d4d4")
        self.log_area.pack(fill="both", expand=True)

    # --- External Script Load / Reload / Preset Management ---
    def on_preset_selected(self, event=None):
        preset_name = self.preset_var.get()
        code = SCRIPT_PRESETS.get(preset_name, "")
        if code:
            self.current_script_path = None
            self.js_editor.delete("1.0", tk.END)
            self.js_editor.insert("1.0", code)
            self.script_file_lbl.config(text=f"Active Source: [Built-in Preset: {preset_name}]", foreground="#555555")
            self.log(f"[*] Loaded preset '{preset_name}' into editor.", category="system")

    def open_external_script(self):
        filepath = filedialog.askopenfilename(
            title="Select Frida JavaScript File",
            filetypes=[("JavaScript Files", "*.js"), ("All Files", "*.*")]
        )
        if not filepath:
            return
        self.current_script_path = filepath
        self._read_file_into_editor(filepath, auto_inject=True)

    def reload_external_script(self):
        if not self.current_script_path:
            messagebox.showinfo(
                "No External Script Loaded",
                "Use 'Load .js File...' first to select an external script from disk."
            )
            return
        if not os.path.isfile(self.current_script_path):
            messagebox.showerror("File Not Found", f"File no longer exists:\n{self.current_script_path}")
            return
        self._read_file_into_editor(self.current_script_path, auto_inject=True)

    def _read_file_into_editor(self, filepath, auto_inject=False):
        try:
            with open(filepath, "r", encoding="utf-8") as f:
                content = f.read()
            self.js_editor.delete("1.0", tk.END)
            self.js_editor.insert("1.0", content)
            self.script_file_lbl.config(text=f"Active File: {filepath}", foreground="#0066cc")
            self.log(f"[+] Loaded external script from disk: {filepath}", category="system")
            if auto_inject and self.session:
                self.load_script()
        except Exception as e:
            messagebox.showerror("File Read Error", f"Could not read {filepath}:\n{e}")

    def save_external_script(self):
        initial_file = os.path.basename(self.current_script_path) if self.current_script_path else "hook.js"
        filepath = filedialog.asksaveasfilename(
            title="Save Frida JavaScript File",
            initialfile=initial_file,
            defaultextension=".js",
            filetypes=[("JavaScript Files", "*.js"), ("All Files", "*.*")]
        )
        if not filepath:
            return
        try:
            content = self.js_editor.get("1.0", tk.END)
            with open(filepath, "w", encoding="utf-8") as f:
                f.write(content)
            self.current_script_path = filepath
            self.script_file_lbl.config(text=f"Active File: {filepath}", foreground="#0066cc")
            self.log(f"[+] Saved editor script to: {filepath}", category="system")
        except Exception as e:
            messagebox.showerror("File Save Error", f"Could not save {filepath}:\n{e}")

    def clear_console(self):
        self.log_area.delete("1.0", tk.END)
        self.log_records.clear()

    # --- Logging & Export Engine ---
    def log(self, message, category="system", payload=None):
        timestamp = datetime.now().isoformat(timespec="milliseconds")
        record = {
            "timestamp": timestamp,
            "category": category,
            "message": message,
            "data": payload if payload is not None else message
        }
        self.root.after(0, self._append_log, record)

    def _append_log(self, record):
        self.log_records.append(record)
        self.log_area.insert(tk.END, f"[{record['timestamp']}] {record['message']}\n")
        self.log_area.see(tk.END)

    def export_logs(self, fmt):
        if not self.log_records:
            messagebox.showinfo("Export Logs", "Console is empty—nothing to export yet.")
            return

        ext_map = {
            "json": ("JSON Files", "*.json", ".json"),
            "xml": ("XML Files", "*.xml", ".xml"),
            "txt": ("Text Files", "*.txt", ".txt"),
        }
        desc, pattern, default_ext = ext_map[fmt]
        filepath = filedialog.asksaveasfilename(
            title=f"Export Console Logs ({fmt.upper()})",
            defaultextension=default_ext,
            filetypes=[(desc, pattern), ("All Files", "*.*")]
        )
        if not filepath:
            return

        try:
            if fmt == "json":
                with open(filepath, "w", encoding="utf-8") as f:
                    json.dump(self.log_records, f, indent=2, ensure_ascii=False)
            elif fmt == "xml":
                root_el = ET.Element("FridaSessionLogs")
                for rec in self.log_records:
                    entry_el = ET.SubElement(
                        root_el, "LogEntry",
                        timestamp=rec["timestamp"],
                        category=rec["category"]
                    )
                    msg_el = ET.SubElement(entry_el, "DisplayMessage")
                    msg_el.text = str(rec["message"])

                    data_el = ET.SubElement(entry_el, "Payload")
                    if isinstance(rec["data"], dict):
                        for k, v in rec["data"].items():
                            field_el = ET.SubElement(data_el, str(k))
                            field_el.text = str(v)
                    else:
                        data_el.text = str(rec["data"])

                raw_xml = ET.tostring(root_el, encoding="utf-8")
                pretty_xml = minidom.parseString(raw_xml).toprettyxml(indent="  ")
                with open(filepath, "w", encoding="utf-8") as f:
                    f.write(pretty_xml)
            else:
                with open(filepath, "w", encoding="utf-8") as f:
                    f.write(self.log_area.get("1.0", tk.END))

            self.log(f"[+] Exported {len(self.log_records)} log entries to {filepath}", category="system")
        except Exception as e:
            messagebox.showerror("Export Error", f"Failed to export logs: {e}")

    def _build_modules_tab(self, parent):
        mod_paned = ttk.PanedWindow(parent, orient="horizontal")
        mod_paned.pack(fill="both", expand=True)

        mod_left = ttk.Frame(mod_paned, padding=3)
        mod_paned.add(mod_left, weight=1)

        mod_top = ttk.Frame(mod_left)
        mod_top.pack(fill="x", pady=(0, 5))
        ttk.Label(mod_top, text="Module Filter:").pack(side="left")
        self.mod_filter_var = tk.StringVar()
        self.mod_filter_var.trace_add("write", lambda *args: self.populate_modules_tree())
        ttk.Entry(mod_top, textvariable=self.mod_filter_var, width=12).pack(side="left", padx=5, fill="x", expand=True)
        ttk.Button(mod_top, text="Load Modules", command=self.refresh_modules).pack(side="right")

        self.mod_tree = ttk.Treeview(mod_left, columns=("Name", "Base", "Size"), show="headings", selectmode="browse")
        self.mod_tree.heading("Name", text="Module Name")
        self.mod_tree.heading("Base", text="Base Addr")
        self.mod_tree.heading("Size", text="Size (B)")
        self.mod_tree.column("Name", width=140, anchor="w")
        self.mod_tree.column("Base", width=110, anchor="center")
        self.mod_tree.column("Size", width=80, anchor="e")
        self.mod_tree.pack(side="left", fill="both", expand=True)
        self.mod_tree.bind("<<TreeviewSelect>>", self.on_module_select)

        mod_scroll = ttk.Scrollbar(mod_left, orient="vertical", command=self.mod_tree.yview)
        self.mod_tree.configure(yscroll=mod_scroll.set)
        mod_scroll.pack(side="right", fill="y")

        exp_right = ttk.Frame(mod_paned, padding=3)
        mod_paned.add(exp_right, weight=1)

        exp_top = ttk.Frame(exp_right)
        exp_top.pack(fill="x", pady=(0, 5))
        ttk.Label(exp_top, text="Export Filter:").pack(side="left")
        self.exp_filter_var = tk.StringVar()
        self.exp_filter_var.trace_add("write", lambda *args: self.populate_exports_tree())
        ttk.Entry(exp_top, textvariable=self.exp_filter_var, width=12).pack(side="left", padx=5, fill="x", expand=True)
        ttk.Button(exp_top, text="Generate Hook", command=self.generate_hook_from_selection).pack(side="right")

        self.exp_tree = ttk.Treeview(exp_right, columns=("Type", "Name", "Address"), show="headings", selectmode="browse")
        self.exp_tree.heading("Type", text="Type")
        self.exp_tree.heading("Name", text="Export Name")
        self.exp_tree.heading("Address", text="Address")
        self.exp_tree.column("Type", width=70, anchor="center")
        self.exp_tree.column("Name", width=160, anchor="w")
        self.exp_tree.column("Address", width=110, anchor="center")
        self.exp_tree.pack(side="left", fill="both", expand=True)
        self.exp_tree.bind("<Double-1>", lambda e: self.generate_hook_from_selection())

        exp_scroll = ttk.Scrollbar(exp_right, orient="vertical", command=self.exp_tree.yview)
        self.exp_tree.configure(yscroll=exp_scroll.set)
        exp_scroll.pack(side="right", fill="y")

    def _build_memory_tab(self, parent):
        mem_paned = ttk.PanedWindow(parent, orient="vertical")
        mem_paned.pack(fill="both", expand=True)

        scan_frame = ttk.LabelFrame(mem_paned, text="Memory Pattern / String Scanner", padding=5)
        mem_paned.add(scan_frame, weight=1)

        scan_bar = ttk.Frame(scan_frame)
        scan_bar.pack(fill="x", pady=(0, 5))

        ttk.Label(scan_bar, text="Mode:").pack(side="left")
        self.scan_mode_var = tk.StringVar(value="ASCII String")
        ttk.Combobox(
            scan_bar, textvariable=self.scan_mode_var,
            values=["ASCII String", "Hex Pattern (e.g. 4D 5A 90 00)"],
            state="readonly", width=24
        ).pack(side="left", padx=5)

        ttk.Label(scan_bar, text="Query:").pack(side="left")
        self.scan_query_var = tk.StringVar(value="MZ")
        ttk.Entry(scan_bar, textvariable=self.scan_query_var, width=25).pack(side="left", padx=5, fill="x", expand=True)

        ttk.Label(scan_bar, text="Max:").pack(side="left")
        self.scan_max_var = tk.IntVar(value=200)
        ttk.Entry(scan_bar, textvariable=self.scan_max_var, width=6).pack(side="left", padx=5)

        ttk.Button(scan_bar, text="Scan Memory", command=self.run_memory_scan).pack(side="right")

        self.scan_tree = ttk.Treeview(
            scan_frame, columns=("Address", "Protection", "Module/File"),
            show="headings", selectmode="browse"
        )
        self.scan_tree.heading("Address", text="Match Address")
        self.scan_tree.heading("Protection", text="Perm")
        self.scan_tree.heading("Module/File", text="Mapped File")
        self.scan_tree.column("Address", width=140, anchor="center")
        self.scan_tree.column("Protection", width=70, anchor="center")
        self.scan_tree.column("Module/File", width=380, anchor="w")
        self.scan_tree.pack(side="left", fill="both", expand=True)
        self.scan_tree.bind("<<TreeviewSelect>>", self.on_scan_result_select)

        scan_scroll = ttk.Scrollbar(scan_frame, orient="vertical", command=self.scan_tree.yview)
        self.scan_tree.configure(yscroll=scan_scroll.set)
        scan_scroll.pack(side="right", fill="y")

        hex_frame = ttk.LabelFrame(mem_paned, text="Live Hex Viewer", padding=5)
        mem_paned.add(hex_frame, weight=1)

        hex_bar = ttk.Frame(hex_frame)
        hex_bar.pack(fill="x", pady=(0, 5))

        ttk.Label(hex_bar, text="Address:").pack(side="left")
        self.hex_addr_var = tk.StringVar(value="0x0")
        ttk.Entry(hex_bar, textvariable=self.hex_addr_var, width=20).pack(side="left", padx=5)

        ttk.Label(hex_bar, text="Bytes:").pack(side="left")
        self.hex_size_var = tk.IntVar(value=256)
        ttk.Entry(hex_bar, textvariable=self.hex_size_var, width=8).pack(side="left", padx=5)

        ttk.Button(hex_bar, text="Read Memory", command=self.read_hex_memory).pack(side="left", padx=5)

        self.hex_view = scrolledtext.ScrolledText(
            hex_frame, wrap="none", font=("Monospace", 10),
            bg="#141414", fg="#00ff99"
        )
        self.hex_view.pack(fill="both", expand=True)

    def set_status(self, text, color="green"):
        self.status_lbl.config(text=f"Status: {text}", foreground=color)

    def _check_server_version(self):
        try:
            params = self.device.query_system_parameters()
            srv_os = params.get("os", {}).get("name", "Unknown OS")
            srv_arch = params.get("arch", "unknown")
            self.log(f"[+] Target System: {srv_os} ({srv_arch})", category="system", payload=params)
        except Exception as e:
            self.log(f"[!] Could not query target system parameters: {e}", category="error")

    # --- Connection Handlers ---
    def connect_remote(self):
        host = self.host_var.get().strip()
        self.right_notebook.select(3)
        def _task():
            try:
                mgr = frida.get_device_manager()
                self.device = mgr.add_remote_device(host)
                self.root.after(0, lambda: self.set_status(f"Remote ({host})", "green"))
                self.log(f"[+] Connected to remote frida-server at {host}", category="system")
                self._check_server_version()
                self.refresh_processes()
            except Exception as e:
                self.log(f"[-] Remote connection failed: {e}", category="error")
                self.root.after(0, lambda err=str(e): messagebox.showerror("Connection Error", err))
        threading.Thread(target=_task, daemon=True).start()

    def connect_usb(self):
        self.right_notebook.select(3)
        def _task():
            try:
                self.device = frida.get_usb_device(timeout=3)
                self.root.after(0, lambda: self.set_status(f"USB ({self.device.name})", "green"))
                self.log(f"[+] Connected to USB device: {self.device.name}", category="system")
                self._check_server_version()
                self.refresh_processes()
            except Exception as e:
                self.log(f"[-] USB connection failed: {e}", category="error")
                self.root.after(0, lambda err=str(e): messagebox.showerror("USB Error", err))
        threading.Thread(target=_task, daemon=True).start()

    def connect_local(self):
        self.right_notebook.select(3)
        try:
            self.device = frida.get_local_device()
            self.set_status("Local System", "green")
            self.log("[+] Connected to local system", category="system")
            self._check_server_version()
            self.refresh_processes()
        except Exception as e:
            self.log(f"[-] Local connection failed: {e}", category="error")

    # --- Process Management ---
    def refresh_processes(self):
        if not self.device:
            messagebox.showwarning("Not Connected", "Connect to a device or server first.")
            return
        def _task():
            try:
                self.cached_processes = self.device.enumerate_processes()
                self.root.after(0, self.populate_process_tree)
                self.log(f"[+] Enumerated {len(self.cached_processes)} running processes.", category="system")
            except Exception as e:
                self.log(f"[-] Failed to enumerate processes: {e}", category="error")
        threading.Thread(target=_task, daemon=True).start()

    def populate_process_tree(self):
        self.proc_tree.delete(*self.proc_tree.get_children())
        query = self.filter_var.get().lower()
        for p in self.cached_processes:
            if query in p.name.lower() or query in str(p.pid):
                self.proc_tree.insert("", "end", values=(p.pid, p.name))

    # --- Modules & Exports Enumeration ---
    def _init_rpc_helper_sync(self):
        if not self.session:
            return
        try:
            self.rpc_script = self.session.create_script(RPC_HELPER_SCRIPT)
            self.rpc_script.on("message", self.on_message)
            self.rpc_script.load()
            self.log("[+] Internal RPC helper initialized.", category="system")
        except Exception as e:
            self.log(f"[-] Failed to initialize RPC helper: {e}", category="error")

    def refresh_modules(self):
        if not self.rpc_script:
            return
        def _task():
            try:
                self.cached_modules = self.rpc_script.exports_sync.list_modules()
                self.root.after(0, self.populate_modules_tree)
                self.log(f"[+] Loaded {len(self.cached_modules)} modules into browser.", category="system")
            except Exception as e:
                self.log(f"[-] Failed to enumerate modules: {e}", category="error")
        threading.Thread(target=_task, daemon=True).start()

    def populate_modules_tree(self):
        self.mod_tree.delete(*self.mod_tree.get_children())
        query = self.mod_filter_var.get().lower()
        for m in self.cached_modules:
            if query in m["name"].lower():
                self.mod_tree.insert("", "end", values=(m["name"], m["base"], m["size"]))

    def on_module_select(self, event):
        sel = self.mod_tree.selection()
        if not sel or not self.rpc_script:
            return
        mod_name, mod_base, _ = self.mod_tree.item(sel[0], "values")
        self.selected_module_name = mod_name
        self.hex_addr_var.set(mod_base)

        def _task():
            try:
                self.cached_exports = self.rpc_script.exports_sync.list_exports(mod_name)
                self.root.after(0, self.populate_exports_tree)
            except Exception as e:
                self.log(f"[-] Failed to enumerate exports for {mod_name}: {e}", category="error")
        threading.Thread(target=_task, daemon=True).start()

    def populate_exports_tree(self):
        self.exp_tree.delete(*self.exp_tree.get_children())
        query = self.exp_filter_var.get().lower()
        for exp in self.cached_exports:
            if query in exp["name"].lower():
                self.exp_tree.insert("", "end", values=(exp["type"], exp["name"], exp["address"]))

    def generate_hook_from_selection(self):
        sel = self.exp_tree.selection()
        if not sel or not self.selected_module_name:
            messagebox.showinfo("Select Export", "Select a module and an export first.")
            return

        exp_type, exp_name, exp_addr = self.exp_tree.item(sel[0], "values")
        mod_name = self.selected_module_name

        if exp_type == "function":
            snippet = (
                f"\n// Auto-generated structured hook for {mod_name}!{exp_name} ({exp_addr})\n"
                f"var mod_{exp_name} = Process.findModuleByName(\"{mod_name}\");\n"
                f"var target_{exp_name} = mod_{exp_name} ? mod_{exp_name}.findExportByName(\"{exp_name}\") : ptr(\"{exp_addr}\");\n"
                f"if (target_{exp_name}) {{\n"
                f"    Interceptor.attach(target_{exp_name}, {{\n"
                f"        onEnter: function (args) {{\n"
                f"            send({{ event: \"call\", module: \"{mod_name}\", api: \"{exp_name}\", arg0: args[0].toString(), arg1: args[1].toString() }});\n"
                f"        }},\n"
                f"        onLeave: function (retval) {{\n"
                f"            send({{ event: \"return\", module: \"{mod_name}\", api: \"{exp_name}\", retval: retval.toString() }});\n"
                f"        }}\n"
                f"    }});\n"
                f"}}\n"
            )
        else:
            snippet = (
                f"\n// Auto-generated variable inspector for {mod_name}!{exp_name} ({exp_addr})\n"
                f"var var_{exp_name} = ptr(\"{exp_addr}\");\n"
                f"send({{ event: \"var_read\", module: \"{mod_name}\", symbol: \"{exp_name}\", value: var_{exp_name}.readPointer().toString() }});\n"
            )

        self.js_editor.insert(tk.END, snippet)
        self.js_editor.see(tk.END)
        self.right_notebook.select(0)
        self.log(f"[+] Appended hook template for {mod_name}!{exp_name} to JS editor.", category="system")

    # --- Memory Scanner & Hex Viewer ---
    def _string_to_hex_pattern(self, text):
        return " ".join(f"{ord(c):02x}" for c in text)

    def run_memory_scan(self):
        if not self.rpc_script:
            messagebox.showwarning("No Active Session", "Attach to or spawn a process first.")
            return

        query = self.scan_query_var.get().strip()
        if not query:
            return

        mode = self.scan_mode_var.get()
        pattern = self._string_to_hex_pattern(query) if mode == "ASCII String" else query
        max_results = self.scan_max_var.get()

        self.log(f"[*] Scanning memory for pattern: '{pattern}' (max {max_results})...", category="system")

        def _task():
            try:
                matches = self.rpc_script.exports_sync.scan_memory(pattern, max_results)
                self.root.after(0, lambda: self._populate_scan_results(matches))
                self.log(f"[+] Scan complete: {len(matches)} match(es) found.", category="system", payload={"pattern": pattern, "matches": len(matches)})
            except Exception as e:
                self.log(f"[-] Memory scan error: {e}", category="error")
        threading.Thread(target=_task, daemon=True).start()

    def _populate_scan_results(self, matches):
        self.scan_tree.delete(*self.scan_tree.get_children())
        for m in matches:
            self.scan_tree.insert("", "end", values=(m["address"], m["protection"], m["file"]))

    def on_scan_result_select(self, event):
        sel = self.scan_tree.selection()
        if not sel:
            return
        addr = self.scan_tree.item(sel[0], "values")[0]
        self.hex_addr_var.set(addr)
        self.read_hex_memory()

    def read_hex_memory(self):
        if not self.rpc_script:
            messagebox.showwarning("No Active Session", "Attach to or spawn a process first.")
            return

        addr_str = self.hex_addr_var.get().strip()
        size = self.hex_size_var.get()

        def _task():
            try:
                raw_bytes = self.rpc_script.exports_sync.read_memory(addr_str, size)
                dump_text = self._format_hex_dump(int(addr_str, 16), raw_bytes)
                self.root.after(0, lambda: self._update_hex_view(dump_text))
            except Exception as e:
                self.log(f"[-] Failed to read memory at {addr_str}: {e}", category="error")
        threading.Thread(target=_task, daemon=True).start()

    @staticmethod
    def _format_hex_dump(base_addr, byte_list):
        lines = ["ADDRESS           00 01 02 03 04 05 06 07  08 09 0A 0B 0C 0D 0E 0F   ASCII", "-" * 78]
        for offset in range(0, len(byte_list), 16):
            chunk = byte_list[offset:offset + 16]
            left_hex = " ".join(f"{b:02X}" for b in chunk[:8])
            right_hex = " ".join(f"{b:02X}" for b in chunk[8:])
            hex_col = f"{left_hex:<23}  {right_hex:<23}"
            ascii_col = "".join(chr(b) if 32 <= b <= 126 else "." for b in chunk)
            lines.append(f"0x{base_addr + offset:014X}  {hex_col}  |{ascii_col}|")
        return "\n".join(lines)

    def _update_hex_view(self, text):
        self.hex_view.delete("1.0", tk.END)
        self.hex_view.insert("1.0", text)

    # --- Execution & Instrumentation ---
    def on_message(self, message, data):
        if message["type"] == "send":
            payload = message["payload"]
            if isinstance(payload, dict):
                summary = " | ".join(f"{k}={v}" for k, v in payload.items())
                self.log(f"[JS] {summary}", category="agent", payload=payload)
            else:
                self.log(f"[JS] {payload}", category="agent", payload=payload)
        elif message["type"] == "error":
            err_text = message.get("stack", message.get("description", str(message)))
            self.log(f"[!] Script Error: {err_text}", category="error", payload=message)
        else:
            self.log(f"[?] {message}", category="agent", payload=message)

    def on_detached(self, reason, crash):
        self.log(f"[!] Session detached. Reason: {reason}", category="system", payload={"reason": reason, "crash": str(crash)})

    @staticmethod
    def _parse_command(raw_cmd):
        raw_cmd = raw_cmd.strip()
        if not raw_cmd:
            return []
        parts = shlex.split(raw_cmd, posix=False)
        return [p.strip('"').strip("'") for p in parts]

    def _detach_session_sync(self):
        for s in (self.script, self.rpc_script):
            if s:
                try:
                    s.unload()
                except Exception:
                    pass
        self.script = None
        self.rpc_script = None
        if self.session:
            try:
                self.session.detach()
                self.log("[*] Detached from previous session.", category="system")
            except Exception:
                pass
            self.session = None

    def detach_session(self):
        threading.Thread(target=self._detach_session_sync, daemon=True).start()

    def _load_script_sync(self, js_code):
        if not self.session:
            return
        try:
            if self.script:
                self.script.unload()
            self.log("[*] Compiling & injecting user JS script...", category="system")
            self.script = self.session.create_script(js_code)
            self.script.on("message", self.on_message)
            self.script.load()
            self.log("[+] User instrumentation script loaded.", category="system")
        except Exception as e:
            self.log(f"[-] Failed to load JS script: {e}", category="error")

    def load_script(self):
        if not self.session:
            messagebox.showwarning("No Active Session", "Attach to or spawn a process first.")
            return
        js_code = self.js_editor.get("1.0", tk.END)
        self.right_notebook.select(3)
        threading.Thread(target=self._load_script_sync, args=(js_code,), daemon=True).start()

    def spawn_target(self):
        if not self.device:
            messagebox.showwarning("Not Connected", "Connect to a server first.")
            return
        cmd = self._parse_command(self.spawn_var.get())
        if not cmd:
            return
        js_code = self.js_editor.get("1.0", tk.END)
        self.right_notebook.select(3)

        def _task():
            pid = None
            try:
                self._detach_session_sync()
                self.log(f"[*] Spawning on target: {cmd}", category="system")
                pid = self.device.spawn(cmd[0] if len(cmd) == 1 else cmd)
                self.log(f"[+] Spawned suspended PID {pid}. Attaching...", category="system")
                self.session = self.device.attach(pid)
                self.session.on("detached", self.on_detached)

                self._init_rpc_helper_sync()
                self._load_script_sync(js_code)

                self.device.resume(pid)
                self.log(f"[+] Resumed PID {pid}", category="system")
                threading.Timer(0.8, self.refresh_modules).start()
            except Exception as e:
                self.log(f"[-] Spawn error: {e}", category="error")
                if pid is not None:
                    try:
                        self.device.resume(pid)
                    except Exception:
                        pass
                self.root.after(0, lambda err=str(e): messagebox.showerror("Spawn Error", err))

        threading.Thread(target=_task, daemon=True).start()

    def attach_selected(self):
        if not self.device:
            messagebox.showwarning("Not Connected", "Connect to a server first.")
            return
        sel = self.proc_tree.selection()
        if not sel:
            messagebox.showinfo("Select Process", "Select a process from the list first.")
            return
        pid, name = self.proc_tree.item(sel[0], "values")
        js_code = self.js_editor.get("1.0", tk.END)
        self.right_notebook.select(3)

        def _task():
            try:
                self._detach_session_sync()
                self.log(f"[*] Attaching to {name} (PID: {pid})...", category="system")
                self.session = self.device.attach(int(pid))
                self.session.on("detached", self.on_detached)
                self.log(f"[+] Attached to {name} (PID: {pid}).", category="system")
                self._init_rpc_helper_sync()
                self._load_script_sync(js_code)
                self.refresh_modules()
            except Exception as e:
                self.log(f"[-] Attach error: {e}", category="error")
                self.root.after(0, lambda err=str(e): messagebox.showerror("Attach Error", err))

        threading.Thread(target=_task, daemon=True).start()


if __name__ == "__main__":
    root = tk.Tk()
    app = FridaMonitorGUI(root)
    root.mainloop()
