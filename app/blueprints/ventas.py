"""Registro de ventas en tienda.

El código de venta se genera de forma correlativa (V-000001) al confirmarla.
Toda venta se registra en la caja abierta del cajero que la cobra.
Al registrar la venta se descuenta stock; al anularla se devuelve stock.
Ambos movimientos quedan registrados en `movimiento_stock` (traza interna de auditoría).

Medio de pago (como en una caja real de Lima): cada venta se cobra con UNO SOLO.
    efectivo  -> monto recibido y vuelto
    tarjeta   -> POS (POS_PROVEEDOR), débito/crédito y N° de operación del voucher
    yape/plin -> QR de la tienda, N° de operación de la app
En este proyecto el POS es de pruebas: la pantalla de caja muestra "inserte su tarjeta /
escanee el QR" y el cajero confirma el pago; el N° de operación lo genera ese POS simulado.
El API recibe `pagos` como lista con EXACTAMENTE un elemento y su monto es el total que
calcula la base de datos (no el que diga el navegador).

Precios: los fija la empresa (precio de lista y promociones vigentes). En caja no se
aplican descuentos manuales.

Toda la venta (cabecera, detalle, pago, stock y su traza) se registra en UNA transacción
dentro del procedimiento sp_venta_registrar. Después, fuera de esa transacción, se emite
el comprobante con la API de facturación.
"""

import re

from flask import Blueprint, current_app, jsonify, request
from flask_jwt_extended import jwt_required

from ..errors import ApiError
from ..extensions import db, limiter
from ..services import consulta_documento
from ..services import procedimientos as sp
from ..services import sunat as sunat_svc
from ..services.seguridad import huella_token
from .auth import require_permiso, tiene_permiso, usuario_actual

bp = Blueprint("ventas", __name__)


def _venta(venta_id):
    return sp.uno("sp_venta_obtener", "venta", venta_id)


