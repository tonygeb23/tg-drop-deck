"""Build the standalone Windows release and zip it.

    python tools/build_release.py

Produces `dist/TG Drop Deck/`, an executable you can double-click with no
Python installed, and `dist/TG-Drop-Deck-<version>-windows.zip` ready to put
on the site.

The demo pack is copied in beside the executable rather than bundled inside it.
That is deliberate: a folder of sounds you can open, replace and add to is far
more useful than the same files sealed in a binary, and it is what makes the
"point it at your own sounds" instructions actually work.

Build somewhere short and outside Dropbox. PyInstaller writes thousands of
files and Dropbox will fight you for every one of them.
"""

from __future__ import annotations

import os
import shutil
import subprocess
import sys
import zipfile

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

from dropdeck import constants as C

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# The shared signing tool, a sibling folder and not part of this repo. Without
# it there is no signed build, and an unsigned one does not ship.
sys.path.insert(0, os.path.join(os.path.dirname(HERE), "TG Studios Release"))
import codesign  # noqa: E402

# Everything is built OUTSIDE Dropbox and only the finished artefacts are
# copied back. The docstring above always said to, but --distpath still pointed
# into the repo, and PyInstaller's --clean died on
# "cannot access the file because it is being used by another process" every
# time: Dropbox holds handles on the thousands of files it has just indexed.
BUILD_ROOT = os.path.join(os.environ.get("LOCALAPPDATA", HERE),
                          "TG Studios Build", "drop-deck")
WORK = os.path.join(BUILD_ROOT, "work")
DIST = os.path.join(BUILD_ROOT, "dist")
FINAL = os.path.join(HERE, "dist")
BUNDLE = os.path.join(DIST, C.APP_NAME)
ICON = os.path.join(HERE, "assets", "dropdeck.ico")

#: The face detection model, and where it has to land inside the bundle.
#: PyInstaller wants "source<os.pathsep>destination", and the destination is
#: the folder framing.model_path builds from sys._MEIPASS.
MODEL_DIR = os.path.join(HERE, "assets", "models")
MODEL_DATA = os.path.join(MODEL_DIR, C.FACE_MODEL_FILE) + os.pathsep     + os.path.join("assets", "models")

FONT_DIR = os.path.join(HERE, "assets", "fonts")
FONT_DATA = FONT_DIR + os.pathsep + "fonts"
INSTALLER_OUT = os.path.join(BUILD_ROOT, "installer")

ISCC_CANDIDATES = [
    os.path.join(os.environ.get("LOCALAPPDATA", ""), "Programs",
                 "Inno Setup 6", "ISCC.exe"),
    r"C:\Program Files (x86)\Inno Setup 6\ISCC.exe",
    r"C:\Program Files\Inno Setup 6\ISCC.exe",
]


def make_icon():
    """Regenerate assets/dropdeck.ico from dropdeck.appicon.

    Every build, so the .ico stamped into the exe and the installer can never
    drift from the mark the window and the About box draw at runtime.
    """
    import wx
    app = wx.App(redirect=False)          # noqa: F841  a colour needs one
    from dropdeck import appicon
    os.makedirs(os.path.dirname(ICON), exist_ok=True)
    appicon.write_ico(ICON)
    if not wx.Icon(ICON, wx.BITMAP_TYPE_ICO).IsOk():
        raise SystemExit("wrote %s but Windows will not load it" % ICON)
    print(f"  icon: {ICON}")


def find_iscc():
    for path in ISCC_CANDIDATES:
        if path and os.path.exists(path):
            return path
    raise SystemExit(
        "Could not find ISCC.exe (Inno Setup).\n"
        "Install it with:  winget install JRSoftware.InnoSetup")


