-- ============================================================
-- ميدان: التحديث التاسع (schema_v9)
-- بعد schema_v8.sql: الصق هذا الملف كاملاً في SQL Editor واضغط Run. آمن لإعادة التشغيل.
--   1) لا تتبّع للموقع أثناء الدوام، وتوقف الموقع لا يُحسب استراحة.
--   2) موقع الموظف عند طلب الإجازة.
--   3) مستودع العهد (العدة الدائمة مع الموظف) + ربط ما يُسلَّم من المستودع بورشة محددة.
-- ============================================================

-- ---------- 1. الموقع ----------
-- «آخر ظهور» فقط. المعاملات باقية حتى لا تتعطل التطبيقات القديمة، لكن أي موقع ترسله يُتجاهل.
create or replace function public.touch_presence(
  p_lat double precision default null, p_lng double precision default null, p_acc int default null,
  p_src text default null, p_trail jsonb default null, p_offs jsonb default null
) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if not public.is_active() then return; end if;
  insert into public.presence (user_id, last_seen) values (auth.uid(), now())
  on conflict (user_id) do update set last_seen = now();
end $$;

-- التطبيقات القديمة تستدعيها عند توقف الموقع: لم تعد تفتح أي استراحة
create or replace function public.loc_state(
  p_on boolean, p_since timestamptz default null,
  p_lat double precision default null, p_lng double precision default null, p_acc int default null
) returns text
language sql security definer set search_path = '' as $$ select 'none'::text $$;

create or replace function public.loc_sweep() returns int
language sql security definer set search_path = '' as $$ select 0 $$;

-- أي استراحة «موقع متوقف» ما زالت مفتوحة الآن تُلغى، فيستمر الدوام محتسباً.
-- (الاستراحات القديمة المنتهية لا تتغير حتى لا تتبدل ساعات فترات سابقة.)
delete from public.breaks where kind = 'loc_off' and end_at is null;

-- مسح آخر المواقع المحفوظة من نظام التتبع السابق
update public.presence set lat = null, lng = null, acc = null, loc_src = null, loc_at = null
 where lat is not null or loc_at is not null;

-- ---------- 2. موقع طلب الإجازة ----------
alter table public.leaves
  add column if not exists req_lat double precision,
  add column if not exists req_lng double precision,
  add column if not exists req_acc int;

-- ---------- 3. مستودع العهد ----------
-- kind: material مادة | tool عدة ورشة | perm عهدة دائمة
do $$
declare c record;
begin
  for c in select conname from pg_constraint
            where conrelid = 'public.custody'::regclass and contype = 'c'
              and pg_get_constraintdef(oid) ilike '%material%' loop
    execute format('alter table public.custody drop constraint %I', c.conname);
  end loop;
  alter table public.custody add constraint custody_kind_chk check (kind in ('tool', 'material', 'perm'));
end $$;

-- الورشة (المهمة) التي سُلّم العنصر من أجلها
alter table public.custody add column if not exists task_id uuid references public.tasks (id) on delete set null;

-- الورشة تُزال إذا انتقل العنصر لشخص آخر أو صار عهدة دائمة
create or replace function public.custody_task_guard() returns trigger
language plpgsql set search_path = '' as $$
begin
  if new.kind = 'perm' or new.holder_id is null
     or (tg_op = 'UPDATE' and new.holder_id is distinct from old.holder_id) then
    new.task_id := null;
  end if;
  return new;
end $$;
drop trigger if exists custody_task_guard_trg on public.custody;
create trigger custody_task_guard_trg before insert or update on public.custody
  for each row execute function public.custody_task_guard();

create or replace function public.custody_save(
  p_id uuid, p_scope text, p_kind text, p_name text, p_qty numeric, p_unit text, p_holder uuid, p_note text
) returns uuid
language plpgsql security definer set search_path = '' as $$
declare rid uuid;
begin
  if not (public.is_active() and public.is_manager()) then raise exception 'غير مصرّح'; end if;
  if p_scope not in ('personal', 'workshop') or p_kind not in ('tool', 'material', 'perm') then raise exception 'بيانات غير صحيحة'; end if;
  if p_scope = 'personal' and p_holder is null then raise exception 'اختر الموظف صاحب العهدة'; end if;
  if p_holder is not null and not exists (select 1 from public.profiles where id = p_holder and active) then
    raise exception 'الموظف غير موجود أو معطّل';
  end if;
  if p_id is null then
    insert into public.custody (scope, kind, name, qty, unit, holder_id, note)
    values (p_scope, p_kind, btrim(p_name), coalesce(p_qty, 1), coalesce(btrim(p_unit), ''), p_holder, coalesce(btrim(p_note), ''))
    returning id into rid;
  else
    update public.custody set kind = p_kind, name = btrim(p_name), qty = coalesce(p_qty, qty), unit = coalesce(btrim(p_unit), ''),
           holder_id = p_holder, note = coalesce(btrim(p_note), ''), updated_at = now()
     where id = p_id returning id into rid;
    if rid is null then raise exception 'العنصر غير موجود'; end if;
  end if;
  return rid;
