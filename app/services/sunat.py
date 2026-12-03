"""Emisión de comprobantes electrónicos con la API de facturación (fact_api, Laravel + Greenter).

Documentos: boleta (DNI/CE), factura (RUC) y nota de crédito (devoluciones).

Flujo por documento (requerimiento del profesor):
  1. Login en la API (token Bearer).
  2. POST /boletas | /invoices | /credit-notes -> crea el documento (id, serie y correlativo).
  3. POST /{id}/send-sunat                     -> firma y envía a la SUNAT (entorno beta).
  4. POST /{id}/generate-pdf                   -> genera el PDF.
  5. GET  /{id}/download-pdf | -xml | -cdr     -> PDF, XML firmado y CDR (constancia de la SUNAT)
     se guardan en comprobantes/<tipo>/<AAAA>/<MM>/<DD>/<serie-numero>/ y en la nube (ver services/archivos.py).
La ruta de los archivos queda en la base de datos y las consultas posteriores leen el archivo local;
si se perdió, se recupera de la nube y, como último recurso, se vuelve a descargar de la API.

Si un paso falla, el id del documento en la API se conserva y el reintento continúa desde ese
punto, sin crear un documento duplicado (los correlativos de la SUNAT no se pueden reutilizar).

Los datos del documento (cliente, líneas con su precio con IGV, documento que modifica)
los entrega la base de datos (sp_documento_datos) y el resultado se guarda con
sp_documento_guardar. Venta, devolución y comprobantes de pedidos comparten los nombres
de columnas (comprobante_serie, comprobante_api_id, estado_sunat...), por eso el mismo
flujo sirve para todos.
"""

import logging
import time
from decimal import ROUND_HALF_UP, Decimal
from types import SimpleNamespace

import requests
from flask import current_app, send_file

from ..errors import ApiError
from ..extensions import db
from . import archivos
from . import procedimientos as sp

log = logging.getLogger("coolbox.sunat")

# SUNAT admite hasta 10 decimales en el valor unitario; con 6 el total del comprobante
# coincide al céntimo con lo cobrado (con 2 decimales se pierden céntimos al quitar el IGV).
DECIMALES_VALOR = Decimal("0.000001")

# documento -> (ruta en la API, carpeta local, código SUNAT del tipo de comprobante)
DOCUMENTOS = {
    "boleta": ("/boletas", "boletas", "03"),
    "factura": ("/invoices", "facturas", "01"),
    "nota_credito": ("/credit-notes", "notas_credito", "07"),
}


class SunatError(Exception):
    pass


def _cfg(clave, defecto=""):
    return current_app.config.get(clave, defecto)


def _url(ruta):
    return _cfg("SUNAT_API_URL").rstrip("/") + _cfg("SUNAT_API_PREFIX").rstrip("/") + ruta


ESPERA_DESPERTAR = 75  # segundos que se espera a que la API de facturación arranque (Render gratis)
_sin_respuesta_hasta = 0.0  # si ya se esperó en vano, no se vuelve a esperar durante 2 min


def _login():
    """Token de la API de facturación. Si la API está dormida, Render responde 502/503
    mientras arranca: se reintenta cada 5 s hasta ESPERA_DESPERTAR en lugar de fallar."""
    global _sin_respuesta_hasta
    ahora = time.monotonic()
    espera = 0 if ahora < _sin_respuesta_hasta else float(_cfg("SUNAT_ESPERA_DESPERTAR", ESPERA_DESPERTAR))
    limite = ahora + espera
    while True:
        try:
            resp = requests.post(
                _cfg("SUNAT_API_URL").rstrip("/") + _cfg("SUNAT_LOGIN_PATH"),
                json={"email": _cfg("SUNAT_API_EMAIL"), "password": _cfg("SUNAT_API_PASSWORD")},
                headers={"Accept": "application/json"},
                timeout=_cfg("SUNAT_TIMEOUT", 30),
            )
            arrancando = resp.status_code in (502, 503, 504)
        except requests.ConnectionError:
            arrancando, resp = True, None
        if not arrancando:
            _sin_respuesta_hasta = 0.0
            break
        if time.monotonic() + 5 > limite:
            _sin_respuesta_hasta = time.monotonic() + 120
            break
        log.info("La API de facturación está despertando; se reintenta en 5 s")
        time.sleep(5)
    if resp is None:
        raise requests.ConnectionError("La API de facturación no respondió.")
    resp.raise_for_status()
    token = resp.json().get("access_token")
    if not token:
        raise SunatError("La API no devolvió un token de acceso.")
    return {"Authorization": f"Bearer {token}", "Accept": "application/json"}


