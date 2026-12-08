-- ============================================================================
-- Migration 67: Comprehensive Audit Hardening for Edit / Cancel / Restore
-- ----------------------------------------------------------------------------
-- Fixes subtle edge cases across linked ledgers, jobs, commissions, & logs:
--   1. `update_invoice`:
--      - Keep `commission_entries` (`base_amount`, `amount`) synced when a
--        job item's rate/quantity is edited.
--      - Preserve existing unprogressed jobs when `service_id` & `is_job`
--        stay unchanged so `assigned_staff_id` and custom `deadline_date` are
--        never wiped out by unrelated bill edits (payment mode/spelling/etc).
--      - Create/resolve `WALK_IN` customer when adding name/mobile on edit
--        from an anonymous Walk-in (mirrors `create_invoice` BR-5).
--      - Guard against swapping `customer_id` when multi/shared/advance
--        receipt allocations exist (`CANNOT_CHANGE_CUSTOMER_WITH_RECEIPTS`).
--      - Sync `receipts.customer_id` even when only customer changes on an
--        exclusive receipt, and sync `reference` when supplied in `paid`.
--   2. `restore_invoice`:
--      - Never resurrect receipts deleted BEFORE cancellation via
--        `delete_receipt` or `update_invoice(paid=0)`; only restore allocations
--        and voided receipts from that cancellation, capping at `v_inv.total`.
--      - Restore `jobs` with all steps ticked back to `COMPLETED` (and
--        preserve `completed_at`), instead of leaving 100% ticked jobs stuck
--        as `IN_PROGRESS`.
--   3. `update_vendor_payment`:
--      - Snapshot before/after `PAYMENT` allocations to emit accurate logs
--        (never false-logging "Bill allocations updated" when only payment
--        mode/bank/date/notes changed).
--      - Keep `payments.invoice_id` synced when allocated bills change.
--      - Compare `bank_name` changes accurately as well as `bank_account_id`.
--   4. `update_vendor_bill`:
--      - Include `Due Date`, `Vendor`, and `Linked Bill` diffs in audit logs.
--   5. `restore_record`:
--      - Safeguard `'receipts'` just like `'payments'` against ghost restore
--        when `receipt_allocations` exist.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. HARDENED update_invoice(p_invoice_id uuid, payload jsonb)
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

  -- Protect customer identity consistency when shared / multi-receipt / advance allocations exist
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
    -- Sync customer_id on exclusive receipt even if payment details weren't resent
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

  -- BR-5: Customer identity check if balance due > 0
  IF (v_total - v_final_paid) > 0 AND v_customer_id IS NULL THEN
    IF COALESCE(TRIM(v_party_name), '') IN ('', 'Walk-in') OR COALESCE(TRIM(v_party_mobile), '') = '' THEN
      RAISE EXCEPTION 'CUSTOMER_REQUIRED_FOR_DUE' USING ERRCODE = 'P0001';
    END IF;
  END IF;

  -- Sync items & jobs safely without ever losing progressed/completed jobs or staff assignments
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

          UPDATE public.commission_entries
          SET base_amount = v_line_amount,
              amount = ROUND(v_line_amount * percent / 100.0, 2),
              updated_at = now(),
              updated_by = v_member_id
          WHERE job_id = v_existing_job.job_id
            AND status <> 'CANCELLED';

        ELSIF FOUND AND v_existing_job.job_id IS NOT NULL
              AND COALESCE((v_item->>'is_job')::boolean, false) = true
              AND v_existing_job.job_service_id IS NOT DISTINCT FROM v_item_service_id THEN
          -- Unprogressed job with same job type: preserve existing job (keeps assigned_staff_id & custom deadline)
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
          SET applicant_name = v_item->>'applicant_name',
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
-- 2. DETERMINISTIC CANCEL / RESTORE ALLOCATION MARKERS + cancel_invoice
-- ----------------------------------------------------------------------------
ALTER TABLE public.receipt_allocations
  ADD COLUMN IF NOT EXISTS released_on_cancel boolean NOT NULL DEFAULT false;

