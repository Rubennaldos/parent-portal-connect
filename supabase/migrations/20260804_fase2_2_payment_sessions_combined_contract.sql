-- ============================================================================
-- FASE 2.2 — Columnas para cobro combinado multi-hijo en payment_sessions
-- Fecha: 2026-08-04
--
-- Qué hace:
--   · Añade student_ids[] y combined_contract (JSONB) a payment_sessions
--   · Añade comentarios explicativos
--   · Mantiene student_id (NOT NULL) para compatibilidad con flujo single-alumno
--
-- Qué NO hace:
--   · No cambia cálculos de monto en Edge Function
--   · No re-habilita cobro multi-hijo en UI
--   · No toca webhook ni HMAC
--
-- Riesgo: bajo (solo añade columnas opcionales).
-- ============================================================================

BEGIN;

ALTER TABLE public.payment_sessions
  ADD COLUMN IF NOT EXISTS student_ids UUID[] NOT NULL DEFAULT '{}',
  ADD COLUMN IF NOT EXISTS combined_contract JSONB;

-- Constraint: si hay combined_contract, debe tener al menos 2 student_ids
ALTER TABLE public.payment_sessions
  ADD CONSTRAINT ck_payment_sessions_combined_contract_shape
  CHECK (
    combined_contract IS NULL
    OR (
      cardinality(student_ids) >= 2
      AND combined_contract ? 'items'
      AND combined_contract ? 'parentId'
      AND combined_contract ? 'schoolId'
    )
  );

COMMENT ON COLUMN public.payment_sessions.student_ids IS
  'FASE 2.2 — Todos los alumnos incluidos en un cobro combinado. '
  'En flujo single-alumno queda vacío o igual a ARRAY[student_id].';

COMMENT ON COLUMN public.payment_sessions.combined_contract IS
  'FASE 2.2 — Contrato JSONB del pago combinado (items, excedente, requestType). '
  'Se valida con validateCombinedPaymentContract en el servicio.';

-- Índice para consultar sesiones combinadas por alumno
CREATE INDEX IF NOT EXISTS idx_payment_sessions_student_ids_gin
  ON public.payment_sessions USING GIN (student_ids);

COMMIT;

SELECT '20260804_fase2_2_payment_sessions_combined_contract OK' AS resultado;
