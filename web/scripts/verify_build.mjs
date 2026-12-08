import { createHash } from "node:crypto";
import { existsSync, readdirSync } from "node:fs";
import { readFile } from "node:fs/promises";
import { join } from "node:path";

const root = process.cwd();
const outputName = "open-scribe-web";
const required = [
  "target/site/asset-manifest.json",
  "target/site/_headers",
  "target/web-ssr/index.html",
  "web/build/index.js",
  "web/build/_worker.js",
];

for (const path of required) {
  if (!existsSync(join(root, path))) throw new Error(`missing build output: ${path}`);
}

const html = await readFile(join(root, "target/web-ssr/index.html"), "utf8");
const manifest = JSON.parse(
  await readFile(join(root, "target/site/asset-manifest.json"), "utf8"),
);
for (const snippet of [
  "<main",
  "Return to what was said.",
  "There is no public download or service.",
  "https://open-scribe.app",
]) {
  if (!html.includes(snippet)) throw new Error(`SSR HTML omitted: ${snippet}`);
}

for (const retired of ["leptos-cf", "todo", "D1", "starter"]) {
  if (html.includes(retired)) throw new Error(`SSR HTML retained: ${retired}`);
}

// These are outputs from the production App/Router, not separate fixture pages.
for (const route of [
  "index", "product", "record", "meeting", "privacy", "how-it-works", "download",
  "documentation", "terms", "security",
]) {
  const routeHtml = await readFile(join(root, `target/web-ssr/${route}.html`), "utf8");
  if (!routeHtml.includes("<main") || !routeHtml.includes("<h1")) {
    throw new Error(`/${route} omitted useful SSR content`);
  }
  const hasManifestStylesheet = [...routeHtml.matchAll(/<link\b[^>]*>/g)].some(
    ([link]) => /\srel="stylesheet"/.test(link)
      && link.match(/\shref="([^"]*)"/)?.[1] === manifest.css,
  );
  if (!hasManifestStylesheet) {
    throw new Error(`/${route} omits the stylesheet named in the asset manifest`);
  }
  if (/<script\b|modulepreload|application\/wasm/.test(routeHtml)) {
    throw new Error(`/${route} unnecessarily requests a hydration runtime`);
  }
  if (Buffer.byteLength(routeHtml) > 64 * 1024) {
    throw new Error(`/${route} exceeds ADR 0015's 64 KiB useful SSR budget`);
  }
}
const escapeText = (text) => text.replaceAll("&", "&amp;")
  .replaceAll("<", "&lt;").replaceAll(">", "&gt;");
for (const [route, source] of [
  ["privacy", "docs/legal/privacy.md"],
  ["terms", "docs/legal/terms.md"],
  ["security", "SECURITY.md"],
]) {
  const routeHtml = await readFile(join(root, `target/web-ssr/${route}.html`), "utf8");
  const canonicalText = await readFile(join(root, source), "utf8");
  const legalBody = routeHtml.match(/<pre class="canonical-document">([\s\S]*?)<\/pre>/)?.[1];
  if (legalBody !== escapeText(canonicalText)) {
    throw new Error(`/${route} does not preserve the full canonical ${source} text`);
  }
}

const extensions = { js: "js", wasm: "wasm", css: "css", boot: "boot.js" };
for (const [kind, extension] of Object.entries(extensions)) {
  const href = manifest[kind];
  const declaredHash = manifest.hashes?.[kind];
  if (!/^[a-f0-9]{16}$/.test(declaredHash)) {
    throw new Error(`${kind} manifest hash is malformed`);
  }
  const expectedHref = `/pkg/${outputName}.${declaredHash}.${extension}`;
  if (href !== expectedHref) {
    throw new Error(`${kind} manifest path does not match its declared hash`);
  }
  const assetPath = join(root, "target/site", href.replace(/^\//, ""));
  if (!existsSync(assetPath)) {
    throw new Error(`${kind} manifest target does not exist`);
  }
  const actualHash = createHash("sha256")
    .update(await readFile(assetPath))
    .digest("hex")
    .slice(0, 16);
  if (actualHash !== declaredHash) {
    throw new Error(`${kind} emitted bytes do not match the manifest hash`);
  }
}

const js = await readFile(
  join(root, "target/site", manifest.js.replace(/^\//, "")),
  "utf8",
);
if (!js.includes(manifest.wasm.split("/").at(-1))) {
  throw new Error("JavaScript does not reference the content-hashed Wasm asset");
}

const boot = await readFile(
  join(root, "target/site", manifest.boot.replace(/^\//, "")),
  "utf8",
);
for (const kind of ["js", "wasm"]) {
  if (!boot.includes(manifest[kind].split("/").at(-1))) {
    throw new Error(`boot module does not reference the content-hashed ${kind} asset`);
  }
}

// Retain ADR 0015's exact policy. Current static routes request no script.
const workerWasm = await readFile(join(root, "web/build/index_bg.wasm"));
for (const needle of [
  manifest.hashes.css,
  "script-src 'self' 'wasm-unsafe-eval'; style-src 'self'",
  "cross-origin-opener-policy",
  "permissions-policy",
]) {
  if (!workerWasm.includes(Buffer.from(needle))) {
    throw new Error(`Worker bundle omitted: ${needle}`);
  }
}

const pkgEntries = readdirSync(join(root, "target/site/pkg"));
for (const extension of ["js", "wasm", "css"]) {
  if (pkgEntries.includes(`open-scribe-web.${extension}`)) {
    throw new Error(`unhashed ${extension} asset survived`);
  }
}

const wrangler = await readFile(join(root, "web/wrangler.toml"), "utf8");
if (/d1_databases|database_id|migrations_dir/i.test(wrangler)) {
  throw new Error("unused D1 configuration survived");
}

console.log("WEB_BUILD_GREEN");
console.log("proof=static_routes_without_hydration,hashed_assets,adr_0015_csp_and_headers,worker_bundle,production_router_ssr,canonical_legal_text,useful_ssr_html");
console.log("excludes=edge_http_delivery,rendered_accessibility,deploy,native_capture,persistence,release");
