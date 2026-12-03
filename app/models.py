"""Modelos de dominio Coolbox.

Diseñado para tienda física con proyección a venta en línea. Un usuario
puede tener uno o varios roles (Administrador, Cajero,
Supervisor de Caja). Cada rol otorga permisos concretos. Todos ingresan por
el mismo login; si el usuario tiene más de un rol, elige con cuál trabajar
(el rol Administrador se elige igual que los demás) y ese rol define las
acciones que puede realizar durante la sesión.

Catálogo: Familia -> Subfamilia, más Marca. El SKU de 8 dígitos se arma con
esos códigos (lo calcula la base de datos: sp_sku_calcular).

v7.0: estas clases son solo el PLANO de las tablas (columnas, llaves, índices y
restricciones) con el que db.create_all() crea la base. No hay lógica aquí: toda lectura
y escritura de negocio la hacen los procedimientos y funciones de db/procedimientos.sql.
"""

from sqlalchemy import CheckConstraint, ForeignKey, UniqueConstraint

from .extensions import db


# Tabla puente Usuario <-> Rol (relación N a N)
usuario_rol = db.Table(
    "usuario_rol",
    db.Column("usuario_id", db.Integer, ForeignKey("usuario.id", ondelete="CASCADE"), primary_key=True),
    db.Column("rol_id", db.Integer, ForeignKey("rol.id", ondelete="CASCADE"), primary_key=True),
)

# Tabla puente Rol <-> Permiso
rol_permiso = db.Table(
    "rol_permiso",
    db.Column("rol_id", db.Integer, ForeignKey("rol.id", ondelete="CASCADE"), primary_key=True),
    db.Column("permiso_id", db.Integer, ForeignKey("permiso.id", ondelete="CASCADE"), primary_key=True),
)


class Permiso(db.Model):
    """Permiso atómico que un rol puede otorgar."""

    __tablename__ = "permiso"
    id = db.Column(db.Integer, primary_key=True)
    codigo = db.Column(db.String(60), nullable=False, unique=True)
    descripcion = db.Column(db.String(200), nullable=False)


class Rol(db.Model):
    """Rol funcional dentro de Coolbox."""

    __tablename__ = "rol"
    id = db.Column(db.Integer, primary_key=True)
    codigo = db.Column(db.String(40), nullable=False, unique=True)
    nombre = db.Column(db.String(80), nullable=False)
    descripcion = db.Column(db.String(240), nullable=False)
    es_admin = db.Column(db.Boolean, nullable=False)


class Usuario(db.Model):
    """Personal de la tienda. El correo se genera automáticamente."""

    __tablename__ = "usuario"
    id = db.Column(db.Integer, primary_key=True)
    dni = db.Column(db.String(15), nullable=False, unique=True)
    nombres = db.Column(db.String(120), nullable=False)
    apellido_paterno = db.Column(db.String(80), nullable=False)
    apellido_materno = db.Column(db.String(80), nullable=False)
    email = db.Column(db.String(180), nullable=False, unique=True)
    telefono = db.Column(db.String(20))
    direccion = db.Column(db.String(200))
    password_hash = db.Column(db.String(255), nullable=False)
    estado = db.Column(db.String(12), nullable=False)  # activo | inactivo
    fecha_ingreso = db.Column(db.Date, nullable=False)
    creado_en = db.Column(db.DateTime(timezone=True), nullable=False)
    # Seguridad de la cuenta
    debe_cambiar_password = db.Column(db.Boolean, nullable=False)
    intentos_fallidos = db.Column(db.Integer, nullable=False)
    bloqueado_hasta = db.Column(db.DateTime(timezone=True))
    ultimo_acceso = db.Column(db.DateTime(timezone=True))
    # PIN de supervisor: autoriza acciones restringidas en la caja de otro usuario
    pin_hash = db.Column(db.String(255))
    pin_intentos = db.Column(db.Integer, nullable=False)
    pin_bloqueado_hasta = db.Column(db.DateTime(timezone=True))


class Familia(db.Model):
    """Familia de productos (primer nivel del SKU). Tabla histórica `categoria`."""

    __tablename__ = "categoria"
    id = db.Column(db.Integer, primary_key=True)
    codigo = db.Column(db.String(2), unique=True)  # "10", "20", ...
    nombre = db.Column(db.String(80), nullable=False, unique=True)
    descripcion = db.Column(db.String(200))


