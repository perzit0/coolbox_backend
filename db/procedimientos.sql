-- =====================================================================================
-- COOLBOX - Objetos de base de datos (PostgreSQL / Supabase)
--
-- Requerimiento del profesor: el código de la aplicación no lleva consultas SQL de
-- negocio. Las operaciones de base de datos se hacen aquí y el backend solo invoca el
-- objeto con sus parámetros (parámetros enlazados: sin riesgo de SQL injection).
--
-- Qué tipo de objeto se usa para cada cosa:
--   PROCEDURE (procedimiento almacenado) -> todo lo que ESCRIBE: insertar, actualizar,
--             cargar la integración. Se ejecuta con CALL y entrega sus resultados en
--             parámetros INOUT (por ejemplo, el id que se creó).
--   FUNCTION  -> CONSULTAS que devuelven datos (listados, búsquedas) y utilidades pequeñas
--             (limpiar un documento, validar un número). En PostgreSQL un procedimiento
--             no puede devolver filas: por eso las consultas son funciones.
--   TRIGGER   -> reglas automáticas al insertar o modificar una tabla.
--
-- Buenas prácticas que se siguen en todo el archivo:
--   * Nunca SELECT * : se nombran las columnas que se necesitan.
--   * Para contar se usa count(1) o count(columna), nunca count(*).
--   * Las cargas masivas se hacen por conjuntos (INSERT ... SELECT, MERGE), no fila por fila.
--
-- Módulos:
--   1. Utilidades de documento de identidad (catálogo 06 de SUNAT)
--   2. Maestro de clientes (registro, mantenimiento, búsqueda, exportación)
--   3. Integración de clientes con el grupo pareado (lote, tabla stage, MERGE, traza del API)
--   4. Devolución de pedidos online entregados
--   5. Triggers (normalización y alimentación automática del maestro)
--   6. Gestor documental de comprobantes (índice de PDF, XML y CDR con huella SHA-256)
--   7. Seguridad de Supabase (RLS)
--
-- Los nombres empiezan con sp_ (stored procedure / objetos de datos) y los de los triggers
-- con tg_. El backend ejecuta este archivo al arrancar: se borran las versiones anteriores
-- y se vuelven a crear, todo en una sola transacción (si algo falla no queda a medias).
-- =====================================================================================

-- Se eliminan las versiones anteriores, sean funciones o procedimientos (DROP ROUTINE
-- sirve para ambos). CASCADE también quita los triggers, que se vuelven a crear abajo.
DO $$
DECLARE
    f record;
BEGIN
    FOR f IN
        SELECT p.oid::regprocedure AS firma
        FROM pg_proc p
        JOIN pg_namespace n ON n.oid = p.pronamespace
        WHERE n.nspname = 'public'
          AND p.prokind IN ('f', 'p')
          AND (p.proname LIKE 'sp\_%' OR p.proname LIKE 'tg\_%')
    LOOP
        EXECUTE 'DROP ROUTINE IF EXISTS ' || f.firma || ' CASCADE';
    END LOOP;
END
$$;


-- =====================================================================================
-- 1. Documento de identidad
--    Funciones pequeñas (IMMUTABLE: con la misma entrada siempre dan la misma salida).
--    Las usan los procedimientos y los triggers para limpiar y validar documentos.
-- =====================================================================================

-- Convierte cualquier forma de escribir el tipo de documento (texto o código SUNAT)
-- al valor interno: DNI, CE, RUC o PASAPORTE. NULL si no se reconoce.
CREATE FUNCTION sp_tipo_documento(p_tipo text)
RETURNS text
LANGUAGE sql IMMUTABLE
AS $$
    SELECT CASE regexp_replace(upper(coalesce(p_tipo, '')), '[^A-Z0-9]', '', 'g')
        WHEN 'DNI' THEN 'DNI' WHEN '1' THEN 'DNI' WHEN '01' THEN 'DNI' WHEN 'LE' THEN 'DNI'
        WHEN 'CE' THEN 'CE' WHEN '4' THEN 'CE' WHEN '04' THEN 'CE'
        WHEN 'CARNETEXTRANJERIA' THEN 'CE' WHEN 'CARNEDEEXTRANJERIA' THEN 'CE'
        WHEN 'CARNETDEEXTRANJERIA' THEN 'CE' WHEN 'CARNEEXTRANJERIA' THEN 'CE'
        WHEN 'RUC' THEN 'RUC' WHEN '6' THEN 'RUC' WHEN '06' THEN 'RUC'
        WHEN 'PASAPORTE' THEN 'PASAPORTE' WHEN 'PAS' THEN 'PASAPORTE' WHEN 'PASSPORT' THEN 'PASAPORTE'
        WHEN '7' THEN 'PASAPORTE' WHEN '07' THEN 'PASAPORTE'
        ELSE NULL
    END
$$;

-- Código del catálogo 06 de SUNAT para el tipo interno.
CREATE FUNCTION sp_codigo_sunat(p_tipo text)
RETURNS text
LANGUAGE sql IMMUTABLE
AS $$
    SELECT CASE p_tipo WHEN 'DNI' THEN '1' WHEN 'CE' THEN '4' WHEN 'RUC' THEN '6' WHEN 'PASAPORTE' THEN '7' END
$$;

-- Tipo de documento según la cantidad de dígitos (ventas en caja: 8 DNI, 11 RUC, otro CE).
CREATE FUNCTION sp_tipo_por_longitud(p_nro text)
RETURNS text
LANGUAGE sql IMMUTABLE
AS $$
    SELECT CASE length(coalesce(p_nro, '')) WHEN 8 THEN 'DNI' WHEN 11 THEN 'RUC' ELSE 'CE' END
$$;

-- Texto del error si el número no corresponde al tipo; NULL si es válido.
CREATE FUNCTION sp_documento_error(p_tipo text, p_nro text)
RETURNS text
LANGUAGE sql IMMUTABLE
AS $$
    SELECT CASE
        WHEN p_tipo IS NULL THEN 'Tipo de documento no reconocido'
        WHEN coalesce(p_nro, '') = '' THEN 'Falta el número de documento'
        WHEN p_tipo = 'DNI' AND p_nro !~ '^[0-9]{8}$' THEN 'El DNI debe tener 8 dígitos'
        WHEN p_tipo = 'RUC' AND p_nro !~ '^(10|15|17|20)[0-9]{9}$' THEN 'El RUC debe tener 11 dígitos y empezar con 10, 15, 17 o 20'
        WHEN p_tipo = 'CE' AND p_nro !~ '^[A-Z0-9]{9,12}$' THEN 'El carné de extranjería debe tener de 9 a 12 caracteres'
        WHEN p_tipo = 'PASAPORTE' AND p_nro !~ '^[A-Z0-9]{6,12}$' THEN 'El pasaporte debe tener de 6 a 12 caracteres'
        ELSE NULL
    END
$$;

-- Número de documento sin espacios ni guiones, en mayúsculas.
CREATE FUNCTION sp_limpiar_documento(p_nro text)
RETURNS text
LANGUAGE sql IMMUTABLE
AS $$
    SELECT nullif(upper(regexp_replace(coalesce(p_nro, ''), '[^A-Za-z0-9]', '', 'g')), '')
$$;

-- Texto recortado; NULL si queda vacío.
CREATE FUNCTION sp_texto(p_valor text, p_largo integer)
RETURNS text
LANGUAGE sql IMMUTABLE
AS $$
    SELECT nullif(left(btrim(regexp_replace(coalesce(p_valor, ''), '\s+', ' ', 'g')), p_largo), '')
$$;

