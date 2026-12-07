#!/usr/bin/env node
// Runs on the cloud machine, next to the cloud browser. Opens one page in a
// throwaway browser context, loads a URL, and reports whether Cloudflare put a
// challenge (or a block) in front of it. Results are one JSON line on stdout;
// the wrapper on the Mac collects them into cloud-browser-timing.log.
//
//   node cloud-browser-probe.mjs <url> [--visits 2] [--wait 7]
//   node cloud-browser-probe.mjs --env
//
// --env reports the browser's exit IP and fingerprint (user agent, time zone,
// languages, screen, fonts-adjacent fields) without visiting a test site.
//
// A fresh browser context per run keeps cf_clearance and other cookies from
// making a later visit look better than a first one. Chrome itself is the app's
// running browser, so its proxy, language, time zone and window size are
// whatever the current app build launched it with.

const CDP_PORT = Number(process.env.NOTCHI_CDP_PORT || 9333);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

const args = process.argv.slice(2);
const flag = (name, fallback) => {
  const i = args.indexOf(name);
  return i >= 0 && args[i + 1] !== undefined ? args[i + 1] : fallback;
};
const envMode = args.includes('--env');
const url = envMode ? 'https://api.ipify.org?format=json' : args.find((a) => !a.startsWith('--'));
const visits = Math.max(1, Number(flag('--visits', 2)));
const waitMs = Math.max(2000, Number(flag('--wait', 7)) * 1000);

if (!envMode && !url) {
  console.error('usage: cloud-browser-probe.mjs <url> [--visits 2] [--wait 7] | --env');
  process.exit(2);
}

class Conn {
  constructor(ws) {
    this.ws = ws;
    this.id = 0;
    this.pending = new Map();
    this.handlers = new Set();
    this.closed = false;
    ws.addEventListener('message', (ev) => {
      let msg;
      try { msg = JSON.parse(ev.data); } catch { return; }
      if (msg.id && this.pending.has(msg.id)) {
        const { resolve, reject, timer } = this.pending.get(msg.id);
        clearTimeout(timer);
        this.pending.delete(msg.id);
        msg.error ? reject(new Error(msg.error.message)) : resolve(msg.result);
      } else if (msg.method) {
        for (const h of this.handlers) h(msg);
      }
    });
    ws.addEventListener('close', () => {
      this.closed = true;
      for (const { reject, timer } of this.pending.values()) {
        clearTimeout(timer);
        reject(new Error('CDP connection closed'));
      }
      this.pending.clear();
    });
  }

  send(method, params = {}, timeout = 15000) {
    if (this.closed) return Promise.reject(new Error('CDP connection closed'));
    const id = ++this.id;
    this.ws.send(JSON.stringify({ id, method, params }));
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        if (this.pending.delete(id)) reject(new Error(`${method} timed out after ${timeout / 1000}s`));
      }, timeout);
      this.pending.set(id, { resolve, reject, timer });
    });
  }

  on(fn) { this.handlers.add(fn); return () => this.handlers.delete(fn); }
  close() { try { this.ws.close(); } catch {} }
}

function connect(wsUrl, timeout = 10000) {
  return new Promise((resolve, reject) => {
    const ws = new WebSocket(wsUrl);
    const timer = setTimeout(() => { try { ws.close(); } catch {} reject(new Error('CDP connect timed out')); }, timeout);
    ws.addEventListener('open', () => { clearTimeout(timer); resolve(new Conn(ws)); }, { once: true });
    ws.addEventListener('error', () => { clearTimeout(timer); reject(new Error(`could not connect to ${wsUrl}`)); }, { once: true });
  });
}

async function json(path, timeout = 3000) {
  const r = await fetch(`http://127.0.0.1:${CDP_PORT}${path}`, { signal: AbortSignal.timeout(timeout) });
  return r.json();
}

const SNAPSHOT = `(() => {
  const body = document.body ? document.body.innerText || '' : '';
  return {
    title: document.title || '',
    url: location.href,
    ready: document.readyState,
    bodyLength: body.length,
    text: body.slice(0, 4000),
    challengeSelector: (() => {
      const sels = ['#challenge-form', '#challenge-stage', '#challenge-running', '#cf-challenge-running',
        '#cf-please-wait', '.cf-browser-verification'];
      for (const s of sels) if (document.querySelector(s)) return s;
      return '';
    })(),
    turnstile: !!document.querySelector('.cf-turnstile,[name="cf-turnstile-response"],iframe[src*="challenges.cloudflare.com"]'),
  };
})()`;

