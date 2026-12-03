"""Autenticación con un único punto de ingreso.

Flujo:
    1. POST /api/auth/login            -> valida correo y contraseña.
       - Tras 5 intentos fallidos la cuenta se bloquea 10 minutos.
       - Si el usuario tiene un solo rol, ese rol queda activo de inmediato.
       - Si tiene varios roles (incluido Administrador), se devuelve un token
         sin rol activo y `requiere_seleccion_rol: true`.
       - Si la contraseña es temporal (`debe_cambiar_password`), el frontend
         muestra primero la pantalla de cambio obligatorio; hasta entonces
         ningún endpoint con permisos responde.
    2. POST /api/auth/seleccionar-rol  -> el usuario elige uno de sus roles.
       Se emite un nuevo JWT con el `rol_activo_id`, que es la fuente de
       verdad para las validaciones de permisos.
    3. POST /api/auth/cambiar-password -> cambio de contraseña propio
       (obligatorio la primera vez y disponible siempre desde "Mi cuenta").

Reparto: Python verifica el hash de la contraseña y firma el JWT; la base de datos cuenta
los intentos, bloquea la cuenta y valida usuario, rol y permisos en CADA petición
(sp_login_registrar y sp_sesion).
"""

from flask import Blueprint, current_app, g, jsonify, request
from flask_jwt_extended import create_access_token, get_jwt, get_jwt_identity, jwt_required

from ..errors import ApiError
from ..extensions import db, limiter
from ..services import procedimientos as sp
from ..services.despertar import despertar as despertar_facturacion
from ..services.seguridad import (
    hash_secreto,
    validar_password,
    validar_pin_nuevo,
    verificar_secreto,
)

# Hash de relleno: un correo inexistente tarda lo mismo que uno real (no revela qué correos existen).
_HASH_RELLENO = None


def _verificar_relleno(password):
    global _HASH_RELLENO
    if _HASH_RELLENO is None:
        _HASH_RELLENO = hash_secreto("relleno-sin-uso")
    verificar_secreto(_HASH_RELLENO, password)


bp = Blueprint("auth", __name__)


def _hacer_token(usuario_id, huella, rol=None):
    """Construye un JWT. `es_admin` refleja el rol ACTIVO, no los roles del usuario.
    `sv` es la huella de la contraseña (calculada en la base de datos): si cambia, el token
    deja de valer."""
    additional_claims = {
        "es_admin": bool(rol and rol.get("es_admin")),
        "rol_activo_id": rol["id"] if rol else None,
        "sv": huella,
    }
    return create_access_token(identity=str(usuario_id), additional_claims=additional_claims)


@bp.post("/auth/login")
@limiter.limit(lambda: current_app.config["LIMITE_LOGIN"])
def login():
    """Ingreso único para todo el personal (administradores incluidos)."""
    despertar_facturacion(current_app.config)  # chispa: la API de facturación empieza a arrancar
    data = request.get_json(silent=True) or {}
    email = str(data.get("email") or "").strip().lower()
    password = str(data.get("password") or "")
    if not email or not password:
        raise ApiError("credenciales_invalidas", "Correo y contraseña son obligatorios.", 400)

    datos = sp.fila("sp_login_datos", email)
    if not datos:
        _verificar_relleno(password)
        raise ApiError("credenciales_invalidas", "Correo o contraseña incorrectos.", 401)

    # Python compara el hash; la base de datos aplica estado, bloqueo e intentos.
    resultado = sp.llamar(
        "sp_login_registrar", datos["id"], verificar_secreto(datos["password_hash"], password), sp.cfg()
    )
    db.session.commit()  # el intento (fallido o no) queda guardado
    sp.error_diferido(resultado)

    rol = resultado["p_rol"]
    return jsonify(
        access_token=_hacer_token(datos["id"], resultado["p_huella"], rol),
        usuario=resultado["p_usuario"],
        rol_activo=rol,
        requiere_seleccion_rol=rol is None,  # varios roles: debe elegir uno
    )


@bp.post("/auth/seleccionar-rol")
@jwt_required()
def seleccionar_rol():
    """Confirma el rol con el que se trabajará durante la sesión."""
    data = request.get_json(silent=True) or {}
    rol_id = data.get("rol_id")
    if not rol_id:
        raise ApiError("rol_requerido", "Debe indicar el rol a activar.", 400)
    s = sesion(rol_id=int(rol_id), exigir_activo=True, exigir_rol=True)
    usuario = s["usuario"]
    return jsonify(access_token=_hacer_token(usuario["id"], s["huella"], s["rol"]), usuario=usuario, rol_activo=s["rol"])


@bp.post("/auth/liberar-rol")
@jwt_required()
def liberar_rol():
    """ "Cambiar rol": emite un token SIN rol activo.

    Así el rol anterior deja de valer aunque el usuario recargue la página
    en la pantalla de selección.
    """
    s = sesion(rol_id=None, exigir_activo=True)
    return jsonify(access_token=_hacer_token(s["usuario"]["id"], s["huella"]), usuario=s["usuario"], rol_activo=None)