def _tasa_igv():
    return Decimal(str(_cfg("IGV_RATE", 0.18)))


def _valor_unitario(precio_con_igv):
    """Valor unitario SIN IGV. Los precios de Coolbox ya incluyen IGV."""
    return float((Decimal(precio_con_igv) / (1 + _tasa_igv())).quantize(DECIMALES_VALOR, rounding=ROUND_HALF_UP))


def _detalle(linea):
    """Línea del comprobante. La base de datos ya calculó el precio por unidad con IGV
    (con el descuento global o el cupón repartido entre las líneas)."""
    return {
        "codigo": linea["codigo"],
        "descripcion": linea["descripcion"],
        "unidad": "NIU",
        "cantidad": linea["cantidad"],
        "mto_valor_unitario": _valor_unitario(linea["precio"]),
        "porcentaje_igv": float(_tasa_igv() * 100),
        "tip_afe_igv": "10",  # gravado, operación onerosa
    }


def _cliente(doc):
    """Política de COOLBOX: todo comprobante identifica al cliente con su DNI, CE o RUC."""
    if doc.cliente:
        # Mismo orden de campos que espera la API (el JSON de la base de datos los reordena).
        orden = ("tipo_documento", "numero_documento", "razon_social", "direccion", "ubigeo")
        return {k: doc.cliente[k] for k in orden if k in doc.cliente}
    raise ApiError(
        "documento_requerido",
        "Esta venta no tiene DNI ni RUC del cliente: no se puede emitir el comprobante.",
        400,
    )


def _cuerpo_comun(serie, doc):
    return {
        "company_id": _cfg("SUNAT_COMPANY_ID", 1),
        "branch_id": _cfg("SUNAT_BRANCH_ID", 1),
        "serie": serie,
        # La fecha de emisión es la del día en Perú (la BD guarda UTC: a las 8 p. m. ya es "mañana" en UTC)
        "fecha_emision": doc.fecha_local,
        "moneda": "PEN",
        "forma_pago_tipo": "Contado",
        "usuario_creacion": _cfg("SUNAT_API_EMAIL"),
    }


def _cuerpo_comprobante(doc):
    """Boleta o factura de una venta."""
    cuerpo = _cuerpo_comun(_cfg("SUNAT_SERIE_FACTURA" if doc.documento == "factura" else "SUNAT_SERIE_BOLETA"), doc)
    cuerpo.update(
        {
            "tipo_operacion": "0101",
            "metodo_envio": "individual",
            "client": _cliente(doc),
            "detalles": [_detalle(linea) for linea in doc.detalles],
        }
    )
    return cuerpo


def _cuerpo_nota(doc, serie):
    """Nota de crédito: modifica la boleta o factura (devolución en caja, anulación o
    devolución de un pedido online)."""
    cuerpo = _cuerpo_comun(serie, doc)
    cuerpo.update(
        {
            "tipo_doc_afectado": doc.doc_afectado["tipo"],
            "num_doc_afectado": doc.doc_afectado["numero"],
            "cod_motivo": doc.cod_motivo,
            "des_motivo": doc.des_motivo,
            "client": _cliente(doc),
            "detalles": [_detalle(linea) for linea in doc.detalles],
        }
    )
    return cuerpo


def _cuerpo_boleta_pedido(doc):
    """Boleta de un pedido online (la tienda online solo pide DNI, CE o pasaporte)."""
    cuerpo = _cuerpo_comun(_cfg("SUNAT_SERIE_BOLETA"), doc)
    cuerpo.update(
        {
            "tipo_operacion": "0101",
            "metodo_envio": "individual",
            "client": _cliente(doc),
            "detalles": [_detalle(linea) for linea in doc.detalles],
        }
    )
    return cuerpo


