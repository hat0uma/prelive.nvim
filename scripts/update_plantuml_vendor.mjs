#!/usr/bin/env node
// Check npm for a newer MIT-licensed @plantuml/core release and update
// assets/plantuml/vendor/, PLANTUML_PROVENANCE.md, and template.lua hashes.

import { createHash } from "node:crypto";
import fs from "node:fs";
import path from "node:path";

const PKG = "@plantuml/core";
const VENDOR_DIR = path.resolve("assets/plantuml/vendor");
const PROVENANCE_PATH = path.join(VENDOR_DIR, "PLANTUML_PROVENANCE.md");
const TEMPLATE_PATH = path.resolve("lua/prelive/plantuml/template.lua");

const FILES = [
  { src: "plantuml.js", dst: "plantuml.js", tracked: true },
  { src: "viz-global.js", dst: "viz-global.js", tracked: true },
  { src: "themes.js", dst: "themes.js", tracked: true },
  { src: "openiconic.js", dst: "openiconic.js", tracked: true },
  { src: "LICENSE", dst: "plantuml.LICENSE", tracked: false },
];

async function fetchJson(url) {
  const res = await fetch(url);
  if (!res.ok) throw new Error(`HTTP ${res.status} fetching ${url}`);
  return res.json();
}

async function fetchBytes(url) {
  const res = await fetch(url);
  if (!res.ok) throw new Error(`HTTP ${res.status} fetching ${url}`);
  return Buffer.from(await res.arrayBuffer());
}

function getCurrentVersion() {
  const tpl = fs.readFileSync(TEMPLATE_PATH, "utf8");
  const match = tpl.match(/M\.BUNDLED_VERSION\s*=\s*"([^"]+)"/);
  if (!match) throw new Error("Could not find M.BUNDLED_VERSION in template.lua");
  return match[1];
}

function buildProvenance(version, digests) {
  const base = `https://cdn.jsdelivr.net/npm/${PKG}@${version}/`;
  return `# Bundled PlantUML Provenance

- **Package**: \`${PKG}\` (npm)
- **Version**: \`${version}\`
- **Source Base URL**: \`${base}\`
- **License**: MIT (\`assets/plantuml/vendor/plantuml.LICENSE\`, retrieved from \`${base}LICENSE\`)
- **SHA-256 (\`plantuml.js\`)**: \`${digests["plantuml.js"].hex}\`
- **SHA-256 (\`viz-global.js\`)**: \`${digests["viz-global.js"].hex}\`
- **SHA-256 (\`themes.js\`)**: \`${digests["themes.js"].hex}\`
- **SHA-256 (\`openiconic.js\`)**: \`${digests["openiconic.js"].hex}\`

## Updating the bundled version

1. Run \`node scripts/update_plantuml_vendor.mjs\` (or pass an explicit version argument).
2. Verify the updated files and run the test suite:
   \`\`\`sh
   nvim --headless --clean -u NONE -c "luafile tests/runner.lua"
   node tests/client_js_test.mjs
   \`\`\`
`;
}

function updateTemplate(version, digests) {
  let tpl = fs.readFileSync(TEMPLATE_PATH, "utf8");
  tpl = tpl.replace(/M\.BUNDLED_VERSION\s*=\s*"[^"]+"/, `M.BUNDLED_VERSION = "${version}"`);
  for (const file of FILES) {
    if (!file.tracked) continue;
    const key = file.dst.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
    const re = new RegExp(`(\\["${key}"\\]\\s*=\\s*)"sha256-[^"]+"`);
    if (!re.test(tpl)) throw new Error(`Could not find BUNDLED_INTEGRITY entry for ${file.dst}`);
    tpl = tpl.replace(re, `$1"sha256-${digests[file.dst].base64}"`);
  }
  fs.writeFileSync(TEMPLATE_PATH, tpl);
}

async function main() {
  const requestedVersion = process.argv[2] || null;
  const meta = await fetchJson(
    `https://registry.npmjs.org/${encodeURIComponent(PKG)}/${requestedVersion || "latest"}`
  );
  const nextVersion = meta.version;
  const license = typeof meta.license === "string" ? meta.license : "";
  if (license.toUpperCase() !== "MIT") {
    throw new Error(`Refusing to update ${PKG}@${nextVersion}: expected MIT license, got "${license}"`);
  }

  const currentVersion = getCurrentVersion();
  if (!requestedVersion && currentVersion === nextVersion) {
    console.log(`Already up to date: ${PKG}@${currentVersion}`);
    return;
  }

  const base = `https://cdn.jsdelivr.net/npm/${PKG}@${nextVersion}`;
  fs.mkdirSync(VENDOR_DIR, { recursive: true });
  const digests = {};

  for (const file of FILES) {
    const bytes = await fetchBytes(`${base}/${file.src}`);
    if (bytes.length === 0) throw new Error(`Empty download for ${file.src}`);
    fs.writeFileSync(path.join(VENDOR_DIR, file.dst), bytes);
    const hash = createHash("sha256").update(bytes).digest();
    digests[file.dst] = { hex: hash.toString("hex"), base64: hash.toString("base64") };
  }

  fs.writeFileSync(PROVENANCE_PATH, buildProvenance(nextVersion, digests));
  updateTemplate(nextVersion, digests);
  console.log(`Updated ${PKG}: ${currentVersion} -> ${nextVersion}`);
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
