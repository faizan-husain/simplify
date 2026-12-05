-- ============================================================================
-- Migration 63: Full Vendor Profiles + Vendor Bills, Accounts Payable &
--               Deferred / Partial / Bulk / Advance Vendor Payments
-- ----------------------------------------------------------------------------
-- Covers:
-- 1. Extend public.vendors to mirror public.customers (type, whatsapp, email,
--    address, city, notes, possible_duplicate) + check_vendor_mobile() RPC.
-- 2. Add vendor_doc_counters, vendor_bills, vendor_payment_allocations,
--    vendor_bill_events with strict RLS + FORCE ROW LEVEL SECURITY + triggers.
-- 3. Extend public.payments with number, payment_kind, reference,
--    unallocated_amount, idempotency_key while keeping DIRECT_PAYMENT
--    backward-compatible and guarding AP rows behind SECURITY DEFINER RPCs.
-- 4. Atomic concurrency-safe RPCs:
--      create_vendor_bill, update_vendor_bill, cancel_vendor_bill,
--      record_vendor_payment, apply_vendor_advance, delete_vendor_payment,
--      vendor_outstanding_summary.
-- 5. Update vendor_ledger, party_ledger_report('VENDOR'), soft_delete,
--    purge_deleted_records, global_search, dashboard(), and report()
--    so P&L/Dashboard recognize expense on Vendor Bills (+ legacy DIRECT_PAYMENT),
--    never double-counting BILL_PAYMENT or ADVANCE, while Cash/Bank tracks real
--    money movements on all payments.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. EXTEND public.vendors
-- ----------------------------------------------------------------------------
ALTER TABLE public.vendors
  ADD COLUMN IF NOT EXISTS type text NOT NULL DEFAULT 'REGULAR',
  ADD COLUMN IF NOT EXISTS whatsapp text,
  ADD COLUMN IF NOT EXISTS email text,
  ADD COLUMN IF NOT EXISTS address text,
  ADD COLUMN IF NOT EXISTS city text,
  ADD COLUMN IF NOT EXISTS notes text,
  ADD COLUMN IF NOT EXISTS possible_duplicate boolean NOT NULL DEFAULT false;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'vendors_type_check' AND conrelid = 'public.vendors'::regclass
  ) THEN
    ALTER TABLE public.vendors
      ADD CONSTRAINT vendors_type_check CHECK (type IN ('REGULAR', 'WALK_IN'));
  END IF;
END $$;

CREATE INDEX IF NOT EXISTS idx_vendors_biz_mobile
  ON public.vendors (business_id, mobile)
  WHERE deleted_at IS NULL;

CREATE INDEX IF NOT EXISTS idx_vendors_biz_type
  ON public.vendors (business_id, type)
  WHERE deleted_at IS NULL;

-- Check duplicate vendor mobile within same business (mirrors check_customer_mobile)
CREATE OR REPLACE FUNCTION public.check_vendor_mobile(
  mobile text,
  exclude_vendor_id uuid DEFAULT NULL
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
  v_clean text;
  v_matches jsonb;
BEGIN
  v_biz_id := (SELECT app.current_business_id());
  v_role := (SELECT app.current_role());

  IF v_biz_id IS NULL OR v_role NOT IN ('OWNER', 'ACCOUNTANT') THEN
    RAISE EXCEPTION 'FORBIDDEN' USING ERRCODE = 'P0001';
  END IF;

  v_clean := REGEXP_REPLACE(COALESCE(mobile, ''), '\D', '', 'g');
  IF LENGTH(v_clean) > 10 AND LEFT(v_clean, 2) = '91' THEN
    v_clean := SUBSTR(v_clean, 3);
  ELSIF LENGTH(v_clean) = 11 AND LEFT(v_clean, 1) = '0' THEN
    v_clean := SUBSTR(v_clean, 2);
  END IF;

  IF LENGTH(v_clean) <> 10 THEN
    RETURN '[]'::jsonb;
  END IF;

  SELECT COALESCE(
    jsonb_agg(
      jsonb_build_object(
        'id', v.id,
        'name', v.name,
        'type', v.type,
        'mobile', v.mobile,
        'whatsapp', v.whatsapp,
        'city', v.city,
        'total_due', COALESCE((
          SELECT SUM(vb.amount - vb.paid_amount)
          FROM public.vendor_bills vb
          WHERE vb.vendor_id = v.id
            AND vb.business_id = v_biz_id
            AND vb.status = 'ACTIVE'
            AND vb.deleted_at IS NULL
        ), 0),
        'advance_balance', COALESCE((
          SELECT SUM(p.unallocated_amount)
          FROM public.payments p
          WHERE p.vendor_id = v.id
            AND p.business_id = v_biz_id
            AND p.deleted_at IS NULL
            AND p.unallocated_amount > 0
        ), 0)
      )
      ORDER BY v.created_at ASC
    ),
    '[]'::jsonb
  )
  INTO v_matches
  FROM public.vendors v
  WHERE v.business_id = v_biz_id
    AND v.deleted_at IS NULL
    AND v.mobile = v_clean
    AND (exclude_vendor_id IS NULL OR v.id <> exclude_vendor_id);

  RETURN v_matches;
END;
$$;

REVOKE ALL ON FUNCTION public.check_vendor_mobile(text, uuid) FROM anon, public;
GRANT EXECUTE ON FUNCTION public.check_vendor_mobile(text, uuid) TO authenticated;


-- ----------------------------------------------------------------------------
-- 2. VENDOR DOCUMENT COUNTERS (VB- / VP-)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.vendor_doc_counters (
  business_id uuid NOT NULL DEFAULT app.current_business_id() REFERENCES public.businesses(id),
  doc_type text NOT NULL CHECK (doc_type IN ('BILL', 'PAYMENT')),
  fy_label text NOT NULL,
  last_number int NOT NULL DEFAULT 0,
  PRIMARY KEY (business_id, doc_type, fy_label)
);

ALTER TABLE public.vendor_doc_counters ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.vendor_doc_counters FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS vendor_doc_counters_select ON public.vendor_doc_counters;
CREATE POLICY vendor_doc_counters_select ON public.vendor_doc_counters
  FOR SELECT
  USING (
    business_id = (SELECT app.current_business_id())
    AND (SELECT app.current_role()) IN ('OWNER', 'ACCOUNTANT')
  );

CREATE OR REPLACE FUNCTION public.next_vendor_doc_number(
  p_biz_id uuid,
  p_doc_type text,
  p_fy text
)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_mode text;
  v_counter_fy text;
  v_next_num int;
  v_prefix text;
BEGIN
  SELECT COALESCE(numbering_mode, 'FY_RESET')
  INTO v_mode
  FROM public.businesses
  WHERE id = p_biz_id;

  IF p_doc_type = 'BILL' THEN
    v_prefix := 'VB-';
  ELSIF p_doc_type = 'PAYMENT' THEN
    v_prefix := 'VP-';
  ELSE
    RAISE EXCEPTION 'INVALID_DOC_TYPE' USING ERRCODE = 'P0001';
  END IF;

  IF v_mode = 'CONTINUOUS' THEN
    v_counter_fy := 'ALL';
  ELSE
    v_counter_fy := p_fy;
  END IF;

  INSERT INTO public.vendor_doc_counters (business_id, doc_type, fy_label, last_number)
  VALUES (p_biz_id, p_doc_type, v_counter_fy, 1)
  ON CONFLICT (business_id, doc_type, fy_label)
  DO UPDATE SET last_number = public.vendor_doc_counters.last_number + 1
  RETURNING last_number INTO v_next_num;

  IF v_mode = 'CONTINUOUS' THEN
    RETURN v_prefix || LPAD(v_next_num::text, 4, '0');
  ELSE
    RETURN v_prefix || p_fy || '-' || LPAD(v_next_num::text, 4, '0');
  END IF;
END;
$$;

REVOKE ALL ON FUNCTION public.next_vendor_doc_number(uuid, text, text) FROM anon, public, authenticated;


-- ----------------------------------------------------------------------------
-- 3. VENDOR BILLS TABLE
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.vendor_bills (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  business_id uuid NOT NULL DEFAULT app.current_business_id() REFERENCES public.businesses(id),
  vendor_id uuid NOT NULL REFERENCES public.vendors(id),
  number text NOT NULL,
  vendor_invoice_no text,
  fy_label text NOT NULL,
  bill_date date NOT NULL DEFAULT app.today(),
  due_date date,
  invoice_id uuid REFERENCES public.invoices(id),
  description text NOT NULL,
  amount numeric(14,2) NOT NULL CHECK (amount > 0),
  paid_amount numeric(14,2) NOT NULL DEFAULT 0 CHECK (paid_amount >= 0 AND paid_amount <= amount),
  status text NOT NULL DEFAULT 'ACTIVE' CHECK (status IN ('ACTIVE', 'CANCELLED')),
  cancel_reason text,
  notes text,
  idempotency_key text,
  created_at timestamptz NOT NULL DEFAULT now(),
  created_by uuid REFERENCES public.members(id),
  updated_at timestamptz NOT NULL DEFAULT now(),
  updated_by uuid REFERENCES public.members(id),
  deleted_at timestamptz,
  deleted_by uuid REFERENCES public.members(id),
  CONSTRAINT uq_vendor_bills_biz_number UNIQUE (business_id, number)
);

CREATE UNIQUE INDEX IF NOT EXISTS uq_vendor_bills_idempotency
  ON public.vendor_bills (business_id, idempotency_key)
  WHERE idempotency_key IS NOT NULL AND deleted_at IS NULL;

CREATE INDEX IF NOT EXISTS idx_vendor_bills_biz_vendor_date
  ON public.vendor_bills (business_id, vendor_id, bill_date DESC)
  WHERE deleted_at IS NULL;

CREATE INDEX IF NOT EXISTS idx_vendor_bills_biz_date
  ON public.vendor_bills (business_id, bill_date DESC)
  WHERE deleted_at IS NULL;

CREATE INDEX IF NOT EXISTS idx_vendor_bills_biz_status_due
  ON public.vendor_bills (business_id, status, due_date)
  WHERE deleted_at IS NULL;

CREATE INDEX IF NOT EXISTS idx_vendor_bills_biz_invoice
  ON public.vendor_bills (business_id, invoice_id)
  WHERE invoice_id IS NOT NULL AND deleted_at IS NULL;

CREATE OR REPLACE TRIGGER trg_vendor_bills_audit
BEFORE INSERT OR UPDATE ON public.vendor_bills
FOR EACH ROW EXECUTE FUNCTION public.set_audit_fields();

CREATE OR REPLACE FUNCTION public.set_vendor_bill_fy_label()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  NEW.fy_label := public.fy_label(NEW.bill_date);
  RETURN NEW;
END;
$$;

CREATE OR REPLACE TRIGGER trg_vendor_bills_fy_label
BEFORE INSERT OR UPDATE OF bill_date ON public.vendor_bills
FOR EACH ROW EXECUTE FUNCTION public.set_vendor_bill_fy_label();

ALTER TABLE public.vendor_bills ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.vendor_bills FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS vendor_bills_select ON public.vendor_bills;
CREATE POLICY vendor_bills_select ON public.vendor_bills
  FOR SELECT
  USING (
    business_id = (SELECT app.current_business_id())
    AND deleted_at IS NULL
    AND (SELECT app.current_role()) IN ('OWNER', 'ACCOUNTANT')
  );


-- ----------------------------------------------------------------------------
-- 4. EXTEND public.payments FOR BILL_PAYMENT & ADVANCE
-- ----------------------------------------------------------------------------
ALTER TABLE public.payments
  ADD COLUMN IF NOT EXISTS number text,
  ADD COLUMN IF NOT EXISTS payment_kind text NOT NULL DEFAULT 'DIRECT_PAYMENT',
  ADD COLUMN IF NOT EXISTS reference text,
  ADD COLUMN IF NOT EXISTS unallocated_amount numeric(14,2) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS idempotency_key text;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'payments_kind_check' AND conrelid = 'public.payments'::regclass
  ) THEN
    ALTER TABLE public.payments
      ADD CONSTRAINT payments_kind_check CHECK (payment_kind IN ('DIRECT_PAYMENT', 'BILL_PAYMENT', 'ADVANCE'));
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'payments_unallocated_check' AND conrelid = 'public.payments'::regclass
  ) THEN
    ALTER TABLE public.payments
      ADD CONSTRAINT payments_unallocated_check CHECK (unallocated_amount >= 0 AND unallocated_amount <= amount);
  END IF;
END $$;

CREATE UNIQUE INDEX IF NOT EXISTS uq_payments_biz_number
  ON public.payments (business_id, number)
  WHERE number IS NOT NULL;

CREATE UNIQUE INDEX IF NOT EXISTS uq_payments_idempotency
  ON public.payments (business_id, idempotency_key)
  WHERE idempotency_key IS NOT NULL AND deleted_at IS NULL;

CREATE INDEX IF NOT EXISTS idx_payments_vendor_unallocated
  ON public.payments (business_id, vendor_id, payment_date ASC)
  WHERE deleted_at IS NULL AND unallocated_amount > 0;

CREATE INDEX IF NOT EXISTS idx_payments_biz_kind_date
  ON public.payments (business_id, payment_kind, payment_date)
  WHERE deleted_at IS NULL;

-- Protect AP-managed payments (BILL_PAYMENT / ADVANCE / unallocated_amount > 0)
-- from arbitrary direct PostgREST inserts/updates while keeping DIRECT_PAYMENT
-- direct client writes intact for backward compatibility.
DROP POLICY IF EXISTS payments_insert ON public.payments;
CREATE POLICY payments_insert ON public.payments
  FOR INSERT
  WITH CHECK (
    business_id = (SELECT app.current_business_id())
    AND (SELECT app.current_role()) IN ('OWNER', 'ACCOUNTANT')
    AND payment_kind = 'DIRECT_PAYMENT'
    AND unallocated_amount = 0
  );

DROP POLICY IF EXISTS payments_update ON public.payments;
CREATE POLICY payments_update ON public.payments
  FOR UPDATE
  USING (
    business_id = (SELECT app.current_business_id())
    AND (SELECT app.current_role()) IN ('OWNER', 'ACCOUNTANT')
    AND payment_kind = 'DIRECT_PAYMENT'
  )
  WITH CHECK (
    business_id = (SELECT app.current_business_id())
    AND (SELECT app.current_role()) IN ('OWNER', 'ACCOUNTANT')
    AND payment_kind = 'DIRECT_PAYMENT'
    AND unallocated_amount = 0
  );


-- ----------------------------------------------------------------------------
-- 5. VENDOR PAYMENT ALLOCATIONS & BILL AUDIT EVENTS
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.vendor_payment_allocations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  business_id uuid NOT NULL DEFAULT app.current_business_id() REFERENCES public.businesses(id),
  vendor_id uuid NOT NULL REFERENCES public.vendors(id),
  vendor_bill_id uuid NOT NULL REFERENCES public.vendor_bills(id),
  payment_id uuid NOT NULL REFERENCES public.payments(id),
  allocation_type text NOT NULL DEFAULT 'PAYMENT' CHECK (allocation_type IN ('PAYMENT', 'ADVANCE')),
  applied_date date NOT NULL DEFAULT app.today(),
  amount numeric(14,2) NOT NULL CHECK (amount > 0),
  created_at timestamptz NOT NULL DEFAULT now(),
  created_by uuid REFERENCES public.members(id),
  updated_at timestamptz NOT NULL DEFAULT now(),
  updated_by uuid REFERENCES public.members(id),
  deleted_at timestamptz,
  deleted_by uuid REFERENCES public.members(id)
);

CREATE INDEX IF NOT EXISTS idx_vpa_biz_bill
  ON public.vendor_payment_allocations (business_id, vendor_bill_id)
  WHERE deleted_at IS NULL;

CREATE INDEX IF NOT EXISTS idx_vpa_biz_payment
  ON public.vendor_payment_allocations (business_id, payment_id)
  WHERE deleted_at IS NULL;

CREATE INDEX IF NOT EXISTS idx_vpa_biz_vendor
  ON public.vendor_payment_allocations (business_id, vendor_id)
  WHERE deleted_at IS NULL;

CREATE OR REPLACE TRIGGER trg_vpa_audit
BEFORE INSERT OR UPDATE ON public.vendor_payment_allocations
FOR EACH ROW EXECUTE FUNCTION public.set_audit_fields();

ALTER TABLE public.vendor_payment_allocations ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.vendor_payment_allocations FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS vendor_payment_allocations_select ON public.vendor_payment_allocations;
CREATE POLICY vendor_payment_allocations_select ON public.vendor_payment_allocations
  FOR SELECT
  USING (
    business_id = (SELECT app.current_business_id())
    AND deleted_at IS NULL
    AND (SELECT app.current_role()) IN ('OWNER', 'ACCOUNTANT')
  );


CREATE TABLE IF NOT EXISTS public.vendor_bill_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  business_id uuid NOT NULL DEFAULT app.current_business_id() REFERENCES public.businesses(id),
  vendor_bill_id uuid NOT NULL REFERENCES public.vendor_bills(id),
  event_type text NOT NULL CHECK (
    event_type IN ('CREATED', 'EDITED', 'CANCELLED', 'PAYMENT_APPLIED', 'ADVANCE_APPLIED', 'ALLOCATION_REVERSED')
  ),
  actor_member_id uuid REFERENCES public.members(id),
  amount numeric(14,2),
  details jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now(),
  created_by uuid REFERENCES public.members(id),
  updated_at timestamptz NOT NULL DEFAULT now(),
  updated_by uuid REFERENCES public.members(id),
  deleted_at timestamptz,
  deleted_by uuid REFERENCES public.members(id)
);

CREATE INDEX IF NOT EXISTS idx_vendor_bill_events_biz_bill
  ON public.vendor_bill_events (business_id, vendor_bill_id, created_at DESC)
  WHERE deleted_at IS NULL;

CREATE OR REPLACE TRIGGER trg_vendor_bill_events_audit
BEFORE INSERT OR UPDATE ON public.vendor_bill_events
FOR EACH ROW EXECUTE FUNCTION public.set_audit_fields();

ALTER TABLE public.vendor_bill_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.vendor_bill_events FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS vendor_bill_events_select ON public.vendor_bill_events;
CREATE POLICY vendor_bill_events_select ON public.vendor_bill_events
  FOR SELECT
  USING (
    business_id = (SELECT app.current_business_id())
    AND deleted_at IS NULL
    AND (SELECT app.current_role()) IN ('OWNER', 'ACCOUNTANT')
  );


-- ----------------------------------------------------------------------------
-- 6. VENDOR BILLS & ACCOUNTS PAYABLE RPC FUNCTIONS
-- ----------------------------------------------------------------------------