end $$;

-- التسليم من المستودع مع ورشة اختيارية
drop function if exists public.warehouse_issue_batch(uuid, jsonb);
create or replace function public.warehouse_issue_batch(
  p_holder uuid, p_items jsonb, p_task uuid default null
) returns int
language plpgsql security definer set search_path = '' as $$
declare
  item jsonb; v_id uuid; v_qty numeric; v_task uuid; w public.custody; pid uuid; cnt int := 0;
begin
  if not (public.is_active() and public.is_manager()) then raise exception 'غير مصرّح'; end if;
  if not exists (select 1 from public.profiles
                  where id = p_holder and active and role::text not in ('owner', 'admin')) then
    raise exception 'الموظف غير موجود أو معطّل';
  end if;
  if p_task is not null and not exists (select 1 from public.tasks where id = p_task) then
    raise exception 'المهمة غير موجودة';
  end if;
  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'اختر عنصراً واحداً على الأقل';
  end if;

  for item in select * from jsonb_array_elements(p_items) loop
    v_id := (item ->> 'id')::uuid;
    v_qty := (item ->> 'qty')::numeric;
    select * into w from public.custody
     where id = v_id and scope = 'workshop' and holder_id is null for update;
    if not found then raise exception 'أحد العناصر المحددة غير موجود في المستودع'; end if;
    if v_qty is null or v_qty <= 0 then raise exception 'الكمية للصنف (%) يجب أن تكون أكبر من صفر', w.name; end if;
    if v_qty > w.qty then raise exception 'الكمية المطلوبة من (%) أكبر من المتوفر (%)', w.name, w.qty; end if;

    v_task := case when w.kind = 'perm' then null else p_task end;
    pid := null;
    select id into pid from public.custody
     where scope = 'personal' and holder_id = p_holder
       and kind = w.kind and name = w.name and unit = w.unit
       and task_id is not distinct from v_task
     limit 1 for update;
    if pid is null then
      insert into public.custody (scope, kind, name, qty, unit, holder_id, note, task_id)
      values ('personal', w.kind, w.name, v_qty, w.unit, p_holder, w.note, v_task);
    else
      update public.custody set qty = qty + v_qty, updated_at = now() where id = pid;
    end if;
    update public.custody set qty = qty - v_qty, updated_at = now() where id = v_id;
    insert into public.custody_log (custody_id, name, action, from_holder, to_holder, qty, by_user)
    values (v_id, w.name, 'issue', null, p_holder, v_qty, auth.uid());
    cnt := cnt + 1;
  end loop;
  return cnt;
end $$;
revoke all on function public.warehouse_issue_batch(uuid, jsonb, uuid) from public, anon;
grant execute on function public.warehouse_issue_batch(uuid, jsonb, uuid) to authenticated;

-- 3. إرجاع أو تسجيل استهلاك مجموعة عناصر من عهدة موظف
-- p_items: [{"id": "uuid", "qty": 2, "mode": "return" | "consume"}, ...]
create or replace function public.warehouse_return_batch(
  p_items jsonb
) returns int
language plpgsql security definer set search_path = '' as $$
declare
  item jsonb;
  v_id uuid;
  v_qty numeric;
  v_mode text;
  c public.custody;
  wid uuid;
  cnt int := 0;
