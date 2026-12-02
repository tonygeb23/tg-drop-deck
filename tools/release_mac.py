#!/usr/bin/env python3
"""Build, sign and publish the Mac copy, so installed Macs see a release.

    python tools/release_mac.py build     # build the app, run its self test, zip it
    python tools/release_mac.py stage     # build, then sign the manifest, upload nothing
    python tools/release_mac.py rehearse  # run the built app's own verifier on the staged manifest
    python tools/release_mac.py publish   # stage, rehearse, then upload the zip and the manifest
    python tools/release_mac.py verify    # behave like a Mac client against the live feed
    python tools/release_mac.py feeds     # both platforms' live feeds: signature, version, downloads

The same shape and the same update key as release_app.py, on purpose: one
update mechanism across every TG Studios app. Only the feed differs,
drop-deck-mac.json beside drop-deck-app.json, because a Mac cannot run the
Windows installer and the two builds may not always ship on the same day.

Two things are different from the Windows release and both are deliberate:

- **The self test runs against the built bundle before anything is zipped.**
  The Mac checks live inside the app (--selftest) rather than in tests/, and a
  release that has not run them is a release nobody tested.
- **The rehearsal uses the app's own verifier.** `TGDropDeck --verify-manifest`
  runs the staged envelope through the exact code an installed Mac will, with
  the key baked into that binary. Signing with a key the app does not carry is
  the failure that produces a silent outage, and only the app can prove it is
  not happening.

This must run on a machine with the update signing key, which is the Windows
box (PRIVATE_KEY_PATH). `build` on its own needs only a Mac with
Xcode; the zip it makes can be signed anywhere the key is.
"""
import hashlib
import json
import os
import plistlib
import re
import subprocess
import sys

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# Standalone on purpose. dropdeck/ imports numpy and wx, and a Mac has neither
# and should not need them to cut a Mac release. Facts are read out of the
# source as text so they cannot drift from what the apps carry.
#
# The VERSION comes from mac/Sources/Constants.swift, never from
# dropdeck/constants.py. Cutting a Mac release used to bump the version in the
# Windows app's own constants file, which left the Windows build claiming a
# version no Windows installer had ever carried; because that number was
# HIGHER than the live Windows manifest, the Windows updater answered "you
# have the newest one" and could never offer a fix again. The two apps mirror
# one another in FEATURES. They do not share a version number, and Mac work
# does not write to Windows files.


def _constant(path, name):
    text = open(path, encoding="utf-8").read()
    found = re.search(r'^%s\s*=\s*"([^"]+)"' % re.escape(name), text, re.M)
    if not found:
        raise SystemExit("Could not read %s from %s" % (name, path))
    return found.group(1)


def _swift_constant(path, name):
    text = open(path, encoding="utf-8").read()
    found = re.search(r'^\s*static let %s\s*=\s*"([^"]+)"' % re.escape(name),
                      text, re.M)
    if not found:
        raise SystemExit("Could not read %s from %s" % (name, path))
    return found.group(1)


APP_NAME = _constant(os.path.join(HERE, "dropdeck", "constants.py"), "APP_NAME")
APP_VERSION = _swift_constant(os.path.join(HERE, "mac", "Sources", "Constants.swift"),
                              "appVersion")
PUBLIC_KEY_B64 = _constant(os.path.join(HERE, "dropdeck", "appupdate.py"), "PUBLIC_KEY_B64")

#: The shared TG Studios update key, on the Windows machine, and the Mac's own,
#: made on the Mac that cuts Mac releases. The Mac app trusts both, so either
#: signs a Mac manifest; the Windows app trusts only the first.
PRIVATE_KEY_PATH = os.path.join(os.path.expanduser("~"), ".tgstudios", "update-private-key.pem")
MAC_PRIVATE_KEY_PATH = os.path.join(os.path.expanduser("~"), ".tgstudios", "update-private-key-mac.pem")
WINDOWS_MANIFEST_URL = "https://tgstudios.app/updates/drop-deck-app.json"
def _default_server():
    """Where the release is uploaded.

    The ssh alias FIRST, when this machine has one. `tony@server.tonygebhard.me`
    resolves to the same machine and offers the same host key, but no identity
    file is configured for that name on this Mac, so scp gets as far as
    "Permission denied" only after the build, the notarization and the rehearsal
    have all succeeded, which is the worst possible moment to find out. The
    alias in ~/.ssh/config carries the key, and the site's deploy.py uses it too.
    """
    config = os.path.join(os.path.expanduser("~"), ".ssh", "config")
    try:
        with open(config, encoding="utf-8") as fh:
            for line in fh:
                if line.strip().lower().split()[:2] == ["host", "tonyserver"]:
                    return "tonyserver"
    except OSError:
        pass
    return "tony@server.tonygebhard.me"


