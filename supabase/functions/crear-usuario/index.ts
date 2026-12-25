import { createClient } from "jsr:@supabase/supabase-js@2";

// Alta de una persona por un administrador: crea la cuenta ya confirmada y le asigna el perfil de acceso.
const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, "Content-Type": "application/json" } });

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ error: "Método no permitido" }, 405);

  const url = Deno.env.get("SUPABASE_URL")!;
  const anon = Deno.env.get("SUPABASE_ANON_KEY")!;
  const service = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;

  // 1) Quién llama (con su propio token)
  const auth = req.headers.get("Authorization") ?? "";
  const yo = createClient(url, anon, { global: { headers: { Authorization: auth } }, auth: { persistSession: false } });
  const { data: u, error: eu } = await yo.auth.getUser();
  if (eu || !u?.user) return json({ error: "Sesión no válida" }, 401);

  // 2) Tiene que ser administrador activo
  const admin = createClient(url, service, { auth: { persistSession: false, autoRefreshToken: false } });
  const { data: perfil } = await admin.from("perfiles").select("rol, activo").eq("id", u.user.id).maybeSingle();
  if (!perfil || perfil.rol !== "admin" || !perfil.activo) return json({ error: "Solo un administrador puede crear usuarios" }, 403);

  // 3) Datos
  let body: { nombre?: string; email?: string; telefono?: string; clave?: string; acceso_id?: string; admin?: boolean };
  try { body = await req.json(); } catch { return json({ error: "Datos inválidos" }, 400); }
  const nombre = String(body?.nombre ?? "").trim();
  const email = String(body?.email ?? "").trim().toLowerCase();
  const telefono = String(body?.telefono ?? "").trim();
  const clave = String(body?.clave ?? "");
  const acceso_id = String(body?.acceso_id ?? "").trim();
  if (!nombre) return json({ error: "Falta el nombre" }, 400);
  if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)) return json({ error: "Ese email no es válido" }, 400);
  if (clave.length < 8) return json({ error: "La contraseña tiene que tener al menos 8 caracteres" }, 400);
  const { data: acceso } = await admin.from("perfiles_acceso").select("id").eq("id", acceso_id).maybeSingle();
  if (!acceso) return json({ error: "Elegí un rol" }, 400);

  // 4) Cuenta en Auth, ya confirmada (un disparador de la base crea su fila en perfiles, sin acceso)
  const { data: n, error: ea } = await admin.auth.admin.createUser({
    email, password: clave, email_confirm: true, user_metadata: { nombre, telefono },
  });
  if (ea || !n?.user) {
    const repetido = ea?.code === "email_exists" || /already.*registered/i.test(ea?.message ?? "");
    return json({ error: repetido ? "Ya existe una cuenta con ese email. Buscala en la lista de Equipo." : (ea?.message ?? "No se pudo crear la cuenta") }, 400);
  }

  // 5) Rol, con el token del administrador para que valgan las mismas reglas que en el panel. Si falla, no queda una cuenta a medias.
  const { data: ok, error: ep } = await yo.from("perfiles")
    .update({ activo: true, acceso_id, rol: body.admin === true ? "admin" : "agente" })
    .eq("id", n.user.id).select("id");
  if (ep || !ok?.length) {
    const { error: eb } = await admin.auth.admin.deleteUser(n.user.id);
    return json({ error: "No se pudo asignar el rol" + (ep ? ": " + ep.message : "") + (eb ? ". La cuenta quedó creada sin acceso: completala desde Equipo." : ". No se creó la cuenta.") }, 400);
  }
  return json({ ok: true, id: n.user.id });
});