class Subfamilia(db.Model):
    """Subfamilia dentro de una familia (segundo nivel del SKU)."""

    __tablename__ = "subfamilia"
    __table_args__ = (UniqueConstraint("familia_id", "codigo", name="uq_subfamilia_codigo"),)
    id = db.Column(db.Integer, primary_key=True)
    familia_id = db.Column(db.Integer, ForeignKey("categoria.id", ondelete="CASCADE"), nullable=False)
    codigo = db.Column(db.String(2), nullable=False)
    nombre = db.Column(db.String(80), nullable=False)


class Marca(db.Model):
    """Marca comercial (tercer nivel del SKU)."""

    __tablename__ = "marca"
    id = db.Column(db.Integer, primary_key=True)
    codigo = db.Column(db.String(2), nullable=False, unique=True)
    nombre = db.Column(db.String(80), nullable=False, unique=True)


class Producto(db.Model):
    __tablename__ = "producto"
    __table_args__ = (
        CheckConstraint("precio >= 0", name="ck_producto_precio"),
        CheckConstraint("stock >= 0", name="ck_producto_stock"),
    )
    id = db.Column(db.Integer, primary_key=True)
    # SKU interno de 8 dígitos (familia + subfamilia + marca + correlativo)
    sku = db.Column(db.String(8), unique=True)
    # Código de referencia del fabricante / proveedor (p. ej. "HP15FC0025-T")
    codigo = db.Column(db.String(30), nullable=False, unique=True)
    nombre = db.Column(db.String(180), nullable=False)
    descripcion = db.Column(db.String(500))
    categoria_id = db.Column(db.Integer, ForeignKey("categoria.id", ondelete="RESTRICT"), nullable=False)
    subfamilia_id = db.Column(db.Integer, ForeignKey("subfamilia.id", ondelete="RESTRICT"))
    marca_id = db.Column(db.Integer, ForeignKey("marca.id", ondelete="RESTRICT"))
    precio = db.Column(db.Numeric(10, 2), nullable=False)
    stock = db.Column(db.Integer, nullable=False)
    stock_minimo = db.Column(db.Integer, nullable=False)
    activo = db.Column(db.Boolean, nullable=False)
    # URL pública (https://...) o imagen subida como data URL (data:image/jpeg;base64,...)
    imagen_url = db.Column(db.Text)


class MovimientoStock(db.Model):
    """Traza interna de stock (auditoría): cada cambio queda registrado con su motivo y autor.

    La escribe el procedimiento sp_stock_mover: alta de producto, Almacén, ventas, anulaciones,
    devoluciones y pedidos de la tienda online.
    """

    __tablename__ = "movimiento_stock"
    # tipo: inicial | entrada | salida | ajuste | venta | anulacion | pedido_web | cancel_web | devolucion

    id = db.Column(db.Integer, primary_key=True)
    producto_id = db.Column(db.Integer, ForeignKey("producto.id", ondelete="CASCADE"), nullable=False, index=True)
    tipo = db.Column(db.String(12), nullable=False)
    cantidad = db.Column(db.Integer, nullable=False)  # positivo entra, negativo sale
    stock_anterior = db.Column(db.Integer, nullable=False)
    stock_nuevo = db.Column(db.Integer, nullable=False)
    motivo = db.Column(db.String(240))
    usuario_id = db.Column(db.Integer, ForeignKey("usuario.id", ondelete="SET NULL"))
    venta_id = db.Column(db.Integer, ForeignKey("venta.id", ondelete="SET NULL"))
    fecha = db.Column(db.DateTime(timezone=True), nullable=False, index=True)


class Caja(db.Model):
    """Turno de caja de un cajero.

    El cajero abre su caja con un fondo inicial en efectivo, registra sus
    ventas en ella y al terminar el turno la cierra con un arqueo: cuenta el
    efectivo y el sistema calcula la diferencia contra lo esperado.
    """

    __tablename__ = "caja"

    id = db.Column(db.Integer, primary_key=True)
    codigo = db.Column(db.String(20), nullable=False, unique=True)  # C-000001
    usuario_id = db.Column(db.Integer, ForeignKey("usuario.id", ondelete="RESTRICT"), nullable=False, index=True)
    estado = db.Column(db.String(10), nullable=False)  # abierta | cerrada
    fecha_apertura = db.Column(db.DateTime(timezone=True), nullable=False, index=True)
    monto_apertura = db.Column(db.Numeric(10, 2), nullable=False)
    # Arqueo (se completa al cerrar)
    fecha_cierre = db.Column(db.DateTime(timezone=True))
    efectivo_esperado = db.Column(db.Numeric(10, 2))
    efectivo_contado = db.Column(db.Numeric(10, 2))
    diferencia = db.Column(db.Numeric(10, 2))
    conteo_json = db.Column(db.Text)  # {"200": 1, "100": 3, ...} denominaciones contadas
    observacion_cierre = db.Column(db.String(240))
    # Conciliación de medios electrónicos: {"tarjeta": {"sistema": x, "declarado": y, "diferencia": z}, ...}
    conciliacion_json = db.Column(db.Text)
    autorizacion_cierre_id = db.Column(db.Integer)  # si cerró con diferencia, quién lo autorizó


