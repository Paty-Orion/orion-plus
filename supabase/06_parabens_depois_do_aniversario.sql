-- ============================================================
-- Orion PLuS — atualização 06 (rode DEPOIS do 01 ao 05)
-- SQL Editor → New query → cole tudo → Run. Pode rodar de novo.
--
-- Parabéns SÓ DEPOIS do aniversário: dar parabéns antes dá azar.
-- O post do Teams sai às 8h do PRIMEIRO DIA ÚTIL APÓS o aniversário:
--   • aniversário de segunda a quinta → sai no dia seguinte;
--   • aniversário na sexta, sábado ou domingo → sai na segunda.
-- (Feriado não é considerado: o sistema não conhece o calendário de
-- feriados. Se a segunda for feriado, o post sai mesmo assim.)
-- Quem se cadastra até 3 dias depois do dia do parabéns ainda recebe;
-- mais tarde que isso, só no ano seguinte. O e-mail de aviso antes do
-- aniversário continua, mas agora pede pra guardar o parabéns.
-- ============================================================

-- Dia em que o parabéns vai pro Teams: o primeiro dia útil depois do aniversário.
create or replace function public.plus_dia_do_parabens(p_aniversario date) returns date
language sql immutable as $$
  select case extract(dow from p_aniversario)::int
    when 5 then p_aniversario + 3   -- sexta → segunda
    when 6 then p_aniversario + 2   -- sábado → segunda
    else p_aniversario + 1          -- domingo a quinta → dia seguinte
  end;
$$;

create or replace function public.plus_processar(p_id uuid, p_hoje date default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_hoje date := coalesce(p_hoje, (now() at time zone 'America/Sao_Paulo')::date);
  v_dias int := coalesce(nullif((select valor from public.plus_config where chave = 'dias_antecedencia'), '')::int, 3);
  v_teams text := nullif((select valor from public.plus_config where chave = 'teams_webhook_url'), '');
  v_email text := nullif((select valor from public.plus_config where chave = 'email_webhook_url'), '');
  v_foto_base text := coalesce((select valor from public.plus_config where chave = 'foto_base_url'), '');
  v_extras text := coalesce((select valor from public.plus_config where chave = 'email_destinatarios_extras'), '');
  v_semana text[] := array['domingo','segunda-feira','terça-feira','quarta-feira','quinta-feira','sexta-feira','sábado'];
  r public.plus_aniversariantes%rowtype;
  v_foto text;
  v_cartao text;
  v_aniv date;           -- último aniversário (hoje ou antes)
  v_dia_parabens date;   -- dia útil em que o parabéns vai pro Teams
  v_quando date;         -- próximo aniversário a partir de amanhã (pro aviso)
  v_titulo text;
  v_texto text;
  v_dest text;
  v_req bigint;
  v_n_teams int := 0;
  v_n_email int := 0;
begin
  select * into r from public.plus_aniversariantes where id = p_id;
  if not found or not r.ativo then return jsonb_build_object('teams', 0, 'emails', 0); end if;
  v_foto := case when coalesce(r.foto_path, '') <> '' then v_foto_base || r.foto_path else '' end;
  v_cartao := case when coalesce(r.cartao_path, '') <> '' then v_foto_base || r.cartao_path else '' end;

  -- 1) Parabéns no Teams: no primeiro dia útil DEPOIS do aniversário
  v_aniv := public.plus_data_no_ano(r.dia, r.mes, extract(year from v_hoje)::int);
  if v_aniv > v_hoje then
    v_aniv := public.plus_data_no_ano(r.dia, r.mes, extract(year from v_hoje)::int - 1);
  end if;
  v_dia_parabens := public.plus_dia_do_parabens(v_aniv);
  if v_teams is not null
     and v_hoje >= v_dia_parabens
     and v_hoje <= v_dia_parabens + 3
     and not exists (select 1 from public.plus_envios e
                     where e.aniversariante_id = r.id and e.tipo = 'teams_parabens'
                       and e.data_ref >= v_aniv - 3) then
    if v_dia_parabens - v_aniv = 1 then
      v_titulo := '🎉🎂 Ontem foi dia de festa na Orion! 🎂🎉';
    else
      v_titulo := '🎉🎂 ' || case when extract(dow from v_aniv) in (0, 6) then 'No ' else 'Na ' end
                  || v_semana[extract(dow from v_aniv)::int + 1] || ' (' || to_char(v_aniv, 'DD/MM')
                  || ') foi dia de festa na Orion! 🎂🎉';
    end if;
    v_texto := 'Toda a equipe deseja um novo ciclo cheio de alegria e muitas conquistas. Deixe seu parabéns aqui embaixo! 👇🥳';
    select net.http_post(
      url := v_teams,
      body := public.plus_card_teams(r.nome, r.email, v_foto, v_titulo, v_texto, v_cartao),
      headers := '{"Content-Type": "application/json"}'::jsonb
    ) into v_req;
    insert into public.plus_envios (data_ref, tipo, aniversariante_id, request_id)
    values (v_hoje, 'teams_parabens', r.id, v_req);
    v_n_teams := 1;
  end if;

  -- 2) Aviso por e-mail (igual à 05)
  v_quando := public.plus_proximo_aniversario(r.dia, r.mes, v_hoje + 1);
  if v_email is not null
     and v_hoje >= public.plus_dia_do_aviso(v_quando, v_dias)
     and not exists (select 1 from public.plus_envios e
                     where e.aniversariante_id = r.id and e.tipo = 'email_aviso'
                       and e.data_ref > v_quando - 40 and e.data_ref < v_quando) then
    select string_agg(distinct x.e, ';') into v_dest from (
      select lower(trim(email)) e from public.plus_aniversariantes where ativo and email is not null
      union
      select lower(trim(email)) from public.usuarios_permissoes where email is not null
      union
      select lower(trim(t)) from unnest(string_to_array(replace(v_extras, ',', ';'), ';')) t
    ) x
    where x.e like '%@oriontransmissao.com.br'
      and x.e <> lower(coalesce(r.email, ''));
    if v_dest is not null then
      select net.http_post(
        url := v_email,
        body := jsonb_build_object(
          'destinatarios', v_dest,
          'assunto', '🎈 O aniversário de ' || r.nome || ' está chegando! (' || to_char(v_quando, 'DD/MM') || ')',
          'mensagem_html', public.plus_email_aviso(r.nome, v_foto, v_quando, v_quando - v_hoje)),
        headers := '{"Content-Type": "application/json"}'::jsonb
      ) into v_req;
      insert into public.plus_envios (data_ref, tipo, aniversariante_id, request_id)
      values (v_hoje, 'email_aviso', r.id, v_req);
      v_n_email := 1;
    end if;
  end if;

  return jsonb_build_object('teams', v_n_teams, 'emails', v_n_email);
