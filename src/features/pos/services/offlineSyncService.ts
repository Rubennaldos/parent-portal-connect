/**
 * POS — Sync de cola offline (FASE 3.2)
 *
 * Responsabilidad: adaptar la cola IndexedDB → apply_offline_queued_sale,
 * que delega en complete_pos_sale_v2 (mismo camino que venta online).
 *
 * El frontend NO es autoridad de precios ni total: solo arma líneas
 * (product_id / combo / custom) igual que el checkout online.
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
  in_progress?: boolean;
  transaction_id?: string | null;
  ticket_code?: string | null;
  total?: number | null;
  message?: string | null;
};

const UUID_RE =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

/**
 * Misma forma de línea que POS online → complete_pos_sale_v2.
 * Precios de catálogo los recalcula el servidor; custom/combo llevan precio de línea.
 */
export function buildOfflineSaleLines(
  cart: OfflineTransaction['cart']
): Record<string, unknown>[] {
  return cart.map((item) => {
    const rawId = item.product_id || '';
    const isCombo =
      Boolean(item.combo_id) || rawId.startsWith('combo_');
    const comboRawId =
      item.combo_id ||
      (rawId.startsWith('combo_') ? rawId.replace(/^combo_/, '') : undefined);
    const lineIsCustom = Boolean(item.is_custom) || isCombo;

    if (isCombo && comboRawId) {
      return {
        quantity: item.quantity,
        is_custom: true,
        custom_name: item.combo_name || item.product_name.replace(/^🎁\s*/, ''),
        custom_price: item.unit_price,
        combo_id: comboRawId,
        combo_name: item.combo_name || item.product_name.replace(/^🎁\s*/, ''),
      };
    }

    if (lineIsCustom || !UUID_RE.test(rawId)) {
      return {
        quantity: item.quantity,
        is_custom: true,
        custom_name: item.product_name,
        custom_price: item.unit_price,
      };
    }

    return {
      product_id: rawId,
      quantity: item.quantity,
      is_custom: false,
    };
  });
}

function buildPayload(tx: OfflineTransaction): Record<string, unknown> {
  const lines = buildOfflineSaleLines(tx.cart);
  return {
    client_mode: tx.client_mode,
    student_id: tx.student_id ?? null,
    teacher_id: tx.teacher_id ?? null,
    cashier_id: tx.cashier_id,
    lines,
    payment_method: tx.payment_method ?? null,
    payment_details: tx.payment_details ?? { source: 'pos', offline: true },
    billing_data: {
      document_type: (tx as { document_type?: string }).document_type ?? 'ticket',
    },
    created_at: tx.created_at,
    temp_ticket_code: tx.temp_ticket_code,
  };
}

/**
 * Aplica una venta de la cola offline en el servidor (vía complete_pos_sale_v2).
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

  if (!tx.cart?.length) {
    return {
      status: 'error',
      message: 'OFFLINE_SALE_LINES_EMPTY: el carrito offline está vacío.',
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

  // En vuelo: no limpiar cola; el reintento usará la misma clave.
  if (rpc.in_progress || (rpc.idempotent_hit && !rpc.transaction_id)) {
    return {
      status: 'error',
      message:
        rpc.message ||
        'Venta offline en proceso en el servidor. Reintentá en unos segundos.',
    };
  }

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
