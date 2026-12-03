"""Modelos de la tienda online.

- Cliente: comprador de la tienda web. A diferencia de los colaboradores
  (correo @coolbox.com.pe generado por el sistema), el cliente usa su propio
  correo (Gmail, Outlook, Hotmail, Yahoo...). Puede entrar con contraseña,
  con Google o con un código enviado a su correo, o comprar como invitado
  dejando solo su correo.
- Sede: tienda física donde el cliente recoge su pedido (sin delivery).
- Promocion: promoción que el administrador crea y aplica por un tiempo
  (2x1, 3x2, % de descuento, precio especial...). Aplica a la tienda online,
  a la caja o a ambas.
- Pedido: compra online con recojo en sede.
"""

from sqlalchemy import CheckConstraint, ForeignKey, UniqueConstraint

from .extensions import db


class Cliente(db.Model):
    __tablename__ = "cliente"
    id = db.Column(db.Integer, primary_key=True)
    email = db.Column(db.String(160), nullable=False, unique=True, index=True)
    nombres = db.Column(db.String(120))
    apellidos = db.Column(db.String(160))
    tipo_documento = db.Column(db.String(10))  # DNI | CE | PASAPORTE
    nro_documento = db.Column(db.String(15))
    celular = db.Column(db.String(15))
    password_hash = db.Column(db.String(255))  # opcional: puede entrar con Google o código
    google_sub = db.Column(db.String(64), unique=True)
    acepta_terminos = db.Column(db.Boolean, nullable=False)
    acepta_promociones = db.Column(db.Boolean, nullable=False)
    email_verificado = db.Column(db.Boolean, nullable=False)
    fecha_registro = db.Column(db.DateTime(timezone=True), nullable=False)
    ultimo_acceso = db.Column(db.DateTime(timezone=True))


class CodigoAcceso(db.Model):
    """Código de 6 dígitos enviado al correo del cliente para ingresar sin contraseña."""

    __tablename__ = "codigo_acceso"
    id = db.Column(db.Integer, primary_key=True)
    email = db.Column(db.String(160), nullable=False, index=True)
    codigo_hash = db.Column(db.String(255), nullable=False)
    intentos = db.Column(db.Integer, nullable=False)
    usado = db.Column(db.Boolean, nullable=False)
    expira_en = db.Column(db.DateTime(timezone=True), nullable=False)
    creado_en = db.Column(db.DateTime(timezone=True), nullable=False)


class Sede(db.Model):
    __tablename__ = "sede"
    id = db.Column(db.Integer, primary_key=True)
    codigo = db.Column(db.String(10), nullable=False, unique=True)
    nombre = db.Column(db.String(120), nullable=False)
    direccion = db.Column(db.String(200), nullable=False)
    distrito = db.Column(db.String(80), nullable=False)
    lat = db.Column(db.Float, nullable=False)
    lng = db.Column(db.Float, nullable=False)
    horario = db.Column(db.String(60))
    activa = db.Column(db.Boolean, nullable=False)


class Promocion(db.Model):
    __tablename__ = "promocion"
    __table_args__ = (CheckConstraint("fecha_fin > fecha_inicio", name="ck_promocion_fechas"),)
    id = db.Column(db.Integer, primary_key=True)
    nombre = db.Column(db.String(120), nullable=False)
    descripcion = db.Column(db.String(300))
    tipo = db.Column(db.String(20), nullable=False)  # ver sp_promo_catalogo
    valor = db.Column(db.Numeric(10, 2))  # %, S/ o precio según el tipo
    lleva = db.Column(db.Integer)  # N de "lleva N paga M" o mínimo de unidades
    paga = db.Column(db.Integer)  # M de "lleva N paga M"
    codigo_cupon = db.Column(db.String(30), unique=True)
    monto_minimo = db.Column(db.Numeric(10, 2))  # cupón: compra mínima
    patrocinador = db.Column(db.String(80))  # marca/empresa que auspicia (Samsung, Epson...)
    alcance = db.Column(db.String(12), nullable=False)  # productos | marca | familia | todo
    marca_id = db.Column(db.Integer, ForeignKey("marca.id", ondelete="SET NULL"))
    familia_id = db.Column(db.Integer, ForeignKey("categoria.id", ondelete="SET NULL"))
    canal = db.Column(db.String(10), nullable=False)  # todos | online | tienda
    fecha_inicio = db.Column(db.DateTime(timezone=True), nullable=False)
    fecha_fin = db.Column(db.DateTime(timezone=True), nullable=False)
    activa = db.Column(db.Boolean, nullable=False)
    destacada = db.Column(db.Boolean, nullable=False)  # aparece en el banner del inicio
    creado_por_id = db.Column(db.Integer, ForeignKey("usuario.id", ondelete="SET NULL"))
    creado_en = db.Column(db.DateTime(timezone=True), nullable=False)


