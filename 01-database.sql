-- =====================================================================
-- 01-database.sql  ·  Database del vostro sito (Supabase / PostgreSQL)
-- Da eseguire UNA volta nel SQL Editor di Supabase, PRIMA di 02-trigger.sql.
-- Si può rieseguire senza danni: usa "if not exists" e "drop ... if exists".
--
-- Tutto ciò che è qui sotto è dedotto da:
--   index.html (sito di lei), viewer/index.html (pagina di lui),
--   supabase/functions/send-push/index.ts (notifiche).
-- Dove un dettaglio non si può dedurre dal codice c'è "-- DA VERIFICARE:".
--
-- Chi è chi per il database:
--   LEI   = utente anonimo (il sito chiama signInAnonymously)   -> pairing.her_id
--   LUI   = utente con email e password (signInWithPassword)    -> pairing.viewer_id
-- =====================================================================


-- ---------------------------------------------------------------------
-- 1. TABELLE
-- ---------------------------------------------------------------------

-- Abbinamento lui <-> lei.
-- Riferimenti: viewer: sb.rpc("create_pairing") e getPid() (legge pairing_id);
--              sito di lei: rpc("claim_pairing") -> data.pid;
--              send-push: GET /rest/v1/pairing?id=eq...&select=viewer_id
create table if not exists public.pairing (
  id          uuid primary key default gen_random_uuid(),
  viewer_id   uuid not null unique references auth.users(id) on delete cascade, -- send-push: select=viewer_id
  her_id      uuid references auth.users(id) on delete set null,                -- DA VERIFICARE: il nome della colonna non compare nel codice client
  code        text unique,                                                      -- viewer: data.code (il codice da dare a lei)
  expires_at  timestamptz,                                                      -- viewer: data.expires_at ("vale fino a ...")
  created_at  timestamptz not null default now()
);

-- Eventi del tasto aiuto.
-- Riferimenti: sito di lei: insert({id,pairing_id,session_id,kind,client_ts});
--              errore 23505 ignorato (id già presente) -> id è chiave unica;
--              viewer: select("id,session_id,kind,created_at"), delete per session_id e per id;
--              send-push: rec.client_ts ?? rec.created_at
create table if not exists public.help_events (
  id          uuid primary key,  -- generato dal telefono di lei (crypto.randomUUID)
  pairing_id  uuid not null references public.pairing(id) on delete cascade,
  session_id  uuid not null,     -- HS = crypto.randomUUID()
  kind        text not null check (kind in ('help_started','feeling_better','not_passing')), -- KIND nel viewer, helpEv nel sito
  client_ts   timestamptz,
  created_at  timestamptz not null default now()
);
create index if not exists help_events_pairing_idx on public.help_events(pairing_id);
create index if not exists help_events_session_idx on public.help_events(session_id);

-- Foto.
-- Riferimenti: sito di lei: upsert({pairing_id,local_id,path,cap,date}, onConflict "pairing_id,local_id");
--              viewer: select("id,path,cap,date"), order date/local_id,
--                      update({cap,date}).eq("id"), insert({...,author:"viewer"});
--              send-push: rec.author === "viewer", rec.created_at.
-- id è uuid: nel viewer viene confrontato come stringa (l.id === id).
-- local_id è bigint: il viewer lo crea come numero grande (rid), il sito di lei usa numeri piccoli.
create table if not exists public.photos (
  id          uuid primary key default gen_random_uuid(),
  pairing_id  uuid not null references public.pairing(id) on delete cascade,
  local_id    bigint not null,
  path        text not null,                -- percorso nel bucket "photos": <pairing_id>/<local_id>.jpg
  cap         text not null default '',     -- didascalia
  date        date not null default current_date,  -- il codice usa "AAAA-MM-GG"
  author      text not null default 'her',  -- DA VERIFICARE: il codice usa solo 'viewer'; 'her' è il valore predefinito scelto qui
  created_at  timestamptz not null default now(),
  constraint photos_author_chk check (author in ('her','viewer')),
  constraint photos_pairing_local_uniq unique (pairing_id, local_id)
);

