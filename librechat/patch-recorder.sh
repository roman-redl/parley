#!/bin/sh
# Keeps a second MediaRecorder from corrupting the speech-to-text recordings of the LibreChat client.
#
# The bug (v0.8.9): startRecording() in client/src/hooks/Input/useSpeechToTextExternal.ts is async
# (it awaits getUserMedia) and has no guard against a second call in flight. Pressing the
# microphone twice before the browser has granted it, or cancelling during that wait, creates a
# second MediaRecorder. The hook keeps only the newest one in mediaRecorderRef, so the older one
# records forever (its stream tracks are never stopped) and its "dataavailable" listener keeps
# pushing chunks into the shared audioChunksRef; its "stop" event would also run handleStop. Every
# later take then uploads one blob that mixes the WebM data of two recorders, and OpenAI answers
# 400 "Audio file might be corrupted" (a failed upload held two WebM headers).
#
# The client is a prebuilt bundle, so the script injects one inline <script> into <head> of
# index.html, directly after <meta charset>, before any other script and so before the app bundle.
# It replaces window.MediaRecorder with a subclass (isTypeSupported and the prototype are
# inherited, instanceof keeps working):
#   - start() first supersedes every other recorder that is not inactive: it is marked, stop()ped,
#     and the tracks of its stream are stopped, which releases the orphaned microphone. Tracks the
#     new recorder shares are left alone. Then the real start() runs.
#   - a superseded recorder delivers no more "dataavailable" and "stop" events to the page. The
#     listeners added with addEventListener and the ondataavailable / onstop handlers are wrapped
#     so that they are skipped once the recorder is superseded (removeEventListener and the
#     getters of the handlers still work with the original function). Listeners of other event
#     types are untouched.
# A single recorder behaves exactly as before: nothing is superseded, nothing is wrapped
# differently, and stop() of a recorder that is already inactive when the next one starts still
# delivers its final events.
#
# Fixed upstream by LibreChat-AI/LibreChat#19159 (a second start rides on the request in flight,
# every path out of a take releases the microphone) and #19161 (the "stop" handler acts only for
# the recorder that is still current), merged 2026-11-30, not in a release yet. Drop this patch
# (script, Dockerfile lines, README row) after upgrading to a LibreChat release that contains
# both.
#
# The server reads index.html once at startup and serves it from memory, and precompressed
# index.html.br and index.html.gz sit next to it (a static handler may serve those instead), so
# both are regenerated from the patched file. A service worker that precached index.html would
# keep serving the old copy to installed clients; the script fails if sw.js mentions it.
#
# The script fails if an expected pattern is missing or the marker is already present: a
# LibreChat upgrade that changes index.html or the service worker must be noticed at build time.
set -eu

DIST="${1:-/app/client/dist}"
INDEX="$DIST/index.html"
SW="$DIST/sw.js"
MARKER='data-parley-patch="recorder"'
ANCHOR='<meta charset="utf-8" />'

fail() {
  echo "patch-recorder: $1" >&2
  exit 1
}

SCRIPT=$(cat <<'EOF'
(function () {
  try {
    var Native = window.MediaRecorder;
    if (typeof Native !== "function") return;
    var EVENTS = ["dataavailable", "stop"];
    var active = new Set();
    var superseded = new WeakSet();
    var wrappers = new WeakMap();
    var originals = new WeakMap();

    function wrap(fn) {
      if (!fn || (typeof fn !== "function" && typeof fn !== "object")) return fn;
      var w = wrappers.get(fn);
      if (!w) {
        w = function (e) {
          if (superseded.has(this)) return;
          return typeof fn === "function" ? fn.call(this, e) : fn.handleEvent(e);
        };
        wrappers.set(fn, w);
        originals.set(w, fn);
      }
      return w;
    }

    class Recorder extends Native {
      start() {
        var self = this;
        var keep = this.stream.getTracks();
        active.forEach(function (r) {
          if (r === self) return;
          active.delete(r);
          if (r.state === "inactive") return;
          superseded.add(r);
          try { r.stop(); } catch (e) {}
          r.stream.getTracks().forEach(function (t) {
            if (keep.indexOf(t) < 0) t.stop();
          });
        });
        active.add(this);
        return super.start.apply(this, arguments);
      }
      addEventListener(type, fn, opts) {
        return super.addEventListener(type, EVENTS.indexOf(type) < 0 ? fn : wrap(fn), opts);
      }
      removeEventListener(type, fn, opts) {
        return super.removeEventListener(type, EVENTS.indexOf(type) < 0 ? fn : wrap(fn), opts);
      }
    }

    EVENTS.forEach(function (type) {
      var d = Object.getOwnPropertyDescriptor(Native.prototype, "on" + type);
      if (!d || !d.get || !d.set) return;
      Object.defineProperty(Recorder.prototype, "on" + type, {
        configurable: true,
        enumerable: true,
        get: function () {
          var w = d.get.call(this);
          return originals.has(w) ? originals.get(w) : w;
        },
        set: function (fn) {
          d.set.call(this, typeof fn === "function" ? wrap(fn) : fn);
        }
      });
    });

    window.MediaRecorder = Recorder;
  } catch (e) {}
})();
EOF
)

