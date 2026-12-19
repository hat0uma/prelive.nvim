function createMorpher() {
  function syncAttributes(oldEl, newEl) {
    const isMermaidWrap = oldEl.classList.contains("prelive-mermaid") && newEl.classList.contains("prelive-mermaid");
    for (let i = oldEl.attributes.length - 1; i >= 0; i--) {
      const name = oldEl.attributes[i].name;
      if (name === "open" && oldEl.tagName === "DETAILS") continue;
      if (isMermaidWrap && (name === "data-mermaid-rendered" || name === "data-show-source")) continue;
      if (!newEl.hasAttribute(name)) oldEl.removeAttribute(name);
    }
    for (let i = 0; i < newEl.attributes.length; i++) {
      const { name, value } = newEl.attributes[i];
      if (oldEl.getAttribute(name) !== value) oldEl.setAttribute(name, value);
    }
  }

  function morphNode(oldNode, newNode) {
    if (oldNode.nodeType !== newNode.nodeType ||
        (oldNode.nodeType === Node.ELEMENT_NODE && oldNode.tagName !== newNode.tagName)) {
      oldNode.replaceWith(newNode.cloneNode(true));
      return;
    }
    if (oldNode.nodeType === Node.TEXT_NODE || oldNode.nodeType === Node.COMMENT_NODE) {
      if (oldNode.nodeValue !== newNode.nodeValue) oldNode.nodeValue = newNode.nodeValue;
      return;
    }
    if (oldNode.nodeType !== Node.ELEMENT_NODE) return;
    // Do not reuse a Mermaid container when it changes into a non-Mermaid element,
    // otherwise rendered SVG/error siblings and data-mermaid-rendered would remain.
    const oldIsMermaid = oldNode.classList.contains("prelive-mermaid") || oldNode.hasAttribute("data-mermaid-rendered");
    const newIsMermaid = newNode.classList.contains("prelive-mermaid");
    if (oldIsMermaid && !newIsMermaid) {
      oldNode.replaceWith(newNode.cloneNode(true));
      return;
    }
    if (oldNode.isEqualNode(newNode)) return;

    const keepScroll = oldNode.tagName === "PRE" || oldNode.tagName === "TABLE";
    const prevScrollLeft = keepScroll ? oldNode.scrollLeft : 0;
    syncAttributes(oldNode, newNode);
    morphChildren(oldNode, newNode);
    if (keepScroll && prevScrollLeft > 0) oldNode.scrollLeft = prevScrollLeft;
  }

  function morphChildren(oldParent, newParent) {
    const oldNodes = Array.from(oldParent.childNodes).filter(
      (n) => !(n.nodeType === Node.ELEMENT_NODE && (n.classList.contains("prelive-copy-btn") || n.classList.contains("prelive-diagram-tools") || n.classList.contains("prelive-mermaid-svg") || n.classList.contains("prelive-mermaid-error")))
    );
    const newNodes = Array.from(newParent.childNodes);
    // Match sibling diagrams by source in document order, including duplicates.
    // Keep the ordinary positional path cheap for nodes without diagrams.
    const isDiagram = n => n.nodeType === Node.ELEMENT_NODE && n.classList.contains("prelive-mermaid");
    if (oldNodes.some(isDiagram)) {
      const bySource = new Map();
      for (let i = oldNodes.length - 1; i >= 0; i--) {
        const node = oldNodes[i];
        if (!isDiagram(node)) continue;
        const key = node.querySelector("pre.mermaid")?.textContent;
        if (!bySource.has(key)) bySource.set(key, []);
        bySource.get(key).push(node);
      }
      const matches = newNodes.map(node => isDiagram(node)
        ? bySource.get(node.querySelector("pre.mermaid")?.textContent)?.pop() : null);
      const reserved = new Set(matches.filter(Boolean));
      const moved = new Set();
      let cursor = 0;
      for (let i = 0; i < newNodes.length; i++) {
        while (moved.has(oldNodes[cursor])) cursor++;
        const current = oldNodes[cursor];
        const match = matches[i];
        if (match && match !== current) {
          oldParent.insertBefore(match, current || null);
          moved.add(match);
          morphNode(match, newNodes[i]);
        } else if (!current || (!match && reserved.has(current))) {
          oldParent.insertBefore(newNodes[i].cloneNode(true), current || null);
        } else {
          morphNode(current, newNodes[i]);
          cursor++;
        }
      }
      for (; cursor < oldNodes.length; cursor++) {
        if (!moved.has(oldNodes[cursor])) oldNodes[cursor].remove();
      }
      return;
    }
    const maxLen = Math.max(oldNodes.length, newNodes.length);
    for (let i = 0; i < maxLen; i++) {
      if (!newNodes[i]) oldNodes[i].remove();
      else if (!oldNodes[i]) oldParent.appendChild(newNodes[i].cloneNode(true));
      else morphNode(oldNodes[i], newNodes[i]);
    }
  }

  return morphChildren;
}