SERVER = os.environ.get("RELEASE_SERVER") or _default_server()
REMOTE_DOWNLOADS = "/home/tony/tgstudios/downloads"
REMOTE_UPDATES = "/home/tony/tgstudios/updates"
DOWNLOAD_BASE = "https://tgstudios.app/downloads"
OUT_DIR = os.path.join(HERE, "dist", "manifests")


def canonical(obj):
    """The exact bytes that get signed. Client and server must agree exactly,
    and the Mac app's AppUpdate.canonical rebuilds these same bytes."""
    return json.dumps(obj, sort_keys=True, separators=(",", ":")).encode("utf-8")


def trusted_keys():
    """The public keys baked into the Mac app, read out of its source, with the
    one check that matters: the first must be the key the Windows app carries,
    or the two copies have drifted."""
    swift = open(os.path.join(HERE, "mac", "Sources", "AppUpdate.swift"), encoding="utf-8").read()
    found = re.findall(r'static let (?:publicKeyB64|macPublicKeyB64) = "([^"]+)"', swift)
    if len(found) != 2:
        raise SystemExit("Could not read the two trusted keys from mac/Sources/AppUpdate.swift")
    if found[0] != PUBLIC_KEY_B64:
        raise SystemExit("The Mac app's first trusted key is not the Windows app's key. "
                         "mac/Sources/AppUpdate.swift and dropdeck/appupdate.py have drifted.")
    return found


def signing_key_path():
    for path in (MAC_PRIVATE_KEY_PATH, PRIVATE_KEY_PATH):
        if os.path.exists(path):
            return path
    raise SystemExit("No update signing key. The Mac key belongs at %s and the shared "
                     "Windows key at %s." % (MAC_PRIVATE_KEY_PATH, PRIVATE_KEY_PATH))


def sign(payload):
    import base64
    from cryptography.hazmat.primitives import serialization
    path = signing_key_path()
    with open(path, "rb") as fh:
        private = serialization.load_pem_private_key(fh.read(), password=None)
    public = base64.b64encode(private.public_key().public_bytes(
        serialization.Encoding.Raw, serialization.PublicFormat.Raw)).decode("ascii")
    if public not in trusted_keys():
        raise SystemExit("The key at %s is not one the Mac app trusts. A manifest signed with it "
                         "would be rejected by every installed copy." % path)
    return base64.b64encode(private.sign(payload)).decode("ascii")


def verify(payload, signature_b64, keys=None):
    import base64
    from cryptography.exceptions import InvalidSignature
    from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey
    for key_b64 in (keys or trusted_keys()):
        key = Ed25519PublicKey.from_public_bytes(base64.b64decode(key_b64))
        try:
            key.verify(base64.b64decode(signature_b64), payload)
            return True
        except InvalidSignature:
            continue
    return False


MAC_DIR = os.path.join(HERE, "mac")
BUILD_ROOT = os.path.join(os.path.expanduser("~"), "Library", "Application Support",
                          "TG Studios Build", "drop-deck-mac")
APP = os.path.join(BUILD_ROOT, "TG Drop Deck.app")
BINARY = os.path.join(APP, "Contents", "MacOS", "TGDropDeck")
DIST = os.path.join(HERE, "dist")
MANIFEST_NAME = "drop-deck-mac.json"
MANIFEST_URL = "https://tgstudios.app/updates/" + MANIFEST_NAME
MIN_MACOS = "14.0"
#: The notarytool keychain profile, made once with
#: xcrun notarytool store-credentials TGStudios --apple-id ... --team-id ... --password ...
NOTARY_PROFILE = os.environ.get("NOTARY_PROFILE", "TGStudios")