def _mensaje_error(resp):
    """Texto legible del error que devuelve la API."""
    try:
        return str(resp.json().get("message") or resp.text)[:250]
    except ValueError:
        return resp.text[:250]


def _crear(doc, ruta, cuerpo, headers):
    resp = requests.post(_url(ruta), json=cuerpo, headers=headers, timeout=_cfg("SUNAT_TIMEOUT", 30))
    if resp.status_code >= 400:
        raise SunatError(f"No se pudo crear el documento: {_mensaje_error(resp)}")
    datos = resp.json().get("data") or {}
    if not datos.get("id"):
        raise SunatError("La API no devolvió el id del documento.")
    doc.comprobante_api_id = datos["id"]
    doc.comprobante_serie = datos.get("serie") or cuerpo["serie"]
    doc.comprobante_numero = str(datos.get("correlativo") or "")


def _enviar(doc, ruta, headers):
    resp = requests.post(
        _url(f"{ruta}/{doc.comprobante_api_id}/send-sunat"), headers=headers, timeout=_cfg("SUNAT_TIMEOUT", 30)
    )
    if resp.status_code == 400 and "ya fue aceptad" in _mensaje_error(resp).lower():
        return "Aceptado por SUNAT (beta)"
    if resp.status_code >= 400:
        raise SunatError(f"SUNAT rechazó o no recibió el documento: {_mensaje_error(resp)}")
    return (resp.json().get("message") or "Aceptado por SUNAT (beta)")[:300]


# formato -> (columna del documento, ¿obligatorio?). La CDR es la constancia de recepción de la
# SUNAT; si la API no la tiene disponible, el comprobante igual queda con su PDF y XML.
FORMATOS = {"pdf": ("comprobante_pdf", True), "xml": ("comprobante_xml", True), "cdr": ("comprobante_cdr", False)}


def _meta(doc, documento):
    """Datos del índice del gestor documental: cliente y venta/pedido de origen (los arma la
    base de datos en doc.meta) más la serie y el número ya asignados."""
    return {
        "tipo": documento,
        "serie": doc.comprobante_serie,
        "numero": doc.comprobante_numero,
        "fecha_emision": doc.fecha_local,
        **doc.meta,
    }


MAX_ARCHIVO = 15 * 1024 * 1024  # un PDF/XML/CDR de comprobante pesa KB, no decenas de MB


def _mismo_numero(a, b):
    return str(a or "").lstrip("0") == str(b or "").lstrip("0")


def _verificar_identidad(base_url, doc, headers, timeout):
    """El id interno de la API debe corresponder a ESTE comprobante. Si se cambió de instalación
    (por ejemplo, de la PC a la nube), el mismo id puede ser otro comprobante: no se baja nada."""
    if not doc.comprobante_serie:
        return
    resp = requests.get(base_url, headers=headers, timeout=timeout)
    if resp.status_code == 404:
        raise SunatError("El comprobante no está en la API de facturación actual (se emitió con otra instalación).")
    resp.raise_for_status()
    datos = (resp.json() or {}).get("data") or {}
    serie, numero = datos.get("serie"), datos.get("correlativo") or datos.get("numero")
    if serie and (serie != doc.comprobante_serie or not _mismo_numero(numero, doc.comprobante_numero)):
        raise SunatError(
            f"La API de facturación actual tiene otro comprobante ({serie}-{numero}) con ese id: "
            f"{doc.comprobante_serie}-{doc.comprobante_numero} se emitió con otra instalación."
        )


