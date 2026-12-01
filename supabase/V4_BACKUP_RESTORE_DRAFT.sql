-- VIVOLT business backup v4: owner-only counter export and atomic counter restore.
-- Draft only. Do not apply to Production until independently tested.
CREATE OR REPLACE FUNCTION public.export_operation_counters(p_business_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_rows jsonb;
BEGIN
  IF auth.uid() IS NULL OR NOT EXISTS (
    SELECT 1
    FROM public.business_members m
    WHERE m.business_id=p_business_id
      AND m.user_id=auth.uid()
      AND m.active=true
      AND m.role='owner'
  ) THEN
    RAISE EXCEPTION 'تصدير عدادات العمليات متاح لمالك النشاط فقط';
  END IF;

  SELECT COALESCE(
    jsonb_agg(jsonb_build_object(
      'business_id',c.business_id,
      'operation_type',c.operation_type,
      'last_number',c.last_number::text,
      'updated_at',c.updated_at
    ) ORDER BY c.operation_type),
    '[]'::jsonb
  )
  INTO v_rows
  FROM public.operation_counters c
  WHERE c.business_id=p_business_id;

  RETURN v_rows;
END;
$function$;

REVOKE ALL ON FUNCTION public.export_operation_counters(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.export_operation_counters(uuid) FROM anon;
GRANT EXECUTE ON FUNCTION public.export_operation_counters(uuid) TO authenticated;


CREATE OR REPLACE FUNCTION public.restore_business_backup(p_business_id uuid, p_backup jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  tbl text;
  row_count bigint;
  v_rows jsonb;
  v_backup_version text;
  required_tables text[] := array[
    'products','parties','purchase_invoices','purchase_items',
    'purchase_invoice_cost_snapshots','sales_invoices','sales_items',
    'sales_returns','sales_return_items','purchase_returns','purchase_return_items',
    'payments','customer_credit_ledger','stock_movements',
    'stock_adjustment_cost_snapshots','treasury_transfers','cash_transactions','expenses',
    'business_settings','audit_log'
  ];
begin
  if auth.uid() is null then
    raise exception 'يجب تسجيل الدخول لاستعادة النسخة الاحتياطية';
  end if;

  if not exists (
    select 1 from public.business_members
    where business_id=p_business_id and user_id=auth.uid()
      and active=true and role='owner'
  ) then
    raise exception 'استعادة النسخة الاحتياطية متاحة لمالك النشاط فقط';
  end if;

  if jsonb_typeof(p_backup) is distinct from 'object'
     or p_backup->>'business_id' is distinct from p_business_id::text
     or jsonb_typeof(p_backup->'tables') is distinct from 'object' then
    raise exception 'ملف النسخة الاحتياطية غير صالح أو تابع لنشاط آخر';
  end if;
  v_backup_version:=p_backup->>'format_version';
  if v_backup_version not in ('alnesr-business-backup-v2','alnesr-business-backup-v3','alnesr-business-backup-v4') then
    raise exception 'إصدار النسخة الاحتياطية غير مدعوم';
  end if;
  if v_backup_version='alnesr-business-backup-v2' then
    -- Older backups predate these tables; preserve compatibility but restore them as empty.
    p_backup:=jsonb_set(p_backup,'{tables,purchase_returns}','[]'::jsonb,true);
    p_backup:=jsonb_set(p_backup,'{tables,purchase_return_items}','[]'::jsonb,true);
    p_backup:=jsonb_set(p_backup,'{tables,customer_credit_ledger}','[]'::jsonb,true);
    p_backup:=jsonb_set(p_backup,'{tables,treasury_transfers}','[]'::jsonb,true);
  end if;

  if v_backup_version='alnesr-business-backup-v4' then
    if jsonb_typeof(p_backup->'tables'->'operation_counters') is distinct from 'array' then
      raise exception 'نسخة v4 لا تحتوي عدادات العمليات بصيغة صحيحة';
    end if;
    if exists (
      select 1
      from jsonb_array_elements(p_backup->'tables'->'operation_counters') as c(value)
      where c.value->>'business_id' is distinct from p_business_id::text
         or c.value->>'operation_type' not in (
           'purchase_invoice','sales_invoice','sales_return','purchase_return',
           'party','payment','cash_transaction','expense','treasury_transfer','stock_movement'
         )
         or jsonb_typeof(c.value->'last_number') not in ('number','string')
         or not coalesce(c.value->>'last_number' ~ '^(0|[1-9][0-9]*)

  -- Use the same per-business lock as reset_business_data.
  perform pg_advisory_xact_lock(hashtextextended(p_business_id::text,0));

  -- Block new rows that reference this business while the empty-state check and restore run.
  perform 1 from public.businesses where id=p_business_id for update;
  if not found then
    raise exception 'النشاط المطلوب غير موجود';
  end if;

  foreach tbl in array required_tables loop
    if tbl='audit_log' and p_backup->'tables'->tbl is null then
      continue;
    end if;
    if jsonb_typeof(p_backup->'tables'->tbl) is distinct from 'array' then
      raise exception 'ملف النسخة الاحتياطية ناقص بيانات الجدول %',tbl;
    end if;
    if exists (
      select 1 from jsonb_array_elements(p_backup->'tables'->tbl) as rows(value)
      where value->>'business_id' is distinct from p_business_id::text
    ) then
      raise exception 'النسخة تحتوي سجلات لا تخص هذا النشاط في الجدول %',tbl;
    end if;

    if tbl='audit_log' then
      select count(*) into row_count from public.audit_log
      where business_id=p_business_id and action<>'business_data_reset';
    else
      execute format('select count(*) from public.%I where business_id=$1',tbl)
        into row_count using p_business_id;
    end if;
    if row_count>0 then
      raise exception 'لا يمكن الاستعادة فوق بيانات موجودة. الجدول % يحتوي بالفعل على سجلات.',tbl;
    end if;
  end loop;

  -- Validate polymorphic and snapshot references that do not have composite FKs.
  if exists (
    select 1
    from jsonb_array_elements(p_backup->'tables'->'purchase_invoice_cost_snapshots') s(value)
    where not exists (
      select 1 from jsonb_array_elements(p_backup->'tables'->'purchase_invoices') i(value)
      where i.value->>'id'=s.value->>'invoice_id'
        and i.value->>'business_id'=p_business_id::text
    ) or not exists (
      select 1 from jsonb_array_elements(p_backup->'tables'->'products') p(value)
      where p.value->>'id'=s.value->>'product_id'
        and p.value->>'business_id'=p_business_id::text
    )
  ) then
    raise exception 'لقطات تكلفة المشتريات تحتوي مراجع خارج النشاط أو غير موجودة';
  end if;

  if exists (
    select 1
    from jsonb_array_elements(p_backup->'tables'->'stock_adjustment_cost_snapshots') s(value)
    where not exists (
      select 1 from jsonb_array_elements(p_backup->'tables'->'stock_movements') m(value)
      where m.value->>'id'=s.value->>'movement_id'
        and m.value->>'business_id'=p_business_id::text
    ) or not exists (
      select 1 from jsonb_array_elements(p_backup->'tables'->'products') p(value)
      where p.value->>'id'=s.value->>'product_id'
        and p.value->>'business_id'=p_business_id::text
    )
  ) then
    raise exception 'لقطات تكلفة تسويات المخزون تحتوي مراجع خارج النشاط أو غير موجودة';
  end if;

  if exists (
    select 1 from jsonb_array_elements(p_backup->'tables'->'purchase_return_items') ri(value)
    where not exists (select 1 from jsonb_array_elements(p_backup->'tables'->'purchase_returns') r(value) where r.value->>'id'=ri.value->>'return_id')
       or not exists (select 1 from jsonb_array_elements(p_backup->'tables'->'purchase_items') i(value) where i.value->>'id'=ri.value->>'purchase_item_id')
       or not exists (select 1 from jsonb_array_elements(p_backup->'tables'->'products') p(value) where p.value->>'id'=ri.value->>'product_id')
  ) then
    raise exception 'بنود مرتجعات المشتريات تحتوي مراجع غير موجودة في النسخة';
  end if;

  if exists (
    select 1 from jsonb_array_elements(p_backup->'tables'->'payments') p(value)
    where nullif(p.value->>'purchase_return_id','') is not null
      and not exists (select 1 from jsonb_array_elements(p_backup->'tables'->'purchase_returns') r(value) where r.value->>'id'=p.value->>'purchase_return_id')
  ) then
    raise exception 'إحدى الدفعات مرتبطة بمرتجع مشتريات غير موجود في النسخة';
  end if;

  if exists (
    select 1 from jsonb_array_elements(p_backup->'tables'->'payments') p(value)
    where nullif(p.value->>'invoice_id','') is not null
      and not exists (
        select 1 from jsonb_array_elements(p_backup->'tables'->'sales_invoices') s(value)
        where s.value->>'id'=p.value->>'invoice_id'
      )
      and not exists (
        select 1 from jsonb_array_elements(p_backup->'tables'->'purchase_invoices') b(value)
        where b.value->>'id'=p.value->>'invoice_id'
      )
  ) then
    raise exception 'إحدى الدفعات مرتبطة بفاتورة غير موجودة في النسخة';
  end if;

  if exists (
    select 1 from jsonb_array_elements(p_backup->'tables'->'cash_transactions') c(value)
    where nullif(c.value->>'invoice_id','') is not null
      and not exists (
        select 1 from jsonb_array_elements(p_backup->'tables'->'sales_invoices') s(value)
        where s.value->>'id'=c.value->>'invoice_id'
      )
      and not exists (
        select 1 from jsonb_array_elements(p_backup->'tables'->'purchase_invoices') b(value)
        where b.value->>'id'=c.value->>'invoice_id'
      )
  ) then
    raise exception 'إحدى حركات الخزنة مرتبطة بفاتورة غير موجودة في النسخة';
  end if;

  if exists (
    select 1 from jsonb_array_elements(p_backup->'tables'->'cash_transactions') c(value)
    where nullif(c.value->>'payment_id','') is not null
      and not exists (
        select 1 from jsonb_array_elements(p_backup->'tables'->'payments') p(value)
        where p.value->>'id'=c.value->>'payment_id'
          and p.value->>'business_id'=p_business_id::text
      )
  ) then
    raise exception 'إحدى حركات الخزنة مرتبطة بدفعة غير موجودة في النسخة';
  end if;

  if exists (
    select 1 from jsonb_array_elements(p_backup->'tables'->'cash_transactions') c(value)
    where nullif(c.value->>'purchase_return_id','') is not null
      and not exists (select 1 from jsonb_array_elements(p_backup->'tables'->'purchase_returns') r(value) where r.value->>'id'=c.value->>'purchase_return_id')
  ) then
    raise exception 'إحدى حركات الخزنة مرتبطة بمرتجع مشتريات غير موجود في النسخة';
  end if;

  if exists (
    select 1 from jsonb_array_elements(p_backup->'tables'->'cash_transactions') c(value)
    where nullif(c.value->>'treasury_transfer_id','') is not null
      and not exists (select 1 from jsonb_array_elements(p_backup->'tables'->'treasury_transfers') t(value) where t.value->>'id'=c.value->>'treasury_transfer_id')
  ) then
    raise exception 'إحدى حركات الخزنة مرتبطة بتحويل غير موجود في النسخة';
  end if;

  if exists (
    select 1 from jsonb_array_elements(p_backup->'tables'->'customer_credit_ledger') c(value)
    where (nullif(c.value->>'source_return_id','') is not null and not exists (select 1 from jsonb_array_elements(p_backup->'tables'->'sales_returns') r(value) where r.value->>'id'=c.value->>'source_return_id'))
       or (nullif(c.value->>'invoice_id','') is not null and not exists (select 1 from jsonb_array_elements(p_backup->'tables'->'sales_invoices') i(value) where i.value->>'id'=c.value->>'invoice_id'))
       or (nullif(c.value->>'payment_id','') is not null and not exists (select 1 from jsonb_array_elements(p_backup->'tables'->'payments') p(value) where p.value->>'id'=c.value->>'payment_id'))
       or (nullif(c.value->>'reversal_of_id','') is not null and not exists (select 1 from jsonb_array_elements(p_backup->'tables'->'customer_credit_ledger') original(value) where original.value->>'id'=c.value->>'reversal_of_id'))
  ) then
    raise exception 'سجل الرصيد الدائن يحتوي مراجع غير موجودة في النسخة';
  end if;

  if exists (
    select 1 from jsonb_array_elements(p_backup->'tables'->'expenses') e(value)
    where nullif(e.value->>'cash_transaction_id','') is not null
      and not exists (
        select 1 from jsonb_array_elements(p_backup->'tables'->'cash_transactions') c(value)
        where c.value->>'id'=e.value->>'cash_transaction_id'
          and c.value->>'business_id'=p_business_id::text
      )
  ) then
    raise exception 'إحدى المصروفات مرتبطة بحركة خزنة غير موجودة في النسخة';
  end if;

  if exists (
    select 1 from jsonb_array_elements(p_backup->'tables'->'products') p(value)
    where nullif(p.value->>'image_path','') is not null
      and (
        left(p.value->>'image_path',length(p_business_id::text)+1)<>p_business_id::text||'/'
        or not exists (
          select 1 from storage.objects o
          where o.bucket_id='product-images' and o.name=p.value->>'image_path'
        )
      )
  ) then
    raise exception 'صورة أحد المنتجات غير موجودة في التخزين الخاص أو لا تخص هذا النشاط';
  end if;

  -- Parent tables first; any error rolls the whole restore back.
  foreach tbl in array required_tables loop
    if tbl='audit_log' then
      if p_backup->'tables'->tbl is null then continue; end if;
      if jsonb_array_length(p_backup->'tables'->tbl)>0 then
        insert into public.audit_log
        select * from jsonb_populate_recordset(null::public.audit_log,p_backup->'tables'->tbl)
        on conflict (id) do nothing;
      end if;
    elsif tbl='expenses' then
      select coalesce(jsonb_agg(value || jsonb_build_object(
        'status',coalesce(nullif(value->>'status',''),'posted')
      )),'[]'::jsonb) into v_rows
      from jsonb_array_elements(p_backup->'tables'->tbl) as x(value);
      if jsonb_array_length(v_rows)>0 then
        insert into public.expenses
        select * from jsonb_populate_recordset(null::public.expenses,v_rows);
      end if;
    elsif tbl='treasury_transfers' then
      select coalesce(jsonb_agg(value),'[]'::jsonb) into v_rows
      from jsonb_array_elements(p_backup->'tables'->tbl) as x(value)
      where nullif(value->>'reversal_of_transfer_id','') is null;
      if jsonb_array_length(v_rows)>0 then
        insert into public.treasury_transfers
        select * from jsonb_populate_recordset(null::public.treasury_transfers,v_rows);
      end if;
      select coalesce(jsonb_agg(value),'[]'::jsonb) into v_rows
      from jsonb_array_elements(p_backup->'tables'->tbl) as x(value)
      where nullif(value->>'reversal_of_transfer_id','') is not null;
      if jsonb_array_length(v_rows)>0 then
        insert into public.treasury_transfers
        select * from jsonb_populate_recordset(null::public.treasury_transfers,v_rows);
      end if;
    elsif tbl='customer_credit_ledger' then
      select coalesce(jsonb_agg(value),'[]'::jsonb) into v_rows
      from jsonb_array_elements(p_backup->'tables'->tbl) as x(value)
      where nullif(value->>'reversal_of_id','') is null;
      if jsonb_array_length(v_rows)>0 then
        insert into public.customer_credit_ledger
        select * from jsonb_populate_recordset(null::public.customer_credit_ledger,v_rows);
      end if;
      select coalesce(jsonb_agg(value),'[]'::jsonb) into v_rows
      from jsonb_array_elements(p_backup->'tables'->tbl) as x(value)
      where nullif(value->>'reversal_of_id','') is not null;
      if jsonb_array_length(v_rows)>0 then
        insert into public.customer_credit_ledger
        select * from jsonb_populate_recordset(null::public.customer_credit_ledger,v_rows);
      end if;
    elsif tbl='payments' then
      select coalesce(jsonb_agg(value || jsonb_build_object('posted_at',
        coalesce(nullif(value->>'posted_at',''),value->>'created_at'))),'[]'::jsonb) into v_rows
      from jsonb_array_elements(p_backup->'tables'->tbl) as x(value)
      where nullif(value->>'reversal_of_payment_id','') is null;
      if jsonb_array_length(v_rows)>0 then
        insert into public.payments
        select * from jsonb_populate_recordset(null::public.payments,v_rows);
      end if;
      select coalesce(jsonb_agg(value || jsonb_build_object('posted_at',
        coalesce(nullif(value->>'posted_at',''),value->>'created_at'))),'[]'::jsonb) into v_rows
      from jsonb_array_elements(p_backup->'tables'->tbl) as x(value)
      where nullif(value->>'reversal_of_payment_id','') is not null;
      if jsonb_array_length(v_rows)>0 then
        insert into public.payments
        select * from jsonb_populate_recordset(null::public.payments,v_rows);
      end if;
    elsif tbl='sales_returns' then
      select coalesce(jsonb_agg(value || jsonb_build_object('posted_at',
        coalesce(nullif(value->>'posted_at',''),value->>'created_at'))),'[]'::jsonb) into v_rows
      from jsonb_array_elements(p_backup->'tables'->tbl) as x(value);
      if jsonb_array_length(v_rows)>0 then
        insert into public.sales_returns
        select * from jsonb_populate_recordset(null::public.sales_returns,v_rows);
      end if;
    elsif tbl='stock_movements' then
      select coalesce(jsonb_agg(value || jsonb_build_object('posted_at',
        coalesce(nullif(value->>'posted_at',''),value->>'created_at'))),'[]'::jsonb) into v_rows
      from jsonb_array_elements(p_backup->'tables'->tbl) as x(value)
      where nullif(value->>'reversal_of_movement_id','') is null;
      if jsonb_array_length(v_rows)>0 then
        insert into public.stock_movements
        select * from jsonb_populate_recordset(null::public.stock_movements,v_rows);
      end if;
      select coalesce(jsonb_agg(value || jsonb_build_object('posted_at',
        coalesce(nullif(value->>'posted_at',''),value->>'created_at'))),'[]'::jsonb) into v_rows
      from jsonb_array_elements(p_backup->'tables'->tbl) as x(value)
      where nullif(value->>'reversal_of_movement_id','') is not null;
      if jsonb_array_length(v_rows)>0 then
        insert into public.stock_movements
        select * from jsonb_populate_recordset(null::public.stock_movements,v_rows);
      end if;
    elsif tbl='cash_transactions' then
      select coalesce(jsonb_agg(value),'[]'::jsonb) into v_rows
      from jsonb_array_elements(p_backup->'tables'->tbl) as x(value)
      where nullif(value->>'reversal_of_transaction_id','') is null;
      if jsonb_array_length(v_rows)>0 then
        insert into public.cash_transactions
        select * from jsonb_populate_recordset(null::public.cash_transactions,v_rows);
      end if;
      select coalesce(jsonb_agg(value),'[]'::jsonb) into v_rows
      from jsonb_array_elements(p_backup->'tables'->tbl) as x(value)
      where nullif(value->>'reversal_of_transaction_id','') is not null;
      if jsonb_array_length(v_rows)>0 then
        insert into public.cash_transactions
        select * from jsonb_populate_recordset(null::public.cash_transactions,v_rows);
      end if;
    elsif jsonb_array_length(p_backup->'tables'->tbl)>0 then
      execute format(
        'insert into public.%I select * from jsonb_populate_recordset(null::public.%I,$1)',
        tbl,tbl
      ) using p_backup->'tables'->tbl;
    end if;
  end loop;

  if v_backup_version='alnesr-business-backup-v4' then
    -- Serialize against next_operation_code for every supported counter type.
    for tbl in
      select x.operation_type
      from unnest(array[
        'purchase_invoice','sales_invoice','sales_return','purchase_return',
        'party','payment','cash_transaction','expense','treasury_transfer','stock_movement'
      ]::text[]) as x(operation_type)
      order by x.operation_type
    loop
      perform pg_advisory_xact_lock(hashtextextended(p_business_id::text||':'||tbl,0));
    end loop;

    insert into public.operation_counters(business_id,operation_type,last_number,updated_at)
    select
      (c.value->>'business_id')::uuid,
      c.value->>'operation_type',
      (c.value->>'last_number')::bigint,
      coalesce(nullif(c.value->>'updated_at','')::timestamptz,now())
    from jsonb_array_elements(p_backup->'tables'->'operation_counters') as c(value)
    on conflict (business_id,operation_type) do update
      set last_number=greatest(operation_counters.last_number,excluded.last_number),
          updated_at=greatest(operation_counters.updated_at,excluded.updated_at);
  end if;

  return jsonb_build_object('restored',true,'business_id',p_business_id,
    'tables',to_jsonb(required_tables) || case when v_backup_version='alnesr-business-backup-v4' then jsonb_build_array('operation_counters') else '[]'::jsonb end);
end;
$function$
,false)
         or length(c.value->>'last_number')>19
         or case when coalesce(c.value->>'last_number' ~ '^(0|[1-9][0-9]*)

  -- Use the same per-business lock as reset_business_data.
  perform pg_advisory_xact_lock(hashtextextended(p_business_id::text,0));

  -- Block new rows that reference this business while the empty-state check and restore run.
  perform 1 from public.businesses where id=p_business_id for update;
  if not found then
    raise exception 'النشاط المطلوب غير موجود';
  end if;

  foreach tbl in array required_tables loop
    if tbl='audit_log' and p_backup->'tables'->tbl is null then
      continue;
    end if;
    if jsonb_typeof(p_backup->'tables'->tbl) is distinct from 'array' then
      raise exception 'ملف النسخة الاحتياطية ناقص بيانات الجدول %',tbl;
    end if;
    if exists (
      select 1 from jsonb_array_elements(p_backup->'tables'->tbl) as rows(value)
      where value->>'business_id' is distinct from p_business_id::text
    ) then
      raise exception 'النسخة تحتوي سجلات لا تخص هذا النشاط في الجدول %',tbl;
    end if;

    if tbl='audit_log' then
      select count(*) into row_count from public.audit_log
      where business_id=p_business_id and action<>'business_data_reset';
    else
      execute format('select count(*) from public.%I where business_id=$1',tbl)
        into row_count using p_business_id;
    end if;
    if row_count>0 then
      raise exception 'لا يمكن الاستعادة فوق بيانات موجودة. الجدول % يحتوي بالفعل على سجلات.',tbl;
    end if;
  end loop;

  -- Validate polymorphic and snapshot references that do not have composite FKs.
  if exists (
    select 1
    from jsonb_array_elements(p_backup->'tables'->'purchase_invoice_cost_snapshots') s(value)
    where not exists (
      select 1 from jsonb_array_elements(p_backup->'tables'->'purchase_invoices') i(value)
      where i.value->>'id'=s.value->>'invoice_id'
        and i.value->>'business_id'=p_business_id::text
    ) or not exists (
      select 1 from jsonb_array_elements(p_backup->'tables'->'products') p(value)
      where p.value->>'id'=s.value->>'product_id'
        and p.value->>'business_id'=p_business_id::text
    )
  ) then
    raise exception 'لقطات تكلفة المشتريات تحتوي مراجع خارج النشاط أو غير موجودة';
  end if;

  if exists (
    select 1
    from jsonb_array_elements(p_backup->'tables'->'stock_adjustment_cost_snapshots') s(value)
    where not exists (
      select 1 from jsonb_array_elements(p_backup->'tables'->'stock_movements') m(value)
      where m.value->>'id'=s.value->>'movement_id'
        and m.value->>'business_id'=p_business_id::text
    ) or not exists (
      select 1 from jsonb_array_elements(p_backup->'tables'->'products') p(value)
      where p.value->>'id'=s.value->>'product_id'
        and p.value->>'business_id'=p_business_id::text
    )
  ) then
    raise exception 'لقطات تكلفة تسويات المخزون تحتوي مراجع خارج النشاط أو غير موجودة';
  end if;

  if exists (
    select 1 from jsonb_array_elements(p_backup->'tables'->'purchase_return_items') ri(value)
    where not exists (select 1 from jsonb_array_elements(p_backup->'tables'->'purchase_returns') r(value) where r.value->>'id'=ri.value->>'return_id')
       or not exists (select 1 from jsonb_array_elements(p_backup->'tables'->'purchase_items') i(value) where i.value->>'id'=ri.value->>'purchase_item_id')
       or not exists (select 1 from jsonb_array_elements(p_backup->'tables'->'products') p(value) where p.value->>'id'=ri.value->>'product_id')
  ) then
    raise exception 'بنود مرتجعات المشتريات تحتوي مراجع غير موجودة في النسخة';
  end if;

  if exists (
    select 1 from jsonb_array_elements(p_backup->'tables'->'payments') p(value)
    where nullif(p.value->>'purchase_return_id','') is not null
      and not exists (select 1 from jsonb_array_elements(p_backup->'tables'->'purchase_returns') r(value) where r.value->>'id'=p.value->>'purchase_return_id')
  ) then
    raise exception 'إحدى الدفعات مرتبطة بمرتجع مشتريات غير موجود في النسخة';
  end if;

  if exists (
    select 1 from jsonb_array_elements(p_backup->'tables'->'payments') p(value)
    where nullif(p.value->>'invoice_id','') is not null
      and not exists (
        select 1 from jsonb_array_elements(p_backup->'tables'->'sales_invoices') s(value)
        where s.value->>'id'=p.value->>'invoice_id'
      )
      and not exists (
        select 1 from jsonb_array_elements(p_backup->'tables'->'purchase_invoices') b(value)
        where b.value->>'id'=p.value->>'invoice_id'
      )
  ) then
    raise exception 'إحدى الدفعات مرتبطة بفاتورة غير موجودة في النسخة';
  end if;

  if exists (
    select 1 from jsonb_array_elements(p_backup->'tables'->'cash_transactions') c(value)
    where nullif(c.value->>'invoice_id','') is not null
      and not exists (
        select 1 from jsonb_array_elements(p_backup->'tables'->'sales_invoices') s(value)
        where s.value->>'id'=c.value->>'invoice_id'
      )
      and not exists (
        select 1 from jsonb_array_elements(p_backup->'tables'->'purchase_invoices') b(value)
        where b.value->>'id'=c.value->>'invoice_id'
      )
  ) then
    raise exception 'إحدى حركات الخزنة مرتبطة بفاتورة غير موجودة في النسخة';
  end if;

  if exists (
    select 1 from jsonb_array_elements(p_backup->'tables'->'cash_transactions') c(value)
    where nullif(c.value->>'payment_id','') is not null
      and not exists (
        select 1 from jsonb_array_elements(p_backup->'tables'->'payments') p(value)
        where p.value->>'id'=c.value->>'payment_id'
          and p.value->>'business_id'=p_business_id::text
      )
  ) then
    raise exception 'إحدى حركات الخزنة مرتبطة بدفعة غير موجودة في النسخة';
  end if;

  if exists (
    select 1 from jsonb_array_elements(p_backup->'tables'->'cash_transactions') c(value)
    where nullif(c.value->>'purchase_return_id','') is not null
      and not exists (select 1 from jsonb_array_elements(p_backup->'tables'->'purchase_returns') r(value) where r.value->>'id'=c.value->>'purchase_return_id')
  ) then
    raise exception 'إحدى حركات الخزنة مرتبطة بمرتجع مشتريات غير موجود في النسخة';
  end if;

  if exists (
    select 1 from jsonb_array_elements(p_backup->'tables'->'cash_transactions') c(value)
    where nullif(c.value->>'treasury_transfer_id','') is not null
      and not exists (select 1 from jsonb_array_elements(p_backup->'tables'->'treasury_transfers') t(value) where t.value->>'id'=c.value->>'treasury_transfer_id')
  ) then
    raise exception 'إحدى حركات الخزنة مرتبطة بتحويل غير موجود في النسخة';
  end if;

  if exists (
    select 1 from jsonb_array_elements(p_backup->'tables'->'customer_credit_ledger') c(value)
    where (nullif(c.value->>'source_return_id','') is not null and not exists (select 1 from jsonb_array_elements(p_backup->'tables'->'sales_returns') r(value) where r.value->>'id'=c.value->>'source_return_id'))
       or (nullif(c.value->>'invoice_id','') is not null and not exists (select 1 from jsonb_array_elements(p_backup->'tables'->'sales_invoices') i(value) where i.value->>'id'=c.value->>'invoice_id'))
       or (nullif(c.value->>'payment_id','') is not null and not exists (select 1 from jsonb_array_elements(p_backup->'tables'->'payments') p(value) where p.value->>'id'=c.value->>'payment_id'))
       or (nullif(c.value->>'reversal_of_id','') is not null and not exists (select 1 from jsonb_array_elements(p_backup->'tables'->'customer_credit_ledger') original(value) where original.value->>'id'=c.value->>'reversal_of_id'))
  ) then
    raise exception 'سجل الرصيد الدائن يحتوي مراجع غير موجودة في النسخة';
  end if;

  if exists (
    select 1 from jsonb_array_elements(p_backup->'tables'->'expenses') e(value)
    where nullif(e.value->>'cash_transaction_id','') is not null
      and not exists (
        select 1 from jsonb_array_elements(p_backup->'tables'->'cash_transactions') c(value)
        where c.value->>'id'=e.value->>'cash_transaction_id'
          and c.value->>'business_id'=p_business_id::text
      )
  ) then
    raise exception 'إحدى المصروفات مرتبطة بحركة خزنة غير موجودة في النسخة';
  end if;

  if exists (
    select 1 from jsonb_array_elements(p_backup->'tables'->'products') p(value)
    where nullif(p.value->>'image_path','') is not null
      and (
        left(p.value->>'image_path',length(p_business_id::text)+1)<>p_business_id::text||'/'
        or not exists (
          select 1 from storage.objects o
          where o.bucket_id='product-images' and o.name=p.value->>'image_path'
        )
      )
  ) then
    raise exception 'صورة أحد المنتجات غير موجودة في التخزين الخاص أو لا تخص هذا النشاط';
  end if;

  -- Parent tables first; any error rolls the whole restore back.
  foreach tbl in array required_tables loop
    if tbl='audit_log' then
      if p_backup->'tables'->tbl is null then continue; end if;
      if jsonb_array_length(p_backup->'tables'->tbl)>0 then
        insert into public.audit_log
        select * from jsonb_populate_recordset(null::public.audit_log,p_backup->'tables'->tbl)
        on conflict (id) do nothing;
      end if;
    elsif tbl='expenses' then
      select coalesce(jsonb_agg(value || jsonb_build_object(
        'status',coalesce(nullif(value->>'status',''),'posted')
      )),'[]'::jsonb) into v_rows
      from jsonb_array_elements(p_backup->'tables'->tbl) as x(value);
      if jsonb_array_length(v_rows)>0 then
        insert into public.expenses
        select * from jsonb_populate_recordset(null::public.expenses,v_rows);
      end if;
    elsif tbl='treasury_transfers' then
      select coalesce(jsonb_agg(value),'[]'::jsonb) into v_rows
      from jsonb_array_elements(p_backup->'tables'->tbl) as x(value)
      where nullif(value->>'reversal_of_transfer_id','') is null;
      if jsonb_array_length(v_rows)>0 then
        insert into public.treasury_transfers
        select * from jsonb_populate_recordset(null::public.treasury_transfers,v_rows);
      end if;
      select coalesce(jsonb_agg(value),'[]'::jsonb) into v_rows
      from jsonb_array_elements(p_backup->'tables'->tbl) as x(value)
      where nullif(value->>'reversal_of_transfer_id','') is not null;
      if jsonb_array_length(v_rows)>0 then
        insert into public.treasury_transfers
        select * from jsonb_populate_recordset(null::public.treasury_transfers,v_rows);
      end if;
    elsif tbl='customer_credit_ledger' then
      select coalesce(jsonb_agg(value),'[]'::jsonb) into v_rows
      from jsonb_array_elements(p_backup->'tables'->tbl) as x(value)
      where nullif(value->>'reversal_of_id','') is null;
      if jsonb_array_length(v_rows)>0 then
        insert into public.customer_credit_ledger
        select * from jsonb_populate_recordset(null::public.customer_credit_ledger,v_rows);
      end if;
      select coalesce(jsonb_agg(value),'[]'::jsonb) into v_rows
      from jsonb_array_elements(p_backup->'tables'->tbl) as x(value)
      where nullif(value->>'reversal_of_id','') is not null;
      if jsonb_array_length(v_rows)>0 then
        insert into public.customer_credit_ledger
        select * from jsonb_populate_recordset(null::public.customer_credit_ledger,v_rows);
      end if;
    elsif tbl='payments' then
      select coalesce(jsonb_agg(value || jsonb_build_object('posted_at',
        coalesce(nullif(value->>'posted_at',''),value->>'created_at'))),'[]'::jsonb) into v_rows
      from jsonb_array_elements(p_backup->'tables'->tbl) as x(value)
      where nullif(value->>'reversal_of_payment_id','') is null;
      if jsonb_array_length(v_rows)>0 then
        insert into public.payments
        select * from jsonb_populate_recordset(null::public.payments,v_rows);
      end if;
      select coalesce(jsonb_agg(value || jsonb_build_object('posted_at',
        coalesce(nullif(value->>'posted_at',''),value->>'created_at'))),'[]'::jsonb) into v_rows
      from jsonb_array_elements(p_backup->'tables'->tbl) as x(value)
      where nullif(value->>'reversal_of_payment_id','') is not null;
      if jsonb_array_length(v_rows)>0 then
        insert into public.payments
        select * from jsonb_populate_recordset(null::public.payments,v_rows);
      end if;
    elsif tbl='sales_returns' then
      select coalesce(jsonb_agg(value || jsonb_build_object('posted_at',
        coalesce(nullif(value->>'posted_at',''),value->>'created_at'))),'[]'::jsonb) into v_rows
      from jsonb_array_elements(p_backup->'tables'->tbl) as x(value);
      if jsonb_array_length(v_rows)>0 then
        insert into public.sales_returns
        select * from jsonb_populate_recordset(null::public.sales_returns,v_rows);
      end if;
    elsif tbl='stock_movements' then
      select coalesce(jsonb_agg(value || jsonb_build_object('posted_at',
        coalesce(nullif(value->>'posted_at',''),value->>'created_at'))),'[]'::jsonb) into v_rows
      from jsonb_array_elements(p_backup->'tables'->tbl) as x(value)
      where nullif(value->>'reversal_of_movement_id','') is null;
      if jsonb_array_length(v_rows)>0 then
        insert into public.stock_movements
        select * from jsonb_populate_recordset(null::public.stock_movements,v_rows);
      end if;
      select coalesce(jsonb_agg(value || jsonb_build_object('posted_at',
        coalesce(nullif(value->>'posted_at',''),value->>'created_at'))),'[]'::jsonb) into v_rows
      from jsonb_array_elements(p_backup->'tables'->tbl) as x(value)
      where nullif(value->>'reversal_of_movement_id','') is not null;
      if jsonb_array_length(v_rows)>0 then
        insert into public.stock_movements
        select * from jsonb_populate_recordset(null::public.stock_movements,v_rows);
      end if;
    elsif tbl='cash_transactions' then
      select coalesce(jsonb_agg(value),'[]'::jsonb) into v_rows
      from jsonb_array_elements(p_backup->'tables'->tbl) as x(value)
      where nullif(value->>'reversal_of_transaction_id','') is null;
      if jsonb_array_length(v_rows)>0 then
        insert into public.cash_transactions
        select * from jsonb_populate_recordset(null::public.cash_transactions,v_rows);
      end if;
      select coalesce(jsonb_agg(value),'[]'::jsonb) into v_rows
      from jsonb_array_elements(p_backup->'tables'->tbl) as x(value)
      where nullif(value->>'reversal_of_transaction_id','') is not null;
      if jsonb_array_length(v_rows)>0 then
        insert into public.cash_transactions
        select * from jsonb_populate_recordset(null::public.cash_transactions,v_rows);
      end if;
    elsif jsonb_array_length(p_backup->'tables'->tbl)>0 then
      execute format(
        'insert into public.%I select * from jsonb_populate_recordset(null::public.%I,$1)',
        tbl,tbl
      ) using p_backup->'tables'->tbl;
    end if;
  end loop;

  return jsonb_build_object('restored',true,'business_id',p_business_id,
    'tables',to_jsonb(required_tables));
end;
$function$
,false)
                 then (c.value->>'last_number')::numeric>9223372036854775807
                 else true end
    ) then
      raise exception 'عدادات العمليات تحتوي بيانات غير صالحة أو لا تخص هذا النشاط';
    end if;
    if exists (
      select 1 from jsonb_array_elements(p_backup->'tables'->'operation_counters') as c(value)
      group by c.value->>'operation_type' having count(*)>1
    ) then
      raise exception 'النسخة تحتوي عدادات مكررة لنوع العملية نفسه';
    end if;
  end if;

  -- Use the same per-business lock as reset_business_data.
  perform pg_advisory_xact_lock(hashtextextended(p_business_id::text,0));

  -- Block new rows that reference this business while the empty-state check and restore run.
  perform 1 from public.businesses where id=p_business_id for update;
  if not found then
    raise exception 'النشاط المطلوب غير موجود';
  end if;

  foreach tbl in array required_tables loop
    if tbl='audit_log' and p_backup->'tables'->tbl is null then
      continue;
    end if;
    if jsonb_typeof(p_backup->'tables'->tbl) is distinct from 'array' then
      raise exception 'ملف النسخة الاحتياطية ناقص بيانات الجدول %',tbl;
    end if;
    if exists (
      select 1 from jsonb_array_elements(p_backup->'tables'->tbl) as rows(value)
      where value->>'business_id' is distinct from p_business_id::text
    ) then
      raise exception 'النسخة تحتوي سجلات لا تخص هذا النشاط في الجدول %',tbl;
    end if;

    if tbl='audit_log' then
      select count(*) into row_count from public.audit_log
      where business_id=p_business_id and action<>'business_data_reset';
    else
      execute format('select count(*) from public.%I where business_id=$1',tbl)
        into row_count using p_business_id;
    end if;
    if row_count>0 then
      raise exception 'لا يمكن الاستعادة فوق بيانات موجودة. الجدول % يحتوي بالفعل على سجلات.',tbl;
    end if;
  end loop;

  -- Validate polymorphic and snapshot references that do not have composite FKs.
  if exists (
    select 1
    from jsonb_array_elements(p_backup->'tables'->'purchase_invoice_cost_snapshots') s(value)
    where not exists (
      select 1 from jsonb_array_elements(p_backup->'tables'->'purchase_invoices') i(value)
      where i.value->>'id'=s.value->>'invoice_id'
        and i.value->>'business_id'=p_business_id::text
    ) or not exists (
      select 1 from jsonb_array_elements(p_backup->'tables'->'products') p(value)
      where p.value->>'id'=s.value->>'product_id'
        and p.value->>'business_id'=p_business_id::text
    )
  ) then
    raise exception 'لقطات تكلفة المشتريات تحتوي مراجع خارج النشاط أو غير موجودة';
  end if;

  if exists (
    select 1
    from jsonb_array_elements(p_backup->'tables'->'stock_adjustment_cost_snapshots') s(value)
    where not exists (
      select 1 from jsonb_array_elements(p_backup->'tables'->'stock_movements') m(value)
      where m.value->>'id'=s.value->>'movement_id'
        and m.value->>'business_id'=p_business_id::text
    ) or not exists (
      select 1 from jsonb_array_elements(p_backup->'tables'->'products') p(value)
      where p.value->>'id'=s.value->>'product_id'
        and p.value->>'business_id'=p_business_id::text
    )
  ) then
    raise exception 'لقطات تكلفة تسويات المخزون تحتوي مراجع خارج النشاط أو غير موجودة';
  end if;

  if exists (
    select 1 from jsonb_array_elements(p_backup->'tables'->'purchase_return_items') ri(value)
    where not exists (select 1 from jsonb_array_elements(p_backup->'tables'->'purchase_returns') r(value) where r.value->>'id'=ri.value->>'return_id')
       or not exists (select 1 from jsonb_array_elements(p_backup->'tables'->'purchase_items') i(value) where i.value->>'id'=ri.value->>'purchase_item_id')
       or not exists (select 1 from jsonb_array_elements(p_backup->'tables'->'products') p(value) where p.value->>'id'=ri.value->>'product_id')
  ) then
    raise exception 'بنود مرتجعات المشتريات تحتوي مراجع غير موجودة في النسخة';
  end if;

  if exists (
    select 1 from jsonb_array_elements(p_backup->'tables'->'payments') p(value)
    where nullif(p.value->>'purchase_return_id','') is not null
      and not exists (select 1 from jsonb_array_elements(p_backup->'tables'->'purchase_returns') r(value) where r.value->>'id'=p.value->>'purchase_return_id')
  ) then
    raise exception 'إحدى الدفعات مرتبطة بمرتجع مشتريات غير موجود في النسخة';
  end if;

  if exists (
    select 1 from jsonb_array_elements(p_backup->'tables'->'payments') p(value)
    where nullif(p.value->>'invoice_id','') is not null
      and not exists (
        select 1 from jsonb_array_elements(p_backup->'tables'->'sales_invoices') s(value)
        where s.value->>'id'=p.value->>'invoice_id'
      )
      and not exists (
        select 1 from jsonb_array_elements(p_backup->'tables'->'purchase_invoices') b(value)
        where b.value->>'id'=p.value->>'invoice_id'
      )
  ) then
    raise exception 'إحدى الدفعات مرتبطة بفاتورة غير موجودة في النسخة';
  end if;

  if exists (
    select 1 from jsonb_array_elements(p_backup->'tables'->'cash_transactions') c(value)
    where nullif(c.value->>'invoice_id','') is not null
      and not exists (
        select 1 from jsonb_array_elements(p_backup->'tables'->'sales_invoices') s(value)
        where s.value->>'id'=c.value->>'invoice_id'
      )
      and not exists (
        select 1 from jsonb_array_elements(p_backup->'tables'->'purchase_invoices') b(value)
        where b.value->>'id'=c.value->>'invoice_id'
      )
  ) then
    raise exception 'إحدى حركات الخزنة مرتبطة بفاتورة غير موجودة في النسخة';
  end if;

  if exists (
    select 1 from jsonb_array_elements(p_backup->'tables'->'cash_transactions') c(value)
    where nullif(c.value->>'payment_id','') is not null
      and not exists (
        select 1 from jsonb_array_elements(p_backup->'tables'->'payments') p(value)
        where p.value->>'id'=c.value->>'payment_id'
          and p.value->>'business_id'=p_business_id::text
      )
  ) then
    raise exception 'إحدى حركات الخزنة مرتبطة بدفعة غير موجودة في النسخة';
  end if;

  if exists (
    select 1 from jsonb_array_elements(p_backup->'tables'->'cash_transactions') c(value)
    where nullif(c.value->>'purchase_return_id','') is not null
      and not exists (select 1 from jsonb_array_elements(p_backup->'tables'->'purchase_returns') r(value) where r.value->>'id'=c.value->>'purchase_return_id')
  ) then
    raise exception 'إحدى حركات الخزنة مرتبطة بمرتجع مشتريات غير موجود في النسخة';
  end if;

  if exists (
    select 1 from jsonb_array_elements(p_backup->'tables'->'cash_transactions') c(value)
    where nullif(c.value->>'treasury_transfer_id','') is not null
      and not exists (select 1 from jsonb_array_elements(p_backup->'tables'->'treasury_transfers') t(value) where t.value->>'id'=c.value->>'treasury_transfer_id')
  ) then
    raise exception 'إحدى حركات الخزنة مرتبطة بتحويل غير موجود في النسخة';
  end if;

  if exists (
    select 1 from jsonb_array_elements(p_backup->'tables'->'customer_credit_ledger') c(value)
    where (nullif(c.value->>'source_return_id','') is not null and not exists (select 1 from jsonb_array_elements(p_backup->'tables'->'sales_returns') r(value) where r.value->>'id'=c.value->>'source_return_id'))
       or (nullif(c.value->>'invoice_id','') is not null and not exists (select 1 from jsonb_array_elements(p_backup->'tables'->'sales_invoices') i(value) where i.value->>'id'=c.value->>'invoice_id'))
       or (nullif(c.value->>'payment_id','') is not null and not exists (select 1 from jsonb_array_elements(p_backup->'tables'->'payments') p(value) where p.value->>'id'=c.value->>'payment_id'))
       or (nullif(c.value->>'reversal_of_id','') is not null and not exists (select 1 from jsonb_array_elements(p_backup->'tables'->'customer_credit_ledger') original(value) where original.value->>'id'=c.value->>'reversal_of_id'))
  ) then
    raise exception 'سجل الرصيد الدائن يحتوي مراجع غير موجودة في النسخة';
  end if;

  if exists (
    select 1 from jsonb_array_elements(p_backup->'tables'->'expenses') e(value)
    where nullif(e.value->>'cash_transaction_id','') is not null
      and not exists (
        select 1 from jsonb_array_elements(p_backup->'tables'->'cash_transactions') c(value)
        where c.value->>'id'=e.value->>'cash_transaction_id'
          and c.value->>'business_id'=p_business_id::text
      )
  ) then
    raise exception 'إحدى المصروفات مرتبطة بحركة خزنة غير موجودة في النسخة';
  end if;

  if exists (
    select 1 from jsonb_array_elements(p_backup->'tables'->'products') p(value)
    where nullif(p.value->>'image_path','') is not null
      and (
        left(p.value->>'image_path',length(p_business_id::text)+1)<>p_business_id::text||'/'
        or not exists (
          select 1 from storage.objects o
          where o.bucket_id='product-images' and o.name=p.value->>'image_path'
        )
      )
  ) then
    raise exception 'صورة أحد المنتجات غير موجودة في التخزين الخاص أو لا تخص هذا النشاط';
  end if;

  -- Parent tables first; any error rolls the whole restore back.
  foreach tbl in array required_tables loop
    if tbl='audit_log' then
      if p_backup->'tables'->tbl is null then continue; end if;
      if jsonb_array_length(p_backup->'tables'->tbl)>0 then
        insert into public.audit_log
        select * from jsonb_populate_recordset(null::public.audit_log,p_backup->'tables'->tbl)
        on conflict (id) do nothing;
      end if;
    elsif tbl='expenses' then
      select coalesce(jsonb_agg(value || jsonb_build_object(
        'status',coalesce(nullif(value->>'status',''),'posted')
      )),'[]'::jsonb) into v_rows
      from jsonb_array_elements(p_backup->'tables'->tbl) as x(value);
      if jsonb_array_length(v_rows)>0 then
        insert into public.expenses
        select * from jsonb_populate_recordset(null::public.expenses,v_rows);
      end if;
    elsif tbl='treasury_transfers' then
      select coalesce(jsonb_agg(value),'[]'::jsonb) into v_rows
      from jsonb_array_elements(p_backup->'tables'->tbl) as x(value)
      where nullif(value->>'reversal_of_transfer_id','') is null;
      if jsonb_array_length(v_rows)>0 then
        insert into public.treasury_transfers
        select * from jsonb_populate_recordset(null::public.treasury_transfers,v_rows);
      end if;
      select coalesce(jsonb_agg(value),'[]'::jsonb) into v_rows
      from jsonb_array_elements(p_backup->'tables'->tbl) as x(value)
      where nullif(value->>'reversal_of_transfer_id','') is not null;
      if jsonb_array_length(v_rows)>0 then
        insert into public.treasury_transfers
        select * from jsonb_populate_recordset(null::public.treasury_transfers,v_rows);
      end if;
    elsif tbl='customer_credit_ledger' then
      select coalesce(jsonb_agg(value),'[]'::jsonb) into v_rows
      from jsonb_array_elements(p_backup->'tables'->tbl) as x(value)
      where nullif(value->>'reversal_of_id','') is null;
      if jsonb_array_length(v_rows)>0 then
        insert into public.customer_credit_ledger
        select * from jsonb_populate_recordset(null::public.customer_credit_ledger,v_rows);
      end if;
      select coalesce(jsonb_agg(value),'[]'::jsonb) into v_rows
      from jsonb_array_elements(p_backup->'tables'->tbl) as x(value)
      where nullif(value->>'reversal_of_id','') is not null;
      if jsonb_array_length(v_rows)>0 then
        insert into public.customer_credit_ledger
        select * from jsonb_populate_recordset(null::public.customer_credit_ledger,v_rows);
      end if;
    elsif tbl='payments' then
      select coalesce(jsonb_agg(value || jsonb_build_object('posted_at',
        coalesce(nullif(value->>'posted_at',''),value->>'created_at'))),'[]'::jsonb) into v_rows
      from jsonb_array_elements(p_backup->'tables'->tbl) as x(value)
      where nullif(value->>'reversal_of_payment_id','') is null;
      if jsonb_array_length(v_rows)>0 then
        insert into public.payments
        select * from jsonb_populate_recordset(null::public.payments,v_rows);
      end if;
      select coalesce(jsonb_agg(value || jsonb_build_object('posted_at',
        coalesce(nullif(value->>'posted_at',''),value->>'created_at'))),'[]'::jsonb) into v_rows
      from jsonb_array_elements(p_backup->'tables'->tbl) as x(value)
      where nullif(value->>'reversal_of_payment_id','') is not null;
      if jsonb_array_length(v_rows)>0 then
        insert into public.payments
        select * from jsonb_populate_recordset(null::public.payments,v_rows);
      end if;
    elsif tbl='sales_returns' then
      select coalesce(jsonb_agg(value || jsonb_build_object('posted_at',
        coalesce(nullif(value->>'posted_at',''),value->>'created_at'))),'[]'::jsonb) into v_rows
      from jsonb_array_elements(p_backup->'tables'->tbl) as x(value);
      if jsonb_array_length(v_rows)>0 then
        insert into public.sales_returns
        select * from jsonb_populate_recordset(null::public.sales_returns,v_rows);
      end if;
    elsif tbl='stock_movements' then
      select coalesce(jsonb_agg(value || jsonb_build_object('posted_at',
        coalesce(nullif(value->>'posted_at',''),value->>'created_at'))),'[]'::jsonb) into v_rows
      from jsonb_array_elements(p_backup->'tables'->tbl) as x(value)
      where nullif(value->>'reversal_of_movement_id','') is null;
      if jsonb_array_length(v_rows)>0 then
        insert into public.stock_movements
        select * from jsonb_populate_recordset(null::public.stock_movements,v_rows);
      end if;
      select coalesce(jsonb_agg(value || jsonb_build_object('posted_at',
        coalesce(nullif(value->>'posted_at',''),value->>'created_at'))),'[]'::jsonb) into v_rows
      from jsonb_array_elements(p_backup->'tables'->tbl) as x(value)
      where nullif(value->>'reversal_of_movement_id','') is not null;
      if jsonb_array_length(v_rows)>0 then
        insert into public.stock_movements
        select * from jsonb_populate_recordset(null::public.stock_movements,v_rows);
      end if;
    elsif tbl='cash_transactions' then
      select coalesce(jsonb_agg(value),'[]'::jsonb) into v_rows
      from jsonb_array_elements(p_backup->'tables'->tbl) as x(value)
      where nullif(value->>'reversal_of_transaction_id','') is null;
      if jsonb_array_length(v_rows)>0 then
        insert into public.cash_transactions
        select * from jsonb_populate_recordset(null::public.cash_transactions,v_rows);
      end if;
      select coalesce(jsonb_agg(value),'[]'::jsonb) into v_rows
      from jsonb_array_elements(p_backup->'tables'->tbl) as x(value)
      where nullif(value->>'reversal_of_transaction_id','') is not null;
      if jsonb_array_length(v_rows)>0 then
        insert into public.cash_transactions
        select * from jsonb_populate_recordset(null::public.cash_transactions,v_rows);
      end if;
    elsif jsonb_array_length(p_backup->'tables'->tbl)>0 then
      execute format(
        'insert into public.%I select * from jsonb_populate_recordset(null::public.%I,$1)',
        tbl,tbl
      ) using p_backup->'tables'->tbl;
    end if;
  end loop;

  return jsonb_build_object('restored',true,'business_id',p_business_id,
    'tables',to_jsonb(required_tables));
end;
$function$