#: What the Mac release adds, shown in the update prompt. A version with no
#: note here is refused, the same rule the Windows publisher enforces.
MAC_NOTES = {
    "4.0.1": 'Level with Windows 4.0.1, and two holes closed. A board file can no longer send your stream key to a server of its own: YouTube and Facebook always go to their own address, every other key only to the server it was saved for, and you may need to type a Restream or custom key once. Who is listening no longer sends your Icecast password to the address a board names. New: On air sound, a page of its own in Preferences that evens out what your listeners get and keeps it under a ceiling, with a quick compare on Option+Shift+P; it is off on the board you have until you turn it on. Match the loudness of songs and sounds, Duck further while I am talking, Both, the side with a voice on it for one microphone on a two input interface, and Add songs to the end on Option+Shift+A. Put the microphone on the air is now Send my microphone, on the Microphone page. Opening a board brings its sound cards and sources with it and is refused while you are on air, Command S on a new board asks where to keep it, Delete takes two presses on the track on air, and when the Mac is busy the stream sends fewer pictures rather than lose any sound.',
    "3.10.0": 'A new board never takes another board\'s file. If you use File, New board, install this one: a board saved with Command S could come back empty, because the new board kept the old one\'s file and wrote eighty empty slots over it. Now the board you had is saved first and keeps its file, and a new board, the demo pack or an imported bank gets a file of its own that is not written until you put something in it. A board made on Windows now relinks on the Mac, a board looks for its missing sounds beside itself when it opens, sounds kept in the board\'s folder are saved relative to it so the board opens on any computer, and File, Export board with its sounds writes one folder you can take anywhere. Recording now says Recording started and Recording stopped first, and Option+Shift+R pauses and carries on into the same file. Also: songs whose name and contents disagree play, a sound that will not play says why, Preferences, Recording has a Browse button, and a board that is all running order opens on the running order.',
    "3.8.4": 'Level with Windows 3.8.4. Check my stream key, on the Video streaming page, asks YouTube or Facebook whether your key is right and repeats their answer in about a second; it stops the moment they answer, so no sound or picture is ever sent, nothing goes on the air and nothing is posted. Command+B goes live on your video platform and Option+Shift+B on your radio station, one toggle each, and a Channel name box means your radio station is no longer printed as the name of your YouTube channel. Going live only says what is true: the reason it will not go is the first thing you hear, a key the platform refuses stops the broadcast whenever it happens, a stream nothing is reaching says so and stops, and Command+Shift+B says when nothing has left the Mac. The picture belongs to the app now, one camera and one screen capture shared by the stream, the recording and the shot check, and a recording keeps more of what the camera saw. The camera could never have worked before: the app was missing the permission macOS needs before it will even ask, so Drop Deck never appeared under Camera in System Settings. It does now. Option+Shift+M opens the microphone as well as Command+M, and a microphone that will not open, or opens and sends nothing, says why. Drop Deck reopens the board you last had open, never saves over a board changed on disk, and copies aside a board it cannot read instead of replacing it with the demo. Also: Test the cable on the send window, captured programs that come back by themselves when reopened, a choice of Title by Artist or Artist - Title for track titles, running order rows that no longer all say Ticked to play, an error log, and a check with every build that reads all 422 controls the way VoiceOver does and refuses one with no spoken name.',
    "3.8.0": 'Everything the Windows copy gained between 3.6.0 and 3.7.1, and one thing it has not got: a virtual audio cable of Drop Deck\'s own. On air, Drop Deck Audio installs it, and after that it is in every program\'s microphone list under that name, with the send already pointed at it. TeamTalk, Zoom, Skype or OBS take Drop Deck Audio as their microphone and they get the whole show. Option+Shift+O sends it: pads, beds, running order, your microphone with its processing and every source you are catching, whether or not you are on air. It can leave one source out, so sending to a program you are also capturing does not hand that program its own audio back and fill the call with echo. Command+Shift+H puts the send in your own headphones, Command+Shift+O says whether it is arriving cleanly, and Command+Shift+W reads out where every single thing is going in one go. Command+Shift+R records the picture and the sound together into one MP4, off air as well as on, with the sound as the master clock. Both recording keys now write a .cue track list beside the recording for Mixcloud, and both say what is really in the file when they start. Command+Shift+C shows what is coming up from the ticked items in the running order. A source can be held back in milliseconds to line a capture card up with the others. And three faults went with it: Hear yourself through was saved and read by nothing, so monitoring always came out of the main card; opening a board threw away every video setting it had just loaded, so you kept the previous board\'s picture and destination; and F1 was eight keys behind, missing everything the video work added. Proved with a real send into the real cable, recorded off the far end: no gaps, a 1 kHz tone back at 1000.0 Hz at both 44100 and 48000, and silence when nothing is playing.',
    "3.5.28": 'Two things a source could still get away with. A source set to capture a program that is not running now says so before you go live. From macOS 26 the capture for a program can be made before that program starts, and waits for it, which is the right behaviour and also a brand new way for a source to pass every check and send nothing at all: the capture is fine, the program simply is not there. And the channel popup no longer sits dimmed on both channels mixed together for a captured program. Dimmed does not read as does not apply to somebody hearing it aloud, it reads as the setting in force, and it is the opposite of what happens: a program is always kept in stereo. It says stereo now, and the choice a source has as a device is left untouched underneath so switching back brings the real one straight back.',
    "3.5.27": "A captured program goes out in stereo. It was going out in mono, all of it, and the panel would not let you change that because the channel popup is switched off for a program. The board's channel setting is meant for a device, where a microphone on one leg of a stereo interface has to be mixed or picked, and its default is both channels mixed together. That was being applied to captured programs as well, so a stereo mix arrived flat. The tap is already a stereo mixdown of the program's own output, so there is nothing to choose and nothing to fold: it is kept as it is, which is also what Windows does. A capture with more than two channels is now read frame by frame rather than as if it were stereo. Help, Check my audio sources says whether each source is really in stereo, which a level meter cannot show you. Reported by Tony: Logic Pro arrived on YouTube in mono.",
    "3.5.26": "Your stream key is remembered again. It was filed under your radio station's name, which is the wrong name for it: that can be changed, and loading a saved setup could clear it, and when it was cleared the key was still sitting in the keychain with nothing able to find it. It looked exactly like the app forgetting the key, and the only way back on air was to fetch a fresh one from the platform. Every single time. It is now filed under the platform, so YouTube and Facebook each keep their own and neither can overwrite the other, and a key left under an old station name is carried across the first time it is needed. It is never guessed at: a key the board does not name is left alone, because a guess that moves a key is a guess that can lose one. Reported by Tony, who had to fetch a new key from YouTube before every broadcast.",
    "3.5.25": 'Your extra audio sources really go on the air now. **They never could.** A source set to capture a program was created, reported itself running, showed no error and sent silence, so a broadcast with your screen reader or Logic in it went out with only the microphone and nothing anywhere said so. Core Audio was being asked for the capture in a way it refuses without saying: it answered success and handed back nothing. It is now asked the way that works, measured on the machine rather than guessed at, and both are proven on the air, VoiceOver at minus 25 decibels and Logic Pro at minus 12. Three more faults of the same family went with it. Adding a second source no longer inherits the program the one above it uses, which is how one source ended up pointing at the wrong program: there is a not chosen entry now, and a program a board names is kept in the list even when it is not running, so opening the panel can never throw that choice away. A source whose interface is unplugged says so instead of quietly capturing the built in microphone, which is what Windows has always done. Two copies of Drop Deck no longer stop each other capturing the same program. On top of that, sources that will not open are now said out loud when the app opens and again before you go live rather than being noticed by nobody, one that is not ready is retried every few seconds so a program you start after going on air comes on by itself, and Help now has Check my audio sources, which listens for six seconds and tells you in words whether each one is really putting sound out. It is safe to run mid show. Reported by Tony, who added VoiceOver and Logic and heard neither.',
    "3.5.24": ("It has stopped telling you the picture has frozen when it has "
               "not. The check that notices a dead picture compares each "
               "frame with the last, which is right for a camera and wrong "
               "for a desktop: identical frames from a screen mean nobody has "
               "moved the mouse. Measured on Tony's own setup, his screen "
               "with the camera in the corner, the average difference between "
               "frames was 0.000 and every sample read as frozen. A screen is "
               "no longer judged by its pixels; a capture that has really "
               "stopped is still noticed by the capture going quiet. The "
               "camera keeps a watcher of its own, because on a shared screen "
               "it is a sixteenth of the picture, and it now says the camera "
               "has frozen rather than the picture. Black is still reported "
               "from any source. Reported by Tony, on the air."),
    "3.5.23": ("Going live to YouTube works, and it could not before: it sat "
               "saying connecting for ever. Two faults, both found by pointing "
               "the app at the real ingest instead of at the test server. RTMP "
               "cuts a message into 128 byte chunks with a header byte in "
               "front of every piece after the first, so YouTube's "
               "NetConnection.Connect.Success arrives in two halves and the "
               "app was looking for it whole. And YouTube never says the "
               "stream has started at all, so waiting for that was waiting for "
               "ever; Restream does send it, which is why that one would have "
               "worked. The chunks are reassembled properly now and publish is "
               "followed by sending rather than by waiting. A new check, "
               "mac/tools/check_ingests.py, reaches all three platforms with a "
               "fake key and proves they answer. Reported by Tony."),
    "3.5.22": ("Drop Deck now asks for the permissions it needs, which it "
               "never did. An app does not appear in System Settings under "
               "Camera, or under Screen and System Audio Recording, until it "
               "has ASKED, and this one only ever looked: it read whether it "
               "was allowed, which prompts nobody and registers nothing. So "
               "the prompt never came and there was nothing in the list to "
               "switch on. It now asks when you first choose a camera or your "
               "screen, asks at launch when your board is set up to need one, "
               "and Help, What Drop Deck is allowed to do lists all three with "
               "their state and asks for any of them. It also stops believing "
               "the system call that says the screen may be captured while "
               "every captured pixel is black: one blank capture and it says "
               "so and puts itself in the list. Reported by Tony."),
    "3.5.21": ("You can paste again, and you could not paste at all before "
               "this: not a stream key, not a station name, not a password, "
               "not a track title. The app had no Edit menu, and on a Mac "
               "that menu is what supplies Command V, Command C, Command X, "
               "Command A and Command Z. A text field implements paste and "
               "waits to be sent it, and the only thing that sends it is a "
               "menu item carrying that key, so with no Edit menu there was "
               "nothing anywhere to send it. Command V was wired straight to "
               "Paste songs from the clipboard instead. There is a proper "
               "Edit menu now and every item goes to whatever has the focus. "
               "Pasting songs still answers to Command V when the running "
               "order has the focus. Reported by Tony, minutes after 3.5.2."),
    "3.5.2": ("Video. The Mac copy now goes out on YouTube, Facebook, Restream "
              "or any RTMP server, with everything Windows gained between 3.4.0 "
              "and 3.5.2 arriving at once. A card, your own artwork, a camera, "
              "your screen, or your screen with the camera in a corner you "
              "choose. Four named places on top of the picture, driven by your "
              "own words or by a text file anything else can write. Your own "
              "colours, chosen by name and judged by contrast rather than by "
              "eye. Command B says what it is about to do and checks it first. "
              "Command Shift F says what the camera can see, Command Shift V "
              "says what is on screen, and Option Shift D asks Claude, ChatGPT "
              "or Gemini on your own account what the shot actually looks like. "
              "Source control is check boxes and buttons now, and the mode is "
              "gone. Nothing about the soundboard, the running order or your "
              "radio station streaming has changed, and the digit map is "
              "untouched."),
    "3.3.2": ("The app now tells you when your microphone is not reaching the "
              "air. Put the microphone on the air, on the Streaming tab, is on "
              "by default and always has been, but turning it off was invisible: "
              "you go on hearing yourself either way, so a stream with no "
              "presenter on it sounds exactly like a good one from where you "
              "are sitting. It also covers recordings, not just the stream, "
              "which its old name did not say. Opening the microphone while "
              "live or recording now says so, Command Shift B reports it, and "
              "the status line says Mic on, NOT on air. Reported by Kyle "
              "Smith."),
    "3.3.1": ("MP3. You can stream in MP3 and record in MP3, which every server "
              "and every player takes and which a great many Icecast mounts and "
              "every SHOUTcast v1 server want. macOS has no MP3 encoder of its "
              "own, so this one is LAME, included with the app as a separate "
              "library under its own licence; Help, About says where it comes "
              "from. A station saved on Windows as MP3 now stays MP3 here "
              "instead of being moved to AAC. Nothing else changed."),
    "3.3.0": ("VoiceOver now hears everything this app says. Announcements were "
              "being posted to a view instead of the window, so VoiceOver said "
              "nothing at all and every line landed only in the status bar: "
              "Command D changed the ducking silently and Command Shift B "
              "answered into a box at the bottom of the screen. Ducking, the "
              "microphone, the stream, the recorder and the faders now speak at "
              "every speech level. Escape closes Preferences and every other "
              "dialog again. Source control has a key of its own, Option "
              "Command C, after sharing one with Go to the soundboard and "
              "losing; Option Command M mutes every source and Option Command S "
              "solos the microphone. Preferences is a category list beside its "
              "settings, the shape VoiceOver Utility uses. Streaming adds Opus "
              "in Ogg and uncompressed WAV beside AAC. The microphone can be "
              "kept in stereo for a loopback or desk feed. Every running "
              "program is in Audio sources now, not only the ones already "
              "making a sound. Command E, Command P, Option Return and Delete "
              "work again."),
    "3.2.2": ("The first Mac release. Everything the Windows copy does, natively, "
              "for VoiceOver: the four banks, the running order, drops, the "
              "microphone and its voice chain, other programs on the air, "
              "recording, streaming, saved stations and global hotkeys. It "
              "reads and writes the same board file, so a show built on one "
              "opens on the other."),
}


