import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { setTimeout as delay } from "node:timers/promises";

export async function stressPreview(page, file, block) {
  const diagrams = Array.from({ length: 50 }, (_, i) => block("Node" + i)).join("");
  const body = diagrams + "paragraph\n\n".repeat(1000);
  const write = n => fs.writeFileSync(file, body + block("Change" + n));
  const waitFor = n => page.locator(".prelive-mermaid-svg").last()
    .getByText("Change" + n, { exact: true }).waitFor({ timeout: 30000 });
  const ids = () => page.locator(".prelive-mermaid-svg svg").evaluateAll(nodes => nodes.map(n => n.id));
  write(0);
  await waitFor(0);
  const original = await ids();
  assert.equal(original.length, 51);
  for (let i = 1; i <= 30; i++) {
    write(i);
    await delay(20);
  }
  await waitFor(30);
  assert.deepEqual((await ids()).slice(0, 50), original.slice(0, 50));

  const duration = Number(process.env.PRELIVE_STRESS_SECONDS || 0);
  if (!duration) return;
  const cdp = await page.context().newCDPSession(page);
  const dir = path.dirname(path.dirname(file));
  const heap = path.join(dir, "heap");
  const start = Date.now();
  let iteration = 30;
  async function sample() {
    await cdp.send("HeapProfiler.collectGarbage");
    const { usedSize } = await cdp.send("Runtime.getHeapUsage");
    fs.writeFileSync(path.join(dir, "sample"), "");
    for (let i = 0; i < 100 && !fs.existsSync(heap); i++) await delay(25);
    const lua = Number(fs.readFileSync(heap, "utf8"));
    fs.unlinkSync(heap);
    console.log("Heap after GC", { iteration, jsKiB: Math.round(usedSize / 1024), luaKiB: lua });
  }
  await sample();
  while (Date.now() - start < duration * 1000) {
    write(++iteration);
    await waitFor(iteration);
    if (iteration % 50 === 0) await sample();
  }
  await sample();
  assert.equal((await ids()).length, 51);
}