def _guardar(doc, documento, ruta, headers):
    """Descarga PDF, XML y CDR y los guarda en el gestor documental. Devuelve el mensaje de la CDR."""
    base_url = _url(f"{ruta}/{doc.comprobante_api_id}")
    timeout = _cfg("SUNAT_TIMEOUT", 30)
    _verificar_identidad(base_url, doc, headers, timeout)
    requests.post(base_url + "/generate-pdf", headers=headers, timeout=timeout).raise_for_status()
    meta = _meta(doc, documento)
    mensaje_cdr = None
    for formato, (columna, obligatorio) in FORMATOS.items():
        try:
            resp = requests.get(f"{base_url}/download-{formato}", headers=headers, timeout=timeout)
            resp.raise_for_status()
        except requests.RequestException as exc:
            if obligatorio:
                raise
            log.warning("%s %s: la API no entregó la CDR: %s", documento, doc.codigo, exc)
            continue
        if not resp.content or len(resp.content) > MAX_ARCHIVO:
            if obligatorio:
                raise SunatError(f"La API de facturación entregó un {formato.upper()} vacío o demasiado grande.")
            log.warning("%s %s: CDR vacía o demasiado grande, se omite", documento, doc.codigo)
            continue
        rel = archivos.ruta_relativa(
            documento, doc.fecha_local, doc.comprobante_serie, doc.comprobante_numero, formato, doc.codigo
        )
        archivos.guardar(rel, resp.content, formato, meta)
        setattr(doc, columna, rel)
        if formato == "cdr":
            codigo, descripcion = archivos.leer_cdr(resp.content)
            if descripcion:
                mensaje_cdr = f"{descripcion} (CDR código {codigo})"[:300]
    return mensaje_cdr


def _mensaje_amigable(exc):
    """Mensaje para el usuario sin hosts, rutas ni trazas internas (el detalle va al log)."""
    if isinstance(exc, SunatError):
        return str(exc)[:280]
    if isinstance(exc, requests.Timeout):
        return "La API de facturación tardó demasiado en responder. Pulsa Reintentar."
    if isinstance(exc, requests.ConnectionError):
        return "No se pudo conectar con la API de facturación. Pulsa Reintentar en unos segundos."
    if isinstance(exc, requests.HTTPError) and exc.response is not None:
        return f"La API de facturación respondió con error HTTP {exc.response.status_code}. Pulsa Reintentar."
    return "No se pudo emitir el comprobante. Pulsa Reintentar."


def _emitir(doc, documento, armar_cuerpo):
    """Crea (si hace falta), envía a la SUNAT y guarda PDF y XML. El llamador hace commit."""
    if not _cfg("SUNAT_API_URL"):
        doc.estado_sunat, doc.sunat_mensaje = "pendiente", "API de facturación no configurada."
        return doc
    ruta, _, _ = DOCUMENTOS[documento]
    ultimo_error = None
    for intento in range(1, max(_cfg("SUNAT_REINTENTOS", 3), 1) + 1):
        doc.sunat_intentos = (doc.sunat_intentos or 0) + 1
        try:
            headers = _login()
            if not doc.comprobante_api_id:
                _crear(doc, ruta, armar_cuerpo(), headers)
            mensaje = _enviar(doc, ruta, headers)
            mensaje = _guardar(doc, documento, ruta, headers) or mensaje
            doc.estado_sunat, doc.sunat_mensaje = "aceptado", mensaje
            log.info(
                "%s %s: %s-%s aceptado (intento %s)",
                documento,
                doc.codigo,
                doc.comprobante_serie,
                doc.comprobante_numero,
                intento,
            )
            return doc
        except (requests.RequestException, SunatError, ValueError) as exc:
            ultimo_error = _mensaje_amigable(exc)
            log.warning("%s %s: intento %s fallido: %s", documento, doc.codigo, intento, str(exc)[:300])
            if intento < max(_cfg("SUNAT_REINTENTOS", 3), 1):
                time.sleep(min(_cfg("SUNAT_ESPERA", 1) * intento, 5))
    doc.estado_sunat, doc.sunat_mensaje = "error", ultimo_error
    return doc


MENSAJE_NO_APLICA = (
    "Venta sin DNI ni RUC (registrada antes de pedir el documento): todo comprobante debe "
    "identificar al cliente, así que queda solo como comprobante interno."
)

# ------------------------------------------------------------------ datos del documento
# Columnas del comprobante que se guardan después de emitir o de recuperar archivos.
CAMPOS = (
    "tipo_comprobante", "comprobante_api_id", "comprobante_serie", "comprobante_numero", "comprobante_pdf",
    "comprobante_xml", "comprobante_cdr", "estado_sunat", "sunat_mensaje", "sunat_intentos",
)