-- Lettere (stesse regole delle foto).
-- Riferimenti: sito di lei: upsert({pairing_id,local_id,title,body,date}, onConflict "pairing_id,local_id");
--              viewer: select("id,title,body,date"), update({title,body,date}), insert({...,author:"viewer"}).
create table if not exists public.letters (
  id          uuid primary key default gen_random_uuid(),
  pairing_id  uuid not null references public.pairing(id) on delete cascade,
  local_id    bigint not null,
  title       text not null default '',
  body        text not null default '',
  date        date not null default current_date,
  author      text not null default 'her',  -- DA VERIFICARE: come sopra
  created_at  timestamptz not null default now(),
  constraint letters_author_chk check (author in ('her','viewer')),
  constraint letters_pairing_local_uniq unique (pairing_id, local_id)
);

-- Iscrizioni alle notifiche del telefono di lui.
-- Riferimenti: viewer: upsert({endpoint,p256dh,auth}, onConflict "endpoint");
--              send-push: select endpoint,p256dh,auth where user_id = viewer; delete where endpoint.
create table if not exists public.push_subscriptions (
  id          uuid primary key default gen_random_uuid(),                       -- DA VERIFICARE: non usata dal codice, solo chiave interna
  user_id     uuid not null default auth.uid() references auth.users(id) on delete cascade, -- il viewer non lo invia: lo mette il database
  endpoint    text not null unique,
  p256dh      text not null,
  auth        text not null,
  created_at  timestamptz not null default now()
);
create index if not exists push_subscriptions_user_idx on public.push_subscriptions(user_id);

-- Tabella di servizio per il limite "al massimo una notifica per tipo ogni 60 secondi".
-- Riferimento: send-push chiama rpc/push_slot({p_pairing,p_kind}) e si aspetta true/false.
-- DA VERIFICARE: la tabella non compare nel codice, è l'implementazione scelta per push_slot.
create table if not exists public.push_slots (
  pairing_id  uuid not null references public.pairing(id) on delete cascade,
  kind        text not null,
  last_at     timestamptz not null default now(),
  primary key (pairing_id, kind)
);

