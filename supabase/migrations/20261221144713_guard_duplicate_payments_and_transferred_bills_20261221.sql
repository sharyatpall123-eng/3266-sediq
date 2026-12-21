SET LOCAL lock_timeout='5s';
DO $receipt_guard$
DECLARE
 d text := replace(pg_get_functiondef('public.record_customer_payment(jsonb)'::regprocedure), E'\r\n', E'\n');
 a constant text := $anchor$if not found then
    raise exception 'Customer not found';
  end if;$anchor$;
BEGIN
 IF (length(d)-length(replace(d,a,'')))<>length(a) OR position('for update;' in d)=0 OR position('AZI_DUPLICATE_PAYMENT:' in d)>0 THEN RAISE EXCEPTION 'Unexpected payment function definition'; END IF;
 EXECUTE replace(d,a,a||$guard$
  -- Reject the full receipt amount while the customer row is locked.
  if v_amount > 0 and exists (
    select 1 from public.payments existing_payment
    where existing_payment.customer_id = v_customer.id
      and existing_payment.payment_date = coalesce(nullif(payload->>'payment_date','')::date,current_date)
    group by existing_payment.created_at, existing_payment.received_by
    having sum(existing_payment.amount) = v_amount
  ) then
    raise exception using errcode='23505', message='AZI_DUPLICATE_PAYMENT: د همدې مشتری لپاره په همدې نېټه په همدې مبلغ وصولي مخکې ثبت شوې ده.';
  end if;
$guard$);
END;
$receipt_guard$;
-- Match the existing server-only service role payment API; no public money-writing RPC.
REVOKE ALL ON FUNCTION public.record_customer_payment(jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.record_customer_payment(jsonb) TO service_role;
DO $receipt_test$
DECLARE s record; f text;
BEGIN
 SELECT p.customer_id,p.payment_date,sum(p.amount) amount INTO s FROM public.payments p JOIN public.customers c ON c.id=p.customer_id GROUP BY p.customer_id,p.payment_date,p.created_at,p.received_by HAVING sum(p.amount)>0 LIMIT 1;
 IF FOUND THEN
  FOREACH f IN ARRAY ARRAY['record_customer_payment'] LOOP
   BEGIN
    EXECUTE format('select public.%I($1)',f) USING jsonb_build_object('customer_id',s.customer_id,'payment_date',s.payment_date,'amount',s.amount);
    RAISE EXCEPTION 'Duplicate payment accepted';
   EXCEPTION WHEN unique_violation THEN IF SQLERRM NOT LIKE 'AZI_DUPLICATE_PAYMENT:%' THEN RAISE; END IF;
   END;
  END LOOP;
 END IF;
END;
$receipt_test$;

-- AZI: reject reusing a transferred bill number across every debtor.
-- Legacy records remain untouched; new/renumbered bills receive a unique-index guard.
SET LOCAL lock_timeout = '5s';

CREATE FUNCTION public.azi_normalize_bill_number(p_bill text)
RETURNS text LANGUAGE sql IMMUTABLE STRICT SET search_path = '' AS $normalize$
  SELECT CASE WHEN k ~ '^[0-9]+$' THEN coalesce(nullif(ltrim(k, '0'), ''), '0')
              ELSE nullif(k, '') END
  FROM (SELECT lower(regexp_replace(translate(p_bill,
    '۰۱۲۳۴۵۶۷۸۹٠١٢٣٤٥٦٧٨٩','01234567890123456789'), '[[:space:]]+', '', 'g')) AS k) AS n
$normalize$;
REVOKE ALL ON FUNCTION public.azi_normalize_bill_number(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.azi_normalize_bill_number(text) TO service_role;

CREATE FUNCTION public.azi_check_transferred_bill(p_bill text, p_exclude uuid)
RETURNS void LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path = '' AS $check$
DECLARE
  v_key text := public.azi_normalize_bill_number(p_bill);
  v_names text;
BEGIN
  IF v_key IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='23514', MESSAGE='د نقل بل نمبر ضروري دی.';
  END IF;
  -- Serialize matching bill numbers even when two different customers are involved.
  PERFORM pg_advisory_xact_lock(hashtextextended('azi-transferred-bill:' || v_key, 0));
  SELECT string_agg(DISTINCT coalesce(c.name, 'نامعلوم مشتری'), '، ')
  INTO v_names
  FROM public.debtor_balance_records b
  LEFT JOIN public.customers c ON c.id=b.customer_id
  WHERE b.type='bill_transfer' AND b.id IS DISTINCT FROM p_exclude
    AND public.azi_normalize_bill_number(b.bill_number)=v_key;
  IF v_names IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE='23505',
      MESSAGE=format('AZI_DUPLICATE_BILL: بل نمبر %s مخکې دې مشتری ته نقل شوی: %s', left(p_bill,100), left(v_names,500));
  END IF;
END;
$check$;
REVOKE ALL ON FUNCTION public.azi_check_transferred_bill(text,uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.azi_check_transferred_bill(text,uuid) TO service_role;

-- Historical rows get false without deleting or adjusting their financial fields.
ALTER TABLE public.debtor_balance_records ADD COLUMN azi_bill_guard_enforced boolean NOT NULL DEFAULT false;
ALTER TABLE public.debtor_balance_records ALTER COLUMN azi_bill_guard_enforced SET DEFAULT true;

CREATE UNIQUE INDEX azi_transferred_bill_new_key_idx ON public.debtor_balance_records
  (public.azi_normalize_bill_number(bill_number))
  WHERE azi_bill_guard_enforced AND type='bill_transfer';

CREATE FUNCTION public.azi_guard_transferred_bill()
RETURNS trigger LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path = '' AS $trigger$
BEGIN
  IF TG_OP='UPDATE' THEN
    IF NEW.type IS NOT DISTINCT FROM OLD.type AND NEW.customer_id IS NOT DISTINCT FROM OLD.customer_id
      AND public.azi_normalize_bill_number(NEW.bill_number) IS NOT DISTINCT FROM public.azi_normalize_bill_number(OLD.bill_number) THEN
      -- Existing rows can be edited without reusing a different bill number.
      NEW.azi_bill_guard_enforced := OLD.azi_bill_guard_enforced;
      RETURN NEW;
    END IF;
  END IF;
  NEW.azi_bill_guard_enforced := true;
  IF NEW.type='bill_transfer' THEN
    PERFORM public.azi_check_transferred_bill(NEW.bill_number, CASE WHEN TG_OP='UPDATE' THEN OLD.id ELSE NULL END);
  END IF;
  RETURN NEW;
END;
$trigger$;
REVOKE ALL ON FUNCTION public.azi_guard_transferred_bill() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.azi_guard_transferred_bill() TO service_role;
CREATE TRIGGER azi_guard_transferred_bill BEFORE INSERT OR UPDATE ON public.debtor_balance_records
  FOR EACH ROW EXECUTE FUNCTION public.azi_guard_transferred_bill();

-- Verify both same-debtor and cross-debtor duplicates plus localized digits.
-- Any accepted test write causes an exception and rolls back the migration.
DO $test$
DECLARE
  s record;
  other_id uuid;
  target uuid;
  v_bill text;
BEGIN
  SELECT b.customer_id,b.bill_number,c.name INTO s
    FROM public.debtor_balance_records b JOIN public.customers c ON c.id=b.customer_id
    WHERE b.type='bill_transfer' AND public.azi_normalize_bill_number(b.bill_number) IS NOT NULL
    LIMIT 1;
  IF FOUND THEN
    SELECT id INTO other_id FROM public.customers WHERE id<>s.customer_id LIMIT 1;
    FOREACH target IN ARRAY ARRAY[s.customer_id,other_id] LOOP
      IF target IS NULL THEN CONTINUE; END IF;
      v_bill := CASE WHEN public.azi_normalize_bill_number(s.bill_number) ~ '^[0-9]+$' THEN '۰' || translate(public.azi_normalize_bill_number(s.bill_number),'0123456789','۰۱۲۳۴۵۶۷۸۹') ELSE upper(public.azi_normalize_bill_number(s.bill_number)) END;
      BEGIN
        INSERT INTO public.debtor_balance_records(customer_id,type,amount,bill_number)
          VALUES(target,'bill_transfer',1,v_bill);
        RAISE EXCEPTION 'Bill guard test failed: duplicate accepted';
      EXCEPTION WHEN unique_violation THEN
        IF SQLERRM NOT LIKE 'AZI_DUPLICATE_BILL:%' OR position(s.name in SQLERRM)=0 THEN RAISE; END IF;
      END;
    END LOOP;
    BEGIN
      INSERT INTO public.debtor_balance_records(customer_id,type,amount,bill_number)
        VALUES(s.customer_id,'bill_transfer',1,gen_random_uuid()::text);
      RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='AZI_TEST_ROLLBACK';
    EXCEPTION WHEN SQLSTATE 'P0002' THEN
      IF SQLERRM <> 'AZI_TEST_ROLLBACK' THEN RAISE; END IF;
    END;
  END IF;
END;
$test$;
