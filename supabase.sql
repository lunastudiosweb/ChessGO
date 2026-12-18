-- ChessGO database setup for Supabase
-- Paste this entire file into Supabase Dashboard -> SQL Editor -> New query.
-- Safe to run once on a fresh project. Do not put the service_role key in the website.

create extension if not exists pgcrypto;

-- ------------------------------------------------------------
-- Player profiles
-- ------------------------------------------------------------
create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  username text not null unique check (char_length(username) between 3 and 20),
  rating integer not null default 1200 check (rating >= 0),
  wins integer not null default 0 check (wins >= 0),
  losses integer not null default 0 check (losses >= 0),
  draws integer not null default 0 check (draws >= 0),
  games_played integer not null default 0 check (games_played >= 0),
  created_at timestamptz not null default now()
);

create index if not exists profiles_leaderboard_idx
  on public.profiles (rating desc, wins desc);

create or replace function public.handle_new_chessgo_user()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_username text;
begin
  v_username := lower(regexp_replace(coalesce(new.raw_user_meta_data ->> 'username', ''), '[^a-z0-9_]', '', 'g'));
  v_username := left(v_username, 16);

  if char_length(v_username) < 3 then
    v_username := 'player_' || left(new.id::text, 8);
  end if;

  if exists (select 1 from public.profiles p where p.username = v_username) then
    v_username := left(v_username, 11) || '_' || left(new.id::text, 4);
  end if;

  insert into public.profiles (id, username)
  values (new.id, v_username)
  on conflict (id) do nothing;

  return new;
end;
$$;

drop trigger if exists on_auth_user_created_chessgo on auth.users;
create trigger on_auth_user_created_chessgo
after insert on auth.users
for each row execute procedure public.handle_new_chessgo_user();

-- ------------------------------------------------------------
-- Matchmaking queue and games
-- ------------------------------------------------------------
create table if not exists public.matchmaking_queue (
  user_id uuid primary key references public.profiles(id) on delete cascade,
  mode text not null check (mode in ('casual', 'ranked')),
  time_control text not null check (time_control in ('1+0', '3+0', '5+0', '10+0', '15+10')),
  rating_snapshot integer not null default 1200,
  joined_at timestamptz not null default now()
);

create index if not exists matchmaking_pool_idx
  on public.matchmaking_queue (mode, time_control, joined_at);

create table if not exists public.games (
  id uuid primary key default gen_random_uuid(),
  white_player uuid not null references public.profiles(id),
  black_player uuid not null references public.profiles(id),
  mode text not null check (mode in ('casual', 'ranked')),
  time_control text not null check (time_control in ('1+0', '3+0', '5+0', '10+0', '15+10')),
  status text not null default 'active' check (status in ('active', 'completed', 'abandoned')),
  result text check (result in ('white_win', 'black_win', 'draw')),
  initial_fen text not null default 'rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1',
  current_fen text not null default 'rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1',
  moves jsonb not null default '[]'::jsonb check (jsonb_typeof(moves) = 'array'),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  finished_at timestamptz,
  constraint games_different_players check (white_player <> black_player),
  constraint completed_game_has_result check (status <> 'completed' or result is not null)
);

create index if not exists games_white_player_idx on public.games (white_player, created_at desc);
create index if not exists games_black_player_idx on public.games (black_player, created_at desc);

-- Pair the joining player with the oldest available opponent in the same pool.
-- A transaction-level advisory lock prevents two join requests from taking the same opponent.
create or replace function public.join_matchmaking(p_mode text, p_time_control text)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_user uuid := auth.uid();
  v_rating integer;
  v_opponent uuid;
  v_game_id uuid;
  v_active_game uuid;
  v_color text;
begin
  if v_user is null then
    raise exception 'You must be signed in to find a match.';
  end if;

  if p_mode not in ('casual', 'ranked') then
    raise exception 'Invalid matchmaking mode.';
  end if;

  if p_time_control not in ('1+0', '3+0', '5+0', '10+0', '15+10') then
    raise exception 'Invalid time control.';
  end if;

  perform pg_advisory_xact_lock(hashtext(p_mode), hashtext(p_time_control));

  select rating into v_rating
  from public.profiles
  where id = v_user;

  if v_rating is null then
    raise exception 'Your player profile is not ready yet. Please sign out and back in.';
  end if;

  -- Return an existing active game instead of placing a player into a second match.
  select g.id, case when g.white_player = v_user then 'w' else 'b' end
    into v_active_game, v_color
  from public.games g
  where g.status = 'active'
    and (g.white_player = v_user or g.black_player = v_user)
  order by g.created_at desc
  limit 1;

  if v_active_game is not null then
    delete from public.matchmaking_queue where user_id = v_user;
    return jsonb_build_object('status', 'matched', 'game_id', v_active_game, 'color', v_color);
  end if;

  -- Discard abandoned queue entries and keep each player in one queue at a time.
  delete from public.matchmaking_queue where joined_at < now() - interval '2 minutes';
  delete from public.matchmaking_queue where user_id = v_user;

  select q.user_id into v_opponent
  from public.matchmaking_queue q
  where q.mode = p_mode
    and q.time_control = p_time_control
    and q.user_id <> v_user
  order by
    case when p_mode = 'ranked' then abs(q.rating_snapshot - v_rating) else 0 end,
    q.joined_at asc
  limit 1
  for update skip locked;

  if v_opponent is null then
    insert into public.matchmaking_queue (user_id, mode, time_control, rating_snapshot)
    values (v_user, p_mode, p_time_control, v_rating)
    on conflict (user_id) do update
      set mode = excluded.mode,
          time_control = excluded.time_control,
          rating_snapshot = excluded.rating_snapshot,
          joined_at = now();

    return jsonb_build_object('status', 'waiting');
  end if;

  delete from public.matchmaking_queue where user_id = v_opponent;

  if random() < 0.5 then
    insert into public.games (white_player, black_player, mode, time_control)
    values (v_user, v_opponent, p_mode, p_time_control)
    returning id into v_game_id;
    v_color := 'w';
  else
    insert into public.games (white_player, black_player, mode, time_control)
    values (v_opponent, v_user, p_mode, p_time_control)
    returning id into v_game_id;
    v_color := 'b';
  end if;

  return jsonb_build_object('status', 'matched', 'game_id', v_game_id, 'color', v_color);