def notes_for(version):
    return (MAC_NOTES.get(version) or "").strip()


def require_notes():
    note = notes_for(APP_VERSION)
    if len(note) < 40:
        raise SystemExit(
            "\nNothing to tell people about %s on the Mac.\n\n"
            "Add a line to MAC_NOTES in tools/release_mac.py saying what was\n"
            "added or fixed. It is read\n"
            "aloud in the update dialog, so a couple of plain sentences.\n"
            % APP_VERSION)
    return note


def zip_path():
    return os.path.join(DIST, "TG-Drop-Deck-%s-mac.zip" % APP_VERSION)


def run(cmd, **kw):
    print("  $ %s" % " ".join(cmd[:4]) + (" ..." if len(cmd) > 4 else ""))
    result = subprocess.run(cmd, **kw)
    if result.returncode != 0:
        raise SystemExit("FAILED: %s" % cmd[0])
    return result


def notarize(app):
    """Notarize and staple the bundle, when there is a Developer ID signature to
    notarize and credentials to do it with. Skipped, loudly, otherwise: a zip
    of an unnotarized app is still a valid release, it just needs Open Anyway
    the first time, and the manual says so."""
    # Two v's: codesign only prints the Authority lines at that verbosity, and
    # with one it said every Developer ID build was unsigned.
    signed = subprocess.run(["codesign", "-dvv", app], capture_output=True, text=True).stderr
    if "Authority=Developer ID Application" not in signed:
        print("Not notarizing: the bundle is not Developer ID signed, and Apple notarizes "
              "nothing else. build.sh uses Developer ID the moment the certificate is installed.")
        return False
    probe = subprocess.run(["xcrun", "notarytool", "history", "--keychain-profile", NOTARY_PROFILE],
                           capture_output=True, text=True)
    if probe.returncode != 0:
        said = (probe.stderr or probe.stdout or "").strip()
        # 16 November 2026: Mac 3.10.0 shipped unnotarized under the words "no
        # keychain profile" when the profile was there all along and Apple was
        # answering 403 because a new Developer Program agreement was waiting
        # to be accepted. Say what Apple said, and stop: a Developer ID build
        # that cannot be notarized is a problem to fix, not a step to skip.
        if "agreement" in said.lower():
            raise SystemExit(
                "NOT NOTARIZED: Apple refuses until a new agreement is accepted. The "
                "Account Holder signs it at developer.apple.com, Account, then run "
                "this again.\n  Apple said: %s" % said.splitlines()[-1])
        if "No Keychain password item found" in said or "profile" in said.lower():
            print("Not notarizing: no keychain profile %r. Make one with\n"
                  "  xcrun notarytool store-credentials %s --apple-id YOU --team-id TEAM "
                  "--password APP-SPECIFIC-PASSWORD" % (NOTARY_PROFILE, NOTARY_PROFILE))
            return False
        raise SystemExit("NOT NOTARIZED: notarytool would not answer.\n  It said: %s"
                         % (said.splitlines()[-1] if said else "nothing"))
    upload = os.path.join(DIST, "notarize-upload.zip")
    if os.path.exists(upload):
        os.remove(upload)
    run(["/usr/bin/ditto", "-c", "-k", "--keepParent", app, upload])
    print("Submitting to Apple for notarization, and waiting")
    result = subprocess.run(["xcrun", "notarytool", "submit", upload, "--keychain-profile",
                             NOTARY_PROFILE, "--wait"], capture_output=True, text=True)
    os.remove(upload)
    print(result.stdout.strip())
    if result.returncode != 0 or "status: Accepted" not in result.stdout:
        raise SystemExit("FAILED: Apple did not accept the app. "
                         "xcrun notarytool log <id> --keychain-profile %s says why." % NOTARY_PROFILE)
    # The ticket goes INTO the bundle, so Gatekeeper is satisfied offline and
    # the zip carries it.
    run(["xcrun", "stapler", "staple", app])
    run(["spctl", "--assess", "--type", "exec", "-vv", app])
    print("Notarized and stapled.")
    return True


