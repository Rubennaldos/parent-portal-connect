# PLAN — Pago combinado multi-hijo (Fase 2 y Fase 3)

Fecha: 2026-08-04  
Estado: **PLAN SOLAMENTE — NADA DE CÓDIGO HASTA DOBLE “DALE”**  
Autoridad: este documento sigue las Reglas de Oro del proyecto (`.cursor/rules/*`).

---

## 0. Contexto y por qué existe este plan

### Problema original
Cuando un padre usa **“Pagar todo”** con tarjeta y tiene deudas de **2 o más hijos**, el flujo actual:

1. Materializa almuerzos con un solo `student_id` (el primer hijo) → error `LUNCH_NOT_FOUND` si hay almuerzo de otro hijo.
2. `izipay-create-order` suma deuda solo de ese alumno → posible cobro incompleto.
3. El webhook cierra deuda solo de ese alumno.

### Qué ya se hizo (Fase 1 — ya en producción)
- Muralla en `PaymentsTab.tsx`: ocultar “Pagar todo” si hay deuda pagable en 2+ hijos.
- Mensaje claro: pagar cada hijo por separado.
- Segunda muralla en `RechargeModal.handleInitIziPay`: cortar cobro combinado multi-hijo.
- **No se tocó** Izipay, webhook, HMAC, `apply_gateway_credit` ni SQL de pasarela.

### Objetivo de Fase 2 y 3
Permitir, en el futuro, un **cobro Izipay real multi-hijo** del mismo padre (misma sede), sin romper:

- Regla #0.A (inmovilidad de pasarela/webhook sin doble aprobación)
- Autoridad única server-side de monto (Regla 1)
- Idempotencia, atomicidad y trazabilidad
- SSOT financiero (`alumnos.saldo_actual`)

---

## 1. División en subfases (sin código fideo)

Ninguna subfase hace todo de golpe. Cada una es chica, testeable y reversible.

---

## FASE 2 — Preparación técnica (SIN tocar Izipay ni webhook)

**Objetivo:** que la materialización de almuerzos use el `student_id` correcto de cada pedido, dejando el terreno listo para multi-hijo.

**Importante:** sola NO habilita “Pagar todo”; solo corrige cómo se agrupan los pedidos por alumno.

### F2.1 — Servicio de materialización por alumno

**Qué:**
- En `src/services/ensureLunchDebtTransactions.ts` (o servicio nuevo en `src/features/pagos/services/`):
  - Agrupar `lunchOrderIds` por `student_id` usando metadata conocida o consulta mínima.
  - Llamar a `ensure_lunch_debt_transactions_for_payment` una vez por cada hijo.
  - Unir y devolver `transaction_ids` reales.

**Qué NO se hace:**
- No se cambia `PaymentsTab` para usarlo todavía.
- No se toca `izipay-create-order` ni webhook.

**Riesgo:** bajo.  
**Prueba:** llamar al servicio con pedidos de 2 hijos y verificar que cada RPC recibe su `student_id`.

---

### F2.2 — Contrato de datos para cobro multi-hijo (sin UI nueva)

**Qué:**
- Definir (en tipos TS y/o JSONB en `payment_sessions`) qué representa un cobro combinado:
  - `student_ids[]` de todos los hijos
  - `debt_tx_ids[]` totales
  - `lunch_order_ids[]` por alumno
- Sin cambiar aún el cálculo de monto en la Edge Function.

**Qué NO se hace:**
- No se implementa cobro real multi-hijo.
- No se toca HMAC ni idempotencia.

**Riesgo:** bajo.  
**Prueba:** contrato documentado + tipos compilando.

---

## FASE 3 — Cobro Izipay multi-hijo real (ALTA — requiere doble “dale”)

**Objetivo:** que una sola orden Izipay cubra deudas de varios hijos del mismo padre (misma sede).

**Por Regla #0.A:** esta fase **no se ejecuta** sin:
1. Advertencia completa de riesgos
2. **Dos** confirmaciones explícitas del dueño

---

### F3.1 — `izipay-create-order`: monto multi-hijo (server-side)

Dividido en micro-pasos. **Solo se ejecuta uno a la vez.**

#### F3.1.1 — Ownership + suma de deudas multi-alumno (ESTA SUBFASE)

**Qué:**
- Aceptar opcional `combined_student_ids[]` en el body.
- Si viene con 2+ IDs: validar en DB que **todos** pertenecen al padre y a la **misma sede**.
- Sumar `paid_tx_ids` con filtro `.in("student_id", ids_validados)` (no solo el primer hijo).
- Sin `combined_student_ids` → comportamiento idéntico al actual (cero regresión).
- Helper en `_shared/` (sin fideos en el index).

**Qué NO se hace en 3.1.1:**
- No toca webhook / HMAC / `apply_gateway_credit`.
- No re-habilita “Pagar todo” en UI (muralla Fase 1 sigue).
- No redefine política de `recharge_surplus` (sigue yendo al `studentId` principal).
- No toca cierre de deudas post-pago (eso es F3.2).

