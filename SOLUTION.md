# SOLUCIÓN

Este documento explica los problemas que encontré en la rama del reto de KOL, los
cambios que hice, por qué los hice y cómo verifiqué que todo el flujo del producto
funciona de principio a fin contra un Supabase local nuevo (Docker + Supabase CLI).

> Resumen: dividí los problemas en dos capas — **(A) configuración/base de datos**,
> bugs que impedían que `supabase db reset` y el login funcionaran siquiera, y
> **(B) lógica de la aplicación**, bugs en las 8 áreas del producto. Corregí ambas
> capas y luego ejecuté el flujo completo (iniciar sesión → onboarding → puntos del
> dashboard → buscar/guardar artículos → generar → editar → programar → vista previa
> → perfil) confirmando cada paso tanto en la UI como directamente en la base de
> datos.

---

## Cómo lo abordé

1. Leí `CHALLENGE.md` / `README.md` para entender las 8 áreas del producto y el
   flujo esperado de 12 pasos.
2. Mapeé el código (React + Vite + TypeScript + shadcn/ui, con Supabase para
   auth/BD/Edge Functions) y leí las páginas/hooks responsables de cada área.
3. Intenté ejecutarlo de verdad (`supabase start` / `db reset` / `npm run dev`). El
   reset fallaba de inmediato, lo que reveló toda una capa de bugs de
   **base de datos/migraciones** que había que resolver antes de poder siquiera
   observar un bug de la aplicación.
4. Corregí los problemas de base de datos hasta que `supabase db reset` terminó sin
   errores y el login funcionó; luego corregí los bugs de lógica de la aplicación.
5. Verifiqué cada área del producto desde la app corriendo y contrasté la base de
   datos con `psql`.

---

## A. Problemas de configuración / base de datos (impedían correr la app)

Estos había que resolverlos primero — sin ellos `supabase db reset` aborta y nunca
se llega a la UI.

### A1. Las tablas base no las creaba ninguna migración
**Síntoma:** `supabase db reset` fallaba en la primera migración aplicada con
`relation "public.profiles" does not exist`.

**Causa:** El historial de migraciones se exportó desde un proyecto Supabase
alojado y asumía que las tablas base (`profiles`, `sources`, `articles`, `posts`) y
las funciones de trigger compartidas (`handle_updated_at()` / `touch_updated_at()`)
ya existían. Ninguna migración las crea. Varias tablas/funciones heredadas que
referencian migraciones posteriores (`user_goals`, `user_streaks`,
`profile_monthly_points`, `notification_events`, `user_notifications`,
`specialized-extraction`, `editorial_configs`, `get_week_start()`) tampoco se crean
localmente.

**Corrección:** Agregué una nueva migración con el timestamp más temprano,
`supabase/migrations/20250101000000_challenge_base_schema.sql`, que crea la base
sobre la que se construye el resto de la cadena. Todo usa `CREATE TABLE IF NOT
EXISTS` / `CREATE OR REPLACE FUNCTION`, así que es idempotente y seguro frente a un
entorno alojado donde estos objetos ya existen. Las formas de las columnas siguen
`src/integrations/supabase/types.ts` (los tipos generados contra los que está
escrita la app). Las columnas que agregan migraciones posteriores
(`profiles.push_enabled`, `profiles.your_thoughts`, `sources.user_id`) y la tabla
que crea una migración posterior (`user_articles`) se **omiten** a propósito para
que esas instrucciones posteriores sigan funcionando.

### A2. Cuatro migraciones base se omiten silenciosamente (nombres inválidos)
Las cuatro migraciones más antiguas se llaman `<timestamp>-<uuid>.sql` (guion en
lugar de guion bajo), por lo que la Supabase CLI las omite (`file name must match
pattern "<timestamp>_name.sql"`). Lo documenté en la migración base; esa migración
cubre los objetos de los que dependen las migraciones posteriores, así que la cadena
corre igual a pesar de esos archivos omitidos.

### A3. PL/pgSQL inválido: `GET DIAGNOSTICS token_found = FOUND`
**Archivo:** `supabase/migrations/20250803014201_...sql`
`FOUND` es un booleano especial de PL/pgSQL que se lee por asignación directa; **no**
es un ítem válido de `GET DIAGNOSTICS` (esos son `ROW_COUNT`, `PG_CONTEXT`, …). El
código original lanzaba `SQLSTATE 42601`. **Corrección:** `token_found := FOUND;`.