class Venta(db.Model):
    __tablename__ = "venta"
    # Medio de pago: efectivo | tarjeta (POS) | yape | plin (ver sp_pagos_catalogo); "qr" solo en ventas antiguas.

    id = db.Column(db.Integer, primary_key=True)
    codigo = db.Column(db.String(20), nullable=False, unique=True)  # V-000001
    usuario_id = db.Column(db.Integer, ForeignKey("usuario.id", ondelete="RESTRICT"), nullable=False, index=True)
    rol_id = db.Column(db.Integer, ForeignKey("rol.id", ondelete="RESTRICT"), nullable=False)
    fecha = db.Column(db.DateTime(timezone=True), nullable=False, index=True)
    # Nombre o razón social del cliente: obligatorio al registrar la venta.
    cliente_nombre = db.Column(db.String(180))
    # DNI/CE/RUC del cliente: obligatorio en toda boleta o factura.
    cliente_documento = db.Column(db.String(15))
    # Datos verificados por el servidor en RENIEC/SUNAT (o tomados del maestro de clientes):
    # nombres y apellidos por separado (DNI), dirección fiscal y ubigeo (RUC).
    cliente_nombres = db.Column(db.String(120))
    cliente_apellidos = db.Column(db.String(160))
    cliente_direccion = db.Column(db.String(240))
    cliente_ubigeo = db.Column(db.String(6))
    cliente_verificado = db.Column(db.String(10))  # RENIEC | SUNAT | CLIENTES | NULL (a mano)
    # Medio con el que se cobró la venta (uno solo); el detalle del cobro está en venta_pago.
    metodo_pago = db.Column(db.String(30), nullable=False)
    descuento = db.Column(db.Numeric(10, 2), nullable=False)
    subtotal = db.Column(db.Numeric(10, 2), nullable=False)
    igv = db.Column(db.Numeric(10, 2), nullable=False)
    total = db.Column(db.Numeric(10, 2), nullable=False)
    monto_recibido = db.Column(db.Numeric(10, 2))  # solo pagos en efectivo
    vuelto = db.Column(db.Numeric(10, 2))
    estado = db.Column(db.String(15), nullable=False)  # completada | anulada
    # Trazabilidad de la anulación
    anulada_por_id = db.Column(db.Integer, ForeignKey("usuario.id", ondelete="SET NULL"))
    fecha_anulacion = db.Column(db.DateTime(timezone=True))
    motivo_anulacion = db.Column(db.String(240))
    # Supervisor que autorizó con PIN (anulación hecha desde la caja del cajero o descuento mayor al permitido)
    autorizada_por_id = db.Column(db.Integer, ForeignKey("usuario.id", ondelete="SET NULL"))
    # Caja (turno) en la que se cobró la venta
    caja_id = db.Column(db.Integer, ForeignKey("caja.id", ondelete="SET NULL"), index=True)
    # Comprobante electrónico (SUNAT): boleta o factura, con sus archivos guardados localmente
    tipo_comprobante = db.Column(db.String(10))  # boleta | factura
    comprobante_serie = db.Column(db.String(10))  # B001 | F001
    comprobante_numero = db.Column(db.String(20))
    comprobante_api_id = db.Column(db.Integer)  # id del comprobante en la API de facturación
    comprobante_pdf = db.Column(db.String(300))  # ruta relativa del PDF guardado
    comprobante_xml = db.Column(db.String(300))  # ruta relativa del XML guardado
    comprobante_cdr = db.Column(db.String(300))  # constancia de recepción de la SUNAT (zip)
    estado_sunat = db.Column(db.String(15), nullable=False)  # pendiente | aceptado | error | no_aplica
    sunat_mensaje = db.Column(db.String(300))
    sunat_intentos = db.Column(db.Integer, nullable=False)


