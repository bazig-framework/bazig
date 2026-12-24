"""End-to-end check of Bazig Journal over HTTP.

With no URL, start the installed binary against temporary storage. With --url, check a
deployed instance using an existing editor account. --stop-command additionally proves that
an in-flight request completes when the service is asked to stop.
"""
from pathlib import Path
import argparse
import http.cookiejar
import os
import re
import socket
import subprocess
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid

ROOT = Path(__file__).resolve().parents[1]
EXE = ROOT / "zig-out/bin" / ("bazig-journal.exe" if os.name == "nt" else "bazig-journal")
PNG = b"\x89PNG\r\n\x1a\n" + bytes(range(64))


class Browser:
    def __init__(self, base):
        self.base = base
        self.opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar()))

    def open(self, path, data=None, headers=None):
        request = urllib.request.Request(self.base + path, data=data, headers=headers or {})
        try:
            with self.opener.open(request, timeout=15) as response:
                return response.geturl(), response.status, response.read(), response.headers
        except urllib.error.HTTPError as error:
            return error.geturl(), error.code, error.read(), error.headers

    def get(self, path):
        return self.open(path)

    def post(self, path, fields):
        return self.open(path, urllib.parse.urlencode(fields).encode())

    def upload(self, path, fields, name, content):
        boundary = uuid.uuid4().hex
        parts = []
        for key, value in fields.items():
            parts.append(f'--{boundary}\r\nContent-Disposition: form-data; name="{key}"\r\n\r\n{value}\r\n'.encode())
        parts.append(f'--{boundary}\r\nContent-Disposition: form-data; name="image"; filename="{name}"\r\n'
                     f'Content-Type: application/octet-stream\r\n\r\n'.encode() + content + b"\r\n")
        parts.append(f"--{boundary}--\r\n".encode())
        return self.open(path, b"".join(parts), {"Content-Type": f"multipart/form-data; boundary={boundary}"})


def token(body):
    match = re.search(rb'name="_csrf" value="([0-9a-f]{64})"', body)
    assert match, body[:400]
    return match.group(1).decode()


def check(base, user, password):
    marker = uuid.uuid4().hex[:12]
    browser = Browser(base)
    url, status, body, _ = browser.get("/")
    assert status == 200, status
    _, _, body, _ = browser.get("/login")
    url, status, body, _ = browser.post("/login", {"_csrf": token(body), "username": user, "password": password})
    assert url.endswith("/admin") and status == 200, (url, status)
    csrf = token(body)

    url, status, body, _ = browser.upload("/admin/media", {"_csrf": csrf}, "check.png", PNG)
    assert url.endswith("/admin/media") and status == 200, (url, status, body[:300])
    image = re.search(rb'src="(/media/[0-9a-f]{32}\.png)"', body).group(1).decode()
    _, status, content, headers = browser.get(image)
    assert status == 200 and content == PNG, status
    assert headers["Cache-Control"] == "public, max-age=31536000, immutable"

    title = f"Deployment check {marker}"
    markup = (f'<figure><img src="{image}" alt="check"><figcaption>Caption {marker}</figcaption></figure>'
              f'<p>Checked {marker} <a href="/articles/other" title="Read">link</a></p><script>alert(1)</script>')
    url, status, body, _ = browser.post("/admin/articles", {
        "_csrf": csrf, "title": title, "summary": "Automated check", "intent": "publish", "body": markup,
    })
    assert status == 200 and url.endswith("/edit"), (url, status, body[:300])
    edit_path = urllib.parse.urlsplit(url).path
    article_id = re.search(r"/admin/articles/(\d+)/edit", edit_path).group(1)
    slug = f"deployment-check-{marker}"
    _, status, edit_body, _ = browser.get(edit_path)
    assert status == 200 and b"data-journal-editor" in edit_body and b'id="body" name="body"' in edit_body, status
    assert b"&lt;figcaption&gt;Caption " in edit_body and b"&lt;a href=&quot;/articles/other&quot;" in edit_body
    expected_figure = (f'<figure><img src="{image}" alt="check"><figcaption>Caption {marker}</figcaption></figure>').encode()
    expected_link = b'<a href="/articles/other" title="Read">link</a>'
    _, status, preview_body, _ = browser.get(f"/admin/articles/{article_id}/preview")
    assert status == 200 and expected_figure in preview_body and expected_link in preview_body, status
    _, status, body, _ = browser.get(f"/articles/{slug}")
    assert status == 200 and title.encode() in body and expected_figure in body and expected_link in body, status
    assert b"<script>alert" not in body
    _, status, body, _ = browser.get(f"/search?q={marker}")
    assert status == 200 and title.encode() in body, status
    _, status, french_body, _ = browser.open("/", headers={"Accept-Language": "fr"})
    assert status == 200 and b'<html lang="fr" dir="ltr">' in french_body and b"Derniers articles" in french_body, status
    match = re.search(rb'<link rel="stylesheet" href="(/build/css/journal\.[0-9a-f]{32}\.css)">', french_body)
    assert match, french_body[:500]
    _, status, css, css_headers = browser.get(match.group(1).decode())
    assert status == 200 and b"font-family" in css and css_headers["Cache-Control"] == "public, max-age=31536000, immutable", status

    _, _, body, _ = browser.get("/admin/media")
    media_id = re.search(rb'action="/admin/media/(\d+)/delete"', body).group(1).decode()
    url, status, _, _ = browser.post(f"/admin/articles/{article_id}/delete", {"_csrf": csrf})
    assert url.endswith("/admin"), url
    browser.post(f"/admin/media/{media_id}/delete", {"_csrf": csrf})
    _, status, _, _ = browser.get(f"/articles/{slug}")
    assert status == 404, status
    url, status, _, _ = browser.post("/logout", {"_csrf": csrf})
    assert url.endswith("/login"), url
    url, _, _, _ = browser.get("/admin")
    assert url.endswith("/login"), url
    print(f"journal check passed against {base}")


