from flask import Blueprint, jsonify
from flask_jwt_extended import jwt_required

from ..services import procedimientos as sp
from .auth import sesion

bp = Blueprint("roles", __name__)


@bp.get("/roles")
@jwt_required()
def listar_roles():
    """Catálogo de roles disponibles (para asignar al crear usuarios)."""
    sesion()  # solo personal de la tienda (no sesiones de clientes)
    return jsonify(roles=sp.columna("sp_roles_listar", "rol"))