const FINGERPRINT = `(() => ({
  userAgent: navigator.userAgent,
  platform: navigator.platform || '',
  language: navigator.language || '',
  languages: navigator.languages || [],
  timeZone: (Intl.DateTimeFormat().resolvedOptions() || {}).timeZone || '',
  screen: [screen.width, screen.height],
  viewport: [innerWidth, innerHeight],
  devicePixelRatio: devicePixelRatio,
  hardwareConcurrency: navigator.hardwareConcurrency || 0,
  deviceMemory: navigator.deviceMemory || 0,
  webdriver: !!navigator.webdriver,
  chromeObject: !!window.chrome,
  plugins: navigator.plugins ? navigator.plugins.length : 0,
}))()`;

function header(headers, name) {
  if (!headers) return '';
  for (const [k, v] of Object.entries(headers)) {
    if (k.toLowerCase() === name) return String(v);
  }
  return '';
}

function challengeSignals(page) {
  const title = (page.title || '').toLowerCase();
  const text = (page.text || '').toLowerCase();
  const titleHit = /^(just a moment|attention required|checking your browser|verifying you are human|please wait|security check|one more step|access denied)/.test(title);
  const textHit = /(enable javascript and cookies to continue|checking your browser before accessing|verify you are human|verifying you are human|checking if the site connection is secure|needs to review the security of your connection|complete the security check|please turn javascript on and reload|cf-browser-verification)/.test(text);
  return { titleHit, textHit };
}

function sameDocument(a, b) {
  try {
    const x = new URL(a);
    const y = new URL(b);
    return x.origin === y.origin && x.pathname.replace(/\/$/, '') === y.pathname.replace(/\/$/, '');
  } catch {
    return a === b;
  }
}

function classify(page, doc) {
  const status = doc ? doc.status : 0;
  const mitigated = header(doc && doc.headers, 'cf-mitigated').toLowerCase();
  const { titleHit, textHit } = challengeSignals(page);
  const text = (page.text || '').toLowerCase();
  const blockedText = /(sorry, you have been blocked|you have been blocked|error 1020|access denied|attention required)/.test(text)
    || /^attention required/.test((page.title || '').toLowerCase());

  if (mitigated === 'challenge') return 'challenge';
  if (titleHit || textHit) return 'challenge';
  if (page.challengeSelector) return 'challenge';
  if (blockedText) return 'blocked';
  // A 4xx on the document is not a block when the page behind it rendered:
  // browserscan.net answers 400 to this browser and still draws its full page.
  if (status >= 400 && page.bodyLength < 1500) return 'blocked';
  return 'ok';
}

async function openPage(browser, browserContextId) {
  const { targetId } = await browser.send('Target.createTarget', { url: 'about:blank', browserContextId });
  let info = null;
  for (let i = 0; i < 40; i++) {
    const list = await json('/json/list').catch(() => []);
    info = list.find((t) => t.id === targetId);
    if (info && info.webSocketDebuggerUrl) break;
    await sleep(100);
  }
  if (!info || !info.webSocketDebuggerUrl) throw new Error('the new tab did not expose a CDP socket');
  const page = await connect(info.webSocketDebuggerUrl);
  await page.send('Page.enable');
  await page.send('Network.enable');
  await page.send('Runtime.enable');
  return { page, targetId };
}

async function evaluate(page, expression, timeout = 5000) {
  const r = await page.send('Runtime.evaluate', { expression, returnByValue: true, awaitPromise: true }, timeout);
  if (r.exceptionDetails) throw new Error(r.exceptionDetails.exception?.description || r.exceptionDetails.text);
  return r.result.value;
}

