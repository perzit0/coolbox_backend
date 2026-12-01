"""Capa de datos: invoca los objetos de base de datos de db/procedimientos.sql.

Cómo se reparte el trabajo (lo que pidió el profesor):
  * PROCEDIMIENTOS ALMACENADOS (CREATE PROCEDURE): todo lo que ESCRIBE (insertar,
    actualizar, cargar la integración). Se ejecutan con CALL y devuelven sus resultados
    en parámetros INOUT (por ejemplo, el id creado).
  * FUNCIONES (CREATE FUNCTION): solo CONSULTAS que devuelven datos. En PostgreSQL
    un procedimiento no puede devolver filas, por eso los listados son funciones.
  * TRIGGERS: reglas automáticas al insertar o modificar una tabla.

El código Python no escribe sentencias SQL de negocio: indica el nombre del objeto y sus
parámetros. Los valores viajan como parámetros enlazados (bind parameters), nunca
pegados al texto, así que no hay riesgo de SQL injection.

Los errores de negocio que lanza la base de datos (sp_error) llegan con el código en
MESSAGE, el texto para el usuario en DETAIL y el estado HTTP en HINT; aquí se
convierten en ApiError (respuesta JSON con ese estado).
"""

import json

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
        "sp_pedido_devolver",
        "sp_archivo_registrar",
        "sp_archivo_nube",
        "sp_archivo_borrar",
        "sp_respaldo_latido",
    }
)

# Funciones de consulta y las columnas que devuelve cada una. Se piden por su nombre:
# SELECT cliente, total FROM sp_clientes_listar(...), nunca SELECT *.
_ARCHIVO = (
    "id", "ruta", "tipo", "formato", "serie", "numero", "fecha_emision", "cliente_documento",
    "cliente_nombre", "origen", "origen_codigo", "bytes", "sha256", "en_nube", "fecha_guardado",
)
COLUMNAS = {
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
    "sp_respaldo_archivos": ("archivo",),
    "sp_respaldo_equipos": ("equipo",),
    "sp_comprobantes_arbol": ("anio", "mes", "dia", "tipo", "comprobantes", "archivos", "bytes", "en_nube"),
    "sp_archivo_obtener": _ARCHIVO,
    "sp_archivo_por_id": _ARCHIVO,
    "sp_comprobantes_listar": _ARCHIVO,
}

# Funciones que devuelven un solo valor.
FUNCIONES_VALOR = frozenset({"sp_socio_por_clave"})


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
            estado = int(diag.message_hint) if (diag.message_hint or "").isdigit() else 409
            raise ApiError(
                diag.message_primary or "error_negocio", diag.message_detail or "Operación no válida.", estado
            ) from None
        raise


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
            parametros.append(bindparam(clave, arg))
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
    return _ejecutar(select(getattr(func, nombre)(*args)), sesion or db.session).scalar()


def filas(nombre, *args, sesion=None):
    """Función que devuelve filas: lista de dicts (columna -> valor)."""
    if nombre not in COLUMNAS:
        raise ValueError(f"Función no permitida: {nombre}")
    origen = getattr(func, nombre)(*args)
    consulta = select(*[column(c) for c in COLUMNAS[nombre]]).select_from(origen)
    return [dict(f) for f in _ejecutar(consulta, sesion or db.session).mappings().all()]


def fila(nombre, *args, sesion=None):
    resultado = filas(nombre, *args, sesion=sesion)
    return resultado[0] if resultado else None


def columna(nombre, campo, *args, sesion=None):
    """Lista con el valor de una columna de cada fila (p. ej. los jsonb de un listado)."""
    return [f[campo] for f in filas(nombre, *args, sesion=sesion)]
