/**
 * ═══════════════════════════════════════════════════════════════════
 * 🔌 OFFLINE STORAGE — Cache local + Cola de transacciones offline
 * ═══════════════════════════════════════════════════════════════════
 *
 * Usa IndexedDB para almacenar:
 * - Alumnos de la sede (para búsqueda y NFC offline)
 * - Productos de la sede (para armar el carrito offline)
 * - Tarjetas NFC (para escanear offline)
 * - Cola de transacciones (ventas hechas sin internet)
 *
 * Diseño: Todo se guarda por school_id para multi-sede.
 */

const DB_NAME = 'limacafe28_offline';
const DB_VERSION = 1;

// Stores (tablas de IndexedDB)
const STORE_STUDENTS = 'students';
const STORE_PRODUCTS = 'products';
const STORE_NFC_CARDS = 'nfc_cards';
const STORE_TX_QUEUE = 'tx_queue';
const STORE_META = 'meta';

// ─── Abrir/crear base de datos IndexedDB ───────────────────────
function openDB(): Promise<IDBDatabase> {
  return new Promise((resolve, reject) => {
    const request = indexedDB.open(DB_NAME, DB_VERSION);

    request.onerror = () => reject(request.error);
    request.onsuccess = () => resolve(request.result);

    request.onupgradeneeded = (event) => {
      const db = (event.target as IDBOpenDBRequest).result;

      // Alumnos
      if (!db.objectStoreNames.contains(STORE_STUDENTS)) {
        const store = db.createObjectStore(STORE_STUDENTS, { keyPath: 'id' });
        store.createIndex('school_id', 'school_id', { unique: false });
        store.createIndex('full_name', 'full_name', { unique: false });
      }

      // Productos
      if (!db.objectStoreNames.contains(STORE_PRODUCTS)) {
        const store = db.createObjectStore(STORE_PRODUCTS, { keyPath: 'id' });
        store.createIndex('school_id', '_school_id', { unique: false });
      }

      // Tarjetas NFC
      if (!db.objectStoreNames.contains(STORE_NFC_CARDS)) {
        const store = db.createObjectStore(STORE_NFC_CARDS, { keyPath: 'id' });
        store.createIndex('card_uid', 'card_uid', { unique: true });
        store.createIndex('school_id', 'school_id', { unique: false });
      }

      // Cola de transacciones offline
      if (!db.objectStoreNames.contains(STORE_TX_QUEUE)) {
        const store = db.createObjectStore(STORE_TX_QUEUE, { keyPath: 'offline_id' });
        store.createIndex('status', 'status', { unique: false });
        store.createIndex('created_at', 'created_at', { unique: false });
      }

      // Metadata (última sincronización, etc.)
      if (!db.objectStoreNames.contains(STORE_META)) {
        db.createObjectStore(STORE_META, { keyPath: 'key' });
      }
    };
  });
}

// ─── Helpers genéricos ──────────────────────────────────────────

async function getAll<T>(storeName: string): Promise<T[]> {
  const db = await openDB();
  return new Promise((resolve, reject) => {
    const tx = db.transaction(storeName, 'readonly');
    const store = tx.objectStore(storeName);
    const req = store.getAll();
    req.onsuccess = () => resolve(req.result);
    req.onerror = () => reject(req.error);
  });
}

async function getAllByIndex<T>(storeName: string, indexName: string, value: string): Promise<T[]> {
  const db = await openDB();
  return new Promise((resolve, reject) => {
    const tx = db.transaction(storeName, 'readonly');
    const store = tx.objectStore(storeName);
    const index = store.index(indexName);
    const req = index.getAll(value);
    req.onsuccess = () => resolve(req.result);
    req.onerror = () => reject(req.error);
  });
}

async function putMany<T>(storeName: string, items: T[]): Promise<void> {
  const db = await openDB();
  return new Promise((resolve, reject) => {
    const tx = db.transaction(storeName, 'readwrite');
    const store = tx.objectStore(storeName);
    for (const item of items) {
      store.put(item);
    }
    tx.oncomplete = () => resolve();
    tx.onerror = () => reject(tx.error);
  });
}

async function clearStore(storeName: string): Promise<void> {
  const db = await openDB();
  return new Promise((resolve, reject) => {
    const tx = db.transaction(storeName, 'readwrite');
    const store = tx.objectStore(storeName);
    const req = store.clear();
    req.onsuccess = () => resolve();
    req.onerror = () => reject(req.error);
  });
}

async function deleteByKey(storeName: string, key: string): Promise<void> {
  const db = await openDB();
  return new Promise((resolve, reject) => {
    const tx = db.transaction(storeName, 'readwrite');
    const store = tx.objectStore(storeName);
    const req = store.delete(key);
    req.onsuccess = () => resolve();
    req.onerror = () => reject(req.error);
  });
}

