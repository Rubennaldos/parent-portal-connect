-- ============================================================================
-- FASE 1.2 — Servidor rechaza venta offline duplicada (candado cableado)
-- Fecha: 2026-08-08
-- Plan: docs/PLAN-VENTAS-OFFLINE.md
-- Depende de: 20260808_fase1_1_offline_sale_idempotency_lock.sql
-- ============================================================================
--
-- PROBLEMA:
--   La cola offline hacía varios INSERT sueltos. Si se reintentaba, no había
--   rechazo atómico → podían nacer dos tickets (caso 08814 / 08815).
--
-- SOLUCIÓN (sin fideo, sin optimismo):
--   UN solo RPC SECURITY DEFINER: claim + persistencia en LA MISMA transacción.
--   - Primera subida: reclama clave offline:{uuid}, inserta venta, ata tx.
--   - Segunda subida: UNIQUE conflict → idempotent_hit, CERO inserts nuevos.
--   Si algo falla a mitad → ROLLBACK (también el claim). Sin huérfanos.
--
-- QUÉ NO HACE ESTA FASE (queda para FASE 3):
--   - No reemplaza el camino por complete_pos_sale_v2 (stock/kardex/topes).
--   - No recalcula precios de catálogo (mantiene contrato actual de la cola).
--   - No pone mutex de una sola corrida en el frontend (FASE 2).
--
-- NO TOCA: Izipay, webhooks, complete_pos_sale_v2, fn_sync_student_balance.
-- ============================================================================


