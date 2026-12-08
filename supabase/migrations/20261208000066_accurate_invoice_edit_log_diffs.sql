-- ============================================================================
-- Migration 66: Accurate Field-Level Diffs in `update_invoice` Edit Logs
-- ----------------------------------------------------------------------------
-- Fixes edit log summaries when editing customer bills:
--   1. Only logs "Items / spelling updated" (with specific changed item text
--      where possible) when items actually changed — never when untouched.
--   2. Accurately detects and logs Payment Mode & Bank Account changes
--      (e.g. "Mode: Cash → Bank (HDFC Bank)", "Payment added: Cash", etc.)
--      even when the paid amount stayed the same!
--   3. Accurately compares Discount, Dates, Notes, Customer, Total, and Paid.
--   4. Adds deterministic `seq` ordering on `record_edit_logs` so multiple
--      edits in the same second/transaction always appear newest-first.
-- ============================================================================

ALTER TABLE public.record_edit_logs
  ADD COLUMN IF NOT EXISTS seq bigint GENERATED ALWAYS AS IDENTITY;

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
      ORDER BY l.edited_at DESC, l.seq DESC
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

  -- Snapshot BEFORE values for exact audit log comparison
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

  -- Inspect existing allocations & receipt mode/bank snapshot BEFORE updating
  SELECT COUNT(*)::int, COALESCE(SUM(ra.amount), 0)
  INTO v_alloc_count, v_alloc_sum
  FROM public.receipt_allocations ra
  JOIN public.receipts r ON r.id = ra.receipt_id
  WHERE ra.invoice_id = p_invoice_id
    AND ra.deleted_at IS NULL
    AND r.deleted_at IS NULL;

  IF v_alloc_count = 1 THEN
    SELECT
      r.id, r.amount, r.kind, r.unallocated_amount,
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
  END IF;

  -- BR-5: Customer identity check if balance due > 0
  IF (v_total - v_final_paid) > 0 AND v_customer_id IS NULL THEN
    IF COALESCE(TRIM(v_party_name), '') IN ('', 'Walk-in') OR COALESCE(TRIM(v_party_mobile), '') = '' THEN
      RAISE EXCEPTION 'CUSTOMER_REQUIRED_FOR_DUE' USING ERRCODE = 'P0001';
    END IF;
  END IF;

  -- Sync items & jobs safely without ever losing progressed/completed jobs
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

    -- Capture AFTER items signature and detect whether items actually changed!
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

  -- Build accurate field-level diff summary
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

  -- Payment mode & bank diff (checks exclusive upfront receipt / payment changes)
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
