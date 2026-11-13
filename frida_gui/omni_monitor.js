/**
 * Omni-Monitor for Frida (v16 & v17+ Compatible)
 * Outputs structured JSON dictionaries for GUI Console & JSON/XML Export
 */

const CONFIG = {
    // --- Feature Toggles ---
    LOG_PROCESS_INFO: true,     // Dump binary path, PID, architecture, and main module on startup
    MONITOR_FILES: true,        // Hook file openings (CreateFileW / open / openat)
    MONITOR_REGISTRY: true,     // Hook Windows Registry keys & values (RegOpenKeyExW, RegQueryValueExW)
    MONITOR_PROCESS_EXEC: true, // Hook child process creation (CreateProcessW / execve)
    MONITOR_DLL_LOADS: true,    // Hook dynamic library loading (LoadLibraryExW / dlopen)
    MONITOR_NETWORK: true,      // Hook DNS, HTTP/HTTPS, SChannel TLS, OpenSSL, and raw sockets
    MONITOR_CRYPTO: false,      // Hook Windows BCryptEncrypt / BCryptDecrypt (can be noisy)

    // --- Output & Filtering Options ---
    MAX_PAYLOAD_PREVIEW: 256,   // Max ASCII characters to capture from network/crypto buffers
    INCLUDE_BACKTRACE: false,   // Attach symbolicated call stack to each event (adds CPU overhead)
    IGNORE_PATHS: [             // Case-insensitive substrings to ignore in File & DLL monitors
        "\\windows\\fonts\\",
        "\\windows\\system32\\locale.nls",
        "/proc/self/",
        "/etc/ld.so.cache"
    ]
};

// ============================================================================
// 1. Core Helpers & Compatibility Shims (Frida 16 & 17+)
// ============================================================================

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

function shouldIgnore(pathStr) {
    if (!pathStr) return false;
    var lower = pathStr.toLowerCase();
    for (var i = 0; i < CONFIG.IGNORE_PATHS.length; i++) {
        if (lower.indexOf(CONFIG.IGNORE_PATHS[i].toLowerCase()) !== -1) {
            return true;
        }
    }
    return false;
}