def drain(base, stop_command):
    host, port = urllib.parse.urlsplit(base).netloc.split(":")
    body = b"username=x&password=" + b"y" * 180
    with socket.create_connection((host, int(port)), timeout=15) as sock:
        sock.sendall(b"POST /login HTTP/1.1\r\nHost: " + host.encode() + b"\r\nContent-Type: application/x-www-form-urlencoded\r\n"
                     b"Content-Length: " + str(len(body)).encode() + b"\r\n\r\n" + body[:40])
        time.sleep(0.5)
        subprocess.run(stop_command, shell=True, check=True)
        time.sleep(1)
        sock.sendall(body[40:])
        reply = sock.recv(4096)
    assert reply.startswith(b"HTTP/1.1 "), reply
    print("in-flight request answered during shutdown:", reply.split(b"\r\n", 1)[0].decode())


def local(exe):
    with tempfile.TemporaryDirectory(prefix="bazig journal ") as temp:
        env = dict(os.environ, DB_DATABASE=str(Path(temp) / "journal.sqlite"), MEDIA_DIR=str(Path(temp) / "media"),
                   APP_HOST="127.0.0.1", APP_PORT="0", APP_ENV="development", APP_DEBUG="false")
        subprocess.run([exe, "migrate"], env=env, check=True, timeout=60, capture_output=True)
        subprocess.run([exe, "user:create", "checker"], env=env, check=True, timeout=60, input=b"checker passphrase\n", capture_output=True)
        with subprocess.Popen([exe], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as server:
            try:
                base = server.stdout.readline().decode().strip()
                assert base.startswith("http://127.0.0.1:"), base
                check(base, "checker", "checker passphrase")
            finally:
                server.stdin.close()
                server.wait(timeout=30)
        assert server.returncode == 0, server.returncode


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--url", help="a running Journal, for example http://127.0.0.1:8080")
    parser.add_argument("--user", default="editor")
    parser.add_argument("--password-env", default="JOURNAL_PASSWORD", help="environment variable holding the password")
    parser.add_argument("--stop-command", help="command that stops the service, run during an in-flight request")
    parser.add_argument("--exe", default=str(EXE))
    args = parser.parse_args()
    if args.url:
        check(args.url.rstrip("/"), args.user, os.environ[args.password_env])
        if args.stop_command:
            drain(args.url.rstrip("/"), args.stop_command)
    else:
        local(args.exe)
