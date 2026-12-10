-- Ensure every live operational, ledger, and directory table is published to
-- `supabase_realtime` with `REPLICA IDENTITY FULL` so filtered multi-device
-- Realtime subscriptions (`business_id=eq.<uuid>`) fire reliably for INSERT,
-- UPDATE, and DELETE across desktop and mobile clients.

DO $$
DECLARE
  v_table text;
  v_tables text[] := ARRAY[
    'businesses',
    'members',
    'customers',
    'services',
    'job_type_steps',
    'invoices',
    'invoice_items',
    'receipts',
    'receipt_allocations',
    'vendors',
    'vendor_bills',
    'vendor_bill_items',
    'payments',
    'vendor_payment_allocations',
    'expenses',
    'expense_categories',
    'loans',
    'loan_repayments',
    'money_transfers',
    'bank_accounts',
    'jobs',
    'job_steps',
    'commission_entries',
    'staff_payouts',
    'record_edit_logs'
  ];
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'supabase_realtime') THEN
    BEGIN
      CREATE PUBLICATION supabase_realtime;
    EXCEPTION WHEN OTHERS THEN
      NULL;
    END;
  END IF;

  FOREACH v_table IN ARRAY v_tables LOOP
    IF to_regclass(format('public.%I', v_table)) IS NOT NULL THEN
      BEGIN
        EXECUTE format('ALTER TABLE public.%I REPLICA IDENTITY FULL', v_table);
      EXCEPTION WHEN OTHERS THEN
        NULL;
      END;

      IF NOT EXISTS (
        SELECT 1
        FROM pg_publication_tables
        WHERE pubname = 'supabase_realtime'
          AND schemaname = 'public'
          AND tablename = v_table
      ) THEN
        BEGIN
          EXECUTE format('ALTER PUBLICATION supabase_realtime ADD TABLE public.%I', v_table);
        EXCEPTION WHEN OTHERS THEN
          NULL;
        END;
      END IF;
    END IF;
  END LOOP;
END $$;
