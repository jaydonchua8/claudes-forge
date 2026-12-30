// Runs on claude.ai. Reports which chats are busy, with their titles. Never reads messages.
(() => {
  const STOP = /^\s*(stop|interrupt)( (response|generating|claude|responding))?\s*$/i;
  const RUNNING = /^\s*running\s*$/i;
  const MESSAGE = 'article, [role="article"]';
  const known = new Set(); // chats this page has seen busy, so it can say when they stop
  let last = "";
  let lastScan = 0;
  let timer = 0;
  let beat = 0;

  const shown = (el) => !el.checkVisibility || el.checkVisibility({ visibilityProperty: true });

  function scan() {
    const path = location.pathname;
    const stop = [...document.querySelectorAll("button[aria-label]")].some(
      (b) => STOP.test(b.getAttribute("aria-label")) && !b.closest(MESSAGE) && shown(b));
    const chats = [{ path, title: stop ? document.title : "", busy: stop, open: true }];

    // Sidebar: a running chat's link holds an icon labelled "Running". The sidebar may be collapsed.
    const seen = new Set();
    for (const a of document.querySelectorAll('a[href^="/chat/"], a[href^="/code/"]')) {
      if (a.closest(MESSAGE)) continue;
      const p = a.getAttribute("href").split(/[?#]/)[0];
      const icon = [...a.querySelectorAll("[aria-label]")].some((e) => RUNNING.test(e.getAttribute("aria-label")));
      if (icon) known.add(p);
      if (!known.has(p) || seen.has(p)) continue;
      seen.add(p);
      const title = icon ? a.textContent.replace(/\s*Running\s*$/, "").trim().slice(0, 120) : "";
      chats.push({ path: p, title, busy: icon, open: false });
    }
    return chats;
  }

  function send(msg) {
    try {
      chrome.runtime.sendMessage(msg).catch(() => {});
    } catch {
      // The extension was reloaded or removed: this copy is done.
      observer.disconnect();
      clearTimeout(timer);
      clearInterval(beat);
    }
  }

  function update(force) {
    clearTimeout(timer);
    timer = 0;
    lastScan = Date.now();
    const chats = scan();
    const now = JSON.stringify(chats);
    if (now === last && !(force && chats.some((c) => c.busy))) return;
    last = now;
    send({ chats });
  }

  // Replies change the page many times a second. Look at most twice a second.
  function changed() {
    if (timer) return;
    const wait = 500 - (Date.now() - lastScan);
    if (wait <= 0) update(false);
    else timer = setTimeout(() => update(false), wait);
  }

  const observer = new MutationObserver(changed);
  observer.observe(document.documentElement, {
    subtree: true, childList: true, attributes: true, attributeFilter: ["aria-label", "href"],
  });
  beat = setInterval(() => update(true), 20000);
  addEventListener("pagehide", () => { last = ""; send({ gone: true }); });
  addEventListener("pageshow", (e) => { if (e.persisted) update(true); });
  update(false);
})();
