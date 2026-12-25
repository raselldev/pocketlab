// Pocket Server JS function (Workers-style). Set the env first:
//   pocket env set todo SUPABASE_URL=https://xyz.supabase.co
//   pocket env set todo SUPABASE_ANON_KEY=… --secret
//
// Table: create table todos (id bigint generated always as identity primary key, title text, done bool default false);

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    const rest = `${env.SUPABASE_URL}/rest/v1/todos`;
    const headers = {
      apikey: env.SUPABASE_ANON_KEY,
      Authorization: `Bearer ${env.SUPABASE_ANON_KEY}`,
      "Content-Type": "application/json",
    };

    if (!env.SUPABASE_URL || !env.SUPABASE_ANON_KEY) {
      return Response.json({ error: "Set SUPABASE_URL and SUPABASE_ANON_KEY with `pocket env set`" }, { status: 500 });
    }

    if (url.pathname === "/api/todos" && request.method === "GET") {
      const res = await fetch(`${rest}?select=*&order=id.desc`, { headers });
      return new Response(await res.text(), { status: res.status, headers: { "content-type": "application/json" } });
    }

    if (url.pathname === "/api/todos" && request.method === "POST") {
      const { title } = await request.json();
      const res = await fetch(rest, {
        method: "POST",
        headers: { ...headers, Prefer: "return=representation" },
        body: JSON.stringify({ title }),
      });
      return new Response(await res.text(), { status: res.status, headers: { "content-type": "application/json" } });
    }

    return Response.json({ error: "Not found" }, { status: 404 });
  },
};