class VentaDetalle(db.Model):
    __tablename__ = "venta_detalle"
    __table_args__ = (UniqueConstraint("venta_id", "producto_id", name="uq_venta_producto"),)
    id = db.Column(db.Integer, primary_key=True)
    venta_id = db.Column(db.Integer, ForeignKey("venta.id", ondelete="CASCADE"), nullable=False)
    producto_id = db.Column(db.Integer, ForeignKey("producto.id", ondelete="RESTRICT"), nullable=False)
    cantidad = db.Column(db.Integer, nullable=False)
    precio_unitario = db.Column(db.Numeric(10, 2), nullable=False)
    subtotal = db.Column(db.Numeric(10, 2), nullable=False)  # neto de la promoción
    # Promoción aplicada a la línea (2x1, % de descuento...). Se guarda el nombre
    # para que el ticket siga mostrándolo aunque la promoción se edite o venza.
    descuento = db.Column(db.Numeric(10, 2), nullable=False)
    promocion_id = db.Column(db.Integer)
    promocion_nombre = db.Column(db.String(120))


class VentaPago(db.Model):
    """Detalle del pago de una venta: una fila por venta (un solo medio de pago).

    Para tarjeta, Yape y Plin se guarda el N° de operación del voucher o
    de la app: con él se concilia contra el cierre del POS o el reporte de Yape.
    Nunca se guarda el número de la tarjeta.
    """

    __tablename__ = "venta_pago"
    id = db.Column(db.Integer, primary_key=True)
    venta_id = db.Column(db.Integer, ForeignKey("venta.id", ondelete="CASCADE"), nullable=False, index=True)
    metodo = db.Column(db.String(20), nullable=False)
    monto = db.Column(db.Numeric(10, 2), nullable=False)  # importe aplicado a la venta
    monto_recibido = db.Column(db.Numeric(10, 2))  # solo efectivo
    vuelto = db.Column(db.Numeric(10, 2))
    proveedor = db.Column(db.String(30))  # OpenPay, Niubiz, Izipay... / app de la billetera
    tipo_tarjeta = db.Column(db.String(10))  # debito | credito
    marca_tarjeta = db.Column(db.String(20))  # Visa | Mastercard | American Express | Diners Club
    nro_operacion = db.Column(db.String(30), index=True)


class MovimientoCaja(db.Model):
    """Retiro parcial de efectivo (sangría) autorizado por un supervisor."""

    __tablename__ = "movimiento_caja"
    id = db.Column(db.Integer, primary_key=True)
    caja_id = db.Column(db.Integer, ForeignKey("caja.id", ondelete="CASCADE"), nullable=False, index=True)
    tipo = db.Column(db.String(10), nullable=False)  # retiro
    monto = db.Column(db.Numeric(10, 2), nullable=False)
    motivo = db.Column(db.String(240))
    usuario_id = db.Column(db.Integer, ForeignKey("usuario.id", ondelete="SET NULL"))
    supervisor_id = db.Column(db.Integer, ForeignKey("usuario.id", ondelete="SET NULL"))
    autorizacion_id = db.Column(db.Integer)
    fecha = db.Column(db.DateTime(timezone=True), nullable=False)


class Autorizacion(db.Model):
    """Bitácora de autorizaciones con PIN de supervisor (aprobadas y rechazadas).

    Una autorización aprobada entrega un token de un solo uso, válido por
    pocos segundos y solo para la acción (y la venta) indicada.
    """

    __tablename__ = "autorizacion"
    id = db.Column(db.Integer, primary_key=True)
    accion = db.Column(db.String(30), nullable=False, index=True)
    solicitante_id = db.Column(db.Integer, ForeignKey("usuario.id", ondelete="SET NULL"))
    supervisor_id = db.Column(db.Integer, ForeignKey("usuario.id", ondelete="SET NULL"))
    caja_id = db.Column(db.Integer, ForeignKey("caja.id", ondelete="SET NULL"), index=True)
    venta_id = db.Column(db.Integer, ForeignKey("venta.id", ondelete="SET NULL"))
    monto = db.Column(db.Numeric(10, 2))
    motivo = db.Column(db.String(60))
    comentario = db.Column(db.String(240))
    detalle = db.Column(db.String(240))  # p. ej. producto retirado del carrito
    resultado = db.Column(db.String(20), nullable=False)  # aprobada | pin_invalido | bloqueado | rechazada
    token_hash = db.Column(db.String(64), index=True)
    usada = db.Column(db.Boolean, nullable=False)
    expira_en = db.Column(db.DateTime(timezone=True))
    fecha = db.Column(db.DateTime(timezone=True), nullable=False, index=True)