end $$;
revoke execute on function public.plus_processar(uuid, date) from public, anon, authenticated;

/* ---------- E-mail do aviso antecipado (texto novo) ---------- */
create or replace function public.plus_email_aviso(p_nome text, p_foto_url text, p_data date, p_faltam int) returns text
language plpgsql stable security definer set search_path = public as $$
declare
  v_site text := (select valor from public.plus_config where chave = 'site_url');
  v_semana text[] := array['domingo','segunda-feira','terça-feira','quarta-feira','quinta-feira','sexta-feira','sábado'];
  v_quando text := case p_faltam when 1 then 'amanhã' else 'daqui a ' || p_faltam || ' dias' end;
  v_foto text := case when coalesce(p_foto_url, '') <> ''
    then '<img src="' || p_foto_url || '" width="140" height="140" style="border-radius:50%;border:5px solid #ffffff;box-shadow:0 0 0 4px #f06292;object-fit:cover;" alt="">'
    else '' end;
  v_botao text := case when coalesce(v_site, '') <> ''
    then '<p style="margin:22px 0 0;"><a href="' || v_site || '" style="background:#d81b60;color:#ffffff;text-decoration:none;padding:11px 22px;border-radius:24px;font-weight:bold;display:inline-block;">Ver no Orion PLuS 🎂</a></p>'
    else '' end;
begin
  return '<div style="font-family:Segoe UI,Arial,sans-serif;background:#fff0f6;padding:28px 12px;">'
    || '<div style="max-width:520px;margin:0 auto;background:#ffffff;border-radius:18px;padding:28px 26px;text-align:center;border:1px solid #f8c8dc;">'
    || '<div style="font-size:34px;line-height:1;">🎈🎂🎉</div>'
    || '<h2 style="color:#ad1457;margin:12px 0 18px;">O aniversário de ' || public.plus_html(p_nome) || ' está chegando!</h2>'
    || v_foto
    || '<p style="font-size:16px;color:#4a2338;margin:18px 0 6px;">É <b>' || v_quando || '</b>: '
    || v_semana[extract(dow from p_data)::int + 1] || ', <b>' || to_char(p_data, 'DD/MM') || '</b>.</p>'
    || '<p style="font-size:15px;color:#4a2338;margin:6px 0;">Guarde o parabéns pra ' || public.plus_html(split_part(p_nome, ' ', 1))
    || ' pra <b>depois</b> do aniversário: dar antes dá azar! 😉 O parabéns vai pro Teams no primeiro dia útil depois — aí é só caprichar: uma mensagem, um abraço ou um café já fazem a diferença! 💖</p>'
    || '<p style="font-size:13px;color:#8a6479;margin:14px 0 0;">🤫 Psiu: esse e-mail foi pra todo mundo, menos pra quem está fazendo aniversário.</p>'
    || v_botao
    || '<p style="font-size:11.5px;color:#b08aa0;margin:24px 0 0;">Orion PLuS — mais um ano pra celebrar · aviso automático do RH</p>'
    || '</div></div>';
end $$;
