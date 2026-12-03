"""CRUD de usuarios. Solo el administrador puede crear/editar usuarios.

El correo se genera automáticamente en la base de datos (sp_email_generar) a partir del
nombre y apellidos siguiendo la regla del equipo:
    Juan Daniel Pérez Lozano -> jperezl@coolbox.com.pe
    (duplicado)              -> jperezl1@coolbox.com.pe

La contraseña inicial es temporal: el usuario debe cambiarla en su primer
ingreso (igual que al restablecerla). Su hash se calcula aquí (werkzeug); la base de
datos solo guarda el hash.
"""

from flask import Blueprint, current_app, jsonify, request
from flask_jwt_extended import jwt_required

from ..errors import ApiError
from ..extensions import db
from ..services import procedimientos as sp
from ..services.seguridad import generar_password_temporal, hash_secreto, validar_password
from .auth import require_permiso, usuario_actual

bp = Blueprint("usuarios", __name__)


def _dominio():
    return current_app.config.get("EMAIL_DOMAIN", "coolbox.com.pe")


@bp.get("/usuarios")
@jwt_required()
def listar_usuarios():
    require_permiso("usuarios.ver")
    q = (request.args.get("q") or "").strip() or None
    return jsonify(usuarios=sp.columna("sp_usuarios_listar", "usuario", q, request.args.get("estado")))


@bp.get("/usuarios/<int:usuario_id>")
@jwt_required()
def obtener_usuario(usuario_id):
    require_permiso("usuarios.ver")
    return jsonify(usuario=sp.uno("sp_usuario_obtener", "usuario", usuario_id))


@bp.get("/usuarios/preview-email")
@jwt_required()
def preview_email():
    """Correo que se generaría (considerando duplicados reales en BD)."""
    require_permiso("usuarios.crear")
    nombres = request.args.get("nombres", "")
    ap = request.args.get("apellido_paterno", "")
    am = request.args.get("apellido_materno", "")
    if not nombres.strip() or not ap.strip():
        return jsonify(email=None)
    return jsonify(email=sp.valor("sp_email_generar", nombres, ap, am, _dominio()))


@bp.post("/usuarios")
@jwt_required()
def crear_usuario():
    require_permiso("usuarios.crear")
    data = request.get_json(silent=True) or {}
    # Contraseña: la que defina el admin (debe cumplir la política) o una temporal.
    password = str(data.get("password") or "").strip()
    definida = bool(password)
    if not definida:
        password = generar_password_temporal()
    error = None
    if definida:
        # La política se revisa aquí (el texto en claro no va a la base de datos); el
        # procedimiento informa el resultado después de validar los demás datos.
        try:
            validar_password(password, str(data.get("dni") or "").strip())
        except ApiError as exc:
            error = {"codigo": exc.error, "texto": exc.detail, "http": exc.status}
    resultado = sp.llamar(
        "sp_usuario_crear", sp.entidad(data), hash_secreto(password), _dominio(), sp.json_param(error) if error else None
    )
    db.session.commit()
    usuario = resultado["p_usuario"]
    return jsonify(usuario=usuario, credenciales={"email": usuario["email"], "password": password}), 201


@bp.patch("/usuarios/<int:usuario_id>")
@jwt_required()
def editar_usuario(usuario_id):
    require_permiso("usuarios.editar")
    resultado = sp.llamar(
        "sp_usuario_editar", usuario_id, usuario_actual()["id"], sp.entidad(request.get_json(silent=True) or {})
    )
    db.session.commit()
    return jsonify(usuario=resultado["p_usuario"])


@bp.post("/usuarios/<int:usuario_id>/reset-password")
@jwt_required()
def reset_password(usuario_id):
    require_permiso("usuarios.editar")
    nueva = generar_password_temporal()
    resultado = sp.llamar("sp_usuario_password", usuario_id, hash_secreto(nueva), True)
    db.session.commit()
    return jsonify(usuario=resultado["p_usuario"], password=nueva)


@bp.post("/usuarios/<int:usuario_id>/desbloquear")
@jwt_required()
def desbloquear(usuario_id):
    require_permiso("usuarios.editar")
    resultado = sp.llamar("sp_usuario_desbloquear", usuario_id)
    db.session.commit()
    return jsonify(usuario=resultado["p_usuario"])


@bp.delete("/usuarios/<int:usuario_id>")
@jwt_required()
def desactivar_usuario(usuario_id):
    require_permiso("usuarios.desactivar")
    resultado = sp.llamar("sp_usuario_estado", usuario_id, usuario_actual()["id"], False)
    db.session.commit()
    return jsonify(usuario=resultado["p_usuario"])


@bp.post("/usuarios/<int:usuario_id>/activar")
@jwt_required()
def activar_usuario(usuario_id):
    require_permiso("usuarios.desactivar")
    resultado = sp.llamar("sp_usuario_estado", usuario_id, usuario_actual()["id"], True)
    db.session.commit()
    return jsonify(usuario=resultado["p_usuario"])