-- Patrón '%texto%' para ILIKE con los comodines (% y _) escapados: buscar "50%" no trae todo.
CREATE FUNCTION sp_like(p_valor text, p_largo integer DEFAULT 80)
RETURNS text
LANGUAGE sql IMMUTABLE
AS $$
    SELECT '%' || replace(replace(replace(coalesce(sp_texto(p_valor, p_largo), ''), '\', '\\'), '%', '\%'), '_', '\_') || '%'
$$;

-- Lanza un error de negocio que el backend convierte en respuesta HTTP:
-- MESSAGE = código del error, DETAIL = texto para el usuario, HINT = estado HTTP.
CREATE FUNCTION sp_error(p_codigo text, p_texto text, p_http integer DEFAULT 409)
RETURNS void
LANGUAGE plpgsql
AS $$
BEGIN
    RAISE EXCEPTION USING ERRCODE = 'P0001', MESSAGE = p_codigo, DETAIL = p_texto, HINT = p_http::text;
END
$$;


-- =====================================================================================
-- 2. Maestro de clientes
--    Una sola tabla con todos los clientes (caja, tienda online, registro manual e
--    integración). No puede haber dos clientes con el mismo tipo + número de documento:
--    lo impide el índice único uq_maestro_cliente_documento (app/models_integracion.py).
-- =====================================================================================

-- -------------------------------------------------------------------------------------
-- sp_cliente_registrar (PROCEDURE): registra un cliente o completa el que ya existe.
-- Lo usan los triggers de la caja y de la tienda online. Clave única: tipo + número.
-- -------------------------------------------------------------------------------------

CREATE PROCEDURE sp_cliente_registrar(
    p_tipo text, p_nro text, p_nombres text, p_apellidos text, p_razon_social text,
    p_email text, p_telefono text, p_direccion text,
    p_origen text, p_origen_detalle text, p_sobrescribir boolean,
    INOUT p_cliente_id integer DEFAULT NULL,   -- salida: id del cliente
    INOUT p_accion text DEFAULT NULL           -- salida: insertado | actualizado | sin_cambios
)
LANGUAGE plpgsql
AS $$
DECLARE
    -- Datos ya limpios (sin espacios de más, recortados al largo de la columna).
    v_tipo text := sp_tipo_documento(p_tipo);
    v_nro text := sp_limpiar_documento(p_nro);
    v_nombres text := sp_texto(p_nombres, 120);
    v_apellidos text := sp_texto(p_apellidos, 160);
    v_razon text := sp_texto(p_razon_social, 200);
    v_email text := lower(sp_texto(p_email, 160));
    v_telefono text := sp_texto(regexp_replace(coalesce(p_telefono, ''), '[^0-9+]', '', 'g'), 20);
    v_direccion text := sp_texto(p_direccion, 240);
    v_error text;
BEGIN
    p_cliente_id := NULL;
    p_accion := NULL;

    -- 1) Reglas mínimas: documento válido y un nombre.
    v_error := sp_documento_error(v_tipo, v_nro);
    IF v_error IS NOT NULL THEN
        PERFORM sp_error('documento_invalido', v_error, 400);
    END IF;
    IF coalesce(v_nombres, v_apellidos, v_razon) IS NULL THEN
        PERFORM sp_error('nombre_requerido', 'Indique los nombres o la razón social del cliente.', 400);
    END IF;
    IF v_email IS NOT NULL AND v_email !~ '^[^@\s]+@[^@\s]+\.[a-z]{2,}$' THEN
        v_email := NULL;  -- un correo mal escrito no impide registrar al cliente
    END IF;
    IF p_origen NOT IN ('caja', 'tienda', 'manual', 'integracion') THEN
        PERFORM sp_error('origen_invalido', 'Origen del cliente no válido.', 400);
    END IF;

    -- 2) Cliente nuevo: se inserta. Si el documento ya existe, el índice único
    --    (tipo_documento, nro_documento) hace que ON CONFLICT no inserte nada.
    INSERT INTO maestro_cliente (
        tipo_documento, nro_documento, nombres, apellidos, razon_social, email, telefono, direccion,
        origen, origen_detalle, activo, fecha_registro, fecha_actualizacion
    )
    VALUES (
        v_tipo, v_nro, v_nombres, v_apellidos, v_razon, v_email, v_telefono, v_direccion,
        p_origen, sp_texto(p_origen_detalle, 80), true, now(), now()
    )
    ON CONFLICT (tipo_documento, nro_documento) DO NOTHING
    RETURNING id INTO p_cliente_id;

    IF p_cliente_id IS NOT NULL THEN
        p_accion := 'insertado';
        RETURN;
    END IF;

    -- 3) Ya existía: se actualiza solo si algún dato cambia.
    --    p_sobrescribir = true  -> lo recibido reemplaza lo guardado (fuente propia u oficial).
    --    p_sobrescribir = false -> solo se llenan los datos vacíos.
    --    La subconsulta "n" calcula los datos nuevos; el WHERE compara nuevos con actuales.
    UPDATE maestro_cliente m SET
        nombres = n.nombres, apellidos = n.apellidos, razon_social = n.razon_social,
        email = n.email, telefono = n.telefono, direccion = n.direccion
    FROM (
        SELECT x.id,
               CASE WHEN p_sobrescribir THEN coalesce(v_nombres, x.nombres) ELSE coalesce(x.nombres, v_nombres) END AS nombres,
               CASE WHEN p_sobrescribir THEN coalesce(v_apellidos, x.apellidos) ELSE coalesce(x.apellidos, v_apellidos) END AS apellidos,
               CASE WHEN p_sobrescribir THEN coalesce(v_razon, x.razon_social) ELSE coalesce(x.razon_social, v_razon) END AS razon_social,
               CASE WHEN p_sobrescribir THEN coalesce(v_email, x.email) ELSE coalesce(x.email, v_email) END AS email,
               CASE WHEN p_sobrescribir THEN coalesce(v_telefono, x.telefono) ELSE coalesce(x.telefono, v_telefono) END AS telefono,
               CASE WHEN p_sobrescribir THEN coalesce(v_direccion, x.direccion) ELSE coalesce(x.direccion, v_direccion) END AS direccion
        FROM maestro_cliente x
        WHERE x.tipo_documento = v_tipo AND x.nro_documento = v_nro
    ) n
    WHERE m.id = n.id
      AND (n.nombres, n.apellidos, n.razon_social, n.email, n.telefono, n.direccion)
          IS DISTINCT FROM
          (m.nombres, m.apellidos, m.razon_social, m.email, m.telefono, m.direccion)
    RETURNING m.id INTO p_cliente_id;

    IF p_cliente_id IS NOT NULL THEN
        p_accion := 'actualizado';
        RETURN;
    END IF;

    -- 4) Ya existía con los mismos datos: no se toca nada.
    SELECT m.id INTO p_cliente_id
    FROM maestro_cliente m
    WHERE m.tipo_documento = v_tipo AND m.nro_documento = v_nro;
    p_accion := 'sin_cambios';
END
$$;

-- sp_cliente_guardar (PROCEDURE): mantenimiento manual del maestro (crear o editar).

CREATE PROCEDURE sp_cliente_guardar(
    INOUT p_id integer,   -- entrada: NULL = nuevo, o el id a editar; salida: id guardado
    p_tipo text, p_nro text, p_nombres text, p_apellidos text, p_razon_social text,
    p_email text, p_telefono text, p_direccion text
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_tipo text := sp_tipo_documento(p_tipo);
    v_nro text := sp_limpiar_documento(p_nro);
    v_email text := lower(sp_texto(p_email, 160));
    v_error text;
    v_id integer;
BEGIN
    -- 1) Validaciones del formulario.
    v_error := sp_documento_error(v_tipo, v_nro);
    IF v_error IS NOT NULL THEN
        PERFORM sp_error('documento_invalido', v_error, 400);
    END IF;
    IF coalesce(sp_texto(p_nombres, 120), sp_texto(p_apellidos, 160), sp_texto(p_razon_social, 200)) IS NULL THEN
        PERFORM sp_error('nombre_requerido', 'Indique los nombres o la razón social del cliente.', 400);
    END IF;
    IF v_tipo = 'RUC' AND sp_texto(p_razon_social, 200) IS NULL THEN
        PERFORM sp_error('razon_social_requerida', 'Un cliente con RUC necesita su razón social.', 400);
    END IF;
    IF v_email IS NOT NULL AND v_email !~ '^[^@\s]+@[^@\s]+\.[a-z]{2,}$' THEN
        PERFORM sp_error('email_invalido', 'El correo electrónico no es válido.', 400);
    END IF;

    -- 2) ¿Ya hay otro cliente con ese documento? Entonces es un duplicado.
    SELECT m.id INTO v_id FROM maestro_cliente m WHERE m.tipo_documento = v_tipo AND m.nro_documento = v_nro;
    IF v_id IS NOT NULL AND v_id IS DISTINCT FROM p_id THEN
        PERFORM sp_error('cliente_duplicado', 'Ya existe un cliente con ' || v_tipo || ' ' || v_nro || '.', 409);
    END IF;

    -- 3) Nuevo: INSERT y se devuelve el id en p_id.
    IF p_id IS NULL THEN
        INSERT INTO maestro_cliente (
            tipo_documento, nro_documento, nombres, apellidos, razon_social, email, telefono, direccion,
            origen, origen_detalle, activo, fecha_registro, fecha_actualizacion
        )
        VALUES (
            v_tipo, v_nro, sp_texto(p_nombres, 120), sp_texto(p_apellidos, 160), sp_texto(p_razon_social, 200),
            v_email, sp_texto(p_telefono, 20), sp_texto(p_direccion, 240),
            'manual', 'Registro en el sistema', true, now(), now()
        )
        RETURNING id INTO p_id;
        RETURN;
    END IF;

    -- 4) Edición: UPDATE del cliente indicado.
    UPDATE maestro_cliente SET
        tipo_documento = v_tipo,
        nro_documento = v_nro,
        nombres = sp_texto(p_nombres, 120),
        apellidos = sp_texto(p_apellidos, 160),
        razon_social = sp_texto(p_razon_social, 200),
        email = v_email,
        telefono = sp_texto(p_telefono, 20),
        direccion = sp_texto(p_direccion, 240)
    WHERE id = p_id;
    IF NOT FOUND THEN
        PERFORM sp_error('cliente_no_encontrado', 'El cliente no existe.', 404);
    END IF;
END
$$;

-- sp_cliente_estado (PROCEDURE): activa o desactiva un cliente. No se borra porque
-- puede tener ventas y comprobantes.

CREATE PROCEDURE sp_cliente_estado(p_id integer, p_activo boolean)
LANGUAGE plpgsql
AS $$
BEGIN
    UPDATE maestro_cliente SET activo = p_activo WHERE id = p_id;
    IF NOT FOUND THEN
        PERFORM sp_error('cliente_no_encontrado', 'El cliente no existe.', 404);
    END IF;
END
$$;

-- ----- Consultas del maestro (FUNCTION: devuelven datos) -----

-- Datos de un cliente con los campos calculados que usa el sistema.
CREATE FUNCTION sp_cliente_json(m maestro_cliente)
RETURNS jsonb
LANGUAGE sql STABLE
AS $$
    SELECT to_jsonb(m) || jsonb_build_object(
        'codigo_sunat', sp_codigo_sunat(m.tipo_documento),
        'clave', m.tipo_documento || '-' || m.nro_documento,
        'nombre_completo', coalesce(m.razon_social, btrim(concat_ws(' ', m.nombres, m.apellidos)))
    )
$$;

CREATE FUNCTION sp_cliente_obtener(p_id integer)
RETURNS TABLE (cliente jsonb)
LANGUAGE sql STABLE
AS $$
    SELECT sp_cliente_json(m) FROM maestro_cliente m WHERE m.id = p_id
$$;

-- Búsqueda por documento (la caja la usa antes de consultar RENIEC o SUNAT).
-- Si no se indica el tipo, se busca solo por número.
CREATE FUNCTION sp_cliente_buscar(p_tipo text, p_nro text)
RETURNS TABLE (cliente jsonb)
LANGUAGE sql STABLE
AS $$
    SELECT sp_cliente_json(m)
    FROM maestro_cliente m
    WHERE m.activo
      AND m.nro_documento = sp_limpiar_documento(p_nro)
      AND (p_tipo IS NULL OR m.tipo_documento = sp_tipo_documento(p_tipo))
    ORDER BY m.fecha_actualizacion DESC
    LIMIT 1
$$;

