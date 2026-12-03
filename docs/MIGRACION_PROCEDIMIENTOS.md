# Migración a procedimientos almacenados (v7.0)

Apoyo de estudio para defender el proyecto COOLBOX (Programación Aplicada III, UNFV).

## Idea central

La lógica de datos vive en PostgreSQL (Supabase), en `db/procedimientos.sql`. El backend
Flask **solo llama**: valida el token y el permiso, invoca el objeto de la base de datos con
parámetros enlazados, llama a una API externa si hace falta y vuelve a llamar a la base para
guardar el resultado.

| Tipo de objeto | Para qué | Cómo lo llama Python |
|---|---|---|
| `PROCEDURE` | Todo lo que **escribe** (abrir caja, registrar venta, guardar producto...). Devuelve resultados en parámetros `INOUT`. | `sp.llamar("sp_x", ...)` → `CALL sp_x(:p0, :p1...)` |
| `FUNCTION` | **Consultas** (listados, búsquedas, reportes). Un procedimiento no puede devolver filas. | `sp.filas / sp.fila / sp.columna / sp.valor` → `SELECT col1, col2 FROM sp_x(...)` |
| `TRIGGER` | Reglas automáticas: código correlativo (V-, C-, D-, P-, DW-), normalización del maestro, cada comprador pasa al maestro de clientes. | Nadie: se disparan solos. |

Reglas que se cumplen en todo el archivo:

- Nunca "SELECT con asterisco" ni count con asterisco (se usa `count(1)` o `count(columna)`).
- Cargas masivas por conjuntos: `INSERT ... SELECT`, `UPDATE ... FROM`, `MERGE`, tablas
  temporales `ON COMMIT DROP`. Ejemplo: `sp_stock_mover` mueve el stock de toda una venta en
  una sola sentencia; `sp_stage_procesar` carga la integración con tabla temporal + `MERGE`.
- Una entidad completa viaja en **un** parámetro `jsonb` (`sp.entidad(data)`).
- Lista blanca: Python solo puede invocar los nombres de `app/services/procedimientos.py`
  (`PROCEDIMIENTOS`, `COLUMNAS`, `FUNCIONES_VALOR`). Los objetos internos (`sp_stock_mover`,
  `sp_autorizacion_consumir`, `sp_cotizar`...) solo los llaman otros procedimientos.
- Errores de negocio: `sp_error(codigo, texto, http)` → Python responde `{"error", "detail"}`
  con ese estado HTTP. Si hay que **guardar algo y además responder error** (intento de login
  fallido, PIN incorrecto) el procedimiento devuelve el error en `p_error` ("error diferido"):
  Python confirma la transacción y luego responde el error.
- Hora del negocio: `sp_ahora()` (las pruebas pueden fijarla; en producción es `now()`).
- Configuración (IGV, zona horaria, límites de caja, PIN...) se lee del entorno y viaja en un
  `jsonb` `p_cfg` (`sp.cfg()`): no hay valores fijos en el código.

## Transacción de una venta

`sp_venta_registrar` hace en **una sola transacción**: caja abierta del día → validación del
cliente e ítems → bloqueo de los productos (`FOR UPDATE`, en orden de id) → precios con
promociones (`sp_cotizar`) → IGV → validación del único pago → cabecera, pago, detalle →
salida de stock con su traza (`sp_stock_mover`). Si algo falla no queda nada a medias. El
navegador solo envía `producto_id` y `cantidad`; el precio lo calcula la base. Prueba de
concurrencia: 10 ventas simultáneas de un producto con stock 3 → 3 ventas, 7 rechazadas, stock 0.

## Qué quedó en Python y por qué

| En Python | Motivo |
|---|---|
| Firma y validación del JWT (`flask_jwt_extended`) | Es el protocolo HTTP de la sesión. La huella `sv` y los permisos sí se leen de la base en **cada** petición (`sp_sesion`). |
| Hash de contraseñas, PIN y códigos (werkzeug) y su política | El texto en claro nunca se envía a la base de datos; allí solo se guarda el hash. El conteo de intentos y bloqueos está en SQL. |
| Tokens y números aleatorios (PIN de un solo uso, clave temporal, código por correo, CIP de PagoEfectivo) | Se generan con `secrets`; la base guarda la huella SHA-256 del token. |
| Cifrado Fernet del token de las empresas | Clave del servidor (`services/cifrado.py`). |
| Llamadas HTTP: API de facturación (SUNAT), RENIEC/SUNAT (Decolecta), J2F y otras empresas, Supabase Storage, Google, correo | La base no hace HTTP. Los datos del comprobante los arma `sp_documento_datos` y el resultado lo guarda `sp_documento_guardar`. |
| Archivos (PDF, XML, CDR) en la carpeta local | Disco del servidor; el índice y su huella están en la base (`sp_archivo_registrar`). |
| Límite de peticiones (rate limiter), CORS, cabeceras de seguridad | Capa HTTP. |
| `db.create_all()` y migraciones ligeras (`services/schema.py`) | Las tablas nacen de `app/models*.py` (el plano de las tablas, sin lógica). |

