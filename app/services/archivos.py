"""Gestor documental de los comprobantes electrónicos (recomendación del profesor).

Una vez que la SUNAT acepta un comprobante, todo lo que entrega la API de facturación
(PDF, XML firmado y CDR) se descarga una sola vez y queda bajo control del sistema:

    comprobantes/
      boletas/2026/11/17/B001-000037.pdf
      boletas/2026/11/17/B001-000037.xml
      boletas/2026/11/17/B001-000037-CDR.zip
      facturas/...   notas_credito/...

- Carpeta local (COMPROBANTES_DIR): es la que se lee al pulsar PDF, XML o CDR; no se
  vuelve a consultar la API, así un corte de la SUNAT no impide ver lo ya emitido.
- Nube (Supabase Storage, bucket privado): copia de cada archivo con la misma ruta. El
  disco de Render se borra en cada despliegue; si falta un archivo local, se vuelve a
  bajar de la nube y se guarda otra vez en la carpeta.
- Índice (tabla comprobante_archivo): tipo, serie, cliente, origen, tamaño y huella
  SHA-256 de cada archivo, para encontrarlo por fecha o cliente y verificar que no fue
  alterado. Se escribe con el procedimiento sp_archivo_registrar.

Si la nube no está configurada, todo funciona solo con la carpeta local.
"""

import hashlib
import io
import logging
import re
import zipfile
from pathlib import Path
from urllib.parse import quote

import requests
from flask import current_app

from . import procedimientos as sp

log = logging.getLogger("coolbox.archivos")

CARPETAS = {"boleta": "boletas", "factura": "facturas", "nota_credito": "notas_credito"}
EXTENSION = {"pdf": "pdf", "xml": "xml", "cdr": "zip"}
MIME = {"pdf": "application/pdf", "xml": "application/xml", "cdr": "application/zip"}

_buckets_listos = set()


MAX_XML_CDR = 2 * 1024 * 1024


def _cfg(clave, defecto=""):
    return current_app.config.get(clave, defecto)


def base():
    return Path(_cfg("COMPROBANTES_DIR") or "comprobantes").resolve()


def huella(contenido):
    return hashlib.sha256(contenido).hexdigest()


def ruta_relativa(tipo, fecha_local, serie, numero, formato, respaldo):
    """<tipo>/<AAAA>/<MM>/<DD>/<serie-numero>/<serie-numero>[-CDR].<ext> con la fecha local de
    emisión (AAAA-MM-DD, la calcula la base de datos): cada comprobante tiene su propia
    carpeta con su PDF, XML y CDR juntos."""
    anio, mes, dia = str(fecha_local)[:10].split("-")
    nombre = re.sub(r"[^A-Za-z0-9_-]", "", f"{serie}-{numero}") or re.sub(r"[^A-Za-z0-9_-]", "", respaldo or "doc")
    sufijo = "-CDR" if formato == "cdr" else ""
    return f"{CARPETAS[tipo]}/{anio}/{mes}/{dia}/{nombre}/{nombre}{sufijo}.{EXTENSION[formato]}"


def _dentro(path):
    """Solo rutas dentro de la carpeta de comprobantes (una ruta manipulada no sale de ella)."""
    raiz = base()
    archivo = Path(path).resolve()
    return archivo if raiz in archivo.parents else None


def resolver(ruta):
    """Archivo local de una ruta guardada, si existe. Acepta también las rutas antiguas
    (comprobantes/boletas/AAAA-MM/DD/...), guardadas relativas a la carpeta del backend."""
    if not ruta:
        return None
    for candidato in (base() / ruta, Path(ruta)):
        archivo = _dentro(candidato)
        if archivo and archivo.is_file():
            return archivo
    return None


# ------------------------------------------------------------------ nube (Supabase Storage)
def nube_activa():
    return bool(_cfg("SUPABASE_URL") and _cfg("SUPABASE_SERVICE_KEY"))