-- Listado paginado con búsqueda por documento, nombre, razón social o correo.
CREATE FUNCTION sp_clientes_listar(
    p_buscar text, p_origen text, p_activo boolean, p_limite integer, p_offset integer,
    p_empresa text DEFAULT NULL
)
RETURNS TABLE (cliente jsonb, total bigint)
LANGUAGE sql STABLE
AS $$
    SELECT sp_cliente_json(m), count(1) OVER ()   -- total de filas para la paginación
    FROM maestro_cliente m
    WHERE (p_origen IS NULL OR m.origen = p_origen)
      AND (p_empresa IS NULL OR (m.origen = 'integracion' AND m.origen_detalle = p_empresa))
      AND (p_activo IS NULL OR m.activo = p_activo)
      AND (
          coalesce(btrim(p_buscar), '') = ''
          OR m.nro_documento ILIKE sp_like(p_buscar)
          OR concat_ws(' ', m.nombres, m.apellidos, m.razon_social, m.email) ILIKE sp_like(p_buscar)
      )
    ORDER BY m.fecha_actualizacion DESC, m.id DESC
    LIMIT least(greatest(coalesce(p_limite, 50), 1), 200)
    OFFSET greatest(coalesce(p_offset, 0), 0)
$$;

-- Cantidad de clientes por origen (tarjetas del módulo).
CREATE FUNCTION sp_clientes_resumen()
RETURNS TABLE (origen text, total bigint, activos bigint)
LANGUAGE sql STABLE
AS $$
    SELECT m.origen::text, count(m.id), count(m.id) FILTER (WHERE m.activo)
    FROM maestro_cliente m
    GROUP BY m.origen
    ORDER BY m.origen
$$;

-- Clientes que se exponen al grupo pareado (solo activos). p_desde permite pedir solo
-- los creados o modificados desde una fecha (sincronización incremental).
CREATE FUNCTION sp_clientes_exportar(p_desde timestamptz, p_limite integer, p_offset integer)
RETURNS TABLE (cliente jsonb, total bigint)
LANGUAGE sql STABLE
AS $$
    SELECT jsonb_build_object(
               'clave', m.tipo_documento || '-' || m.nro_documento,
               'tipo_documento', m.tipo_documento,
               'codigo_tipo_documento', sp_codigo_sunat(m.tipo_documento),
               'numero_documento', m.nro_documento,
               'nombres', m.nombres,
               'apellidos', m.apellidos,
               'razon_social', m.razon_social,
               'nombre_completo', coalesce(m.razon_social, btrim(concat_ws(' ', m.nombres, m.apellidos))),
               'email', m.email,
               'telefono', m.telefono,
               'direccion', m.direccion,
               'fecha_registro', m.fecha_registro,
               'fecha_actualizacion', m.fecha_actualizacion
           ),
           count(1) OVER ()
    FROM maestro_cliente m
    WHERE m.activo AND (p_desde IS NULL OR m.fecha_actualizacion >= p_desde)
    ORDER BY m.id
    LIMIT least(greatest(coalesce(p_limite, 100), 1), 500)
    OFFSET greatest(coalesce(p_offset, 0), 0)
$$;

-- sp_maestro_sincronizar (PROCEDURE): carga inicial del maestro con los clientes que ya
-- había (cuentas de la tienda online con documento y compradores de la caja).
-- Idempotente: se puede ejecutar varias veces sin duplicar ni modificar nada.
CREATE PROCEDURE sp_maestro_sincronizar(INOUT p_total integer DEFAULT NULL)
LANGUAGE plpgsql
AS $$
DECLARE
    v_tienda integer;
    v_caja integer;
BEGIN
    -- Cuentas de la tienda online. DISTINCT ON deja una fila por documento y
    -- ON CONFLICT DO NOTHING no toca a los clientes que ya están en el maestro.
    INSERT INTO maestro_cliente (
        tipo_documento, nro_documento, nombres, apellidos, email, telefono,
        origen, origen_detalle, activo, fecha_registro, fecha_actualizacion
    )
    SELECT DISTINCT ON (sp_tipo_documento(c.tipo_documento), sp_limpiar_documento(c.nro_documento))
           sp_tipo_documento(c.tipo_documento), sp_limpiar_documento(c.nro_documento),
           sp_texto(c.nombres, 120), sp_texto(c.apellidos, 160), lower(c.email), sp_texto(c.celular, 20),
           'tienda', 'Cuenta de la tienda online', true, c.fecha_registro, now()
    FROM cliente c
    WHERE sp_documento_error(sp_tipo_documento(c.tipo_documento), sp_limpiar_documento(c.nro_documento)) IS NULL
      AND coalesce(sp_texto(c.nombres, 120), sp_texto(c.apellidos, 160)) IS NOT NULL
    ORDER BY sp_tipo_documento(c.tipo_documento), sp_limpiar_documento(c.nro_documento), c.id DESC
    ON CONFLICT (tipo_documento, nro_documento) DO NOTHING;
    GET DIAGNOSTICS v_tienda = ROW_COUNT;

    -- Compradores de la caja (la venta más reciente de cada documento).
    INSERT INTO maestro_cliente (
        tipo_documento, nro_documento, nombres, apellidos, razon_social, direccion,
        origen, origen_detalle, activo, fecha_registro, fecha_actualizacion
    )
    SELECT DISTINCT ON (sp_limpiar_documento(v.cliente_documento))
           sp_tipo_por_longitud(sp_limpiar_documento(v.cliente_documento)),
           sp_limpiar_documento(v.cliente_documento),
           CASE WHEN length(sp_limpiar_documento(v.cliente_documento)) <> 11
                THEN sp_texto(coalesce(v.cliente_nombres, v.cliente_nombre), 120) END,
           CASE WHEN length(sp_limpiar_documento(v.cliente_documento)) <> 11 THEN sp_texto(v.cliente_apellidos, 160) END,
           CASE WHEN length(sp_limpiar_documento(v.cliente_documento)) = 11 THEN sp_texto(v.cliente_nombre, 200) END,
           sp_texto(v.cliente_direccion, 240),
           'caja', 'Venta en caja ' || v.codigo, true, v.fecha, now()
    FROM venta v
    WHERE v.estado = 'completada'
      AND sp_texto(v.cliente_nombre, 200) IS NOT NULL
      AND sp_documento_error(
              sp_tipo_por_longitud(sp_limpiar_documento(v.cliente_documento)),
              sp_limpiar_documento(v.cliente_documento)
          ) IS NULL
    ORDER BY sp_limpiar_documento(v.cliente_documento), v.fecha DESC
    ON CONFLICT (tipo_documento, nro_documento) DO NOTHING;
    GET DIAGNOSTICS v_caja = ROW_COUNT;

    p_total := v_tienda + v_caja;
END
$$;


-- =====================================================================================
-- 3. Integración de clientes con el grupo pareado
--
--    Flujo de una carga (el backend solo llama a estos procedimientos en este orden):
--      CALL sp_lote_crear       -> abre el lote (cuándo, quién, de qué empresa)
--      CALL sp_traza_registrar  -> cada llamada a la API queda registrada (traza)
--      CALL sp_stage_cargar     -> desembarco: lo recibido se guarda tal cual, en bloques
--      CALL sp_stage_procesar   -> tabla temporal + MERGE hacia el maestro de clientes
--      CALL sp_lote_cerrar      -> solo si la API no respondió o algo falló
--
--    Tablas: integracion_lote (una fila por carga), cliente_stage (cada registro recibido
--    con su resultado: es la traza de qué llegó y qué se hizo), api_traza (cada llamada).
-- =====================================================================================

-- sp_lote_crear (PROCEDURE): abre un lote de carga.
--   p_modo: consulta (leímos su API), recepcion (nos enviaron los clientes a nuestra API)
--           o archivo (JSON cargado por el administrador).

CREATE PROCEDURE sp_lote_crear(
    p_origen text, p_modo text, p_url text, p_usuario_id integer,
    INOUT p_lote_id integer DEFAULT NULL   -- salida: id del lote creado
)
LANGUAGE plpgsql
AS $$
BEGIN
    IF p_modo NOT IN ('consulta', 'recepcion', 'archivo') THEN
        PERFORM sp_error('modo_invalido', 'Modo de carga no válido.', 400);
    END IF;
    INSERT INTO integracion_lote (
        origen, modo, url, estado, intentos, total, insertados, actualizados, sin_cambios,
        duplicados, rechazados, usuario_id, fecha_inicio
    )
    VALUES (
        coalesce(sp_texto(p_origen, 80), 'Sin nombre'), p_modo, sp_texto(p_url, 300), 'en_proceso', 0,
        0, 0, 0, 0, 0, 0, p_usuario_id, now()
    )
    RETURNING id INTO p_lote_id;
END
$$;

-- -------------------------------------------------------------------------------------
-- sp_stage_cargar (PROCEDURE): DESEMBARCO. Guarda en la tabla stage los registros
-- recibidos tal cual llegaron (payload) y con los campos ya identificados.
-- p_filas es la "entidad" en JSON: [{payload, tipo_documento, nro_documento, nombres,
-- apellidos, razon_social, email, telefono, direccion}, ...].
-- 10 000 clientes = 20 llamadas de 500, no 10 000 llamadas.
-- -------------------------------------------------------------------------------------

