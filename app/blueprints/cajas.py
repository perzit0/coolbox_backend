"""Turnos de caja del cajero.

GET  /api/cajas/mi-caja    -> caja abierta del usuario (o null) con su resumen (cuadre ciego)
POST /api/cajas/abrir      -> abre la caja con un fondo inicial en efectivo
POST /api/cajas/retiro     -> retiro parcial de efectivo (sangría) con PIN de supervisor
POST /api/cajas/cerrar     -> cierra la caja con el arqueo (conteo de efectivo + conciliación)
GET  /api/cajas/mis-cajas  -> últimos turnos del usuario
GET  /api/cajas/<id>       -> detalle de un turno (reporte de cierre)
GET  /api/cajas            -> control de cajas para el supervisor (filtros por fecha/estado/cajero)

El resumen, el efectivo esperado, el arqueo, la conciliación y el cuadre ciego se
calculan en la base de datos (sp_caja_resumen, sp_caja_cerrar...).
"""

from flask import Blueprint, jsonify, request
from flask_jwt_extended import jwt_required

from ..extensions import db
from ..services import procedimientos as sp
from ..services.seguridad import huella_token
from .auth import require_permiso, rol_actual, sesion, usuario_actual

bp = Blueprint("cajas", __name__)


def _datos():
    return request.get_json(silent=True) or {}


@bp.get("/cajas/mi-caja")
@jwt_required()
def mi_caja():
    rol = require_permiso("caja.operar")
    return jsonify(caja=sp.fila("sp_mi_caja", usuario_actual()["id"], rol["id"], sp.cfg())["caja"])


@bp.post("/cajas/abrir")
@jwt_required()
def abrir_caja():
    rol = require_permiso("caja.operar")
    resultado = sp.llamar("sp_caja_abrir", usuario_actual()["id"], rol["id"], sp.entidad(_datos()), sp.cfg())
    db.session.commit()
    return jsonify(caja=resultado["p_caja"]), 201


@bp.post("/cajas/retiro")
@jwt_required()
def retiro_efectivo():
    """Retiro parcial (sangría): el supervisor se lleva efectivo de la gaveta.

    No se puede retirar más de lo que debería haber en caja (fondo + cobros en efectivo - retiros).
    """
    rol = require_permiso("caja.operar")
    data = _datos()
    resultado = sp.llamar(
        "sp_caja_retiro", usuario_actual()["id"], rol["id"], sp.entidad(data),
        huella_token(data.get("autorizacion_token")), sp.cfg(),
    )
    db.session.commit()
    return jsonify(movimiento=resultado["p_movimiento"], caja=resultado["p_caja"]), 201


@bp.get("/cajas/denominaciones")
@jwt_required()
def denominaciones():
    sesion()  # solo personal de la tienda (no sesiones de clientes)
    return jsonify(denominaciones=sp.valor("sp_denominaciones"))


@bp.post("/cajas/cerrar")
@jwt_required()
def cerrar_caja():
    """Arqueo: el cajero cuenta el efectivo por denominación y declara lo que
    marcan el cierre del POS y los reportes de Yape/Plin.

    diferencia = contado - esperado  (positiva = sobrante, negativa = faltante).
    Si hay diferencia (en efectivo o en algún medio electrónico) se exige una
    observación y el PIN de un supervisor. La primera vez que se detecta, la API
    responde 409 `diferencia_detectada` con el detalle, para que el cajero pueda
    volver a contar o llamar al supervisor.
    """
    require_permiso("caja.operar")
    data = _datos()
    resultado = sp.llamar(
        "sp_caja_cerrar", usuario_actual()["id"], sp.entidad(data), huella_token(data.get("autorizacion_token")), sp.cfg()
    )
    db.session.commit()
    return jsonify(caja=resultado["p_caja"])


@bp.get("/cajas/mis-cajas")
@jwt_required()
def mis_cajas():
    require_permiso("caja.operar")
    return jsonify(cajas=sp.columna("sp_cajas_mias", "caja", usuario_actual()["id"], sp.cfg()))


@bp.get("/cajas/<int:caja_id>")
@jwt_required()
def detalle_caja(caja_id):
    """El dueño ve su caja; quien tenga caja.supervisar ve todas."""
    require_permiso("ventas.ver")
    return jsonify(caja=sp.fila("sp_caja_detalle", caja_id, usuario_actual()["id"], rol_actual()["id"], sp.cfg())["caja"])


@bp.get("/cajas")
@jwt_required()
def control_cajas():
    """Cajas de todos los cajeros. Parámetros: desde, hasta (AAAA-MM-DD), estado, usuario_id."""
    require_permiso("caja.supervisar")
    datos = sp.fila(
        "sp_cajas_control",
        request.args.get("desde"),
        request.args.get("hasta"),
        request.args.get("estado"),
        request.args.get("usuario_id", type=int),
        sp.cfg(),
    )
    return jsonify(cajas=datos["cajas"], indicadores=datos["indicadores"], vendedores=datos["vendedores"])
