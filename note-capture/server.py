"""Write one submitted message to a Git-backed notebook."""

import hashlib
import hmac
import json
import os
import re
import subprocess
import tempfile
from datetime import datetime
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from zoneinfo import ZoneInfo


MARKER = r"(?:для блога|это в блог|в блог|в расшифровки)"
OPENING = re.compile(rf"\A\s*{MARKER}(?:\s*[.!?,:;…—–-]+\s*|[ \t]*\r?\n\s*|\s*\Z)", re.I)
CLOSING = re.compile(rf"(?:\A\s*|(?<=[.!?…])\s*|\r?\n\s*){MARKER}[.!?,:;…]*\s*\Z", re.I)
FRONTMATTER = re.compile(rb"\A(?:\xef\xbb\xbf)?---\r?\n.*?^---(?:\r?\n|\Z)", re.M | re.S)
REQUEST_ID = re.compile(r"[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}", re.I)
MAX_REQUEST_BYTES = 1024 * 1024


class CaptureError(Exception):
    pass


def split_message(text):
    opening = OPENING.match(text)
    if opening:
        text = text[opening.end():]
    closing = CLOSING.search(text)
    if closing:
        text = text[:closing.start()]
    return bool(opening or closing), text


def safe_path(relative):
    path = Path(relative)
    if not path.parts or path.is_absolute() or any(part.lower() in (".git", "..") for part in path.parts):
        raise CaptureError("Некорректный путь записи")
    return path


def insert_note(previous, block):
    newline = b"\r\n" if previous.split(b"\n", 1)[0].endswith(b"\r") else b"\n"
    properties = FRONTMATTER.match(previous)
    if properties:
        end = properties.end()
        prefix = previous[:end]
        if not prefix.endswith(b"\n"):
            prefix += newline
    else:
        # Preserve a UTF-8 BOM if the original file uses one.
        end = 3 if previous.startswith(b"\xef\xbb\xbf") else 0
        prefix = previous[:end]
    suffix = previous[end:]
    return prefix + block + (newline * 2 + suffix if suffix else newline)


def git(*args, cwd, check=True, input_bytes=None):
    # Keep the service token and unrelated process configuration out of Git and SSH.
    env = {
        key: value for key, value in os.environ.items()
        if key in ("HOME", "PATH", "GIT_AUTHOR_NAME", "GIT_AUTHOR_EMAIL",
                   "GIT_COMMITTER_NAME", "GIT_COMMITTER_EMAIL") and value
    }
    env["GIT_TERMINAL_PROMPT"] = "0"
    env["GIT_SSH_COMMAND"] = "ssh -o BatchMode=yes"
    result = subprocess.run(
        ["git", "--literal-pathspecs", "-c", "safe.directory=/data/source", "-c", f"safe.directory={cwd}",
         "-c", "core.hooksPath=/dev/null", *args],
        cwd=cwd, env=env, capture_output=True, input=input_bytes, timeout=30,
    )
    if check and result.returncode:
        # Git stderr can include credentials embedded in a remote URL.
        raise CaptureError(f"git {args[0]} завершился с кодом {result.returncode}")
    return result


def git_line(*args, cwd, check=True):
    return git(*args, cwd=cwd, check=check).stdout.decode().rstrip("\n")


def tree_entry(checkout, head, path):
    entry = git("ls-tree", "-z", head, "--", str(path), cwd=checkout).stdout
    if not entry:
        return None
    metadata = entry.split(b"\t", 1)[0]
    return metadata.decode().split()


