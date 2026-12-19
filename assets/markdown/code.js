function createCodeEnhancer(container) {
  async function copyText(text) {
    if (navigator.clipboard && typeof navigator.clipboard.writeText === "function") {
      await navigator.clipboard.writeText(text);
      return;
    }
    const ta = document.createElement("textarea");
    ta.value = text;
    ta.setAttribute("readonly", "");
    ta.style.position = "fixed";
    ta.style.opacity = "0";
    document.body.appendChild(ta);
    ta.select();
    document.execCommand("copy");
    ta.remove();
  }

  function copyButton(label, readText) {
    const btn = document.createElement("button");
    btn.type = "button";
    btn.textContent = "Copy";
    btn.setAttribute("aria-label", label);
    let resetTimer;
    btn.addEventListener("click", async () => {
      try {
        await copyText(readText());
        btn.textContent = "Copied!";
        btn.dataset.copied = "true";
      } catch (_err) {
        btn.textContent = "Failed";
        delete btn.dataset.copied;
      }
      clearTimeout(resetTimer);
      resetTimer = setTimeout(() => {
        btn.textContent = "Copy";
        delete btn.dataset.copied;
      }, 1500);
    });
    return btn;
  }

  function addDiagramTools(pre) {
    const wrap = pre.parentNode;
    if (!wrap.classList.contains("prelive-mermaid") || wrap.querySelector(".prelive-diagram-tools")) return;
    // Keep controls outside the pre so they never become part of the diagram text.
    const tools = document.createElement("div");
    tools.className = "prelive-diagram-tools";
    const toggle = document.createElement("button");
    toggle.type = "button";
    toggle.textContent = "Source";
    toggle.className = "prelive-source-toggle";
    toggle.onclick = () => {
      const show = wrap.dataset.showSource !== "true";
      wrap.dataset.showSource = String(show);
      toggle.textContent = show ? "Diagram" : "Source";
    };
    tools.appendChild(toggle);
    tools.appendChild(copyButton("Copy Mermaid source", () => pre.textContent));
    wrap.insertBefore(tools, pre);
  }

  function enhanceCodeBlocks() {
    for (const pre of container.querySelectorAll("pre")) {
      if (pre.classList.contains("mermaid")) {
        addDiagramTools(pre);
      } else if (!pre.querySelector(".prelive-copy-btn")) {
        const btn = copyButton("Copy code", () => pre.querySelector("code")?.textContent || "");
        btn.className = "prelive-copy-btn";
        pre.appendChild(btn);
      }
    }
  }

  return enhanceCodeBlocks;
}