@bp.get("/auth/me")
@jwt_required()
def me():
    """Devuelve el usuario y su rol activo (si al usuario le retiraron ese rol, vuelve null)."""
    s = sesion(exigir_activo=True)
    return jsonify(usuario=s["usuario"], rol_activo=s["rol"])


@bp.post("/auth/cambiar-password")
@jwt_required()
def cambiar_password():
    """Cambio de contraseña propio. Exige la contraseña actual."""
    s = sesion()
    usuario_id = s["usuario"]["id"]
    data = request.get_json(silent=True) or {}
    actual = str(data.get("password_actual") or "")
    nueva = str(data.get("password_nueva") or "")

    credenciales = sp.fila("sp_usuario_credenciales", usuario_id, False)
    if not verificar_secreto(credenciales["password_hash"], actual):
        raise ApiError("password_incorrecta", "La contraseña actual no es correcta.", 400)
    if actual == nueva:
        raise ApiError("password_repetida", "La nueva contraseña debe ser distinta de la actual.", 400)
    validar_password(nueva, credenciales["dni"])

    resultado = sp.llamar("sp_usuario_password", usuario_id, hash_secreto(nueva), False)
    db.session.commit()
    # Nuevo token (con la nueva huella) para esta pestaña; las demás sesiones quedan cerradas.
    return jsonify(
        usuario=resultado["p_usuario"],
        access_token=_hacer_token(usuario_id, resultado["p_huella"], s["rol"]),
        mensaje="Contraseña actualizada correctamente.",
    )


@bp.patch("/auth/perfil")
@jwt_required()
def actualizar_perfil():
    """El propio usuario puede actualizar su teléfono y dirección (no nombre ni DNI)."""
    usuario_id = sesion()["usuario"]["id"]
    resultado = sp.llamar("sp_usuario_perfil", usuario_id, sp.entidad(request.get_json(silent=True) or {}))
    db.session.commit()
    return jsonify(usuario=resultado["p_usuario"])


@bp.put("/auth/pin")
@jwt_required()
def configurar_pin():
    """El supervisor define o cambia su PIN de autorización (exige su contraseña)."""
    usuario_id = sesion()["usuario"]["id"]
    # La base de datos responde 403 si ninguno de sus roles puede autorizar con PIN.
    credenciales = sp.fila("sp_usuario_credenciales", usuario_id, True)
    data = request.get_json(silent=True) or {}
    if not verificar_secreto(credenciales["password_hash"], str(data.get("password_actual") or "")):
        raise ApiError("password_incorrecta", "La contraseña actual no es correcta.", 400)
    pin = validar_pin_nuevo(data.get("pin"), credenciales["dni"])
    resultado = sp.llamar("sp_usuario_pin", usuario_id, hash_secreto(pin))
    db.session.commit()
    return jsonify(usuario=resultado["p_usuario"], mensaje="PIN de autorización actualizado.")


# ---- Utilidades para otros blueprints ----

_DEL_TOKEN = object()


def sesion(permiso=None, rol_id=_DEL_TOKEN, exigir_activo=False, exigir_rol=False):
    """Valida la sesión en la base de datos (sp_sesion) y la deja en `g.sesion`:
    {"usuario": {...}, "rol": {...} | None, "permisos": [...], "huella": "..."}.
    Con `permiso`, exige además que el rol activo lo tenga (require_permiso)."""
    claims = get_jwt()
    identidad = str(get_jwt_identity())
    # Los tokens de clientes de la tienda online ("cliente:<id>") no sirven en el sistema interno.
    usuario_id = int(identidad) if claims.get("tipo") != "cliente" and identidad.isdigit() else None
    rol_activo = claims.get("rol_activo_id") if rol_id is _DEL_TOKEN else rol_id
    g.sesion = sp.fila("sp_sesion", usuario_id, claims.get("sv"), rol_activo, permiso, exigir_activo, exigir_rol)
    return g.sesion


def require_permiso(codigo):
    """Valida que el rol activo tenga el permiso indicado. Devuelve el rol (dict)."""
    return sesion(codigo)["rol"]


def usuario_actual():
    """Usuario de la sesión ya validada en esta petición (dict)."""
    return (g.get("sesion") or sesion())["usuario"]


def rol_actual():
    """Rol activo de la sesión ya validada (dict o None)."""
    return (g.get("sesion") or sesion())["rol"]


def tiene_permiso(codigo):
    """¿El rol activo (asignado al usuario) tiene el permiso? Sirve para elegir entre dos
    caminos; no responde error: el require_permiso que sigue da el error que corresponda."""
    try:
        return codigo in (sesion()["permisos"] or [])
    except ApiError:
        return False
