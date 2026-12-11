"""Fast dependency probe for the Windows source launcher."""
import importlib
import importlib.metadata
import json
import os
import re
import sys
import sysconfig


def version_tuple(text):
    if not re.fullmatch(r"\d+(?:\.\d+){0,3}", text):
        raise ValueError(f"{text}: expected a stable numeric version")
    parts = tuple(map(int, text.split(".")))
    return parts + (0,) * (4 - len(parts))


def check_package(name, module, minimum, upper):
    version = importlib.metadata.version(name)
    if not version_tuple(minimum) <= version_tuple(version) < version_tuple(upper):
        raise ValueError(f"{version}: need >= {minimum}, < {upper}")
    importlib.import_module(module)
    return version


def inspect(mode):
    versions, missing = {}, {}

    def record(name, check):
        try:
            versions[name] = check()
        except Exception as error:
            missing[name] = str(error)

    def check_tk():
        import tkinter
        tcl = tkinter.Tcl()
        tk_script = os.path.join(tcl.eval("info library"), "..", f"tk{tkinter.TkVersion}", "tk.tcl")
        if not (os.path.isfile(tk_script) or os.path.isfile(os.path.join(os.getenv("TK_LIBRARY", ""), "tk.tcl"))):
            if tkinter.TkVersion < 9:
                raise RuntimeError("tk.tcl unavailable")
            # Tcl/Tk 9 on Windows may load its library from a built-in zip.
        return tcl.eval("info patchlevel")

    def check_webview():
        importlib.import_module("webview.platforms.edgechromium")
        from Microsoft.Web.WebView2.Core import CoreWebView2Environment
        folder = os.getenv("WEBVIEW2_BROWSER_EXECUTABLE_FOLDER") or None
        version = str(CoreWebView2Environment.GetAvailableBrowserVersionString(folder)).split()[0]
        if version_tuple(version) < version_tuple("86.0.622.0"):
            raise RuntimeError(f"WebView2 {version}: need >= 86.0.622.0")
        return version

    python_version = ".".join(map(str, sys.version_info[:3]))
    versions["Python"] = python_version
    if sys.version_info < (3, 10) or sys.version_info.releaselevel != "final":
        missing["Python"] = "Python >= 3.10 (stable)"
    if mode in {"gui", "gui-browser", "gui-legacy", "batch"}:
        record("Tcl/Tk", check_tk)
    usable_python = not missing
    for name, module, minimum, upper in (
        ("reportlab", "reportlab.pdfgen.canvas", "4.4.9", "5"),
        ("pypdf", "pypdf", "6.10", "7"),
        ("Pillow", "PIL.Image", "11", "14"),
    ):
        record(name, lambda: check_package(name, module, minimum, upper))
    if mode == "gui":
        record("pywebview", lambda: check_package("pywebview", "webview", "6", "7"))
        if "pywebview" not in missing:
            record("WebView2", check_webview)
    return {
        "versions": versions,
        "missing": missing,
        "usable_python": usable_python,
        "platform": sysconfig.get_platform(),
        "tag": f"cp{sys.version_info.major}{sys.version_info.minor}",
        "free_threaded": bool(sysconfig.get_config_var("Py_GIL_DISABLED")),
    }


if __name__ == "__main__":
    print(json.dumps(inspect(sys.argv[1])))
