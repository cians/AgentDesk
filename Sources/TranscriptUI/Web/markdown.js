// Markdown rendering. Transcript text is hostile: raw HTML stays disabled, links carry no `href`,
// and nothing here ever produces a remote resource.
"use strict";

(() => {
  const md = window.markdownit({ html: false, linkify: true, breaks: true });
  // Fuzzy matching would turn file names such as README.md into web links.
  md.linkify.set({ fuzzyLink: false, fuzzyEmail: false });
  const escape = md.utils.escapeHtml;

  const DATA_IMAGE = /^data:image\/(png|jpe?g|gif|webp);/i;
  const SCHEME = /^[a-z][a-z0-9+.-]*:/i;
  // `:12`, `:12:5`, `:12-20` and `#L12-L20` suffixes.
  const LINE_SUFFIX = /^(.*?)(?::(\d+)(?::\d+|-\d+)?|#L(\d+)(?:-L?\d+)?)?$/s;
  // Extensions that make a bare name such as `package.json` a file rather than `object.member`.
  // Common member names (log, env, lock, patch, …) are deliberately absent.
  const EXTENSIONS = new Set((
    "swift m mm h c cc cpp hpp cs go rs rb py js mjs cjs ts tsx jsx vue svelte java kt kts scala sh zsh bash fish " +
    "ps1 sql json jsonl yaml yml toml xml plist ini cfg conf md mdx txt rst csv tsv html htm css scss " +
    "less php lua pl dart ex exs erl zig nim gradle proto graphql tf dockerfile " +
    "png jpg jpeg gif svg webp pdf entitlements pbxproj xcconfig xib storyboard"
  ).split(" "));

  const decode = (text) => {
    try {
      return decodeURIComponent(text);
    } catch {
      return text;
    }
  };

  // What a link points at: a web address, a local file, or nothing AgentDesk will follow.
  function classify(href) {
    if (/^(https?|mailto):/i.test(href)) return { kind: "url", target: href };
    let text = decode(href);
    if (/^file:/i.test(text)) {
      const match = /^file:(?:\/\/(?:localhost)?)?(\/(?!\/).*)$/is.exec(text);
      if (!match) return null;
      text = match[1];
    }
    if (text.startsWith("//") || text.startsWith("#")) return null;
    const [, path, colonLine, hashLine] = LINE_SUFFIX.exec(text);
    if (!path || SCHEME.test(path)) return null;
    return { kind: "file", target: path, line: Number(colonLine || hashLine) || null };
  }

  function asPath(code) {
    const match = /^(.*?)(?::(\d+)(?::\d+|-\d+)?)?$/s.exec(code);
    const path = match[1];
    // No spaces, no URLs, no glob or shell syntax.
    if (path.length > 300 || /[\s"'`<>|*?(){}\[\]=,;]/.test(path) || SCHEME.test(path)) return null;
    const extension = /[^/]\.([A-Za-z][A-Za-z0-9]{0,11})$/.exec(path)?.[1];
    if (!extension) return null;
    if (!path.includes("/") && !EXTENSIONS.has(extension.toLowerCase())) return null;
    return { kind: "file", target: path, line: Number(match[2]) || null };
  }

  const targetAttributes = (link) =>
    `data-kind="${link.kind}" data-target="${escape(link.target)}"` +
    (link.line ? ` data-line="${link.line}"` : "") + ' tabindex="0" role="link"';

  md.validateLink = (url) => DATA_IMAGE.test(url) || classify(url) !== null;

  md.renderer.rules.link_open = (tokens, index, options, env) => {
    env.inLink = true;
    const link = classify(tokens[index].attrGet("href") || "");
    if (!link) return "<a>";
    const title = tokens[index].attrGet("title") || decode(tokens[index].attrGet("href"));
    return `<a class="${link.kind === "file" ? "file-ref" : "link"}" ${targetAttributes(link)} title="${escape(title)}">`;
  };

  md.renderer.rules.link_close = (tokens, index, options, env) => {
    env.inLink = false;
    return "</a>";
  };

  md.renderer.rules.image = (tokens, index, options, env, renderer) => {
    const source = tokens[index].attrGet("src") || "";
    const alt = renderer.renderInlineAsText(tokens[index].children || [], options, env);
    if (DATA_IMAGE.test(source)) return `<img class="md-image" src="${escape(source)}" alt="${escape(alt)}">`;
    const link = classify(source);
    if (link?.kind === "file") {
      const path = AD.resolvePath(link.target);
      if (path) return `<img class="md-image" src="${escape(AD.fileURL(path))}" alt="${escape(alt)}">`;
    }
    // Remote images are never loaded; offer the address as a link instead.
    if (link?.kind === "url") {
      return `<a class="link" ${targetAttributes(link)} title="${escape(source)}">图片链接：${escape(alt || source)}</a>`;
    }
    return escape(alt);
  };

  md.renderer.rules.code_inline = (tokens, index, options, env) => {
    const code = tokens[index].content;
    const file = env.inLink ? null : asPath(code);
    return file
      ? `<code class="file-ref" ${targetAttributes(file)}>${escape(code)}</code>`
      : `<code>${escape(code)}</code>`;
  };

  // Highlighting is by far the slowest step, and finished blocks never change.
  const highlighted = new Map();
  function highlight(code, language) {
    if (!language || !window.hljs.getLanguage(language) || code.length > 100_000) return escape(code);
    const key = `${language}\0${code}`;
    let html = highlighted.get(key);
    if (html === undefined) {
      html = window.hljs.highlight(code, { language, ignoreIllegals: true }).value;
      if (highlighted.size >= 500) highlighted.clear();
      highlighted.set(key, html);
    }
    return html;
  }

  function codeBlock(code, language, isFinished) {
    const content = code.endsWith("\n") ? code.slice(0, -1) : code;
    return '<div class="code-block"><div class="code-head">' +
      `<span>${escape(language)}</span><button type="button" class="copy" data-copy-code>复制</button></div>` +
      `<pre><code class="hljs">${isFinished ? highlight(content, language.toLowerCase()) : escape(content)}</code></pre></div>`;
  }

  md.renderer.rules.fence = (tokens, index, options, env) => {
    const token = tokens[index];
    const language = md.utils.unescapeAll(token.info).trim().split(/\s+/)[0] || "";
    // While text is still arriving, an unclosed fence is shown unhighlighted.
    const closed = !env.streaming ||
      (token.map[1] - token.map[0] > 1 && env.lines[token.map[1] - 1]?.includes(token.markup));
    return codeBlock(token.content, language, closed);
  };
  md.renderer.rules.code_block = (tokens, index) => codeBlock(tokens[index].content, "", true);

  md.renderer.rules.table_open = () => '<div class="table-wrap"><table>';
  md.renderer.rules.table_close = () => "</table></div>";

  // The CSP forbids style attributes, so column alignment becomes a class.
  const aligned = (tokens, index, options, env, renderer) => {
    const token = tokens[index];
    const align = /text-align:(\w+)/.exec(token.attrGet("style") || "")?.[1];
    if (align) token.attrs = [["class", `align-${align}`]];
    return renderer.renderToken(tokens, index, options);
  };
  md.renderer.rules.th_open = aligned;
  md.renderer.rules.td_open = aligned;

  md.core.ruler.push("task_lists", (state) => {
    const tokens = state.tokens;
    for (let i = 2; i < tokens.length; i += 1) {
      const inline = tokens[i];
      if (inline.type !== "inline" || tokens[i - 2].type !== "list_item_open") continue;
      const match = /^\[([ xX])\](?:\s+|$)/.exec(inline.content);
      const first = inline.children[0];
      if (!match || first?.type !== "text") continue;
      first.content = first.content.slice(match[0].length);
      const box = new state.Token("html_inline", "", 0);
      const done = match[1] !== " ";
      box.content = `<span class="checkbox${done ? " checked" : ""}" role="checkbox" aria-checked="${done}"></span>`;
      inline.children.unshift(box);
      tokens[i - 2].attrJoin("class", "task");
    }
  });

  // Holds back the tail of a streaming message that would render as something else a moment later:
  // a table whose delimiter row has not arrived, or the first backticks of a fence.
  function stableText(text) {
    const lines = text.split("\n");
    if (/^\s*`{1,2}$/.test(lines.at(-1))) lines.pop();
    let start = lines.length;
    while (start > 0 && lines[start - 1].trimStart().startsWith("|")) start -= 1;
    const table = lines.slice(start);
    if (table.length && !isInsideFence(lines.slice(0, start))) {
      const columns = (row) => row.trim().replace(/^\||\|$/g, "").split("|").length;
      const complete = table.length >= 2 &&
        /^\s*\|(\s*:?-+:?\s*\|)+\s*$|^\s*\|(\s*:?-+:?\s*\|)*\s*:?-+:?\s*$/.test(table[1]) &&
        columns(table[1]) >= columns(table[0]);
      if (!complete) return lines.slice(0, start).join("\n");
    }
    return lines.join("\n");
  }

  function isInsideFence(lines) {
    let fence = null;
    for (const line of lines) {
      const marker = /^\s*(`{3,}|~{3,})/.exec(line)?.[1];
      if (!marker) continue;
      if (!fence) fence = marker;
      else if (marker[0] === fence[0] && marker.length >= fence.length) fence = null;
    }
    return fence !== null;
  }

  // Renders into `container`, replacing only the top-level blocks whose output changed.
  function render(container, text, streaming = false) {
    const source = streaming ? stableText(text) : text;
    const env = { streaming, lines: streaming ? source.split("\n") : [] };
    let tokens;
    try {
      tokens = md.parse(source, env);
    } catch (error) {
      console.error(error);
      container.replaceChildren(AD.h("div", { class: "md-block plain" }, text));
      return;
    }
    const blocks = [];
    let start = 0;
    let depth = 0;
    for (let i = 0; i < tokens.length; i += 1) {
      depth += tokens[i].nesting;
      if (depth === 0) {
        const html = md.renderer.render(tokens.slice(start, i + 1), md.options, env);
        if (html) blocks.push(html);
        start = i + 1;
      }
    }
    blocks.forEach((html, index) => {
      const current = container.children[index];
      if (current && current.adHTML === html) return;
      const block = AD.h("div", { class: "md-block" });
      block.innerHTML = html;
      block.adHTML = html;
      if (current) current.replaceWith(block);
      else container.append(block);
    });
    while (container.children.length > blocks.length) container.lastElementChild.remove();
  }

  AD.markdown = { render, highlight };
})();
