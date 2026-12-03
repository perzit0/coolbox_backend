"""Reportes de operación para Supervisor de Caja y Administrador.

GET /api/reportes/resumen?desde=AAAA-MM-DD&hasta=AAAA-MM-DD
    Indicadores, ventas por día, por método de pago, por vendedor, por
    familia y top de productos. Sin fechas: últimos 30 días.
GET /api/reportes/inventario
    Valorización del inventario y productos con stock bajo o agotado.

Los cálculos los hace la base de datos (sp_reporte_resumen y sp_reporte_inventario).
"""

from flask import Blueprint, jsonify, request
from flask_jwt_extended import jwt_required

from ..services import procedimientos as sp
from .auth import require_permiso

bp = Blueprint("reportes", __name__)


@bp.get("/reportes/resumen")
@jwt_required()
def resumen():
    require_permiso("reportes.ver")
    reporte = sp.fila("sp_reporte_resumen", request.args.get("desde"), request.args.get("hasta"), sp.cfg())["reporte"]
    return jsonify(reporte)


@bp.get("/reportes/inventario")
@jwt_required()
def inventario():
    require_permiso("reportes.ver")
    return jsonify(sp.fila("sp_reporte_inventario")["reporte"])
