#!/bin/sh
# Hook the v0.8.9 chat turn after authentication and conversation checks, and
# return its acknowledgement through the regular message persistence path.
set -eu
cd "${1:?usage: patch-note-capture.sh APP_DIR}"
node <<'JS'
const fs = require('node:fs');

function replaceOnce(file, before, after) {
  const source = fs.readFileSync(file, 'utf8');
  if (source.split(before).length !== 2) {
    throw new Error(`note capture patch no longer matches ${file}`);
  }
  fs.writeFileSync(file, source.replace(before, after));
}

const captureImport = "require('~/server/services/ParleyNoteCapture')";
replaceOnce(
  'api/server/routes/agents/chat.js',
  '  await AgentController(req, res, next, initializeClient, addTitle);',
  `  const { ENDPOINT, MODEL } = ${captureImport};
  if (req.body?.endpoint !== ENDPOINT && req.params.endpoint !== ENDPOINT) {
    return AgentController(req, res, next, initializeClient, addTitle);
  }
  if (
    !process.env.NOTE_CAPTURE_API_KEY ||
    !process.env.NOTE_CAPTURE_USER_ID ||
    String(req.user?.id) !== process.env.NOTE_CAPTURE_USER_ID
  ) {
    return res.status(403).json({ error: 'Note capture is unavailable for this account' });
  }
  if (req.body.endpoint !== ENDPOINT || req.body.endpointOption?.model_parameters?.model !== MODEL) {
    return res.status(400).json({ error: 'Invalid note capture endpoint or model' });
  }
  req._parleyNoteCapture = true;
  return AgentController(req, res, next, initializeClient, undefined);`,
);

replaceOnce(
  'api/server/controllers/agents/client.js',
  '  async sendCompletion(payload, opts = {}) {',
  `  async sendCompletion(payload, opts = {}) {
    const { ENDPOINT, captureTurn } = ${captureImport};
    if (this.options.endpoint === ENDPOINT || this.options.req?.body?.endpoint === ENDPOINT) {
      return captureTurn(this.options.req, opts);
    }`,
);
JS
