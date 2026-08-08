-- ============================================================================
-- FASE 1.1 — Candado anti-duplicado para ventas OFFLINE (solo estructura)
-- Fecha: 2026-08-08
-- Plan: docs/PLAN-VENTAS-OFFLINE.md
-- ============================================================================
--
-- PROBLEMA (hecho real):
--   Al subir la cola offline, una venta pudo registrarse dos veces
--   (tickets TSGM-08814 y TSGM-08815). No había candado de servidor
--   para el offline_id generado en el equipo de la cajera.
--
-- DECISIÓN DE DISEÑO (sin fideo, sin segundo cerebro):
--   1) UN solo candado POS = tabla existente pos_idempotency_keys.
--   2) NO se crea tabla paralela.
--   3) NO se usa metadata JSON como candado (frágil y opaco).
--   4) NO se modifica complete_pos_sale_v2 (ventas online intactas).
--   5) NO se toca Izipay / webhooks / pasarela.
--   6) NO se cablea aún syncOfflineTransactions (eso es FASE 1.2).
--
-- CONTRATO DE CLAVE OFFLINE:
--   idempotency_key = 'offline:' || lower(trim(offline_id_uuid))
--   source          = 'offline'
--
-- PATRÓN DE CLAIM (igual que venta online endurecida):
--   INSERT ... ON CONFLICT DO NOTHING
--   → claimed=true  → primera vez, se puede continuar la venta
--   → claimed=false → ya existe, NO se debe volver a cobrar
--
-- QUÉ ENTREGA ESTA FASE:
--   - Columna source (auditoría online/offline)
--   - Índice único GLOBAL para claves offline (muralla)
--   - RPC claim_pos_offline_sale_key  (guardar / detectar)
--   - RPC bind_pos_offline_sale_key   (atar al transaction_id real)
--
-- QUÉ NO ENTREGA (FASE 1.2):
--   - Rechazo integrado en la subida de la cola del POS
-- ============================================================================


-- ── 1) Extensión del candado existente ─────────────────────────────────────

ALTER TABLE public.pos_idempotency_keys
  ADD COLUMN IF NOT EXISTS source text NOT NULL DEFAULT 'online';

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM pg_constraint
    WHERE conname = 'pos_idempotency_keys_source_check'
      AND conrelid = 'public.pos_idempotency_keys'::regclass
  ) THEN
    ALTER TABLE public.pos_idempotency_keys
      ADD CONSTRAINT pos_idempotency_keys_source_check
      CHECK (source IN ('online', 'offline'));
  END IF;
END $$;

COMMENT ON TABLE public.pos_idempotency_keys IS
  'Candado único de idempotencia POS. '
  'Online: complete_pos_sale_v2. '
  'Offline: claim_pos_offline_sale_key con clave offline:{uuid}.';

COMMENT ON COLUMN public.pos_idempotency_keys.source IS
  'Origen de la clave: online (RPC de venta) u offline (cola POS).';

COMMENT ON COLUMN public.pos_idempotency_keys.idempotency_key IS
  'Clave de negocio. Offline DEBE usar prefijo offline: + UUID del cliente.';


-- ── 2) Muralla: el mismo offline_id no puede existir dos veces (global) ────
-- El UNIQUE (school_id, idempotency_key) ya existe.
-- Este índice parcial evita el agujero: mismo offline_id con school_id distinto.

CREATE UNIQUE INDEX IF NOT EXISTS uq_pos_idempotency_offline_key_global
  ON public.pos_idempotency_keys (idempotency_key)
  WHERE source = 'offline';

CREATE INDEX IF NOT EXISTS idx_pos_idempotency_source_created
  ON public.pos_idempotency_keys (source, created_at DESC);


-- ── 3) Helper interno: normalizar clave offline ────────────────────────────

CREATE OR REPLACE FUNCTION public.fn_pos_offline_idempotency_key(p_offline_id text)
RETURNS text
LANGUAGE plpgsql
IMMUTABLE
STRICT
AS $$
DECLARE
  v_raw text;
BEGIN
  v_raw := lower(btrim(p_offline_id));

  IF v_raw = '' THEN
    RAISE EXCEPTION 'OFFLINE_SALE_ID_REQUIRED: offline_id es obligatorio';
  END IF;

  -- Sin optimismo: debe ser UUID real (el POS genera crypto.randomUUID()).
  BEGIN
    PERFORM v_raw::uuid;
  EXCEPTION
    WHEN invalid_text_representation THEN
      RAISE EXCEPTION 'OFFLINE_SALE_ID_INVALID: offline_id debe ser UUID. Valor: %', p_offline_id;
  END;

  RETURN 'offline:' || v_raw;
END;
$$;

COMMENT ON FUNCTION public.fn_pos_offline_idempotency_key(text) IS
  'Normaliza offline_id (UUID) a clave canónica offline:{uuid}.';


-- ── 4) CLAIM: guardar el ID offline (primera vez) o detectar duplicado ─────

