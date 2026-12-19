(function () {
  "use strict";

  const mounts = new WeakMap();
  const kinds = new Map([
    ["sectionEntered", ["Entered section", "section"]],
    ["sectionTime", ["Time in section", "section"]],
    ["sectionLeft", ["Left section", "section"]],
    ["layout", ["Control layout", "control"]],
    ["controlsChanged", ["Controls changed", "control"]],
    ["pointerDown", ["Pointer press", "press"]],
    ["movement", ["Pointer sample", "sample"]],
    ["outcome", ["Outcome", "outcome"]],
    ["frame", ["Screenshot", "frame"]]
  ]);
  const pageSize = 24;
  const markerBins = 1024;
  const ringLifetime = 520;
  const number = new Intl.NumberFormat(undefined, { maximumFractionDigits: 2 });
  const count = new Intl.NumberFormat();
  const label = value => typeof value === "string" ? value.slice(0, 160) : "";
  const integer = (value, minimum) => Number.isSafeInteger(value) && value >= minimum;
  const pair = value => Array.isArray(value) && value.length === 2 &&
    Number.isFinite(value[0]) && Number.isFinite(value[1]);

  const roles = new Map([
    ["AXButton", "button"], ["AXRadioButton", "radio button"], ["AXCheckBox", "checkbox"],
    ["AXPopUpButton", "pop-up menu"], ["AXMenuButton", "menu"], ["AXSlider", "slider"],
    ["AXLink", "link"], ["AXTab", "tab"], ["AXSwitch", "switch"], ["AXRow", "row"],
    ["AXIncrementor", "stepper"], ["control", "control"]
  ]);
  const validID = value => typeof value === "string" && /^[a-zA-Z0-9._-]{1,64}$/.test(value);
  const inventory = values => Array.isArray(values) ? values.slice(0, 512).filter(validID) : [];

  // Decode the whole snapshot or discard it. Partial frames could leave a false click target.
  function readLayout(raw) {
    if (!pair(raw.viewport) || !raw.viewport.every(n => integer(n, 1) && n <= 100000) ||
        !Array.isArray(raw.nodes) || raw.nodes.length > 128) return null;
    const [width, height] = raw.viewport;
    const nodes = [];
    for (const item of raw.nodes) {
      if (!item || !roles.has(item.role) || ("id" in item && !validID(item.id)) ||
          Object.keys(item).some(key => !["role", "rect", "id"].includes(key)) ||
          !Array.isArray(item.rect) || item.rect.length !== 4) return null;
      const [x, y, w, h] = item.rect;
      if (!integer(x, 0) || !integer(y, 0) || !integer(w, 1) || !integer(h, 1) ||
          x + w > width || y + h > height) return null;
      nodes.push({ role: item.role, id: item.id || "", x, y, w, h });
    }
    return { width, height, ratio: width / height, nodes };
  }

  // A screenshot reference: a real SHA-256 or a short demo name, plus its point and pixel sizes.
  function readFrame(raw) {
    const size = (value, limit) => pair(value) && value.every(n => integer(n, 1) && n <= limit);
    if (typeof raw.frame !== "string" || !/^(?:[0-9a-f]{64}|[a-z0-9-]{1,64})$/.test(raw.frame) ||
        !size(raw.viewport, 100000) || !size(raw.pixels, 8192)) return null;
    const [width, height] = raw.viewport;
    return { frame: raw.frame, width, height, ratio: width / height };
  }

  function previousFrame(host, previousSequence) {
    if (!previousSequence) return null;
    const script = host.ownerDocument.getElementById("replay-previous-frame");
    if (!script || script.type !== "application/json") return null;
    try {
      const raw = JSON.parse(script.textContent);
      if (raw?.schema === 1 && raw.kind === "frame" && integer(raw.sequence, 1) &&
          raw.sequence <= previousSequence && integer(raw.elapsedMS, 0)) {
        const still = readFrame(raw);
        if (still) return { recording: raw.recording, time: raw.elapsedMS, still };
      }
    } catch { /* A corrupt page hint cannot replace the current page's own data. */ }
    return null;
  }

  function previousLayout(host, previousSequence) {
    if (!previousSequence) return null;
    const script = host.ownerDocument.getElementById("replay-previous-layout");
    if (!script || script.type !== "application/json") return null;
    try {
      const raw = JSON.parse(script.textContent);
      if (raw?.schema === 1 && raw.kind === "layout" && integer(raw.sequence, 1) &&
          raw.sequence <= previousSequence && integer(raw.elapsedMS, 0)) {
        return { recording: raw.recording, section: raw.section, time: raw.elapsedMS, scene: readLayout(raw) };
      }
    } catch { /* A corrupt page hint cannot replace the current page's own data. */ }
    return null;
  }

  function readable(id) {
    const words = id.replace(/([a-z0-9])([A-Z])(?=[a-z])/g, (_, before, after) => before + " " + after.toLowerCase())
      .replace(/[._-]+/g, " ").trim();
    return words ? words[0].toUpperCase() + words.slice(1) : id;
  }

  function targetName(id) {
    return readable(id.replace(/^(?:nav|tab|sidebar|navigation)[._-](?=.)/i, ""));
  }

  function readGeometry(raw) {
    if (!pair(raw.viewport) || !pair(raw.point)) return null;
    const [width, height] = raw.viewport;
    const [x, y] = raw.point;
    const ratio = width / height;
    // SDK pointer coordinates are rounded even when the viewport has fractional dimensions.
    if (width <= 0 || height <= 0 || width > 100000 || height > 100000 || !Number.isFinite(ratio) || ratio <= 0 ||
        x < 0 || y < 0 || x > width + 0.5 || y > height + 0.5) return null;
    return { width, height, x, y, ratio, left: Math.min(1, x / width), top: Math.min(1, y / height) };
  }

  function matchesLayout(scene, size) {
    // The SDK rounds layout bounds up and leaves pointer viewports fractional.
    return scene.width === Math.ceil(size.width) && scene.height === Math.ceil(size.height);
  }

  function viewportChanged(scene, view, event) {
    const size = event.geometry || event.snapshot || event.shot;
    if (!size) return false;
    if (scene) return !matchesLayout(scene, size);
    if (!view) return false;
    if (event.snapshot || event.shot) return !matchesLayout(event.snapshot || event.shot, view);
    return view.width !== size.width || view.height !== size.height;
  }

  function readTrace(entries, previousSequence, seed, frameSeed) {
    const events = [];
    let recording = "";
    let skipped = 0;
    for (const raw of Array.isArray(entries) ? entries : []) {
      if (!raw || raw.schema !== 1 || !kinds.has(raw.kind) || !label(raw.recording) ||
          !label(raw.section) || !integer(raw.sequence, 1) || !integer(raw.elapsedMS, 0) ||
          (recording && recording !== raw.recording)) {
        skipped++;
        continue;
      }
      const snapshot = raw.kind === "layout" ? readLayout(raw) : null;
      if (raw.kind === "layout" && !snapshot) {
        skipped++;
        continue;
      }
      const shot = raw.kind === "frame" ? readFrame(raw) : null;
      if (raw.kind === "frame" && !shot) {
        skipped++;
        continue;
      }
      recording = raw.recording;
      const isPointer = raw.kind === "pointerDown" || raw.kind === "movement";
      events.push({
        sequence: raw.sequence, time: raw.elapsedMS, kind: raw.kind, section: label(raw.section),
        active: raw.activeMS, focused: raw.keyWindowMS,
        control: label(raw.control), app: label(raw.app), build: label(raw.build),
        controls: inventory(raw.controls), catalog: inventory(raw.catalog), snapshot, shot,
        role: raw.role === "control" ? undefined : roles.get(raw.role), button: raw.button,
        isPointer, geometry: isPointer ? readGeometry(raw) : null
      });
    }

    events.sort((a, b) => a.sequence - b.sequence);
    const ordered = [];
    const presses = [];
    const clicks = [];
    const sections = new Map();
    let missing = 0;
    let previous = null;
    let view = null;
    let scene = null;
    let still = null;
    let controls = [];
    let lastPress = -1;
    let context = 0;
    let lastClick = null;
    let action = null;
    for (const event of events) {
      if (event.sequence <= (previous?.sequence ?? previousSequence) || event.time < (previous?.time ?? 0)) {
        skipped++;
        continue;
      }
      event.index = ordered.length;
      event.gap = event.sequence - (previous?.sequence ?? previousSequence) - 1;
      missing += event.gap;

      // Keep per-event references to shared immutable snapshots for instant reverse seeks.
      const navigation = event.kind === "sectionEntered" || event.kind === "sectionLeft" ||
        event.section !== (previous ?? seed)?.section;
      if (!previous && seed?.recording === recording && seed.time <= event.time) scene = seed.scene;
      if (!previous && frameSeed?.recording === recording && frameSeed.time <= event.time) still = frameSeed.still;
      const resized = viewportChanged(scene, view, event);
      if (event.gap || navigation || resized || (event.isPointer && !event.geometry)) {
        view = scene = action = null;
        lastPress = -1;
        context++;
      }
      if (event.gap) still = null;
      if (navigation || event.gap) controls = [];
      if (event.kind === "sectionEntered" || event.kind === "controlsChanged") controls = event.controls;
      if (event.snapshot) scene = event.snapshot;
      if (event.shot) still = event.shot;
      if (event.geometry) view = event.geometry;
      if (event.gap || (previous && previous.section !== event.section && event.kind !== "sectionEntered")) {
        lastClick = null;
      }
      if (event.kind === "pointerDown") {
        clicks.push(event);
        lastClick = event;
        if (event.geometry) {
          lastPress = presses.length;
          presses.push({ time: event.time, geometry: event.geometry, context });
        }
      } else if (event.kind === "sectionEntered") {
        // Report temporal proximity only. A press does not prove why the app navigated.
        if (lastClick && lastClick.section !== event.section && event.time - lastClick.time <= 5000) {
          lastClick.transition = { section: event.section, delay: event.time - lastClick.time };
          event.fromClick = lastClick.index;
        }
        lastClick = null;
      }

      if (event.kind === "sectionEntered") {
        for (const id of event.catalog) {
          if (!sections.has(id) && sections.size < 512) sections.set(id, {});
        }
      }
      if (!sections.has(event.section) && sections.size < 512) sections.set(event.section, {});
      const section = sections.get(event.section);
      if (section) {
        // SwiftUI settles just after entry. Jump to the first actual layout, then to the
        // first screenshot, if each immediately follows, without hiding intervening actions.
        if ((event.snapshot || event.shot) && (previous?.kind === "sectionEntered" || previous?.kind === "layout") &&
            event.time - previous.time <= 600 && !event.gap && section.index === previous.index) {
          section.index = event.index;
        }
        section.index ??= event.index;
        if ((event.kind === "sectionTime" || event.kind === "sectionLeft") && integer(event.active, 0)) {
          section.active = (section.active || 0) + event.active;
        }
      }

      if (action === null || ["pointerDown", "sectionEntered", "sectionLeft", "outcome"].includes(event.kind)) {
        action = event.index;
      }
      event.action = action;
      event.clickIndex = clicks.length - 1;
      event.scene = scene;
      event.still = still;
      event.inventory = controls;
      event.view = view;
      event.lastPress = lastPress;
      event.context = context;
      previous = event;
      ordered.push(event);
    }
    return { events: ordered, presses, clicks, sections, missing, skipped };
  }

  function timecode(value) {
    const milliseconds = Math.floor(value);
    const seconds = Math.floor(milliseconds / 1000) % 60;
    const minutes = Math.floor(milliseconds / 60000) % 60;
    const hours = Math.floor(milliseconds / 3600000);
    const pad = (part, length) => String(part).padStart(length, "0");
    const prefix = hours ? hours + ":" + pad(minutes, 2) : String(minutes);
    return prefix + ":" + pad(seconds, 2) + "." + pad(milliseconds % 1000, 3);
  }

  function describe(event) {
    const pieces = [event.section, event.control];
    if (integer(event.active, 0) && integer(event.focused, 0)) {
      pieces.push(number.format(event.active / 1000) + "s active", number.format(event.focused / 1000) + "s focused");
    }
    if (event.kind === "controlsChanged" && event.controls.length) {
      const more = event.controls.length - 4;
      pieces.push(event.controls.slice(0, 4).join(", ") + (more > 0 ? " +" + count.format(more) : ""));
    }
    if (event.shot) pieces.push(count.format(event.shot.width) + " × " + count.format(event.shot.height) + " pt");
    if (event.snapshot) pieces.push(count.format(event.snapshot.nodes.length) +
      (event.snapshot.nodes.length === 1 ? " control" : " controls"));
    if (event.geometry) pieces.push(number.format(event.geometry.x) + ", " + number.format(event.geometry.y) + " pt");
    if (event.gap) pieces.push(count.format(event.gap) + " missing before #" + event.sequence);
    return pieces.filter(Boolean).join(" · ");
  }

  function clickText(event) {
    const verb = event.button === 1 ? "Right-clicked" : "Clicked";
    if (event.control) return verb + " " + targetName(event.control) + " from " + readable(event.section);
    return verb + (event.role ? " a " + event.role : "") + " in " + readable(event.section);
  }

  function transitionText(event) {
    const next = event.transition;
    return next ? readable(next.section) + " opened " + count.format(next.delay) + " ms later" : "";
  }

  function timelineMarkers(events, start, span) {
    const markers = new Uint8Array(markerBins);
    for (const event of events) {
      const index = span ? Math.round((event.time - start) / span * (markerBins - 1)) : 0;
      if (event.kind === "sectionEntered" || event.kind === "sectionLeft") markers[index] |= 1;
      if (event.kind === "pointerDown") markers[index] |= 2;
      if (event.gap) markers[index] |= 4;
    }
    return markers;
  }

  function mount(host, entries) {
    mounts.get(host)?.destroy();

    const doc = host.ownerDocument;
    const browser = doc.defaultView;
    const value = Number(host.dataset.previous);
    const previousSequence = integer(value, 1) ? value : 0;
    const { events, presses, clicks, sections, missing, skipped } =
      readTrace(entries, previousSequence, previousLayout(host, previousSequence),
               previousFrame(host, previousSequence));
    const start = previousSequence ? events[0]?.time ?? 0 : 0;
    const duration = events.at(-1)?.time ?? 0;
    const durationDisplay = timecode(duration);
    const span = duration - start;
    const markers = timelineMarkers(events, start, span);
    const listeners = new browser.AbortController();
    const reducedMotion = browser.matchMedia("(prefers-reduced-motion: reduce)");
    const addedClass = !host.classList.contains("mik-replay");
    host.classList.add("mik-replay");

    function node(tag, name, value) {
      const element = doc.createElement(tag);
      if (name) element.className = "mik-replay__" + name;
      if (value !== undefined) element.textContent = value;
      return element;
    }

    function action(name, icon, modifiers) {
      const button = node("button", "button");
      button.type = "button";
      button.dataset.icon = icon;
      if (modifiers) button.classList.add("mik-replay__" + modifiers);
      button.setAttribute("aria-label", name);
      button.title = name;
      return button;
    }

    function field(caption) {
      const item = node("div", "field");
      const value = node("dd", "field-value");
      item.append(node("dt", "field-label", caption), value);
      return { item, value };
    }

    const layout = node("section", "layout");
    layout.setAttribute("aria-label", "Schematic session replay");
    layout.setAttribute("aria-keyshortcuts", "Space ArrowLeft ArrowRight Home End");
    layout.tabIndex = 0;

    const player = node("div", "player");
    const chrome = node("header", "chrome");
    const lights = node("span", "lights");
    lights.setAttribute("aria-hidden", "true");
    lights.append(node("i"), node("i"), node("i"));
    const title = node("span", "window-title", events[0]?.app || "Recorded viewport");
    if (events[0]?.build) title.title = events[0].app + " · " + events[0].build;
    const mode = node("span", "mode");
    chrome.append(lights, title, mode);

    const navigation = node("div", "sections");
    navigation.setAttribute("role", "group");
    navigation.setAttribute("aria-label", "Jump to section · active time on this page");
    navigation.hidden = !sections.size;
    for (const [id, section] of sections) {
      const tab = node("button", "section", readable(id));
      tab.type = "button";
      tab.disabled = section.index === undefined;
      if (!tab.disabled) tab.dataset.index = section.index;
      tab.title = tab.disabled ? id + " · Not visited on this page" : "Jump to " + id;
      if (section.active !== undefined) {
        const duration = section.active < 1000 ? count.format(section.active) + " ms" :
          number.format(section.active / 1000) + " s";
        tab.append(node("span", "active-time", duration));
        tab.title += " · " + duration + " active on this page";
      }
      navigation.append(tab);
      section.tab = tab;
    }

    const stage = node("div", "stage");
    stage.setAttribute("aria-hidden", "true");
    const inventoryPanel = node("div", "inventory");
    const declared = node("div", "declared");
    inventoryPanel.append(node("span", "field-label", "Declared controls"), declared);
    const canvas = node("div", "canvas");
    const viewport = node("div", "viewport");
    const surface = node("div", "surface");
    const callout = node("div", "callout");
    const pointer = node("div", "pointer");
    const rings = Array.from({ length: 6 }, () => node("span", "ring"));
    const picture = node("img", "frame");
    picture.alt = "";
    picture.decoding = "async";
    picture.hidden = true;
    picture.draggable = false;
    viewport.append(picture, surface, ...rings, pointer, callout);
    const stageMessage = node("div", "stage-message");
    const crosshair = node("span", "crosshair");
    const message = node("strong", "message");
    const hint = node("span", "hint");
    stageMessage.append(crosshair, message, hint);
    canvas.append(viewport, stageMessage);
    stage.append(inventoryPanel, canvas);

    const caption = node("div", "caption");
    const story = node("div", "story");
    const headline = node("strong", "headline");
    const explanation = node("span", "explanation");
    story.append(headline, explanation);
    const previousClick = action("Previous click", "previous");
    const nextClick = action("Next click", "next");
    const jumps = node("div", "jumps");
    jumps.hidden = !clicks.length;
    jumps.append(previousClick, node("span", "jump-label", "Click"), nextClick);
    caption.append(story, jumps);

    const metadata = node("dl", "metadata");
    const section = field("Section");
    const control = field("Control");
    const dimensions = field("Viewport");
    metadata.append(section.item, control.item, dimensions.item);

    const playback = node("div", "playback");
    const transport = node("div", "transport");
    const buttons = node("div", "buttons");
    const playButton = action("Play", "play", "play");
    const previousButton = action("Previous event", "previous");
    const nextButton = action("Next event", "next");
    buttons.append(playButton, previousButton, nextButton);
    const clocks = node("div", "clocks");
    const clock = node("time", "clock");
    const total = node("span", "total", durationDisplay);
    const divider = node("span", "clock-divider", "/");
    divider.setAttribute("aria-hidden", "true");
    clocks.append(clock, divider, total);
    const speed = node("select", "speed");
    speed.setAttribute("aria-label", "Playback speed");
    for (const factor of [0.25, 0.5, 1, 2, 4]) {
      const option = node("option", "", factor + "×");
      option.value = factor;
      option.selected = factor === 1;
      speed.append(option);
    }
    transport.append(buttons, clocks, speed);

    const timeline = node("div", "timeline");
    const markerCanvas = node("canvas", "markers");
    markerCanvas.setAttribute("aria-hidden", "true");
    const scrubber = node("input", "scrubber");
    scrubber.type = "range";
    scrubber.min = start;
    scrubber.max = Math.max(start + 1, duration);
    scrubber.step = 1;
    scrubber.value = start;
    scrubber.setAttribute("aria-label", "Elapsed time");
    timeline.append(markerCanvas, scrubber);

    const legend = node("ul", "legend");
    for (const [name, type] of [["Section change", "section"], ["Pointer press", "press"], ["Sequence gap", "gap"]]) {
      const item = node("li", "legend-item", name);
      item.dataset.tone = type;
      legend.append(item);
    }
    playback.append(transport, timeline, legend);
    player.append(chrome, navigation, stage, caption, metadata, playback);

    const inspector = node("section", "inspector");
    inspector.setAttribute("aria-label", "Recorded events");
    const inspectorHeader = node("header", "inspector-header");
    function filter(name, size) {
      const button = node("button", "filter", name);
      button.type = "button";
      button.append(node("span", "count", count.format(size)));
      button.disabled = !size;
      inspectorHeader.append(button);
      return button;
    }
    const showEvents = filter("Events", events.length);
    const showClicks = filter("Clicks", clicks.length);
    const list = node("ol", "events");
    const listEmpty = node("p", "list-empty", "No events to display.");
    const inspectorFooter = node("footer", "inspector-footer");
    const position = node("span", "position");
    const issues = node("span", "issues", [
      missing ? count.format(missing) + " missing" : "",
      skipped ? count.format(skipped) + " skipped" : ""
    ].filter(Boolean).join(" · "));
    issues.hidden = !issues.textContent;
    inspectorFooter.append(position, issues);
    inspector.append(inspectorHeader, list, listEmpty, inspectorFooter);
    layout.append(player, inspector);
    host.append(layout);

    let frame = null;
    let previousTick = null;
    let playing = false;
    let disposed = false;
    let currentIndex = -2;
    let elapsed = events[0]?.time ?? 0;
    let renderedClock = -1;
    let renderedEvent = null;
    let renderedGap = null;
    let renderedView = null;
    let renderedEventSize;
    let renderedScene = null;
    let renderedInventory = null;
    let renderedStill = null;
    let stillVisible = false;
    let renderedAction = null;
    let activeSection = null;
    let activeTarget = null;
    let clicksOnly = false;
    let listStart = -1;
    let listRows = [];
    let activeRow = null;

    const template = typeof host.dataset.frames === "string" && host.dataset.frames.includes("{frame}")
      ? host.dataset.frames : "";
    const failed = new Set();
    const loaded = new Set();
    const preloading = new Set();
    const nextShot = new Array(events.length).fill(-1);
    for (let i = events.length - 2, upcoming = events[events.length - 1]?.shot ? events.length - 1 : -1; i >= 0; i--) {
      nextShot[i] = upcoming;
      if (events[i].shot) upcoming = i;
    }
    const frameURL = id => template.replace("{frame}", encodeURIComponent(id));

    function rerender() {
      if (disposed) return;
      renderedEvent = undefined;
      renderStage(currentIndex);
    }

    function preload(index) {
      const next = events[nextShot[index]]?.shot;
      if (!template || !next || failed.has(next.frame) || loaded.has(next.frame) || preloading.has(next.frame)) return;
      preloading.add(next.frame);
      const image = new browser.Image();
      // The preload can finish after the visible <img> has already loaded the same file.
      image.onload = () => { loaded.add(next.frame); if (renderedStill?.frame === next.frame && !stillVisible) rerender(); };
      image.onerror = () => { failed.add(next.frame); if (renderedStill?.frame === next.frame) rerender(); };
      image.src = frameURL(next.frame);
    }

    picture.addEventListener("load", () => {
      const id = renderedStill?.frame;
      if (!id) return;
      loaded.add(id);
      if (!stillVisible) rerender();
    }, { signal: listeners.signal });
    picture.addEventListener("error", () => {
      if (!renderedStill) return;
      failed.add(renderedStill.frame);
      rerender();
    }, { signal: listeners.signal });

    function drawTimeline() {
      const width = markerCanvas.clientWidth;
      const height = markerCanvas.clientHeight;
      if (width <= 0 || height <= 0) return;
      const pixelRatio = browser.devicePixelRatio || 1;
      markerCanvas.width = Math.round(width * pixelRatio);
      markerCanvas.height = Math.round(height * pixelRatio);
      const ctx = markerCanvas.getContext("2d");
      if (!ctx) return;
      ctx.scale(pixelRatio, pixelRatio);
      for (let i = 0; i < markers.length; i++) {
        if (!markers[i]) continue;
        const x = (width - 2) * i / (markers.length - 1);
        if (markers[i] & 1) {
          ctx.fillStyle = "#9694ff";
          ctx.fillRect(x, 3, 1.5, 4);
        }
        if (markers[i] & 2) {
          ctx.fillStyle = "#75e8c0";
          ctx.fillRect(x, 9, 1.5, 7);
        }
        if (markers[i] & 4) {
          ctx.fillStyle = "#ffc789";
          ctx.fillRect(x, 3, 1.5, 3);
          ctx.fillRect(x, 8, 1.5, 3);
          ctx.fillRect(x, 13, 1.5, 3);
        }
      }
    }

    function lastAt(time) {
      let low = 0;
      let high = events.length;
      while (low < high) {
        const middle = Math.floor((low + high) / 2);
        if (events[middle].time <= time) low = middle + 1;
        else high = middle;
      }
      return low - 1;
    }

    function renderList(current) {
      const rows = clicksOnly ? clicks : events;
      const index = clicksOnly ? events[current]?.clickIndex ?? -1 : current;
      const start = Math.floor(Math.max(0, index) / pageSize) * pageSize;
      list.classList.toggle("clicks-only", clicksOnly);
      showEvents.setAttribute("aria-pressed", String(!clicksOnly));
      showClicks.setAttribute("aria-pressed", String(clicksOnly));
      list.hidden = !rows.length;
      listEmpty.hidden = Boolean(rows.length);
      if (start !== listStart) {
        const fragment = doc.createDocumentFragment();
        listRows = [];
        for (let i = start; i < Math.min(rows.length, start + pageSize); i++) {
          const event = rows[i];
          const [name, tone] = kinds.get(event.kind);
          const entry = node("li", "event");
          const button = node("button", "event-button");
          button.type = "button";
          button.dataset.index = event.index;
          button.dataset.tone = tone;
          const signal = node("span", "event-signal");
          signal.setAttribute("aria-hidden", "true");
          const body = node("span", "event-body");
          const details = describe(event);
          const heading = clicksOnly ? clickText(event) : name;
          const note = clicksOnly ? transitionText(event) || details : details;
          body.append(node("span", "event-name", heading), node("span", "event-details", note));
          body.title = heading + " · " + details;
          const timestamp = node("time", "event-time", timecode(event.time));
          timestamp.dateTime = "PT" + event.time / 1000 + "S";
          button.append(signal, body, timestamp);
          entry.append(button);
          fragment.append(entry);
          listRows.push(button);
        }
        list.start = start + 1;
        list.replaceChildren(fragment);
        list.scrollTop = 0;
        activeRow = null;
        listStart = start;
      }
      if (activeRow) activeRow.removeAttribute("aria-current");
      activeRow = index >= 0 ? listRows[index - listStart] : null;
      if (activeRow) {
        activeRow.setAttribute("aria-current", "true");
        const row = activeRow.parentElement;
        const top = row.offsetTop;
        const bottom = top + row.offsetHeight;
        if (top < list.scrollTop) list.scrollTop = top;
        if (bottom > list.scrollTop + list.clientHeight) list.scrollTop = bottom - list.clientHeight;
      }
      const unit = clicksOnly ? "Click" : "Event";
      position.textContent = index >= 0 ? unit + " " + count.format(index + 1) + " of " + count.format(rows.length)
        : rows.length ? "Before first " + unit.toLowerCase() : "No recording";
    }

    function place(element, geometry) {
      element.style.left = (geometry.left * 100) + "%";
      element.style.top = (geometry.top * 100) + "%";
    }

    function drawScene(scene) {
      const fragment = doc.createDocumentFragment();
      for (const item of scene?.nodes || []) {
        const box = node("div", "box");
        box.dataset.role = item.role;
        if (item.id) box.classList.add("is-named");
        box.style.left = 100 * item.x / scene.width + "%";
        box.style.top = 100 * item.y / scene.height + "%";
        box.style.width = 100 * item.w / scene.width + "%";
        box.style.height = 100 * item.h / scene.height + "%";
        const text = item.id ? targetName(item.id) : roles.get(item.role);
        box.append(node("span", "box-label", text));
        box.title = text + " · " + roles.get(item.role);
        fragment.append(box);
      }
      surface.replaceChildren(fragment);
      viewport.classList.toggle("has-layout", Boolean(scene?.nodes.length));
      renderedScene = scene;
    }

    function drawInventory(ids) {
      const fragment = doc.createDocumentFragment();
      for (const id of ids || []) {
        const chip = node("span", "chip", targetName(id));
        chip.title = id;
        fragment.append(chip);
      }
      declared.replaceChildren(fragment);
      inventoryPanel.hidden = !ids?.length;
      renderedInventory = ids;
    }

    function drawCaption(action, insideGap) {
      headline.textContent = insideGap ? "Recording gap" : !action ? "Session replay"
        : action.kind === "pointerDown" ? clickText(action)
        : action.kind === "sectionLeft" ? "Left " + readable(action.section)
        : action.kind === "outcome" ? "Outcome · " + readable(action.control)
        : action.kind === "sectionEntered" ? readable(action.section) + " opened"
        : "In " + readable(action.section);
      const from = events[action?.fromClick];
      const next = clicks[(action?.clickIndex ?? -1) + 1];
      explanation.textContent = insideGap ? "Playback resumes at the next event."
        : from ? count.format(action.time - from.time) + " ms after the click in " + readable(from.section)
        : action?.kind === "pointerDown" ? transitionText(action) || describe(action)
        : action?.kind === "sectionEntered" && next ? "Next recorded click at " + timecode(next.time)
        : action?.kind === "sectionEntered" ? "No further clicks on this page."
        : action ? describe(action) : "Select an event to start.";
      caption.classList.toggle("is-click", action?.kind === "pointerDown");
      renderedAction = action;
    }

    function drawTarget(action, event) {
      activeTarget?.classList.remove("is-target");
      activeTarget = null;
      callout.hidden = true;
      if (action?.kind !== "pointerDown" || action.scene !== renderedScene) return;
      const { control, geometry } = action;
      if (control && renderedInventory) {
        activeTarget = declared.children[renderedInventory.indexOf(control)];
        if (activeTarget) {
          activeTarget.classList.add("is-target");
          declared.scrollTop = activeTarget.offsetTop - (declared.clientHeight - activeTarget.offsetHeight) / 2;
          declared.scrollLeft = activeTarget.offsetLeft - (declared.clientWidth - activeTarget.offsetWidth) / 2;
        }
      }
      if (!geometry) return;
      const { x, y } = geometry;
      // IDs can repeat. Highlight only a named node that also contains this exact press.
      if (control && renderedScene) {
        const index = renderedScene.nodes.findIndex(item => item.id === control &&
          x >= item.x && x < item.x + item.w && y >= item.y && y < item.y + item.h);
        activeTarget = surface.children[index];
        activeTarget?.classList.add("is-target");
      }
      if (event.view === geometry) {
        callout.textContent = control ? targetName(control) : action.role || "Click";
        callout.hidden = false;
        place(callout, geometry);
        callout.style.setProperty("--mik-offset", -geometry.left * 100 + "%");
        callout.classList.toggle("below", geometry.top < 0.35);
      }
    }

    function renderStage(index) {
      const event = events[index] ?? null;
      const insideGap = Boolean(events[index + 1]?.gap && elapsed > (event?.time ?? -1) &&
        elapsed < events[index + 1].time);
      const view = insideGap ? null : event?.view ?? null;
      const scene = insideGap ? null : event?.scene ?? null;
      // Screenshots only appear when their size agrees with whatever else describes the viewport.
      const candidate = insideGap || !template ? null : event?.still ?? null;
      const known = scene || view;
      const wanted = candidate && !failed.has(candidate.frame) &&
        (!known || (candidate.width === Math.ceil(known.width) && candidate.height === Math.ceil(known.height)))
        ? candidate : null;
      const visible = Boolean(wanted && loaded.has(wanted.frame));
      const size = known || wanted;

      if (event !== renderedEvent || insideGap !== renderedGap) {
        const current = insideGap ? null : event;
        const action = events[current?.action] ?? null;
        const ids = scene?.nodes.length ? null : current?.inventory ?? null;
        const refresh = scene !== renderedScene || ids !== renderedInventory || action !== renderedAction;
        if (wanted !== renderedStill) {
          if (wanted) picture.src = frameURL(wanted.frame);
          else picture.removeAttribute("src");
          picture.hidden = !wanted;
          renderedStill = wanted;
        }
        if (visible !== stillVisible) {
          viewport.classList.toggle("has-frame", visible);
          stillVisible = visible;
        }
        preload(index);
        if (scene !== renderedScene) drawScene(scene);
        if (ids !== renderedInventory || !renderedEvent) drawInventory(ids);
        if (refresh || insideGap !== renderedGap) drawCaption(action, insideGap);
        if (refresh || !renderedEvent || (view !== renderedView && view === action?.geometry)) {
          drawTarget(action, current);
        } else if (view !== renderedView) callout.hidden = true;
        const name = current?.kind === "sectionLeft" ? "" : current?.section;
        const tab = sections.get(name)?.tab;
        if (tab !== activeSection) {
          activeSection?.classList.remove("is-current");
          activeSection?.removeAttribute("aria-current");
          activeSection = tab;
          if (tab) {
            tab.classList.add("is-current");
            tab.setAttribute("aria-current", "location");
            const left = tab.offsetLeft;
            if (left < navigation.scrollLeft || left + tab.offsetWidth > navigation.scrollLeft + navigation.clientWidth) {
              navigation.scrollLeft = left - (navigation.clientWidth - tab.offsetWidth) / 2;
            }
          }
        }
        section.value.textContent = name || "—";
        control.value.textContent = action?.control || "—";
        mode.textContent = visible ? "Screenshot" : scene?.nodes.length ? "Recorded layout" : ids?.length ? "Approximate" : "Schematic";
        message.textContent = !events.length ? "No replay data"
          : insideGap ? "Missing events in this interval"
          : current?.kind === "sectionLeft" ? "Left " + readable(current.section)
          : name ? readable(name) : "Session replay";
        hint.textContent = !events.length ? "This recording has no displayable events."
          : insideGap ? "Sequence resumes at the next recorded event."
          : "No pointer sample at this time";
        viewport.hidden = !size;
        pointer.hidden = !view;
        stageMessage.hidden = Boolean(size);
        renderedEvent = event;
        renderedGap = insideGap;
      }

      if (view !== renderedView || size !== renderedEventSize) {
        dimensions.value.textContent = size ? number.format(size.width) + " × " + number.format(size.height) + " pt" : "—";
        dimensions.value.title = view
          ? "Pointer at " + number.format(view.x) + ", " + number.format(view.y) + " pt from the upper-left"
          : "";
        if (size) viewport.style.setProperty("--mik-aspect", size.ratio);
        if (view) place(pointer, view);
        renderedView = view;
        renderedEventSize = size;
      }

      for (let i = 0; i < rings.length; i++) {
        const press = view && presses[event.lastPress - i];
        const age = press ? elapsed - press.time : Infinity;
        const visible = Boolean(press && press.context === event.context && age >= 0 && age < ringLifetime);
        const ring = rings[i];
        if (ring.hidden === visible) ring.hidden = !visible;
        if (visible) {
          place(ring, press.geometry);
          ring.style.setProperty("--mik-ring-size", reducedMotion.matches ? 1 : 0.7 + age / 360);
          ring.style.opacity = reducedMotion.matches ? "0.9" : String(1 - age / ringLifetime);
        }
      }
    }

    function seek(time, exactIndex) {
      elapsed = Math.min(duration, Math.max(start, time));
      const index = exactIndex ?? lastAt(elapsed);
      if (index !== currentIndex) {
        renderList(index);
        currentIndex = index;
        const clickIndex = events[index]?.clickIndex ?? -1;
        const prior = clicks[clickIndex]?.index === index ? clickIndex - 1 : clickIndex;
        previousClick.disabled = !clicks[prior];
        nextClick.disabled = !clicks[clickIndex + 1];
        if (!previousClick.disabled) previousClick.dataset.index = clicks[prior].index;
        if (!nextClick.disabled) nextClick.dataset.index = clicks[clickIndex + 1].index;
        previousButton.disabled = index <= 0;
        nextButton.disabled = index >= events.length - 1;
      }
      renderStage(index);
      const milliseconds = Math.floor(elapsed);
      if (milliseconds !== renderedClock) {
        const display = timecode(milliseconds);
        scrubber.value = milliseconds;
        scrubber.style.setProperty("--mik-progress", (span ? (milliseconds - start) / span * 100 : 0) + "%");
        const gapNote = renderedGap ? ", missing events in this interval" : "";
        scrubber.setAttribute("aria-valuetext", display + " of " + durationDisplay + gapNote);
        clock.textContent = display;
        clock.dateTime = "PT" + milliseconds / 1000 + "S";
        renderedClock = milliseconds;
      }
    }

    function setTransport(label, icon) {
      playButton.setAttribute("aria-label", label);
      playButton.title = label;
      playButton.dataset.icon = icon;
    }

    function pause() {
      if (frame !== null) browser.cancelAnimationFrame(frame);
      frame = null;
      previousTick = null;
      playing = false;
      setTransport("Play", "play");
    }

    function tick(now) {
      if (previousTick !== null) seek(elapsed + (now - previousTick) * Number(speed.value));
      previousTick = now;
      if (elapsed >= duration) pause();
      else frame = browser.requestAnimationFrame(tick);
    }

    function play() {
      if (disposed || playing || !span) return;
      if (elapsed >= duration) seek(start, events[0].time === start ? 0 : undefined);
      playing = true;
      setTransport("Pause", "pause");
      frame = browser.requestAnimationFrame(tick);
    }

    function goTo(index) {
      pause();
      const bounded = Math.max(0, Math.min(index, events.length - 1));
      const event = events[bounded];
      if (event) seek(event.time, bounded);
    }

    function toggle() {
      if (playing) pause();
      else play();
    }

    function on(element, event, handler) {
      element.addEventListener(event, handler, { signal: listeners.signal });
    }

    on(playButton, "click", toggle);
    on(previousButton, "click", () => goTo(currentIndex - 1));
    on(nextButton, "click", () => goTo(currentIndex + 1));
    on(scrubber, "input", () => {
      pause();
      seek(scrubber.valueAsNumber);
    });
    for (const button of [showEvents, showClicks]) {
      on(button, "click", () => {
        clicksOnly = button === showClicks;
        listStart = -1;
        renderList(currentIndex);
      });
    }
    for (const container of [list, navigation, jumps]) {
      on(container, "click", event => {
        const button = event.target.closest("button[data-index]");
        if (button && !button.disabled) goTo(Number(button.dataset.index));
      });
    }
    on(list, "focusin", pause);
    on(doc, "visibilitychange", () => { previousTick = null; });
    on(reducedMotion, "change", () => renderStage(currentIndex));
    on(layout, "keydown", event => {
      if (event.target !== layout || event.altKey || event.ctrlKey || event.metaKey || event.shiftKey) return;
      switch (event.key) {
        case " ": if (!event.repeat) toggle(); break;
        case "ArrowLeft": goTo(currentIndex - 1); break;
        case "ArrowRight": goTo(currentIndex + 1); break;
        case "Home": goTo(0); break;
        case "End": goTo(events.length - 1); break;
        default: return;
      }
      event.preventDefault();
    });

    let observer = null;
    if (browser.ResizeObserver) {
      observer = new browser.ResizeObserver(drawTimeline);
      observer.observe(markerCanvas);
    } else {
      on(browser, "resize", drawTimeline);
    }
    playButton.disabled = scrubber.disabled = speed.disabled = !span;
    drawTimeline();
    const initial = sections.get(events[0]?.section)?.index ?? 0;
    seek(initial ? events[initial].time : elapsed, events.length ? initial : -1);

    const handle = {
      play,
      pause,
      destroy() {
        if (disposed) return;
        disposed = true;
        pause();
        observer?.disconnect();
        listeners.abort();
        layout.remove();
        if (addedClass) host.classList.remove("mik-replay");
        mounts.delete(host);
      }
    };
    mounts.set(host, handle);
    return handle;
  }

  function inspect(entries) {
    const { events, skipped } = readTrace(entries, 0, null);
    return { eventCount: events.length, skipped, app: events[0]?.app };
  }

  window.MIKReplay = { mount, inspect };
}());
