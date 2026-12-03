"""Capa de datos: invoca los objetos de base de datos de db/procedimientos.sql.

Cómo se reparte el trabajo (lo que pidió el profesor):
  * PROCEDIMIENTOS ALMACENADOS (CREATE PROCEDURE): todo lo que ESCRIBE (abrir caja,
    registrar una venta, guardar un producto...). Se ejecutan con CALL y devuelven sus
    resultados en parámetros INOUT (por ejemplo, el id creado o la entidad en JSON).
  * FUNCIONES (CREATE FUNCTION): solo CONSULTAS que devuelven datos. En PostgreSQL
    un procedimiento no puede devolver filas, por eso los listados son funciones.
  * TRIGGERS: reglas automáticas al insertar o modificar una tabla.

El código Python no escribe sentencias SQL de negocio: indica el nombre del objeto y sus
parámetros. Los valores viajan como parámetros enlazados (bind parameters), nunca
pegados al texto, así que no hay riesgo de SQL injection. Solo se puede invocar lo que
figura en la lista blanca de este archivo.

Los errores de negocio que lanza la base de datos (sp_error) llegan con el código en
MESSAGE, el texto para el usuario en DETAIL y el estado HTTP en HINT; aquí se
convierten en ApiError (respuesta JSON con ese estado).
"""

import json

from flask import current_app
from sqlalchemy import bindparam, column, func, literal, select, text
from sqlalchemy.dialects.postgresql import JSONB
from sqlalchemy.exc import DBAPIError
from sqlalchemy.sql.elements import BindParameter

from ..errors import ApiError
from ..extensions import db

# ------------------------------------------------------------------------------------
# 1. Lista blanca: solo se puede invocar lo que está aquí.
# ------------------------------------------------------------------------------------

# Procedimientos (escriben). Se ejecutan con CALL.
PROCEDIMIENTOS = frozenset(
    {
        # Seguridad y usuarios
        "sp_login_registrar",
        "sp_usuario_password",
        "sp_usuario_perfil",
        "sp_usuario_pin",
        "sp_usuario_crear",
        "sp_usuario_editar",
        "sp_usuario_desbloquear",
        "sp_usuario_estado",
        # Catálogo y stock
        "sp_marca_crear",
        "sp_producto_crear",
        "sp_producto_editar",
        "sp_stock_actualizar",
        # Promociones
        "sp_promocion_guardar",
        "sp_promocion_estado",
        # Autorizaciones, caja, ventas y devoluciones
        "sp_autorizacion_registrar",
        "sp_caja_abrir",
        "sp_caja_retiro",
        "sp_caja_cerrar",
        "sp_venta_registrar",
        "sp_venta_anular",
        "sp_devolucion_registrar",
        "sp_documento_guardar",
        # Tienda online y pedidos
        "sp_cuenta_registrar",
        "sp_cuenta_acceso",
        "sp_cuenta_google",
        "sp_cuenta_actualizar",
        "sp_codigo_registrar",
        "sp_codigo_fallido",
        "sp_codigo_usar",
        "sp_pedido_crear",
        "sp_pedido_boleta",
        "sp_pedidos_vencer",
        "sp_pedido_confirmar_pago",
        "sp_pedido_listo",
        "sp_pedido_entregar",
        "sp_pedido_cancelar",
        "sp_pedido_devolver",
        # Maestro de clientes e integración
        "sp_cliente_guardar",
        "sp_cliente_estado",
        "sp_lote_crear",
        "sp_lote_cerrar",
        "sp_lote_intentos",
        "sp_stage_cargar",
        "sp_stage_procesar",
        "sp_traza_registrar",
        "sp_socio_guardar",
        "sp_socio_entrada",
        "sp_socio_migrar",
        # Gestor documental y respaldo
        "sp_archivo_registrar",
        "sp_archivo_nube",
        "sp_archivo_borrar",
        "sp_respaldo_latido",
        # Datos mínimos de arranque
        "sp_seed_seguridad",
        "sp_admin_inicial",
    }
)

