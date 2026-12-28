// Local images: finding them in what the agent says and does, thumbnails, and the enlarged view.
"use strict";

(() => {
  const { h } = AD;
  const GALLERY_LIMIT = 12;
  const EXTENSION = "(?:png|jpe?g|gif|webp|heic|avif|tiff?|bmp|svg)";
  const IS_IMAGE = new RegExp(`\\.${EXTENSION}$`, "i");
  // `path.png`, [name](path.png) but not ![name](path.png), which is shown in place, and /a/path.png.
  const MENTIONS = [
    new RegExp("`([^`\\n]+\\." + EXTENSION + ")`", "gi"),
    new RegExp(`(?<!!)\\[[^\\]\\n]*\\]\\(<?([^)>\\n]+\\.${EXTENSION})>?\\)`, "gi"),
    new RegExp(`(?:^|[\\s：:（(])((?:~?/)[^\\s\`"'<>()]+\\.${EXTENSION})(?![\\w/])`, "gim"),
  ];

  function resolve(reference) {
    let path = reference.trim();
    try {
      path = decodeURIComponent(path);
    } catch {
      // Not encoded, but contains a percent sign.
    }
    path = path.replace(/^file:\/\/(?:localhost)?(?=\/)/i, "");
    if (!IS_IMAGE.test(path) || /^[a-z][a-z0-9+.-]*:/i.test(path) || path.startsWith("//") || /[*?{}|]/.test(path)) return null;
    return AD.resolvePath(path);
  }

  function mentioned(text) {
    const prose = String(text || "").replace(/^\s*(```|~~~)[\s\S]*?^\s*\1/gm, "");
    const found = [];
    for (const pattern of MENTIONS) {
      for (const match of prose.matchAll(pattern)) found.push({ at: match.index, path: resolve(match[1]) });
    }
    return found.sort((a, b) => a.at - b.at).map((entry) => entry.path).filter(Boolean);
  }

  // The image a call has made or looked at.
  function ofCall(call) {
    if (call.status !== "completed") return null;
    const path = call.name === "image_generation" ? call.output : call.kind === "read" ? call.title : null;
    return path && !path.includes("\n") ? resolve(path) : null;
  }

  const nameOf = (path) => path.slice(path.lastIndexOf("/") + 1);

  function thumbnail(path, className = "thumb") {
    const name = nameOf(path);
    const image = h("img", { src: AD.fileURL(path), alt: name });
    const button = h("button", { class: className, title: name }, image);
    // The agent may name files that do not exist, or no longer do.
    image.addEventListener("error", () => button.remove(), { once: true });
    return button;
  }

  // What a finished turn has produced, below its answer.
  function galleryBlock(turn, answer) {
    const paths = new Set();
    for (const item of turn.items) {
      if (item.type === "tool" && item.data.name === "image_generation") paths.add(ofCall(item.data));
    }
    for (const item of answer) mentioned(item.data.text).forEach((path) => paths.add(path));
    paths.delete(null);
    const list = [...paths].slice(0, GALLERY_LIMIT);
    if (!list.length) return null;
    return {
      key: `images:${turn.key}`,
      signature: JSON.stringify(list),
      create: () => h("div", { class: "gallery" }, list.map((path) => thumbnail(path, "thumb large"))),
    };
  }

  // MARK: - Enlarged view

  const lightbox = document.getElementById("lightbox");
  const large = lightbox.querySelector("img");
  const caption = h("a", { class: "lightbox-name" });
  const previous = h("button", { class: "lightbox-step previous", "aria-label": "上一张" }, AD.icon("chevron"));
  const next = h("button", { class: "lightbox-step next", "aria-label": "下一张" }, AD.icon("chevron"));
  lightbox.append(previous, next, caption);
  let shown = null;

  const all = () => [...document.querySelectorAll(".thumb img, img.md-image")];

  function open(image) {
    shown = image;
    large.src = image.src;
    large.alt = image.alt;
    const url = image.src.startsWith("data:") ? null : new URL(image.src);
    const path = url && decodeURIComponent(url.pathname);
    caption.textContent = path ? nameOf(path) : image.alt;
    for (const name of ["data-kind", "data-target", "role", "title"]) caption.removeAttribute(name);
    if (path) {
      for (const [name, value] of Object.entries({ "data-kind": "file", "data-target": path, role: "link", title: "在右侧栏打开" })) {
        caption.setAttribute(name, value);
      }
    }
    const single = all().length < 2;
    previous.hidden = single;
    next.hidden = single;
    lightbox.hidden = false;
  }

  function step(offset) {
    const images = all();
    const index = images.indexOf(shown);
    if (images.length) open(images[(Math.max(0, index) + offset + images.length) % images.length]);
  }

  function close() {
    lightbox.hidden = true;
    large.removeAttribute("src");
    shown = null;
  }

  // Both return whether the event was meant for an image.
  function click(event) {
    const target = event.target;
    if (target.closest(".lightbox-step")) step(target.closest(".previous") ? -1 : 1);
    else if (target.closest("#lightbox")) {
      AD.openLink(event);
      close();
    } else if (target.closest(".thumb")) open(target.closest(".thumb").firstElementChild);
    else if (target.matches("img.md-image")) open(target);
    else return false;
    return true;
  }

  function key(event) {
    if (lightbox.hidden) return false;
    if (event.key === "Escape" || event.key === " ") close();
    else if (event.key === "ArrowLeft") step(-1);
    else if (event.key === "ArrowRight") step(1);
    else return false;
    event.preventDefault();
    return true;
  }

  AD.images = { ofCall, thumbnail, galleryBlock, close, click, key };
})();