async function putOne<T>(storeName: string, item: T): Promise<void> {
  const db = await openDB();
  return new Promise((resolve, reject) => {
    const tx = db.transaction(storeName, 'readwrite');
    const store = tx.objectStore(storeName);
    const req = store.put(item);
    req.onsuccess = () => resolve();
    req.onerror = () => reject(req.error);
  });
}

// ═══════════════════════════════════════════════════════════════════
// 👦 CACHÉ DE ALUMNOS
// ═══════════════════════════════════════════════════════════════════

export async function cacheStudents(students: any[], schoolId: string): Promise<void> {
  try {
    // Marcar cada alumno con el school_id para filtrado
    const tagged = students.map(s => ({ ...s, school_id: s.school_id || schoolId }));
    await putMany(STORE_STUDENTS, tagged);
    await setMeta(`students_cached_${schoolId}`, new Date().toISOString());
    console.log(`💾 ${students.length} alumnos cacheados para sede ${schoolId}`);
  } catch (err) {
    console.warn('Error cacheando alumnos:', err);
  }
}

export async function getCachedStudents(schoolId: string): Promise<any[]> {
  try {
    return await getAllByIndex(STORE_STUDENTS, 'school_id', schoolId);
  } catch {
    return [];
  }
}

export async function searchCachedStudents(query: string, schoolId: string): Promise<any[]> {
  const all = await getCachedStudents(schoolId);
  const q = query.toLowerCase();
  return all
    .filter(s => s.full_name?.toLowerCase().includes(q) && s.is_active !== false)
    .slice(0, 10);
}

// ═══════════════════════════════════════════════════════════════════
// 📦 CACHÉ DE PRODUCTOS
// ═══════════════════════════════════════════════════════════════════

export async function cacheProducts(products: any[], schoolId: string): Promise<void> {
  try {
    const tagged = products.map(p => ({ ...p, _school_id: schoolId }));
    await putMany(STORE_PRODUCTS, tagged);
    await setMeta(`products_cached_${schoolId}`, new Date().toISOString());
    console.log(`💾 ${products.length} productos cacheados para sede ${schoolId}`);
  } catch (err) {
    console.warn('Error cacheando productos:', err);
  }
}

export async function getCachedProducts(schoolId: string): Promise<any[]> {
  try {
    return await getAllByIndex(STORE_PRODUCTS, 'school_id', schoolId);
  } catch {
    return [];
  }
}

// ═══════════════════════════════════════════════════════════════════
// 📡 CACHÉ DE TARJETAS NFC
// ═══════════════════════════════════════════════════════════════════

export async function cacheNFCCards(cards: any[]): Promise<void> {
  try {
    await putMany(STORE_NFC_CARDS, cards);
    await setMeta('nfc_cached', new Date().toISOString());
    console.log(`💾 ${cards.length} tarjetas NFC cacheadas`);
  } catch (err) {
    console.warn('Error cacheando tarjetas NFC:', err);
  }
}

export async function findNFCCardByUID(cardUID: string): Promise<any | null> {
  try {
    const db = await openDB();
    return new Promise((resolve, reject) => {
      const tx = db.transaction(STORE_NFC_CARDS, 'readonly');
      const store = tx.objectStore(STORE_NFC_CARDS);
      const index = store.index('card_uid');
      const req = index.get(cardUID);
      req.onsuccess = () => resolve(req.result || null);
      req.onerror = () => reject(req.error);
    });
  } catch {
    return null;
  }
}

// ═══════════════════════════════════════════════════════════════════
// 📤 COLA DE TRANSACCIONES OFFLINE
// ═══════════════════════════════════════════════════════════════════

export interface OfflineTransaction {
  offline_id: string;
  created_at: string;
  status: 'pending' | 'syncing' | 'synced' | 'error';
  error_message?: string;
  // Datos de la venta
  client_mode: 'student' | 'generic' | 'teacher';
  student_id?: string;
  student_name?: string;
  teacher_id?: string;
  teacher_name?: string;
  school_id?: string;
  cashier_id: string;
  cashier_email: string;
  total: number;
  cart: Array<{
    product_id: string;
    product_name: string;
    quantity: number;
    unit_price: number;
    subtotal: number;
    barcode?: string;
    /** Misma semántica que el carrito online (FASE 3.2 → complete_pos_sale_v2). */
    is_custom?: boolean;
    combo_id?: string;
    combo_name?: string;
  }>;
  payment_method?: string;
  payment_details?: any;
  // Para alumnos
  balance_before?: number;
  should_use_balance?: boolean;
  is_free_account?: boolean;
  // Ticket temporal
  temp_ticket_code: string;
}