## Seguridad de la base

- RLS activo en todas las tablas (la API REST de Supabase no lee ni escribe nada).
- `REVOKE EXECUTE` a `PUBLIC`, `anon` y `authenticated` en todas las rutinas `sp_`/`tg_`:
  solo el backend (dueño de los objetos) las ejecuta.
- Todo valor viaja como parámetro enlazado (probado: una búsqueda `' OR 1=1; DROP TABLE...`
  devuelve 0 resultados y no rompe nada).

## Endpoint → objeto de base de datos

Todos los endpoints del personal validan la sesión con `sp_sesion` (usuario, rol y permiso
leídos de la base en cada petición); no se repite en la tabla.

| Endpoint | Procedimientos / funciones |
|---|---|
| POST /api/auth/login | `sp_login_datos`, `sp_login_registrar` |
| POST /api/auth/seleccionar-rol | `sp_sesion` (exige rol asignado y usuario activo) |
| POST /api/auth/liberar-rol | `sp_sesion` |
| GET /api/auth/me | `sp_sesion` |
| POST /api/auth/cambiar-password | `sp_usuario_credenciales`, `sp_usuario_password` |
| PATCH /api/auth/perfil | `sp_usuario_perfil` |
| PUT /api/auth/pin | `sp_usuario_credenciales`, `sp_usuario_pin` |
| GET /api/autorizaciones/catalogo | `sp_aut_catalogo` |
| GET /api/autorizaciones/supervisores | `sp_supervisores` |
| POST /api/autorizaciones | `sp_autorizacion_preparar`, `sp_autorizacion_registrar` |
| GET /api/autorizaciones | `sp_aut_catalogo`, `sp_autorizaciones_listar` |
| GET /api/cajas/mi-caja | `sp_mi_caja` |
| POST /api/cajas/abrir | `sp_caja_abrir` |
| POST /api/cajas/retiro | `sp_caja_retiro` |
| GET /api/cajas/denominaciones | `sp_denominaciones` |
| POST /api/cajas/cerrar | `sp_caja_cerrar` |
| GET /api/cajas/mis-cajas | `sp_cajas_mias` |
| GET /api/cajas/<int:caja_id> | `sp_caja_detalle` |
| GET /api/cajas | `sp_cajas_control` |
| GET /api/comprobantes/resumen | `sp_comprobantes_arbol`, `sp_respaldo_equipos` |
| GET /api/comprobantes | `sp_comprobantes_listar` |
| GET /api/comprobantes/archivos/<int:archivo_id> | `sp_archivo_por_id` |
| POST /api/comprobantes/archivos/<int:archivo_id>/verificar | `sp_archivo_por_id` |
| POST /api/comprobantes/sincronizar | `sp_archivo_nube`, `sp_archivo_obtener`, `sp_archivos_huerfanos`, `sp_comprobantes_listar` |
| POST /api/ventas/<int:venta_id>/devoluciones | `sp_devolucion_obtener`, `sp_devolucion_registrar`, `sp_documento_datos`, `sp_documento_guardar` |
| POST /api/devoluciones/<int:devolucion_id>/comprobante | `sp_devolucion_obtener`, `sp_documento_datos`, `sp_documento_guardar` |
| GET /api/devoluciones/<int:devolucion_id>/comprobante/<formato> | `sp_documento_datos` |
| GET /api/integracion/estructura | — (formato del API, sin datos) |
| GET /api/integracion/clientes | `sp_clientes_exportar` |
| GET /api/integracion/clientes/<tipo>/<numero> | `sp_cliente_buscar` |
| POST /api/integracion/clientes | `sp_stage_listar` |
| GET /api/integracion/socios | `sp_socios_listar` (vía services/integracion.py) |
| POST /api/integracion/socios | `sp_socio_guardar`, `sp_socio_entrada` |
| PATCH /api/integracion/socios/<int:socio_id> | `sp_socio_guardar` |
| POST /api/integracion/socios/<int:socio_id>/clave-entrante | `sp_socio_entrada` |
| GET /api/integracion/socios/<int:socio_id>/estado | `sp_socio_config`, `sp_lotes_listar` |
| POST /api/integracion/socios/<int:socio_id>/probar | `sp_socio_config`, `sp_traza_registrar` |
| POST /api/integracion/socios/<int:socio_id>/importar | `sp_lote_crear`, `sp_traza_registrar`, `sp_stage_cargar`, `sp_stage_procesar` (tabla temporal + MERGE), `sp_lote_cerrar` |
| POST /api/integracion/socios/<int:socio_id>/importar-archivo | `sp_lote_crear`, `sp_stage_cargar`, `sp_stage_procesar` |
| GET /api/integracion/lotes | `sp_lotes_listar` |
| GET /api/integracion/lotes/<int:lote_id> | `sp_lote_obtener`, `sp_stage_listar` |
| GET /api/integracion/traza | `sp_traza_listar` |
| GET /api/maestro-clientes | `sp_clientes_listar` |
| GET /api/maestro-clientes/resumen | `sp_clientes_resumen` |
| GET /api/maestro-clientes/consulta/<numero> | `sp_cliente_buscar` |
| GET /api/maestro-clientes/<int:cliente_id> | `sp_cliente_obtener` |
| POST /api/maestro-clientes | `sp_cliente_guardar`, `sp_cliente_obtener` |
| PUT /api/maestro-clientes/<int:cliente_id> | `sp_cliente_guardar`, `sp_cliente_obtener` |
| POST /api/maestro-clientes/<int:cliente_id>/estado | `sp_cliente_estado`, `sp_cliente_obtener` |
| GET /api/pedidos-online | `sp_pedidos_listar`, `sp_pedidos_vencer` |
| GET /api/pedidos-online/<int:pid> | `sp_pedido_obtener` |
| POST /api/pedidos-online/<int:pid>/confirmar-pago | `sp_documento_guardar`, `sp_pedido_boleta`, `sp_pedido_confirmar_pago`, `sp_pedido_obtener` |
| POST /api/pedidos-online/<int:pid>/listo | `sp_pedido_listo` |
| POST /api/pedidos-online/<int:pid>/entregar | `sp_pedido_entregar` |
| POST /api/pedidos-online/<int:pid>/cancelar | `sp_documento_datos`, `sp_documento_guardar`, `sp_pedido_cancelar`, `sp_pedido_obtener` |
| POST /api/pedidos-online/<int:pid>/comprobante/<tipo> | `sp_documento_datos`, `sp_documento_guardar`, `sp_pedido_boleta`, `sp_pedido_comprobante_id`, `sp_pedido_obtener` |
| GET /api/pedidos-online/<int:pid>/comprobante/<tipo>/<formato> | `sp_documento_datos`, `sp_pedido_comprobante_id`, `sp_pedido_obtener` |
| POST /api/pedidos-online/<int:pid>/devoluciones | `sp_documento_datos`, `sp_documento_guardar`, `sp_pedido_devolucion_obtener`, `sp_pedido_devolver` |
| POST /api/pedidos-online/devoluciones/<int:did>/comprobante | `sp_documento_datos`, `sp_documento_guardar`, `sp_pedido_devolucion_obtener` |
| GET /api/pedidos-online/devoluciones/<int:did>/comprobante/<formato> | `sp_documento_datos`, `sp_pedido_devolucion_obtener` |
| GET /api/familias | `sp_familias_listar` |
| GET /api/marcas | `sp_marcas_listar` |
| POST /api/marcas | `sp_marca_crear` |
| GET /api/productos/sku-preview | `sp_sku_preview` |
| GET /api/productos | `sp_productos_listar` |
| GET /api/productos/<int:producto_id> | `sp_producto_obtener` |
| POST /api/productos | `sp_producto_crear` |
| PATCH /api/productos/<int:producto_id> | `sp_producto_editar` |
| POST /api/productos/<int:producto_id>/stock | `sp_stock_actualizar` |
| GET /api/promociones/tipos | `sp_promo_catalogo` |
| GET /api/promociones | `sp_promociones_listar` |
| GET /api/promociones/<int:pid> | `sp_promocion_obtener` |
| POST /api/promociones | `sp_promocion_guardar` |
| PUT /api/promociones/<int:pid> | `sp_promocion_guardar` |
| POST /api/promociones/<int:pid>/<accion> | `sp_promocion_estado` |
| GET /api/promociones/productos | `sp_promo_productos` |
| GET /api/reportes/resumen | `sp_reporte_resumen` |
| GET /api/reportes/inventario | `sp_reporte_inventario` |
| GET /api/respaldo/comprobantes | `sp_respaldo_archivos` |
| GET /api/respaldo/comprobantes/<int:archivo_id> | `sp_archivo_por_id` |
| POST /api/respaldo/latido | `sp_respaldo_latido` |
| POST /api/respaldo/devolver | `sp_archivo_obtener` |
| GET /api/roles | `sp_roles_listar` |
| GET /api/tienda/config | — (configuración del entorno) |
| GET /api/tienda/catalogo | `sp_tienda_catalogo` |
| GET /api/tienda/inicio | `sp_tienda_inicio` |
| GET /api/tienda/productos | `sp_tienda_buscar` |
| GET /api/tienda/productos/<sku> | `sp_tienda_producto` |
| POST /api/tienda/carrito | `sp_tienda_carrito` |
| GET /api/tienda/sedes | `sp_sedes` |
| POST /api/clientes/registro | `sp_cuenta_registrar`, `sp_email_validar` |
| POST /api/clientes/consulta-dni | — (API externa RENIEC, sin base de datos) |
| POST /api/clientes/login | `sp_cuenta_acceso`, `sp_cuenta_login_datos` |
| POST /api/clientes/google | `sp_cuenta_google` |
| POST /api/clientes/codigo | `sp_codigo_registrar`, `sp_email_validar` |
| POST /api/clientes/codigo/verificar | `sp_codigo_fallido`, `sp_codigo_usar`, `sp_codigo_vigente` |
| GET /api/clientes/me | `sp_cuenta_obtener` |
| PUT /api/clientes/me | `sp_cuenta_actualizar` |
| GET /api/clientes/me/pedidos | `sp_cuenta_obtener`, `sp_cuenta_pedidos` |
| POST /api/tienda/pedidos | `sp_documento_guardar`, `sp_pedido_boleta`, `sp_pedido_crear`, `sp_pedido_obtener` |
| GET /api/tienda/pedidos/<codigo> | `sp_pedido_seguimiento` |
| GET /api/clientes/me/pedidos/<codigo>/comprobante/<tipo>/<formato> | `sp_cuenta_obtener`, `sp_documento_datos`, `sp_pedido_comprobante_id` |
| GET /api/clientes/me/pedidos/<codigo>/devoluciones/<int:did>/<formato> | `sp_cuenta_devolucion_id`, `sp_cuenta_obtener`, `sp_documento_datos` |
| GET /api/usuarios | `sp_usuarios_listar` |
| GET /api/usuarios/<int:usuario_id> | `sp_usuario_obtener` |
| GET /api/usuarios/preview-email | `sp_email_generar` |
| POST /api/usuarios | `sp_usuario_crear` |
| PATCH /api/usuarios/<int:usuario_id> | `sp_usuario_editar` |
| POST /api/usuarios/<int:usuario_id>/reset-password | `sp_usuario_password` |
| POST /api/usuarios/<int:usuario_id>/desbloquear | `sp_usuario_desbloquear` |
| DELETE /api/usuarios/<int:usuario_id> | `sp_usuario_estado` |
| POST /api/usuarios/<int:usuario_id>/activar | `sp_usuario_estado` |
| GET /api/ventas | `sp_ventas_listar` |
| GET /api/ventas/vendedores | `sp_ventas_vendedores` |
| GET /api/ventas/<int:venta_id> | `sp_venta_obtener` |
| GET /api/ventas/config | `sp_pagos_catalogo` |
| GET /api/ventas/consulta-documento/<numero> | `sp_cliente_buscar` |
| POST /api/ventas/cotizar | `sp_caja_cotizar` |
| POST /api/ventas | `sp_documento_datos`, `sp_documento_guardar`, `sp_venta_obtener`, `sp_venta_registrar` |
| POST /api/ventas/<int:venta_id>/comprobante | `sp_documento_datos`, `sp_documento_guardar`, `sp_venta_obtener` |
| GET /api/ventas/<int:venta_id>/comprobante/<formato> | `sp_documento_datos` |
| POST /api/ventas/<int:venta_id>/anular | `sp_venta_anular` |

## Módulos de `db/procedimientos.sql`

1. Utilidades · 2. Seguridad (usuarios, roles, sesión, login) · 3. Catálogo y stock ·
4. Promociones (motor de precios) · 5. Autorizaciones con PIN · 6. Caja · 7. Ventas y
devoluciones · 8. Comprobantes electrónicos · 9. Tienda online · 10. Pedidos online ·
11. Reportes · 12. Maestro de clientes · 13. Integración (stage + MERGE) · 14. Gestor
documental · 15. Triggers · 16. Datos mínimos de arranque · 17. Seguridad de Supabase.

Desde v7.0 el sistema requiere PostgreSQL (Supabase); SQLite ya no sirve para ejecutarlo.
