import { PAGE_H, PAGE_W, ROUGH_H, ROUGH_W, type PageRegion } from "./store.js";

export function parseBoundedRegion(value: unknown, maxW: number, maxH: number): PageRegion | undefined {
  if (!value || typeof value !== "object") return;
  const r = value as Record<string, unknown>;
  if (![r.x, r.y, r.w, r.h].every((n) => typeof n === "number" && Number.isFinite(n))) return;
  const { x, y, w, h } = r as unknown as PageRegion;
  if (x < 0 || y < 0 || w <= 0 || h <= 0 || x + w > maxW || y + h > maxH) return;
  return { x, y, w, h };
}

export function parsePageRegion(value: unknown): PageRegion | undefined {
  return parseBoundedRegion(value, PAGE_W, PAGE_H);
}

export function parseRoughRegion(value: unknown): PageRegion | undefined {
  return parseBoundedRegion(value, ROUGH_W, ROUGH_H);
}

