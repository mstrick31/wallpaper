// wallpaper-files — the only writer to the "wallpaper" storage bucket.
// Every request must carry the shared access code; the database checks it.
//
//   POST {code, action:"ingest"}                      copy pending merchant images into storage
//   POST multipart {code, product_id, room_id, by, file}   add a wall photo from a phone
//   POST {code, action:"delete", image_id}             remove a wall photo

const URL_ = Deno.env.get("SUPABASE_URL")!;
const KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const BUCKET = "wallpaper";
const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const EXT: Record<string, string> = { "image/jpeg": "jpg", "image/png": "png", "image/webp": "webp", "image/gif": "gif" };

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...CORS, "Content-Type": "application/json" } });

async function rpc(name: string, args: Record<string, unknown>) {
  const r = await fetch(`${URL_}/rest/v1/rpc/${name}`, {
    method: "POST",
    headers: { apikey: KEY, Authorization: `Bearer ${KEY}`, "Content-Type": "application/json" },
    body: JSON.stringify(args),
  });
  const text = await r.text();
  if (!r.ok) throw new Error(`${name}: ${r.status} ${text}`);
  return text ? JSON.parse(text) : null;
}

async function put(path: string, body: ArrayBuffer | Blob, type: string) {
  const r = await fetch(`${URL_}/storage/v1/object/${BUCKET}/${path}`, {
    method: "POST",
    headers: { apikey: KEY, Authorization: `Bearer ${KEY}`, "Content-Type": type, "x-upsert": "true" },
    body,
  });
  if (!r.ok) throw new Error(`upload ${r.status} ${await r.text()}`);
}

async function remove(path: string) {
  await fetch(`${URL_}/storage/v1/object/${BUCKET}`, {
    method: "DELETE",
    headers: { apikey: KEY, Authorization: `Bearer ${KEY}`, "Content-Type": "application/json" },
    body: JSON.stringify({ prefixes: [path] }),
  });
}

async function ingest() {
  const rows: { id: string; product_id: string; source_url: string }[] = await rpc("wp_admin_pending_images", {});
  const out = { copied: 0, failed: [] as string[] };
  for (const row of rows) {
    try {
      const r = await fetch(row.source_url, {
        headers: {
          "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131 Safari/537.36",
          Accept: "image/jpeg,image/png;q=0.9,image/webp;q=0.8",
        },
      });
      if (!r.ok) throw new Error(`HTTP ${r.status}`);
      const type = (r.headers.get("content-type") || "").split(";")[0].trim();
      const ext = EXT[type];
      if (!ext) throw new Error(`not a supported image: ${type}`);
      const path = `products/${row.product_id}/${row.id}.${ext}`;
      await put(path, await r.arrayBuffer(), type);
      await rpc("wp_admin_set_image_path", { p_image: row.id, p_path: path });
      out.copied++;
    } catch (e) {
      const why = `${row.source_url}: ${(e as Error).message}`;
      console.error("ingest failed", why);
      out.failed.push(why);
    }
  }
  console.log("ingest", JSON.stringify({ pending: rows.length, copied: out.copied, failed: out.failed.length }));
  return out;
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ error: "POST only" }, 405);
  try {
    const type = req.headers.get("content-type") || "";
    if (type.startsWith("multipart/form-data")) {
      const form = await req.formData();
      const code = String(form.get("code") || "");
      if (!(await rpc("wp_check", { p_code: code }))) return json({ error: "bad code" }, 401);
      const product = String(form.get("product_id") || "");
      const room = String(form.get("room_id") || "");
      const by = String(form.get("by") || "").slice(0, 20);
      const file = form.get("file");
      if (!UUID.test(product) || !(file instanceof File)) return json({ error: "bad request" }, 400);
      const ext = EXT[file.type];
      if (!ext) return json({ error: "Use a JPEG, PNG or WebP photo" }, 400);
      if (file.size > 15 * 1024 * 1024) return json({ error: "Photo is too large" }, 400);
      const path = `walls/${product}/${crypto.randomUUID()}.${ext}`;
      await put(path, file, file.type);
      const id = await rpc("wp_admin_add_image", {
        p_product: product, p_kind: "wall_photo", p_path: path, p_source: null,
        p_room: room || null, p_by: by || null,
      });
      return json({ id });
    }
    const body = await req.json();
    if (!(await rpc("wp_check", { p_code: String(body.code || "") }))) return json({ error: "bad code" }, 401);
    if (body.action === "ingest") return json(await ingest());
    if (body.action === "delete" && UUID.test(String(body.image_id))) {
      const path = await rpc("wp_delete_image", { p_code: body.code, p_image: body.image_id });
      if (path) await remove(path);
      return json({ deleted: !!path });
    }
    return json({ error: "unknown action" }, 400);
  } catch (e) {
    return json({ error: (e as Error).message }, 500);
  }
});
