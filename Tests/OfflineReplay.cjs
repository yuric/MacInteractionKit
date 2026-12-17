// Run with Node and Playwright Chromium available: node Tests/OfflineReplay.cjs
const assert = require("node:assert/strict");
const { join } = require("node:path");
const { test } = require("node:test");
const { pathToFileURL } = require("node:url");
const { chromium } = require("playwright");

const root = join(__dirname, "..");
const viewport = [960, 480];
const target = { id: "board.start", role: "AXButton", rect: [120, 24, 200, 70] };
const event = (sequence, elapsedMS, detail) => ({
  schema: 1, app: "<img src=https://example.invalid/track>", build: "1",
  recording: "synthetic-one", section: "board", sequence, elapsedMS, ...detail
});
const trace = [
  event(1, 0, { kind: "sectionEntered", controls: [target.id] }),
  event(2, 10, { kind: "layout", viewport, nodes: [
    { role: "AXCheckBox", rect: [20, 180, 160, 30] }, target
  ] }),
  event(3, 30, { kind: "pointerDown", control: target.id, button: 0, viewport, point: [160, 60] })
];
const other = event(1, 0, { kind: "sectionEntered", app: "Second app", recording: "synthetic-two", section: "reports" });

test("the standalone file opens shared replay assets and groups and validates explicitly selected traces", async t => {
  const browser = await chromium.launch({ executablePath: process.env.MIK_TEST_CHROMIUM });
  t.after(() => browser.close());
  const page = await browser.newPage({ reducedMotion: "reduce" });
  const errors = [];
  const network = [];
  page.on("console", message => { if (message.type() === "error") errors.push(message.text()); });
  page.on("pageerror", error => errors.push(error.message));
  page.on("request", request => {
    if (!request.url().startsWith("file:")) network.push(request.url());
  });
  await page.route(/^https?:/, route => route.abort());
  await page.goto(pathToFileURL(join(root, "Examples/TraceViewer.html")).href);

  const recording = page.getByLabel("Recording");
  const file = page.getByLabel("Trace file");
  const status = page.getByRole("status");
  const part = name => page.locator(".mik-replay__" + name);
  const load = (name, source) => file.setInputFiles({
    name, mimeType: "application/json", buffer: Buffer.from(source)
  });
  const waitStatus = body => status.filter({ hasText: body }).waitFor();

  assert.equal(await recording.isDisabled(), true);
  assert.equal(await page.getByText("No recording loaded", { exact: true }).isVisible(), true);
  const ndjson = [trace[2], other, trace[0], trace[1], trace[2]].map(row => JSON.stringify(row)).join("\r\n");
  await load("sessions.jsonl", "\ufeff" + ndjson + "\r\nnot JSON");
  await waitStatus("Loaded 2 recordings. Skipped invalid or duplicate entries (2).");
  assert.equal(await recording.locator("option").count(), 2);
  assert.match(await recording.locator("option").first().textContent(), /^<img/);

  await page.getByRole("button", { name: "Next click" }).click();
  assert.equal(await part("mode").textContent(), "Recorded layout");
  assert.equal(await part("box.is-target").getAttribute("data-role"), "AXButton");
  assert.equal(await part("box.is-target").getAttribute("title"), "Board start · button");
  assert.equal(await part("box[data-role=AXCheckBox]").textContent(), "checkbox");
  assert.equal(await page.locator("img").count(), 0);
  const layout = await part("layout").evaluate(element => getComputedStyle(element).display);
  assert.equal(layout, "grid");
  const view = await part("viewport").boundingBox();
  const box = await part("box.is-target").boundingBox();
  assert.ok(Math.abs(box.x - view.x - view.width * 120 / 960) < 1);
  assert.ok(Math.abs(box.width - view.width * 200 / 960) < 1);

  await recording.selectOption("1");
  assert.equal(await part("layout").count(), 1);
  assert.equal(await part("box").count(), 0);
  assert.match(await part("headline").textContent(), /Reports/);
  await recording.selectOption("0");
  assert.equal(await page.getByRole("button", { name: "Next click" }).isEnabled(), true);

  for (const [name, payload] of [
    ["entries.json", trace], ["wrapped.json", { events: trace }], ["single.ndjson", trace[0]]
  ]) {
    await load(name, JSON.stringify(payload));
    await waitStatus("Loaded 1 recording.");
    assert.equal(await part("layout").count(), 1);
  }

  await load("bad-layout.json", JSON.stringify([event(1, 0, {
    kind: "layout", viewport, nodes: [{ ...target, id: "<script>" }]
  })]));
  await waitStatus("No valid schema 1 events were found.");
  assert.equal(await status.getAttribute("data-error"), "true");
  assert.equal(await recording.isDisabled(), true);
  assert.equal(await part("layout").count(), 0);

  await load("too-many.json", JSON.stringify(Array(50001).fill(null)));
  await waitStatus("The file exceeds 50,000 events.");
  await load("too-large.ndjson", Buffer.alloc(10 * 1024 * 1024 + 1, 32));
  await waitStatus("The file exceeds 10 MiB.");

  await file.setInputFiles(join(root, "sample-events.ndjson"));
  await waitStatus("Loaded 2 recordings.");
  assert.equal(await recording.locator("option").count(), 2);
  await page.getByRole("button", { name: "Next click" }).click();
  assert.equal(await part("box").count(), 0);
  assert.equal(await part("pointer").isVisible(), true);
  assert.deepEqual(network, []);
  assert.deepEqual(errors, []);
});