class PromocionProducto(db.Model):
    __tablename__ = "promocion_producto"
    promocion_id = db.Column(db.Integer, ForeignKey("promocion.id", ondelete="CASCADE"), primary_key=True)
    producto_id = db.Column(db.Integer, ForeignKey("producto.id", ondelete="CASCADE"), primary_key=True)
    precio_especial = db.Column(db.Numeric(10, 2))  # solo para el tipo PRECIO_ESPECIAL


class Pedido(db.Model):
    """Compra online con recojo en sede.

    Estados: pendiente_pago (PagoEfectivo sin pagar) -> pagado -> listo (preparado en la sede)
    -> entregado. También: cancelado (el stock vuelve) y vencido (CIP no pagado a tiempo).
    """

    __tablename__ = "pedido"
    # estado: pendiente_pago | pagado | listo | entregado | cancelado
    id = db.Column(db.Integer, primary_key=True)
    codigo = db.Column(db.String(20), nullable=False, unique=True)
    cliente_id = db.Column(db.Integer, ForeignKey("cliente.id", ondelete="RESTRICT"), nullable=False, index=True)
    sede_id = db.Column(db.Integer, ForeignKey("sede.id", ondelete="RESTRICT"), nullable=False, index=True)
    estado = db.Column(db.String(20), nullable=False, index=True)
    # Datos del comprador al momento de la compra (el perfil puede cambiar después)
    email = db.Column(db.String(160), nullable=False)
    nombres = db.Column(db.String(120), nullable=False)
    apellidos = db.Column(db.String(160), nullable=False)
    tipo_documento = db.Column(db.String(10), nullable=False)
    nro_documento = db.Column(db.String(15), nullable=False)
    celular = db.Column(db.String(15), nullable=False)
    # Importes (IGV incluido)
    subtotal = db.Column(db.Numeric(10, 2), nullable=False)  # suma de precios regulares
    descuento = db.Column(db.Numeric(10, 2), nullable=False)  # promociones de producto
    descuento_cupon = db.Column(db.Numeric(10, 2), nullable=False)
    cupon = db.Column(db.String(30))
    total = db.Column(db.Numeric(10, 2), nullable=False)
    base = db.Column(db.Numeric(10, 2), nullable=False)
    igv = db.Column(db.Numeric(10, 2), nullable=False)
    # Pago
    metodo_pago = db.Column(db.String(20), nullable=False)  # tarjeta | yape | plin | pagoefectivo
    marca_tarjeta = db.Column(db.String(20))
    ultimos4 = db.Column(db.String(4))
    nro_operacion = db.Column(db.String(30))
    cip = db.Column(db.String(12))  # código PagoEfectivo
    cip_expira = db.Column(db.DateTime(timezone=True))
    fecha = db.Column(db.DateTime(timezone=True), nullable=False, index=True)
    fecha_pago = db.Column(db.DateTime(timezone=True))
    fecha_listo = db.Column(db.DateTime(timezone=True))
    fecha_entrega = db.Column(db.DateTime(timezone=True))
    entregado_por_id = db.Column(db.Integer, ForeignKey("usuario.id", ondelete="SET NULL"))
    motivo_cancelacion = db.Column(db.String(240))


class PedidoComprobante(db.Model):
    """Comprobante electrónico de un pedido online: la boleta al quedar pagado y, si el pedido
    pagado se cancela, la nota de crédito que la anula. Una fila por documento (tabla aparte
    para no repetir columnas en el pedido). Los nombres de columna son los mismos que en
    Venta y Devolucion para usar el mismo servicio SUNAT."""

    __tablename__ = "pedido_comprobante"
    __table_args__ = (UniqueConstraint("pedido_id", "tipo", name="uq_pedido_comprobante_tipo"),)
    # tipo: boleta | nota_credito

    id = db.Column(db.Integer, primary_key=True)
    pedido_id = db.Column(db.Integer, ForeignKey("pedido.id", ondelete="CASCADE"), nullable=False, index=True)
    tipo = db.Column(db.String(15), nullable=False)
    fecha = db.Column(db.DateTime(timezone=True), nullable=False)
    motivo = db.Column(db.String(240))  # solo nota de crédito
    comprobante_serie = db.Column(db.String(10))
    comprobante_numero = db.Column(db.String(20))
    comprobante_api_id = db.Column(db.Integer)
    comprobante_pdf = db.Column(db.String(300))
    comprobante_xml = db.Column(db.String(300))
    comprobante_cdr = db.Column(db.String(300))
    estado_sunat = db.Column(db.String(15), nullable=False)
    sunat_mensaje = db.Column(db.String(300))
    sunat_intentos = db.Column(db.Integer, nullable=False)


