# PLAN — Sistema de ventas offline en el POS

**Fecha:** 2026-08-08  
**Motivo:** Se detectó una venta duplicada (TSGM-08814 y TSGM-08815) al subir ventas guardadas sin internet.

---

## 1. Qué pasó (hechos reales, sin suposiciones)

- La cajera cobró bien. Las ventas se guardaron en el equipo porque no había internet.
- Al volver internet, el sistema las subió.
- Una venta de S/ 9 se subió **dos veces** → salieron dos tickets iguales (08814 y 08815).
- La venta de S/ 7 (08813) es otra venta distinta. No es duplicado.

**Conclusión:** El problema no es “cobrar sin internet”. Es que **al subir la cola se repitió una venta**. No hay candado que impida subir dos veces la misma venta offline.

---

## 2. Qué debe lograr el sistema (objetivo)

Cuando hay internet y se vende, el sistema ya tiene protección: si se intenta dos veces, no cobra dos veces.

Lo mismo debe pasar con ventas que se guardaron sin internet:

| Situación | Comportamiento correcto |
|-----------|-------------------------|
| Subir la cola al volver internet | Cada venta sube **una sola vez** |
| Si se intenta subir la misma venta otra vez | El servidor dice: “ya está, no la repito” |
| Stock, saldo, reportes | Se actualizan igual que una venta con internet |
| La cajera ve | Cuántas ventas faltan subir y cuándo terminó |

---

## 3. Reglas que no se negocian (reglas de oro)

- **La verdad del saldo está en la base de datos**, no en la pantalla.
- **Toda venta debe ser idempotente**: el mismo identificador no puede registrar dos ventas.
- **Las operaciones críticas van en la base de datos** (candados, bloqueos), no solo en el frontend.
- **No se simplifica borrando validaciones.** Si algo protege dinero, se mantiene o se mejora.
- **Antes de mover una línea de código:** advertir qué puede romperse, pedir “dale” del dueño.

---

## 4. Plan por fases (cada fase por separado, sin código fideo)

**Regla:** Las fases **no se hacen juntas**. Se hacen una por una. Algunas tienen subfases para no mezclar todo. Si una fase falla, se detiene ahí; no se sigue a la siguiente.

---

### FASE 0 — Diagnóstico (solo lectura, sin tocar código)

**Un solo paso.** Revisar en la base de datos real (Supabase):

1. ¿Existe ya una tabla o columna que guarde el ID único de cada venta offline?
2. ¿El camino de subida offline usa el mismo proceso que una venta con internet, o un atajo distinto?
3. ¿Puede dispararse la subida más de una vez al reconectar (por tiempo, recarga, doble evento)?

**Entregable:** Lista corta de qué existe y qué falta.

**Riesgo:** Ninguno. Solo lectura.

**Se aprueba antes de pasar a FASE 1.**

**Estado:** Cerrada (diagnóstico código 2026-08-08).

---

### FASE 1 — Candado anti-duplicado en el servidor

**Problema:** Hoy el servidor no sabe si una venta offline ya se subió o no. Si le llega dos veces, la registra dos veces.

**Subfases:**

| Paso | Qué se hace | Qué se prueba | Estado |
|------|-------------|---------------|--------|
| 1.1 | Crear el candado en la base de datos: guardar el ID único de cada venta offline | El ID existe y se guarda | ✅ Aplicado (`pos_idempotency_keys.source` + claim/bind) |
| 1.2 | El servidor rechaza la misma venta si ese ID ya existe | Subir la misma venta dos veces → la segunda se rechaza | 🟡 Código listo — aplicar migración `apply_offline_queued_sale` |

**Qué se evita:** Que una venta offline se duplique al subir.

**Por qué va primero:** Es el candado mínimo. Sin esto, cualquier mejora en la cola puede seguir duplicando.

**No se empieza sin el OK del dueño.**

---

### FASE 2 — Una sola subida a la vez

**Problema:** Hoy puede que el sistema intente subir la cola dos veces al mismo tiempo (por ejemplo, al recuperar internet y por un timer).

**Subfases:**

| Paso | Qué se hace | Qué se prueba | Estado |
|------|-------------|---------------|--------|
| 2.1 | Ver cómo se dispara la subida hoy (automática, manual, timer) | Se entiende quién puede dispararla | ✅ Cerrada |
| 2.2 | Poner un seguro: solo una subida corre a la vez | Forzar dos subidas → solo una corre | ✅ Código (mutex + Web Locks) |

