// A text file: Markdown as a page, everything else as highlighted source with line numbers.
"use strict";

(() => {
  const { h, state } = AD;
  const root = document.getElementById("document");
  const page = document.documentElement;
  let shown = null;

  function source(text, language, line) {
    const lines = text.split("\n");
    // The newline at the end of a file does not start another line.
    if (lines.length > 1 && lines.at(-1) === "") lines.pop();
    const code = h("code", { class: "hljs" });
    code.innerHTML = AD.markdown.highlight(lines.join("\n"), language);
    const marker = line > 0 && line <= lines.length ? h("div", { class: "source-mark" }) : null;
    marker?.style.setProperty("--row", String(line - 1));
    return h("div", { class: "source" },
      h("pre", { class: "source-lines", "aria-hidden": "true" }, lines.map((_, index) => index + 1).join("\n")),
      h("div", { class: "source-text" }, marker, h("pre", null, code)));
  }

  // Keeps the reader's place when the same file is shown again because it has changed.
  function show(json) {
    const next = JSON.parse(json);
    const isSame = shown?.path === next.path && shown.isMarkdown === next.isMarkdown && shown.line === next.line;
    const top = isSame ? page.scrollTop : 0;
    shown = next;
    state.cwd = next.directory;
    state.home = next.home;
    AD.images.close();
    if (next.isMarkdown) {
      const container = h("article", { class: "md" });
      AD.markdown.render(container, next.text);
      root.replaceChildren(container);
    } else {
      root.replaceChildren(source(next.text, next.language, next.line));
    }
    const mark = isSame ? null : root.querySelector(".source-mark");
    if (!isSame) page.scrollLeft = 0;
    // `scrollIntoView` would also scroll sideways when lines are long.
    page.scrollTop = mark ? page.scrollTop + mark.getBoundingClientRect().top - page.clientHeight / 3 : top;
  }

  document.addEventListener("click", (event) => {
    const target = event.target;
    if (AD.images.click(event)) return;
    if (AD.openLink(event)) return;
    const button = target.closest("button[data-copy-code]");
    if (button) AD.copy(button);
  });

  document.addEventListener("keydown", (event) => {
    if (AD.images.key(event)) return;
    if (event.key === "Enter" && event.target.matches?.("[role=link]")) event.target.click();
  });

  window.documentPage = { show, setStyle: AD.setStyle };
  AD.post({ type: "ready" });
})();
