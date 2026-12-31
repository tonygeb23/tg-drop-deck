"""The two builds do not share a version number, and Mac work does not write
to Windows files.

Tony, 8 September 2026, after a test stream:

    "why is my windows client for drop dek say, You have version 3.5.28,
    which is the newest one. we are working on the mac version on the mac
    right now. you are not to touch anything windows modifying code, when
    we updating the mac client."

He was right, and the damage was worse than the wrong number. Cutting a Mac
release read its version out of `dropdeck/constants.py`, so every Mac release
bumped the WINDOWS app's own version constant: 3.5.2 became 3.5.21, then
3.5.22, up to 3.5.28, while the newest Windows installer ever built was
3.5.2. The Windows build therefore claimed a version HIGHER than anything the
live feed could offer, so `appupdate` compared 3.5.28 against 3.5.2, found
nothing newer and answered "you have the newest one". A Windows fix could
never have reached him again.

No Windows code was changed by any of it. One line was, and one line was
enough to take the update channel off the air.

    python tests/test_version_separation.py
"""

import os
import re
import sys

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, HERE)

from dropdeck import appupdate
from dropdeck import constants as C

CHECKS = []


def check(label, condition, detail=""):
    CHECKS.append(bool(condition))
    print(("  ok   " if condition else "  FAIL ") + label
          + (("  " + str(detail)) if detail != "" else ""))


def swift_version():
    text = open(os.path.join(HERE, "mac", "Sources", "Constants.swift"),
                encoding="utf-8").read()
    found = re.search(r'^\s*static let appVersion\s*=\s*"([^"]+)"', text, re.M)
    return found.group(1) if found else None


print("\nEach build owns its own version")

mac = swift_version()
check("the Mac carries a version of its own", mac is not None, mac)
check("and Windows carries a version of its own", bool(C.APP_VERSION),
      C.APP_VERSION)

# This is the whole point, so it is asserted as behaviour rather than by
# reading the release script for a filename. Import the Mac release tool and
# ask it what version it is about to cut. It must answer with the Mac's
# number, whatever the Windows app happens to say.
sys.path.insert(0, os.path.join(HERE, "tools"))
import release_mac

check("the Mac release cuts the Mac's version",
      release_mac.APP_VERSION == mac, release_mac.APP_VERSION)
check("and never the Windows one when the two differ",
      mac == C.APP_VERSION or release_mac.APP_VERSION != C.APP_VERSION,
      "mac %s, windows %s" % (mac, C.APP_VERSION))


print("\nA Windows version that has run ahead cannot be updated")

# The fault, stated as the arithmetic that caused it. Any Windows version
# above what the feed can serve makes every future release invisible.
shipped = "3.5.2"
nextone = "3.5.3"
ahead = "3.5.28"

check("a build ahead of the feed refuses the next real release",
      not appupdate.parse_version(ahead) < appupdate.parse_version(nextone),
      "%s is not below %s" % (ahead, nextone))
check("the shipped version accepts it",
      appupdate.parse_version(shipped) < appupdate.parse_version(nextone))
# The three above are the real 2026 incident, kept as the illustration they
# are. This is the live question, and it needs its own number: the newest
# Windows build that EXISTS. Raise it when one is built, not when a version
# is bumped.
#
# 3.8.3 is built, 19 September 2026: installer 86.0 MB and zip 115.7 MB, and
# the FROZEN build's own selftest reports version 3.8.3 with the update
# channel live and the new microphone checks working. The 3.6.0 note that
# used to sit here (built, never published, so every installed copy answered
# "you have the newest one" for ever) was cleared by the 3.7.0 release.
# 3.9.0 is built, 16 October 2026: installer 86.0 MB and zip 115.8 MB, and
# the FROZEN build's selftest reports 3.9.0 with the update channel live.
# (3.8.4 shipped without this line being raised, so it had been failing.)
# 3.10.0 is built, 16 November 2026: installer 86.0 MB and zip 115.8 MB, and
# the FROZEN build's selftest reports 3.10.0 with the update channel live.
# 3.10.1 is built, 20 November 2026: installer 86.0 MB and zip 115.8 MB, and
# the FROZEN build's selftest reports 3.10.1 with the update channel live.
# 4.0.0 is built, 24 November 2026, as the release candidate for Tony's NVDA
# pass: installer 86.3 MB and zip 116.1 MB, and the FROZEN build's selftest
# reports 4.0.0 with the update channel live and secure streaming working.
# Run on a private desktop, its one problem was screen capture, which a
# private desktop cannot give; it is the same ctypes code the source tests.
# 4.0.1 is built, 30 November 2026: installer 86.3 MB and zip 116.1 MB, and
# the FROZEN build's selftest reports 4.0.1 with the update channel live,
# the same one private desktop problem, screen capture.
# 4.0.2 is built, 13 December 2026: installer 86.3 MB and zip 116.1 MB, and
# the FROZEN build's selftest reports 4.0.2 with the update channel live,
# the same one private desktop problem, screen capture.
# 4.0.3 is built, 15 December 2026, the first signed one: installer 86.6 MB
# and zip 117.3 MB, and the FROZEN build's selftest reports 4.0.3 with the
# update channel live, the same one private desktop problem, screen capture.
# 4.1.0 is built, 31 December 2026, as a release candidate and nothing more:
# not published, and wanting Tony's NVDA pass and a real ASIO interface. Installer
# 86.7 MB and zip 117.4 MB, and the FROZEN build's selftest reports 4.1.0 with
# the update channel live and an ASIO driver answering.
newest_build = "4.1.0"

check("and the Windows app is not ahead of the newest Windows build",
      not appupdate.parse_version(C.APP_VERSION)
      > appupdate.parse_version(newest_build),
      "app says %s, newest Windows build is %s" % (C.APP_VERSION,
                                                   newest_build))

print("\n%d/%d checks passed" % (sum(CHECKS), len(CHECKS)))
sys.exit(0 if all(CHECKS) else 1)
