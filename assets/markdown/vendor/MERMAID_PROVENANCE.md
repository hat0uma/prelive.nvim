# Bundled Mermaid Provenance

- **Package**: `mermaid` (npm)
- **Version**: `11.17.2`
- **Source URL**: `https://cdn.jsdelivr.net/npm/mermaid@11.17.2/dist/mermaid.min.js`
- **License**: MIT (`assets/markdown/vendor/mermaid.LICENSE`, retrieved from `https://cdn.jsdelivr.net/npm/mermaid@11.17.2/LICENSE`)
- **SHA-256 (`mermaid.min.js`)**: `581ed7d74bd9048d0e3a91363927d72ef22942d7722546b27f7cc29e35390eb8`

## Updating the bundled version

1. Resolve and download the target release and its `LICENSE`:
   ```sh
   VER=11.17.2
   curl -fsSL "https://cdn.jsdelivr.net/npm/mermaid@${VER}/dist/mermaid.min.js" -o assets/markdown/vendor/mermaid.min.js
   curl -fsSL "https://cdn.jsdelivr.net/npm/mermaid@${VER}/LICENSE" -o assets/markdown/vendor/mermaid.LICENSE
   sha256sum assets/markdown/vendor/mermaid.min.js
   ```
2. Update the `Version`, `Source URL`, `SHA-256`, and `bundled_etag` in `lua/prelive/server.lua`.
3. Run the test suite (`nvim --headless --clean -u NONE -c "luafile tests/runner.lua"` and `node tests/client_js_test.mjs`).