class Devolucion(db.Model):
    """Devolución de productos de una venta ya cobrada (después de la compra).

    Se hace en caja, con el PIN de un supervisor. El dinero sale de la caja del
    cajero que atiende (efectivo) o se extorna al mismo medio electrónico, y ante
    la SUNAT se emite una nota de crédito que modifica la boleta o factura.
    """

    __tablename__ = "devolucion"
    __table_args__ = (CheckConstraint("total > 0", name="ck_devolucion_total"),)

    id = db.Column(db.Integer, primary_key=True)
    codigo = db.Column(db.String(20), nullable=False, unique=True)  # D-000001
    venta_id = db.Column(db.Integer, ForeignKey("venta.id", ondelete="RESTRICT"), nullable=False, index=True)
    caja_id = db.Column(db.Integer, ForeignKey("caja.id", ondelete="SET NULL"), index=True)
    usuario_id = db.Column(db.Integer, ForeignKey("usuario.id", ondelete="RESTRICT"), nullable=False)
    autorizada_por_id = db.Column(db.Integer, ForeignKey("usuario.id", ondelete="SET NULL"))
    fecha = db.Column(db.DateTime(timezone=True), nullable=False, index=True)
    motivo = db.Column(db.String(240), nullable=False)
    cod_motivo = db.Column(db.String(2), nullable=False)  # Catálogo 09 SUNAT: 06 total, 07 por ítem
    total = db.Column(db.Numeric(10, 2), nullable=False)
    metodo_reembolso = db.Column(db.String(20), nullable=False)  # efectivo | tarjeta | qr | yape | plin
    nro_operacion = db.Column(db.String(30))  # extorno en POS o app
    # Nota de crédito electrónica (mismos nombres que en Venta para reutilizar el servicio SUNAT)
    comprobante_serie = db.Column(db.String(10))
    comprobante_numero = db.Column(db.String(20))
    comprobante_api_id = db.Column(db.Integer)
    comprobante_pdf = db.Column(db.String(300))
    comprobante_xml = db.Column(db.String(300))
    comprobante_cdr = db.Column(db.String(300))
    estado_sunat = db.Column(db.String(15), nullable=False)
    sunat_mensaje = db.Column(db.String(300))
    sunat_intentos = db.Column(db.Integer, nullable=False)


class DevolucionDetalle(db.Model):
    __tablename__ = "devolucion_detalle"
    __table_args__ = (
        CheckConstraint("cantidad > 0", name="ck_devolucion_detalle_cantidad"),
        UniqueConstraint("devolucion_id", "venta_detalle_id", name="uq_devolucion_linea"),
    )
    id = db.Column(db.Integer, primary_key=True)
    devolucion_id = db.Column(db.Integer, ForeignKey("devolucion.id", ondelete="CASCADE"), nullable=False, index=True)
    venta_detalle_id = db.Column(
        db.Integer, ForeignKey("venta_detalle.id", ondelete="RESTRICT"), nullable=False, index=True
    )
    cantidad = db.Column(db.Integer, nullable=False)
    monto = db.Column(db.Numeric(10, 2), nullable=False)  # importe devuelto (con IGV, neto de descuentos)
    # False: el producto vuelve con falla y va a servicio técnico o merma, no al stock vendible
    reingresa_stock = db.Column(db.Boolean, nullable=False)


# Alias para el código que aún habla de "Categoria"
Categoria = Familia


# Modelos de la tienda online (clientes, sedes, promociones y pedidos)
from .models_tienda import (  # noqa: E402,F401
    Cliente,
    CodigoAcceso,
    Pedido,
    PedidoComprobante,
    PedidoDetalle,
    PedidoDevolucion,
    PedidoDevolucionDetalle,
    Promocion,
    PromocionProducto,
    Sede,
)

# Maestro de clientes e integración con el grupo pareado
from .models_integracion import (  # noqa: E402,F401
    ApiTraza,
    ClienteStage,
    IntegracionLote,
    MaestroCliente,
)

# Gestor documental de comprobantes (PDF, XML y CDR)
from .models_archivos import ComprobanteArchivo  # noqa: E402,F401