function readSafeAscii(ptr, maxLen) {
    if (!ptr || ptr.isNull()) return "";
    var len = Math.min(maxLen, CONFIG.MAX_PAYLOAD_PREVIEW);
    try {
        var buf = (typeof ptr.readByteArray === 'function')
            ? ptr.readByteArray(len)
            : Memory.readByteArray(ptr, len);
        if (!buf) return "";
        var u8 = new Uint8Array(buf);
        var out = "";
        for (var i = 0; i < u8.length; i++) {
            var c = u8[i];
            if (c === 9 || c === 10 || c === 13 || (c >= 32 && c <= 126)) {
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

function emitEvent(category, api, details, context) {
    var payload = {
        event: category,
        api: api,
        tid: Process.getCurrentThreadId()
    };
    for (var k in details) {
        if (Object.prototype.hasOwnProperty.call(details, k)) {
            payload[k] = details[k];
        }
    }
    if (CONFIG.INCLUDE_BACKTRACE && context) {
        try {
            payload.backtrace = Thread.backtrace(context, Backtracer.ACCURATE)
                .slice(0, 5)
                .map(DebugSymbol.fromAddress)
                .join(" <- ");
        } catch (e) {}
    }
    send(payload);
}

// ============================================================================
// 2. Startup Process Snapshot
// ============================================================================

if (CONFIG.LOG_PROCESS_INFO) {
    var mods = Process.enumerateModules();
    var mainMod = mods.length > 0 ? mods[0] : { name: "unknown", base: "0x0", path: "" };
    emitEvent("process_info", "init", {
        pid: Process.id,
        platform: Process.platform,
        arch: Process.arch,
        pointer_size: Process.pointerSize,
        frida_version: Frida.version,
        main_module: mainMod.name,
        base_address: mainMod.base.toString(),
        exe_path: mainMod.path,
        loaded_module_count: mods.length
    });
}

var isWin = Process.platform === "windows";

// ============================================================================
// 3. File System Monitor
// ============================================================================

if (CONFIG.MONITOR_FILES) {
    if (isWin) {
        var createFileW = findExportCI("kernelbase.dll", "CreateFileW") ||
                          findExportCI("kernel32.dll", "CreateFileW");
        if (createFileW) {
            Interceptor.attach(createFileW, {
                onEnter: function (args) {
                    this.path = args[0].isNull() ? "" : args[0].readUtf16String();
                    this.access = "0x" + (args[1].toUInt32() >>> 0).toString(16);
                },
                onLeave: function (retval) {
                    if (this.path && !shouldIgnore(this.path)) {
                        emitEvent("filesystem", "CreateFileW", {
                            path: this.path,
                            access_mask: this.access,
                            handle: retval.toString()
                        }, this.context);
                    }
                }
            });
        }
    } else {
        ["open", "open64"].forEach(function (fn) {
            var ptr = findExportCI(null, fn);
            if (ptr) {
                Interceptor.attach(ptr, {
                    onEnter: function (args) {
                        this.path = args[0].isNull() ? "" : args[0].readUtf8String();
                        this.flags = args[1].toInt32();
                    },
                    onLeave: function (retval) {
                        if (this.path && !shouldIgnore(this.path)) {
                            emitEvent("filesystem", fn, {
                                path: this.path,
                                flags: this.flags,
                                fd: retval.toInt32()
                            }, this.context);
                        }
                    }
                });
            }
        });
    }
}

// ============================================================================
// 4. Windows Registry Monitor
// ============================================================================

if (CONFIG.MONITOR_REGISTRY && isWin) {
    var regOpenKeyExW = findExportCI("advapi32.dll", "RegOpenKeyExW") ||
                        findExportCI("kernelbase.dll", "RegOpenKeyExW");
    if (regOpenKeyExW) {
        Interceptor.attach(regOpenKeyExW, {
            onEnter: function (args) {
                this.subKey = args[1].isNull() ? "" : args[1].readUtf16String();
            },
            onLeave: function (retval) {
                if (this.subKey) {
                    emitEvent("registry", "RegOpenKeyExW", {
                        subkey: this.subKey,
                        status: retval.toInt32()
                    }, this.context);
                }
            }
        });
    }

    var regQueryValueExW = findExportCI("advapi32.dll", "RegQueryValueExW") ||
                           findExportCI("kernelbase.dll", "RegQueryValueExW");
    if (regQueryValueExW) {
        Interceptor.attach(regQueryValueExW, {
            onEnter: function (args) {
                this.valName = args[1].isNull() ? "<Default>" : args[1].readUtf16String();
            },
            onLeave: function (retval) {
                emitEvent("registry", "RegQueryValueExW", {
                    value_name: this.valName,
                    status: retval.toInt32()
                }, this.context);
            }
        });
    }
}

// ============================================================================
// 5. Child Process Execution Monitor
// ============================================================================

if (CONFIG.MONITOR_PROCESS_EXEC) {
    if (isWin) {
        var createProcW = findExportCI("kernelbase.dll", "CreateProcessW") ||
                          findExportCI("kernel32.dll", "CreateProcessW");
        if (createProcW) {
            Interceptor.attach(createProcW, {
                onEnter: function (args) {
                    var app = args[0].isNull() ? "" : args[0].readUtf16String();
                    var cmd = args[1].isNull() ? "" : args[1].readUtf16String();
                    emitEvent("process_exec", "CreateProcessW", {
                        application: app,
                        command_line: cmd
                    }, this.context);
                }
            });
        }
    } else {
        var execvePtr = findExportCI(null, "execve");
        if (execvePtr) {
            Interceptor.attach(execvePtr, {
                onEnter: function (args) {
                    var file = args[0].isNull() ? "" : args[0].readUtf8String();
                    emitEvent("process_exec", "execve", { executable: file }, this.context);
                }
            });
        }
    }
}

// ============================================================================
// 6. Dynamic Library (DLL / .so) Load Monitor
// ============================================================================

if (CONFIG.MONITOR_DLL_LOADS) {
    if (isWin) {
        var loadLibExW = findExportCI("kernelbase.dll", "LoadLibraryExW") ||
                         findExportCI("kernel32.dll", "LoadLibraryExW");
        if (loadLibExW) {
            Interceptor.attach(loadLibExW, {
                onEnter: function (args) {
                    this.lib = args[0].isNull() ? "" : args[0].readUtf16String();
                },
                onLeave: function (retval) {
                    if (this.lib && !shouldIgnore(this.lib)) {
                        emitEvent("library_load", "LoadLibraryExW", {
                            library: this.lib,
                            base: retval.toString()
                        }, this.context);
                    }
                }
            });
        }
    } else {
        var dlopenPtr = findExportCI(null, "dlopen");
        if (dlopenPtr) {
            Interceptor.attach(dlopenPtr, {
                onEnter: function (args) {
                    this.lib = args[0].isNull() ? "" : args[0].readUtf8String();
                },
                onLeave: function (retval) {
                    if (this.lib && !shouldIgnore(this.lib)) {
                        emitEvent("library_load", "dlopen", {
                            library: this.lib,
                            handle: retval.toString()
                        }, this.context);
                    }
                }
            });
        }
    }
}

// ============================================================================
// 7. Network, DNS, HTTP & TLS Monitor
// ============================================================================

if (CONFIG.MONITOR_NETWORK) {
    // 7a. DNS Resolution (getaddrinfo / GetAddrInfoW)
    var getAddrInfoW = isWin ? findExportCI("ws2_32.dll", "GetAddrInfoW") : null;
    if (getAddrInfoW) {
        Interceptor.attach(getAddrInfoW, {
            onEnter: function (args) {
                var host = args[0].isNull() ? "" : args[0].readUtf16String();
                if (host) emitEvent("network_dns", "GetAddrInfoW", { host: host }, this.context);
            }
        });
    }
    var getaddrinfo = findExportCI(isWin ? "ws2_32.dll" : null, "getaddrinfo");
    if (getaddrinfo) {
        Interceptor.attach(getaddrinfo, {
            onEnter: function (args) {
                var host = args[0].isNull() ? "" : args[0].readUtf8String();
                if (host) emitEvent("network_dns", "getaddrinfo", { host: host }, this.context);
            }
        });
    }

    // 7b. WinHTTP & WinINet
    if (isWin) {
        var winHttpConnect = findExportCI("winhttp.dll", "WinHttpConnect");
        if (winHttpConnect) {
            Interceptor.attach(winHttpConnect, {
                onEnter: function (args) {
                    emitEvent("network_http", "WinHttpConnect", {
                        host: args[1].isNull() ? "" : args[1].readUtf16String(),
                        port: args[2].toInt32() & 0xFFFF
                    }, this.context);
                }
            });
        }

        var winHttpOpenReq = findExportCI("winhttp.dll", "WinHttpOpenRequest");
        if (winHttpOpenReq) {
            Interceptor.attach(winHttpOpenReq, {
                onEnter: function (args) {
                    emitEvent("network_http", "WinHttpOpenRequest", {
                        method: args[1].isNull() ? "GET" : args[1].readUtf16String(),
                        path: args[2].isNull() ? "/" : args[2].readUtf16String()
                    }, this.context);
                }
            });
        }

        // Windows SChannel TLS (Plaintext before encryption)
        var encryptMsg = findExportCI("sspicli.dll", "EncryptMessage") ||
                         findExportCI("secur32.dll", "EncryptMessage");
        if (encryptMsg) {
            Interceptor.attach(encryptMsg, {
                onEnter: function (args) {
                    try {
                        var secDesc = args[1];
                        var cBuffers = secDesc.add(4).readU32();
                        var pBuffers = secDesc.add(8).readPointer();
                        var stride = Process.pointerSize === 8 ? 16 : 12;
                        for (var i = 0; i < cBuffers; i++) {
                            var entry = pBuffers.add(i * stride);
                            var cb = entry.readU32();
                            var bType = entry.add(4).readU32();
                            var pv = entry.add(8).readPointer();
                            if (bType === 1 && cb > 0) {
                                emitEvent("network_tls", "SChannel!EncryptMessage", {
                                    length: cb,
                                    preview: readSafeAscii(pv, cb)
                                }, this.context);
                            }
                        }
                    } catch (e) {}
                }
            });
        }
    }

    // 7c. OpenSSL / BoringSSL
    ["SSL_write", "SSL_read"].forEach(function (fn) {
        var ptr = findExportCI(null, fn);
        if (ptr) {
            Interceptor.attach(ptr, {
                onEnter: function (args) {
                    this.buf = args[1];
                },
                onLeave: function (retval) {
                    var n = retval.toInt32();
                    if (n > 0) {
                        emitEvent("network_tls", fn, {
                            direction: fn === "SSL_write" ? "send" : "recv",
                            length: n,
                            preview: readSafeAscii(this.buf, n)
                        }, this.context);
                    }
                }
            });
        }
    });

    // 7d. Raw Socket send / recv
    ["send", "recv"].forEach(function (fn) {
        var ptr = findExportCI(isWin ? "ws2_32.dll" : null, fn);
        if (ptr) {
            Interceptor.attach(ptr, {
                onEnter: function (args) {
                    this.fd = args[0].toInt32();
                    this.buf = args[1];
                    this.len = args[2].toInt32();
                },
                onLeave: function (retval) {
                    var bytes = retval.toInt32();
                    if (bytes > 0) {
                        emitEvent("network_socket", fn, {
                            socket: this.fd,
                            length: bytes,
                            preview: readSafeAscii(this.buf, bytes)
                        }, this.context);
                    }
                }
            });
        }
    });
}

// ============================================================================
// 8. Windows Cryptography Next Generation (BCrypt) Monitor
// ============================================================================

if (CONFIG.MONITOR_CRYPTO && isWin) {
    var bcryptEnc = findExportCI("bcrypt.dll", "BCryptEncrypt");
    if (bcryptEnc) {
        Interceptor.attach(bcryptEnc, {
            onEnter: function (args) {
                var inPtr = args[1];
                var inLen = args[2].toUInt32();
                if (inLen > 0 && !inPtr.isNull()) {
                    emitEvent("crypto", "BCryptEncrypt", {
                        input_length: inLen,
                        plaintext_preview: readSafeAscii(inPtr, inLen)
                    }, this.context);
                }
            }
        });
    }
}

emitEvent("system", "omni_monitor_ready", {
    files: CONFIG.MONITOR_FILES,
    registry: CONFIG.MONITOR_REGISTRY,
    exec: CONFIG.MONITOR_PROCESS_EXEC,
    dll: CONFIG.MONITOR_DLL_LOADS,
    network: CONFIG.MONITOR_NETWORK,
    crypto: CONFIG.MONITOR_CRYPTO
});
