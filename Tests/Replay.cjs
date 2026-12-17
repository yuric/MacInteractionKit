// Run with Node and Playwright Chromium available: node Tests/Replay.cjs
// Every page and asset is fulfilled locally. No service, account or user trace is needed.
const assert = require("node:assert/strict");
const { join } = require("node:path");
const { test } = require("node:test");
const { chromium } = require("playwright");

const assets = join(__dirname, "../Service/static/kit");
const viewport = [900, 500];
const target = { role: "control", id: "tab.inbox", rect: [680, 420, 200, 60] };
const frame = { kind: "layout", viewport, nodes: [
  { role: "AXButton", rect: [20, 20, 150, 38] },
  { ...target, rect: [20, 420, 200, 60] },
  target
] };
const press = { kind: "pointerDown", viewport, point: [810, 445], control: target.id, button: 0 };
const entered = { kind: "sectionEntered", catalog: ["board", "inbox"], controls: [target.id] };
const event = (sequence, elapsedMS, values) => ({
  schema: 1, app: "Notebook", build: "1", recording: "a69254d8-9cf8-4293-8b63-98334309ec61",
  section: "board", sequence, elapsedMS, ...values
});

test("replay uses recorded bounds, preserves exact event navigation and clears invalid frames", async t => {
  const browser = await chromium.launch({ executablePath: process.env.MIK_TEST_CHROMIUM });
  t.after(() => browser.close());
  const page = await browser.newPage({ reducedMotion: "reduce" });
  const errors = [];
  page.on("pageerror", error => errors.push(error.message));
  page.on("console", message => { if (message.type() === "error") errors.push(message.text()); });
  await page.route("**/*", route => {
    const file = new URL(route.request().url()).pathname.slice(1);
    if (["site.css", "replay.css", "replay.js"].includes(file)) return route.fulfill({ path: join(assets, file) });
    if (file) return route.abort();
    return route.fulfill({ contentType: "text/html", body: `<!doctype html>
      <meta charset="utf-8">
      <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'self'; style-src 'self'">
      <link rel="stylesheet" href="site.css"><link rel="stylesheet" href="replay.css">
      <script defer src="replay.js"></script>
      <main id="player"></main>
      <script type="application/json" id="replay-previous-layout"></script>` });
  });
  await page.goto("https://replay.invalid/");
  const mount = (rows, previous = 0, seed = null) => page.evaluate(({ rows, previous, seed }) => {
    const host = document.getElementById("player");
    host.dataset.previous = previous;
    document.getElementById("replay-previous-layout").textContent = JSON.stringify(seed);
    window.MIKReplay.mount(host, rows);
  }, { rows, previous, seed });
  const part = name => page.locator(".mik-replay__" + name);
  const click = name => page.getByRole("button", { name }).click();
  const seek = ms => part("scrubber").evaluate((input, ms) => {
    input.value = ms;
    input.dispatchEvent(new Event("input"));
  }, ms);

  for (const width of [1100, 320]) {
    await page.setViewportSize({ width, height: 900 });
    await mount([
      event(1, 0, entered), event(2, 0, frame), event(3, 100, press),
      event(4, 150, { kind: "movement", point: [10, 15], viewport }),
      event(5, 780, { kind: "sectionLeft", activeMS: 720, keyWindowMS: 770 }),
      event(6, 781, { ...entered, section: "inbox" }),
      event(7, 781, { ...frame, section: "inbox" }),
      event(8, 900, { ...press, section: "inbox" })
    ].reverse());
    assert.equal(await part("box").count(), 3);
    assert.equal(await part("pointer").isVisible(), false);
    await click("Next click");
    assert.equal(await part("headline").innerText(), "Clicked Inbox from Board");
    assert.equal(await part("explanation").innerText(), "Inbox opened 681 ms later");
    const view = await part("viewport").boundingBox();
    const hit = await part("box.is-target").boundingBox();
    for (const [actual, expected] of [
      [hit.x - view.x, view.width * 680 / 900], [hit.y - view.y, view.height * 420 / 500],
      [hit.width, view.width * 200 / 900], [hit.height, view.height * 60 / 500]
    ]) assert.ok(Math.abs(actual - expected) < 1);
    await click("Next event");
    assert.equal(await part("callout").isVisible(), false);
    await click("Previous click");
    assert.equal(await part("callout").innerText(), "Inbox");
    await click(/^Clicks/);
    assert.equal(await part("event-button").count(), 2);
    await click(/^Clicked Inbox from Inbox/);
    assert.equal(await part("position").innerText(), "Click 2 of 2");
    await click(/^Board.*720 ms/);
    assert.equal(await part("box").count(), 3);
    await click(/^Inbox$/);
    assert.equal(await part("headline").innerText(), "Inbox opened");
    assert.equal(await part("box").count(), 3);
    assert.ok(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth));
  }

  // The first rendered layout can arrive just after section entry. Open on the
  // real frame, show its time, and never skip a press or a gap to get there.
  await mount([event(1, 0, entered), event(2, 92, frame), event(3, 340, press)]);
  assert.equal(await part("box").count(), 3);
  assert.equal(await part("scrubber").inputValue(), "92");
  await seek(0);
  assert.equal(await part("box").count(), 0);
  await mount([event(1, 0, entered), event(2, 30, press), event(3, 92, frame)]);
  assert.equal(await part("box").count(), 0);
  await mount([event(1, 0, entered), event(3, 92, frame)]);
  assert.equal(await part("box").count(), 0);

  await mount([event(1, 0, entered), event(2, 100, press)]);
  await click("Next click");
  assert.equal(await part("mode").textContent(), "Approximate");
  assert.equal(await part("chip.is-target").innerText(), "Inbox");
  assert.equal(await part("box").count(), 0);

  const seed = event(2, 50, frame);
  await mount([
    event(3, 100, { ...press, viewport: [899.5, 500] }),
    event(4, 200, { ...press, viewport: [901, 500] }),
    event(5, 300, frame), event(6, 400, { ...frame, nodes: [] }),
    event(7, 500, frame), event(8, 600, entered), event(9, 700, frame),
    event(10, 800, { ...frame, nodes: [{ ...target, id: "<img src=x>" }] }),
    event(11, 900, press)
  ], 2, seed);
  assert.equal(await part("box").count(), 3);
  assert.equal(await part("position").innerText(), "Event 1 of 8");
  for (const time of [200, 400, 600, 800, 900]) {
    await seek(time);
    assert.equal(await part("box").count(), 0);
  }
  assert.equal(await page.locator("img").count(), 0);
  assert.match(await part("issues").innerText(), /1 missing.*1 skipped/);
  await seek(700);
  assert.equal(await part("box").count(), 3);
  await mount([event(4, 100, press)], 2, seed);
  assert.equal(await part("box").count(), 0);
  assert.deepEqual(errors, []);
});
