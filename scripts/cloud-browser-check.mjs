#!/usr/bin/env node
// Challenge check for the cloud browser.
//
// Visits a fixed list of Cloudflare-fronted sites (plus nowsecure.nl and
// browserscan.net) twice each on the cloud machine, records whether a
// challenge or block page appeared in cloud-browser-timing.log, and compares
// two runs.
//
//   ./scripts/cloud-browser-check.mjs run --label step1-cloud
//   ./scripts/cloud-browser-check.mjs run --label step1-mac
//   ./scripts/cloud-browser-check.mjs compare step1-cloud step1-mac
//   ./scripts/cloud-browser-check.mjs list
//
// Run it before and after a change to CloudMachine.swift. The run uses the
// app's own CDP bridge on the machine, so the browser's proxy, time zone,
// language and window size are what the current source launches; the test
// page itself gets a fresh browser context so old cf_clearance cookies do not
// hide a challenge.
//
// If "Route browser via this Mac" is on, the app must already have started its
// relay: make one cloud-browser request in Notchi with the setting on, then
// run this. The check reports the browser's real exit IP, so a relay that fell
// back to the machine's own network is visible instead of being assumed away.

import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(HERE, '..');
const API_BASE = 'https://api.instabox.sh';
const SETTINGS_DOMAIN = 'com.notchglass.app';
const LOG_PATH = path.join(os.homedir(), 'Library', 'Caches', 'Notchi', 'cloud-browser-timing.log');
const JSON_PREFIX = 'CLOUD-BROWSER-CHECK-JSON ';
const BRIDGE_SOURCE = path.join(ROOT, 'NotchGlass', 'Sources', 'CloudMachine.swift');
const PROBE_SOURCE = path.join(HERE, 'cloud-browser-probe.mjs');

// Fixed list. Twenty sites behind Cloudflare, chosen to span "loads fine" to
// "challenge every time" from a datacenter IP, plus the two bot-detection
// pages. Do not reorder: the log is compared by host, but a stable order
// makes two runs readable side by side.
const SITES = [
  'https://www.quora.com/',
  'https://www.glassdoor.com/',
  'https://www.namecheap.com/',
  'https://www.artstation.com/',
  'https://www.curseforge.com/',
  'https://www.upwork.com/',
  'https://www.indeed.com/',
  'https://www.udemy.com/',
  'https://www.npmjs.com/',
  'https://medium.com/',
  'https://www.newegg.com/',
  'https://www.doordash.com/',
  'https://www.epicgames.com/',
  'https://www.codepen.io/',
  'https://www.chess.com/',
  'https://www.digitalocean.com/',
  'https://www.replit.com/',
  'https://www.substack.com/',
  'https://www.discord.com/',
  'https://www.patreon.com/',
  'https://nowsecure.nl/',
  'https://www.browserscan.net/',
];

const argv = process.argv.slice(2);
const command = argv[0] || 'help';
const rest = argv.slice(1);

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

function fail(message) {
  console.error(`error: ${message}`);
  process.exit(1);
}

function option(name, fallback) {
  const i = rest.indexOf(name);
  if (i < 0) return fallback;
  const value = rest[i + 1];
  if (value === undefined || value.startsWith('--')) fail(`${name} needs a value`);
  return value;
}

function flag(name) {
  return rest.includes(name);
}

function defaultsRead(key, domain = SETTINGS_DOMAIN) {
  try {
    return execFileSync('defaults', ['read', domain, key], {
      encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'],
    }).trim();
  } catch {
    return '';
  }
}

function runLocal(cmd, args, timeout = 10000) {
  try {
    return execFileSync(cmd, args, { encoding: 'utf8', timeout, stdio: ['ignore', 'pipe', 'pipe'] }).trim();
  } catch {
    return '';
  }
}

// MARK: - InstaBox API

let apiKey = '';
let machineId = '';