**Qué se evita:** Dos procesos peleando por subir lo mismo al mismo tiempo.

**Depende de FASE 1.** Sin candado, una sola subida no basta.

**No se empieza sin el OK del dueño.**

---

### FASE 3 — Mismo camino seguro que con internet

**Problema:** La subida offline usa un atajo distinto al de venta con internet. Ese atajo no tiene todas las protecciones (stock, saldos, validaciones).

**Subfases:**

| Paso | Qué se hace | Qué se prueba | Estado |
|------|-------------|---------------|--------|
| 3.1 | Ver qué le falta al camino offline (stock, saldos, validaciones) | Lista de diferencias con venta online | ✅ Cerrada |
| 3.2 | Hacer que la subida use el mismo proceso que una venta normal | Venta offline y online → mismo resultado en stock y reportes | ✅ Aplicada en Supabase + probada en POS |

**Qué se evita:** Descuadres de inventario, saldos mal, reportes raros.

**Depende de FASE 1 y 2.**

**No se empieza sin el OK del dueño.**

---

### FASE 4 — Pantalla clara para la cajera

**Problema:** La cajera no ve bien qué pasa al volver internet; puede recargar o cobrar de nuevo por miedo.

**Subfases:**

| Paso | Qué se hace | Qué se prueba | Estado |
|------|-------------|---------------|--------|
| 4.1 | Diseñar qué ve la cajera (mensajes) | Mensajes claros en papel o mock | ✅ Diseño en este doc |
| 4.2 | Implementar esos mensajes en pantalla | La cajera entiende sin llamar a soporte | ✅ Código (`offlineCashierMessages` + POS) |

**Qué se evita:** Errores humanos por nervios o confusión.

**Puede ir después de las 3 primeras. No es crítica.**

---

#### FASE 4.1 — Catálogo de mensajes (diseño aprobado para 4.2)

**Reglas del diseño (sin optimismo):**
- Una frase corta + una acción clara (“qué hacer ahora”).
- No jerga: nada de “sync”, “RPC”, “idempotencia”, “cola IndexedDB”.
- No pedir que recargue la página ni que cobre de nuevo.
- Si falló al subir: decir **por qué** en humano y **qué hacer** (abrir caja, avisar admin, etc.).
- El ticket temporal `OFF-…` no es el ticket final; al subir bien aparece el ticket real.

**Hoy (huecos reales):** el banner dice “SIN CONEXIÓN / pendiente / sincronizando” y toasts genéricos. No explica: “no cobres de nuevo”, “abrí caja”, “stock insuficiente al subir”, “ya estaba subida”.

---

##### A) Banner permanente (arriba del POS)

| Situación | Color | Texto principal | Texto de apoyo / botón |
|-----------|-------|-----------------|------------------------|
| Sin internet | Rojo | **Sin internet — las ventas se guardan en este equipo** | Seguí cobrando. Cuando vuelva internet se suben solas. |
| Subiendo | Azul | **Subiendo ventas guardadas…** | No toques “Sincronizar” otra vez. No cobres de nuevo. |
| Hay pendientes + hay internet | Ámbar | **Hay N venta(s) guardadas por subir** | Botón: **Subir ahora** |
| Todo al día (sin pendientes) | — | *(sin banner)* | — |

##### B) Al cobrar sin internet (toast / aviso)

| Situación | Título | Mensaje |
|-----------|--------|---------|
| Venta guardada OK | **Venta guardada en el equipo** | Ticket temporal: `OFF-…`. Producto entregado. Se subirá sola al volver internet. **No cobres otra vez.** |

##### C) Al terminar la subida (éxito)

| Situación | Título | Mensaje |
|-----------|--------|---------|
| Todas OK | **Listo — N venta(s) subidas** | Ya están en el sistema (stock, reportes y caja). |
| Algunas OK + algunas fallaron | **Subieron N — fallaron M** | Revisá el detalle abajo. Las que fallaron **siguen pendientes**; no cobres de nuevo. |
| Ya estaban (candado) | *(cuenta como OK, sin drama)* | No mostrar “error”; el sistema evita duplicado. |

##### D) Fallos al subir (mensaje humano + acción)

