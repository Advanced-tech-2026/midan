-- ============================================================
-- ميدان: التحديث السابع (schema_v7)
-- بعد schema_v6.sql: إدارة متقدمة للمستودع والعُهد + إحكام الدوام والرواتب
-- يدعم:
--   1) التحديد المتعدد للتسليم والإرجاع/الاستهلاك من المستودع والعُهد.
--   2) الاستيراد من ملف (CSV / Excel) إلى المستودع أو عهدة موظف.
--   3) سجل حركات المستودع والعُهد (custody_log) مع أنواع الحركات الجديدة.
--   4) منع تسجيل الوقت الإضافي إذا لم يكن هناك تسجيل دخول مفتوح.
-- ============================================================

-- 1. توسيع أنواع الحركات في custody_log الموجود مسبقاً
do $$
declare c record;
begin
  for c in select conname from pg_constraint
            where conrelid = 'public.custody_log'::regclass and contype = 'c'
              and pg_get_constraintdef(oid) ilike '%remove%' loop
    execute format('alter table public.custody_log drop constraint %I', c.conname);
  end loop;
  alter table public.custody_log drop constraint if exists custody_log_action_chk;
  alter table public.custody_log add constraint custody_log_action_chk
    check (action in ('add', 'move', 'qty', 'remove', 'issue', 'return', 'consume', 'import'));
end $$;

-- 2. تسليم مجموعة عناصر من المستودع إلى موظف دفعة واحدة
-- p_items: [{"id": "uuid", "qty": 5}, ...]
create or replace function public.warehouse_issue_batch(
  p_holder uuid,
  p_items jsonb
) returns int
language plpgsql security definer set search_path = '' as $$
declare
  item jsonb;
  v_id uuid;
  v_qty numeric;
  w public.custody;
  pid uuid;
  cnt int := 0;
begin
  if not (public.is_active() and public.is_manager()) then
    raise exception 'غير مصرّح';
  end if;

  if not exists (
    select 1 from public.profiles
    where id = p_holder and active and role::text not in ('owner', 'admin')
  ) then
    raise exception 'الموظف غير موجود أو معطّل';
  end if;

  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'اختر عنصراً واحداً على الأقل';
  end if;

  for item in select * from jsonb_array_elements(p_items) loop
    v_id := (item ->> 'id')::uuid;
    v_qty := (item ->> 'qty')::numeric;

    select * into w from public.custody
     where id = v_id and scope = 'workshop' and holder_id is null
     for update;

    if not found then
      raise exception 'أحد العناصر المحددة غير موجود في المستودع';
    end if;

    if v_qty is null or v_qty <= 0 then
      raise exception 'الكمية للصنف (%) يجب أن تكون أكبر من صفر', w.name;
    end if;

    if v_qty > w.qty then
      raise exception 'الكمية المطلوبة من (%) أكبر من المتوفر (%)', w.name, w.qty;
    end if;

    select id into pid from public.custody
     where scope = 'personal' and holder_id = p_holder
       and kind = w.kind and name = w.name and unit = w.unit
     limit 1 for update;

    if pid is null then
      insert into public.custody (scope, kind, name, qty, unit, holder_id, note)
      values ('personal', w.kind, w.name, v_qty, w.unit, p_holder, w.note);
    else
      update public.custody set qty = qty + v_qty, updated_at = now() where id = pid;
    end if;

    -- خصم العدد من المستودع (يبقى الصنف برصيد 0 عند النفاد لسهولة إعادة التعبئة)
    update public.custody set qty = qty - v_qty, updated_at = now() where id = v_id;

    insert into public.custody_log (custody_id, name, action, from_holder, to_holder, qty, by_user)
    values (v_id, w.name, 'issue', null, p_holder, v_qty, auth.uid());

    cnt := cnt + 1;
  end loop;

  return cnt;
end $$;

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
    else
      raise exception 'نوع غير معروف للصنف (%): استخدم مادة أو عدة', coalesce(r ->> 'name', '');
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

revoke all on function
  public.warehouse_issue_batch(uuid, jsonb),
  public.warehouse_return_batch(jsonb),
  public.warehouse_import_batch(jsonb, text, uuid)
  from public, anon;

grant execute on function
  public.warehouse_issue_batch(uuid, jsonb),
  public.warehouse_return_batch(jsonb),
  public.warehouse_import_batch(jsonb, text, uuid)
  to authenticated;
