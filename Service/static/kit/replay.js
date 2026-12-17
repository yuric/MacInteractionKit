(function () {
  "use strict";

  const mounts = new WeakMap();
  const kinds = new Map([
    ["sectionEntered", ["Entered section", "section"]],
    ["sectionTime", ["Time in section", "section"]],
    ["sectionLeft", ["Left section", "section"]],
    ["controlsChanged", ["Controls changed", "control"]],
    ["pointerDown", ["Pointer press", "press"]],
    ["movement", ["Pointer sample", "sample"]],
    ["outcome", ["Outcome", "outcome"]]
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

  function readGeometry(raw) {
    if (!pair(raw.viewport) || !pair(raw.point)) return null;
    const [width, height] = raw.viewport;
    const [x, y] = raw.point;
    const ratio = width / height;
    // SDK pointer coordinates are rounded even when the viewport has fractional dimensions.
    if (width <= 0 || height <= 0 || !Number.isFinite(ratio) || ratio <= 0 ||
        x < 0 || y < 0 || x > width + 0.5 || y > height + 0.5) return null;
    return { width, height, x, y, ratio, left: Math.min(1, x / width), top: Math.min(1, y / height) };
  }

  function readTrace(entries, previousSequence) {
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
      recording = raw.recording;
      const isPointer = raw.kind === "pointerDown" || raw.kind === "movement";
      events.push({
        sequence: raw.sequence, time: raw.elapsedMS, kind: raw.kind, section: label(raw.section),
        active: raw.activeMS, focused: raw.keyWindowMS,
        control: label(raw.control), app: label(raw.app), build: label(raw.build),
        controls: Array.isArray(raw.controls) ? raw.controls.slice(0, 4).map(label).filter(Boolean) : [],
        controlCount: Array.isArray(raw.controls) ? raw.controls.length : 0,
        isPointer, geometry: isPointer ? readGeometry(raw) : null
      });
    }

    events.sort((a, b) => a.sequence - b.sequence);
    const ordered = [];
    const presses = [];
    let missing = 0;
    let previous = null;
    let view = null;
    let lastPress = -1;
    let context = 0;
    for (const event of events) {
      if (previous && (event.sequence <= previous.sequence || event.time < previous.time)) {
        skipped++;
        continue;
      }
      event.gap = event.sequence - (previous?.sequence ?? previousSequence) - 1;
      missing += event.gap;
      const sectionChange = event.kind === "sectionEntered" || event.kind === "sectionLeft" ||
        event.section !== previous?.section;
      const viewportChange = view && event.geometry &&
        (view.width !== event.geometry.width || view.height !== event.geometry.height);
      if (event.gap || sectionChange || viewportChange || (event.isPointer && !event.geometry)) {
        view = null;
        lastPress = -1;
        context++;
      }
      if (event.geometry) view = event.geometry;
      if (event.kind === "pointerDown" && event.geometry) {
        lastPress = presses.length;
        presses.push({ time: event.time, geometry: event.geometry, context });
      }
      event.view = view;
      event.lastPress = lastPress;
      event.context = context;
      previous = event;
      ordered.push(event);
    }
    return { events: ordered, presses, missing, skipped };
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
      const more = event.controlCount - event.controls.length;
      pieces.push(event.controls.join(", ") + (more > 0 ? " +" + count.format(more) : ""));
    }
    if (event.geometry) pieces.push(number.format(event.geometry.x) + ", " + number.format(event.geometry.y) + " pt");
    if (event.gap) pieces.push(count.format(event.gap) + " missing before #" + event.sequence);
    return pieces.filter(Boolean).join(" · ");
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
    const previousSequence = Number(host.dataset.previous) || 0;
    const { events, presses, missing, skipped } = readTrace(entries, previousSequence);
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
    chrome.append(lights, title, node("span", "mode", "Schematic"));

    const stage = node("div", "stage");
    stage.setAttribute("aria-hidden", "true");
    const viewport = node("div", "viewport");
    const pointer = node("div", "pointer");
    const rings = Array.from({ length: 6 }, () => node("span", "ring"));
    viewport.append(...rings, pointer);
    const stageMessage = node("div", "stage-message");
    const crosshair = node("span", "crosshair");
    const message = node("strong", "message");
    const hint = node("span", "hint");
    stageMessage.append(crosshair, message, hint);
    stage.append(viewport, stageMessage);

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
    player.append(chrome, stage, metadata, playback);

    const inspector = node("section", "inspector");
    inspector.setAttribute("aria-label", "Recorded events");
    const inspectorHeader = node("header", "inspector-header");
    const inspectorTitle = node("h2", "inspector-title", "Events");
    const eventCount = node("span", "count", count.format(events.length));
    eventCount.setAttribute("aria-label", count.format(events.length) + " recorded events");
    inspectorHeader.append(inspectorTitle, eventCount);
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
    let listStart = -1;
    let listRows = [];
    let activeRow = null;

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

    function renderList(index) {
      const start = Math.floor(Math.max(0, index) / pageSize) * pageSize;
      list.hidden = !events.length;
      listEmpty.hidden = Boolean(events.length);
      if (start !== listStart) {
        const fragment = doc.createDocumentFragment();
        listRows = [];
        for (let i = start; i < Math.min(events.length, start + pageSize); i++) {
          const event = events[i];
          const [name, tone] = kinds.get(event.kind);
          const entry = node("li", "event");
          const button = node("button", "event-button");
          button.type = "button";
          button.dataset.index = i;
          button.dataset.tone = tone;
          const signal = node("span", "event-signal");
          signal.setAttribute("aria-hidden", "true");
          const body = node("span", "event-body");
          const details = describe(event);
          body.append(node("span", "event-name", name), node("span", "event-details", details));
          if (details) body.title = details;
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
      position.textContent = index >= 0 ? "Event " + count.format(index + 1) + " of " + count.format(events.length)
        : events.length ? "Before first event" : "No recording";
    }

    function place(element, geometry) {
      element.style.left = (geometry.left * 100) + "%";
      element.style.top = (geometry.top * 100) + "%";
    }

    function renderStage(index) {
      const event = events[index] ?? null;
      const insideGap = Boolean(events[index + 1]?.gap && elapsed > (event?.time ?? -1) &&
        elapsed < events[index + 1].time);
      const view = insideGap ? null : event?.view ?? null;

      if (event !== renderedEvent || insideGap !== renderedGap) {
        section.value.textContent = !insideGap && event?.kind !== "sectionLeft" ? event?.section || "—" : "—";
        control.value.textContent = !insideGap ? event?.control || "—" : "—";
        message.textContent = !events.length ? "No replay data"
          : insideGap ? "Missing events in this interval"
          : "No pointer sample at this time";
        hint.textContent = !events.length ? "This recording has no displayable events."
          : insideGap ? "Sequence resumes at the next recorded event."
          : "Play or step through the recording.";
        viewport.hidden = !view;
        stageMessage.hidden = Boolean(view);
        renderedEvent = event;
        renderedGap = insideGap;
      }

      if (view !== renderedView || renderedClock < 0) {
        const geometryText = view ? number.format(view.width) + " × " + number.format(view.height) + " pt" : "—";
        dimensions.value.textContent = geometryText;
        dimensions.value.title = view
          ? "Pointer at " + number.format(view.x) + ", " + number.format(view.y) + " pt from the upper-left"
          : "";
        if (view) {
          viewport.style.setProperty("--mik-aspect", view.ratio);
          place(pointer, view);
        }
        renderedView = view;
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
    on(list, "click", event => {
      const button = event.target.closest("button[data-index]");
      if (button) goTo(Number(button.dataset.index));
    });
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
    seek(elapsed, events.length ? 0 : -1);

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

  window.MIKReplay = { mount };
}());
