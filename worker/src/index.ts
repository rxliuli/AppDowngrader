interface Env {
  DB: D1Database;
}

interface MetadataItemInput {
  id: string;
  v?: string | null;
  d?: string | null;
}

interface SubmitBody {
  bundleId: string;
  versions: MetadataItemInput[];
}

const BUNDLE_ID_RE = /^[A-Za-z0-9][A-Za-z0-9._-]{1,127}$/;
const VERSION_ID_RE = /^[0-9]{4,16}$/;
const DISPLAY_VERSION_RE = /^[A-Za-z0-9._()+-]{1,40}$/;

function isValidISODate(raw: string): boolean {
  if (raw.length < 10 || raw.length > 40) return false;
  const ts = Date.parse(raw);
  if (!Number.isFinite(ts)) return false;
  // Reasonable App Store launch range: 2008-01-01 to 2100-01-01
  return ts >= 1199145600000 && ts <= 4102444800000;
}

function jsonResponse(data: unknown, status = 200, extraHeaders: Record<string, string> = {}): Response {
  return new Response(JSON.stringify(data), {
    status,
    headers: {
      'content-type': 'application/json; charset=utf-8',
      ...extraHeaders,
    },
  });
}

export default {
  async fetch(request: Request, env: Env, ctx: ExecutionContext): Promise<Response> {
    const url = new URL(request.url);

    if (request.method === 'GET' && url.pathname === '/health') {
      return jsonResponse({ ok: true });
    }

    if (request.method === 'GET' && url.pathname === '/v1/metadata') {
      const bundleId = (url.searchParams.get('bundleId') ?? '').trim();
      if (!BUNDLE_ID_RE.test(bundleId)) {
        return jsonResponse({ error: 'invalid bundleId' }, 400);
      }

      const { results } = await env.DB.prepare(
        'SELECT version_id, display_version, release_date FROM version_metadata WHERE bundle_id = ?'
      )
        .bind(bundleId)
        .all<{ version_id: string; display_version: string | null; release_date: string | null }>();

      const versions: Record<string, { v?: string; d?: string }> = {};
      for (const row of results) {
        const entry: { v?: string; d?: string } = {};
        if (row.display_version) entry.v = row.display_version;
        if (row.release_date) entry.d = row.release_date;
        if (entry.v || entry.d) {
          versions[row.version_id] = entry;
        }
      }

      return jsonResponse(
        { bundleId, versions },
        200,
        { 'cache-control': 'public, max-age=300, stale-while-revalidate=3600' }
      );
    }

    if (request.method === 'POST' && url.pathname === '/v1/metadata') {
      let body: SubmitBody;
      try {
        body = (await request.json()) as SubmitBody;
      } catch {
        return jsonResponse({ error: 'invalid json' }, 400);
      }

      const bundleId = typeof body?.bundleId === 'string' ? body.bundleId.trim() : '';
      if (!BUNDLE_ID_RE.test(bundleId) || !Array.isArray(body.versions)) {
        return jsonResponse({ error: 'invalid payload' }, 400);
      }

      const items = body.versions.slice(0, 100);
      const now = Math.floor(Date.now() / 1000);
      const stmts: D1PreparedStatement[] = [];

      for (const item of items) {
        if (!item || typeof item.id !== 'string' || !VERSION_ID_RE.test(item.id)) {
          continue;
        }
        const v = typeof item.v === 'string' ? item.v.trim() : '';
        const d = typeof item.d === 'string' ? item.d.trim() : '';

        const validV = v && DISPLAY_VERSION_RE.test(v) ? v : null;
        const validD = d && isValidISODate(d) ? new Date(Date.parse(d)).toISOString() : null;
        if (!validV && !validD) continue;

        // Immutable once stored: INSERT OR IGNORE prevents overwrite vandalism,
        // while coalescing missing display_version or release_date if a later
        // client fills in a previously null field.
        stmts.push(
          env.DB.prepare(
            `INSERT INTO version_metadata (bundle_id, version_id, display_version, release_date, created_at)
             VALUES (?, ?, ?, ?, ?)
             ON CONFLICT(bundle_id, version_id) DO UPDATE SET
               display_version = COALESCE(version_metadata.display_version, excluded.display_version),
               release_date = COALESCE(version_metadata.release_date, excluded.release_date)`
          ).bind(bundleId, item.id, validV, validD, now)
        );
      }

      if (stmts.length === 0) {
        return jsonResponse({ inserted: 0 });
      }

      await env.DB.batch(stmts);
      return jsonResponse({ accepted: stmts.length });
    }

    return jsonResponse({ error: 'not found' }, 404);
  },
};
