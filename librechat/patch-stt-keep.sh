#!/bin/sh
# Keeps the text of every successful speech-to-text transcription on the server for 7 days.
#
# The browser receives the transcript only in the response of POST /api/files/speech/stt. If the
# client never gets that response (the phone was locked and the tab suspended during a long
# dictation, or the connection dropped), the transcription has already been paid for and the
# text is lost: LibreChat neither stores it nor logs it.
#
# The patch changes sttRequest() in api/server/services/Files/Audio/STTService.js: before the
# transcript is returned, a non-empty transcript is written as UTF-8 to
# /app/logs/stt-ok/<ISO timestamp in UTC, ':' replaced by '-'>-<audio size in bytes>.txt (the host
# directory data/librechat/logs/stt-ok/), one `[STT keep] saved transcript to <path>` info line
# is logged (the path only, never the transcript), and files older than 7 days (by mtime) are
# deleted from that directory. Everything is wrapped in try/catch: a failure is logged as a
# `[STT keep]` warning and never changes the response or throws.
#
# The patch inserts its block before the line `return response.data.text.trim();` and keeps that
# line as it is, so patch-stt-debug.sh, which anchors on the same line, works in either order.
#
# This is a permanent feature of this repository, not a diagnostic: keep it, and the chown of
# STTService.js in the Dockerfile, when patch-stt-debug.sh is removed.
#
# The script fails if the expected text is not found exactly once: a LibreChat upgrade that
# changes STTService.js must be noticed at build time, and the script is adjusted then. Running
# it twice fails too, because the marker is present after the first run.
# $1 is the LibreChat app root (default /app) or the path of STTService.js itself.
set -eu

TARGET="${1:-/app}"
if [ -d "$TARGET" ]; then
  FILE="$TARGET/api/server/services/Files/Audio/STTService.js"
else
  FILE="$TARGET"
fi
MARKER='parley-patch: stt keep'

fail() {
  echo "patch-stt-keep: $1" >&2
  exit 1
}

[ -f "$FILE" ] || fail "$FILE not found"
! grep -qF -e "$MARKER" "$FILE" || fail "$FILE is already patched"

# All edits go to a copy that replaces the original only after every check passed, so a failed
# run leaves the file untouched.
# The .js suffix is needed by node --check to treat the file as CommonJS.
WORK="$FILE.parley-new.js"
cp "$FILE" "$WORK"

# Replaces OLD with NEW in $WORK, only if OLD occurs exactly once. $1 names the piece in errors.
replace_once() {
  OLD="$OLD" NEW="$NEW" node -e '
    const fs = require("fs");
    const [file] = process.argv.slice(1);
    const { OLD, NEW } = process.env;
    const src = fs.readFileSync(file, "utf8");
    const parts = src.split(OLD);
    if (parts.length !== 2) {
      console.error("expected text found " + (parts.length - 1) + " times, need exactly 1");
      process.exit(1);
    }
    fs.writeFileSync(file, parts.join(NEW));
  ' "$WORK" || { rm -f "$WORK"; fail "$1 not found exactly once in $FILE"; }
}

# Success: save the transcript before it is returned; the anchor line stays unchanged.
OLD='      return response.data.text.trim();'
NEW="$(cat <<'EOF_NEW'
      // parley-patch: stt keep
      try {
        const keptText = response.data.text.trim();
        if (keptText) {
          const keepDir = '/app/logs/stt-ok';
          const keepPath = `${keepDir}/${new Date().toISOString().replace(/:/g, '-')}-${audioBuffer.length}.txt`;
          await fs.mkdir(keepDir, { recursive: true });
          await fs.writeFile(keepPath, keptText, 'utf8');
          logger.info(`[STT keep] saved transcript to ${keepPath}`);
          const weekAgo = Date.now() - 7 * 24 * 60 * 60 * 1000;
          for (const name of await fs.readdir(keepDir)) {
            const oldPath = `${keepDir}/${name}`;
            try {
              if ((await fs.stat(oldPath)).mtimeMs < weekAgo) {
                await fs.unlink(oldPath);
              }
            } catch {
              // Removed meanwhile by a parallel request; the next cleanup retries the rest.
            }
          }
        }
      } catch (keepError) {
        logger.warn(`[STT keep] saving the transcript failed: ${keepError.message}`);
      }
      return response.data.text.trim();
EOF_NEW
)"
replace_once "the return of the transcript in sttRequest"

# Verify: the file is valid JavaScript, the marker and the log line are present once.
node --check "$WORK" || { rm -f "$WORK"; fail "patched $FILE is not valid JavaScript"; }
[ "$(grep -cF -e "$MARKER" "$WORK")" -eq 1 ] || { rm -f "$WORK"; fail "marker '$MARKER' not present exactly once after the patch"; }
[ "$(grep -cF -e '[STT keep] saved transcript to' "$WORK")" -eq 1 ] || { rm -f "$WORK"; fail "'[STT keep] saved transcript to' not present exactly once after the patch"; }

mv "$WORK" "$FILE"

echo "patch-stt-keep: transcripts kept 7 days in /app/logs/stt-ok in $FILE"
