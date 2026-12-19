# Bundled PlantUML Provenance

- **Package**: `@plantuml/core` (npm)
- **Version**: `1.2026.10`
- **Source Base URL**: `https://cdn.jsdelivr.net/npm/@plantuml/core@1.2026.10/`
- **License**: MIT (`assets/plantuml/vendor/plantuml.LICENSE`, retrieved from `https://cdn.jsdelivr.net/npm/@plantuml/core@1.2026.10/LICENSE`)
- **SHA-256 (`plantuml.js`)**: `c6664799aaa464319b5e1070a69850b93a7ea23ee41a23e920a8f2086e7da21c`
- **SHA-256 (`viz-global.js`)**: `fc6ca2de83dd4e3fca967d5214122777890a5cd1ab101115a1f716fc84e6dc5e`
- **SHA-256 (`themes.js`)**: `6b6d2ef1590a29dfc24c1462b56dfd3b31757724da3627af5ea15dc1e991bb6d`
- **SHA-256 (`openiconic.js`)**: `b34a6d7c0315ad4c1d780bcfe92e7bfa89abbd4fa20ae419e3409f1cc4f56c52`

## Updating the bundled version

1. Resolve and download the target release and its `LICENSE` (verify that the version is MIT-licensed; `@plantuml/core` >= `1.2026.6` is MIT):
   ```sh
   VER=1.2026.10
   BASE="https://cdn.jsdelivr.net/npm/@plantuml/core@${VER}"
   curl -fsSL "${BASE}/plantuml.js" -o assets/plantuml/vendor/plantuml.js
   curl -fsSL "${BASE}/viz-global.js" -o assets/plantuml/vendor/viz-global.js
   curl -fsSL "${BASE}/themes.js" -o assets/plantuml/vendor/themes.js
   curl -fsSL "${BASE}/openiconic.js" -o assets/plantuml/vendor/openiconic.js
   curl -fsSL "${BASE}/LICENSE" -o assets/plantuml/vendor/plantuml.LICENSE
   sha256sum assets/plantuml/vendor/plantuml.js assets/plantuml/vendor/viz-global.js assets/plantuml/vendor/themes.js assets/plantuml/vendor/openiconic.js
   ```
2. Update the version, source URL, and SHA-256 digests above, and update `BUNDLED_VERSION` / `BUNDLED_INTEGRITY` in `lua/prelive/plantuml/template.lua`.
3. Run the test suite (`nvim --headless --clean -u NONE -c "luafile tests/runner.lua"` and `node tests/client_js_test.mjs`).
