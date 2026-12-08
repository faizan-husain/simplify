-- ============================================================================
-- Migration 65: Editable Paid Bills, Editable Vendor Payments, Vendor Payment
--               Detail View & Multi-Edit Audit Trail (`record_edit_logs`)
-- ----------------------------------------------------------------------------
-- 1. Add edit metadata (`edit_count`, `last_edited_at`, `last_edited_by`,
--    `last_edited_by_name`) to invoices, vendor_bills, payments, receipts.
-- 2. Create `public.record_edit_logs` (RLS-enforced, append-only via SQL RPCs)
--    + helper `app.append_edit_log(...)` + RPC `get_record_edit_logs(...)`.
-- 3. Add RPC `get_vendor_payment_detail(p_payment_id uuid)` for full click-to-
--    inspect breakdown (Cash vs Bank/which bank + allocated Vendor Bills list).
-- 4. Upgrade `update_invoice`:
--      - Safe editing even when paid / partially paid or with progressed jobs
--      - Never cascades-deletes existing jobs or corrupts multi/shared receipts
--      - Logs every edit into `record_edit_logs` + increments `edit_count`
-- 5. Upgrade `update_vendor_bill`:
--      - Allow editing paid / partially paid vendor bills (>= paid_amount)
--      - Logs into both `vendor_bill_events` and `record_edit_logs`
-- 6. New `update_vendor_payment`:
--      - Edit any Vendor Payment (BILL_PAYMENT, ADVANCE, DIRECT_PAYMENT):
--        description/spelling, mode, bank_account_id, date, reference, notes,
--        amount, and bill allocations atomically while preserving balances
-- 7. Upgrade `update_receipt`, `receipts_list`, and `vendor_ledger` to log
--    edits and return `edit_count` / `bank_account_name` cleanly.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. ADD EDIT METADATA COLUMNS TO CORE FINANCIAL TABLES
-- ----------------------------------------------------------------------------
ALTER TABLE public.invoices
  ADD COLUMN IF NOT EXISTS edit_count int NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS last_edited_at timestamptz,
  ADD COLUMN IF NOT EXISTS last_edited_by uuid REFERENCES public.members(id),
  ADD COLUMN IF NOT EXISTS last_edited_by_name text;

ALTER TABLE public.vendor_bills
  ADD COLUMN IF NOT EXISTS edit_count int NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS last_edited_at timestamptz,
  ADD COLUMN IF NOT EXISTS last_edited_by uuid REFERENCES public.members(id),
  ADD COLUMN IF NOT EXISTS last_edited_by_name text;

ALTER TABLE public.payments
  ADD COLUMN IF NOT EXISTS edit_count int NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS last_edited_at timestamptz,
  ADD COLUMN IF NOT EXISTS last_edited_by uuid REFERENCES public.members(id),
  ADD COLUMN IF NOT EXISTS last_edited_by_name text;

ALTER TABLE public.receipts
  ADD COLUMN IF NOT EXISTS edit_count int NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS last_edited_at timestamptz,
  ADD COLUMN IF NOT EXISTS last_edited_by uuid REFERENCES public.members(id),
  ADD COLUMN IF NOT EXISTS last_edited_by_name text;


-- ----------------------------------------------------------------------------
-- 2. RECORD EDIT LOGS TABLE (UNIFIED CHRONOLOGICAL EDIT HISTORY)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.record_edit_logs (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  business_id uuid NOT NULL DEFAULT app.current_business_id() REFERENCES public.businesses(id),
  entity_type text NOT NULL CHECK (entity_type IN ('INVOICE', 'VENDOR_BILL', 'VENDOR_PAYMENT', 'RECEIPT')),
  entity_id uuid NOT NULL,
  editor_member_id uuid REFERENCES public.members(id),
  editor_name text NOT NULL,
  edited_at timestamptz NOT NULL DEFAULT now(),
  summary text NOT NULL DEFAULT 'Updated details',
  changes jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now(),
  created_by uuid REFERENCES public.members(id),
  updated_at timestamptz NOT NULL DEFAULT now(),
  updated_by uuid REFERENCES public.members(id),
  deleted_at timestamptz,
  deleted_by uuid REFERENCES public.members(id)
);

CREATE INDEX IF NOT EXISTS idx_record_edit_logs_entity
  ON public.record_edit_logs (business_id, entity_type, entity_id, edited_at DESC)
  WHERE deleted_at IS NULL;

CREATE OR REPLACE TRIGGER trg_record_edit_logs_audit
BEFORE INSERT OR UPDATE ON public.record_edit_logs
FOR EACH ROW EXECUTE FUNCTION public.set_audit_fields();

ALTER TABLE public.record_edit_logs ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.record_edit_logs FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS record_edit_logs_select ON public.record_edit_logs;
CREATE POLICY record_edit_logs_select ON public.record_edit_logs
  FOR SELECT
  USING (
    business_id = (SELECT app.current_business_id())
    AND deleted_at IS NULL
    AND (
      (SELECT app.current_role()) IN ('OWNER', 'ACCOUNTANT')
      OR (
        entity_type = 'INVOICE'
        AND EXISTS (
          SELECT 1 FROM public.invoices i
          WHERE i.id = record_edit_logs.entity_id
            AND i.business_id = record_edit_logs.business_id
            AND i.created_by = (SELECT app.current_member_id())
        )
      )
      OR (
        entity_type = 'RECEIPT'
        AND EXISTS (
          SELECT 1 FROM public.receipts r
          WHERE r.id = record_edit_logs.entity_id
            AND r.business_id = record_edit_logs.business_id
            AND r.created_by = (SELECT app.current_member_id())
        )
      )
    )
  );


-- Private helper inside `app` schema to append edit audit entries atomically
CREATE OR REPLACE FUNCTION app.append_edit_log(
  p_biz_id uuid,
  p_entity_type text,
  p_entity_id uuid,
  p_member_id uuid,
  p_summary text,
  p_changes jsonb DEFAULT '{}'::jsonb
)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_editor_name text;
  v_now timestamptz := now();
BEGIN
  SELECT COALESCE(NULLIF(TRIM(m.name), ''), m.role, 'User')
  INTO v_editor_name
  FROM public.members m
  WHERE m.id = p_member_id;

  v_editor_name := COALESCE(v_editor_name, 'User');

  INSERT INTO public.record_edit_logs (
    business_id, entity_type, entity_id,
    editor_member_id, editor_name, edited_at,
    summary, changes, created_by, updated_by
  ) VALUES (
    p_biz_id, p_entity_type, p_entity_id,
    p_member_id, v_editor_name, v_now,
    COALESCE(NULLIF(TRIM(p_summary), ''), 'Updated details'),
    COALESCE(p_changes, '{}'::jsonb),
    p_member_id, p_member_id
  );

  RETURN v_editor_name;
END;
$$;

REVOKE ALL ON FUNCTION app.append_edit_log(uuid, text, uuid, uuid, text, jsonb) FROM anon, public, authenticated;


-- Backfill any existing historical vendor_bill_events ('EDITED') safely
DO $$
DECLARE
  v_ev record;
  v_editor_name text;
  v_count int;
  v_last_at timestamptz;
  v_last_by uuid;
  v_last_name text;
