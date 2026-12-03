"""Seed de arranque: lo único que el sistema necesita para funcionar en una base vacía.

Se invoca automáticamente al iniciar la app (ver app/__init__.py) y es idempotente
(se puede ejecutar muchas veces sin duplicar nada):

1. Permisos: se sincronizan con el catálogo PERMISOS de app/services/roles.py.
   Los permisos que ya no están en el catálogo se borran de la base.
2. Roles: se crean o actualizan con exactamente los permisos de ROLES.
3. Administrador inicial: si la base no tiene ningún administrador, se crea uno con
   ADMIN_INICIAL_EMAIL / ADMIN_INICIAL_PASSWORD (debe cambiar la clave al entrar).

El catálogo de negocio (familias, subfamilias, marcas, productos, sedes de recojo,
promociones) NO está escrito en el código: vive en la base de datos (Supabase) y se
mantiene desde las pantallas del sistema.

A mano: `python -m scripts.seed_catalogo` ejecuta estos mismos pasos.
"""

from datetime import date

from flask import current_app

from app.extensions import db
from app.models import Permiso, Rol, Usuario
from app.services.roles import PERMISOS, ROLES

# ---------------------------------------------------------------- permisos y roles


def _seed_permisos():
    """Sincroniza la tabla `permiso` con el catálogo PERMISOS de app/services/roles.py."""
    catalogo = dict(PERMISOS)
    # 1) Crear los permisos nuevos y actualizar la descripción de los existentes.
    for codigo, descripcion in PERMISOS:
        existente = Permiso.query.filter_by(codigo=codigo).first()
        if not existente:
            db.session.add(Permiso(codigo=codigo, descripcion=descripcion))
        else:
            existente.descripcion = descripcion
    # 2) Borrar los permisos que ya no están en el catálogo (idempotente: si no hay, no hace nada).
    #    Antes se quitan de cada rol: así se borran sus filas de `rol_permiso` y no queda
    #    ninguna llave foránea apuntando al permiso eliminado.
    for sobrante in Permiso.query.filter(Permiso.codigo.notin_(list(catalogo))).all():
        for rol in list(sobrante.roles):
            rol.permisos.remove(sobrante)
        db.session.flush()
        db.session.delete(sobrante)
    db.session.commit()


def _seed_roles():
    """Crea o actualiza cada rol de ROLES y le asigna exactamente sus permisos."""
    permisos_por_codigo = {p.codigo: p for p in Permiso.query.all()}
    for datos in ROLES:
        rol = Rol.query.filter_by(codigo=datos["codigo"]).first()
        if not rol:
            rol = Rol(codigo=datos["codigo"])
            db.session.add(rol)
        rol.nombre = datos["nombre"]
        rol.descripcion = datos["descripcion"]
        rol.es_admin = datos["es_admin"]
        rol.permisos = [permisos_por_codigo[c] for c in datos["permisos"] if c in permisos_por_codigo]
    db.session.commit()


# ---------------------------------------------------------------- administrador inicial
# Ninguna contraseña se escribe en el código: sale del entorno (ver .env.example).


def _seed_admin_inicial():
    """BD sin administradores: crea uno con ADMIN_INICIAL_EMAIL / ADMIN_INICIAL_PASSWORD.

    Debe cambiar la contraseña en su primer ingreso. Si ya hay un administrador no hace nada.
    """
    cfg = current_app.config
    if Usuario.query.filter(Usuario.roles.any(Rol.codigo == "administrador")).first():
        return
    if not (cfg.get("ADMIN_INICIAL_EMAIL") and cfg.get("ADMIN_INICIAL_PASSWORD")):
        current_app.logger.warning("No hay administradores: configure ADMIN_INICIAL_EMAIL y ADMIN_INICIAL_PASSWORD.")
        return
    if Usuario.query.filter_by(dni="00000001").first():
        return  # el DNI reservado ya existe (no se toca un usuario registrado)
    admin = Usuario(
        dni="00000001",
        nombres="Administrador",
        apellido_paterno="Sistema",
        apellido_materno="Coolbox",
        email=cfg["ADMIN_INICIAL_EMAIL"].lower(),
        fecha_ingreso=date.today(),
        debe_cambiar_password=True,
    )
    admin.set_password(cfg["ADMIN_INICIAL_PASSWORD"])
    admin.roles = [Rol.query.filter_by(codigo="administrador").first()]
    db.session.add(admin)
    db.session.commit()


# ---------------------------------------------------------------- punto de entrada


def seed_catalogo_maestro():
    """Llamado al iniciar la app: permisos, roles y administrador inicial (en ese orden)."""
    _seed_permisos()
    _seed_roles()
    _seed_admin_inicial()


if __name__ == "__main__":
    from app import create_app

    app = create_app()  # al crear la app ya se ejecuta el seed; se repite por si falló
    with app.app_context():
        db.create_all()
        seed_catalogo_maestro()
        print("Permisos, roles y administrador inicial listos.")