CREATE PROCEDURE sp_stage_cargar(
    p_lote integer,
    p_filas jsonb,                          -- lista JSON de clientes (hasta 500 por llamada)
    INOUT p_cuantos integer DEFAULT NULL    -- salida: cuántos se guardaron
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_base integer;
BEGIN
    -- 1) Lo recibido debe ser una lista.
    IF jsonb_typeof(p_filas) IS DISTINCT FROM 'array' THEN
        PERFORM sp_error('datos_invalidos', 'Los clientes deben enviarse como una lista.', 400);
    END IF;

    -- 2) El lote debe estar abierto. FOR UPDATE lo bloquea mientras se carga el bloque.
    PERFORM 1 FROM integracion_lote WHERE id = p_lote AND estado = 'en_proceso' FOR UPDATE;
    IF NOT FOUND THEN
        PERFORM sp_error('lote_cerrado', 'El lote no existe o ya fue procesado.', 409);
    END IF;

    -- 3) Número de fila: continúa después del último bloque cargado.
    SELECT coalesce(max(s.fila), 0) INTO v_base FROM cliente_stage s WHERE s.lote_id = p_lote;

    -- 4) Un solo INSERT ... SELECT para todo el bloque: jsonb_array_elements convierte la
    --    lista JSON en filas y WITH ORDINALITY da el número de cada una. No hay bucle.
    INSERT INTO cliente_stage (
        lote_id, fila, payload, tipo_documento, nro_documento, nombres, apellidos, razon_social,
        email, telefono, direccion, estado, fecha_carga
    )
    SELECT p_lote, v_base + t.orden::integer, t.f -> 'payload',
           left(t.f ->> 'tipo_documento', 20), left(t.f ->> 'nro_documento', 20),
           left(t.f ->> 'nombres', 200), left(t.f ->> 'apellidos', 200), left(t.f ->> 'razon_social', 200),
           left(t.f ->> 'email', 200), left(t.f ->> 'telefono', 40), left(t.f ->> 'direccion', 240),
           'pendiente', now()
    FROM jsonb_array_elements(p_filas) WITH ORDINALITY AS t(f, orden);
    GET DIAGNOSTICS p_cuantos = ROW_COUNT;

    -- 5) Total recibido del lote.
    UPDATE integracion_lote SET total = total + p_cuantos WHERE id = p_lote;
END
$$;

-- -------------------------------------------------------------------------------------
-- sp_stage_procesar (PROCEDURE): pasa un lote de la tabla stage al maestro de clientes.
-- Trabaja por conjuntos (todo el lote en cada sentencia), no fila por fila.
--
-- ¿Dónde se valida que un cliente no se duplique? En tres niveles:
--   1) PASO 4: si el mismo documento vino dos veces en el envío, solo pasa el primero.
--   2) PASO 6: el MERGE compara por tipo + número: si existe actualiza, si no inserta.
--   3) La tabla: índice único uq_maestro_cliente_documento (tipo_documento, nro_documento).
--
-- Estado final de cada registro en cliente_stage:
--   rechazado  : documento inválido o sin nombre
--   duplicado  : el mismo cliente vino repetido en el envío
--   insertado  : cliente nuevo
--   actualizado: ya existía y se completaron datos vacíos (no se pisan los nuestros)
--   sin_cambios: ya existía con los mismos datos
-- -------------------------------------------------------------------------------------

CREATE PROCEDURE sp_stage_procesar(
    p_lote integer,
    INOUT insertados integer DEFAULT NULL,     -- salidas: totales del lote
    INOUT actualizados integer DEFAULT NULL,
    INOUT sin_cambios integer DEFAULT NULL,
    INOUT duplicados integer DEFAULT NULL,
    INOUT rechazados integer DEFAULT NULL
)
LANGUAGE plpgsql
AS $$
#variable_conflict use_column
DECLARE
    v_origen text;
BEGIN
    -- PASO 1. Lote: debe existir y estar abierto. FOR UPDATE evita que dos procesos
    --         carguen el mismo lote a la vez.
    SELECT l.origen INTO v_origen
    FROM integracion_lote l
    WHERE l.id = p_lote AND l.estado = 'en_proceso'
    FOR UPDATE;
    IF NOT FOUND THEN
        PERFORM sp_error('lote_cerrado', 'El lote no existe o ya fue procesado.', 409);
    END IF;

    -- PASO 2. TABLA TEMPORAL. Existe solo durante esta transacción (ON COMMIT DROP) y
    --         nadie más la ve. Aquí se trabaja el lote ya limpio y con sus tipos de dato.
    --         La tabla cliente_stage no se modifica hasta el final: es la traza de lo
    --         que llegó.
    DROP TABLE IF EXISTS tmp_cliente;
    CREATE TEMP TABLE tmp_cliente (
        stage_id       integer PRIMARY KEY,   -- fila de cliente_stage de donde viene
        fila           integer,               -- orden en que llegó
        tipo_documento text,
        nro_documento  text,
        nombres        text,
        apellidos      text,
        razon_social   text,
        email          text,
        telefono       text,
        direccion      text,
        estado         text,                  -- qué pasará: insertado, actualizado, ...
        mensaje        text,
        cliente_id     integer
    ) ON COMMIT DROP;

    INSERT INTO tmp_cliente (
        stage_id, fila, tipo_documento, nro_documento, nombres, apellidos,
        razon_social, email, telefono, direccion
    )
    SELECT s.id,
           s.fila,
           -- Sin tipo pero con número: se deduce por la cantidad de dígitos (8 DNI, 11 RUC).
           coalesce(
               sp_tipo_documento(s.tipo_documento),
               CASE WHEN coalesce(s.tipo_documento, '') = '' THEN
                    CASE length(sp_limpiar_documento(s.nro_documento)) WHEN 8 THEN 'DNI' WHEN 11 THEN 'RUC' END
               END
           ),
           sp_limpiar_documento(s.nro_documento),
           sp_texto(s.nombres, 120),
           sp_texto(s.apellidos, 160),
           sp_texto(s.razon_social, 200),
           -- Un correo mal escrito se deja vacío (no impide registrar al cliente).
           CASE WHEN lower(sp_texto(s.email, 160)) ~ '^[^@\s]+@[^@\s]+\.[a-z]{2,}$'
                THEN lower(sp_texto(s.email, 160)) END,
           sp_texto(regexp_replace(coalesce(s.telefono, ''), '[^0-9+]', '', 'g'), 20),
           sp_texto(s.direccion, 240)
    FROM cliente_stage s
    WHERE s.lote_id = p_lote AND s.estado = 'pendiente';

    -- PASO 3. RECHAZADOS. Solo las dos reglas mínimas para que exista un cliente:
    --         documento válido y un nombre. La calidad del resto de datos se asegura al
    --         capturarlos (en el sistema de origen y en el nuestro), no en la carga.
    UPDATE tmp_cliente t
    SET estado = 'rechazado',
        mensaje = coalesce(sp_documento_error(t.tipo_documento, t.nro_documento),
                           'El registro no tiene nombres ni razón social')
    WHERE sp_documento_error(t.tipo_documento, t.nro_documento) IS NOT NULL
       OR coalesce(t.nombres, t.apellidos, t.razon_social) IS NULL;

    -- PASO 4. DUPLICADOS EN EL MISMO ENVÍO (validación de duplicados nº 1).
    --         ROW_NUMBER numera las filas de cada documento en el orden en que llegaron:
    --         la primera (n = 1) pasa; las demás (n > 1) quedan como 'duplicado'.
    --         Además, el MERGE no admite el mismo documento dos veces en un lote.
    UPDATE tmp_cliente t
    SET estado = 'duplicado',
        mensaje = 'Vino repetido en el mismo envío'
    FROM (
        SELECT r.stage_id,
               row_number() OVER (
                   PARTITION BY r.tipo_documento, r.nro_documento
                   ORDER BY r.fila, r.stage_id
               ) AS n
        FROM tmp_cliente r
        WHERE r.estado IS NULL
    ) d
    WHERE d.stage_id = t.stage_id AND d.n > 1;

    -- PASO 5. ¿Qué le pasará a cada cliente? Se anota antes del MERGE para la traza.
    --         Se bloquean las escrituras al maestro hasta terminar (unos milisegundos) para
    --         que nadie inserte el mismo documento entre este paso y el MERGE.
    --         Regla de la integración: no se pisan los datos que el cliente nos dio a
    --         nosotros; solo se completan los vacíos -> coalesce(lo_nuestro, lo_recibido).
    LOCK TABLE maestro_cliente IN SHARE ROW EXCLUSIVE MODE;

    UPDATE tmp_cliente t
    SET cliente_id = m.id,
        estado = CASE
            WHEN (m.nombres, m.apellidos, m.razon_social, m.email, m.telefono, m.direccion)
                 IS NOT DISTINCT FROM
                 (coalesce(m.nombres, t.nombres), coalesce(m.apellidos, t.apellidos),
                  coalesce(m.razon_social, t.razon_social), coalesce(m.email, t.email),
                  coalesce(m.telefono, t.telefono), coalesce(m.direccion, t.direccion))
            THEN 'sin_cambios'
            ELSE 'actualizado'
        END
    FROM maestro_cliente m
    WHERE t.estado IS NULL
      AND m.tipo_documento = t.tipo_documento
      AND m.nro_documento = t.nro_documento;

    -- Los que no se encontraron en el maestro son nuevos.
    UPDATE tmp_cliente SET estado = 'insertado' WHERE estado IS NULL;

    -- PASO 6. MERGE (validación de duplicados nº 2): una sola sentencia para todo el lote.
    --         Compara por la llave tipo + número de documento:
    --           WHEN MATCHED     -> el cliente ya existe: se actualiza (completa lo vacío).
    --           WHEN NOT MATCHED -> no existe: se inserta.
    --         Así un cliente nunca se inserta dos veces, sean 10 o 10 000 registros.
    --         (Validación nº 3: el índice único uq_maestro_cliente_documento de la tabla.)
    MERGE INTO maestro_cliente m
    USING (
        SELECT t.tipo_documento, t.nro_documento, t.nombres, t.apellidos, t.razon_social,
               t.email, t.telefono, t.direccion
        FROM tmp_cliente t
        WHERE t.estado IN ('insertado', 'actualizado')
    ) t
    ON m.tipo_documento = t.tipo_documento AND m.nro_documento = t.nro_documento
    WHEN MATCHED THEN
        UPDATE SET
            nombres = coalesce(m.nombres, t.nombres),
            apellidos = coalesce(m.apellidos, t.apellidos),
            razon_social = coalesce(m.razon_social, t.razon_social),
            email = coalesce(m.email, t.email),
            telefono = coalesce(m.telefono, t.telefono),
            direccion = coalesce(m.direccion, t.direccion)
    WHEN NOT MATCHED THEN
        INSERT (
            tipo_documento, nro_documento, nombres, apellidos, razon_social, email, telefono,
            direccion, origen, origen_detalle, activo, fecha_registro, fecha_actualizacion
        )
        VALUES (
            t.tipo_documento, t.nro_documento, t.nombres, t.apellidos, t.razon_social, t.email,
            t.telefono, t.direccion, 'integracion', sp_texto(v_origen, 80), true, now(), now()
        );

    -- PASO 7. Id de los clientes nuevos, para enlazar cada fila de stage con su cliente.
    UPDATE tmp_cliente t
    SET cliente_id = m.id
    FROM maestro_cliente m
    WHERE t.estado = 'insertado'
      AND m.tipo_documento = t.tipo_documento
      AND m.nro_documento = t.nro_documento;

    -- PASO 8. Resultado de cada registro en la tabla stage (traza: qué llegó y qué se hizo).
    UPDATE cliente_stage s
    SET estado = t.estado,
        cliente_id = t.cliente_id,
        tipo_documento = coalesce(t.tipo_documento, s.tipo_documento),
        nro_documento = coalesce(t.nro_documento, s.nro_documento),
        mensaje = left(coalesce(t.mensaje, CASE t.estado
                      WHEN 'insertado' THEN 'Cliente nuevo registrado'
                      WHEN 'actualizado' THEN 'Ya existía: se completaron datos vacíos'
                      ELSE 'Ya existía con los mismos datos'
                  END), 200)
    FROM tmp_cliente t
    WHERE s.id = t.stage_id;

    -- PASO 9. Totales (count(1), sin asterisco) y cierre del lote.
    SELECT count(1) FILTER (WHERE t.estado = 'insertado'),
           count(1) FILTER (WHERE t.estado = 'actualizado'),
           count(1) FILTER (WHERE t.estado = 'sin_cambios'),
           count(1) FILTER (WHERE t.estado = 'duplicado'),
           count(1) FILTER (WHERE t.estado = 'rechazado')
    INTO sp_stage_procesar.insertados, sp_stage_procesar.actualizados, sp_stage_procesar.sin_cambios,
         sp_stage_procesar.duplicados, sp_stage_procesar.rechazados
    FROM tmp_cliente t;

    UPDATE integracion_lote l SET
        estado = 'completado',
        insertados = sp_stage_procesar.insertados,
        actualizados = sp_stage_procesar.actualizados,
        sin_cambios = sp_stage_procesar.sin_cambios,
        duplicados = sp_stage_procesar.duplicados,
        rechazados = sp_stage_procesar.rechazados,
        mensaje = 'Procesado: ' || sp_stage_procesar.insertados || ' nuevos, '
                  || sp_stage_procesar.actualizados || ' completados, '
                  || sp_stage_procesar.rechazados || ' rechazados',
        fecha_fin = now()
    WHERE l.id = p_lote;
