"""Pedidos de la tienda online para el personal de la sede (recojo en tienda).

GET  /api/pedidos-online?estado=&sede=&q=&desde=&hasta=
GET  /api/pedidos-online/<id>
POST /api/pedidos-online/<id>/confirmar-pago   (PagoEfectivo pagado)
POST /api/pedidos-online/<id>/listo            (preparado para recojo)
POST /api/pedidos-online/<id>/entregar         {nro_documento}  (se valida el documento del comprador)
POST /api/pedidos-online/<id>/cancelar         {motivo}         (el stock vuelve al inventario)
POST /api/pedidos-online/<id>/comprobante/<tipo>            (reintenta boleta o nota de crédito)
GET  /api/pedidos-online/<id>/comprobante/<tipo>/<formato>  (PDF o XML guardado localmente)
POST /api/pedidos-online/<id>/devoluciones                  (devolución después de la entrega)
POST /api/pedidos-online/devoluciones/<id>/comprobante      (reintenta su nota de crédito)
GET  /api/pedidos-online/devoluciones/<id>/comprobante/<formato>

Comprobantes: la boleta se emite cuando el pedido queda pagado. Si un pedido pagado se cancela
(no se entregó), se emite una nota de crédito por anulación de la operación.

Devoluciones: un pedido ya entregado se puede devolver (todo o parte) dentro de
DEVOLUCION_DIAS_MAX días desde la entrega, con el PIN de un supervisor. El registro, el uso
del PIN y el reingreso al stock los hace el procedimiento almacenado sp_pedido_devolver; el
dinero se extorna al mismo medio de pago y se emite la nota de crédito que modifica la boleta.
"""

from flask import Blueprint, current_app, jsonify, request
from flask_jwt_extended import jwt_required

from ..errors import ApiError
from ..extensions import db
from ..services import procedimientos as sp
from ..services import sunat as sunat_svc
from ..services.seguridad import huella_token
from .auth import require_permiso, usuario_actual
from .tienda import emitir_boleta_pedido

bp = Blueprint("pedidos_online", __name__)
PERMISO = "pedidos.gestionar"


def _pedido(pid):
    return sp.fila("sp_pedido_obtener", pid)["pedido"]


def _emitir(doc):
    """Emite el comprobante; si falla, el pedido ya cambió de estado y queda para reintentar."""
    try:
        sunat_svc.emitir(doc)
        db.session.commit()
    except Exception as exc:
        db.session.rollback()
        current_app.logger.error("Comprobante %s no emitido: %s", doc.codigo, exc)
    return doc


@bp.get("/pedidos-online")
@jwt_required()
def listar():
    require_permiso(PERMISO)
    # Los pedidos PagoEfectivo con el CIP vencido se cancelan y su stock vuelve.
    sp.llamar("sp_pedidos_vencer")
    db.session.commit()
    datos = sp.fila(
        "sp_pedidos_listar",
        request.args.get("estado"),
        request.args.get("sede", type=int),
        (request.args.get("q") or "").strip() or None,
        request.args.get("desde"),
        request.args.get("hasta"),
        sp.cfg(),
    )
    return jsonify(pedidos=datos["pedidos"], conteo=datos["conteo"], sedes=datos["sedes"])


@bp.get("/pedidos-online/<int:pid>")
@jwt_required()
def obtener(pid):
    require_permiso(PERMISO)
    return jsonify(pedido=_pedido(pid))


@bp.post("/pedidos-online/<int:pid>/confirmar-pago")
@jwt_required()
def confirmar_pago(pid):
    require_permiso(PERMISO)
    mensaje = sp.llamar("sp_pedido_confirmar_pago", pid)["p_mensaje"]
    db.session.commit()
    emitir_boleta_pedido(pid)
    return jsonify(pedido=_pedido(pid), mensaje=mensaje)


@bp.post("/pedidos-online/<int:pid>/listo")
@jwt_required()
def listo(pid):
    require_permiso(PERMISO)
    resultado = sp.llamar("sp_pedido_listo", pid)
    db.session.commit()
    return jsonify(pedido=resultado["p_pedido"], mensaje=resultado["p_mensaje"])


@bp.post("/pedidos-online/<int:pid>/entregar")
@jwt_required()
def entregar(pid):
    require_permiso(PERMISO)
    resultado = sp.llamar("sp_pedido_entregar", pid, usuario_actual()["id"], sp.entidad(request.get_json(silent=True) or {}))
    db.session.commit()
    return jsonify(pedido=resultado["p_pedido"], mensaje=resultado["p_mensaje"])


