export const COLOR_PALETTES = [
  { id: 'storm', label: 'Storm', colors: { primary: '#006a68', secondary: '#20434f', tertiary: '#005c73' } },
  { id: 'ocean', label: 'Ocean', colors: { primary: '#2764c4', secondary: '#3751a4', tertiary: '#08768b' } },
  { id: 'forest', label: 'Forest', colors: { primary: '#387747', secondary: '#60772f', tertiary: '#845d2e' } },
  { id: 'sunset', label: 'Sunset', colors: { primary: '#c24f33', secondary: '#9b365d', tertiary: '#956400' } },
  { id: 'orchid', label: 'Orchid', colors: { primary: '#7549aa', secondary: '#a83881', tertiary: '#4469bc' } },
  { id: 'custom', label: 'Custom', colors: null }
] as const;

const COLOR_ROLES = ['primary', 'secondary', 'tertiary'] as const;
export type ColorRole = (typeof COLOR_ROLES)[number];
export type PaletteColors = Record<ColorRole, string>;
type PaletteId = (typeof COLOR_PALETTES)[number]['id'];
type Selection = { id: PaletteId; custom: PaletteColors };

const STORAGE_KEY = 'raiun.desktop.color-palette.v1';
const DEFAULT_SELECTION: Selection = { id: 'storm', custom: COLOR_PALETTES[0].colors };
let sessionSelection: Selection | null = null;

function isColor(value: unknown): value is string {
  return typeof value === 'string' && /^#[0-9a-f]{6}$/i.test(value);
}

export function readColorPalette(storage: Pick<Storage, 'getItem'>): Selection {
  if (sessionSelection) return sessionSelection;
  try {
    const saved = JSON.parse(storage.getItem(STORAGE_KEY) || 'null');
    const palette = COLOR_PALETTES.find(option => option.id === saved?.id);
    const custom = COLOR_ROLES.every(role => isColor(saved?.custom?.[role]))
      ? {
          primary: saved.custom.primary.toLowerCase(),
          secondary: saved.custom.secondary.toLowerCase(),
          tertiary: saved.custom.tertiary.toLowerCase()
        }
      : DEFAULT_SELECTION.custom;
    return { id: palette?.id ?? DEFAULT_SELECTION.id, custom };
  } catch {
    return DEFAULT_SELECTION;
  }
}

export function saveColorPalette(storage: Pick<Storage, 'setItem'>, selection: Selection) {
  sessionSelection = selection;
  try { storage.setItem(STORAGE_KEY, JSON.stringify(selection)); } catch { /* Keep the palette for this session. */ }
}

export function paletteColors(selection: Selection): PaletteColors {
  return COLOR_PALETTES.find(option => option.id === selection.id)?.colors ?? selection.custom;
}

export function paletteWithColor(selection: Selection, role: string, value: string): Selection | null {
  const colorRole = COLOR_ROLES.find(option => option === role);
  if (selection.id !== 'custom' || !colorRole || !isColor(value)) return null;
  return { id: selection.id, custom: { ...selection.custom, [colorRole]: value.toLowerCase() } };
}

type DesktopSurfaces = { canvas: string; surface: string; inset: string };

const PALETTE_PROPERTIES = [
  '--raiun-canvas', '--raiun-surface', '--raiun-inset', '--raiun-primary', '--raiun-primary-hover',
  '--raiun-on-primary', '--raiun-focus', '--raiun-info', '--storm-selection'
] as const;

type PaletteProperties = Record<(typeof PALETTE_PROPERTIES)[number], string>;

function channels(color: string) {
  return [1, 3, 5].map(index => Number.parseInt(color.slice(index, index + 2), 16));
}

function blend(from: string, to: string, amount: number) {
  const target = channels(to);
  return '#' + channels(from).map((channel, index) =>
    Math.round(channel + (target[index] - channel) * amount).toString(16).padStart(2, '0')
  ).join('');
}

function luminance(color: string) {
  const [red, green, blue] = channels(color).map(channel => {
    const value = channel / 255;
    return value <= 0.04045 ? value / 12.92 : ((value + 0.055) / 1.055) ** 2.4;
  });
  return 0.2126 * red + 0.7152 * green + 0.0722 * blue;
}

function contrastColor(seed: string, toward: string, backgrounds: string[]) {
  const backgroundLuminances = backgrounds.map(luminance);
  // Match Android's contrast floor and allow for rounding after blending.
  for (let step = 0; step <= 16; step++) {
    const color = blend(seed, toward, step / 16);
    const value = luminance(color);
    if (backgroundLuminances.every(background => (
      (Math.max(value, background) + 0.05) / (Math.min(value, background) + 0.05)
    ) >= 4.6)) return color;
  }
  return toward;
}

export function resolveColorPalette(colors: PaletteColors, base: DesktopSurfaces, dark: boolean): PaletteProperties {
  const canvas = blend(base.canvas, colors.primary, 0.05);
  const surface = blend(base.surface, colors.primary, 0.035);
  const inset = blend(base.inset, colors.secondary, 0.075);
  const selection = blend(surface, colors.secondary, dark ? 0.2 : 0.14);
  const backgrounds = [canvas, surface, inset, selection];
  const foreground = dark ? '#ffffff' : '#000000';
  const onPrimary = dark ? '#000000' : '#ffffff';
  const primary = contrastColor(colors.primary, foreground, [...backgrounds, onPrimary]);

  return {
    '--raiun-canvas': canvas,
    '--raiun-surface': surface,
    '--raiun-inset': inset,
    '--raiun-primary': primary,
    '--raiun-primary-hover': blend(primary, foreground, 0.15),
    '--raiun-on-primary': onPrimary,
    '--raiun-focus': primary,
    '--raiun-info': contrastColor(colors.tertiary, foreground, backgrounds),
    '--storm-selection': selection
  };
}

let appliedPalette = '';

export function applyColorPalette(root: HTMLElement, selection: Selection, dark: boolean) {
  const colors = paletteColors(selection);
  const key = JSON.stringify([selection.id, colors, dark]);
  if (appliedPalette === key) return;
  appliedPalette = key;
  for (const property of PALETTE_PROPERTIES) root.style.removeProperty(property);
  if (selection.id === 'storm') return;

  const style = getComputedStyle(root);
  const base = {
    canvas: style.getPropertyValue('--raiun-canvas').trim(),
    surface: style.getPropertyValue('--raiun-surface').trim(),
    inset: style.getPropertyValue('--raiun-inset').trim()
  };
  for (const [property, value] of Object.entries(resolveColorPalette(colors, base, dark))) {
    root.style.setProperty(property, value);
  }
}