# Funciones de consulta y las columnas que devuelve cada una. Se piden por su nombre:
# SELECT cliente, total FROM sp_clientes_listar(...), nunca SELECT *.
_ARCHIVO = (
    "id", "ruta", "tipo", "formato", "serie", "numero", "fecha_emision", "cliente_documento",
    "cliente_nombre", "origen", "origen_codigo", "bytes", "sha256", "en_nube", "fecha_guardado",
)
COLUMNAS = {
    # Seguridad y usuarios
    "sp_sesion": ("usuario", "rol", "permisos", "huella"),
    "sp_login_datos": ("id", "password_hash"),
    "sp_usuario_credenciales": ("password_hash", "dni", "puede_autorizar"),
    "sp_usuarios_listar": ("usuario",),
    "sp_usuario_obtener": ("usuario",),
    "sp_roles_listar": ("rol",),
    # Catálogo
    "sp_familias_listar": ("familia",),
    "sp_marcas_listar": ("marca",),
    "sp_sku_preview": ("sku",),
    "sp_productos_listar": ("producto",),
    "sp_producto_obtener": ("producto",),
    # Promociones
    "sp_caja_cotizar": ("cotizacion",),
    "sp_promo_catalogo": ("tipos", "presets", "canales", "marcas", "familias"),
    "sp_promociones_listar": ("promociones", "resumen"),
    "sp_promocion_obtener": ("promocion",),
    "sp_promo_productos": ("producto",),
    # Autorizaciones y caja
    "sp_aut_catalogo": ("acciones", "motivos"),
    "sp_supervisores": ("supervisor",),
    "sp_autorizacion_preparar": (
        "supervisor_id", "supervisor_nombres", "pin_hash", "caja_id", "accion", "motivo", "comentario",
        "detalle", "venta_id", "monto",
    ),
    "sp_autorizaciones_listar": ("autorizacion",),
    "sp_mi_caja": ("caja",),
    "sp_cajas_mias": ("caja",),
    "sp_caja_detalle": ("caja",),
    "sp_cajas_control": ("cajas", "indicadores", "vendedores"),
    # Ventas, devoluciones y comprobantes
    "sp_pagos_catalogo": ("metodos_cobro", "metodos_pago", "proveedores_pos", "marcas_tarjeta", "tipos_tarjeta"),
    "sp_ventas_listar": ("ventas", "total"),
    "sp_ventas_vendedores": ("vendedor",),
    "sp_venta_obtener": ("venta",),
    "sp_devolucion_obtener": ("devolucion", "venta"),
    "sp_documento_datos": ("documento",),
    "sp_documentos_aceptados": ("documento",),
    "sp_archivos_huerfanos": ("ruta",),
    # Tienda online y pedidos
    "sp_tienda_catalogo": ("familias", "marcas"),
    "sp_tienda_inicio": ("banners", "ofertas", "ultimos", "mas_vendidos", "promociones"),
    "sp_tienda_buscar": ("productos", "total", "pages"),
    "sp_tienda_producto": ("producto", "llevalos_juntos", "misma_marca", "misma_familia"),
    "sp_tienda_carrito": ("carrito",),
    "sp_sedes": ("sede",),
    "sp_email_validar": ("email",),
    "sp_cuenta_login_datos": ("id", "password_hash"),
    "sp_codigo_vigente": ("id", "codigo_hash"),
    "sp_cuenta_obtener": ("cliente",),
    "sp_cuenta_pedidos": ("pedido",),
    "sp_pedido_seguimiento": ("pedido",),
    "sp_pedidos_listar": ("pedidos", "conteo", "sedes"),
    "sp_pedido_obtener": ("pedido",),
    "sp_pedido_devolucion_obtener": ("devolucion", "pedido", "codigo", "total"),
    # Reportes
    "sp_reporte_resumen": ("reporte",),
    "sp_reporte_inventario": ("reporte",),
    # Maestro de clientes e integración
    "sp_cliente_obtener": ("cliente",),
    "sp_cliente_buscar": ("cliente",),
    "sp_clientes_listar": ("cliente", "total"),
    "sp_clientes_resumen": ("origen", "total", "activos"),
    "sp_clientes_exportar": ("cliente", "total"),
    "sp_lote_obtener": ("lote",),
    "sp_lotes_listar": ("lote",),
    "sp_stage_listar": ("registro",),
    "sp_traza_listar": ("traza",),
    "sp_socios_listar": ("socio",),
    "sp_socio_config": ("socio",),
    # Gestor documental y respaldo
    "sp_respaldo_archivos": ("archivo",),
    "sp_respaldo_equipos": ("equipo",),
    "sp_comprobantes_arbol": ("anio", "mes", "dia", "tipo", "comprobantes", "archivos", "bytes", "en_nube"),
    "sp_archivo_obtener": _ARCHIVO,
    "sp_archivo_por_id": _ARCHIVO,
    "sp_comprobantes_listar": _ARCHIVO,
}

