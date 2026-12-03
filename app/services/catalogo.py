"""Generador y lector del SKU de 8 dígitos (familia + subfamilia + marca + correlativo).

ESTRUCTURA DEL SKU (8 dígitos)
==============================

    F F   S S   M M   C C
    └─┬─┘ └─┬─┘ └─┬─┘ └─┬─┘
      │     │     │     └── Correlativo (01-99) dentro de la misma
      │     │     │         familia + subfamilia + marca
      │     │     └──────── Marca (01-99), código global de la marca
      │     └────────────── Subfamilia (01-99) dentro de la familia
      └──────────────────── Familia (10, 20, ... 90)

Ejemplo: 10 02 04 01
    10 -> Familia Laptops
    02 -> Subfamilia Laptops gamer
    04 -> Marca HP
    01 -> Primer producto registrado con esa combinación
    => "10020401" = Laptop gamer HP Victus 15

Reglas:
- El SKU lo genera el sistema al registrar el producto; no se escribe a mano.
- Es inmutable: si se registró mal la familia o la marca, se desactiva el
  producto y se registra uno nuevo (así no se rompe el historial de ventas
  ni la traza de movimientos de stock, que referencian el producto).
- Las familias avanzan de 10 en 10 para dejar espacio a nuevas familias
  intermedias sin reordenar códigos.
"""

import re

# Las familias, subfamilias y marcas NO se escriben aquí: viven en las tablas
# familia, subfamilia y marca de la base de datos (Supabase). Este módulo solo
# sabe armar y leer el SKU a partir de los códigos de esas filas.

# Un SKU válido son exactamente 8 dígitos.
SKU_REGEX = re.compile(r"^\d{8}$")


def descomponer_sku(sku: str) -> dict | None:
    """Devuelve las 4 partes del SKU (o None si no es válido). Lo usa Producto.to_dict()."""
    if not sku or not SKU_REGEX.match(sku):
        return None
    return {
        "familia": sku[0:2],
        "subfamilia": sku[2:4],
        "marca": sku[4:6],
        "correlativo": sku[6:8],
    }


def prefijo_sku(familia, subfamilia, marca) -> str:
    """Primeros 6 dígitos: código de familia + subfamilia + marca (filas de la base)."""
    return f"{familia.codigo}{subfamilia.codigo}{marca.codigo}"


def siguiente_sku(familia, subfamilia, marca, skus_existentes) -> str:
    """Calcula el siguiente SKU libre para la combinación indicada.

    `skus_existentes` es un iterable de SKUs que ya empiezan con el prefijo.
    Se toma el correlativo máximo + 1 (no se reutilizan huecos, para que un
    SKU dado de baja no vuelva a apuntar a otro producto).
    """
    prefijo = prefijo_sku(familia, subfamilia, marca)
    maximo = 0
    for sku in skus_existentes:
        if sku and sku.startswith(prefijo) and SKU_REGEX.match(sku):
            maximo = max(maximo, int(sku[6:8]))
    siguiente = maximo + 1
    if siguiente > 99:
        raise ValueError(f"Se alcanzó el máximo de 99 productos para el prefijo {prefijo}.")
    return f"{prefijo}{siguiente:02d}"
