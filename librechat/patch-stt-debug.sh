#!/bin/sh
# TEMPORARY diagnostics: logs why a speech-to-text request to OpenAI fails and keeps the audio.
#
# Some STT requests fail intermittently with HTTP 400. sttRequest() in
# api/server/services/Files/Audio/STTService.js logs only `[STT] Request failed for provider
# openai:` with getSafeErrorMetadata(error), which keeps the status and drops the error body of
# OpenAI, and the browser gets a bare 500. Nothing says whether the file, its format or its size
# was the problem.
#
# The patch adds, without changing the behaviour of the function:
#  - on success, one `[STT debug] ok` info line: mimetype, size in bytes, originalname, language,
#    length of the transcript (never the transcript itself);
#  - on failure, one `[STT debug] failed` error line: provider, HTTP status, the response body of
#    OpenAI (stringified, cut to 1000 characters), the error message, mimetype, size,
#    originalname, language; then the audio buffer is saved to
#    /app/logs/stt-failed/<ISO timestamp, ':' replaced by '-'>-<size>.<extension> (the host
#    directory data/librechat/logs/stt-failed/) and files older than 7 days are deleted from that
#    directory. Saving and cleanup never throw: a failure is logged as a warning. The original
#    error is rethrown as before.
#
# The cause was found (an orphaned dictation recorder, fixed by patch-recorder.sh). Remove this
# patch (script, its Dockerfile lines except the chown of STTService.js, which patch-stt-keep.sh
# also needs, and its README row) together with patch-recorder.sh when upgrading to a
# LibreChat release with LibreChat-AI/LibreChat#19159 and #19161.
#
# The script fails if any expected text is not found exactly once: a LibreChat upgrade that
# changes STTService.js must be noticed at build time. Running it twice fails too, because the
# marker is present after the first run.
# $1 is the LibreChat app root (default /app) or the path of STTService.js itself.
set -eu

TARGET="${1:-/app}"
if [ -d "$TARGET" ]; then
  FILE="$TARGET/api/server/services/Files/Audio/STTService.js"
else
  FILE="$TARGET"
fi
MARKER='parley-patch: stt debug'

fail() {
  echo "patch-stt-debug: $1" >&2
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

# Success: log before the transcript is returned.
OLD='      return response.data.text.trim();'
NEW="$(cat <<'EOF_NEW'
      // parley-patch: stt debug
      logger.info(
        `[STT debug] ok ${JSON.stringify({
          mimetype: audioFile.mimetype,
          size: audioBuffer.length,
          originalname: audioFile.originalname,
          language,
          textLength: response.data.text.trim().length,
        })}`,
      );
      return response.data.text.trim();
EOF_NEW
)"
replace_once "the return of the transcript in sttRequest"

# Failure: the original log line stays, the diagnostics follow it, the rethrow stays as is.
OLD='      logger.error(`[STT] Request failed for provider ${provider}:`, getSafeErrorMetadata(error));'
NEW="$(cat <<'EOF_NEW'
      logger.error(`[STT] Request failed for provider ${provider}:`, getSafeErrorMetadata(error));
      try {
        const rawBody = error.response?.data;
        let body;
        try {
          body = typeof rawBody === 'string' ? rawBody : JSON.stringify(rawBody);
        } catch (stringifyError) {
          body = String(rawBody);
        }
        logger.error(
          `[STT debug] failed ${JSON.stringify({
            provider,
            status: error.response?.status,
            body: body == null ? body : String(body).slice(0, 1000),
            message: error.message,
            mimetype: audioFile.mimetype,
            size: audioBuffer.length,
            originalname: audioFile.originalname,
            language,
          })}`,
        );
        const failedDir = '/app/logs/stt-failed';
        const failedPath = `${failedDir}/${new Date().toISOString().replace(/:/g, '-')}-${audioBuffer.length}.${fileExtension}`;
        await fs.mkdir(failedDir, { recursive: true });
        await fs.writeFile(failedPath, audioBuffer);
        logger.error(`[STT debug] saved failed audio to ${failedPath}`);
        const weekAgo = Date.now() - 7 * 24 * 60 * 60 * 1000;
        for (const name of await fs.readdir(failedDir)) {
          const oldPath = `${failedDir}/${name}`;
          try {
            if ((await fs.stat(oldPath)).mtimeMs < weekAgo) {
              await fs.unlink(oldPath);
            }
          } catch {
            // Removed meanwhile by a parallel failed request; the next cleanup retries the rest.
          }
        }
      } catch (debugError) {
        logger.warn(`[STT debug] saving the failed audio failed: ${debugError.message}`);
      }
EOF_NEW
)"
replace_once "the error log line in sttRequest"

# Verify: the file is valid JavaScript, the marker is present once, both log lines are in.
node --check "$WORK" || { rm -f "$WORK"; fail "patched $FILE is not valid JavaScript"; }
[ "$(grep -cF -e "$MARKER" "$WORK")" -eq 1 ] || { rm -f "$WORK"; fail "marker '$MARKER' not present exactly once after the patch"; }
[ "$(grep -cF -e '[STT debug] ok' "$WORK")" -eq 1 ] || { rm -f "$WORK"; fail "'[STT debug] ok' not present exactly once after the patch"; }
[ "$(grep -cF -e '[STT debug] failed ' "$WORK")" -eq 1 ] || { rm -f "$WORK"; fail "'[STT debug] failed' not present exactly once after the patch"; }

mv "$WORK" "$FILE"

echo "patch-stt-debug: STT success and failure diagnostics, failed audio kept 7 days in /app/logs/stt-failed in $FILE"