class PedidoDetalle(db.Model):
    __tablename__ = "pedido_detalle"
    id = db.Column(db.Integer, primary_key=True)
    pedido_id = db.Column(db.Integer, ForeignKey("pedido.id", ondelete="CASCADE"), nullable=False, index=True)
    producto_id = db.Column(db.Integer, ForeignKey("producto.id", ondelete="RESTRICT"), nullable=False)
    cantidad = db.Column(db.Integer, nullable=False)
    precio_unitario = db.Column(db.Numeric(10, 2), nullable=False)  # precio regular
    descuento = db.Column(db.Numeric(10, 2), nullable=False)
    subtotal = db.Column(db.Numeric(10, 2), nullable=False)  # neto
    promocion_id = db.Column(db.Integer)
    promocion_nombre = db.Column(db.String(120))


class PedidoDevolucion(db.Model):
    """Devolución de productos de un pedido online ya entregado.

    El cliente vuelve a la sede con el producto dentro del plazo (DEVOLUCION_DIAS_MAX desde la
    entrega). El registro y el reingreso al stock los hace el procedimiento sp_pedido_devolver;
    el dinero se extorna al mismo medio con el que pagó y ante la SUNAT se emite una nota de
    crédito que modifica la boleta del pedido (06 si es total, 07 si es por ítem). Las columnas
    del comprobante se llaman igual que en Venta para usar el mismo servicio SUNAT.
    """

    __tablename__ = "pedido_devolucion"
    __table_args__ = (CheckConstraint("total > 0", name="ck_pedido_devolucion_total"),)

    id = db.Column(db.Integer, primary_key=True)
    codigo = db.Column(db.String(20), nullable=False, unique=True)  # DW-000001
    pedido_id = db.Column(db.Integer, ForeignKey("pedido.id", ondelete="RESTRICT"), nullable=False, index=True)
    usuario_id = db.Column(db.Integer, ForeignKey("usuario.id", ondelete="RESTRICT"), nullable=False)
    autorizada_por_id = db.Column(db.Integer, ForeignKey("usuario.id", ondelete="SET NULL"))
    fecha = db.Column(db.DateTime(timezone=True), nullable=False, index=True)
    motivo = db.Column(db.String(240), nullable=False)
    cod_motivo = db.Column(db.String(2), nullable=False)
    total = db.Column(db.Numeric(10, 2), nullable=False)
    metodo_reembolso = db.Column(db.String(20), nullable=False)
    nro_operacion = db.Column(db.String(30))
    comprobante_serie = db.Column(db.String(10))
    comprobante_numero = db.Column(db.String(20))
    comprobante_api_id = db.Column(db.Integer)
    comprobante_pdf = db.Column(db.String(300))
    comprobante_xml = db.Column(db.String(300))
    comprobante_cdr = db.Column(db.String(300))
    estado_sunat = db.Column(db.String(15), nullable=False)
    sunat_mensaje = db.Column(db.String(300))
    sunat_intentos = db.Column(db.Integer, nullable=False)


class PedidoDevolucionDetalle(db.Model):
    __tablename__ = "pedido_devolucion_detalle"
    __table_args__ = (
        CheckConstraint("cantidad > 0", name="ck_pedido_devolucion_detalle_cantidad"),
        UniqueConstraint("devolucion_id", "pedido_detalle_id", name="uq_pedido_devolucion_linea"),
    )
    id = db.Column(db.Integer, primary_key=True)
    devolucion_id = db.Column(
        db.Integer, ForeignKey("pedido_devolucion.id", ondelete="CASCADE"), nullable=False, index=True
    )
    pedido_detalle_id = db.Column(
        db.Integer, ForeignKey("pedido_detalle.id", ondelete="RESTRICT"), nullable=False, index=True
    )
    cantidad = db.Column(db.Integer, nullable=False)
    monto = db.Column(db.Numeric(10, 2), nullable=False)
    reingresa_stock = db.Column(db.Boolean, nullable=False)