def make_installer():
    """The installer is the update path.

    appupdate.py downloads and runs this; a zip is not something it can
    install. The zip stays as well, for anyone who would rather have a folder.
    """
    iscc = find_iscc()
    # Cleared first, and the result is chosen by its expected name rather than
    # by whatever listdir happens to return. Leaving old builds here meant a
    # version bump picked up the PREVIOUS installer - a silent way to publish
    # the wrong thing under the right version number.
    shutil.rmtree(INSTALLER_OUT, ignore_errors=True)
    os.makedirs(INSTALLER_OUT, exist_ok=True)
    run([iscc, *codesign.inno_flags(),
         "/DAppVersion=%s" % C.APP_VERSION,
         "/DSourceDir=%s" % BUNDLE,
         "/DOutputDir=%s" % INSTALLER_OUT,
         "/DIconFile=%s" % ICON,
         os.path.join(HERE, "tools", "dropdeck.iss")])
    expected = "TGDropDeck-%s-Setup.exe" % C.APP_VERSION
    path = os.path.join(INSTALLER_OUT, expected)
    if not os.path.exists(path):
        raise SystemExit(
            "Inno Setup did not produce %s. Found: %s"
            % (expected, os.listdir(INSTALLER_OUT)))
    codesign.check([path], need_ours=[path])
    return path


def run(command):
    print("  " + " ".join(command[:4]) + " ...")
    result = subprocess.run(command, cwd=HERE)
    if result.returncode != 0:
        raise SystemExit(f"failed: {' '.join(command)}")


def build_executable():
    command = [
        sys.executable, "-m", "PyInstaller",
        "--noconfirm", "--clean",
        "--name", C.APP_NAME,
        "--windowed",                     # no console window behind the app
        "--icon", ICON,
        "--distpath", DIST,
        "--workpath", WORK,
        "--specpath", WORK,
        # libsndfile, libsoxr and the screen reader bridges all ship binaries
        # that PyInstaller will not find by walking imports alone.
        "--collect-all", "soundfile",
        "--collect-all", "soxr",
        "--collect-all", "accessible_output2",
        "--collect-all", "sounddevice",
        # PyAV carries FFmpeg's DLLs in a folder of its own beside the
        # package, which PyInstaller finds only when told to collect the lot.
        # It is what plays an m4a; without it that whole family is refused.
        "--collect-all", "av",
        # Mozilla's root authorities, which every secure connection trusts
        # alongside the Windows store (rtmpcheck.tls_context): without the
        # file, a machine whose store has not fetched YouTube's root yet is
        # refused at Ctrl+B. The hook would collect it anyway; this says so,
        # and the selftest fails a build without it.
        "--collect-data", "certifi",
        "--collect-all", "mutagen",
        # The voice processing: JUCE DSP and the VST3 host, both
        # native code beside the package. Without it a built copy has
        # no compressor, no gate and no plugins, and the microphone
        # goes out raw with nothing to say why.
        "--collect-all", "pedalboard",
        # OpenCV, for telling a presenter what the camera can see. Native
        # code beside the package, the same as the rest of these. Without it
        # the framing announcements turn themselves off and say why, so a
        # build that misses this LOOKS fine and quietly loses a feature.
        "--collect-all", "cv2",
        # Pillow, for text on the picture. Its native _imagingft is
        # what carries FreeType, so a bundle that misses it renders
        # nothing and says nothing about why.
        "--collect-all", "PIL",
        # The face detection model, at the path framing.model_path expects.
        # It is inside the bundle rather than beside it, unlike the demo
        # pack: nobody has any reason to replace it.
        "--add-data", MODEL_DATA,
        # The two faces, inside the bundle at "fonts", which is where
        # overlay._font_dir looks. Bundled rather than taken from
        # Windows so a card looks the same everywhere, and because
        # the digits have to be tabular or the clock jitters.
        "--add-data", FONT_DATA,
        # Only the tools need these. Leaving them out saves about 60 MB.
        # PIL WAS ON THIS LIST AND CAME OFF IT IN 3.5.0. It was a tools-only
        # dependency until the overlay arrived, and an --exclude-module beats
        # a --collect-all, so the first 3.5.0 build shipped every Pillow .py
        # file and NOT ONE of its native modules. Nothing raised: Pillow
        # imports, the text renderer quietly answers None, the card falls
        # back to its blocky font and the overlay draws nothing at all. The
        # selftest now opens a font and draws, so this cannot happen quietly
        # again.
        "--exclude-module", "scipy",
        "--exclude-module", "matplotlib",
        "--exclude-module", "pytest",
        "main.py",
    ]
    run(command)