### A4. `WITH CHECK` en una política `SELECT`
**Archivo:** `supabase/migrations/20250820145106_...sql`
`CREATE POLICY ... FOR SELECT USING (true) WITH CHECK (false)` es ilegal — `WITH
CHECK` solo aplica a `INSERT`/`UPDATE` (`SQLSTATE 42601`). Una política SELECT es de
solo lectura. **Corrección:** eliminé la cláusula `WITH CHECK (false)`.

### A5. Creación duplicada de políticas en dos migraciones casi idénticas
**Archivo:** `supabase/migrations/20250820145136_...sql`
Esta migración vuelve a crear las mismas políticas de notificaciones/
`user_notifications`/`specialized-extraction` que `20250820145106` sin eliminarlas
antes, por lo que en un arranque limpio fallaba con `policy ... already exists`
(`SQLSTATE 42710`). **Corrección:** agregué `DROP POLICY IF EXISTS` antes de cada
`CREATE POLICY` (idempotente).

### A6. `ALTER FUNCTION ... SET search_path` sobre funciones inexistentes
**Archivo:** `supabase/migrations/20260421210205_...sql`
Un bloque de endurecimiento del linter hace ALTER a ~20 funciones, muchas de ellas
solo del entorno alojado (`setup_cron_extensions`, `get_week_start(date)`, plomería
de scraper/cron) que nunca se crean localmente, así que cada ALTER fallaba
(`SQLSTATE 42883`). **Corrección:** reescribí el bloque como un bucle `DO` que aplica
el mismo endurecimiento pero omite cualquier firma que no esté presente localmente
(`EXCEPTION WHEN undefined_function`). Sin cambio de comportamiento.

### A7. Los usuarios sembrados no podían iniciar sesión (columnas de token en NULL)
**Síntoma:** El login devolvía `500: Database error querying schema`; los logs de
auth mostraban `Scan error on column index 3, name "confirmation_token": converting
NULL to string is unsupported`.

**Causa:** `supabase/seed.sql` inserta directamente en `auth.users` sin asignar las
columnas de token de GoTrue. GoTrue las lee como strings de Go no anulables, así que
`NULL` rompe todo inicio de sesión con contraseña.

**Corrección:** sembrar `confirmation_token`, `recovery_token`,
`email_change_token_new`, `email_change_token_current`, `email_change`,
`phone_change`, `phone_change_token` y `reauthentication_token` como cadenas vacías
(`''`), y reflejarlo en el `ON CONFLICT DO UPDATE`. Con esto, los tres usuarios demo
inician sesión.

---

## B. Bugs de lógica de la aplicación (las 8 áreas del producto)

### B1. El dashboard canjeaba puntos del usuario equivocado y permitía saldos negativos
**Archivo:** `src/pages/Dashboard.tsx`

Dos bugs en `redeemPoints`:
- Actualizaba `leaderboard[0]?.id` (el usuario **mejor posicionado**) en lugar del
  usuario autenticado. Esto es lógicamente incorrecto y además lo rechaza
  silenciosamente la política RLS de `profiles` (`auth.uid() = id`), por lo que el
  canje nunca persistía — la UI mostraba un número menor que se revertía al recargar.
- No había límite inferior, así que el saldo podía quedar **negativo** — la consigna
  dice explícitamente "usar puntos de forma **segura**".

**Corrección:** canjea desde `profile.id` (el usuario autenticado) y valida el monto
a `1 .. saldo actual` (con el `disabled` correspondiente en el botón). Verifiqué que
el saldo ahora persiste en la BD y no puede bajar de 0.

### B2. Los títulos de los artículos se reemplazaban por marcadores
**Archivo:** `src/pages/TopicSelection.tsx`

Una función literalmente llamada `brokenExtractTitle()` ignoraba el artículo y
devolvía `"Article {index+1}"`, así que la lista mostraba "Article 1", "Article 2", …
en lugar de los títulos reales. **Corrección:** la reemplacé por `extractTitle()` que
devuelve `article.title` (con un respaldo razonable). La lista ahora muestra los
títulos reales.

### B3. Editar un post generado no guardaba
**Archivo:** `src/pages/GeneratedPosts.tsx`

`saveEdit` solo cerraba el diálogo y mostraba un toast de "Cambios guardados" — nunca
escribía en la base de datos, así que las ediciones se perdían al recargar.
**Corrección:** `saveEdit` ahora hace `UPDATE` de `posts.content` (RLS lo limita al
dueño), actualiza el estado local y muestra estados de carga/error. Verifiqué que el
contenido editado llega a la BD.

