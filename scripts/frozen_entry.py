"""Frozen executable: dispatch workers before importing GUI; guard spawn pools."""
import multiprocessing
multiprocessing.freeze_support()
import os
from pathlib import Path
import runpy
import sys

def configure_output():
    # GUI-subsystem executables have no console. Preserve redirected output
    # used by the installer, package checks and native worker invocations.
    if os.name == "nt" and (sys.stdout is None or sys.stderr is None):
        import ctypes
        from ctypes import wintypes
        import msvcrt

        kernel = ctypes.WinDLL("kernel32", use_last_error=True)
        kernel.GetStdHandle.argtypes = [wintypes.DWORD]
        kernel.GetStdHandle.restype = wintypes.HANDLE
        kernel.GetFileType.argtypes = [wintypes.HANDLE]
        kernel.GetFileType.restype = wintypes.DWORD
        for name, handle_id in (("stdout", -11), ("stderr", -12)):
            if getattr(sys, name) is not None:
                continue
            handle = kernel.GetStdHandle(handle_id)
            if handle and handle != ctypes.c_void_p(-1).value and kernel.GetFileType(handle):
                fd = msvcrt.open_osfhandle(handle, os.O_WRONLY | os.O_BINARY)
                stream = os.fdopen(fd, "w", encoding="utf-8", errors="replace", buffering=1)
            else:
                stream = open(os.devnull, "w", encoding="utf-8")
            setattr(sys, name, stream)
    for stream in (sys.stdout, sys.stderr):
        if stream is not None and hasattr(stream, "reconfigure"):
            stream.reconfigure(encoding="utf-8", errors="replace")



def main():
    from ucode.distribution import MODULES,user_root
    if sys.argv[1:2]==['--ucode-worker']:
        module=sys.argv[2]
        if module not in MODULES:raise ValueError('Unknown internal worker')
        sys.argv=[module]+sys.argv[3:];runpy.run_module(module,run_name='__main__',alter_sys=True);return 0
    root=user_root();root.mkdir(parents=True,exist_ok=True)
    os.chdir(root)
    if sys.argv[1:2]==['--check-updates']:
        from ucode.update_check import cli_main
        return cli_main()
    if sys.argv[1:2]==['--system-check']:
        from ucode.system_check import main as check
        return check(sys.argv[2:])
    if sys.argv[1:2]==['--smoke']:
        from ucode.distribution_smoke import main as smoke
        return smoke(root)
    if sys.argv[1:2]==['--version']:
        from ucode import __version__
        print(__version__);return 0
    from ucode.__main__ import main as app
    return app()

if __name__=='__main__':
    configure_output()
    try:raise SystemExit(main())
    except Exception as exc:
        import traceback
        from ucode.distribution import user_root
        root=user_root();root.mkdir(parents=True,exist_ok=True)
        (root/'startup-error.txt').write_text(traceback.format_exc(),encoding='utf-8')
        # A modal dialog can block headless CI and command-line users forever.
        # Show it only when the user explicitly started the graphical app.
        graphical=len(sys.argv)==1 or sys.argv[1] in ('gui','batch','gui-legacy','gui-browser')
        if os.name=='nt' and graphical:
            import ctypes
            ctypes.windll.user32.MessageBoxW(None,str(exc)+'\n'+str(root/'startup-error.txt'),'uCode',0x10)
        else:
            import traceback
            traceback.print_exc()
        raise