export async function addToOfflineQueue(tx: OfflineTransaction): Promise<void> {
  try {
    await putOne(STORE_TX_QUEUE, tx);
    console.log(`📤 Venta guardada en cola offline: ${tx.temp_ticket_code}`);
  } catch (err) {
    console.error('Error guardando en cola offline:', err);
    throw err;
  }
}

export async function getPendingOfflineTransactions(): Promise<OfflineTransaction[]> {
  try {
    const all = await getAll<OfflineTransaction>(STORE_TX_QUEUE);
    return all
      .filter(t => t.status === 'pending' || t.status === 'error')
      .sort((a, b) => a.created_at.localeCompare(b.created_at));
  } catch {
    return [];
  }
}

export async function getAllOfflineTransactions(): Promise<OfflineTransaction[]> {
  try {
    return await getAll<OfflineTransaction>(STORE_TX_QUEUE);
  } catch {
    return [];
  }
}

export async function updateOfflineTransaction(
  offlineId: string,
  updates: Partial<OfflineTransaction>
): Promise<void> {
  const db = await openDB();
  return new Promise((resolve, reject) => {
    const tx = db.transaction(STORE_TX_QUEUE, 'readwrite');
    const store = tx.objectStore(STORE_TX_QUEUE);
    const getReq = store.get(offlineId);
    getReq.onsuccess = () => {
      const existing = getReq.result;
      if (existing) {
        const updated = { ...existing, ...updates };
        store.put(updated);
      }
      resolve();
    };
    getReq.onerror = () => reject(getReq.error);
  });
}

export async function removeFromOfflineQueue(offlineId: string): Promise<void> {
  await deleteByKey(STORE_TX_QUEUE, offlineId);
}

export async function clearSyncedTransactions(): Promise<void> {
  const all = await getAll<OfflineTransaction>(STORE_TX_QUEUE);
  for (const tx of all) {
    if (tx.status === 'synced') {
      await deleteByKey(STORE_TX_QUEUE, tx.offline_id);
    }
  }
}

// ═══════════════════════════════════════════════════════════════════
// 📊 METADATA
// ═══════════════════════════════════════════════════════════════════

async function setMeta(key: string, value: any): Promise<void> {
  await putOne(STORE_META, { key, value, updated_at: new Date().toISOString() });
}

export async function getMeta(key: string): Promise<any | null> {
  try {
    const db = await openDB();
    return new Promise((resolve, reject) => {
      const tx = db.transaction(STORE_META, 'readonly');
      const store = tx.objectStore(STORE_META);
      const req = store.get(key);
      req.onsuccess = () => resolve(req.result?.value || null);
      req.onerror = () => reject(req.error);
    });
  } catch {
    return null;
  }
}

// ═══════════════════════════════════════════════════════════════════
// 🔄 SINCRONIZACIÓN
// ═══════════════════════════════════════════════════════════════════

import { supabase } from './supabase';
import { applyOfflineQueuedSale } from '@/features/pos/services/offlineSyncService';

/**
 * Precarga todos los datos necesarios para el POS offline.
 * Se llama al abrir el POS cuando hay conexión.
 */
export async function preloadPOSData(schoolId: string): Promise<{
  students: number;
  products: number;
  nfcCards: number;
}> {
  let studentCount = 0;
  let productCount = 0;
  let nfcCount = 0;

  try {
    // 1. Cargar TODOS los alumnos activos de la sede
    const { data: students } = await supabase
      .from('students')
      .select('id, full_name, photo_url, balance, grade, section, free_account, kiosk_disabled, school_id, is_active')
      .eq('school_id', schoolId)
      .eq('is_active', true);

    if (students && students.length > 0) {
      await cacheStudents(students, schoolId);
      studentCount = students.length;
    }
  } catch (err) {
    console.warn('Error precargando alumnos:', err);
  }

  try {
    // 2. Cargar productos (usa la misma función que el POS)
    const { getProductsForSchool } = await import('./productPricing');
    const products = await getProductsForSchool(schoolId);
    if (products.length > 0) {
      await cacheProducts(products, schoolId);
      productCount = products.length;
    }
  } catch (err) {
    console.warn('Error precargando productos:', err);
  }

  try {
    // 3. Cargar tarjetas NFC de la sede
    const { data: nfcCards } = await supabase
      .from('nfc_cards')
      .select('id, card_uid, card_number, holder_type, student_id, teacher_id, school_id, is_active')
      .eq('school_id', schoolId)
      .eq('is_active', true);

    if (nfcCards && nfcCards.length > 0) {
      await cacheNFCCards(nfcCards);
      nfcCount = nfcCards.length;
    }
  } catch (err) {
    console.warn('Error precargando NFC:', err);
  }

  console.log(`✅ Precarga POS completada: ${studentCount} alumnos, ${productCount} productos, ${nfcCount} tarjetas NFC`);
  return { students: studentCount, products: productCount, nfcCards: nfcCount };
}