### B4. La vista previa programada nunca mostraba la imagen del artículo
**Archivo:** `src/pages/GeneratedPosts.tsx`

La vista previa leía `post.articles?.image_url`, pero la consulta y la columna real
son `imageurl` (sin guion bajo), así que el valor siempre era `undefined` y cada post
programado mostraba "Scheduled image unavailable". **Corrección:** leer
`post.articles?.imageurl`. La vista previa ahora muestra la imagen correcta, con el
título correcto del artículo y un enlace funcional para "abrir el artículo original".

### Áreas confirmadas como correctas
El guardado de preferencias del onboarding (`src/pages/Onboarding.tsx`), el guardado
de artículos seleccionados (`src/pages/TopicSelection.tsx`), la Edge Function falsa
(`supabase/functions/generate-posts/index.ts`), el manejo de auth/sesión y la página
de Perfil estaban correctos a la inspección y se verificaron funcionando de extremo a
extremo.

---

## Cómo lo probé

Entorno: Windows + Docker Desktop + Supabase CLI (`npx supabase`), `npm run dev` en
`http://localhost:8080`.

1. `npm install`, `supabase start`, `supabase db reset` → **termina sin errores**; el
   seed carga 3 usuarios, 3 perfiles, 4 artículos, 2 fuentes (verificado con `psql`).
2. `supabase functions serve` + `npm run dev`.
3. Recorrí el flujo completo en el navegador y contrasté la BD:
   - **Iniciar sesión** como Demo User A (auth devuelve un token válido).
   - **Onboarding**: cambié los temas → persistido como
     `["quantum computing","robotics"]` en `profiles.preferences`; sobrevive al
     recargar.
   - **Dashboard**: canjeé 25 pts → saldo 120 → 95 **solo en Demo User A** (B/C sin
     tocar), persistido en BD; canjear > saldo deshabilita el botón.
   - **Buscar Temas**: se muestran los títulos reales; seleccioné y guardé 2
     artículos → 2 filas en `user_articles`.
   - **Generar**: la Edge Function falsa creó un borrador (con el marcador
     "[Fake generation…]").
   - **Editar**: cambié el borrador → el nuevo contenido persistió en `posts.content`.
   - **Programar**: post → `status='scheduled'`, `scheduled_for` asignado.
   - **Vista previa programada**: muestra la imagen del artículo, el título y un
     enlace funcional al artículo original.
   - **Perfil**: muestra correo, nombre, puntos (95), preferencias y el estado falso
     de LinkedIn.

---

## Nota de configuración (formato de clave de la CLI)

La versión de la Supabase CLI que usé imprime una clave nueva tipo **Publishable**
(`sb_publishable_...`) en lugar del JWT `anon` heredado. La app lee
`VITE_SUPABASE_ANON_KEY`, y `@supabase/supabase-js` acepta ahí la clave publishable,
así que pega en `.env.local` la clave que imprima tu CLI (`anon` JWT *o*
`sb_publishable_...`) como `VITE_SUPABASE_ANON_KEY`.

---

## Qué mejoraría con más tiempo

- **Reemplazar las actualizaciones de puntos ad-hoc por un RPC atómico.** Canjear con
  un leer-modificar-escribir en el cliente puede tener condiciones de carrera. Una
  función `SECURITY DEFINER` (p. ej. `redeem_points(amount)`) que valide el saldo y
  decremente en una sola instrucción sería segura bajo concurrencia y dejaría la regla
  en la base de datos.
- **Limpiar el historial de migraciones.** El historial exportado arrastra mucho
  lastre del entorno alojado (archivos con guion omitidos, referencias a
  tablas/funciones que no existen localmente). Lo aplastaría en una sola migración de
  esquema limpia y revisable más el seed del reto.
- **UI optimista + React Query para posts/artículos/dashboard.** Las páginas del reto
  usan `useState` local + recargas manuales; moverlas al setup de React Query que ya
  existe en `useProfileData` daría caché, estados de carga/error consistentes y menos
  refetches completos.
- **Pruebas pequeñas para la Edge Function** (artículo encontrado / perfil encontrado
  / no autorizado) y un par de pruebas unitarias para la validación del canje y la
  extracción de títulos.
- **Mensaje de error más claro** si falta la clave en `.env.local` (el cliente ya
  lanza un error, pero un mensaje más amigable ayuda en la primera configuración).