def build():
    """Build the bundle, prove it with its own checks, notarize it when it can
    be, and zip it."""
    if sys.platform != "darwin":
        raise SystemExit("The Mac copy can only be built on a Mac.")
    run(["./build.sh", "--no-copy"], cwd=MAC_DIR)

    with open(os.path.join(APP, "Contents", "Info.plist"), "rb") as fh:
        built = plistlib.load(fh).get("CFBundleShortVersionString")
    if built != APP_VERSION:
        raise SystemExit("The bundle says %s but mac/Sources/Constants.swift says "
                         "%s. Fix mac/Resources/Info.plist and "
                         "mac/Sources/Constants.swift so the two agree."
                         % (built, APP_VERSION))

    print("Running the built app's self test")
    result = subprocess.run([BINARY, "--selftest"], capture_output=True, text=True)
    tail = result.stdout.strip().splitlines()[-1:] if result.stdout.strip() else []
    print("  %s" % (tail[0] if tail else "no output"))
    if result.returncode != 0:
        print(result.stdout[-4000:])
        raise SystemExit("FAILED: the built app does not pass its own checks. Nothing zipped.")

    notarize(APP)

    os.makedirs(DIST, exist_ok=True)
    out = zip_path()
    if os.path.exists(out):
        os.remove(out)
    # ditto keeps the bundle's structure, signatures and extended attributes,
    # which zip does not, and it is what the app itself unpacks with.
    run(["/usr/bin/ditto", "-c", "-k", "--keepParent", APP, out])
    size = os.path.getsize(out)
    print("Built %s (%.1f MB)" % (out, size / (1024.0 * 1024.0)))
    return out