async function api(method, apiPath, { body, query, raw, timeoutMs = 120000, attempts = 4 } = {}) {
  const url = new URL(API_BASE + apiPath);
  for (const [k, v] of Object.entries(query || {})) url.searchParams.set(k, v);

  let lastError = null;
  for (let attempt = 0; attempt < attempts; attempt++) {
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), timeoutMs);
    try {
      const headers = { 'X-API-Key': apiKey };
      let payload;
      if (raw !== undefined) {
        payload = raw;
        headers['Content-Type'] = 'application/octet-stream';
      } else if (body !== undefined) {
        payload = JSON.stringify(body);
        headers['Content-Type'] = 'application/json';
      }
      const response = await fetch(url, { method, headers, body: payload, signal: controller.signal });
      const text = await response.text();
      if (!response.ok) {
        let detail = text.slice(0, 300);
        try {
          const parsed = JSON.parse(text);
          detail = parsed?.error?.message || parsed?.message || detail;
        } catch {}
        const error = new Error(`${method} ${apiPath} → ${response.status}: ${detail}`);
        error.status = response.status;
        if ([409, 429, 503].includes(response.status) && attempt + 1 < attempts) {
          lastError = error;
          await sleep(1000 * (attempt + 1));
          continue;
        }
        throw error;
      }
      return text ? JSON.parse(text) : {};
    } catch (e) {
      if (e.name === 'AbortError') lastError = new Error(`${method} ${apiPath} timed out after ${Math.round(timeoutMs / 1000)}s`);
      else lastError = e;
      if (e.status && ![409, 429, 503].includes(e.status)) throw e;
      if (attempt + 1 >= attempts) break;
      await sleep(1000 * (attempt + 1));
    } finally {
      clearTimeout(timer);
    }
  }
  throw lastError || new Error(`${method} ${apiPath} failed`);
}

async function execRemote(cmd, envs = {}, timeoutSeconds = 60) {
  const reply = await api('POST', `/v1/machines/${machineId}/exec`, {
    body: { cmd, timeoutSeconds, envs },
    timeoutMs: timeoutSeconds * 1000 + 90000,
  });
  let output = reply.stdout || '';
  if (reply.stderr) output += (output && !output.endsWith('\n') ? '\n' : '') + reply.stderr;
  return {
    output,
    exitCode: typeof reply.exitCode === 'number' ? reply.exitCode : -1,
    timedOut: reply.timedOut === true,
  };
}

async function uploadRemote(filePath, content) {
  await api('PUT', `/v1/machines/${machineId}/files`, {
    query: { path: filePath, parents: 'true' },
    raw: content,
    timeoutMs: 120000,
  });
}

async function resolveMachine() {
  apiKey = process.env.INSTABOX_API_KEY || defaultsRead('api_key.instabox');
  if (!apiKey) fail('no InstaBox key. Set INSTABOX_API_KEY or connect the cloud machine in Notchi.');
  machineId = process.env.INSTABOX_MACHINE_ID || defaultsRead('instabox.machineID');
  if (!machineId) {
    const reply = await api('GET', '/v1/machines', { query: { metadata: 'app:notchi' } });
    machineId = reply.machines?.[0]?.id || '';
  }
  if (!machineId) fail('no cloud machine on this account. Turn the cloud machine on in Notchi once.');
  try {
    await api('GET', `/v1/machines/${machineId}`, { timeoutMs: 120000 });
  } catch (e) {
    fail(`the cloud machine ${machineId} is not reachable: ${e.message}`);
  }
}

// MARK: - Browser bridge

// CloudMachine.swift carries the CDP bridge as a raw Swift string. The machine
// runs a copy the app wrote on its last browser call; after a reinstall that
// copy is stale, so the check uploads the current source before starting the
// browser. Without this the test would measure the previous build.
function extractBridge() {
  const source = fs.readFileSync(BRIDGE_SOURCE, 'utf8');
  const enumIndex = source.indexOf('enum CloudBrowserCDP');
  if (enumIndex < 0) throw new Error('enum CloudBrowserCDP not found in CloudMachine.swift');
  const marker = 'private static let script = #"""';
  const start = source.indexOf(marker, enumIndex);
  if (start < 0) throw new Error('the CloudBrowserCDP bridge script was not found');
  const bodyStart = start + marker.length + 1;
  const end = source.indexOf('\n"""#', bodyStart);
  if (end < 0) throw new Error('the CloudBrowserCDP bridge script has no closing delimiter');
  const body = source.slice(bodyStart, end);
  if (body.includes('\\#(')) throw new Error('the bridge script contains Swift interpolation; extend extractBridge()');
  return body.endsWith('\n') ? body : body + '\n';
}

