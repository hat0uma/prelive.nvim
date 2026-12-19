import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { chromium, firefox, webkit } from "playwright-core";
import { stressPreview } from "./stress.mjs";

const engine = process.argv[2] || "chrome";
const browsers = { chrome: chromium, firefox, webkit };
assert.ok(Object.hasOwn(browsers, engine), "Expected chrome, firefox or webkit");

const dir = fs.mkdtempSync(path.join(os.tmpdir(), "prelive-browser-"));
const file = path.join(dir, "site", "preview.md");
fs.mkdirSync(path.dirname(file));
const server = spawn("nvim", ["--headless", "-u", "NONE", "--cmd", "set rtp+=.", "-c",
  "luafile tests/browser/server.lua", "-c", "qa!"], {
  env: { ...process.env, PRELIVE_TEST_DIR: dir }, stdio: "inherit", windowsHide: true,
});
const exited = once(server, "exit");
let browser;
try {
  const ready = path.join(dir, "url");
  for (let i = 0; i < 200 && !fs.existsSync(ready) && server.exitCode === null; i++) await delay(50);
  const url = fs.readFileSync(ready, "utf8").trim() + "preview.md";
  browser = await browsers[engine].launch(engine === "chrome" ? { channel: "chrome" } : {});
  const page = await browser.newPage({ viewport: { width: 390, height: 760 } });
  page.setDefaultTimeout(8000);
  const errors = [];
  page.on("pageerror", error => errors.push(error.message));
  const write = source => fs.writeFileSync(file, "# Test\n\n~~~mermaid\n" + source + "\n~~~\n");
  const flow = "flowchart LR\n" + Array.from({ length: 12 }, (_, i) => "Step" + i).join(" --> ");
  write(flow);
  await page.goto(url, { waitUntil: "domcontentloaded" });
  const diagram = page.getByRole("button", { name: "Enlarge Mermaid diagram" });
  const viewer = page.getByRole("dialog");
  const viewport = viewer.locator(".prelive-viewport");
  // Capture the exact source without modifying the developer's clipboard.
  await page.evaluate(() => { navigator.clipboard.writeText = async text => { window.copied = text; }; });
  await page.getByRole("button", { name: "Source", exact: true }).click();
  assert.match(await page.locator('script[src$="/mermaid.min.js"]').getAttribute("integrity"), /^sha256-/);
  assert.equal(await diagram.isVisible(), false);
  assert.equal(await page.locator("pre.mermaid").isVisible(), true);
  await page.getByLabel("Copy Mermaid source").click();
  await page.getByText("Copied!").waitFor();
  assert.equal(await page.evaluate(() => window.copied), flow);
  await page.getByRole("button", { name: "Diagram", exact: true }).click();
  // A custom renderer may provide only CSS dimensions or no usable size.
  const inline = diagram.locator("svg");
  const attributes = await inline.evaluate(svg => {
    const saved = [svg.getAttribute("viewBox"), svg.getAttribute("style")];
    svg.removeAttribute("viewBox");
    svg.style.cssText = "width: 0; height: 0";
    return saved;
  });
  await diagram.press("Enter");
  assert.equal(await viewer.count(), 0);
  await inline.evaluate(svg => { svg.style.cssText = "width: 120px; height: 60px"; });
  await diagram.click();
  await viewer.waitFor();
  assert.equal(await viewport.locator("svg").evaluate(svg => svg.getBoundingClientRect().width), 120);
  await page.keyboard.press("Escape");
  await viewer.waitFor({ state: "hidden" });
  await inline.evaluate((svg, [viewBox, style]) => {
    svg.setAttribute("viewBox", viewBox);
    svg.setAttribute("style", style || "");
  }, attributes);
  await diagram.click();
  const width = () => viewport.locator("svg").evaluate(svg => svg.getBoundingClientRect().width);
  const initial = await width();
  assert.ok(initial > 1000);
  const originalId = await diagram.locator("svg").getAttribute("id");
  fs.appendFileSync(file, "\nUnrelated edit\n");
  await page.locator("#markdown-body").getByText("Unrelated edit").waitFor();
  assert.equal(await diagram.locator("svg").getAttribute("id"), originalId);
  assert.ok(await viewer.isVisible());
  for (const format of ["svg", "png"]) {
    const pending = page.waitForEvent("download");
    await viewer.getByLabel("Download " + format.toUpperCase()).click();
    const download = await pending;
    assert.equal(download.suggestedFilename(), "diagram." + format);
    const bytes = fs.readFileSync(await download.path());
    if (format === "svg") assert.match(bytes.toString(), /Step11/);
    else {
      assert.equal(bytes.toString("hex", 0, 8), "89504e470d0a1a0a");
      assert.ok(bytes.readUInt32BE(16) >= initial);
    }
  }
  await viewer.getByText("Fit").click();
  assert.ok(await width() < 390);
  await viewer.getByLabel("Reset zoom").click();
  assert.equal(await width(), initial);
  await viewport.hover();
  await page.mouse.wheel(0, -100);
  await page.waitForFunction(w => document.querySelector(".prelive-viewport > div")
    .shadowRoot.querySelector("svg").getBoundingClientRect().width > w, initial);
  const left = () => viewport.evaluate(el => el.scrollLeft);
  const before = await left();
  await page.mouse.down();
  await page.mouse.move(70, 380, { steps: 4 });
  await page.mouse.up();
  assert.ok(await left() > before);
  await page.keyboard.press("Escape");
  await viewer.waitFor({ state: "hidden" });
  await diagram.press("Enter");
  await viewer.waitFor();
  write("\ngraph LR\n A[");
  await page.locator(".prelive-mermaid-error").waitFor();
  assert.match(await page.locator(".prelive-mermaid-error").innerText(), /Markdown line 6\b/);
  await viewer.waitFor({ state: "hidden" });
  write("sequenceDiagram\n Alice->>Bob: Hello");
  await diagram.locator("svg").waitFor();
  const missing = page.getByText("File not found.", { exact: false });
  const status = page.locator("#prelive-status-text");
  const moved = file + ".moved";
  fs.renameSync(file, moved);
  await missing.waitFor();
  assert.equal(await status.textContent(), "File missing");
  assert.equal(await diagram.isVisible(), false);
  fs.renameSync(moved, file); // Unchanged ETag, restored via 304.
  await diagram.waitFor();
  assert.equal(await status.textContent(), "Live");
  fs.unlinkSync(file);
  await missing.waitFor();
  write("graph LR\n X[Restored] --> Y");
  await diagram.getByText("Restored").waitFor();
  assert.equal(await missing.count(), 0);
  const request = name => fs.writeFileSync(path.join(dir, name), "");
  const tab = await browser.newPage();
  tab.setDefaultTimeout(8000);
  await tab.goto(url, { waitUntil: "domcontentloaded" });
  const both = title => Promise.all([page, tab].map(p => p.getByRole("heading", { name: title }).waitFor()));
  await both("Test");
  request("edit");
  await both("Unsaved");
  request("revert");
  await both("Test");
  request("edit");
  await both("Unsaved");
  request("discard");
  await both("Test");
  request("edit");
  await both("Unsaved");
  request("rename");
  await both("Test");
  await tab.close();
  const block = name => "~~~mermaid\ngraph LR\n A[" + name + "] --> B\n~~~\n\n";
  fs.writeFileSync(file, block("Alpha") + block("Beta"));
  await page.locator(".prelive-mermaid-svg").nth(1).waitFor();
  await page.locator(".prelive-source-toggle").nth(1).click();
  fs.writeFileSync(file, block("First") + block("Alpha") + block("Beta"));
  await page.locator(".prelive-mermaid-svg").nth(2).waitFor({ state: "attached" });
  assert.deepEqual(await page.locator("pre.mermaid:visible").allTextContents(), ["graph LR\n A[Beta] --> B"]);
  if (engine === "chrome") await stressPreview(page, file, block);
  assert.deepEqual(errors, []);
  console.log(engine, "browser preview checks passed");
} finally {
  fs.writeFileSync(path.join(dir, "stop"), "");
  await browser?.close();
  await exited;
  fs.rmSync(dir, { recursive: true, force: true });
}
