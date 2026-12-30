// Runs the Chrome extension against a mock claude.ai page and a stand-in for the app's listener.
// PW=/path/to/playwright/index.mjs xvfb-run -a node tests/extension.mjs
import http from "node:http";
import fs from "node:fs";
import path from "node:path";
const { chromium } = await import(process.env.PW);
const ext = path.resolve(import.meta.dirname, "../chrome");
const want = fs.readFileSync(path.resolve(ext, "../Sources/ClaudeWatch.swift"), "utf8").match(/chrome-extension:\/\/\w+/)[0];

const got = [];
const srv = http.createServer((q, r) => {
  let b = "";
  q.on("data", (d) => (b += d)).on("end", () => {
    got.push({ origin: q.headers.origin, host: q.headers.host, line: `${q.method} ${q.url}`, headers: Object.keys(q.headers), ...JSON.parse(b || "{}") });
    r.writeHead(204).end();
  });
}).listen(47615, "127.0.0.1");

let fails = 0;
const check = (ok, what) => { if (!ok) fails++; console.log(ok ? "ok   " : "FAIL ", what); };
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const side = (id, title, st) => `<li><a href="/chat/${id}"><span>${title}</span>${st ? `<span role="img" aria-label="${st}"></span>` : ""}</a></li>`;
const page = `<!doctype html><title>Trip plan - Claude</title><nav style="visibility:hidden">${side("s1", "Side one")}${side("s2", "Running")}</nav>
<main><article id="m">SECRET message <button aria-label="Stop">x</button><a href="/chat/zz">z<i aria-label="Running"></i></a></article>
<div id="bar"><button aria-label="Send message">s</button></div></main>`;

const ctx = await chromium.launchPersistentContext("", { headless: false, args: [`--disable-extensions-except=${ext}`, `--load-extension=${ext}`] });
await ctx.route("https://claude.ai/**", (r) => r.fulfill({ contentType: "text/html", body: page }));
await ctx.route("https://example.com/**", (r) => r.fulfill({ contentType: "text/html", body: page }));
console.log("     browser", ctx.browser()?.version() ?? "");
const bar = (p, stop) => p.evaluate((s) => { document.querySelector("#bar").innerHTML = s ? '<button aria-label="Stop response">x</button>' : '<button aria-label="Send message">s</button>'; }, stop);
const lastOf = (t) => got.filter((g) => g.tab === t).at(-1);

const a = await ctx.newPage();
await a.goto("https://claude.ai/chat/aaa"); await sleep(1500);
const ta = got.at(-1)?.tab;
check(got.length === 1 && got[0].chats.length === 1 && !got[0].chats[0].busy, "idle page: one report, open chat only");
check(got[0]?.origin === want && got[0].host === "127.0.0.1:47615" && got[0].line === "POST /claude", "request matches what the app accepts");
check(!got[0]?.headers.includes("cookie"), "no cookies sent");
await bar(a, true); await sleep(1200);
check(lastOf(ta).chats[0].busy && lastOf(ta).chats[0].path === "/chat/aaa" && lastOf(ta).chats[0].title.startsWith("Trip plan"), "stop button means busy");
let n = got.length;
await a.evaluate(async () => { for (let i = 0; i < 200; i++) { document.querySelector("#m").append(" word"); await new Promise((r) => setTimeout(r, 10)); } });
check(got.length === n, "streaming text sends nothing");
await bar(a, false); await sleep(1200);
check(!lastOf(ta).chats[0].busy, "button gone means finished");

await a.evaluate(() => document.querySelector('a[href="/chat/s1"]').insertAdjacentHTML("beforeend", '<span role="img" aria-label="Running"></span>')); await sleep(1200);
let s = lastOf(ta).chats.find((c) => c.path === "/chat/s1");
check(s?.busy && !s.open && s.title === "Side one", "running chat in a collapsed sidebar");
check(!lastOf(ta).chats.some((c) => ["/chat/s2", "/chat/zz"].includes(c.path)), "a chat titled Running and links in messages are ignored");
await a.evaluate(() => document.querySelector('a[href="/chat/s1"] [aria-label]').setAttribute("aria-label", "Unread response")); await sleep(1200);
s = lastOf(ta).chats.find((c) => c.path === "/chat/s1");
check(s && !s.busy, "sidebar chat finished");

const b = await ctx.newPage();
await b.goto("https://claude.ai/chat/bbb"); await bar(b, true); await sleep(1200);
const tb = got.at(-1).tab;
await bar(a, true); await sleep(1500);
check(ta !== tb && lastOf(ta).chats[0].busy && lastOf(tb).chats[0].busy, "two tabs at once, one in the background");
n = got.length; await sleep(21000);
check(got.slice(n).some((g) => g.tab === ta) && got.slice(n).some((g) => g.tab === tb), "busy tabs keep reporting");
await b.close(); await sleep(1000);
check(lastOf(tb).gone === true, "closed tab reported");
await a.goto("https://example.com/"); await sleep(1500);
check(lastOf(ta).gone === true, "leaving claude.ai reported, other sites ignored");
await a.goto("https://claude.ai/chat/aaa"); await sleep(1200);
srv.close(); srv.closeAllConnections(); await bar(a, true); await sleep(1200);
await new Promise((r) => srv.listen(47615, "127.0.0.1", r)); await sleep(21000);
check(lastOf(ta)?.chats?.[0].busy, "catches up after the app was not running");
check(!JSON.stringify(got).includes("SECRET"), "no message text in any report");
await ctx.close(); srv.close();
console.log(fails ? `${fails} failed` : "all passed"); process.exit(fails ? 1 : 0);
