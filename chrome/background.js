// Passes reports to the Claude's Forge app on this Mac. Nothing goes anywhere else.
const APP = "http://127.0.0.1:47615/claude";
let queue = Promise.resolve();

function post(body) {
  queue = queue.then(() =>
    fetch(APP, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(body),
      credentials: "omit",
      signal: AbortSignal.timeout(3000),
    }).catch(() => {}) // the app is not running
  );
  return queue;
}

chrome.runtime.onMessage.addListener((msg, sender, reply) => {
  if (sender.id !== chrome.runtime.id || !sender.tab) return;
  const tab = sender.tab.id;
  post(msg.gone ? { tab, gone: true } : { tab, chats: msg.chats }).then(() => reply());
  return true; // keeps this worker awake until the report is sent
});

chrome.tabs.onRemoved.addListener((tab) => post({ tab, gone: true }));
