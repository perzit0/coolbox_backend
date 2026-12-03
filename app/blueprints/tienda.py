"""API pública de la tienda online (clientes).

Catálogo y carrito (sin sesión):
    GET  /api/tienda/config                 -> qué formas de ingreso están activas
    GET  /api/tienda/catalogo               -> familias y marcas con productos
    GET  /api/tienda/inicio                 -> banners de promociones y secciones del inicio
    GET  /api/tienda/productos              -> búsqueda (q, familia, marca, promo, orden, page)
    GET  /api/tienda/productos/<sku>        -> detalle + venta cruzada
    POST /api/tienda/carrito                -> precios del carrito con promociones y cupón + sugerencias
    GET  /api/tienda/sedes?lat=&lng=        -> sedes de recojo, la más cercana primero
Clientes (cualquier correo: Gmail, Outlook, Hotmail, Yahoo...):
    POST /api/clientes/registro | /login | /google | /codigo | /codigo/verificar
    GET/PUT /api/clientes/me     GET /api/clientes/me/pedidos
Pedidos (recojo en sede):
    POST /api/tienda/pedidos                -> compra (requiere cuenta de cliente; emite boleta si está pagado)
    GET  /api/tienda/pedidos/<codigo>?email= -> seguimiento

Catálogo, precios, promociones, carrito, cuentas y pedidos están en la base de datos
(módulo 9 de db/procedimientos.sql). Aquí quedan: el hash de contraseñas y códigos, la
validación del token de Google, el envío de correos, la consulta a RENIEC y los números
aleatorios de la pasarela de pruebas.
"""

import re
import secrets
from datetime import datetime, timedelta, timezone

import requests
from flask import Blueprint, current_app, jsonify, request
from flask_jwt_extended import create_access_token, get_jwt, get_jwt_identity, jwt_required, verify_jwt_in_request

from ..errors import ApiError
from ..extensions import db, limiter
from ..services import consulta_documento, correo
from ..services import procedimientos as sp
from ..services import sunat as sunat_svc
from ..services.seguridad import hash_secreto, verificar_secreto

bp = Blueprint("tienda", __name__)


# ------------------------------------------------------------------ helpers


def _cliente_id(opcional=False):
    """Id del cliente según su token de la tienda (o None si es opcional y no hay sesión)."""
    if opcional:
        try:
            verify_jwt_in_request(optional=True)
        except Exception:
            return None
    try:
        claims = get_jwt()
    except Exception:
        return None
    if not claims or claims.get("tipo") != "cliente":
        if opcional:
            return None
        raise ApiError("sesion_cliente_requerida", "Inicia sesión con tu cuenta de cliente.", 401)
    return int(str(get_jwt_identity()).split(":")[1])


def _cliente():
    """Cuenta del cliente de la sesión (la base de datos responde 401 si ya no existe)."""
    return sp.fila("sp_cuenta_obtener", _cliente_id())["cliente"]


def _token(resultado):
    """JWT de la tienda para la cuenta que devolvió el procedimiento (ya registró el acceso)."""
    db.session.commit()
    cliente = resultado["p_cliente"]
    t = create_access_token(
        identity=f"cliente:{cliente['id']}",
        additional_claims={"tipo": "cliente"},
        expires_delta=timedelta(days=current_app.config.get("CLIENTE_TOKEN_DIAS", 30)),
    )
    return jsonify(access_token=t, cliente=cliente)


def _email(valor):
    """Correo válido y normalizado (la base de datos avisa de errores típicos: gmial.com...)."""
    return sp.fila("sp_email_validar", sp.texto(valor) or "")["email"]


def _password(raw):
    """Política de la contraseña (se revisa aquí: el texto en claro no va a la base de datos)."""
    raw = raw or ""
    minimo = current_app.config.get("PASSWORD_LONGITUD_MINIMA", 8)
    if len(raw) < minimo or len(raw) > 128 or not re.search(r"[A-Za-z]", raw) or not re.search(r"\d", raw):
        raise ApiError(
            "password_debil", f"La contraseña debe tener al menos {minimo} caracteres, con letras y números.", 400
        )
    return raw


def _limite():
    return current_app.config["LIMITE_LOGIN"]