def stage():
    require_notes()
    portable = zip_path()
    if not os.path.exists(portable):
        portable = build()
    blob = open(portable, "rb").read()
    manifest = {
        "product": APP_NAME,
        "platform": "mac",
        "version": APP_VERSION,
        "url": "%s/%s" % (DOWNLOAD_BASE, os.path.basename(portable)),
        "sha256": hashlib.sha256(blob).hexdigest(),
        "size": len(blob),
        "notes": notes_for(APP_VERSION),
        "min_macos": MIN_MACOS,
    }
    payload = canonical(manifest)
    envelope = {"manifest": manifest, "signature": sign(payload)}

    os.makedirs(OUT_DIR, exist_ok=True)
    out = os.path.join(OUT_DIR, MANIFEST_NAME)
    with open(out, "w", encoding="utf-8") as fh:
        json.dump(envelope, fh, indent=2)

    if not verify(payload, envelope["signature"]):
        raise SystemExit("FAILED: the manifest does not verify against the keys the Mac app "
                         "carries. Signed with %s." % signing_key_path())
    print("Staged %s" % out)
    print("  version : %s" % manifest["version"])
    print("  file    : %s (%.1f MB)" % (os.path.basename(portable), len(blob) / (1024.0 * 1024.0)))
    print("  sha256  : %s" % manifest["sha256"])
    return portable, out


