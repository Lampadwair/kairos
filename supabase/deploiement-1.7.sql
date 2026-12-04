-- Kairos 1.7 : à coller en une fois dans Supabase → SQL Editor → Run (confirmer « Run query »).

-- ============================================================================
-- Kairos : fiabilité des raccourcis (v1.7)
-- À exécuter en dernier (après nuits.sql). Peut être relancé sans risque.
--
--  1. Tous les messages passent par les notifications de l'app (boîte d'envoi) :
--     les raccourcis n'affichent plus rien → on peut couper les notifications de
--     l'app Raccourcis (et donc les alertes « pas de connexion »).
--  2. File d'attente : le raccourci note chaque événement (Insta, lecture, paiement)
--     avec son heure dans un fichier, puis envoie tout le fichier à kairos_ingest.
--     Hors connexion, rien n'est perdu : ça part au prochain envoi réussi.
--  3. kairos_ingest dit au raccourci quand récupérer la nuit (« nuit »), pour ne plus
--     dépendre d'un ordre précis entre Garmin Connect et Insta le matin.
-- ============================================================================

alter table public.kairos_profiles add column if not exists last_sleep_try timestamptz;

-- ---------- Boîte d'envoi des notifications ----------
create table if not exists public.kairos_outbox (
  id         bigint generated always as identity primary key,
  user_id    uuid not null references auth.users(id) on delete cascade,
  title      text not null,
  body       text not null,
  url        text not null default './',
  tag        text,
  created_at timestamptz not null default now(),
  sent_at    timestamptz
);
create index if not exists kairos_outbox_pending on public.kairos_outbox (created_at) where sent_at is null;
alter table public.kairos_outbox enable row level security;
revoke all on public.kairos_outbox from anon, authenticated;

-- Ajoute une notification et réveille tout de suite la fonction d'envoi (la tâche
-- planifiée de chaque minute sert de filet de sécurité).
create or replace function public.kairos_notify(p_user uuid, p_title text, p_body text, p_url text default './', p_tag text default null)
returns void language plpgsql volatile security definer set search_path = public as $$
begin
  if coalesce(trim(p_body), '') = '' then return; end if;
  insert into kairos_outbox (user_id, title, body, url, tag) values (p_user, p_title, left(p_body, 600), p_url, p_tag);
  begin
    perform net.http_post(
      url := 'https://qhbrypojnamuhclaneem.supabase.co/functions/v1/kairos-push',
      headers := jsonb_build_object('Content-Type', 'application/json',
                                    'x-kairos-cron', (select value from kairos_secrets where name = 'cron')),
      body := '{"outbox":true}'::jsonb);
  exception when others then null;  -- pg_net indisponible : la tâche planifiée prendra le relais
  end;
end $$;

create or replace function public.kairos_any_outbox()
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from kairos_outbox o where o.sent_at is null and o.created_at > now() - interval '1 day'
                 and exists (select 1 from kairos_push_subs s where s.user_id = o.user_id))
$$;

create or replace function public.kairos_due_outbox(p_secret text)
returns table (r_title text, r_body text, r_url text, r_tag text, r_endpoint text, r_p256dh text, r_auth text)
language plpgsql volatile security definer set search_path = public as $$
begin
  if not public.kairos_check_secret(p_secret) then raise exception 'forbidden' using errcode = '42501'; end if;
  return query
    with due as (
      update kairos_outbox o set sent_at = now()
      where o.sent_at is null and o.created_at > now() - interval '1 day'
      returning o.user_id, o.title, o.body, o.url, o.tag)
    select due.title, due.body, due.url, due.tag, s.endpoint, s.p256dh, s.auth
    from due join kairos_push_subs s on s.user_id = due.user_id;
  delete from kairos_outbox where created_at < now() - interval '7 days';
end $$;

-- ---------- Événements Insta / lecture à une heure donnée ----------
-- Même logique que l'ancien kairos_log, mais avec l'heure réelle de l'événement
-- (un événement mis en file hors connexion garde sa vraie heure).
-- p_live = l'événement vient d'arriver : on peut prévenir et rediriger.
create or replace function public.kairos_log_at(p_user uuid, p_app text, p_kind text, p_at timestamptz, p_live boolean)
returns text language plpgsql volatile security definer set search_path = public as $$
declare
  pr kairos_profiles; td record; st record; last_a record; t_prev timestamptz; t0 timestamptz;
  act text := 'none'; msg text;