async function ensureBridge() {
  const home = await remoteHome();
  // The probe lives only in this repo, so it is uploaded every run; the machine
  // keeps no second copy to drift.
  await uploadRemote(`${home}/.notchi/cloud-browser-probe.mjs`, fs.readFileSync(PROBE_SOURCE));
  if (flag('--no-sync-bridge')) {
    const check = await execRemote('test -f "$HOME/.notchi/cdp-bridge.mjs" && echo yes || echo no', {}, 15);
    if (!check.output.includes('yes')) fail('the machine has no cdp-bridge.mjs. Make one cloud-browser request in Notchi, then rerun.');
    return;
  }
  await uploadRemote(`${home}/.notchi/cdp-bridge.mjs`, extractBridge());
}

let cachedHome = '';
async function remoteHome() {
  if (cachedHome) return cachedHome;
  const reply = await execRemote('printf %s "$HOME"', {}, 15);
  cachedHome = reply.output.trim() || '/data/home';
  return cachedHome;
}

function macTimeZone() {
  try {
    const target = fs.readlinkSync('/etc/localtime');
    const match = target.match(/zoneinfo\/(.+)$/);
    if (match) return match[1];
  } catch {}
  return Intl.DateTimeFormat().resolvedOptions().timeZone || 'UTC';
}

// Mirrors CloudBrowserCDP.macBrowserLocale(): the machine's Chrome is launched
// with these values, so the check has to hand the bridge the same ones the app
// would.
function macLocale() {
  let raw = [];
  const out = runLocal('defaults', ['read', '-g', 'AppleLanguages']);
  if (out) raw = [...out.matchAll(/"([^"]+)"/g)].map((m) => m[1]);
  if (!raw.length) raw = [Intl.DateTimeFormat().resolvedOptions().locale || 'en-US'];

  const tagOf = (identifier) => {
    const parts = identifier.replace(/_/g, '-').split('-');
    const language = (parts[0] || 'en').toLowerCase();
    const script = parts.find((p) => /^[A-Z][a-z]{3}$/.test(p)) || '';
    const region = parts.find((p) => /^[A-Z]{2}$/.test(p)) || '';
    if (region) return `${language}-${region}`;
    if (language === 'zh' && script === 'Hans') return 'zh-CN';
    if (language === 'zh' && script === 'Hant') return 'zh-TW';
    return language;
  };

  const tags = [];
  for (const identifier of raw.slice(0, 3)) {
    const tag = tagOf(identifier);
    if (!tags.includes(tag)) tags.push(tag);
    const base = tag.split('-')[0];
    if (!tags.includes(base)) tags.push(base);
  }
  if (!tags.length) tags.push('en-US', 'en');

  const primary = tags[0];
  const accept = [primary];
  let quality = 0.9;
  for (const tag of tags.slice(1)) {
    accept.push(`${tag};q=${Math.max(0.1, quality).toFixed(1)}`);
    quality -= 0.1;
  }
  return { language: primary, accept: accept.join(',') };
}

async function startBrowser({ proxyOn, restart }) {
  if (restart) {
    await execRemote(
      'pkill -f "user-data-dir=$HOME/.notchi/chromium" 2>/dev/null || true; sleep 1; rm -f /tmp/notchi-cdp-launch-cfg.json',
      {},
      20,
    );
  }

  const locale = macLocale();
  const timeZone = macTimeZone();
  const bridgeEnv = {
    NOTCHI_CU: JSON.stringify({ op: 'state' }),
    NOTCHI_BROWSER_TZ: timeZone,
    NOTCHI_BROWSER_LANG: locale.language,
    NOTCHI_BROWSER_ACCEPT_LANG: locale.accept,
    NOTCHI_BROWSER_PROXY_WANTED: proxyOn ? '1' : '0',
    NOTCHI_BROWSER_PROXY: proxyOn ? 'socks5://127.0.0.1:1080' : '',
  };

  const reply = await execRemote('node "$HOME/.notchi/cdp-bridge.mjs" run', bridgeEnv, 180);
  if (reply.timedOut) fail('the cloud browser did not finish starting within 180s. See /tmp/notchi-chromium.log on the machine.');
  const text = reply.output.trim();
  if (reply.exitCode !== 0 || /^Error:/m.test(text) || /did not start/i.test(text)) {
    fail(`the cloud browser did not start:\n${text.slice(-1200)}`);
  }
  return { timeZone, ...locale };
}

