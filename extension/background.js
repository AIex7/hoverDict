import { api, getSettings } from "./defaults.js";

const NATIVE_APP_ID = "com.local.JitendexHoverLookup";

api.runtime.onMessage.addListener((message, _sender, sendResponse) => {
  if (!message || !message.type) return false;

  if (message.type === "GET_SETTINGS") {
    getSettings()
      .then((settings) => sendResponse({ ok: true, settings }))
      .catch((err) =>
        sendResponse({ ok: false, error: err instanceof Error ? err.message : String(err) })
      );
    return true;
  }

  if (message.type === "LOOKUP_AT") {
    const text = String(message.text || "");
    if (!text) {
      sendResponse({ ok: true, match: null });
      return false;
    }

    // Call the bundled native Swift SQLite3 handler (zero servers needed).
    if (!api.runtime?.sendNativeMessage) {
      sendResponse({ ok: false, error: "Native messaging unavailable." });
      return false;
    }

    api.runtime
      .sendNativeMessage(NATIVE_APP_ID, {
        action: "lookup",
        text,
        cursor: Number(message.cursor) || 0
      })
      .then((res) => sendResponse(res || { ok: true, match: null }))
      .catch((err) =>
        sendResponse({
          ok: false,
          error: err instanceof Error ? err.message : String(err)
        })
      );
    return true;
  }

  return false;
});
