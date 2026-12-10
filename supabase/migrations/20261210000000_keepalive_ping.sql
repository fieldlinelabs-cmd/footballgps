-- Supabase無料プランの自動休止を防ぐためのキープアライブ用（2026-12-10）。
-- これまでは GitHub Actions から匿名キーで player_nicknames を1行読むだけだったが、
-- 11/19〜12/7 に毎日 HTTP 200 で成功していたにもかかわらず「7日間アクティビティなし」として休止された。
-- 読み取りだけではアクティビティと数えられないとみて、実際にデータベースへ書き込む形に変える。
--
-- 1行だけのテーブルの時刻を更新する関数を用意し、ワークフローから毎日呼ぶ。
-- 関数は引数を取らず、この1行の時刻しか書き換えられないので、匿名キーから呼べても害はない。

create table if not exists public.keepalive (
  id smallint primary key default 1 check (id = 1),
  pinged_at timestamptz not null default now(),
  ping_count bigint not null default 0
);

-- 直接の読み書きはさせない（ポリシーなし = anon/authenticated からは触れない）
alter table public.keepalive enable row level security;

insert into public.keepalive (id) values (1) on conflict (id) do nothing;

create or replace function public.keepalive_ping()
returns timestamptz
language sql
security definer
set search_path = public
as $$
  update public.keepalive
     set pinged_at = now(),
         ping_count = ping_count + 1
   where id = 1
  returning pinged_at;
$$;

revoke all on function public.keepalive_ping() from public;
grant execute on function public.keepalive_ping() to anon;