def rehearse():
    """The built Mac app verifies the staged manifest with its own code and its
    own baked in key, and refuses a copy edited after signing."""
    portable, manifest = stage()
    if not os.path.exists(BINARY):
        # Signing on the Windows machine, where the built Mac app is not. The
        # Python check above already proved the signature against the keys read
        # out of the app's own source, which is the same fact by construction.
        print("\nNo built Mac app on this machine, so the app's own verifier was not run. "
              "The signature was checked against the keys in mac/Sources/AppUpdate.swift.")
        print("Rehearsal passed, in Python only.")
        return portable, manifest
    print()
    print("The built app, checking the staged manifest")
    result = subprocess.run([BINARY, "--verify-manifest", manifest], capture_output=True, text=True)
    print(result.stdout.rstrip())
    if result.returncode != 0:
        raise SystemExit("FAILED: the built app rejects its own manifest. Nothing uploaded.")

    tampered_path = manifest + ".tampered"
    envelope = json.load(open(manifest, encoding="utf-8"))
    envelope["manifest"]["version"] = "99.0.0"
    with open(tampered_path, "w", encoding="utf-8") as fh:
        json.dump(envelope, fh)
    result = subprocess.run([BINARY, "--verify-manifest", tampered_path], capture_output=True, text=True)
    os.remove(tampered_path)
    print("  an edited manifest is rejected           : %s" % (result.returncode != 0))
    if result.returncode == 0:
        raise SystemExit("FAILED: a manifest edited after signing was ACCEPTED.")
    print("\nRehearsal passed.")
    return portable, manifest


def publish():
    portable, manifest = rehearse()
    server, downloads, updates = SERVER, REMOTE_DOWNLOADS, REMOTE_UPDATES
    print("\nUploading the zip")
    run(["scp", portable, "%s:%s/" % (server, downloads)])
    print("Uploading the manifest")
    # Manifest last, always: it is what points clients at the download.
    run(["scp", manifest, "%s:%s/" % (server, updates)])
    run(["ssh", server, "chmod 644 %s/%s %s/%s" % (downloads, os.path.basename(portable),
                                                    updates, MANIFEST_NAME)])
    print("\nPublished. Verifying live...")
    verify_live()


