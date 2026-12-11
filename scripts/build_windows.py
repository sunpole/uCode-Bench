"""Build and verify a local Windows x64 release. Writes only to the chosen build tree."""
import argparse
from email.parser import BytesParser
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import struct
import subprocess
import sys
import zipfile


ROOT = Path(__file__).resolve().parents[1]
VERSION_FILE = ROOT / "ucode" / "VERSION"


def run(*args, **kwargs):
    return subprocess.run(list(map(str, args)), cwd=ROOT, check=True, **kwargs)


def output(*args, env):
    return run(*args, env=env, capture_output=True, encoding="utf-8", timeout=120).stdout.strip()


def resource_version(path, version):
    numbers = (*map(int, version.split(".")), 0)
    path.write_text(f"""VSVersionInfo(
    ffi=FixedFileInfo(filevers={numbers}, prodvers={numbers}, mask=0x3f,
        flags=0x0, OS=0x40004, fileType=0x1, subtype=0x0, date=(0, 0)),
    kids=[StringFileInfo([StringTable('040904b0', [
        StringStruct('FileDescription', 'uCode'),
        StringStruct('FileVersion', '{version}'),
        StringStruct('InternalName', 'uCode'),
        StringStruct('OriginalFilename', 'uCode.exe'),
        StringStruct('ProductName', 'uCode'),
        StringStruct('ProductVersion', '{version}')
    ])]), VarFileInfo([VarStruct('Translation', [1033, 1200])])]
)
""", encoding="utf-8")


def verify_gui_subsystem(path):
    with path.open("rb") as binary:
        binary.seek(0x3C)
        pe_offset = struct.unpack("<I", binary.read(4))[0]
        binary.seek(pe_offset + 24 + 68)
        subsystem = struct.unpack("<H", binary.read(2))[0]
    if subsystem != 2:
        raise RuntimeError("uCode.exe must use the Windows GUI subsystem")


def build(target, tag):
    from ucode import __version__

    version = VERSION_FILE.read_text(encoding="ascii").strip()
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version) or __version__ != version or tag != f"v{version}":
        raise ValueError(f"Version mismatch between {VERSION_FILE}, Python and tag {tag}")
    target.mkdir(parents=True, exist_ok=False)
    for name in ("tmp", "smoke-data", "dotnet", "wheel", "metadata"):
        (target / name).mkdir()
    env = os.environ.copy()
    for name, folder in {
        "TEMP": "tmp", "TMP": "tmp", "UCODE_DATA_HOME": "smoke-data",
        "DOTNET_CLI_HOME": "dotnet", "NUGET_PACKAGES": "nuget-packages",
        "NUGET_HTTP_CACHE_PATH": "nuget-cache",
    }.items():
        env[name] = str(target / folder)
    env.update(DOTNET_CLI_TELEMETRY_OPTOUT="1", DOTNET_NOLOGO="1", PYTHONUTF8="1", PYTHONDONTWRITEBYTECODE="1")
    commit = output("git", "rev-parse", "HEAD", env=env)
    if output("git", "status", "--porcelain", "--untracked-files=no", env=env):
        raise RuntimeError("Commit tracked release changes before building")

    # Check installed Python package metadata independently of the source import.
    run(sys.executable, "-m", "build", "--no-isolation", "--wheel", "--outdir", target / "wheel", env=env)
    wheel, = (target / "wheel").glob("*.whl")
    with zipfile.ZipFile(wheel) as archive:
        metadata, = [name for name in archive.namelist() if name.endswith(".dist-info/METADATA")]
        wheel_version = BytesParser().parsebytes(archive.read(metadata))["Version"]
        bundled_version = archive.read("ucode/VERSION").decode("ascii").strip()
    if (wheel_version, bundled_version) != (version, version):
        raise RuntimeError("Wheel metadata and packaged VERSION do not agree")

    identity = target / "metadata" / "build-info.json"
    identity.write_text(json.dumps({"channel": "stable", "commit": commit}), encoding="utf-8")
    metadata_file = target / "metadata" / "windows-version.txt"
    resource_version(metadata_file, version)
    run(sys.executable, "-m", "PyInstaller", "--noconfirm", "--clean", "--onedir",
        "--windowed", "--name", "uCode", "--icon", ROOT / "ucode/assets/ubrand.ico",
        "--version-file", metadata_file, "--distpath", target / "dist", "--workpath", target / "work",
        "--specpath", target / "metadata", "--paths", ROOT, "--collect-all", "ucode", "--collect-all", "webview",
        "--collect-all", "reportlab", "--collect-all", "pypdf", "--hidden-import", "ucode.distribution_smoke",
        "--add-data", f"{identity}:ucode/assets", ROOT / "scripts/frozen_entry.py", env=env)

    app = target / "dist/uCode"
    exe = app / "uCode.exe"
    verify_gui_subsystem(exe)
    run("dotnet", "publish", ROOT / "updater/uCode.Updater.csproj", "-c", "Release", "-r", "win-x64",
        "--self-contained", "true", "-p:PublishSingleFile=true", "-p:PublishTrimmed=false",
        "-p:DebugType=None", "-p:DebugSymbols=false", "--artifacts-path", target / "dotnet-build",
        "-o", target / "native", env=env)
    updater = app / "uCode.Updater.exe"
    shutil.copyfile(target / "native/uCode.Updater.exe", updater)
    if output(exe, "--version", env=env) != version or output(updater, "--version", env=env) != f"uCode.Updater {version}":
        raise RuntimeError("Packaged executable or updater reports a different version")
    run(updater, "--self-test", env=env)
    report = json.loads(output(exe, "--smoke", env=env))
    if (report["version"], report["status"], report["pages"], report["quality_status"]) != (version, "PASS", 2, "LIMITED"):
        raise RuntimeError(f"Unexpected packaged PDF result: {report}")

    release = target / "release"
    release.mkdir()
    payload = Path(shutil.make_archive(str(release / f"uCode-{version}-windows-x64"), "zip", app.parent, app.name))
    with payload.open("rb") as stream:
        digest = hashlib.file_digest(stream, "sha256").hexdigest()
    (release / "SHA256SUMS.txt").write_text(f"{digest}  {payload.name}\n", encoding="ascii", newline="\n")
    (release / "verification.json").write_text(json.dumps({
        "version": version, "tag": tag, "commit": commit, "archive_sha256": digest, "pdf_smoke": report,
    }, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    print(f"{tag}: {payload}")


if __name__ == "__main__":
    if sys.platform != "win32" or struct.calcsize("P") != 8 or os.environ.get("PROCESSOR_ARCHITECTURE") != "AMD64":
        raise SystemExit("A Windows x64 build environment is required")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--tag", required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    sys.path.insert(0, str(ROOT))
    build(args.output.resolve(), args.tag)