def cargar(clase, documento_id):
    """Documento listo para emitir: venta, devolucion, pedido_comprobante o pedido_devolucion.
    Sus datos (cliente, líneas, documento que modifica) los arma sp_documento_datos."""
    fila = sp.fila("sp_documento_datos", clase, documento_id, sp.cfg()) if documento_id else None
    return SimpleNamespace(**fila["documento"]) if fila else None


def guardar(doc):
    """Guarda en la base de datos el resultado (sp_documento_guardar). Quien llama hace commit."""
    datos = {campo: getattr(doc, campo) for campo in CAMPOS if hasattr(doc, campo)}
    sp.llamar("sp_documento_guardar", doc.clase, doc.id, sp.json_param(datos))


def emitir(doc):
    """Emite el documento con la API de facturación y guarda el resultado (sin commit):
    boleta o factura de una venta, o nota de crédito (devolución en caja, pedido cancelado
    o devolución de un pedido online)."""
    if doc.clase == "venta":
        doc.tipo_comprobante = doc.documento
        if not doc.emitible:
            # Venta antigua sin documento: no se envía a la API ni se reintenta.
            doc.estado_sunat, doc.sunat_mensaje = "no_aplica", MENSAJE_NO_APLICA
        else:
            _emitir(doc, doc.documento, lambda: _cuerpo_comprobante(doc))
    elif doc.documento == "boleta":  # boleta de un pedido online
        _emitir(doc, "boleta", lambda: _cuerpo_boleta_pedido(doc))
    else:
        afecta_factura = getattr(doc, "afecta_factura", False)
        serie = _cfg("SUNAT_SERIE_NC_FACTURA" if afecta_factura else "SUNAT_SERIE_NC_BOLETA")
        _emitir(doc, "nota_credito", lambda: _cuerpo_nota(doc, serie))
    guardar(doc)
    return doc


def _recuperar(doc, documento):
    """Último recurso: el archivo no está en la carpeta ni en la nube. Si el comprobante fue
    aceptado, se vuelve a descargar de la API y queda otra vez guardado."""
    if doc.estado_sunat != "aceptado" or not doc.comprobante_api_id or not _cfg("SUNAT_API_URL"):
        return False
    anteriores = {columna: getattr(doc, columna) for columna, _ in FORMATOS.values()}
    try:
        _guardar(doc, documento, DOCUMENTOS[documento][0], _login())
        guardar(doc)
        db.session.commit()
        log.info("%s %s: archivos recuperados desde la API de facturación", documento, doc.codigo)
    except (requests.RequestException, SunatError, ValueError, OSError) as exc:
        db.session.rollback()
        log.warning("%s %s: no se pudieron recuperar los archivos: %s", documento, doc.codigo, exc)
        return False
    # La copia anterior (otra ruta) ya no la usa nadie: se quita para no dejar archivos sueltos
    for columna, ruta in anteriores.items():
        if ruta and ruta != getattr(doc, columna):
            archivos.borrar(ruta)
    db.session.commit()
    return True


def entregar(doc, documento, formato, mensaje="El comprobante aún no está disponible."):
    """Respuesta HTTP con el PDF, XML o CDR guardado (carpeta local -> nube -> API)."""
    columna = FORMATOS.get(formato, (None,))[0]
    if doc is None or not columna:
        raise ApiError("comprobante_no_disponible", mensaje, 404)
    archivo = archivos.obtener(getattr(doc, columna))
    if not archivo and _recuperar(doc, documento):
        archivo = archivos.obtener(getattr(doc, columna))
    if not archivo:
        if formato == "cdr" and doc.estado_sunat == "aceptado":
            mensaje = "La API de facturación no entregó la CDR de este comprobante."
        raise ApiError("comprobante_no_disponible", mensaje, 404)
    if formato == "cdr":
        return send_file(archivo, mimetype="application/zip", as_attachment=True, download_name=archivo.name)
    return send_file(archivo, as_attachment=False)
