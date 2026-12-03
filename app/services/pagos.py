"""Catálogos de medios de pago (los mismos para la caja y la tienda online).

Regla de negocio (v6.1): cada venta en caja se cobra con UN SOLO medio de pago.
La tabla `venta_pago` se mantiene y guarda una fila por venta con el detalle del
cobro (efectivo recibido y vuelto, o N° de operación del POS / la app).
"""

# Medios que se pueden elegir al cobrar una venta nueva en caja.
METODOS_COBRO = ("efectivo", "tarjeta", "yape", "plin")
# Todos los medios que pueden aparecer en el historial: "qr" (QR del POS) ya no se
# ofrece al cobrar, pero puede figurar en ventas antiguas y en sus filtros.
METODOS_PAGO = ("efectivo", "tarjeta", "qr", "yape", "plin")
# Medios que no son efectivo: se concilian al cerrar la caja contra el POS o la app.
METODOS_ELECTRONICOS = ("tarjeta", "qr", "yape", "plin")
# Proveedores de POS aceptados (el de la tienda se configura con POS_PROVEEDOR).
PROVEEDORES_POS = ("OpenPay", "Niubiz", "Izipay", "Culqi", "Otro")
MARCAS_TARJETA = ("Visa", "Mastercard", "American Express", "Diners Club")
TIPOS_TARJETA = ("debito", "credito")