END
$$;

-- sp_lote_cerrar (PROCEDURE): cierra un lote que no se pudo completar (por ejemplo, la
-- API del otro grupo no respondió). Queda registrado el motivo.

CREATE PROCEDURE sp_lote_cerrar(p_lote integer, p_estado text, p_mensaje text, p_intentos integer)
LANGUAGE plpgsql
AS $$
BEGIN
    IF p_estado NOT IN ('completado', 'error') THEN
        PERFORM sp_error('estado_invalido', 'Estado de lote no válido.', 400);
    END IF;
    UPDATE integracion_lote SET
        estado = CASE WHEN estado = 'en_proceso' THEN p_estado ELSE estado END,
        mensaje = coalesce(sp_texto(p_mensaje, 300), mensaje),
        intentos = coalesce(p_intentos, intentos),
        fecha_fin = coalesce(fecha_fin, now())
    WHERE id = p_lote;
END
$$;

-- sp_lote_intentos (PROCEDURE): cuántos intentos tomó leer la API del otro grupo.

CREATE PROCEDURE sp_lote_intentos(p_lote integer, p_intentos integer)
LANGUAGE sql
AS $$
    UPDATE integracion_lote SET intentos = p_intentos WHERE id = p_lote
$$;

-- ----- Consultas de la integración (FUNCTION) -----

CREATE FUNCTION sp_lote_json(l integracion_lote)
RETURNS jsonb
LANGUAGE sql STABLE
AS $$
    SELECT to_jsonb(l) || jsonb_build_object(
        'usuario_nombre', (SELECT btrim(concat_ws(' ', u.nombres, u.apellido_paterno)) FROM usuario u WHERE u.id = l.usuario_id)
    )
$$;

CREATE FUNCTION sp_lotes_listar(p_limite integer, p_origen text DEFAULT NULL)
RETURNS TABLE (lote jsonb)
LANGUAGE sql STABLE
AS $$
    SELECT sp_lote_json(l) FROM integracion_lote l
    WHERE p_origen IS NULL OR l.origen = p_origen
    ORDER BY l.id DESC
    LIMIT least(greatest(coalesce(p_limite, 30), 1), 200)
$$;

CREATE FUNCTION sp_lote_obtener(p_lote integer)
RETURNS TABLE (lote jsonb)
LANGUAGE sql STABLE
AS $$
    SELECT sp_lote_json(l) FROM integracion_lote l WHERE l.id = p_lote
$$;

-- Registros de la tabla stage de un lote (con lo que llegó y lo que se hizo con cada uno).
CREATE FUNCTION sp_stage_listar(p_lote integer, p_estado text)
RETURNS TABLE (registro jsonb)
LANGUAGE sql STABLE
AS $$
    SELECT to_jsonb(s) FROM cliente_stage s
    WHERE s.lote_id = p_lote AND (p_estado IS NULL OR s.estado = p_estado)
    ORDER BY s.fila, s.id
    LIMIT 2000
$$;

-- sp_traza_registrar (PROCEDURE): TRAZA DEL API. Cada llamada entrante o saliente queda
-- registrada: a quién, cuándo, con qué resultado, cuánto demoró y cuántos registros trajo.

CREATE PROCEDURE sp_traza_registrar(
    p_direccion text, p_sistema text, p_metodo text, p_endpoint text, p_estado_http integer,
    p_exito boolean, p_intento integer, p_duracion_ms integer, p_registros integer,
    p_mensaje text, p_ip text, p_lote integer,
    INOUT p_id integer DEFAULT NULL   -- salida: id de la traza
)
LANGUAGE plpgsql
AS $$
BEGIN
    INSERT INTO api_traza (
        direccion, sistema, metodo, endpoint, estado_http, exito, intento, duracion_ms,
        registros, mensaje, ip, lote_id, fecha
    )
    VALUES (
        CASE WHEN p_direccion = 'salida' THEN 'salida' ELSE 'entrada' END,
        sp_texto(p_sistema, 80), left(coalesce(p_metodo, 'GET'), 8), left(coalesce(p_endpoint, ''), 300),
        p_estado_http, coalesce(p_exito, false), coalesce(p_intento, 1), p_duracion_ms, p_registros,
        sp_texto(p_mensaje, 300), sp_texto(p_ip, 64), p_lote, now()
    )
    RETURNING id INTO p_id;
END
$$;

CREATE FUNCTION sp_traza_listar(p_direccion text, p_limite integer, p_sistema text DEFAULT NULL)
RETURNS TABLE (traza jsonb)
LANGUAGE sql STABLE
AS $$
    SELECT to_jsonb(t) FROM api_traza t
    WHERE (p_direccion IS NULL OR t.direccion = p_direccion)
      AND (p_sistema IS NULL OR t.sistema = p_sistema)
    ORDER BY t.id DESC
    LIMIT least(greatest(coalesce(p_limite, 100), 1), 500)
$$;


-- Empresas con las que se comparten clientes. Se agregan desde el panel, sin tocar código.
-- El token de su API llega ya cifrado desde el backend; de nuestra clave solo se guarda la
-- huella SHA-256. Lotes, traza y clientes se relacionan con la empresa por su nombre.
CREATE FUNCTION sp_socio_json(s integracion_socio)
RETURNS jsonb
LANGUAGE sql STABLE
AS $$
    SELECT jsonb_build_object(
        'id', s.id, 'nombre', s.nombre, 'url', s.url, 'header', s.header, 'esquema', s.esquema,
        'mapeo', s.mapeo, 'activo', s.activo,
        'tiene_clave', s.clave_cifrada IS NOT NULL, 'clave_sufijo', s.clave_sufijo,
        'tiene_clave_entrada', s.entrada_hash IS NOT NULL, 'entrada_sufijo', s.entrada_sufijo,
        'fecha_registro', s.fecha_registro, 'fecha_actualizacion', s.fecha_actualizacion,
        'clientes', (SELECT count(m.id) FROM maestro_cliente m
                     WHERE m.origen = 'integracion' AND m.origen_detalle = s.nombre),
        'ultimo_lote', (SELECT sp_lote_json(l) FROM integracion_lote l
                        WHERE l.origen = s.nombre ORDER BY l.id DESC LIMIT 1)
    )
$$;

CREATE FUNCTION sp_socios_listar(p_solo_activos boolean)
RETURNS TABLE (socio jsonb)
LANGUAGE sql STABLE
AS $$
    SELECT sp_socio_json(s) FROM integracion_socio s
    WHERE NOT coalesce(p_solo_activos, false) OR s.activo
    ORDER BY s.activo DESC, s.nombre
$$;

-- Configuración completa (con el token cifrado): solo la usa el backend para llamar a su API.
CREATE FUNCTION sp_socio_config(p_id integer)
RETURNS TABLE (socio jsonb)
LANGUAGE sql STABLE
AS $$
    SELECT to_jsonb(s) FROM integracion_socio s WHERE s.id = p_id
$$;