| Causa técnica (para nosotros) | Qué ve la cajera | Qué debe hacer |
|-------------------------------|------------------|----------------|
| `NO_OPEN_SESSION` | **Abrí la caja de hoy** para poder subir las ventas guardadas. | Abrir caja en esta sede → tocar **Subir ahora**. |
| `INSUFFICIENT_STOCK` | **No hay stock suficiente** para una venta guardada. | No cobres de nuevo. Avisá a administración / logística. |
| `SPENDING_LIMIT` | **Tope del alumno** bloqueó una venta al subir. | No cobres de nuevo. Avisá a administración. |
| `KIOSK_DISABLED` / `STUDENT_INACTIVE` | **El alumno está bloqueado** en el sistema. | No cobres de nuevo. Avisá a administración. |
| `STUDENT_NOT_FOUND` / producto inválido | **Datos incompletos** en una venta guardada. | Avisá a soporte con el ticket temporal `OFF-…`. |
| Sin conexión al intentar subir | **Todavía no hay internet.** | Esperá; se subirán solas cuando vuelva. |
| Ya hay una subida en curso | **Ya se están subiendo.** | Esperá un momento. |
| Error desconocido | **No se pudo subir una venta.** | Anotá el ticket `OFF-…` y avisá a soporte. **No cobres de nuevo.** |

##### E) Lo que NUNCA debe decir la pantalla

- “Error genérico / falló sync”
- “Recargá la página”
- “Volvé a cobrar”
- “Reintentá la venta” (si ya se entregó el producto)

##### F) Fuera de alcance de 4.2 (honestidad)

- No se rediseña todo el POS.
- No se inventa un historial nuevo de tickets offline (salvo mostrar N pendientes + errores cortos en toast/banner).
- El monto del ticket temporal puede diferir del ticket final si cambió el precio en catálogo (SSOT servidor) — si hace falta un aviso fino, se puede agregar en 4.2 como nota corta: *“El monto final lo confirma el sistema al subir.”*

**Entregable 4.1:** este catálogo. **Sin código hasta “dale” de 4.2.**

---

## 5. Orden y dependencias

```
FASE 0 (diagnóstico)
   ↓
FASE 1 (candado)         ← mínimo para que no se duplique
   ├── Paso 1.1: crear candado en BD
   └── Paso 1.2: servidor rechaza duplicado
   ↓
FASE 2 (una sola subida)  ← evita doble disparo
   ├── Paso 2.1: ver cómo se dispara hoy
   └── Paso 2.2: seguro de una sola corrida
   ↓
FASE 3 (mismo camino)     ← consistencia con venta normal
   ├── Paso 3.1: ver diferencias offline vs online
   └── Paso 3.2: usar mismo proceso de venta
   ↓
FASE 4 (pantalla)         ← mejora experiencia
   ├── Paso 4.1: diseñar mensajes
   └── Paso 4.2: implementar en pantalla
```

**Regla de oro:** No se puede hacer FASE 2 o 3 sin FASE 1. Si no hay candado, la cola puede seguir duplicando.

**Regla de trabajo:** Cada fase se termina y se prueba antes de empezar la siguiente. Si una falla, se detiene ahí.

---

## 6. Qué puede salir mal si no se hace

| Si no se hace | Riesgo |
|---------------|--------|
| FASE 1 (candado) | Ventas duplicadas cada vez que la cola se sube mal |
| FASE 2 (una sola subida) | Dos procesos subiendo = más duplicados |
| FASE 3 (mismo camino) | Stock que no cuadra, saldos incorrectos, reportes erróneos |
| FASE 4 (pantalla) | Cajeras recargan o cobran de nuevo por desconfianza |

---

## 7. Advertencias previas (REGLA #9)

Antes de mover cualquier código:

- **¿Qué puede romper?** Subida offline, reportes de ventas, stock, saldos.
- **¿Afecta dinero real?** Sí. Ventas duplicadas o mal aplicadas.
- **¿Afecta a muchos usuarios?** Sí, a todas las sedes que usan el POS.
- **¿Se puede deshacer?** Solo si se hace con candado y migración controlada.
- **¿Requiere cambio en base de datos?** Sí, casi seguro (FASE 1 y 3).

**Sin “dale” explícito del dueño, no se ejecuta ninguna fase.**

---

## 8. Próximo paso

**Pregunta al dueño:**

> ¿Autoriza que ejecute la **FASE 0 (diagnóstico)** en la base de datos de producción?  
> Solo lectura. No se toca nada. Sirve para saber qué existe y qué falta antes de diseñar el candado.

Sin ese diagnóstico, cualquier plan sería optimista o basado en suposiciones.
