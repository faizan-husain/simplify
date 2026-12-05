-- ============================================================================
-- Migration 64: Vendor AP Restore Safeguard & Edge-Case Hardening
-- ----------------------------------------------------------------------------
-- Prevents phantom payment mismatch if a soft-deleted AP payment
-- (BILL_PAYMENT / ADVANCE or any payment with vendor_payment_allocations)
-- were restored via Recently Deleted without its reversed bill allocations.
-- Legacy unallocated DIRECT_PAYMENT rows remain restorable as before.
-- ============================================================================

CREATE OR REPLACE FUNCTION public.list_recently_deleted()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_biz_id uuid;
  v_role text;
  v_result jsonb := '[]'::jsonb;
BEGIN
  v_biz_id := (SELECT app.current_business_id());
  v_role := (SELECT app.current_role());

  IF v_biz_id IS NULL OR v_role <> 'OWNER' THEN
    RAISE EXCEPTION 'UNAUTHORIZED' USING ERRCODE = 'P0001';
  END IF;

  SELECT jsonb_agg(item) INTO v_result FROM (
    SELECT 'customers' AS table_name, id, name AS label, 'Customer' AS type_label, deleted_at
    FROM public.customers
    WHERE business_id = v_biz_id AND deleted_at IS NOT NULL
    UNION ALL
    SELECT 'services' AS table_name, id, name AS label, 'Service' AS type_label, deleted_at
    FROM public.services
    WHERE business_id = v_biz_id AND deleted_at IS NOT NULL
    UNION ALL
    SELECT 'vendors' AS table_name, id, name AS label, 'Vendor' AS type_label, deleted_at
    FROM public.vendors
    WHERE business_id = v_biz_id AND deleted_at IS NOT NULL
    UNION ALL
    SELECT 'payments' AS table_name, id, COALESCE(description, 'Vendor Payment - ₹' || amount) AS label, 'Payment' AS type_label, deleted_at
    FROM public.payments p
    WHERE p.business_id = v_biz_id
      AND p.deleted_at IS NOT NULL
      AND p.payment_kind = 'DIRECT_PAYMENT'
      AND NOT EXISTS (
        SELECT 1 FROM public.vendor_payment_allocations vpa
        WHERE vpa.payment_id = p.id
      )
    UNION ALL
    SELECT 'expenses' AS table_name, id, COALESCE(description, 'Expense - ₹' || amount) AS label, 'Expense' AS type_label, deleted_at
    FROM public.expenses
    WHERE business_id = v_biz_id AND deleted_at IS NOT NULL
    UNION ALL
    SELECT 'loans' AS table_name, id, 'Loan from ' || lender_name || ' (₹' || amount || ')' AS label, 'Loan' AS type_label, deleted_at
    FROM public.loans
    WHERE business_id = v_biz_id AND deleted_at IS NOT NULL
    ORDER BY deleted_at DESC
  ) item;

  RETURN COALESCE(v_result, '[]'::jsonb);
END;
$$;

REVOKE ALL ON FUNCTION public.list_recently_deleted() FROM anon, public;
GRANT EXECUTE ON FUNCTION public.list_recently_deleted() TO authenticated;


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

  EXECUTE format(
    'UPDATE public.%I SET deleted_at = NULL, deleted_by = NULL WHERE id = %L AND business_id = %L',
    p_table, p_id, v_biz_id
  );

  RETURN jsonb_build_object('success', true);
END;
$$;

REVOKE ALL ON FUNCTION public.restore_record(text, uuid) FROM anon, public;
GRANT EXECUTE ON FUNCTION public.restore_record(text, uuid) TO authenticated;