# Funciones que devuelven un solo valor.
FUNCIONES_VALOR = frozenset(
    {
        "sp_socio_por_clave",
        "sp_email_generar",
        "sp_denominaciones",
        "sp_pedido_comprobante_id",
        "sp_cuenta_devolucion_id",
        "sp_hay_administrador",
    }
)

# Claves que nunca se envían a la base de datos dentro de un JSON (contraseñas, PIN y
# credenciales): allí solo se guarda su hash, que se calcula en Python.
SECRETOS = frozenset({"password", "password_actual", "password_nueva", "pin", "credential"})

_ENTERO_MAX = 2**31 - 1


def disponibles():
    """Los procedimientos existen solo en PostgreSQL (Supabase)."""
    return db.engine.dialect.name == "postgresql"


def exigir():
    if not disponibles():
        raise ApiError(
            "requiere_postgresql",
            "Esta función usa procedimientos almacenados: configure DATABASE_URL con PostgreSQL (Supabase).",
            503,
        )


def json_param(valor):
    """Parámetro de tipo jsonb. Así se pasa una 'entidad' completa (un objeto o una lista)
    al procedimiento en un solo parámetro, en lugar de muchos parámetros sueltos."""
    return literal(json.loads(json.dumps(valor, default=str)), JSONB)


def entidad(datos):
    """El JSON de la petición como parámetro jsonb, sin contraseñas ni PIN."""
    if isinstance(datos, dict):
        datos = {k: v for k, v in datos.items() if k not in SECRETOS}
    return json_param(datos)


def texto(valor):
    """Valor de un JSON que va a un parámetro de texto (un número llega como texto)."""
    return None if valor is None else str(valor)


def cfg():
    """Configuración del negocio (variables de entorno) en un parámetro jsonb: así la base de
    datos aplica las mismas reglas sin valores fijos en el código."""
    c = current_app.config
    return json_param(
        {
            "zona": c.get("ZONA_HORARIA_HORAS", -5),
            "igv": c.get("IGV_RATE", 0.18),
            "login_max_intentos": c.get("LOGIN_MAX_INTENTOS", 5),
            "login_minutos_bloqueo": c.get("LOGIN_MINUTOS_BLOQUEO", 10),
            "pin_max_intentos": c.get("PIN_MAX_INTENTOS", 3),
            "pin_minutos_bloqueo": c.get("PIN_MINUTOS_BLOQUEO", 5),
            "pin_token_segundos": c.get("PIN_TOKEN_SEGUNDOS", 90),
            "limite_efectivo": c.get("LIMITE_EFECTIVO_CAJA", 1500),
            "fondo_maximo": c.get("CAJA_FONDO_MAXIMO", 5000),
            "cuadre_ciego": bool(c.get("CUADRE_CIEGO", True)),
            "pos_proveedor": c.get("POS_PROVEEDOR"),
            "devolucion_dias": c.get("DEVOLUCION_DIAS_MAX", 7),
            "imagen_max_kb": c.get("IMAGEN_MAX_KB", 1100),
            "pagoefectivo_horas": c.get("PAGOEFECTIVO_HORAS", 24),
        }
    )


# ------------------------------------------------------------------------------------
# 2. Ejecución y traducción de errores
# ------------------------------------------------------------------------------------


def _ejecutar(consulta, sesion, parametros=None):
    try:
        return sesion.execute(consulta, parametros or {})
    except DBAPIError as exc:
        if sesion is db.session:  # una conexión propia (engine.begin) se revierte sola
            sesion.rollback()
        diag = getattr(exc.orig, "diag", None)
        if getattr(exc.orig, "sqlstate", None) == "P0001" and diag is not None:
            pista = diag.message_hint or ""
            estado, extra = 409, None
            if pista.isdigit():
                estado = int(pista)
            elif pista.startswith("{"):  # {"http": 409, "extra": {...}}: la respuesta lleva datos
                datos = json.loads(pista)
                estado, extra = int(datos.get("http") or 409), datos.get("extra")
            raise ApiError(
                diag.message_primary or "error_negocio", diag.message_detail or "Operación no válida.", estado, extra
            ) from None
        raise