-- sp_socio_guardar (PROCEDURE): alta (p_id NULL) o edición de una empresa.
-- Solo se cambian los campos presentes en p_datos.
-- El nombre se fija al crear: lotes, traza y clientes quedan asociados a él.
CREATE PROCEDURE sp_socio_guardar(
    INOUT p_id integer,   -- entrada: NULL = nueva empresa, o la que se edita; salida: su id
    p_datos jsonb,
    p_usuario_id integer
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_nombre text := sp_texto(p_datos->>'nombre', 80);
    v_url text := btrim(coalesce(p_datos->>'url', ''));
    v_header text := coalesce(sp_texto(p_datos->>'header', 60), 'X-API-Key');
    v_esquema text := sp_texto(p_datos->>'esquema', 20);
BEGIN
    IF (p_id IS NULL OR p_datos ? 'url') AND v_url !~* '^https?://[^\s/$.?#][^\s]*$' THEN
        PERFORM sp_error('url_invalida', 'Ingrese la URL completa de su API de clientes (https://...).', 400);
    END IF;
    IF length(v_url) > 300 THEN
        PERFORM sp_error('url_invalida', 'La URL no puede superar los 300 caracteres.', 400);
    END IF;
    IF v_header !~ '^[A-Za-z0-9-]{1,60}$' THEN
        PERFORM sp_error('cabecera_invalida', 'La cabecera solo admite letras, números y guiones (p. ej. X-API-Key).', 400);
    END IF;
    IF v_esquema IS NOT NULL AND v_esquema !~ '^[A-Za-z]{1,20}$' THEN
        PERFORM sp_error('esquema_invalido', 'El esquema solo admite letras (p. ej. Bearer).', 400);
    END IF;

    IF p_id IS NULL THEN
        IF v_nombre IS NULL OR length(v_nombre) < 3 THEN
            PERFORM sp_error('nombre_invalido', 'Ingrese el nombre de la empresa (mínimo 3 caracteres).', 400);
        END IF;
        IF EXISTS (SELECT 1 FROM integracion_socio WHERE lower(nombre) = lower(v_nombre)) THEN
            PERFORM sp_error('empresa_duplicada', 'Ya existe una empresa con el nombre ' || v_nombre || '.', 409);
        END IF;
        INSERT INTO integracion_socio (
            nombre, url, header, esquema, clave_cifrada, clave_sufijo, mapeo, activo,
            usuario_id, fecha_registro, fecha_actualizacion
        )
        VALUES (
            v_nombre, v_url, v_header, v_esquema, p_datos->>'clave_cifrada', p_datos->>'clave_sufijo',
            p_datos->'mapeo', true, p_usuario_id, now(), now()
        )
        RETURNING id INTO p_id;
        RETURN;
    END IF;

    IF NOT EXISTS (SELECT 1 FROM integracion_socio WHERE id = p_id) THEN
        PERFORM sp_error('empresa_no_encontrada', 'La empresa no existe.', 404);
    END IF;
    UPDATE integracion_socio SET
        url = CASE WHEN p_datos ? 'url' THEN v_url ELSE url END,
        header = CASE WHEN p_datos ? 'header' THEN v_header ELSE header END,
        esquema = CASE WHEN p_datos ? 'esquema' THEN v_esquema ELSE esquema END,
        clave_cifrada = CASE WHEN p_datos ? 'clave_cifrada' THEN p_datos->>'clave_cifrada' ELSE clave_cifrada END,
        clave_sufijo = CASE WHEN p_datos ? 'clave_cifrada' THEN p_datos->>'clave_sufijo' ELSE clave_sufijo END,
        mapeo = CASE WHEN p_datos ? 'mapeo' THEN p_datos->'mapeo' ELSE mapeo END,
        activo = CASE WHEN p_datos ? 'activo' THEN (p_datos->>'activo')::boolean ELSE activo END,
        fecha_actualizacion = now()
    WHERE id = p_id;
END
$$;

-- sp_socio_entrada (PROCEDURE): nuestra clave para la empresa (ida). Solo se guarda su
-- huella SHA-256, nunca la clave.

CREATE PROCEDURE sp_socio_entrada(p_id integer, p_hash text, p_sufijo text)
LANGUAGE plpgsql
AS $$
BEGIN
    UPDATE integracion_socio
    SET entrada_hash = p_hash, entrada_sufijo = left(p_sufijo, 4), fecha_actualizacion = now()
    WHERE id = p_id;
    IF NOT FOUND THEN
        PERFORM sp_error('empresa_no_encontrada', 'La empresa no existe.', 404);
    END IF;
END
$$;

-- ¿De qué empresa (activa) es esta clave? Recibe la huella, nunca la clave.
CREATE FUNCTION sp_socio_por_clave(p_hash text)
RETURNS text
LANGUAGE sql STABLE
AS $$
    SELECT nombre FROM integracion_socio WHERE entrada_hash = p_hash AND activo
$$;

-- sp_socio_migrar (PROCEDURE): primera empresa a partir de las variables de entorno
-- anteriores (una sola vez). Su historial, registrado con otros nombres
-- (p_datos->'alias'), pasa a su nombre comercial.

CREATE PROCEDURE sp_socio_migrar(p_datos jsonb, INOUT p_id integer DEFAULT NULL)
LANGUAGE plpgsql
AS $$
DECLARE
    v_nombre text;
    v_alias text[] := ARRAY(SELECT jsonb_array_elements_text(coalesce(p_datos->'alias', '[]'::jsonb)));
BEGIN
    p_id := NULL;
    IF EXISTS (SELECT 1 FROM integracion_socio) THEN
        RETURN;  -- ya hay empresas registradas: no se migra nada
    END IF;
    CALL sp_socio_guardar(p_id, p_datos, NULL);
    SELECT s.nombre INTO v_nombre FROM integracion_socio s WHERE s.id = p_id;
    IF p_datos->>'entrada_hash' IS NOT NULL THEN
        CALL sp_socio_entrada(p_id, p_datos->>'entrada_hash', p_datos->>'entrada_sufijo');
    END IF;
    v_alias := array_remove(v_alias, v_nombre);
    IF cardinality(v_alias) > 0 THEN
        UPDATE integracion_lote SET origen = v_nombre WHERE origen = ANY (v_alias);
        UPDATE api_traza SET sistema = v_nombre WHERE sistema = ANY (v_alias);
        UPDATE maestro_cliente SET origen_detalle = v_nombre
        WHERE origen = 'integracion' AND origen_detalle = ANY (v_alias);
    END IF;
END
$$;


-- =====================================================================================
-- 4. Devolución de pedidos online entregados
-- =====================================================================================

-- sp_pedido_devolver (PROCEDURE): registra la devolución de productos de un pedido ya
-- entregado y reingresa el stock.
--   p_items: [{"pedido_detalle_id": 1, "cantidad": 1, "reingresa_stock": true}, ...]
-- Reglas: pedido entregado, boleta aceptada por SUNAT, dentro del plazo desde la entrega,
-- sin devolver más de lo comprado, reembolso por el mismo medio de pago (PagoEfectivo se
-- devuelve por transferencia), importe proporcional a lo cobrado (incluye promociones y
-- cupón). Entrega el id de la devolución en p_devolucion_id; la nota de crédito la emite
-- el backend.
CREATE PROCEDURE sp_pedido_devolver(
    p_pedido_id integer, p_usuario_id integer, p_autorizada_por integer, p_motivo text,
    p_metodo text, p_nro_operacion text, p_items jsonb, p_dias_max integer, p_zona_horas integer,
    INOUT p_devolucion_id integer DEFAULT NULL   -- salida: id de la devolución
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_pedido record;
    v_metodo text;
    v_nro text := upper(regexp_replace(coalesce(p_nro_operacion, ''), '\s', '', 'g'));
    v_factor numeric;
    v_suma numeric;
    v_ya_devuelto numeric;
    v_item jsonb;
    v_det record;
    v_cantidad integer;
    v_disponible integer;
    v_ids integer[] := '{}';
    v_cantidades integer[] := '{}';
    v_montos numeric[] := '{}';
    v_reingresa boolean[] := '{}';
    v_completa boolean;
    v_total numeric;
    v_dev_id integer;
    v_codigo text;
    v_stock integer;
    i integer;
BEGIN
    -- 1) Pedido bloqueado (FOR UPDATE) mientras se registra la devolución.
    SELECT p.id, p.codigo, p.estado, p.total, p.metodo_pago, p.fecha_entrega
    INTO v_pedido
    FROM pedido p
    WHERE p.id = p_pedido_id
    FOR UPDATE;
    IF NOT FOUND THEN
        PERFORM sp_error('pedido_no_encontrado', 'El pedido no existe.', 404);
    END IF;
    IF v_pedido.estado <> 'entregado' THEN
        PERFORM sp_error('estado_invalido',
            'Solo se devuelven pedidos ya entregados. Si aún no se entregó, cancélelo.', 409);
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM pedido_comprobante
        WHERE pedido_id = p_pedido_id AND tipo = 'boleta' AND estado_sunat = 'aceptado'
    ) THEN
        PERFORM sp_error('comprobante_requerido',
            'El pedido no tiene boleta aceptada por SUNAT. Emita la boleta antes de la devolución.', 409);
    END IF;
    IF ((now() AT TIME ZONE 'UTC') + make_interval(hours => p_zona_horas))::date
       - ((v_pedido.fecha_entrega AT TIME ZONE 'UTC') + make_interval(hours => p_zona_horas))::date > p_dias_max THEN
        PERFORM sp_error('plazo_vencido',
            'El plazo de devolución es de ' || p_dias_max || ' días desde la entrega.', 409);
    END IF;
    IF length(btrim(coalesce(p_motivo, ''))) < 10 THEN
        PERFORM sp_error('motivo_requerido', 'Describa el motivo de la devolución (mínimo 10 caracteres).', 400);
    END IF;

    v_metodo := CASE v_pedido.metodo_pago WHEN 'pagoefectivo' THEN 'transferencia' ELSE v_pedido.metodo_pago END;
    IF lower(coalesce(p_metodo, '')) <> v_metodo THEN
        PERFORM sp_error('metodo_invalido',
            'El reembolso se hace por el mismo medio de pago del pedido (' || v_metodo || ').', 400);
    END IF;
    IF v_nro !~ '^[A-Z0-9-]{4,30}$' THEN
        PERFORM sp_error('operacion_requerida', 'Ingrese el N° de operación del extorno (4 a 30 caracteres).', 400);
    END IF;
    IF jsonb_typeof(p_items) IS DISTINCT FROM 'array' OR jsonb_array_length(p_items) = 0 THEN
        PERFORM sp_error('datos_invalidos', 'Seleccione al menos un producto a devolver.', 400);
    END IF;

    SELECT coalesce(sum(subtotal), 0) INTO v_suma FROM pedido_detalle WHERE pedido_id = p_pedido_id;
    v_factor := CASE WHEN v_suma > 0 THEN v_pedido.total / v_suma ELSE 1 END;

    -- 2) Productos a devolver: se valida cada uno contra lo comprado.
    FOR v_item IN SELECT e.value FROM jsonb_array_elements(p_items) AS e LOOP
        BEGIN
            v_cantidad := coalesce((v_item ->> 'cantidad')::integer, 0);
        EXCEPTION WHEN OTHERS THEN
            PERFORM sp_error('datos_invalidos', 'La cantidad a devolver no es válida.', 400);
        END;
        CONTINUE WHEN v_cantidad <= 0;

        SELECT d.id, d.producto_id, d.cantidad, d.subtotal INTO v_det
        FROM pedido_detalle d
        WHERE d.id = (v_item ->> 'pedido_detalle_id')::integer AND d.pedido_id = p_pedido_id;
        IF NOT FOUND OR v_det.id = ANY (v_ids) THEN
            PERFORM sp_error('datos_invalidos', 'Un producto no pertenece al pedido o está repetido.', 400);
        END IF;
        SELECT v_det.cantidad - coalesce(sum(dd.cantidad), 0) INTO v_disponible
        FROM pedido_devolucion_detalle dd WHERE dd.pedido_detalle_id = v_det.id;
        IF v_cantidad > v_disponible THEN
            PERFORM sp_error('cantidad_invalida',
                'De ' || coalesce((SELECT nombre FROM producto WHERE id = v_det.producto_id), 'el producto')
                || ' solo quedan ' || v_disponible || ' unidad(es) por devolver.', 409);
        END IF;

        v_ids := v_ids || v_det.id;
        v_cantidades := v_cantidades || v_cantidad;
        v_montos := v_montos || round(v_det.subtotal / v_det.cantidad * v_cantidad * v_factor, 2);
        v_reingresa := v_reingresa || coalesce((v_item ->> 'reingresa_stock')::boolean, true);
    END LOOP;

    IF cardinality(v_ids) = 0 THEN
        PERFORM sp_error('datos_invalidos', 'Indique la cantidad a devolver.', 400);
    END IF;

    -- ¿Con esta devolución vuelve todo el pedido? Entonces la última línea absorbe los
    -- céntimos para que lo devuelto sume exactamente lo cobrado.
    SELECT bool_and(
               d.cantidad <= coalesce((SELECT sum(dd.cantidad) FROM pedido_devolucion_detalle dd
                                       WHERE dd.pedido_detalle_id = d.id), 0)
                             + coalesce(v_cantidades[array_position(v_ids, d.id)], 0)
           )
    INTO v_completa
    FROM pedido_detalle d WHERE d.pedido_id = p_pedido_id;

    SELECT coalesce(sum(total), 0) INTO v_ya_devuelto FROM pedido_devolucion WHERE pedido_id = p_pedido_id;
    IF v_completa THEN
        v_montos[cardinality(v_montos)] := v_montos[cardinality(v_montos)]
            + (v_pedido.total - v_ya_devuelto) - (SELECT sum(x) FROM unnest(v_montos) AS x);
    END IF;
    SELECT sum(x) INTO v_total FROM unnest(v_montos) AS x;
    IF v_total <= 0 THEN
        PERFORM sp_error('monto_invalido', 'El importe a devolver debe ser mayor a cero.', 400);
    END IF;

    -- 3) Cabecera de la devolución, detalle y reingreso de stock con su movimiento.
    INSERT INTO pedido_devolucion (
        codigo, pedido_id, usuario_id, autorizada_por_id, fecha, motivo, cod_motivo, total,
        metodo_reembolso, nro_operacion, estado_sunat, sunat_intentos
    )
    VALUES (
        'TMP-' || left(md5(random()::text || clock_timestamp()::text), 16), p_pedido_id, p_usuario_id, p_autorizada_por,
        now(), left(btrim(p_motivo), 240),
        CASE WHEN v_completa AND v_ya_devuelto = 0 THEN '06' ELSE '07' END,
        v_total, v_metodo, v_nro, 'pendiente', 0
    )
    RETURNING id INTO v_dev_id;
    v_codigo := 'DW-' || lpad(v_dev_id::text, 6, '0');
    UPDATE pedido_devolucion SET codigo = v_codigo WHERE id = v_dev_id;

    FOR i IN 1 .. cardinality(v_ids) LOOP
        INSERT INTO pedido_devolucion_detalle (devolucion_id, pedido_detalle_id, cantidad, monto, reingresa_stock)
        VALUES (v_dev_id, v_ids[i], v_cantidades[i], v_montos[i], v_reingresa[i]);

        IF v_reingresa[i] THEN
            SELECT p.stock INTO v_stock FROM producto p
            WHERE p.id = (SELECT producto_id FROM pedido_detalle WHERE id = v_ids[i])
            FOR UPDATE;
            UPDATE producto SET stock = coalesce(v_stock, 0) + v_cantidades[i]
            WHERE id = (SELECT producto_id FROM pedido_detalle WHERE id = v_ids[i]);
            INSERT INTO movimiento_stock (
                producto_id, tipo, cantidad, stock_anterior, stock_nuevo, motivo, usuario_id, fecha
            )
            VALUES (
                (SELECT producto_id FROM pedido_detalle WHERE id = v_ids[i]), 'devolucion', v_cantidades[i],
                coalesce(v_stock, 0), coalesce(v_stock, 0) + v_cantidades[i],
                left('Devolución ' || v_codigo || ' del pedido online ' || v_pedido.codigo, 240),
                p_usuario_id, now()
            );
        END IF;
    END LOOP;

    p_devolucion_id := v_dev_id;