-- 6A. create_vendor_bill(payload jsonb)
-- Workflows:
--   A. Save Bill Without Payment (pay_now omitted or amount = 0)
--   B. Save Bill and Pay Immediately (pay_now.amount > 0)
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
  v_amount numeric(14,2);
  v_notes text;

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

  v_desc := TRIM(COALESCE(payload->>'description', ''));
  IF v_desc = '' THEN
    RAISE EXCEPTION 'DESCRIPTION_REQUIRED' USING ERRCODE = 'P0001';
  END IF;

  v_amount := ROUND(COALESCE((payload->>'amount')::numeric, 0), 2);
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
    bill_date, due_date, invoice_id, description, amount,
    paid_amount, status, notes, idempotency_key, created_by, updated_by
  ) VALUES (
    v_biz_id, v_vendor_id, v_bill_num, v_vendor_inv_no, v_fy,
    v_bill_date, v_due_date, v_invoice_id, v_desc, v_amount,
    0, 'ACTIVE', v_notes, v_idem_key, v_member_id, v_member_id
  ) RETURNING * INTO v_bill;

  INSERT INTO public.vendor_bill_events (
    business_id, vendor_bill_id, event_type, actor_member_id, amount, details, created_by, updated_by
  ) VALUES (
    v_biz_id, v_bill.id, 'CREATED', v_member_id, v_amount,
    jsonb_build_object('number', v_bill.number, 'vendor_invoice_no', v_bill.vendor_invoice_no, 'bill_date', v_bill.bill_date),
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
    'bill', to_jsonb(v_bill),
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


-- 6B. update_vendor_bill(payload jsonb) — only when unpaid & unallocated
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
  v_bill_date date;
  v_due_date date;
  v_desc text;
  v_amount numeric(14,2);
  v_vendor_inv_no text;
  v_notes text;
  v_invoice_id uuid;
  v_has_allocs boolean;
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

  SELECT EXISTS (
    SELECT 1 FROM public.vendor_payment_allocations
    WHERE vendor_bill_id = v_bill.id AND business_id = v_biz_id AND deleted_at IS NULL
  ) INTO v_has_allocs;

  IF v_bill.paid_amount > 0 OR v_has_allocs THEN
    RAISE EXCEPTION 'VENDOR_BILL_LOCKED' USING ERRCODE = 'P0001';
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

  v_desc := TRIM(COALESCE(payload->>'description', v_bill.description));
  IF v_desc = '' THEN
    RAISE EXCEPTION 'DESCRIPTION_REQUIRED' USING ERRCODE = 'P0001';
  END IF;

  v_amount := ROUND(COALESCE((payload->>'amount')::numeric, v_bill.amount), 2);
  IF v_amount <= 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT' USING ERRCODE = 'P0001';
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

  INSERT INTO public.vendor_bill_events (
    business_id, vendor_bill_id, event_type, actor_member_id, amount, details, created_by, updated_by
  ) VALUES (
    v_biz_id, v_bill.id, 'EDITED', v_member_id, v_amount,
    jsonb_build_object(
      'old_amount', v_bill.amount, 'new_amount', v_amount,
      'old_date', v_bill.bill_date, 'new_date', v_bill_date,
      'old_description', v_bill.description, 'new_description', v_desc
    ),
    v_member_id, v_member_id
  );

  UPDATE public.vendor_bills
  SET
    vendor_invoice_no = v_vendor_inv_no,
    bill_date = v_bill_date,
    due_date = v_due_date,
    invoice_id = v_invoice_id,
    description = v_desc,
    amount = v_amount,
    notes = v_notes,
    updated_at = now(),
    updated_by = v_member_id
  WHERE id = v_bill.id
  RETURNING * INTO v_bill;

  RETURN to_jsonb(v_bill);
END;
$$;

REVOKE ALL ON FUNCTION public.update_vendor_bill(jsonb) FROM anon, public;
GRANT EXECUTE ON FUNCTION public.update_vendor_bill(jsonb) TO authenticated;


-- 6C. cancel_vendor_bill(id uuid, reason text)
-- Releases any allocations back to payments.unallocated_amount (vendor advance)
CREATE OR REPLACE FUNCTION public.cancel_vendor_bill(
  id uuid,
  reason text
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
  v_clean_reason text;
  v_bill public.vendor_bills%ROWTYPE;
  v_alloc record;
  v_payment_ids uuid[];
  v_released numeric(14,2) := 0;
BEGIN
  v_biz_id := (SELECT app.current_business_id());
  v_member_id := (SELECT app.current_member_id());
  v_role := (SELECT app.current_role());

  IF v_biz_id IS NULL OR v_member_id IS NULL OR v_role NOT IN ('OWNER', 'ACCOUNTANT') THEN
    RAISE EXCEPTION 'FORBIDDEN' USING ERRCODE = 'P0001';
  END IF;

  v_clean_reason := TRIM(COALESCE(reason, ''));
  IF v_clean_reason = '' THEN
    RAISE EXCEPTION 'CANCEL_REASON_REQUIRED' USING ERRCODE = 'P0001';
  END IF;

  SELECT * INTO v_bill
  FROM public.vendor_bills
  WHERE vendor_bills.id = cancel_vendor_bill.id
    AND business_id = v_biz_id
    AND deleted_at IS NULL
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'VENDOR_BILL_NOT_FOUND' USING ERRCODE = 'P0001';
  END IF;

  IF v_bill.status = 'CANCELLED' THEN
    RAISE EXCEPTION 'ALREADY_CANCELLED' USING ERRCODE = 'P0001';
  END IF;

  PERFORM 1 FROM public.vendors
  WHERE vendors.id = v_bill.vendor_id AND business_id = v_biz_id
  FOR UPDATE;

  -- Lock affected payments in ascending UUID order
  SELECT array_agg(DISTINCT payment_id ORDER BY payment_id ASC)
  INTO v_payment_ids
  FROM public.vendor_payment_allocations
  WHERE vendor_bill_id = v_bill.id AND business_id = v_biz_id AND deleted_at IS NULL;

  IF v_payment_ids IS NOT NULL AND array_length(v_payment_ids, 1) > 0 THEN
    PERFORM 1 FROM public.payments
    WHERE payments.id = ANY(v_payment_ids) AND business_id = v_biz_id
    ORDER BY payments.id ASC
    FOR UPDATE;
  END IF;

  FOR v_alloc IN
    SELECT *
    FROM public.vendor_payment_allocations
    WHERE vendor_bill_id = v_bill.id AND business_id = v_biz_id AND deleted_at IS NULL
    ORDER BY id ASC
    FOR UPDATE
  LOOP
    UPDATE public.payments
    SET unallocated_amount = unallocated_amount + v_alloc.amount,
        updated_at = now(),
        updated_by = v_member_id
    WHERE payments.id = v_alloc.payment_id;

    UPDATE public.vendor_payment_allocations
    SET deleted_at = now(),
        deleted_by = v_member_id,
        updated_at = now(),
        updated_by = v_member_id
    WHERE vendor_payment_allocations.id = v_alloc.id;

    v_released := v_released + v_alloc.amount;
  END LOOP;

  UPDATE public.vendor_bills
  SET status = 'CANCELLED',
      cancel_reason = v_clean_reason,
      paid_amount = 0,
      updated_at = now(),
      updated_by = v_member_id
  WHERE vendor_bills.id = v_bill.id
  RETURNING * INTO v_bill;

  INSERT INTO public.vendor_bill_events (
    business_id, vendor_bill_id, event_type, actor_member_id, amount, details, created_by, updated_by
  ) VALUES (
    v_biz_id, v_bill.id, 'CANCELLED', v_member_id, v_released,
    jsonb_build_object('reason', v_clean_reason, 'released_to_advance', v_released),
    v_member_id, v_member_id
  );

  RETURN jsonb_build_object(
    'bill', to_jsonb(v_bill),
    'released_advance_amount', v_released
  );
END;
$$;

REVOKE ALL ON FUNCTION public.cancel_vendor_bill(uuid, text) FROM anon, public;
GRANT EXECUTE ON FUNCTION public.cancel_vendor_bill(uuid, text) TO authenticated;


-- 6D. record_vendor_payment(payload jsonb)
-- Supports: single bill, partial payment, bulk monthly multi-bill payment,
-- overpayment->advance (when all dues cleared), and standalone vendor advance.
CREATE OR REPLACE FUNCTION public.record_vendor_payment(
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
  v_date date;
  v_fy text;
  v_num text;
  v_amount numeric(14,2);
  v_mode text;
  v_ref text;
  v_notes text;
  v_desc text;
  v_bank_account_id uuid;
  v_bank_name text;
  v_is_advance boolean;

  v_allocs jsonb;
  v_alloc_count int;
  v_alloc_elem jsonb;
  v_bill_id uuid;
  v_alloc_amt numeric(14,2);
  v_total_allocated numeric(14,2) := 0;
  v_unallocated numeric(14,2) := 0;
  v_vendor_total_due numeric(14,2) := 0;
  v_remaining_vendor_due numeric(14,2) := 0;
  v_bill public.vendor_bills%ROWTYPE;
  v_bill_balance numeric(14,2);
  v_payment public.payments%ROWTYPE;
  v_single_invoice_id uuid := NULL;
  v_bill_nums text[] := ARRAY[]::text[];
  v_seen_bills uuid[] := ARRAY[]::uuid[];
  i int;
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
    VALUES (v_biz_id, v_idem_key, 'RECORD_VENDOR_PAYMENT', 'PROCESSING', now())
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

  -- Lock vendor row to serialize AP balance & advance changes
  PERFORM 1 FROM public.vendors
  WHERE id = v_vendor_id AND business_id = v_biz_id AND deleted_at IS NULL
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'VENDOR_NOT_FOUND' USING ERRCODE = 'P0001';
  END IF;

  v_date := COALESCE(NULLIF(TRIM(COALESCE(payload->>'payment_date', '')), '')::date, (SELECT app.today()));
  v_fy := public.fy_label(v_date);
  v_amount := ROUND(COALESCE((payload->>'amount')::numeric, 0), 2);
  IF v_amount <= 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT' USING ERRCODE = 'P0001';
  END IF;

  v_mode := UPPER(COALESCE(NULLIF(TRIM(COALESCE(payload->>'mode', '')), ''), 'CASH'));
  v_ref := NULLIF(TRIM(COALESCE(payload->>'reference', '')), '');
  v_notes := NULLIF(TRIM(COALESCE(payload->>'notes', '')), '');
  v_is_advance := COALESCE((payload->>'is_advance')::boolean, false);
  v_bank_account_id := NULLIF(TRIM(COALESCE(payload->>'bank_account_id', '')), '')::uuid;
  v_bank_name := NULLIF(TRIM(COALESCE(payload->>'bank_name', '')), '');

  IF v_mode = 'CASH' THEN
    v_bank_account_id := NULL;
    v_bank_name := NULL;
  ELSIF v_bank_account_id IS NOT NULL AND v_bank_name IS NULL THEN
    SELECT bank_name INTO v_bank_name
    FROM public.bank_accounts
    WHERE id = v_bank_account_id AND business_id = v_biz_id AND deleted_at IS NULL;
  END IF;

  v_allocs := payload->'allocations';
  v_alloc_count := COALESCE(jsonb_array_length(v_allocs), 0);

  IF v_is_advance THEN
    IF v_alloc_count > 0 THEN
      RAISE EXCEPTION 'ADVANCE_CANNOT_HAVE_ALLOCATIONS' USING ERRCODE = 'P0001';
    END IF;
    v_num := public.next_vendor_doc_number(v_biz_id, 'PAYMENT', v_fy);
    v_desc := COALESCE(NULLIF(TRIM(COALESCE(payload->>'description', '')), ''), 'Vendor Advance · ' || v_num);

    INSERT INTO public.payments (
      business_id, fy_label, payment_date, vendor_id, description, invoice_id,
      amount, mode, notes, bank_account_id, bank_name,
      number, payment_kind, reference, unallocated_amount, idempotency_key,
      created_by, updated_by
    ) VALUES (
      v_biz_id, v_fy, v_date, v_vendor_id, v_desc, NULL,
      v_amount, v_mode, v_notes, v_bank_account_id, v_bank_name,
      v_num, 'ADVANCE', v_ref, v_amount, v_idem_key,
      v_member_id, v_member_id
    ) RETURNING * INTO v_payment;

    v_result := to_jsonb(v_payment);
    IF v_idem_key IS NOT NULL THEN
      INSERT INTO public.idempotency_keys (business_id, key, operation, status, response, updated_at)
      VALUES (v_biz_id, v_idem_key, 'RECORD_VENDOR_PAYMENT', 'COMPLETED', v_result, now())
      ON CONFLICT (business_id, key)
      DO UPDATE SET status = 'COMPLETED', response = v_result, updated_at = now();
    END IF;
    RETURN v_result;
  END IF;

  -- BILL_PAYMENT path
  IF v_alloc_count > 0 THEN
    -- Lock bills in canonical UUID order to avoid deadlocks
    FOR v_bill IN
      SELECT *
      FROM public.vendor_bills
      WHERE id IN (
        SELECT (elem->>'vendor_bill_id')::uuid
        FROM jsonb_array_elements(v_allocs) elem
        WHERE (elem->>'vendor_bill_id') IS NOT NULL AND (elem->>'vendor_bill_id') <> ''
      )
      AND business_id = v_biz_id
      AND deleted_at IS NULL
      ORDER BY id ASC
      FOR UPDATE
    LOOP
      NULL;
    END LOOP;

    FOR i IN 0..(v_alloc_count - 1) LOOP
      v_alloc_elem := v_allocs->i;
      v_bill_id := NULLIF(TRIM(COALESCE(v_alloc_elem->>'vendor_bill_id', '')), '')::uuid;
      v_alloc_amt := ROUND(COALESCE((v_alloc_elem->>'amount')::numeric, 0), 2);

      IF v_bill_id IS NULL OR v_alloc_amt <= 0 THEN
        RAISE EXCEPTION 'INVALID_ALLOCATION_AMOUNT' USING ERRCODE = 'P0001';
      END IF;

      IF v_bill_id = ANY(v_seen_bills) THEN
        RAISE EXCEPTION 'DUPLICATE_BILL_ALLOCATION' USING ERRCODE = 'P0001';
      END IF;
      v_seen_bills := array_append(v_seen_bills, v_bill_id);

      SELECT * INTO v_bill
      FROM public.vendor_bills
      WHERE id = v_bill_id
        AND business_id = v_biz_id
        AND vendor_id = v_vendor_id
        AND status = 'ACTIVE'
        AND deleted_at IS NULL;

      IF NOT FOUND THEN
        RAISE EXCEPTION 'VENDOR_BILL_NOT_FOUND' USING ERRCODE = 'P0001';
      END IF;

      v_bill_balance := v_bill.amount - v_bill.paid_amount;
      IF v_alloc_amt > v_bill_balance THEN
        RAISE EXCEPTION 'ALLOCATION_EXCEEDS_BILL_BALANCE' USING ERRCODE = 'P0001',
          DETAIL = jsonb_build_object('vendor_bill_id', v_bill_id, 'balance', v_bill_balance, 'allocated', v_alloc_amt)::text;
      END IF;

      v_total_allocated := v_total_allocated + v_alloc_amt;
      v_bill_nums := array_append(v_bill_nums, v_bill.number);
      IF v_alloc_count = 1 THEN
        v_single_invoice_id := v_bill.invoice_id;
      END IF;
    END LOOP;
  END IF;

  IF v_total_allocated > v_amount THEN
    RAISE EXCEPTION 'ALLOCATION_EXCEEDS_AMOUNT' USING ERRCODE = 'P0001';
  END IF;

  -- Mirrors BR-7: partial/unallocated excess allowed ONLY once all outstanding bills of this vendor are settled
  IF v_total_allocated < v_amount THEN
    SELECT COALESCE(SUM(amount - paid_amount), 0)
    INTO v_vendor_total_due
    FROM public.vendor_bills
    WHERE business_id = v_biz_id
      AND vendor_id = v_vendor_id
      AND status = 'ACTIVE'
      AND deleted_at IS NULL
      AND (amount - paid_amount) > 0;

    v_remaining_vendor_due := v_vendor_total_due - v_total_allocated;
    IF v_remaining_vendor_due > 0 THEN
      RAISE EXCEPTION 'ALLOCATION_INCOMPLETE' USING ERRCODE = 'P0001',
        DETAIL = jsonb_build_object('unallocated', v_amount - v_total_allocated, 'remaining_due', v_remaining_vendor_due)::text;
    END IF;
    v_unallocated := v_amount - v_total_allocated;
  ELSE
    v_unallocated := 0;
  END IF;

  v_num := public.next_vendor_doc_number(v_biz_id, 'PAYMENT', v_fy);
  IF array_length(v_bill_nums, 1) > 0 THEN
    v_desc := 'Bill Payment · ' || array_to_string(v_bill_nums, ', ');
  ELSE
    v_desc := 'Vendor Advance · ' || v_num;
  END IF;
  IF NULLIF(TRIM(COALESCE(payload->>'description', '')), '') IS NOT NULL THEN
    v_desc := TRIM(payload->>'description');
  END IF;

  INSERT INTO public.payments (
    business_id, fy_label, payment_date, vendor_id, description, invoice_id,
    amount, mode, notes, bank_account_id, bank_name,
    number, payment_kind, reference, unallocated_amount, idempotency_key,
    created_by, updated_by
  ) VALUES (
    v_biz_id, v_fy, v_date, v_vendor_id, v_desc, v_single_invoice_id,
    v_amount, v_mode, v_notes, v_bank_account_id, v_bank_name,
    v_num, CASE WHEN v_total_allocated = 0 THEN 'ADVANCE' ELSE 'BILL_PAYMENT' END,
    v_ref, v_unallocated, v_idem_key,
    v_member_id, v_member_id
  ) RETURNING * INTO v_payment;

  IF v_alloc_count > 0 THEN
    FOR i IN 0..(v_alloc_count - 1) LOOP
      v_alloc_elem := v_allocs->i;
      v_bill_id := (v_alloc_elem->>'vendor_bill_id')::uuid;
      v_alloc_amt := ROUND((v_alloc_elem->>'amount')::numeric, 2);

      INSERT INTO public.vendor_payment_allocations (
        business_id, vendor_id, vendor_bill_id, payment_id, allocation_type, applied_date, amount,
        created_by, updated_by
      ) VALUES (
        v_biz_id, v_vendor_id, v_bill_id, v_payment.id, 'PAYMENT', v_date, v_alloc_amt,
        v_member_id, v_member_id
      );

      UPDATE public.vendor_bills
      SET paid_amount = paid_amount + v_alloc_amt,
          updated_at = now(),
          updated_by = v_member_id
      WHERE id = v_bill_id;

      INSERT INTO public.vendor_bill_events (
        business_id, vendor_bill_id, event_type, actor_member_id, amount, details, created_by, updated_by
      ) VALUES (
        v_biz_id, v_bill_id, 'PAYMENT_APPLIED', v_member_id, v_alloc_amt,
        jsonb_build_object('payment_id', v_payment.id, 'payment_number', v_payment.number, 'mode', v_mode),
        v_member_id, v_member_id
      );
    END LOOP;
  END IF;

  v_result := to_jsonb(v_payment);
  IF v_idem_key IS NOT NULL THEN
    INSERT INTO public.idempotency_keys (business_id, key, operation, status, response, updated_at)
    VALUES (v_biz_id, v_idem_key, 'RECORD_VENDOR_PAYMENT', 'COMPLETED', v_result, now())
    ON CONFLICT (business_id, key)
    DO UPDATE SET status = 'COMPLETED', response = v_result, updated_at = now();
  END IF;

  RETURN v_result;
END;
$$;

REVOKE ALL ON FUNCTION public.record_vendor_payment(jsonb) FROM anon, public;
GRANT EXECUTE ON FUNCTION public.record_vendor_payment(jsonb) TO authenticated;


-- 6E. apply_vendor_advance(payload jsonb)
-- Applies unallocated vendor advance (either FIFO or from specific payment_id)
-- to one or more unpaid vendor bills atomically. Never touches Cash/Bank or P&L.
CREATE OR REPLACE FUNCTION public.apply_vendor_advance(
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
  v_specific_payment_id uuid;
  v_applied_date date;
  v_allocs jsonb;
  v_alloc_count int;
  v_alloc_elem jsonb;
  v_bill_id uuid;
  v_alloc_amt numeric(14,2);
  v_total_requested numeric(14,2) := 0;
  v_available_advance numeric(14,2) := 0;
  v_seen_bills uuid[] := ARRAY[]::uuid[];

  v_bill public.vendor_bills%ROWTYPE;
  v_pay public.payments%ROWTYPE;
  v_rem_bill_amt numeric(14,2);
  v_take numeric(14,2);
  i int;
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
    VALUES (v_biz_id, v_idem_key, 'APPLY_VENDOR_ADVANCE', 'PROCESSING', now())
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
  v_specific_payment_id := NULLIF(TRIM(COALESCE(payload->>'payment_id', '')), '')::uuid;
  v_applied_date := COALESCE(NULLIF(TRIM(COALESCE(payload->>'applied_date', '')), '')::date, (SELECT app.today()));

  IF v_vendor_id IS NULL THEN
    RAISE EXCEPTION 'VENDOR_REQUIRED' USING ERRCODE = 'P0001';
  END IF;

  PERFORM 1 FROM public.vendors
  WHERE id = v_vendor_id AND business_id = v_biz_id AND deleted_at IS NULL
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'VENDOR_NOT_FOUND' USING ERRCODE = 'P0001';
  END IF;

  v_allocs := payload->'allocations';
  v_alloc_count := COALESCE(jsonb_array_length(v_allocs), 0);
  IF v_alloc_count = 0 THEN
    RAISE EXCEPTION 'ALLOCATION_REQUIRED' USING ERRCODE = 'P0001';
  END IF;

  -- Lock target vendor bills in canonical UUID order
  FOR v_bill IN
    SELECT *
    FROM public.vendor_bills
    WHERE id IN (
      SELECT (elem->>'vendor_bill_id')::uuid
      FROM jsonb_array_elements(v_allocs) elem
      WHERE (elem->>'vendor_bill_id') IS NOT NULL AND (elem->>'vendor_bill_id') <> ''
    )
    AND business_id = v_biz_id
    AND deleted_at IS NULL
    ORDER BY id ASC
    FOR UPDATE
  LOOP
    NULL;
  END LOOP;

  -- Validate requested bill allocations
  FOR i IN 0..(v_alloc_count - 1) LOOP
    v_alloc_elem := v_allocs->i;
    v_bill_id := NULLIF(TRIM(COALESCE(v_alloc_elem->>'vendor_bill_id', '')), '')::uuid;
    v_alloc_amt := ROUND(COALESCE((v_alloc_elem->>'amount')::numeric, 0), 2);

    IF v_bill_id IS NULL OR v_alloc_amt <= 0 THEN
      RAISE EXCEPTION 'INVALID_ALLOCATION_AMOUNT' USING ERRCODE = 'P0001';
    END IF;

    IF v_bill_id = ANY(v_seen_bills) THEN
      RAISE EXCEPTION 'DUPLICATE_BILL_ALLOCATION' USING ERRCODE = 'P0001';
    END IF;
    v_seen_bills := array_append(v_seen_bills, v_bill_id);

    SELECT * INTO v_bill
    FROM public.vendor_bills
    WHERE id = v_bill_id
      AND business_id = v_biz_id
      AND vendor_id = v_vendor_id
      AND status = 'ACTIVE'
      AND deleted_at IS NULL;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'VENDOR_BILL_NOT_FOUND' USING ERRCODE = 'P0001';
    END IF;

    IF v_alloc_amt > (v_bill.amount - v_bill.paid_amount) THEN
      RAISE EXCEPTION 'ADVANCE_EXCEEDS_BILL_BALANCE' USING ERRCODE = 'P0001',
        DETAIL = jsonb_build_object('vendor_bill_id', v_bill_id, 'balance', (v_bill.amount - v_bill.paid_amount), 'requested', v_alloc_amt)::text;
    END IF;

    v_total_requested := v_total_requested + v_alloc_amt;
  END LOOP;

  -- Lock source payments with available advance
  SELECT COALESCE(SUM(unallocated_amount), 0)
  INTO v_available_advance
  FROM (
    SELECT unallocated_amount
    FROM public.payments
    WHERE business_id = v_biz_id
      AND vendor_id = v_vendor_id
      AND deleted_at IS NULL
      AND unallocated_amount > 0
      AND (v_specific_payment_id IS NULL OR id = v_specific_payment_id)
    ORDER BY payment_date ASC, created_at ASC
    FOR UPDATE
  ) locked_adv;

  IF v_available_advance < v_total_requested THEN
    RAISE EXCEPTION 'INSUFFICIENT_ADVANCE' USING ERRCODE = 'P0001',
      DETAIL = jsonb_build_object('available', v_available_advance, 'requested', v_total_requested)::text;
  END IF;

  -- Consume advance FIFO across locked payments for each bill allocation
  FOR i IN 0..(v_alloc_count - 1) LOOP
    v_alloc_elem := v_allocs->i;
    v_bill_id := (v_alloc_elem->>'vendor_bill_id')::uuid;
    v_rem_bill_amt := ROUND((v_alloc_elem->>'amount')::numeric, 2);

    FOR v_pay IN
      SELECT *
      FROM public.payments
      WHERE business_id = v_biz_id
        AND vendor_id = v_vendor_id
        AND deleted_at IS NULL
        AND unallocated_amount > 0
        AND (v_specific_payment_id IS NULL OR id = v_specific_payment_id)
      ORDER BY payment_date ASC, created_at ASC
    LOOP
      EXIT WHEN v_rem_bill_amt <= 0;

      v_take := LEAST(v_rem_bill_amt, v_pay.unallocated_amount);
      IF v_take <= 0 THEN
        CONTINUE;
      END IF;

      UPDATE public.payments
      SET unallocated_amount = unallocated_amount - v_take,
          updated_at = now(),
          updated_by = v_member_id
      WHERE id = v_pay.id;

      INSERT INTO public.vendor_payment_allocations (
        business_id, vendor_id, vendor_bill_id, payment_id, allocation_type, applied_date, amount,
        created_by, updated_by
      ) VALUES (
        v_biz_id, v_vendor_id, v_bill_id, v_pay.id, 'ADVANCE', v_applied_date, v_take,
        v_member_id, v_member_id
      );

      UPDATE public.vendor_bills
      SET paid_amount = paid_amount + v_take,
          updated_at = now(),
          updated_by = v_member_id
      WHERE id = v_bill_id;

      INSERT INTO public.vendor_bill_events (
        business_id, vendor_bill_id, event_type, actor_member_id, amount, details, created_by, updated_by
      ) VALUES (
        v_biz_id, v_bill_id, 'ADVANCE_APPLIED', v_member_id, v_take,
        jsonb_build_object('payment_id', v_pay.id, 'payment_number', v_pay.number, 'applied_date', v_applied_date),
        v_member_id, v_member_id
      );

      v_rem_bill_amt := v_rem_bill_amt - v_take;
    END LOOP;
  END LOOP;

  v_result := jsonb_build_object(
    'success', true,
    'vendor_id', v_vendor_id,
    'applied_amount', v_total_requested,
    'remaining_advance', v_available_advance - v_total_requested
  );

  IF v_idem_key IS NOT NULL THEN
    INSERT INTO public.idempotency_keys (business_id, key, operation, status, response, updated_at)
    VALUES (v_biz_id, v_idem_key, 'APPLY_VENDOR_ADVANCE', 'COMPLETED', v_result, now())
    ON CONFLICT (business_id, key)
    DO UPDATE SET status = 'COMPLETED', response = v_result, updated_at = now();
  END IF;

  RETURN v_result;
END;
$$;

REVOKE ALL ON FUNCTION public.apply_vendor_advance(jsonb) FROM anon, public;
GRANT EXECUTE ON FUNCTION public.apply_vendor_advance(jsonb) TO authenticated;


-- 6F. delete_vendor_payment(id uuid)
-- Reverses all active bill allocations so vendor bill balances reopen cleanly
CREATE OR REPLACE FUNCTION public.delete_vendor_payment(
  id uuid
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
  v_pay public.payments%ROWTYPE;
  v_bill_ids uuid[];
  v_alloc record;
BEGIN
  v_biz_id := (SELECT app.current_business_id());
  v_member_id := (SELECT app.current_member_id());
  v_role := (SELECT app.current_role());

  IF v_biz_id IS NULL OR v_member_id IS NULL OR v_role NOT IN ('OWNER', 'ACCOUNTANT') THEN
    RAISE EXCEPTION 'FORBIDDEN' USING ERRCODE = 'P0001';
  END IF;

  SELECT * INTO v_pay
  FROM public.payments
  WHERE payments.id = delete_vendor_payment.id
    AND business_id = v_biz_id
    AND deleted_at IS NULL
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'PAYMENT_NOT_FOUND' USING ERRCODE = 'P0001';
  END IF;

  IF v_pay.vendor_id IS NOT NULL THEN
    PERFORM 1 FROM public.vendors
    WHERE vendors.id = v_pay.vendor_id AND business_id = v_biz_id
    FOR UPDATE;
  END IF;

  SELECT array_agg(DISTINCT vendor_bill_id ORDER BY vendor_bill_id ASC)
  INTO v_bill_ids
  FROM public.vendor_payment_allocations
  WHERE payment_id = v_pay.id AND business_id = v_biz_id AND deleted_at IS NULL;

  IF v_bill_ids IS NOT NULL AND array_length(v_bill_ids, 1) > 0 THEN
    PERFORM 1 FROM public.vendor_bills
    WHERE vendor_bills.id = ANY(v_bill_ids) AND business_id = v_biz_id
    ORDER BY vendor_bills.id ASC
    FOR UPDATE;
  END IF;

  FOR v_alloc IN
    SELECT *
    FROM public.vendor_payment_allocations
    WHERE payment_id = v_pay.id AND business_id = v_biz_id AND deleted_at IS NULL
    ORDER BY id ASC
    FOR UPDATE
  LOOP
    UPDATE public.vendor_bills
    SET paid_amount = GREATEST(0, paid_amount - v_alloc.amount),
        updated_at = now(),
        updated_by = v_member_id
    WHERE vendor_bills.id = v_alloc.vendor_bill_id;

    UPDATE public.vendor_payment_allocations
    SET deleted_at = now(),
        deleted_by = v_member_id,
        updated_at = now(),
        updated_by = v_member_id
    WHERE vendor_payment_allocations.id = v_alloc.id;

    INSERT INTO public.vendor_bill_events (
      business_id, vendor_bill_id, event_type, actor_member_id, amount, details, created_by, updated_by
    ) VALUES (
      v_biz_id, v_alloc.vendor_bill_id, 'ALLOCATION_REVERSED', v_member_id, v_alloc.amount,
      jsonb_build_object('payment_id', v_pay.id, 'payment_number', v_pay.number),
      v_member_id, v_member_id
    );
  END LOOP;

  UPDATE public.payments
  SET deleted_at = now(),
      deleted_by = v_member_id,
      updated_at = now(),
      updated_by = v_member_id
  WHERE payments.id = v_pay.id;

  RETURN jsonb_build_object(
    'success', true,
    'payment_id', v_pay.id,
    'amount', v_pay.amount
  );
END;
$$;

REVOKE ALL ON FUNCTION public.delete_vendor_payment(uuid) FROM anon, public;
GRANT EXECUTE ON FUNCTION public.delete_vendor_payment(uuid) TO authenticated;


-- 6G. vendor_outstanding_summary()
-- Returns all active vendors with AP metrics + unused advance + direct payment totals
CREATE OR REPLACE FUNCTION public.vendor_outstanding_summary()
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
  v_rows jsonb;
BEGIN
  v_biz_id := (SELECT app.current_business_id());
  v_role := (SELECT app.current_role());
  v_today := (SELECT app.today());

  IF v_biz_id IS NULL OR v_role NOT IN ('OWNER', 'ACCOUNTANT') THEN
    RAISE EXCEPTION 'FORBIDDEN' USING ERRCODE = 'P0001';
  END IF;

  WITH bill_agg AS (
    SELECT
      vb.vendor_id,
      COUNT(*) FILTER (WHERE vb.status = 'ACTIVE') AS total_bills,
      COUNT(*) FILTER (WHERE vb.status = 'ACTIVE' AND vb.amount > vb.paid_amount) AS unpaid_bills_count,
      COALESCE(SUM(vb.amount) FILTER (WHERE vb.status = 'ACTIVE'), 0) AS total_billed,
      COALESCE(SUM(vb.paid_amount) FILTER (WHERE vb.status = 'ACTIVE'), 0) AS total_billed_paid,
      COALESCE(SUM(vb.amount - vb.paid_amount) FILTER (WHERE vb.status = 'ACTIVE'), 0) AS outstanding_balance,
      COALESCE(SUM(vb.amount - vb.paid_amount) FILTER (
        WHERE vb.status = 'ACTIVE' AND vb.due_date IS NOT NULL AND vb.due_date < v_today
      ), 0) AS overdue_amount
    FROM public.vendor_bills vb
    WHERE vb.business_id = v_biz_id AND vb.deleted_at IS NULL
    GROUP BY vb.vendor_id
  ),
  pay_agg AS (
    SELECT
      p.vendor_id,
      COUNT(*) AS total_payments_count,
      COALESCE(SUM(p.amount), 0) AS total_payments_out,
      COALESCE(SUM(p.amount) FILTER (WHERE p.payment_kind = 'DIRECT_PAYMENT'), 0) AS direct_payments_total,
      COALESCE(SUM(p.unallocated_amount), 0) AS advance_balance,
      MAX(p.payment_date) AS last_payment_date
    FROM public.payments p
    WHERE p.business_id = v_biz_id AND p.deleted_at IS NULL
    GROUP BY p.vendor_id
  ),
  combined AS (
    SELECT
      v.id,
      v.name,
      v.type,
      v.mobile,
      v.whatsapp,
      v.email,
      v.address,
      v.city,
      v.notes,
      v.possible_duplicate,
      v.created_at,
      COALESCE(ba.total_bills, 0) AS total_bills,
      COALESCE(ba.unpaid_bills_count, 0) AS unpaid_bills_count,
      COALESCE(ba.total_billed, 0) AS total_billed,
      COALESCE(ba.total_billed_paid, 0) AS total_paid_against_bills,
      COALESCE(pa.total_payments_out, 0) AS total_paid,
      COALESCE(pa.direct_payments_total, 0) AS direct_payments_total,
      COALESCE(ba.outstanding_balance, 0) AS outstanding_balance,
      COALESCE(ba.overdue_amount, 0) AS overdue_amount,
      COALESCE(pa.advance_balance, 0) AS advance_balance,
      pa.last_payment_date
    FROM public.vendors v
    LEFT JOIN bill_agg ba ON ba.vendor_id = v.id
    LEFT JOIN pay_agg pa ON pa.vendor_id = v.id
    WHERE v.business_id = v_biz_id AND v.deleted_at IS NULL
    ORDER BY COALESCE(ba.outstanding_balance, 0) DESC, v.name ASC
  )
  SELECT COALESCE(jsonb_agg(to_jsonb(c.*)), '[]'::jsonb)
  INTO v_rows
  FROM combined c;

  RETURN v_rows;
END;
$$;

REVOKE ALL ON FUNCTION public.vendor_outstanding_summary() FROM anon, public;
GRANT EXECUTE ON FUNCTION public.vendor_outstanding_summary() TO authenticated;


-- ----------------------------------------------------------------------------
-- 7. ENHANCED vendor_ledger & party_ledger_report('VENDOR')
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

  -- Current overall AP payable, overdue & unused advance (all-time active state)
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

  -- Opening payable balance strictly before p_from_date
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

  -- Period totals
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

  -- Vendor Bills list in period (with derived status + allocations)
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
        'created_at', vb.created_at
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

  -- Payments list in period (with allocated bills summary)
  SELECT COALESCE(
    jsonb_agg(
      jsonb_build_object(
        'id', p.id,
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
        'invoice_id', p.invoice_id,
        'invoice_number', inv.number,
        'notes', p.notes,
        'allocations', COALESCE((
          SELECT jsonb_agg(
            jsonb_build_object(
              'vendor_bill_id', vpa.vendor_bill_id,
              'bill_number', vb.number,
              'vendor_invoice_no', vb.vendor_invoice_no,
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

  -- Unused advance payments available for apply_vendor_advance UI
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

  -- Chronological AP Ledger Entries with Running Payable Balance
  WITH raw_entries AS (
    -- 1. Active Vendor Bills (increase Payable)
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

    -- 2. Payments Out (BILL_PAYMENT / ADVANCE / DIRECT_PAYMENT)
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

    -- 3. Advance Adjustments Applied to Bills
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


-- 7B. party_ledger_report(p_party_type, p_from_date, p_to_date, p_search)
-- Keep CUSTOMER branch intact; enhance VENDOR branch with AP payable & advance
CREATE OR REPLACE FUNCTION public.party_ledger_report(
  p_party_type text,
  p_from_date date DEFAULT NULL,
  p_to_date date DEFAULT NULL,
  p_search text DEFAULT NULL
)
RETURNS jsonb AS $$
DECLARE
  v_biz_id uuid;
  v_role text;
  v_data jsonb;
  v_clean_search text;
BEGIN
  v_biz_id := (SELECT app.current_business_id());
  v_role := (SELECT app.current_role());

  IF v_biz_id IS NULL OR v_role NOT IN ('OWNER', 'ACCOUNTANT') THEN
    RAISE EXCEPTION 'FORBIDDEN' USING ERRCODE = 'P0001';
  END IF;

  v_clean_search := TRIM(COALESCE(p_search, ''));

  IF UPPER(p_party_type) = 'CUSTOMER' THEN
    WITH cust_ledger_data AS (
      SELECT
        c.id,
        c.name AS customer_name,
        c.mobile AS customer_mobile,
        c.type AS customer_type,
        COALESCE(
          (SELECT SUM(i_pre.total) FROM public.invoices i_pre
           WHERE i_pre.customer_id = c.id AND i_pre.business_id = v_biz_id
             AND i_pre.status = 'ACTIVE' AND i_pre.deleted_at IS NULL
             AND p_from_date IS NOT NULL AND i_pre.invoice_date < p_from_date),
          0
        ) - COALESCE(
          (SELECT SUM(r_pre.amount) FROM public.receipts r_pre
           WHERE r_pre.customer_id = c.id AND r_pre.business_id = v_biz_id
             AND r_pre.deleted_at IS NULL
             AND p_from_date IS NOT NULL AND r_pre.receipt_date < p_from_date),
          0
        ) AS opening_balance,
        COALESCE(
          (SELECT SUM(i_cur.total) FROM public.invoices i_cur
           WHERE i_cur.customer_id = c.id AND i_cur.business_id = v_biz_id
             AND i_cur.status = 'ACTIVE' AND i_cur.deleted_at IS NULL
             AND (p_from_date IS NULL OR i_cur.invoice_date >= p_from_date)
             AND (p_to_date IS NULL OR i_cur.invoice_date <= p_to_date)),
          0
        ) AS period_billed,
        COALESCE(
          (SELECT SUM(r_cur.amount) FROM public.receipts r_cur
           WHERE r_cur.customer_id = c.id AND r_cur.business_id = v_biz_id
             AND r_cur.deleted_at IS NULL
             AND (p_from_date IS NULL OR r_cur.receipt_date >= p_from_date)
             AND (p_to_date IS NULL OR r_cur.receipt_date <= p_to_date)),
          0
        ) AS period_paid,
        COALESCE(
          (SELECT COUNT(*) FROM public.invoices i_cnt
           WHERE i_cnt.customer_id = c.id AND i_cnt.business_id = v_biz_id
             AND i_cnt.status = 'ACTIVE' AND i_cnt.deleted_at IS NULL
             AND (p_from_date IS NULL OR i_cnt.invoice_date >= p_from_date)
             AND (p_to_date IS NULL OR i_cnt.invoice_date <= p_to_date)),
          0
        ) AS bill_count,
        COALESCE(
          (SELECT COUNT(*) FROM public.receipts r_cnt
           WHERE r_cnt.customer_id = c.id AND r_cnt.business_id = v_biz_id
             AND r_cnt.deleted_at IS NULL
             AND (p_from_date IS NULL OR r_cnt.receipt_date >= p_from_date)
             AND (p_to_date IS NULL OR r_cnt.receipt_date <= p_to_date)),
          0
        ) AS receipt_count,
        COALESCE(
          (SELECT SUM(r_adv.unallocated_amount) FROM public.receipts r_adv
           WHERE r_adv.customer_id = c.id AND r_adv.business_id = v_biz_id
             AND r_adv.deleted_at IS NULL),
          0
        ) AS advance
      FROM public.customers c
      WHERE c.business_id = v_biz_id
        AND c.deleted_at IS NULL
        AND (
          v_clean_search = ''
          OR c.name ILIKE ('%' || v_clean_search || '%')
          OR c.mobile ILIKE ('%' || v_clean_search || '%')
        )
    ),
    calculated_customers AS (
      SELECT
        cld.*,
        (cld.opening_balance + cld.period_billed - cld.period_paid) AS closing_due
      FROM cust_ledger_data cld
      ORDER BY (cld.opening_balance + cld.period_billed - cld.period_paid) DESC, cld.customer_name ASC
    )
    SELECT jsonb_build_object(
      'party_type', 'CUSTOMER',
      'from_date', p_from_date,
      'to_date', p_to_date,
      'total_opening_balance', COALESCE(SUM(opening_balance), 0),
      'total_period_billed', COALESCE(SUM(period_billed), 0),
      'total_period_paid', COALESCE(SUM(period_paid), 0),
      'total_closing_due', COALESCE(SUM(closing_due), 0),
      'total_advance', COALESCE(SUM(advance), 0),
      'customer_count', COUNT(*),
      'rows', COALESCE(jsonb_agg(to_jsonb(calculated_customers.*)), '[]'::jsonb)
    )
    INTO v_data
    FROM calculated_customers;

    RETURN v_data;

  ELSIF UPPER(p_party_type) = 'VENDOR' THEN
    WITH vendor_ledger_data AS (
      SELECT
        v.id,
        v.name AS vendor_name,
        v.mobile AS vendor_mobile,
        v.type AS vendor_type,
        v.city AS vendor_city,
        COALESCE((
          SELECT SUM(vb.amount)
          FROM public.vendor_bills vb
          WHERE vb.vendor_id = v.id
            AND vb.business_id = v_biz_id
            AND vb.status = 'ACTIVE'
            AND vb.deleted_at IS NULL
            AND (p_from_date IS NULL OR vb.bill_date >= p_from_date)
            AND (p_to_date IS NULL OR vb.bill_date <= p_to_date)
        ), 0) AS total_billed,
        COALESCE((
          SELECT COUNT(*)
          FROM public.vendor_bills vb
          WHERE vb.vendor_id = v.id
            AND vb.business_id = v_biz_id
            AND vb.status = 'ACTIVE'
            AND vb.deleted_at IS NULL
            AND (p_from_date IS NULL OR vb.bill_date >= p_from_date)
            AND (p_to_date IS NULL OR vb.bill_date <= p_to_date)
        ), 0) AS bill_count,
        COALESCE((
          SELECT SUM(vb.amount - vb.paid_amount)
          FROM public.vendor_bills vb
          WHERE vb.vendor_id = v.id
            AND vb.business_id = v_biz_id
            AND vb.status = 'ACTIVE'
            AND vb.deleted_at IS NULL
        ), 0) AS outstanding_balance,
        COALESCE((
          SELECT SUM(p_adv.unallocated_amount)
          FROM public.payments p_adv
          WHERE p_adv.vendor_id = v.id
            AND p_adv.business_id = v_biz_id
            AND p_adv.deleted_at IS NULL
            AND p_adv.unallocated_amount > 0
        ), 0) AS advance_balance,
        COALESCE(SUM(p.amount), 0) AS total_paid,
        COALESCE(SUM(CASE WHEN p.mode = 'CASH' THEN p.amount ELSE 0 END), 0) AS cash_paid,
        COALESCE(SUM(CASE WHEN p.mode <> 'CASH' THEN p.amount ELSE 0 END), 0) AS bank_paid,
        COUNT(p.id) AS payment_count,
        MAX(p.payment_date) AS last_payment_date
      FROM public.vendors v
      LEFT JOIN public.payments p ON p.vendor_id = v.id
        AND p.business_id = v_biz_id
        AND p.deleted_at IS NULL
        AND (p_from_date IS NULL OR p.payment_date >= p_from_date)
        AND (p_to_date IS NULL OR p.payment_date <= p_to_date)
      WHERE v.business_id = v_biz_id
        AND v.deleted_at IS NULL
        AND (
          v_clean_search = ''
          OR v.name ILIKE ('%' || v_clean_search || '%')
          OR v.mobile ILIKE ('%' || v_clean_search || '%')
          OR COALESCE(v.city, '') ILIKE ('%' || v_clean_search || '%')
        )
      GROUP BY v.id, v.name, v.mobile, v.type, v.city
      ORDER BY outstanding_balance DESC, total_paid DESC, v.name ASC
    )
    SELECT jsonb_build_object(
      'party_type', 'VENDOR',
      'from_date', p_from_date,
      'to_date', p_to_date,
      'total_billed', COALESCE(SUM(total_billed), 0),
      'total_outstanding', COALESCE(SUM(outstanding_balance), 0),
      'total_advance', COALESCE(SUM(advance_balance), 0),
      'total_paid', COALESCE(SUM(total_paid), 0),
      'total_cash_paid', COALESCE(SUM(cash_paid), 0),
      'total_bank_paid', COALESCE(SUM(bank_paid), 0),
      'vendor_count', COUNT(*),
      'rows', COALESCE(jsonb_agg(to_jsonb(vendor_ledger_data.*)), '[]'::jsonb)
    )
    INTO v_data
    FROM vendor_ledger_data;

    RETURN v_data;

  ELSE
    RAISE EXCEPTION 'INVALID_PARTY_TYPE' USING ERRCODE = 'P0001';
  END IF;
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '';

REVOKE ALL ON FUNCTION public.party_ledger_report(text, date, date, text) FROM anon, public;
GRANT EXECUTE ON FUNCTION public.party_ledger_report(text, date, date, text) TO authenticated;


-- ----------------------------------------------------------------------------
-- 8. UPDATE soft_delete & purge_deleted_records & global_search
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.soft_delete(
  p_table text,
  p_id uuid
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
  v_allowed boolean := false;
  v_has_records boolean;
BEGIN
  v_biz_id := (SELECT app.current_business_id());
  v_member_id := (SELECT app.current_member_id());
  v_role := (SELECT app.current_role());

  IF v_biz_id IS NULL OR v_member_id IS NULL THEN
    RAISE EXCEPTION 'UNAUTHORIZED' USING ERRCODE = 'P0001';
  END IF;

  IF p_table NOT IN (
    'customers', 'services', 'job_type_steps', 'vendors', 'payments',
    'expense_categories', 'expenses', 'loans', 'receipts', 'money_transfers', 'bank_accounts', 'whatsapp_templates'
  ) THEN
    RAISE EXCEPTION 'INVALID_TABLE' USING ERRCODE = 'P0001';
  END IF;

  IF v_role = 'OWNER' THEN
    v_allowed := true;
  ELSIF v_role = 'ACCOUNTANT' THEN
    IF p_table IN ('customers', 'vendors', 'payments', 'expenses', 'loans', 'money_transfers') THEN
      v_allowed := true;
    END IF;
  END IF;

  IF NOT v_allowed THEN
    RAISE EXCEPTION 'UNAUTHORIZED' USING ERRCODE = 'P0001';
  END IF;

  IF p_table = 'customers' THEN
    SELECT EXISTS (
      SELECT 1 FROM public.invoices WHERE customer_id = p_id AND business_id = v_biz_id AND deleted_at IS NULL
    ) INTO v_has_records;
    IF v_has_records THEN
      RAISE EXCEPTION 'CUSTOMER_HAS_INVOICES' USING ERRCODE = 'P0001';
    END IF;
  END IF;

  IF p_table = 'vendors' THEN
    SELECT EXISTS (
      SELECT 1 FROM public.vendor_bills WHERE vendor_id = p_id AND business_id = v_biz_id AND deleted_at IS NULL
    ) INTO v_has_records;
    IF v_has_records THEN
      RAISE EXCEPTION 'VENDOR_HAS_BILLS' USING ERRCODE = 'P0001';
    END IF;
    SELECT EXISTS (
      SELECT 1 FROM public.payments WHERE vendor_id = p_id AND business_id = v_biz_id AND deleted_at IS NULL
    ) INTO v_has_records;
    IF v_has_records THEN
      RAISE EXCEPTION 'VENDOR_HAS_PAYMENTS' USING ERRCODE = 'P0001';
    END IF;
  END IF;

  IF p_table = 'payments' THEN
    PERFORM public.delete_vendor_payment(p_id);
    RETURN jsonb_build_object('success', true);
  END IF;

  IF p_table = 'bank_accounts' THEN
    SELECT (
      EXISTS (SELECT 1 FROM public.receipts WHERE bank_account_id = p_id AND business_id = v_biz_id AND deleted_at IS NULL) OR
      EXISTS (SELECT 1 FROM public.payments WHERE bank_account_id = p_id AND business_id = v_biz_id AND deleted_at IS NULL) OR
      EXISTS (SELECT 1 FROM public.expenses WHERE bank_account_id = p_id AND business_id = v_biz_id AND deleted_at IS NULL) OR
      EXISTS (SELECT 1 FROM public.loan_repayments WHERE bank_account_id = p_id AND business_id = v_biz_id AND deleted_at IS NULL) OR
      EXISTS (SELECT 1 FROM public.staff_payouts WHERE bank_account_id = p_id AND business_id = v_biz_id AND deleted_at IS NULL) OR
      EXISTS (SELECT 1 FROM public.money_transfers WHERE (from_account_id = p_id OR to_account_id = p_id) AND business_id = v_biz_id AND deleted_at IS NULL)
    ) INTO v_has_records;
    IF v_has_records THEN
      RAISE EXCEPTION 'BANK_HAS_TRANSACTIONS' USING ERRCODE = 'P0001';
    END IF;
  END IF;

  IF p_table = 'expense_categories' THEN
    SELECT EXISTS (
      SELECT 1 FROM public.expense_categories WHERE id = p_id AND system = true
    ) INTO v_has_records;
    IF v_has_records THEN
      RAISE EXCEPTION 'SYSTEM_CATEGORY_CANNOT_BE_DELETED' USING ERRCODE = 'P0001';
    END IF;
  END IF;

  IF p_table = 'expenses' THEN
    SELECT EXISTS (
      SELECT 1 FROM public.expenses
      WHERE id = p_id AND business_id = v_biz_id AND (loan_repayment_id IS NOT NULL OR staff_id IS NOT NULL)
    ) INTO v_has_records;
    IF v_has_records THEN
      RAISE EXCEPTION 'SYSTEM_EXPENSE_READ_ONLY' USING ERRCODE = 'P0001';
    END IF;
  END IF;

  EXECUTE format(
    'UPDATE public.%I SET deleted_at = now(), deleted_by = %L WHERE id = %L AND business_id = %L AND deleted_at IS NULL',
    p_table, v_member_id, p_id, v_biz_id
  );

  RETURN jsonb_build_object('success', true);
END;
$$;

REVOKE ALL ON FUNCTION public.soft_delete(text, uuid) FROM anon, public;
GRANT EXECUTE ON FUNCTION public.soft_delete(text, uuid) TO authenticated;


CREATE OR REPLACE FUNCTION public.purge_deleted_records()
RETURNS jsonb AS $$
DECLARE
  v_biz_id uuid;
  v_role text;
  v_cutoff timestamptz := now() - interval '30 days';
  v_count int := 0;
  v_step_count int := 0;
BEGIN
  v_biz_id := (SELECT app.current_business_id());
  v_role := (SELECT app.current_role());

  IF v_biz_id IS NULL OR v_role <> 'OWNER' THEN
    RAISE EXCEPTION 'FORBIDDEN' USING ERRCODE = '42501', DETAIL = 'Only Owner can purge deleted records';
  END IF;

  -- 1. Purge job_type_steps for soft-deleted services
  DELETE FROM public.job_type_steps
  WHERE business_id = v_biz_id AND service_id IN (SELECT id FROM public.services WHERE business_id = v_biz_id AND deleted_at < v_cutoff);
  GET DIAGNOSTICS v_step_count = ROW_COUNT;
  v_count := v_count + v_step_count;

  -- 2. Purge standalone receipts (no allocations)
  DELETE FROM public.receipts
  WHERE business_id = v_biz_id AND deleted_at < v_cutoff AND NOT EXISTS (
    SELECT 1 FROM public.receipt_allocations WHERE business_id = v_biz_id AND receipt_id = receipts.id
  );
  GET DIAGNOSTICS v_step_count = ROW_COUNT;
  v_count := v_count + v_step_count;

  -- 3. Purge payments (no allocations)
  DELETE FROM public.payments
  WHERE business_id = v_biz_id AND deleted_at < v_cutoff AND NOT EXISTS (
    SELECT 1 FROM public.vendor_payment_allocations WHERE business_id = v_biz_id AND payment_id = payments.id
  );
  GET DIAGNOSTICS v_step_count = ROW_COUNT;
  v_count := v_count + v_step_count;

  -- 4. Purge unlinked expenses
  DELETE FROM public.expenses
  WHERE business_id = v_biz_id AND deleted_at < v_cutoff AND staff_id IS NULL AND loan_repayment_id IS NULL;
  GET DIAGNOSTICS v_step_count = ROW_COUNT;
  v_count := v_count + v_step_count;

  -- 5. Purge loans (if no repayments)
  DELETE FROM public.loans
  WHERE business_id = v_biz_id AND deleted_at < v_cutoff AND NOT EXISTS (
    SELECT 1 FROM public.loan_repayments WHERE loan_id = loans.id
  );
  GET DIAGNOSTICS v_step_count = ROW_COUNT;
  v_count := v_count + v_step_count;

  -- 6. Purge vendors (if no payments AND no vendor_bills)
  DELETE FROM public.vendors
  WHERE business_id = v_biz_id AND deleted_at < v_cutoff
    AND NOT EXISTS (SELECT 1 FROM public.payments WHERE business_id = v_biz_id AND vendor_id = vendors.id)
    AND NOT EXISTS (SELECT 1 FROM public.vendor_bills WHERE business_id = v_biz_id AND vendor_id = vendors.id);
  GET DIAGNOSTICS v_step_count = ROW_COUNT;
  v_count := v_count + v_step_count;

  -- 7. Purge services (if not used in invoice items or jobs)
  DELETE FROM public.services
  WHERE business_id = v_biz_id AND deleted_at < v_cutoff AND NOT EXISTS (
    SELECT 1 FROM public.invoice_items WHERE business_id = v_biz_id AND service_id = services.id
  ) AND NOT EXISTS (
    SELECT 1 FROM public.jobs WHERE business_id = v_biz_id AND service_id = services.id
  );
  GET DIAGNOSTICS v_step_count = ROW_COUNT;
  v_count := v_count + v_step_count;

  -- 8. Purge customers (if no invoices and no receipts)
  DELETE FROM public.customers
  WHERE business_id = v_biz_id AND deleted_at < v_cutoff AND NOT EXISTS (
    SELECT 1 FROM public.invoices WHERE business_id = v_biz_id AND customer_id = customers.id
  ) AND NOT EXISTS (
    SELECT 1 FROM public.receipts WHERE business_id = v_biz_id AND customer_id = customers.id
  );
  GET DIAGNOSTICS v_step_count = ROW_COUNT;
  v_count := v_count + v_step_count;

  -- 9. Purge whatsapp_templates
  DELETE FROM public.whatsapp_templates WHERE business_id = v_biz_id AND deleted_at < v_cutoff;
  GET DIAGNOSTICS v_step_count = ROW_COUNT;
  v_count := v_count + v_step_count;

  -- 10. Purge money_transfers
  DELETE FROM public.money_transfers WHERE business_id = v_biz_id AND deleted_at < v_cutoff;
  GET DIAGNOSTICS v_step_count = ROW_COUNT;
  v_count := v_count + v_step_count;

  RETURN jsonb_build_object(
    'success', true,
    'purged_rows', v_count,
    'purged_count', v_count,
    'cutoff', v_cutoff
  );
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = '';

REVOKE ALL ON FUNCTION public.purge_deleted_records() FROM anon, public;
GRANT EXECUTE ON FUNCTION public.purge_deleted_records() TO authenticated;


CREATE OR REPLACE FUNCTION public.global_search(
  q text
)
RETURNS jsonb AS $$
DECLARE
  v_biz_id uuid;
  v_role text;
  v_term text;
  v_customers jsonb := '[]'::jsonb;
  v_invoices jsonb := '[]'::jsonb;
  v_receipts jsonb := '[]'::jsonb;
  v_vendors jsonb := '[]'::jsonb;
  v_vendor_bills jsonb := '[]'::jsonb;
BEGIN
  v_biz_id := (SELECT app.current_business_id());
  v_role := (SELECT app.current_role());

  IF v_biz_id IS NULL OR v_role NOT IN ('OWNER', 'ACCOUNTANT', 'STAFF') THEN
    RAISE EXCEPTION 'FORBIDDEN' USING ERRCODE = 'P0001';
  END IF;

  v_term := TRIM(COALESCE(q, ''));
  IF LENGTH(v_term) < 2 THEN
    RETURN jsonb_build_object(
      'customers', '[]'::jsonb,
      'invoices', '[]'::jsonb,
      'receipts', '[]'::jsonb,
      'vendors', '[]'::jsonb,
      'vendor_bills', '[]'::jsonb
    );
  END IF;

  SELECT COALESCE(
    jsonb_agg(jsonb_build_object('id', c.id, 'name', c.name, 'mobile', c.mobile, 'type', c.type)),
    '[]'::jsonb
  )
  INTO v_customers
  FROM public.customers c
  WHERE c.business_id = v_biz_id
    AND c.deleted_at IS NULL
    AND (c.name ILIKE '%' || v_term || '%' OR c.mobile ILIKE '%' || v_term || '%')
  LIMIT 5;

  SELECT COALESCE(
    jsonb_agg(jsonb_build_object(
      'id', i.id, 'number', i.number, 'invoice_date', i.invoice_date,
      'party_name', i.party_name, 'party_mobile', i.party_mobile,
      'total', i.total, 'balance', (i.total - i.paid_amount), 'status', i.status
    )),
    '[]'::jsonb
  )
  INTO v_invoices
  FROM public.invoices i
  WHERE i.business_id = v_biz_id
    AND i.deleted_at IS NULL
    AND (i.number ILIKE '%' || v_term || '%' OR i.party_name ILIKE '%' || v_term || '%' OR i.party_mobile ILIKE '%' || v_term || '%')
  LIMIT 5;

  SELECT COALESCE(
    jsonb_agg(jsonb_build_object(
      'id', r.id, 'number', r.number, 'receipt_date', r.receipt_date,
      'amount', r.amount, 'mode', r.mode, 'kind', r.kind, 'reference', r.reference
    )),
    '[]'::jsonb
  )
  INTO v_receipts
  FROM public.receipts r
  WHERE r.business_id = v_biz_id
    AND r.deleted_at IS NULL
    AND (r.number ILIKE '%' || v_term || '%' OR r.reference ILIKE '%' || v_term || '%')
  LIMIT 5;

  IF v_role IN ('OWNER', 'ACCOUNTANT') THEN
    SELECT COALESCE(
      jsonb_agg(jsonb_build_object('id', v.id, 'name', v.name, 'mobile', v.mobile, 'type', v.type, 'city', v.city)),
      '[]'::jsonb
    )
    INTO v_vendors
    FROM public.vendors v
    WHERE v.business_id = v_biz_id
      AND v.deleted_at IS NULL
      AND (v.name ILIKE '%' || v_term || '%' OR COALESCE(v.mobile, '') ILIKE '%' || v_term || '%' OR COALESCE(v.city, '') ILIKE '%' || v_term || '%')
    LIMIT 5;

    SELECT COALESCE(
      jsonb_agg(jsonb_build_object(
        'id', vb.id, 'number', vb.number, 'vendor_invoice_no', vb.vendor_invoice_no,
        'bill_date', vb.bill_date, 'vendor_id', vb.vendor_id, 'vendor_name', v.name,
        'amount', vb.amount, 'balance', (vb.amount - vb.paid_amount), 'status', vb.status
      )),
      '[]'::jsonb
    )
    INTO v_vendor_bills
    FROM public.vendor_bills vb
    JOIN public.vendors v ON v.id = vb.vendor_id
    WHERE vb.business_id = v_biz_id
      AND vb.deleted_at IS NULL
      AND (vb.number ILIKE '%' || v_term || '%' OR COALESCE(vb.vendor_invoice_no, '') ILIKE '%' || v_term || '%' OR v.name ILIKE '%' || v_term || '%' OR vb.description ILIKE '%' || v_term || '%')
    LIMIT 5;
  END IF;

  RETURN jsonb_build_object(
    'customers', v_customers,
    'invoices', v_invoices,
    'receipts', v_receipts,
    'vendors', v_vendors,
    'vendor_bills', v_vendor_bills
  );
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '';

REVOKE ALL ON FUNCTION public.global_search(text) FROM anon, public;
GRANT EXECUTE ON FUNCTION public.global_search(text) TO authenticated;


-- ----------------------------------------------------------------------------
-- 9. DASHBOARD RPC — Expense Recognition on Vendor Bills + Direct Payments Only
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.dashboard()
RETURNS jsonb AS $$
DECLARE
  v_biz_id uuid;
  v_role text;
  v_today date;
  v_month_start date;
  v_month_end date;
  v_fy_start date;
  v_fy_end date;
  v_fy_label text;

  v_yesterday date;
  v_last_month_start date;
  v_last_month_end date;
  v_last_fy_start date;
  v_last_fy_end date;

  v_biz public.businesses%ROWTYPE;
  v_red_days int;
  v_yellow_days int;

  v_today_bills_count int := 0;
  v_today_income numeric(14,2) := 0;
  v_today_payments numeric(14,2) := 0;
  v_today_expenses numeric(14,2) := 0;
  v_today_outgoing numeric(14,2) := 0;
  v_today_net_profit numeric(14,2) := 0;
  v_today_payment_methods jsonb;
  v_today_top_services jsonb;
  v_today_chart_data jsonb := '[]'::jsonb;

  v_yesterday_income numeric(14,2) := 0;
  v_yesterday_payments numeric(14,2) := 0;
  v_yesterday_expenses numeric(14,2) := 0;
  v_yesterday_outgoing numeric(14,2) := 0;
  v_yesterday_net_profit numeric(14,2) := 0;

  v_month_bills_count int := 0;
  v_month_income numeric(14,2) := 0;
  v_month_payments numeric(14,2) := 0;
  v_month_expenses numeric(14,2) := 0;
  v_month_outgoing numeric(14,2) := 0;
  v_month_net_profit numeric(14,2) := 0;
  v_month_payment_methods jsonb;
  v_month_top_services jsonb;
  v_month_chart_data jsonb;

  v_last_month_income numeric(14,2) := 0;
  v_last_month_payments numeric(14,2) := 0;
  v_last_month_expenses numeric(14,2) := 0;
  v_last_month_outgoing numeric(14,2) := 0;
  v_last_month_net_profit numeric(14,2) := 0;

  v_year_bills_count int := 0;
  v_year_income numeric(14,2) := 0;
  v_year_payments numeric(14,2) := 0;
  v_year_expenses numeric(14,2) := 0;
  v_year_outgoing numeric(14,2) := 0;
  v_year_net_profit numeric(14,2) := 0;
  v_year_payment_methods jsonb;
  v_year_top_services jsonb;
  v_year_chart_data jsonb;

  v_last_year_income numeric(14,2) := 0;
  v_last_year_payments numeric(14,2) := 0;
  v_last_year_expenses numeric(14,2) := 0;
  v_last_year_outgoing numeric(14,2) := 0;
  v_last_year_net_profit numeric(14,2) := 0;

  v_total_outstanding numeric(14,2) := 0;
  v_loan_outstanding numeric(14,2) := 0;
  v_vendor_payable numeric(14,2) := 0;
  v_vendor_advance numeric(14,2) := 0;

  v_jobs_pending int := 0;
  v_jobs_completed_today int := 0;
  v_jobs_completed_total int := 0;
  v_jobs_late int := 0;
  v_jobs_red int := 0;
  v_jobs_yellow int := 0;

  v_overdue_bills_count int := 0;
  v_due_today_bills_count int := 0;

  v_recent_bills jsonb := '[]'::jsonb;
  v_recent_customers jsonb := '[]'::jsonb;
  v_pending_payments jsonb := '[]'::jsonb;
BEGIN
  v_biz_id := (SELECT app.current_business_id());
  v_role := (SELECT app.current_role());
  v_today := (SELECT app.today());

  IF v_biz_id IS NULL OR v_role NOT IN ('OWNER', 'ACCOUNTANT') THEN
    RAISE EXCEPTION 'FORBIDDEN' USING ERRCODE = 'P0001';
  END IF;

  SELECT * INTO v_biz FROM public.businesses WHERE id = v_biz_id;
  v_red_days := COALESCE(v_biz.red_days, 3);
  v_yellow_days := COALESCE(v_biz.yellow_days, 5);

  v_month_start := date_trunc('month', v_today)::date;
  v_month_end := (date_trunc('month', v_today) + interval '1 month - 1 day')::date;

  v_fy_label := public.fy_label(v_today);
  IF EXTRACT(MONTH FROM v_today) >= 4 THEN
    v_fy_start := make_date(EXTRACT(YEAR FROM v_today)::int, 4, 1);
    v_fy_end := make_date(EXTRACT(YEAR FROM v_today)::int + 1, 3, 31);
  ELSE
    v_fy_start := make_date(EXTRACT(YEAR FROM v_today)::int - 1, 4, 1);
    v_fy_end := make_date(EXTRACT(YEAR FROM v_today)::int, 3, 31);
  END IF;

  -- =========================================================
  -- 1. TODAY DATA
  -- =========================================================
  SELECT COUNT(*) INTO v_today_bills_count
  FROM public.invoices
  WHERE business_id = v_biz_id AND invoice_date = v_today AND status = 'ACTIVE' AND deleted_at IS NULL;

  SELECT COALESCE(SUM(amount), 0) INTO v_today_income
  FROM public.receipts
  WHERE business_id = v_biz_id AND receipt_date = v_today AND deleted_at IS NULL;

  -- Vendor outgoing (expense recognition): active vendor bills + legacy DIRECT_PAYMENT only
  SELECT
    COALESCE((
      SELECT SUM(amount) FROM public.vendor_bills
      WHERE business_id = v_biz_id AND bill_date = v_today AND status = 'ACTIVE' AND deleted_at IS NULL
    ), 0) +
    COALESCE((
      SELECT SUM(amount) FROM public.payments
      WHERE business_id = v_biz_id AND payment_date = v_today AND payment_kind = 'DIRECT_PAYMENT' AND deleted_at IS NULL
    ), 0)
  INTO v_today_payments;

  SELECT COALESCE(SUM(amount), 0) INTO v_today_expenses
  FROM public.expenses
  WHERE business_id = v_biz_id AND expense_date = v_today AND deleted_at IS NULL;

  v_today_outgoing := v_today_payments + v_today_expenses;
  v_today_net_profit := v_today_income - v_today_outgoing;

  v_yesterday := v_today - 1;
  SELECT COALESCE(SUM(amount), 0) INTO v_yesterday_income
  FROM public.receipts
  WHERE business_id = v_biz_id AND receipt_date = v_yesterday AND deleted_at IS NULL;

  SELECT
    COALESCE((
      SELECT SUM(amount) FROM public.vendor_bills
      WHERE business_id = v_biz_id AND bill_date = v_yesterday AND status = 'ACTIVE' AND deleted_at IS NULL
    ), 0) +
    COALESCE((
      SELECT SUM(amount) FROM public.payments
      WHERE business_id = v_biz_id AND payment_date = v_yesterday AND payment_kind = 'DIRECT_PAYMENT' AND deleted_at IS NULL
    ), 0)
  INTO v_yesterday_payments;

  SELECT COALESCE(SUM(amount), 0) INTO v_yesterday_expenses
  FROM public.expenses
  WHERE business_id = v_biz_id AND expense_date = v_yesterday AND deleted_at IS NULL;

  v_yesterday_outgoing := v_yesterday_payments + v_yesterday_expenses;
  v_yesterday_net_profit := v_yesterday_income - v_yesterday_outgoing;

  SELECT jsonb_build_object(
    'cash', COALESCE(SUM(amount) FILTER (WHERE mode = 'CASH'), 0),
    'upi', COALESCE(SUM(amount) FILTER (WHERE mode = 'UPI'), 0),
    'bank', COALESCE(SUM(amount) FILTER (WHERE mode IN ('BANK', 'CHEQUE')), 0),
    'card', COALESCE(SUM(amount) FILTER (WHERE mode = 'CARD'), 0),
    'total', COALESCE(SUM(amount), 0)
  )
  INTO v_today_payment_methods
  FROM public.receipts
  WHERE business_id = v_biz_id AND receipt_date = v_today AND deleted_at IS NULL;

  SELECT COALESCE(jsonb_agg(sub), '[]'::jsonb)
  INTO v_today_top_services
  FROM (
    SELECT COALESCE(s.name, ii.description) AS name, COUNT(*)::int AS count, COALESCE(SUM(ii.amount), 0) AS total_amount
    FROM public.invoice_items ii
    JOIN public.invoices i ON i.id = ii.invoice_id
    LEFT JOIN public.services s ON s.id = ii.service_id
    WHERE i.business_id = v_biz_id AND i.invoice_date = v_today AND i.status = 'ACTIVE' AND i.deleted_at IS NULL
    GROUP BY COALESCE(s.name, ii.description)
    ORDER BY count DESC, total_amount DESC
    LIMIT 5
  ) sub;

  -- =========================================================
  -- 2. THIS MONTH DATA
  -- =========================================================
  SELECT COUNT(*) INTO v_month_bills_count
  FROM public.invoices
  WHERE business_id = v_biz_id AND invoice_date >= v_month_start AND invoice_date <= v_month_end AND status = 'ACTIVE' AND deleted_at IS NULL;

  SELECT COALESCE(SUM(amount), 0) INTO v_month_income
  FROM public.receipts
  WHERE business_id = v_biz_id AND receipt_date >= v_month_start AND receipt_date <= v_month_end AND deleted_at IS NULL;

  SELECT
    COALESCE((
      SELECT SUM(amount) FROM public.vendor_bills
      WHERE business_id = v_biz_id AND bill_date >= v_month_start AND bill_date <= v_month_end AND status = 'ACTIVE' AND deleted_at IS NULL
    ), 0) +
    COALESCE((
      SELECT SUM(amount) FROM public.payments
      WHERE business_id = v_biz_id AND payment_date >= v_month_start AND payment_date <= v_month_end AND payment_kind = 'DIRECT_PAYMENT' AND deleted_at IS NULL
    ), 0)
  INTO v_month_payments;

  SELECT COALESCE(SUM(amount), 0) INTO v_month_expenses
  FROM public.expenses
  WHERE business_id = v_biz_id AND expense_date >= v_month_start AND expense_date <= v_month_end AND deleted_at IS NULL;

  v_month_outgoing := v_month_payments + v_month_expenses;
  v_month_net_profit := v_month_income - v_month_outgoing;

  v_last_month_start := (date_trunc('month', v_today) - interval '1 month')::date;
  v_last_month_end := (date_trunc('month', v_today) - interval '1 day')::date;

  SELECT COALESCE(SUM(amount), 0) INTO v_last_month_income
  FROM public.receipts
  WHERE business_id = v_biz_id AND receipt_date >= v_last_month_start AND receipt_date <= v_last_month_end AND deleted_at IS NULL;

  SELECT
    COALESCE((
      SELECT SUM(amount) FROM public.vendor_bills
      WHERE business_id = v_biz_id AND bill_date >= v_last_month_start AND bill_date <= v_last_month_end AND status = 'ACTIVE' AND deleted_at IS NULL
    ), 0) +
    COALESCE((
      SELECT SUM(amount) FROM public.payments
      WHERE business_id = v_biz_id AND payment_date >= v_last_month_start AND payment_date <= v_last_month_end AND payment_kind = 'DIRECT_PAYMENT' AND deleted_at IS NULL
    ), 0)
  INTO v_last_month_payments;

  SELECT COALESCE(SUM(amount), 0) INTO v_last_month_expenses
  FROM public.expenses
  WHERE business_id = v_biz_id AND expense_date >= v_last_month_start AND expense_date <= v_last_month_end AND deleted_at IS NULL;

  v_last_month_outgoing := v_last_month_payments + v_last_month_expenses;
  v_last_month_net_profit := v_last_month_income - v_last_month_outgoing;

  SELECT jsonb_build_object(
    'cash', COALESCE(SUM(amount) FILTER (WHERE mode = 'CASH'), 0),
    'upi', COALESCE(SUM(amount) FILTER (WHERE mode = 'UPI'), 0),
    'bank', COALESCE(SUM(amount) FILTER (WHERE mode IN ('BANK', 'CHEQUE')), 0),
    'card', COALESCE(SUM(amount) FILTER (WHERE mode = 'CARD'), 0),
    'total', COALESCE(SUM(amount), 0)
  )
  INTO v_month_payment_methods
  FROM public.receipts
  WHERE business_id = v_biz_id AND receipt_date >= v_month_start AND receipt_date <= v_month_end AND deleted_at IS NULL;

  SELECT COALESCE(jsonb_agg(sub), '[]'::jsonb)
  INTO v_month_top_services
  FROM (
    SELECT COALESCE(s.name, ii.description) AS name, COUNT(*)::int AS count, COALESCE(SUM(ii.amount), 0) AS total_amount
    FROM public.invoice_items ii
    JOIN public.invoices i ON i.id = ii.invoice_id
    LEFT JOIN public.services s ON s.id = ii.service_id
    WHERE i.business_id = v_biz_id AND i.invoice_date >= v_month_start AND i.invoice_date <= v_month_end AND i.status = 'ACTIVE' AND i.deleted_at IS NULL
    GROUP BY COALESCE(s.name, ii.description)
    ORDER BY count DESC, total_amount DESC
    LIMIT 5
  ) sub;

  SELECT COALESCE(jsonb_agg(sub), '[]'::jsonb)
  INTO v_month_chart_data
  FROM (
    SELECT
      to_char(d.date, 'DD Mon') AS date,
      d.date AS raw_date,
      COALESCE((
        SELECT SUM(r.amount) FROM public.receipts r
        WHERE r.business_id = v_biz_id AND r.receipt_date = d.date AND r.deleted_at IS NULL
      ), 0) AS income,
      COALESCE((
        SELECT SUM(vb.amount) FROM public.vendor_bills vb
        WHERE vb.business_id = v_biz_id AND vb.bill_date = d.date AND vb.status = 'ACTIVE' AND vb.deleted_at IS NULL
      ), 0) +
      COALESCE((
        SELECT SUM(p.amount) FROM public.payments p
        WHERE p.business_id = v_biz_id AND p.payment_date = d.date AND p.payment_kind = 'DIRECT_PAYMENT' AND p.deleted_at IS NULL
      ), 0) +
      COALESCE((
        SELECT SUM(e.amount) FROM public.expenses e
        WHERE e.business_id = v_biz_id AND e.expense_date = d.date AND e.deleted_at IS NULL
      ), 0) AS outgoing
    FROM generate_series(v_month_start, v_today, '1 day'::interval) d(date)
    ORDER BY d.date ASC
  ) sub;

  -- =========================================================
  -- 3. THIS YEAR DATA (FY)
  -- =========================================================
  SELECT COUNT(*) INTO v_year_bills_count
  FROM public.invoices
  WHERE business_id = v_biz_id AND invoice_date >= v_fy_start AND invoice_date <= v_fy_end AND status = 'ACTIVE' AND deleted_at IS NULL;

  SELECT COALESCE(SUM(amount), 0) INTO v_year_income
  FROM public.receipts
  WHERE business_id = v_biz_id AND receipt_date >= v_fy_start AND receipt_date <= v_fy_end AND deleted_at IS NULL;

  SELECT
    COALESCE((
      SELECT SUM(amount) FROM public.vendor_bills
      WHERE business_id = v_biz_id AND bill_date >= v_fy_start AND bill_date <= v_fy_end AND status = 'ACTIVE' AND deleted_at IS NULL
    ), 0) +
    COALESCE((
      SELECT SUM(amount) FROM public.payments
      WHERE business_id = v_biz_id AND payment_date >= v_fy_start AND payment_date <= v_fy_end AND payment_kind = 'DIRECT_PAYMENT' AND deleted_at IS NULL
    ), 0)
  INTO v_year_payments;

  SELECT COALESCE(SUM(amount), 0) INTO v_year_expenses
  FROM public.expenses
  WHERE business_id = v_biz_id AND expense_date >= v_fy_start AND expense_date <= v_fy_end AND deleted_at IS NULL;

  v_year_outgoing := v_year_payments + v_year_expenses;
  v_year_net_profit := v_year_income - v_year_outgoing;

  v_last_fy_start := (v_fy_start - interval '1 year')::date;
  v_last_fy_end := (v_fy_start - interval '1 day')::date;

  SELECT COALESCE(SUM(amount), 0) INTO v_last_year_income
  FROM public.receipts
  WHERE business_id = v_biz_id AND receipt_date >= v_last_fy_start AND receipt_date <= v_last_fy_end AND deleted_at IS NULL;

  SELECT
    COALESCE((
      SELECT SUM(amount) FROM public.vendor_bills
      WHERE business_id = v_biz_id AND bill_date >= v_last_fy_start AND bill_date <= v_last_fy_end AND status = 'ACTIVE' AND deleted_at IS NULL
    ), 0) +
    COALESCE((
      SELECT SUM(amount) FROM public.payments
      WHERE business_id = v_biz_id AND payment_date >= v_last_fy_start AND payment_date <= v_last_fy_end AND payment_kind = 'DIRECT_PAYMENT' AND deleted_at IS NULL
    ), 0)
  INTO v_last_year_payments;

  SELECT COALESCE(SUM(amount), 0) INTO v_last_year_expenses
  FROM public.expenses
  WHERE business_id = v_biz_id AND expense_date >= v_last_fy_start AND expense_date <= v_last_fy_end AND deleted_at IS NULL;

  v_last_year_outgoing := v_last_year_payments + v_last_year_expenses;
  v_last_year_net_profit := v_last_year_income - v_last_year_outgoing;

  SELECT jsonb_build_object(
    'cash', COALESCE(SUM(amount) FILTER (WHERE mode = 'CASH'), 0),
    'upi', COALESCE(SUM(amount) FILTER (WHERE mode = 'UPI'), 0),
    'bank', COALESCE(SUM(amount) FILTER (WHERE mode IN ('BANK', 'CHEQUE')), 0),
    'card', COALESCE(SUM(amount) FILTER (WHERE mode = 'CARD'), 0),
    'total', COALESCE(SUM(amount), 0)
  )
  INTO v_year_payment_methods
  FROM public.receipts
  WHERE business_id = v_biz_id AND receipt_date >= v_fy_start AND receipt_date <= v_fy_end AND deleted_at IS NULL;

  SELECT COALESCE(jsonb_agg(sub), '[]'::jsonb)
  INTO v_year_top_services
  FROM (
    SELECT COALESCE(s.name, ii.description) AS name, COUNT(*)::int AS count, COALESCE(SUM(ii.amount), 0) AS total_amount
    FROM public.invoice_items ii
    JOIN public.invoices i ON i.id = ii.invoice_id
    LEFT JOIN public.services s ON s.id = ii.service_id
    WHERE i.business_id = v_biz_id AND i.invoice_date >= v_fy_start AND i.invoice_date <= v_fy_end AND i.status = 'ACTIVE' AND i.deleted_at IS NULL
    GROUP BY COALESCE(s.name, ii.description)
    ORDER BY count DESC, total_amount DESC
    LIMIT 5
  ) sub;

  SELECT COALESCE(jsonb_agg(sub), '[]'::jsonb)
  INTO v_year_chart_data
  FROM (
    SELECT
      to_char(m.date, 'Mon YYYY') AS date,
      m.date AS raw_date,
      COALESCE((
        SELECT SUM(r.amount) FROM public.receipts r
        WHERE r.business_id = v_biz_id AND r.receipt_date >= m.date::date AND r.receipt_date < (m.date + '1 month'::interval)::date AND r.deleted_at IS NULL
      ), 0) AS income,
      COALESCE((
        SELECT SUM(vb.amount) FROM public.vendor_bills vb
        WHERE vb.business_id = v_biz_id AND vb.bill_date >= m.date::date AND vb.bill_date < (m.date + '1 month'::interval)::date AND vb.status = 'ACTIVE' AND vb.deleted_at IS NULL
      ), 0) +
      COALESCE((
        SELECT SUM(p.amount) FROM public.payments p
        WHERE p.business_id = v_biz_id AND p.payment_date >= m.date::date AND p.payment_date < (m.date + '1 month'::interval)::date AND p.payment_kind = 'DIRECT_PAYMENT' AND p.deleted_at IS NULL
      ), 0) +
      COALESCE((
        SELECT SUM(e.amount) FROM public.expenses e
        WHERE e.business_id = v_biz_id AND e.expense_date >= m.date::date AND e.expense_date < (m.date + '1 month'::interval)::date AND e.deleted_at IS NULL
      ), 0) AS outgoing
    FROM generate_series(v_fy_start, v_today, '1 month'::interval) m(date)
    ORDER BY m.date ASC
  ) sub;

  -- =========================================================
  -- 4. DUES, LOANS & VENDOR AP
  -- =========================================================
  SELECT COALESCE(SUM(total - paid_amount), 0) INTO v_total_outstanding
  FROM public.invoices
  WHERE business_id = v_biz_id AND status = 'ACTIVE' AND total > paid_amount AND deleted_at IS NULL;

  SELECT COALESCE(
    (SELECT SUM(amount) FROM public.loans WHERE business_id = v_biz_id AND deleted_at IS NULL), 0
  ) - COALESCE(
    (SELECT SUM(lr.principal) FROM public.loan_repayments lr JOIN public.loans l ON l.id = lr.loan_id WHERE l.business_id = v_biz_id AND lr.deleted_at IS NULL), 0
  ) INTO v_loan_outstanding;

  SELECT COALESCE(SUM(amount - paid_amount), 0) INTO v_vendor_payable
  FROM public.vendor_bills
  WHERE business_id = v_biz_id AND status = 'ACTIVE' AND amount > paid_amount AND deleted_at IS NULL;

  SELECT COALESCE(SUM(unallocated_amount), 0) INTO v_vendor_advance
  FROM public.payments
  WHERE business_id = v_biz_id AND deleted_at IS NULL AND unallocated_amount > 0;

  -- =========================================================
  -- 5. JOBS
  -- =========================================================
  IF v_biz.job_management_enabled THEN
    SELECT COUNT(*) INTO v_jobs_pending FROM public.jobs
    WHERE business_id = v_biz_id AND status = 'IN_PROGRESS' AND deleted_at IS NULL;

    SELECT COUNT(*) INTO v_jobs_completed_today FROM public.jobs
    WHERE business_id = v_biz_id AND status = 'COMPLETED' AND completed_at::date = v_today AND deleted_at IS NULL;

    SELECT COUNT(*) INTO v_jobs_completed_total FROM public.jobs
    WHERE business_id = v_biz_id AND status = 'COMPLETED' AND deleted_at IS NULL;

    SELECT COUNT(*) INTO v_jobs_late FROM public.jobs
    WHERE business_id = v_biz_id AND status = 'IN_PROGRESS' AND deadline_date < v_today AND deleted_at IS NULL;

    SELECT COUNT(*) INTO v_jobs_red FROM public.jobs
    WHERE business_id = v_biz_id AND status = 'IN_PROGRESS' AND deadline_date >= v_today AND (deadline_date - v_today) <= v_red_days AND deleted_at IS NULL;

    SELECT COUNT(*) INTO v_jobs_yellow FROM public.jobs
    WHERE business_id = v_biz_id AND status = 'IN_PROGRESS' AND (deadline_date - v_today) > v_red_days AND (deadline_date - v_today) <= v_yellow_days AND deleted_at IS NULL;
  END IF;

  -- =========================================================
  -- 6. ALERTS & RECENT DATA
  -- =========================================================
  SELECT COUNT(*) INTO v_overdue_bills_count FROM public.invoices
  WHERE business_id = v_biz_id AND status = 'ACTIVE' AND total > paid_amount AND due_date < v_today AND deleted_at IS NULL;

  SELECT COUNT(*) INTO v_due_today_bills_count FROM public.invoices
  WHERE business_id = v_biz_id AND status = 'ACTIVE' AND total > paid_amount AND due_date = v_today AND deleted_at IS NULL;

  SELECT COALESCE(jsonb_agg(sub), '[]'::jsonb) INTO v_recent_bills
  FROM (
    SELECT id, number, invoice_date, due_date, party_name, party_mobile,
           total, paid_amount, (total - paid_amount) AS balance, status, created_at
    FROM public.invoices
    WHERE business_id = v_biz_id AND deleted_at IS NULL
    ORDER BY created_at DESC LIMIT 6
  ) sub;

  SELECT COALESCE(jsonb_agg(sub), '[]'::jsonb) INTO v_recent_customers
  FROM (
    SELECT id, name, mobile, type, created_at
    FROM public.customers
    WHERE business_id = v_biz_id AND deleted_at IS NULL
    ORDER BY created_at DESC LIMIT 5
  ) sub;

  SELECT COALESCE(jsonb_agg(sub), '[]'::jsonb) INTO v_pending_payments
  FROM (
    SELECT id, number, party_name, party_mobile, total, paid_amount,
           (total - paid_amount) AS balance, due_date
    FROM public.invoices
    WHERE business_id = v_biz_id AND status = 'ACTIVE' AND total > paid_amount AND due_date < v_today AND deleted_at IS NULL
    ORDER BY due_date ASC LIMIT 5
  ) sub;

  RETURN jsonb_build_object(
    'today', jsonb_build_object(
      'label', 'Today', 'date', v_today, 'bills_count', v_today_bills_count,
      'income', v_today_income, 'payments', v_today_payments, 'expenses', v_today_expenses,
      'outgoing', v_today_outgoing, 'net_profit', v_today_net_profit,
      'payment_methods', v_today_payment_methods, 'top_services', v_today_top_services,
      'chart_data', v_today_chart_data, 'total_outstanding', v_total_outstanding,
      'loan_outstanding', v_loan_outstanding, 'vendor_payable', v_vendor_payable,
      'vendor_advance', v_vendor_advance,
      'prev_income', v_yesterday_income, 'prev_outgoing', v_yesterday_outgoing,
      'prev_net_profit', v_yesterday_net_profit, 'comparison_label', 'vs yesterday'
    ),
    'this_month', jsonb_build_object(
      'label', 'This Month', 'month_label', to_char(v_today, 'Mon YYYY'),
      'start_date', v_month_start, 'end_date', v_month_end, 'bills_count', v_month_bills_count,
      'income', v_month_income, 'payments', v_month_payments, 'expenses', v_month_expenses,
      'outgoing', v_month_outgoing, 'net_profit', v_month_net_profit,
      'payment_methods', v_month_payment_methods, 'top_services', v_month_top_services,
      'chart_data', v_month_chart_data, 'total_outstanding', v_total_outstanding,
      'loan_outstanding', v_loan_outstanding, 'vendor_payable', v_vendor_payable,
      'vendor_advance', v_vendor_advance,
      'prev_income', v_last_month_income, 'prev_outgoing', v_last_month_outgoing,
      'prev_net_profit', v_last_month_net_profit, 'comparison_label', 'vs last month'
    ),
    'this_year', jsonb_build_object(
      'label', 'This Year', 'fy_label', v_fy_label,
      'start_date', v_fy_start, 'end_date', v_fy_end, 'bills_count', v_year_bills_count,
      'income', v_year_income, 'payments', v_year_payments, 'expenses', v_year_expenses,
      'outgoing', v_year_outgoing, 'net_profit', v_year_net_profit,
      'payment_methods', v_year_payment_methods, 'top_services', v_year_top_services,
      'chart_data', v_year_chart_data, 'total_outstanding', v_total_outstanding,
      'loan_outstanding', v_loan_outstanding, 'vendor_payable', v_vendor_payable,
      'vendor_advance', v_vendor_advance,
      'prev_income', v_last_year_income, 'prev_outgoing', v_last_year_outgoing,
      'prev_net_profit', v_last_year_net_profit, 'comparison_label', 'vs last year'
    ),
    'jobs', jsonb_build_object(
      'enabled', v_biz.job_management_enabled, 'pending', v_jobs_pending,
      'completed_today', v_jobs_completed_today, 'completed_total', v_jobs_completed_total,
      'late_count', v_jobs_late, 'red_count', v_jobs_red, 'yellow_count', v_jobs_yellow,
      'red_days', v_red_days, 'yellow_days', v_yellow_days
    ),
    'alerts', jsonb_build_object(
      'overdue_bills_count', v_overdue_bills_count, 'due_today_bills_count', v_due_today_bills_count
    ),
    'recent_bills', v_recent_bills,
    'recent_customers', v_recent_customers,
    'pending_payments', v_pending_payments
  );
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = '';

REVOKE ALL ON FUNCTION public.dashboard() FROM anon, public;
GRANT EXECUTE ON FUNCTION public.dashboard() TO authenticated;


-- ----------------------------------------------------------------------------
-- 10. REPORTS RPC — AP-Aware P&L + Vendor Bills + Vendor Outstanding Reports
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.report(
  type text,
  params jsonb DEFAULT '{}'::jsonb
)
RETURNS jsonb AS $$
DECLARE
  v_biz_id uuid;
  v_role text;
  v_today date;
  v_fy text;
  v_from date;
  v_to date;
  v_data jsonb;
  v_period text;
  v_period_label text;
  v_biz public.businesses%ROWTYPE;

  v_income numeric(14,2) := 0;
  v_payments numeric(14,2) := 0;
  v_expenses numeric(14,2) := 0;
  v_outgoing numeric(14,2) := 0;
  v_net_profit numeric(14,2) := 0;
  v_total_outstanding numeric(14,2) := 0;
  v_opening_outstanding numeric(14,2) := 0;
  v_prior_remaining_outstanding numeric(14,2) := 0;
  v_period_outstanding numeric(14,2) := 0;
  v_vendor_payable numeric(14,2) := 0;
  v_vendor_advance numeric(14,2) := 0;
  v_loans_taken numeric(14,2) := 0;
  v_principal_repaid numeric(14,2) := 0;
  v_interest_paid numeric(14,2) := 0;
  v_monthly_trend jsonb;
  v_expense_by_cat jsonb;
  v_income_by_cat jsonb;
  v_min_trend_date date;

  v_cb jsonb;
  v_cb_rows jsonb := '[]'::jsonb;
  v_cb_open_total numeric(14,2) := 0;
  v_cb_in_total numeric(14,2) := 0;
  v_cb_out_total numeric(14,2) := 0;
  v_cb_close_total numeric(14,2) := 0;
BEGIN
  v_biz_id := (SELECT app.current_business_id());
  v_role := (SELECT app.current_role());
  v_today := (SELECT app.today());

  IF v_biz_id IS NULL OR v_role NOT IN ('OWNER', 'ACCOUNTANT') THEN
    RAISE EXCEPTION 'FORBIDDEN' USING ERRCODE = 'P0001';
  END IF;

  SELECT * INTO v_biz FROM public.businesses WHERE id = v_biz_id;

  v_period := UPPER(COALESCE(params->>'period', ''));
  v_fy := params->>'fy_label';
  IF v_fy IS NULL THEN
    v_fy := public.fy_label(v_today);
  END IF;

  IF v_period = 'TODAY' THEN
    v_from := v_today;
    v_to := v_today;
    v_period_label := 'Today (' || to_char(v_today, 'DD Mon YYYY') || ')';
  ELSIF v_period = 'MONTH' THEN
    v_from := date_trunc('month', v_today)::date;
    v_to := (date_trunc('month', v_today) + interval '1 month - 1 day')::date;
    v_period_label := 'This Month (' || to_char(v_today, 'Mon YYYY') || ')';
  ELSIF v_period = 'CUSTOM' THEN
    v_from := COALESCE((params->>'from')::date, v_today);
    v_to := COALESCE((params->>'to')::date, v_today);
    v_period_label := to_char(v_from, 'DD Mon YYYY') || ' – ' || to_char(v_to, 'DD Mon YYYY');
  ELSIF v_period = 'ALL' OR (params->>'all_time')::boolean IS TRUE THEN
    v_from := '1970-01-01'::date;
    v_to := (v_today + interval '5 years')::date;
    v_period_label := 'All Time';
  ELSE
    v_from := (params->>'from')::date;
    v_to := (params->>'to')::date;

    IF v_from IS NULL AND v_to IS NULL THEN
      DECLARE
        v_start_year int := split_part(v_fy, '-', 1)::int;
      BEGIN
        v_from := make_date(v_start_year, 4, 1);
        v_to := make_date(v_start_year + 1, 3, 31);
      EXCEPTION WHEN OTHERS THEN
        v_from := date_trunc('year', v_today)::date;
        v_to := (date_trunc('year', v_today) + interval '1 year - 1 day')::date;
      END;
      v_period_label := 'FY ' || v_fy;
    ELSE
      v_period_label := to_char(v_from, 'DD Mon YYYY') || ' – ' || to_char(v_to, 'DD Mon YYYY');
    END IF;
  END IF;

  CASE LOWER(type)
    WHEN 'cash_bank' THEN
      v_cb := public.cash_bank_summary(
        CASE WHEN v_period = 'ALL' THEN NULL ELSE v_from END,
        CASE WHEN v_period = 'ALL' THEN NULL ELSE v_to END
      );

      WITH all_accts AS (
        SELECT
          'CASH'::text AS account_type, NULL::uuid AS id,
          'Cash in Hand'::text AS account_name, 'Physical Cash Drawer'::text AS sub_label,
          COALESCE((v_cb->'cash_in_hand'->>'opening_balance')::numeric, 0) AS opening_balance,
          (v_cb->'cash_in_hand'->>'opening_balance_date')::date AS effective_date,
          COALESCE(v_cb->'cash_in_hand'->>'opening_balance_source', 'MANUAL') AS entry_source,
          v_cb->'cash_in_hand'->>'opening_balance_notes' AS opening_notes,
          COALESCE((v_cb->'cash_in_hand'->>'total_in')::numeric, 0) AS total_in,
          COALESCE((v_cb->'cash_in_hand'->>'total_out')::numeric, 0) AS total_out,
          COALESCE((v_cb->'cash_in_hand'->>'current_balance')::numeric, 0) AS closing_balance,
          0 AS sort_idx
        UNION ALL
        SELECT
          'BANK'::text AS account_type, (elem->>'id')::uuid AS id,
          elem->>'bank_name' AS account_name,
          COALESCE(elem->>'account_name', '') || COALESCE(' · ' || NULLIF(elem->>'account_number', ''), '') AS sub_label,
          COALESCE((elem->>'opening_balance')::numeric, 0) AS opening_balance,
          (elem->>'opening_balance_date')::date AS effective_date,
          COALESCE(elem->>'opening_balance_source', 'MANUAL') AS entry_source,
          elem->>'opening_balance_notes' AS opening_notes,
          COALESCE((elem->>'total_in')::numeric, 0) AS total_in,
          COALESCE((elem->>'total_out')::numeric, 0) AS total_out,
          COALESCE((elem->>'current_balance')::numeric, 0) AS closing_balance,
          1 AS sort_idx
        FROM jsonb_array_elements(COALESCE(v_cb->'bank_accounts', '[]'::jsonb)) elem
      )
      SELECT
        COALESCE(jsonb_agg(to_jsonb(a.*) ORDER BY a.sort_idx ASC, a.account_name ASC), '[]'::jsonb),
        COALESCE(SUM(a.opening_balance), 0), COALESCE(SUM(a.total_in), 0),
        COALESCE(SUM(a.total_out), 0), COALESCE(SUM(a.closing_balance), 0)
      INTO v_cb_rows, v_cb_open_total, v_cb_in_total, v_cb_out_total, v_cb_close_total
      FROM all_accts a;

      RETURN jsonb_build_object(
        'type', 'cash_bank', 'fy_label', v_cb->>'fy_label', 'from', v_from, 'to', v_to,
        'period_label', v_period_label, 'total_opening_balance', v_cb_open_total,
        'total_in', v_cb_in_total, 'total_out', v_cb_out_total,
        'total_closing_balance', v_cb_close_total, 'total_liquid_funds', v_cb_close_total,
        'rows', v_cb_rows,
        'business', jsonb_build_object(
          'id', v_biz.id, 'name', v_biz.name, 'owner_name', v_biz.owner_name,
          'mobile', v_biz.mobile, 'email', v_biz.email, 'address', v_biz.address, 'upi_id', v_biz.upi_id
        )
      );

    WHEN 'customer_ledger' THEN
      v_data := public.party_ledger_report(
        'CUSTOMER',
        CASE WHEN v_period = 'ALL' THEN NULL ELSE v_from END,
        CASE WHEN v_period = 'ALL' THEN NULL ELSE v_to END,
        params->>'search'
      );
      RETURN v_data || jsonb_build_object(
        'period', v_period, 'period_label', v_period_label,
        'business', jsonb_build_object(
          'id', v_biz.id, 'name', v_biz.name, 'owner_name', v_biz.owner_name,
          'mobile', v_biz.mobile, 'email', v_biz.email, 'address', v_biz.address, 'upi_id', v_biz.upi_id
        )
      );

    WHEN 'vendor_ledger' THEN
      v_data := public.party_ledger_report(
        'VENDOR',
        CASE WHEN v_period = 'ALL' THEN NULL ELSE v_from END,
        CASE WHEN v_period = 'ALL' THEN NULL ELSE v_to END,
        params->>'search'
      );
      RETURN v_data || jsonb_build_object(
        'period', v_period, 'period_label', v_period_label,
        'business', jsonb_build_object(
          'id', v_biz.id, 'name', v_biz.name, 'owner_name', v_biz.owner_name,
          'mobile', v_biz.mobile, 'email', v_biz.email, 'address', v_biz.address, 'upi_id', v_biz.upi_id
        )
      );

    WHEN 'pnl' THEN
      SELECT COALESCE(SUM(amount), 0) INTO v_income
      FROM public.receipts
      WHERE business_id = v_biz_id AND receipt_date BETWEEN v_from AND v_to AND deleted_at IS NULL;

      -- Expense recognition: Vendor Bills (active) + legacy DIRECT_PAYMENT rows ONLY
      SELECT
        COALESCE((
          SELECT SUM(amount) FROM public.vendor_bills
          WHERE business_id = v_biz_id AND bill_date BETWEEN v_from AND v_to AND status = 'ACTIVE' AND deleted_at IS NULL
        ), 0) +
        COALESCE((
          SELECT SUM(amount) FROM public.payments
          WHERE business_id = v_biz_id AND payment_date BETWEEN v_from AND v_to AND payment_kind = 'DIRECT_PAYMENT' AND deleted_at IS NULL
        ), 0)
      INTO v_payments;

      SELECT COALESCE(SUM(amount), 0) INTO v_expenses
      FROM public.expenses
      WHERE business_id = v_biz_id AND expense_date BETWEEN v_from AND v_to AND deleted_at IS NULL;

      v_outgoing := v_payments + v_expenses;
      v_net_profit := v_income - v_outgoing;

      SELECT COALESCE(SUM(amount), 0) INTO v_loans_taken
      FROM public.loans
      WHERE business_id = v_biz_id AND loan_date BETWEEN v_from AND v_to AND deleted_at IS NULL;

      SELECT COALESCE(SUM(principal), 0), COALESCE(SUM(interest), 0)
      INTO v_principal_repaid, v_interest_paid
      FROM public.loan_repayments
      WHERE business_id = v_biz_id AND repayment_date BETWEEN v_from AND v_to AND deleted_at IS NULL;

      WITH exp_grouped AS (
        SELECT ec.name AS category_name, COALESCE(SUM(e.amount), 0) AS total
        FROM public.expense_categories ec
        JOIN public.expenses e ON e.category_id = ec.id
        WHERE ec.business_id = v_biz_id AND e.expense_date BETWEEN v_from AND v_to AND e.deleted_at IS NULL
        GROUP BY ec.name ORDER BY total DESC
      )
      SELECT COALESCE(jsonb_agg(jsonb_build_object('category_name', eg.category_name, 'total', eg.total)), '[]'::jsonb)
      INTO v_expense_by_cat FROM exp_grouped eg;

      WITH inc_grouped AS (
        SELECT r.kind, r.income_category, COALESCE(SUM(r.amount), 0) AS total
        FROM public.receipts r
        WHERE r.business_id = v_biz_id AND r.receipt_date BETWEEN v_from AND v_to AND r.deleted_at IS NULL
        GROUP BY r.kind, r.income_category ORDER BY total DESC
      )
      SELECT COALESCE(jsonb_agg(jsonb_build_object('kind', ig.kind, 'category', ig.income_category, 'total', ig.total)), '[]'::jsonb)
      INTO v_income_by_cat FROM inc_grouped ig;

      IF v_period = 'ALL' THEN
        SELECT COALESCE(MIN(receipt_date), date_trunc('year', v_today)::date)
        INTO v_min_trend_date
        FROM public.receipts WHERE business_id = v_biz_id AND deleted_at IS NULL;
      ELSE
        v_min_trend_date := v_from;
      END IF;

      WITH months AS (
        SELECT generate_series(date_trunc('month', v_min_trend_date), date_trunc('month', v_to), '1 month'::interval)::date AS m_start
      ),
      monthly_calc AS (
        SELECT
          to_char(m.m_start, 'Mon YYYY') AS month_label,
          m.m_start,
          COALESCE((
            SELECT SUM(r.amount) FROM public.receipts r
            WHERE r.business_id = v_biz_id AND r.receipt_date >= m.m_start AND r.receipt_date < (m.m_start + interval '1 month')::date AND r.deleted_at IS NULL
          ), 0) AS income,
          COALESCE((
            SELECT SUM(vb.amount) FROM public.vendor_bills vb
            WHERE vb.business_id = v_biz_id AND vb.bill_date >= m.m_start AND vb.bill_date < (m.m_start + interval '1 month')::date AND vb.status = 'ACTIVE' AND vb.deleted_at IS NULL
          ), 0)
          +
          COALESCE((
            SELECT SUM(p.amount) FROM public.payments p
            WHERE p.business_id = v_biz_id AND p.payment_date >= m.m_start AND p.payment_date < (m.m_start + interval '1 month')::date AND p.payment_kind = 'DIRECT_PAYMENT' AND p.deleted_at IS NULL
          ), 0)
          +
          COALESCE((
            SELECT SUM(e.amount) FROM public.expenses e
            WHERE e.business_id = v_biz_id AND e.expense_date >= m.m_start AND e.expense_date < (m.m_start + interval '1 month')::date AND e.deleted_at IS NULL
          ), 0) AS outgoing
        FROM months m
      )
      SELECT COALESCE(
        jsonb_agg(jsonb_build_object('month', mc.month_label, 'income', mc.income, 'outgoing', mc.outgoing, 'profit', (mc.income - mc.outgoing)) ORDER BY mc.m_start ASC),
        '[]'::jsonb
      )
      INTO v_monthly_trend FROM monthly_calc mc;

      WITH inv_balances AS (
        SELECT
          i.id, i.invoice_date,
          GREATEST(0, i.total - (
            CASE
              WHEN i.paid_amount > 0 AND NOT EXISTS (SELECT 1 FROM public.receipt_allocations ra0 WHERE ra0.invoice_id = i.id AND ra0.deleted_at IS NULL)
              THEN i.paid_amount
              ELSE LEAST(i.total, COALESCE((
                SELECT SUM(ra.amount) FROM public.receipt_allocations ra
                JOIN public.receipts r ON r.id = ra.receipt_id
                WHERE ra.invoice_id = i.id AND ra.deleted_at IS NULL AND r.deleted_at IS NULL AND r.receipt_date <= v_to
              ), 0))
            END
          )) AS bal_as_of_to,
          CASE
            WHEN v_period <> 'ALL' AND i.invoice_date < v_from THEN
              GREATEST(0, i.total - (
                CASE
                  WHEN i.paid_amount > 0 AND NOT EXISTS (SELECT 1 FROM public.receipt_allocations ra0 WHERE ra0.invoice_id = i.id AND ra0.deleted_at IS NULL)
                  THEN i.paid_amount
                  ELSE LEAST(i.total, COALESCE((
                    SELECT SUM(ra.amount) FROM public.receipt_allocations ra
                    JOIN public.receipts r ON r.id = ra.receipt_id
                    WHERE ra.invoice_id = i.id AND ra.deleted_at IS NULL AND r.deleted_at IS NULL AND r.receipt_date < v_from
                  ), 0))
                END
              ))
            ELSE 0
          END AS opening_bal
        FROM public.invoices i
        WHERE i.business_id = v_biz_id AND i.status = 'ACTIVE' AND i.deleted_at IS NULL AND i.invoice_date <= v_to
      )
      SELECT
        COALESCE(SUM(bal_as_of_to), 0),
        COALESCE(SUM(opening_bal), 0),
        COALESCE(SUM(CASE WHEN v_period <> 'ALL' AND invoice_date < v_from THEN bal_as_of_to ELSE 0 END), 0),
        COALESCE(SUM(CASE WHEN v_period = 'ALL' OR invoice_date >= v_from THEN bal_as_of_to ELSE 0 END), 0)
      INTO v_total_outstanding, v_opening_outstanding, v_prior_remaining_outstanding, v_period_outstanding
      FROM inv_balances;

      -- Point-in-time Vendor Payable as of v_to & Unused Vendor Advance
      SELECT COALESCE(SUM(
        GREATEST(0, vb.amount - LEAST(vb.amount, COALESCE((
          SELECT SUM(vpa.amount)
          FROM public.vendor_payment_allocations vpa
          JOIN public.payments p ON p.id = vpa.payment_id
          WHERE vpa.vendor_bill_id = vb.id
            AND vpa.deleted_at IS NULL
            AND p.deleted_at IS NULL
            AND (
              (vpa.allocation_type = 'PAYMENT' AND p.payment_date <= v_to)
              OR (vpa.allocation_type = 'ADVANCE' AND vpa.applied_date <= v_to)
            )
        ), 0)))
      ), 0)
      INTO v_vendor_payable
      FROM public.vendor_bills vb
      WHERE vb.business_id = v_biz_id AND vb.status = 'ACTIVE' AND vb.deleted_at IS NULL AND vb.bill_date <= v_to;

      SELECT COALESCE(SUM(unallocated_amount), 0)
      INTO v_vendor_advance
      FROM public.payments
      WHERE business_id = v_biz_id AND deleted_at IS NULL AND payment_date <= v_to AND unallocated_amount > 0;

      RETURN jsonb_build_object(
        'type', 'pnl', 'fy_label', v_fy, 'from', v_from, 'to', v_to, 'period_label', v_period_label,
        'income', v_income, 'outgoing', v_outgoing, 'payments', v_payments, 'expenses', v_expenses,
        'net_profit', v_net_profit, 'total_outstanding', v_total_outstanding,
        'opening_outstanding', v_opening_outstanding,
        'prior_remaining_outstanding', v_prior_remaining_outstanding,
        'period_outstanding', v_period_outstanding,
        'vendor_payable', v_vendor_payable,
        'vendor_advance', v_vendor_advance,
        'loans', jsonb_build_object('taken', v_loans_taken, 'principal_repaid', v_principal_repaid, 'interest_paid', v_interest_paid),
        'expense_categories', v_expense_by_cat, 'income_categories', v_income_by_cat, 'monthly_trend', v_monthly_trend,
        'business', jsonb_build_object(
          'id', v_biz.id, 'name', v_biz.name, 'owner_name', v_biz.owner_name,
          'mobile', v_biz.mobile, 'email', v_biz.email, 'address', v_biz.address, 'upi_id', v_biz.upi_id
        )
      );

    WHEN 'invoices' THEN
      WITH inv_base AS (
        SELECT
          i.id, i.number, i.invoice_date, i.due_date, i.party_name, i.party_mobile,
          i.subtotal, i.discount_amount, i.total, i.paid_amount,
          (i.total - i.paid_amount) AS balance, i.status,
          CASE WHEN i.status = 'ACTIVE' AND (i.total > i.paid_amount) AND i.due_date < v_today THEN true ELSE false END AS is_overdue
        FROM public.invoices i
        WHERE i.business_id = v_biz_id AND i.deleted_at IS NULL AND i.invoice_date BETWEEN v_from AND v_to
      ),
      inv_list AS (
        SELECT * FROM inv_base i
        WHERE (
          params->>'status' IS NULL OR UPPER(params->>'status') = 'ALL'
          OR (UPPER(params->>'status') = 'PAID' AND i.status = 'ACTIVE' AND (i.balance = 0 OR i.paid_amount >= i.total))
          OR (UPPER(params->>'status') = 'UNPAID' AND i.status = 'ACTIVE' AND i.paid_amount = 0)
          OR (UPPER(params->>'status') = 'PARTIAL' AND i.status = 'ACTIVE' AND i.paid_amount > 0 AND i.paid_amount < i.total)
          OR (UPPER(params->>'status') = 'OVERDUE' AND i.status = 'ACTIVE' AND i.is_overdue = true)
          OR (UPPER(params->>'status') = 'CANCELLED' AND i.status = 'CANCELLED')
          OR (i.status = params->>'status')
        )
        ORDER BY i.invoice_date DESC, i.number DESC
      )
      SELECT jsonb_build_object(
        'type', 'invoices', 'from', v_from, 'to', v_to, 'period_label', v_period_label,
        'status_filter', COALESCE(params->>'status', 'ALL'),
        'total_billed', COALESCE(SUM(total), 0), 'total_paid', COALESCE(SUM(paid_amount), 0),
        'total_balance', COALESCE(SUM(balance), 0), 'count', COUNT(*),
        'rows', COALESCE(jsonb_agg(to_jsonb(inv_list.*)), '[]'::jsonb),
        'business', jsonb_build_object(
          'id', v_biz.id, 'name', v_biz.name, 'owner_name', v_biz.owner_name,
          'mobile', v_biz.mobile, 'email', v_biz.email, 'address', v_biz.address, 'upi_id', v_biz.upi_id
        )
      ) INTO v_data FROM inv_list;
      RETURN v_data;

    WHEN 'receipts' THEN
      WITH rec_list AS (
        SELECT r.id, r.number, r.receipt_date, c.name AS customer_name, r.amount,
               r.mode, r.kind, r.income_category, r.reference, r.unallocated_amount
        FROM public.receipts r
        LEFT JOIN public.customers c ON c.id = r.customer_id
        WHERE r.business_id = v_biz_id AND r.deleted_at IS NULL AND r.receipt_date BETWEEN v_from AND v_to
          AND (params->>'mode' IS NULL OR r.mode = params->>'mode')
          AND (params->>'kind' IS NULL OR r.kind = params->>'kind')
        ORDER BY r.receipt_date DESC, r.number DESC
      )
      SELECT jsonb_build_object(
        'type', 'receipts', 'from', v_from, 'to', v_to, 'period_label', v_period_label,
        'total_amount', COALESCE(SUM(amount), 0), 'count', COUNT(*),
        'rows', COALESCE(jsonb_agg(to_jsonb(rec_list.*)), '[]'::jsonb),
        'business', jsonb_build_object(
          'id', v_biz.id, 'name', v_biz.name, 'owner_name', v_biz.owner_name,
          'mobile', v_biz.mobile, 'email', v_biz.email, 'address', v_biz.address, 'upi_id', v_biz.upi_id
        )
      ) INTO v_data FROM rec_list;
      RETURN v_data;

    WHEN 'payments' THEN
      WITH pay_list AS (
        SELECT
          p.id, p.number, p.payment_date, p.payment_kind, v.name AS vendor_name,
          p.description, i.number AS invoice_number, p.amount, p.unallocated_amount,
          p.mode, p.reference, p.notes,
          COALESCE((
            SELECT string_agg(vb.number, ', ' ORDER BY vb.bill_date ASC)
            FROM public.vendor_payment_allocations vpa
            JOIN public.vendor_bills vb ON vb.id = vpa.vendor_bill_id
            WHERE vpa.payment_id = p.id AND vpa.deleted_at IS NULL
          ), '') AS allocated_bills
        FROM public.payments p
        JOIN public.vendors v ON v.id = p.vendor_id
        LEFT JOIN public.invoices i ON i.id = p.invoice_id
        WHERE p.business_id = v_biz_id AND p.deleted_at IS NULL AND p.payment_date BETWEEN v_from AND v_to
          AND (params->>'vendor_id' IS NULL OR p.vendor_id = (params->>'vendor_id')::uuid)
        ORDER BY p.payment_date DESC, p.created_at DESC
      )
      SELECT jsonb_build_object(
        'type', 'payments', 'from', v_from, 'to', v_to, 'period_label', v_period_label,
        'total_amount', COALESCE(SUM(amount), 0), 'count', COUNT(*),
        'rows', COALESCE(jsonb_agg(to_jsonb(pay_list.*)), '[]'::jsonb),
        'business', jsonb_build_object(
          'id', v_biz.id, 'name', v_biz.name, 'owner_name', v_biz.owner_name,
          'mobile', v_biz.mobile, 'email', v_biz.email, 'address', v_biz.address, 'upi_id', v_biz.upi_id
        )
      ) INTO v_data FROM pay_list;
      RETURN v_data;

    WHEN 'vendor_bills' THEN
      WITH vb_base AS (
        SELECT
          vb.id, vb.number, vb.vendor_invoice_no, vb.bill_date, vb.due_date,
          vb.vendor_id, v.name AS vendor_name, v.mobile AS vendor_mobile,
          vb.description, vb.amount, vb.paid_amount,
          (vb.amount - vb.paid_amount) AS balance, vb.status,
          CASE
            WHEN vb.status = 'CANCELLED' THEN 'CANCELLED'
            WHEN vb.paid_amount >= vb.amount THEN 'PAID'
            WHEN vb.due_date IS NOT NULL AND vb.due_date < v_today THEN 'OVERDUE'
            WHEN vb.paid_amount > 0 THEN 'PARTIAL'
            ELSE 'UNPAID'
          END AS derived_status
        FROM public.vendor_bills vb
        JOIN public.vendors v ON v.id = vb.vendor_id
        WHERE vb.business_id = v_biz_id AND vb.deleted_at IS NULL AND vb.bill_date BETWEEN v_from AND v_to
          AND (params->>'vendor_id' IS NULL OR vb.vendor_id = (params->>'vendor_id')::uuid)
      ),
      vb_list AS (
        SELECT * FROM vb_base vb
        WHERE (
          params->>'status' IS NULL OR UPPER(params->>'status') = 'ALL'
          OR UPPER(params->>'status') = vb.derived_status
          OR vb.status = params->>'status'
        )
        ORDER BY vb.bill_date DESC, vb.number DESC
      )
      SELECT jsonb_build_object(
        'type', 'vendor_bills', 'from', v_from, 'to', v_to, 'period_label', v_period_label,
        'status_filter', COALESCE(params->>'status', 'ALL'),
        'total_billed', COALESCE(SUM(amount), 0), 'total_paid', COALESCE(SUM(paid_amount), 0),
        'total_balance', COALESCE(SUM(balance), 0), 'count', COUNT(*),
        'rows', COALESCE(jsonb_agg(to_jsonb(vb_list.*)), '[]'::jsonb),
        'business', jsonb_build_object(
          'id', v_biz.id, 'name', v_biz.name, 'owner_name', v_biz.owner_name,
          'mobile', v_biz.mobile, 'email', v_biz.email, 'address', v_biz.address, 'upi_id', v_biz.upi_id
        )
      ) INTO v_data FROM vb_list;
      RETURN v_data;

    WHEN 'vendor_outstanding' THEN
      WITH vb_as_of AS (
        SELECT
          vb.id, vb.vendor_id, vb.bill_date, vb.due_date, vb.amount,
          LEAST(vb.amount, COALESCE((
            SELECT SUM(vpa.amount)
            FROM public.vendor_payment_allocations vpa
            JOIN public.payments p ON p.id = vpa.payment_id
            WHERE vpa.vendor_bill_id = vb.id
              AND vpa.deleted_at IS NULL
              AND p.deleted_at IS NULL
              AND (
                (vpa.allocation_type = 'PAYMENT' AND p.payment_date <= v_to)
                OR (vpa.allocation_type = 'ADVANCE' AND vpa.applied_date <= v_to)
              )
          ), 0)) AS paid_as_of_to,
          CASE
            WHEN v_period <> 'ALL' AND vb.bill_date < v_from THEN
              LEAST(vb.amount, COALESCE((
                SELECT SUM(vpa.amount)
                FROM public.vendor_payment_allocations vpa
                JOIN public.payments p ON p.id = vpa.payment_id
                WHERE vpa.vendor_bill_id = vb.id
                  AND vpa.deleted_at IS NULL
                  AND p.deleted_at IS NULL
                  AND (
                    (vpa.allocation_type = 'PAYMENT' AND p.payment_date < v_from)
                    OR (vpa.allocation_type = 'ADVANCE' AND vpa.applied_date < v_from)
                  )
              ), 0))
            ELSE 0
          END AS paid_before_from
        FROM public.vendor_bills vb
        WHERE vb.business_id = v_biz_id AND vb.status = 'ACTIVE' AND vb.deleted_at IS NULL AND vb.bill_date <= v_to
      ),
      vb_calc AS (
        SELECT
          va.*,
          GREATEST(0, va.amount - va.paid_as_of_to) AS bal_as_of_to,
          CASE WHEN v_period <> 'ALL' AND va.bill_date < v_from THEN GREATEST(0, va.amount - va.paid_before_from) ELSE 0 END AS opening_bal
        FROM vb_as_of va
      ),
      vendor_dues AS (
        SELECT
          v.id, v.name AS vendor_name, v.mobile AS vendor_mobile, v.type AS vendor_type, v.city AS vendor_city,
          COUNT(vc.id) AS total_bills,
          COALESCE(SUM(vc.amount), 0) AS total_billed,
          COALESCE(SUM(vc.paid_as_of_to), 0) AS total_paid,
          COALESCE(SUM(vc.opening_bal), 0) AS opening_balance,
          COALESCE(SUM(vc.bal_as_of_to), 0) AS balance,
          COALESCE(SUM(CASE WHEN vc.due_date IS NOT NULL AND vc.due_date < LEAST(v_today, v_to) THEN vc.bal_as_of_to ELSE 0 END), 0) AS overdue_balance,
          COALESCE((
            SELECT SUM(p_adv.unallocated_amount) FROM public.payments p_adv
            WHERE p_adv.vendor_id = v.id AND p_adv.business_id = v_biz_id AND p_adv.deleted_at IS NULL AND p_adv.unallocated_amount > 0
          ), 0) AS advance_balance,
          (SELECT MAX(p_last.payment_date) FROM public.payments p_last WHERE p_last.vendor_id = v.id AND p_last.business_id = v_biz_id AND p_last.deleted_at IS NULL) AS last_payment_date
        FROM public.vendors v
        JOIN vb_calc vc ON vc.vendor_id = v.id
        WHERE v.business_id = v_biz_id AND v.deleted_at IS NULL
        GROUP BY v.id, v.name, v.mobile, v.type, v.city
        HAVING COALESCE(SUM(vc.bal_as_of_to), 0) > 0
        ORDER BY balance DESC
      )
      SELECT jsonb_build_object(
        'type', 'vendor_outstanding', 'from', v_from, 'to', v_to, 'period_label', v_period_label,
        'total_outstanding', COALESCE(SUM(balance), 0),
        'total_balance', COALESCE(SUM(balance), 0),
        'opening_outstanding', COALESCE(SUM(opening_balance), 0),
        'total_overdue', COALESCE(SUM(overdue_balance), 0),
        'total_advance', COALESCE(SUM(advance_balance), 0),
        'vendor_count', COUNT(*),
        'rows', COALESCE(jsonb_agg(to_jsonb(vendor_dues.*)), '[]'::jsonb),
        'business', jsonb_build_object(
          'id', v_biz.id, 'name', v_biz.name, 'owner_name', v_biz.owner_name,
          'mobile', v_biz.mobile, 'email', v_biz.email, 'address', v_biz.address, 'upi_id', v_biz.upi_id
        )
      ) INTO v_data FROM vendor_dues;
      RETURN v_data;

    WHEN 'expenses' THEN
      WITH exp_list AS (
        SELECT e.id, e.expense_date, ec.name AS category_name, e.description, e.amount, e.mode, e.payee, e.notes
        FROM public.expenses e
        JOIN public.expense_categories ec ON ec.id = e.category_id
        WHERE e.business_id = v_biz_id AND e.deleted_at IS NULL AND e.expense_date BETWEEN v_from AND v_to
          AND (params->>'category_id' IS NULL OR e.category_id = (params->>'category_id')::uuid)
        ORDER BY e.expense_date DESC
      )
      SELECT jsonb_build_object(
        'type', 'expenses', 'from', v_from, 'to', v_to, 'period_label', v_period_label,
        'total_amount', COALESCE(SUM(amount), 0), 'count', COUNT(*),
        'rows', COALESCE(jsonb_agg(to_jsonb(exp_list.*)), '[]'::jsonb),
        'business', jsonb_build_object(
          'id', v_biz.id, 'name', v_biz.name, 'owner_name', v_biz.owner_name,
          'mobile', v_biz.mobile, 'email', v_biz.email, 'address', v_biz.address, 'upi_id', v_biz.upi_id
        )
      ) INTO v_data FROM exp_list;
      RETURN v_data;

    WHEN 'outstanding' THEN
      WITH inv_as_of AS (
        SELECT
          i.id, i.customer_id, i.invoice_date, i.due_date, i.total,
          CASE
            WHEN i.paid_amount > 0 AND NOT EXISTS (SELECT 1 FROM public.receipt_allocations ra0 WHERE ra0.invoice_id = i.id AND ra0.deleted_at IS NULL)
            THEN i.paid_amount
            ELSE LEAST(i.total, COALESCE((
              SELECT SUM(ra.amount) FROM public.receipt_allocations ra
              JOIN public.receipts r ON r.id = ra.receipt_id
              WHERE ra.invoice_id = i.id AND ra.deleted_at IS NULL AND r.deleted_at IS NULL AND r.receipt_date <= v_to
            ), 0))
          END AS paid_as_of_to,
          CASE
            WHEN v_period <> 'ALL' AND i.invoice_date < v_from THEN
              CASE
                WHEN i.paid_amount > 0 AND NOT EXISTS (SELECT 1 FROM public.receipt_allocations ra0 WHERE ra0.invoice_id = i.id AND ra0.deleted_at IS NULL)
                THEN i.paid_amount
                ELSE LEAST(i.total, COALESCE((
                  SELECT SUM(ra.amount) FROM public.receipt_allocations ra
                  JOIN public.receipts r ON r.id = ra.receipt_id
                  WHERE ra.invoice_id = i.id AND ra.deleted_at IS NULL AND r.deleted_at IS NULL AND r.receipt_date < v_from
                ), 0))
              END
            ELSE 0
          END AS paid_before_from
        FROM public.invoices i
        WHERE i.business_id = v_biz_id AND i.status = 'ACTIVE' AND i.deleted_at IS NULL AND i.invoice_date <= v_to
      ),
      inv_calc AS (
        SELECT ia.*, GREATEST(0, ia.total - ia.paid_as_of_to) AS bal_as_of_to,
          CASE WHEN v_period <> 'ALL' AND ia.invoice_date < v_from THEN GREATEST(0, ia.total - ia.paid_before_from) ELSE 0 END AS opening_bal
        FROM inv_as_of ia
      ),
      dues_query AS (
        SELECT
          c.id, c.name AS customer_name, c.mobile AS customer_mobile, c.type AS customer_type,
          COALESCE(SUM(CASE WHEN ic.bal_as_of_to > 0 THEN ic.total ELSE 0 END), 0) AS total_billed,
          COALESCE(SUM(CASE WHEN ic.bal_as_of_to > 0 THEN ic.paid_as_of_to ELSE 0 END), 0) AS total_paid,
          COALESCE(SUM(ic.opening_bal), 0) AS opening_balance,
          COALESCE(SUM(CASE WHEN v_period <> 'ALL' AND ic.invoice_date < v_from THEN ic.bal_as_of_to ELSE 0 END), 0) AS prior_remaining_balance,
          COALESCE(SUM(CASE WHEN v_period = 'ALL' OR ic.invoice_date >= v_from THEN ic.bal_as_of_to ELSE 0 END), 0) AS period_balance,
          COALESCE(SUM(ic.bal_as_of_to), 0) AS balance,
          COALESCE(SUM(CASE WHEN ic.due_date < LEAST(v_today, v_to) THEN ic.bal_as_of_to ELSE 0 END), 0) AS overdue_balance,
          MIN(CASE WHEN ic.bal_as_of_to > 0 THEN ic.invoice_date ELSE NULL END) AS oldest_invoice_date
        FROM public.customers c
        JOIN inv_calc ic ON ic.customer_id = c.id
        WHERE c.business_id = v_biz_id AND c.deleted_at IS NULL
        GROUP BY c.id, c.name, c.mobile, c.type
        HAVING COALESCE(SUM(ic.bal_as_of_to), 0) > 0
        ORDER BY balance DESC
      )
      SELECT jsonb_build_object(
        'type', 'outstanding', 'from', v_from, 'to', v_to, 'period_label', v_period_label,
        'total_outstanding', COALESCE(SUM(balance), 0), 'opening_outstanding', COALESCE(SUM(opening_balance), 0),
        'prior_remaining_outstanding', COALESCE(SUM(prior_remaining_balance), 0),
        'period_outstanding', COALESCE(SUM(period_balance), 0),
        'total_balance', COALESCE(SUM(balance), 0), 'total_overdue', COALESCE(SUM(overdue_balance), 0),
        'customer_count', COUNT(*), 'rows', COALESCE(jsonb_agg(to_jsonb(dues_query.*)), '[]'::jsonb),
        'business', jsonb_build_object(
          'id', v_biz.id, 'name', v_biz.name, 'owner_name', v_biz.owner_name,
          'mobile', v_biz.mobile, 'email', v_biz.email, 'address', v_biz.address, 'upi_id', v_biz.upi_id
        )
      ) INTO v_data FROM dues_query;
      RETURN v_data;

    WHEN 'loans' THEN
      WITH loan_list AS (
        SELECT
          l.id, l.lender_name, l.loan_date, l.amount AS taken_amount,
          COALESCE(SUM(CASE WHEN lr.repayment_date BETWEEN v_from AND v_to THEN lr.principal ELSE 0 END), 0) AS principal_repaid,
          COALESCE(SUM(CASE WHEN lr.repayment_date BETWEEN v_from AND v_to THEN lr.interest ELSE 0 END), 0) AS interest_paid,
          GREATEST(0, l.amount - COALESCE(SUM(CASE WHEN lr.repayment_date <= v_to THEN lr.principal ELSE 0 END), 0)) AS current_outstanding
        FROM public.loans l
        LEFT JOIN public.loan_repayments lr ON lr.loan_id = l.id AND lr.deleted_at IS NULL
        WHERE l.business_id = v_biz_id AND l.deleted_at IS NULL AND l.loan_date <= v_to
          AND (
            v_period = 'ALL' OR l.loan_date BETWEEN v_from AND v_to
            OR EXISTS (SELECT 1 FROM public.loan_repayments r WHERE r.loan_id = l.id AND r.deleted_at IS NULL AND r.repayment_date BETWEEN v_from AND v_to)
            OR (l.loan_date < v_from AND l.amount > COALESCE((
              SELECT SUM(r2.principal) FROM public.loan_repayments r2 WHERE r2.loan_id = l.id AND r2.deleted_at IS NULL AND r2.repayment_date < v_from
            ), 0))
          )
        GROUP BY l.id, l.lender_name, l.loan_date, l.amount
        ORDER BY l.loan_date DESC
      )
      SELECT jsonb_build_object(
        'type', 'loans', 'from', v_from, 'to', v_to, 'period_label', v_period_label,
        'total_taken', COALESCE(SUM(taken_amount), 0), 'total_principal_repaid', COALESCE(SUM(principal_repaid), 0),
        'total_outstanding', COALESCE(SUM(current_outstanding), 0), 'rows', COALESCE(jsonb_agg(to_jsonb(loan_list.*)), '[]'::jsonb),
        'business', jsonb_build_object(
          'id', v_biz.id, 'name', v_biz.name, 'owner_name', v_biz.owner_name,
          'mobile', v_biz.mobile, 'email', v_biz.email, 'address', v_biz.address, 'upi_id', v_biz.upi_id
        )
      ) INTO v_data FROM loan_list;
      RETURN v_data;

    WHEN 'jobs' THEN
      WITH job_list AS (
        SELECT j.id, j.job_type_name, j.party_name, j.applicant_name, j.amount, j.deadline_date, j.status,
               m.name AS assigned_staff_name, i.number AS invoice_number, i.invoice_date
        FROM public.jobs j
        JOIN public.invoices i ON i.id = j.invoice_id
        LEFT JOIN public.members m ON m.id = j.assigned_staff_id
        WHERE j.business_id = v_biz_id AND j.deleted_at IS NULL
          AND (v_period = 'ALL' OR i.invoice_date BETWEEN v_from AND v_to)
          AND (params->>'status' IS NULL OR j.status = params->>'status')
        ORDER BY j.deadline_date ASC
      )
      SELECT jsonb_build_object(
        'type', 'jobs', 'from', v_from, 'to', v_to, 'period_label', v_period_label,
        'count', COUNT(*), 'rows', COALESCE(jsonb_agg(to_jsonb(job_list.*)), '[]'::jsonb),
        'business', jsonb_build_object(
          'id', v_biz.id, 'name', v_biz.name, 'owner_name', v_biz.owner_name,
          'mobile', v_biz.mobile, 'email', v_biz.email, 'address', v_biz.address, 'upi_id', v_biz.upi_id
        )
      ) INTO v_data FROM job_list;
      RETURN v_data;

    WHEN 'commission' THEN
      WITH comm_list AS (
        SELECT ce.id, m.name AS staff_name, j.job_type_name, ce.base_amount, ce.percent, ce.amount, ce.status, ce.earned_at
        FROM public.commission_entries ce
        JOIN public.members m ON m.id = ce.staff_id
        JOIN public.jobs j ON j.id = ce.job_id
        WHERE ce.business_id = v_biz_id AND ce.deleted_at IS NULL
          AND (params->>'staff_id' IS NULL OR ce.staff_id = (params->>'staff_id')::uuid)
          AND (v_period = 'ALL' OR (ce.earned_at IS NOT NULL AND ce.earned_at::date BETWEEN v_from AND v_to) OR (ce.earned_at IS NULL AND ce.created_at::date BETWEEN v_from AND v_to))
        ORDER BY ce.created_at DESC
      )
      SELECT jsonb_build_object(
        'type', 'commission', 'from', v_from, 'to', v_to, 'period_label', v_period_label,
        'total_amount', COALESCE(SUM(amount), 0), 'count', COUNT(*), 'rows', COALESCE(jsonb_agg(to_jsonb(comm_list.*)), '[]'::jsonb),
        'business', jsonb_build_object(
          'id', v_biz.id, 'name', v_biz.name, 'owner_name', v_biz.owner_name,
          'mobile', v_biz.mobile, 'email', v_biz.email, 'address', v_biz.address, 'upi_id', v_biz.upi_id
        )
      ) INTO v_data FROM comm_list;
      RETURN v_data;

    ELSE
      RAISE EXCEPTION 'UNKNOWN_REPORT_TYPE' USING ERRCODE = 'P0001';
  END CASE;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = '';

REVOKE ALL ON FUNCTION public.report(text, jsonb) FROM anon, public;
GRANT EXECUTE ON FUNCTION public.report(text, jsonb) TO authenticated;