#: OpenCV ships its own copy of FFmpeg for cv2.VideoCapture. This app never
#: opens a video with OpenCV: PyAV is the decoder, for files and for the
#: camera, and framing.py asks OpenCV for exactly four things, none of which
#: touch video I/O. So these are fifty six megabytes of a SECOND FFmpeg that
#: nothing calls.
#:
#: It is worth the trouble because of the size the download had reached.
#: Portable copies check their update against a size limit that shipped in
#: the version they are RUNNING, and 3.3.x carries a 120 MB one. A zip above
#: that could not update itself, and the fix cannot reach somebody who has
#: not had it yet.
# AVIF is 7.8 MB of Pillow and nothing here reads or writes one.
UNUSED_IN_BUNDLE = ("opencv_videoio_ffmpeg", "_avif")


def strip_unused():
    """Remove things collected by --collect-all that nothing here calls."""
    removed = 0
    root = os.path.join(BUNDLE, "_internal")
    for folder, _dirs, files in os.walk(root):
        for name in files:
            if any(name.startswith(prefix) for prefix in UNUSED_IN_BUNDLE):
                path = os.path.join(folder, name)
                size = os.path.getsize(path)
                os.remove(path)
                removed += size
                print(f"  dropped {name} ({size / 1048576:.1f} MB)")
    if removed:
        print(f"  {removed / 1048576:.1f} MB of unused FFmpeg removed")


def copy_payload():
    """Everything that sits beside the executable."""
    for folder in ("demo",):
        source = os.path.join(HERE, folder)
        target = os.path.join(BUNDLE, folder)
        if os.path.isdir(target):
            shutil.rmtree(target)
        shutil.copytree(source, target)
        print(f"  copied {folder}/")

    for name, target in (("LICENSE", "LICENSE.txt"),
                         ("GETTING-STARTED.txt", "GETTING-STARTED.txt")):
        source = os.path.join(HERE, name)
        if os.path.exists(source):
            shutil.copy2(source, os.path.join(BUNDLE, target))
            print(f"  copied {target}")


def make_zip():
    name = f"TG-Drop-Deck-{C.APP_VERSION}-windows.zip"
    path = os.path.join(DIST, name)
    if os.path.exists(path):
        os.remove(path)
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED, compresslevel=6) as archive:
        for root, _dirs, files in os.walk(BUNDLE):
            for filename in files:
                full = os.path.join(root, filename)
                # Everything lives under one folder inside the zip, so
                # unzipping never scatters files across someone's Downloads.
                inside = os.path.join(C.APP_NAME,
                                      os.path.relpath(full, BUNDLE))
                archive.write(full, inside)
    return path


def main():
    print(f"Building {C.APP_NAME} {C.APP_VERSION}")
    print("Drawing the icon")
    make_icon()
    build_executable()
    strip_unused()
    print("Copying the demo pack and the guide")
    copy_payload()
    print("Signing the program")
    codesign.sign([BUNDLE])
    print("Zipping")
    path = make_zip()
    print("Inno Setup")
    installer = make_installer()

    print("Copying the finished artefacts back")
    os.makedirs(os.path.join(FINAL, "installer"), exist_ok=True)
    final_zip = os.path.join(FINAL, os.path.basename(path))
    final_setup = os.path.join(FINAL, "installer", os.path.basename(installer))
    shutil.copy2(path, final_zip)
    shutil.copy2(installer, final_setup)

    size = os.path.getsize(path) / 1024 / 1024
    folder = sum(os.path.getsize(os.path.join(r, f))
                 for r, _d, fs in os.walk(BUNDLE) for f in fs) / 1024 / 1024
    print(f"\n  folder: {BUNDLE}  ({folder:.1f} MB)")
    print(f"  zip:    {final_zip}  ({size:.1f} MB)")
    print(f"  setup:  {final_setup}  "
          f"({os.path.getsize(final_setup) / 1024 / 1024:.1f} MB)")
    print("\nTest it before you upload:")
    print(f'  "{os.path.join(BUNDLE, C.APP_NAME + ".exe")}"')
    return 0


if __name__ == "__main__":
    sys.exit(main())