END
$$;


-- =====================================================================================
-- 5. Triggers
--    Un trigger se escribe como FUNCTION que devuelve "trigger" (así lo exige PostgreSQL).
--    Los de caja y tienda llaman al procedimiento sp_cliente_registrar con CALL.
-- =====================================================================================

-- Normaliza los datos del maestro y actualiza la fecha de modificación solo si algo cambió
-- (la fecha sirve para que el otro grupo pida solo lo nuevo).
CREATE FUNCTION tg_maestro_cliente_normalizar()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    NEW.nro_documento := sp_limpiar_documento(NEW.nro_documento);
    NEW.email := lower(sp_texto(NEW.email, 160));
    NEW.nombres := sp_texto(NEW.nombres, 120);
    NEW.apellidos := sp_texto(NEW.apellidos, 160);
    NEW.razon_social := sp_texto(NEW.razon_social, 200);
    NEW.telefono := sp_texto(NEW.telefono, 20);
    NEW.direccion := sp_texto(NEW.direccion, 240);
    IF TG_OP = 'INSERT' THEN
        NEW.fecha_registro := coalesce(NEW.fecha_registro, now());
        NEW.fecha_actualizacion := coalesce(NEW.fecha_actualizacion, now());
    ELSIF (NEW.tipo_documento, NEW.nro_documento, NEW.nombres, NEW.apellidos, NEW.razon_social,
           NEW.email, NEW.telefono, NEW.direccion, NEW.activo)
          IS DISTINCT FROM
          (OLD.tipo_documento, OLD.nro_documento, OLD.nombres, OLD.apellidos, OLD.razon_social,
           OLD.email, OLD.telefono, OLD.direccion, OLD.activo) THEN
        NEW.fecha_actualizacion := now();
    ELSE
        NEW.fecha_actualizacion := OLD.fecha_actualizacion;
    END IF;
    RETURN NEW;
END
$$;

CREATE TRIGGER trg_maestro_cliente_normalizar
BEFORE INSERT OR UPDATE ON maestro_cliente
FOR EACH ROW EXECUTE FUNCTION tg_maestro_cliente_normalizar();

-- Cada cuenta de la tienda online con documento pasa al maestro (sus datos son propios).
-- Si algo falla, la cuenta se guarda igual: el error solo queda como aviso en el log.
CREATE FUNCTION tg_cliente_tienda_maestro()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    v_id integer;
    v_accion text;
BEGIN
    IF NEW.tipo_documento IS NOT NULL AND NEW.nro_documento IS NOT NULL
       AND coalesce(NEW.nombres, NEW.apellidos) IS NOT NULL THEN
        BEGIN
            CALL sp_cliente_registrar(
                NEW.tipo_documento, NEW.nro_documento, NEW.nombres, NEW.apellidos, NULL,
                NEW.email, NEW.celular, NULL, 'tienda', 'Cuenta de la tienda online', true,
                v_id, v_accion
            );
        EXCEPTION WHEN OTHERS THEN
            RAISE WARNING 'Maestro de clientes: no se registró la cuenta %: %', NEW.id, SQLERRM;
        END;
    END IF;
    RETURN NEW;
END
$$;

CREATE TRIGGER trg_cliente_tienda_maestro
AFTER INSERT OR UPDATE OF tipo_documento, nro_documento, nombres, apellidos, celular, email ON cliente
FOR EACH ROW EXECUTE FUNCTION tg_cliente_tienda_maestro();

-- Cada comprador de la caja pasa al maestro. Si la venta trae datos verificados por el
-- servidor en RENIEC/SUNAT (nombres y apellidos separados, dirección fiscal), esos datos son
-- oficiales y corrigen el maestro; si el nombre se escribió a mano, solo completa lo vacío.
CREATE FUNCTION tg_venta_maestro()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    v_nro text := sp_limpiar_documento(NEW.cliente_documento);
    v_ruc boolean;
    v_oficial boolean := NEW.cliente_verificado IN ('RENIEC', 'SUNAT');
    v_id integer;
    v_accion text;
BEGIN
    IF v_nro IS NOT NULL AND sp_texto(NEW.cliente_nombre, 200) IS NOT NULL THEN
        v_ruc := length(v_nro) = 11;
        BEGIN
            CALL sp_cliente_registrar(
                sp_tipo_por_longitud(v_nro), v_nro,
                CASE WHEN NOT v_ruc THEN coalesce(NEW.cliente_nombres, NEW.cliente_nombre) END,
                CASE WHEN NOT v_ruc THEN NEW.cliente_apellidos END,
                CASE WHEN v_ruc THEN NEW.cliente_nombre END,
                NULL, NULL, NEW.cliente_direccion,
                'caja', 'Venta en caja', v_oficial,
                v_id, v_accion
            );
        EXCEPTION WHEN OTHERS THEN
            RAISE WARNING 'Maestro de clientes: no se registró el comprador de la venta %: %', NEW.id, SQLERRM;
        END;
    END IF;
    RETURN NEW;