end;
$$;

create or replace function public.leave_matchmaking()
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  if auth.uid() is null then
    raise exception 'You must be signed in.';
  end if;
  delete from public.matchmaking_queue where user_id = auth.uid();
end;
$$;

-- Update player records once when a game changes from active to completed.
-- Ranked games use a simple Elo calculation (K = 32); casual games do not change rating.
create or replace function public.apply_chessgo_game_result()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_white_rating integer;
  v_black_rating integer;
  v_white_score double precision;
  v_white_expected double precision;
  v_black_expected double precision;
  v_white_new integer;
  v_black_new integer;
begin
  if new.status = 'completed' and old.status <> 'completed' then
    select rating into v_white_rating from public.profiles where id = new.white_player for update;
    select rating into v_black_rating from public.profiles where id = new.black_player for update;

    if new.result = 'white_win' then
      v_white_score := 1.0;
    elsif new.result = 'black_win' then
      v_white_score := 0.0;
    else
      v_white_score := 0.5;
    end if;

    v_white_expected := 1.0 / (1.0 + power(10.0, (v_black_rating - v_white_rating)::double precision / 400.0));
    v_black_expected := 1.0 - v_white_expected;
    v_white_new := v_white_rating;
    v_black_new := v_black_rating;

    if new.mode = 'ranked' then
      v_white_new := greatest(0, round(v_white_rating + 32.0 * (v_white_score - v_white_expected))::integer);
      v_black_new := greatest(0, round(v_black_rating + 32.0 * ((1.0 - v_white_score) - v_black_expected))::integer);
    end if;

    update public.profiles
    set rating = v_white_new,
        wins = wins + case when new.result = 'white_win' then 1 else 0 end,
        losses = losses + case when new.result = 'black_win' then 1 else 0 end,
        draws = draws + case when new.result = 'draw' then 1 else 0 end,
        games_played = games_played + 1
    where id = new.white_player;

    update public.profiles
    set rating = v_black_new,
        wins = wins + case when new.result = 'black_win' then 1 else 0 end,
        losses = losses + case when new.result = 'white_win' then 1 else 0 end,
        draws = draws + case when new.result = 'draw' then 1 else 0 end,
        games_played = games_played + 1
    where id = new.black_player;
  end if;

  return new;
end;
$$;

drop trigger if exists on_chessgo_game_completed on public.games;
create trigger on_chessgo_game_completed
after update of status on public.games
for each row execute procedure public.apply_chessgo_game_result();

-- ------------------------------------------------------------
-- Row Level Security and permissions
-- ------------------------------------------------------------
alter table public.profiles enable row level security;
alter table public.matchmaking_queue enable row level security;
alter table public.games enable row level security;

drop policy if exists "Profiles are visible to everyone" on public.profiles;
create policy "Profiles are visible to everyone"
  on public.profiles for select
  using (true);

drop policy if exists "Players can read their own games" on public.games;
create policy "Players can read their own games"
  on public.games for select to authenticated
  using (auth.uid() = white_player or auth.uid() = black_player);

-- Queue changes happen only through the SECURITY DEFINER RPCs.
revoke all on public.matchmaking_queue from anon, authenticated;
revoke insert, update, delete on public.games from anon, authenticated;
revoke insert, update, delete on public.profiles from anon, authenticated;
grant select on public.profiles to anon, authenticated;
grant select on public.games to authenticated;
grant execute on function public.join_matchmaking(text, text) to authenticated;
grant execute on function public.leave_matchmaking() to authenticated;

-- Enable realtime notifications for newly matched games and incoming moves.
do $$
begin
  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime'
      and schemaname = 'public'
      and tablename = 'games'
  ) then
    alter publication supabase_realtime add table public.games;
  end if;
end;
$$;
