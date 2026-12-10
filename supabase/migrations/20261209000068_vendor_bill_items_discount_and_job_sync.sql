-- ============================================================================
-- Migration 68: Vendor Bill Multi-Item + Discount Support & Job Edit Sync Fix
-- ----------------------------------------------------------------------------
-- 1. Vendor Bills Multi-Item & Discount Schema:
--    - Adds `subtotal`, `discount_type`, `discount_value`, `discount_amount`
--      to `public.vendor_bills` (backfilling existing bills cleanly).
--    - Creates `public.vendor_bill_items` (line items: description, quantity,
--      rate, amount) with audit trigger, indexes, and strict read-only RLS.
--    - Backfills existing vendor bills with 1 item each.
-- 2. Updates `create_vendor_bill` & `update_vendor_bill`:
--    - Supports multi-item arrays (`items[]`) and discount (`NONE|FLAT|PERCENT`),
--      recomputing all money strictly in SQL while preserving 100% backward
--      compatibility for single-item callers.
--    - Auto-generates searchable summary `description` when omitted.
--    - Emits accurate itemized & discount diffs in `record_edit_logs` and
--      `vendor_bill_events`.
-- 3. Updates `vendor_ledger` to include `subtotal`, `discount_*`, and `items[]`.
-- 4. Hardens `update_invoice` & `staff_dashboard`:
--    - Ensures progressed/completed jobs allow spelling & amount edits cleanly
--      without false `JOB_HAS_PROGRESS` when `service_id` is omitted/unchanged,
--      keeps `jobs.job_type_name` (when custom) and `jobs.amount` synced, and
--      exposes `j.amount` in `staff_dashboard` urgent jobs.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. SCHEMA: vendor_bills discount columns + vendor_bill_items table
-- ----------------------------------------------------------------------------
ALTER TABLE public.vendor_bills
  ADD COLUMN IF NOT EXISTS subtotal numeric(14,2),
  ADD COLUMN IF NOT EXISTS discount_type text NOT NULL DEFAULT 'NONE',
  ADD COLUMN IF NOT EXISTS discount_value numeric(14,2) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS discount_amount numeric(14,2) NOT NULL DEFAULT 0;

UPDATE public.vendor_bills
SET subtotal = amount
WHERE subtotal IS NULL;

ALTER TABLE public.vendor_bills
  ALTER COLUMN subtotal SET DEFAULT 0,
  ALTER COLUMN subtotal SET NOT NULL;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'vendor_bills_subtotal_check'
      AND conrelid = 'public.vendor_bills'::regclass
  ) THEN
    ALTER TABLE public.vendor_bills
      ADD CONSTRAINT vendor_bills_subtotal_check CHECK (subtotal >= 0);
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'vendor_bills_discount_type_check'
      AND conrelid = 'public.vendor_bills'::regclass
  ) THEN
    ALTER TABLE public.vendor_bills
      ADD CONSTRAINT vendor_bills_discount_type_check CHECK (discount_type IN ('NONE', 'FLAT', 'PERCENT'));
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'vendor_bills_discount_value_check'
      AND conrelid = 'public.vendor_bills'::regclass
  ) THEN
    ALTER TABLE public.vendor_bills
      ADD CONSTRAINT vendor_bills_discount_value_check CHECK (discount_value >= 0);
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'vendor_bills_discount_amount_check'
      AND conrelid = 'public.vendor_bills'::regclass
  ) THEN
    ALTER TABLE public.vendor_bills
      ADD CONSTRAINT vendor_bills_discount_amount_check CHECK (discount_amount >= 0);
  END IF;
END $$;

CREATE TABLE IF NOT EXISTS public.vendor_bill_items (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  business_id uuid NOT NULL DEFAULT app.current_business_id() REFERENCES public.businesses(id),
  vendor_bill_id uuid NOT NULL REFERENCES public.vendor_bills(id) ON DELETE CASCADE,
  description text NOT NULL,
  quantity numeric(10,2) NOT NULL DEFAULT 1 CHECK (quantity >= 0.01),
  rate numeric(14,2) NOT NULL CHECK (rate >= 0),
  amount numeric(14,2) NOT NULL CHECK (amount >= 0),
  created_at timestamptz NOT NULL DEFAULT now(),
  created_by uuid REFERENCES public.members(id),
  updated_at timestamptz NOT NULL DEFAULT now(),
  updated_by uuid REFERENCES public.members(id),
  deleted_at timestamptz,
  deleted_by uuid REFERENCES public.members(id)
);

CREATE INDEX IF NOT EXISTS idx_vendor_bill_items_biz_bill
  ON public.vendor_bill_items (business_id, vendor_bill_id)
  WHERE deleted_at IS NULL;

CREATE OR REPLACE TRIGGER trg_vendor_bill_items_audit
BEFORE INSERT OR UPDATE ON public.vendor_bill_items
FOR EACH ROW EXECUTE FUNCTION public.set_audit_fields();

ALTER TABLE public.vendor_bill_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.vendor_bill_items FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS vendor_bill_items_select ON public.vendor_bill_items;
CREATE POLICY vendor_bill_items_select ON public.vendor_bill_items
  FOR SELECT
  USING (
    business_id = (SELECT app.current_business_id())
    AND deleted_at IS NULL
    AND (SELECT app.current_role()) IN ('OWNER', 'ACCOUNTANT')
  );

-- Backfill existing single-line vendor bills into vendor_bill_items
INSERT INTO public.vendor_bill_items (
  business_id, vendor_bill_id, description, quantity, rate, amount,
  created_at, created_by, updated_at, updated_by
)
SELECT
  vb.business_id,
  vb.id,
  vb.description,
  1,
  vb.amount,
  vb.amount,
  vb.created_at,
  vb.created_by,
  vb.updated_at,
  vb.updated_by
FROM public.vendor_bills vb
WHERE NOT EXISTS (
  SELECT 1
  FROM public.vendor_bill_items vbi
  WHERE vbi.vendor_bill_id = vb.id
    AND vbi.deleted_at IS NULL
);