def feeds(download=False):
    """Both platforms' feeds, checked the way the apps check them: the
    signature against the key that platform's app carries, the version, and
    that the download it names is really there at the size it says. With
    --download the file is fetched and hashed as well."""
    import urllib.request
    problems = []
    checks = [
        ("Windows", WINDOWS_MANIFEST_URL, [PUBLIC_KEY_B64], ("url", "size", "sha256"), ("zip_url", "zip_size", "zip_sha256")),
        ("Mac", MANIFEST_URL, trusted_keys(), ("url", "size", "sha256"), None),
    ]
    for platform, url, keys, main, extra in checks:
        print("%s: %s" % (platform, url))
        try:
            raw = urllib.request.urlopen(url, timeout=30).read()
            envelope = json.loads(raw.decode("utf-8"))
            manifest = envelope["manifest"]
        except Exception as exc:
            problems.append("%s feed unreadable: %s" % (platform, exc))
            print("  UNREADABLE: %s" % exc)
            continue
        ok = verify(canonical(manifest), envelope["signature"], keys)
        print("  signature verifies with that app's key : %s" % ok)
        if not ok:
            problems.append("%s feed signature does not verify" % platform)
        print("  version                                 : %s%s" % (
            manifest.get("version"),
            "" if manifest.get("version") == APP_VERSION else "  (constants.py says %s)" % APP_VERSION))
        for fields in (main, extra):
            if not fields or not manifest.get(fields[0]):
                continue
            link, size_key, hash_key = fields
            target = manifest[link]
            request = urllib.request.Request(target, method="HEAD")
            try:
                with urllib.request.urlopen(request, timeout=60) as response:
                    length = int(response.headers.get("Content-Length") or 0)
                status = "200, %.1f MB" % (length / (1024.0 * 1024.0))
                if manifest.get(size_key) not in (None, length):
                    status += "  SIZE MISMATCH, manifest says %s" % manifest.get(size_key)
                    problems.append("%s: %s is not the size the manifest says" % (platform, target))
            except Exception as exc:
                status = "MISSING (%s)" % exc
                problems.append("%s: %s is not there" % (platform, target))
            print("  %-38s : %s" % (os.path.basename(target), status))
            if download and "MISSING" not in status:
                blob = urllib.request.urlopen(target, timeout=600).read()
                digest = hashlib.sha256(blob).hexdigest()
                matched = digest == manifest.get(hash_key)
                print("  %-38s : sha256 %s" % ("", "matched" if matched else "DOES NOT MATCH"))
                if not matched:
                    problems.append("%s: %s does not match its signed hash" % (platform, target))
    print()
    if problems:
        for p in problems:
            print("FAILED: " + p)
        raise SystemExit(1)
    print("Both feeds are good. Every installed copy that checks will get a true answer.")


def verify_live():
    """Behave exactly like an installed Mac would."""
    import urllib.request
    print("Fetching %s" % MANIFEST_URL)
    raw = urllib.request.urlopen(MANIFEST_URL, timeout=30).read()
    envelope = json.loads(raw.decode("utf-8"))
    payload = canonical(envelope["manifest"])
    if not verify(payload, envelope["signature"]):
        raise SystemExit("FAILED: the live manifest does not verify.")
    info = envelope["manifest"]
    print("  version : %s  (%s)" % (info["version"],
                                    "current" if info["version"] == APP_VERSION else "NOT this build"))
    print("Downloading the zip it names and checking the hash")
    blob = urllib.request.urlopen(info["url"], timeout=120).read()
    if hashlib.sha256(blob).hexdigest() != info["sha256"]:
        raise SystemExit("FAILED: the live zip does not match its signed hash.")
    print("  %.1f MB, hash matched" % (len(blob) / (1024.0 * 1024.0)))
    print("\nLive Mac feed verified.")


if __name__ == "__main__":
    cmd = sys.argv[1] if len(sys.argv) > 1 else ""
    if cmd == "build":
        build()
    elif cmd == "stage":
        stage()
    elif cmd == "rehearse":
        rehearse()
    elif cmd == "publish":
        publish()
    elif cmd == "verify":
        verify_live()
    elif cmd == "feeds":
        feeds(download="--download" in sys.argv)
    else:
        raise SystemExit(__doc__)
