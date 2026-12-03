"""Autorizaciones con PIN de supervisor en la caja del cajero.

GET  /api/autorizaciones/catalogo     -> acciones y motivos
GET  /api/autorizaciones/supervisores -> supervisores activos que pueden autorizar
POST /api/autorizaciones              -> valida el PIN y devuelve un token de un solo uso
GET  /api/autorizaciones              -> bitácora (caja.supervisar). Filtros: desde, hasta, caja_id, resultado
"""

from flask import Blueprint, current_app, jsonify, request
from flask_jwt_extended import jwt_required

from ..errors import ApiError
from ..extensions import limiter
from ..services import autorizacion as svc
from ..services import procedimientos as sp
from .auth import require_permiso, sesion, usuario_actual

bp = Blueprint("autorizaciones", __name__)


@bp.get("/autorizaciones/catalogo")
@jwt_required()
def catalogo():
    sesion()  # solo personal de la tienda (no sesiones de clientes)
    cat = sp.fila("sp_aut_catalogo")
    return jsonify(
        acciones=cat["acciones"],
        motivos=cat["motivos"],
        token_segundos=current_app.config.get("PIN_TOKEN_SEGUNDOS", 90),
    )


@bp.get("/autorizaciones/supervisores")
@jwt_required()
def supervisores():
    try:
        require_permiso("caja.operar")
    except ApiError:
        require_permiso("pedidos.gestionar")  # devoluciones de pedidos online
    return jsonify(supervisores=sp.columna("sp_supervisores", "supervisor", usuario_actual()["id"]))


@bp.post("/autorizaciones")
@jwt_required()
@limiter.limit(lambda: current_app.config["LIMITE_LOGIN"])
def solicitar():
    data = request.get_json(silent=True) or {}
    accion = str(data.get("accion") or "").upper()
    try:
        require_permiso("caja.operar")
    except ApiError:
        # Devolución de un pedido online: la atiende el personal de pedidos, sin caja.
        if accion != "DEVOLUCION":
            raise
        require_permiso("pedidos.gestionar")
    # La caja abierta se exige en la base de datos (salvo reimpresión y devolución online).
    autorizacion, token, expira = svc.solicitar(usuario_actual()["id"], data)
    return (
        jsonify(
            autorizacion=autorizacion,
            token=token,
            expira_en=expira,
            supervisor_nombre=autorizacion["supervisor_nombre"],
        ),
        201,
    )


@bp.get("/autorizaciones")
@jwt_required()
def bitacora():
    require_permiso("caja.supervisar")
    registros = sp.columna(
        "sp_autorizaciones_listar",
        "autorizacion",
        request.args.get("desde"),
        request.args.get("hasta"),
        request.args.get("caja_id", type=int),
        request.args.get("resultado"),
        sp.cfg(),
    )
    cat = sp.fila("sp_aut_catalogo")
    return jsonify(
        autorizaciones=registros,
        acciones={a["codigo"]: a["nombre"] for a in cat["acciones"]},
        motivos={m["codigo"]: m["nombre"] for m in cat["motivos"]},
    )
