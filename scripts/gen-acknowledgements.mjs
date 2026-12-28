// Writes NotchGlass/Resources/Acknowledgements.json, the list behind Settings > About > Licenses.
//
//   node scripts/gen-acknowledgements.mjs           rewrite the file
//   node scripts/gen-acknowledgements.mjs --check   exit 1 if it is out of date, or a dependency is not listed
//
// To credit something new, add it to `credits`. The Go modules linked into
// notchi-modal-helper are found by themselves. License texts are fetched from each
// project's own repository, so a relicensed project shows up as a change.
import { execFileSync } from "node:child_process";
import { existsSync, readFileSync, readdirSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const out = join(root, "NotchGlass/Resources/Acknowledgements.json");

// group: a key under "about.credits.*" in Localization.swift.
// use: a key under "about.credit.*", the line that says what it is for.
// repo: GitHub owner/name, whose license file is fetched. covers: npm packages the entry stands for.
const credits = [
  { group: "interface", name: "Liquid Glass", use: "glass", author: "Bilal Abdullah Gürşen", repo: "bilalgursen/liquid-glass" },
  { group: "interface", name: "unzoid/liquid-glass", use: "glassmotion", author: "Glass HQ, unzoid, ktiays", repo: "unzoid/liquid-glass" },
  { group: "interface", name: "Transitions.dev", use: "counter", author: "Jakub Antalik", repo: "Jakubantalik/transitions.dev", url: "https://transitions.dev" },
  { group: "interface", name: "Interaction Kit", use: "kit", author: "Armond Schneider", repo: "armondschneider/interactionkit", url: "https://interactionkit.org", license: "MIT" },
  { group: "interface", name: "thinking-orbs", use: "orbs", author: "Jakub Antalik", repo: "Jakubantalik/thinking-orbs" },
  { group: "interface", name: "tool-ui", use: "toolui", author: "assistant-ui", repo: "assistant-ui/tool-ui" },
  { group: "interface", name: "Loom", use: "loom", author: "Telegram Messenger", repo: "TelegramMessenger/Loom" },
  // GPL: its timings and curves are followed, its code is not in the app. Never copy from it.
  { group: "interface", name: "Telegram Desktop", use: "telegram", author: "Telegram Desktop Authors", url: "https://github.com/telegramdesktop/tdesktop" },
  { group: "icons", name: "Phosphor Icons", use: "phosphor", author: "Phosphor Icons", repo: "phosphor-icons/core" },
  { group: "icons", name: "Lobe Icons", use: "lobe", author: "LobeHub", repo: "lobehub/lobe-icons" },
  { group: "icons", name: "Simple Icons", use: "simple", author: "Simple Icons", repo: "simple-icons/simple-icons" },
  { group: "icons", name: "Prompt", use: "prompt", author: "Cadson Demak", repo: "cadsondemak/prompt" },
  { group: "music", name: "Also sprach Zarathustra", author: "Philip Milman", url: "https://www.classicals.de", license: "CC BY 4.0",
    noteKey: "about.music", licenseURL: "https://creativecommons.org/licenses/by/4.0/" },
  // Data the app shows, whose terms ask for the source to be named.
  { group: "data", name: "Open-Meteo", use: "meteo", url: "https://open-meteo.com", license: "CC BY 4.0", licenseURL: "https://creativecommons.org/licenses/by/4.0/" },
  { group: "data", name: "OpenStreetMap", use: "osm", author: "© OpenStreetMap contributors", url: "https://www.openstreetmap.org/copyright", license: "ODbL 1.0", licenseURL: "https://opendatacommons.org/licenses/odbl/1-0/" },
  { group: "data", name: "Wikimedia Commons", use: "wikimedia", url: "https://commons.wikimedia.org" },
  { group: "data", name: "Artificial Analysis", use: "analysis", url: "https://artificialanalysis.ai" },
  { group: "pages", name: "Basecoat", use: "basecoat", author: "Ronan Berder", repo: "hunvreus/basecoat", covers: ["basecoat-css"] },
  { group: "pages", name: "Chart.js", use: "chart", author: "Chart.js Contributors", repo: "chartjs/Chart.js", covers: ["chart.js"] },
  { group: "pages", name: "React", use: "react", author: "Meta Platforms", repo: "react/react", covers: ["react", "react-dom"] },
  { group: "pages", name: "Tailwind CSS", use: "tailwind", author: "Tailwind Labs", repo: "tailwindlabs/tailwindcss", covers: ["tailwindcss", "@tailwindcss/cli"] },
  { group: "pages", name: "UI SDK", use: "react", author: "Vercel", repo: "vercel-labs/ui", covers: ["@ui-sdk/core", "@ui-sdk/react"] },
  { group: "services", name: "dsh-commandcode-go-provider", use: "commandcode", author: "jiesou", repo: "jiesou/dsh-commandcode-go-provider", license: "MIT" },
  { group: "services", name: "trip-deals-plugin", use: "trip", author: "Trip.com Group", repo: "Trip-com-Group/trip-deals-plugin" },
];
// Build tools and server code: nothing of theirs reaches a user's Mac or a page they open.
const notShipped = new Set(["@cloudflare/vite-plugin", "@cloudflare/vitest-plugin", "cf", "typescript", "vite", "vitest",
  "esbuild", "@types/react", "@types/react-dom", "postal-mime"]);

const run = (cmd, args, opts = {}) => execFileSync(cmd, args, { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"], ...opts });
const clean = (text) => text.replace(/\r\n?/g, "\n").replace(/[ \t]+$/gm, "").replace(/^\n+/, "").trimEnd();

/** The SPDX name of a license text. */
function identify(text) {
  // Its own terms for the transitions, and MIT for tools the app does not use.
  if (/^Transitions\.dev License/.test(text)) return "Transitions.dev License";
  if (/SIL OPEN FONT LICENSE/i.test(text)) return "OFL 1.1";
  if (/Apache License\s+Version 2\.0/i.test(text)) return "Apache 2.0";
  if (/CC0 1\.0 Universal/i.test(text)) return "CC0 1.0";
  if (/Permission is hereby granted, free of charge/i.test(text)) return "MIT";
  if (/Redistribution and use in source and binary forms/i.test(text)) return /Neither the name/i.test(text) ? "BSD 3-Clause" : "BSD 2-Clause";
  return null;
}

async function fromGitHub(repo) {
  // gh carries the sign-in, so the anonymous rate limit does not apply.
  try {
    const { stdout } = await new Promise((resolve, reject) => import("node:child_process").then(({ execFile }) =>
      execFile("gh", ["api", `repos/${repo}/license`, "--jq", ".content"], { timeout: 30000 },
        (error, stdout) => (error ? reject(error) : resolve({ stdout })))));
    return clean(Buffer.from(stdout, "base64").toString("utf8"));
  } catch (error) {
    if (/HTTP 404/.test(error.message)) return null;
    throw new Error(`${repo}: ${error.message}`);
  }
}

function goModules() {
  const dir = join(root, "tools/modal-helper");
  const lines = run("go", ["list", "-deps", "-f", "{{with .Module}}{{if not .Main}}{{.Path}}\t{{.Dir}}{{end}}{{end}}", "."], { cwd: dir, env: { ...process.env, GOOS: "darwin", CGO_ENABLED: "0" } });
  const modules = [...new Set(lines.split("\n").filter(Boolean))].map((l) => l.split("\t"));
  modules.push(["go.dev", run("go", ["env", "GOROOT"]).trim()]);
  return modules.map(([path, folder]) => {
    // Homebrew keeps Go's license one level above GOROOT.
    const read = (dir, test) => existsSync(dir) ? readdirSync(dir).filter((f) => test.test(f)).map((f) => clean(readFileSync(join(dir, f), "utf8"))) : [];
    let texts = read(folder, /^(LICEN[SC]E|COPYING)/i);
    if (!texts.length) texts = read(join(folder, ".."), /^LICEN[SC]E/i);
    if (!texts.length) throw new Error(`${path}: no license file in ${folder}`);
    const text = [...texts, ...read(folder, /^NOTICE/i)].join("\n\n");
    const license = identify(text);
    if (!license) throw new Error(`${path}: unknown license`);
    return { group: "modal", name: path === "go.dev" ? "Go" : path.replace(/^github\.com\//, ""), url: path === "go.dev" ? "https://go.dev" : `https://pkg.go.dev/${path}`, license, text };
  }).sort((a, b) => a.name.localeCompare(b.name));
}

const covered = new Set(credits.flatMap((c) => c.covers ?? []));
const missing = ["glass/package.json", "backend/package.json"].filter((f) => existsSync(join(root, f))).flatMap((file) => {
  const pkg = JSON.parse(readFileSync(join(root, file), "utf8"));
  return Object.keys({ ...pkg.dependencies, ...pkg.devDependencies })
    .filter((name) => !covered.has(name) && !notShipped.has(name)).map((name) => `${name} (${file})`);
});
if (missing.length) {
  console.error(`Not credited: ${missing.join(", ")}. Add to credits or notShipped in ${"scripts/gen-acknowledgements.mjs"}.`);
  process.exit(1);
}

const listed = await Promise.all(credits.map(async ({ repo, covers, ...c }) => {
  const text = repo ? await fromGitHub(repo) : null;
  const found = text && identify(text);
  if (repo && !found && !c.license) throw new Error(`${repo}: no license found`);
  if (!text && repo) console.error(`note: ${repo} has no license file; listed as ${c.license} without a text`);
  if (found && c.license && found !== c.license) throw new Error(`${repo}: license is now ${found}, was ${c.license}`);
  return { ...c, url: c.url ?? `https://github.com/${repo}`, license: found || c.license, ...(text ? { text } : {}) };
}));
const next = JSON.stringify([...listed, ...goModules()], null, 1) + "\n";
const current = existsSync(out) ? readFileSync(out, "utf8") : "";

const byName = (json) => new Map((json ? JSON.parse(json) : []).map((c) => [c.name, JSON.stringify(c)]));
const [was, now] = [byName(current), byName(next)];
const label = (json) => JSON.parse(json).license ?? "no license";
for (const [name, c] of now) if (!was.has(name)) console.log(`+ ${name} ${label(c)}`); else if (was.get(name) !== c) console.log(`~ ${name} ${label(was.get(name))} -> ${label(c)}`);
for (const name of was.keys()) if (!now.has(name)) console.log(`- ${name}`);
if (current === next) console.log(`Up to date: ${now.size} entries.`);
else if (process.argv.includes("--check")) { console.error("Acknowledgements.json is out of date: run node scripts/gen-acknowledgements.mjs"); process.exit(1); }
else { writeFileSync(out, next); console.log(`Wrote ${now.size} entries.`); }