**Riesgo:** alto (dinero real si alguien envía el campo). Mitigado: UI aún bloqueada.  
**Prueba:** body con `combined_student_ids` de 2 hijos del mismo padre → `server_amount` = suma de ambas deudas.

#### F3.1.2 — Guardias de sesión activa multi-alumno (ESTA SUBFASE)

**Qué:**
- Extender el candado de doble-pestaña a **todos** los `debtStudentIds` del alcance (1 o N).
- Limpieza de sesiones IziPay stale (>90s) también con `.in(student_id, …)`.
- Helper en `_shared/` (misma ventana de 90s que `check_active_gateway_session`).
- Sin `combined_student_ids` → comportamiento idéntico al histórico (un solo alumno).

**Qué NO se hace en 3.1.2:**
- No cambia el cálculo de monto (eso es 3.1.1).
- No toca webhook / HMAC / UI / `recharge_surplus`.
- No crea RPC SQL nuevo (reutiliza la misma regla de 90s vía query directa).

**Riesgo:** medio (bloqueo de pago legítimo si la query falla en falso positivo).  
**Prueba:** sesión activa en hijo B → cobro combinado A+B debe devolver `SESSION_ACTIVE`.

#### F3.1.3 — Respuesta / trazabilidad (ESTA SUBFASE)

**Qué:**
- En la respuesta exitosa de `izipay-create-order` devolver:
  - `debt_student_ids` — alumnos validados usados para sumar deuda
  - `is_combined` — si el cobro usó 2+ alumnos
  - `debt_school_id` — sede validada del alcance
- Log operativo mínimo al éxito (orderId, monto, count alumnos, combined) — **sin secretos**.

**Qué NO se hace en 3.1.3:**
- No cambia cálculo de monto ni ownership (3.1.1).
- No cambia candado de sesión (3.1.2).
- No toca webhook / HMAC / UI / `recharge_surplus`.
- No escribe columnas nuevas en DB (eso es F3.2 / F2.2 al persistir sesión).

**Riesgo:** bajo (solo JSON de respuesta + log).  
**Prueba:** single → `is_combined=false` y 1 id; multi → `is_combined=true` y N ids.

---

### F3.2 — Webhook: cerrar deudas de todos los hijos (ESTA SUBFASE)

**Qué:**
- En `izipay-webhook`, al cerrar deudas tras pago aprobado:
  - Marcar `payment_status='paid'` para **todos** los `debt_tx_ids` de la sesión
  - **Sin** filtrar por un solo `student_id` (ese filtro dejaba deudas del 2º hijo abiertas)
- Helper en `_shared/` (misma lógica, un solo lugar).
- HMAC, orden de validación y `logs_pasarela` **intactos** (Reglas 2 y 5).
- `apply_gateway_credit` sin cambios (excedente/saldo = F3.3).

**Qué NO se hace en F3.2:**
- No redefine política de `recharge_surplus` / a qué hijo va el crédito (F3.3).
- No re-habilita “Pagar todo” en UI (F3.4).
- No toca HMAC ni el orden LOG-THEN-COMMIT.

**Riesgo:** alto (dinero real / deudas mal cerradas). Mitigado: solo cierra IDs ya congelados en `payment_sessions.debt_tx_ids`.  
**Prueba:** sesión con `debt_tx_ids` de 2 hijos → tras webhook ambas quedan `paid`.

---

### F3.3 — Destino del excedente de recarga (ESTA SUBFASE)

**Problema:** en cobro multi-hijo, `apply_gateway_credit` acredita a un solo `student_id`.

**DECISIÓN (política A — sin optimismo, sin reparto):**
- El `recharge_surplus` se acredita **solo al alumno principal** (`studentId` del body).
- Ese alumno debe pertenecer al alcance validado (`debt_student_ids` o ser el único).
- **Prohibido** que el frontend envíe un “target” distinto: la autoridad es server-side.
- No hay reparto proporcional (opción B descartada por riesgo).
- No se bloquea el excedente en multi (opción C): se permite, pero va al primario y se declara en la respuesta.

**Qué hace el código:**
- Helper `resolveRechargeSurplusTarget` (política `primary`).
- `payment_transactions.student_id` = target primario (como hoy, pero explícito).
- Respuesta: `recharge_target_student_id` + `recharge_surplus_policy: "primary"`.
- Log operativo incluye el target (sin secretos).

**Qué NO se hace:**
- No toca HMAC / webhook / cierre de deudas (F3.2).
- No re-habilita UI (F3.4).
- No inventa reparto entre hijos.

**Riesgo:** medio (padre puede no esperar que el excedente vaya al primer hijo). Mitigado: campo explícito en respuesta para que F3.4 lo muestre.  
**Prueba:** multi + surplus → crédito al `studentId` primario; single sin cambio.