-- Tabella di servizio per il limite di tentativi sul codice.
-- Riferimento: il sito di lei gestisce la risposta {ok:false, err:"too_many"} di claim_pairing.
-- DA VERIFICARE: soglia (10 tentativi all'ora) non deducibile dal codice.
create table if not exists public.claim_attempts (
  id          bigint generated always as identity primary key,
  uid         uuid not null,
  at          timestamptz not null default now()
);
create index if not exists claim_attempts_uid_at_idx on public.claim_attempts(uid, at);


-- ---------------------------------------------------------------------
-- 2. FUNZIONI (RPC chiamate dal codice)
-- ---------------------------------------------------------------------

-- create_pairing(): la chiama LUI (Impostazioni -> «Genera codice di abbinamento»).
-- Risponde {code, expires_at, pid}. Un nuovo codice annulla il precedente non usato
-- (testo nel viewer: "Un nuovo codice annulla i precedenti non usati").
create or replace function public.create_pairing()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid      uuid := auth.uid();
  v_alphabet text := 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';  -- senza 0, O, 1, I, L: più facile da leggere
  v_code     text;
  v_exp      timestamptz := now() + interval '24 hours';  -- DA VERIFICARE: la durata non è nel codice (il viewer mostra solo la scadenza)
  v_pid      uuid;
  i          int;
begin
  -- solo un utente con email e password, non un utente anonimo
  if v_uid is null or coalesce((auth.jwt() ->> 'is_anonymous')::boolean, false) then
    return null;  -- il viewer mostra "Non sono riuscito a creare il codice"
  end if;

  loop
    v_code := '';
    for i in 1..8 loop
      v_code := v_code || substr(v_alphabet, 1 + floor(random() * length(v_alphabet))::int, 1);
    end loop;
    exit when not exists (select 1 from public.pairing where code = v_code);
  end loop;

  insert into public.pairing (viewer_id, code, expires_at)
  values (v_uid, v_code, v_exp)
  on conflict (viewer_id) do update
    set code = excluded.code, expires_at = excluded.expires_at
  returning id into v_pid;

  return jsonb_build_object('code', v_code, 'expires_at', v_exp, 'pid', v_pid);
end;
$$;

-- claim_pairing(p_code): la chiama LEI (Impostazioni -> Condividi).
-- Risponde {ok:true, pid} oppure {ok:false, err:"too_many" | "invalid"}.
-- Il codice vale una sola volta: dopo l'uso viene cancellato.
create or replace function public.claim_pairing(p_code text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid  uuid := auth.uid();
  v_code text := upper(btrim(coalesce(p_code, '')));
  v_n    int;
  v_pid  uuid;
begin
  if v_uid is null then
    return jsonb_build_object('ok', false, 'err', 'invalid');
  end if;

  delete from public.claim_attempts where at < now() - interval '1 day';
  select count(*) into v_n from public.claim_attempts
   where uid = v_uid and at > now() - interval '1 hour';
  if v_n >= 10 then
    return jsonb_build_object('ok', false, 'err', 'too_many');
  end if;
  insert into public.claim_attempts (uid) values (v_uid);

  update public.pairing
     set her_id = v_uid, code = null, expires_at = null
   where code = v_code
     and v_code <> ''
     and expires_at > now()
     and viewer_id <> v_uid
  returning id into v_pid;

  if v_pid is null then
    return jsonb_build_object('ok', false, 'err', 'invalid');
  end if;
  return jsonb_build_object('ok', true, 'pid', v_pid);
end;
$$;

-- unpair(p_purge): la chiama LEI per spegnere la condivisione.
-- Con p_purge = true cancella anche ciò che era già condiviso (i file nel bucket
-- li cancella il sito di lei PRIMA di chiamare questa funzione).
create or replace function public.unpair(p_purge boolean default false)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_pid uuid;
begin
  if v_uid is null then return; end if;

  update public.pairing set her_id = null
   where her_id = v_uid
  returning id into v_pid;

  if v_pid is not null and coalesce(p_purge, false) then
    delete from public.photos      where pairing_id = v_pid;
    delete from public.letters     where pairing_id = v_pid;
    delete from public.help_events where pairing_id = v_pid;
  end if;
end;
$$;

-- push_slot(p_pairing, p_kind): la chiama la Edge Function send-push (chiave di servizio).
-- Risponde true se può partire una notifica, false se ne è già partita una dello stesso tipo
-- nell'ultimo minuto (commento in send-push: "Anti-spam: al massimo una notifica per tipo ogni 60 secondi").
create or replace function public.push_slot(p_pairing uuid, p_kind text)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  v_n int;
begin
  insert into public.push_slots (pairing_id, kind, last_at)
  values (p_pairing, p_kind, now())
  on conflict (pairing_id, kind) do update
    set last_at = now()
    where public.push_slots.last_at < now() - interval '60 seconds';
  get diagnostics v_n = row_count;
  return v_n > 0;
end;
$$;

-- Chi può chiamare cosa
revoke all on function public.create_pairing()        from public, anon;
revoke all on function public.claim_pairing(text)     from public, anon;
revoke all on function public.unpair(boolean)         from public, anon;
revoke all on function public.push_slot(uuid, text)   from public, anon, authenticated;
grant execute on function public.create_pairing()        to authenticated;  -- gli utenti anonimi usano il ruolo "authenticated"
grant execute on function public.claim_pairing(text)     to authenticated;
grant execute on function public.unpair(boolean)         to authenticated;
grant execute on function public.push_slot(uuid, text)   to service_role;


-- ---------------------------------------------------------------------
-- 3. ROW LEVEL SECURITY (chi può leggere e scrivere cosa)
-- Regola generale: ognuno vede solo le righe del PROPRIO abbinamento.
--   lui  = pairing.viewer_id = auth.uid()
--   lei  = pairing.her_id    = auth.uid()
-- Nessuna policy per il ruolo "anon" (chi non ha fatto alcun accesso): non vede niente.
-- ---------------------------------------------------------------------

alter table public.pairing            enable row level security;
alter table public.help_events        enable row level security;
alter table public.photos             enable row level security;
alter table public.letters            enable row level security;
alter table public.push_subscriptions enable row level security;
alter table public.push_slots         enable row level security;  -- nessuna policy: solo le funzioni (security definer)
alter table public.claim_attempts     enable row level security;  -- nessuna policy: solo le funzioni (security definer)

revoke all on public.push_slots, public.claim_attempts from anon, authenticated;

-- pairing: lettura solo dei due partner. Scritture solo tramite le funzioni qui sopra.
drop policy if exists pairing_select on public.pairing;
create policy pairing_select on public.pairing for select to authenticated
  using (viewer_id = (select auth.uid()) or her_id = (select auth.uid()));

-- help_events: lei scrive, lui legge e cancella (viewer: delete per session_id e "Cancella tutte").
drop policy if exists help_events_insert_her on public.help_events;
create policy help_events_insert_her on public.help_events for insert to authenticated
  with check (exists (select 1 from public.pairing p
                       where p.id = help_events.pairing_id and p.her_id = (select auth.uid())));

drop policy if exists help_events_select_viewer on public.help_events;
create policy help_events_select_viewer on public.help_events for select to authenticated
  using (exists (select 1 from public.pairing p
                  where p.id = help_events.pairing_id and p.viewer_id = (select auth.uid())));

drop policy if exists help_events_delete_viewer on public.help_events;
create policy help_events_delete_viewer on public.help_events for delete to authenticated
  using (exists (select 1 from public.pairing p
                  where p.id = help_events.pairing_id and p.viewer_id = (select auth.uid())));

-- photos: entrambi leggono; lui crea (author 'viewer'), modifica e cancella tutto;
-- lei crea (author 'her'), modifica e cancella solo le proprie.
drop policy if exists photos_select on public.photos;
create policy photos_select on public.photos for select to authenticated
  using (exists (select 1 from public.pairing p
                  where p.id = photos.pairing_id
                    and (p.viewer_id = (select auth.uid()) or p.her_id = (select auth.uid()))));

drop policy if exists photos_insert on public.photos;
create policy photos_insert on public.photos for insert to authenticated
  with check (exists (select 1 from public.pairing p
                       where p.id = photos.pairing_id
                         and ((p.viewer_id = (select auth.uid()) and photos.author = 'viewer')
                           or (p.her_id    = (select auth.uid()) and photos.author = 'her'))));

drop policy if exists photos_update on public.photos;
create policy photos_update on public.photos for update to authenticated
  using (exists (select 1 from public.pairing p
                  where p.id = photos.pairing_id
                    and (p.viewer_id = (select auth.uid())
                      or (p.her_id = (select auth.uid()) and photos.author = 'her'))))
  with check (exists (select 1 from public.pairing p
                       where p.id = photos.pairing_id
                         and (p.viewer_id = (select auth.uid())
                           or (p.her_id = (select auth.uid()) and photos.author = 'her'))));

drop policy if exists photos_delete on public.photos;
create policy photos_delete on public.photos for delete to authenticated
  using (exists (select 1 from public.pairing p
                  where p.id = photos.pairing_id
                    and (p.viewer_id = (select auth.uid())
                      or (p.her_id = (select auth.uid()) and photos.author = 'her'))));

-- letters: stesse regole delle foto.
drop policy if exists letters_select on public.letters;
create policy letters_select on public.letters for select to authenticated
  using (exists (select 1 from public.pairing p
                  where p.id = letters.pairing_id
                    and (p.viewer_id = (select auth.uid()) or p.her_id = (select auth.uid()))));

drop policy if exists letters_insert on public.letters;
create policy letters_insert on public.letters for insert to authenticated
  with check (exists (select 1 from public.pairing p
                       where p.id = letters.pairing_id
                         and ((p.viewer_id = (select auth.uid()) and letters.author = 'viewer')
                           or (p.her_id    = (select auth.uid()) and letters.author = 'her'))));

drop policy if exists letters_update on public.letters;
create policy letters_update on public.letters for update to authenticated
  using (exists (select 1 from public.pairing p
                  where p.id = letters.pairing_id
                    and (p.viewer_id = (select auth.uid())
                      or (p.her_id = (select auth.uid()) and letters.author = 'her'))))
  with check (exists (select 1 from public.pairing p
                       where p.id = letters.pairing_id
                         and (p.viewer_id = (select auth.uid())
                           or (p.her_id = (select auth.uid()) and letters.author = 'her'))));

drop policy if exists letters_delete on public.letters;
create policy letters_delete on public.letters for delete to authenticated
  using (exists (select 1 from public.pairing p
                  where p.id = letters.pairing_id
                    and (p.viewer_id = (select auth.uid())
                      or (p.her_id = (select auth.uid()) and letters.author = 'her'))));

-- push_subscriptions: solo lui (utente NON anonimo) gestisce le proprie iscrizioni.
-- Il viewer fa upsert su "endpoint": servono select + insert + update.
-- La Edge Function usa la chiave di servizio e non passa da qui.
drop policy if exists push_subscriptions_select on public.push_subscriptions;
create policy push_subscriptions_select on public.push_subscriptions for select to authenticated
  using (user_id = (select auth.uid()) and not coalesce(((select auth.jwt()) ->> 'is_anonymous')::boolean, false));

drop policy if exists push_subscriptions_insert on public.push_subscriptions;
create policy push_subscriptions_insert on public.push_subscriptions for insert to authenticated
  with check (user_id = (select auth.uid()) and not coalesce(((select auth.jwt()) ->> 'is_anonymous')::boolean, false));

drop policy if exists push_subscriptions_update on public.push_subscriptions;
create policy push_subscriptions_update on public.push_subscriptions for update to authenticated
  using (user_id = (select auth.uid()))
  with check (user_id = (select auth.uid()));

drop policy if exists push_subscriptions_delete on public.push_subscriptions;
create policy push_subscriptions_delete on public.push_subscriptions for delete to authenticated
  using (user_id = (select auth.uid()));


-- ---------------------------------------------------------------------
-- 4. REALTIME (il viewer si aggiorna da solo)
-- Riferimento: viewer subscribe() ascolta help_events, photos, letters.
-- ---------------------------------------------------------------------
do $$
declare
  t text;
begin
  foreach t in array array['help_events', 'photos', 'letters'] loop
    if not exists (select 1 from pg_publication_tables
                    where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t) then
      execute format('alter publication supabase_realtime add table public.%I', t);
    end if;
  end loop;
end $$;


-- ---------------------------------------------------------------------
-- 5. STORAGE: bucket privato "photos"
-- Riferimenti: storage.from("photos") in entrambi i siti.
-- Percorso dei file: <pairing_id>/<local_id>.jpg (sito di lei: path = pid + "/" + id + ".jpg").
-- Operazioni usate: upload (anche con upsert), remove, list(pid), createSignedUrl(s).
-- Se hai già creato il bucket dal pannello, la riga seguente non fa nulla.
-- ---------------------------------------------------------------------
insert into storage.buckets (id, name, public)
values ('photos', 'photos', false)
on conflict (id) do nothing;

drop policy if exists photos_storage_select on storage.objects;
create policy photos_storage_select on storage.objects for select to authenticated
  using (bucket_id = 'photos' and exists (
    select 1 from public.pairing p
     where p.id::text = (storage.foldername(name))[1]
       and (p.viewer_id = (select auth.uid()) or p.her_id = (select auth.uid()))));

drop policy if exists photos_storage_insert on storage.objects;
create policy photos_storage_insert on storage.objects for insert to authenticated
  with check (bucket_id = 'photos' and exists (
    select 1 from public.pairing p
     where p.id::text = (storage.foldername(name))[1]
       and (p.viewer_id = (select auth.uid()) or p.her_id = (select auth.uid()))));

drop policy if exists photos_storage_update on storage.objects;  -- serve per upload con upsert:true (sito di lei)
create policy photos_storage_update on storage.objects for update to authenticated
  using (bucket_id = 'photos' and exists (
    select 1 from public.pairing p
     where p.id::text = (storage.foldername(name))[1]
       and (p.viewer_id = (select auth.uid()) or p.her_id = (select auth.uid()))))
  with check (bucket_id = 'photos' and exists (
    select 1 from public.pairing p
     where p.id::text = (storage.foldername(name))[1]
       and (p.viewer_id = (select auth.uid()) or p.her_id = (select auth.uid()))));

drop policy if exists photos_storage_delete on storage.objects;
create policy photos_storage_delete on storage.objects for delete to authenticated
  using (bucket_id = 'photos' and exists (
    select 1 from public.pairing p
     where p.id::text = (storage.foldername(name))[1]
       and (p.viewer_id = (select auth.uid()) or p.her_id = (select auth.uid()))));


-- =====================================================================
-- RIEPILOGO: cosa è dedotto e cosa va provato
-- - Dedotto dal codice: le 5 tabelle richieste, le colonne usate da insert/upsert/select/update,
--   i vincoli (unique pairing_id+local_id, id evento unico per l'errore 23505), le 4 RPC con i loro
--   parametri e risposte, il bucket "photos" con percorso <pairing_id>/<file>, il realtime sulle 3 tabelle.
-- - Scelte mie (marcate DA VERIFICARE): nome della colonna her_id, valore 'her' di author, durata del
--   codice (24 ore), soglia dei tentativi (10/ora), tabelle di servizio push_slots e claim_attempts.
-- - Da testare: (1) l'abbinamento di lei con il codice; (2) una foto aggiunta da lei che compare da lui;
--   (3) una foto aggiunta da lui che compare da lei; (4) il tasto aiuto con notifica; (5) «Disattiva e cancella».
-- - Nota: lui può aggiungere foto e lettere solo dopo che l'abbinamento ha già almeno una riga
--   (il viewer legge pairing_id da help_events, photos o letters).
-- =====================================================================