@bp.get("/ventas")
@jwt_required()
def listar_ventas():
    """Historial con filtros y paginación.

    Parámetros: desde, hasta (AAAA-MM-DD, hora de Lima), estado, metodo_pago,
    usuario_id, q (código de venta, cliente o N° de operación), page, per_page.
    """
    require_permiso("ventas.ver")
    page = max(request.args.get("page", 1, type=int), 1)
    per_page = min(max(request.args.get("per_page", 20, type=int), 5), 100)
    datos = sp.fila(
        "sp_ventas_listar",
        request.args.get("desde"),
        request.args.get("hasta"),
        request.args.get("estado"),
        request.args.get("metodo_pago"),
        request.args.get("usuario_id", type=int),
        (request.args.get("q") or "").strip() or None,
        page,
        per_page,
        sp.cfg(),
    )
    total = datos["total"]
    return jsonify(ventas=datos["ventas"], page=page, per_page=per_page, total=total, pages=max(1, -(-total // per_page)))


@bp.get("/ventas/vendedores")
@jwt_required()
def vendedores():
    """Usuarios que registraron ventas (cajeros, para el filtro del historial)."""
    require_permiso("ventas.ver")
    return jsonify(vendedores=sp.columna("sp_ventas_vendedores", "vendedor"))


@bp.get("/ventas/<int:venta_id>")
@jwt_required()
def obtener_venta(venta_id):
    require_permiso("ventas.ver")
    return jsonify(venta=_venta(venta_id))


@bp.get("/ventas/config")
@jwt_required()
def config_caja():
    """Datos que la pantalla de caja necesita del servidor (sin valores fijos en el frontend)."""
    require_permiso("ventas.crear")
    cfg = current_app.config
    pagos = sp.fila("sp_pagos_catalogo")
    return jsonify(
        pos_proveedor=cfg.get("POS_PROVEEDOR"),
        marcas_tarjeta=pagos["marcas_tarjeta"],
        tipos_tarjeta=pagos["tipos_tarjeta"],
        igv=cfg.get("IGV_RATE"),
        consulta_documento=bool(cfg.get("CONSULTA_TOKEN")),
    )


@bp.get("/ventas/consulta-documento/<numero>")
@jwt_required()
@limiter.limit(lambda: current_app.config["LIMITE_CONSULTAS"])
def consultar_documento(numero):
    """Nombre del cliente: primero en nuestro maestro de clientes (incluye los recibidos del
    grupo pareado); si no está, en RENIEC (DNI) o SUNAT (RUC)."""
    require_permiso("ventas.crear")
    encontrado = sp.columna("sp_cliente_buscar", "cliente", None, numero)
    incompleto = bool(encontrado) and not encontrado[0].get("razon_social") and not encontrado[0].get("apellidos")
    if incompleto and current_app.config.get("CONSULTA_TOKEN"):
        try:
            return jsonify(consulta_documento.consultar(numero))
        except ApiError:
            pass
    if encontrado:
        c = encontrado[0]
        datos = {
            "documento": c["nro_documento"],
            "tipo": c["tipo_documento"],
            "nombre": c["nombre_completo"],
            "fuente": "CLIENTES",
            "nombres": c.get("nombres") if not c.get("razon_social") else None,
            "apellidos": c.get("apellidos") if not c.get("razon_social") else None,
            "direccion": c.get("direccion"),
        }
        consulta_documento.recordar(numero, datos)
        return jsonify(datos)
    return jsonify(consulta_documento.consultar(numero))


@bp.post("/ventas/cotizar")
@jwt_required()
def cotizar_venta():
    """Precios del carrito de caja con las promociones vigentes en tienda (sin registrar nada)."""
    require_permiso("ventas.crear")
    items = (request.get_json(silent=True) or {}).get("items") or []
    return jsonify(sp.fila("sp_caja_cotizar", sp.json_param(items))["cotizacion"])


@bp.post("/ventas")
@jwt_required()
def crear_venta():
    rol = require_permiso("ventas.crear")
    data = request.get_json(silent=True) or {}
    # Datos que el servidor consultó en RENIEC/SUNAT para ese documento (caché del servicio
    # externo). La base de datos decide si valen: solo si el cajero no cambió el nombre.
    documento = re.sub(r"\D", "", str(data.get("cliente_documento") or ""))
    verificados = consulta_documento.recordado(documento) if documento else None
    venta_id = sp.llamar(
        "sp_venta_registrar", usuario_actual()["id"], rol["id"], sp.entidad(data), sp.json_param(verificados), sp.cfg()
    )["p_venta_id"]
    db.session.commit()

    # Comprobante electrónico: si la API falla, la venta ya está registrada y queda pendiente de reintento.
    doc = sunat_svc.cargar("venta", venta_id)
    try:
        sunat_svc.emitir(doc)
        db.session.commit()
    except Exception as exc:  # no bloquear la venta por un fallo de facturación
        db.session.rollback()
        current_app.logger.error("Comprobante de %s no emitido: %s", doc.codigo, exc)
    return jsonify(venta=_venta(venta_id)), 201


@bp.post("/ventas/<int:venta_id>/comprobante")
@jwt_required()
def reintentar_comprobante(venta_id):
    """Reintenta la emisión del comprobante de una venta pendiente o con error."""
    require_permiso("caja.operar")
    doc = sunat_svc.cargar("venta", venta_id)
    if doc is None:
        raise sp.no_encontrado()
    if doc.estado_sunat not in ("aceptado", "no_aplica"):
        sunat_svc.emitir(doc)
        db.session.commit()
    return jsonify(venta=_venta(venta_id))


@bp.get("/ventas/<int:venta_id>/comprobante/<formato>")
@jwt_required()
def descargar_comprobante(venta_id, formato):
    """PDF, XML o CDR guardado en el gestor documental (no vuelve a consultar la API)."""
    require_permiso("ventas.ver")
    doc = sunat_svc.cargar("venta", venta_id)
    if doc is None:
        raise sp.no_encontrado()
    return sunat_svc.entregar(doc, doc.documento, formato)


@bp.post("/ventas/<int:venta_id>/anular")
@jwt_required()
def anular_venta(venta_id):
    """Dos caminos:
    - Supervisor de Caja / Administrador (permiso ventas.anular): anula desde su sesión.
    - Cajero: anula una venta de SU caja abierta con el PIN de un supervisor
      (`autorizacion_token`), sin salir de su sesión y sin hacer esperar a la cola.
    La anulación, la devolución del stock y el uso del token se hacen en sp_venta_anular.
    """
    rol = require_permiso("ventas.anular" if tiene_permiso("ventas.anular") else "caja.operar")
    data = request.get_json(silent=True) or {}
    resultado = sp.llamar(
        "sp_venta_anular", venta_id, usuario_actual()["id"], rol["id"], sp.entidad(data),
        huella_token(data.get("autorizacion_token")),
    )
    db.session.commit()
    return jsonify(venta=resultado["p_venta"])
