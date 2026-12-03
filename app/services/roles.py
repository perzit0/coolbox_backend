"""Catálogo maestro de roles y permisos (fuente de verdad del sistema).

Un usuario elige uno de sus roles al iniciar sesión (ver blueprint auth).
Ese rol determina qué acciones puede ejecutar en la interfaz.

En cada arranque, scripts/seed_catalogo.py sincroniza la base con estas listas:
crea o actualiza los permisos y roles, y borra de la tabla `permiso` los códigos
que ya no figuran aquí (antes quita sus filas de `rol_permiso`).
"""

# Permisos atómicos: el backend los exige con require_permiso("codigo") y el
# frontend los usa para mostrar u ocultar menús y botones.
PERMISOS = [
    ("usuarios.ver", "Ver el listado de usuarios"),
    ("usuarios.crear", "Registrar nuevos usuarios"),
    ("usuarios.editar", "Editar datos y roles de usuarios"),
    ("usuarios.desactivar", "Desactivar o reactivar usuarios"),
    ("roles.ver", "Ver el catálogo de roles"),
    ("productos.ver", "Ver el catálogo de productos"),
    ("productos.crear", "Registrar nuevos productos"),
    ("productos.editar", "Editar productos existentes"),
    ("stock.actualizar", "Registrar entradas, salidas y ajustes de stock"),
    ("ventas.crear", "Registrar una nueva venta en tienda"),
    ("ventas.ver", "Consultar el historial de ventas"),
    ("ventas.anular", "Anular una venta ya emitida"),
    ("reportes.ver", "Consultar reportes de operación"),
    ("caja.operar", "Abrir y cerrar su propia caja (turno de ventas)"),
    ("caja.supervisar", "Controlar las cajas de todos los cajeros y sus arqueos"),
    (
        "promociones.gestionar",
        "Crear, programar y desactivar promociones (2x1, % de descuento, precio especial, cupones)",
    ),
    ("pedidos.gestionar", "Ver los pedidos online de la tienda web y entregarlos en la sede"),
    ("clientes.gestionar", "Consultar y mantener el maestro de clientes (caja, tienda online e integración)"),
    (
        "integracion.gestionar",
        "Intercambiar clientes con el grupo pareado por API: importar, revisar la tabla stage y la traza",
    ),
    (
        "integracion.empresas",
        "Agregar o editar las empresas con las que se comparten clientes (URL, token y nuestra clave)",
    ),
    ("comprobantes.ver", "Consultar el gestor documental de comprobantes (PDF, XML y CDR por año, mes y día)"),
    (
        "comprobantes.gestionar",
        "Sincronizar la carpeta de comprobantes con la nube y recuperar archivos de la API de facturación",
    ),
    (
        "caja.autorizar",
        "Autorizar con PIN, en la caja del cajero, acciones restringidas (anulaciones, descuentos, retiros, "
        "reimpresiones)",
    ),
]

# Roles del sistema. Las tareas de almacén (entradas, salidas y ajustes de stock,
# permiso "stock.actualizar") las realiza el Administrador.
ROLES = [
    {
        "codigo": "administrador",
        "nombre": "Administrador",
        "descripcion": "Gestiona usuarios, catálogo, roles y accede a todas las operaciones del sistema.",
        "es_admin": True,
        "permisos": [
            "usuarios.ver",
            "usuarios.crear",
            "usuarios.editar",
            "usuarios.desactivar",
            "roles.ver",
            "productos.ver",
            "productos.crear",
            "productos.editar",
            "stock.actualizar",
            "ventas.crear",
            "ventas.ver",
            "ventas.anular",
            "reportes.ver",
            "caja.operar",
            "caja.supervisar",
            "caja.autorizar",
            "promociones.gestionar",
            "pedidos.gestionar",
            "clientes.gestionar",
            "integracion.gestionar",
            "integracion.empresas",
            "comprobantes.ver",
            "comprobantes.gestionar",
        ],
    },
    {
        # El código interno se mantiene ("vendedor") para no romper usuarios ni ventas existentes.
        "codigo": "vendedor",
        "nombre": "Cajero",
        "descripcion": "Atiende al cliente en caja: registra la venta, "
        "cobra con cualquier medio de pago y entrega el comprobante. "
        "Las acciones restringidas las aprueba un Supervisor de Caja con su PIN, sin salir de la sesión.",
        "es_admin": False,
        # Sin "ventas.anular" directo: el cajero anula solo con el PIN de un supervisor.
        "permisos": ["productos.ver", "ventas.crear", "ventas.ver", "caja.operar", "pedidos.gestionar"],
    },
    {
        "codigo": "supervisor",
        "nombre": "Supervisor de Caja",
        "descripcion": "Supervisa las cajas de la tienda: autoriza con su PIN anulaciones, descuentos, "
        "retiros y cierres con diferencia, "
        "y revisa los arqueos.",
        "es_admin": False,
        "permisos": [
            "productos.ver",
            "ventas.ver",
            "ventas.anular",
            "reportes.ver",
            "caja.supervisar",
            "caja.autorizar",
            "pedidos.gestionar",
            "clientes.gestionar",
            "comprobantes.ver",
        ],
    },
]
