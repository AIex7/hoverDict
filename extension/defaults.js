export const DEFAULT_SETTINGS = {
  enabled: true,
  accentColor: "#166534",
  furiganaOffsetY: 0,
  definitionOffsetY: 0,
  furiganaFontSize: 14,
  definitionFontSize: 14,
  liquidGlass: true
};

export const ACCENT_SWATCHES = [
  { name: "Red", hex: "#991b1b", bg: "#e0b3cf" },
  { name: "Green", hex: "#166534", bg: "#9ad4d1" },
  { name: "Yellow", hex: "#92400e", bg: "#d6c0aa" },
  { name: "Blue", hex: "#103077", bg: "#bcd0ff" },
  { name: "Magenta", hex: "#6b21a8", bg: "#d6c2ef" },
  { name: "Cyan", hex: "#0f766e", bg: "#a7d7ee" }
];

export const api =
  typeof browser !== "undefined"
    ? browser
    : typeof chrome !== "undefined"
      ? chrome
      : undefined;

export async function getSettings() {
  const stored = await api.storage.local.get(Object.keys(DEFAULT_SETTINGS));
  return { ...DEFAULT_SETTINGS, ...stored };
}

export async function saveSettings(partial) {
  const current = await getSettings();
  const next = { ...current, ...partial };
  await api.storage.local.set(next);
  return next;
}
