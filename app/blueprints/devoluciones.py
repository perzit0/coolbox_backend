"""Devoluciones de productos después de la compra, con nota de crédito electrónica.

Escenario real: el cliente vuelve con su boleta y devuelve uno o varios productos.
  - Se atiende en caja (el dinero sale de la caja abierta del cajero) y siempre con
    el PIN de un supervisor.
  - Solo ventas con boleta o factura aceptada por la SUNAT: la nota de crédito la modifica.
  - Plazo: DEVOLUCION_DIAS_MAX días desde la compra (política de la tienda, configurable).
  - Se puede devolver todo o parte, en una o varias devoluciones, sin superar lo vendido.
  - El importe es proporcional a lo cobrado: incluye promociones y el descuento global.
  - Reembolso por un medio que se usó en la venta (efectivo de la gaveta o extorno en el
    POS / app con su N° de operación), sin superar lo pagado por ese medio.
  - Cada producto vuelve al stock, o no (si llega con falla va a servicio técnico).
  - Nota de crédito: motivo 06 (devolución total) si devuelve toda la venta de una vez;
    07 (devolución por ítem) en los demás casos.

Todas esas reglas, el registro y el reingreso al stock están en el procedimiento
sp_devolucion_registrar. La nota de crédito se emite después con la API de facturación.
La anulación (POST /ventas/<id>/anular) sigue siendo para el mismo turno, con la caja abierta.
"""

from flask import Blueprint, current_app, jsonify, request
from flask_jwt_extended import jwt_required

from ..extensions import db
from ..services import procedimientos as sp
from ..services import sunat as sunat_svc
from ..services.seguridad import huella_token
from .auth import require_permiso, usuario_actual

bp = Blueprint("devoluciones", __name__)


def _documento(devolucion_id):
    doc = sunat_svc.cargar("devolucion", devolucion_id)
    if doc is None:
        raise sp.no_encontrado()
    return doc


@bp.post("/ventas/<int:venta_id>/devoluciones")
@jwt_required()
def crear_devolucion(venta_id):
    require_permiso("caja.operar")
    data = request.get_json(silent=True) or {}
    devolucion_id = sp.llamar(
        "sp_devolucion_registrar", venta_id, usuario_actual()["id"], sp.entidad(data),
        huella_token(data.get("autorizacion_token")), sp.cfg(),
    )["p_devolucion_id"]
    db.session.commit()

    # Nota de crédito: si la API falla, la devolución ya está registrada y queda pendiente de reintento.
    doc = sunat_svc.cargar("devolucion", devolucion_id)
    try:
        sunat_svc.emitir(doc)
        db.session.commit()
    except Exception as exc:  # no revertir la devolución por un fallo de facturación
        db.session.rollback()
        current_app.logger.error("Nota de crédito de %s no emitida: %s", doc.codigo, exc)
    datos = sp.fila("sp_devolucion_obtener", devolucion_id)
    return jsonify(devolucion=datos["devolucion"], venta=datos["venta"]), 201


@bp.post("/devoluciones/<int:devolucion_id>/comprobante")
@jwt_required()
def reintentar_nota(devolucion_id):
    """Reintenta la emisión de la nota de crédito pendiente o con error."""
    require_permiso("caja.operar")
    doc = _documento(devolucion_id)
    if doc.estado_sunat != "aceptado":
        sunat_svc.emitir(doc)
        db.session.commit()
    return jsonify(devolucion=sp.fila("sp_devolucion_obtener", devolucion_id)["devolucion"])


@bp.get("/devoluciones/<int:devolucion_id>/comprobante/<formato>")
@jwt_required()
def descargar_nota(devolucion_id, formato):
    """PDF, XML o CDR de la nota de crédito guardado en el gestor documental."""
    require_permiso("ventas.ver")
    return sunat_svc.entregar(
        _documento(devolucion_id), "nota_credito", formato, "La nota de crédito aún no está disponible."
    )
