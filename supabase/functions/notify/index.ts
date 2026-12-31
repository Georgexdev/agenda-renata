// Edge Function "notify": manda as notificações para o celular da Renata.
// Chamada pelo banco (novo agendamento, lista de espera, resumo das 7h, lembretes das 18h) com o cabeçalho x-hook-secret,
// ou pelo painel (botão de teste) com o login da Renata.
import webpush from "npm:web-push@3.6.7";
import { createClient } from "npm:@supabase/supabase-js@2.45.4";

const sb = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);

// As chaves das notificações e o segredo do gatilho ficam na tabela segredos (só o servidor lê).
// Na primeira execução as chaves VAPID são geradas e guardadas lá.
async function segredos() {
  const { data } = await sb.from("segredos").select("chave,valor");
  const m: Record<string, string> = Object.fromEntries((data ?? []).map((r) => [r.chave, r.valor]));
  if (!m.vapid_public || !m.vapid_private) {
    const k = webpush.generateVAPIDKeys();
    await sb.from("segredos").upsert([{ chave: "vapid_public", valor: k.publicKey }, { chave: "vapid_private", valor: k.privateKey }]);
    m.vapid_public = k.publicKey; m.vapid_private = k.privateKey;
  }
  webpush.setVapidDetails("mailto:renatareisbeauty@agenda.app", m.vapid_public, m.vapid_private);
  return m;
}

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const DL = ["domingo", "segunda", "terça", "quarta", "quinta", "sexta", "sábado"];
const hojeBahia = () => new Date(Date.now() - 3 * 3600e3).toISOString().slice(0, 10);
function quando(d: string) {
  const h = hojeBahia();
  const dt = new Date(d + "T12:00:00Z"), dh = new Date(h + "T12:00:00Z");
  const n = Math.round((dt.getTime() - dh.getTime()) / 864e5);
  const dd = d.slice(8, 10) + "/" + d.slice(5, 7);
  return n === 0 ? "hoje" : n === 1 ? "amanhã" : DL[dt.getUTCDay()] + " (" + dd + ")";
}
const primeiro = (n: string) => (n || "").trim().split(/\s+/)[0];

async function nomes(ids: string[]) {
  const { data } = await sb.from("servicos").select("id,nome").in("id", ids);
  const m = Object.fromEntries((data ?? []).map((s) => [s.id, s.nome]));
  return ids.map((i) => m[i] ?? i).join(" + ");
}

async function montar(body: { tipo?: string; id?: number }) {
  if (body.tipo === "teste") return { title: "Agenda Renata", body: "Tudo certo! As notificações estão funcionando neste celular.", url: "/painel/" };
  if (body.tipo === "agendamento" && body.id) {
    const { data: a } = await sb.from("agendamentos").select("*, clientes(nome)").eq("id", body.id).single();
    if (!a) return null;
    return {
      title: "Novo pedido de agendamento",
      body: `${primeiro(a.clientes?.nome)} quer ${await nomes(a.svcs)} ${quando(a.data)} às ${String(a.hora).slice(0, 5)}. Toque para confirmar.`,
      url: `/painel/?ag=${a.id}`, tag: `ag-${a.id}`,
    };
  }
  if (body.tipo === "espera" && body.id) {
    const { data: e } = await sb.from("espera").select("*").eq("id", body.id).single();
    if (!e) return null;
    return { title: "Lista de espera", body: `${primeiro(e.nome)} quer ser avisada se abrir vaga ${quando(e.data)}.`, url: "/painel/" };
  }
  if (body.tipo === "resumo") {
    const h = hojeBahia();
    const { data: ags } = await sb.from("agendamentos").select("hora,status").eq("data", h).in("status", ["novo", "confirmado"]).order("hora");
    const { count: novos } = await sb.from("agendamentos").select("id", { count: "exact", head: true }).eq("status", "novo").gte("data", h);
    const n = ags?.length ?? 0;
    if (!n && !novos) return null;
    let t = n ? `Hoje você tem ${n} cliente${n > 1 ? "s" : ""}, a primeira às ${String(ags![0].hora).slice(0, 5)}.` : "Hoje você não tem clientes marcadas.";
    if (novos) t += ` ${novos} pedido${novos > 1 ? "s" : ""} esperando sua confirmação.`;
    return { title: "Bom dia, Renata", body: t, url: "/painel/" };
  }
  if (body.tipo === "vespera") {
    const am = new Date(Date.now() - 3 * 3600e3 + 864e5).toISOString().slice(0, 10);
    const { data: ags } = await sb.from("agendamentos").select("hora").eq("data", am).in("status", ["novo", "confirmado"]).order("hora");
    const n = ags?.length ?? 0;
    if (!n) return null;
    return {
      title: "Lembretes de amanhã",
      body: `Amanhã você tem ${n} cliente${n > 1 ? "s" : ""}, a primeira às ${String(ags![0].hora).slice(0, 5)}. Toque para mandar os lembretes.`,
      url: "/painel/?ver=lembretes", tag: "vespera",
    };
  }
  return null;
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  const body = await req.json().catch(() => ({}));
  const seg = await segredos();
  let ok = !!seg.hook_secret && req.headers.get("x-hook-secret") === seg.hook_secret;
  if (!ok) {
    const tok = (req.headers.get("Authorization") ?? "").replace("Bearer ", "");
    if (tok) { const { data } = await sb.auth.getUser(tok); ok = !!data?.user; }
  }
  if (!ok) return new Response(JSON.stringify({ erro: "não autorizado" }), { status: 401, headers: { ...CORS, "Content-Type": "application/json" } });

  const msg = await montar(body);
  if (!msg) return new Response(JSON.stringify({ enviado: 0 }), { headers: { ...CORS, "Content-Type": "application/json" } });

  const { data: subs } = await sb.from("push_subs").select("id,sub");
  let enviado = 0;
  for (const s of subs ?? []) {
    try { await webpush.sendNotification(s.sub, JSON.stringify(msg), { TTL: 86400, urgency: "high" }); enviado++; }
    catch (e) {
      const code = (e as { statusCode?: number }).statusCode;
      if (code === 404 || code === 410) await sb.from("push_subs").delete().eq("id", s.id);
      else console.error("push falhou", code, (e as Error).message);
    }
  }
  return new Response(JSON.stringify({ enviado }), { headers: { ...CORS, "Content-Type": "application/json" } });
});