CREATE OR REPLACE FUNCTION public.claim_pos_offline_sale_key(
  p_school_id  uuid,
  p_offline_id text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor_id   uuid := auth.uid();
  v_actor_role text;
  v_key        text;
  v_rows       integer;
  v_tx_id      uuid;
  v_created_at timestamptz;
BEGIN
  IF v_actor_id IS NULL THEN
    RAISE EXCEPTION 'UNAUTHORIZED: Usuario no autenticado.';
  END IF;

  SELECT role INTO v_actor_role
  FROM profiles
  WHERE id = v_actor_id;

  IF v_actor_role IS NULL OR v_actor_role NOT IN (
    'admin_general', 'superadmin', 'gestor_unidad', 'cajero', 'operador_caja'
  ) THEN
    RAISE EXCEPTION 'UNAUTHORIZED: Rol % no autorizado para reclamar venta offline.', v_actor_role;
  END IF;

  IF p_school_id IS NULL THEN
    RAISE EXCEPTION 'OFFLINE_SALE_SCHOOL_REQUIRED: school_id es obligatorio para venta offline.';
  END IF;

  v_key := public.fn_pos_offline_idempotency_key(p_offline_id);

  -- Claim atómico (mismo patrón que venta online endurecida).
  INSERT INTO public.pos_idempotency_keys (
    school_id,
    idempotency_key,
    transaction_id,
    source
  )
  VALUES (
    p_school_id,
    v_key,
    NULL,
    'offline'
  )
  ON CONFLICT DO NOTHING;

  GET DIAGNOSTICS v_rows = ROW_COUNT;

  IF v_rows = 0 THEN
    SELECT transaction_id, created_at
    INTO   v_tx_id, v_created_at
    FROM   public.pos_idempotency_keys
    WHERE  idempotency_key = v_key
      AND  source = 'offline';

    RETURN jsonb_build_object(
      'ok',              true,
      'claimed',         false,
      'already_exists',  true,
      'idempotency_key', v_key,
      'transaction_id',  v_tx_id,
      'claimed_at',      v_created_at
    );
  END IF;

  RETURN jsonb_build_object(
    'ok',              true,
    'claimed',         true,
    'already_exists',  false,
    'idempotency_key', v_key,
    'transaction_id',  NULL
  );
END;
$$;

COMMENT ON FUNCTION public.claim_pos_offline_sale_key(uuid, text) IS
  'FASE 1.1 — Reclama el candado de una venta offline. '
  'Primera vez: claimed=true. Reintento: already_exists=true (no cobrar de nuevo).';


-- ── 5) BIND: atar el transaction_id real cuando la venta ya se creó ────────

CREATE OR REPLACE FUNCTION public.bind_pos_offline_sale_key(
  p_school_id      uuid,
  p_offline_id     text,
  p_transaction_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor_id   uuid := auth.uid();
  v_actor_role text;
  v_key        text;
  v_updated    integer;
  v_existing   uuid;
BEGIN
  IF v_actor_id IS NULL THEN
    RAISE EXCEPTION 'UNAUTHORIZED: Usuario no autenticado.';
  END IF;

  SELECT role INTO v_actor_role
  FROM profiles
  WHERE id = v_actor_id;

  IF v_actor_role IS NULL OR v_actor_role NOT IN (
    'admin_general', 'superadmin', 'gestor_unidad', 'cajero', 'operador_caja'
  ) THEN
    RAISE EXCEPTION 'UNAUTHORIZED: Rol % no autorizado para atar venta offline.', v_actor_role;
  END IF;

  IF p_school_id IS NULL THEN
    RAISE EXCEPTION 'OFFLINE_SALE_SCHOOL_REQUIRED: school_id es obligatorio.';
  END IF;

  IF p_transaction_id IS NULL THEN
    RAISE EXCEPTION 'OFFLINE_SALE_TX_REQUIRED: transaction_id es obligatorio para bind.';
  END IF;

  v_key := public.fn_pos_offline_idempotency_key(p_offline_id);

  -- Solo completa si todavía está NULL (idempotente si ya está atado al mismo tx).
  UPDATE public.pos_idempotency_keys
  SET    transaction_id = p_transaction_id
  WHERE  school_id = p_school_id
    AND  idempotency_key = v_key
    AND  source = 'offline'
    AND  (transaction_id IS NULL OR transaction_id = p_transaction_id);

  GET DIAGNOSTICS v_updated = ROW_COUNT;

  IF v_updated = 0 THEN
    SELECT transaction_id INTO v_existing
    FROM   public.pos_idempotency_keys
    WHERE  idempotency_key = v_key
      AND  source = 'offline';

    IF v_existing IS NULL THEN
      RAISE EXCEPTION
        'OFFLINE_SALE_KEY_NOT_CLAIMED: Debe reclamar (claim) antes de atar. key=%', v_key;
    END IF;

    IF v_existing IS DISTINCT FROM p_transaction_id THEN
      RAISE EXCEPTION
        'OFFLINE_SALE_KEY_BOUND_OTHER: La clave offline ya está atada a otra transacción (%).',
        v_existing;
    END IF;
  END IF;

  RETURN jsonb_build_object(
    'ok',              true,
    'idempotency_key', v_key,
    'transaction_id',  p_transaction_id
  );
END;
$$;

COMMENT ON FUNCTION public.bind_pos_offline_sale_key(uuid, text, uuid) IS
  'FASE 1.1 — Ata el offline_id ya reclamado al transaction_id real. Idempotente.';


-- ── 6) Permisos ────────────────────────────────────────────────────────────

REVOKE ALL ON FUNCTION public.fn_pos_offline_idempotency_key(text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.claim_pos_offline_sale_key(uuid, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.bind_pos_offline_sale_key(uuid, text, uuid) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION public.fn_pos_offline_idempotency_key(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.claim_pos_offline_sale_key(uuid, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.bind_pos_offline_sale_key(uuid, text, uuid) TO authenticated;


SELECT '✅ FASE 1.1 — Candado offline listo en pos_idempotency_keys (sin cablear sync aún)' AS status;