// MARK: - Snapshot

async function probeEnvironment() {
  const reply = await execRemote('node "$HOME/.notchi/cloud-browser-probe.mjs" --env', {}, 90);
  const line = reply.output.split('\n').reverse().find((l) => l.startsWith('PROBE-JSON '));
  if (!line) throw new Error(`the environment probe returned no result:\n${reply.output.slice(-800)}`);
  return JSON.parse(line.slice('PROBE-JSON '.length));
}

async function machineSnapshot() {
  const script = [
    'printf "arch=%s\\n" "$(uname -m)"',
    'printf "kernel=%s\\n" "$(uname -r)"',
    'printf "timezone=%s\\n" "$(cat /etc/timezone 2>/dev/null || date +%Z)"',
    'printf "machine_ip=%s\\n" "$(curl -s -m 8 https://api.ipify.org || true)"',
    'printf "fonts=%s\\n" "$(fc-list 2>/dev/null | wc -l)"',
    'printf "cjk_fonts=%s\\n" "$(fc-list :lang=zh 2>/dev/null | wc -l)"',
    'printf "xvfb=%s\\n" "$(xdpyinfo -display :1 2>/dev/null | awk \'/dimensions:/{print $2; exit}\')"',
    'printf "chrome_args=%s\\n" "$(ps -eo args 2>/dev/null | grep "remote-debugging-port=9333" | grep -v grep | head -1)"',
    'printf "relay=%s\\n" "$(cat /tmp/notchi-relay-status.json 2>/dev/null || true)"',
  ].join('; ');
  const reply = await execRemote(script, {}, 45);
  const snapshot = {};
  for (const line of reply.output.split('\n')) {
    const i = line.indexOf('=');
    if (i > 0) snapshot[line.slice(0, i).trim()] = line.slice(i + 1).trim();
  }
  const args = snapshot.chrome_args || '';
  const pick = (name) => (args.match(new RegExp(`${name}=([^ ]+)`)) || [])[1] || '';
  snapshot.proxy_flag = pick('--proxy-server');
  snapshot.lang_flag = pick('--lang');
  snapshot.window_flag = pick('--window-size');
  return snapshot;
}

function macEgress() {
  return runLocal('curl', ['-s', '-m', '8', 'https://api.ipify.org'], 10000);
}

// MARK: - Run

function hostOf(url) {
  try { return new URL(url).hostname.replace(/^www\./, ''); } catch { return url; }
}