def _nombres_oficiales(dni):
    """Nombres y apellidos de RENIEC si el servidor ya consultó ese DNI (caché del servicio externo)."""
    info = consulta_documento.recordado(dni)
    if not info or info.get("tipo") != "DNI" or not info.get("nombres"):
        return None
    apellidos = " ".join(x for x in (info.get("apellido_paterno"), info.get("apellido_materno")) if x)
    return info["nombres"][:120], (apellidos or None) and apellidos[:160]


_consultas_tienda = {"dia": None, "total": 0}


# ------------------------------------------------------------------ catálogo


@bp.get("/tienda/config")
def config():
    return jsonify(
        google_client_id=current_app.config.get("GOOGLE_CLIENT_ID") or None,
        codigo_por_correo=correo.disponible(),
        consulta_dni=bool(current_app.config.get("CONSULTA_TOKEN")),
        pagoefectivo_horas=current_app.config.get("PAGOEFECTIVO_HORAS", 24),
    )


@bp.get("/tienda/catalogo")
def catalogo():
    return jsonify(sp.fila("sp_tienda_catalogo"))


@bp.get("/tienda/inicio")
def inicio():
    return jsonify(sp.fila("sp_tienda_inicio"))


@bp.get("/tienda/productos")
def buscar():
    page = max(1, request.args.get("page", 1, type=int))
    per = min(48, max(1, request.args.get("per_page", 24, type=int)))
    datos = sp.fila(
        "sp_tienda_buscar",
        (request.args.get("q") or "").strip() or None,
        request.args.get("familia", type=int),
        request.args.get("marca", type=int),
        request.args.get("promocion", type=int),
        bool(request.args.get("ofertas")),
        request.args.get("orden") or "relevancia",
        page,
        per,
    )
    return jsonify(productos=datos["productos"], total=datos["total"], page=page, pages=datos["pages"])


@bp.get("/tienda/productos/<sku>")
def detalle(sku):
    return jsonify(sp.fila("sp_tienda_producto", sku))


@bp.post("/tienda/carrito")
def carrito():
    return jsonify(sp.fila("sp_tienda_carrito", sp.json_param(request.get_json(silent=True) or {}))["carrito"])


@bp.get("/tienda/sedes")
def sedes():
    lat, lng = request.args.get("lat", type=float), request.args.get("lng", type=float)
    return jsonify(sedes=sp.columna("sp_sedes", "sede", lat, lng))


# ------------------------------------------------------------------ clientes


@bp.post("/clientes/registro")
@limiter.limit(_limite)
def registro():
    data = request.get_json(silent=True) or {}
    email = _email(data.get("email"))
    raw = _password(data.get("password"))
    dni = re.sub(r"\D", "", str(data.get("nro_documento") or ""))
    oficiales = _nombres_oficiales(dni) if dni else None
    resultado = sp.llamar(
        "sp_cuenta_registrar",
        email,
        hash_secreto(raw),
        sp.entidad(data),
        sp.json_param({"nombres": oficiales[0], "apellidos": oficiales[1]}) if oficiales else None,
        correo.disponible(),
    )
    return _token(resultado)


@bp.post("/clientes/consulta-dni")
@limiter.limit(lambda: current_app.config["LIMITE_CONSULTA_TIENDA"])
def consulta_dni():
    """Nombres y apellidos del DNI para completar el registro (solo DNI, solo esos dos campos)."""
    dni = re.sub(r"\D", "", str((request.get_json(silent=True) or {}).get("dni") or ""))
    if len(dni) != 8:
        raise ApiError("documento_invalido", "El DNI debe tener 8 dígitos.", 400)
    hoy = datetime.now(timezone.utc).date()
    if _consultas_tienda["dia"] != hoy:
        _consultas_tienda.update(dia=hoy, total=0)
    if not consulta_documento.recordado(dni):
        if _consultas_tienda["total"] >= current_app.config.get("CONSULTA_TIENDA_MAX_DIA", 200):
            raise ApiError("consulta_no_disponible", "Escribe tus nombres y apellidos.", 503)
        _consultas_tienda["total"] += 1
    consulta_documento.consultar(dni)
    nombres, apellidos = _nombres_oficiales(dni) or (None, None)
    return jsonify(nombres=nombres, apellidos=apellidos)


