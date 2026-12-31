/* Funções compartilhadas entre o site da cliente e o painel da Renata. */
window.RR = (() => {
  const cfg = window.RR_CONFIG;
  // convite ou troca de senha: o link do e-mail chega com type=invite/recovery
  const tipoLink = (location.hash.match(/type=(invite|recovery)/) || [])[1] || null;
  const sb = window.supabase.createClient(cfg.SUPABASE_URL, cfg.SUPABASE_ANON_KEY, {
    auth: { persistSession: true, autoRefreshToken: true }
  });

  /* ---------- datas (sempre no horário local, sem UTC) ---------- */
  const mk = (y, m, d) => new Date(y, m, d, 12);
  const hoje = () => { const n = new Date(); return mk(n.getFullYear(), n.getMonth(), n.getDate()); };
  const iso = d => d.getFullYear() + '-' + String(d.getMonth() + 1).padStart(2, '0') + '-' + String(d.getDate()).padStart(2, '0');
  const parse = s => { const [y, m, d] = s.split('-').map(Number); return mk(y, m - 1, d); };
  const add = (d, n) => mk(d.getFullYear(), d.getMonth(), d.getDate() + n);
  const diff = (a, b) => Math.round((parse(a) - parse(b)) / 864e5);
  const HI = () => iso(hoje());
  const agoraMin = () => { const n = new Date(); return n.getHours() * 60 + n.getMinutes(); };
  const DS = ['Dom', 'Seg', 'Ter', 'Qua', 'Qui', 'Sex', 'Sáb'];
  const DL = ['domingo', 'segunda', 'terça', 'quarta', 'quinta', 'sexta', 'sábado'];
  const MS = ['jan', 'fev', 'mar', 'abr', 'mai', 'jun', 'jul', 'ago', 'set', 'out', 'nov', 'dez'];
  const ML = ['janeiro', 'fevereiro', 'março', 'abril', 'maio', 'junho', 'julho', 'agosto', 'setembro', 'outubro', 'novembro', 'dezembro'];
  const ddmm = s => { const d = parse(s); return String(d.getDate()).padStart(2, '0') + '/' + String(d.getMonth() + 1).padStart(2, '0'); };
  const nomeDia = s => { const n = diff(s, HI()); return n === 0 ? 'hoje' : n === 1 ? 'amanhã' : DL[parse(s).getDay()] + ', ' + ddmm(s); };
  const cap = s => s.charAt(0).toUpperCase() + s.slice(1);
  const tm = t => +t.slice(0, 2) * 60 + +t.slice(3, 5);
  const th = m => String(Math.floor(m / 60)).padStart(2, '0') + ':' + String(m % 60).padStart(2, '0');
  const fdur = m => m < 60 ? m + ' min' : Math.floor(m / 60) + 'h' + (m % 60 ? String(m % 60).padStart(2, '0') : '');
  const brl = n => 'R$ ' + Number(n || 0).toLocaleString('pt-BR', { minimumFractionDigits: 0, maximumFractionDigits: 2 });
  const esc = s => String(s ?? '').replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
  const soDig = t => String(t || '').replace(/\D/g, '');
  const normTel = t => { let d = soDig(t); if (d.startsWith('55') && d.length > 11) d = d.slice(2); return d; };
  const ftel = t => { const d = normTel(t); return d.length >= 10 ? '(' + d.slice(0, 2) + ') ' + d.slice(2, d.length - 4) + '-' + d.slice(-4) : t; };
  const wa = (tel, msg) => 'https://wa.me/55' + normTel(tel) + '?text=' + encodeURIComponent(msg);
  const ini = n => String(n || '?').trim().split(/\s+/).map(p => p[0]).slice(0, 2).join('').toUpperCase();
  const primeiro = n => String(n || '').trim().split(/\s+/)[0];

  /* ---------- agenda ---------- */
  // Faixas em que ela atende num dia: exceção da data > dia bloqueado > padrão da semana
  function faixas(conf, d) {
    if (conf.extras && conf.extras[d]) return conf.extras[d];
    if (conf.bloqueios && conf.bloqueios[d]) return [];
    return (conf.padrao && conf.padrao[String(parse(d).getDay())]) || [];
  }
  // Horários de início livres para uma duração, pulando o que está ocupado (com intervalo)
  function horarios(conf, ocup, d, dur, ignorarPassado) {
    const out = [];
    if (diff(d, HI()) < 0) return out;
    const occ = ocup.filter(o => o.data === d).map(o => [tm(o.hora), tm(o.hora) + o.dur]);
    const lim = d === HI() && !ignorarPassado ? agoraMin() + (conf.antecedencia || 0) * 60 : -1;
    const passo = conf.passo || 20, buf = conf.buffer || 0;
    faixas(conf, d).forEach(([a, b]) => {
      for (let t = tm(a); t + dur <= tm(b); t += passo) {
        if (occ.some(([s, e]) => t < e + buf && t + dur + buf > s)) continue;
        if (t < lim) continue;
        out.push(th(t));
      }
    });
    return out;
  }
  // Quando a cliente deve voltar: cílios pelo prazo da técnica, sobrancelha pelo retorno sugerido
  function retornos(svcMap, conf, visitas, futuros) {
    const out = [];
    const tecDe = id => svcMap[id] && (svcMap[id].tec || (svcMap[id].prazo ? id : null));
    const ord = [...visitas].sort((a, b) => b.data.localeCompare(a.data));
    const lc = ord.find(v => v.svcs.some(tecDe));
    if (lc) {
      const t = tecDe(lc.svcs.find(tecDe)), s = svcMap[t];
      const due = iso(add(parse(lc.data), s.prazo || 21));
      out.push({ tipo: 'cil', tec: t, svc: s.man || t, due, dias: diff(due, HI()), feito: lc.data,
        marcado: futuros.find(f => f.svcs.some(tecDe)) });
    }
    const ls = ord.find(v => v.svcs.some(x => svcMap[x] && svcMap[x].cat === 'Sobrancelhas'));
    if (ls) {
      const s = ls.svcs.find(x => svcMap[x] && svcMap[x].cat === 'Sobrancelhas');
      const due = iso(add(parse(ls.data), conf.retorno_sob || 25));
      out.push({ tipo: 'sob', svc: s, due, dias: diff(due, HI()), feito: ls.data,
        marcado: futuros.find(f => f.svcs.some(x => svcMap[x] && svcMap[x].cat === 'Sobrancelhas')) });
    }
    return out;
  }

  const WAI = '<svg aria-hidden="true" viewBox="0 0 24 24" width="18" height="18" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M12 3a9 9 0 0 0-7.7 13.6L3 21l4.5-1.2A9 9 0 1 0 12 3Z"/></svg>';

  let tt;
  function toast(m, btn) {
    let t = document.getElementById('toast');
    if (!t) { t = document.createElement('div'); t.id = 'toast'; t.className = 'toast'; t.setAttribute('role', 'status'); document.body.appendChild(t); }
    t.innerHTML = esc(m) + (btn ? `<button data-act="${btn[1]}">${esc(btn[0])}</button>` : '');
    t.hidden = false; clearTimeout(tt); tt = setTimeout(() => t.hidden = true, 4500);
  }

  return { sb, cfg, tipoLink, mk, hoje, iso, parse, add, diff, HI, agoraMin, DS, DL, MS, ML, ddmm, nomeDia, cap, tm, th, fdur, brl, esc,
    soDig, normTel, ftel, wa, ini, primeiro, faixas, horarios, retornos, WAI, toast };
})();
