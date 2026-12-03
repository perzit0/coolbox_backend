"""Seed de arranque: lo único que el sistema necesita para funcionar en una base vacía.

Se invoca automáticamente al iniciar la app (ver app/__init__.py) y es idempotente
(se puede ejecutar muchas veces sin duplicar nada). Lo hacen dos procedimientos:

1. sp_seed_seguridad: sincroniza permisos y roles con el catálogo de
   app/services/roles.py (crea o actualiza; borra los permisos que ya no figuran y deja
   a cada rol con exactamente sus permisos), todo por conjuntos.
2. sp_admin_inicial: si la base no tiene ningún administrador, crea uno con
   ADMIN_INICIAL_EMAIL / ADMIN_INICIAL_PASSWORD (debe cambiar la clave al entrar).
   El hash de la contraseña se calcula aquí: la base de datos nunca ve el texto en claro.

El catálogo de negocio (familias, subfamilias, marcas, productos, sedes de recojo,
promociones) NO está escrito en el código: vive en la base de datos (Supabase) y se
mantiene desde las pantallas del sistema.

A mano: `python -m scripts.seed_catalogo` ejecuta estos mismos pasos.
"""

from flask import current_app

from app.extensions import db
from app.services import procedimientos as sp
from app.services.roles import PERMISOS, ROLES
from app.services.seguridad import hash_secreto


def seed_catalogo_maestro():
    """Llamado al iniciar la app: permisos, roles y administrador inicial (en ese orden)."""
    permisos = [{"codigo": codigo, "descripcion": descripcion} for codigo, descripcion in PERMISOS]
    sp.llamar("sp_seed_seguridad", sp.json_param(permisos), sp.json_param(ROLES))
    if not sp.valor("sp_hay_administrador"):
        cfg = current_app.config
        email, clave = cfg.get("ADMIN_INICIAL_EMAIL"), cfg.get("ADMIN_INICIAL_PASSWORD")
        resultado = sp.llamar(
            "sp_admin_inicial", (email or "").lower() or None, hash_secreto(clave) if email and clave else None
        )["p_resultado"]
        if resultado == "sin_datos":
            current_app.logger.warning("No hay administradores: configure ADMIN_INICIAL_EMAIL y ADMIN_INICIAL_PASSWORD.")
    db.session.commit()


if __name__ == "__main__":
    from app import create_app

    app = create_app()  # al crear la app ya se ejecuta el seed; se repite por si falló
    with app.app_context():
        seed_catalogo_maestro()
        print("Permisos, roles y administrador inicial listos.")
