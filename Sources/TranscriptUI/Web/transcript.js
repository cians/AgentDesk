// The transcript itself: the item store, windowed rendering, scrolling and user interaction.
"use strict";

(() => {
  const { h, state } = AD;
  const INITIAL_TURNS = 40;
  const TURN_STEP = 20;

  const root = document.getElementById("transcript");
  const container = document.getElementById("turns");
  const working = document.getElementById("working");
  const elapsed = document.getElementById("elapsed");
  const jump = document.getElementById("jump");
  const lightbox = document.getElementById("lightbox");
  const page = document.documentElement;

  let items = [];
  let positions = new Map();
  let revisions = new Map();
  let turns = [];
  let turnOfItem = new Map();
  // Index of the oldest turn in the page; earlier ones are added as the reader scrolls up.
  let first = 0;
  let sections = new Map();
  const dirty = new Set();
  let structureChanged = false;
  let scheduled = false;
  // Whether the view follows new content at the bottom.
  let stick = true;
  let lastTop = 0;
  let timer = null;

  const rev = (item) => revisions.get(item.id) || 0;

  function addToTurns(item) {
    let turn = turns.at(-1);
    if (!turn || item.type === "user" || turn.end) {
      if (turn) dirty.add(turn);
      turn = { key: item.id, user: null, end: null, items: [] };
      turns.push(turn);
      structureChanged = true;
    }
    if (item.type === "user") turn.user = item;
    else if (item.type === "turnEnd") turn.end = item;
    else turn.items.push(item);
    turnOfItem.set(item.id, turn);
    dirty.add(turn);
  }

  function segment() {
    const firstKey = turns[first]?.key;
    turns = [];
    turnOfItem = new Map();
    // The old turn objects must not be rendered again.
    dirty.clear();
    items.forEach(addToTurns);
    const index = turns.findIndex((turn) => turn.key === firstKey);
    first = index >= 0 ? index : Math.max(0, turns.length - INITIAL_TURNS);
  }

  function isValid(item) {
    return item && typeof item.id === "string" && typeof item.type === "string" &&
      item.data && typeof item.data === "object";
  }

  function upsert(item) {
    if (!isValid(item)) return;
    place(item);
    // An agent's status may also be shown where earlier calls mentioned it.
    for (const id of AD.agents.register(item)) {
      const turn = turnOfItem.get(id);
      if (turn) dirty.add(turn);
    }
  }

  function place(item) {
    revisions.set(item.id, (revisions.get(item.id) || 0) + 1);
    const position = positions.get(item.id);
    if (position === undefined) {
      positions.set(item.id, items.length);
      items.push(item);
      addToTurns(item);
      return;
    }
    const previous = items[position];
    items[position] = item;
    if (previous.type !== item.type) {
      segment();
      return;
    }
    const turn = turnOfItem.get(item.id);
    if (item.type === "user") turn.user = item;
    else if (item.type === "turnEnd") turn.end = item;
    else turn.items[turn.items.indexOf(previous)] = item;
    dirty.add(turn);
  }

  function append(id, delta) {
    const item = items[positions.get(id)];
    if (!item || typeof delta !== "string") return;
    if (item.type === "assistant" || item.type === "reasoning") item.data.text += delta;
    else if (item.type === "tool") item.data.output = (item.data.output || "") + delta;
    else return;
    revisions.set(id, rev(item) + 1);
    dirty.add(turnOfItem.get(id));
  }

  // MARK: - Rendering

  const runningTurn = () => {
    const turn = turns.at(-1);
    return state.runningSince !== null && turn && !turn.end ? turn : null;
  };

  function section(turn) {
    let element = sections.get(turn.key);
    if (!element) {
      element = h("section", { class: "turn" });
      element.adTurn = turn;
      sections.set(turn.key, element);
      dirty.add(turn);
    }
    element.adTurn = turn;
    return element;
  }

  function fill(turn) {
    const element = sections.get(turn.key);
    if (element) AD.reconcile(element, AD.turns.describe(turn, rev, turn === runningTurn()));
  }

  // Brings the page up to date with the store.
  function render() {
    scheduled = false;
    if (!dirty.size && !structureChanged) return updateWorking();
    const anchor = stick ? null : captureAnchor();
    if (structureChanged) {
      structureChanged = false;
      const wanted = turns.slice(first).map(section);
      const keep = new Set(wanted);
      for (const [key, element] of sections) {
        if (!keep.has(element)) {
          sections.delete(key);
          element.remove();
        }
      }
      let cursor = container.firstElementChild;
      for (const element of wanted) {
        if (element === cursor) cursor = cursor.nextElementSibling;
        else container.insertBefore(element, cursor);
      }
    }
    dirty.forEach(fill);
    const changed = [...dirty].map((turn) => sections.get(turn.key)).filter(Boolean);
    dirty.clear();
    updateWorking();
    measure(changed);
    if (stick) follow();
    else restoreAnchor(anchor);
  }

  // Coalesces changes to one render per frame. The timer covers hidden windows, where
  // animation frames are not delivered.
  function schedule() {
    if (scheduled) return;
    scheduled = true;
    const run = () => scheduled && render();
    requestAnimationFrame(run);
    setTimeout(run, 100);
  }

  // Shows "展开" on user messages that the line clamp actually cuts off.
  function measure(elements) {
    const texts = elements.flatMap((element) => [...element.querySelectorAll(".bubble-text.clamp")]);
    const cut = texts.map((text) => text.scrollHeight > text.clientHeight + 1);
    texts.forEach((text, index) => {
      text.classList.toggle("cut", cut[index]);
      text.nextElementSibling.hidden = !cut[index];
    });
  }

  function updateWorking() {
    const last = items.at(-1);
    const streaming = last?.type === "assistant" && last.data.isStreaming && last.data.text;
    const show = state.runningSince !== null && !streaming;
    working.hidden = !show;
    if (show) tick();
  }

  function tick() {
    const seconds = Math.max(0, Math.floor((Date.now() - state.runningSince) / 1000));
    elapsed.textContent = seconds >= 1 ? AD.duration(seconds * 1000) : "";
  }

  function setRunning(since) {
    state.runningSince = typeof since === "number" ? since : null;
    clearInterval(timer);
    timer = state.runningSince === null ? null : setInterval(tick, 1000);
    for (const turn of turns.slice(-2)) dirty.add(turn);
  }

  // MARK: - Scrolling

  const distanceFromBottom = () => page.scrollHeight - page.scrollTop - page.clientHeight;

  function follow() {
    page.scrollTop = page.scrollHeight;
    lastTop = page.scrollTop;
    updateJump();
  }

  function updateJump() {
    jump.hidden = stick || distanceFromBottom() < 80;
  }

  function captureAnchor() {
    for (const element of container.querySelectorAll(":scope > .turn > *")) {
      const { top, bottom } = element.getBoundingClientRect();
      if (bottom > 0) return { element, top };
    }
    return null;
  }

  function restoreAnchor(anchor) {
    if (anchor?.element.isConnected) page.scrollTop += anchor.element.getBoundingClientRect().top - anchor.top;
    lastTop = page.scrollTop;
    updateJump();
  }

  function prepend() {
    const height = page.scrollHeight;
    const top = page.scrollTop;
    const from = Math.max(0, first - TURN_STEP);
    const added = turns.slice(from, first).map(section);
    first = from;
    container.prepend(...added);
    added.forEach((element) => fill(element.adTurn));
    added.forEach((element) => dirty.delete(element.adTurn));
    measure(added);
    page.scrollTop = top + page.scrollHeight - height;
    lastTop = page.scrollTop;
  }

  function loadOlder() {
    // `clientHeight` is zero until the view is in a window.
    while (first > 0 && page.clientHeight > 0 && page.scrollTop < page.clientHeight) prepend();
  }

  addEventListener("scroll", () => {
    const top = page.scrollTop;
    if (top < lastTop && distanceFromBottom() > 1) stick = false;
    else if (distanceFromBottom() < 24) stick = true;
    lastTop = top;
    updateJump();
    loadOlder();
  }, { passive: true });

  // Reacts before the scroll happens, so that streaming cannot pull the reader back down.
  addEventListener("wheel", (event) => {
    if (event.deltaY < 0 && !event.target.closest?.(".detail, pre, .diff")) stick = false;
  }, { passive: true });

  addEventListener("resize", () => {
    measure([container]);
    if (stick) follow();
    loadOlder();
  });

  new ResizeObserver(() => (stick ? follow() : updateJump())).observe(root);

  // MARK: - Interaction

  function toggle(button) {
    const key = button.dataset.toggle;
    state.open.set(key, button.getAttribute("aria-expanded") !== "true");
    const element = button.closest("section.turn");
    if (!element) return;
    const before = button.getBoundingClientRect().top;
    // The clicked row stays where it is instead of being dragged along with the bottom.
    stick = false;
    fill(element.adTurn);
    measure([element]);
    const after = element.querySelector(`[data-toggle="${CSS.escape(key)}"]`);
    if (after) {
      page.scrollTop += after.getBoundingClientRect().top - before;
      after.focus({ preventScroll: true });
    }
    stick = distanceFromBottom() < 24;
    lastTop = page.scrollTop;
    updateJump();
  }

  function copy(button) {
    const text = button.hasAttribute("data-copy-code")
      ? button.closest(".code-block").querySelector("code").textContent
      : button.adCopy;
    if (typeof text !== "string") return;
    AD.post({ type: "copy", text });
    button.classList.add("copied");
    clearTimeout(button.adTimer);
    button.adTimer = setTimeout(() => button.classList.remove("copied"), 1500);
  }

  function enlarge(image) {
    lightbox.firstElementChild.src = image.src;
    lightbox.firstElementChild.alt = image.alt;
    lightbox.hidden = false;
  }

  function closeLightbox() {
    lightbox.hidden = true;
    lightbox.firstElementChild.removeAttribute("src");
  }

  document.addEventListener("click", (event) => {
    const target = event.target;
    if (target.closest("#lightbox")) return closeLightbox();
    const agent = target.closest("[data-agent]");
    if (agent) return AD.post({ type: "openSubagent", id: agent.dataset.agent });
    const link = target.closest("[data-kind]");
    if (link) {
      event.preventDefault();
      if (link.dataset.kind === "url") AD.post({ type: "openURL", url: link.dataset.target });
      else AD.post({ type: "openFile", path: link.dataset.target, line: Number(link.dataset.line) || null });
      return;
    }
    const button = target.closest("button");
    if (button?.hasAttribute("data-copy") || button?.hasAttribute("data-copy-code")) copy(button);
    else if (button?.hasAttribute("data-toggle")) toggle(button);
    else if (button?.classList.contains("thumb")) enlarge(button.firstElementChild);
    else if (target.matches("img.md-image")) enlarge(target);
  });

  document.addEventListener("keydown", (event) => {
    if (event.key === "Escape" && !lightbox.hidden) {
      closeLightbox();
      event.preventDefault();
    } else if ((event.key === "Enter" || event.key === " ") && event.target.matches?.("a[role=link], code[role=link]")) {
      event.target.click();
      event.preventDefault();
    }
  });

  jump.append(AD.icon("down"));
  jump.addEventListener("click", () => {
    stick = true;
    follow();
  });

  // MARK: - API called by the app

  function show(json) {
    const payload = JSON.parse(json);
    const sessionID = payload.sessionID ?? null;
    if (sessionID !== state.sessionID) state.open.clear();
    state.sessionID = sessionID;
    state.generation = payload.generation;
    state.cwd = payload.workingDirectory || null;
    state.home = payload.home || null;
    closeLightbox();
    container.replaceChildren();
    sections = new Map();
    items = [];
    positions = new Map();
    revisions = new Map();
    turns = [];
    turnOfItem = new Map();
    dirty.clear();
    first = 0;
    stick = true;
    for (const item of payload.items) {
      if (!isValid(item)) continue;
      const position = positions.get(item.id);
      if (position === undefined) {
        positions.set(item.id, items.length);
        items.push(item);
      } else {
        items[position] = item;
      }
    }
    AD.agents.reset();
    items.forEach(AD.agents.register);
    items.forEach(addToTurns);
    first = Math.max(0, turns.length - INITIAL_TURNS);
    setRunning(payload.runningSince);
    dirty.clear();
    turns.slice(first).forEach((turn) => dirty.add(turn));
    structureChanged = true;
    // Rendered and scrolled in one task, so a new session never appears at the wrong position.
    render();
    loadOlder();
    follow();
  }

  function update(json) {
    const payload = JSON.parse(json);
    if (payload.generation !== state.generation) return;
    for (const operation of payload.operations) {
      if (operation.op === "upsert") upsert(operation.item);
      else if (operation.op === "append") append(operation.id, operation.delta);
    }
    if (payload.running) setRunning(payload.running.since);
    schedule();
  }

  window.transcript = {
    show,
    update,
    scrollToBottom() {
      render();
      stick = true;
      follow();
    },
    // Resolves once everything received so far is on screen.
    async settle() {
      render();
      await new Promise((resolve) => {
        requestAnimationFrame(() => requestAnimationFrame(resolve));
        setTimeout(resolve, 100);
      });
      if (stick) follow();
    },
  };

  AD.post({ type: "ready" });
})();