/**
 * Resultado de sync de cola offline.
 * coalesced=true → esta llamada no corrió una segunda sync; esperó la que ya iba.
 */
export type SyncOfflineResult = {
  synced: number;
  failed: number;
  errors: string[];
  coalesced?: boolean;
};

/** Nombre estable del candado entre pestañas (Web Locks API). */
const OFFLINE_SYNC_LOCK_NAME = 'limacafe28-pos-offline-sync';

/** Candado misma pestaña: una sola Promise en vuelo. */
let offlineSyncInFlight: Promise<SyncOfflineResult> | null = null;

/**
 * Cuerpo real de la sync (sin mutex). Solo lo llama el wrapper exclusivo.
 */
async function executeOfflineSyncBody(): Promise<SyncOfflineResult> {
  const pending = await getPendingOfflineTransactions();
  if (pending.length === 0) return { synced: 0, failed: 0, errors: [] };

  console.log(`🔄 Sincronizando ${pending.length} transacciones offline...`);

  let synced = 0;
  let failed = 0;
  const errors: string[] = [];

  for (const offlineTx of pending) {
    try {
      await updateOfflineTransaction(offlineTx.offline_id, { status: 'syncing' });

      const result = await applyOfflineQueuedSale(offlineTx);

      if (result.status === 'applied') {
        await updateOfflineTransaction(offlineTx.offline_id, { status: 'synced' });
        synced++;
        console.log(
          `✅ TX offline sincronizada: ${offlineTx.temp_ticket_code} → ${result.ticketCode}`
        );
        continue;
      }

      if (result.status === 'duplicate_rejected') {
        await updateOfflineTransaction(offlineTx.offline_id, { status: 'synced' });
        synced++;
        console.log(
          `♻️ TX offline ya existía (candado): ${offlineTx.temp_ticket_code} → ${result.transactionId ?? 'sin tx'}`
        );
        continue;
      }

      failed++;
      errors.push(`${offlineTx.temp_ticket_code}: ${result.message}`);
      await updateOfflineTransaction(offlineTx.offline_id, {
        status: 'error',
        error_message: result.message,
      });
      console.error(`❌ Error sincronizando TX offline ${offlineTx.temp_ticket_code}:`, result.message);
    } catch (err: unknown) {
      failed++;
      const errMsg = err instanceof Error ? err.message : 'Error desconocido';
      errors.push(`${offlineTx.temp_ticket_code}: ${errMsg}`);
      await updateOfflineTransaction(offlineTx.offline_id, {
        status: 'error',
        error_message: errMsg,
      });
      console.error(`❌ Error sincronizando TX offline ${offlineTx.temp_ticket_code}:`, err);
    }
  }

  await clearSyncedTransactions();

  console.log(`🔄 Sincronización completada: ${synced} OK, ${failed} fallidas`);
  return { synced, failed, errors };
}

/**
 * Ejecuta el cuerpo bajo Web Lock (entre pestañas) si el navegador lo soporta.
 */
async function executeOfflineSyncExclusive(): Promise<SyncOfflineResult> {
  const locks = typeof navigator !== 'undefined' ? navigator.locks : undefined;
  if (locks && typeof locks.request === 'function') {
    return locks.request(OFFLINE_SYNC_LOCK_NAME, { mode: 'exclusive' }, async () =>
      executeOfflineSyncBody()
    );
  }
  return executeOfflineSyncBody();
}

/**
 * Sincroniza la cola offline vía apply_offline_queued_sale (FASE 1.2).
 *
 * FASE 2.2 — Una sola subida a la vez:
 *  • Misma pestaña: si ya hay sync en curso, las demás esperan el mismo resultado (coalesce).
 *  • Entre pestañas: Web Locks API (si existe) serializa la corrida.
 *
 * Idempotencia de dinero: sigue en el servidor (offline_id / pos_idempotency_keys).
 */
export async function syncOfflineTransactions(): Promise<SyncOfflineResult> {
  if (offlineSyncInFlight) {
    const result = await offlineSyncInFlight;
    return { ...result, coalesced: true };
  }

  offlineSyncInFlight = executeOfflineSyncExclusive().finally(() => {
    offlineSyncInFlight = null;
  });

  return offlineSyncInFlight;
}

/** ¿Hay una sync de cola offline en curso en esta pestaña? */
export function isOfflineSyncInFlight(): boolean {
  return offlineSyncInFlight !== null;
}
