# Wallpaper picks

A phone-friendly page where Rachel and Michael (and the kids) vote on wallpaper for the downstairs bath and the kids' bath.

```
index.html (GitHub Pages) ──> Supabase "Wallpaper Evaluation Tool"
                               ├─ public.wp_* functions (every call checks the access code)
                               ├─ schema "wallpaper" (not exposed to the API)
                               ├─ bucket "wallpaper" (public-read images)
                               └─ edge function "wallpaper-files" (copies store photos, takes phone uploads)
```

| Path | What |
|---|---|
| `index.html` | The whole page. Holds only the publishable key; nothing works without the access code. |
| `db/001_schema.sql` | Tables, cost math (`wallpaper.v_candidates`), code-gated functions, bucket. The access code hash is set separately and is not in this repo. |
| `supabase/functions/wallpaper-files/` | Image copy + upload function. |

## Adding a product (done by Claude from a link)

1. Insert into `wallpaper.products` (name, merchant, url, roll size, price per unit, install type, ...).
2. Insert one `wallpaper.candidates` row per room it's being considered for.
3. Insert `wallpaper.images` rows with `kind` = `pattern` / `room` and `source_url` set, `storage_path` null.
   The next page load copies them into the bucket.

## Links suggested from the page (+ button)

The page's + button saves a row in `wallpaper.requests` (url, rooms, requested_by, note, status `new`).
Right after a link is submitted the page calls `wallpaper-files` with `action: "autoadd"`. For Shopify stores it reads
`/products/<handle>.js`, picks the peel & stick roll (else pre-pasted, else the cheapest paste version, shortest length),
creates the product with `needs_review = true, source = 'shopify_auto'` and closes the request. Anything it can't parse
stays `new`. A scheduled Claude task checks every few hours: it adds remaining `new` requests by hand and reviews every
`needs_review` product against the live page, then sets `needs_review = false`.

## Cost

`units_needed = ceil(room wall sq ft / coverage per unit)`, at least `min_units`, unless `units_override` is set.
Room wall sq ft already includes the waste allowance. `total = units × price + shipping`.

## Changing the access code

```sql
update wallpaper.settings set value = extensions.crypt('new-code', extensions.gen_salt('bf', 8))
where key = 'access_code_hash';
```
