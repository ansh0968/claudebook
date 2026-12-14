// The library's notebook list: a slim summary (covers only) and gzip, so launch stays fast as notebooks grow.
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StreamableHTTPClientTransport } from "@modelcontextprotocol/sdk/client/streamableHttp.js";

const base = process.env.CLAUDEBOOK_URL ?? "http://localhost:8787";
const secret = process.env.CLAUDEBOOK_SECRET!;
const auth = { Authorization: `Bearer ${secret}` };
function assert(ok: unknown, message: string): asserts ok {
  if (!ok) throw new Error(message);
}

const made = await (await fetch(`${base}/api/notebooks`, { method: "POST", headers: { ...auth, "Content-Type": "application/json" }, body: JSON.stringify({ title: `Summary test ${Date.now()}` }) })).json() as any;
await fetch(`${base}/api/notebooks/${made.id}/pages`, { method: "POST", headers: { ...auth, "Content-Type": "application/json" }, body: JSON.stringify({ count: 1 }) });
const full = await (await fetch(`${base}/api/notebooks/${made.id}`, { headers: auth })).json() as any;
const [first, second] = full.pages;

const client = new Client({ name: "library-summary-selftest", version: "0" });
await client.connect(new StreamableHTTPClientTransport(new URL(`${base}/mcp/${secret}`)));
for (const page of [first, second]) {
  const r = await client.callTool({ name: "draw_on_page", arguments: { page_id: page.id, items: [{ type: "math", latex: "\\int_0^1 x^2\\,dx = \\frac{1}{3}", x: 100, y: 100 }] } }) as { isError?: boolean; content: { text?: string }[] };
  assert(!r.isError, `draw failed: ${r.content[0]?.text}`);
}
await client.close();

const summary = await (await fetch(`${base}/api/notebooks?summary=1`, { headers: auth })).json() as any;
const slim = summary.notebooks.find((n: any) => n.id === made.id);
assert(slim.pages.map((p: any) => p.id).join() === [first.id, second.id].join(), "summary must keep every page id (local ink reconciliation uses them)");
assert(slim.pages[0].claudeLayer.length === 1, "summary keeps the cover page's Claude layer for the thumbnail");
assert(slim.pages[1].claudeLayer.length === 0 && slim.pages[1].textBoxes.length === 0, "summary drops later pages' heavy fields");
assert(Array.isArray(slim.pages[1].doubts) && typeof slim.pages[1].snapshotVersion === "number", "summary keeps fields the app decodes");

const listed = await (await fetch(`${base}/api/notebooks`, { headers: auth })).json() as any;
assert(listed.notebooks.find((n: any) => n.id === made.id).pages[1].claudeLayer.length === 1, "without summary=1 the list stays complete for older apps");

// fetch() sends Accept-Encoding: gzip and decodes transparently; check the header on a raw request.
const raw = await fetch(`${base}/api/notebooks/${made.id}`, { headers: { ...auth, "Accept-Encoding": "gzip" } });
assert(raw.headers.get("content-encoding") === "gzip", "notebook JSON should be gzipped when the client accepts it");
const plain = await fetch(`${base}/api/notebooks/${made.id}`, { headers: { ...auth, "Accept-Encoding": "identity" } });
assert(plain.headers.get("content-encoding") === null && (await plain.json() as any).id === made.id, "clients without gzip get plain JSON");
await fetch(`${base}/api/notebooks/${made.id}`, { method: "DELETE", headers: auth });
console.log("[library-summary] slim list and gzip ok");