begin
  if not (public.is_active() and public.is_manager()) then
    raise exception 'غير مصرّح';
  end if;

  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'اختر عنصراً واحداً على الأقل';
  end if;

  for item in select * from jsonb_array_elements(p_items) loop
    v_id := (item ->> 'id')::uuid;
    v_qty := coalesce((item ->> 'qty')::numeric, 0);
    v_mode := coalesce(nullif(item ->> 'mode', ''), 'return');

    if v_mode not in ('return', 'consume') then
      raise exception 'نوع العملية غير صالح';
    end if;

    select * into c from public.custody
     where id = v_id and scope = 'personal'
     for update;

    if not found then
      raise exception 'أحد عناصر العهدة غير موجود';
    end if;

    if v_mode = 'consume' and c.kind = 'perm' then
      raise exception 'العهدة الدائمة (%) لا تُسجَّل استهلاكاً', c.name;
    end if;

    if v_qty <= 0 then v_qty := c.qty; end if;
    if v_qty > c.qty then
      raise exception 'الكمية المحددة لـ (%) أكبر من عهدة الموظف (%)', c.name, c.qty;
    end if;

    if v_mode = 'return' then
      select id into wid from public.custody
       where scope = 'workshop' and holder_id is null
         and kind = c.kind and name = c.name and unit = c.unit
       limit 1 for update;

      if wid is null then
        insert into public.custody (scope, kind, name, qty, unit, holder_id, note)
        values ('workshop', c.kind, c.name, v_qty, c.unit, null, c.note);
      else
        update public.custody set qty = qty + v_qty, updated_at = now() where id = wid;
      end if;
    end if;

    if v_qty = c.qty then
      delete from public.custody where id = v_id;
    else
      update public.custody set qty = qty - v_qty, updated_at = now() where id = v_id;
    end if;

    insert into public.custody_log (custody_id, name, action, from_holder, to_holder, qty, by_user)
    values (v_id, c.name, v_mode, c.holder_id, null, v_qty, auth.uid());

    cnt := cnt + 1;
  end loop;

  return cnt;
end $$;

-- 4. استيراد عناصر إلى المستودع أو عهدة موظف من ملف (CSV / Excel)
-- p_rows: [{"kind": "material"|"tool", "name": "...", "qty": 10, "unit": "متر", "note": "..."}, ...]
create or replace function public.warehouse_import_batch(
  p_rows jsonb,
  p_scope text default 'workshop',
  p_holder uuid default null
) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  r jsonb;
  v_kind text;
  v_name text;
  v_qty numeric;
  v_unit text;
  v_note text;
  tid uuid;
  added_cnt int := 0;
  updated_cnt int := 0;
begin
  if not (public.is_active() and public.is_manager()) then
    raise exception 'غير مصرّح';
  end if;

  if p_scope not in ('workshop', 'personal') then
    raise exception 'نطاق غير صحيح';
  end if;

  if p_scope = 'personal' and (p_holder is null or not exists (
    select 1 from public.profiles where id = p_holder and active and role::text not in ('owner', 'admin')
  )) then
    raise exception 'اختر الموظف صاحب العهدة';
  end if;

  if jsonb_typeof(p_rows) <> 'array' or jsonb_array_length(p_rows) = 0 then
    raise exception 'الملف فارغ أو غير صالح';
  end if;

  for r in select * from jsonb_array_elements(p_rows) loop
    v_kind := lower(btrim(coalesce(r ->> 'kind', 'material')));
    if v_kind in ('مواد', 'مادة', 'material', 'materials') then
      v_kind := 'material';
    elsif v_kind in ('عدة', 'عده', 'أدوات', 'tool', 'tools') then
      v_kind := 'tool';
    elsif v_kind in ('عهدة', 'عهده', 'عهد', 'perm') then
      v_kind := 'perm';
    else
      raise exception 'نوع غير معروف للصنف (%): استخدم مادة أو عدة أو عهدة', coalesce(r ->> 'name', '');
    end if;

    v_name := left(btrim(coalesce(r ->> 'name', '')), 120);
    if v_name = '' then continue; end if;

    v_qty := coalesce((r ->> 'qty')::numeric, 0);
    if v_qty < 0 then
      raise exception 'الكمية لا يمكن أن تكون سالبة للصنف (%)', v_name;
    end if;

    v_unit := left(btrim(coalesce(r ->> 'unit', '')), 20);
    v_note := left(btrim(coalesce(r ->> 'note', '')), 300);

    select id into tid from public.custody
     where scope = p_scope
       and holder_id is not distinct from (case when p_scope = 'personal' then p_holder else null end)
       and kind = v_kind
       and lower(btrim(name)) = lower(v_name)
       and unit = v_unit
       and task_id is null
     limit 1 for update;

    if tid is null then
      insert into public.custody (scope, kind, name, qty, unit, holder_id, note)
      values (p_scope, v_kind, v_name, v_qty, v_unit, case when p_scope = 'personal' then p_holder else null end, v_note)
      returning id into tid;
      added_cnt := added_cnt + 1;
    else
      update public.custody
         set qty = qty + v_qty,
             note = case when v_note <> '' then v_note else note end,
             updated_at = now()
       where id = tid;
      updated_cnt := updated_cnt + 1;
    end if;

    if v_qty > 0 then
      insert into public.custody_log (custody_id, name, action, to_holder, qty, by_user)
      values (tid, v_name, 'import', case when p_scope = 'personal' then p_holder else null end, v_qty, auth.uid());
    end if;
  end loop;

  return jsonb_build_object('added', added_cnt, 'updated', updated_cnt);
end $$;
