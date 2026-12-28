// Shared helpers. Scripts are classic (not modules) and publish their API on `AD`.
"use strict";

const AD = {
  // What the page knows about the session being shown; replaced by every `show`.
  state: {
    generation: 0,
    sessionID: null,
    cwd: null,
    home: null,
    runningSince: null,
    // Expansion state the user chose, by key. Survives re-rendering.
    open: new Map(),
  },
};

(() => {
  // Builds an element. Strings are always inserted as text, never as markup.
  AD.h = (tag, attributes, ...children) => {
    const element = document.createElement(tag);
    if (tag === "button") element.type = "button";
    for (const [name, value] of Object.entries(attributes || {})) {
      if (value === undefined || value === null || value === false) continue;
      if (name === "class") element.className = value;
      else element.setAttribute(name, value === true ? "" : String(value));
    }
    for (const child of children.flat()) {
      if (child === undefined || child === null || child === false) continue;
      element.append(child instanceof Node ? child : document.createTextNode(String(child)));
    }
    return element;
  };

  // Original 16 px line icons. The markup is constant, so parsing it is safe.
  const ICONS = {
    command: '<rect x="1.5" y="2.5" width="13" height="11" rx="2.5"/><path d="M4.5 6l2 2-2 2M8.5 10.5h3"/>',
    edit: '<path d="M10.7 2.8a1.5 1.5 0 0 1 2.1 2.1L6 11.7l-2.8.8.8-2.8zM9.6 3.9l2.1 2.1"/>',
    read: '<path d="M4 1.8h5.2L12.5 5v8.2a1 1 0 0 1-1 1H4a1 1 0 0 1-1-1V2.800a1 1 0 0 1 1-1zM9 2v3.200h3.300M5.500 8.300h4.500M5.500 11h3"/>',
    search: '<circle cx="7" cy="7" r="4.500"/><path d="M10.400 10.400L14 14"/>',
    web: '<circle cx="8" cy="8" r="6.200"/><path d="M1.800 8h12.400M8 1.800c3.600 3.600 3.600 8.800 0 12.400M8 1.800c-3.600 3.600-3.600 8.800 0 12.400"/>',
    mcp: '<path d="M8 1.600l5.600 3.200v6.400L8 14.400l-5.600-3.200V4.800z"/><circle cx="8" cy="8" r="2"/>',
    agent: '<circle cx="8" cy="3.600" r="2"/><circle cx="3.800" cy="12" r="2"/><circle cx="12.200" cy="12" r="2"/><path d="M7 5.400l-2.300 4.800M9 5.400l2.300 4.800"/>',
    other: '<path d="M2 5h6.500M12 5h2M2 11h2M7.500 11H14"/><circle cx="10.200" cy="5" r="1.700"/><circle cx="5.800" cy="11" r="1.700"/>',
    reasoning: '<path d="M8 1.800l1.500 4.700 4.700 1.500-4.700 1.500L8 14.200 6.500 9.500 1.800 8l4.700-1.500z"/>',
    chevron: '<path d="M6 3.800L10.200 8 6 12.200"/>',
    down: '<path d="M8 3v10M3.800 8.800L8 13l4.200-4.200"/>',
    copy: '<rect x="5.500" y="5.500" width="8" height="8.500" rx="1.800"/><path d="M10.500 3.200V3a1 1 0 0 0-1-1H3.500a1 1 0 0 0-1 1v6.500a1 1 0 0 0 1 1h.2"/>',
    check: '<path d="M3 8.500l3.200 3.200L13 4.800"/>',
    cross: '<path d="M4.200 4.200l7.600 7.600M11.800 4.200l-7.600 7.600"/>',
    dash: '<path d="M3.500 8h9"/>',
    spinner: '<path d="M8 2.200a5.800 5.800 0 1 1-5.800 5.800"/>',
    file: '<path d="M4 1.800h5.200L12.500 5v8.200a1 1 0 0 1-1 1H4a1 1 0 0 1-1-1V2.800a1 1 0 0 1 1-1zM9 2v3.200h3.300"/>',
    image: '<rect x="1.800" y="2.800" width="12.400" height="10.400" rx="2"/><circle cx="5.600" cy="6.200" r="1.200"/><path d="M2.500 12l3.800-3.500 2.400 2.200 2-1.800 3 2.800"/>',
    failed: '<circle cx="8" cy="8" r="6.200"/><path d="M5.800 5.800l4.400 4.400M10.200 5.800l-4.400 4.400"/>',
    declined: '<circle cx="8" cy="8" r="6.200"/><path d="M3.700 12.300l8.600-8.600"/>',
    cancelled: '<circle cx="8" cy="8" r="6.200"/><path d="M5.500 8h5"/>',
    waiting: '<circle cx="8" cy="8" r="6.200"/><path d="M8 4.800V8l2.200 1.500"/>',
    warning: '<path d="M7.1 2.6a1 1 0 0 1 1.8 0l5.6 10.1a1 1 0 0 1-.9 1.5H2.4a1 1 0 0 1-.9-1.5zM8 6.200v3.300M8 11.700v.1"/>',
    pending: '<circle cx="8" cy="8" r="5.800"/>',
    inProgress: '<circle cx="8" cy="8" r="5.800"/><circle class="fill" cx="8" cy="8" r="2.600"/>',
    completed: '<circle cx="8" cy="8" r="5.800"/><path d="M5.300 8.200l1.900 1.900 3.600-3.900"/>',
  };

  const templates = new Map();
  AD.icon = (name) => {
    let template = templates.get(name);
    if (!template) {
      template = document.createElement("template");
      template.innerHTML =
        `<svg class="icon icon-${name}" viewBox="0 0 16 16" width="16" height="16" fill="none" stroke="currentColor" ` +
        `stroke-width="1.3" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">${ICONS[name]}</svg>`;
      templates.set(name, template);
    }
    return template.content.firstElementChild.cloneNode(true);
  };

  // Fonts, size and spacing chosen by the user; the style sheet turns them into everything else.
  AD.setStyle = (json) => {
    const style = JSON.parse(json);
    const root = document.documentElement.style;
    const font = (name, family) => {
      if (!family) return root.removeProperty(name);
      root.setProperty(name, "");
      const fallback = getComputedStyle(document.documentElement).getPropertyValue(name);
      root.setProperty(name, `"${family.replace(/["\\\n]/g, "")}", ${fallback}`);
    };
    font("--sans", style.textFont);
    font("--mono", style.codeFont);
    root.setProperty("--px", `${style.textSize / 14}px`);
    root.setProperty("--gap", `${style.gap}px`);
    root.setProperty("--line-height", String(style.lineHeight));
  };

  AD.post = (message) => window.webkit?.messageHandlers?.agentdesk?.postMessage(message);

  // Handles a click on a reference to a file or web address.
  AD.openLink = (event) => {
    const link = event.target.closest("[data-kind]");
    if (!link) return false;
    event.preventDefault();
    if (link.dataset.kind === "url") AD.post({ type: "openURL", url: link.dataset.target });
    else AD.post({ type: "openFile", path: link.dataset.target, line: Number(link.dataset.line) || null });
    return true;
  };

  AD.copy = (button) => {
    const text = button.hasAttribute("data-copy-code")
      ? button.closest(".code-block").querySelector("code").textContent
      : button.adCopy;
    if (typeof text !== "string") return;
    AD.post({ type: "copy", text });
    button.classList.add("copied");
    clearTimeout(button.adTimer);
    button.adTimer = setTimeout(() => button.classList.remove("copied"), 1500);
  };

  AD.copyButton = (text, label = "复制") => {
    const button = AD.h("button", { class: "copy", "data-copy": true, title: label, "aria-label": label },
      AD.icon("copy"), AD.h("span", null, label));
    button.adCopy = text;
    return button;
  };

  AD.disclosure = (key, open, className, ...children) =>
    AD.h("button", { class: className, "data-toggle": key, "aria-expanded": String(open) },
      ...children, AD.icon("chevron"));

  AD.isOpen = (key, fallback = false) => AD.state.open.get(key) ?? fallback;

  AD.duration = (ms) => {
    const seconds = Math.round(ms / 1000);
    if (seconds < 60) return `${seconds} 秒`;
    const minutes = Math.floor(seconds / 60);
    if (minutes < 60) return seconds % 60 ? `${minutes} 分 ${seconds % 60} 秒` : `${minutes} 分`;
    return minutes % 60 ? `${Math.floor(minutes / 60)} 小时 ${minutes % 60} 分` : `${Math.floor(minutes / 60)} 小时`;
  };

  AD.time = (timestamp) => {
    const date = new Date(timestamp);
    const now = new Date();
    const clock = `${String(date.getHours()).padStart(2, "0")}:${String(date.getMinutes()).padStart(2, "0")}`;
    if (date.toDateString() === now.toDateString()) return clock;
    const day = `${date.getMonth() + 1}月${date.getDate()}日 ${clock}`;
    return date.getFullYear() === now.getFullYear() ? day : `${date.getFullYear()}年${day}`;
  };

  // Shortens an absolute path for display.
  AD.displayPath = (path) => {
    const { cwd, home } = AD.state;
    if (cwd && path.startsWith(`${cwd}/`)) return path.slice(cwd.length + 1);
    if (home && path.startsWith(`${home}/`)) return `~${path.slice(home.length)}`;
    return path;
  };

  // Absolute form of a path mentioned in the transcript; `null` when it cannot be known.
  AD.resolvePath = (path) => {
    const { cwd, home } = AD.state;
    if (path.startsWith("/")) return path;
    if (path.startsWith("~/")) return home ? home + path.slice(1) : null;
    return cwd ? `${cwd.replace(/\/$/, "")}/${path.replace(/^\.\//, "")}` : null;
  };

  AD.fileURL = (path) => `agentdesk-transcript://file${path.split("/").map(encodeURIComponent).join("/")}`;

  // A path that truncates in the middle: the directory shrinks first, the file name stays.
  AD.pathLabel = (path, className = "") => {
    const shown = AD.displayPath(path);
    const slash = shown.lastIndexOf("/");
    return AD.h("span", { class: `path ${className}`, title: path },
      slash > 0 && AD.h("span", { class: "path-head" }, shown.slice(0, slash)),
      AD.h("span", { class: "path-tail" }, slash > 0 ? shown.slice(slash) : shown));
  };

  AD.stats = (additions, deletions) =>
    AD.h("span", { class: "stats" },
      AD.h("span", { class: "added" }, `+${additions}`),
      AD.h("span", { class: "deleted" }, `−${deletions}`));

  // Keyed reconciliation: an element is kept while its key matches and rebuilt or patched only
  // when its signature changes, so scroll positions and selections survive updates.
  AD.reconcile = (parent, blocks) => {
    const existing = new Map();
    for (const child of parent.children) existing.set(child.dataset.key, child);
    let cursor = parent.firstElementChild;
    for (const block of blocks) {
      let element = existing.get(block.key);
      existing.delete(block.key);
      if (element && element.adSignature !== block.signature && !patched(block, element)) {
        if (cursor === element) cursor = element.nextElementSibling;
        element.remove();
        element = null;
      }
      if (!element) element = safely(block);
      element.adSignature = block.signature;
      element.dataset.key = block.key;
      if (element === cursor) cursor = cursor.nextElementSibling;
      else parent.insertBefore(element, cursor);
      if (block.children) AD.reconcile(element.adBody, block.children);
    }
    for (const element of existing.values()) element.remove();
  };

  // `false` when the element has to be built anew.
  function patched(block, element) {
    if (!block.patch) return false;
    try {
      block.patch(element);
      return true;
    } catch (error) {
      console.error(error);
      return false;
    }
  }

  // One malformed item must not take the rest of the transcript with it.
  function safely(block) {
    try {
      return block.create();
    } catch (error) {
      console.error(error);
      const fallback = AD.h("div", { class: "notice info" }, "这条内容无法显示");
      fallback.adBody = fallback;
      return fallback;
    }
  }
})();
