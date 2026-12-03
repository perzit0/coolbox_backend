"""Lo que la seguridad de cuentas NO puede hacer la base de datos y se queda en Python:
el hash de contraseñas, PIN y códigos (werkzeug), la política de la contraseña y del PIN
(se revisa el texto en claro, que nunca se envía a la base de datos) y la generación de
claves temporales aleatorias.

Los conteos de intentos, bloqueos, roles y permisos están en la base de datos
(procedimientos sp_login_registrar, sp_sesion, sp_autorizacion_registrar).
"""

import hashlib
import re
import secrets
import string

from flask import current_app
from werkzeug.security import check_password_hash, generate_password_hash

from ..errors import ApiError


def hash_secreto(valor):
    """Hash con sal (werkzeug/scrypt) de una contraseña, PIN o código."""
    return generate_password_hash(valor)


def verificar_secreto(hash_guardado, valor):
    """¿El valor corresponde al hash guardado? Falso si no hay hash."""
    return bool(hash_guardado) and check_password_hash(hash_guardado, valor or "")


def huella_token(token):
    """SHA-256 de un token de un solo uso: la base de datos guarda solo la huella."""
    return hashlib.sha256(str(token).encode()).hexdigest() if token else None


def validar_password(password: str, dni=None):
    """Longitud mínima, al menos una letra y un número, y distinta del DNI."""
    password = password or ""
    minimo = current_app.config.get("PASSWORD_LONGITUD_MINIMA", 8)
    if len(password) < minimo:
        raise ApiError("password_debil", f"La contraseña debe tener al menos {minimo} caracteres.", 400)
    if len(password) > 128:
        raise ApiError("password_debil", "La contraseña no puede superar los 128 caracteres.", 400)
    if not re.search(r"[A-Za-z]", password) or not re.search(r"\d", password):
        raise ApiError("password_debil", "La contraseña debe combinar letras y números.", 400)
    if dni is not None and password == dni:
        raise ApiError("password_debil", "La contraseña no puede ser igual al DNI.", 400)


def generar_password_temporal(n=12):
    """Contraseña temporal legible (sin caracteres ambiguos) con letras y números."""
    letras = "".join(c for c in string.ascii_letters if c not in "lIO")
    digitos = "23456789"
    base = [secrets.choice(letras) for _ in range(n - 2)] + [secrets.choice(digitos) for _ in range(2)]
    secrets.SystemRandom().shuffle(base)
    return "".join(base)


# PIN de autorización del supervisor: 6 dígitos, ni secuencias ni repetidos.
_PIN_DEBILES = {"123456", "654321", "012345", "543210", "123123", "121212", "112233", "456789", "987654", "123321"}


def validar_pin_nuevo(pin, dni):
    pin = (pin or "").strip()
    if not re.fullmatch(r"\d{6}", pin):
        raise ApiError("pin_invalido", "El PIN debe tener exactamente 6 dígitos.", 400)
    if len(set(pin)) == 1 or pin in _PIN_DEBILES or pin in "0123456789" or pin in "9876543210":
        raise ApiError("pin_debil", "El PIN es muy fácil de adivinar. Evita secuencias y dígitos repetidos.", 400)
    if dni and pin in dni:
        raise ApiError("pin_debil", "El PIN no puede ser parte de tu DNI.", 400)
    return pin
