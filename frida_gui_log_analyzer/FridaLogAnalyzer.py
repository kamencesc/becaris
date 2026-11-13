#!/usr/bin/env python3
"""
Standalone Frida Session Log Analyzer (JSON & XML)
Features native Per-Monitor DPI awareness, live regex/substring search,
category/API filtering, sortable Treeview, payload inspector, and CSV export.
"""

import csv
import ctypes
import json
import os
import platform
import re
import tkinter as tk
from datetime import datetime
from tkinter import filedialog, messagebox, scrolledtext, ttk
import xml.etree.ElementTree as ET


def enable_per_monitor_dpi_awareness() -> None:
    """Enable native Per-Monitor DPI Awareness on Windows before Tk initializes."""
    if platform.system() != "Windows":
        return
    try:
        # DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 = -4
        ctypes.windll.user32.SetProcessDpiAwarenessContext(ctypes.c_void_p(-4))
        return
    except Exception:
        pass
    try:
        # PROCESS_PER_MONITOR_DPI_AWARE = 2
        ctypes.windll.shcore.SetProcessDpiAwareness(2)
        return
    except Exception:
        pass
    try:
        ctypes.windll.user32.SetProcessDPIAware()
    except Exception:
        pass


class FridaLogAnalyzerApp:
    def __init__(self, root: tk.Tk) -> None:
        self.root = root
        self.root.title("Frida Session Log Analyzer")
        self.root.geometry("1320x800")
        self.root.minsize(960, 560)

        # Configure dynamic Tk scaling based on current monitor DPI
        try:
            dpi = self.root.winfo_fpixels("1i")
            self.root.tk.call("tk", "scaling", dpi / 72.0)
        except Exception:
            pass

        # Internal state
        self.current_file_path: str | None = None
        self.all_records: list[dict] = []
        self.filtered_records: list[dict] = []
        self.record_by_iid: dict[str, dict] = {}
        self.sort_state: dict[str, bool] = {}

        # Filter variables
        self.var_category = tk.StringVar(value="All")
        self.var_api_event = tk.StringVar(value="All")
        self.var_search = tk.StringVar(value="")
        self.var_regex = tk.BooleanVar(value=False)

        self._configure_styles()
        self._build_ui()

    def _configure_styles(self) -> None:
        style = ttk.Style(self.root)
        if "vista" in style.theme_names():
            style.theme_use("vista")
        elif "clam" in style.theme_names():
            style.theme_use("clam")

        style.configure("Treeview", rowheight=26, font=("Segoe UI", 10))
        style.configure("Treeview.Heading", font=("Segoe UI", 10, "bold"))

    def _build_ui(self) -> None:
        # 1. Top Toolbar
        toolbar = ttk.Frame(self.root, padding=(10, 8))
        toolbar.pack(side=tk.TOP, fill=tk.X)

        self.btn_open = ttk.Button(
            toolbar, text="Open Log File (JSON/XML)", command=self.open_log_file
        )
        self.btn_open.pack(side=tk.LEFT, padx=(0, 6))

        self.btn_reload = ttk.Button(
            toolbar,
            text="Reload Current File",
            command=self.reload_current_file,
            state=tk.DISABLED,
        )
        self.btn_reload.pack(side=tk.LEFT, padx=(0, 10))

        ttk.Separator(toolbar, orient=tk.VERTICAL).pack(
            side=tk.LEFT, fill=tk.Y, padx=6
        )

        # Category Filter
        ttk.Label(toolbar, text="Category:").pack(side=tk.LEFT, padx=(4, 4))
        self.cmb_category = ttk.Combobox(
            toolbar,
            textvariable=self.var_category,
            values=["All", "agent", "system", "error"],
            state="readonly",
            width=10,
        )
        self.cmb_category.pack(side=tk.LEFT, padx=(0, 10))
        self.cmb_category.bind("<<ComboboxSelected>>", lambda _e: self.apply_filters())

        # Dynamic API / Event Filter
        ttk.Label(toolbar, text="API / Event:").pack(side=tk.LEFT, padx=(2, 4))
        self.cmb_api_event = ttk.Combobox(
            toolbar,
            textvariable=self.var_api_event,
            values=["All"],
            state="readonly",
            width=20,
        )
        self.cmb_api_event.pack(side=tk.LEFT, padx=(0, 10))
        self.cmb_api_event.bind("<<ComboboxSelected>>", lambda _e: self.apply_filters())

        # Live Search Bar + Regex Toggle
        ttk.Label(toolbar, text="Search:").pack(side=tk.LEFT, padx=(2, 4))
        self.ent_search = ttk.Entry(toolbar, textvariable=self.var_search, width=28)
        self.ent_search.pack(side=tk.LEFT, padx=(0, 6))
        self.var_search.trace_add("write", lambda *_: self.apply_filters())

        self.chk_regex = ttk.Checkbutton(
            toolbar,
            text="Regex",
            variable=self.var_regex,
            command=self.apply_filters,
        )
        self.chk_regex.pack(side=tk.LEFT, padx=(0, 12))

        # Export Button
        self.btn_export = ttk.Button(
            toolbar,
            text="Export Filtered View to CSV",
            command=self.export_filtered_csv,
        )
        self.btn_export.pack(side=tk.RIGHT)

        # 2. Main Split Workspace (PanedWindow)
        self.paned = ttk.PanedWindow(self.root, orient=tk.HORIZONTAL)
        self.paned.pack(side=tk.TOP, fill=tk.BOTH, expand=True, padx=10, pady=(0, 6))

        # Left Pane: Log Treeview Table
        left_frame = ttk.Frame(self.paned)
        self.paned.add(left_frame, weight=3)

        columns = ("index", "timestamp", "category", "event_api", "message")
        self.tree_logs = ttk.Treeview(
            left_frame, columns=columns, show="headings", selectmode="browse"
        )

        col_configs = [
            ("index", "#", 60, tk.E),
            ("timestamp", "Timestamp", 175, tk.W),
            ("category", "Category", 85, tk.CENTER),
            ("event_api", "Event / API", 165, tk.W),
            ("message", "Summary / Message", 460, tk.W),
        ]
        for col_id, heading, width, anchor in col_configs:
            self.tree_logs.heading(
                col_id,
                text=heading,
                command=lambda c=col_id: self.sort_treeview_column(c),
            )
            self.tree_logs.column(
                col_id, width=width, minwidth=50, anchor=anchor, stretch=(col_id == "message")
            )

        # Configure Category Color-Coding Tags
        self.tree_logs.tag_configure(
            "error", background="#FDEDEC", foreground="#78281F"
        )
        self.tree_logs.tag_configure(
            "agent", background="#E8F8F5", foreground="#0E6251"
        )
        self.tree_logs.tag_configure(
            "system", background="#F2F4F4", foreground="#424949"
        )

        vsb_logs = ttk.Scrollbar(
            left_frame, orient=tk.VERTICAL, command=self.tree_logs.yview
        )
        hsb_logs = ttk.Scrollbar(
            left_frame, orient=tk.HORIZONTAL, command=self.tree_logs.xview
        )
        self.tree_logs.configure(
            yscrollcommand=vsb_logs.set, xscrollcommand=hsb_logs.set
        )

        self.tree_logs.grid(row=0, column=0, sticky="nsew")
        vsb_logs.grid(row=0, column=1, sticky="ns")
        hsb_logs.grid(row=1, column=0, sticky="ew")
        left_frame.rowconfigure(0, weight=1)
        left_frame.columnconfigure(0, weight=1)

        self.tree_logs.bind("<<TreeviewSelect>>", self.on_log_row_selected)

        # Right Pane: Detail Inspector
        right_paned = ttk.PanedWindow(self.paned, orient=tk.VERTICAL)
        self.paned.add(right_paned, weight=2)

        # Right Top: Structured Property / Value Treeview
        prop_frame = ttk.LabelFrame(
            right_paned, text="Structured Payload (Property / Value)", padding=6
        )
        right_paned.add(prop_frame, weight=3)

        self.tree_props = ttk.Treeview(
            prop_frame,
            columns=("property", "value"),
            show="headings",
            selectmode="browse",
        )
        self.tree_props.heading("property", text="Property")
        self.tree_props.heading("value", text="Value")
        self.tree_props.column("property", width=130, minwidth=80, anchor=tk.W, stretch=False)
        self.tree_props.column("value", width=260, minwidth=120, anchor=tk.W, stretch=True)

        vsb_props = ttk.Scrollbar(
            prop_frame, orient=tk.VERTICAL, command=self.tree_props.yview
        )
        self.tree_props.configure(yscrollcommand=vsb_props.set)

        self.tree_props.pack(side=tk.LEFT, fill=tk.BOTH, expand=True)
        vsb_props.pack(side=tk.RIGHT, fill=tk.Y)

        # Right Bottom: Full Raw Message + Copy Value Button
        raw_frame = ttk.LabelFrame(
            right_paned, text="Full Raw Message & Payload", padding=6
        )
        right_paned.add(raw_frame, weight=2)

        btn_bar = ttk.Frame(raw_frame)
        btn_bar.pack(side=tk.TOP, fill=tk.X, pady=(0, 4))

        self.btn_copy_value = ttk.Button(
            btn_bar, text="Copy Value", command=self.copy_selected_or_raw_value
        )
        self.btn_copy_value.pack(side=tk.RIGHT)

        self.lbl_copy_hint = ttk.Label(
            btn_bar,
            text="Copies selected Property Value (or full raw message if none selected)",
            foreground="#666666",
        )
        self.lbl_copy_hint.pack(side=tk.LEFT)

        self.txt_raw = scrolledtext.ScrolledText(
            raw_frame,
            wrap=tk.WORD,
            font=("Consolas", 10),
            height=8,
            state=tk.DISABLED,
            background="#FAFAFA",
        )
        self.txt_raw.pack(side=tk.TOP, fill=tk.BOTH, expand=True)

        # 3. Bottom Status Bar
        status_bar = ttk.Frame(self.root, relief=tk.SUNKEN, padding=(10, 4))
        status_bar.pack(side=tk.BOTTOM, fill=tk.X)

        self.lbl_status = ttk.Label(
            status_bar,
            text="No file loaded. Click 'Open Log File (JSON/XML)' to begin.",
            anchor=tk.W,
        )
        self.lbl_status.pack(side=tk.LEFT, fill=tk.X, expand=True)

    # -------------------------------------------------------------------------
    # Parsing Logic (JSON & XML into Unified Internal Schema)
    # -------------------------------------------------------------------------
    @staticmethod
    def _build_unified_record(
        idx: int,
        timestamp: str,
        category: str,
        message: str,
        data: dict | str | None,
    ) -> dict:
        cat_norm = (category or "system").strip().lower()
        ts_norm = (timestamp or "").strip()
        msg_norm = message or ""

        if isinstance(data, dict):
            data_dict = {str(k): str(v) for k, v in data.items()}
            raw_payload = data
        elif data is None or data == "":
            data_dict = {}
            raw_payload = ""
        else:
            data_dict = {"value": str(data)}
            raw_payload = str(data)

        api_val = data_dict.get("api", "").strip()
        evt_val = data_dict.get("event", "").strip()

        if evt_val and api_val:
            event_api = f"{evt_val} | {api_val}"
        elif api_val:
            event_api = api_val
        elif evt_val:
            event_api = evt_val
        else:
            event_api = "N/A"

        payload_flat = " ".join(f"{k}={v}" for k, v in data_dict.items())
        search_blob = f"{ts_norm} {cat_norm} {msg_norm} {payload_flat}"

        return {
            "index": idx,
            "timestamp": ts_norm,
            "category": cat_norm,
            "event_api": event_api,
            "api": api_val,
            "event": evt_val,
            "message": msg_norm,
            "data_dict": data_dict,
            "raw_payload": raw_payload,
            "search_blob": search_blob,
        }

    def _parse_file(self, file_path: str) -> list[dict]:
        with open(file_path, "r", encoding="utf-8-sig") as f:
            content = f.read()

        stripped = content.lstrip()
        ext = os.path.splitext(file_path)[1].lower()

        if (ext == ".json" or stripped.startswith("[") or stripped.startswith("{")) and not stripped.startswith("<"):
            return self._parse_json_content(content)
        if ext == ".xml" or stripped.startswith("<"):
            return self._parse_xml_content(content)

        # Fallback content auto-detection
        try:
            return self._parse_json_content(content)
        except Exception:
            return self._parse_xml_content(content)

    def _parse_json_content(self, content: str) -> list[dict]:
        parsed = json.loads(content)
        if isinstance(parsed, dict):
            parsed = [parsed]
        if not isinstance(parsed, list):
            raise ValueError("JSON root must be an array of log objects.")

        records: list[dict] = []
        for idx, item in enumerate(parsed, start=1):
            if not isinstance(item, dict):
                continue
            records.append(
                self._build_unified_record(
                    idx=idx,
                    timestamp=str(item.get("timestamp", "")),
                    category=str(item.get("category", "system")),
                    message=str(item.get("message", "")),
                    data=item.get("data"),
                )
            )
        return records

    def _parse_xml_content(self, content: str) -> list[dict]:
        root = ET.fromstring(content)
        entries = root.findall(".//LogEntry") if root.tag != "LogEntry" else [root]

        records: list[dict] = []
        for idx, entry in enumerate(entries, start=1):
            ts = entry.attrib.get("timestamp", "")
            cat = entry.attrib.get("category", "system")

            msg_elem = entry.find("DisplayMessage")
            msg = msg_elem.text if (msg_elem is not None and msg_elem.text) else ""

            payload_elem = entry.find("Payload")
            data_val: dict | str = {}
            if payload_elem is not None:
                children = list(payload_elem)
                if children:
                    data_val = {
                        child.tag: (child.text or "").strip() for child in children
                    }
                else:
                    raw_text = (payload_elem.text or "").strip()
                    data_val = raw_text if raw_text else {}

            records.append(
                self._build_unified_record(
                    idx=idx,
                    timestamp=ts,
                    category=cat,
                    message=msg,
                    data=data_val,
                )
            )
        return records

    # -------------------------------------------------------------------------
    # File Operations & Dynamic Filtering
    # -------------------------------------------------------------------------
    def open_log_file(self) -> None:
        path = filedialog.askopenfilename(
            title="Open Frida Session Log File",
            filetypes=[
                ("Frida Log Files (*.json; *.xml)", "*.json *.xml"),
                ("JSON Files (*.json)", "*.json"),
                ("XML Files (*.xml)", "*.xml"),
                ("All Files (*.*)", "*.*"),
            ],
        )
        if path:
            self.load_file(path)

    def reload_current_file(self) -> None:
        if self.current_file_path and os.path.exists(self.current_file_path):
            self.load_file(self.current_file_path)

    def load_file(self, path: str) -> None:
        try:
            records = self._parse_file(path)
        except Exception as exc:
            messagebox.showerror(
                "Error Loading File", f"Could not parse {os.path.basename(path)}:\n\n{exc}"
            )
            return

        self.current_file_path = path
        self.all_records = records
        self.btn_reload.configure(state=tk.NORMAL)
        self.root.title(f"Frida Session Log Analyzer - {os.path.basename(path)}")

        # Populate Dynamic API/Event Filter Dropdown
        unique_api_events: set[str] = set()
        for rec in self.all_records:
            if rec["api"]:
                unique_api_events.add(rec["api"])
            if rec["event"]:
                unique_api_events.add(rec["event"])

        dropdown_values = ["All"] + sorted(unique_api_events, key=str.lower)
        self.cmb_api_event.configure(values=dropdown_values)
        if self.var_api_event.get() not in dropdown_values:
            self.var_api_event.set("All")

        self.apply_filters()
        self._clear_inspector()

    def apply_filters(self) -> None:
        cat_filter = self.var_category.get().strip().lower()
        api_filter = self.var_api_event.get().strip()
        search_query = self.var_search.get()
        use_regex = self.var_regex.get()

        compiled_regex = None
        if search_query and use_regex:
            try:
                compiled_regex = re.compile(search_query, re.IGNORECASE)
                self.ent_search.configure(foreground="black")
            except re.error:
                self.ent_search.configure(foreground="red")
                return
        else:
            self.ent_search.configure(foreground="black")

        query_lower = search_query.lower()
        filtered: list[dict] = []

        for rec in self.all_records:
            if cat_filter and cat_filter != "all" and rec["category"] != cat_filter:
                continue

            if api_filter and api_filter != "All":
                if (
                    rec["api"] != api_filter
                    and rec["event"] != api_filter
                    and rec["event_api"] != api_filter
                ):
                    continue

            if search_query:
                if use_regex and compiled_regex is not None:
                    if not compiled_regex.search(rec["search_blob"]):
                        continue
                else:
                    if query_lower not in rec["search_blob"].lower():
                        continue

            filtered.append(rec)

        self.filtered_records = filtered
        self._refresh_log_treeview()
        self._update_status_bar()

    def _refresh_log_treeview(self) -> None:
        self.tree_logs.delete(*self.tree_logs.get_children())
        self.record_by_iid.clear()

        for rec in self.filtered_records:
            iid = f"row_{rec['index']}"
            tag = (
                rec["category"]
                if rec["category"] in ("error", "agent", "system")
                else "system"
            )
            self.tree_logs.insert(
                "",
                tk.END,
                iid=iid,
                values=(
                    rec["index"],
                    rec["timestamp"],
                    rec["category"],
                    rec["event_api"],
                    rec["message"],
                ),
                tags=(tag,),
            )
            self.record_by_iid[iid] = rec

    def sort_treeview_column(self, col: str) -> None:
        reverse = self.sort_state.get(col, False)
        if col == "index":
            self.filtered_records.sort(key=lambda r: int(r["index"]), reverse=reverse)
        else:
            self.filtered_records.sort(
                key=lambda r: str(r.get(col, "")).lower(), reverse=reverse
            )

        self.sort_state[col] = not reverse
        self._refresh_log_treeview()

    # -------------------------------------------------------------------------
    # Detail Inspector & Status Bar
    # -------------------------------------------------------------------------
    def _clear_inspector(self) -> None:
        self.tree_props.delete(*self.tree_props.get_children())
        self.txt_raw.configure(state=tk.NORMAL)
        self.txt_raw.delete("1.0", tk.END)
        self.txt_raw.configure(state=tk.DISABLED)

    def on_log_row_selected(self, _event=None) -> None:
        selection = self.tree_logs.selection()
        if not selection:
            self._clear_inspector()
            return

        rec = self.record_by_iid.get(selection[0])
        if not rec:
            return

        # Populate Property / Value Treeview
        self.tree_props.delete(*self.tree_props.get_children())
        for prop_key, prop_val in rec["data_dict"].items():
            self.tree_props.insert("", tk.END, values=(prop_key, prop_val))

        # Populate Raw Message ScrolledText
        formatted_payload = (
            json.dumps(rec["raw_payload"], indent=2)
            if isinstance(rec["raw_payload"], dict)
            else str(rec["raw_payload"])
        )
        raw_display = (
            f"Timestamp : {rec['timestamp']}\n"
            f"Category  : {rec['category']}\n"
            f"Event/API : {rec['event_api']}\n"
            f"{'-' * 60}\n"
            f"Raw Message:\n{rec['message']}\n\n"
            f"Structured Payload:\n{formatted_payload}"
        )

        self.txt_raw.configure(state=tk.NORMAL)
        self.txt_raw.delete("1.0", tk.END)
        self.txt_raw.insert(tk.END, raw_display)
        self.txt_raw.configure(state=tk.DISABLED)

    def copy_selected_or_raw_value(self) -> None:
        prop_sel = self.tree_props.selection()
        if prop_sel:
            item_values = self.tree_props.item(prop_sel[0], "values")
            if len(item_values) >= 2:
                text_to_copy = str(item_values[1])
            else:
                text_to_copy = ""
        else:
            log_sel = self.tree_logs.selection()
            if log_sel and log_sel[0] in self.record_by_iid:
                text_to_copy = self.record_by_iid[log_sel[0]]["message"]
            else:
                text_to_copy = self.txt_raw.get("1.0", tk.END).strip()

        if text_to_copy:
            self.root.clipboard_clear()
            self.root.clipboard_append(text_to_copy)
            self.root.update()

    @staticmethod
    def _parse_iso_timestamp(ts_str: str) -> datetime | None:
        if not ts_str:
            return None
        cleaned = ts_str.strip().rstrip("Z")
        try:
            return datetime.fromisoformat(cleaned)
        except ValueError:
            for fmt in ("%Y-%m-%d %H:%M:%S.%f", "%Y-%m-%d %H:%M:%S"):
                try:
                    return datetime.strptime(cleaned, fmt)
                except ValueError:
                    continue
        return None

    def _update_status_bar(self) -> None:
        total_count = len(self.all_records)
        filtered_count = len(self.filtered_records)

        unique_apis = {
            rec["api"] for rec in self.all_records if rec.get("api")
        }

        timestamps: list[datetime] = []
        for rec in self.all_records:
            dt = self._parse_iso_timestamp(rec["timestamp"])
            if dt is not None:
                timestamps.append(dt)

        if len(timestamps) >= 2:
            span = max(timestamps) - min(timestamps)
            time_span_str = f"{span} ({span.total_seconds():.3f}s)"
        elif len(timestamps) == 1:
            time_span_str = "0:00:00.000 (single entry)"
        else:
            time_span_str = "N/A"

        self.lbl_status.configure(
            text=(
                f"Total Records: {total_count}   |   "
                f"Filtered Count: {filtered_count}   |   "
                f"Time Span: {time_span_str}   |   "
                f"Unique APIs Triggered: {len(unique_apis)}"
            )
        )

    # -------------------------------------------------------------------------
    # Export to CSV
    # -------------------------------------------------------------------------
    def export_filtered_csv(self) -> None:
        if not self.filtered_records:
            messagebox.showinfo("Export to CSV", "No filtered records available to export.")
            return

        save_path = filedialog.asksaveasfilename(
            title="Export Filtered View to CSV",
            defaultextension=".csv",
            initialfile="frida_filtered_logs.csv",
            filetypes=[("CSV Files (*.csv)", "*.csv"), ("All Files (*.*)", "*.*")],
        )
        if not save_path:
            return

        try:
            with open(save_path, "w", newline="", encoding="utf-8") as csv_file:
                writer = csv.writer(csv_file)
                writer.writerow(
                    ["#", "Timestamp", "Category", "Event / API", "Message", "Payload JSON"]
                )
                for rec in self.filtered_records:
                    writer.writerow(
                        [
                            rec["index"],
                            rec["timestamp"],
                            rec["category"],
                            rec["event_api"],
                            rec["message"],
                            json.dumps(rec["raw_payload"], ensure_ascii=False),
                        ]
                    )
            messagebox.showinfo(
                "Export Complete",
                f"Exported {len(self.filtered_records)} records to:\n{save_path}",
            )
        except Exception as exc:
            messagebox.showerror("Export Failed", f"Failed to write CSV file:\n{exc}")


if __name__ == "__main__":
    enable_per_monitor_dpi_awareness()
    app_root = tk.Tk()
    app = FridaLogAnalyzerApp(app_root)
    app_root.mainloop()
