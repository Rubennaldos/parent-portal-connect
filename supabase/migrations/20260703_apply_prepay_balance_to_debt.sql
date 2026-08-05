-- ============================================================================
-- 2026-07-03 — RPC apply_prepay_balance_to_pending_debt
--
-- Aplica el prepago REC (students.balance vía SSOT) a deudas pendientes.
-- Patrón alineado con fn_auto_apply_balance_to_pending_purchases + Regla #10.
--
-- DIFERENCIAS vs apply_wallet_to_debt (INCORRECTA):
--   ✅ NUNCA hace UPDATE directo a students.balance
--   ✅ Usa fn_get_student_spendable_prepay + fn_sync_student_balance
--   ✅ payment_method = 'saldo' (consistente con auto-apply post-voucher)
--   ✅ billing_status = 'excluded' (el prepago ya se boleteó al recargarse;
--      evita doble emisión SUNAT — mismo criterio que pay_debt_with_wallet_only)
--   ✅ NO toca wallet_balance / wallet_transactions
--   ✅ Solo tickets completos (sin parciales — evita estados ambiguos)
--   ✅ Auth: padre solo puede operar sus hijos (auth.uid)
-- ============================================================================

CREATE OR REPLACE FUNCTION public.apply_prepay_balance_to_pending_debt(
  p_student_id      uuid,
  p_debt_tx_ids     uuid[] DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_caller_id       uuid;
  v_student         record;
  v_available       numeric;
  v_tx              record;
  v_debt_net        numeric;
  v_partial_paid    numeric;
  v_settled_count   int := 0;
  v_settled_ids     uuid[] := '{}';
  v_total_applied   numeric := 0;
  v_settlement_ref  text;
  v_lunch_order_ids uuid[] := '{}';
BEGIN
  v_caller_id := auth.uid();
  IF v_caller_id IS NULL THEN
    RAISE EXCEPTION 'UNAUTHORIZED: Usuario no autenticado';
  END IF;

  SELECT s.*
    INTO v_student
  FROM public.students s
  WHERE s.id        = p_student_id
    AND s.parent_id = v_caller_id
    AND s.is_active = true
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'FORBIDDEN: El alumno no pertenece a este padre';
  END IF;

  IF p_debt_tx_ids IS NOT NULL AND cardinality(p_debt_tx_ids) > 0 THEN
    IF EXISTS (
      SELECT 1
      FROM public.transactions t
      WHERE t.id = ANY(p_debt_tx_ids)
        AND (
          t.student_id <> p_student_id
          OR t.type <> 'purchase'
          OR COALESCE(t.is_deleted, false)
          OR t.payment_status NOT IN ('pending', 'partial')
        )
    ) THEN
      RAISE EXCEPTION
        'INVALID_DEBTS: Algunas transacciones no pertenecen al alumno o no están pendientes';
    END IF;

    PERFORM t.id
    FROM public.transactions t
    WHERE t.id = ANY(p_debt_tx_ids)
    FOR UPDATE;
  END IF;

  v_settlement_ref := 'PREPAY-'
    || TO_CHAR(NOW() AT TIME ZONE 'America/Lima', 'YYYYMMDD')
    || '-' || UPPER(SUBSTRING(gen_random_uuid()::TEXT, 1, 6));

  FOR v_tx IN
    SELECT
      t.id,
      ABS(t.amount)::numeric(10,2) AS full_amount,
      t.payment_status,
      t.metadata->>'lunch_order_id' AS lunch_order_id,
      GREATEST(0, COALESCE((t.metadata->>'partial_paid_amount')::numeric, 0)) AS partial_paid
    FROM public.transactions t
    WHERE t.student_id = p_student_id
      AND t.type = 'purchase'
      AND NOT COALESCE(t.is_deleted, false)
      AND t.payment_status IN ('pending', 'partial')
      AND (
        p_debt_tx_ids IS NULL
        OR cardinality(p_debt_tx_ids) = 0
        OR t.id = ANY(p_debt_tx_ids)
      )
    ORDER BY t.created_at ASC
    FOR UPDATE
  LOOP
    v_available := public.fn_get_student_spendable_prepay(p_student_id);
    EXIT WHEN COALESCE(v_available, 0) <= 0.005;

    v_partial_paid := COALESCE(v_tx.partial_paid, 0);
    v_debt_net := GREATEST(0, v_tx.full_amount - v_partial_paid);
    IF v_debt_net <= 0.005 THEN
      CONTINUE;
    END IF;

    -- Solo salda tickets completos; si el prepago no alcanza, se detiene (sin parciales).
    IF v_available + 0.005 < v_debt_net THEN
      EXIT;
    END IF;

    UPDATE public.transactions t
    SET
      payment_status = 'paid',
      payment_method = 'saldo',
      -- El prepago ya fue boleteado al recargarse; no re-facturar.
      -- Blindaje SUNAT: si por alguna razón ya estuviera 'sent', se preserva intacto.
      billing_status = CASE WHEN t.billing_status = 'sent' THEN t.billing_status ELSE 'excluded' END,
      metadata       = COALESCE(t.metadata, '{}'::jsonb) || jsonb_build_object(
        'settled_with_prepay',     true,
        'settlement_ref',          v_settlement_ref,
        'settled_at',              NOW(),
        'settled_by',              v_caller_id,
        'prepay_amount_applied',   v_debt_net,
        'applied_via',             'apply_prepay_balance_to_pending_debt'
      )
    WHERE t.id = v_tx.id
      AND t.payment_status IN ('pending', 'partial');

    v_settled_count   := v_settled_count + 1;
    v_total_applied   := v_total_applied + v_debt_net;
    v_settled_ids     := v_settled_ids || v_tx.id;

    IF v_tx.lunch_order_id IS NOT NULL THEN
      v_lunch_order_ids := v_lunch_order_ids || v_tx.lunch_order_id::uuid;
    END IF;
  END LOOP;

  IF v_settled_count = 0 THEN
    RAISE EXCEPTION
      'NO_APPLY: Sin prepago suficiente para saldar deudas completas pendientes';
  END IF;

  -- Deuda vieja de almuerzo ya consumido: al saldarla se marca como entregado,
  -- igual que pay_debt_with_wallet_only (mismo escenario: pago tardío de un
  -- almuerzo ya servido, no un pedido nuevo pendiente de preparación).
  IF cardinality(v_lunch_order_ids) > 0 THEN
    UPDATE public.lunch_orders
    SET
      status       = 'delivered',
      delivered_at = COALESCE(delivered_at, now())
    WHERE id     = ANY(v_lunch_order_ids)
      AND status NOT IN ('delivered', 'cancelled');
  END IF;

  PERFORM public.fn_sync_student_balance(p_student_id);

  BEGIN
    INSERT INTO public.huella_digital_logs (
      usuario_id,
      accion,
      modulo,
      contexto,
      school_id,
      creado_at
    ) VALUES (
      v_caller_id,
      'APLICACION_PREPAY_A_DEUDA',
      'PORTAL_PADRES',
      jsonb_build_object(
        'student_id',      p_student_id,
        'settlement_ref',  v_settlement_ref,
        'settled_count',   v_settled_count,
        'settled_ids',     v_settled_ids,
        'amount_applied',  v_total_applied,
        'debt_tx_ids',     p_debt_tx_ids
      ),
      v_student.school_id,
      now()
    );
  EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'AUDIT_LOG_FAILED apply_prepay_balance_to_pending_debt: %', SQLERRM;
  END;

  RETURN jsonb_build_object(
    'success',           true,
    'student_id',        p_student_id,
    'settlement_ref',    v_settlement_ref,
    'settled_count',     v_settled_count,
    'settled_ids',       v_settled_ids,
    'amount_applied',    v_total_applied,
    'remaining_prepay',  public.fn_get_student_spendable_prepay(p_student_id)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.apply_prepay_balance_to_pending_debt(uuid, uuid[]) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.apply_prepay_balance_to_pending_debt(uuid, uuid[]) TO authenticated;

COMMENT ON FUNCTION public.apply_prepay_balance_to_pending_debt(uuid, uuid[]) IS
  'Aplica prepago REC (SSOT fn_calculate_student_prepay_net) a deudas pendientes del alumno. '
  'FIFO por created_at. Solo tickets completos. Nunca modifica wallet_balance. '
  'Padre autenticado: students.parent_id = auth.uid().';

SELECT 'apply_prepay_balance_to_pending_debt creado OK' AS resultado;