function shellQuote(value) {
  return `'${String(value).replace(/'/g, `'\\''`)}'`;
}

function verdictCode(verdict) {
  switch (verdict) {
    case 'challenge': return 'CH';
    case 'blocked': return 'BL';
    case 'error': return 'ER';
    default: return 'OK';
  }
}

function challengedCount(result) {
  return (result.visits || []).filter((v) => v.verdict === 'challenge').length;
}

function summarise(results) {
  let challengedSites = 0;
  let challengedVisits = 0;
  let blockedVisits = 0;
  let okVisits = 0;
  let errorVisits = 0;
  let visits = 0;
  for (const result of results) {
    const list = result.visits || [];
    visits += list.length;
    let any = false;
    for (const visit of list) {
      if (visit.verdict === 'challenge') { challengedVisits++; any = true; }
      else if (visit.verdict === 'blocked') blockedVisits++;
      else if (visit.verdict === 'error') errorVisits++;
      else okVisits++;
    }
    if (any) challengedSites++;
  }
  return { sites: results.length, visits, challengedSites, challengedVisits, blockedVisits, okVisits, errorVisits };
}

async function run() {
  const label = option('--label', `check-${new Date().toISOString().replace(/[-:]/g, '').slice(0, 15)}Z`);
  const note = option('--note', '');
  const visits = Math.max(1, Number(option('--visits', '2')) || 2);
  const wait = Math.max(2, Number(option('--wait', '7')) || 7);
  const only = option('--only', '');
  const restart = !flag('--no-restart');
  const proxyOn = defaultsRead('cloud.browserMacProxy') === '1';

  await resolveMachine();
  if (proxyOn) {
    const relay = await execRemote("(timeout 3 bash -c '</dev/tcp/127.0.0.1/1080') >/dev/null 2>&1 && echo open || echo closed", {}, 10);
    if (!relay.output.includes('open')) {
      fail('"Route browser via this Mac" is on, but the relay on the machine is not running. Make one '
        + 'cloud-browser request in Notchi with the setting on, then run this check again.');
    }
  }

  console.log('preparing the cloud browser…');
  await ensureBridge();
  const locale = await startBrowser({ proxyOn, restart });

  process.stdout.write('probing browser environment… ');
  const environment = await probeEnvironment();
  const machine = await machineSnapshot();
  const macIp = macEgress();
  const fingerprint = environment.fingerprint || {};
  const browserIp = environment.egress || '';
  const machineIp = machine.machine_ip || '';
  const scenario = !proxyOn ? 'cloud-direct'
    : browserIp && machineIp && browserIp === machineIp ? 'mac-relay-fallback'
    : 'mac-relay';
  console.log('done');
  console.log(`  scenario ${scenario}`);
  console.log(`  browser exit ${browserIp || 'unknown'}  machine ${machineIp || 'unknown'}  Mac ${macIp || 'unknown'}`);
  console.log(`  ${environment.browser || 'unknown browser'}  tz ${fingerprint.timeZone || '?'}  lang ${(fingerprint.languages || []).join(',') || '?'}  screen ${(fingerprint.screen || []).join('x') || '?'}`);
  if (scenario === 'mac-relay-fallback') {
    console.log('  warning: the relay is running but the browser exited from the machine IP; the Mac tunnel fell back.');
  }

  const sites = only
    ? SITES.filter((url) => hostOf(url).includes(only))
    : SITES;
  if (!sites.length) fail(`--only ${only} matched no site`);

  const results = [];
  for (let i = 0; i < sites.length; i++) {
    const url = sites[i];
    const host = hostOf(url);
    const prefix = `[${String(i + 1).padStart(2)}/${sites.length}] ${host.padEnd(26)}`;
    process.stdout.write(`${prefix} `);
    const timeout = Math.max(90, visits * (wait + 18) + 30);
    let result;
    try {
      const reply = await execRemote(
        `node "$HOME/.notchi/cloud-browser-probe.mjs" ${shellQuote(url)} --visits ${visits} --wait ${wait}`,
        {},
        timeout,
      );
      const line = reply.output.split('\n').reverse().find((l) => l.startsWith('PROBE-JSON '));
      if (!line) throw new Error(reply.timedOut ? `timed out after ${timeout}s` : `no result:\n${reply.output.slice(-400)}`);
      result = JSON.parse(line.slice('PROBE-JSON '.length));
      if (result.mode === 'error') throw new Error(result.error || 'probe failed');
    } catch (e) {
      result = { mode: 'site', url, finalUrl: url, visits: [{ verdict: 'error', status: 0, title: '', error: e.message }] };
    }
    results.push({
      url,
      host,
      finalUrl: result.finalUrl || url,
      visits: (result.visits || []).map((v) => ({
        verdict: v.verdict,
        status: v.status,
        title: v.title || '',
        server: v.server || '',
        cfMitigated: v.cfMitigated || '',
        turnstile: !!v.turnstile,
        snippet: v.snippet || '',
        elapsedMs: v.elapsedMs || 0,
        error: v.error || '',
      })),
    });
    const counts = `${verdictCode(result.visits?.[0]?.verdict)} ${challengedCount(result)}/${result.visits?.length || 0}`;
    const title = (result.visits?.[0]?.title || result.visits?.[0]?.error || '').replace(/\s+/g, ' ').slice(0, 44);
    console.log(`${counts.padEnd(8)} ${title}`);
  }

  const summary = summarise(results);
  const timestamp = new Date().toISOString();
  const record = {
    version: 1,
    label,
    note,
    timestamp,
    scenario,
    proxySetting: proxyOn,
    browser: environment.browser || '',
    egress: { browser: browserIp, machine: machineIp, mac: macIp },
    fingerprint: {
      userAgent: fingerprint.userAgent || '',
      timeZone: fingerprint.timeZone || '',
      language: fingerprint.language || '',
      languages: fingerprint.languages || [],
      screen: fingerprint.screen || [],
      viewport: fingerprint.viewport || [],
      webdriver: !!fingerprint.webdriver,
      chromeObject: !!fingerprint.chromeObject,
      plugins: fingerprint.plugins || 0,
    },
    launchedWith: { timeZone: locale.timeZone, language: locale.language, acceptLanguage: locale.accept, proxy: proxyOn ? 'socks5://127.0.0.1:1080' : '' },
    machine,
    summary,
    results,
  };

  appendLog(record);

  console.log('');
  console.log(`summary ${summary.challengedSites}/${summary.sites} sites challenged · `
    + `${summary.challengedVisits}/${summary.visits} visits challenged · `
    + `${summary.blockedVisits} blocked · ${summary.okVisits} ok · ${summary.errorVisits} errors`);
  console.log(`logged as "${label}" in ${LOG_PATH}`);
  console.log(`compare with: ./scripts/cloud-browser-check.mjs compare <before> ${label}`);
}

function appendLog(record) {
  fs.mkdirSync(path.dirname(LOG_PATH), { recursive: true });
  const lines = [];
  lines.push(`===== CLOUD-BROWSER-CHECK ${record.timestamp} =====`);
  lines.push(`label: ${record.label}${record.note ? `  note: ${record.note}` : ''}`);
  lines.push(`scenario: ${record.scenario}  proxy setting: ${record.proxySetting ? 'on' : 'off'}`);
  lines.push(`browser: ${record.browser || 'unknown'}`);
  lines.push(`exit IP (browser): ${record.egress.browser || 'unknown'}  (machine): ${record.egress.machine || 'unknown'}  (Mac): ${record.egress.mac || 'unknown'}`);
  lines.push(`environment: tz ${record.fingerprint.timeZone || '?'}  lang ${(record.fingerprint.languages || []).join(',') || '?'}  `
    + `screen ${(record.fingerprint.screen || []).join('x') || '?'}  webdriver ${record.fingerprint.webdriver}`);
  lines.push(`launched with: tz ${record.launchedWith.timeZone}  lang ${record.launchedWith.language}  `
    + `accept-lang ${record.launchedWith.acceptLanguage}  proxy ${record.launchedWith.proxy || 'direct'}`);
  lines.push(`machine: ${record.machine.arch || '?'}  window ${record.machine.window_flag || '?'}  `
    + `proxy ${record.machine.proxy_flag || 'direct'}  lang ${record.machine.lang_flag || '?'}`);
  lines.push(`fonts: ${record.machine.cjk_fonts || '?'} CJK / ${record.machine.fonts || '?'} total  xvfb ${record.machine.xvfb || '?'}`);
  lines.push('');
  lines.push(`${'site'.padEnd(26)} ${'visit1'.padEnd(7)} ${'visit2'.padEnd(7)} ${'status'.padEnd(7)} title`);
  for (const result of record.results) {
    const v1 = result.visits[0] || {};
    const v2 = result.visits[1] || {};
    const title = (v1.title || v1.error || '').replace(/\s+/g, ' ').slice(0, 58);
    lines.push(`${result.host.padEnd(26)} ${verdictCode(v1.verdict).padEnd(7)} ${(v2.verdict ? verdictCode(v2.verdict) : '—').padEnd(7)} ${String(v1.status || '').padEnd(7)} ${title}`);
  }
  const s = record.summary;
  lines.push('');
  lines.push(`summary: ${s.challengedSites}/${s.sites} sites challenged · ${s.challengedVisits}/${s.visits} visits `
    + `· ${s.blockedVisits} blocked · ${s.okVisits} ok · ${s.errorVisits} errors`);
  lines.push('===== END CLOUD-BROWSER-CHECK =====');
  lines.push(JSON_PREFIX + JSON.stringify(record));
  fs.appendFileSync(LOG_PATH, lines.join('\n') + '\n');
}

// MARK: - Compare

function readRuns() {
  if (!fs.existsSync(LOG_PATH)) return [];
  const runs = [];
  for (const line of fs.readFileSync(LOG_PATH, 'utf8').split('\n')) {
    if (!line.startsWith(JSON_PREFIX)) continue;
    try { runs.push(JSON.parse(line.slice(JSON_PREFIX.length))); } catch {}
  }
  return runs;
}

function pickRun(runs, selector) {
  if (!selector) return null;
  if (/^#\d+$/.test(selector)) {
    const index = Number(selector.slice(1)) - 1;
    return runs[index] || null;
  }
  for (let i = runs.length - 1; i >= 0; i--) {
    if (runs[i].label === selector) return runs[i];
  }
  return null;
}

function formatPair(before, after, key) {
  const a = before ?? '?';
  const b = after ?? '?';
  return `${a} → ${b}${a === b ? '' : '  (changed)'}`;
}

function compare() {
  const runs = readRuns();
  if (!runs.length) fail(`no runs in ${LOG_PATH}. Run \`cloud-browser-check.mjs run --label before\` first.`);
  const selectors = rest.filter((a) => !a.startsWith('--'));
  const before = pickRun(runs, option('--before', selectors[0] || '')) || (selectors[0] ? null : runs[runs.length - 2]);
  const after = pickRun(runs, option('--after', selectors[1] || '')) || (selectors[1] ? null : runs[runs.length - 1]);
  if (!before) fail(`no run labelled ${selectors[0]}`);
  if (!after) fail(`no run labelled ${selectors[1]}`);
  if (before === after) fail('the before and after run are the same');

  console.log(`${before.label} (${before.timestamp}) → ${after.label} (${after.timestamp})`);
  console.log('');
  console.log('environment');
  console.log(`  scenario      ${formatPair(before.scenario, after.scenario)}`);
  console.log(`  browser exit  ${formatPair(before.egress?.browser || '', after.egress?.browser || '')}`);
  console.log(`  machine exit  ${formatPair(before.egress?.machine || '', after.egress?.machine || '')}`);
  console.log(`  Mac exit      ${formatPair(before.egress?.mac || '', after.egress?.mac || '')}`);
  console.log(`  browser       ${formatPair(before.browser || '', after.browser || '')}`);
  console.log(`  time zone     ${formatPair(before.fingerprint?.timeZone || '', after.fingerprint?.timeZone || '')}`);
  console.log(`  languages     ${formatPair((before.fingerprint?.languages || []).join(','), (after.fingerprint?.languages || []).join(','))}`);
  console.log(`  screen        ${formatPair((before.fingerprint?.screen || []).join('x'), (after.fingerprint?.screen || []).join('x'))}`);
  console.log(`  fonts (CJK)   ${formatPair(before.machine?.cjk_fonts || '', after.machine?.cjk_fonts || '')}`);

  const beforeByHost = new Map(before.results.map((r) => [r.host, r]));
  const afterByHost = new Map(after.results.map((r) => [r.host, r]));
  const hosts = [...before.results.map((r) => r.host), ...after.results.filter((r) => !beforeByHost.has(r.host)).map((r) => r.host)];

  console.log('');
  const width = Math.max(26, ...hosts.map((h) => h.length)) + 2;
  console.log(`${'site'.padEnd(width)} ${'before'.padEnd(8)} ${'after'.padEnd(8)} delta`);
  let improved = 0;
  let regressed = 0;
  let changed = 0;
  for (const host of hosts) {
    const b = beforeByHost.get(host);
    const a = afterByHost.get(host);
    if (!b || !a) {
      console.log(`${host.padEnd(width)} ${b ? 'present' : '—'}    ${a ? 'present' : '—'}    (site list changed)`);
      continue;
    }
    const bc = challengedCount(b);
    const ac = challengedCount(a);
    const bt = b.visits.length;
    const at = a.visits.length;
    const delta = ac - bc;
    if (delta < 0) improved++;
    else if (delta > 0) regressed++;
    if (delta !== 0 || verdictCode(b.visits[0]?.verdict) !== verdictCode(a.visits[0]?.verdict)) changed++;
    const label = delta === 0 ? '0' : delta > 0 ? `+${delta}` : `${delta}`;
    console.log(`${host.padEnd(width)} ${`${verdictCode(b.visits[0]?.verdict)} ${bc}/${bt}`.padEnd(8)} `
      + `${`${verdictCode(a.visits[0]?.verdict)} ${ac}/${at}`.padEnd(8)} ${label}`);
  }

  const bs = before.summary;
  const as = after.summary;
  console.log('');
  console.log('totals');
  console.log(`  challenged sites   ${bs.challengedSites}/${bs.sites} → ${as.challengedSites}/${as.sites}`);
  console.log(`  challenged visits  ${bs.challengedVisits}/${bs.visits} → ${as.challengedVisits}/${as.visits}`);
  console.log(`  blocked visits     ${bs.blockedVisits} → ${as.blockedVisits}`);
  console.log(`  errors             ${bs.errorVisits} → ${as.errorVisits}`);
  console.log(`  fewer challenges   ${improved} sites`);
  console.log(`  more challenges    ${regressed} sites`);
  console.log(`  changed            ${changed} sites`);

  const ipChanged = (before.egress?.browser || '') !== (after.egress?.browser || '');
  console.log('');
  if (!ipChanged) {
    console.log('The browser exit IP did not change, so any difference here is not the exit IP: '
      + 'it is the browser, its headers, or how the page behaves.');
  } else {
    const drop = bs.challengedVisits - as.challengedVisits;
    console.log(`The browser exit IP changed (${before.egress?.browser || '?'} → ${after.egress?.browser || '?'}). `
      + `Challenge visits ${drop > 0 ? `fell by ${drop}` : drop < 0 ? `rose by ${-drop}` : 'did not move'}. `
      + (drop > 0
        ? 'A drop across the same sites points at the exit IP; if the counts held, the IP is not the deciding difference.'
        : 'No drop means the new exit IP alone did not change the outcome on these sites.'));
  }
}