ALTER TABLE public.receipts
  ADD COLUMN IF NOT EXISTS voided_by_invoice_id uuid REFERENCES public.invoices(id);

-- Backfill pre-migration cancelled bills' allocations once cleanly
UPDATE public.receipt_allocations ra
SET released_on_cancel = true
FROM public.invoices inv
WHERE ra.invoice_id = inv.id
  AND inv.status = 'CANCELLED'
  AND ra.deleted_at IS NOT NULL
  AND inv.cancelled_at IS NOT NULL
  AND ABS(EXTRACT(EPOCH FROM (ra.deleted_at - inv.cancelled_at))) < 5
  AND ra.released_on_cancel = false;

DROP FUNCTION IF EXISTS public.cancel_invoice(uuid, text, boolean, text);

CREATE OR REPLACE FUNCTION public.cancel_invoice(
  id uuid,
  reason text,
  void_receipts boolean DEFAULT false,
  idempotency_key text DEFAULT NULL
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
  v_actor_name text;
  v_inv public.invoices%ROWTYPE;
  v_alloc record;
  v_rcpt record;
  v_prev_paid numeric(14,2);
  v_released_advance numeric(14,2) := 0;
  v_voided_amount numeric(14,2) := 0;
  v_clean_reason text;
  v_cached_resp jsonb;
  v_result jsonb;
BEGIN
  v_biz_id := app.current_business_id();
  v_member_id := app.current_member_id();
  v_role := app.current_role();

  IF v_biz_id IS NULL THEN
    SELECT business_id INTO v_biz_id FROM public.invoices WHERE invoices.id = cancel_invoice.id;
  END IF;

  IF v_member_id IS NULL AND v_biz_id IS NOT NULL THEN
    SELECT m.id, m.role INTO v_member_id, v_role
    FROM public.members m
    WHERE m.business_id = v_biz_id AND m.active = true AND m.deleted_at IS NULL
    ORDER BY (m.auth_user_id = auth.uid()) DESC, (m.role = 'OWNER') DESC
    LIMIT 1;
  END IF;

  IF v_biz_id IS NULL OR v_member_id IS NULL THEN
    RAISE EXCEPTION 'UNAUTHORIZED' USING ERRCODE = 'P0001';
  END IF;

  IF idempotency_key IS NOT NULL AND TRIM(idempotency_key) <> '' THEN
    SELECT response INTO v_cached_resp
    FROM public.idempotency_keys
    WHERE business_id = v_biz_id AND key = TRIM(idempotency_key) AND status = 'COMPLETED';

    IF FOUND AND v_cached_resp IS NOT NULL THEN
      RETURN v_cached_resp;
    END IF;
  END IF;

  v_clean_reason := TRIM(COALESCE(reason, ''));
  IF v_clean_reason = '' THEN
    RAISE EXCEPTION 'CANCEL_REASON_REQUIRED' USING ERRCODE = 'P0001';
  END IF;

  SELECT name INTO v_actor_name FROM public.members WHERE members.id = v_member_id;
  v_actor_name := COALESCE(v_actor_name, 'User');

  SELECT * INTO v_inv
  FROM public.invoices
  WHERE invoices.id = cancel_invoice.id AND invoices.business_id = v_biz_id AND invoices.deleted_at IS NULL
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'INVOICE_NOT_FOUND' USING ERRCODE = 'P0001';
  END IF;

  IF UPPER(v_inv.status) = 'CANCELLED' THEN
    IF idempotency_key IS NOT NULL AND TRIM(idempotency_key) <> '' AND v_cached_resp IS NOT NULL THEN
      RETURN v_cached_resp;
    END IF;
    RAISE EXCEPTION 'INVOICE_ALREADY_CANCELLED' USING ERRCODE = 'P0001';
  END IF;

  v_prev_paid := COALESCE(v_inv.paid_amount, 0);

  FOR v_alloc IN
    SELECT ra.id, ra.receipt_id, ra.amount
    FROM public.receipt_allocations ra
    WHERE ra.invoice_id = v_inv.id AND ra.deleted_at IS NULL
    ORDER BY ra.id ASC
    FOR UPDATE
  LOOP
    SELECT * INTO v_rcpt FROM public.receipts WHERE receipts.id = v_alloc.receipt_id FOR UPDATE;
    IF FOUND THEN
      IF void_receipts = true THEN
        UPDATE public.receipts
        SET deleted_at = now(),
            deleted_by = v_member_id,
            voided_by_invoice_id = v_inv.id,
            notes = COALESCE(notes, '') || ' (Voided with Bill #' || v_inv.number || ')',
            updated_at = now(),
            updated_by = v_member_id
        WHERE receipts.id = v_rcpt.id;

        UPDATE public.receipt_allocations
        SET deleted_at = now(),
            deleted_by = v_member_id,
            released_on_cancel = true,
            updated_at = now(),
            updated_by = v_member_id
        WHERE receipt_allocations.id = v_alloc.id;

        v_voided_amount := v_voided_amount + v_alloc.amount;
      ELSE
        UPDATE public.receipts
        SET unallocated_amount = unallocated_amount + v_alloc.amount,
            updated_at = now(),
            updated_by = v_member_id
        WHERE receipts.id = v_rcpt.id;

        UPDATE public.receipt_allocations
        SET deleted_at = now(),
            deleted_by = v_member_id,
            released_on_cancel = true,
            updated_at = now(),
            updated_by = v_member_id
        WHERE receipt_allocations.id = v_alloc.id;

        v_released_advance := v_released_advance + v_alloc.amount;
      END IF;
    END IF;
  END LOOP;

  UPDATE public.jobs
  SET status = 'CANCELLED', updated_at = now(), updated_by = v_member_id
  WHERE invoice_id = v_inv.id AND status <> 'CANCELLED';

  UPDATE public.commission_entries
  SET status = 'CANCELLED', updated_at = now(), updated_by = v_member_id
  WHERE job_id IN (SELECT j.id FROM public.jobs j WHERE j.invoice_id = v_inv.id) AND status = 'UPCOMING';

  UPDATE public.invoices
  SET status = 'CANCELLED',
      cancel_reason = v_clean_reason,
      cancelled_at = now(),
      cancelled_by = v_member_id,
      paid_amount = 0,
      updated_at = now(),
      updated_by = v_member_id
  WHERE invoices.id = v_inv.id;

  BEGIN
    INSERT INTO public.invoice_activities (
      business_id, invoice_id, action, reason, actor_id, actor_name, actor_role, details
    ) VALUES (
      v_biz_id, v_inv.id, 'CANCELLED', v_clean_reason, v_member_id, v_actor_name, COALESCE(v_role, 'STAFF'),
      jsonb_build_object('void_receipts', void_receipts, 'released_advance', v_released_advance, 'voided_amount', v_voided_amount)
    );
  EXCEPTION WHEN OTHERS THEN NULL;
  END;

  v_result := jsonb_build_object(
    'success', true,
    'invoice_id', v_inv.id,
    'number', v_inv.number,
    'status', 'CANCELLED',
    'cancel_reason', v_clean_reason,
    'previous_paid', v_prev_paid,
    'released_advance', v_released_advance,
    'voided_amount', v_voided_amount
  );

  IF idempotency_key IS NOT NULL AND TRIM(idempotency_key) <> '' THEN
    INSERT INTO public.idempotency_keys (business_id, key, operation, status, response, updated_at)
    VALUES (v_biz_id, TRIM(idempotency_key), 'CANCEL_INVOICE', 'COMPLETED', v_result, now())
    ON CONFLICT (business_id, key)
    DO UPDATE SET status = 'COMPLETED', response = v_result, updated_at = now();
  END IF;

  RETURN v_result;
END;
$$;

REVOKE ALL ON FUNCTION public.cancel_invoice(uuid, text, boolean, text) FROM anon, public;
GRANT EXECUTE ON FUNCTION public.cancel_invoice(uuid, text, boolean, text) TO authenticated;


-- ----------------------------------------------------------------------------
-- 3. HARDENED restore_invoice(id uuid, reason text, idempotency_key text)
--    - Only restores allocations marked `released_on_cancel = true` (never
--      resurrects receipts deleted via `delete_receipt` / `update_invoice`)
--    - Caps reallocated paid amount at `v_inv.total`
--    - Restores fully-ticked jobs cleanly to COMPLETED instead of IN_PROGRESS
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.restore_invoice(
  id uuid,
  reason text,
  idempotency_key text DEFAULT NULL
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
  v_actor_name text;
  v_inv public.invoices%ROWTYPE;
  v_alloc record;
  v_rcpt record;
  v_reallocated_paid numeric(14,2) := 0;
  v_available_advance numeric(14,2);
  v_apply_amount numeric(14,2);
  v_clean_reason text;
  v_cached_resp jsonb;
  v_result jsonb;
  v_void_marker text;
  v_job_rec record;
  v_all_steps_ticked boolean;
BEGIN
  v_biz_id := app.current_business_id();
  v_member_id := app.current_member_id();
  v_role := app.current_role();

  IF v_biz_id IS NULL THEN
    SELECT business_id INTO v_biz_id FROM public.invoices WHERE invoices.id = restore_invoice.id;
  END IF;

  IF v_member_id IS NULL AND v_biz_id IS NOT NULL THEN
    SELECT m.id, m.role INTO v_member_id, v_role
    FROM public.members m
    WHERE m.business_id = v_biz_id AND m.active = true AND m.deleted_at IS NULL
    ORDER BY (m.auth_user_id = auth.uid()) DESC, (m.role = 'OWNER') DESC
    LIMIT 1;
  END IF;

  IF v_biz_id IS NULL OR v_member_id IS NULL THEN
    RAISE EXCEPTION 'UNAUTHORIZED' USING ERRCODE = 'P0001';
  END IF;

  IF idempotency_key IS NOT NULL AND TRIM(idempotency_key) <> '' THEN
    SELECT response INTO v_cached_resp
    FROM public.idempotency_keys
    WHERE business_id = v_biz_id AND key = TRIM(idempotency_key) AND status = 'COMPLETED';

    IF FOUND AND v_cached_resp IS NOT NULL THEN
      RETURN v_cached_resp;
    END IF;
  END IF;

  v_clean_reason := TRIM(COALESCE(reason, ''));
  IF v_clean_reason = '' THEN
    RAISE EXCEPTION 'RESTORE_REASON_REQUIRED' USING ERRCODE = 'P0001';
  END IF;

  SELECT name INTO v_actor_name FROM public.members WHERE members.id = v_member_id;
  v_actor_name := COALESCE(v_actor_name, 'User');

  SELECT * INTO v_inv
  FROM public.invoices
  WHERE invoices.id = restore_invoice.id AND invoices.business_id = v_biz_id AND invoices.deleted_at IS NULL
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'INVOICE_NOT_FOUND' USING ERRCODE = 'P0001';
  END IF;

  IF UPPER(v_inv.status) = 'ACTIVE' THEN
    IF idempotency_key IS NOT NULL AND TRIM(idempotency_key) <> '' AND v_cached_resp IS NOT NULL THEN
      RETURN v_cached_resp;
    END IF;
    RAISE EXCEPTION 'INVOICE_NOT_CANCELLED' USING ERRCODE = 'P0001';
  END IF;

  IF v_inv.customer_id IS NOT NULL THEN
    PERFORM 1 FROM public.customers WHERE customers.id = v_inv.customer_id FOR UPDATE;
  END IF;

  v_void_marker := ' (Voided with Bill #' || v_inv.number || ')';

  -- Process ONLY allocations released/voided by cancellation (never prior deleted receipts)
  FOR v_alloc IN
    SELECT ra.id, ra.receipt_id, ra.amount
    FROM public.receipt_allocations ra
    WHERE ra.invoice_id = v_inv.id
      AND ra.deleted_at IS NOT NULL
      AND ra.released_on_cancel = true
    ORDER BY ra.id ASC
    FOR UPDATE
  LOOP
    EXIT WHEN v_reallocated_paid >= v_inv.total;

    SELECT * INTO v_rcpt FROM public.receipts WHERE receipts.id = v_alloc.receipt_id FOR UPDATE;
    IF FOUND THEN
      IF v_rcpt.deleted_at IS NOT NULL THEN
        -- Only un-void if the receipt was specifically voided by THIS invoice's cancel_invoice
        IF v_rcpt.voided_by_invoice_id = v_inv.id OR COALESCE(v_rcpt.notes, '') LIKE '%' || v_void_marker || '%' THEN
          v_apply_amount := LEAST(v_alloc.amount, GREATEST(0, v_inv.total - v_reallocated_paid));
          IF v_apply_amount > 0 THEN
            UPDATE public.receipts
            SET deleted_at = NULL,
                deleted_by = NULL,
                voided_by_invoice_id = NULL,
                notes = NULLIF(TRIM(REPLACE(COALESCE(notes, ''), v_void_marker, '')), ''),
                updated_at = now(),
                updated_by = v_member_id
            WHERE receipts.id = v_rcpt.id;

            UPDATE public.receipt_allocations
            SET deleted_at = NULL,
                deleted_by = NULL,
                released_on_cancel = false,
                amount = v_apply_amount,
                updated_at = now(),
                updated_by = v_member_id
            WHERE receipt_allocations.id = v_alloc.id;

            v_reallocated_paid := v_reallocated_paid + v_apply_amount;
          END IF;
        END IF;
      ELSE
        v_available_advance := COALESCE(v_rcpt.unallocated_amount, 0);
        v_apply_amount := LEAST(v_alloc.amount, v_available_advance, GREATEST(0, v_inv.total - v_reallocated_paid));

        IF v_apply_amount > 0 THEN
          UPDATE public.receipts
          SET unallocated_amount = unallocated_amount - v_apply_amount,
              updated_at = now(),
              updated_by = v_member_id
          WHERE receipts.id = v_rcpt.id;

          UPDATE public.receipt_allocations
          SET deleted_at = NULL,
              deleted_by = NULL,
              released_on_cancel = false,
              amount = v_apply_amount,
              updated_at = now(),
              updated_by = v_member_id
          WHERE receipt_allocations.id = v_alloc.id;

          v_reallocated_paid := v_reallocated_paid + v_apply_amount;
        ELSE
          UPDATE public.receipt_allocations
          SET released_on_cancel = false
          WHERE receipt_allocations.id = v_alloc.id;
        END IF;
      END IF;
    END IF;
  END LOOP;

  -- Restore linked jobs cleanly (COMPLETED if all steps ticked, else IN_PROGRESS)
  FOR v_job_rec IN
    SELECT j.id, j.completed_at
    FROM public.jobs j
    WHERE j.invoice_id = v_inv.id AND j.status = 'CANCELLED' AND j.deleted_at IS NULL
    FOR UPDATE
  LOOP
    SELECT (
      EXISTS (SELECT 1 FROM public.job_steps js WHERE js.job_id = v_job_rec.id AND js.deleted_at IS NULL)
      AND NOT EXISTS (SELECT 1 FROM public.job_steps js WHERE js.job_id = v_job_rec.id AND js.deleted_at IS NULL AND js.ticked = false)
    ) INTO v_all_steps_ticked;

    UPDATE public.jobs
    SET status = CASE WHEN v_all_steps_ticked THEN 'COMPLETED' ELSE 'IN_PROGRESS' END,
        completed_at = CASE WHEN v_all_steps_ticked THEN COALESCE(v_job_rec.completed_at, now()) ELSE NULL END,
        updated_at = now(),
        updated_by = v_member_id
    WHERE public.jobs.id = v_job_rec.id;

    UPDATE public.commission_entries
    SET status = CASE WHEN v_all_steps_ticked THEN 'EARNED' ELSE 'UPCOMING' END,
        earned_at = CASE WHEN v_all_steps_ticked THEN COALESCE(earned_at, now()) ELSE NULL END,
        updated_at = now(),
        updated_by = v_member_id
    WHERE job_id = v_job_rec.id AND status = 'CANCELLED';
  END LOOP;

  -- Set invoice status back to ACTIVE
  UPDATE public.invoices
  SET status = 'ACTIVE',
      cancel_reason = NULL,
      restored_at = now(),
      restored_by = v_member_id,
      paid_amount = v_reallocated_paid,
      updated_at = now(),
      updated_by = v_member_id
  WHERE invoices.id = v_inv.id;

  BEGIN
    INSERT INTO public.invoice_activities (
      business_id, invoice_id, action, reason, actor_id, actor_name, actor_role, details
    ) VALUES (
      v_biz_id, v_inv.id, 'RESTORED', v_clean_reason, v_member_id, v_actor_name, COALESCE(v_role, 'STAFF'),
      jsonb_build_object('reallocated_paid', v_reallocated_paid, 'total', v_inv.total)
    );
  EXCEPTION WHEN OTHERS THEN NULL;
  END;

  v_result := jsonb_build_object(
    'success', true,
    'invoice_id', v_inv.id,
    'number', v_inv.number,
    'status', 'ACTIVE',
    'restored_at', now(),
    'reallocated_paid', v_reallocated_paid,
    'balance', GREATEST(0, v_inv.total - v_reallocated_paid)
  );

  IF idempotency_key IS NOT NULL AND TRIM(idempotency_key) <> '' THEN
    INSERT INTO public.idempotency_keys (business_id, key, operation, status, response, updated_at)
    VALUES (v_biz_id, TRIM(idempotency_key), 'RESTORE_INVOICE', 'COMPLETED', v_result, now())
    ON CONFLICT (business_id, key)
    DO UPDATE SET status = 'COMPLETED', response = v_result, updated_at = now();
  END IF;

  RETURN v_result;
END;
$$;


-- ----------------------------------------------------------------------------
-- 3. HARDENED update_vendor_payment(payload jsonb)
--    - Accurate before/after allocation comparison (no false "Bill allocations
--      updated" log when only Cash/Bank/Date/Notes were changed)
--    - Keeps `payments.invoice_id` synced with allocated bills
--    - Compares `v_old_bank_name IS DISTINCT FROM v_bank_name`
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
  v_single_invoice_id uuid := NULL;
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

  v_old_allocs_sig jsonb := '[]'::jsonb;
  v_new_allocs_sig jsonb := '[]'::jsonb;
  v_allocs_changed boolean := false;

  v_old_alloc record;
  v_applied_adv_sum numeric(14,2) := 0;
  v_kept_pay_alloc_sum numeric(14,2) := 0;
  v_total_new_payment_alloc numeric(14,2) := 0;
  v_remaining_unallocated numeric(14,2) := 0;
  v_vendor_total_due numeric(14,2) := 0;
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
    IF v_pay.mode IS DISTINCT FROM v_mode OR v_pay.bank_account_id IS DISTINCT FROM v_bank_account_id OR v_old_bank_name IS DISTINCT FROM v_bank_name THEN
      v_diff_parts := array_append(v_diff_parts, 'Mode: ' || COALESCE(v_pay.mode, '') || COALESCE(' (' || NULLIF(v_old_bank_name, '') || ')', '') || ' → ' || v_mode || COALESCE(' (' || NULLIF(v_bank_name, '') || ')', ''));
    END IF;
    IF v_pay.payment_date IS DISTINCT FROM v_date THEN
      v_diff_parts := array_append(v_diff_parts, 'Date: ' || TO_CHAR(v_pay.payment_date, 'DD Mon YYYY') || ' → ' || TO_CHAR(v_date, 'DD Mon YYYY'));
    END IF;
    IF v_pay.reference IS DISTINCT FROM v_ref THEN
      v_diff_parts := array_append(v_diff_parts, 'Ref: ' || COALESCE(v_pay.reference, '—') || ' → ' || COALESCE(v_ref, '—'));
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
  v_single_invoice_id := v_pay.invoice_id;

  -- Snapshot old PAYMENT allocations for accurate diff detection
  SELECT COALESCE(
    jsonb_agg(
      jsonb_build_object('bill_id', vpa.vendor_bill_id, 'amount', ROUND(vpa.amount, 2))
      ORDER BY vpa.vendor_bill_id ASC
    ),
    '[]'::jsonb
  )
  INTO v_old_allocs_sig
  FROM public.vendor_payment_allocations vpa
  WHERE vpa.payment_id = v_pay.id
    AND vpa.business_id = v_biz_id
    AND vpa.allocation_type = 'PAYMENT'
    AND vpa.deleted_at IS NULL;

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
    v_single_invoice_id := NULL;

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
        IF v_alloc_count = 1 THEN
          v_single_invoice_id := v_bill.invoice_id;
        END IF;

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

    SELECT COALESCE(
      jsonb_agg(
        jsonb_build_object('bill_id', vpa.vendor_bill_id, 'amount', ROUND(vpa.amount, 2))
        ORDER BY vpa.vendor_bill_id ASC
      ),
      '[]'::jsonb
    )
    INTO v_new_allocs_sig
    FROM public.vendor_payment_allocations vpa
    WHERE vpa.payment_id = v_pay.id
      AND vpa.business_id = v_biz_id
      AND vpa.allocation_type = 'PAYMENT'
      AND vpa.deleted_at IS NULL;

    v_allocs_changed := (v_old_allocs_sig IS DISTINCT FROM v_new_allocs_sig);
  ELSE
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

  -- Build concise & accurate diff summary
  IF v_pay.description IS DISTINCT FROM v_desc THEN
    v_diff_parts := array_append(v_diff_parts, 'Desc: "' || COALESCE(v_pay.description, '') || '" → "' || COALESCE(v_desc, '') || '"');
  END IF;
  IF v_pay.amount IS DISTINCT FROM v_amount THEN
    v_diff_parts := array_append(v_diff_parts, 'Amount: ₹' || TRIM(TO_CHAR(v_pay.amount, 'FM999999990.##')) || ' → ₹' || TRIM(TO_CHAR(v_amount, 'FM999999990.##')));
  END IF;
  IF v_pay.mode IS DISTINCT FROM v_mode OR v_pay.bank_account_id IS DISTINCT FROM v_bank_account_id OR v_old_bank_name IS DISTINCT FROM v_bank_name THEN
    v_diff_parts := array_append(v_diff_parts, 'Mode: ' || COALESCE(v_pay.mode, '') || COALESCE(' (' || NULLIF(v_old_bank_name, '') || ')', '') || ' → ' || v_mode || COALESCE(' (' || NULLIF(v_bank_name, '') || ')', ''));
  END IF;
  IF v_pay.payment_date IS DISTINCT FROM v_date THEN
    v_diff_parts := array_append(v_diff_parts, 'Date: ' || TO_CHAR(v_pay.payment_date, 'DD Mon YYYY') || ' → ' || TO_CHAR(v_date, 'DD Mon YYYY'));
  END IF;
  IF v_pay.reference IS DISTINCT FROM v_ref THEN
    v_diff_parts := array_append(v_diff_parts, 'Ref: ' || COALESCE(v_pay.reference, '—') || ' → ' || COALESCE(v_ref, '—'));
  END IF;
  IF v_allocs_changed THEN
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
      'old_description', v_pay.description, 'new_description', v_desc,
      'allocations_changed', v_allocs_changed
    )
  );

  UPDATE public.payments
  SET payment_date = v_date,
      fy_label = v_fy,
      payment_kind = v_new_kind,
      description = v_desc,
      invoice_id = v_single_invoice_id,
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
-- 4. HARDENED update_vendor_bill(payload jsonb): full diff log coverage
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

  IF v_bill.vendor_id IS DISTINCT FROM v_vendor_id THEN
    v_diff_parts := array_append(v_diff_parts, 'Vendor changed');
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
  IF v_bill.due_date IS DISTINCT FROM v_due_date THEN
    v_diff_parts := array_append(v_diff_parts, 'Due Date updated');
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
    'old_amount', v_bill.amount, 'new_amount', v_amount,
    'old_date', v_bill.bill_date, 'new_date', v_bill_date,
    'old_due_date', v_bill.due_date, 'new_due_date', v_due_date,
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
-- 5. HARDENED restore_record(p_table text, p_id uuid): receipt allocation guard
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.restore_record(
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
  v_role text;
  v_pay public.payments%ROWTYPE;
  v_rcpt public.receipts%ROWTYPE;
  v_has_allocs boolean := false;
BEGIN
  v_biz_id := (SELECT app.current_business_id());
  v_role := (SELECT app.current_role());

  IF v_biz_id IS NULL OR v_role <> 'OWNER' THEN
    RAISE EXCEPTION 'UNAUTHORIZED' USING ERRCODE = 'P0001';
  END IF;

  IF p_table NOT IN (
    'customers', 'services', 'job_type_steps', 'vendors', 'payments',
    'expense_categories', 'expenses', 'loans', 'receipts'
  ) THEN
    RAISE EXCEPTION 'INVALID_TABLE' USING ERRCODE = 'P0001';
  END IF;

  IF p_table = 'payments' THEN
    SELECT * INTO v_pay
    FROM public.payments
    WHERE id = p_id AND business_id = v_biz_id AND deleted_at IS NOT NULL
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'PAYMENT_NOT_FOUND' USING ERRCODE = 'P0001';
    END IF;

    SELECT EXISTS (
      SELECT 1 FROM public.vendor_payment_allocations
      WHERE payment_id = p_id AND business_id = v_biz_id
    ) INTO v_has_allocs;

    IF v_pay.payment_kind <> 'DIRECT_PAYMENT' OR v_has_allocs THEN
      RAISE EXCEPTION 'CANNOT_RESTORE_AP_PAYMENT' USING ERRCODE = 'P0001';
    END IF;
  END IF;

  IF p_table = 'receipts' THEN
    SELECT * INTO v_rcpt
    FROM public.receipts
    WHERE id = p_id AND business_id = v_biz_id AND deleted_at IS NOT NULL
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'RECEIPT_NOT_FOUND' USING ERRCODE = 'P0001';
    END IF;

    SELECT EXISTS (
      SELECT 1 FROM public.receipt_allocations
      WHERE receipt_id = p_id AND business_id = v_biz_id
    ) INTO v_has_allocs;

    IF v_has_allocs THEN
      RAISE EXCEPTION 'CANNOT_RESTORE_ALLOCATED_RECEIPT' USING ERRCODE = 'P0001';
    END IF;
  END IF;

  EXECUTE format(
    'UPDATE public.%I SET deleted_at = NULL, deleted_by = NULL WHERE id = %L AND business_id = %L',
    p_table, p_id, v_biz_id
  );

  RETURN jsonb_build_object('success', true);
END;
$$;

REVOKE ALL ON FUNCTION public.restore_record(text, uuid) FROM anon, public;
GRANT EXECUTE ON FUNCTION public.restore_record(text, uuid) TO authenticated;
