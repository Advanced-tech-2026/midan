-- ============================================================
-- ميدان: التحديث الثامن (schema_v8)
-- بعد schema_v7.sql: دعم الإجازة الساعية وإجازة الدوام الكامل في جدول الإجازات
-- ============================================================

alter table public.leaves
  add column if not exists leave_kind text not null default 'days'
    check (leave_kind in ('days', 'hourly', 'shift')),
  add column if not exists from_time text,
  add column if not exists to_time text;