function list() {
  const runs = readRuns();
  if (!runs.length) {
    console.log(`no runs in ${LOG_PATH}`);
    return;
  }
  console.log(`#   timestamp                  label                     scenario             browser exit       challenged`);
  runs.forEach((run, index) => {
    console.log(`${String(index + 1).padEnd(3)} ${run.timestamp.padEnd(26)} ${String(run.label).padEnd(25)} `
      + `${String(run.scenario).padEnd(20)} ${String(run.egress?.browser || '?').padEnd(17)} `
      + `${run.summary.challengedSites}/${run.summary.sites} sites`);
  });
}

function help() {
  console.log(`Cloud browser challenge check

  run [--label NAME] [--note TEXT] [--visits 2] [--wait 7] [--only HOST] [--no-restart] [--no-sync-bridge]
      Visit the fixed 22-site list twice each and append the result to
      ${LOG_PATH}
      run restarts the machine's Chrome so the current source's launch flags apply.
      --no-restart keeps the currently running browser instead.
      --no-sync-bridge keeps the bridge already on the machine instead of uploading
      the one in CloudMachine.swift.

  compare [BEFORE] [AFTER] [--before NAME] [--after NAME]
      Compare two runs by label (or #N from \`list\`). Defaults to the last two.

  list
      Show the runs recorded in the log.
`);
}

if (command === 'run') await run();
else if (command === 'compare') compare();
else if (command === 'list') list();
else if (command === 'help' || command === '--help' || command === '-h') help();
else fail(`unknown command ${command}. Try: run, compare, list`);