def capture(source, inbox, transcripts, timestamp, request_id, text, test=False):
    blog, text = split_message(text)
    if not text.strip():
        raise CaptureError("Пустая запись")
    key = hashlib.sha256(request_id.lower().encode()).hexdigest()
    branch = git_line("symbolic-ref", "--short", "HEAD", cwd=source)
    tracked = git_line("config", "--get", f"branch.{branch}.merge", cwd=source, check=False)
    ref = tracked or f"refs/heads/{branch}"
    if not ref.startswith("refs/heads/"):
        raise CaptureError("Некорректная ветка записи")
    origin = git_line("config", "--get", f"branch.{branch}.remote", cwd=source, check=False) or "origin"
    if origin == ".":
        raise CaptureError("Для записи требуется удалённый репозиторий")
    remote = git_line("remote", "get-url", "--", origin, cwd=source)
    push_remote = git_line("remote", "get-url", "--push", "--", origin, cwd=source)
    test_remote = os.getenv("NOTE_CAPTURE_TEST_REMOTE")
    if (test and not test_remote) or (test_remote and (remote != test_remote or push_remote != test_remote)):
        raise CaptureError("Тестовая запись требует отдельного удалённого репозитория")
    if remote != push_remote:
        raise CaptureError("Адреса git fetch и git push должны совпадать")

    with tempfile.TemporaryDirectory(prefix="note-capture-") as directory:
        checkout = Path(directory)
        # Only the object store is borrowed; the source index and worktree are never updated.
        git("clone", "--shared", "--no-checkout", "--", str(source), ".", cwd=checkout)
        git("remote", "set-url", "origin", remote, cwd=checkout)
        for attempt in range(4):
            git("fetch", "--no-tags", "origin", ref, cwd=checkout)
            head = git_line("rev-parse", "FETCH_HEAD", cwd=checkout)
            existing = git_line("log", "-1", "--format=%B", "--fixed-strings",
                                f"--grep=Note-Capture-Id: {key}", head, cwd=checkout)
            for line in existing.splitlines():
                if line.startswith("Note-Capture-Result: "):
                    return line.removeprefix("Note-Capture-Result: ")
            git("read-tree", head, cwd=checkout)
            mode = "100644"
            if blog:
                directory = safe_path(transcripts)
                basename = timestamp.strftime("%Y-%m-%d %H-%M")
                note = directory / f"{basename}.md"
                number = 2
                while tree_entry(checkout, head, note):
                    note = directory / f"{basename} {number}.md"
                    number += 1
                data = f"---\ncreated: {timestamp.date()}\nmodified:\n---\n{text}".encode()
                result = f"Записано: {note.stem}"
            else:
                note = safe_path(inbox)
                entry = tree_entry(checkout, head, note)
                previous = b""
                if entry:
                    mode, kind, blob = entry
                    if kind != "blob" or mode not in ("100644", "100755"):
                        raise CaptureError("Путь записи должен указывать на обычный файл")
                    previous = git("cat-file", "blob", blob, cwd=checkout).stdout
                newline = "\r\n" if previous.split(b"\n", 1)[0].endswith(b"\r") else "\n"
                block = (text + newline + timestamp.strftime("%d.%m.%Y %H:%M")).encode()
                data = insert_note(previous, block)
                result = "Записано"
            blob = git("hash-object", "-w", "--stdin", cwd=checkout, input_bytes=data).stdout.decode().strip()
            git("update-index", "--add", "--cacheinfo", mode, blob, str(note), cwd=checkout)
            tree = git_line("write-tree", cwd=checkout)
            summary = "docs: сохранить расшифровку" if blog else "docs: добавить голосовую запись"
            commit = git_line("commit-tree", tree, "-p", head, "-m", summary, "-m",
                              f"Note-Capture-Id: {key}\nNote-Capture-Result: {result}", cwd=checkout)
            push = git("push", "origin", f"{commit}:{ref}", cwd=checkout, check=False)
            if not push.returncode:
                return result
            git("fetch", "--no-tags", "origin", ref, cwd=checkout)
            current = git_line("rev-parse", "FETCH_HEAD", cwd=checkout)
            if current == head:
                raise CaptureError(f"git push завершился с кодом {push.returncode}")
            if attempt == 3:
                raise CaptureError("git push: ветка продолжает меняться")


def serve():
    key = os.getenv("NOTE_CAPTURE_API_KEY", "")
    inbox = os.getenv("NOTE_CAPTURE_INBOX", "")
    transcripts = os.getenv("NOTE_CAPTURE_TRANSCRIPTS_DIR", "")
    source = Path("/data/source")
    zone = ZoneInfo(os.getenv("NOTE_CAPTURE_TIME_ZONE", "Europe/Minsk"))
    if key and (len(key) < 32 or not inbox or not transcripts):
        raise SystemExit("note capture requires a key of at least 32 characters and both note paths")

    class Handler(BaseHTTPRequestHandler):
        def setup(self):
            super().setup()
            self.connection.settimeout(10)

        def log_message(self, *_args):
            pass

        def reply(self, status, message):
            data = json.dumps({"message": message}, ensure_ascii=False).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_POST(self):
            if self.path != "/capture":
                self.reply(404, "Маршрут отсутствует")
                return
            if not key or not hmac.compare_digest(
                self.headers.get("Authorization", "").encode(), f"Bearer {key}".encode()
            ):
                self.reply(403, "Запись недоступна")
                return
            try:
                size = int(self.headers.get("Content-Length", "0"))
                if not 0 < size <= MAX_REQUEST_BYTES:
                    raise ValueError
                payload = json.loads(self.rfile.read(size))
                request_id, message = payload["id"], payload["text"]
                if not REQUEST_ID.fullmatch(request_id) or not isinstance(message, str):
                    raise ValueError
                message.encode("utf-8")
            except (ValueError, KeyError, TypeError):
                self.reply(400, "Некорректная запись")
                return
            try:
                result = capture(
                    source, inbox, transcripts, datetime.now(zone), request_id, message,
                    test=payload.get("test") is True,
                )
            except CaptureError as error:
                self.reply(422, str(error))
            except subprocess.TimeoutExpired:
                self.reply(504, "git: превышено время ожидания")
            except OSError:
                self.reply(500, "Ошибка доступа к файлам записи")
            else:
                self.reply(200, result)

    HTTPServer(("0.0.0.0", 8001), Handler).serve_forever()


if __name__ == "__main__":
    serve()