BEGIN
  FOR v_ev IN
    SELECT vbe.*, COALESCE(NULLIF(TRIM(m.name), ''), m.role, 'Owner') AS resolved_name
    FROM public.vendor_bill_events vbe
    LEFT JOIN public.members m ON m.id = vbe.actor_member_id
    WHERE vbe.event_type = 'EDITED'
      AND vbe.deleted_at IS NULL
      AND NOT EXISTS (
        SELECT 1 FROM public.record_edit_logs rel
        WHERE rel.entity_type = 'VENDOR_BILL'
          AND rel.entity_id = vbe.vendor_bill_id
          AND rel.edited_at = vbe.created_at
      )
    ORDER BY vbe.created_at ASC
  LOOP
    INSERT INTO public.record_edit_logs (
      business_id, entity_type, entity_id,
      editor_member_id, editor_name, edited_at,
      summary, changes, created_at, created_by, updated_at, updated_by
    ) VALUES (
      v_ev.business_id, 'VENDOR_BILL', v_ev.vendor_bill_id,
      v_ev.actor_member_id, v_ev.resolved_name, v_ev.created_at,
      'Bill details updated', COALESCE(v_ev.details, '{}'::jsonb),
      v_ev.created_at, v_ev.actor_member_id, v_ev.created_at, v_ev.actor_member_id
    );
  END LOOP;

  FOR v_ev IN
    SELECT
      rel.entity_id,
      COUNT(*)::int AS cnt,
      MAX(rel.edited_at) AS max_at
    FROM public.record_edit_logs rel
    WHERE rel.entity_type = 'VENDOR_BILL' AND rel.deleted_at IS NULL
    GROUP BY rel.entity_id
  LOOP
    SELECT editor_member_id, editor_name
    INTO v_last_by, v_last_name
    FROM public.record_edit_logs
    WHERE entity_type = 'VENDOR_BILL' AND entity_id = v_ev.entity_id AND deleted_at IS NULL
    ORDER BY edited_at DESC, created_at DESC
    LIMIT 1;

    UPDATE public.vendor_bills
    SET edit_count = GREATEST(edit_count, v_ev.cnt),
        last_edited_at = COALESCE(last_edited_at, v_ev.max_at),
        last_edited_by = COALESCE(last_edited_by, v_last_by),
        last_edited_by_name = COALESCE(last_edited_by_name, v_last_name)
    WHERE id = v_ev.entity_id AND edit_count < v_ev.cnt;
  END LOOP;
END $$;


