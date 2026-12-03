"""Catálogo: familias, subfamilias, marcas, productos (con SKU) y movimientos de almacén (stock).

El SKU de 8 dígitos (familia + subfamilia + marca + correlativo), las validaciones del
formulario y la traza de stock (movimiento_stock) se hacen en la base de datos
(sp_producto_crear, sp_producto_editar, sp_stock_actualizar, sp_stock_mover).
"""

from flask import Blueprint, jsonify, request
from flask_jwt_extended import jwt_required

from ..extensions import db
from ..services import procedimientos as sp
from .auth import require_permiso, sesion, usuario_actual

bp = Blueprint("productos", __name__)


# ---------------------------------------------------------------- catálogo base


@bp.get("/familias")
@jwt_required()
def listar_familias():
    sesion()  # solo personal de la tienda (no sesiones de clientes)
    return jsonify(familias=sp.columna("sp_familias_listar", "familia"))


@bp.get("/marcas")
@jwt_required()
def listar_marcas():
    sesion()  # solo personal de la tienda (no sesiones de clientes)
    return jsonify(marcas=sp.columna("sp_marcas_listar", "marca"))


@bp.post("/marcas")
@jwt_required()
def crear_marca():
    """Registra una marca nueva con el siguiente código libre (01-99)."""
    require_permiso("productos.crear")
    nombre = sp.texto((request.get_json(silent=True) or {}).get("nombre"))
    resultado = sp.llamar("sp_marca_crear", nombre)
    db.session.commit()
    return jsonify(marca=resultado["p_marca"]), 201


@bp.get("/productos/sku-preview")
@jwt_required()
def sku_preview():
    """SKU que se asignaría con la subfamilia y marca elegidas (antes de guardar)."""
    require_permiso("productos.crear")
    fila = sp.fila("sp_sku_preview", request.args.get("subfamilia_id"), request.args.get("marca_id"))
    return jsonify(sku=fila["sku"])


# ---------------------------------------------------------------- productos


@bp.get("/productos")
@jwt_required()
def listar_productos():
    require_permiso("productos.ver")
    productos = sp.columna(
        "sp_productos_listar",
        "producto",
        (request.args.get("q") or "").strip() or None,
        request.args.get("familia_id", type=int) or request.args.get("categoria_id", type=int),
        request.args.get("subfamilia_id", type=int),
        request.args.get("marca_id", type=int),
        request.args.get("estado_stock"),  # bajo | agotado
        request.args.get("solo_activos", "1") == "1",
    )
    return jsonify(productos=productos)


@bp.get("/productos/<int:producto_id>")
@jwt_required()
def obtener_producto(producto_id):
    require_permiso("productos.ver")
    return jsonify(producto=sp.uno("sp_producto_obtener", "producto", producto_id))


@bp.post("/productos")
@jwt_required()
def crear_producto():
    require_permiso("productos.crear")
    resultado = sp.llamar(
        "sp_producto_crear", sp.entidad(request.get_json(silent=True) or {}), usuario_actual()["id"], sp.cfg()
    )
    db.session.commit()
    return jsonify(producto=resultado["p_producto"]), 201


@bp.patch("/productos/<int:producto_id>")
@jwt_required()
def editar_producto(producto_id):
    """Edita datos comerciales. El SKU, la subfamilia y la marca no cambian
    (el SKU es inmutable) y el stock solo se modifica desde Almacén
    (POST /productos/<id>/stock), que deja la traza en movimiento_stock."""
    require_permiso("productos.editar")
    resultado = sp.llamar("sp_producto_editar", producto_id, sp.entidad(request.get_json(silent=True) or {}), sp.cfg())
    db.session.commit()
    return jsonify(producto=resultado["p_producto"])


# ---------------------------------------------------------------- stock (pantalla Almacén)


@bp.post("/productos/<int:producto_id>/stock")
@jwt_required()
def actualizar_stock(producto_id):
    """Registra un movimiento de almacén.

    Body: {"tipo": "entrada"|"salida"|"ajuste", "cantidad": int, "motivo": str}
      - entrada: suma la cantidad (recepción de mercadería)
      - salida:  resta la cantidad (merma, traslado, garantía...)
      - ajuste:  fija el stock al valor de `cantidad` (conteo físico)
    Compatibilidad: también acepta {"delta": n} o {"stock": n}.
    """
    require_permiso("stock.actualizar")
    resultado = sp.llamar(
        "sp_stock_actualizar", producto_id, sp.entidad(request.get_json(silent=True) or {}), usuario_actual()["id"]
    )
    db.session.commit()
    return jsonify(producto=resultado["p_producto"])