@bp.post("/pedidos-online/<int:pid>/cancelar")
@jwt_required()
def cancelar(pid):
    require_permiso(PERMISO)
    resultado = sp.llamar("sp_pedido_cancelar", pid, usuario_actual()["id"], sp.entidad(request.get_json(silent=True) or {}))
    db.session.commit()
    mensaje = resultado["p_mensaje"]
    # Con boleta emitida, la anulación ante SUNAT se hace con nota de crédito.
    if resultado["p_nota_id"]:
        nota = _emitir(sunat_svc.cargar("pedido_comprobante", resultado["p_nota_id"]))
        mensaje += (
            " Se emitió la nota de crédito."
            if nota.estado_sunat == "aceptado"
            else " La nota de crédito quedó pendiente: reintente desde el pedido."
        )
    return jsonify(pedido=_pedido(pid), mensaje=mensaje)


@bp.post("/pedidos-online/<int:pid>/comprobante/<tipo>")
@jwt_required()
def reintentar_comprobante(pid, tipo):
    require_permiso(PERMISO)
    pedido = _pedido(pid)
    if tipo == "boleta" and pedido["estado"] in ("pagado", "listo", "entregado"):
        emitir_boleta_pedido(pid)
    else:
        doc = sunat_svc.cargar("pedido_comprobante", sp.valor("sp_pedido_comprobante_id", pid, None, None, tipo))
        if not doc:
            raise ApiError("comprobante_no_encontrado", "El pedido no tiene ese comprobante.", 404)
        if doc.estado_sunat != "aceptado":
            _emitir(doc)
    return jsonify(pedido=_pedido(pid))


@bp.get("/pedidos-online/<int:pid>/comprobante/<tipo>/<formato>")
@jwt_required()
def descargar_comprobante(pid, tipo, formato):
    require_permiso(PERMISO)
    _pedido(pid)  # 404 si el pedido no existe
    doc = sunat_svc.cargar("pedido_comprobante", sp.valor("sp_pedido_comprobante_id", pid, None, None, tipo))
    return sunat_svc.entregar(doc, doc.documento if doc else None, formato)


# ------------------------------------------------------------------ devoluciones después de la entrega


def _devolucion(did):
    datos = sp.fila("sp_pedido_devolucion_obtener", did)
    if not datos:
        raise sp.no_encontrado()
    return datos


@bp.post("/pedidos-online/<int:pid>/devoluciones")
@jwt_required()
def devolver(pid):
    require_permiso(PERMISO)
    data = request.get_json(silent=True) or {}
    items = data.get("items")
    devolucion_id = sp.llamar(
        "sp_pedido_devolver",
        pid,
        usuario_actual()["id"],
        huella_token(data.get("autorizacion_token")),
        sp.texto(data.get("motivo")),
        str(data.get("metodo_reembolso") or "").strip().lower(),
        sp.texto(data.get("nro_operacion")),
        sp.json_param(items if isinstance(items, list) else []),
        sp.cfg(),
    )["p_devolucion_id"]
    db.session.commit()  # devolución, stock y uso del PIN en la misma transacción
    nota = _emitir(sunat_svc.cargar("pedido_devolucion", devolucion_id))
    datos = _devolucion(devolucion_id)
    return (
        jsonify(
            pedido=datos["pedido"],
            devolucion=datos["devolucion"],
            mensaje=(
                f"Devolución {datos['codigo']} registrada por S/ {datos['total']}. "
                + (
                    "Se emitió la nota de crédito."
                    if nota.estado_sunat == "aceptado"
                    else "La nota de crédito quedó pendiente: reintente desde el pedido."
                )
            ),
        ),
        201,
    )


@bp.post("/pedidos-online/devoluciones/<int:did>/comprobante")
@jwt_required()
def reintentar_nota_devolucion(did):
    require_permiso(PERMISO)
    _devolucion(did)  # 404 si no existe
    doc = sunat_svc.cargar("pedido_devolucion", did)
    if doc.estado_sunat != "aceptado":
        _emitir(doc)
    datos = _devolucion(did)
    return jsonify(pedido=datos["pedido"], devolucion=datos["devolucion"])


@bp.get("/pedidos-online/devoluciones/<int:did>/comprobante/<formato>")
@jwt_required()
def descargar_nota_devolucion(did, formato):
    require_permiso(PERMISO)
    _devolucion(did)  # 404 si no existe
    return sunat_svc.entregar(
        sunat_svc.cargar("pedido_devolucion", did), "nota_credito", formato, "La nota de crédito aún no está disponible."
    )
