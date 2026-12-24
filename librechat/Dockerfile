# LibreChat with the PWA theme colour changed, the Shift-held Archive/Delete buttons in the
# sidebar disabled, message timestamps always visible (also on user messages) and formatted
# as clock time, keyboard scrolling of the conversation fixed (a click on message text focuses
# the message list instead of the pane wrapper, PageUp and PageDown scroll it from the
# composer), uploaded images kept at the resolution the models accept and tool images
# kept visible to Anthropic models for the rest of the reply, Gemini function calls kept at
# their position when a turn with server-side search parts is replayed, Anthropic web search
# switched to the dynamic-filtering tool version (web_search_20260318) and the server tool
# blocks that version produces (code_execution_tool_result, caller) kept when a turn is
# replayed, the code execution container id sent back with the next request of a turn, and server
# tool calls whose result is already in the message no longer sent to the tool node (a reply
# whose last model response used code execution was written twice), and temporary diagnostics
# of the speech-to-text service (the OpenAI error body and the failed audio file are logged and
# kept for 7 days, to find the cause of an intermittent HTTP 400), the text of every successful
# transcription kept on the server for 7 days as a permanent feature (a dictation whose response
# never reached a suspended browser tab can be recovered), and a second microphone recorder no
# longer left running when the microphone button is pressed twice before the browser answers (it
# corrupted every later dictation upload).
# The LibreChat version is pinned in the FROM tag: an upgrade is a deliberate change of this
# tag (see AGENTS.md); patch-pwa.sh, patch-shift.sh, patch-timestamps.sh, patch-scroll-focus.sh,
# patch-images.sh, patch-tool-images-run.sh, patch-gemini-order.sh, patch-websearch.sh,
# patch-agents-servertools.sh, patch-anthropic-container.sh, patch-servertool-settled.sh,
# patch-stt-debug.sh, patch-stt-keep.sh, patch-recorder.sh and patch-note-capture.sh fail the build if the files they
# patch changed. The base image is multi-architecture (amd64 + arm64).
FROM registry.librechat.ai/librechat-ai/librechat:v0.8.9

# The base image runs as the unprivileged user "node"; patching needs root only for this step.
USER root
COPY patch-pwa.sh patch-shift.sh patch-timestamps.sh patch-scroll-focus.sh patch-images.sh patch-tool-images-run.sh patch-gemini-order.sh patch-websearch.sh patch-agents-servertools.sh patch-anthropic-container.sh patch-servertool-settled.sh patch-stt-debug.sh patch-stt-keep.sh patch-recorder.sh /tmp/
RUN set -eu; \
    sh /tmp/patch-pwa.sh /app/client/dist; \
    chown node:node /app/client/dist/manifest.webmanifest /app/client/dist/sw.js; \
    sh /tmp/patch-tool-images-run.sh /app/node_modules/@librechat/agents/dist; \
    sh /tmp/patch-gemini-order.sh /app/node_modules/@librechat/agents/dist; \
    sh /tmp/patch-agents-servertools.sh /app/node_modules/@librechat/agents/dist; \
    sh /tmp/patch-anthropic-container.sh /app/node_modules/@librechat/agents/dist; \
    sh /tmp/patch-servertool-settled.sh /app/node_modules/@librechat/agents/dist; \
    sh /tmp/patch-websearch.sh /app/packages/api/dist/index.cjs; \
    sh /tmp/patch-shift.sh /app/client/dist; \
    sh /tmp/patch-timestamps.sh /app/client/dist; \
    sh /tmp/patch-scroll-focus.sh /app/client/dist; \
    sh /tmp/patch-recorder.sh /app/client/dist; \
    chown node:node /app/client/dist/index.html /app/client/dist/index.html.br /app/client/dist/index.html.gz; \
    sh /tmp/patch-images.sh /app; \
    chown node:node /app/api/server/services/Files/images/resize.js; \
    sh /tmp/patch-stt-debug.sh /app/api/server/services/Files/Audio/STTService.js; \
    sh /tmp/patch-stt-keep.sh /app/api/server/services/Files/Audio/STTService.js; \
    chown node:node /app/api/server/services/Files/Audio/STTService.js; \
    rm /tmp/patch-pwa.sh /tmp/patch-shift.sh /tmp/patch-timestamps.sh /tmp/patch-scroll-focus.sh /tmp/patch-images.sh /tmp/patch-tool-images-run.sh /tmp/patch-gemini-order.sh /tmp/patch-websearch.sh /tmp/patch-agents-servertools.sh /tmp/patch-anthropic-container.sh /tmp/patch-servertool-settled.sh /tmp/patch-stt-debug.sh /tmp/patch-stt-keep.sh /tmp/patch-recorder.sh
COPY --chmod=0644 note-capture.js /app/api/server/services/ParleyNoteCapture.js
COPY patch-note-capture.sh /tmp/
RUN sh /tmp/patch-note-capture.sh /app && rm /tmp/patch-note-capture.sh
USER node