END
$$;

CREATE TRIGGER trg_venta_maestro
AFTER INSERT OR UPDATE OF cliente_documento, cliente_nombre, cliente_nombres, cliente_apellidos, cliente_direccion ON venta
FOR EACH ROW EXECUTE FUNCTION tg_venta_maestro();


-- =====================================================================================
-- 6. Gestor documental de comprobantes (PDF, XML y CDR de la SUNAT)
-- =====================================================================================

-- sp_archivo_registrar (PROCEDURE): registra (o actualiza) un archivo guardado en
-- comprobantes/<tipo>/<AAAA>/<MM>/<DD>/<serie-numero>/.
-- La ruta es única: volver a guardar el mismo comprobante actualiza su huella y su copia en la nube.
CREATE PROCEDURE sp_archivo_registrar(p_datos jsonb, INOUT p_id integer DEFAULT NULL)
LANGUAGE plpgsql
AS $$
DECLARE
    v_ruta text := sp_texto(p_datos->>'ruta', 300);
BEGIN
    IF v_ruta IS NULL OR v_ruta LIKE '%..%' OR left(v_ruta, 1) = '/' THEN
        PERFORM sp_error('ruta_invalida', 'La ruta del archivo no es válida.', 400);
    END IF;
    IF coalesce(p_datos->>'sha256', '') !~ '^[0-9a-f]{64}$' THEN
        PERFORM sp_error('huella_invalida', 'La huella SHA-256 del archivo no es válida.', 400);
    END IF;
    INSERT INTO comprobante_archivo (
        ruta, tipo, formato, serie, numero, fecha_emision, cliente_documento, cliente_nombre,
        origen, origen_codigo, bytes, sha256, en_nube, fecha_guardado
    )
    VALUES (
        v_ruta, p_datos->>'tipo', p_datos->>'formato', sp_texto(p_datos->>'serie', 10),
        sp_texto(p_datos->>'numero', 20), (p_datos->>'fecha_emision')::date,
        sp_texto(p_datos->>'cliente_documento', 15), sp_texto(p_datos->>'cliente_nombre', 200),
        sp_texto(p_datos->>'origen', 20), sp_texto(p_datos->>'origen_codigo', 20),
        coalesce((p_datos->>'bytes')::integer, 0), p_datos->>'sha256',
        coalesce((p_datos->>'en_nube')::boolean, false), now()
    )
    ON CONFLICT (ruta) DO UPDATE SET
        bytes = EXCLUDED.bytes,
        sha256 = EXCLUDED.sha256,
        en_nube = EXCLUDED.en_nube OR comprobante_archivo.en_nube AND comprobante_archivo.sha256 = EXCLUDED.sha256,
        cliente_documento = coalesce(EXCLUDED.cliente_documento, comprobante_archivo.cliente_documento),
        cliente_nombre = coalesce(EXCLUDED.cliente_nombre, comprobante_archivo.cliente_nombre),
        fecha_guardado = now()
    RETURNING id INTO p_id;
END
$$;

CREATE FUNCTION sp_archivo_obtener(p_ruta text)
RETURNS SETOF comprobante_archivo
LANGUAGE sql STABLE
AS $$
    SELECT id, ruta, tipo, formato, serie, numero, fecha_emision, cliente_documento, cliente_nombre,
           origen, origen_codigo, bytes, sha256, en_nube, fecha_guardado
    FROM comprobante_archivo
    WHERE ruta = p_ruta
$$;

CREATE FUNCTION sp_archivo_por_id(p_id integer)
RETURNS SETOF comprobante_archivo
LANGUAGE sql STABLE
AS $$
    SELECT id, ruta, tipo, formato, serie, numero, fecha_emision, cliente_documento, cliente_nombre,
           origen, origen_codigo, bytes, sha256, en_nube, fecha_guardado
    FROM comprobante_archivo
    WHERE id = p_id
$$;

-- Respaldo local: índice de archivos por páginas (id creciente) para que el agente de la PC
-- descargue lo que le falte, con la ruta (tipo/año/mes/día) y la huella para verificarlo.
CREATE FUNCTION sp_respaldo_archivos(p_desde_id integer, p_limite integer)
RETURNS TABLE (archivo jsonb)
LANGUAGE sql STABLE
AS $$
    SELECT jsonb_build_object('id', a.id, 'ruta', a.ruta, 'formato', a.formato, 'bytes', a.bytes,
                              'sha256', a.sha256, 'tipo', a.tipo, 'fecha_emision', a.fecha_emision,
                              'en_nube', a.en_nube)
    FROM comprobante_archivo a
    WHERE a.id > coalesce(p_desde_id, 0)
    ORDER BY a.id
    LIMIT least(greatest(coalesce(p_limite, 500), 1), 1000)
$$;

-- sp_respaldo_latido (PROCEDURE): latido del agente: cuántos archivos tiene la copia local de cada PC y cuándo se sincronizó.
CREATE PROCEDURE sp_respaldo_latido(p_datos jsonb)
LANGUAGE plpgsql
AS $$
DECLARE
    v_equipo text := sp_texto(p_datos->>'equipo', 80);
BEGIN
    IF v_equipo IS NULL THEN
        PERFORM sp_error('equipo_requerido', 'Indique el nombre del equipo.', 400);
    END IF;
    INSERT INTO respaldo_equipo (equipo, carpeta, archivos, bytes, descargados, pendientes, errores, ultimo_contacto)
    VALUES (
        v_equipo, sp_texto(p_datos->>'carpeta', 200),
        greatest(coalesce((p_datos->>'archivos')::integer, 0), 0), greatest(coalesce((p_datos->>'bytes')::bigint, 0), 0),
        greatest(coalesce((p_datos->>'descargados')::integer, 0), 0), greatest(coalesce((p_datos->>'pendientes')::integer, 0), 0),
        greatest(coalesce((p_datos->>'errores')::integer, 0), 0), now()
    )
    ON CONFLICT (equipo) DO UPDATE SET
        carpeta = EXCLUDED.carpeta, archivos = EXCLUDED.archivos, bytes = EXCLUDED.bytes,
        descargados = EXCLUDED.descargados, pendientes = EXCLUDED.pendientes,
        errores = EXCLUDED.errores, ultimo_contacto = now();
END
$$;

CREATE FUNCTION sp_respaldo_equipos()
RETURNS TABLE (equipo jsonb)
LANGUAGE sql STABLE
AS $$
    SELECT to_jsonb(r) || jsonb_build_object('total_indice', (SELECT count(a.id) FROM comprobante_archivo a))
    FROM respaldo_equipo r
    ORDER BY r.ultimo_contacto DESC
$$;

-- Árbol de carpetas: cuántos comprobantes y archivos hay por año, mes, día y tipo.
CREATE FUNCTION sp_comprobantes_arbol()
RETURNS TABLE (anio integer, mes integer, dia integer, tipo text, comprobantes integer, archivos integer,
               bytes bigint, en_nube integer)
LANGUAGE sql STABLE
AS $$
    SELECT extract(year FROM fecha_emision)::integer, extract(month FROM fecha_emision)::integer,
           extract(day FROM fecha_emision)::integer, tipo::text,
           count(DISTINCT coalesce(serie || '-' || numero, ruta))::integer, count(a.id)::integer,
           coalesce(sum(a.bytes), 0)::bigint, count(a.id) FILTER (WHERE a.en_nube)::integer
    FROM comprobante_archivo a
    GROUP BY 1, 2, 3, 4
    ORDER BY 1 DESC, 2 DESC, 3 DESC, 4
$$;

-- Archivos de un rango de fechas, con filtro por tipo y por cliente (documento o nombre) o número.
CREATE FUNCTION sp_comprobantes_listar(p_desde date, p_hasta date, p_tipo text, p_texto text)
RETURNS SETOF comprobante_archivo
LANGUAGE sql STABLE
AS $$
    SELECT id, ruta, tipo, formato, serie, numero, fecha_emision, cliente_documento, cliente_nombre,
           origen, origen_codigo, bytes, sha256, en_nube, fecha_guardado
    FROM comprobante_archivo
    WHERE (p_desde IS NULL OR fecha_emision >= p_desde)
      AND (p_hasta IS NULL OR fecha_emision <= p_hasta)
      AND (sp_texto(p_tipo, 15) IS NULL OR tipo = p_tipo)
      AND (sp_texto(p_texto, 80) IS NULL
           OR cliente_documento ILIKE sp_like(p_texto)
           OR cliente_nombre ILIKE sp_like(p_texto)
           OR (serie || '-' || numero) ILIKE sp_like(p_texto)
           OR origen_codigo ILIKE sp_like(p_texto))
    ORDER BY fecha_emision DESC, serie, numero, formato
    LIMIT 600
$$;

-- Marca un archivo como copiado a la nube (sincronización posterior).
CREATE PROCEDURE sp_archivo_nube(p_ruta text)
LANGUAGE sql
AS $$
    UPDATE comprobante_archivo SET en_nube = true WHERE ruta = p_ruta
$$;

-- Quita del índice un archivo que no correspondía a su comprobante.
CREATE PROCEDURE sp_archivo_borrar(p_ruta text)
LANGUAGE sql
AS $$
    DELETE FROM comprobante_archivo WHERE ruta = p_ruta
$$;


-- =====================================================================================
-- 7. Seguridad de Supabase
-- =====================================================================================

-- Supabase publica las tablas de "public" en su API REST. Con RLS activo y sin políticas
-- esa API no puede leer ni escribir nada; el backend se conecta como dueño y no le afecta.
DO $$
DECLARE
    t record;
BEGIN
    FOR t IN SELECT tablename FROM pg_tables WHERE schemaname = 'public' AND NOT rowsecurity LOOP
        EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', t.tablename);
    END LOOP;
END
$$;

-- Clientes que ya existían antes del maestro (idempotente).
CALL sp_maestro_sincronizar();
