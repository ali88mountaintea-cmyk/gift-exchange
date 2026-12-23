-- 當天活動改成「猜謎底」：許願的人填完整禮物名稱（謎底），大家看注音打字猜。
-- 謎底只有本人（my_state.wish.answer）看得到；公布答案後才會出現在 get_state。

alter table public.cards add column if not exists answer text;
alter table public.guesses add column if not exists answer text;
alter table public.guesses add column if not exists judged boolean; -- 許願本人手動判定，優先於自動比對
alter table public.guesses alter column ini drop not null;

-- 比對前先統一：全形轉半形、忽略大小寫、空白和標點
create or replace function public._norm(t text) returns text
language sql immutable set search_path to 'public' as $$
  select regexp_replace(lower(normalize(coalesce(t,''), NFKC)), '[[:space:][:punct:]、。，．・「」『』（）！？：；～—…]', '', 'g') $$;

create or replace function public._hit(g public.guesses, c public.cards) returns boolean
language sql immutable set search_path to 'public' as $$
  select coalesce(g.judged, public._norm(g.answer) <> '' and public._norm(g.answer) = public._norm(c.answer)) $$;

revoke all on function public._norm(text) from public, anon, authenticated;
revoke all on function public._hit(public.guesses, public.cards) from public, anon, authenticated;

create or replace function public._card_json(c cards) returns json
language sql stable set search_path to 'public' as $$
  select case when c.claimed then
    json_build_object('no', c.no, 'len', cardinality(c.ini), 'hint', c.hint, 'open', true, 'ini', c.ini, 'answer', c.answer,
      'owner', (select nick from public.people where id = c.owner),
      'results', coalesce((select json_agg(json_build_object('id', p.id, 'nick', p.nick, 'answer', g.answer, 'pts', public._hit(g, c)::int) order by public._hit(g, c) desc, p.created_at)
                  from public.guesses g join public.people p on p.id = g.person_id where g.card_id = c.id), '[]'))
  else
    json_build_object('no', c.no, 'len', cardinality(c.ini), 'hint', c.hint, 'open', false, 'ini', c.ini,
      'guessN', (select count(*) from public.guesses g where g.card_id = c.id))
  end
$$;

create or replace function public.get_state(p_event text) returns json
language plpgsql security definer set search_path to 'public', 'extensions' as $$
declare e public.events; res json;
begin
  select * into e from public.events where id = p_event;
  if e.id is null then raise exception 'NO_EVENT'; end if;
  select json_build_object(
    'event', json_build_object('id', e.id, 'title', e.title, 'date', e.date_text, 'budget', e.budget, 'note', e.note, 'phase', e.phase),
    'people', coalesce((select json_agg(json_build_object('nick', p.nick, 'wished', p.wished, 'drawn', p.drawn, 'play', p.play, 'food', p.food,
        'answered', exists(select 1 from public.cards c where c.owner = p.id and c.answer is not null)) order by p.created_at) from public.people p where p.event_id = e.id), '[]'),
    'avg', (select (round(avg(budget)/10.0)*10)::int from public.people where event_id = e.id and play is not false and budget is not null),
    'avgN', (select count(*) from public.people where event_id = e.id and play is not false and budget is not null),
    'cards', (select count(*) from public.cards where event_id = e.id),
    'numbered', (select count(*) from public.cards where event_id = e.id and no is not null),
    'cur', (select public._card_json(c) from public.cards c where c.id = e.cur_card),
    'revealed', coalesce((select json_agg(public._card_json(c) order by array_position(e.reveal_seq, c.id) desc) from public.cards c where c.id = any(e.reveal_seq) and c.id is distinct from e.cur_card), '[]'),
    'left', (select count(*) from public.cards where event_id = e.id and no is not null and not (id = any(e.reveal_seq))),
    'scores', coalesce((select json_agg(json_build_object('nick', s.nick, 'pts', s.pts) order by s.pts desc, s.ct) from (
        select p.nick, p.created_at ct, sum(public._hit(g, c)::int)::int pts
        from public.guesses g join public.cards c on c.id = g.card_id and c.claimed join public.people p on p.id = g.person_id
        where c.event_id = e.id group by p.id, p.nick, p.created_at) s), '[]')
  ) into res;
  return res;
end $$;

create or replace function public.my_state(p_token text) returns json
language plpgsql security definer set search_path to 'public', 'extensions' as $$
declare me public.people; mine public.cards; tgt public.cards; cur public.cards;
begin
  me := public._me(p_token);
  select * into mine from public.cards where owner = me.id;
  if me.drawn then select * into tgt from public.cards where giver = me.id; end if;
  select c.* into cur from public.events e join public.cards c on c.id = e.cur_card where e.id = me.event_id;
  return json_build_object('event', me.event_id, 'nick', me.nick, 'drawn', me.drawn, 'play', me.play, 'budget', me.budget, 'food', me.food,
    'wish', case when mine.id is not null then json_build_object('ini', mine.ini, 'hint', mine.hint, 'answer', mine.answer, 'opened', mine.claimed) end,
    'inDraw', exists(select 1 from public.cards where giver = me.id),
    'isCur', cur.id is not null and cur.id = mine.id,
    'isGiver', cur.id is not null and cur.giver = me.id,
    'myAnswer', (select g.answer from public.guesses g where g.card_id = cur.id and g.person_id = me.id),
    -- 買禮物的人看不到謎底
    'target', case when tgt.id is not null then json_build_object('no', tgt.no, 'ini', tgt.ini, 'hint', tgt.hint,
       'owner', (select nick from public.people where id = tgt.owner)) end);
