"""Administración de promociones (solo Administrador).

GET  /api/promociones/tipos          -> tipos, botones de atajo (2x1, 3x1...), marcas y familias
GET  /api/promociones?estado=        -> lista (vigente | programada | vencida | desactivada)
GET  /api/promociones/<id>
POST /api/promociones                -> crear
PUT  /api/promociones/<id>           -> editar
POST /api/promociones/<id>/activar | /desactivar

El motor de precios (qué promoción aplica y cuánto ahorra) y las validaciones del
formulario están en la base de datos (módulo 4 de db/procedimientos.sql).
"""

from flask import Blueprint, jsonify, request
from flask_jwt_extended import jwt_required

from ..errors import ApiError
from ..extensions import db
from ..services import procedimientos as sp
from .auth import require_permiso, usuario_actual

bp = Blueprint("promociones", __name__)
PERMISO = "promociones.gestionar"


@bp.get("/promociones/tipos")
@jwt_required()
def tipos():
    require_permiso(PERMISO)
    return jsonify(sp.fila("sp_promo_catalogo"))


@bp.get("/promociones")
@jwt_required()
def listar():
    require_permiso(PERMISO)
    datos = sp.fila("sp_promociones_listar", request.args.get("estado"))
    return jsonify(promociones=datos["promociones"], resumen=datos["resumen"])


@bp.get("/promociones/<int:pid>")
@jwt_required()
def obtener(pid):
    require_permiso(PERMISO)
    return jsonify(promocion=sp.fila("sp_promocion_obtener", pid)["promocion"])


def _guardar(pid):
    resultado = sp.llamar(
        "sp_promocion_guardar", pid, sp.entidad(request.get_json(silent=True) or {}), usuario_actual()["id"], sp.cfg()
    )
    db.session.commit()
    return resultado["p_promocion"]


@bp.post("/promociones")
@jwt_required()
def crear():
    require_permiso(PERMISO)
    return jsonify(promocion=_guardar(None), mensaje="Promoción creada."), 201


@bp.put("/promociones/<int:pid>")
@jwt_required()
def editar(pid):
    require_permiso(PERMISO)
    return jsonify(promocion=_guardar(pid), mensaje="Promoción actualizada.")


@bp.post("/promociones/<int:pid>/<accion>")
@jwt_required()
def cambiar_estado(pid, accion):
    require_permiso(PERMISO)
    if accion not in ("activar", "desactivar"):
        raise ApiError("accion_invalida", "Acción no válida.", 400)
    resultado = sp.llamar("sp_promocion_estado", pid, accion == "activar")
    db.session.commit()
    return jsonify(
        promocion=resultado["p_promocion"],
        mensaje="Promoción activada." if accion == "activar" else "Promoción desactivada.",
    )


@bp.get("/promociones/productos")
@jwt_required()
def buscar_productos():
    """Buscador de productos para armar la promoción."""
    require_permiso(PERMISO)
    productos = sp.columna(
        "sp_promo_productos",
        "producto",
        (request.args.get("q") or "").strip() or None,
        request.args.get("marca", type=int),
        request.args.get("familia", type=int),
    )
    return jsonify(productos=productos)
