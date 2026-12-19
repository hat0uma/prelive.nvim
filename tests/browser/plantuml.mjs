import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { chromium, firefox, webkit } from "playwright-core";

const engine = process.argv[2] || "chrome";
const browsers = { chrome: chromium, firefox, webkit };
assert.ok(Object.hasOwn(browsers, engine), "Expected chrome, firefox or webkit");

const dir = fs.mkdtempSync(path.join(os.tmpdir(), "prelive-puml-browser-"));
const siteDir = path.join(dir, "site");
const file = path.join(siteDir, "diagram.pu");
const includeFile = path.join(siteDir, "common.iuml");
fs.mkdirSync(siteDir);
fs.writeFileSync(includeFile, "participant Backend\n");
fs.writeFileSync(
  file,
  "@startuml\n!include common.iuml\nAlice -> Backend: HelloGraph\n@enduml\n"
);

const server = spawn(
  "nvim",
  ["--headless", "-u", "NONE", "--cmd", "set rtp+=.", "-c", "luafile tests/browser/server.lua", "-c", "qa!"],
  {
    env: { ...process.env, PRELIVE_TEST_DIR: dir },
    stdio: "inherit",
    windowsHide: true,
  }
);
const exited = once(server, "exit");
let browser;

try {
  const ready = path.join(dir, "url");
  for (let i = 0; i < 200 && !fs.existsSync(ready) && server.exitCode === null; i++) await delay(50);
  const url = fs.readFileSync(ready, "utf8").trim() + "diagram.pu";
  browser = await browsers[engine].launch(engine === "chrome" ? { channel: "chrome" } : {});
  const page = await browser.newPage({ viewport: { width: 900, height: 700 } });
  page.setDefaultTimeout(15000);

  const errors = [];
  const consoleErrors = [];
  page.on("pageerror", (error) => errors.push(error.message));
  page.on("console", (msg) => {
    if (msg.type() === "error") consoleErrors.push(msg.text());
  });

  await page.goto(url, { waitUntil: "domcontentloaded" });

  // Verify SRI metadata on modulepreload & viz-global.js
  assert.match(
    await page.locator('link[rel="modulepreload"][href$="/plantuml.js"]').getAttribute("integrity"),
    /^sha256-/
  );

  // Wait for real @plantuml/core SVG inside Shadow DOM with !include resolved
  await page.waitForFunction(() => {
    const svg = document.getElementById("puml-canvas")?.shadowRoot?.querySelector("svg");
    return !!(svg && (svg.textContent || "").includes("HelloGraph") && (svg.textContent || "").includes("Backend"));
  });

  // Graphviz layout diagram (class diagram uses viz-global.js WebAssembly)
  fs.writeFileSync(file, "@startuml\nclass Alpha\nclass Beta\nAlpha --> Beta : uses\n@enduml\n");
  await page.waitForFunction(() => {
    const svg = document.getElementById("puml-canvas")?.shadowRoot?.querySelector("svg");
    return !!(svg && (svg.textContent || "").includes("Alpha") && (svg.textContent || "").includes("Beta"));
  });

  // Local !include live update: editing included file re-renders diagram
  fs.writeFileSync(file, "@startuml\n!include common.iuml\nAlice -> Backend: Ping\n@enduml\n");
  await page.waitForFunction(() => (document.getElementById("puml-canvas")?.shadowRoot?.querySelector("svg")?.textContent || "").includes("Ping"));
  fs.writeFileSync(includeFile, 'participant "BackendV2" as Backend\n');
  await page.waitForFunction(() => (document.getElementById("puml-canvas")?.shadowRoot?.querySelector("svg")?.textContent || "").includes("BackendV2"));

  // Source toggle & Copy
  await page.evaluate(() => {
    navigator.clipboard.writeText = async (text) => {
      window.copied = text;
    };
  });
  await page.getByRole("button", { name: "Toggle PlantUML source" }).click();
  assert.equal(await page.locator("#puml-source-pane").isVisible(), true);
  await page.getByRole("button", { name: "Copy PlantUML source" }).click();
  await page.getByText("Copied!").waitFor();
  assert.match(await page.evaluate(() => window.copied), /!include common\.iuml/);
  await page.getByRole("button", { name: "Toggle PlantUML source" }).click();
  assert.equal(await page.locator("#puml-viewport").isVisible(), true);

  // Zoom & Fit controls
  const svgWidth = () =>
    page.evaluate(() => document.getElementById("puml-canvas").shadowRoot.querySelector("svg").getBoundingClientRect().width);
  const w0 = await svgWidth();
  await page.getByLabel("Zoom in").click();
  assert.ok((await svgWidth()) > w0);
  await page.getByLabel("Reset zoom").click();
  await page.getByLabel("Fit diagram").click();

  // Download SVG & PNG
  for (const format of ["svg", "png"]) {
    const pending = page.waitForEvent("download");
    await page.getByLabel("Download " + format.toUpperCase()).click();
    const download = await pending;
    assert.equal(download.suggestedFilename(), "diagram." + format);
    const bytes = fs.readFileSync(await download.path());
    if (format === "svg") {
      assert.match(bytes.toString(), /BackendV2/);
    } else {
      assert.equal(bytes.toString("hex", 0, 8), "89504e470d0a1a0a");
    }
  }

  // Theme switch (Auto -> Light -> Dark)
  await page.locator("#prelive-theme-toggle").click();
  await page.locator("#prelive-theme-toggle").click();
  assert.equal(await page.evaluate(() => document.documentElement.dataset.theme), "dark");
  await page.waitForFunction(() => !!document.getElementById("puml-canvas")?.shadowRoot?.querySelector("svg"));

  // Syntax error renders PlantUML diagnostic SVG and recovers cleanly on fix
  fs.writeFileSync(file, "@startuml\n!invalid_directive_xyz\n@enduml\n");
  await page.waitForFunction(() => /error/i.test(document.getElementById("puml-canvas")?.shadowRoot?.querySelector("svg")?.textContent || ""));
  fs.writeFileSync(file, "@startuml\nBob -> Alice: Recovered\n@enduml\n");
  await page.waitForFunction(() => (document.getElementById("puml-canvas")?.shadowRoot?.querySelector("svg")?.textContent || "").includes("Recovered"));

  // Assert zero console/CSP errors across rendering, themes, includes, zoom, and exports
  assert.deepEqual(consoleErrors, []);

  // Missing file & restore (intentionally triggers one 404 fetch)
  const moved = file + ".moved";
  fs.renameSync(file, moved);
  await page.locator("#puml-missing").waitFor({ state: "visible" });
  assert.equal(await page.locator("#prelive-status-text").textContent(), "File missing");
  fs.renameSync(moved, file);
  await page.locator("#puml-missing").waitFor({ state: "hidden" });
  assert.equal(await page.locator("#prelive-status-text").textContent(), "Live");

  assert.deepEqual(errors, []);
  console.log(engine, "PlantUML browser preview checks passed");
} finally {
  fs.writeFileSync(path.join(dir, "stop"), "");
  await browser?.close();
  await exited;
  fs.rmSync(dir, { recursive: true, force: true });
}
