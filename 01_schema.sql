-- ONZE D'OR : à coller dans Supabase > SQL Editor > Run

create table if not exists profiles(
  id uuid primary key references auth.users on delete cascade,
  pseudo text unique not null,
  coins int not null default 500,
  xp int not null default 0,
  pack_anchor timestamptz not null default (now() - interval '30 minutes'), -- 3 packs offerts au départ
  created_at timestamptz not null default now());

create table if not exists players(
  id serial primary key, name text, club text, nation text, pos text, ovr int, rarity text,
  pac int, sho int, pas int, dri int, def int, phy int, photo text, unique(name, rarity));

create table if not exists cards(
  id bigserial primary key,
  user_id uuid not null references profiles on delete cascade,
  player_id int not null references players,
  acquired timestamptz not null default now());
create index if not exists cards_user on cards(user_id);

create table if not exists pack_log(
  id bigserial primary key, user_id uuid references profiles on delete cascade,
  kind text, at timestamptz default now(), player_ids int[]);

-- Sécurité : lecture seule depuis le navigateur, toute écriture passe par les fonctions plus bas
alter table profiles enable row level security;
alter table players enable row level security;
alter table cards enable row level security;
alter table pack_log enable row level security;
create policy "profils lisibles" on profiles for select to authenticated using (true);
create policy "joueurs lisibles" on players for select to authenticated using (true);
create policy "mes cartes" on cards for select to authenticated using (user_id = auth.uid());
create policy "mon historique" on pack_log for select to authenticated using (user_id = auth.uid());

-- Création automatique du profil à l'inscription
create or replace function handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into profiles(id, pseudo)
  values (new.id, coalesce(new.raw_user_meta_data->>'pseudo', 'joueur' || substr(new.id::text, 1, 6)));
  return new;
end $$;
drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function handle_new_user();

-- Infos du joueur connecté (le temps est calculé par le serveur)
create or replace function me_info() returns json
language plpgsql security definer set search_path = public as $$
declare p profiles; n int; cnt int;
begin
  select * into p from profiles where id = auth.uid();
  if not found then raise exception 'Non connecté'; end if;
  n := least(5, floor(extract(epoch from (now() - p.pack_anchor)) / 600));
  select count(*) into cnt from cards where user_id = p.id;
  return json_build_object('pseudo', p.pseudo, 'coins', p.coins, 'xp', p.xp,
    'level', 1 + floor(sqrt(p.xp / 50.0)), 'cards', cnt, 'packs_available', n, 'pack_cap', 5,
    'next_pack_in', case when n >= 5 then 0
      else greatest(0, ceil(extract(epoch from (p.pack_anchor + (n + 1) * interval '10 minutes' - now())))) end);
end $$;

-- Pack gratuit : 1 toutes les 10 min, cumulables jusqu'à 5, vérifié côté serveur
create or replace function claim_free_pack() returns json
language plpgsql security definer set search_path = public as $$
declare p profiles; n int; i int; r float; rar text; pid int; rec players;
        arr jsonb := '[]'; ids int[] := '{}';
begin
  select * into p from profiles where id = auth.uid() for update;
  if not found then raise exception 'Non connecté'; end if;
  n := least(5, floor(extract(epoch from (now() - p.pack_anchor)) / 600));
  if n < 1 then raise exception 'Pack pas encore prêt'; end if;
  for i in 1..3 loop
    r := random() * 100;
    if i = 1 and r < 68 then r := random() * 100; end if; -- 1re carte un peu meilleure
    rar := case when r < 68 then 'common' when r < 90 then 'rare' when r < 97 then 'epic'
                when r < 99 then 'totw' when r < 99.7 then 'icon' else 'legend' end;
    select id into pid from players where rarity = rar order by random() limit 1;
    if pid is null then select id into pid from players order by random() limit 1; end if;
    insert into cards(user_id, player_id) values (p.id, pid);
    select * into rec from players where id = pid;
    arr := arr || to_jsonb(rec); ids := ids || pid;
  end loop;
  update profiles set
    pack_anchor = case when n >= 5 then now() - interval '40 minutes' else pack_anchor + interval '10 minutes' end,
    xp = xp + 20, coins = coins + 25 where id = p.id;
  insert into pack_log(user_id, kind, player_ids) values (p.id, 'free', ids);
  return json_build_object('cards', arr, 'me', me_info());
end $$;

revoke execute on function me_info(), claim_free_pack() from public, anon;
grant execute on function me_info(), claim_free_pack() to authenticated;
