import { api, ACCENT_SWATCHES, getSettings, saveSettings } from "./defaults.js";

const enabledCheckbox = document.getElementById("enabledCheckbox");
const liquidGlassCheckbox = document.getElementById("liquidGlassCheckbox");
const swatchesEl = document.getElementById("swatches");
const furiganaOffsetY = document.getElementById("furiganaOffsetY");
const definitionOffsetY = document.getElementById("definitionOffsetY");
const furiganaFontSize = document.getElementById("furiganaFontSize");
const definitionFontSize = document.getElementById("definitionFontSize");
const addDropletBtn = document.getElementById("addDropletBtn");

function markActiveSwatch(hex) {
  const target = String(hex || "#166534").toLowerCase();
  for (const btn of swatchesEl.querySelectorAll(".swatch")) {
    btn.classList.toggle("active", btn.dataset.hex === target);
  }
}

async function init() {
  const settings = await getSettings();
  enabledCheckbox.checked = settings.enabled !== false;
  liquidGlassCheckbox.checked = settings.liquidGlass !== false;
  furiganaOffsetY.value = settings.furiganaOffsetY ?? 0;
  definitionOffsetY.value = settings.definitionOffsetY ?? 0;
  furiganaFontSize.value = settings.furiganaFontSize ?? 14;
  definitionFontSize.value = settings.definitionFontSize ?? 14;

  swatchesEl.textContent = "";
  for (const sw of ACCENT_SWATCHES) {
    const btn = document.createElement("button");
    btn.type = "button";
    btn.className = "swatch";
    btn.title = `${sw.name} (${sw.hex})`;
    btn.dataset.hex = sw.hex.toLowerCase();
    btn.style.background = sw.hex;
    btn.addEventListener("click", async () => {
      await saveSettings({ accentColor: sw.hex });
      markActiveSwatch(sw.hex);
    });
    swatchesEl.appendChild(btn);
  }
  markActiveSwatch(settings.accentColor);
}

enabledCheckbox.addEventListener("change", () => {
  saveSettings({ enabled: enabledCheckbox.checked });
});

liquidGlassCheckbox.addEventListener("change", () => {
  saveSettings({ liquidGlass: liquidGlassCheckbox.checked });
});

furiganaOffsetY.addEventListener("change", () => {
  const val = Number.isFinite(Number(furiganaOffsetY.value)) ? Number(furiganaOffsetY.value) : 0;
  saveSettings({ furiganaOffsetY: Math.max(-100, Math.min(100, val)) });
});

definitionOffsetY.addEventListener("change", () => {
  const val = Number.isFinite(Number(definitionOffsetY.value)) ? Number(definitionOffsetY.value) : 0;
  saveSettings({ definitionOffsetY: Math.max(-100, Math.min(100, val)) });
});

furiganaFontSize.addEventListener("change", () => {
  const val = Number.isFinite(Number(furiganaFontSize.value)) ? Number(furiganaFontSize.value) : 14;
  saveSettings({ furiganaFontSize: Math.max(8, Math.min(28, val)) });
});

definitionFontSize.addEventListener("change", () => {
  const val = Number.isFinite(Number(definitionFontSize.value)) ? Number(definitionFontSize.value) : 14;
  saveSettings({ definitionFontSize: Math.max(8, Math.min(28, val)) });
});

addDropletBtn.addEventListener("click", async () => {
  try {
    const tabs = await api.tabs.query({ active: true, currentWindow: true });
    const tab = tabs && tabs[0];
    if (tab && tab.id != null) {
      await api.tabs.sendMessage(tab.id, { type: "START_DROPLET_PLACEMENT" });
      window.close();
    }
  } catch {
    addDropletBtn.textContent = "Reload tab and try again";
  }
});

init();