end $$;

-- 改了注音，舊謎底就作廢
create or replace function public.save_wish(p_token text, p_ini text[], p_hint text) returns json
language plpgsql security definer set search_path to 'public', 'extensions' as $$
declare me public.people; ok text := 'ㄅㄆㄇㄈㄉㄊㄋㄌㄍㄎㄏㄐㄑㄒㄓㄔㄕㄖㄗㄘㄙㄧㄨㄩㄚㄛㄜㄝㄞㄟㄠㄡㄢㄣㄤㄥㄦ'; c text;
begin
  me := public._me(p_token);
  if (select phase from public.events where id = me.event_id) <> 'wish' then raise exception 'LOCKED'; end if;
  if me.play is false then raise exception 'NOT_PLAYING'; end if;
  if p_ini is null or cardinality(p_ini) < 1 or cardinality(p_ini) > 200 then raise exception 'BAD_INI'; end if;
  foreach c in array p_ini loop
    if char_length(c) <> 1 or position(c in ok) = 0 then raise exception 'BAD_INI'; end if;
  end loop;
  insert into public.cards(event_id, owner, ini, hint) values (me.event_id, me.id, p_ini, left(trim(coalesce(p_hint,'')),60))
  on conflict (owner) do update set ini = excluded.ini, hint = excluded.hint, updated_at = now(),
    answer = case when public.cards.ini = excluded.ini then public.cards.answer end;
  update public.people set wished = true, play = true where id = me.id;
  return public.my_state(p_token);
end $$;

-- 任何階段都能填或改謎底，直到這份禮物公布答案
create or replace function public.save_answer(p_token text, p_answer text) returns json
language plpgsql security definer set search_path to 'public', 'extensions' as $$
declare me public.people; a text := btrim(coalesce(p_answer,'')); done boolean;
begin
  me := public._me(p_token);
  if public._norm(a) = '' then raise exception 'NO_ANSWER'; end if;
  if char_length(a) > 40 then raise exception 'ANSWER_LONG'; end if;
  select claimed into done from public.cards where owner = me.id for update;
  if done is null then raise exception 'NO_WISH'; end if;
  if done then raise exception 'ALREADY_OPEN'; end if;
  update public.cards set answer = a where owner = me.id;
  return public.my_state(p_token);
end $$;

create or replace function public.submit_answer(p_token text, p_no integer, p_answer text) returns json
language plpgsql security definer set search_path to 'public', 'extensions' as $$
declare me public.people; e public.events; c public.cards; a text := btrim(coalesce(p_answer,''));
begin
  me := public._me(p_token);
  select * into e from public.events where id = me.event_id;
  if e.phase <> 'reveal' then raise exception 'NOT_REVEAL'; end if;
  select * into c from public.cards where id = e.cur_card for update;
  if c.id is null or c.no is distinct from p_no then raise exception 'NO_CUR'; end if;
  if c.claimed then raise exception 'ALREADY_OPEN'; end if;
  if c.owner = me.id or c.giver = me.id then raise exception 'NO_GUESS_OWN'; end if;
  if public._norm(a) = '' then raise exception 'NO_ANSWER'; end if;
  if char_length(a) > 40 then raise exception 'ANSWER_LONG'; end if;
  insert into public.guesses(card_id, person_id, answer) values (c.id, me.id, a)
  on conflict (card_id, person_id) do update set answer = excluded.answer, judged = null, updated_at = now();
  return public.my_state(p_token);
end $$;

-- 公布後，許願本人可以把意思相同的答案算對（或取消）
create or replace function public.judge_answer(p_token text, p_no integer, p_person uuid, p_ok boolean) returns json
language plpgsql security definer set search_path to 'public', 'extensions' as $$
declare me public.people;
begin
  me := public._me(p_token);
  update public.guesses g set judged = p_ok from public.cards c, public.events e
   where e.id = me.event_id and e.phase = 'reveal' and c.id = e.cur_card and c.no = p_no and c.owner = me.id and c.claimed
     and g.card_id = c.id and g.person_id = p_person;
  if not found then raise exception 'NOT_JUDGE'; end if;
  return public.get_state(me.event_id);
end $$;

revoke all on function public.save_answer(text, text), public.submit_answer(text, integer, text), public.judge_answer(text, integer, uuid, boolean) from public;
grant execute on function public.save_answer(text, text), public.submit_answer(text, integer, text), public.judge_answer(text, integer, uuid, boolean) to anon, authenticated, service_role;

-- 舊的猜聲母不再使用
drop function if exists public.submit_guess(text, text[]);