begin
  select * into pr from kairos_profiles where user_id = p_user;

  -- Déjà reçu (renvoi de la file d'attente) : ignoré
  if exists (select 1 from kairos_events where user_id = p_user and app = p_app and kind = p_kind
             and at between p_at - interval '3 seconds' and p_at + interval '3 seconds') then
    return 'dup';
  end if;
  if (select count(*) from kairos_events where user_id = p_user and at > now() - interval '24 hours') >= 500 then
    return 'cap';
  end if;

  -- Fermeture « fantôme » moins de 2,5 s après l'ouverture de la même app
  if p_kind = 'close' then
    select e.kind, e.at into last_a from kairos_events e
     where e.user_id = p_user and e.app = p_app and e.at <= p_at order by e.at desc, e.id desc limit 1;
    if last_a is not null and last_a.kind = 'open' and p_at - last_a.at < interval '2.5 seconds' then
      return 'ghost';
    end if;
  end if;

  -- Ouvrir une app suivie ferme l'autre si elle était encore « ouverte »
  if p_kind = 'open' then
    insert into kairos_events (user_id, app, kind, at, inferred)
    select p_user, o.app, 'close', p_at - interval '1 second', true
    from (select distinct on (e.app) e.app, e.kind, e.at from kairos_events e
          where e.user_id = p_user and e.app <> p_app and e.at <= p_at and e.at > p_at - interval '45 minutes'
          order by e.app, e.at desc, e.id desc) o
    where o.kind = 'open';
  end if;

  -- Fermeture sans ouverture (retour par le geste en bas de l'écran) : on reconstitue l'ouverture
  if p_kind = 'close' then
    select e.kind, e.at into last_a from kairos_events e
     where e.user_id = p_user and e.app = p_app and e.at <= p_at order by e.at desc, e.id desc limit 1;
    if last_a is null or last_a.kind = 'close' or last_a.at < p_at - interval '45 minutes' then
      select max(e.at) into t_prev from kairos_events e
       where e.user_id = p_user and e.at <= p_at and e.at > p_at - interval '15 minutes';
      t0 := coalesce(t_prev, p_at - interval '5 minutes');
      if p_at - t0 > interval '5 seconds' then
        insert into kairos_events (user_id, app, kind, at, inferred) values (p_user, p_app, 'open', t0 + interval '1 second', true);
      end if;
    end if;
  end if;

  insert into kairos_events (user_id, app, kind, at) values (p_user, p_app, p_kind, p_at);
  if not p_live then return 'ok'; end if;

  select * into td from public.kairos_daily(p_user, 1);
  if p_app = 'insta' and p_kind = 'open' then
    if td.insta >= pr.insta_quota_min then
      select * into st from public.kairos_streak(p_user);
      if pr.mode = 'ferme' then
        act := 'redirect';
        msg := format('Quota Insta atteint (%s/%s min). Direction la lecture 📖', round(td.insta), pr.insta_quota_min);
      else
        act := 'nudge';
        msg := format('Quota Insta dépassé (%s/%s min). Un chapitre plutôt ? 📖', round(td.insta), pr.insta_quota_min);
      end if;
      if st.current > 0 then msg := msg || format(' Série en jeu : %s j 🔥', st.current); end if;
    elsif td.insta >= pr.insta_quota_min * 0.75 then
      msg := format('Insta : %s min sur %s aujourd''hui. Encore %s min.', round(td.insta), pr.insta_quota_min,
                    greatest(pr.insta_quota_min - round(td.insta), 0));
    end if;
    if msg is not null then perform kairos_notify(p_user, 'Kairos', msg, './', 'kairos-quota'); end if;
  elsif p_app = 'lecture' and p_kind = 'close' then
    if td.lecture >= pr.reading_goal_min and pr.last_goal_day is distinct from td.day then
      update kairos_profiles set last_goal_day = td.day where user_id = p_user;
      select * into st from public.kairos_streak(p_user);
      perform kairos_notify(p_user, 'Kairos', format('Objectif lecture atteint : %s min aujourd''hui. Série : %s j 🔥', round(td.lecture), st.current), './', 'kairos-goal');
    end if;
  end if;
  return act;
end $$;

-- ---------- Paiement à une heure donnée ----------
create or replace function public.kairos_pay_at(p_user uuid, p_amount text, p_merchant text, p_at timestamptz)
returns text language plpgsql volatile security definer set search_path = public as $$
declare
  amt numeric; merch text; cat text; m_start timestamptz; before_total numeric; after_total numeric;
  budget numeric; msg text; env_lim numeric; env_after numeric;
begin
  amt := public.kairos_parse_amount(p_amount);
  if amt is null then return 'bad_amount'; end if;
  merch := coalesce(nullif(trim(p_merchant), ''), 'Apple Pay');
  if exists (select 1 from kairos_tx where user_id = p_user and amount = amt
             and public.kairos_norm_merchant(merchant) = public.kairos_norm_merchant(merch)
             and at between p_at - interval '90 seconds' and p_at + interval '90 seconds') then
    return 'dup';
  end if;
  m_start := date_trunc('month', p_at at time zone 'Europe/Paris') at time zone 'Europe/Paris';
  select coalesce(sum(amount), 0) into before_total from kairos_tx
   where user_id = p_user and at >= m_start and at < m_start + interval '1 month';
  cat := public.kairos_guess_category(p_user, merch);
  insert into kairos_tx (user_id, at, amount, merchant, category, source) values (p_user, p_at, amt, left(merch, 120), cat, 'applepay');
  after_total := before_total + amt;
  select money_budget into budget from kairos_profiles where user_id = p_user;
  if budget is not null and budget > 0 then
    if before_total < budget and after_total >= budget then
      msg := format('Budget du mois atteint : %s € sur %s €.', round(after_total), round(budget));
    elsif before_total < budget * 0.8 and after_total >= budget * 0.8 then
      msg := format('80 %% du budget du mois : %s € sur %s €.', round(after_total), round(budget));
    end if;
  end if;
  if msg is null and to_regclass('public.kairos_envelopes') is not null then
    select monthly into env_lim from kairos_envelopes where user_id = p_user and category = cat;
    if env_lim is not null and env_lim > 0 then
      select coalesce(sum(amount), 0) into env_after from kairos_tx
       where user_id = p_user and category = cat and at >= m_start and at < m_start + interval '1 month';
      if env_after - amt < env_lim and env_after >= env_lim then
        msg := format('Enveloppe %s dépassée : %s € sur %s €.', cat, round(env_after), round(env_lim));
      elsif env_after - amt < env_lim * 0.8 and env_after >= env_lim * 0.8 then
        msg := format('Enveloppe %s à %s %% : %s € sur %s €.', cat, round(env_after / env_lim * 100), round(env_after), round(env_lim));
      end if;
    end if;
  end if;
  if msg is not null then perform kairos_notify(p_user, 'Kairos · Argent', msg, './?tab=argent', 'kairos-budget'); end if;
  return 'ok';
end $$;

-- ---------- La nuit est-elle à récupérer ? ----------
-- Oui entre 6 h et 20 h si la nuit dernière n'est pas encore enregistrée, au plus une demande
-- toutes les 90 min (le raccourci lance alors « Kairos Nuit », qui lit Santé : on limite les lectures).
create or replace function public.kairos_sleep_needed(p_user uuid)
returns boolean language plpgsql volatile security definer set search_path = public as $$
declare pr kairos_profiles; loc timestamp; need boolean;
begin
  select * into pr from kairos_profiles where user_id = p_user;
  loc := now() at time zone pr.tz;
  need := loc::time between time '06:00' and time '20:00'
      and not exists (select 1 from kairos_nights where user_id = p_user and night = loc::date - 1)
      and (pr.last_sleep_try is null or pr.last_sleep_try < now() - interval '90 minutes');
  if need then update kairos_profiles set last_sleep_try = now() where user_id = p_user; end if;
  return need;
end $$;

-- Date ISO 8601 lisible ou null (une ligne abîmée ne bloque pas toute la file)
create or replace function public.kairos_try_ts(p text)
returns timestamptz language plpgsql stable as $$
begin
  if p is null or p !~ '^\d{4}-\d{2}-\d{2}' then return null; end if;
  return p::timestamptz;
exception when others then return null;
end $$;

-- ---------- Point d'entrée unique des raccourcis : la file d'attente ----------
-- p_data : une ligne par événement, dans l'ordre où ils ont eu lieu
--   insta open|2026-12-01T22:31:05+01:00      (ou log|insta open|…)
--   pay|12,50 €|Carrefour City|2026-12-01T18:02:11+01:00
-- Réponse : {"ok":true, "n":…, "ouvrir":"manga" (redirection), "nuit":true (lancer Kairos Nuit)}
create or replace function public.kairos_ingest(p_token text, p_data text default '')
returns json language plpgsql volatile security definer set search_path = public as $$
declare
  pr kairos_profiles; ln text; parts text[]; ts timestamptz; n integer := 0; res text; ouvrir boolean := false;
  a text; k text; r record;
begin
  select * into pr from kairos_profiles where token = trim(p_token);
  if not found then raise exception 'Jeton Kairos inconnu' using errcode = '28000'; end if;
  if length(coalesce(p_data, '')) > 100000 then raise exception 'File trop longue' using errcode = '22023'; end if;

  for r in
    with l as (select trim(x) line from unnest(regexp_split_to_array(coalesce(p_data, ''), E'\\r?\\n')) x where trim(x) <> ''),
         q as (select regexp_split_to_array(line, '\s*\|\s*') parts from l)
    select q.parts, kairos_try_ts(q.parts[array_length(q.parts, 1)]) ts from q
    order by 2 nulls last
  loop
    parts := r.parts; ts := coalesce(r.ts, now());
    -- Ligne sans préfixe (« insta open|… ») : c'est un événement d'app
    if lower(parts[1]) not in ('log', 'pay') then parts := array['log'] || parts; end if;
    if ts > now() + interval '5 minutes' then ts := now(); end if;
    continue when ts < now() - interval '14 days';
    if lower(parts[1]) = 'log' and array_length(parts, 1) >= 2 then
      a := lower(split_part(trim(parts[2]), ' ', 1)); k := lower(split_part(trim(parts[2]), ' ', 2));
      a := case a when 'insta' then 'insta' when 'instagram' then 'insta' when 'lecture' then 'lecture' when 'manga' then 'lecture' end;
      k := case k when 'open' then 'open' when 'close' then 'close' end;
      continue when a is null or k is null;
      res := kairos_log_at(pr.user_id, a, k, ts, ts > now() - interval '2 minutes');
      ouvrir := (res = 'redirect');  -- seule la dernière ouverture d'Insta compte
      n := n + 1;
    elsif lower(parts[1]) = 'pay' and array_length(parts, 1) >= 3 then
      res := kairos_pay_at(pr.user_id, parts[2],
                           array_to_string(parts[3:greatest(3, array_length(parts, 1) - (case when r.ts is null then 0 else 1 end))], ' | '), ts);
      n := n + 1;
    end if;
  end loop;

  return json_strip_nulls(json_build_object('ok', true, 'n', n,
    'ouvrir', case when ouvrir then 'manga' end,
    'nuit', case when kairos_sleep_needed(pr.user_id) then true end));
end $$;

-- ---------- Anciens points d'entrée : gardés pour la transition, sans « message » ----------
create or replace function public.kairos_log(p_token text, p_app text, p_event text default null)
returns json language plpgsql volatile security definer set search_path = public as $$
declare pr kairos_profiles; parts text[]; a text; k text; res text;
begin
  select * into pr from kairos_profiles where token = trim(p_token);
  if not found then raise exception 'Jeton Kairos inconnu : recopie-le depuis les réglages de l''app' using errcode = '28000'; end if;
  if coalesce(trim(p_event), '') = '' then
    parts := regexp_split_to_array(trim(coalesce(p_app, '')), '\s+');
    p_app := parts[1]; p_event := parts[array_length(parts, 1)];
  end if;
  a := case lower(trim(p_app)) when 'insta' then 'insta' when 'instagram' then 'insta'
         when 'lecture' then 'lecture' when 'manga' then 'lecture' when 'mangapin' then 'lecture' end;
  k := case lower(trim(p_event)) when 'open' then 'open' when 'ouvert' then 'open' when 'ouverte' then 'open'
         when 'close' then 'close' when 'ferme' then 'close' when 'fermee' then 'close' end;
  if a is null or k is null then raise exception 'p_app doit valoir insta ou lecture, p_event open ou close' using errcode = '22023'; end if;
  res := kairos_log_at(pr.user_id, a, k, now(), true);
  return json_strip_nulls(json_build_object('action', res, 'ouvrir', case when res = 'redirect' then 'manga' end,
    'nuit', case when kairos_sleep_needed(pr.user_id) then true end));
end $$;

create or replace function public.kairos_pay(p_token text, p_amount text, p_merchant text default null, p_card text default null)
returns json language plpgsql volatile security definer set search_path = public as $$
declare pr kairos_profiles; res text;
begin
  select * into pr from kairos_profiles where token = trim(p_token);
  if not found then raise exception 'Jeton Kairos inconnu' using errcode = '28000'; end if;
  res := kairos_pay_at(pr.user_id, p_amount, p_merchant, now());
  if res = 'bad_amount' then raise exception 'Montant illisible : %', p_amount using errcode = '22023'; end if;
  return json_build_object('ok', true, 'result', res);
end $$;

-- ---------- Droits ----------
revoke all on function public.kairos_notify(uuid, text, text, text, text)            from public, anon, authenticated;
revoke all on function public.kairos_any_outbox()                                     from public, anon, authenticated;
revoke all on function public.kairos_log_at(uuid, text, text, timestamptz, boolean)  from public, anon, authenticated;
revoke all on function public.kairos_pay_at(uuid, text, text, timestamptz)           from public, anon, authenticated;
revoke all on function public.kairos_sleep_needed(uuid)                               from public, anon, authenticated;
revoke all on function public.kairos_due_outbox(text) from public;
revoke all on function public.kairos_ingest(text, text) from public;
grant execute on function public.kairos_due_outbox(text) to anon, authenticated;
grant execute on function public.kairos_ingest(text, text) to anon, authenticated;
grant execute on function public.kairos_log(text, text, text) to anon, authenticated;
grant execute on function public.kairos_pay(text, text, text, text) to anon, authenticated;

-- ---------- Tâche planifiée : la boîte d'envoi sert aussi de déclencheur ----------
select cron.unschedule(jobid) from cron.job where jobname = 'kairos-rappels';
select cron.schedule('kairos-rappels', '* * * * *', $cron$
  select net.http_post(
    url := 'https://qhbrypojnamuhclaneem.supabase.co/functions/v1/kairos-push',
    headers := jsonb_build_object('Content-Type', 'application/json',
                                  'x-kairos-cron', (select value from public.kairos_secrets where name = 'cron')),
    body := '{}'::jsonb)
  where public.kairos_any_due() or public.kairos_any_sub_due() or public.kairos_any_bed_due()
     or public.kairos_any_anchor_due() or public.kairos_any_outbox();
$cron$);


-- Résumé de la nuit envoyé en notification Kairos (au lieu d'être affiché par le raccourci)
-- ---------- Appelée par le raccourci « Kairos Nuit » ----------
-- p_quiet = true (appel depuis une automatisation fréquente) : pas de message si rien de nouveau.
drop function if exists public.kairos_sleep(text, text);
create or replace function public.kairos_sleep(p_token text, p_data text, p_quiet boolean default false)
returns json language plpgsql volatile security definer set search_path = public as $$
declare
  pr kairos_profiles; r record; cnt integer := 0; last_n kairos_nights; prev_n kairos_nights;
  debt integer; prog text; msg text; verdict text := '';
begin
  select * into pr from kairos_profiles where token = trim(p_token);
  if not found then raise exception 'Jeton Kairos inconnu' using errcode = '28000'; end if;
  if length(coalesce(p_data, '')) > 400000 then raise exception 'Trop de données' using errcode = '22023'; end if;
  if coalesce(trim(p_data), '') = '' then
    if not p_quiet then
      perform kairos_notify(pr.user_id, 'Kairos · Nuit', 'Santé n''a renvoyé aucune nuit. iPhone verrouillé (Santé est alors illisible) ou montre pas encore synchronisée ?', './?tab=nuits', 'kairos-night');
    end if;
    return json_build_object('ok', true, 'nights', 0);
  end if;
  select * into prev_n from kairos_nights where user_id = pr.user_id order by night desc limit 1;

  for r in
    with smp as (
      select * from kairos_sleep_parse(p_data)
      where s > now() - interval '15 days' and e <= now() + interval '10 minutes'),
    sl as (  -- échantillons de sommeil (repli sur « au lit » s'il n'y a que ça)
      select s, e, k from smp where k in ('asleep', 'core', 'deep', 'rem')
      union all
      select s, e, 'asleep' from smp
      where k = 'inbed' and not exists (select 1 from smp where k in ('asleep', 'core', 'deep', 'rem'))),
    o1 as (select *, max(e) over (order by s, e rows between unbounded preceding and 1 preceding) pe from sl),
    g1 as (select *, sum(case when pe is null or s > pe + interval '60 minutes' then 1 else 0 end) over (order by s, e) g from o1),
    -- union des intervalles (évite de compter deux fois des échantillons qui se chevauchent)
    o2 as (select *, max(e) over (partition by g order by s, e rows between unbounded preceding and 1 preceding) pe2 from g1),
    g2 as (select *, sum(case when pe2 is null or s > pe2 then 1 else 0 end) over (partition by g order by s, e) piece from o2),
    pieces as (select g, min(s) ps, max(e) pe from g2 group by g, piece),
    sess as (
      select g1.g, min(g1.s) bed, max(g1.e) wake,
             (select sum(extract(epoch from p.pe - p.ps)) / 60 from pieces p where p.g = g1.g)::integer asleep,
             (sum(extract(epoch from g1.e - g1.s)) filter (where g1.k = 'deep') / 60)::integer deep,
             (sum(extract(epoch from g1.e - g1.s)) filter (where g1.k = 'rem')  / 60)::integer rem,
             (sum(extract(epoch from g1.e - g1.s)) filter (where g1.k = 'core') / 60)::integer core
      from g1 group by g1.g),
    nights as (
      select distinct on (((bed at time zone pr.tz) - interval '12 hours')::date)
             ((bed at time zone pr.tz) - interval '12 hours')::date night, sess.*,
             coalesce((select sum(extract(epoch from least(a.e, sess.wake) - greatest(a.s, sess.bed))) / 60
                       from smp a where a.k = 'awake' and a.e > sess.bed and a.s < sess.wake), 0)::integer awake
      from sess
      where asleep >= 150
      order by ((bed at time zone pr.tz) - interval '12 hours')::date, asleep desc)
    select * from nights
  loop
    insert into kairos_nights as kn (user_id, night, bed_at, wake_at, asleep_min, deep_min, rem_min, core_min, awake_min, target_m18)
    values (pr.user_id, r.night, r.bed, r.wake, r.asleep, coalesce(r.deep, 0), coalesce(r.rem, 0), coalesce(r.core, 0), r.awake,
            kairos_night_target(pr.user_id, r.night))
    on conflict (user_id, night) do update
      set bed_at = excluded.bed_at, wake_at = excluded.wake_at, asleep_min = excluded.asleep_min,
          deep_min = excluded.deep_min, rem_min = excluded.rem_min, core_min = excluded.core_min,
          awake_min = excluded.awake_min, updated_at = now(),
          target_m18 = coalesce(kn.target_m18, excluded.target_m18);
    cnt := cnt + 1;
  end loop;

  update kairos_profiles set last_sleep_sync = now() where user_id = pr.user_id;
  if cnt = 0 then
    if not p_quiet then
      perform kairos_notify(pr.user_id, 'Kairos · Nuit', 'Pas de nuit complète trouvée (moins de 2 h 30 de sommeil). Ta montre s''est-elle synchronisée ?', './?tab=nuits', 'kairos-night');
    end if;
    return json_build_object('ok', true, 'nights', 0);
  end if;

  prog := kairos_bed_progress(pr.user_id);
  select * into last_n from kairos_nights where user_id = pr.user_id order by night desc limit 1;
  if p_quiet and prog is null and prev_n.night = last_n.night and prev_n.wake_at = last_n.wake_at then
    return json_build_object('ok', true, 'nights', cnt);  -- rien de nouveau : pas de notification
  end if;
  select sum(pr.sleep_goal_min - asleep_min) into debt
  from kairos_nights where user_id = pr.user_id and night > last_n.night - 7;

  if last_n.target_m18 is not null then
    verdict := case
      when kairos_m18(last_n.bed_at, pr.tz) <= last_n.target_m18 then format(' Cible %s tenue ✓', kairos_hhmi(last_n.target_m18))
      when kairos_m18(last_n.bed_at, pr.tz) <= last_n.target_m18 + 15 then format(' Cible %s : presque ✓', kairos_hhmi(last_n.target_m18))
      else format(' Cible %s : +%s.', kairos_hhmi(last_n.target_m18), kairos_dur(kairos_m18(last_n.bed_at, pr.tz) - last_n.target_m18)) end;
  end if;
  msg := format('Nuit : %s de sommeil (endormi %s, réveil %s).%s',
                kairos_dur(last_n.asleep_min),
                to_char(last_n.bed_at at time zone pr.tz, 'HH24:MI'),
                to_char(last_n.wake_at at time zone pr.tz, 'HH24:MI'), verdict);
  if debt > 30 then msg := msg || format(' Manque sur 7 nuits : %s.', kairos_dur(debt)); end if;
  if prog is not null then msg := msg || ' ' || prog; end if;
  msg := msg || ' ' || coalesce(kairos_tonight_advice(pr.user_id), '');
  perform kairos_notify(pr.user_id, 'Kairos · Nuit', trim(msg), './?tab=nuits', 'kairos-night');
  return json_build_object('ok', true, 'nights', cnt);
end $$;