def _cabeceras_nube(extra=None):
    clave = _cfg("SUPABASE_SERVICE_KEY")
    cabeceras = {"apikey": clave}
    # Las claves nuevas (sb_secret_...) no son JWT: van solo en "apikey". La clave antigua
    # service_role (un JWT) también se envía como Bearer, como pide la API de Storage.
    if not clave.startswith("sb_"):
        cabeceras["Authorization"] = f"Bearer {clave}"
    cabeceras.update(extra or {})
    return cabeceras


def _url_nube(sufijo):
    # SUPABASE_URL debe ser https://<proyecto>.supabase.co; si se pegó con /rest/v1 (la URL de
    # la API de datos) o /storage/v1, se recorta para no mandar Storage a PostgREST.
    base = re.sub(r"/(rest|storage)/v1/?$", "", _cfg("SUPABASE_URL").strip().rstrip("/"))
    return base + "/storage/v1" + sufijo


def _asegurar_bucket():
    bucket = _cfg("COMPROBANTES_BUCKET") or "comprobantes"
    llave = (_cfg("SUPABASE_URL"), bucket)
    if llave in _buckets_listos:
        return bucket
    resp = requests.post(
        _url_nube("/bucket"),
        json={"id": bucket, "name": bucket, "public": False},
        headers=_cabeceras_nube(),
        timeout=15,
    )
    if resp.status_code < 300 or resp.status_code == 409 or "exist" in resp.text.lower():
        _buckets_listos.add(llave)
    else:
        log.warning("No se pudo crear el bucket %s: %s %s", bucket, resp.status_code, resp.text[:200])
    return bucket


def subir(ruta, contenido, formato):
    if not nube_activa():
        return False
    try:
        bucket = _asegurar_bucket()
        resp = requests.post(
            _url_nube(f"/object/{bucket}/{quote(ruta)}"),
            data=contenido,
            headers=_cabeceras_nube({"Content-Type": MIME[formato], "x-upsert": "true"}),
            timeout=30,
        )
        if resp.status_code >= 300:
            log.warning("Nube: no se subió %s: %s %s", ruta, resp.status_code, resp.text[:200])
            return False
        return True
    except requests.RequestException as exc:
        log.warning("Nube: no se subió %s: %s", ruta, exc)
        return False


def bajar(ruta):
    if not nube_activa():
        return None
    try:
        bucket = _cfg("COMPROBANTES_BUCKET") or "comprobantes"
        resp = requests.get(_url_nube(f"/object/{bucket}/{quote(ruta)}"), headers=_cabeceras_nube(), timeout=30)
        if resp.status_code != 200:
            log.warning("Nube: no se bajó %s: %s %s", ruta, resp.status_code, resp.text[:200])
            return None
        return resp.content
    except requests.RequestException as exc:
        log.warning("Nube: no se bajó %s: %s", ruta, exc)
        return None


def borrar_nube(ruta):
    if not nube_activa():
        return False
    try:
        bucket = _cfg("COMPROBANTES_BUCKET") or "comprobantes"
        resp = requests.delete(_url_nube(f"/object/{bucket}/{quote(ruta)}"), headers=_cabeceras_nube(), timeout=30)
        return resp.status_code < 300
    except requests.RequestException as exc:
        log.warning("Nube: no se borró %s: %s", ruta, exc)
        return False


def borrar(ruta):
    """Quita un archivo equivocado de la carpeta, de la nube y del índice."""
    local = resolver(ruta)
    if local:
        local.unlink(missing_ok=True)
    borrar_nube(ruta)
    if sp.disponibles():
        sp.llamar("sp_archivo_borrar", ruta)


def contiene_documento(ruta, serie, numero):
    """¿El XML guardado es realmente de serie-numero? (revisa su <cbc:ID>)."""
    archivo = obtener(ruta)
    if not archivo:
        return None
    texto = archivo.read_bytes()[:200_000].decode("utf-8", "ignore")
    ids = re.findall(r"<cbc:ID>\s*([A-Z0-9]{4})-0*(\d+)\s*</cbc:ID>", texto)
    return any(s == serie and n == str(numero or "").lstrip("0") for s, n in ids) if ids else None