CREATE OR REPLACE FUNCTION public.apply_offline_queued_sale(
  p_school_id  uuid,
  p_offline_id text,
  p_payload    jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor_id     uuid := auth.uid();
  v_actor_role   text;
  v_key          text;
  v_idem_rows    integer;
  v_existing_tx  uuid;
  v_existing_at  timestamptz;

  v_client_mode  text;
  v_cashier_id   uuid;
  v_student_id   uuid;
  v_teacher_id   uuid;
  v_total        numeric;
  v_cart         jsonb;
  v_pay_method   text;
  v_pay_details  jsonb;
  v_doc_type     text;
  v_offline_at   timestamptz;
  v_temp_ticket  text;

  v_ticket_code  text;
  v_balance      numeric;
  v_use_balance  boolean := false;
  v_balance_after numeric := 0;
  v_payment_status text;
  v_description  text;
  v_is_taxable   boolean;
  v_billing_status text;

  v_cart_sum     numeric;
  v_transaction_id uuid;
  v_line         jsonb;
  v_product_id   uuid;
BEGIN
  -- ── 0. Autorización ──────────────────────────────────────────────────────
  IF v_actor_id IS NULL THEN
    RAISE EXCEPTION 'UNAUTHORIZED: Usuario no autenticado.';
  END IF;

  SELECT role INTO v_actor_role
  FROM profiles
  WHERE id = v_actor_id;

  IF v_actor_role IS NULL OR v_actor_role NOT IN (
    'admin_general', 'superadmin', 'gestor_unidad', 'cajero', 'operador_caja'
  ) THEN
    RAISE EXCEPTION 'UNAUTHORIZED: Rol % no autorizado para sincronizar venta offline.', v_actor_role;
  END IF;

  IF p_school_id IS NULL THEN
    RAISE EXCEPTION 'OFFLINE_SALE_SCHOOL_REQUIRED: school_id es obligatorio.';
  END IF;

  IF p_payload IS NULL OR jsonb_typeof(p_payload) <> 'object' THEN
    RAISE EXCEPTION 'OFFLINE_SALE_PAYLOAD_INVALID: p_payload debe ser un objeto JSON.';
  END IF;

  v_key := public.fn_pos_offline_idempotency_key(p_offline_id);

  -- ── 1. CLAIM atómico (muralla anti-duplicado) ─────────────────────────────
  INSERT INTO public.pos_idempotency_keys (
    school_id, idempotency_key, transaction_id, source
  )
  VALUES (
    p_school_id, v_key, NULL, 'offline'
  )
  ON CONFLICT DO NOTHING;

  GET DIAGNOSTICS v_idem_rows = ROW_COUNT;

  IF v_idem_rows = 0 THEN
    SELECT transaction_id, created_at
    INTO   v_existing_tx, v_existing_at
    FROM   public.pos_idempotency_keys
    WHERE  idempotency_key = v_key
      AND  source = 'offline';

    -- Segunda (o N) subida: rechazar crear otra venta.
    RETURN jsonb_build_object(
      'ok',              true,
      'idempotent_hit',  true,
      'duplicate_rejected', true,
      'idempotency_key', v_key,
      'transaction_id',  v_existing_tx,
      'claimed_at',      v_existing_at,
      'message',         'Venta offline ya registrada. No se duplica.'
    );
  END IF;

  -- ── 2. Validar payload (fail-fast, sin optimismo) ─────────────────────────
  v_client_mode := COALESCE(NULLIF(btrim(p_payload->>'client_mode'), ''), 'generic');
  IF v_client_mode NOT IN ('student', 'teacher', 'generic') THEN
    RAISE EXCEPTION 'OFFLINE_SALE_CLIENT_MODE_INVALID: %', v_client_mode;
  END IF;

  BEGIN
    v_cashier_id := NULLIF(p_payload->>'cashier_id', '')::uuid;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'OFFLINE_SALE_CASHIER_INVALID: cashier_id inválido';
  END;

  IF v_cashier_id IS NULL THEN
    RAISE EXCEPTION 'OFFLINE_SALE_CASHIER_REQUIRED: cashier_id es obligatorio.';
  END IF;

  IF v_cashier_id IS DISTINCT FROM v_actor_id
     AND v_actor_role NOT IN ('admin_general', 'superadmin') THEN
    RAISE EXCEPTION 'UNAUTHORIZED: Solo el cajero dueño (o admin) puede sincronizar esta venta.';
  END IF;

  BEGIN
    v_student_id := NULLIF(p_payload->>'student_id', '')::uuid;
    v_teacher_id := NULLIF(p_payload->>'teacher_id', '')::uuid;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'OFFLINE_SALE_PARTY_INVALID: student_id/teacher_id inválido';
  END;

  v_total := COALESCE((p_payload->>'total')::numeric, 0);
  IF v_total <= 0 THEN
    RAISE EXCEPTION 'OFFLINE_SALE_TOTAL_INVALID: total debe ser > 0. Valor: %', v_total;
  END IF;

  v_cart := COALESCE(p_payload->'cart', '[]'::jsonb);
  IF jsonb_typeof(v_cart) <> 'array' OR jsonb_array_length(v_cart) = 0 THEN
    RAISE EXCEPTION 'OFFLINE_SALE_CART_EMPTY: el carrito offline está vacío.';
  END IF;

  SELECT COALESCE(SUM(COALESCE((item->>'subtotal')::numeric, 0)), 0)
  INTO   v_cart_sum
  FROM   jsonb_array_elements(v_cart) AS item;

  IF abs(v_cart_sum - v_total) > 0.01 THEN
    RAISE EXCEPTION
      'OFFLINE_SALE_TOTAL_MISMATCH: total (%) no cuadra con suma de líneas (%).',
      v_total, v_cart_sum;
  END IF;

  v_pay_method  := NULLIF(btrim(COALESCE(p_payload->>'payment_method', '')), '');
  v_pay_details := COALESCE(p_payload->'payment_details', '{}'::jsonb);
  v_doc_type    := COALESCE(NULLIF(btrim(p_payload->>'document_type'), ''), 'ticket');
  v_temp_ticket := NULLIF(btrim(COALESCE(p_payload->>'temp_ticket_code', '')), '');

  BEGIN
    v_offline_at := COALESCE(
      NULLIF(p_payload->>'created_at', '')::timestamptz,
      timezone('America/Lima', now())
    );
  EXCEPTION WHEN others THEN
    v_offline_at := timezone('America/Lima', now());
  END;

  -- ── 3. Ticket real (reloj/serie de servidor) ──────────────────────────────
  BEGIN
    v_ticket_code := get_next_ticket_number(v_cashier_id);
  EXCEPTION WHEN others THEN
    v_ticket_code := COALESCE(v_temp_ticket, 'OFF-' || replace(v_key, 'offline:', ''));
  END;

  -- ── 4. Saldo alumno (lectura fresca en BD; no confiar en snapshot offline) ─
  IF v_client_mode = 'student' THEN
    IF v_student_id IS NULL THEN
      RAISE EXCEPTION 'OFFLINE_SALE_STUDENT_REQUIRED: student_id obligatorio en modo student.';
    END IF;

    SELECT s.balance
    INTO   v_balance
    FROM   students s
    WHERE  s.id = v_student_id
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'STUDENT_NOT_FOUND: Alumno no encontrado (id: %)', v_student_id;
    END IF;

    v_balance := COALESCE(v_balance, 0);
    v_use_balance := v_balance >= v_total;
    v_balance_after := CASE WHEN v_use_balance THEN v_balance - v_total ELSE v_balance END;
    v_payment_status := CASE WHEN v_use_balance THEN 'paid' ELSE 'pending' END;
    v_pay_method := CASE WHEN v_use_balance THEN 'saldo' ELSE NULL END;
    v_description := CASE
      WHEN v_use_balance THEN
        format('Compra POS (Saldo) - S/ %s [OFFLINE]', to_char(v_total, 'FM999999990.00'))
      ELSE
        format('Compra POS (Deuda) - S/ %s [OFFLINE]', to_char(v_total, 'FM999999990.00'))
    END;

  ELSIF v_client_mode = 'teacher' THEN
    IF v_teacher_id IS NULL THEN
      RAISE EXCEPTION 'OFFLINE_SALE_TEACHER_REQUIRED: teacher_id obligatorio en modo teacher.';
    END IF;
    v_balance_after := 0;
    v_payment_status := 'pending';
    v_pay_method := NULL;
    v_description := format(
      'Compra Profesor - S/ %s [OFFLINE]',
      to_char(v_total, 'FM999999990.00')
    );

  ELSE
    v_balance_after := 0;
    v_payment_status := 'paid';
    v_pay_method := COALESCE(v_pay_method, 'efectivo');
    v_description := format(
      'Venta Genérica POS - S/ %s [OFFLINE]',
      to_char(v_total, 'FM999999990.00')
    );
  END IF;

  -- Flags de facturación (mismo contrato que billingUtils.calcBillingFlags)
  IF v_doc_type IN ('boleta', 'factura') THEN
    v_is_taxable := true;
    v_billing_status := 'pending';
  ELSIF v_pay_method IS NULL
        OR v_pay_method IN ('efectivo', 'cash', 'saldo', 'pagar_luego', 'adjustment') THEN
    v_is_taxable := false;
    v_billing_status := 'excluded';
  ELSE
    v_is_taxable := true;
    v_billing_status := 'pending';
  END IF;

  -- ── 5. INSERT transaction ────────────────────────────────────────────────
  INSERT INTO public.transactions (
    type,
    amount,
    created_by,
    ticket_code,
    school_id,
    student_id,
    teacher_id,
    balance_after,
    payment_status,
    payment_method,
    description,
    is_taxable,
    billing_status,
    metadata
  )
  VALUES (
    'purchase',
    -v_total,
    v_cashier_id,
    v_ticket_code,
    p_school_id,
    CASE WHEN v_client_mode = 'student' THEN v_student_id ELSE NULL END,
    CASE WHEN v_client_mode = 'teacher' THEN v_teacher_id ELSE NULL END,
    v_balance_after,
    v_payment_status,
    v_pay_method,
    v_description,
    v_is_taxable,
    v_billing_status,
    COALESCE(v_pay_details, '{}'::jsonb) || jsonb_build_object(
      'source', 'pos',
      'synced_from_offline', true,
      'offline_id', lower(btrim(p_offline_id)),
      'offline_created_at', v_offline_at,
      'idempotency_key', v_key
    )
  )
  RETURNING id INTO v_transaction_id;

  -- ── 6. INSERT items ──────────────────────────────────────────────────────
  FOR v_line IN SELECT value FROM jsonb_array_elements(v_cart) AS value
  LOOP
    v_product_id := NULL;
    BEGIN
      IF (v_line->>'product_id') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
        v_product_id := (v_line->>'product_id')::uuid;
      END IF;
    EXCEPTION WHEN others THEN
      v_product_id := NULL;
    END;

    INSERT INTO public.transaction_items (
      transaction_id,
      product_id,
      product_name,
      quantity,
      unit_price,
      subtotal
    )
    VALUES (
      v_transaction_id,
      v_product_id,
      COALESCE(v_line->>'product_name', 'Producto'),
      COALESCE((v_line->>'quantity')::numeric, 1),
      COALESCE((v_line->>'unit_price')::numeric, 0),
      COALESCE((v_line->>'subtotal')::numeric, 0)
    );
  END LOOP;

  -- ── 7. INSERT sales ──────────────────────────────────────────────────────
  INSERT INTO public.sales (
    transaction_id,
    student_id,
    school_id,
    cashier_id,
    total,
    subtotal,
    discount,
    payment_method,
    items
  )
  VALUES (
    v_transaction_id,
    CASE WHEN v_client_mode = 'student' THEN v_student_id ELSE NULL END,
    p_school_id,
    v_cashier_id,
    v_total,
    v_total,
    0,
    COALESCE(v_pay_method, 'efectivo'),
    v_cart
  );

  -- ── 8. Saldo (mismo contrato que la cola previa; el cerebro contable sigue
  --         siendo el trigger de transactions / fn_sync_student_balance) ─────
  IF v_client_mode = 'student' AND v_student_id IS NOT NULL AND v_use_balance THEN
    PERFORM public.adjust_student_balance(v_student_id, -v_total);
  END IF;

  -- ── 9. BIND: atar candado al transaction_id real ─────────────────────────
  UPDATE public.pos_idempotency_keys
  SET    transaction_id = v_transaction_id
  WHERE  school_id = p_school_id
    AND  idempotency_key = v_key
    AND  source = 'offline';

  RETURN jsonb_build_object(
    'ok',              true,
    'idempotent_hit',  false,
    'duplicate_rejected', false,
    'idempotency_key', v_key,
    'transaction_id',  v_transaction_id,
    'ticket_code',     v_ticket_code,
    'total',           v_total,
    'payment_status',  v_payment_status,
    'payment_method',  v_pay_method
  );
END;
$$;


COMMENT ON FUNCTION public.apply_offline_queued_sale(uuid, text, jsonb) IS
  'FASE 1.2 — Aplica UNA venta de la cola offline con candado anti-duplicado. '
  'Reintento con el mismo offline_id → idempotent_hit sin crear otra venta.';

REVOKE ALL ON FUNCTION public.apply_offline_queued_sale(uuid, text, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.apply_offline_queued_sale(uuid, text, jsonb) TO authenticated;


SELECT '✅ FASE 1.2 — apply_offline_queued_sale listo (rechazo atómico de duplicados)' AS status;
