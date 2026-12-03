"""Autorización en caja con el PIN de un supervisor.

Escenario real (como en las cajas de supermercado): el cajero está atendiendo
y necesita hacer algo restringido (anular un ítem, anular la venta, retirar efectivo...).
En lugar de cerrar su sesión, llama al supervisor, quien escribe su PIN en la misma pantalla.

    1. El cajero pide la autorización: POST /api/autorizaciones
       {accion, supervisor_id, pin, motivo, comentario, venta_id?, monto?, detalle?}
    2. Si el PIN es correcto se devuelve un token de UN SOLO USO, válido
       PIN_TOKEN_SEGUNDOS y solo para esa acción (y esa venta, si aplica).
    3. El cajero ejecuta la acción enviando `autorizacion_token`; el procedimiento de la
       acción (sp_venta_anular, sp_caja_retiro...) consume el token dentro de su transacción.

Reparto: aquí solo se compara el PIN con su hash (werkzeug) y se genera el token
aleatorio; las validaciones, el conteo de intentos, el bloqueo del PIN y la bitácora están
en la base de datos (sp_autorizacion_preparar y sp_autorizacion_registrar), que guarda
solo la huella SHA-256 del token.
"""

import re
import secrets

from ..extensions import db
from . import procedimientos as sp
from .seguridad import huella_token, verificar_secreto


def solicitar(solicitante_id, data):
    """Valida el PIN del supervisor. Devuelve (autorizacion, token|None, expira_en)."""
    # 1) La base de datos valida la solicitud y entrega el hash del PIN del supervisor.
    preparada = sp.fila("sp_autorizacion_preparar", solicitante_id, sp.entidad(data))
    # 2) Python compara el PIN (el texto del PIN nunca va a la base de datos).
    pin = str(data.get("pin") or "")
    formato_ok = bool(re.fullmatch(r"\d{6}", pin))
    pin_ok = formato_ok and verificar_secreto(preparada["pin_hash"], pin)
    token = secrets.token_urlsafe(24)
    # 3) La base de datos registra el intento (bloqueo tras PIN_MAX_INTENTOS fallidos).
    resultado = sp.llamar(
        "sp_autorizacion_registrar", solicitante_id, sp.entidad(data), formato_ok, pin_ok, huella_token(token), sp.cfg()
    )
    db.session.commit()  # el intento queda en la bitácora aunque el PIN sea incorrecto
    sp.error_diferido(resultado)
    return resultado["p_autorizacion"], (token if resultado["p_con_token"] else None), resultado["p_expira"]