[ -f "$INDEX" ] || fail "$INDEX not found"
[ -f "$SW" ] || fail "$SW not found"

# The tag must not be able to end early.
case "$SCRIPT" in *'</script'*) fail "internal error: the script contains a closing tag" ;; esac

# Not patched yet, and exactly one anchor to inject after.
[ "$(grep -Fo "$MARKER" "$INDEX" | wc -l)" -eq 0 ] \
  || fail "marker already present in index.html: the patch is applied twice"
[ "$(grep -Fo "$ANCHOR" "$INDEX" | wc -l)" -eq 1 ] \
  || fail "$ANCHOR not found exactly once in index.html"

# index.html must not be precached: installed clients would keep the old copy.
if grep -Fq 'index.html' "$SW"; then
  fail "sw.js mentions index.html: it may be precached and would need a revision update"
fi

SCRIPT="$SCRIPT" MARKER="$MARKER" ANCHOR="$ANCHOR" node -e '
  const fs = require("fs");
  const zlib = require("zlib");
  const [file] = process.argv.slice(1);
  const { SCRIPT, MARKER, ANCHOR } = process.env;
  const src = fs.readFileSync(file, "utf8");
  const parts = src.split(ANCHOR);
  if (parts.length !== 2) {
    console.error(ANCHOR + " found " + (parts.length - 1) + " times, need exactly 1");
    process.exit(1);
  }
  // It must run before every other script of the page, the app bundle included.
  if (parts[0].includes("<script")) {
    console.error("a <script> precedes " + ANCHOR);
    process.exit(1);
  }
  const out = parts.join(ANCHOR + "<script " + MARKER + ">" + SCRIPT + "</script>");
  fs.writeFileSync(file, out);
  // Precompressed copies must match the patched file, or a stale one could be served.
  fs.writeFileSync(file + ".br", zlib.brotliCompressSync(Buffer.from(out, "utf8")));
  fs.writeFileSync(file + ".gz", zlib.gzipSync(Buffer.from(out, "utf8"), { level: 9 }));
' "$INDEX" || fail "could not patch $INDEX"

# Verify: marker once, our script the first one of the page, compressed copies equal the patched file.
[ "$(grep -Fo "$MARKER" "$INDEX" | wc -l)" -eq 1 ] || fail "marker not present exactly once after the patch"
SCRIPT="$SCRIPT" MARKER="$MARKER" ANCHOR="$ANCHOR" node -e '
  const fs = require("fs");
  const zlib = require("zlib");
  const [file] = process.argv.slice(1);
  const { SCRIPT, MARKER, ANCHOR } = process.env;
  const plain = fs.readFileSync(file);
  const text = plain.toString("utf8");
  const block = ANCHOR + "<script " + MARKER + ">" + SCRIPT + "</script>";
  if (text.split(block).length !== 2) process.exit(1);
  if (text.indexOf("<script") !== text.indexOf(block) + ANCHOR.length) process.exit(1);
  const same = (a, b) => Buffer.compare(a, b) === 0;
  if (!same(zlib.brotliDecompressSync(fs.readFileSync(file + ".br")), plain)) process.exit(1);
  if (!same(zlib.gunzipSync(fs.readFileSync(file + ".gz")), plain)) process.exit(1);
' "$INDEX" || fail "the script is not the first one of index.html, or index.html.br or index.html.gz does not match the patched index.html"

echo "patch-recorder: MediaRecorder replaced by a subclass that retires the older recorder in $INDEX (.br and .gz regenerated)"
