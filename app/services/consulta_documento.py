"""Consulta del nombre del cliente por su documento (RENIEC para DNI, SUNAT para RUC).

Usa un servicio externo configurable (CONSULTA_DNI_URL, CONSULTA_RUC_URL y CONSULTA_TOKEN),
por ejemplo Decolecta, que da un token gratuito. El formato de respuesta varía según el
proveedor, por eso se aceptan los nombres de campo más comunes. Si no hay token o el
servicio no responde, la caja escribe el nombre a mano.
"""

import logging
import re
import threading
import time

import requests
from flask import current_app

from ..errors import ApiError

log = logging.getLogger("coolbox.consulta_documento")


def _nombre_persona(d):
    completo = d.get("full_name") or d.get("nombre_completo") or d.get("nombreCompleto")
    if completo:
        return completo
    partes = [
        d.get("first_name") or d.get("nombres"),
        d.get("first_last_name") or d.get("apellidoPaterno") or d.get("apellido_paterno"),
        d.get("second_last_name") or d.get("apellidoMaterno") or d.get("apellido_materno"),
    ]
    return " ".join(p for p in partes if p)


def _nombre_empresa(d):
    return d.get("razon_social") or d.get("razonSocial") or d.get("nombre") or ""


# Caché en memoria: el mismo documento no gasta otra consulta del plan durante 7 días.
_CACHE_SEGUNDOS = 7 * 24 * 3600
_CACHE_MAX = 2000
_cache = {}
_cache_lock = threading.Lock()


def _de_cache(numero):
    with _cache_lock:
        item = _cache.get(numero)
        if item and item[0] > time.monotonic():
            return dict(item[1])
        _cache.pop(numero, None)
    return None


def _a_cache(numero, datos):
    with _cache_lock:
        if len(_cache) >= _CACHE_MAX:
            _cache.pop(next(iter(_cache)))
        _cache[numero] = (time.monotonic() + _CACHE_SEGUNDOS, dict(datos))


def recordar(numero, datos):
    """Guarda lo que el servidor vio para ese documento (RENIEC/SUNAT o maestro de clientes)."""
    _a_cache(re.sub(r"\D", "", str(numero or "")), datos)


def recordado(numero):
    """Datos que el propio servidor consultó para ese documento, o None. La venta solo confía
    en esto (nunca en nombres o direcciones enviados por el navegador)."""
    return _de_cache(re.sub(r"\D", "", str(numero or "")))


def _detalle_empresa(d):
    """Dirección fiscal y situación del RUC (la SUNAT puede rechazar facturas a RUC no activos)."""
    partes = [d.get("direccion") or d.get("dirección")]
    lugar = " - ".join(x for x in (d.get("distrito"), d.get("provincia"), d.get("departamento")) if x)
    if lugar and lugar not in (partes[0] or ""):
        partes.append(lugar)
    estado = (d.get("estado") or "").strip().upper()
    condicion = (d.get("condicion") or "").strip().upper()
    aviso = None
    if estado and estado != "ACTIVO":
        aviso = f"El RUC figura como {estado} en la SUNAT."
    elif condicion and condicion != "HABIDO":
        aviso = f"El RUC figura como {condicion} en la SUNAT."
    return {
        "direccion": ", ".join(p.strip() for p in partes if p and p.strip() and p.strip() != "-")[:240] or None,
        "ubigeo": d.get("ubigeo") or None,
        "estado": estado or None,
        "condicion": condicion or None,
        "aviso": aviso,
    }


def _partes_persona(d):
    return {
        "nombres": (d.get("first_name") or d.get("nombres") or "").strip() or None,
        "apellido_paterno": (d.get("first_last_name") or d.get("apellidoPaterno") or d.get("apellido_paterno") or "").strip() or None,
        "apellido_materno": (d.get("second_last_name") or d.get("apellidoMaterno") or d.get("apellido_materno") or "").strip() or None,
    }


def consultar(numero):
    """{'documento', 'tipo', 'nombre', 'fuente', ...} o ApiError si no se puede consultar.
    DNI: además nombres y apellidos por separado. RUC: además dirección fiscal, estado,
    condición y un aviso si no está ACTIVO y HABIDO."""
    numero = re.sub(r"\D", "", str(numero or ""))
    if len(numero) not in (8, 11):
        raise ApiError("documento_invalido", "Solo se consultan DNI (8 dígitos) o RUC (11).", 400)
    guardado = _de_cache(numero)
    if guardado:
        return guardado
    cfg = current_app.config
    if not cfg.get("CONSULTA_TOKEN"):
        raise ApiError(
            "consulta_no_configurada", "La consulta a RENIEC/SUNAT no está configurada: escriba el nombre.", 503
        )
    es_ruc = len(numero) == 11
    url = (cfg["CONSULTA_RUC_URL"] if es_ruc else cfg["CONSULTA_DNI_URL"]).format(numero=numero)
    try:
        resp = requests.get(
            url,
            timeout=cfg.get("CONSULTA_TIMEOUT", 8),
            headers={"Authorization": f"Bearer {cfg['CONSULTA_TOKEN']}", "Accept": "application/json"},
        )
    except requests.RequestException as exc:
        log.warning("Consulta de %s sin respuesta: %s", "RUC" if es_ruc else "DNI", exc)
        raise ApiError("consulta_sin_respuesta", "El servicio de consulta no respondió: escriba el nombre.", 503) from None
    if resp.status_code in (401, 403):
        log.warning("Consulta de documento: token rechazado o sin consultas disponibles (%s)", resp.status_code)
        raise ApiError("consulta_sin_respuesta", "La consulta a RENIEC/SUNAT no está disponible (token o límite del plan): escriba el nombre.", 503)
    if resp.status_code in (400, 404, 422):  # Decolecta responde 400 {"error": ...} si no existe
        raise ApiError("documento_no_encontrado", "No se encontró el documento. Verifíquelo o escriba el nombre.", 404)
    if resp.status_code >= 400:
        log.warning("Consulta de documento respondió %s", resp.status_code)
        raise ApiError("consulta_sin_respuesta", "El servicio de consulta no está disponible: escriba el nombre.", 503)
    try:
        datos = resp.json()
    except ValueError:
        raise ApiError("consulta_sin_respuesta", "El servicio de consulta respondió en un formato inesperado.", 503) from None
    datos = datos.get("data", datos) if isinstance(datos, dict) else {}
    nombre = (_nombre_empresa(datos) if es_ruc else _nombre_persona(datos)).strip()
    if not nombre:
        raise ApiError("documento_no_encontrado", "No se encontró el documento. Verifíquelo o escriba el nombre.", 404)
    resultado = {
        "documento": numero,
        "tipo": "RUC" if es_ruc else "DNI",
        "nombre": nombre[:180],
        "fuente": "SUNAT" if es_ruc else "RENIEC",
        **(_detalle_empresa(datos) if es_ruc else _partes_persona(datos)),
    }
    _a_cache(numero, resultado)
    return resultado
