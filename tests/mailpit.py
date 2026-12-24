import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import urllib.request

SIZE = len("bazig-attachment-") * 4096


def ports(n):
    socks = [socket.socket() for _ in range(n)]
    try:
        for sock in socks:
            sock.bind(("127.0.0.1", 0))
        return [sock.getsockname()[1] for sock in socks]
    finally:
        for sock in socks:
            sock.close()


def openssl():
    found = shutil.which("openssl")
    git = Path(os.environ.get("ProgramFiles", r"C:\Program Files")) / "Git" / "usr" / "bin" / "openssl.exe"
    return found or (str(git) if git.exists() else "openssl")


def api(port, path, raw=False):
    with urllib.request.urlopen(f"http://127.0.0.1:{port}/api/v1/{path}", timeout=5) as response:
        return response.read().decode() if raw else json.load(response)


def wait(process, port):
    for _ in range(200):
        if process.poll() is not None:
            raise RuntimeError("Mailpit exited before readiness")
        try:
            with socket.create_connection(("127.0.0.1", port), 1):
                return
        except OSError:
            time.sleep(0.05)
    raise TimeoutError("Mailpit readiness")


def check(ui, expected):
    listed = api(ui, "messages")["messages"]
    subjects = sorted(m["Subject"] for m in listed)
    assert subjects == sorted(expected), subjects
    for summary in listed:
        message = api(ui, f"message/{summary['ID']}")
        sent = api(ui, f"message/{summary['ID']}/raw", raw=True).split("\r\nDate: ", 1)[1]
        assert "audit@" not in sent, "Bcc leaked into the message"
        assert [a["Address"] for a in message["Bcc"]] == ["audit@example.test"], message["Bcc"]
        assert message["Cc"][0]["Name"] == "Zoë", message["Cc"]
        assert message["From"]["Name"] == "Bazig"
        assert "Plain ünïcode\n.leading dot" in message["Text"].replace("\r\n", "\n"), repr(message["Text"])
        assert "<p>Hello</p>" in message["HTML"]
        [attachment] = message["Attachments"]
        assert attachment["FileName"] == "big.bin" and attachment["Size"] == SIZE, attachment


def main():
    binary = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else "mailpit")
    smtp, smtps, ui_plain, ui_tls = ports(4)
    with tempfile.TemporaryDirectory() as root:
        subprocess.run(
            [openssl(), "req", "-x509", "-newkey", "rsa:2048", "-nodes",
             "-keyout", "key.pem", "-out", "cert.pem", "-days", "1",
             "-subj", "/CN=localhost", "-addext", "subjectAltName=IP:127.0.0.1"],
            cwd=root, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        Path(root, "auth").write_text("bazig:secret\n", encoding="utf-8")
        common = ["--quiet", "--disable-version-check", "--smtp-disable-rdns", "--smtp-strict-rfc-headers",
                  "--smtp-tls-cert", "cert.pem", "--smtp-tls-key", "key.pem"]
        servers = [
            subprocess.Popen([binary, *common, "--database", "plain.db", "--smtp", f"127.0.0.1:{smtp}",
                              "--listen", f"127.0.0.1:{ui_plain}"], cwd=root),
            subprocess.Popen([binary, *common, "--database", "tls.db", "--smtp", f"127.0.0.1:{smtps}",
                              "--listen", f"127.0.0.1:{ui_tls}", "--smtp-require-tls", "--smtp-auth-file", "auth"], cwd=root),
        ]
        try:
            for process, port in zip(servers, (smtp, smtps, ui_plain, ui_tls)):
                wait(process, port)
            wait(servers[0], ui_plain)
            wait(servers[1], ui_tls)
            subprocess.run(
                ["zig", "build", "test-mail", "-Dlive-mail=true", "--test-timeout", "30s", "--summary", "all", *sys.argv[2:]],
                env=dict(os.environ, BAZIG_TEST_SMTP_PORT=str(smtp), BAZIG_TEST_SMTPS_PORT=str(smtps)),
                check=True,
            )
            check(ui_plain, ["plain ✓", "starttls ✓"])
            check(ui_tls, ["implicit ✓"])
            print("mailpit delivery verified")
        finally:
            for process in servers:
                process.terminate()
            for process in servers:
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()


if __name__ == "__main__":
    main()
