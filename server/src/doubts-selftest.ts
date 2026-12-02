// Run against a local server: npx tsx src/doubts-selftest.ts
import { once } from "node:events";
import { existsSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StreamableHTTPClientTransport } from "@modelcontextprotocol/sdk/client/streamableHttp.js";
import sharp from "sharp";
import WebSocket from "ws";
import { ROUGH_H, ROUGH_W, Store } from "./store.js";

const base = process.env.CLAUDEBOOK_URL ?? "http://localhost:8787";
const secret = process.env.CLAUDEBOOK_SECRET;
if (!secret) throw new Error("Set CLAUDEBOOK_SECRET");
const client = new Client({ name: "study-selftest", version: "0" });
await client.connect(new StreamableHTTPClientTransport(new URL(`${base}/mcp/${secret}`)));

async function api(route: string, method = "GET", body?: unknown) {
  const res = await fetch(`${base}/api${route}`, {
    method,
    headers: { Authorization: `Bearer ${secret}`, ...(body === undefined ? {} : { "Content-Type": "application/json" }) },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  const json = await res.json() as Record<string, any>;
  return { status: res.status, json };
}

type ToolContent = { type: string; text?: string; data?: string; mimeType?: string };
async function callRaw(name: string, args: Record<string, unknown> = {}) {
  return await client.callTool({ name, arguments: args }) as { isError?: boolean; content: ToolContent[] };
}

async function call(name: string, args: Record<string, unknown> = {}) {
  const result = await callRaw(name, args);
  if (result.isError) throw new Error(`${name}: ${result.content.find((c) => c.type === "text")?.text}`);
  return result.content.filter((c) => c.type === "text").map((c) => c.text).join("\n");
}

function assert(condition: unknown, message: string): asserts condition {
  if (!condition) throw new Error(message);
}

async function makeSampleRoughPng(): Promise<Buffer> {
  const svg = `<svg xmlns="http://www.w3.org/2000/svg" width="${ROUGH_W}" height="${ROUGH_H}" viewBox="0 0 ${ROUGH_W} ${ROUGH_H}">
    <rect width="${ROUGH_W}" height="${ROUGH_H}" fill="#ffffff"/>
    <rect x="60" y="330" width="180" height="60" fill="#ff00ff"/>
  </svg>`;
  return sharp(Buffer.from(svg)).png().toBuffer();
}

let socket: WebSocket | undefined;
try {
  const made = await api("/notebooks", "POST", { title: `Study test ${Date.now()}` });
  assert(made.status === 200, "notebook creation failed");
  const notebookId = made.json.id as string;
  const pageId = made.json.pages[0].id as string;
  await api("/view", "POST", { notebookId, pageId });

  socket = new WebSocket(`${base.replace(/^http/, "ws")}/live?token=${secret}`);
  const hello = once(socket, "message", { signal: AbortSignal.timeout(5000) });
  await once(socket, "open", { signal: AbortSignal.timeout(5000) });
  await hello;
  const event = once(socket, "message", { signal: AbortSignal.timeout(5000) });
  const region = { x: 100, y: 200, w: 300, h: 180 };
  const added = await api(`/pages/${pageId}/doubts`, "POST", { pageId, region });
  assert(added.status === 201 && added.json.doubt.pageId === pageId, "doubt creation failed");
  const doubtId = added.json.doubt.id as string;
  const [raw] = await event;
  const live = JSON.parse(raw.toString());
  assert(live.type === "doubts" && live.pageId === pageId && live.doubts[0].id === doubtId, "doubt live event missing");
  const bad = await api(`/pages/${pageId}/doubts`, "POST", { region: { x: 999, y: 0, w: 10, h: 10 } });
  assert(bad.status === 400, "out-of-bounds doubt should fail");
  assert((await api(`/pages/${pageId}/doubts`, "POST", { pageId: "other-page", region })).status === 400, "mismatched page id should fail");
  assert((await api(`/pages/${pageId}/doubts`, "POST", { region: { ...region, w: 0 } })).status === 400, "zero-width doubt should fail");
  assert((await api("/pages/missing/doubts")).status === 404, "unknown page should return 404");
  const page = await api(`/notebooks/${notebookId}`);
  assert(page.json.pages[0].doubts[0].id === doubtId, "doubt absent from notebook page");
  const described = await call("get_current_page");
  assert(described.includes(doubtId) && described.includes("zoom into each"), "Claude was not told to zoom into the doubt");
  const resolvedEvent = once(socket, "message", { signal: AbortSignal.timeout(5000) });
  await call("resolve_doubt", { id: doubtId });
  const [resolvedRaw] = await resolvedEvent;
  assert(JSON.parse(resolvedRaw.toString()).doubts[0].resolvedAt, "doubt resolution live event missing");
  const open = await api(`/pages/${pageId}/doubts?status=open`);
  assert(open.json.doubts.length === 0, "resolved doubt still open");

  // Main-page doubts have no rough snapshot endpoint and cannot use view_rough_doubt.
  const mainRoughRes = await fetch(`${base}/api/pages/${pageId}/doubts/${doubtId}/rough.png`, {
    headers: { Authorization: `Bearer ${secret}` },
  });
  assert(mainRoughRes.status === 404, "main-page doubt should not expose rough.png");
  const wrongTool = await callRaw("view_rough_doubt", { id: doubtId });
  assert(wrongTool.isError === true, "view_rough_doubt should reject non-rough doubts");

  // Rough snapshot validation: PNG signature, size cap, sheet number, and 500x1600 region bounds.
  const roughPng = await makeSampleRoughPng();
  const roughB64 = roughPng.toString("base64");
  const roughRegion = { x: 40, y: 300, w: 380, h: 220 };
  const roughTextBoxes = [
    { text: "Ka = 10^+10", x: 55, y: 340, w: 210, h: 42, alts: ["Ka = 10^+10", "Ka = 10^-10"], confidence: 0.62 },
  ];

  assert(
    (await api(`/pages/${pageId}/doubts`, "POST", {
      rough: { png: Buffer.from("not-a-png").toString("base64"), sheetNumber: 2, region: roughRegion },
    })).status === 400,
    "non-PNG rough snapshot should return 400",
  );
  assert(
    (await api(`/pages/${pageId}/doubts`, "POST", {
      rough: { png: roughB64, sheetNumber: 0, region: roughRegion },
    })).status === 400,
    "sheetNumber < 1 should return 400",
  );
  assert(
    (await api(`/pages/${pageId}/doubts`, "POST", {
      rough: { png: roughB64, sheetNumber: 2, region: { x: 495, y: 0, w: 10, h: 10 } },
    })).status === 400,
    "rough region exceeding 500px width should return 400",
  );
  assert(
    (await api(`/pages/${pageId}/doubts`, "POST", {
      rough: { png: roughB64, sheetNumber: 2, region: { x: 0, y: 1595, w: 10, h: 10 } },
    })).status === 400,
    "rough region exceeding 1600px height should return 400",
  );
  const oversizedPng = Buffer.concat([
    Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
    Buffer.alloc(25 * 1024 * 1024 + 16),
  ]);
  assert(
    (await api(`/pages/${pageId}/doubts`, "POST", {
      rough: { png: oversizedPng.toString("base64"), sheetNumber: 2, region: roughRegion },
    })).status === 413,
    "rough snapshot exceeding 25MB should return 413",
  );

  // Create a valid rough sheet doubt and verify live broadcast, MCP inspection, isolation, and resolution.
  const roughLivePromise = once(socket, "message", { signal: AbortSignal.timeout(5000) });
  const addedRough = await api(`/pages/${pageId}/doubts`, "POST", {
    pageId,
    region: roughRegion,
    rough: { png: roughB64, sheetNumber: 2, region: roughRegion, textBoxes: roughTextBoxes },
  });
  assert(addedRough.status === 201, `rough doubt creation failed (${addedRough.status})`);
  const roughDoubt = addedRough.json.doubt;
  const roughDoubtId = roughDoubt.id as string;
  assert(roughDoubt.rough?.sheetNumber === 2, "rough sheetNumber mismatch");
  assert(roughDoubt.rough?.textBoxes?.[0]?.text === "Ka = 10^+10", "rough textBoxes mismatch");
  const [roughLiveRaw] = await roughLivePromise;
  const roughLive = JSON.parse(roughLiveRaw.toString());
  assert(
    roughLive.type === "doubts" && roughLive.doubts.some((d: any) => d.id === roughDoubtId && d.rough?.sheetNumber === 2),
    "rough doubt live event missing rough metadata",
  );

  // Verify rough.png endpoints (full & cropped) and main-page 1000x1414 render isolation.
  const fullRoughRes = await fetch(`${base}/api/pages/${pageId}/doubts/${roughDoubtId}/rough.png`, {
    headers: { Authorization: `Bearer ${secret}` },
  });
  assert(fullRoughRes.status === 200, "GET rough.png failed");
  const fullRoughMeta = await sharp(Buffer.from(await fullRoughRes.arrayBuffer())).metadata();
  assert(fullRoughMeta.width === ROUGH_W && fullRoughMeta.height === ROUGH_H, "rough.png dimensions mismatch");

  const cropRoughRes = await fetch(`${base}/api/pages/${pageId}/doubts/${roughDoubtId}/rough.png?crop=1`, {
    headers: { Authorization: `Bearer ${secret}` },
  });
  assert(cropRoughRes.status === 200, "GET rough.png?crop=1 failed");
  const cropRoughMeta = await sharp(Buffer.from(await cropRoughRes.arrayBuffer())).metadata();
  assert(
    cropRoughMeta.width === roughRegion.w * 2 && cropRoughMeta.height === roughRegion.h * 2,
    "cropped rough.png dimensions mismatch",
  );

  const mainRenderRes = await fetch(`${base}/api/pages/${pageId}/render.png`, {
    headers: { Authorization: `Bearer ${secret}` },
  });
  assert(mainRenderRes.status === 200, "GET render.png failed");
  const mainRenderBuf = Buffer.from(await mainRenderRes.arrayBuffer());
  const mainMeta = await sharp(mainRenderBuf).metadata();
  assert(mainMeta.width === 1000 && mainMeta.height === 1414, "main page render must stay 1000x1414");
  const { data: rawMain, info: rawInfo } = await sharp(mainRenderBuf).raw().toBuffer({ resolveWithObject: true });
  for (let i = 0; i < rawMain.length; i += rawInfo.channels) {
    assert(!(rawMain[i] === 255 && rawMain[i + 1] === 0 && rawMain[i + 2] === 255), "rough ink leaked onto main page render");
  }

  // Main-page textBoxes and global search_notes must stay free of rough handwriting.
  const nbAfterRough = await api(`/notebooks/${notebookId}`);
  assert(nbAfterRough.json.pages[0].textBoxes.length === 0, "rough textBoxes polluted main page textBoxes");
  const searchOut = await call("search_notes", { query: "10^+10" });
  assert(JSON.parse(searchOut).results.length === 0, "rough textBoxes should not be indexed in search_notes");

  // Page description lists open rough doubt with sheet number, crop region, and recognized text.
  const roughDescribed = await call("get_current_page");
  assert(
    roughDescribed.includes(roughDoubtId)
      && roughDescribed.includes("rough sheet 2")
      && roughDescribed.includes("[40, 300, 380, 220]")
      && roughDescribed.includes("Ka = 10^+10")
      && roughDescribed.includes("view_rough_doubt"),
    "get_current_page did not describe open rough doubt properly",
  );

  // view_rough_doubt returns both unzoomed and zoomed PNG snapshots.
  const viewedRough = await callRaw("view_rough_doubt", { id: roughDoubtId });
  assert(!viewedRough.isError, "view_rough_doubt failed");
  const viewedImg = viewedRough.content.find((c) => c.type === "image");
  const viewedText = viewedRough.content.find((c) => c.type === "text")?.text ?? "";
  assert(viewedImg?.data && viewedImg.mimeType === "image/png", "view_rough_doubt missing PNG image");
  assert(viewedText.includes("rough sheet 2") && viewedText.includes("Ka = 10^+10"), "view_rough_doubt text summary incomplete");

  const zoomedRough = await callRaw("view_rough_doubt", {
    id: roughDoubtId,
    zoom: { x: 30, y: 280, w: 400, h: 240 },
  });
  assert(!zoomedRough.isError, "zoomed view_rough_doubt failed");
  const zoomedImg = zoomedRough.content.find((c) => c.type === "image");
  assert(zoomedImg?.data, "zoomed view_rough_doubt missing image");
  const zoomedMeta = await sharp(Buffer.from(zoomedImg.data, "base64")).metadata();
  assert(zoomedMeta.width === 1200 && zoomedMeta.height === 720, "zoomed view_rough_doubt should render high-res crop");

  // Place a HintChip on the main page and resolve the rough doubt.
  await call("draw_on_page", {
    items: [
      {
        type: "hint",
        x: 620,
        y: 260,
        label: "Sign check on Rough sheet 2",
        text: "Since pKa = 10 and Ka = 10^(-pKa), the exponent should be -10 rather than +10.",
      },
    ],
  });
  const resolveRoughEvent = once(socket, "message", { signal: AbortSignal.timeout(5000) });
  await call("resolve_doubt", { id: roughDoubtId });
  const [resolveRoughRaw] = await resolveRoughEvent;
  const resolvedRoughPayload = JSON.parse(resolveRoughRaw.toString());
  assert(
    resolvedRoughPayload.doubts.find((d: any) => d.id === roughDoubtId)?.resolvedAt,
    "rough doubt resolution live event missing",
  );

  // Viewer HTML exposes rough doubt badge and collapsible panel.
  const viewerRes = await fetch(`${base}/view?token=${secret}`);
  assert(viewerRes.status === 200, "viewer HTML fetch failed");
  const viewerHtml = await viewerRes.text();
  assert(viewerHtml.includes("rough-badge") && viewerHtml.includes("rough-panel"), "viewer HTML missing rough doubt controls");

  socket.close();

  // Direct Store verification: rough snapshot files copy on duplicatePages and delete on deletePages / deleteNotebook.
  const tmpDataDir = mkdtempSync(path.join(tmpdir(), "claudebook-rough-store-"));
  try {
    const localStore = new Store(tmpDataDir);
    const localNb = localStore.createNotebook("Cleanup test", 2);
    const p1 = localNb.pages[0].id;
    const p2 = localNb.pages[1].id;
    const d1 = localStore.addDoubt(
      p1,
      roughRegion,
      { png: roughPng, sheetNumber: 1, region: roughRegion, textBoxes: roughTextBoxes },
    );
    const d2 = localStore.addDoubt(
      p2,
      roughRegion,
      { png: roughPng, sheetNumber: 2, region: roughRegion, textBoxes: [] },
    );
    assert(existsSync(localStore.roughSnapshotPath(d1.id)), "rough snapshot d1 not written");
    assert(existsSync(localStore.roughSnapshotPath(d2.id)), "rough snapshot d2 not written");

    const dup = localStore.duplicatePages([p1]);
    const dupDoubtId = dup.pages[0]?.doubts[0]?.id;
    assert(dupDoubtId && existsSync(localStore.roughSnapshotPath(dupDoubtId)), "duplicated page missing rough snapshot copy");

    localStore.deletePages(localNb.id, [p1]);
    assert(!existsSync(localStore.roughSnapshotPath(d1.id)), "deletePages left rough snapshot d1 on disk");
    assert(existsSync(localStore.roughSnapshotPath(dupDoubtId)), "deletePages deleted unrelated snapshot");

    localStore.deleteNotebook(localNb.id);
    assert(!existsSync(localStore.roughSnapshotPath(d2.id)), "deleteNotebook left rough snapshot d2 on disk");
    assert(!existsSync(localStore.roughSnapshotPath(dupDoubtId)), "deleteNotebook left duplicated rough snapshot on disk");
  } finally {
    rmSync(tmpDataDir, { recursive: true, force: true });
  }

  console.log("doubt selftest passed");
} finally {
  socket?.close();
  await client.close();
}
