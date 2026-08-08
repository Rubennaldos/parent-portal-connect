/**
 * POS — Sync de cola offline (FASE 1.2)
 *
 * Una sola responsabilidad: llamar apply_offline_queued_sale y tipar el resultado.
 * No toca React, toasts ni IndexedDB (eso queda en offlineStorage / POS).
 *
 * Garantía de dinero:
 *  • El rechazo de duplicados vive en BD (pos_idempotency_keys + RPC atómico).
 *  • Reintento con el mismo offline_id → idempotent_hit, sin segunda venta.
 */

import { supabase } from '@/lib/supabase';
import type { OfflineTransaction } from '@/lib/offlineStorage';

export type OfflineApplyResult =
  | {
      status: 'applied';
      transactionId: string;
      ticketCode: string;
      total: number;
    }
  | {
      status: 'duplicate_rejected';
      transactionId: string | null;
      message: string;
    }
  | {
      status: 'error';
      message: string;
    };

type RpcPayload = {
  ok?: boolean;
  idempotent_hit?: boolean;
  duplicate_rejected?: boolean;
  transaction_id?: string | null;
  ticket_code?: string | null;
  total?: number | null;
  message?: string | null;
};

function buildPayload(tx: OfflineTransaction): Record<string, unknown> {
  return {
    client_mode: tx.client_mode,
    student_id: tx.student_id ?? null,
    teacher_id: tx.teacher_id ?? null,
    cashier_id: tx.cashier_id,
    total: tx.total,
    cart: tx.cart,
    payment_method: tx.payment_method ?? null,
    payment_details: tx.payment_details ?? { source: 'pos', offline: true },
    document_type: (tx as { document_type?: string }).document_type ?? 'ticket',
    created_at: tx.created_at,
    temp_ticket_code: tx.temp_ticket_code,
  };
}

/**
 * Aplica una venta de la cola offline en el servidor.
 * Nunca lanza: siempre devuelve OfflineApplyResult.
 */
export async function applyOfflineQueuedSale(
  tx: OfflineTransaction
): Promise<OfflineApplyResult> {
  if (!tx.school_id) {
    return {
      status: 'error',
      message: 'OFFLINE_SALE_SCHOOL_REQUIRED: la venta offline no tiene school_id.',
    };
  }

  if (!tx.offline_id) {
    return {
      status: 'error',
      message: 'OFFLINE_SALE_ID_REQUIRED: falta offline_id.',
    };
  }

  const { data, error } = await supabase.rpc('apply_offline_queued_sale', {
    p_school_id: tx.school_id,
    p_offline_id: tx.offline_id,
    p_payload: buildPayload(tx),
  });

  if (error) {
    return {
      status: 'error',
      message: error.message || 'Error al sincronizar venta offline',
    };
  }

  const rpc = (data ?? {}) as RpcPayload;

  if (rpc.idempotent_hit || rpc.duplicate_rejected) {
    return {
      status: 'duplicate_rejected',
      transactionId: rpc.transaction_id ?? null,
      message: rpc.message || 'Venta offline ya registrada. No se duplica.',
    };
  }

  if (rpc.ok && rpc.transaction_id) {
    return {
      status: 'applied',
      transactionId: rpc.transaction_id,
      ticketCode: rpc.ticket_code || tx.temp_ticket_code,
      total: typeof rpc.total === 'number' ? rpc.total : tx.total,
    };
  }

  return {
    status: 'error',
    message: 'Respuesta inválida de apply_offline_queued_sale',
  };
}
