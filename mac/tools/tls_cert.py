"""A self signed certificate for the mock RTMP server, for the checks.

`tools/mock_rtmp.py` (a Windows file, used here as it is and never changed)
already serves RTMPS when it is handed a certificate and a key. What it needs
for the Mac's certificate checks is one that no system trusts: a server that
answers in place of a platform, which is the case Windows 4.0.0's
`rtmpsrelay.CERT_REFUSED` and `rtmpcheck.BAD_CERT` exist for.

Made with the system's own openssl into a folder the caller throws away.
"""
import os
import subprocess


def make(folder, name="127.0.0.1"):
    """(certificate path, key path), self signed for `name`."""
    cert = os.path.join(folder, "self-signed-cert.pem")
    key = os.path.join(folder, "self-signed-key.pem")
    made = subprocess.run(
        ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
         "-keyout", key, "-out", cert, "-days", "2", "-subj", "/CN=%s" % name],
        capture_output=True, text=True)
    if made.returncode or not (os.path.exists(cert) and os.path.exists(key)):
        raise SystemExit("could not make a self signed certificate:\n"
                         + made.stderr[-2000:])
    return cert, key
