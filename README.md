# Agenda Renata Reis Beauty

Site de agendamento para as clientes (`/`) e painel instalável da Renata (`/painel`).

- **Site:** HTML, CSS e JavaScript puros, hospedado na Vercel (plano gratuito).
- **Banco, login e notificações:** Supabase (plano gratuito). Estrutura em `supabase/schema.sql`, função de notificação em `supabase/functions/notify`.
- **App da Renata:** o painel é um PWA. Ela instala pelo navegador e recebe notificações (no iPhone, só depois de adicionar à Tela de Início, iOS 16.4+).

## Como funciona
1. A cliente escolhe serviço, dia e hora. Só aparecem horários livres, calculados pelos horários de atendimento em Ajustes.
2. O pedido entra como "novo" pela função `agendar` do banco, que confere horário de atendimento e conflito.
3. O banco chama a função `notify`, que manda a notificação para o celular da Renata.
4. No painel ela confirma e manda a confirmação pelo WhatsApp com a mensagem pronta.