---

### F3.4 — Frontend: re-habilitar “Pagar todo” multi-hijo (ESTA SUBFASE)

**Qué:**
- Quitar la muralla de Fase 1 (“Pagá cada hijo por separado”) cuando hay 2+ hijos con deuda **misma sede**.
- Mantener bloqueo de **sedes distintas** (sin cambio).
- Pasar deudas agrupadas por alumno → materializar con `ensureRealDebtTransactionIdsByStudent` (F2.1, incluida como prerequisito).
- Enviar `combined_student_ids` a `izipay-create-order` (F3.1).
- Aviso UI: el excedente de recarga se acredita al **hijo principal** (F3.3 política A).

**Qué NO se hace:**
- No toca Edge Functions (ya hechas en 3.1–3.3).
- No toca HMAC / webhook.
- No escribe columnas `student_ids` / `combined_contract` en DB (F2.2 opcional; evita depender de migración no aplicada).

**Prerequisito operativo:** desplegar Edge Functions 3.1–3.3 **antes** de mergear esta UI a producción.

**Riesgo:** alto (padre vuelve a usar cobro conjunto). Mitigado: backend 3.1–3.3 + muralla multi-sede.  
**Prueba:** 2 hijos misma sede → “Pagar todo” → Izipay con `server_amount` = suma de ambos; sedes distintas → sigue bloqueado.

---

## 2. Matriz de riesgos y controles (por subfase)

| Subfase | Qué puede romperse | ¿Dinero real? | ¿Muchos usuarios? | ¿Reversible? | ¿DB además de código? | Control |
|---------|---------------------|---------------|--------------------|--------------|-------------------------|---------|
| F2.1 | Materialización por alumno | Sí (indirecto) | Pocos | Sí | No | Tests con 2 hijos |
| F2.2 | Contrato confuso | No | Pocos | Sí | Sí (opcional JSONB) | Tipos + doc |
| F3.1.1 | Monto multi mal sumado / ownership | **Sí** | Pocos (UI bloqueada) | Sí (revert PR) | No | Preview + body de prueba |
| F3.1.2 | Sesión activa no bloquea 2º hijo | **Sí** | Pocos | Sí | No | Preview doble pestaña |
| F3.1.3 | Trazabilidad incompleta | Bajo | Pocos | Sí | No | Revisar JSON respuesta |
| F3.2 | Deuda no cerrada o mal cerrada | **Sí** | Varios | Sí | No | Preview + idempotencia |
| F3.3 | Saldo al hijo equivocado | **Sí** | Varios | Sí | Sí (política) | Decisión explícita del dueño |
| F3.4 | Padre inicia cobro roto | Sí | Varios | Sí | No | Preview exhaustivo |

**Regla común:** si alguna respuesta es “sí” a riesgo financiero o masivo → **esperar confirmación del dueño** antes de seguir (Regla #9).

---

## 3. Qué NO se va a hacer (anti-parche / anti-fideo)

- No reactivar “Pagar todo” sin F3.1–F3.3 probadas.
- No mezclar Fase 2 y Fase 3 en un solo PR gigante.
- No calcular montos en React (solo lectura de `serverAmount` / summary de DB).
- No tocar:
  - `izipay-webhook` fuera de cierre multi-deuda
  - HMAC ni orden de validación
  - `logs_pasarela` (salvo lo ya previsto por Regla 5)
  - `apply_gateway_credit` salvo lo mínimo para multi-alumno

---

## 4. Checklist antes de ejecutar cada fase

Antes de tocar código en cualquier subfase:

1. ⚠️ Advertencia previa (qué puede romper, dinero real, reversibilidad, DB)
2. Esperar **“dale”** explícito del dueño
3. Para **Fase 3** completa: **dos** confirmaciones separadas (Regla #0.A)
4. Preview en Vercel → pruebas manuales mínimas → solo después merge a main

---

## 5. Preguntas pendientes para el dueño (antes de Fase 3)

1. ¿Habilitamos cobro multi-hijo real con tarjeta? (sí/no)
2. Excedente de recarga en pago combinado: **A** (primer hijo), **B** (reparto) o **C** (sin excedente)?
3. ¿Mismo límite de sede (solo misma `school_id`) o permitir multi-sede?

Sin esas respuestas, **Fase 3 queda congelada**.

---

## 6. Resumen ejecutivo

| Fase | Qué logra | ¿Cuándo? |
|------|-----------|----------|
| **1** (hecho) | Evitar cobro roto multi-hijo | Ya en producción |
| **2** | Materialización correcta por alumno + contrato | Solo con tu “dale” |
| **3** | Cobro Izipay multi-hijo real | Solo con doble “dale” + decisiones de negocio |

Este documento es el mapa. **Nada se ejecuta sin aprobación explícita por fase.**
