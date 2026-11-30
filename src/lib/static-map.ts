/**
 * Small PNG map (OpenStreetMap tiles + a pin) for sign-in emails. Email clients can't run map scripts, so the
 * picture is drawn on the server. `tileLayout` is pure (unit-tested); `renderStaticMap` composes with sharp.
 * Map data © OpenStreetMap contributors (the email shows the credit under the image).
 */
export const MAP_W = 600;
export const MAP_H = 280;
const TILE = 256;

export function zoomFor(accuracyM: number | null | undefined): number {
  const a = Number(accuracyM ?? 0);
  if (a > 20000) return 10;
  if (a > 3000) return 12;
  if (a > 600) return 14;
  return 15;
}

export function metersPerPixel(lat: number, z: number) {
  return (156543.03392 * Math.cos((lat * Math.PI) / 180)) / 2 ** z;
}

export type TilePiece = { x: number; y: number; z: number; left: number; top: number; cropLeft: number; cropTop: number; width: number; height: number };

/** Which tiles cover a W×H picture centred on lat/lng, and where each (cropped) piece goes. */
export function tileLayout(lat: number, lng: number, z: number, W = MAP_W, H = MAP_H) {
  const n = 2 ** z;
  const world = TILE * n;
  const clampedLat = Math.max(-85.0511, Math.min(85.0511, lat));
  const px = ((lng + 180) / 360) * world;
  const r = (clampedLat * Math.PI) / 180;
  const py = ((1 - Math.log(Math.tan(r) + 1 / Math.cos(r)) / Math.PI) / 2) * world;
  const left = Math.round(px - W / 2);
  const top = Math.round(py - H / 2);
  const pieces: TilePiece[] = [];
  for (let ty = Math.floor(top / TILE); ty <= Math.floor((top + H - 1) / TILE); ty++) {
    if (ty < 0 || ty >= n) continue;
    for (let tx = Math.floor(left / TILE); tx <= Math.floor((left + W - 1) / TILE); tx++) {
      const x0 = tx * TILE - left; // where the tile's corner lands on the picture
      const y0 = ty * TILE - top;
      const cropLeft = Math.max(0, -x0);
      const cropTop = Math.max(0, -y0);
      const width = Math.min(TILE, W - x0) - cropLeft;
      const height = Math.min(TILE, H - y0) - cropTop;
      if (width <= 0 || height <= 0) continue;
      pieces.push({ x: ((tx % n) + n) % n, y: ty, z, left: Math.max(0, x0), top: Math.max(0, y0), cropLeft, cropTop, width, height });
    }
  }
  return { pieces, pinX: Math.round(px - left), pinY: Math.round(py - top) };
}

export const tileUrl = (t: { x: number; y: number; z: number }) => `https://tile.openstreetmap.org/${t.z}/${t.x}/${t.y}.png`;

/** Draw the map. `getTile` returns a 256×256 PNG (or null if a tile couldn't be fetched). */
export async function renderStaticMap(
  lat: number,
  lng: number,
  accuracyM: number | null,
  getTile: (t: { x: number; y: number; z: number }) => Promise<Buffer | null>,
): Promise<Buffer> {
  const sharp = (await import("sharp")).default;
  const z = zoomFor(accuracyM);
  const { pieces, pinX, pinY } = tileLayout(lat, lng, z);
  const tiles = await Promise.all(pieces.map((p) => getTile(p).catch(() => null)));
  const layers: { input: Buffer; left: number; top: number }[] = [];
  for (let i = 0; i < pieces.length; i++) {
    const p = pieces[i]!;
    const buf = tiles[i];
    if (!buf) continue;
    const input = await sharp(buf).extract({ left: p.cropLeft, top: p.cropTop, width: p.width, height: p.height }).png().toBuffer();
    layers.push({ input, left: p.left, top: p.top });
  }
  const radius = accuracyM ? Math.min(MAP_H, Math.max(0, accuracyM / metersPerPixel(lat, z))) : 0;
  const pin = `<svg xmlns="http://www.w3.org/2000/svg" width="${MAP_W}" height="${MAP_H}">
    ${radius > 6 ? `<circle cx="${pinX}" cy="${pinY}" r="${radius.toFixed(1)}" fill="#3AA0FF" fill-opacity="0.16" stroke="#3AA0FF" stroke-opacity="0.6" stroke-width="1.5"/>` : ""}
    <g transform="translate(${pinX - 15},${pinY - 40})">
      <path d="M15 0C6.7 0 0 6.6 0 14.8 0 25.9 15 40 15 40s15-14.1 15-25.2C30 6.6 23.3 0 15 0z" fill="#0b0b0c" stroke="#D7FF3A" stroke-width="2.5"/>
      <circle cx="15" cy="14.5" r="5.5" fill="#D7FF3A"/>
    </g>
    <rect x="0.75" y="0.75" width="${MAP_W - 1.5}" height="${MAP_H - 1.5}" rx="10" fill="none" stroke="#2a2a2e" stroke-width="1.5"/>
  </svg>`;
  layers.push({ input: Buffer.from(pin), left: 0, top: 0 });
  return sharp({ create: { width: MAP_W, height: MAP_H, channels: 4, background: "#e8e6e1" } })
    .composite(layers)
    .png({ compressionLevel: 9 })
    .toBuffer();
}