@bp.post("/clientes/login")
@limiter.limit(_limite)
def login():
    data = request.get_json(silent=True) or {}
    datos = sp.fila("sp_cuenta_login_datos", sp.texto(data.get("email")) or "")
    if not datos or not verificar_secreto(datos["password_hash"], sp.texto(data.get("password"))):
        raise ApiError("credenciales_invalidas", "Correo o contraseña incorrectos.", 401)
    return _token(sp.llamar("sp_cuenta_acceso", datos["id"]))


@bp.post("/clientes/google")
@limiter.limit(_limite)
def login_google():
    """Valida el ID token de Google Identity Services y entra (o crea la cuenta)."""
    client_id = current_app.config.get("GOOGLE_CLIENT_ID")
    if not client_id:
        raise ApiError("google_no_configurado", "El ingreso con Google no está habilitado.", 503)
    credencial = (request.get_json(silent=True) or {}).get("credential") or ""
    if not credencial or len(credencial) > 4096:
        raise ApiError("google_invalido", "No se pudo validar tu cuenta de Google.", 401)
    try:
        r = requests.get(current_app.config["GOOGLE_TOKENINFO_URL"], params={"id_token": credencial}, timeout=10)
        r.raise_for_status()
        info = r.json()
    except (requests.RequestException, ValueError) as exc:
        raise ApiError("google_invalido", "No se pudo validar tu cuenta de Google. Intenta de nuevo.", 401) from exc
    if (
        info.get("aud") != client_id
        or info.get("iss") not in ("accounts.google.com", "https://accounts.google.com")
        or info.get("email_verified") not in ("true", True)
        or not info.get("email")
        or not info.get("sub")
    ):
        raise ApiError("google_invalido", "No se pudo validar tu cuenta de Google.", 401)
    resultado = sp.llamar(
        "sp_cuenta_google", info["email"], info["sub"], info.get("given_name"), info.get("family_name")
    )
    return _token(resultado)


@bp.post("/clientes/codigo")
@limiter.limit(_limite)
def enviar_codigo():
    if not correo.disponible():
        raise ApiError("correo_no_configurado", "El ingreso con código por correo no está habilitado.", 503)
    email = _email((request.get_json(silent=True) or {}).get("email"))
    cfg = current_app.config
    minutos = cfg.get("CODIGO_MINUTOS", 10)
    codigo = f"{secrets.randbelow(1000000):06d}"
    sp.llamar("sp_codigo_registrar", email, hash_secreto(codigo), minutos, cfg.get("CODIGO_MAX_ENVIOS", 3))
    db.session.commit()
    try:
        correo.enviar(
            email,
            "Tu código de acceso",
            f"Tu código para ingresar a la tienda es {codigo}. Vence en {minutos} minutos.",
        )
    except Exception as exc:
        current_app.logger.warning("No se pudo enviar el código: %s", exc)
        raise ApiError("correo_fallo", "No pudimos enviar el correo. Intenta de nuevo.", 502) from None
    return jsonify(enviado=True, mensaje=f"Enviamos un código de 6 dígitos a {email}.")


@bp.post("/clientes/codigo/verificar")
@limiter.limit(_limite)
def verificar_codigo():
    data = request.get_json(silent=True) or {}
    codigo = str(data.get("codigo") or "").strip()
    vigente = sp.fila(
        "sp_codigo_vigente", sp.texto(data.get("email")) or "", current_app.config.get("CODIGO_MAX_INTENTOS", 5)
    )
    if not verificar_secreto(vigente["codigo_hash"], codigo):
        sp.llamar("sp_codigo_fallido", vigente["id"])
        db.session.commit()
        raise ApiError("codigo_invalido", "El código no es correcto.", 401)
    return _token(sp.llamar("sp_codigo_usar", vigente["id"]))


@bp.get("/clientes/me")
@jwt_required()
def me():
    return jsonify(cliente=_cliente())


@bp.put("/clientes/me")
@jwt_required()
def actualizar_me():
    resultado = sp.llamar("sp_cuenta_actualizar", _cliente_id(), sp.entidad(request.get_json(silent=True) or {}))
    db.session.commit()
    return jsonify(cliente=resultado["p_cliente"])