def _argumento(valor):
    """Un entero fuera del rango de PostgreSQL (integer) es un dato inválido, no un error interno."""
    if isinstance(valor, int) and not isinstance(valor, bool) and abs(valor) > _ENTERO_MAX:
        raise ApiError("datos_invalidos", "Un número enviado está fuera de rango.", 400)
    return valor


def error_diferido(resultado, clave="p_error"):
    """Algunos procedimientos guardan algo Y responden con error (p. ej. un intento fallido de
    inicio de sesión): devuelven el error en un parámetro INOUT. Se llama después del commit."""
    error = resultado.get(clave)
    if error:
        raise ApiError(error["codigo"], error["texto"], error["http"])


def no_encontrado():
    """Misma respuesta que una ruta inexistente (antes db.get_or_404)."""
    return ApiError("recurso_no_encontrado", "La ruta o recurso solicitado no existe.", 404)


# ------------------------------------------------------------------------------------
# 3. Procedimientos (escritura): CALL nombre(:p0, :p1, ...)
# ------------------------------------------------------------------------------------


def llamar(nombre, *args, sesion=None):
    """Ejecuta un procedimiento almacenado y devuelve sus parámetros de salida (INOUT)
    como dict, por ejemplo {"p_id": 15}. Si no tiene salidas devuelve {}."""
    if nombre not in PROCEDIMIENTOS:
        raise ValueError(f"Procedimiento no permitido: {nombre}")
    marcadores, parametros = [], []
    for i, arg in enumerate(args):
        clave = f"p{i}"
        marcadores.append(f":{clave}")
        if isinstance(arg, BindParameter):  # un json_param conserva su tipo jsonb
            parametros.append(bindparam(clave, arg.value, type_=arg.type))
        else:
            parametros.append(bindparam(clave, _argumento(arg)))
    # El nombre viene de la lista blanca; los valores van como parámetros enlazados.
    sentencia = text(f"CALL {nombre}({', '.join(marcadores)})").bindparams(*parametros)
    resultado = _ejecutar(sentencia, sesion or db.session)
    if not resultado.returns_rows:
        return {}
    fila = resultado.mappings().first()
    return dict(fila) if fila else {}


# ------------------------------------------------------------------------------------
# 4. Funciones (consulta): SELECT columna1, columna2 FROM nombre(...)
# ------------------------------------------------------------------------------------


def valor(nombre, *args, sesion=None):
    """Función que devuelve un solo valor."""
    if nombre not in FUNCIONES_VALOR:
        raise ValueError(f"Función no permitida: {nombre}")
    args = [a if isinstance(a, BindParameter) else _argumento(a) for a in args]
    return _ejecutar(select(getattr(func, nombre)(*args)), sesion or db.session).scalar()


def filas(nombre, *args, sesion=None):
    """Función que devuelve filas: lista de dicts (columna -> valor)."""
    if nombre not in COLUMNAS:
        raise ValueError(f"Función no permitida: {nombre}")
    args = [a if isinstance(a, BindParameter) else _argumento(a) for a in args]
    origen = getattr(func, nombre)(*args)
    consulta = select(*[column(c) for c in COLUMNAS[nombre]]).select_from(origen)
    return [dict(f) for f in _ejecutar(consulta, sesion or db.session).mappings().all()]


def fila(nombre, *args, sesion=None):
    resultado = filas(nombre, *args, sesion=sesion)
    return resultado[0] if resultado else None


def columna(nombre, campo, *args, sesion=None):
    """Lista con el valor de una columna de cada fila (p. ej. los jsonb de un listado)."""
    return [f[campo] for f in filas(nombre, *args, sesion=sesion)]


def uno(nombre, campo, *args):
    """El valor de una columna de la primera fila; 404 si la función no devuelve nada."""
    resultado = fila(nombre, *args)
    if not resultado or resultado.get(campo) is None:
        raise no_encontrado()
    return resultado[campo]