# ------------------------------------------------------------------ guardar y obtener
def _registrar(ruta, formato, contenido, en_nube, meta):
    if not sp.disponibles():
        return
    datos = dict(meta or {})
    datos.update(
        {"ruta": ruta, "formato": formato, "bytes": len(contenido), "sha256": huella(contenido), "en_nube": en_nube}
    )
    sp.llamar("sp_archivo_registrar", sp.json_param(datos))


def guardar(ruta, contenido, formato, meta=None):
    """Escribe el archivo en la carpeta local, lo copia a la nube y lo registra en el índice."""
    destino = base() / ruta
    destino.parent.mkdir(parents=True, exist_ok=True)
    destino.write_bytes(contenido)
    en_nube = subir(ruta, contenido, formato)
    _registrar(ruta, formato, contenido, en_nube, meta)
    return ruta


def _huella_registrada(ruta):
    if not sp.disponibles():
        return None
    fila = sp.fila("sp_archivo_obtener", ruta)
    return fila.get("sha256") if fila else None


def obtener(ruta):
    """Archivo local listo para entregar, con su huella SHA-256 comprobada. Si no está en la
    carpeta (disco nuevo de Render) o fue alterado, se baja de la nube, se comprueba su huella
    y se guarda otra vez en la carpeta."""
    if not ruta:
        return None
    archivo = resolver(ruta)
    esperada = _huella_registrada(ruta)
    if archivo:
        if not esperada or huella(archivo.read_bytes()) == esperada:
            return archivo
        log.error("Carpeta: la huella de %s no coincide con el índice; se repone desde la nube.", ruta)
    contenido = bajar(ruta)
    if contenido is None:
        return None
    if esperada and esperada != huella(contenido):
        log.error("Nube: la huella de %s no coincide con el índice; no se entrega.", ruta)
        return None
    destino = _dentro(base() / ruta)
    if not destino:
        return None
    destino.parent.mkdir(parents=True, exist_ok=True)
    destino.write_bytes(contenido)
    return destino


def verificar(ruta):
    """Compara la huella del archivo local y de la nube con la del índice."""
    esperada = _huella_registrada(ruta)
    archivo = resolver(ruta)
    local = huella(archivo.read_bytes()) if archivo else None
    nube = bajar(ruta) if nube_activa() else None
    nube_huella = huella(nube) if nube is not None else None
    return {
        "sha256": esperada,
        "local": "sin_copia" if local is None else ("integro" if local == esperada else "alterado"),
        "nube": "no_configurada"
        if not nube_activa()
        else ("sin_copia" if nube_huella is None else ("integro" if nube_huella == esperada else "alterado")),
    }


def leer_cdr(contenido):
    """Código y descripción de la respuesta de la SUNAT dentro de la CDR (R-*.xml)."""
    try:
        with zipfile.ZipFile(io.BytesIO(contenido)) as zf:
            # La CDR real pesa pocos KB: se ignoran entradas grandes (protección contra "zip bombs").
            entrada = next(
                (i for i in zf.infolist() if i.filename.lower().endswith(".xml") and i.file_size <= MAX_XML_CDR),
                None,
            )
            xml = zf.read(entrada).decode("utf-8", "ignore") if entrada else ""
    except (zipfile.BadZipFile, KeyError, OSError):
        return None, None
    codigo = re.search(r"<cbc:ResponseCode[^>]*>([^<]+)</cbc:ResponseCode>", xml)
    descripcion = re.search(r"<cbc:Description[^>]*>([^<]+)</cbc:Description>", xml)
    return (codigo.group(1).strip() if codigo else None), (descripcion.group(1).strip() if descripcion else None)
