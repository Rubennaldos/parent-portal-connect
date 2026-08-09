/**
 * Orquestación del RPC ensure_lunch_debt_transactions_for_payment.
 * La autoridad (precio, ownership, idempotencia) vive en PostgreSQL.
 * Este módulo solo transporta IDs y propaga errores tipados.
 */
import { supabase } from '@/lib/supabase';

export type EnsureLunchDebtResult = {
  success: boolean;
  transaction_ids: string[];
  materialized_count: number;
  existing_count: number;
};

function isUuid(value: string): boolean {
  return /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(
    value,
  );
}

/** Extrae UUID de lunch_order desde id sintético lunch_<uuid> o UUID puro. */
export function resolveLunchOrderId(rawId: string | null | undefined): string | null {
  if (!rawId) return null;
  if (rawId.startsWith('lunch_')) {
    const maybe = rawId.slice('lunch_'.length);
    return isUuid(maybe) ? maybe : null;
  }
  return isUuid(rawId) ? rawId : null;
}

export function isSyntheticLunchDebtId(rawId: string | null | undefined): boolean {
  return Boolean(rawId?.startsWith('lunch_'));
}

/**
 * FASE 2.1 — Materializa deudas de varios alumnos en una sola pasada.
 * Agrupa los lunch_order_ids por alumno y llama al RPC una vez por cada student_id.
 * Autoridad de precio/ownership/idempotencia sigue en PostgreSQL.
 *
 * No re-habilita el cobro multi-hijo en la UI; solo deja listo el contrato técnico.
 */
export async function ensureRealDebtTransactionIdsByStudent(params: {
  parentId: string;
  paidTransactionIds?: string[] | null;
  items: { studentId: string; lunchOrderIds: string[] }[];
}): Promise<string[]> {
  const existingTxIds = (params.paidTransactionIds ?? []).filter(
    (id) => id && isUuid(id) && !id.startsWith('lunch_') && !id.startsWith('kiosk_balance_'),
  );

  const materializedTxIds: string[] = [];

  for (const item of params.items) {
    if (!item.studentId || !isUuid(item.studentId)) continue;

    const lunchIds = (item.lunchOrderIds ?? [])
      .map((id) => resolveLunchOrderId(id))
      .filter((id): id is string => Boolean(id));

    if (lunchIds.length === 0) continue;

    const { data, error } = await supabase.rpc('ensure_lunch_debt_transactions_for_payment', {
      p_student_id: item.studentId,
      p_lunch_order_ids: lunchIds,
      p_parent_id: params.parentId,
    });

    if (error) {
      throw new Error(error.message || 'No se pudieron preparar las deudas de almuerzo.');
    }

    const payload = data as EnsureLunchDebtResult | null;
    const fromDb = (payload?.transaction_ids ?? []).filter((id) => isUuid(id));
    materializedTxIds.push(...fromDb);
  }

  // Unión estable: tickets ya reales + materializados (sin duplicar)
  const merged = new Set<string>([...existingTxIds, ...materializedTxIds]);
  return Array.from(merged);
}

/**
 * Versión single-alumno (compatibilidad con llamadas actuales).
 * Delega en ensureRealDebtTransactionIdsByStudent.
 */
export async function ensureRealDebtTransactionIds(params: {
  studentId: string;
  parentId: string;
  paidTransactionIds?: string[] | null;
  lunchOrderIds?: string[] | null;
}): Promise<string[]> {
  return ensureRealDebtTransactionIdsByStudent({
    parentId: params.parentId,
    paidTransactionIds: params.paidTransactionIds,
    items: [
      {
        studentId: params.studentId,
        lunchOrderIds: params.lunchOrderIds ?? [],
      },
    ],
  });
}