-- ----------------------------------------------------------------------------
-- 2. create_vendor_bill(payload jsonb): multi-item + discount + backward compat
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.create_vendor_bill(
  payload jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_biz_id uuid;
  v_member_id uuid;
  v_role text;
  v_idem_key text;
  v_idem_status text;
  v_cached_resp jsonb;
  v_result jsonb;

  v_vendor_id uuid;
  v_bill_date date;
  v_due_date date;
  v_fy text;
  v_bill_num text;
  v_vendor_inv_no text;
  v_invoice_id uuid;
  v_desc text;
  v_desc_parts text[] := ARRAY[]::text[];

  v_items jsonb;
  v_item jsonb;
  v_item_desc text;
  v_qty numeric;
  v_rate numeric(14,2);
  v_line_amount numeric(14,2);
  v_subtotal numeric(14,2) := 0;
  v_discount_type text;
  v_discount_value numeric(14,2);
  v_discount_amount numeric(14,2) := 0;
  v_amount numeric(14,2);
  v_notes text;
  v_items_json jsonb := '[]'::jsonb;
  i int;

  v_bill public.vendor_bills%ROWTYPE;
  v_pay_now jsonb;
  v_pay_amt numeric(14,2) := 0;
  v_pay_date date;
  v_pay_fy text;
  v_pay_num text;
  v_pay_mode text;
  v_pay_ref text;
  v_pay_notes text;
  v_bank_account_id uuid;
  v_bank_name text;
  v_payment public.payments%ROWTYPE;
BEGIN
  v_biz_id := (SELECT app.current_business_id());
  v_member_id := (SELECT app.current_member_id());
  v_role := (SELECT app.current_role());

  IF v_biz_id IS NULL OR v_member_id IS NULL OR v_role NOT IN ('OWNER', 'ACCOUNTANT') THEN
    RAISE EXCEPTION 'FORBIDDEN' USING ERRCODE = 'P0001';
  END IF;

  v_idem_key := NULLIF(TRIM(COALESCE(payload->>'idempotency_key', '')), '');
  IF v_idem_key IS NOT NULL THEN
    INSERT INTO public.idempotency_keys (business_id, key, operation, status, updated_at)
    VALUES (v_biz_id, v_idem_key, 'CREATE_VENDOR_BILL', 'PROCESSING', now())
    ON CONFLICT (business_id, key) DO NOTHING;

    SELECT status, response INTO v_idem_status, v_cached_resp
    FROM public.idempotency_keys
    WHERE business_id = v_biz_id AND key = v_idem_key
    FOR UPDATE;

    IF v_idem_status = 'COMPLETED' AND v_cached_resp IS NOT NULL THEN
      RETURN v_cached_resp;
    END IF;
  END IF;

  v_vendor_id := NULLIF(TRIM(COALESCE(payload->>'vendor_id', '')), '')::uuid;
  IF v_vendor_id IS NULL THEN
    RAISE EXCEPTION 'VENDOR_REQUIRED' USING ERRCODE = 'P0001';
  END IF;

  PERFORM 1 FROM public.vendors
  WHERE id = v_vendor_id AND business_id = v_biz_id AND deleted_at IS NULL
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'VENDOR_NOT_FOUND' USING ERRCODE = 'P0001';
  END IF;

  v_bill_date := COALESCE(NULLIF(TRIM(COALESCE(payload->>'bill_date', '')), '')::date, (SELECT app.today()));
  v_due_date := NULLIF(TRIM(COALESCE(payload->>'due_date', '')), '')::date;
  IF v_due_date IS NOT NULL AND v_due_date < v_bill_date THEN
    RAISE EXCEPTION 'INVALID_DUE_DATE' USING ERRCODE = 'P0001';
  END IF;

  v_items := payload->'items';
  IF v_items IS NOT NULL AND jsonb_typeof(v_items) = 'array' AND jsonb_array_length(v_items) > 0 THEN
    FOR i IN 0 .. jsonb_array_length(v_items) - 1 LOOP
      v_item := v_items->i;
      v_item_desc := TRIM(COALESCE(v_item->>'description', ''));
      IF v_item_desc = '' THEN
        RAISE EXCEPTION 'DESCRIPTION_REQUIRED' USING ERRCODE = 'P0001';
      END IF;

      v_qty := COALESCE((v_item->>'quantity')::numeric, 1);
      IF v_qty < 0.01 THEN
        RAISE EXCEPTION 'INVALID_QUANTITY_MIN' USING ERRCODE = 'P0001',
          DETAIL = 'Quantity must be at least 0.01';
      END IF;
      IF scale(v_qty) > 2 OR ROUND(v_qty, 2) <> v_qty THEN
        RAISE EXCEPTION 'INVALID_QUANTITY_PRECISION' USING ERRCODE = 'P0001',
          DETAIL = 'Quantity cannot have more than 2 decimal places';
      END IF;

      v_rate := COALESCE((v_item->>'rate')::numeric, 0);
      IF v_rate < 0 THEN
        RAISE EXCEPTION 'INVALID_AMOUNT' USING ERRCODE = 'P0001';
      END IF;

      v_line_amount := ROUND(v_qty * v_rate, 2);
      v_subtotal := v_subtotal + v_line_amount;
      v_desc_parts := array_append(v_desc_parts, v_item_desc);
    END LOOP;

    v_desc := NULLIF(TRIM(COALESCE(payload->>'description', '')), '');
    IF v_desc IS NULL THEN
      v_desc := array_to_string(v_desc_parts, ', ');
    END IF;
  ELSE
    v_desc := TRIM(COALESCE(payload->>'description', ''));
    IF v_desc = '' THEN
      RAISE EXCEPTION 'DESCRIPTION_REQUIRED' USING ERRCODE = 'P0001';
    END IF;

    v_subtotal := ROUND(COALESCE((payload->>'amount')::numeric, 0), 2);
    IF v_subtotal <= 0 THEN
      RAISE EXCEPTION 'INVALID_AMOUNT' USING ERRCODE = 'P0001';
    END IF;
  END IF;

  v_discount_type := UPPER(COALESCE(NULLIF(TRIM(COALESCE(payload->>'discount_type', '')), ''), 'NONE'));
  v_discount_value := COALESCE((payload->>'discount_value')::numeric, 0);

  IF v_discount_type = 'FLAT' THEN
    v_discount_amount := ROUND(LEAST(GREATEST(v_discount_value, 0), v_subtotal), 2);
  ELSIF v_discount_type = 'PERCENT' THEN
    v_discount_amount := ROUND((v_subtotal * LEAST(GREATEST(v_discount_value, 0), 100)) / 100, 2);
  ELSE
    v_discount_type := 'NONE';
    v_discount_value := 0;
    v_discount_amount := 0;
  END IF;

  v_amount := ROUND(GREATEST(0, v_subtotal - v_discount_amount), 2);
  IF v_amount <= 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT' USING ERRCODE = 'P0001';
  END IF;

  v_vendor_inv_no := NULLIF(TRIM(COALESCE(payload->>'vendor_invoice_no', '')), '');
  v_notes := NULLIF(TRIM(COALESCE(payload->>'notes', '')), '');
  v_invoice_id := NULLIF(TRIM(COALESCE(payload->>'invoice_id', '')), '')::uuid;

  IF v_invoice_id IS NOT NULL THEN
    PERFORM 1 FROM public.invoices
    WHERE id = v_invoice_id AND business_id = v_biz_id AND deleted_at IS NULL;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'INVOICE_NOT_FOUND' USING ERRCODE = 'P0001';
    END IF;
  END IF;

  v_pay_now := payload->'pay_now';
  IF v_pay_now IS NOT NULL AND v_pay_now <> 'null'::jsonb AND (v_pay_now->>'amount') IS NOT NULL THEN
    v_pay_amt := ROUND(COALESCE((v_pay_now->>'amount')::numeric, 0), 2);
    IF v_pay_amt < 0 THEN
      RAISE EXCEPTION 'INVALID_AMOUNT' USING ERRCODE = 'P0001';
    END IF;
    IF v_pay_amt > v_amount THEN
      RAISE EXCEPTION 'PAID_EXCEEDS_TOTAL' USING ERRCODE = 'P0001';
    END IF;
  END IF;

  v_fy := public.fy_label(v_bill_date);
  v_bill_num := public.next_vendor_doc_number(v_biz_id, 'BILL', v_fy);

  INSERT INTO public.vendor_bills (
    business_id, vendor_id, number, vendor_invoice_no, fy_label,
    bill_date, due_date, invoice_id, description,
    subtotal, discount_type, discount_value, discount_amount, amount,
    paid_amount, status, notes, idempotency_key, created_by, updated_by
  ) VALUES (
    v_biz_id, v_vendor_id, v_bill_num, v_vendor_inv_no, v_fy,
    v_bill_date, v_due_date, v_invoice_id, v_desc,
    v_subtotal, v_discount_type, v_discount_value, v_discount_amount, v_amount,
    0, 'ACTIVE', v_notes, v_idem_key, v_member_id, v_member_id
  ) RETURNING * INTO v_bill;

  IF v_items IS NOT NULL AND jsonb_typeof(v_items) = 'array' AND jsonb_array_length(v_items) > 0 THEN
    FOR i IN 0 .. jsonb_array_length(v_items) - 1 LOOP
      v_item := v_items->i;
      v_item_desc := TRIM(COALESCE(v_item->>'description', ''));
      v_qty := COALESCE((v_item->>'quantity')::numeric, 1);
      v_rate := COALESCE((v_item->>'rate')::numeric, 0);
      v_line_amount := ROUND(v_qty * v_rate, 2);

      INSERT INTO public.vendor_bill_items (
        business_id, vendor_bill_id, description, quantity, rate, amount,
        created_by, updated_by
      ) VALUES (
        v_biz_id, v_bill.id, v_item_desc, ROUND(v_qty, 2), ROUND(v_rate, 2), v_line_amount,
        v_member_id, v_member_id
      );
    END LOOP;
  ELSE
    INSERT INTO public.vendor_bill_items (
      business_id, vendor_bill_id, description, quantity, rate, amount,
      created_by, updated_by
    ) VALUES (
      v_biz_id, v_bill.id, v_desc, 1, v_subtotal, v_subtotal,
      v_member_id, v_member_id
    );
  END IF;

  SELECT COALESCE(
    jsonb_agg(
      jsonb_build_object(
        'id', vbi.id,
        'description', vbi.description,
        'quantity', vbi.quantity,
        'rate', vbi.rate,
        'amount', vbi.amount
      )
      ORDER BY vbi.created_at ASC, vbi.id ASC
    ),
    '[]'::jsonb
  )
  INTO v_items_json
  FROM public.vendor_bill_items vbi
  WHERE vbi.vendor_bill_id = v_bill.id AND vbi.deleted_at IS NULL;

  INSERT INTO public.vendor_bill_events (
    business_id, vendor_bill_id, event_type, actor_member_id, amount, details, created_by, updated_by
  ) VALUES (
    v_biz_id, v_bill.id, 'CREATED', v_member_id, v_amount,
    jsonb_build_object(
      'number', v_bill.number,
      'vendor_invoice_no', v_bill.vendor_invoice_no,
      'bill_date', v_bill.bill_date,
      'subtotal', v_subtotal,
      'discount_type', v_discount_type,
      'discount_amount', v_discount_amount,
      'item_count', jsonb_array_length(v_items_json)
    ),
    v_member_id, v_member_id
  );

  IF v_pay_amt > 0 THEN
    v_pay_date := COALESCE(NULLIF(TRIM(COALESCE(v_pay_now->>'payment_date', '')), '')::date, v_bill_date);
    v_pay_fy := public.fy_label(v_pay_date);
    v_pay_mode := UPPER(COALESCE(NULLIF(TRIM(COALESCE(v_pay_now->>'mode', '')), ''), 'CASH'));
    v_pay_ref := NULLIF(TRIM(COALESCE(v_pay_now->>'reference', '')), '');
    v_pay_notes := NULLIF(TRIM(COALESCE(v_pay_now->>'notes', '')), '');
    v_bank_account_id := NULLIF(TRIM(COALESCE(v_pay_now->>'bank_account_id', '')), '')::uuid;
    v_bank_name := NULLIF(TRIM(COALESCE(v_pay_now->>'bank_name', '')), '');

    IF v_pay_mode = 'CASH' THEN
      v_bank_account_id := NULL;
      v_bank_name := NULL;
    ELSIF v_bank_account_id IS NOT NULL AND v_bank_name IS NULL THEN
      SELECT bank_name INTO v_bank_name
      FROM public.bank_accounts
      WHERE id = v_bank_account_id AND business_id = v_biz_id AND deleted_at IS NULL;
    END IF;

    v_pay_num := public.next_vendor_doc_number(v_biz_id, 'PAYMENT', v_pay_fy);

    INSERT INTO public.payments (
      business_id, fy_label, payment_date, vendor_id, description, invoice_id,
      amount, mode, notes, bank_account_id, bank_name,
      number, payment_kind, reference, unallocated_amount,
      created_by, updated_by
    ) VALUES (
      v_biz_id, v_pay_fy, v_pay_date, v_vendor_id,
      'Bill Payment · ' || v_bill.number || COALESCE(' (' || v_bill.vendor_invoice_no || ')', ''),
      v_invoice_id,
      v_pay_amt, v_pay_mode, v_pay_notes, v_bank_account_id, v_bank_name,
      v_pay_num, 'BILL_PAYMENT', v_pay_ref, 0,
      v_member_id, v_member_id
    ) RETURNING * INTO v_payment;

    INSERT INTO public.vendor_payment_allocations (
      business_id, vendor_id, vendor_bill_id, payment_id, allocation_type, applied_date, amount,
      created_by, updated_by
    ) VALUES (
      v_biz_id, v_vendor_id, v_bill.id, v_payment.id, 'PAYMENT', v_pay_date, v_pay_amt,
      v_member_id, v_member_id
    );

    UPDATE public.vendor_bills
    SET paid_amount = v_pay_amt, updated_at = now(), updated_by = v_member_id
    WHERE id = v_bill.id
    RETURNING * INTO v_bill;

    INSERT INTO public.vendor_bill_events (
      business_id, vendor_bill_id, event_type, actor_member_id, amount, details, created_by, updated_by
    ) VALUES (
      v_biz_id, v_bill.id, 'PAYMENT_APPLIED', v_member_id, v_pay_amt,
      jsonb_build_object('payment_id', v_payment.id, 'payment_number', v_payment.number, 'mode', v_pay_mode),
      v_member_id, v_member_id
    );
  END IF;

  v_result := jsonb_build_object(
    'bill', to_jsonb(v_bill) || jsonb_build_object('items', v_items_json),
    'payment', CASE WHEN v_payment.id IS NOT NULL THEN to_jsonb(v_payment) ELSE NULL END
  );

  IF v_idem_key IS NOT NULL THEN
    INSERT INTO public.idempotency_keys (business_id, key, operation, status, response, updated_at)
    VALUES (v_biz_id, v_idem_key, 'CREATE_VENDOR_BILL', 'COMPLETED', v_result, now())
    ON CONFLICT (business_id, key)
    DO UPDATE SET status = 'COMPLETED', response = v_result, updated_at = now();
  END IF;

  RETURN v_result;
END;
$$;

REVOKE ALL ON FUNCTION public.create_vendor_bill(jsonb) FROM anon, public;
GRANT EXECUTE ON FUNCTION public.create_vendor_bill(jsonb) TO authenticated;


-- ----------------------------------------------------------------------------
-- 3. update_vendor_bill(payload jsonb): multi-item + discount + paid guard + logs
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.update_vendor_bill(
  payload jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_biz_id uuid;
  v_member_id uuid;
  v_role text;
  v_bill_id uuid;
  v_bill public.vendor_bills%ROWTYPE;
  v_vendor_id uuid;
  v_bill_date date;
  v_due_date date;
  v_desc text;
  v_desc_parts text[] := ARRAY[]::text[];

  v_items jsonb;
  v_item jsonb;
  v_item_id uuid;
  v_item_desc text;
  v_qty numeric;
  v_rate numeric(14,2);
  v_line_amount numeric(14,2);
  v_kept_item_ids uuid[] := ARRAY[]::uuid[];

  v_subtotal numeric(14,2) := 0;
  v_discount_type text;
  v_discount_value numeric(14,2);
  v_discount_amount numeric(14,2) := 0;
  v_amount numeric(14,2);

  v_vendor_inv_no text;
  v_notes text;
  v_invoice_id uuid;
  v_actual_paid numeric(14,2) := 0;

  v_old_items_sig jsonb := '[]'::jsonb;
  v_new_items_sig jsonb := '[]'::jsonb;
  v_items_changed boolean := false;
  v_old_discount_amount numeric(14,2) := 0;
  v_diff_parts text[] := ARRAY[]::text[];
  v_summary text;
  v_editor_name text;
  v_changes jsonb;
  v_items_json jsonb := '[]'::jsonb;
  i int;
BEGIN
  v_biz_id := (SELECT app.current_business_id());
  v_member_id := (SELECT app.current_member_id());
  v_role := (SELECT app.current_role());

  IF v_biz_id IS NULL OR v_member_id IS NULL OR v_role NOT IN ('OWNER', 'ACCOUNTANT') THEN
    RAISE EXCEPTION 'FORBIDDEN' USING ERRCODE = 'P0001';
  END IF;

  v_bill_id := NULLIF(TRIM(COALESCE(payload->>'id', '')), '')::uuid;
  IF v_bill_id IS NULL THEN
    RAISE EXCEPTION 'VENDOR_BILL_NOT_FOUND' USING ERRCODE = 'P0001';
  END IF;

  SELECT * INTO v_bill
  FROM public.vendor_bills
  WHERE id = v_bill_id AND business_id = v_biz_id AND deleted_at IS NULL
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'VENDOR_BILL_NOT_FOUND' USING ERRCODE = 'P0001';
  END IF;

  IF v_bill.status = 'CANCELLED' THEN
    RAISE EXCEPTION 'VENDOR_BILL_CANCELLED' USING ERRCODE = 'P0001';
  END IF;

  v_old_discount_amount := COALESCE(v_bill.discount_amount, 0);

  SELECT COALESCE(
    jsonb_agg(
      jsonb_build_object(
        'description', TRIM(COALESCE(vbi.description, '')),
        'quantity', ROUND(COALESCE(vbi.quantity, 1), 2),
        'rate', ROUND(COALESCE(vbi.rate, 0), 2)
      )
      ORDER BY vbi.created_at ASC, vbi.id ASC
    ),
    '[]'::jsonb
  )
  INTO v_old_items_sig
  FROM public.vendor_bill_items vbi
  WHERE vbi.vendor_bill_id = v_bill.id AND vbi.deleted_at IS NULL;

  SELECT COALESCE(SUM(vpa.amount), 0)
  INTO v_actual_paid
  FROM public.vendor_payment_allocations vpa
  JOIN public.payments p ON p.id = vpa.payment_id
  WHERE vpa.vendor_bill_id = v_bill.id
    AND vpa.business_id = v_biz_id
    AND vpa.deleted_at IS NULL
    AND p.deleted_at IS NULL;

  IF payload ? 'vendor_id' AND NULLIF(TRIM(COALESCE(payload->>'vendor_id', '')), '') IS NOT NULL THEN
    v_vendor_id := (payload->>'vendor_id')::uuid;
    IF v_vendor_id <> v_bill.vendor_id THEN
      IF v_actual_paid > 0 THEN
        RAISE EXCEPTION 'CANNOT_CHANGE_PAID_BILL_VENDOR' USING ERRCODE = 'P0001';
      END IF;
      PERFORM 1 FROM public.vendors
      WHERE id = v_vendor_id AND business_id = v_biz_id AND deleted_at IS NULL;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'VENDOR_NOT_FOUND' USING ERRCODE = 'P0001';
      END IF;
    END IF;
  ELSE
    v_vendor_id := v_bill.vendor_id;
  END IF;

  v_bill_date := COALESCE(NULLIF(TRIM(COALESCE(payload->>'bill_date', '')), '')::date, v_bill.bill_date);
  IF payload ? 'due_date' THEN
    v_due_date := NULLIF(TRIM(COALESCE(payload->>'due_date', '')), '')::date;
  ELSE
    v_due_date := v_bill.due_date;
  END IF;

  IF v_due_date IS NOT NULL AND v_due_date < v_bill_date THEN
    RAISE EXCEPTION 'INVALID_DUE_DATE' USING ERRCODE = 'P0001';
  END IF;

  v_items := payload->'items';
  IF v_items IS NOT NULL AND jsonb_typeof(v_items) = 'array' AND jsonb_array_length(v_items) > 0 THEN
    FOR i IN 0 .. jsonb_array_length(v_items) - 1 LOOP
      v_item := v_items->i;
      v_item_desc := TRIM(COALESCE(v_item->>'description', ''));
      IF v_item_desc = '' THEN
        RAISE EXCEPTION 'DESCRIPTION_REQUIRED' USING ERRCODE = 'P0001';
      END IF;

      v_qty := COALESCE((v_item->>'quantity')::numeric, 1);
      IF v_qty < 0.01 THEN
        RAISE EXCEPTION 'INVALID_QUANTITY_MIN' USING ERRCODE = 'P0001',
          DETAIL = 'Quantity must be at least 0.01';
      END IF;
      IF scale(v_qty) > 2 OR ROUND(v_qty, 2) <> v_qty THEN
        RAISE EXCEPTION 'INVALID_QUANTITY_PRECISION' USING ERRCODE = 'P0001',
          DETAIL = 'Quantity cannot have more than 2 decimal places';
      END IF;

      v_rate := COALESCE((v_item->>'rate')::numeric, 0);
      IF v_rate < 0 THEN
        RAISE EXCEPTION 'INVALID_AMOUNT' USING ERRCODE = 'P0001';
      END IF;

      v_line_amount := ROUND(v_qty * v_rate, 2);
      v_subtotal := v_subtotal + v_line_amount;
      v_desc_parts := array_append(v_desc_parts, v_item_desc);
    END LOOP;

    v_desc := NULLIF(TRIM(COALESCE(payload->>'description', '')), '');
    IF v_desc IS NULL THEN
      v_desc := array_to_string(v_desc_parts, ', ');
    END IF;
  ELSE
    v_desc := TRIM(COALESCE(payload->>'description', v_bill.description));
    IF v_desc = '' THEN
      RAISE EXCEPTION 'DESCRIPTION_REQUIRED' USING ERRCODE = 'P0001';
    END IF;

    IF payload ? 'amount' THEN
      v_subtotal := ROUND(COALESCE((payload->>'amount')::numeric, 0), 2);
    ELSE
      v_subtotal := COALESCE(NULLIF(v_bill.subtotal, 0), v_bill.amount);
    END IF;

    IF v_subtotal <= 0 THEN
      RAISE EXCEPTION 'INVALID_AMOUNT' USING ERRCODE = 'P0001';
    END IF;
  END IF;

  v_discount_type := UPPER(COALESCE(
    NULLIF(TRIM(COALESCE(payload->>'discount_type', '')), ''),
    v_bill.discount_type,
    'NONE'
  ));
  v_discount_value := COALESCE((payload->>'discount_value')::numeric, v_bill.discount_value, 0);

  IF v_discount_type = 'FLAT' THEN
    v_discount_amount := ROUND(LEAST(GREATEST(v_discount_value, 0), v_subtotal), 2);
  ELSIF v_discount_type = 'PERCENT' THEN
    v_discount_amount := ROUND((v_subtotal * LEAST(GREATEST(v_discount_value, 0), 100)) / 100, 2);
  ELSE
    v_discount_type := 'NONE';
    v_discount_value := 0;
    v_discount_amount := 0;
  END IF;

  v_amount := ROUND(GREATEST(0, v_subtotal - v_discount_amount), 2);
  IF v_amount <= 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT' USING ERRCODE = 'P0001';
  END IF;

  IF v_amount < v_actual_paid THEN
    RAISE EXCEPTION 'VENDOR_BILL_AMOUNT_BELOW_PAID' USING ERRCODE = 'P0001',
      DETAIL = jsonb_build_object('paid_amount', v_actual_paid, 'requested_amount', v_amount)::text;
  END IF;

  v_vendor_inv_no := CASE
    WHEN payload ? 'vendor_invoice_no' THEN NULLIF(TRIM(COALESCE(payload->>'vendor_invoice_no', '')), '')
    ELSE v_bill.vendor_invoice_no
  END;

  v_notes := CASE
    WHEN payload ? 'notes' THEN NULLIF(TRIM(COALESCE(payload->>'notes', '')), '')
    ELSE v_bill.notes
  END;

  v_invoice_id := CASE
    WHEN payload ? 'invoice_id' THEN NULLIF(TRIM(COALESCE(payload->>'invoice_id', '')), '')::uuid
    ELSE v_bill.invoice_id
  END;

  IF v_invoice_id IS NOT NULL THEN
    PERFORM 1 FROM public.invoices
    WHERE id = v_invoice_id AND business_id = v_biz_id AND deleted_at IS NULL;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'INVOICE_NOT_FOUND' USING ERRCODE = 'P0001';
    END IF;
  END IF;

  -- Sync vendor_bill_items atomically
  IF v_items IS NOT NULL AND jsonb_typeof(v_items) = 'array' AND jsonb_array_length(v_items) > 0 THEN
    FOR i IN 0 .. jsonb_array_length(v_items) - 1 LOOP
      v_item := v_items->i;
      v_item_desc := TRIM(COALESCE(v_item->>'description', ''));
      v_qty := ROUND(COALESCE((v_item->>'quantity')::numeric, 1), 2);
      v_rate := ROUND(COALESCE((v_item->>'rate')::numeric, 0), 2);
      v_line_amount := ROUND(v_qty * v_rate, 2);

      v_item_id := NULL;
      IF NULLIF(TRIM(COALESCE(v_item->>'id', '')), '') IS NOT NULL THEN
        SELECT vbi.id INTO v_item_id
        FROM public.vendor_bill_items vbi
        WHERE vbi.id = (v_item->>'id')::uuid AND vbi.vendor_bill_id = v_bill.id AND vbi.deleted_at IS NULL;
      END IF;

      IF v_item_id IS NOT NULL THEN
        UPDATE public.vendor_bill_items
        SET description = v_item_desc,
            quantity = v_qty,
            rate = v_rate,
            amount = v_line_amount,
            updated_at = now(),
            updated_by = v_member_id
        WHERE id = v_item_id;
      ELSE
        INSERT INTO public.vendor_bill_items (
          business_id, vendor_bill_id, description, quantity, rate, amount,
          created_by, updated_by
        ) VALUES (
          v_biz_id, v_bill.id, v_item_desc, v_qty, v_rate, v_line_amount,
          v_member_id, v_member_id
        ) RETURNING id INTO v_item_id;
      END IF;

      v_kept_item_ids := array_append(v_kept_item_ids, v_item_id);
    END LOOP;

    DELETE FROM public.vendor_bill_items
    WHERE vendor_bill_id = v_bill.id
      AND NOT (id = ANY(v_kept_item_ids));
  ELSE
    -- Legacy single-line payload: keep 1 synced item matching description & subtotal
    DELETE FROM public.vendor_bill_items WHERE vendor_bill_id = v_bill.id;
    INSERT INTO public.vendor_bill_items (
      business_id, vendor_bill_id, description, quantity, rate, amount,
      created_by, updated_by
    ) VALUES (
      v_biz_id, v_bill.id, v_desc, 1, v_subtotal, v_subtotal,
      v_member_id, v_member_id
    );
  END IF;

  SELECT COALESCE(
    jsonb_agg(
      jsonb_build_object(
        'description', TRIM(COALESCE(vbi.description, '')),
        'quantity', ROUND(COALESCE(vbi.quantity, 1), 2),
        'rate', ROUND(COALESCE(vbi.rate, 0), 2)
      )
      ORDER BY vbi.created_at ASC, vbi.id ASC
    ),
    '[]'::jsonb
  )
  INTO v_new_items_sig
  FROM public.vendor_bill_items vbi
  WHERE vbi.vendor_bill_id = v_bill.id AND vbi.deleted_at IS NULL;

  v_items_changed := (v_old_items_sig IS DISTINCT FROM v_new_items_sig);

  IF v_bill.vendor_id IS DISTINCT FROM v_vendor_id THEN
    v_diff_parts := array_append(v_diff_parts, 'Vendor changed');
  END IF;
  IF v_items_changed THEN
    IF jsonb_array_length(v_new_items_sig) > 1 OR jsonb_array_length(v_old_items_sig) > 1 THEN
      v_diff_parts := array_append(v_diff_parts, 'Items / spelling updated');
    ELSIF v_bill.description IS DISTINCT FROM v_desc THEN
      v_diff_parts := array_append(v_diff_parts, 'Item: "' || v_bill.description || '" → "' || v_desc || '"');
    ELSE
      v_diff_parts := array_append(v_diff_parts, 'Items / qty / rate updated');
    END IF;
  ELSIF v_bill.description IS DISTINCT FROM v_desc THEN
    v_diff_parts := array_append(v_diff_parts, 'Item: "' || v_bill.description || '" → "' || v_desc || '"');
  END IF;
  IF v_bill.vendor_invoice_no IS DISTINCT FROM v_vendor_inv_no THEN
    v_diff_parts := array_append(v_diff_parts, 'Bill Ref: ' || COALESCE(v_bill.vendor_invoice_no, '—') || ' → ' || COALESCE(v_vendor_inv_no, '—'));
  END IF;
  IF v_bill.bill_date IS DISTINCT FROM v_bill_date THEN
    v_diff_parts := array_append(v_diff_parts, 'Date: ' || TO_CHAR(v_bill.bill_date, 'DD Mon YYYY') || ' → ' || TO_CHAR(v_bill_date, 'DD Mon YYYY'));
  END IF;
  IF v_bill.due_date IS DISTINCT FROM v_due_date THEN
    v_diff_parts := array_append(v_diff_parts, 'Due Date updated');
  END IF;
  IF v_old_discount_amount IS DISTINCT FROM v_discount_amount THEN
    v_diff_parts := array_append(v_diff_parts, 'Discount: ₹' || TRIM(TO_CHAR(v_old_discount_amount, 'FM999999990.##')) || ' → ₹' || TRIM(TO_CHAR(v_discount_amount, 'FM999999990.##')));
  END IF;
  IF v_bill.amount IS DISTINCT FROM v_amount THEN
    v_diff_parts := array_append(v_diff_parts, 'Amount: ₹' || TRIM(TO_CHAR(v_bill.amount, 'FM999999990.##')) || ' → ₹' || TRIM(TO_CHAR(v_amount, 'FM999999990.##')));
  END IF;
  IF v_bill.invoice_id IS DISTINCT FROM v_invoice_id THEN
    v_diff_parts := array_append(v_diff_parts, 'Linked bill updated');
  END IF;
  IF v_bill.notes IS DISTINCT FROM v_notes THEN
    v_diff_parts := array_append(v_diff_parts, 'Notes updated');
  END IF;

  IF array_length(v_diff_parts, 1) IS NULL THEN
    v_summary := 'Vendor bill details updated';
  ELSE
    v_summary := array_to_string(v_diff_parts, ' · ');
  END IF;

  v_changes := jsonb_build_object(
    'old_subtotal', COALESCE(v_bill.subtotal, v_bill.amount), 'new_subtotal', v_subtotal,
    'old_discount_amount', v_old_discount_amount, 'new_discount_amount', v_discount_amount,
    'old_amount', v_bill.amount, 'new_amount', v_amount,
    'old_date', v_bill.bill_date, 'new_date', v_bill_date,
    'old_due_date', v_bill.due_date, 'new_due_date', v_due_date,
    'old_description', v_bill.description, 'new_description', v_desc,
    'old_vendor_invoice_no', v_bill.vendor_invoice_no, 'new_vendor_invoice_no', v_vendor_inv_no,
    'items_changed', v_items_changed
  );

  INSERT INTO public.vendor_bill_events (
    business_id, vendor_bill_id, event_type, actor_member_id, amount, details, created_by, updated_by
  ) VALUES (
    v_biz_id, v_bill.id, 'EDITED', v_member_id, v_amount, v_changes, v_member_id, v_member_id
  );

  v_editor_name := app.append_edit_log(
    v_biz_id, 'VENDOR_BILL', v_bill.id, v_member_id, v_summary, v_changes
  );

  UPDATE public.vendor_bills
  SET
    vendor_id = v_vendor_id,
    vendor_invoice_no = v_vendor_inv_no,
    bill_date = v_bill_date,
    fy_label = public.fy_label(v_bill_date),
    due_date = v_due_date,
    invoice_id = v_invoice_id,
    description = v_desc,
    subtotal = v_subtotal,
    discount_type = v_discount_type,
    discount_value = v_discount_value,
    discount_amount = v_discount_amount,
    amount = v_amount,
    paid_amount = v_actual_paid,
    notes = v_notes,
    edit_count = COALESCE(edit_count, 0) + 1,
    last_edited_at = now(),
    last_edited_by = v_member_id,
    last_edited_by_name = v_editor_name,
    updated_at = now(),
    updated_by = v_member_id
  WHERE id = v_bill.id
  RETURNING * INTO v_bill;

  SELECT COALESCE(
    jsonb_agg(
      jsonb_build_object(
        'id', vbi.id,
        'description', vbi.description,
        'quantity', vbi.quantity,
        'rate', vbi.rate,
        'amount', vbi.amount
      )
      ORDER BY vbi.created_at ASC, vbi.id ASC
    ),
    '[]'::jsonb
  )
  INTO v_items_json
  FROM public.vendor_bill_items vbi
  WHERE vbi.vendor_bill_id = v_bill.id AND vbi.deleted_at IS NULL;

  RETURN to_jsonb(v_bill) || jsonb_build_object('items', v_items_json);
END;
$$;

REVOKE ALL ON FUNCTION public.update_vendor_bill(jsonb) FROM anon, public;
GRANT EXECUTE ON FUNCTION public.update_vendor_bill(jsonb) TO authenticated;


-- ----------------------------------------------------------------------------
-- 4. vendor_ledger(uuid, date, date): include subtotal, discount & items[]
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.vendor_ledger(
  p_vendor_id uuid,
  p_from_date date DEFAULT NULL,
  p_to_date date DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_biz_id uuid;
  v_role text;
  v_today date;
  v_vendor public.vendors%ROWTYPE;

  v_opening_balance numeric(14,2) := 0;
  v_total_billed numeric(14,2) := 0;
  v_total_allocated_in_period numeric(14,2) := 0;
  v_total_payments_out numeric(14,2) := 0;
  v_cash_paid numeric(14,2) := 0;
  v_bank_paid numeric(14,2) := 0;
  v_total_outstanding numeric(14,2) := 0;
  v_overdue_amount numeric(14,2) := 0;
  v_advance_balance numeric(14,2) := 0;
  v_closing_balance numeric(14,2) := 0;

  v_bills jsonb;
  v_payments jsonb;
  v_entries jsonb;
  v_advance_payments jsonb;
BEGIN
  v_biz_id := (SELECT app.current_business_id());
  v_role := (SELECT app.current_role());
  v_today := (SELECT app.today());

  IF v_biz_id IS NULL OR v_role NOT IN ('OWNER', 'ACCOUNTANT') THEN
    RAISE EXCEPTION 'FORBIDDEN' USING ERRCODE = 'P0001';
  END IF;

  SELECT * INTO v_vendor
  FROM public.vendors
  WHERE id = p_vendor_id AND business_id = v_biz_id AND deleted_at IS NULL;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'VENDOR_NOT_FOUND' USING ERRCODE = 'P0001';
  END IF;

  SELECT
    COALESCE(SUM(amount - paid_amount), 0),
    COALESCE(SUM(amount - paid_amount) FILTER (WHERE due_date IS NOT NULL AND due_date < v_today), 0)
  INTO v_total_outstanding, v_overdue_amount
  FROM public.vendor_bills
  WHERE business_id = v_biz_id
    AND vendor_id = p_vendor_id
    AND status = 'ACTIVE'
    AND deleted_at IS NULL;

  SELECT COALESCE(SUM(unallocated_amount), 0)
  INTO v_advance_balance
  FROM public.payments
  WHERE business_id = v_biz_id
    AND vendor_id = p_vendor_id
    AND deleted_at IS NULL
    AND unallocated_amount > 0;

  IF p_from_date IS NOT NULL THEN
    SELECT
      COALESCE((
        SELECT SUM(vb.amount)
        FROM public.vendor_bills vb
        WHERE vb.business_id = v_biz_id
          AND vb.vendor_id = p_vendor_id
          AND vb.status = 'ACTIVE'
          AND vb.deleted_at IS NULL
          AND vb.bill_date < p_from_date
      ), 0)
      -
      COALESCE((
        SELECT SUM(vpa.amount)
        FROM public.vendor_payment_allocations vpa
        JOIN public.vendor_bills vb ON vb.id = vpa.vendor_bill_id
        JOIN public.payments p ON p.id = vpa.payment_id
        WHERE vpa.business_id = v_biz_id
          AND vpa.vendor_id = p_vendor_id
          AND vpa.deleted_at IS NULL
          AND vb.status = 'ACTIVE'
          AND vb.deleted_at IS NULL
          AND p.deleted_at IS NULL
          AND (
            (vpa.allocation_type = 'PAYMENT' AND p.payment_date < p_from_date)
            OR (vpa.allocation_type = 'ADVANCE' AND vpa.applied_date < p_from_date)
          )
      ), 0)
    INTO v_opening_balance;
  END IF;

  SELECT COALESCE(SUM(vb.amount), 0)
  INTO v_total_billed
  FROM public.vendor_bills vb
  WHERE vb.business_id = v_biz_id
    AND vb.vendor_id = p_vendor_id
    AND vb.status = 'ACTIVE'
    AND vb.deleted_at IS NULL
    AND (p_from_date IS NULL OR vb.bill_date >= p_from_date)
    AND (p_to_date IS NULL OR vb.bill_date <= p_to_date);

  SELECT
    COALESCE(SUM(p.amount), 0),
    COALESCE(SUM(CASE WHEN p.mode = 'CASH' THEN p.amount ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN p.mode <> 'CASH' THEN p.amount ELSE 0 END), 0)
  INTO v_total_payments_out, v_cash_paid, v_bank_paid
  FROM public.payments p
  WHERE p.business_id = v_biz_id
    AND p.vendor_id = p_vendor_id
    AND p.deleted_at IS NULL
    AND (p_from_date IS NULL OR p.payment_date >= p_from_date)
    AND (p_to_date IS NULL OR p.payment_date <= p_to_date);

  SELECT COALESCE(SUM(vpa.amount), 0)
  INTO v_total_allocated_in_period
  FROM public.vendor_payment_allocations vpa
  JOIN public.vendor_bills vb ON vb.id = vpa.vendor_bill_id
  JOIN public.payments p ON p.id = vpa.payment_id
  WHERE vpa.business_id = v_biz_id
    AND vpa.vendor_id = p_vendor_id
    AND vpa.deleted_at IS NULL
    AND vb.status = 'ACTIVE'
    AND vb.deleted_at IS NULL
    AND p.deleted_at IS NULL
    AND (
      (vpa.allocation_type = 'PAYMENT' AND (p_from_date IS NULL OR p.payment_date >= p_from_date) AND (p_to_date IS NULL OR p.payment_date <= p_to_date))
      OR (vpa.allocation_type = 'ADVANCE' AND (p_from_date IS NULL OR vpa.applied_date >= p_from_date) AND (p_to_date IS NULL OR vpa.applied_date <= p_to_date))
    );

  v_closing_balance := v_opening_balance + v_total_billed - v_total_allocated_in_period;

  SELECT COALESCE(
    jsonb_agg(
      jsonb_build_object(
        'id', vb.id,
        'number', vb.number,
        'vendor_invoice_no', vb.vendor_invoice_no,
        'bill_date', vb.bill_date,
        'due_date', vb.due_date,
        'invoice_id', vb.invoice_id,
        'invoice_number', inv.number,
        'description', vb.description,
        'subtotal', COALESCE(NULLIF(vb.subtotal, 0), vb.amount),
        'discount_type', COALESCE(vb.discount_type, 'NONE'),
        'discount_value', COALESCE(vb.discount_value, 0),
        'discount_amount', COALESCE(vb.discount_amount, 0),
        'amount', vb.amount,
        'paid_amount', vb.paid_amount,
        'balance', (vb.amount - vb.paid_amount),
        'status', vb.status,
        'derived_status', CASE
          WHEN vb.status = 'CANCELLED' THEN 'CANCELLED'
          WHEN vb.paid_amount >= vb.amount THEN 'PAID'
          WHEN vb.due_date IS NOT NULL AND vb.due_date < v_today THEN 'OVERDUE'
          WHEN vb.paid_amount > 0 THEN 'PARTIAL'
          ELSE 'UNPAID'
        END,
        'cancel_reason', vb.cancel_reason,
        'notes', vb.notes,
        'edit_count', vb.edit_count,
        'last_edited_at', vb.last_edited_at,
        'last_edited_by_name', vb.last_edited_by_name,
        'created_at', vb.created_at,
        'items', COALESCE((
          SELECT jsonb_agg(
            jsonb_build_object(
              'id', vbi.id,
              'description', vbi.description,
              'quantity', vbi.quantity,
              'rate', vbi.rate,
              'amount', vbi.amount
            )
            ORDER BY vbi.created_at ASC, vbi.id ASC
          )
          FROM public.vendor_bill_items vbi
          WHERE vbi.vendor_bill_id = vb.id AND vbi.deleted_at IS NULL
        ), '[]'::jsonb)
      )
      ORDER BY vb.bill_date DESC, vb.created_at DESC
    ),
    '[]'::jsonb
  )
  INTO v_bills
  FROM public.vendor_bills vb
  LEFT JOIN public.invoices inv ON inv.id = vb.invoice_id
  WHERE vb.business_id = v_biz_id
    AND vb.vendor_id = p_vendor_id
    AND vb.deleted_at IS NULL
    AND (p_from_date IS NULL OR vb.bill_date >= p_from_date)
    AND (p_to_date IS NULL OR vb.bill_date <= p_to_date);

  SELECT COALESCE(
    jsonb_agg(
      jsonb_build_object(
        'id', p.id,
        'vendor_id', p.vendor_id,
        'number', p.number,
        'payment_date', p.payment_date,
        'payment_kind', p.payment_kind,
        'description', p.description,
        'amount', p.amount,
        'unallocated_amount', p.unallocated_amount,
        'mode', p.mode,
        'reference', p.reference,
        'bank_account_id', p.bank_account_id,
        'bank_name', COALESCE(ba.bank_name, p.bank_name),
        'bank_account_name', ba.account_name,
        'bank_account_number', ba.account_number,
        'invoice_id', p.invoice_id,
        'invoice_number', inv.number,
        'notes', p.notes,
        'edit_count', p.edit_count,
        'last_edited_at', p.last_edited_at,
        'last_edited_by_name', p.last_edited_by_name,
        'allocations', COALESCE((
          SELECT jsonb_agg(
            jsonb_build_object(
              'vendor_bill_id', vpa.vendor_bill_id,
              'bill_number', vb.number,
              'vendor_invoice_no', vb.vendor_invoice_no,
              'bill_description', vb.description,
              'allocation_type', vpa.allocation_type,
              'applied_date', vpa.applied_date,
              'amount', vpa.amount
            )
            ORDER BY vpa.created_at ASC
          )
          FROM public.vendor_payment_allocations vpa
          JOIN public.vendor_bills vb ON vb.id = vpa.vendor_bill_id
          WHERE vpa.payment_id = p.id AND vpa.deleted_at IS NULL
        ), '[]'::jsonb),
        'created_at', p.created_at
      )
      ORDER BY p.payment_date DESC, p.created_at DESC
    ),
    '[]'::jsonb
  )
  INTO v_payments
  FROM public.payments p
  LEFT JOIN public.invoices inv ON inv.id = p.invoice_id
  LEFT JOIN public.bank_accounts ba ON ba.id = p.bank_account_id
  WHERE p.business_id = v_biz_id
    AND p.vendor_id = p_vendor_id
    AND p.deleted_at IS NULL
    AND (p_from_date IS NULL OR p.payment_date >= p_from_date)
    AND (p_to_date IS NULL OR p.payment_date <= p_to_date);

  SELECT COALESCE(
    jsonb_agg(
      jsonb_build_object(
        'id', p.id,
        'number', p.number,
        'payment_date', p.payment_date,
        'amount', p.amount,
        'unallocated_amount', p.unallocated_amount,
        'mode', p.mode,
        'reference', p.reference,
        'notes', p.notes
      )
      ORDER BY p.payment_date ASC, p.created_at ASC
    ),
    '[]'::jsonb
  )
  INTO v_advance_payments
  FROM public.payments p
  WHERE p.business_id = v_biz_id
    AND p.vendor_id = p_vendor_id
    AND p.deleted_at IS NULL
    AND p.unallocated_amount > 0;

  WITH raw_entries AS (
    SELECT
      vb.id::text AS id,
      vb.bill_date AS txn_date,
      1 AS sort_ord,
      vb.created_at AS sort_ts,
      'BILL'::text AS entry_type,
      vb.number AS ref_no,
      vb.vendor_invoice_no AS external_ref,
      vb.description AS description,
      NULL::text AS mode,
      vb.amount AS debit_payable,
      0::numeric(14,2) AS credit_payable,
      0::numeric(14,2) AS cash_paid,
      0::numeric(14,2) AS advance_impact,
      vb.notes AS notes
    FROM public.vendor_bills vb
    WHERE vb.business_id = v_biz_id
      AND vb.vendor_id = p_vendor_id
      AND vb.status = 'ACTIVE'
      AND vb.deleted_at IS NULL
      AND (p_from_date IS NULL OR vb.bill_date >= p_from_date)
      AND (p_to_date IS NULL OR vb.bill_date <= p_to_date)

    UNION ALL

    SELECT
      p.id::text AS id,
      p.payment_date AS txn_date,
      2 AS sort_ord,
      p.created_at AS sort_ts,
      p.payment_kind AS entry_type,
      COALESCE(p.number, p.reference, 'PMT') AS ref_no,
      p.reference AS external_ref,
      CASE
        WHEN p.payment_kind = 'ADVANCE' THEN COALESCE(p.description, 'Vendor Advance Paid')
        WHEN p.payment_kind = 'BILL_PAYMENT' THEN COALESCE(p.description, 'Payment Against Bills')
        ELSE COALESCE(p.description, 'Direct Vendor Payment')
      END AS description,
      COALESCE(ba.bank_name, p.bank_name, p.mode) AS mode,
      0::numeric(14,2) AS debit_payable,
      CASE
        WHEN p.payment_kind = 'BILL_PAYMENT' THEN COALESCE((
          SELECT SUM(vpa.amount)
          FROM public.vendor_payment_allocations vpa
          JOIN public.vendor_bills vb ON vb.id = vpa.vendor_bill_id
          WHERE vpa.payment_id = p.id
            AND vpa.allocation_type = 'PAYMENT'
            AND vpa.deleted_at IS NULL
            AND vb.status = 'ACTIVE'
            AND vb.deleted_at IS NULL
        ), 0)
        ELSE 0::numeric(14,2)
      END AS credit_payable,
      p.amount AS cash_paid,
      CASE
        WHEN p.payment_kind = 'ADVANCE' THEN p.amount
        WHEN p.payment_kind = 'BILL_PAYMENT' THEN GREATEST(0, p.amount - COALESCE((
          SELECT SUM(vpa.amount)
          FROM public.vendor_payment_allocations vpa
          WHERE vpa.payment_id = p.id AND vpa.allocation_type = 'PAYMENT' AND vpa.deleted_at IS NULL
        ), 0))
        ELSE 0::numeric(14,2)
      END AS advance_impact,
      p.notes AS notes
    FROM public.payments p
    LEFT JOIN public.bank_accounts ba ON ba.id = p.bank_account_id
    WHERE p.business_id = v_biz_id
      AND p.vendor_id = p_vendor_id
      AND p.deleted_at IS NULL
      AND (p_from_date IS NULL OR p.payment_date >= p_from_date)
      AND (p_to_date IS NULL OR p.payment_date <= p_to_date)

    UNION ALL

    SELECT
      vpa.id::text AS id,
      vpa.applied_date AS txn_date,
      3 AS sort_ord,
      vpa.created_at AS sort_ts,
      'ADVANCE_APPLIED'::text AS entry_type,
      vb.number AS ref_no,
      p.number AS external_ref,
      'Advance Adjusted · ' || vb.number || COALESCE(' (from ' || p.number || ')', '') AS description,
      'ADVANCE'::text AS mode,
      0::numeric(14,2) AS debit_payable,
      vpa.amount AS credit_payable,
      0::numeric(14,2) AS cash_paid,
      -vpa.amount AS advance_impact,
      NULL::text AS notes
    FROM public.vendor_payment_allocations vpa
    JOIN public.vendor_bills vb ON vb.id = vpa.vendor_bill_id
    JOIN public.payments p ON p.id = vpa.payment_id
    WHERE vpa.business_id = v_biz_id
      AND vpa.vendor_id = p_vendor_id
      AND vpa.allocation_type = 'ADVANCE'
      AND vpa.deleted_at IS NULL
      AND vb.status = 'ACTIVE'
      AND vb.deleted_at IS NULL
      AND p.deleted_at IS NULL
      AND (p_from_date IS NULL OR vpa.applied_date >= p_from_date)
      AND (p_to_date IS NULL OR vpa.applied_date <= p_to_date)
  ),
  ordered AS (
    SELECT
      re.*,
      v_opening_balance + SUM(re.debit_payable - re.credit_payable) OVER (
        ORDER BY re.txn_date ASC, re.sort_ord ASC, re.sort_ts ASC, re.id ASC
        ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
      ) AS running_balance
    FROM raw_entries re
    ORDER BY re.txn_date DESC, re.sort_ord DESC, re.sort_ts DESC, re.id DESC
  )
  SELECT COALESCE(jsonb_agg(to_jsonb(o.*)), '[]'::jsonb)
  INTO v_entries
  FROM ordered o;

  RETURN jsonb_build_object(
    'vendor', jsonb_build_object(
      'id', v_vendor.id,
      'name', v_vendor.name,
      'type', v_vendor.type,
      'mobile', v_vendor.mobile,
      'whatsapp', v_vendor.whatsapp,
      'email', v_vendor.email,
      'address', v_vendor.address,
      'city', v_vendor.city,
      'notes', v_vendor.notes,
      'possible_duplicate', v_vendor.possible_duplicate
    ),
    'from_date', p_from_date,
    'to_date', p_to_date,
    'opening_balance', v_opening_balance,
    'closing_balance', v_closing_balance,
    'total_billed', v_total_billed,
    'total_paid', v_total_payments_out,
    'total_allocated_paid', v_total_allocated_in_period,
    'cash_paid', v_cash_paid,
    'bank_paid', v_bank_paid,
    'total_payable', v_total_outstanding,
    'outstanding_balance', v_total_outstanding,
    'overdue_amount', v_overdue_amount,
    'advance_balance', v_advance_balance,
    'bills', v_bills,
    'payments', v_payments,
    'advance_payments', v_advance_payments,
    'entries', v_entries
  );
END;
$$;

REVOKE ALL ON FUNCTION public.vendor_ledger(uuid, date, date) FROM anon, public;
GRANT EXECUTE ON FUNCTION public.vendor_ledger(uuid, date, date) TO authenticated;


-- ----------------------------------------------------------------------------
-- 5. HARDENED update_invoice: keep job_type_name, amount, commission & allow
--    spelling fixes cleanly on progressed/completed jobs
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.update_invoice(
  p_invoice_id uuid,
  payload jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_biz_id uuid;
  v_member_id uuid;
  v_role text;
  v_inv public.invoices%ROWTYPE;

  v_customer_id uuid;
  v_party_name text;
  v_party_mobile text;
  v_walk_in jsonb;
  v_force_new_customer boolean := false;

  v_invoice_date date;
  v_due_date date;
  v_notes text;

  v_items jsonb;
  v_item jsonb;
  v_item_id uuid;
  v_item_service_id uuid;
  v_service_id uuid;
  v_service_row public.services%ROWTYPE;
  v_job_type_name text;
  v_step_row record;
  v_job_id uuid;
  v_existing_job record;
  v_keep_existing_job boolean := false;
  v_job_staff_id uuid;
  v_comm_percent numeric(5,2);
  v_deadline_date date;
  v_kept_item_ids uuid[] := ARRAY[]::uuid[];

  v_subtotal numeric(14,2) := 0;
  v_line_amount numeric(14,2);
  v_qty numeric;
  v_rate numeric(14,2);

  v_discount_type text;
  v_discount_value numeric(14,2);
  v_discount_amount numeric(14,2) := 0;
  v_total numeric(14,2);

  v_alloc_count int := 0;
  v_alloc_sum numeric(14,2) := 0;
  v_single_rcpt record;
  v_is_exclusive_single_rcpt boolean := false;
  v_other_alloc_exists boolean := false;

  v_paid jsonb;
  v_new_paid numeric(14,2);
  v_new_mode text;
  v_new_bank_id uuid := NULL;
  v_new_bank_name text := NULL;
  v_final_paid numeric(14,2);
  v_final_mode text := NULL;
  v_final_bank_id uuid := NULL;
  v_final_bank_name text := NULL;
  v_receipt_number text;
  v_receipt_id uuid;
  v_last_updated_at timestamptz;

  v_old_party text;
  v_old_total numeric(14,2);
  v_old_paid numeric(14,2);
  v_old_date date;
  v_old_due date;
  v_old_notes text;
  v_old_discount_amount numeric(14,2);
  v_old_rcpt_mode text := NULL;
  v_old_rcpt_bank_id uuid := NULL;
  v_old_rcpt_bank_name text := NULL;
  v_old_items_sig jsonb := '[]'::jsonb;
  v_new_items_sig jsonb := '[]'::jsonb;
  v_items_changed boolean := false;
  v_old_mode_label text;
  v_new_mode_label text;

  v_diff_parts text[] := ARRAY[]::text[];
  v_summary text;
  v_editor_name text;
  i int;
BEGIN
  v_biz_id := (SELECT app.current_business_id());
  v_member_id := (SELECT app.current_member_id());
  v_role := (SELECT app.current_role());

  IF v_biz_id IS NULL OR v_member_id IS NULL THEN
    RAISE EXCEPTION 'UNAUTHORIZED' USING ERRCODE = 'P0001';
  END IF;

  SELECT * INTO v_inv
  FROM public.invoices
  WHERE id = p_invoice_id AND business_id = v_biz_id AND deleted_at IS NULL
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'INVOICE_NOT_FOUND' USING ERRCODE = 'P0001';
  END IF;

  IF v_role NOT IN ('OWNER', 'ACCOUNTANT') AND v_inv.created_by <> v_member_id THEN
    RAISE EXCEPTION 'FORBIDDEN' USING ERRCODE = 'P0001';
  END IF;

  IF UPPER(v_inv.status) = 'CANCELLED' THEN
    RAISE EXCEPTION 'CANNOT_EDIT_CANCELLED_INVOICE' USING ERRCODE = 'P0001';
  END IF;

  IF payload ? 'last_updated_at' AND payload->>'last_updated_at' IS NOT NULL AND payload->>'last_updated_at' <> '' THEN
    v_last_updated_at := (payload->>'last_updated_at')::timestamptz;
    IF date_trunc('milliseconds', v_inv.updated_at) > date_trunc('milliseconds', v_last_updated_at) THEN
      RAISE EXCEPTION 'CONFLICT_DETECTED' USING ERRCODE = 'P0001',
        DETAIL = jsonb_build_object(
          'message', 'Invoice was modified on another device since you loaded it.',
          'db_updated_at', v_inv.updated_at,
          'your_updated_at', v_last_updated_at
        )::text;
    END IF;
  END IF;

  v_old_party := v_inv.party_name;
  v_old_total := v_inv.total;
  v_old_paid := v_inv.paid_amount;
  v_old_date := v_inv.invoice_date;
  v_old_due := v_inv.due_date;
  v_old_notes := NULLIF(TRIM(COALESCE(v_inv.notes, '')), '');
  v_old_discount_amount := COALESCE(v_inv.discount_amount, 0);

  SELECT COALESCE(
    jsonb_agg(
      jsonb_build_object(
        'description', TRIM(COALESCE(ii.description, '')),
        'quantity', ROUND(COALESCE(ii.quantity, 1), 2),
        'rate', ROUND(COALESCE(ii.rate, 0), 2),
        'is_job', COALESCE(ii.is_job, false),
        'applicant_name', NULLIF(TRIM(COALESCE(ii.applicant_name, '')), '')
      )
      ORDER BY ii.created_at ASC, ii.id ASC
    ),
    '[]'::jsonb
  )
  INTO v_old_items_sig
  FROM public.invoice_items ii
  WHERE ii.invoice_id = p_invoice_id AND ii.deleted_at IS NULL;

  v_invoice_date := COALESCE(NULLIF(TRIM(COALESCE(payload->>'invoice_date', '')), '')::date, v_inv.invoice_date);
  v_due_date := COALESCE(NULLIF(TRIM(COALESCE(payload->>'due_date', '')), '')::date, v_inv.due_date);
  v_notes := CASE WHEN payload ? 'notes' THEN NULLIF(TRIM(COALESCE(payload->>'notes', '')), '') ELSE v_old_notes END;

  IF payload ? 'customer_id' AND payload->>'customer_id' IS NOT NULL AND payload->>'customer_id' <> '' THEN
    v_customer_id := (payload->>'customer_id')::uuid;
    SELECT name, mobile INTO v_party_name, v_party_mobile
    FROM public.customers
    WHERE id = v_customer_id AND business_id = v_biz_id AND deleted_at IS NULL
    FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'CUSTOMER_NOT_FOUND' USING ERRCODE = 'P0001';
    END IF;
  ELSIF payload ? 'walk_in' AND payload->'walk_in' IS NOT NULL THEN
    v_walk_in := payload->'walk_in';
    v_party_name := TRIM(COALESCE(v_walk_in->>'name', ''));
    v_party_mobile := REGEXP_REPLACE(COALESCE(v_walk_in->>'mobile', ''), '[^0-9]', '', 'g');
    IF LENGTH(v_party_mobile) = 12 AND v_party_mobile LIKE '91%' THEN
      v_party_mobile := SUBSTRING(v_party_mobile FROM 3);
    ELSIF LENGTH(v_party_mobile) = 11 AND v_party_mobile LIKE '0%' THEN
      v_party_mobile := SUBSTRING(v_party_mobile FROM 2);
    END IF;
    v_party_mobile := NULLIF(v_party_mobile, '');

    IF v_party_name = '' AND v_party_mobile IS NULL THEN
      v_customer_id := NULL;
      v_party_name := 'Walk-in';
      v_party_mobile := NULL;
    ELSE
      IF v_party_name = '' THEN
        v_party_name := 'Walk-in';
      END IF;
      v_customer_id := NULL;
      v_force_new_customer := COALESCE((payload->>'force_new_customer')::boolean, false);
      IF NOT v_force_new_customer AND v_party_mobile IS NOT NULL THEN
        SELECT id INTO v_customer_id
        FROM public.customers
        WHERE business_id = v_biz_id AND mobile = v_party_mobile AND deleted_at IS NULL
        LIMIT 1;
      END IF;
      IF v_customer_id IS NULL THEN
        INSERT INTO public.customers (
          business_id, name, mobile, whatsapp, type, possible_duplicate, created_by, updated_by
        ) VALUES (
          v_biz_id, v_party_name, v_party_mobile, v_party_mobile, 'WALK_IN', false, v_member_id, v_member_id
        ) RETURNING id INTO v_customer_id;
      END IF;
    END IF;
  ELSE
    v_customer_id := v_inv.customer_id;
    v_party_name := COALESCE(NULLIF(TRIM(COALESCE(payload->>'party_name', '')), ''), v_inv.party_name);
    v_party_mobile := CASE
      WHEN payload ? 'party_mobile' THEN NULLIF(TRIM(COALESCE(payload->>'party_mobile', '')), '')
      ELSE v_inv.party_mobile
    END;
  END IF;

  v_items := payload->'items';
  IF v_items IS NOT NULL AND jsonb_array_length(v_items) > 0 THEN
    FOR i IN 0 .. jsonb_array_length(v_items) - 1 LOOP
      v_item := v_items->i;
      v_qty := COALESCE((v_item->>'quantity')::numeric, 1);

      IF v_qty < 0.01 THEN
        RAISE EXCEPTION 'INVALID_QUANTITY_MIN' USING ERRCODE = 'P0001', DETAIL = 'Quantity must be at least 0.01';
      END IF;
      IF scale(v_qty) > 2 OR ROUND(v_qty, 2) <> v_qty THEN
        RAISE EXCEPTION 'INVALID_QUANTITY_PRECISION' USING ERRCODE = 'P0001', DETAIL = 'Quantity cannot have more than 2 decimal places';
      END IF;

      v_rate := COALESCE((v_item->>'rate')::numeric, 0);
      v_line_amount := ROUND(v_qty * v_rate, 2);
      v_subtotal := v_subtotal + v_line_amount;
    END LOOP;
  ELSE
    v_subtotal := v_inv.subtotal;
  END IF;

  v_discount_type := UPPER(COALESCE(payload->>'discount_type', v_inv.discount_type));
  v_discount_value := COALESCE((payload->>'discount_value')::numeric, v_inv.discount_value);

  IF v_discount_type = 'FLAT' THEN
    v_discount_amount := ROUND(LEAST(GREATEST(v_discount_value, 0), v_subtotal), 2);
  ELSIF v_discount_type = 'PERCENT' THEN
    v_discount_amount := ROUND((v_subtotal * LEAST(GREATEST(v_discount_value, 0), 100)) / 100, 2);
  ELSE
    v_discount_type := 'NONE';
    v_discount_value := 0;
    v_discount_amount := 0;
  END IF;

  v_total := ROUND(GREATEST(0, v_subtotal - v_discount_amount), 2);

  SELECT COUNT(*)::int, COALESCE(SUM(ra.amount), 0)
  INTO v_alloc_count, v_alloc_sum
  FROM public.receipt_allocations ra
  JOIN public.receipts r ON r.id = ra.receipt_id
  WHERE ra.invoice_id = p_invoice_id
    AND ra.deleted_at IS NULL
    AND r.deleted_at IS NULL;

  IF v_alloc_count = 1 THEN
    SELECT
      r.id, r.amount, r.kind, r.unallocated_amount, r.reference,
      r.mode, r.bank_account_id, COALESCE(ba.bank_name, r.bank_name) AS resolved_bank_name,
      ra.id AS allocation_id, ra.amount AS alloc_amount
    INTO v_single_rcpt
    FROM public.receipt_allocations ra
    JOIN public.receipts r ON r.id = ra.receipt_id
    LEFT JOIN public.bank_accounts ba ON ba.id = r.bank_account_id
    WHERE ra.invoice_id = p_invoice_id
      AND ra.deleted_at IS NULL
      AND r.deleted_at IS NULL
    ORDER BY ra.created_at ASC
    LIMIT 1;

    v_old_rcpt_mode := v_single_rcpt.mode;
    v_old_rcpt_bank_id := v_single_rcpt.bank_account_id;
    v_old_rcpt_bank_name := v_single_rcpt.resolved_bank_name;

    SELECT EXISTS (
      SELECT 1 FROM public.receipt_allocations ra2
      WHERE ra2.receipt_id = v_single_rcpt.id
        AND ra2.invoice_id <> p_invoice_id
        AND ra2.deleted_at IS NULL
    ) INTO v_other_alloc_exists;

    v_is_exclusive_single_rcpt :=
      NOT v_other_alloc_exists
      AND v_single_rcpt.kind = 'INVOICE_PAYMENT'
      AND COALESCE(v_single_rcpt.unallocated_amount, 0) = 0
      AND v_single_rcpt.amount = v_single_rcpt.alloc_amount;
  END IF;

  IF v_alloc_count > 0 AND NOT v_is_exclusive_single_rcpt AND v_customer_id IS DISTINCT FROM v_inv.customer_id THEN
    RAISE EXCEPTION 'CANNOT_CHANGE_CUSTOMER_WITH_RECEIPTS' USING ERRCODE = 'P0001';
  END IF;

  v_final_paid := v_alloc_sum;
  v_final_mode := v_old_rcpt_mode;
  v_final_bank_id := v_old_rcpt_bank_id;
  v_final_bank_name := v_old_rcpt_bank_name;
  v_paid := payload->'paid';

  IF v_paid IS NOT NULL AND (v_paid->>'amount') IS NOT NULL THEN
    v_new_paid := ROUND(GREATEST(COALESCE((v_paid->>'amount')::numeric, 0), 0), 2);
    v_new_mode := UPPER(COALESCE(NULLIF(TRIM(COALESCE(v_paid->>'mode', '')), ''), 'CASH'));

    IF v_new_paid > v_total THEN
      RAISE EXCEPTION 'PAID_EXCEEDS_TOTAL' USING ERRCODE = 'P0001';
    END IF;

    IF v_alloc_count = 0 OR v_is_exclusive_single_rcpt THEN
      IF v_new_mode = 'CASH' THEN
        v_new_bank_id := NULL;
        v_new_bank_name := NULL;
      ELSE
        IF v_paid->>'bank_account_id' IS NOT NULL AND v_paid->>'bank_account_id' <> '' THEN
          v_new_bank_id := (v_paid->>'bank_account_id')::uuid;
          SELECT bank_name INTO v_new_bank_name
          FROM public.bank_accounts
          WHERE id = v_new_bank_id AND business_id = v_biz_id AND deleted_at IS NULL;
        END IF;
        IF v_new_bank_name IS NULL THEN
          v_new_bank_name := NULLIF(TRIM(COALESCE(v_paid->>'bank_name', '')), '');
        END IF;
      END IF;

      IF v_is_exclusive_single_rcpt THEN
        IF v_new_paid = 0 THEN
          UPDATE public.receipt_allocations
          SET deleted_at = now(), deleted_by = v_member_id, updated_at = now(), updated_by = v_member_id
          WHERE id = v_single_rcpt.allocation_id;

          UPDATE public.receipts
          SET deleted_at = now(), deleted_by = v_member_id, updated_at = now(), updated_by = v_member_id
          WHERE id = v_single_rcpt.id;

          v_final_paid := 0;
          v_final_mode := NULL;
          v_final_bank_id := NULL;
          v_final_bank_name := NULL;
        ELSE
          UPDATE public.receipts
          SET amount = v_new_paid,
              mode = v_new_mode,
              receipt_date = v_invoice_date,
              fy_label = public.fy_label(v_invoice_date),
              customer_id = v_customer_id,
              bank_account_id = v_new_bank_id,
              bank_name = v_new_bank_name,
              reference = CASE WHEN v_paid ? 'reference' THEN NULLIF(TRIM(COALESCE(v_paid->>'reference', '')), '') ELSE reference END,
              updated_at = now(),
              updated_by = v_member_id
          WHERE id = v_single_rcpt.id;

          UPDATE public.receipt_allocations
          SET amount = v_new_paid,
              updated_at = now(),
              updated_by = v_member_id
          WHERE id = v_single_rcpt.allocation_id;

          v_final_paid := v_new_paid;
          v_final_mode := v_new_mode;
          v_final_bank_id := v_new_bank_id;
          v_final_bank_name := v_new_bank_name;
        END IF;
      ELSIF v_new_paid > 0 THEN
        v_receipt_number := public.next_receipt_number(v_biz_id, public.fy_label(v_invoice_date));
        INSERT INTO public.receipts (
          business_id, number, fy_label, receipt_date, customer_id, amount,
          mode, reference, kind, unallocated_amount, notes, bank_account_id, bank_name,
          created_by, updated_by
        ) VALUES (
          v_biz_id, v_receipt_number, public.fy_label(v_invoice_date), v_invoice_date, v_customer_id, v_new_paid,
          v_new_mode, v_paid->>'reference', 'INVOICE_PAYMENT', 0, 'Payment for Bill #' || v_inv.number,
          v_new_bank_id, v_new_bank_name, v_member_id, v_member_id
        ) RETURNING id INTO v_receipt_id;

        INSERT INTO public.receipt_allocations (
          business_id, receipt_id, invoice_id, amount, created_by, updated_by
        ) VALUES (
          v_biz_id, v_receipt_id, p_invoice_id, v_new_paid, v_member_id, v_member_id
        );
        v_final_paid := v_new_paid;
        v_final_mode := v_new_mode;
        v_final_bank_id := v_new_bank_id;
        v_final_bank_name := v_new_bank_name;
      END IF;
    ELSE
      IF v_total < v_alloc_sum THEN
        RAISE EXCEPTION 'PAID_EXCEEDS_TOTAL' USING ERRCODE = 'P0001';
      END IF;
      v_final_paid := v_alloc_sum;
    END IF;
  ELSE
    IF v_total < v_alloc_sum THEN
      RAISE EXCEPTION 'PAID_EXCEEDS_TOTAL' USING ERRCODE = 'P0001';
    END IF;
    IF v_is_exclusive_single_rcpt AND (v_customer_id IS DISTINCT FROM v_inv.customer_id OR v_invoice_date IS DISTINCT FROM v_inv.invoice_date) THEN
      UPDATE public.receipts
      SET customer_id = v_customer_id,
          receipt_date = v_invoice_date,
          fy_label = public.fy_label(v_invoice_date),
          updated_at = now(),
          updated_by = v_member_id
      WHERE id = v_single_rcpt.id;
    END IF;
  END IF;

  IF (v_total - v_final_paid) > 0 AND v_customer_id IS NULL THEN
    IF COALESCE(TRIM(v_party_name), '') IN ('', 'Walk-in') OR COALESCE(TRIM(v_party_mobile), '') = '' THEN
      RAISE EXCEPTION 'CUSTOMER_REQUIRED_FOR_DUE' USING ERRCODE = 'P0001';
    END IF;
  END IF;

  IF v_items IS NOT NULL AND jsonb_array_length(v_items) > 0 THEN
    FOR v_existing_job IN
      SELECT
        j.id AS job_id,
        j.invoice_item_id,
        j.service_id,
        j.status AS job_status
      FROM public.jobs j
      JOIN public.invoice_items ii ON ii.id = j.invoice_item_id
      WHERE j.invoice_id = p_invoice_id
        AND j.deleted_at IS NULL
        AND (
          j.status = 'COMPLETED'
          OR EXISTS (
            SELECT 1 FROM public.job_steps js
            WHERE js.job_id = j.id AND js.ticked = true
          )
        )
    LOOP
      IF NOT EXISTS (
        SELECT 1
        FROM jsonb_array_elements(v_items) elem
        WHERE (elem->>'id') IS NOT NULL
          AND (elem->>'id') <> ''
          AND (elem->>'id')::uuid = v_existing_job.invoice_item_id
      ) THEN
        RAISE EXCEPTION 'JOB_HAS_PROGRESS' USING ERRCODE = 'P0001',
          DETAIL = 'Cannot remove a job item that already has ticked steps or is completed.';
      END IF;
    END LOOP;

    FOR i IN 0 .. jsonb_array_length(v_items) - 1 LOOP
      v_item := v_items->i;
      v_keep_existing_job := false;
      v_qty := COALESCE((v_item->>'quantity')::numeric, 1);
      v_rate := COALESCE((v_item->>'rate')::numeric, 0);
      v_line_amount := ROUND(v_qty * v_rate, 2);

      v_item_service_id := NULL;
      IF (v_item->>'service_id') IS NOT NULL AND (v_item->>'service_id') <> '' THEN
        SELECT s.id INTO v_item_service_id
        FROM public.services s
        WHERE s.id = (v_item->>'service_id')::uuid AND s.business_id = v_biz_id;
      END IF;

      v_item_id := NULL;
      IF (v_item->>'id') IS NOT NULL AND (v_item->>'id') <> '' THEN
        SELECT ii.id INTO v_item_id
        FROM public.invoice_items ii
        WHERE ii.id = (v_item->>'id')::uuid AND ii.invoice_id = p_invoice_id;
      END IF;

      IF v_item_id IS NOT NULL THEN
        SELECT
          j.id AS job_id,
          j.status AS job_status,
          j.service_id AS job_service_id,
          EXISTS (SELECT 1 FROM public.job_steps js WHERE js.job_id = j.id AND js.ticked = true) AS has_ticked
        INTO v_existing_job
        FROM public.jobs j
        WHERE j.invoice_item_id = v_item_id AND j.deleted_at IS NULL
        LIMIT 1;

        IF FOUND AND v_existing_job.job_id IS NOT NULL AND (v_existing_job.has_ticked OR v_existing_job.job_status = 'COMPLETED') THEN
          v_keep_existing_job := true;
          IF COALESCE((v_item->>'is_job')::boolean, false) = false
             OR (v_item_service_id IS NOT NULL AND v_existing_job.job_service_id IS DISTINCT FROM v_item_service_id) THEN
            RAISE EXCEPTION 'JOB_HAS_PROGRESS' USING ERRCODE = 'P0001';
          END IF;

          UPDATE public.invoice_items
          SET description = COALESCE(NULLIF(TRIM(COALESCE(v_item->>'description', '')), ''), description),
              quantity = v_qty,
              rate = v_rate,
              amount = v_line_amount,
              applicant_name = v_item->>'applicant_name',
              updated_at = now(),
              updated_by = v_member_id
          WHERE id = v_item_id;

          UPDATE public.jobs
          SET job_type_name = CASE
                WHEN v_existing_job.job_service_id IS NULL
                  THEN COALESCE(NULLIF(TRIM(COALESCE(v_item->>'description', '')), ''), job_type_name)
                ELSE job_type_name
              END,
              applicant_name = v_item->>'applicant_name',
              party_name = v_party_name,
              party_mobile = v_party_mobile,
              amount = v_line_amount,
              updated_at = now(),
              updated_by = v_member_id
          WHERE id = v_existing_job.job_id;

          UPDATE public.commission_entries
          SET base_amount = v_line_amount,
              amount = ROUND(v_line_amount * percent / 100.0, 2),
              updated_at = now(),
              updated_by = v_member_id
          WHERE job_id = v_existing_job.job_id
            AND status <> 'CANCELLED';

        ELSIF FOUND AND v_existing_job.job_id IS NOT NULL
              AND COALESCE((v_item->>'is_job')::boolean, false) = true
              AND (v_existing_job.job_service_id IS NOT DISTINCT FROM v_item_service_id OR v_item_service_id IS NULL) THEN
          v_keep_existing_job := true;

          UPDATE public.invoice_items
          SET description = COALESCE(NULLIF(TRIM(COALESCE(v_item->>'description', '')), ''), description),
              quantity = v_qty,
              rate = v_rate,
              amount = v_line_amount,
              applicant_name = v_item->>'applicant_name',
              updated_at = now(),
              updated_by = v_member_id
          WHERE id = v_item_id;

          UPDATE public.jobs
          SET job_type_name = CASE
                WHEN v_existing_job.job_service_id IS NULL
                  THEN COALESCE(NULLIF(TRIM(COALESCE(v_item->>'description', '')), ''), job_type_name)
                ELSE job_type_name
              END,
              applicant_name = v_item->>'applicant_name',
              party_name = v_party_name,
              party_mobile = v_party_mobile,
              amount = v_line_amount,
              deadline_date = deadline_date + (v_invoice_date - v_old_date),
              updated_at = now(),
              updated_by = v_member_id
          WHERE id = v_existing_job.job_id;

          UPDATE public.commission_entries
          SET base_amount = v_line_amount,
              amount = ROUND(v_line_amount * percent / 100.0, 2),
              updated_at = now(),
              updated_by = v_member_id
          WHERE job_id = v_existing_job.job_id
            AND status <> 'CANCELLED';
        ELSE
          IF FOUND AND v_existing_job.job_id IS NOT NULL THEN
            DELETE FROM public.job_step_events WHERE job_step_id IN (SELECT id FROM public.job_steps WHERE job_id = v_existing_job.job_id);
            DELETE FROM public.job_steps WHERE job_id = v_existing_job.job_id;
            DELETE FROM public.commission_entries WHERE job_id = v_existing_job.job_id;
            DELETE FROM public.jobs WHERE id = v_existing_job.job_id;
          END IF;

          UPDATE public.invoice_items
          SET service_id = v_item_service_id,
              description = COALESCE(v_item->>'description', 'Item'),
              quantity = v_qty,
              rate = v_rate,
              amount = v_line_amount,
              is_job = COALESCE((v_item->>'is_job')::boolean, false),
              applicant_name = v_item->>'applicant_name',
              updated_at = now(),
              updated_by = v_member_id
          WHERE id = v_item_id;
        END IF;
      ELSE
        INSERT INTO public.invoice_items (
          business_id, invoice_id, service_id, description, quantity, rate, amount,
          is_job, applicant_name, created_by, updated_by
        ) VALUES (
          v_biz_id, p_invoice_id, v_item_service_id, COALESCE(v_item->>'description', 'Item'),
          v_qty, v_rate, v_line_amount, COALESCE((v_item->>'is_job')::boolean, false),
          v_item->>'applicant_name', v_member_id, v_member_id
        ) RETURNING id INTO v_item_id;
      END IF;

      v_kept_item_ids := array_append(v_kept_item_ids, v_item_id);

      IF COALESCE((v_item->>'is_job')::boolean, false) = true AND NOT v_keep_existing_job THEN
        v_service_id := NULL;
        v_job_type_name := COALESCE(v_item->>'description', 'Service Job');
        v_deadline_date := v_invoice_date + 15;
        v_comm_percent := 0;

        IF v_item_service_id IS NOT NULL THEN
          SELECT * INTO v_service_row FROM public.services WHERE id = v_item_service_id;
          IF FOUND THEN
            v_service_id := v_service_row.id;
            v_job_type_name := v_service_row.name;
            v_deadline_date := v_invoice_date + COALESCE(v_service_row.deadline_days, 15);
            v_comm_percent := COALESCE(v_service_row.commission_percent, 0);
          END IF;
        END IF;

        IF v_service_id IS NULL THEN
          SELECT * INTO v_service_row
          FROM public.services
          WHERE business_id = v_biz_id
            AND LOWER(TRIM(name)) = LOWER(TRIM(COALESCE(v_item->>'description', 'Service Job')))
            AND deleted_at IS NULL
          LIMIT 1;
          IF FOUND THEN
            v_service_id := v_service_row.id;
            v_job_type_name := v_service_row.name;
            v_deadline_date := v_invoice_date + COALESCE(v_service_row.deadline_days, 15);
            v_comm_percent := COALESCE(v_service_row.commission_percent, 0);
          END IF;
        END IF;

        v_job_staff_id := CASE WHEN v_role = 'STAFF' THEN v_member_id ELSE NULL END;

        INSERT INTO public.jobs (
          business_id, invoice_id, invoice_item_id, service_id, job_type_name,
          party_name, party_mobile, applicant_name, amount, deadline_date,
          assigned_staff_id, commission_percent, status, created_by, updated_by
        ) VALUES (
          v_biz_id, p_invoice_id, v_item_id, v_service_id, v_job_type_name,
          v_party_name, v_party_mobile, v_item->>'applicant_name', v_line_amount,
          v_deadline_date, v_job_staff_id, v_comm_percent, 'IN_PROGRESS',
          v_member_id, v_member_id
        ) RETURNING id INTO v_job_id;

        IF v_job_staff_id IS NOT NULL AND v_comm_percent > 0 THEN
          INSERT INTO public.commission_entries (
            business_id, job_id, staff_id, base_amount, percent, amount, status, created_by, updated_by
          ) VALUES (
            v_biz_id, v_job_id, v_job_staff_id, v_line_amount, v_comm_percent,
            ROUND(v_line_amount * v_comm_percent / 100.0, 2), 'UPCOMING', v_member_id, v_member_id
          )
          ON CONFLICT (job_id) DO NOTHING;
        END IF;

        IF v_service_id IS NOT NULL THEN
          FOR v_step_row IN
            SELECT position, name, whatsapp_message
            FROM public.job_type_steps
            WHERE service_id = v_service_id AND business_id = v_biz_id
            ORDER BY position ASC
          LOOP
            INSERT INTO public.job_steps (
              business_id, job_id, position, name, whatsapp_message, ticked, created_by, updated_by
            ) VALUES (
              v_biz_id, v_job_id, v_step_row.position, v_step_row.name,
              v_step_row.whatsapp_message, false, v_member_id, v_member_id
            );
          END LOOP;
        END IF;
      END IF;
    END LOOP;

    DELETE FROM public.job_step_events
    WHERE job_step_id IN (
      SELECT js.id FROM public.job_steps js
      JOIN public.jobs j ON j.id = js.job_id
      WHERE j.invoice_id = p_invoice_id AND NOT (j.invoice_item_id = ANY(v_kept_item_ids))
    );
    DELETE FROM public.job_steps
    WHERE job_id IN (
      SELECT j.id FROM public.jobs j
      WHERE j.invoice_id = p_invoice_id AND NOT (j.invoice_item_id = ANY(v_kept_item_ids))
    );
    DELETE FROM public.commission_entries
    WHERE job_id IN (
      SELECT j.id FROM public.jobs j
      WHERE j.invoice_id = p_invoice_id AND NOT (j.invoice_item_id = ANY(v_kept_item_ids))
    );
    DELETE FROM public.jobs
    WHERE invoice_id = p_invoice_id AND NOT (invoice_item_id = ANY(v_kept_item_ids));

    DELETE FROM public.invoice_items
    WHERE invoice_id = p_invoice_id AND NOT (id = ANY(v_kept_item_ids));

    SELECT COALESCE(
      jsonb_agg(
        jsonb_build_object(
          'description', TRIM(COALESCE(ii.description, '')),
          'quantity', ROUND(COALESCE(ii.quantity, 1), 2),
          'rate', ROUND(COALESCE(ii.rate, 0), 2),
          'is_job', COALESCE(ii.is_job, false),
          'applicant_name', NULLIF(TRIM(COALESCE(ii.applicant_name, '')), '')
        )
        ORDER BY ii.created_at ASC, ii.id ASC
      ),
      '[]'::jsonb
    )
    INTO v_new_items_sig
    FROM public.invoice_items ii
    WHERE ii.invoice_id = p_invoice_id AND ii.deleted_at IS NULL;

    v_items_changed := (v_old_items_sig IS DISTINCT FROM v_new_items_sig);
  ELSE
    UPDATE public.jobs
    SET party_name = v_party_name,
        party_mobile = v_party_mobile,
        updated_at = now(),
        updated_by = v_member_id
    WHERE invoice_id = p_invoice_id AND deleted_at IS NULL;
  END IF;

  IF v_old_party IS DISTINCT FROM v_party_name THEN
    v_diff_parts := array_append(v_diff_parts, 'Customer: ' || COALESCE(v_old_party, 'Walk-in') || ' → ' || COALESCE(v_party_name, 'Walk-in'));
  END IF;
  IF v_old_date IS DISTINCT FROM v_invoice_date THEN
    v_diff_parts := array_append(v_diff_parts, 'Date: ' || TO_CHAR(v_old_date, 'DD Mon YYYY') || ' → ' || TO_CHAR(v_invoice_date, 'DD Mon YYYY'));
  END IF;
  IF v_old_due IS DISTINCT FROM v_due_date THEN
    v_diff_parts := array_append(v_diff_parts, 'Due Date: ' || TO_CHAR(v_old_due, 'DD Mon YYYY') || ' → ' || TO_CHAR(v_due_date, 'DD Mon YYYY'));
  END IF;
  IF v_items_changed THEN
    v_diff_parts := array_append(v_diff_parts, 'Items / spelling updated');
  END IF;
  IF v_old_discount_amount IS DISTINCT FROM v_discount_amount THEN
    v_diff_parts := array_append(v_diff_parts, 'Discount: ₹' || TRIM(TO_CHAR(v_old_discount_amount, 'FM999999990.##')) || ' → ₹' || TRIM(TO_CHAR(v_discount_amount, 'FM999999990.##')));
  END IF;
  IF v_old_total IS DISTINCT FROM v_total THEN
    v_diff_parts := array_append(v_diff_parts, 'Total: ₹' || TRIM(TO_CHAR(v_old_total, 'FM999999990.##')) || ' → ₹' || TRIM(TO_CHAR(v_total, 'FM999999990.##')));
  END IF;
  IF v_old_paid IS DISTINCT FROM v_final_paid THEN
    v_diff_parts := array_append(v_diff_parts, 'Paid: ₹' || TRIM(TO_CHAR(v_old_paid, 'FM999999990.##')) || ' → ₹' || TRIM(TO_CHAR(v_final_paid, 'FM999999990.##')));
  END IF;

  v_old_mode_label := COALESCE(
    CASE
      WHEN v_old_rcpt_mode IS NULL THEN NULL
      WHEN v_old_rcpt_mode = 'CASH' THEN 'Cash'
      ELSE v_old_rcpt_mode || COALESCE(' (' || NULLIF(v_old_rcpt_bank_name, '') || ')', '')
    END,
    ''
  );
  v_new_mode_label := COALESCE(
    CASE
      WHEN v_final_mode IS NULL THEN NULL
      WHEN v_final_mode = 'CASH' THEN 'Cash'
      ELSE v_final_mode || COALESCE(' (' || NULLIF(v_final_bank_name, '') || ')', '')
    END,
    ''
  );

  IF v_old_paid = 0 AND v_final_paid > 0 AND v_new_mode_label <> '' THEN
    v_diff_parts := array_append(v_diff_parts, 'Mode: ' || v_new_mode_label);
  ELSIF v_old_paid > 0 AND v_final_paid = 0 AND v_old_mode_label <> '' THEN
    v_diff_parts := array_append(v_diff_parts, 'Payment removed (was ' || v_old_mode_label || ')');
  ELSIF v_old_paid > 0 AND v_final_paid > 0
        AND (v_old_rcpt_mode IS DISTINCT FROM v_final_mode OR v_old_rcpt_bank_id IS DISTINCT FROM v_final_bank_id OR v_old_rcpt_bank_name IS DISTINCT FROM v_final_bank_name) THEN
    v_diff_parts := array_append(v_diff_parts, 'Mode: ' || v_old_mode_label || ' → ' || v_new_mode_label);
  END IF;

  IF v_old_notes IS DISTINCT FROM v_notes THEN
    v_diff_parts := array_append(v_diff_parts, 'Notes updated');
  END IF;

  v_summary := COALESCE(NULLIF(array_to_string(v_diff_parts, ' · '), ''), 'Bill details updated');

  v_editor_name := app.append_edit_log(
    v_biz_id,
    'INVOICE',
    p_invoice_id,
    v_member_id,
    v_summary,
    jsonb_build_object(
      'old_party', v_old_party, 'new_party', v_party_name,
      'old_date', v_old_date, 'new_date', v_invoice_date,
      'old_total', v_old_total, 'new_total', v_total,
      'old_paid', v_old_paid, 'new_paid', v_final_paid,
      'old_mode', v_old_mode_label, 'new_mode', v_new_mode_label,
      'items_changed', v_items_changed
    )
  );

  UPDATE public.invoices
  SET invoice_date = v_invoice_date,
      fy_label = public.fy_label(v_invoice_date),
      due_date = v_due_date,
      customer_id = v_customer_id,
      party_name = v_party_name,
      party_mobile = v_party_mobile,
      subtotal = v_subtotal,
      discount_type = v_discount_type,
      discount_value = v_discount_value,
      discount_amount = v_discount_amount,
      total = v_total,
      paid_amount = v_final_paid,
      notes = v_notes,
      edit_count = COALESCE(edit_count, 0) + 1,
      last_edited_at = now(),
      last_edited_by = v_member_id,
      last_edited_by_name = v_editor_name,
      updated_at = now(),
      updated_by = v_member_id
  WHERE id = p_invoice_id
  RETURNING * INTO v_inv;

  RETURN jsonb_build_object(
    'id', v_inv.id,
    'invoice_id', v_inv.id,
    'number', v_inv.number,
    'subtotal', v_inv.subtotal,
    'discount_amount', v_inv.discount_amount,
    'total', v_inv.total,
    'paid_amount', v_inv.paid_amount,
    'balance', GREATEST(0, v_inv.total - v_inv.paid_amount),
    'status', v_inv.status,
    'edit_count', v_inv.edit_count,
    'last_edited_at', v_inv.last_edited_at,
    'last_edited_by_name', v_inv.last_edited_by_name
  );
END;
$$;

REVOKE ALL ON FUNCTION public.update_invoice(uuid, jsonb) FROM anon, public;
GRANT EXECUTE ON FUNCTION public.update_invoice(uuid, jsonb) TO authenticated;


-- ----------------------------------------------------------------------------
-- 6. staff_dashboard(p_period text): include job `amount` in urgent_jobs
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.staff_dashboard(
  p_period text DEFAULT 'TODAY'
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_biz_id uuid;
  v_role text;
  v_caller_id uuid;
  v_today date;
  v_start_date date;
  v_end_date date;
  v_biz record;
  v_staff record;

  v_bills_count int := 0;
  v_bills_total numeric := 0;

  v_collection_total numeric := 0;
  v_collection_cash numeric := 0;
  v_collection_upi numeric := 0;
  v_collection_bank numeric := 0;
  v_collection_card numeric := 0;

  v_total_earned numeric := 0;
  v_total_paid numeric := 0;
  v_balance_payable numeric := 0;
  v_upcoming numeric := 0;

  v_red_days int;
  v_yellow_days int;
  v_jobs_pending int := 0;
  v_jobs_completed_today int := 0;
  v_jobs_completed_period int := 0;
  v_jobs_late int := 0;
  v_jobs_red int := 0;
  v_jobs_yellow int := 0;
  v_urgent_jobs jsonb := '[]'::jsonb;

  v_recent_bills jsonb := '[]'::jsonb;
  v_bills_per_day jsonb := '[]'::jsonb;
BEGIN
  v_biz_id := (SELECT app.current_business_id());
  v_role := (SELECT app.current_role());
  v_caller_id := (SELECT app.current_member_id());
  v_today := (SELECT app.today());

  IF v_biz_id IS NULL OR v_caller_id IS NULL OR v_role NOT IN ('OWNER', 'STAFF') THEN
    RAISE EXCEPTION 'FORBIDDEN' USING ERRCODE = 'P0001';
  END IF;

  SELECT * INTO v_biz FROM public.businesses WHERE id = v_biz_id;
  v_red_days := COALESCE(v_biz.red_days, 3);
  v_yellow_days := COALESCE(v_biz.yellow_days, 5);

  IF UPPER(COALESCE(p_period, 'TODAY')) = 'MONTH' THEN
    v_start_date := date_trunc('month', v_today)::date;
    v_end_date := (date_trunc('month', v_today) + interval '1 month - 1 day')::date;
  ELSE
    v_start_date := v_today;
    v_end_date := v_today;
  END IF;

  SELECT
    COUNT(*),
    COALESCE(SUM(total), 0)
  INTO v_bills_count, v_bills_total
  FROM public.invoices
  WHERE business_id = v_biz_id
    AND created_by = v_caller_id
    AND invoice_date >= v_start_date
    AND invoice_date <= v_end_date
    AND status = 'ACTIVE'
    AND deleted_at IS NULL;

  SELECT
    COALESCE(SUM(amount), 0),
    COALESCE(SUM(amount) FILTER (WHERE mode = 'CASH'), 0),
    COALESCE(SUM(amount) FILTER (WHERE mode = 'UPI'), 0),
    COALESCE(SUM(amount) FILTER (WHERE mode IN ('BANK', 'CHEQUE')), 0),
    COALESCE(SUM(amount) FILTER (WHERE mode = 'CARD'), 0)
  INTO
    v_collection_total,
    v_collection_cash,
    v_collection_upi,
    v_collection_bank,
    v_collection_card
  FROM public.receipts
  WHERE business_id = v_biz_id
    AND created_by = v_caller_id
    AND receipt_date >= v_start_date
    AND receipt_date <= v_end_date
    AND deleted_at IS NULL;

  SELECT
    id, name, mobile, role,
    COALESCE(compensation_type, 'COMMISSION') AS compensation_type,
    COALESCE(monthly_salary, 0) AS monthly_salary,
    COALESCE(salary_start_date, created_at::date) AS salary_start_date
  INTO v_staff
  FROM public.members
  WHERE id = v_caller_id AND business_id = v_biz_id;

  IF v_staff.compensation_type = 'SALARY' THEN
    v_total_earned := v_staff.monthly_salary;
    SELECT COALESCE(SUM(amount), 0) INTO v_total_paid
    FROM public.staff_payouts
    WHERE staff_id = v_caller_id AND business_id = v_biz_id AND deleted_at IS NULL
      AND payout_date >= v_start_date AND payout_date <= v_end_date;

    v_balance_payable := (
      GREATEST(0, (
        (EXTRACT(YEAR FROM v_today) - EXTRACT(YEAR FROM v_staff.salary_start_date)) * 12 +
        (EXTRACT(MONTH FROM v_today) - EXTRACT(MONTH FROM v_staff.salary_start_date)) + 1
      )::int) * v_staff.monthly_salary
    ) - (
      SELECT COALESCE(SUM(amount), 0)
      FROM public.staff_payouts
      WHERE staff_id = v_caller_id AND business_id = v_biz_id AND deleted_at IS NULL
    );
    v_upcoming := 0;
  ELSE
    SELECT
      COALESCE(SUM(ce.amount) FILTER (WHERE ce.status = 'EARNED'), 0),
      COALESCE(SUM(ce.amount) FILTER (WHERE ce.status = 'UPCOMING'), 0)
    INTO v_total_earned, v_upcoming
    FROM public.commission_entries ce
    WHERE ce.business_id = v_biz_id
      AND ce.staff_id = v_caller_id
      AND ce.earned_at::date >= v_start_date
      AND ce.earned_at::date <= v_end_date;

    SELECT COALESCE(SUM(amount), 0) INTO v_total_paid
    FROM public.staff_payouts
    WHERE business_id = v_biz_id AND staff_id = v_caller_id AND deleted_at IS NULL
      AND payout_date >= v_start_date AND payout_date <= v_end_date;

    v_balance_payable := (
      SELECT COALESCE(SUM(amount), 0) FROM public.commission_entries
      WHERE business_id = v_biz_id AND status = 'EARNED' AND staff_id = v_caller_id
    ) - (
      SELECT COALESCE(SUM(amount), 0) FROM public.staff_payouts
      WHERE business_id = v_biz_id AND staff_id = v_caller_id AND deleted_at IS NULL
    );
  END IF;

  IF v_biz.job_management_enabled THEN
    SELECT COUNT(*) INTO v_jobs_pending
    FROM public.jobs
    WHERE business_id = v_biz_id
      AND status = 'IN_PROGRESS'
      AND deleted_at IS NULL;

    SELECT COUNT(*) INTO v_jobs_completed_today
    FROM public.jobs
    WHERE business_id = v_biz_id
      AND status = 'COMPLETED'
      AND completed_at::date = v_today
      AND deleted_at IS NULL;

    SELECT COUNT(*) INTO v_jobs_completed_period
    FROM public.jobs
    WHERE business_id = v_biz_id
      AND status = 'COMPLETED'
      AND completed_at::date >= v_start_date
      AND completed_at::date <= v_end_date
      AND deleted_at IS NULL;

    SELECT COUNT(*) INTO v_jobs_late
    FROM public.jobs
    WHERE business_id = v_biz_id
      AND status = 'IN_PROGRESS'
      AND deadline_date < v_today
      AND deleted_at IS NULL;

    SELECT COUNT(*) INTO v_jobs_red
    FROM public.jobs
    WHERE business_id = v_biz_id
      AND status = 'IN_PROGRESS'
      AND deadline_date >= v_today
      AND (deadline_date - v_today) <= v_red_days
      AND deleted_at IS NULL;

    SELECT COUNT(*) INTO v_jobs_yellow
    FROM public.jobs
    WHERE business_id = v_biz_id
      AND status = 'IN_PROGRESS'
      AND (deadline_date - v_today) > v_red_days
      AND (deadline_date - v_today) <= v_yellow_days
      AND deleted_at IS NULL;

    SELECT COALESCE(jsonb_agg(sub), '[]'::jsonb)
    INTO v_urgent_jobs
    FROM (
      SELECT
        j.id,
        j.job_type_name,
        j.party_name,
        j.party_mobile,
        j.applicant_name,
        j.amount,
        j.deadline_date,
        j.status,
        j.created_at,
        j.assigned_staff_id,
        m.name as assigned_staff_name,
        COALESCE(creator_m.name, 'Owner') as created_by_name,
        creator_m.role as created_by_role,
        COALESCE(j.created_by, i.created_by) as created_by_id,
        i.number as invoice_number,
        (j.deadline_date - v_today) as days_left,
        (SELECT COUNT(*) FROM public.job_steps js WHERE js.job_id = j.id) as total_steps,
        (SELECT COUNT(*) FROM public.job_steps js WHERE js.job_id = j.id AND js.ticked = true) as ticked_steps,
        COALESCE((
          SELECT jsonb_agg(
            jsonb_build_object(
              'id', js.id,
              'position', js.position,
              'name', js.name,
              'ticked', js.ticked,
              'ticked_at', js.ticked_at,
              'whatsapp_message', js.whatsapp_message
            ) ORDER BY js.position ASC
          )
          FROM public.job_steps js
          WHERE js.job_id = j.id
        ), '[]'::jsonb) as steps
      FROM public.jobs j
      JOIN public.invoices i ON i.id = j.invoice_id
      LEFT JOIN public.members m ON m.id = j.assigned_staff_id
      LEFT JOIN public.members creator_m ON creator_m.id = COALESCE(j.created_by, i.created_by)
      WHERE j.business_id = v_biz_id
        AND j.status = 'IN_PROGRESS'
        AND j.deleted_at IS NULL
      ORDER BY
        CASE WHEN j.deadline_date < v_today THEN 0 ELSE 1 END ASC,
        j.deadline_date ASC,
        j.created_at ASC
      LIMIT 30
    ) sub;
  END IF;

  SELECT COALESCE(jsonb_agg(sub), '[]'::jsonb)
  INTO v_recent_bills
  FROM (
    SELECT
      i.id,
      i.number,
      i.invoice_date,
      i.party_name,
      i.total,
      i.paid_amount,
      (i.total - i.paid_amount) as balance,
      i.status
    FROM public.invoices i
    WHERE i.business_id = v_biz_id
      AND i.created_by = v_caller_id
      AND i.deleted_at IS NULL
    ORDER BY i.invoice_date DESC, i.created_at DESC
    LIMIT 15
  ) sub;

  SELECT COALESCE(jsonb_agg(sub), '[]'::jsonb)
  INTO v_bills_per_day
  FROM (
    SELECT
      to_char(d.date, 'YYYY-MM-DD') as date_str,
      to_char(d.date, 'DD Mon') as date_label,
      COALESCE((
        SELECT COUNT(*)
        FROM public.invoices i
        WHERE i.business_id = v_biz_id
          AND i.created_by = v_caller_id
          AND i.invoice_date = d.date
          AND i.status = 'ACTIVE'
          AND i.deleted_at IS NULL
      ), 0) as bills_count,
      COALESCE((
        SELECT SUM(i.total)
        FROM public.invoices i
        WHERE i.business_id = v_biz_id
          AND i.created_by = v_caller_id
          AND i.invoice_date = d.date
          AND i.status = 'ACTIVE'
          AND i.deleted_at IS NULL
      ), 0) as bills_amount
    FROM generate_series(
      date_trunc('month', v_today)::date,
      v_today,
      '1 day'::interval
    ) d(date)
    ORDER BY d.date ASC
  ) sub;

  RETURN jsonb_build_object(
    'period', p_period,
    'today_date', v_today,
    'my_bills', jsonb_build_object(
      'count', v_bills_count,
      'total_amount', v_bills_total
    ),
    'my_collection', jsonb_build_object(
      'total', v_collection_total,
      'cash', v_collection_cash,
      'upi', v_collection_upi,
      'bank', v_collection_bank,
      'card', v_collection_card
    ),
    'my_earnings', jsonb_build_object(
      'compensation_type', v_staff.compensation_type,
      'monthly_salary', v_staff.monthly_salary,
      'total_earned', v_total_earned,
      'total_paid', v_total_paid,
      'balance_payable', v_balance_payable,
      'upcoming', v_upcoming
    ),
    'jobs', jsonb_build_object(
      'enabled', v_biz.job_management_enabled,
      'pending_count', v_jobs_pending,
      'completed_today_count', v_jobs_completed_today,
      'completed_period_count', v_jobs_completed_period,
      'late_count', v_jobs_late,
      'red_count', v_jobs_red,
      'yellow_count', v_jobs_yellow,
      'urgent_jobs', v_urgent_jobs
    ),
    'my_recent_bills', v_recent_bills,
    'my_bills_per_day', v_bills_per_day
  );
END;
$$;

REVOKE ALL ON FUNCTION public.staff_dashboard(text) FROM anon, public;
GRANT EXECUTE ON FUNCTION public.staff_dashboard(text) TO authenticated;
