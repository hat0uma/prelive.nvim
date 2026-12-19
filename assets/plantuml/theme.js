function setupPlantumlTheme(themeBtn, darkSchemeQuery, onThemeChange) {
  const THEME_STORAGE_KEY = "prelive-md-theme";
  const THEME_ORDER = ["auto", "light", "dark"];
  const THEME_LABELS = { auto: "◐ Auto", light: "☀ Light", dark: "☾ Dark" };

  function readSavedTheme() {
    try {
      const saved = window.localStorage.getItem(THEME_STORAGE_KEY);
      if (saved === "auto" || saved === "light" || saved === "dark") return saved;
    } catch (_err) {}
    const initial = document.documentElement.dataset.theme;
    return (initial === "light" || initial === "dark") ? initial : "auto";
  }

  function applyTheme(mode, persist) {
    if (mode === "light" || mode === "dark") {
      document.documentElement.dataset.theme = mode;
    } else {
      delete document.documentElement.dataset.theme;
      mode = "auto";
    }
    if (themeBtn) {
      themeBtn.textContent = THEME_LABELS[mode];
      themeBtn.dataset.themeMode = mode;
      themeBtn.setAttribute("aria-label", `Theme: ${mode} (click to switch)`);
    }
    if (persist) {
      try { window.localStorage.setItem(THEME_STORAGE_KEY, mode); } catch (_err) {}
    }
  }

  function isDark() {
    const attr = document.documentElement.dataset.theme;
    if (attr === "dark") return true;
    if (attr === "light") return false;
    return !!(darkSchemeQuery && darkSchemeQuery.matches);
  }

  let currentTheme = readSavedTheme();
  applyTheme(currentTheme, false);

  if (themeBtn) {
    themeBtn.addEventListener("click", () => {
      const idx = THEME_ORDER.indexOf(currentTheme);
      currentTheme = THEME_ORDER[(idx + 1) % THEME_ORDER.length];
      applyTheme(currentTheme, true);
      onThemeChange();
    });
  }

  if (darkSchemeQuery && typeof darkSchemeQuery.addEventListener === "function") {
    darkSchemeQuery.addEventListener("change", () => {
      if (!document.documentElement.dataset.theme) {
        onThemeChange();
      }
    });
  }

  return { isDark };
}