async function visit(page, targetUrl, budgetMs) {
  // Every listener is scoped to this navigation. A new listener per visit
  // avoids a stale document response from the previous visit deciding the verdict.
  const documents = [];
  let loadFired = false;
  const off = page.on((m) => {
    if (m.method === 'Network.responseReceived' && m.params.type === 'Document') {
      const r = m.params.response;
      documents.push({ url: r.url, status: r.status, headers: r.headers || {} });
    }
    if (m.method === 'Page.loadEventFired') loadFired = true;
    if (m.method === 'Page.javascriptDialogOpening') {
      page.send('Page.handleJavaScriptDialog', { accept: true }).catch(() => {});
    }
  });

  const started = Date.now();
  let navError = '';
  try {
    const nav = await page.send('Page.navigate', { url: targetUrl }, 20000);
    if (nav.errorText) navError = nav.errorText;
  } catch (e) {
    navError = e.message;
  }

  let pageState = null;
  let lastSignature = '';
  let stable = 0;
  while (Date.now() - started < budgetMs + 8000) {
    await sleep(600);
    try { pageState = await evaluate(page, SNAPSHOT); } catch { continue; }
    const signals = challengeSignals(pageState);
    const challenged = signals.titleHit || signals.textHit || !!pageState.challengeSelector;
    const signature = `${pageState.title}|${pageState.ready}|${pageState.bodyLength}`;
    if (pageState.ready === 'complete' && !challenged) {
      stable = signature === lastSignature ? stable + 1 : 0;
      lastSignature = signature;
      // Let a delayed challenge appear: at least 2.4 s on the page, then two
      // quiet samples. A challenge that has shown itself keeps waiting for the
      // budget, because Cloudflare sometimes clears it after a few seconds.
      if (stable >= 2 && Date.now() - started >= 2400) break;
    } else {
      stable = 0;
      lastSignature = signature;
    }
    if (Date.now() - started >= budgetMs) break;
  }

  off();
  const pageForVerdict = pageState || { title: '', url: navError ? targetUrl : targetUrl, ready: 'loading', bodyLength: 0, text: '', challengeDom: false };
  // A challenge page can carry a cross-origin Turnstile iframe whose own
  // document response arrives last. Keep the response for the page itself, not
  // whatever frame reported after it.
  const doc = documents.filter((d) => sameDocument(d.url, pageForVerdict.url || targetUrl)).pop()
    || documents.pop()
    || null;
  const verdict = navError && !pageState ? 'error' : classify(pageForVerdict, doc);
  const elapsedMs = Date.now() - started;
  return {
    verdict,
    status: doc ? doc.status : 0,
    cfMitigated: header(doc && doc.headers, 'cf-mitigated'),
    server: header(doc && doc.headers, 'server'),
    title: pageForVerdict.title || '',
    url: pageForVerdict.url || targetUrl,
    ready: pageForVerdict.ready || '',
    bodyLength: pageForVerdict.bodyLength || 0,
    snippet: (pageForVerdict.text || '').replace(/\s+/g, ' ').trim().slice(0, 180),
    challengeSelector: pageForVerdict.challengeSelector || '',
    turnstile: !!pageForVerdict.turnstile,
    loaded: loadFired,
    error: navError || '',
    elapsedMs,
  };
}

async function main() {
  const version = await json('/json/version');
  const browser = await connect(version.webSocketDebuggerUrl);
  const { browserContextId } = await browser.send('Target.createBrowserContext', { disposeOnDetach: false });
  const { page, targetId } = await openPage(browser, browserContextId);

  try {
    if (envMode) {
      let egress = null;
      let egressError = '';
      try {
        await page.send('Page.navigate', { url: 'https://api.ipify.org?format=json' }, 20000);
        for (let i = 0; i < 25; i++) {
          await sleep(500);
          const body = await evaluate(page, 'document.body ? document.body.innerText : ""').catch(() => '');
          const trimmed = (body || '').trim();
          if (/^\{/.test(trimmed)) {
            try { egress = JSON.parse(trimmed).ip || null; } catch {}
            if (egress) break;
          } else if (/^\d{1,3}(\.\d{1,3}){3}$/.test(trimmed)) {
            egress = trimmed; break;
          }
        }
        if (!egress) {
          await page.send('Page.navigate', { url: 'https://ifconfig.me/ip' }, 20000);
          for (let i = 0; i < 20; i++) {
            await sleep(500);
            const body = await evaluate(page, 'document.body ? document.body.innerText : ""').catch(() => '');
            const trimmed = (body || '').trim();
            if (/^\d{1,3}(\.\d{1,3}){3}$/.test(trimmed)) { egress = trimmed; break; }
          }
        }
      } catch (e) {
        egressError = e.message;
      }
      const fingerprint = await evaluate(page, FINGERPRINT).catch(() => null);
      const result = { mode: 'env', egress, egressError, fingerprint, browser: version.Browser || '' };
      process.stdout.write(`PROBE-JSON ${JSON.stringify(result)}\n`);
      return;
    }

    const pageResults = [];
    for (let i = 0; i < visits; i++) {
      const r = await visit(page, url, waitMs);
      r.visit = i + 1;
      pageResults.push(r);
      if (i + 1 < visits) await sleep(800);
    }
    const result = {
      mode: 'site',
      url,
      finalUrl: pageResults[pageResults.length - 1].url,
      browser: version.Browser || '',
      visits: pageResults,
    };
    process.stdout.write(`PROBE-JSON ${JSON.stringify(result)}\n`);
  } finally {
    await browser.send('Target.closeTarget', { targetId }).catch(() => {});
    await browser.send('Target.disposeBrowserContext', { browserContextId }).catch(() => {});
    page.close();
    browser.close();
  }
}

main().catch((e) => {
  process.stdout.write(`PROBE-JSON ${JSON.stringify({ mode: 'error', error: e.message, url })}\n`);
  process.exit(1);
});