-- ----------------------------------------------------------------------------
-- 3. RPC: get_record_edit_logs(p_entity_type text, p_entity_id uuid)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_record_edit_logs(
  p_entity_type text,
  p_entity_id uuid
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
  v_member_id uuid;
  v_logs jsonb;
BEGIN
  v_biz_id := (SELECT app.current_business_id());
  v_role := (SELECT app.current_role());
  v_member_id := (SELECT app.current_member_id());

  IF v_biz_id IS NULL OR v_member_id IS NULL THEN
    RAISE EXCEPTION 'UNAUTHORIZED' USING ERRCODE = 'P0001';
  END IF;

  IF p_entity_type NOT IN ('INVOICE', 'VENDOR_BILL', 'VENDOR_PAYMENT', 'RECEIPT') THEN
    RAISE EXCEPTION 'INVALID_ENTITY_TYPE' USING ERRCODE = 'P0001';
  END IF;

  IF v_role NOT IN ('OWNER', 'ACCOUNTANT') THEN
    IF p_entity_type = 'INVOICE' THEN
      PERFORM 1 FROM public.invoices
      WHERE id = p_entity_id AND business_id = v_biz_id AND created_by = v_member_id AND deleted_at IS NULL;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'FORBIDDEN' USING ERRCODE = 'P0001';
      END IF;
    ELSIF p_entity_type = 'RECEIPT' THEN
      PERFORM 1 FROM public.receipts
      WHERE id = p_entity_id AND business_id = v_biz_id AND created_by = v_member_id AND deleted_at IS NULL;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'FORBIDDEN' USING ERRCODE = 'P0001';
      END IF;
    ELSE
      RAISE EXCEPTION 'FORBIDDEN' USING ERRCODE = 'P0001';
    END IF;
  END IF;

  SELECT COALESCE(
    jsonb_agg(
      jsonb_build_object(
        'id', l.id,
        'entity_type', l.entity_type,
        'entity_id', l.entity_id,
        'editor_member_id', l.editor_member_id,
        'editor_name', l.editor_name,
        'edited_at', l.edited_at,
        'summary', l.summary,
        'changes', l.changes
      )
      ORDER BY l.edited_at DESC, l.created_at DESC
    ),
    '[]'::jsonb
  )
  INTO v_logs
  FROM public.record_edit_logs l
  WHERE l.business_id = v_biz_id
    AND l.entity_type = p_entity_type
    AND l.entity_id = p_entity_id
    AND l.deleted_at IS NULL;

  RETURN v_logs;
END;
$$;

REVOKE ALL ON FUNCTION public.get_record_edit_logs(text, uuid) FROM anon, public;
GRANT EXECUTE ON FUNCTION public.get_record_edit_logs(text, uuid) TO authenticated;


-- ----------------------------------------------------------------------------
-- 4. RPC: get_vendor_payment_detail(p_payment_id uuid)
-- Returns complete payment transaction details: Cash/Bank (+ which bank account),
-- vendor info, every allocated vendor bill, remaining advance, and edit logs.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_vendor_payment_detail(
  p_payment_id uuid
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
  v_pay record;
  v_vendor jsonb;
  v_allocs jsonb;
  v_logs jsonb;
  v_allocated_total numeric(14,2) := 0;
BEGIN
  v_biz_id := (SELECT app.current_business_id());
  v_role := (SELECT app.current_role());

  IF v_biz_id IS NULL OR v_role NOT IN ('OWNER', 'ACCOUNTANT') THEN
    RAISE EXCEPTION 'FORBIDDEN' USING ERRCODE = 'P0001';
  END IF;

  SELECT
    p.*,
    ba.bank_name AS ba_bank_name,
    ba.account_name AS ba_account_name,
    ba.account_number AS ba_account_number,
    m.name AS recorded_by_name,
    inv.number AS linked_invoice_number
  INTO v_pay
  FROM public.payments p
  LEFT JOIN public.bank_accounts ba ON ba.id = p.bank_account_id
  LEFT JOIN public.members m ON m.id = p.created_by
  LEFT JOIN public.invoices inv ON inv.id = p.invoice_id
  WHERE p.id = p_payment_id
    AND p.business_id = v_biz_id
    AND p.deleted_at IS NULL;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'PAYMENT_NOT_FOUND' USING ERRCODE = 'P0001';
  END IF;

  SELECT jsonb_build_object(
    'id', v.id,
    'name', v.name,
    'mobile', v.mobile,
    'whatsapp', v.whatsapp,
    'city', v.city,
    'type', v.type
  )
  INTO v_vendor
  FROM public.vendors v
  WHERE v.id = v_pay.vendor_id AND v.business_id = v_biz_id;

  SELECT
    COALESCE(SUM(vpa.amount), 0),
    COALESCE(
      jsonb_agg(
        jsonb_build_object(
          'id', vpa.id,
          'vendor_bill_id', vb.id,
          'bill_number', vb.number,
          'vendor_invoice_no', vb.vendor_invoice_no,
          'bill_date', vb.bill_date,
          'due_date', vb.due_date,
          'bill_description', vb.description,
          'bill_amount', vb.amount,
          'bill_paid_amount', vb.paid_amount,
          'bill_balance', GREATEST(0, vb.amount - vb.paid_amount),
          'bill_status', vb.status,
          'allocation_type', vpa.allocation_type,
          'applied_date', vpa.applied_date,
          'amount', vpa.amount
        )
        ORDER BY vpa.created_at ASC, vb.bill_date ASC
      ),
      '[]'::jsonb
    )
  INTO v_allocated_total, v_allocs
  FROM public.vendor_payment_allocations vpa
  JOIN public.vendor_bills vb ON vb.id = vpa.vendor_bill_id
  WHERE vpa.payment_id = v_pay.id
    AND vpa.business_id = v_biz_id
    AND vpa.deleted_at IS NULL;

  v_logs := public.get_record_edit_logs('VENDOR_PAYMENT', v_pay.id);

  RETURN jsonb_build_object(
    'payment', jsonb_build_object(
      'id', v_pay.id,
      'vendor_id', v_pay.vendor_id,
      'number', v_pay.number,
      'fy_label', v_pay.fy_label,
      'payment_date', v_pay.payment_date,
      'payment_kind', v_pay.payment_kind,
      'description', v_pay.description,
      'invoice_id', v_pay.invoice_id,
      'linked_invoice_number', v_pay.linked_invoice_number,
      'amount', v_pay.amount,
      'allocated_total', v_allocated_total,
      'unallocated_amount', v_pay.unallocated_amount,
      'mode', v_pay.mode,
      'bank_account_id', v_pay.bank_account_id,
      'bank_name', COALESCE(v_pay.ba_bank_name, v_pay.bank_name),
      'bank_account_name', v_pay.ba_account_name,
      'bank_account_number', v_pay.ba_account_number,
      'reference', v_pay.reference,
      'notes', v_pay.notes,
      'recorded_by_name', COALESCE(v_pay.recorded_by_name, 'Owner'),
      'created_at', v_pay.created_at,
      'edit_count', v_pay.edit_count,
      'last_edited_at', v_pay.last_edited_at,
      'last_edited_by_name', v_pay.last_edited_by_name
    ),
    'vendor', COALESCE(v_vendor, '{}'::jsonb),
    'allocations', v_allocs,
    'edit_logs', v_logs
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_vendor_payment_detail(uuid) FROM anon, public;
GRANT EXECUTE ON FUNCTION public.get_vendor_payment_detail(uuid) TO authenticated;


-- ----------------------------------------------------------------------------
-- 5. UPGRADED update_invoice(p_invoice_id uuid, payload jsonb)
-- Safe for unpaid, partial, AND paid invoices; safe with jobs (preserves any
-- ticked/completed jobs instead of cascade-deleting them) and safe with
-- multi-bill or multi-receipt allocations; appends edit history to
-- `record_edit_logs`.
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
  v_receipt_number text;
  v_receipt_id uuid;
  v_last_updated_at timestamptz;

  v_old_party text;
  v_old_total numeric(14,2);
  v_old_paid numeric(14,2);
  v_old_date date;
  v_old_due date;
  v_old_notes text;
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

  -- OCC Check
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
  v_old_notes := v_inv.notes;

  v_invoice_date := COALESCE(NULLIF(TRIM(COALESCE(payload->>'invoice_date', '')), '')::date, v_inv.invoice_date);
  v_due_date := COALESCE(NULLIF(TRIM(COALESCE(payload->>'due_date', '')), '')::date, v_inv.due_date);
  v_notes := CASE WHEN payload ? 'notes' THEN NULLIF(TRIM(COALESCE(payload->>'notes', '')), '') ELSE v_inv.notes END;

  -- Customer or Walk-in resolution
  IF payload ? 'walk_in' AND payload->'walk_in' IS NOT NULL THEN
    v_customer_id := NULL;
    v_party_name := COALESCE(NULLIF(TRIM(COALESCE(payload->'walk_in'->>'name', '')), ''), 'Walk-in');
    v_party_mobile := NULLIF(TRIM(COALESCE(payload->'walk_in'->>'mobile', '')), '');
  ELSIF payload ? 'customer_id' AND payload->>'customer_id' IS NOT NULL AND payload->>'customer_id' <> '' THEN
    v_customer_id := (payload->>'customer_id')::uuid;
    SELECT name, mobile INTO v_party_name, v_party_mobile
    FROM public.customers
    WHERE id = v_customer_id AND business_id = v_biz_id AND deleted_at IS NULL
    FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'CUSTOMER_NOT_FOUND' USING ERRCODE = 'P0001';
    END IF;
  ELSE
    v_customer_id := v_inv.customer_id;
    v_party_name := COALESCE(NULLIF(TRIM(COALESCE(payload->>'party_name', '')), ''), v_inv.party_name);
    v_party_mobile := CASE
      WHEN payload ? 'party_mobile' THEN NULLIF(TRIM(COALESCE(payload->>'party_mobile', '')), '')
      ELSE v_inv.party_mobile
    END;
  END IF;

  -- Items validation + subtotal computation
  v_items := payload->'items';
  IF v_items IS NOT NULL AND jsonb_array_length(v_items) > 0 THEN
    FOR i IN 0 .. jsonb_array_length(v_items) - 1 LOOP
      v_item := v_items->i;
      v_keep_existing_job := false;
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

  -- Inspect existing allocations accurately from receipt_allocations
  SELECT COUNT(*)::int, COALESCE(SUM(ra.amount), 0)
  INTO v_alloc_count, v_alloc_sum
  FROM public.receipt_allocations ra
  JOIN public.receipts r ON r.id = ra.receipt_id
  WHERE ra.invoice_id = p_invoice_id
    AND ra.deleted_at IS NULL
    AND r.deleted_at IS NULL;

  IF v_alloc_count = 1 THEN
    SELECT r.id, r.amount, r.kind, r.unallocated_amount, ra.id AS allocation_id, ra.amount AS alloc_amount
    INTO v_single_rcpt
    FROM public.receipt_allocations ra
    JOIN public.receipts r ON r.id = ra.receipt_id
    WHERE ra.invoice_id = p_invoice_id
      AND ra.deleted_at IS NULL
      AND r.deleted_at IS NULL
    ORDER BY ra.created_at ASC
    LIMIT 1;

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

  v_final_paid := v_alloc_sum;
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
        ELSE
          UPDATE public.receipts
          SET amount = v_new_paid,
              mode = v_new_mode,
              receipt_date = v_invoice_date,
              fy_label = public.fy_label(v_invoice_date),
              customer_id = v_customer_id,
              bank_account_id = v_new_bank_id,
              bank_name = v_new_bank_name,
              updated_at = now(),
              updated_by = v_member_id
          WHERE id = v_single_rcpt.id;

          UPDATE public.receipt_allocations
          SET amount = v_new_paid,
              updated_at = now(),
              updated_by = v_member_id
          WHERE id = v_single_rcpt.allocation_id;

          v_final_paid := v_new_paid;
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
      END IF;
    ELSE
      -- Multiple receipts or shared multi-bill / advance receipt: keep allocated amount intact
      IF v_total < v_alloc_sum THEN
        RAISE EXCEPTION 'PAID_EXCEEDS_TOTAL' USING ERRCODE = 'P0001';
      END IF;
      v_final_paid := v_alloc_sum;
    END IF;
  ELSE
    IF v_total < v_alloc_sum THEN
      RAISE EXCEPTION 'PAID_EXCEEDS_TOTAL' USING ERRCODE = 'P0001';
    END IF;
  END IF;

  -- BR-5: Customer identity check if balance due > 0
  IF (v_total - v_final_paid) > 0 AND v_customer_id IS NULL THEN
    IF COALESCE(TRIM(v_party_name), '') IN ('', 'Walk-in') OR COALESCE(TRIM(v_party_mobile), '') = '' THEN
      RAISE EXCEPTION 'CUSTOMER_REQUIRED_FOR_DUE' USING ERRCODE = 'P0001';
    END IF;
  END IF;

  -- Sync items & jobs safely without ever losing progressed/completed jobs
  IF v_items IS NOT NULL AND jsonb_array_length(v_items) > 0 THEN
    -- Ensure every progressed/completed job item still exists in payload
    FOR v_existing_job IN
      SELECT
        j.id AS job_id,
        j.invoice_item_id,
        j.service_id,
        j.status AS job_status,
        ii.quantity AS old_qty,
        ii.rate AS old_rate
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
        -- Update existing item row in place (preserves job FK!)
        SELECT
          j.id AS job_id,
          j.status AS job_status,
          j.service_id AS job_service_id,
          EXISTS (SELECT 1 FROM public.job_steps js WHERE js.job_id = j.id AND js.ticked = true) AS has_ticked
        INTO v_existing_job
        FROM public.jobs j
        WHERE j.invoice_item_id = v_item_id AND j.deleted_at IS NULL
        LIMIT 1;

        IF v_existing_job.job_id IS NOT NULL AND (v_existing_job.has_ticked OR v_existing_job.job_status = 'COMPLETED') THEN
          v_keep_existing_job := true;
          -- Progressed/completed job: keep service type intact
          IF v_existing_job.job_service_id IS DISTINCT FROM v_item_service_id
             OR COALESCE((v_item->>'is_job')::boolean, false) = false THEN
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
          SET applicant_name = v_item->>'applicant_name',
              party_name = v_party_name,
              party_mobile = v_party_mobile,
              amount = v_line_amount,
              updated_at = now(),
              updated_by = v_member_id
          WHERE id = v_existing_job.job_id;
        ELSE
          -- No ticked steps on this item: remove unticked job if present and update/recreate cleanly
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

      -- Create fresh job if item is_job=true and didn't retain a progressed job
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

    -- Clean up any removed non-progressed items (and any unticked jobs attached to them)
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
  ELSE
    -- Metadata-only edit: still keep job party snapshots synced
    UPDATE public.jobs
    SET party_name = v_party_name,
        party_mobile = v_party_mobile,
        updated_at = now(),
        updated_by = v_member_id
    WHERE invoice_id = p_invoice_id AND deleted_at IS NULL;
  END IF;

  -- Build concise diff summary for edit log
  IF v_old_party IS DISTINCT FROM v_party_name THEN
    v_diff_parts := array_append(v_diff_parts, 'Customer: ' || COALESCE(v_old_party, 'Walk-in') || ' → ' || COALESCE(v_party_name, 'Walk-in'));
  END IF;
  IF v_old_date IS DISTINCT FROM v_invoice_date THEN
    v_diff_parts := array_append(v_diff_parts, 'Date: ' || TO_CHAR(v_old_date, 'DD Mon YYYY') || ' → ' || TO_CHAR(v_invoice_date, 'DD Mon YYYY'));
  END IF;
  IF v_old_total IS DISTINCT FROM v_total THEN
    v_diff_parts := array_append(v_diff_parts, 'Total: ₹' || TRIM(TO_CHAR(v_old_total, 'FM999999990.##')) || ' → ₹' || TRIM(TO_CHAR(v_total, 'FM999999990.##')));
  END IF;
  IF v_old_paid IS DISTINCT FROM v_final_paid THEN
    v_diff_parts := array_append(v_diff_parts, 'Paid: ₹' || TRIM(TO_CHAR(v_old_paid, 'FM999999990.##')) || ' → ₹' || TRIM(TO_CHAR(v_final_paid, 'FM999999990.##')));
  END IF;
  IF v_items IS NOT NULL AND jsonb_array_length(v_items) > 0 THEN
    v_diff_parts := array_append(v_diff_parts, 'Items / spelling updated');
  ELSIF v_old_notes IS DISTINCT FROM v_notes THEN
    v_diff_parts := array_append(v_diff_parts, 'Notes updated');
  END IF;

  IF array_length(v_diff_parts, 1) IS NULL THEN
    v_summary := 'Bill details updated';
  ELSE
    v_summary := array_to_string(v_diff_parts, ' · ');
  END IF;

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
      'old_paid', v_old_paid, 'new_paid', v_final_paid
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
-- 6. UPGRADED update_vendor_bill(payload jsonb)
-- Allows editing BOTH unpaid AND paid/partially-paid Vendor Bills safely!
-- Validates `amount >= SUM(active allocations)` so AP balances stay 100% sound.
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
  v_amount numeric(14,2);
  v_vendor_inv_no text;
  v_notes text;
  v_invoice_id uuid;
  v_actual_paid numeric(14,2) := 0;
  v_diff_parts text[] := ARRAY[]::text[];
  v_summary text;
  v_editor_name text;
  v_changes jsonb;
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

  -- Compute exact active allocated sum directly from allocations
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

  v_desc := TRIM(COALESCE(payload->>'description', v_bill.description));
  IF v_desc = '' THEN
    RAISE EXCEPTION 'DESCRIPTION_REQUIRED' USING ERRCODE = 'P0001';
  END IF;

  v_amount := ROUND(COALESCE((payload->>'amount')::numeric, v_bill.amount), 2);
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

  IF v_bill.description IS DISTINCT FROM v_desc THEN
    v_diff_parts := array_append(v_diff_parts, 'Item: "' || v_bill.description || '" → "' || v_desc || '"');
  END IF;
  IF v_bill.vendor_invoice_no IS DISTINCT FROM v_vendor_inv_no THEN
    v_diff_parts := array_append(v_diff_parts, 'Bill Ref: ' || COALESCE(v_bill.vendor_invoice_no, '—') || ' → ' || COALESCE(v_vendor_inv_no, '—'));
  END IF;
  IF v_bill.bill_date IS DISTINCT FROM v_bill_date THEN
    v_diff_parts := array_append(v_diff_parts, 'Date: ' || TO_CHAR(v_bill.bill_date, 'DD Mon YYYY') || ' → ' || TO_CHAR(v_bill_date, 'DD Mon YYYY'));
  END IF;
  IF v_bill.amount IS DISTINCT FROM v_amount THEN
    v_diff_parts := array_append(v_diff_parts, 'Amount: ₹' || TRIM(TO_CHAR(v_bill.amount, 'FM999999990.##')) || ' → ₹' || TRIM(TO_CHAR(v_amount, 'FM999999990.##')));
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
    'old_amount', v_bill.amount, 'new_amount', v_amount,
    'old_date', v_bill.bill_date, 'new_date', v_bill_date,
    'old_description', v_bill.description, 'new_description', v_desc,
    'old_vendor_invoice_no', v_bill.vendor_invoice_no, 'new_vendor_invoice_no', v_vendor_inv_no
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

  RETURN to_jsonb(v_bill);
END;
$$;

REVOKE ALL ON FUNCTION public.update_vendor_bill(jsonb) FROM anon, public;
GRANT EXECUTE ON FUNCTION public.update_vendor_bill(jsonb) TO authenticated;


-- ----------------------------------------------------------------------------
-- 7. NEW RPC: update_vendor_payment(payload jsonb)
-- Atomically edits ANY Vendor Payment (BILL_PAYMENT, ADVANCE, DIRECT_PAYMENT):
-- updates mode/bank account/date/reference/description/notes/amount AND
-- re-reconciles bill allocations while preserving any downstream ADVANCE uses.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.update_vendor_payment(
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

  v_pay_id uuid;
  v_pay public.payments%ROWTYPE;
  v_vendor_id uuid;
  v_date date;
  v_fy text;
  v_amount numeric(14,2);
  v_mode text;
  v_bank_account_id uuid;
  v_bank_name text;
  v_ref text;
  v_notes text;
  v_desc text;
  v_invoice_id uuid;
  v_new_kind text;

  v_allocs jsonb;
  v_has_allocs_key boolean := false;
  v_alloc_count int := 0;
  v_alloc_elem jsonb;
  v_bill_id uuid;
  v_alloc_amt numeric(14,2);
  v_seen_bills uuid[] := ARRAY[]::uuid[];
  v_bill_nums text[] := ARRAY[]::text[];
  v_lock_bill_ids uuid[] := ARRAY[]::uuid[];

  v_old_alloc record;
  v_applied_adv_sum numeric(14,2) := 0;
  v_kept_pay_alloc_sum numeric(14,2) := 0;
  v_total_new_payment_alloc numeric(14,2) := 0;
  v_remaining_unallocated numeric(14,2) := 0;
  v_vendor_total_due numeric(14,2) := 0;
  v_remaining_vendor_due numeric(14,2) := 0;
  v_bill public.vendor_bills%ROWTYPE;
  v_bill_balance numeric(14,2);

  v_diff_parts text[] := ARRAY[]::text[];
  v_summary text;
  v_editor_name text;
  v_old_bank_name text;
  i int;
BEGIN
  v_biz_id := (SELECT app.current_business_id());
  v_member_id := (SELECT app.current_member_id());
  v_role := (SELECT app.current_role());

  IF v_biz_id IS NULL OR v_member_id IS NULL OR v_role NOT IN ('OWNER', 'ACCOUNTANT') THEN
    RAISE EXCEPTION 'FORBIDDEN' USING ERRCODE = 'P0001';
  END IF;

  v_pay_id := NULLIF(TRIM(COALESCE(payload->>'id', '')), '')::uuid;
  IF v_pay_id IS NULL THEN
    RAISE EXCEPTION 'PAYMENT_NOT_FOUND' USING ERRCODE = 'P0001';
  END IF;

  SELECT * INTO v_pay
  FROM public.payments
  WHERE id = v_pay_id AND business_id = v_biz_id AND deleted_at IS NULL
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'PAYMENT_NOT_FOUND' USING ERRCODE = 'P0001';
  END IF;

  IF v_pay.vendor_id IS NOT NULL THEN
    PERFORM 1 FROM public.vendors
    WHERE id = v_pay.vendor_id AND business_id = v_biz_id AND deleted_at IS NULL
    FOR UPDATE;
  END IF;

  SELECT bank_name INTO v_old_bank_name
  FROM public.bank_accounts WHERE id = v_pay.bank_account_id;
  v_old_bank_name := COALESCE(v_old_bank_name, v_pay.bank_name);

  v_date := COALESCE(NULLIF(TRIM(COALESCE(payload->>'payment_date', '')), '')::date, v_pay.payment_date);
  v_fy := public.fy_label(v_date);
  v_amount := ROUND(COALESCE((payload->>'amount')::numeric, v_pay.amount), 2);
  IF v_amount <= 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT' USING ERRCODE = 'P0001';
  END IF;

  v_mode := UPPER(COALESCE(NULLIF(TRIM(COALESCE(payload->>'mode', '')), ''), v_pay.mode));
  IF v_mode NOT IN ('CASH', 'UPI', 'CARD', 'BANK', 'CHEQUE') THEN
    RAISE EXCEPTION 'INVALID_PAYMENT_MODE' USING ERRCODE = 'P0001';
  END IF;

  IF v_mode = 'CASH' THEN
    v_bank_account_id := NULL;
    v_bank_name := NULL;
  ELSE
    IF payload ? 'bank_account_id' THEN
      v_bank_account_id := NULLIF(TRIM(COALESCE(payload->>'bank_account_id', '')), '')::uuid;
    ELSE
      v_bank_account_id := v_pay.bank_account_id;
    END IF;

    IF v_bank_account_id IS NOT NULL THEN
      SELECT bank_name INTO v_bank_name
      FROM public.bank_accounts
      WHERE id = v_bank_account_id AND business_id = v_biz_id AND deleted_at IS NULL;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'BANK_ACCOUNT_NOT_FOUND' USING ERRCODE = 'P0001';
      END IF;
    ELSE
      v_bank_name := CASE
        WHEN payload ? 'bank_name' THEN NULLIF(TRIM(COALESCE(payload->>'bank_name', '')), '')
        ELSE v_pay.bank_name
      END;
    END IF;
  END IF;

  v_ref := CASE WHEN payload ? 'reference' THEN NULLIF(TRIM(COALESCE(payload->>'reference', '')), '') ELSE v_pay.reference END;
  v_notes := CASE WHEN payload ? 'notes' THEN NULLIF(TRIM(COALESCE(payload->>'notes', '')), '') ELSE v_pay.notes END;

  -- Legacy DIRECT_PAYMENT path (no bill allocations)
  IF v_pay.payment_kind = 'DIRECT_PAYMENT' AND NOT EXISTS (
    SELECT 1 FROM public.vendor_payment_allocations vpa
    WHERE vpa.payment_id = v_pay.id AND vpa.deleted_at IS NULL
  ) THEN
    IF payload ? 'vendor_id' AND NULLIF(TRIM(COALESCE(payload->>'vendor_id', '')), '') IS NOT NULL THEN
      v_vendor_id := (payload->>'vendor_id')::uuid;
      PERFORM 1 FROM public.vendors
      WHERE id = v_vendor_id AND business_id = v_biz_id AND deleted_at IS NULL;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'VENDOR_NOT_FOUND' USING ERRCODE = 'P0001';
      END IF;
    ELSE
      v_vendor_id := v_pay.vendor_id;
    END IF;

    v_desc := TRIM(COALESCE(payload->>'description', v_pay.description));
    IF v_desc = '' THEN
      RAISE EXCEPTION 'DESCRIPTION_REQUIRED' USING ERRCODE = 'P0001';
    END IF;

    v_invoice_id := CASE
      WHEN payload ? 'invoice_id' THEN NULLIF(TRIM(COALESCE(payload->>'invoice_id', '')), '')::uuid
      ELSE v_pay.invoice_id
    END;

    IF v_pay.description IS DISTINCT FROM v_desc THEN
      v_diff_parts := array_append(v_diff_parts, 'Desc: "' || COALESCE(v_pay.description, '') || '" → "' || v_desc || '"');
    END IF;
    IF v_pay.amount IS DISTINCT FROM v_amount THEN
      v_diff_parts := array_append(v_diff_parts, 'Amount: ₹' || TRIM(TO_CHAR(v_pay.amount, 'FM999999990.##')) || ' → ₹' || TRIM(TO_CHAR(v_amount, 'FM999999990.##')));
    END IF;
    IF v_pay.mode IS DISTINCT FROM v_mode OR v_pay.bank_account_id IS DISTINCT FROM v_bank_account_id THEN
      v_diff_parts := array_append(v_diff_parts, 'Mode: ' || COALESCE(v_pay.mode, '') || COALESCE(' (' || v_old_bank_name || ')', '') || ' → ' || v_mode || COALESCE(' (' || v_bank_name || ')', ''));
    END IF;
    IF v_pay.payment_date IS DISTINCT FROM v_date THEN
      v_diff_parts := array_append(v_diff_parts, 'Date: ' || TO_CHAR(v_pay.payment_date, 'DD Mon YYYY') || ' → ' || TO_CHAR(v_date, 'DD Mon YYYY'));
    END IF;

    v_summary := COALESCE(NULLIF(array_to_string(v_diff_parts, ' · '), ''), 'Payment details updated');

    v_editor_name := app.append_edit_log(
      v_biz_id, 'VENDOR_PAYMENT', v_pay.id, v_member_id, v_summary,
      jsonb_build_object(
        'old_amount', v_pay.amount, 'new_amount', v_amount,
        'old_mode', v_pay.mode, 'new_mode', v_mode,
        'old_bank', v_old_bank_name, 'new_bank', v_bank_name,
        'old_date', v_pay.payment_date, 'new_date', v_date,
        'old_description', v_pay.description, 'new_description', v_desc
      )
    );

    UPDATE public.payments
    SET vendor_id = v_vendor_id,
        invoice_id = v_invoice_id,
        payment_date = v_date,
        fy_label = v_fy,
        description = v_desc,
        amount = v_amount,
        mode = v_mode,
        bank_account_id = v_bank_account_id,
        bank_name = v_bank_name,
        reference = v_ref,
        notes = v_notes,
        unallocated_amount = 0,
        edit_count = COALESCE(edit_count, 0) + 1,
        last_edited_at = now(),
        last_edited_by = v_member_id,
        last_edited_by_name = v_editor_name,
        updated_at = now(),
        updated_by = v_member_id
    WHERE id = v_pay.id
    RETURNING * INTO v_pay;

    RETURN to_jsonb(v_pay);
  END IF;

  -- BILL_PAYMENT / ADVANCE path
  v_vendor_id := v_pay.vendor_id;

  -- Calculate any downstream ADVANCE allocations applied later from this payment's advance
  SELECT COALESCE(SUM(vpa.amount), 0)
  INTO v_applied_adv_sum
  FROM public.vendor_payment_allocations vpa
  WHERE vpa.payment_id = v_pay.id
    AND vpa.business_id = v_biz_id
    AND vpa.allocation_type = 'ADVANCE'
    AND vpa.deleted_at IS NULL;

  IF v_amount < v_applied_adv_sum THEN
    RAISE EXCEPTION 'PAYMENT_AMOUNT_BELOW_APPLIED_ADVANCE' USING ERRCODE = 'P0001',
      DETAIL = jsonb_build_object('applied_advance', v_applied_adv_sum, 'requested_amount', v_amount)::text;
  END IF;

  v_has_allocs_key := (payload ? 'allocations');
  v_allocs := payload->'allocations';
  v_alloc_count := CASE WHEN v_has_allocs_key THEN COALESCE(jsonb_array_length(v_allocs), 0) ELSE 0 END;

  IF v_has_allocs_key THEN
    -- Collect and lock all old & new vendor_bills in canonical UUID order
    SELECT array_agg(DISTINCT id_val ORDER BY id_val ASC)
    INTO v_lock_bill_ids
    FROM (
      SELECT vpa.vendor_bill_id AS id_val
      FROM public.vendor_payment_allocations vpa
      WHERE vpa.payment_id = v_pay.id
        AND vpa.business_id = v_biz_id
        AND vpa.allocation_type = 'PAYMENT'
        AND vpa.deleted_at IS NULL
      UNION
      SELECT NULLIF(TRIM(COALESCE(elem->>'vendor_bill_id', '')), '')::uuid AS id_val
      FROM jsonb_array_elements(COALESCE(v_allocs, '[]'::jsonb)) elem
      WHERE NULLIF(TRIM(COALESCE(elem->>'vendor_bill_id', '')), '') IS NOT NULL
    ) sub
    WHERE id_val IS NOT NULL;

    IF v_lock_bill_ids IS NOT NULL AND array_length(v_lock_bill_ids, 1) > 0 THEN
      PERFORM 1 FROM public.vendor_bills
      WHERE id = ANY(v_lock_bill_ids) AND business_id = v_biz_id AND deleted_at IS NULL
      ORDER BY id ASC
      FOR UPDATE;
    END IF;

    -- Reverse existing PAYMENT allocations cleanly before validating & applying new ones
    FOR v_old_alloc IN
      SELECT *
      FROM public.vendor_payment_allocations
      WHERE payment_id = v_pay.id
        AND business_id = v_biz_id
        AND allocation_type = 'PAYMENT'
        AND deleted_at IS NULL
      ORDER BY id ASC
      FOR UPDATE
    LOOP
      UPDATE public.vendor_bills
      SET paid_amount = GREATEST(0, paid_amount - v_old_alloc.amount),
          updated_at = now(),
          updated_by = v_member_id
      WHERE id = v_old_alloc.vendor_bill_id;

      UPDATE public.vendor_payment_allocations
      SET deleted_at = now(),
          deleted_by = v_member_id,
          updated_at = now(),
          updated_by = v_member_id
      WHERE id = v_old_alloc.id;
    END LOOP;

    -- Validate & apply new PAYMENT allocations
    IF v_alloc_count > 0 THEN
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

        v_total_new_payment_alloc := v_total_new_payment_alloc + v_alloc_amt;
        v_bill_nums := array_append(v_bill_nums, v_bill.number);

        INSERT INTO public.vendor_payment_allocations (
          business_id, vendor_id, vendor_bill_id, payment_id, allocation_type, applied_date, amount,
          created_by, updated_by
        ) VALUES (
          v_biz_id, v_vendor_id, v_bill_id, v_pay.id, 'PAYMENT', v_date, v_alloc_amt,
          v_member_id, v_member_id
        );

        UPDATE public.vendor_bills
        SET paid_amount = paid_amount + v_alloc_amt,
            updated_at = now(),
            updated_by = v_member_id
        WHERE id = v_bill_id;
      END LOOP;
    END IF;

    IF v_total_new_payment_alloc + v_applied_adv_sum > v_amount THEN
      RAISE EXCEPTION 'ALLOCATION_EXCEEDS_AMOUNT' USING ERRCODE = 'P0001';
    END IF;

    v_remaining_unallocated := v_amount - v_total_new_payment_alloc - v_applied_adv_sum;

    -- Enforce BR-7 excess-to-advance invariant when paying bills
    IF v_total_new_payment_alloc > 0 AND v_remaining_unallocated > 0 THEN
      SELECT COALESCE(SUM(amount - paid_amount), 0)
      INTO v_vendor_total_due
      FROM public.vendor_bills
      WHERE business_id = v_biz_id
        AND vendor_id = v_vendor_id
        AND status = 'ACTIVE'
        AND deleted_at IS NULL
        AND (amount - paid_amount) > 0;

      IF v_vendor_total_due > 0 THEN
        RAISE EXCEPTION 'ALLOCATION_INCOMPLETE' USING ERRCODE = 'P0001',
          DETAIL = jsonb_build_object('unallocated', v_remaining_unallocated, 'remaining_due', v_vendor_total_due)::text;
      END IF;
    END IF;

    v_new_kind := CASE WHEN v_total_new_payment_alloc > 0 THEN 'BILL_PAYMENT' ELSE 'ADVANCE' END;
  ELSE
    -- Metadata/amount-only update preserving existing allocations
    SELECT COALESCE(SUM(vpa.amount), 0)
    INTO v_kept_pay_alloc_sum
    FROM public.vendor_payment_allocations vpa
    WHERE vpa.payment_id = v_pay.id
      AND vpa.business_id = v_biz_id
      AND vpa.allocation_type = 'PAYMENT'
      AND vpa.deleted_at IS NULL;

    IF v_kept_pay_alloc_sum + v_applied_adv_sum > v_amount THEN
      RAISE EXCEPTION 'ALLOCATION_EXCEEDS_AMOUNT' USING ERRCODE = 'P0001';
    END IF;

    v_remaining_unallocated := v_amount - v_kept_pay_alloc_sum - v_applied_adv_sum;
    v_new_kind := v_pay.payment_kind;

    -- Sync applied_date for PAYMENT allocations if payment_date changed
    IF v_pay.payment_date IS DISTINCT FROM v_date THEN
      UPDATE public.vendor_payment_allocations
      SET applied_date = v_date,
          updated_at = now(),
          updated_by = v_member_id
      WHERE payment_id = v_pay.id
        AND business_id = v_biz_id
        AND allocation_type = 'PAYMENT'
        AND deleted_at IS NULL;
    END IF;
  END IF;

  -- Resolve description
  IF NULLIF(TRIM(COALESCE(payload->>'description', '')), '') IS NOT NULL THEN
    v_desc := TRIM(payload->>'description');
  ELSIF v_has_allocs_key THEN
    IF array_length(v_bill_nums, 1) > 0 THEN
      v_desc := 'Bill Payment · ' || array_to_string(v_bill_nums, ', ');
    ELSE
      v_desc := 'Vendor Advance · ' || COALESCE(v_pay.number, 'VP');
    END IF;
  ELSE
    v_desc := v_pay.description;
  END IF;

  -- Build concise diff summary
  IF v_pay.description IS DISTINCT FROM v_desc THEN
    v_diff_parts := array_append(v_diff_parts, 'Desc: "' || COALESCE(v_pay.description, '') || '" → "' || COALESCE(v_desc, '') || '"');
  END IF;
  IF v_pay.amount IS DISTINCT FROM v_amount THEN
    v_diff_parts := array_append(v_diff_parts, 'Amount: ₹' || TRIM(TO_CHAR(v_pay.amount, 'FM999999990.##')) || ' → ₹' || TRIM(TO_CHAR(v_amount, 'FM999999990.##')));
  END IF;
  IF v_pay.mode IS DISTINCT FROM v_mode OR v_pay.bank_account_id IS DISTINCT FROM v_bank_account_id THEN
    v_diff_parts := array_append(v_diff_parts, 'Mode: ' || COALESCE(v_pay.mode, '') || COALESCE(' (' || v_old_bank_name || ')', '') || ' → ' || v_mode || COALESCE(' (' || v_bank_name || ')', ''));
  END IF;
  IF v_pay.payment_date IS DISTINCT FROM v_date THEN
    v_diff_parts := array_append(v_diff_parts, 'Date: ' || TO_CHAR(v_pay.payment_date, 'DD Mon YYYY') || ' → ' || TO_CHAR(v_date, 'DD Mon YYYY'));
  END IF;
  IF v_pay.reference IS DISTINCT FROM v_ref THEN
    v_diff_parts := array_append(v_diff_parts, 'Ref: ' || COALESCE(v_pay.reference, '—') || ' → ' || COALESCE(v_ref, '—'));
  END IF;
  IF v_has_allocs_key AND (v_pay.amount IS NOT DISTINCT FROM v_amount) AND (v_pay.description IS NOT DISTINCT FROM v_desc) THEN
    v_diff_parts := array_append(v_diff_parts, 'Bill allocations updated');
  END IF;
  IF v_pay.notes IS DISTINCT FROM v_notes THEN
    v_diff_parts := array_append(v_diff_parts, 'Notes updated');
  END IF;

  v_summary := COALESCE(NULLIF(array_to_string(v_diff_parts, ' · '), ''), 'Payment details updated');

  v_editor_name := app.append_edit_log(
    v_biz_id, 'VENDOR_PAYMENT', v_pay.id, v_member_id, v_summary,
    jsonb_build_object(
      'old_amount', v_pay.amount, 'new_amount', v_amount,
      'old_mode', v_pay.mode, 'new_mode', v_mode,
      'old_bank', v_old_bank_name, 'new_bank', v_bank_name,
      'old_date', v_pay.payment_date, 'new_date', v_date,
      'old_description', v_pay.description, 'new_description', v_desc
    )
  );

  UPDATE public.payments
  SET payment_date = v_date,
      fy_label = v_fy,
      payment_kind = v_new_kind,
      description = v_desc,
      amount = v_amount,
      unallocated_amount = v_remaining_unallocated,
      mode = v_mode,
      bank_account_id = v_bank_account_id,
      bank_name = v_bank_name,
      reference = v_ref,
      notes = v_notes,
      edit_count = COALESCE(edit_count, 0) + 1,
      last_edited_at = now(),
      last_edited_by = v_member_id,
      last_edited_by_name = v_editor_name,
      updated_at = now(),
      updated_by = v_member_id
  WHERE id = v_pay.id
  RETURNING * INTO v_pay;

  RETURN to_jsonb(v_pay);
END;
$$;

REVOKE ALL ON FUNCTION public.update_vendor_payment(jsonb) FROM anon, public;
GRANT EXECUTE ON FUNCTION public.update_vendor_payment(jsonb) TO authenticated;


-- ----------------------------------------------------------------------------
-- 8. UPGRADED update_receipt(id uuid, payload jsonb) WITH AUDIT LOGS
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.update_receipt(
  id uuid,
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
  v_rec public.receipts%ROWTYPE;
  v_date date;
  v_mode text;
  v_bank_id uuid;
  v_bank_name text;
  v_old_bank_name text;
  v_ref text;
  v_notes text;
  v_cat text;
  v_diff_parts text[] := ARRAY[]::text[];
  v_summary text;
  v_editor_name text;
  v_result jsonb;
BEGIN
  v_biz_id := (SELECT app.current_business_id());
  v_member_id := (SELECT app.current_member_id());
  v_role := (SELECT app.current_role());

  IF v_biz_id IS NULL OR v_member_id IS NULL OR v_role NOT IN ('OWNER', 'ACCOUNTANT') THEN
    RAISE EXCEPTION 'UNAUTHORIZED' USING ERRCODE = 'P0001';
  END IF;

  SELECT * INTO v_rec
  FROM public.receipts
  WHERE receipts.id = update_receipt.id AND business_id = v_biz_id AND deleted_at IS NULL
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'RECEIPT_NOT_FOUND' USING ERRCODE = 'P0001';
  END IF;

  SELECT bank_accounts.bank_name INTO v_old_bank_name FROM public.bank_accounts WHERE bank_accounts.id = v_rec.bank_account_id;
  v_old_bank_name := COALESCE(v_old_bank_name, v_rec.bank_name);

  v_date := CASE WHEN payload ? 'receipt_date' THEN (payload->>'receipt_date')::date ELSE v_rec.receipt_date END;

  IF payload ? 'mode' THEN
    v_mode := UPPER(payload->>'mode');
    IF v_mode NOT IN ('CASH', 'UPI', 'CARD', 'BANK', 'CHEQUE') THEN
      RAISE EXCEPTION 'INVALID_PAYMENT_MODE' USING ERRCODE = 'P0001';
    END IF;
  ELSE
    v_mode := v_rec.mode;
  END IF;

  IF v_mode = 'CASH' THEN
    v_bank_id := NULL;
    v_bank_name := NULL;
  ELSIF payload ? 'bank_account_id' THEN
    IF payload->>'bank_account_id' IS NOT NULL AND payload->>'bank_account_id' <> '' THEN
      v_bank_id := (payload->>'bank_account_id')::uuid;
      SELECT bank_name INTO v_bank_name
      FROM public.bank_accounts
      WHERE bank_accounts.id = v_bank_id AND business_id = v_biz_id;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'BANK_ACCOUNT_NOT_FOUND' USING ERRCODE = 'P0001';
      END IF;
    ELSE
      v_bank_id := NULL;
      v_bank_name := NULL;
    END IF;
  ELSE
    v_bank_id := v_rec.bank_account_id;
    v_bank_name := v_old_bank_name;
  END IF;

  v_ref := CASE WHEN payload ? 'reference' THEN NULLIF(TRIM(payload->>'reference'), '') ELSE v_rec.reference END;
  v_notes := CASE WHEN payload ? 'notes' THEN NULLIF(TRIM(payload->>'notes'), '') ELSE v_rec.notes END;
  v_cat := CASE WHEN payload ? 'income_category' THEN NULLIF(TRIM(payload->>'income_category'), '') ELSE v_rec.income_category END;

  IF v_rec.receipt_date IS DISTINCT FROM v_date THEN
    v_diff_parts := array_append(v_diff_parts, 'Date: ' || TO_CHAR(v_rec.receipt_date, 'DD Mon YYYY') || ' → ' || TO_CHAR(v_date, 'DD Mon YYYY'));
  END IF;
  IF v_rec.mode IS DISTINCT FROM v_mode OR v_rec.bank_account_id IS DISTINCT FROM v_bank_id THEN
    v_diff_parts := array_append(v_diff_parts, 'Mode: ' || COALESCE(v_rec.mode, '') || COALESCE(' (' || v_old_bank_name || ')', '') || ' → ' || v_mode || COALESCE(' (' || v_bank_name || ')', ''));
  END IF;
  IF v_rec.reference IS DISTINCT FROM v_ref THEN
    v_diff_parts := array_append(v_diff_parts, 'Ref updated');
  END IF;
  IF v_rec.notes IS DISTINCT FROM v_notes THEN
    v_diff_parts := array_append(v_diff_parts, 'Notes updated');
  END IF;
  IF v_rec.income_category IS DISTINCT FROM v_cat THEN
    v_diff_parts := array_append(v_diff_parts, 'Category: ' || COALESCE(v_rec.income_category, '—') || ' → ' || COALESCE(v_cat, '—'));
  END IF;

  v_summary := COALESCE(NULLIF(array_to_string(v_diff_parts, ' · '), ''), 'Receipt details updated');

  v_editor_name := app.append_edit_log(
    v_biz_id, 'RECEIPT', v_rec.id, v_member_id, v_summary,
    jsonb_build_object(
      'old_date', v_rec.receipt_date, 'new_date', v_date,
      'old_mode', v_rec.mode, 'new_mode', v_mode,
      'old_bank', v_old_bank_name, 'new_bank', v_bank_name
    )
  );

  UPDATE public.receipts
  SET
    receipt_date = v_date,
    fy_label = public.fy_label(v_date),
    mode = v_mode,
    bank_account_id = v_bank_id,
    bank_name = v_bank_name,
    reference = v_ref,
    notes = v_notes,
    income_category = v_cat,
    edit_count = COALESCE(edit_count, 0) + 1,
    last_edited_at = now(),
    last_edited_by = v_member_id,
    last_edited_by_name = v_editor_name,
    updated_at = now(),
    updated_by = v_member_id
  WHERE receipts.id = v_rec.id
  RETURNING to_jsonb(receipts.*) INTO v_result;

  RETURN v_result;
END;
$$;

REVOKE ALL ON FUNCTION public.update_receipt(uuid, jsonb) FROM anon, public;
GRANT EXECUTE ON FUNCTION public.update_receipt(uuid, jsonb) TO authenticated;


-- ----------------------------------------------------------------------------
-- 9. INCLUDE edit_count IN receipts_list & vendor_ledger JSON OUTPUTS
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.receipts_list(
  p_search text DEFAULT NULL,
  p_mode text DEFAULT 'ALL',
  p_limit int DEFAULT 100,
  p_offset int DEFAULT 0
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_biz_id uuid;
  v_role text;
  v_member_id uuid;
  v_results jsonb;
BEGIN
  v_biz_id := (SELECT app.current_business_id());
  v_role := (SELECT app.current_role());
  v_member_id := (SELECT app.current_member_id());

  SELECT COALESCE(jsonb_agg(row_data), '[]'::jsonb)
  INTO v_results
  FROM (
    SELECT jsonb_build_object(
      'id', r.id,
      'business_id', r.business_id,
      'number', r.number,
      'fy_label', r.fy_label,
      'receipt_date', r.receipt_date,
      'amount', r.amount,
      'mode', r.mode,
      'reference', r.reference,
      'kind', r.kind,
      'income_category', r.income_category,
      'unallocated_amount', r.unallocated_amount,
      'notes', r.notes,
      'created_at', r.created_at,
      'customer_id', r.customer_id,
      'bank_account_id', r.bank_account_id,
      'edit_count', r.edit_count,
      'last_edited_at', r.last_edited_at,
      'last_edited_by_name', r.last_edited_by_name,
      'customer', jsonb_build_object(
        'name', COALESCE(c.name, inv_party.party_name, CASE WHEN r.kind = 'OTHER_INCOME' THEN COALESCE(r.income_category, 'Other Income') ELSE 'Walk-in Customer' END),
        'mobile', COALESCE(c.mobile, inv_party.party_mobile, NULL)
      ),
      'bank_name', COALESCE(ba.bank_name, r.bank_name),
      'allocations', COALESCE((
        SELECT jsonb_agg(jsonb_build_object(
          'amount', ra.amount,
          'invoice_number', i.number,
          'invoice', jsonb_build_object(
            'number', i.number,
            'party_name', i.party_name,
            'party_mobile', i.party_mobile
          )
        ))
        FROM public.receipt_allocations ra
        JOIN public.invoices i ON i.id = ra.invoice_id
        WHERE ra.receipt_id = r.id AND ra.deleted_at IS NULL
      ), '[]'::jsonb)
    ) AS row_data
    FROM public.receipts r
    LEFT JOIN public.customers c ON c.id = r.customer_id
    LEFT JOIN public.bank_accounts ba ON ba.id = r.bank_account_id
    LEFT JOIN LATERAL (
      SELECT i.party_name, i.party_mobile
      FROM public.receipt_allocations ra
      JOIN public.invoices i ON i.id = ra.invoice_id
      WHERE ra.receipt_id = r.id AND ra.deleted_at IS NULL
      ORDER BY ra.created_at ASC
      LIMIT 1
    ) inv_party ON true
    WHERE r.business_id = v_biz_id
      AND r.deleted_at IS NULL
      AND (v_role != 'STAFF' OR r.created_by = v_member_id)
      AND (
        p_mode IS NULL
        OR p_mode = 'ALL'
        OR (p_mode = 'CASH' AND r.mode = 'CASH')
        OR (p_mode = 'BANK_UPI' AND r.mode IN ('BANK', 'UPI', 'CARD', 'CHEQUE'))
      )
      AND (
        p_search IS NULL
        OR p_search = ''
        OR r.number ILIKE '%' || p_search || '%'
        OR r.reference ILIKE '%' || p_search || '%'
        OR COALESCE(c.name, inv_party.party_name, '') ILIKE '%' || p_search || '%'
        OR COALESCE(c.mobile, inv_party.party_mobile, '') ILIKE '%' || p_search || '%'
        OR COALESCE(r.notes, '') ILIKE '%' || p_search || '%'
        OR COALESCE(r.income_category, '') ILIKE '%' || p_search || '%'
      )
    ORDER BY r.receipt_date DESC, r.created_at DESC
    LIMIT p_limit OFFSET p_offset
  ) q;

  RETURN v_results;
END;
$$;

REVOKE ALL ON FUNCTION public.receipts_list(text, text, int, int) FROM anon, public;
GRANT EXECUTE ON FUNCTION public.receipts_list(text, text, int, int) TO authenticated;


-- ----------------------------------------------------------------------------
-- 10. INCLUDE edit_count & FULL BANK DETAILS IN vendor_ledger(uuid, date, date)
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