@bp.get("/clientes/me/pedidos")
@jwt_required()
def mis_pedidos():
    cliente = _cliente()
    return jsonify(pedidos=sp.columna("sp_cuenta_pedidos", "pedido", cliente["id"]))


# ------------------------------------------------------------------ pedidos


def emitir_boleta_pedido(pedido_id):
    """Crea (si no existe) y emite la boleta del pedido pagado. No interrumpe el flujo si falla."""
    boleta = sp.llamar("sp_pedido_boleta", pedido_id)
    if boleta["p_aceptado"]:
        db.session.commit()
        return
    doc = sunat_svc.cargar("pedido_comprobante", boleta["p_comprobante_id"])
    try:
        sunat_svc.emitir(doc)
        db.session.commit()
    except Exception as exc:  # la venta online ya está registrada
        db.session.rollback()
        current_app.logger.error("Boleta del pedido %s no emitida: %s", doc.codigo, exc)


@bp.post("/tienda/pedidos")
@jwt_required()
def crear_pedido():
    """Solo clientes con cuenta: el pedido, su boleta y su seguimiento quedan en la cuenta."""
    data = request.get_json(silent=True) or {}
    cliente_id = _cliente_id()
    # Números de la pasarela de pruebas: operación de la tarjeta y CIP de PagoEfectivo.
    aleatorios = {"nro_operacion": f"{secrets.randbelow(10**8):08d}", "cip": f"{secrets.randbelow(10**8):08d}"}
    resultado = sp.llamar(
        "sp_pedido_crear", cliente_id, sp.entidad(data), sp.json_param(aleatorios), sp.cfg()
    )
    db.session.commit()
    pedido_id = resultado["p_pedido_id"]
    # Pagado con tarjeta, Yape o Plin: se emite la boleta. Si la API falla, el pedido queda y se reintenta.
    if resultado["p_estado"] == "pagado":
        emitir_boleta_pedido(pedido_id)
    pedido = sp.fila("sp_pedido_obtener", pedido_id)["pedido"]
    if correo.disponible():
        sede = pedido["sede"] or {}
        try:
            correo.enviar(
                pedido["email"],
                f"Tu pedido {pedido['codigo']}",
                f"Hola {pedido['nombres']}, recibimos tu pedido {pedido['codigo']} por S/ {pedido['total']:.2f}. "
                f"Lo recoges en {sede.get('nombre')} ({sede.get('direccion')}) presentando tu {pedido['tipo_documento']}.",
            )
        except Exception as exc:
            current_app.logger.warning("No se pudo enviar la confirmación: %s", exc)
    return jsonify(pedido=pedido), 201


@bp.get("/tienda/pedidos/<codigo>")
def ver_pedido(codigo):
    email = (request.args.get("email") or "").strip().lower()
    return jsonify(pedido=sp.fila("sp_pedido_seguimiento", codigo, email, _cliente_id(opcional=True))["pedido"])


@bp.get("/clientes/me/pedidos/<codigo>/comprobante/<tipo>/<formato>")
@jwt_required()
def descargar_comprobante_pedido(codigo, tipo, formato):
    """El cliente descarga la boleta (o nota de crédito) de SU pedido, guardada localmente."""
    cliente = _cliente()
    doc = sunat_svc.cargar("pedido_comprobante", sp.valor("sp_pedido_comprobante_id", None, codigo, cliente["id"], tipo))
    return sunat_svc.entregar(doc, doc.documento if doc else None, formato)


@bp.get("/clientes/me/pedidos/<codigo>/devoluciones/<int:did>/<formato>")
@jwt_required()
def descargar_nota_devolucion(codigo, did, formato):
    """Nota de crédito de una devolución de SU pedido (solo el dueño de la cuenta)."""
    cliente = _cliente()
    doc = sunat_svc.cargar("pedido_devolucion", sp.valor("sp_cuenta_devolucion_id", codigo, cliente["id"], did))
    return sunat_svc.entregar(doc, "nota_credito", formato, "La nota de crédito aún no está disponible.")
