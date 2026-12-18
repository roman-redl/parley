const ENDPOINT = 'Note Capture';
const MODEL = 'note-capture';
const REQUEST_ID = /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/i;

function completion(text) {
  return { completion: [{ type: 'text', text }] };
}

async function captureTurn(req, opts) {
  if (!req?._parleyNoteCapture || !process.env.NOTE_CAPTURE_API_KEY) {
    return completion('Запись недоступна');
  }
  const { text, clientRequestId, responseMessageId, addedConvo } = req.body;
  if (
    opts.isRegenerate ||
    opts.isContinued ||
    opts.isCompaction ||
    opts.isEdited ||
    responseMessageId ||
    addedConvo
  ) {
    return completion('Запись не повторяется. Для новой записи отправьте новое сообщение.');
  }
  if (typeof text !== 'string' || !text.trim() || !REQUEST_ID.test(clientRequestId ?? '')) {
    return completion('Некорректная запись');
  }
  if (opts.abortController?.signal.aborted) {
    return completion('Запись отменена');
  }
  try {
    const response = await fetch('http://note-capture:8001/capture', {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${process.env.NOTE_CAPTURE_API_KEY}`,
        'Content-Type': 'application/json',
      },
      body: JSON.stringify({
        id: clientRequestId,
        text,
        test: req.get('X-Parley-Note-Capture-Test') === '1',
      }),
      // Let an accepted write finish even if the UI disconnects.
      signal: AbortSignal.timeout(120_000),
    });
    const result = await response.json();
    if (typeof result.message === 'string') {
      return completion(result.message);
    }
  } catch {
    // Transport errors can contain request headers. Return a fixed failure message.
  }
  return completion('Сервис записи не ответил');
}

module.exports = { ENDPOINT, MODEL, captureTurn };
