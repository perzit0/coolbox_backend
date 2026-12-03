-- =====================================================================================
-- COOLBOX - Objetos de base de datos (PostgreSQL / Supabase)              versión v7.0
--
-- Requerimiento del profesor: la lógica de datos vive en la base de datos y el backend
-- (Python/Flask) solo "llama". Toda lectura y escritura de negocio pasa por un objeto de
-- este archivo; el backend indica el nombre del objeto (lista blanca en
-- app/services/procedimientos.py) y sus parámetros enlazados (sin riesgo de SQL injection).
--
-- Qué tipo de objeto se usa para cada cosa:
--   PROCEDURE (procedimiento almacenado) -> todo lo que ESCRIBE: insertar, actualizar,
--             abrir y cerrar caja, registrar una venta... Se ejecuta con CALL y entrega sus
--             resultados en parámetros INOUT (por ejemplo, el id que se creó o la entidad
--             completa en JSON).
--   FUNCTION  -> CONSULTAS que devuelven datos (listados, búsquedas, reportes) y utilidades
--             pequeñas (limpiar un documento, calcular un descuento). En PostgreSQL un
--             procedimiento no puede devolver filas: por eso las consultas son funciones.
--   TRIGGER   -> reglas automáticas al insertar o modificar una tabla (códigos correlativos,
--             normalización del maestro, alimentación automática del maestro de clientes).
--
-- Buenas prácticas que se siguen en todo el archivo:
--   * Nunca "SELECT asterisco": se nombran las columnas que se necesitan.
--   * Para contar se usa count(1) o count(columna), nunca count con asterisco.
--   * Las cargas masivas se hacen por conjuntos (INSERT ... SELECT, MERGE, UPDATE ... FROM,
--     tabla temporal ON COMMIT DROP), no fila por fila con bucles.
--   * Una entidad completa (un producto, una venta, un carrito) viaja en UN parámetro jsonb.
--   * Los errores de negocio se lanzan con sp_error(código, texto, estado HTTP): el backend
--     los convierte en la respuesta JSON {"error", "detail"} con ese estado.
--   * La hora del servidor se toma de sp_ahora() (las pruebas automáticas pueden fijarla).
--
-- Módulos:
--    1. Utilidades (documento de identidad, textos, fechas, números y errores)
--    2. Seguridad: usuarios, roles, permisos, sesión e inicio de sesión
--    3. Catálogo: familias, marcas, productos con SKU y movimientos de stock
--    4. Promociones (motor de precios de la caja y de la tienda online)
--    5. Autorizaciones con PIN de supervisor
--    6. Caja: apertura, retiros, arqueo ciego y cierre
--    7. Ventas en caja: registro, anulación, historial y devoluciones con nota de crédito
--    8. Comprobantes electrónicos (datos para la API de facturación y su resultado)
--    9. Tienda online: catálogo público, carrito, cuentas de clientes y pedidos
--   10. Pedidos online (personal de la sede) y su devolución
--   11. Reportes
--   12. Maestro de clientes
--   13. Integración de clientes con el grupo pareado (lote, tabla stage, MERGE, traza)
--   14. Gestor documental de comprobantes (índice de PDF, XML y CDR con huella SHA-256)
--   15. Triggers
--   16. Datos mínimos de arranque (permisos, roles y administrador inicial)
--   17. Seguridad de Supabase (RLS y permisos de ejecución)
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
-- 1. Utilidades
--    Funciones pequeñas que usan todos los módulos. Las IMMUTABLE dan siempre la misma
--    salida con la misma entrada; las STABLE pueden leer tablas o la hora.
-- =====================================================================================

-- ----- Documento de identidad (catálogo 06 de SUNAT) -----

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

-- ----- Textos -----

-- Texto recortado y con los espacios internos repetidos reducidos a uno; NULL si queda vacío.
CREATE FUNCTION sp_texto(p_valor text, p_largo integer)
RETURNS text
LANGUAGE sql IMMUTABLE
AS $$
    SELECT nullif(left(btrim(regexp_replace(coalesce(p_valor, ''), '\s+', ' ', 'g')), p_largo), '')
$$;

-- Texto sin espacios al inicio ni al final (los internos se respetan) y cortado al largo
-- de la columna; NULL si queda vacío.
CREATE FUNCTION sp_limpio(p_valor text, p_largo integer DEFAULT NULL)
RETURNS text
LANGUAGE sql IMMUTABLE
AS $$
    SELECT nullif(left(btrim(coalesce(p_valor, ''), E' \t\n\r\f\v'), coalesce(p_largo, 100000)), '')
$$;

-- Patrón '%texto%' para ILIKE con los comodines (% y _) escapados: buscar "50%" no trae todo.
CREATE FUNCTION sp_like(p_valor text, p_largo integer DEFAULT 80)
RETURNS text
LANGUAGE sql IMMUTABLE
AS $$
    SELECT '%' || replace(replace(replace(coalesce(sp_limpio(p_valor, p_largo), ''), '\', '\\'), '%', '\%'), '_', '\_') || '%'
$$;

-- ----- Fechas -----

-- Hora actual del servidor. Las pruebas automáticas pueden fijarla con
-- set_config('coolbox.ahora', ...); en producción nadie la fija y es now().
CREATE FUNCTION sp_ahora()
RETURNS timestamptz
LANGUAGE sql STABLE
AS $$
    SELECT coalesce(nullif(current_setting('coolbox.ahora', true), '')::timestamptz, now())
$$;

-- Fecha y hora en formato ISO-8601 en UTC, igual que datetime.isoformat() de Python
-- (2026-11-23T15:00:00+00:00, con microsegundos solo si los hay).
CREATE FUNCTION sp_iso(p timestamptz)
RETURNS text
LANGUAGE sql STABLE
AS $$
    SELECT to_char(p AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS')
           || CASE WHEN extract(microseconds FROM p)::bigint % 1000000 <> 0
                   THEN to_char(p AT TIME ZONE 'UTC', '.US') ELSE '' END
           || '+00:00'
$$;

-- Fecha del calendario del negocio (Lima, UTC-5) de una fecha y hora guardada en UTC.
CREATE FUNCTION sp_fecha_local(p timestamptz, p_zona integer)
RETURNS date
LANGUAGE sql IMMUTABLE
AS $$
    SELECT ((p AT TIME ZONE 'UTC') + make_interval(hours => coalesce(p_zona, -5)))::date
$$;

-- Medianoche (hora del negocio) de una fecha, expresada en UTC.
CREATE FUNCTION sp_inicio_dia(p_dia date, p_zona integer)
RETURNS timestamptz
LANGUAGE sql IMMUTABLE
AS $$
    SELECT (p_dia::timestamp - make_interval(hours => coalesce(p_zona, -5))) AT TIME ZONE 'UTC'
$$;

-- Fecha AAAA-MM-DD escrita por el usuario; NULL si no tiene ese formato o no existe.
CREATE FUNCTION sp_fecha_texto(p_texto text)
RETURNS date
LANGUAGE plpgsql IMMUTABLE
AS $$
BEGIN
    IF coalesce(p_texto, '') !~ '^\d{4}-\d{1,2}-\d{1,2}$' THEN
        RETURN NULL;
    END IF;
    RETURN p_texto::date;
EXCEPTION WHEN OTHERS THEN
    RETURN NULL;
END
$$;

-- ----- Errores -----

-- Lanza un error de negocio que el backend convierte en respuesta HTTP:
-- MESSAGE = código del error, DETAIL = texto para el usuario, HINT = estado HTTP
-- (o {"http": 409, "extra": {...}} cuando la respuesta lleva datos adicionales).
CREATE FUNCTION sp_error(p_codigo text, p_texto text, p_http integer DEFAULT 409, p_extra jsonb DEFAULT NULL)
RETURNS void
LANGUAGE plpgsql
AS $$
BEGIN
    RAISE EXCEPTION USING ERRCODE = 'P0001', MESSAGE = p_codigo, DETAIL = p_texto,
        HINT = CASE WHEN p_extra IS NULL THEN p_http::text
                    ELSE jsonb_build_object('http', p_http, 'extra', p_extra)::text END;
END
$$;

-- Error "diferido": algunos procedimientos deben GUARDAR algo y además responder con
-- error (por ejemplo, un intento fallido de inicio de sesión). No pueden lanzar la
-- excepción porque se desharía lo guardado: devuelven este JSON en un parámetro INOUT y
-- el backend confirma la transacción y luego responde con el error.
CREATE FUNCTION sp_error_json(p_codigo text, p_texto text, p_http integer)
RETURNS jsonb
LANGUAGE sql IMMUTABLE
AS $$
    SELECT jsonb_build_object('codigo', p_codigo, 'texto', p_texto, 'http', p_http)
$$;

-- Rango [inicio, fin) en UTC para filtros "desde" / "hasta" (AAAA-MM-DD, días del negocio).
CREATE FUNCTION sp_rango(p_desde text, p_hasta text, p_zona integer,
                         OUT inicio timestamptz, OUT fin timestamptz)
LANGUAGE plpgsql STABLE
AS $$
DECLARE
    v_desde date;
    v_hasta date;
BEGIN
    IF coalesce(p_desde, '') <> '' THEN
        v_desde := sp_fecha_texto(p_desde);
        IF v_desde IS NULL THEN
            PERFORM sp_error('fecha_invalida', 'La fecha ''desde'' debe tener formato AAAA-MM-DD.', 400);
        END IF;
        inicio := sp_inicio_dia(v_desde, p_zona);
    END IF;
    IF coalesce(p_hasta, '') <> '' THEN
        v_hasta := sp_fecha_texto(p_hasta);
        IF v_hasta IS NULL THEN
            PERFORM sp_error('fecha_invalida', 'La fecha ''hasta'' debe tener formato AAAA-MM-DD.', 400);
        END IF;
        fin := sp_inicio_dia(v_hasta + 1, p_zona);
    END IF;
    IF inicio IS NOT NULL AND fin IS NOT NULL AND inicio >= fin THEN
        PERFORM sp_error('rango_invalido', 'La fecha ''desde'' debe ser anterior o igual a ''hasta''.', 400);
    END IF;
END
$$;

-- ----- Valores que llegan en JSON (mismas reglas que int(), float() y Decimal() de Python) -----

-- Entero: número (se trunca), texto con dígitos o booleano. NULL si no es un entero.
CREATE FUNCTION sp_json_entero(p jsonb)
RETURNS bigint
LANGUAGE plpgsql IMMUTABLE
AS $$
BEGIN
    CASE jsonb_typeof(p)
        WHEN 'number' THEN RETURN trunc((p #>> '{}')::numeric);
        WHEN 'string' THEN
            IF btrim(p #>> '{}', E' \t\n\r') ~ '^[+-]?[0-9]+$' THEN
                RETURN btrim(p #>> '{}', E' \t\n\r')::numeric;
            END IF;
            RETURN NULL;
        WHEN 'boolean' THEN RETURN CASE WHEN (p #>> '{}')::boolean THEN 1 ELSE 0 END;
        ELSE RETURN NULL;
    END CASE;
EXCEPTION WHEN OTHERS THEN
    RETURN NULL;
END
$$;

-- Número decimal: número JSON o texto numérico ("12.5", " 7 ", "1e3"). NULL si no lo es.
-- p_bool: true si un booleano cuenta como 1/0 (como float() de Python).
CREATE FUNCTION sp_json_numero(p jsonb, p_bool boolean DEFAULT false)
RETURNS numeric
LANGUAGE plpgsql IMMUTABLE
AS $$
BEGIN
    CASE jsonb_typeof(p)
        WHEN 'number' THEN RETURN (p #>> '{}')::numeric;
        WHEN 'string' THEN
            IF btrim(p #>> '{}', E' \t\n\r') ~ '^[+-]?([0-9]+\.?[0-9]*|\.[0-9]+)([eE][+-]?[0-9]+)?$' THEN
                RETURN btrim(p #>> '{}', E' \t\n\r')::numeric;
            END IF;
            RETURN NULL;
        WHEN 'boolean' THEN
            RETURN CASE WHEN NOT p_bool THEN NULL WHEN (p #>> '{}')::boolean THEN 1 ELSE 0 END;
        ELSE RETURN NULL;
    END CASE;
EXCEPTION WHEN OTHERS THEN
    RETURN NULL;
END
$$;

-- Verdadero o falso según JSON: null, false, 0, "" y listas u objetos vacíos son falsos.
CREATE FUNCTION sp_json_verdad(p jsonb)
RETURNS boolean
LANGUAGE sql IMMUTABLE
AS $$
    SELECT CASE jsonb_typeof(p)
        WHEN 'boolean' THEN (p #>> '{}')::boolean
        WHEN 'number' THEN (p #>> '{}')::numeric <> 0
        WHEN 'string' THEN (p #>> '{}') <> ''
        WHEN 'array' THEN jsonb_array_length(p) > 0
        WHEN 'object' THEN p <> '{}'::jsonb
        ELSE false
    END
$$;

-- Texto de un valor JSON tal como lo mostraría Python en un mensaje (12, 12.5, abc, None).
CREATE FUNCTION sp_json_txt(p jsonb)
RETURNS text
LANGUAGE sql IMMUTABLE
AS $$
    SELECT CASE WHEN p IS NULL OR jsonb_typeof(p) = 'null' THEN 'None' ELSE p #>> '{}' END
$$;

-- Un importe como lo escribe Python al convertir un float a texto (1500.0, 12.5).
CREATE FUNCTION sp_float_txt(p numeric)
RETURNS text
LANGUAGE sql IMMUTABLE
AS $$
    SELECT CASE WHEN p = trunc(p) THEN trunc(p)::bigint::text || '.0' ELSE (p::float8)::text END
$$;

-- Número sin ceros decimales sobrantes (20.00 -> 20, 12.50 -> 12.5) para las etiquetas.
CREATE FUNCTION sp_num_corto(p numeric)
RETURNS text
LANGUAGE sql IMMUTABLE
AS $$
    SELECT CASE WHEN p IS NULL THEN '' ELSE (p::float8)::text END
$$;

-- Clave de configuración del negocio (ZONA_HORARIA_HORAS, IGV_RATE...). El backend las lee
-- del entorno y las envía en un jsonb p_cfg: así no hay valores fijos en el código.
CREATE FUNCTION sp_cfg_num(p_cfg jsonb, p_clave text, p_defecto numeric)
RETURNS numeric
LANGUAGE sql IMMUTABLE
AS $$
    SELECT coalesce((p_cfg ->> p_clave)::numeric, p_defecto)
$$;

CREATE FUNCTION sp_zona(p_cfg jsonb)
RETURNS integer
LANGUAGE sql IMMUTABLE
AS $$
    SELECT coalesce((p_cfg ->> 'zona')::integer, -5)
$$;


-- =====================================================================================
-- 2. Seguridad: usuarios, roles, permisos, sesión e inicio de sesión
--
--    Lo que se queda en Python (no se puede hacer en la base de datos): el hash de las
--    contraseñas y del PIN (werkzeug), la firma del token JWT y la generación de claves
--    aleatorias. La base de datos guarda el hash, cuenta los intentos, bloquea la cuenta,
--    valida roles y permisos en CADA petición y arma el JSON del usuario.
-- =====================================================================================

-- Nombre completo del personal: "Nombres ApellidoPaterno ApellidoMaterno".
CREATE FUNCTION sp_nombre_usuario(p_id integer)
RETURNS text
LANGUAGE sql STABLE
AS $$
    SELECT btrim(u.nombres || ' ' || u.apellido_paterno || ' ' || u.apellido_materno)
    FROM usuario u WHERE u.id = p_id
$$;

-- Huella corta de la contraseña ("sv" del token): si la contraseña cambia, los tokens
-- emitidos antes dejan de valer (sesiones revocadas).
CREATE FUNCTION sp_huella(p_id integer, p_hash text)
RETURNS text
LANGUAGE sql IMMUTABLE
AS $$
    SELECT left(encode(sha256(convert_to(p_id::text || ':' || p_hash, 'UTF8')), 'hex'), 16)
$$;

-- ¿El rol tiene el permiso?
CREATE FUNCTION sp_rol_tiene(p_rol_id integer, p_permiso text)
RETURNS boolean
LANGUAGE sql STABLE
AS $$
    SELECT EXISTS (
        SELECT 1 FROM rol_permiso rp JOIN permiso p ON p.id = rp.permiso_id
        WHERE rp.rol_id = p_rol_id AND p.codigo = p_permiso
    )
$$;

-- ¿Alguno de los roles del usuario tiene el permiso? (p. ej. caja.autorizar = puede dar su PIN)
CREATE FUNCTION sp_usuario_tiene(p_usuario_id integer, p_permiso text)
RETURNS boolean
LANGUAGE sql STABLE
AS $$
    SELECT EXISTS (
        SELECT 1 FROM usuario_rol ur
        JOIN rol_permiso rp ON rp.rol_id = ur.rol_id
        JOIN permiso p ON p.id = rp.permiso_id
        WHERE ur.usuario_id = p_usuario_id AND p.codigo = p_permiso
    )
$$;

-- Un rol en JSON, con sus permisos ordenados.
CREATE FUNCTION sp_rol_json(r rol, p_permisos boolean DEFAULT true)
RETURNS jsonb
LANGUAGE sql STABLE
AS $$
    SELECT jsonb_build_object(
               'id', r.id, 'codigo', r.codigo, 'nombre', r.nombre,
               'descripcion', r.descripcion, 'es_admin', r.es_admin
           )
           || CASE WHEN p_permisos THEN jsonb_build_object('permisos', coalesce((
                  SELECT jsonb_agg(p.codigo ORDER BY p.codigo COLLATE "C")
                  FROM rol_permiso rp JOIN permiso p ON p.id = rp.permiso_id
                  WHERE rp.rol_id = r.id), '[]'::jsonb))
              ELSE '{}'::jsonb END
$$;

-- Un usuario en JSON (lo que muestra el frontend), con sus roles y permisos.
CREATE FUNCTION sp_usuario_json(u usuario, p_roles boolean DEFAULT true)
RETURNS jsonb
LANGUAGE sql STABLE
AS $$
    SELECT jsonb_build_object(
               'id', u.id,
               'dni', u.dni,
               'nombres', u.nombres,
               'apellido_paterno', u.apellido_paterno,
               'apellido_materno', u.apellido_materno,
               'nombre_completo', btrim(u.nombres || ' ' || u.apellido_paterno || ' ' || u.apellido_materno),
               'email', u.email,
               'telefono', u.telefono,
               'direccion', u.direccion,
               'estado', u.estado,
               'fecha_ingreso', u.fecha_ingreso,
               'es_administrador', EXISTS (SELECT 1 FROM usuario_rol ur JOIN rol r ON r.id = ur.rol_id
                                           WHERE ur.usuario_id = u.id AND r.es_admin),
               'debe_cambiar_password', coalesce(u.debe_cambiar_password, false),
               'ultimo_acceso', sp_iso(u.ultimo_acceso),
               'puede_autorizar', sp_usuario_tiene(u.id, 'caja.autorizar'),
               'tiene_pin', coalesce(u.pin_hash, '') <> ''
           )
           || CASE WHEN p_roles THEN jsonb_build_object('roles', coalesce((
                  SELECT jsonb_agg(sp_rol_json(r) ORDER BY r.id)
                  FROM usuario_rol ur JOIN rol r ON r.id = ur.rol_id
                  WHERE ur.usuario_id = u.id), '[]'::jsonb))
              ELSE '{}'::jsonb END
$$;

CREATE FUNCTION sp_usuario_json_id(p_id integer)
RETURNS jsonb
LANGUAGE sql STABLE
AS $$
    SELECT sp_usuario_json(u) FROM usuario u WHERE u.id = p_id
$$;

-- -------------------------------------------------------------------------------------
-- sp_sesion (FUNCTION): valida la sesión de CADA petición del personal.
--   Lee de la base de datos (no del token) el usuario, su estado, sus roles y los
--   permisos del rol activo. Errores en el mismo orden de siempre:
--     rol_no_seleccionado -> token_de_cliente -> sesion_revocada -> rol_no_asignado
--     -> cambio_password_requerido -> permiso_insuficiente
--   p_usuario_id NULL = el token es de un cliente de la tienda online.
-- -------------------------------------------------------------------------------------
CREATE FUNCTION sp_sesion(
    p_usuario_id integer, p_sv text, p_rol_id integer, p_permiso text,
    p_exigir_activo boolean DEFAULT false, p_exigir_rol boolean DEFAULT false
)
RETURNS TABLE (usuario jsonb, rol jsonb, permisos jsonb, huella text)
LANGUAGE plpgsql STABLE
AS $$
DECLARE
    v_rol record;
    v_u record;
    v_asignado boolean := false;
BEGIN
    -- Sin filas, el SELECT ... INTO deja los campos en NULL.
    SELECT r.id, r.nombre INTO v_rol FROM rol r WHERE r.id = p_rol_id;
    IF p_permiso IS NOT NULL AND v_rol.id IS NULL THEN
        PERFORM sp_error('rol_no_seleccionado', 'Debe seleccionar un rol para operar.', 403);
    END IF;
    IF p_usuario_id IS NULL THEN
        PERFORM sp_error('token_de_cliente', 'Esta sesión es de la tienda online, no del sistema de caja.', 403);
    END IF;

    SELECT u.id, u.estado, u.password_hash, u.debe_cambiar_password
    INTO v_u FROM usuario u WHERE u.id = p_usuario_id;

    IF v_u.id IS NOT NULL AND p_sv IS DISTINCT FROM sp_huella(v_u.id, v_u.password_hash) THEN
        PERFORM sp_error('sesion_revocada', 'Tu contraseña cambió. Vuelve a iniciar sesión.', 401);
    END IF;
    IF v_rol.id IS NOT NULL AND v_u.id IS NOT NULL THEN
        v_asignado := EXISTS (SELECT 1 FROM usuario_rol ur WHERE ur.usuario_id = v_u.id AND ur.rol_id = v_rol.id);
    END IF;

    IF p_permiso IS NOT NULL THEN
        IF v_u.id IS NULL OR v_u.estado <> 'activo' OR NOT v_asignado THEN
            PERFORM sp_error('rol_no_asignado', 'El rol activo ya no está asignado a este usuario.', 403);
        END IF;
        IF v_u.debe_cambiar_password THEN
            PERFORM sp_error('cambio_password_requerido', 'Debe cambiar su contraseña temporal antes de continuar.', 403);
        END IF;
        IF NOT sp_rol_tiene(v_rol.id, p_permiso) THEN
            PERFORM sp_error('permiso_insuficiente',
                'El rol activo (' || v_rol.nombre || ') no tiene el permiso ''' || p_permiso || '''.', 403);
        END IF;
    ELSE
        IF v_u.id IS NULL THEN
            PERFORM sp_error('usuario_no_encontrado', 'El usuario de la sesión ya no existe.', 401);
        END IF;
        IF p_exigir_activo AND v_u.estado <> 'activo' THEN
            PERFORM sp_error('usuario_inactivo', 'El usuario está desactivado. Contacte al administrador.', 403);
        END IF;
        IF p_exigir_rol AND NOT v_asignado THEN
            PERFORM sp_error('rol_no_asignado', 'El rol seleccionado no está asignado al usuario.', 403);
        END IF;
    END IF;

    usuario := sp_usuario_json_id(v_u.id);
    IF v_asignado THEN
        SELECT sp_rol_json(r) INTO rol FROM rol r WHERE r.id = v_rol.id;
        permisos := rol -> 'permisos';
    ELSE
        permisos := '[]'::jsonb;
    END IF;
    huella := sp_huella(v_u.id, v_u.password_hash);
    RETURN NEXT;
END
$$;

-- ----- Inicio de sesión -----

-- Datos para verificar la contraseña. Solo los usa el backend (el hash nunca sale al frontend).
CREATE FUNCTION sp_login_datos(p_email text)
RETURNS TABLE (id integer, password_hash text)
LANGUAGE sql STABLE
AS $$
    SELECT u.id, u.password_hash::text FROM usuario u WHERE u.email = lower(btrim(p_email))
$$;

-- Contraseña, DNI y si puede autorizar con PIN (cambio de contraseña y de PIN).
CREATE FUNCTION sp_usuario_credenciales(p_id integer, p_exigir_autorizar boolean)
RETURNS TABLE (password_hash text, dni text, puede_autorizar boolean)
LANGUAGE plpgsql STABLE
AS $$
BEGIN
    IF p_exigir_autorizar AND NOT sp_usuario_tiene(p_id, 'caja.autorizar') THEN
        PERFORM sp_error('permiso_insuficiente',
            'Solo los supervisores y administradores tienen PIN de autorización.', 403);
    END IF;
    RETURN QUERY
    SELECT u.password_hash::text, u.dni::text, sp_usuario_tiene(u.id, 'caja.autorizar')
    FROM usuario u WHERE u.id = p_id;
END
$$;

-- -------------------------------------------------------------------------------------
-- sp_login_registrar (PROCEDURE): registra el resultado del intento de ingreso.
--   p_password_ok lo calcula el backend (hash werkzeug). Aquí se aplican las reglas:
--   cuenta desactivada, bloqueo temporal, conteo de intentos fallidos (LOGIN_MAX_INTENTOS)
--   y bloqueo por LOGIN_MINUTOS_BLOQUEO. Un intento fallido se GUARDA y además es un
--   error: por eso el error sale en p_error (error diferido) en lugar de una excepción.
--   Salidas: p_usuario (JSON), p_rol (si tiene un solo rol, queda activo), p_huella.
-- -------------------------------------------------------------------------------------
CREATE PROCEDURE sp_login_registrar(
    p_usuario_id integer, p_password_ok boolean, p_cfg jsonb,
    INOUT p_error jsonb DEFAULT NULL,
    INOUT p_usuario jsonb DEFAULT NULL,
    INOUT p_rol jsonb DEFAULT NULL,
    INOUT p_huella text DEFAULT NULL
)
LANGUAGE plpgsql
AS $$
DECLARE
    v record;
    v_max integer := sp_cfg_num(p_cfg, 'login_max_intentos', 5);
    v_min integer := sp_cfg_num(p_cfg, 'login_minutos_bloqueo', 10);
    v_intentos integer;
    v_roles integer;
    c_credenciales CONSTANT jsonb := sp_error_json('credenciales_invalidas', 'Correo o contraseña incorrectos.', 401);
BEGIN
    p_error := NULL; p_usuario := NULL; p_rol := NULL; p_huella := NULL;
    -- La fila se bloquea: dos intentos simultáneos no se cuentan como uno.
    SELECT u.id, u.estado, u.bloqueado_hasta, u.intentos_fallidos, u.password_hash
    INTO v FROM usuario u WHERE u.id = p_usuario_id FOR UPDATE;

    -- Cuenta desactivada: no suma intentos y solo se informa si la clave es correcta.
    IF v.estado <> 'activo' THEN
        p_error := CASE WHEN p_password_ok
                        THEN sp_error_json('usuario_inactivo', 'El usuario está desactivado. Contacte al administrador.', 403)
                        ELSE c_credenciales END;
        RETURN;
    END IF;

    -- Bloqueada: no se cuentan más intentos; una clave errada recibe la respuesta genérica.
    IF v.bloqueado_hasta IS NOT NULL AND v.bloqueado_hasta > sp_ahora() THEN
        p_error := CASE WHEN p_password_ok
                        THEN sp_error_json('cuenta_bloqueada',
                             'Cuenta bloqueada temporalmente por intentos fallidos. Intente nuevamente en '
                             || greatest(1, floor(extract(epoch FROM v.bloqueado_hasta - sp_ahora()) / 60)::integer + 1)
                             || ' min.', 423)
                        ELSE c_credenciales END;
        RETURN;
    END IF;

    IF NOT p_password_ok THEN
        v_intentos := coalesce(v.intentos_fallidos, 0) + 1;
        IF v_max - v_intentos <= 0 THEN
            UPDATE usuario SET bloqueado_hasta = sp_ahora() + make_interval(mins => v_min), intentos_fallidos = 0
            WHERE id = v.id;
            p_error := sp_error_json('cuenta_bloqueada',
                'Demasiados intentos fallidos. La cuenta se bloqueó por ' || v_min || ' minutos.', 423);
        ELSE
            UPDATE usuario SET intentos_fallidos = v_intentos WHERE id = v.id;
            p_error := c_credenciales;  -- mismo mensaje que un correo inexistente
        END IF;
        RETURN;
    END IF;

    SELECT count(ur.rol_id) INTO v_roles FROM usuario_rol ur WHERE ur.usuario_id = v.id;
    IF v_roles = 0 THEN
        p_error := sp_error_json('sin_roles', 'Este usuario aún no tiene roles asignados. Contacte al administrador.', 403);
        RETURN;
    END IF;

    UPDATE usuario SET intentos_fallidos = 0, bloqueado_hasta = NULL, ultimo_acceso = sp_ahora() WHERE id = v.id;
    p_usuario := sp_usuario_json_id(v.id);
    IF v_roles = 1 THEN  -- un solo rol: queda activo de inmediato
        SELECT sp_rol_json(r) INTO p_rol FROM usuario_rol ur JOIN rol r ON r.id = ur.rol_id WHERE ur.usuario_id = v.id;
    END IF;
    p_huella := sp_huella(v.id, v.password_hash);
END
$$;

-- sp_usuario_password (PROCEDURE): guarda el nuevo hash de la contraseña (cambio propio o
-- restablecido por el administrador). p_temporal = true obliga a cambiarla al ingresar.
CREATE PROCEDURE sp_usuario_password(
    p_id integer, p_hash text, p_temporal boolean,
    INOUT p_usuario jsonb DEFAULT NULL, INOUT p_huella text DEFAULT NULL
)
LANGUAGE plpgsql
AS $$
BEGIN
    UPDATE usuario SET password_hash = p_hash, debe_cambiar_password = p_temporal,
           intentos_fallidos = CASE WHEN p_temporal THEN 0 ELSE intentos_fallidos END,
           bloqueado_hasta = CASE WHEN p_temporal THEN NULL ELSE bloqueado_hasta END
    WHERE id = p_id;
    IF NOT FOUND THEN
        PERFORM sp_error('recurso_no_encontrado', 'La ruta o recurso solicitado no existe.', 404);
    END IF;
    p_usuario := sp_usuario_json_id(p_id);
    p_huella := sp_huella(p_id, p_hash);
END
$$;

-- sp_usuario_perfil (PROCEDURE): el propio usuario cambia su teléfono y dirección.
CREATE PROCEDURE sp_usuario_perfil(p_id integer, p_datos jsonb, INOUT p_usuario jsonb DEFAULT NULL)
LANGUAGE plpgsql
AS $$
BEGIN
    UPDATE usuario SET
        telefono = CASE WHEN p_datos ? 'telefono' THEN sp_limpio(p_datos ->> 'telefono', 20) ELSE telefono END,
        direccion = CASE WHEN p_datos ? 'direccion' THEN sp_limpio(p_datos ->> 'direccion', 200) ELSE direccion END
    WHERE id = p_id;
    p_usuario := sp_usuario_json_id(p_id);
END
$$;

-- sp_usuario_pin (PROCEDURE): guarda el hash del PIN de autorización del supervisor.
CREATE PROCEDURE sp_usuario_pin(p_id integer, p_pin_hash text, INOUT p_usuario jsonb DEFAULT NULL)
LANGUAGE plpgsql
AS $$
BEGIN
    UPDATE usuario SET pin_hash = p_pin_hash, pin_intentos = 0, pin_bloqueado_hasta = NULL WHERE id = p_id;
    p_usuario := sp_usuario_json_id(p_id);
END
$$;

-- ----- Mantenimiento de usuarios (solo administrador) -----

CREATE FUNCTION sp_usuarios_listar(p_q text, p_estado text)
RETURNS TABLE (usuario jsonb)
LANGUAGE sql STABLE
AS $$
    SELECT sp_usuario_json(u)
    FROM usuario u
    WHERE (p_estado NOT IN ('activo', 'inactivo') OR p_estado IS NULL OR u.estado = p_estado)
      AND (sp_limpio(p_q) IS NULL
           OR u.nombres ILIKE sp_like(p_q, 100) OR u.apellido_paterno ILIKE sp_like(p_q, 100)
           OR u.apellido_materno ILIKE sp_like(p_q, 100) OR u.dni ILIKE sp_like(p_q, 100)
           OR u.email ILIKE sp_like(p_q, 100))
    ORDER BY u.apellido_paterno, u.nombres
$$;

CREATE FUNCTION sp_usuario_obtener(p_id integer)
RETURNS TABLE (usuario jsonb)
LANGUAGE sql STABLE
AS $$
    SELECT sp_usuario_json(u) FROM usuario u WHERE u.id = p_id
$$;

-- Texto en minúsculas, sin tildes y solo con letras a-z (para el correo).
CREATE FUNCTION sp_slug(p text)
RETURNS text
LANGUAGE sql IMMUTABLE
AS $$
    SELECT lower(regexp_replace(
        translate(coalesce(p, ''),
                  'ÁÀÂÄÃÅáàâäãåÉÈÊËéèêëÍÌÎÏíìîïÓÒÔÖÕóòôöõÚÙÛÜúùûüÑñÇçÝýÿ',
                  'AAAAAAaaaaaaEEEEeeeeIIIIiiiiOOOOOoooooUUUUuuuuNnCcYyy'),
        '[^A-Za-z]', '', 'g'))
$$;

-- -------------------------------------------------------------------------------------
-- sp_email_generar (FUNCTION): correo institucional según la regla del equipo:
--   primera letra del primer nombre + apellido paterno + primera letra del materno.
--   Juan Daniel Pérez Lozano -> jperezl@coolbox.com.pe; si existe -> jperezl1@...
-- -------------------------------------------------------------------------------------
CREATE FUNCTION sp_email_generar(p_nombres text, p_paterno text, p_materno text, p_dominio text)
RETURNS text
LANGUAGE plpgsql STABLE
AS $$
DECLARE
    v_n text := sp_slug(split_part(btrim(coalesce(p_nombres, '')), ' ', 1));
    v_am text := sp_slug(split_part(btrim(coalesce(p_materno, '')), ' ', 1));
    v_base text;
    v_candidato text;
BEGIN
    v_base := left(v_n, 1) || sp_slug(p_paterno) || left(v_am, 1);
    IF v_base = '' THEN
        v_base := 'usuario';
    END IF;
    v_candidato := v_base || '@' || p_dominio;
    IF NOT EXISTS (SELECT 1 FROM usuario u WHERE u.email = v_candidato) THEN
        RETURN v_candidato;
    END IF;
    -- El primer número libre (1, 2, 3...), en una sola consulta.
    SELECT v_base || n || '@' || p_dominio INTO v_candidato
    FROM generate_series(1, 9999) AS n
    WHERE NOT EXISTS (SELECT 1 FROM usuario u WHERE u.email = v_base || n || '@' || p_dominio)
    ORDER BY n
    LIMIT 1;
    RETURN v_candidato;
END
$$;

-- Texto obligatorio u opcional del formulario de usuario (espacios repetidos se reducen).
CREATE FUNCTION sp_campo_usuario(p_datos jsonb, p_campo text, p_largo integer, p_obligatorio boolean, p_etiqueta text)
RETURNS text
LANGUAGE plpgsql IMMUTABLE
AS $$
DECLARE
    v text := sp_texto(p_datos ->> p_campo, p_largo);
BEGIN
    IF p_obligatorio AND v IS NULL THEN
        PERFORM sp_error('datos_invalidos', 'El campo ' || p_etiqueta || ' es obligatorio.', 400);
    END IF;
    RETURN v;
END
$$;

-- Lista de roles del formulario: al menos uno y todos deben existir.
CREATE FUNCTION sp_roles_validar(p_roles jsonb)
RETURNS integer[]
LANGUAGE plpgsql STABLE
AS $$
DECLARE
    v_ids integer[];
BEGIN
    IF jsonb_typeof(p_roles) IS DISTINCT FROM 'array' OR jsonb_array_length(p_roles) = 0 THEN
        PERFORM sp_error('roles_requeridos', 'Debe asignar al menos un rol.', 400);
    END IF;
    SELECT array_agg(DISTINCT sp_json_entero(e)) INTO v_ids FROM jsonb_array_elements(p_roles) e;
    IF EXISTS (SELECT 1 FROM unnest(v_ids) AS x(id) WHERE x.id IS NULL OR NOT EXISTS (SELECT 1 FROM rol r WHERE r.id = x.id)) THEN
        PERFORM sp_error('rol_no_encontrado', 'Algún rol indicado no existe.', 400);
    END IF;
    RETURN v_ids;
END
$$;

-- -------------------------------------------------------------------------------------
-- sp_usuario_crear (PROCEDURE): registra un usuario del personal con sus roles.
--   El correo se genera aquí (sp_email_generar). La contraseña llega ya convertida en
--   hash; siempre es temporal (debe cambiarla en su primer ingreso).
-- -------------------------------------------------------------------------------------
CREATE PROCEDURE sp_usuario_crear(
    p_datos jsonb, p_password_hash text, p_dominio text,
    p_error_password jsonb,               -- resultado de la política de contraseña (revisada en Python)
    INOUT p_usuario jsonb DEFAULT NULL
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_dni text := btrim(coalesce(p_datos ->> 'dni', ''));
    v_nombres text := sp_campo_usuario(p_datos, 'nombres', 120, true, 'nombres');
    v_paterno text := sp_campo_usuario(p_datos, 'apellido_paterno', 80, true, 'apellido paterno');
    v_materno text := sp_campo_usuario(p_datos, 'apellido_materno', 80, true, 'apellido materno');
    v_telefono text := sp_campo_usuario(p_datos, 'telefono', 20, false, NULL);
    v_direccion text := sp_campo_usuario(p_datos, 'direccion', 200, false, NULL);
    v_roles integer[];
    v_email text;
    v_id integer;
BEGIN
    IF v_dni !~ '^[0-9]{8}$' THEN
        PERFORM sp_error('dni_invalido', 'El DNI debe tener exactamente 8 dígitos.', 400);
    END IF;
    IF v_telefono IS NOT NULL AND v_telefono !~ '^9[0-9]{8}$' THEN
        PERFORM sp_error('telefono_invalido', 'El celular debe tener 9 dígitos y empezar con 9.', 400);
    END IF;
    v_roles := sp_roles_validar(coalesce(p_datos -> 'roles_ids', '[]'::jsonb));
    IF EXISTS (SELECT 1 FROM usuario u WHERE u.dni = v_dni) THEN
        PERFORM sp_error('dni_duplicado', 'El DNI ' || v_dni || ' ya se encuentra registrado.', 409);
    END IF;

    v_email := sp_email_generar(v_nombres, v_paterno, v_materno, p_dominio);
    -- La contraseña en claro no llega a la base de datos: Python revisó su política y
    -- aquí se informa el resultado en el mismo orden de siempre (después de los datos).
    IF p_error_password IS NOT NULL THEN
        PERFORM sp_error(p_error_password ->> 'codigo', p_error_password ->> 'texto', (p_error_password ->> 'http')::integer);
    END IF;
    INSERT INTO usuario (
        dni, nombres, apellido_paterno, apellido_materno, email, telefono, direccion, password_hash,
        estado, fecha_ingreso, creado_en, debe_cambiar_password, intentos_fallidos, pin_intentos
    )
    VALUES (
        v_dni, v_nombres, v_paterno, v_materno, v_email, v_telefono, v_direccion, p_password_hash,
        'activo', sp_ahora()::date, sp_ahora(), true, 0, 0
    )
    RETURNING id INTO v_id;
    INSERT INTO usuario_rol (usuario_id, rol_id) SELECT v_id, x FROM unnest(v_roles) AS x;
    p_usuario := sp_usuario_json_id(v_id);
END
$$;

-- -------------------------------------------------------------------------------------
-- sp_usuario_editar (PROCEDURE): cambia solo los campos presentes en p_datos.
--   Reglas: un administrador no se quita a sí mismo el rol Administrador ni se desactiva.
-- -------------------------------------------------------------------------------------
CREATE PROCEDURE sp_usuario_editar(
    p_id integer, p_actual_id integer, p_datos jsonb,
    INOUT p_usuario jsonb DEFAULT NULL
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_roles integer[];
    v_telefono text;
BEGIN
    PERFORM 1 FROM usuario WHERE id = p_id FOR UPDATE;
    IF NOT FOUND THEN
        PERFORM sp_error('recurso_no_encontrado', 'La ruta o recurso solicitado no existe.', 404);
    END IF;
    IF p_datos ? 'nombres' THEN
        UPDATE usuario SET nombres = sp_campo_usuario(p_datos, 'nombres', 120, true, 'nombres') WHERE id = p_id;
    END IF;
    IF p_datos ? 'apellido_paterno' THEN
        UPDATE usuario SET apellido_paterno = sp_campo_usuario(p_datos, 'apellido_paterno', 80, true, 'apellido paterno')
        WHERE id = p_id;
    END IF;
    IF p_datos ? 'apellido_materno' THEN
        UPDATE usuario SET apellido_materno = sp_campo_usuario(p_datos, 'apellido_materno', 80, true, 'apellido materno')
        WHERE id = p_id;
    END IF;
    IF p_datos ? 'telefono' THEN
        v_telefono := sp_campo_usuario(p_datos, 'telefono', 20, false, NULL);
        IF v_telefono IS NOT NULL AND v_telefono !~ '^9[0-9]{8}$' THEN
            PERFORM sp_error('telefono_invalido', 'El celular debe tener 9 dígitos y empezar con 9.', 400);
        END IF;
        UPDATE usuario SET telefono = v_telefono WHERE id = p_id;
    END IF;
    IF p_datos ? 'direccion' THEN
        UPDATE usuario SET direccion = sp_campo_usuario(p_datos, 'direccion', 200, false, NULL) WHERE id = p_id;
    END IF;

    IF p_datos ? 'roles_ids' THEN
        v_roles := sp_roles_validar(CASE WHEN jsonb_typeof(p_datos -> 'roles_ids') = 'null' THEN '[]'::jsonb
                                         ELSE p_datos -> 'roles_ids' END);
        IF p_actual_id = p_id
           AND EXISTS (SELECT 1 FROM usuario_rol ur JOIN rol r ON r.id = ur.rol_id WHERE ur.usuario_id = p_id AND r.es_admin)
           AND NOT EXISTS (SELECT 1 FROM rol r WHERE r.id = ANY (v_roles) AND r.es_admin) THEN
            PERFORM sp_error('operacion_no_permitida', 'No puede retirarse a sí mismo el rol Administrador.', 400);
        END IF;
        -- Roles exactos: se quitan los que sobran y se agregan los que faltan (por conjuntos).
        DELETE FROM usuario_rol WHERE usuario_id = p_id AND rol_id <> ALL (v_roles);
        INSERT INTO usuario_rol (usuario_id, rol_id)
        SELECT p_id, x FROM unnest(v_roles) AS x
        ON CONFLICT DO NOTHING;
    END IF;

    IF p_datos ->> 'estado' IN ('activo', 'inactivo') THEN
        IF p_actual_id = p_id AND p_datos ->> 'estado' = 'inactivo' THEN
            PERFORM sp_error('operacion_no_permitida', 'No puede desactivar su propia cuenta.', 400);
        END IF;
        UPDATE usuario SET estado = p_datos ->> 'estado' WHERE id = p_id;
    END IF;
    p_usuario := sp_usuario_json_id(p_id);
END
$$;

-- sp_usuario_desbloquear (PROCEDURE): quita el bloqueo por intentos fallidos.
CREATE PROCEDURE sp_usuario_desbloquear(p_id integer, INOUT p_usuario jsonb DEFAULT NULL)
LANGUAGE plpgsql
AS $$
BEGIN
    UPDATE usuario SET intentos_fallidos = 0, bloqueado_hasta = NULL WHERE id = p_id;
    IF NOT FOUND THEN
        PERFORM sp_error('recurso_no_encontrado', 'La ruta o recurso solicitado no existe.', 404);
    END IF;
    p_usuario := sp_usuario_json_id(p_id);
END
$$;

-- sp_usuario_estado (PROCEDURE): activa o desactiva una cuenta (nadie se desactiva a sí mismo).
CREATE PROCEDURE sp_usuario_estado(p_id integer, p_actual_id integer, p_activo boolean, INOUT p_usuario jsonb DEFAULT NULL)
LANGUAGE plpgsql
AS $$
BEGIN
    PERFORM 1 FROM usuario WHERE id = p_id FOR UPDATE;
    IF NOT FOUND THEN
        PERFORM sp_error('recurso_no_encontrado', 'La ruta o recurso solicitado no existe.', 404);
    END IF;
    IF NOT p_activo AND p_actual_id = p_id THEN
        PERFORM sp_error('operacion_no_permitida', 'No puede desactivar su propia cuenta.', 400);
    END IF;
    UPDATE usuario SET estado = CASE WHEN p_activo THEN 'activo' ELSE 'inactivo' END WHERE id = p_id;
    p_usuario := sp_usuario_json_id(p_id);
END
$$;

-- Catálogo de roles para asignar (el Administrador primero).
CREATE FUNCTION sp_roles_listar()
RETURNS TABLE (rol jsonb)
LANGUAGE sql STABLE
AS $$
    SELECT sp_rol_json(r) FROM rol r ORDER BY r.es_admin DESC, r.nombre
$$;


-- =====================================================================================
-- 3. Catálogo: familias, subfamilias, marcas, productos con SKU y movimientos de stock
--
--    SKU de 8 dígitos = familia (2) + subfamilia (2) + marca (2) + correlativo (2).
--    Ejemplo 10 02 04 01: Laptops / Laptops gamer / HP / primer producto de esa combinación.
--    El SKU lo calcula la base de datos al registrar el producto y no cambia nunca.
--    Todo cambio de stock pasa por sp_stock_mover, que deja la traza en movimiento_stock.
-- =====================================================================================

-- Producto en JSON (pantallas del personal).
CREATE FUNCTION sp_producto_json(p producto)
RETURNS jsonb
LANGUAGE sql STABLE
AS $$
    SELECT jsonb_build_object(
        'id', p.id,
        'sku', p.sku,
        'sku_partes', CASE WHEN p.sku ~ '^[0-9]{8}$' THEN jsonb_build_object(
                          'familia', substr(p.sku, 1, 2), 'subfamilia', substr(p.sku, 3, 2),
                          'marca', substr(p.sku, 5, 2), 'correlativo', substr(p.sku, 7, 2)) END,
        'codigo', p.codigo,
        'nombre', p.nombre,
        'descripcion', p.descripcion,
        'familia_id', p.categoria_id,
        'familia', f.nombre,
        'subfamilia_id', p.subfamilia_id,
        'subfamilia', s.nombre,
        'marca_id', p.marca_id,
        'marca', m.nombre,
        'categoria_id', p.categoria_id,   -- compatibilidad con versiones anteriores del frontend
        'categoria', f.nombre,
        'precio', p.precio::float8,
        'stock', p.stock,
        'stock_minimo', p.stock_minimo,
        'estado_stock', CASE WHEN p.stock <= 0 THEN 'agotado' WHEN p.stock <= p.stock_minimo THEN 'bajo' ELSE 'normal' END,
        'activo', p.activo,
        'imagen_url', p.imagen_url
    )
    FROM (SELECT 1) AS uno
    LEFT JOIN categoria f ON f.id = p.categoria_id
    LEFT JOIN subfamilia s ON s.id = p.subfamilia_id
    LEFT JOIN marca m ON m.id = p.marca_id
$$;

CREATE FUNCTION sp_producto_json_id(p_id integer)
RETURNS jsonb
LANGUAGE sql STABLE
AS $$
    SELECT sp_producto_json(p) FROM producto p WHERE p.id = p_id
$$;

-- Familias con sus subfamilias (formulario de productos).
CREATE FUNCTION sp_familias_listar()
RETURNS TABLE (familia jsonb)
LANGUAGE sql STABLE
AS $$
    SELECT jsonb_build_object(
               'id', f.id, 'codigo', f.codigo, 'nombre', f.nombre, 'descripcion', f.descripcion,
               'subfamilias', coalesce((
                   SELECT jsonb_agg(jsonb_build_object('id', s.id, 'familia_id', s.familia_id,
                                                       'codigo', s.codigo, 'nombre', s.nombre) ORDER BY s.codigo)
                   FROM subfamilia s WHERE s.familia_id = f.id), '[]'::jsonb))
    FROM categoria f
    ORDER BY f.codigo, f.nombre
$$;

CREATE FUNCTION sp_marcas_listar()
RETURNS TABLE (marca jsonb)
LANGUAGE sql STABLE
AS $$
    SELECT jsonb_build_object('id', m.id, 'codigo', m.codigo, 'nombre', m.nombre)
    FROM marca m
    ORDER BY m.nombre
$$;

-- sp_marca_crear (PROCEDURE): registra una marca con el siguiente código libre (01-99).
CREATE PROCEDURE sp_marca_crear(p_nombre text, INOUT p_marca jsonb DEFAULT NULL)
LANGUAGE plpgsql
AS $$
DECLARE
    v_nombre text := sp_limpio(p_nombre, 80);
    v_libre integer;
BEGIN
    IF v_nombre IS NULL THEN
        PERFORM sp_error('datos_invalidos', 'Ingrese el nombre de la marca.', 400);
    END IF;
    IF EXISTS (SELECT 1 FROM marca m WHERE lower(m.nombre) = lower(v_nombre)) THEN
        PERFORM sp_error('marca_duplicada', 'La marca ' || v_nombre || ' ya existe.', 409);
    END IF;
    LOCK TABLE marca IN SHARE ROW EXCLUSIVE MODE;  -- dos altas a la vez no toman el mismo código
    SELECT n INTO v_libre FROM generate_series(1, 99) AS n
    WHERE NOT EXISTS (SELECT 1 FROM marca m WHERE m.codigo ~ '^[0-9]+$' AND m.codigo::integer = n)
    ORDER BY n LIMIT 1;
    IF v_libre IS NULL THEN
        PERFORM sp_error('marcas_agotadas', 'Se alcanzó el máximo de 99 marcas.', 409);
    END IF;
    INSERT INTO marca (codigo, nombre) VALUES (lpad(v_libre::text, 2, '0'), v_nombre)
    RETURNING jsonb_build_object('id', id, 'codigo', codigo, 'nombre', nombre) INTO p_marca;
END
$$;

-- -------------------------------------------------------------------------------------
-- sp_sku_calcular (FUNCTION): siguiente SKU libre para subfamilia + marca.
--   Correlativo = máximo usado + 1 (no se reutilizan huecos: un SKU dado de baja no vuelve
--   a apuntar a otro producto). Máximo 99 por combinación.
-- -------------------------------------------------------------------------------------
CREATE FUNCTION sp_sku_calcular(p_subfamilia_id bigint, p_marca_id bigint)
RETURNS TABLE (sku text, familia_id integer)
LANGUAGE plpgsql STABLE
AS $$
DECLARE
    v_prefijo text;
    v_familia integer;
    v_max integer;
BEGIN
    SELECT f.codigo || s.codigo, f.id INTO v_prefijo, v_familia
    FROM subfamilia s JOIN categoria f ON f.id = s.familia_id
    WHERE s.id = p_subfamilia_id;
    IF v_familia IS NULL THEN
        PERFORM sp_error('subfamilia_invalida', 'Seleccione una subfamilia válida.', 400);
    END IF;
    SELECT v_prefijo || m.codigo INTO v_prefijo FROM marca m WHERE m.id = p_marca_id;
    IF NOT FOUND THEN
        PERFORM sp_error('marca_invalida', 'Seleccione una marca válida.', 400);
    END IF;
    SELECT coalesce(max(substr(p.sku, 7, 2)::integer), 0) INTO v_max
    FROM producto p
    WHERE p.sku LIKE v_prefijo || '%' AND p.sku ~ '^[0-9]{8}$';
    IF v_max + 1 > 99 THEN
        PERFORM sp_error('sku_agotado', 'Se alcanzó el máximo de 99 productos para el prefijo ' || v_prefijo || '.', 409);
    END IF;
    sku := v_prefijo || lpad((v_max + 1)::text, 2, '0');
    familia_id := v_familia;
    RETURN NEXT;
END
$$;

-- SKU que se asignaría (vista previa en el formulario, antes de guardar).
CREATE FUNCTION sp_sku_preview(p_subfamilia text, p_marca text)
RETURNS TABLE (sku text)
LANGUAGE sql STABLE
AS $$
    SELECT c.sku FROM sp_sku_calcular(sp_json_entero(to_jsonb(p_subfamilia)), sp_json_entero(to_jsonb(p_marca))) c
$$;

-- Número de un formulario: mismas reglas y mensajes que antes ("El campo 'precio' debe ser numérico.").
CREATE FUNCTION sp_campo_numero(p_datos jsonb, p_campo text, p_entero boolean, p_minimo numeric, p_etiqueta text)
RETURNS numeric
LANGUAGE plpgsql IMMUTABLE
AS $$
DECLARE
    v numeric := CASE WHEN p_entero THEN sp_json_entero(p_datos -> p_campo) ELSE sp_json_numero(p_datos -> p_campo, true) END;
BEGIN
    IF v IS NULL THEN
        PERFORM sp_error('datos_invalidos', 'El campo ''' || p_etiqueta || ''' debe ser numérico.', 400);
    END IF;
    IF v < p_minimo THEN
        PERFORM sp_error('valor_invalido', 'El campo ''' || p_etiqueta || ''' no puede ser menor que '
                         || (p_minimo::float8)::text || '.', 400);
    END IF;
    RETURN v;
END
$$;

-- Imagen del producto: URL https o foto subida (PNG, JPEG, WebP o GIF en base64; un SVG
-- puede llevar scripts y no se acepta). Tamaño máximo IMAGEN_MAX_KB. Vacío = sin imagen.
CREATE FUNCTION sp_imagen_validar(p_valor text, p_max_kb integer)
RETURNS text
LANGUAGE plpgsql IMMUTABLE
AS $$
DECLARE
    v text := btrim(coalesce(p_valor, ''), E' \t\n\r\f\v');
    v_partes text[];
    v_bytes bytea;
BEGIN
    IF v = '' THEN
        RETURN NULL;
    END IF;
    IF v LIKE 'https://%' THEN
        IF v !~ '^https://[^[:space:]"''<>]{4,2000}$' THEN
            PERFORM sp_error('imagen_invalida', 'La URL de la imagen no es válida.', 400);
        END IF;
        RETURN v;
    END IF;
    v_partes := regexp_match(v, '^data:image/(png|jpeg|webp|gif);base64,([A-Za-z0-9+/=]+)$');
    IF v_partes IS NULL THEN
        PERFORM sp_error('imagen_invalida', 'La imagen debe ser una URL https o un archivo PNG, JPG, WebP o GIF.', 400);
    END IF;
    BEGIN
        v_bytes := decode(v_partes[2], 'base64');
    EXCEPTION WHEN OTHERS THEN
        PERFORM sp_error('imagen_invalida', 'El archivo de imagen está dañado.', 400);
    END;
    IF length(v_bytes) > p_max_kb * 1024 THEN
        PERFORM sp_error('imagen_muy_grande', 'La imagen es demasiado pesada (máximo ' || p_max_kb || ' KB).', 400);
    END IF;
    RETURN v;
END
$$;

-- -------------------------------------------------------------------------------------
-- sp_stock_mover (PROCEDURE): aplica cantidades (positivas entran, negativas salen) al
--   stock y registra cada movimiento en movimiento_stock. Trabaja POR CONJUNTOS: una
--   venta de 5 productos son 3 sentencias, no 5 vueltas de un bucle.
--   p_items: [{"producto_id": 1, "cantidad": -2}, ...]; cada ítem puede traer su propio
--   "motivo" y "venta_id" (si no, se usan p_motivo y p_venta_id).
--   Los productos se bloquean (FOR UPDATE, en orden de id para evitar interbloqueos):
--   dos ventas simultáneas del mismo producto nunca dejan el stock negativo.
-- -------------------------------------------------------------------------------------
CREATE PROCEDURE sp_stock_mover(
    p_items jsonb, p_tipo text, p_usuario_id integer, p_motivo text, p_venta_id integer DEFAULT NULL
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_falta record;
BEGIN
    IF p_tipo NOT IN ('inicial', 'entrada', 'salida', 'ajuste', 'venta', 'anulacion', 'pedido_web', 'cancel_web', 'devolucion') THEN
        RAISE EXCEPTION 'Tipo de movimiento desconocido: %', p_tipo;
    END IF;

    -- 1) Bloqueo de los productos afectados.
    PERFORM 1 FROM producto p
    WHERE p.id IN (SELECT (e ->> 'producto_id')::integer FROM jsonb_array_elements(p_items) e)
    ORDER BY p.id
    FOR UPDATE;

    -- 2) Saldo de cada movimiento (si un producto se mueve dos veces, el segundo parte del
    --    saldo del primero). El primero que deja el stock negativo detiene todo.
    WITH m AS (
        SELECT t.orden, (t.e ->> 'producto_id')::integer AS producto_id, (t.e ->> 'cantidad')::integer AS cantidad
        FROM jsonb_array_elements(p_items) WITH ORDINALITY AS t(e, orden)
    )
    SELECT p.nombre,
           coalesce(p.stock, 0) + coalesce(sum(m.cantidad) OVER (PARTITION BY m.producto_id ORDER BY m.orden
                                   ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING), 0) AS anterior,
           m.cantidad, m.orden
    INTO v_falta
    FROM m JOIN producto p ON p.id = m.producto_id
    ORDER BY (coalesce(p.stock, 0) + sum(m.cantidad) OVER (PARTITION BY m.producto_id ORDER BY m.orden) >= 0), m.orden
    LIMIT 1;
    IF v_falta.anterior + v_falta.cantidad < 0 THEN
        PERFORM sp_error('stock_insuficiente',
            'Stock insuficiente para ' || v_falta.nombre || '. Disponible: ' || v_falta.anterior || '.', 409);
    END IF;

    -- 3) Traza (INSERT ... SELECT) y nuevo stock (UPDATE ... FROM) en una sola sentencia.
    WITH m AS (
        SELECT t.orden, (t.e ->> 'producto_id')::integer AS producto_id, (t.e ->> 'cantidad')::integer AS cantidad,
               coalesce(t.e ->> 'motivo', p_motivo) AS motivo,
               coalesce((t.e ->> 'venta_id')::integer, p_venta_id) AS venta_id
        FROM jsonb_array_elements(p_items) WITH ORDINALITY AS t(e, orden)
    ),
    saldo AS (
        SELECT m.producto_id, m.cantidad, m.motivo, m.venta_id, m.orden,
               coalesce(p.stock, 0) + coalesce(sum(m.cantidad) OVER (PARTITION BY m.producto_id ORDER BY m.orden
                                       ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING), 0) AS anterior
        FROM m JOIN producto p ON p.id = m.producto_id
    ),
    traza AS (
        INSERT INTO movimiento_stock (producto_id, tipo, cantidad, stock_anterior, stock_nuevo, motivo, usuario_id, venta_id, fecha)
        SELECT s.producto_id, p_tipo, s.cantidad, s.anterior, s.anterior + s.cantidad,
               sp_limpio(s.motivo, 240), p_usuario_id, s.venta_id, sp_ahora()
        FROM saldo s
        ORDER BY s.orden
        RETURNING id
    )
    UPDATE producto p SET stock = coalesce(p.stock, 0) + d.total
    FROM (SELECT m.producto_id, sum(m.cantidad) AS total FROM m GROUP BY m.producto_id) d
    WHERE p.id = d.producto_id;
END
$$;

-- ----- Productos (pantallas del personal) -----

CREATE FUNCTION sp_productos_listar(
    p_q text, p_familia integer, p_subfamilia integer, p_marca integer, p_estado_stock text, p_solo_activos boolean
)
RETURNS TABLE (producto jsonb)
LANGUAGE sql STABLE
AS $$
    SELECT sp_producto_json(p)
    FROM producto p
    LEFT JOIN marca m ON m.id = p.marca_id
    WHERE (NOT p_solo_activos OR p.activo)
      AND (coalesce(p_familia, 0) = 0 OR p.categoria_id = p_familia)
      AND (coalesce(p_subfamilia, 0) = 0 OR p.subfamilia_id = p_subfamilia)
      AND (coalesce(p_marca, 0) = 0 OR p.marca_id = p_marca)
      AND (p_estado_stock IS DISTINCT FROM 'agotado' OR p.stock <= 0)
      AND (p_estado_stock IS DISTINCT FROM 'bajo' OR p.stock <= p.stock_minimo)
      AND (sp_limpio(p_q) IS NULL
           OR p.nombre ILIKE sp_like(p_q, 100) OR p.codigo ILIKE sp_like(p_q, 100)
           OR p.sku ILIKE sp_like(p_q, 100) OR m.nombre ILIKE sp_like(p_q, 100))
    ORDER BY p.sku, p.nombre
$$;

CREATE FUNCTION sp_producto_obtener(p_id integer)
RETURNS TABLE (producto jsonb)
LANGUAGE sql STABLE
AS $$
    SELECT sp_producto_json(p) FROM producto p WHERE p.id = p_id
$$;

-- -------------------------------------------------------------------------------------
-- sp_producto_crear (PROCEDURE): registra un producto con su SKU y, si trae stock
--   inicial, su primer movimiento. p_datos = el formulario completo en JSON.
-- -------------------------------------------------------------------------------------
CREATE PROCEDURE sp_producto_crear(
    p_datos jsonb, p_usuario_id integer, p_cfg jsonb,
    INOUT p_producto jsonb DEFAULT NULL
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_nombre text := btrim(coalesce(p_datos ->> 'nombre', ''), E' \t\n\r\f\v');
    v_sku record;
    v_codigo text;
    v_precio numeric;
    v_minimo integer;
    v_imagen text;
    v_stock integer;
    v_id integer;
BEGIN
    IF v_nombre = '' THEN
        PERFORM sp_error('datos_invalidos', 'El nombre del producto es obligatorio.', 400);
    END IF;
    IF length(v_nombre) > 180 THEN
        PERFORM sp_error('datos_invalidos', 'El nombre no puede superar 180 caracteres.', 400);
    END IF;
    IF coalesce(p_datos ->> 'precio', '') = '' THEN
        PERFORM sp_error('datos_invalidos', 'El precio es obligatorio.', 400);
    END IF;
    SELECT c.sku, c.familia_id INTO v_sku
    FROM sp_sku_calcular(sp_json_entero(p_datos -> 'subfamilia_id'), sp_json_entero(p_datos -> 'marca_id')) c;

    -- Código del fabricante: opcional; si no se indica se usa el SKU.
    v_codigo := coalesce(left(upper(sp_limpio(p_datos ->> 'codigo')), 30), v_sku.sku);
    IF EXISTS (SELECT 1 FROM producto p WHERE p.codigo = v_codigo) THEN
        PERFORM sp_error('codigo_duplicado', 'Ya existe un producto con el código de referencia ' || v_codigo || '.', 409);
    END IF;

    v_precio := round(sp_campo_numero(p_datos, 'precio', false, 0.01, 'precio'), 2);
    v_minimo := CASE WHEN p_datos ? 'stock_minimo' THEN sp_campo_numero(p_datos, 'stock_minimo', true, 0, 'stock mínimo') ELSE 5 END;
    v_imagen := sp_imagen_validar(p_datos ->> 'imagen_url', sp_cfg_num(p_cfg, 'imagen_max_kb', 1100)::integer);
    v_stock := CASE WHEN p_datos ? 'stock' THEN sp_campo_numero(p_datos, 'stock', true, 0, 'stock inicial') ELSE 0 END;

    INSERT INTO producto (
        sku, codigo, nombre, descripcion, categoria_id, subfamilia_id, marca_id, precio, stock, stock_minimo,
        activo, imagen_url
    )
    VALUES (
        v_sku.sku, v_codigo, v_nombre, sp_limpio(p_datos ->> 'descripcion', 500), v_sku.familia_id,
        sp_json_entero(p_datos -> 'subfamilia_id'), sp_json_entero(p_datos -> 'marca_id'), v_precio, 0, v_minimo,
        CASE WHEN p_datos ? 'activo' THEN sp_json_verdad(p_datos -> 'activo') ELSE true END, v_imagen
    )
    RETURNING id INTO v_id;

    IF v_stock <> 0 THEN
        CALL sp_stock_mover(jsonb_build_array(jsonb_build_object('producto_id', v_id, 'cantidad', v_stock)),
                            'inicial', p_usuario_id, 'Stock inicial al registrar el producto');
    END IF;
    p_producto := sp_producto_json_id(v_id);
END
$$;

-- -------------------------------------------------------------------------------------
-- sp_producto_editar (PROCEDURE): datos comerciales. El SKU, la subfamilia y la marca no
--   cambian (el SKU es inmutable) y el stock solo cambia desde Almacén (sp_stock_actualizar).
-- -------------------------------------------------------------------------------------
CREATE PROCEDURE sp_producto_editar(p_id integer, p_datos jsonb, p_cfg jsonb, INOUT p_producto jsonb DEFAULT NULL)
LANGUAGE plpgsql
AS $$
DECLARE
    v_actual text;
    v_texto text;
BEGIN
    SELECT p.codigo INTO v_actual FROM producto p WHERE p.id = p_id FOR UPDATE;
    IF NOT FOUND THEN
        PERFORM sp_error('recurso_no_encontrado', 'La ruta o recurso solicitado no existe.', 404);
    END IF;
    IF p_datos ? 'nombre' THEN
        v_texto := sp_limpio(p_datos ->> 'nombre');
        IF v_texto IS NULL THEN
            PERFORM sp_error('datos_invalidos', 'El nombre del producto es obligatorio.', 400);
        END IF;
        UPDATE producto SET nombre = left(v_texto, 180) WHERE id = p_id;
    END IF;
    IF p_datos ? 'descripcion' THEN
        UPDATE producto SET descripcion = sp_limpio(p_datos ->> 'descripcion', 500) WHERE id = p_id;
    END IF;
    IF p_datos ? 'codigo' THEN
        v_texto := left(upper(sp_limpio(p_datos ->> 'codigo')), 30);
        IF v_texto IS NOT NULL AND v_texto <> v_actual THEN
            IF EXISTS (SELECT 1 FROM producto p WHERE p.codigo = v_texto AND p.id <> p_id) THEN
                PERFORM sp_error('codigo_duplicado', 'Ya existe un producto con el código ' || v_texto || '.', 409);
            END IF;
            UPDATE producto SET codigo = v_texto WHERE id = p_id;
        END IF;
    END IF;
    IF p_datos ? 'precio' THEN
        UPDATE producto SET precio = round(sp_campo_numero(p_datos, 'precio', false, 0.01, 'precio'), 2) WHERE id = p_id;
    END IF;
    IF p_datos ? 'stock_minimo' THEN
        UPDATE producto SET stock_minimo = sp_campo_numero(p_datos, 'stock_minimo', true, 0, 'stock mínimo') WHERE id = p_id;
    END IF;
    IF p_datos ? 'activo' THEN
        UPDATE producto SET activo = sp_json_verdad(p_datos -> 'activo') WHERE id = p_id;
    END IF;
    IF p_datos ? 'imagen_url' THEN
        UPDATE producto SET imagen_url = sp_imagen_validar(p_datos ->> 'imagen_url', sp_cfg_num(p_cfg, 'imagen_max_kb', 1100)::integer)
        WHERE id = p_id;
    END IF;
    p_producto := sp_producto_json_id(p_id);
END
$$;

-- -------------------------------------------------------------------------------------
-- sp_stock_actualizar (PROCEDURE): movimiento de almacén (pantalla Almacén).
--   {"tipo": "entrada"|"salida"|"ajuste", "cantidad": n, "motivo": "..."}
--     entrada: suma (recepción de mercadería); salida: resta (merma, traslado, garantía);
--     ajuste: fija el stock al valor contado (conteo físico).
--   Formato anterior aceptado: {"delta": n} o {"stock": n}.
-- -------------------------------------------------------------------------------------
CREATE PROCEDURE sp_stock_actualizar(p_id integer, p_datos jsonb, p_usuario_id integer, INOUT p_producto jsonb DEFAULT NULL)
LANGUAGE plpgsql
AS $$
DECLARE
    v_stock integer;
    v_tipo text := nullif(p_datos ->> 'tipo', '');
    v_datos jsonb := p_datos;
    v_delta bigint;
    v_motivo text := btrim(coalesce(p_datos ->> 'motivo', ''), E' \t\n\r\f\v');
    v_cantidad integer;
BEGIN
    SELECT p.stock INTO v_stock FROM producto p WHERE p.id = p_id FOR UPDATE;
    IF NOT FOUND THEN
        PERFORM sp_error('recurso_no_encontrado', 'La ruta o recurso solicitado no existe.', 404);
    END IF;

    IF v_tipo IS NULL THEN  -- formato anterior
        IF jsonb_typeof(p_datos -> 'stock') NOT IN ('null') THEN
            v_tipo := 'ajuste';
            v_datos := v_datos || jsonb_build_object('cantidad', p_datos -> 'stock');
        ELSIF jsonb_typeof(p_datos -> 'delta') NOT IN ('null') THEN
            v_delta := sp_json_entero(p_datos -> 'delta');
            IF v_delta IS NULL THEN
                PERFORM sp_error('datos_invalidos', 'El campo ''cantidad'' debe ser numérico.', 400);
            END IF;
            v_tipo := CASE WHEN v_delta >= 0 THEN 'entrada' ELSE 'salida' END;
            v_datos := v_datos || jsonb_build_object('cantidad', abs(v_delta));
        END IF;
    END IF;
    IF v_tipo IS NULL OR v_tipo NOT IN ('entrada', 'salida', 'ajuste') THEN
        PERFORM sp_error('tipo_invalido', 'El tipo debe ser entrada, salida o ajuste.', 400);
    END IF;
    IF v_tipo IN ('salida', 'ajuste') AND length(v_motivo) < 5 THEN
        PERFORM sp_error('motivo_requerido', 'Indique el motivo del movimiento (mínimo 5 caracteres).', 400);
    END IF;

    IF v_tipo = 'ajuste' THEN
        v_cantidad := sp_campo_numero(v_datos, 'cantidad', true, 0, 'stock contado') - v_stock;
        IF v_cantidad = 0 THEN
            PERFORM sp_error('sin_cambios', 'El stock contado es igual al stock del sistema.', 400);
        END IF;
    ELSE
        v_cantidad := sp_campo_numero(v_datos, 'cantidad', true, 1, 'cantidad');
        v_cantidad := CASE WHEN v_tipo = 'entrada' THEN v_cantidad ELSE -v_cantidad END;
        IF v_tipo = 'entrada' AND v_motivo = '' THEN
            v_motivo := 'Recepción de mercadería';
        END IF;
    END IF;
    CALL sp_stock_mover(jsonb_build_array(jsonb_build_object('producto_id', p_id, 'cantidad', v_cantidad)),
                        v_tipo, p_usuario_id, v_motivo);
    p_producto := sp_producto_json_id(p_id);
END
$$;


-- =====================================================================================
-- 4. Promociones: motor de precios de la caja y de la tienda online
--
--    Tipos (como los carteles de supermercado; una marca puede auspiciar varios productos):
--      PORCENTAJE       -X % en cada unidad                      valor = %
--      MONTO            S/ X menos en cada unidad                valor = S/
--      PRECIO_ESPECIAL  precio fijo de oferta por producto       precio por producto (o valor)
--      NXM              lleva N y paga M (2x1, 3x2, 3x1, 4x3...) lleva = N, paga = M
--      SEGUNDA_UNIDAD   la 2.ª unidad con X % de descuento       valor = %
--      VOLUMEN          desde N unidades, -X % en todas          lleva = N, valor = %
--      CUPON            código de la tienda online (-X % del total, con compra mínima)
--    Alcance: productos elegidos, una marca, una familia o todo; canal: todos, online o
--    tienda; vigencia: entre su fecha de inicio y su fecha de fin. Si a un producto le
--    aplican varias promociones se usa la que más ahorra al cliente (no se acumulan).
-- =====================================================================================

-- Texto corto para el cartel: '2x1', '-20%', 'S/ 50 menos'...
CREATE FUNCTION sp_promo_etiqueta(pr promocion)
RETURNS text
LANGUAGE sql IMMUTABLE
AS $$
    SELECT CASE pr.tipo
        WHEN 'PORCENTAJE' THEN '-' || sp_num_corto(pr.valor) || '%'
        WHEN 'MONTO' THEN 'S/ ' || sp_num_corto(pr.valor) || ' menos'
        WHEN 'PRECIO_ESPECIAL' THEN 'Precio especial'
        WHEN 'NXM' THEN concat(pr.lleva, 'x', pr.paga)
        WHEN 'SEGUNDA_UNIDAD' THEN '2.ª unid. -' || sp_num_corto(pr.valor) || '%'
        WHEN 'VOLUMEN' THEN concat('Desde ', pr.lleva, ' unid. -', sp_num_corto(pr.valor), '%')
        WHEN 'CUPON' THEN concat('Cupón ', pr.codigo_cupon)
        ELSE pr.tipo
    END
$$;

-- vigente | programada | vencida | desactivada
CREATE FUNCTION sp_promo_estado(pr promocion, p_momento timestamptz)
RETURNS text
LANGUAGE sql IMMUTABLE
AS $$
    SELECT CASE WHEN NOT pr.activa THEN 'desactivada'
                WHEN p_momento < pr.fecha_inicio THEN 'programada'
                WHEN p_momento >= pr.fecha_fin THEN 'vencida'
                ELSE 'vigente' END
$$;

-- ¿Está activa y en vigencia para el canal (online o tienda)? Los cupones no son
-- promociones de producto (se aplican sobre el total).
CREATE FUNCTION sp_promo_vigente(pr promocion, p_canal text, p_momento timestamptz)
RETURNS boolean
LANGUAGE sql IMMUTABLE
AS $$
    SELECT pr.activa AND pr.fecha_inicio <= p_momento AND pr.fecha_fin > p_momento
           AND pr.canal IN ('todos', p_canal) AND pr.tipo <> 'CUPON'
$$;

-- ¿La promoción aplica al producto? (por producto elegido, marca, familia o todo)
CREATE FUNCTION sp_promo_aplica(pr promocion, p_producto_id integer, p_marca_id integer, p_familia_id integer)
RETURNS boolean
LANGUAGE sql STABLE
AS $$
    SELECT CASE
        WHEN pr.tipo = 'CUPON' THEN false
        WHEN pr.alcance = 'todo' THEN true
        WHEN pr.alcance = 'marca' THEN pr.marca_id IS NOT NULL AND p_marca_id = pr.marca_id
        WHEN pr.alcance = 'familia' THEN pr.familia_id IS NOT NULL AND p_familia_id = pr.familia_id
        ELSE EXISTS (SELECT 1 FROM promocion_producto pp WHERE pp.promocion_id = pr.id AND pp.producto_id = p_producto_id)
    END
$$;

-- -------------------------------------------------------------------------------------
-- sp_promo_descuento (FUNCTION): ahorro total en S/ que da la promoción a `cantidad`
--   unidades del producto (redondeo al céntimo, nunca más que el precio de las unidades).
-- -------------------------------------------------------------------------------------
CREATE FUNCTION sp_promo_descuento(pr promocion, p_producto_id integer, p_precio numeric, p_cantidad integer)
RETURNS numeric
LANGUAGE sql STABLE
AS $$
    SELECT greatest(0, least(round(t.d, 2), round(p_precio * p_cantidad, 2)))
    FROM (
        SELECT CASE pr.tipo
            WHEN 'PORCENTAJE' THEN p_precio * p_cantidad * coalesce(pr.valor, 0) / 100
            WHEN 'MONTO' THEN least(coalesce(pr.valor, 0), p_precio) * p_cantidad
            WHEN 'PRECIO_ESPECIAL' THEN (
                SELECT CASE WHEN e.especial IS NOT NULL AND e.especial < p_precio
                            THEN (p_precio - e.especial) * p_cantidad ELSE 0 END
                FROM (SELECT coalesce((SELECT pp.precio_especial FROM promocion_producto pp
                                       WHERE pp.promocion_id = pr.id AND pp.producto_id = p_producto_id
                                         AND pp.precio_especial IS NOT NULL), pr.valor) AS especial) e)
            WHEN 'NXM' THEN CASE WHEN coalesce(pr.lleva, 0) > coalesce(pr.paga, 0) AND coalesce(pr.paga, 0) >= 1
                                 THEN (p_cantidad / pr.lleva) * (pr.lleva - pr.paga) * p_precio ELSE 0 END
            WHEN 'SEGUNDA_UNIDAD' THEN (p_cantidad / 2) * p_precio * coalesce(pr.valor, 0) / 100
            WHEN 'VOLUMEN' THEN CASE WHEN p_cantidad >= coalesce(pr.lleva, 0)
                                     THEN p_precio * p_cantidad * coalesce(pr.valor, 0) / 100 ELSE 0 END
            ELSE 0
        END AS d
    ) t
$$;

-- La promoción que más ahorra a esa línea (producto + cantidad); ninguna si no ahorra nada.
CREATE FUNCTION sp_promo_mejor(p_producto producto, p_cantidad integer, p_canal text, p_momento timestamptz)
RETURNS TABLE (promocion_id integer, ahorro numeric)
LANGUAGE sql STABLE
AS $$
    SELECT x.id, x.ahorro
    FROM (
        SELECT pr.id, sp_promo_descuento(pr, p_producto.id, p_producto.precio, p_cantidad) AS ahorro
        FROM promocion pr
        WHERE sp_promo_vigente(pr, p_canal, p_momento)
          AND sp_promo_aplica(pr, p_producto.id, p_producto.marca_id, p_producto.categoria_id)
    ) x
    WHERE x.ahorro > 0
    ORDER BY x.ahorro DESC, x.id
    LIMIT 1
$$;

-- La promoción que se muestra en la tarjeta del producto: primero la que rebaja desde 1
-- unidad; si no hay, la que más ahorra por unidad llevando las unidades que pide.
CREATE FUNCTION sp_promo_destacada(p_producto producto, p_canal text, p_momento timestamptz)
RETURNS integer
LANGUAGE sql STABLE
AS $$
    SELECT pr.id
    FROM promocion pr
    CROSS JOIN LATERAL (SELECT greatest(coalesce(nullif(pr.lleva, 0), 1),
                                        CASE WHEN pr.tipo = 'SEGUNDA_UNIDAD' THEN 2 ELSE 1 END) AS n) u
    WHERE sp_promo_vigente(pr, p_canal, p_momento)
      AND sp_promo_aplica(pr, p_producto.id, p_producto.marca_id, p_producto.categoria_id)
    ORDER BY sp_promo_descuento(pr, p_producto.id, p_producto.precio, 1) > 0 DESC,
             sp_promo_descuento(pr, p_producto.id, p_producto.precio, u.n) / u.n DESC,
             pr.id
    LIMIT 1
$$;

-- Precio para la tienda: regular, de oferta (por 1 unidad), % de descuento y la promoción.
CREATE FUNCTION sp_precio_info(p_producto producto, p_canal text, p_momento timestamptz)
RETURNS jsonb
LANGUAGE sql STABLE
AS $$
    SELECT jsonb_build_object(
               'precio_regular', round(p_producto.precio, 2)::float8,
               'precio', (round(p_producto.precio, 2) - coalesce(sp_promo_descuento(pr, p_producto.id, p_producto.precio, 1), 0))::float8,
               'descuento_pct', CASE WHEN round(p_producto.precio, 2) <> 0 AND coalesce(sp_promo_descuento(pr, p_producto.id, p_producto.precio, 1), 0) > 0
                                     THEN round(sp_promo_descuento(pr, p_producto.id, p_producto.precio, 1) / round(p_producto.precio, 2) * 100)::integer
                                     ELSE 0 END,
               'promocion', CASE WHEN pr.id IS NULL THEN NULL ELSE jsonb_build_object(
                   'id', pr.id, 'nombre', pr.nombre, 'tipo', pr.tipo, 'etiqueta', sp_promo_etiqueta(pr),
                   'patrocinador', pr.patrocinador, 'fecha_fin', sp_iso(pr.fecha_fin), 'lleva', pr.lleva, 'paga', pr.paga) END)
    FROM (SELECT 1) AS uno
    LEFT JOIN promocion pr ON pr.id = sp_promo_destacada(p_producto, p_canal, p_momento)
$$;

-- Promoción para la tienda (banners y detalle de producto).
CREATE FUNCTION sp_promo_publica(pr promocion)
RETURNS jsonb
LANGUAGE sql IMMUTABLE
AS $$
    SELECT jsonb_build_object(
        'id', pr.id, 'nombre', pr.nombre, 'descripcion', pr.descripcion, 'tipo', pr.tipo,
        'etiqueta', sp_promo_etiqueta(pr), 'patrocinador', pr.patrocinador,
        'fecha_inicio', sp_iso(pr.fecha_inicio), 'fecha_fin', sp_iso(pr.fecha_fin),
        'alcance', pr.alcance, 'marca_id', pr.marca_id, 'familia_id', pr.familia_id)
$$;

-- -------------------------------------------------------------------------------------
-- sp_cupon_validar (FUNCTION): cupón vigente para el canal y con la compra mínima cubierta.
-- -------------------------------------------------------------------------------------
CREATE FUNCTION sp_cupon_validar(p_codigo text, p_total numeric, p_canal text, p_momento timestamptz)
RETURNS TABLE (id integer, codigo text, nombre text, valor numeric)
LANGUAGE plpgsql STABLE
AS $$
DECLARE
    v_codigo text := upper(coalesce(sp_limpio(p_codigo), ''));
    v record;
BEGIN
    SELECT pr.id, pr.codigo_cupon, pr.nombre, pr.valor, pr.monto_minimo, pr.canal,
           sp_promo_estado(pr, p_momento) AS estado
    INTO v FROM promocion pr WHERE pr.codigo_cupon = v_codigo AND pr.tipo = 'CUPON';
    IF v.id IS NULL OR v.estado <> 'vigente' OR v.canal NOT IN ('todos', p_canal) THEN
        PERFORM sp_error('cupon_invalido', 'El cupón no existe o ya no está vigente.', 400);
    END IF;
    IF v.monto_minimo IS NOT NULL AND p_total < v.monto_minimo THEN
        PERFORM sp_error('cupon_minimo', 'El cupón ' || v_codigo || ' aplica a compras desde S/ '
                         || to_char(v.monto_minimo, 'FM9999999990.00') || '.', 400);
    END IF;
    id := v.id; codigo := v.codigo_cupon; nombre := v.nombre; valor := v.valor;
    RETURN NEXT;
END
$$;

-- -------------------------------------------------------------------------------------
-- sp_cotizar (FUNCTION): precio de un carrito con las promociones vigentes del canal.
--   p_lineas: [{"producto_id": 1, "cantidad": 2}, ...] ya agrupadas y en orden.
--   El cupón (solo online) se aplica sobre el total ya rebajado por las promociones.
--   Devuelve las líneas (bruto, descuento, neto y promoción aplicada) y los totales.
-- -------------------------------------------------------------------------------------
CREATE FUNCTION sp_cotizar(p_lineas jsonb, p_canal text, p_cupon text, p_momento timestamptz)
RETURNS jsonb
LANGUAGE plpgsql STABLE
AS $$
DECLARE
    v_items jsonb;
    v_subtotal numeric;
    v_descuento numeric;
    v_total numeric;
    v_cupon record;
    v_cupon_json jsonb;
    v_desc_cupon numeric := 0;
BEGIN
    SELECT coalesce(jsonb_agg(jsonb_build_object(
               'producto_id', p.id, 'cantidad', l.cantidad,
               'bruto', round(p.precio * l.cantidad, 2),
               'descuento', coalesce(b.ahorro, 0),
               'neto', round(p.precio * l.cantidad, 2) - coalesce(b.ahorro, 0),
               'precio', p.precio, 'stock', p.stock,
               'promocion', CASE WHEN pr.id IS NULL THEN NULL ELSE jsonb_build_object(
                   'id', pr.id, 'nombre', pr.nombre, 'etiqueta', sp_promo_etiqueta(pr)) END
           ) ORDER BY l.orden), '[]'::jsonb),
           coalesce(sum(round(p.precio * l.cantidad, 2)), 0),
           coalesce(sum(coalesce(b.ahorro, 0)), 0)
    INTO v_items, v_subtotal, v_descuento
    FROM (SELECT t.orden, (t.e ->> 'producto_id')::integer AS producto_id, (t.e ->> 'cantidad')::integer AS cantidad
          FROM jsonb_array_elements(p_lineas) WITH ORDINALITY AS t(e, orden)) l
    JOIN producto p ON p.id = l.producto_id
    LEFT JOIN LATERAL sp_promo_mejor(p, l.cantidad, p_canal, p_momento) b ON true
    LEFT JOIN promocion pr ON pr.id = b.promocion_id;

    v_total := v_subtotal - v_descuento;
    IF coalesce(p_cupon, '') <> '' THEN
        SELECT c.id, c.codigo, c.nombre, c.valor INTO v_cupon FROM sp_cupon_validar(p_cupon, v_total, p_canal, p_momento) c;
        v_desc_cupon := round(v_total * v_cupon.valor / 100, 2);
        v_total := v_total - v_desc_cupon;
        v_cupon_json := jsonb_build_object('codigo', v_cupon.codigo, 'nombre', v_cupon.nombre,
                                           'valor', v_cupon.valor::float8, 'promocion_id', v_cupon.id);
    END IF;
    RETURN jsonb_build_object(
        'items', v_items, 'subtotal', v_subtotal, 'descuento', v_descuento,
        'descuento_cupon', v_desc_cupon, 'total', v_total, 'cupon', v_cupon_json);
END
$$;

-- Ítems del carrito de la CAJA: hasta 60 ítems; los que no son válidos se ignoran y las
-- cantidades del mismo producto se suman (en el orden en que aparecieron).
CREATE FUNCTION sp_lineas_caja(p_items jsonb)
RETURNS jsonb
LANGUAGE sql IMMUTABLE
AS $$
    SELECT coalesce(jsonb_agg(jsonb_build_object('producto_id', g.producto_id, 'cantidad', g.cantidad) ORDER BY g.orden), '[]'::jsonb)
    FROM (
        SELECT v.producto_id, sum(v.cantidad) AS cantidad, min(v.orden) AS orden
        FROM (
            SELECT t.orden, sp_json_entero(t.e -> 'producto_id') AS producto_id,
                   CASE WHEN NOT sp_json_verdad(t.e -> 'cantidad') THEN 0 ELSE sp_json_entero(t.e -> 'cantidad') END AS cantidad
            FROM jsonb_array_elements(CASE WHEN jsonb_typeof(p_items) = 'array' THEN p_items ELSE '[]'::jsonb END)
                 WITH ORDINALITY AS t(e, orden)
            WHERE t.orden <= 60 AND jsonb_typeof(t.e) = 'object'
        ) v
        WHERE v.producto_id IS NOT NULL AND v.cantidad > 0
        GROUP BY v.producto_id
    ) g
$$;

-- Cotización de la pantalla de caja (canal tienda) sin registrar nada.
CREATE FUNCTION sp_caja_cotizar(p_items jsonb)
RETURNS TABLE (cotizacion jsonb)
LANGUAGE sql STABLE
AS $$
    SELECT jsonb_build_object(
        'items', coalesce((SELECT jsonb_agg(jsonb_build_object(
                     'producto_id', (i ->> 'producto_id')::integer, 'cantidad', (i ->> 'cantidad')::integer,
                     'bruto', (i ->> 'bruto')::float8, 'descuento', (i ->> 'descuento')::float8,
                     'neto', (i ->> 'neto')::float8, 'promocion', i -> 'promocion') ORDER BY o)
                   FROM jsonb_array_elements(c -> 'items') WITH ORDINALITY AS x(i, o)), '[]'::jsonb),
        'subtotal', (c ->> 'subtotal')::float8,
        'descuento_promociones', (c ->> 'descuento')::float8,
        'total', (c ->> 'total')::float8)
    FROM (SELECT sp_cotizar(sp_lineas_caja(p_items), 'tienda', NULL, sp_ahora()) AS c) q
$$;

-- ----- Administración de promociones (solo Administrador) -----

-- Tipos de promoción, botones de atajo (2x1, 3x2...), canales, marcas y familias para el formulario.
CREATE FUNCTION sp_promo_catalogo()
RETURNS TABLE (tipos jsonb, presets jsonb, canales jsonb, marcas jsonb, familias jsonb)
LANGUAGE sql STABLE
AS $$
    SELECT jsonb_build_array(
               jsonb_build_object('codigo', 'PORCENTAJE', 'nombre', 'Descuento porcentual',
                                  'descripcion', 'Un porcentaje de descuento en cada unidad (por ejemplo -20 %).'),
               jsonb_build_object('codigo', 'MONTO', 'nombre', 'Descuento en soles',
                                  'descripcion', 'Un monto fijo menos en cada unidad (por ejemplo S/ 50 menos).'),
               jsonb_build_object('codigo', 'PRECIO_ESPECIAL', 'nombre', 'Precio especial',
                                  'descripcion', 'Un precio de oferta fijo para cada producto elegido.'),
               jsonb_build_object('codigo', 'NXM', 'nombre', 'Lleva N y paga M',
                                  'descripcion', 'Promociones 2x1, 3x2, 3x1 o 4x3: el cliente lleva más unidades y paga menos.'),
               jsonb_build_object('codigo', 'SEGUNDA_UNIDAD', 'nombre', 'Segunda unidad con descuento',
                                  'descripcion', 'La segunda unidad sale con un porcentaje de descuento (por ejemplo al 50 %).'),
               jsonb_build_object('codigo', 'VOLUMEN', 'nombre', 'Descuento por cantidad',
                                  'descripcion', 'Desde cierta cantidad de unidades, todas tienen un porcentaje de descuento.'),
               jsonb_build_object('codigo', 'CUPON', 'nombre', 'Cupón de descuento',
                                  'descripcion', 'Un código que el cliente ingresa en el carrito online para un % de descuento sobre su compra.')),
           jsonb_build_array(
               jsonb_build_object('id', '2x1', 'nombre', '2x1', 'tipo', 'NXM', 'lleva', 2, 'paga', 1, 'descripcion', 'Lleva 2 y paga 1.'),
               jsonb_build_object('id', '3x2', 'nombre', '3x2', 'tipo', 'NXM', 'lleva', 3, 'paga', 2, 'descripcion', 'Lleva 3 y paga 2.'),
               jsonb_build_object('id', '3x1', 'nombre', '3x1', 'tipo', 'NXM', 'lleva', 3, 'paga', 1, 'descripcion', 'Lleva 3 y paga 1.'),
               jsonb_build_object('id', '4x3', 'nombre', '4x3', 'tipo', 'NXM', 'lleva', 4, 'paga', 3, 'descripcion', 'Lleva 4 y paga 3.'),
               jsonb_build_object('id', 'porcentaje', 'nombre', 'Descuento %', 'tipo', 'PORCENTAJE',
                                  'descripcion', 'Un porcentaje de descuento en cada unidad (por ejemplo -20 %).'),
               jsonb_build_object('id', 'monto', 'nombre', 'Descuento en S/', 'tipo', 'MONTO',
                                  'descripcion', 'Un monto fijo menos en cada unidad (por ejemplo S/ 50 menos).'),
               jsonb_build_object('id', 'precio', 'nombre', 'Precio especial', 'tipo', 'PRECIO_ESPECIAL',
                                  'descripcion', 'Un precio de oferta fijo para cada producto elegido.'),
               jsonb_build_object('id', 'segunda', 'nombre', '2.ª unidad al X %', 'tipo', 'SEGUNDA_UNIDAD',
                                  'descripcion', 'La segunda unidad sale con un porcentaje de descuento (por ejemplo al 50 %).'),
               jsonb_build_object('id', 'volumen', 'nombre', 'Desde N unidades', 'tipo', 'VOLUMEN',
                                  'descripcion', 'Desde cierta cantidad de unidades, todas tienen un porcentaje de descuento.'),
               jsonb_build_object('id', 'cupon', 'nombre', 'Cupón online', 'tipo', 'CUPON',
                                  'descripcion', 'Un código que el cliente ingresa en el carrito online para un % de descuento sobre su compra.')),
           jsonb_build_array(
               jsonb_build_object('codigo', 'todos', 'nombre', 'Tienda online y cajas'),
               jsonb_build_object('codigo', 'online', 'nombre', 'Solo tienda online'),
               jsonb_build_object('codigo', 'tienda', 'nombre', 'Solo cajas de tienda')),
           coalesce((SELECT jsonb_agg(jsonb_build_object('id', m.id, 'nombre', m.nombre) ORDER BY m.nombre) FROM marca m), '[]'::jsonb),
           coalesce((SELECT jsonb_agg(jsonb_build_object('id', f.id, 'codigo', f.codigo, 'nombre', f.nombre) ORDER BY f.codigo)
                     FROM categoria f), '[]'::jsonb)
$$;

CREATE FUNCTION sp_promo_json(pr promocion, p_con_productos boolean, p_momento timestamptz)
RETURNS jsonb
LANGUAGE sql STABLE
AS $$
    SELECT jsonb_build_object(
               'id', pr.id, 'nombre', pr.nombre, 'descripcion', pr.descripcion, 'tipo', pr.tipo,
               'valor', pr.valor::float8, 'lleva', pr.lleva, 'paga', pr.paga, 'codigo_cupon', pr.codigo_cupon,
               'monto_minimo', pr.monto_minimo::float8, 'patrocinador', pr.patrocinador, 'alcance', pr.alcance,
               'marca_id', pr.marca_id, 'marca', (SELECT m.nombre FROM marca m WHERE m.id = pr.marca_id),
               'familia_id', pr.familia_id, 'familia', (SELECT f.nombre FROM categoria f WHERE f.id = pr.familia_id),
               'canal', pr.canal, 'fecha_inicio', sp_iso(pr.fecha_inicio), 'fecha_fin', sp_iso(pr.fecha_fin),
               'activa', pr.activa, 'destacada', pr.destacada, 'estado', sp_promo_estado(pr, p_momento),
               'etiqueta', sp_promo_etiqueta(pr),
               'cantidad_productos', (SELECT count(pp.producto_id) FROM promocion_producto pp WHERE pp.promocion_id = pr.id),
               'creado_por', sp_nombre_usuario(pr.creado_por_id))
           || CASE WHEN p_con_productos THEN jsonb_build_object('productos', coalesce((
                  SELECT jsonb_agg(jsonb_build_object(
                             'producto_id', pp.producto_id, 'sku', p.sku, 'nombre', p.nombre,
                             'precio', p.precio::float8, 'imagen_url', p.imagen_url,
                             'precio_especial', pp.precio_especial::float8) ORDER BY pp.producto_id)
                  FROM promocion_producto pp LEFT JOIN producto p ON p.id = pp.producto_id
                  WHERE pp.promocion_id = pr.id), '[]'::jsonb))
              ELSE '{}'::jsonb END
$$;

CREATE FUNCTION sp_promo_json_id(p_id integer, p_con_productos boolean)
RETURNS jsonb
LANGUAGE sql STABLE
AS $$
    SELECT sp_promo_json(pr, p_con_productos, sp_ahora()) FROM promocion pr WHERE pr.id = p_id
$$;

-- Listado ordenado por estado (vigentes primero) y fin de vigencia, con el resumen por estado.
CREATE FUNCTION sp_promociones_listar(p_estado text)
RETURNS TABLE (promociones jsonb, resumen jsonb)
LANGUAGE sql STABLE
AS $$
    WITH t AS (
        SELECT sp_promo_json(pr, false, sp_ahora()) AS j, sp_promo_estado(pr, sp_ahora()) AS estado, pr.fecha_fin, pr.id
        FROM promocion pr
    )
    SELECT coalesce((SELECT jsonb_agg(t.j ORDER BY CASE t.estado WHEN 'vigente' THEN 0 WHEN 'programada' THEN 1
                                                                 WHEN 'desactivada' THEN 2 WHEN 'vencida' THEN 3 ELSE 9 END,
                                                   t.fecha_fin, t.id)
                     FROM t WHERE coalesce(p_estado, '') = '' OR t.estado = p_estado), '[]'::jsonb),
           jsonb_build_object(
               'vigente', (SELECT count(t.id) FROM t WHERE t.estado = 'vigente'),
               'programada', (SELECT count(t.id) FROM t WHERE t.estado = 'programada'),
               'desactivada', (SELECT count(t.id) FROM t WHERE t.estado = 'desactivada'),
               'vencida', (SELECT count(t.id) FROM t WHERE t.estado = 'vencida'))
$$;

CREATE FUNCTION sp_promocion_obtener(p_id integer)
RETURNS TABLE (promocion jsonb)
LANGUAGE plpgsql STABLE
AS $$
BEGIN
    promocion := sp_promo_json_id(p_id, true);
    IF promocion IS NULL THEN
        PERFORM sp_error('promocion_no_encontrada', 'La promoción no existe.', 404);
    END IF;
    RETURN NEXT;
END
$$;

-- Importe del formulario de promociones ("Indique el porcentaje.", "... debe estar entre 1 y 90.").
CREATE FUNCTION sp_promo_importe(p_valor jsonb, p_campo text, p_minimo numeric, p_maximo numeric,
                                 p_minimo_txt text, p_maximo_txt text)
RETURNS numeric
LANGUAGE plpgsql IMMUTABLE
AS $$
DECLARE
    v numeric := round(sp_json_numero(p_valor), 2);
BEGIN
    IF v IS NULL THEN
        PERFORM sp_error('promocion_invalida', 'Indique ' || p_campo || '.', 400);
    END IF;
    IF v < p_minimo OR v > p_maximo THEN
        PERFORM sp_error('promocion_invalida', upper(left(p_campo, 1)) || substr(p_campo, 2)
                         || ' debe estar entre ' || p_minimo_txt || ' y ' || p_maximo_txt || '.', 400);
    END IF;
    RETURN v;
END
$$;

-- Fecha y hora ISO del formulario. Sin zona horaria se entiende hora de Lima.
CREATE FUNCTION sp_promo_fecha(p_valor jsonb, p_campo text, p_zona integer)
RETURNS timestamptz
LANGUAGE plpgsql STABLE
AS $$
DECLARE
    v text := CASE WHEN jsonb_typeof(p_valor) = 'string' THEN p_valor #>> '{}' ELSE '' END;
BEGIN
    IF v ~ '^\d{4}-\d{2}-\d{2}([T ]\d{2}:\d{2}(:\d{2}(\.\d{1,6})?)?)?$' THEN
        RETURN (v::timestamp - make_interval(hours => p_zona)) AT TIME ZONE 'UTC';
    ELSIF v ~ '^\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}(:\d{2}(\.\d{1,6})?)?(Z|[+-]\d{2}:?\d{2})$' THEN
        RETURN v::timestamptz;
    END IF;
    PERFORM sp_error('promocion_invalida', 'La fecha de ' || p_campo || ' no es válida.', 400);
EXCEPTION WHEN invalid_datetime_format OR datetime_field_overflow THEN
    PERFORM sp_error('promocion_invalida', 'La fecha de ' || p_campo || ' no es válida.', 400);
END
$$;

-- -------------------------------------------------------------------------------------
-- sp_promocion_guardar (PROCEDURE): alta (p_id NULL) o edición de una promoción.
--   p_datos = el formulario completo en JSON. Valida según el tipo, fija canal y alcance,
--   reemplaza la lista de productos (por conjuntos) y devuelve la promoción en JSON.
-- -------------------------------------------------------------------------------------
CREATE PROCEDURE sp_promocion_guardar(
    INOUT p_id integer, p_datos jsonb, p_usuario_id integer, p_cfg jsonb,
    INOUT p_promocion jsonb DEFAULT NULL
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_actual text;
    v_tipo text;
    v_nombre text := btrim(coalesce(p_datos ->> 'nombre', ''), E' \t\n\r\f\v');
    v_valor numeric;
    v_lleva integer;
    v_paga integer;
    v_cupon text;
    v_minimo numeric;
    v_canal text := coalesce(nullif(p_datos ->> 'canal', ''), 'todos');
    v_alcance text;
    v_marca integer;
    v_familia integer;
    v_productos jsonb := '[]'::jsonb;
    v_item record;
    v_ini timestamptz;
    v_fin timestamptz;
    v_otro text;
BEGIN
    IF p_id IS NOT NULL THEN
        SELECT pr.tipo INTO v_actual FROM promocion pr WHERE pr.id = p_id FOR UPDATE;
        IF NOT FOUND THEN
            PERFORM sp_error('promocion_no_encontrada', 'La promoción no existe.', 404);
        END IF;
    END IF;
    v_tipo := upper(coalesce(CASE WHEN sp_json_verdad(p_datos -> 'tipo') THEN p_datos ->> 'tipo' END, v_actual, ''));
    IF v_tipo NOT IN ('PORCENTAJE', 'MONTO', 'PRECIO_ESPECIAL', 'NXM', 'SEGUNDA_UNIDAD', 'VOLUMEN', 'CUPON') THEN
        PERFORM sp_error('promocion_invalida', 'Elija un tipo de promoción válido.', 400);
    END IF;
    IF length(v_nombre) < 3 THEN
        PERFORM sp_error('promocion_invalida', 'El nombre de la promoción debe tener al menos 3 caracteres.', 400);
    END IF;

    -- Valores según el tipo.
    IF v_tipo IN ('PORCENTAJE', 'SEGUNDA_UNIDAD', 'VOLUMEN', 'CUPON') THEN
        v_valor := sp_promo_importe(p_datos -> 'valor', 'el porcentaje', 1, 90, '1', '90');
    ELSIF v_tipo = 'MONTO' THEN
        v_valor := sp_promo_importe(p_datos -> 'valor', 'el monto de descuento', 1, 10000, '1', '10000');
    END IF;
    IF v_tipo = 'NXM' THEN
        v_lleva := sp_json_entero(p_datos -> 'lleva');
        v_paga := sp_json_entero(p_datos -> 'paga');
        IF v_lleva IS NULL OR v_paga IS NULL THEN
            PERFORM sp_error('promocion_invalida', 'Indique cuántas unidades lleva y cuántas paga.', 400);
        END IF;
        IF NOT (v_lleva BETWEEN 2 AND 10 AND v_paga >= 1 AND v_paga < v_lleva) THEN
            PERFORM sp_error('promocion_invalida', 'En ''lleva N y paga M'', N va de 2 a 10 y M debe ser menor que N.', 400);
        END IF;
    END IF;
    IF v_tipo = 'VOLUMEN' THEN
        v_lleva := coalesce(sp_json_entero(p_datos -> 'lleva'), 0);
        IF NOT v_lleva BETWEEN 2 AND 50 THEN
            PERFORM sp_error('promocion_invalida', 'Indique desde cuántas unidades aplica (2 a 50).', 400);
        END IF;
    END IF;
    IF v_tipo = 'CUPON' THEN
        v_cupon := upper(btrim(coalesce(p_datos ->> 'codigo_cupon', ''), E' \t\n\r\f\v'));
        IF v_cupon = '' OR replace(v_cupon, '-', '') !~ '^[[:alnum:]]+$' OR length(v_cupon) NOT BETWEEN 4 AND 30 THEN
            PERFORM sp_error('promocion_invalida', 'El código del cupón debe tener de 4 a 30 letras o números.', 400);
        END IF;
        SELECT pr.nombre INTO v_otro FROM promocion pr WHERE pr.codigo_cupon = v_cupon AND pr.id <> coalesce(p_id, 0) LIMIT 1;
        IF v_otro IS NOT NULL THEN
            PERFORM sp_error('promocion_invalida', 'El código ' || v_cupon || ' ya lo usa la promoción ''' || v_otro || '''.', 409);
        END IF;
        IF coalesce(p_datos ->> 'monto_minimo', '') <> '' THEN
            v_minimo := sp_promo_importe(p_datos -> 'monto_minimo', 'la compra mínima', 0, 100000, '0', '100000');
        END IF;
    END IF;

    -- Canal y alcance.
    IF v_canal NOT IN ('todos', 'online', 'tienda') THEN
        PERFORM sp_error('promocion_invalida', 'Canal no válido.', 400);
    END IF;
    IF v_tipo = 'CUPON' THEN
        v_canal := 'online';
        v_alcance := 'todo';
    ELSE
        v_alcance := coalesce(nullif(p_datos ->> 'alcance', ''), 'productos');
    END IF;
    IF v_alcance NOT IN ('productos', 'marca', 'familia', 'todo') THEN
        PERFORM sp_error('promocion_invalida', 'Indique a qué productos aplica.', 400);
    END IF;
    IF v_tipo = 'PRECIO_ESPECIAL' AND v_alcance <> 'productos' THEN
        PERFORM sp_error('promocion_invalida', 'El precio especial se define producto por producto.', 400);
    END IF;
    IF v_alcance = 'marca' THEN
        SELECT m.id INTO v_marca FROM marca m WHERE m.id = sp_json_entero(p_datos -> 'marca_id');
        IF v_marca IS NULL THEN
            PERFORM sp_error('promocion_invalida', 'Elija la marca.', 400);
        END IF;
    END IF;
    IF v_alcance = 'familia' THEN
        SELECT f.id INTO v_familia FROM categoria f WHERE f.id = sp_json_entero(p_datos -> 'familia_id');
        IF v_familia IS NULL THEN
            PERFORM sp_error('promocion_invalida', 'Elija la familia.', 400);
        END IF;
    END IF;

    -- Productos elegidos (con su precio especial), revisados por conjuntos en el orden recibido:
    -- el primero que no existe (o con precio especial fuera de rango) detiene el registro.
    IF v_alcance = 'productos' THEN
        DROP TABLE IF EXISTS tmp_promo_producto;
        CREATE TEMP TABLE tmp_promo_producto ON COMMIT DROP AS
        SELECT t.orden, CASE WHEN jsonb_typeof(t.e) = 'object' THEN t.e -> 'producto_id' ELSE t.e END AS ref,
               CASE WHEN jsonb_typeof(t.e) = 'object' THEN t.e -> 'precio_especial' END AS especial,
               p.id, p.sku, p.precio
        FROM jsonb_array_elements(CASE WHEN jsonb_typeof(p_datos -> 'productos') = 'array'
                                       THEN p_datos -> 'productos' ELSE '[]'::jsonb END) WITH ORDINALITY AS t(e, orden)
        LEFT JOIN producto p ON p.id = sp_json_entero(CASE WHEN jsonb_typeof(t.e) = 'object' THEN t.e -> 'producto_id' ELSE t.e END);

        SELECT x.ref INTO v_item FROM tmp_promo_producto x WHERE x.id IS NULL ORDER BY x.orden LIMIT 1;
        IF FOUND THEN
            PERFORM sp_error('promocion_invalida', 'El producto ' || sp_json_txt(v_item.ref) || ' no existe.', 400);
        END IF;
        IF v_tipo = 'PRECIO_ESPECIAL' THEN
            PERFORM sp_promo_importe(x.especial, 'el precio especial de ' || coalesce(x.sku, 'None'), 0.10,
                                     x.precio - 0.01, '0.10', (x.precio - 0.01)::text)
            FROM (SELECT y.especial, y.sku, y.precio FROM tmp_promo_producto y
                  WHERE round(sp_json_numero(y.especial), 2) IS NULL
                     OR round(sp_json_numero(y.especial), 2) NOT BETWEEN 0.10 AND y.precio - 0.01
                  ORDER BY y.orden LIMIT 1) x;
        END IF;
        SELECT coalesce(jsonb_agg(jsonb_build_object(
                   'producto_id', x.id,
                   'precio_especial', CASE WHEN v_tipo = 'PRECIO_ESPECIAL' THEN round(sp_json_numero(x.especial), 2) END)
                   ORDER BY x.orden), '[]'::jsonb)
        INTO v_productos
        FROM tmp_promo_producto x;
        DROP TABLE tmp_promo_producto;
        IF jsonb_array_length(v_productos) = 0 THEN
            PERFORM sp_error('promocion_invalida', 'Agregue al menos un producto a la promoción.', 400);
        END IF;
    END IF;

    -- Vigencia (máximo un año).
    v_ini := sp_promo_fecha(p_datos -> 'fecha_inicio', 'inicio', sp_zona(p_cfg));
    v_fin := sp_promo_fecha(p_datos -> 'fecha_fin', 'fin', sp_zona(p_cfg));
    IF v_fin <= v_ini THEN
        PERFORM sp_error('promocion_invalida', 'La fecha de fin debe ser posterior a la de inicio.', 400);
    END IF;
    IF floor(extract(epoch FROM v_fin - v_ini) / 86400) > 366 THEN
        PERFORM sp_error('promocion_invalida', 'Una promoción puede durar como máximo un año.', 400);
    END IF;

    IF p_id IS NULL THEN
        INSERT INTO promocion (
            nombre, descripcion, tipo, valor, lleva, paga, codigo_cupon, monto_minimo, patrocinador, alcance,
            marca_id, familia_id, canal, fecha_inicio, fecha_fin, activa, destacada, creado_por_id, creado_en
        )
        VALUES (
            left(v_nombre, 120), sp_limpio(p_datos ->> 'descripcion', 300), v_tipo, v_valor, v_lleva, v_paga, v_cupon,
            v_minimo, sp_limpio(p_datos ->> 'patrocinador', 80), v_alcance, v_marca, v_familia, v_canal, v_ini, v_fin,
            true, sp_json_verdad(p_datos -> 'destacada'), p_usuario_id, sp_ahora()
        )
        RETURNING id INTO p_id;
    ELSE
        UPDATE promocion SET
            nombre = left(v_nombre, 120), descripcion = sp_limpio(p_datos ->> 'descripcion', 300), tipo = v_tipo,
            valor = v_valor, lleva = v_lleva, paga = v_paga, codigo_cupon = v_cupon, monto_minimo = v_minimo,
            patrocinador = sp_limpio(p_datos ->> 'patrocinador', 80), alcance = v_alcance, marca_id = v_marca,
            familia_id = v_familia, canal = v_canal, fecha_inicio = v_ini, fecha_fin = v_fin,
            destacada = sp_json_verdad(p_datos -> 'destacada')
        WHERE id = p_id;
    END IF;

    -- Productos de la promoción: se reemplaza la lista completa (un producto repetido cuenta una vez).
    DELETE FROM promocion_producto WHERE promocion_id = p_id;
    INSERT INTO promocion_producto (promocion_id, producto_id, precio_especial)
    SELECT DISTINCT ON ((e ->> 'producto_id')::integer) p_id, (e ->> 'producto_id')::integer, (e ->> 'precio_especial')::numeric
    FROM jsonb_array_elements(v_productos) e
    ORDER BY (e ->> 'producto_id')::integer;

    p_promocion := sp_promo_json_id(p_id, true);
END
$$;

-- sp_promocion_estado (PROCEDURE): activa o desactiva una promoción.
CREATE PROCEDURE sp_promocion_estado(p_id integer, p_activa boolean, INOUT p_promocion jsonb DEFAULT NULL)
LANGUAGE plpgsql
AS $$
BEGIN
    UPDATE promocion SET activa = p_activa WHERE id = p_id;
    IF NOT FOUND THEN
        PERFORM sp_error('promocion_no_encontrada', 'La promoción no existe.', 404);
    END IF;
    p_promocion := sp_promo_json_id(p_id, false);
END
$$;

-- Buscador de productos para armar la promoción.
CREATE FUNCTION sp_promo_productos(p_q text, p_marca integer, p_familia integer)
RETURNS TABLE (producto jsonb)
LANGUAGE sql STABLE
AS $$
    SELECT jsonb_build_object('id', p.id, 'sku', p.sku, 'nombre', p.nombre, 'precio', p.precio::float8,
                              'marca', m.nombre, 'stock', p.stock, 'imagen_url', p.imagen_url)
    FROM producto p LEFT JOIN marca m ON m.id = p.marca_id
    WHERE p.activo
      AND (sp_limpio(p_q) IS NULL OR p.nombre ILIKE sp_like(p_q, 100) OR p.sku ILIKE sp_like(p_q, 100)
           OR p.codigo ILIKE sp_like(p_q, 100))
      AND (coalesce(p_marca, 0) = 0 OR p.marca_id = p_marca)
      AND (coalesce(p_familia, 0) = 0 OR p.categoria_id = p_familia)
    ORDER BY p.nombre
    LIMIT 40
$$;


-- =====================================================================================
-- 5. Autorizaciones con PIN de supervisor
--
--    Como en las cajas de supermercado: el cajero necesita algo restringido (anular una
--    venta, retirar efectivo, cerrar con diferencia...) y el supervisor escribe su PIN en
--    la misma pantalla. Si el PIN es correcto se entrega un token de UN SOLO USO, válido
--    PIN_TOKEN_SEGUNDOS y solo para esa acción (y esa venta, si aplica). Todo intento,
--    aprobado o fallido, queda en la tabla autorizacion (bitácora).
--    En Python quedan: comprobar el PIN contra su hash y generar el token aleatorio; aquí
--    solo se guarda la huella SHA-256 del token.
-- =====================================================================================

-- Acciones y motivos que se pueden autorizar (catálogo de la pantalla y validación).
CREATE FUNCTION sp_aut_catalogo()
RETURNS TABLE (acciones jsonb, motivos jsonb)
LANGUAGE sql IMMUTABLE
AS $$
    SELECT jsonb_build_array(
               jsonb_build_object('codigo', 'ANULAR_ITEM', 'nombre', 'Retirar un producto del carrito'),
               jsonb_build_object('codigo', 'VACIAR_CARRITO', 'nombre', 'Cancelar la venta en curso'),
               jsonb_build_object('codigo', 'ANULAR_VENTA', 'nombre', 'Anular una venta ya cobrada'),
               jsonb_build_object('codigo', 'RETIRO_EFECTIVO', 'nombre', 'Retiro parcial de efectivo'),
               jsonb_build_object('codigo', 'CIERRE_DIFERENCIA', 'nombre', 'Cerrar caja con diferencia'),
               jsonb_build_object('codigo', 'REIMPRESION', 'nombre', 'Reimprimir un comprobante'),
               jsonb_build_object('codigo', 'DEVOLUCION', 'nombre', 'Devolución de productos con nota de crédito')),
           jsonb_build_array(
               jsonb_build_object('codigo', 'error_digitacion', 'nombre', 'Error de digitación'),
               jsonb_build_object('codigo', 'cliente_desiste', 'nombre', 'El cliente desiste'),
               jsonb_build_object('codigo', 'producto_danado', 'nombre', 'Producto dañado o con falla'),
               jsonb_build_object('codigo', 'precio_incorrecto', 'nombre', 'Precio incorrecto en góndola'),
               jsonb_build_object('codigo', 'pago_rechazado', 'nombre', 'Pago rechazado o incompleto'),
               jsonb_build_object('codigo', 'promocion', 'nombre', 'Promoción o compensación al cliente'),
               jsonb_build_object('codigo', 'exceso_efectivo', 'nombre', 'Exceso de efectivo en gaveta'),
               jsonb_build_object('codigo', 'error_cobro', 'nombre', 'Error en el cobro o en el vuelto'),
               jsonb_build_object('codigo', 'solicitud_cliente', 'nombre', 'Solicitud del cliente'),
               jsonb_build_object('codigo', 'otro', 'nombre', 'Otro'))
$$;

-- Nombre de una acción (para los mensajes).
CREATE FUNCTION sp_aut_accion_nombre(p_accion text)
RETURNS text
LANGUAGE sql IMMUTABLE
AS $$
    SELECT coalesce((SELECT a ->> 'nombre' FROM sp_aut_catalogo() c, jsonb_array_elements(c.acciones) a
                     WHERE a ->> 'codigo' = p_accion), p_accion)
$$;

-- Caja abierta del usuario (o NULL).
CREATE FUNCTION sp_caja_abierta_id(p_usuario_id integer)
RETURNS integer
LANGUAGE sql STABLE
AS $$
    SELECT c.id FROM caja c WHERE c.usuario_id = p_usuario_id AND c.estado = 'abierta' ORDER BY c.id LIMIT 1
$$;

CREATE FUNCTION sp_autorizacion_json(a autorizacion)
RETURNS jsonb
LANGUAGE sql STABLE
AS $$
    SELECT jsonb_build_object(
        'id', a.id, 'accion', a.accion,
        'solicitante_nombre', sp_nombre_usuario(a.solicitante_id),
        'supervisor_nombre', sp_nombre_usuario(a.supervisor_id),
        'caja_id', a.caja_id,
        'venta_codigo', (SELECT v.codigo FROM venta v WHERE v.id = a.venta_id),
        'monto', a.monto::float8, 'motivo', a.motivo, 'comentario', a.comentario, 'detalle', a.detalle,
        'resultado', a.resultado, 'usada', a.usada, 'fecha', sp_iso(a.fecha))
$$;

-- Supervisores activos que pueden autorizar (con caja.autorizar), sin incluir a quien pide.
-- Primero los Supervisores de Caja, luego los administradores; primero los que tienen PIN.
CREATE FUNCTION sp_supervisores(p_usuario_id integer)
RETURNS TABLE (supervisor jsonb)
LANGUAGE sql STABLE
AS $$
    SELECT jsonb_build_object('id', s.id, 'nombre', s.nombre, 'tiene_pin', s.tiene_pin, 'rol', s.rol)
    FROM (
        SELECT u.id, btrim(u.nombres || ' ' || u.apellido_paterno || ' ' || u.apellido_materno) AS nombre,
               coalesce(u.pin_hash, '') <> '' AS tiene_pin,
               coalesce((SELECT r.nombre FROM usuario_rol ur JOIN rol r ON r.id = ur.rol_id
                         WHERE ur.usuario_id = u.id AND NOT r.es_admin AND sp_rol_tiene(r.id, 'caja.autorizar')
                         ORDER BY r.id LIMIT 1), 'Administrador') AS rol
        FROM usuario u
        WHERE u.estado = 'activo' AND u.id <> p_usuario_id AND sp_usuario_tiene(u.id, 'caja.autorizar')
    ) s
    ORDER BY s.rol = 'Administrador', NOT s.tiene_pin, s.nombre COLLATE "C"
$$;

-- -------------------------------------------------------------------------------------
-- sp_autorizacion_preparar (FUNCTION): valida la solicitud antes de comprobar el PIN y
--   entrega el hash del PIN del supervisor (el backend lo compara con werkzeug).
-- -------------------------------------------------------------------------------------
CREATE FUNCTION sp_autorizacion_preparar(p_solicitante_id integer, p_datos jsonb)
RETURNS TABLE (supervisor_id integer, supervisor_nombres text, pin_hash text, caja_id integer,
               accion text, motivo text, comentario text, detalle text, venta_id integer, monto numeric)
LANGUAGE plpgsql STABLE
AS $$
DECLARE
    v_catalogo record;
    v_sup record;
BEGIN
    SELECT c.acciones, c.motivos INTO v_catalogo FROM sp_aut_catalogo() c;
    caja_id := sp_caja_abierta_id(p_solicitante_id);
    -- Reimpresión y devolución online no mueven efectivo de la gaveta: no exigen caja abierta.
    IF caja_id IS NULL AND upper(coalesce(p_datos ->> 'accion', '')) NOT IN ('REIMPRESION', 'DEVOLUCION') THEN
        PERFORM sp_error('caja_cerrada', 'Debe tener su caja abierta para solicitar autorizaciones.', 409);
    END IF;
    accion := upper(btrim(coalesce(p_datos ->> 'accion', ''), E' \t\n\r\f\v'));
    IF NOT v_catalogo.acciones @> jsonb_build_array(jsonb_build_object('codigo', accion)) THEN
        PERFORM sp_error('accion_invalida', 'La acción a autorizar no es válida.', 400);
    END IF;
    motivo := btrim(coalesce(p_datos ->> 'motivo', ''), E' \t\n\r\f\v');
    IF NOT v_catalogo.motivos @> jsonb_build_array(jsonb_build_object('codigo', motivo)) THEN
        PERFORM sp_error('motivo_requerido', 'Seleccione el motivo de la autorización.', 400);
    END IF;
    comentario := sp_limpio(p_datos ->> 'comentario', 240);
    IF motivo = 'otro' AND comentario IS NULL THEN
        PERFORM sp_error('comentario_requerido', 'Describa el motivo en el comentario.', 400);
    END IF;

    supervisor_id := sp_json_entero(p_datos -> 'supervisor_id');
    IF supervisor_id IS NULL THEN
        PERFORM sp_error('supervisor_requerido', 'Seleccione al supervisor que autoriza.', 400);
    END IF;
    SELECT u.id, u.nombres, u.estado, u.pin_hash INTO v_sup FROM usuario u WHERE u.id = supervisor_id;
    IF v_sup.id IS NULL OR v_sup.estado <> 'activo' OR NOT sp_usuario_tiene(v_sup.id, 'caja.autorizar') THEN
        PERFORM sp_error('supervisor_invalido', 'El usuario seleccionado no puede autorizar.', 403);
    END IF;
    IF v_sup.id = p_solicitante_id THEN
        PERFORM sp_error('autoautorizacion', 'No puede autorizar sus propias operaciones. Llame a otro supervisor.', 403);
    END IF;
    IF coalesce(v_sup.pin_hash, '') = '' THEN
        PERFORM sp_error('pin_no_configurado',
            v_sup.nombres || ' aún no configura su PIN (Mi cuenta > PIN de autorización).', 409);
    END IF;

    IF coalesce(p_datos ->> 'venta_id', '') <> '' THEN
        venta_id := sp_json_entero(p_datos -> 'venta_id');
        IF venta_id IS NULL THEN
            PERFORM sp_error('venta_invalida', 'La venta indicada no es válida.', 400);
        END IF;
    END IF;
    IF coalesce(p_datos ->> 'monto', '') <> '' THEN
        monto := round(sp_json_numero(p_datos -> 'monto'), 2);
        IF monto IS NULL THEN
            PERFORM sp_error('monto_invalido', 'El monto de la autorización no es válido.', 400);
        END IF;
    END IF;
    detalle := sp_limpio(p_datos ->> 'detalle', 240);
    supervisor_nombres := v_sup.nombres;
    pin_hash := v_sup.pin_hash;
    RETURN NEXT;
END
$$;

-- -------------------------------------------------------------------------------------
-- sp_autorizacion_registrar (PROCEDURE): registra el intento en la bitácora.
--   p_formato_ok / p_pin_ok los calcula el backend (formato de 6 dígitos y hash del PIN).
--   Reglas: PIN bloqueado (PIN_MINUTOS_BLOQUEO) tras PIN_MAX_INTENTOS fallidos; aprobado
--   = token de un solo uso (p_token_hash) que vence en PIN_TOKEN_SEGUNDOS; las acciones
--   inmediatas (retirar un ítem, vaciar el carrito, reimprimir) quedan usadas al instante.
--   El intento fallido se guarda Y responde error: sale en p_error (error diferido).
-- -------------------------------------------------------------------------------------
CREATE PROCEDURE sp_autorizacion_registrar(
    p_solicitante_id integer, p_datos jsonb, p_formato_ok boolean, p_pin_ok boolean, p_token_hash text, p_cfg jsonb,
    INOUT p_error jsonb DEFAULT NULL,
    INOUT p_autorizacion jsonb DEFAULT NULL,
    INOUT p_con_token boolean DEFAULT NULL,
    INOUT p_expira text DEFAULT NULL
)
LANGUAGE plpgsql
AS $$
DECLARE
    s record;
    v_sup record;
    v_resultado text;
    v_inmediata boolean;
    v_max integer := sp_cfg_num(p_cfg, 'pin_max_intentos', 3);
    v_minutos integer := sp_cfg_num(p_cfg, 'pin_minutos_bloqueo', 5);
    v_restantes integer;
    v_id integer;
BEGIN
    p_error := NULL; p_autorizacion := NULL; p_con_token := false; p_expira := NULL;
    SELECT x.supervisor_id, x.supervisor_nombres, x.caja_id, x.accion, x.motivo, x.comentario, x.detalle, x.venta_id, x.monto
    INTO s FROM sp_autorizacion_preparar(p_solicitante_id, p_datos) x;
    -- La fila del supervisor se bloquea: los intentos simultáneos se cuentan bien.
    SELECT u.pin_intentos, u.pin_bloqueado_hasta INTO v_sup FROM usuario u WHERE u.id = s.supervisor_id FOR UPDATE;
    v_inmediata := s.accion IN ('ANULAR_ITEM', 'VACIAR_CARRITO', 'REIMPRESION');

    IF v_sup.pin_bloqueado_hasta IS NOT NULL AND v_sup.pin_bloqueado_hasta > sp_ahora() THEN
        v_resultado := 'bloqueado';
        p_error := sp_error_json('pin_bloqueado', 'El PIN de ' || s.supervisor_nombres
            || ' está bloqueado por intentos fallidos. Intente en '
            || greatest(1, floor(extract(epoch FROM v_sup.pin_bloqueado_hasta - sp_ahora()) / 60)::integer + 1) || ' min.', 423);
    ELSIF NOT p_formato_ok THEN
        PERFORM sp_error('pin_invalido', 'El PIN debe tener 6 dígitos.', 400);
    ELSIF NOT p_pin_ok THEN
        v_resultado := 'pin_invalido';
        v_restantes := v_max - (coalesce(v_sup.pin_intentos, 0) + 1);
        IF v_restantes <= 0 THEN
            UPDATE usuario SET pin_intentos = 0, pin_bloqueado_hasta = sp_ahora() + make_interval(mins => v_minutos)
            WHERE id = s.supervisor_id;
            p_error := sp_error_json('pin_bloqueado', 'PIN incorrecto. El PIN de ' || s.supervisor_nombres
                || ' se bloqueó ' || v_minutos || ' minutos.', 423);
        ELSE
            UPDATE usuario SET pin_intentos = coalesce(pin_intentos, 0) + 1 WHERE id = s.supervisor_id;
            p_error := sp_error_json('pin_incorrecto', 'PIN incorrecto. Queda' || CASE WHEN v_restantes > 1 THEN 'n' ELSE '' END
                || ' ' || v_restantes || ' intento' || CASE WHEN v_restantes > 1 THEN 's' ELSE '' END || '.', 401);
        END IF;
    ELSE
        v_resultado := 'aprobada';
        UPDATE usuario SET pin_intentos = 0, pin_bloqueado_hasta = NULL WHERE id = s.supervisor_id;
    END IF;

    INSERT INTO autorizacion (
        accion, solicitante_id, supervisor_id, caja_id, venta_id, monto, motivo, comentario, detalle,
        resultado, token_hash, usada, expira_en, fecha
    )
    VALUES (
        s.accion, p_solicitante_id, s.supervisor_id, s.caja_id, s.venta_id, s.monto, s.motivo, s.comentario, s.detalle,
        v_resultado,
        CASE WHEN v_resultado = 'aprobada' AND NOT v_inmediata THEN p_token_hash END,
        v_resultado = 'aprobada' AND v_inmediata,
        CASE WHEN v_resultado = 'aprobada' AND NOT v_inmediata
             THEN sp_ahora() + make_interval(secs => sp_cfg_num(p_cfg, 'pin_token_segundos', 90)) END,
        sp_ahora()
    )
    RETURNING id INTO v_id;

    SELECT sp_autorizacion_json(a), sp_iso(a.expira_en) INTO p_autorizacion, p_expira FROM autorizacion a WHERE a.id = v_id;
    p_con_token := v_resultado = 'aprobada' AND NOT v_inmediata;
END
$$;

-- -------------------------------------------------------------------------------------
-- sp_autorizacion_consumir (PROCEDURE): marca como usado un token vigente para la acción.
--   Lo llaman los procedimientos de la acción (anular, retirar, cerrar, devolver) dentro
--   de SU transacción: si la acción falla, el token vuelve a quedar disponible.
-- -------------------------------------------------------------------------------------
CREATE PROCEDURE sp_autorizacion_consumir(
    p_token_hash text, p_accion text, p_solicitante_id integer, p_venta_id integer, p_monto numeric,
    INOUT p_id integer DEFAULT NULL, INOUT p_supervisor_id integer DEFAULT NULL, INOUT p_comentario text DEFAULT NULL
)
LANGUAGE plpgsql
AS $$
DECLARE
    r record;
BEGIN
    IF p_token_hash IS NULL THEN
        PERFORM sp_error('autorizacion_requerida',
            'Esta acción requiere la autorización de un supervisor (' || sp_aut_accion_nombre(p_accion) || ').', 403);
    END IF;
    SELECT a.id, a.accion, a.solicitante_id, a.supervisor_id, a.venta_id, a.monto, a.usada, a.expira_en, a.comentario
    INTO r FROM autorizacion a
    WHERE a.token_hash = p_token_hash AND a.resultado = 'aprobada'
    ORDER BY a.id LIMIT 1
    FOR UPDATE;
    IF r.id IS NULL OR r.usada THEN
        PERFORM sp_error('autorizacion_invalida', 'La autorización no es válida o ya fue usada. Solicítela de nuevo.', 403);
    END IF;
    IF r.accion <> p_accion OR r.solicitante_id IS DISTINCT FROM p_solicitante_id THEN
        PERFORM sp_error('autorizacion_invalida', 'La autorización corresponde a otra operación.', 403);
    END IF;
    IF p_venta_id IS NOT NULL AND r.venta_id IS NOT NULL AND r.venta_id <> p_venta_id THEN
        PERFORM sp_error('autorizacion_invalida', 'La autorización corresponde a otra venta.', 403);
    END IF;
    IF r.expira_en < sp_ahora() THEN
        PERFORM sp_error('autorizacion_vencida', 'La autorización venció. Pida al supervisor que ingrese su PIN otra vez.', 403);
    END IF;
    IF p_monto IS NOT NULL AND r.monto IS NOT NULL AND p_monto > r.monto THEN
        PERFORM sp_error('autorizacion_invalida',
            'El supervisor autorizó hasta S/ ' || r.monto || '; el monto solicitado es mayor.', 403);
    END IF;
    UPDATE autorizacion SET usada = true, venta_id = coalesce(venta_id, p_venta_id) WHERE id = r.id;
    p_id := r.id;
    p_supervisor_id := r.supervisor_id;
    p_comentario := r.comentario;
END
$$;

-- Bitácora de autorizaciones para el supervisor (las 300 más recientes del filtro).
CREATE FUNCTION sp_autorizaciones_listar(p_desde text, p_hasta text, p_caja_id integer, p_resultado text, p_cfg jsonb)
RETURNS TABLE (autorizacion jsonb)
LANGUAGE sql STABLE
AS $$
    SELECT sp_autorizacion_json(a)
    FROM autorizacion a, sp_rango(p_desde, p_hasta, sp_zona(p_cfg)) r
    WHERE (r.inicio IS NULL OR a.fecha >= r.inicio)
      AND (r.fin IS NULL OR a.fecha < r.fin)
      AND (coalesce(p_caja_id, 0) = 0 OR a.caja_id = p_caja_id)
      AND (coalesce(p_resultado, '') = '' OR a.resultado = p_resultado)
    ORDER BY a.fecha DESC, a.id DESC
    LIMIT 300
$$;


-- =====================================================================================
-- 6. Caja: apertura, retiros (sangrías), arqueo ciego y cierre
--
--    El cajero abre su caja con un fondo inicial, cobra sus ventas en ella y al terminar
--    el turno la cierra con un arqueo: cuenta el efectivo por denominación y declara lo
--    que marcan el POS y las apps (Yape, Plin). La base de datos calcula lo esperado y la
--    diferencia. Cuadre ciego: mientras la caja está abierta el cajero no ve cuánto
--    efectivo debería tener (así cuenta lo que realmente hay).
-- =====================================================================================

-- Billetes y monedas del sol usados en el arqueo.
CREATE FUNCTION sp_denominaciones()
RETURNS text[]
LANGUAGE sql IMMUTABLE
AS $$
    SELECT ARRAY['200', '100', '50', '20', '10', '5', '2', '1', '0.50', '0.20', '0.10']
$$;

-- Lo que se cobró en una venta: su fila de venta_pago (un solo medio desde v6.1). Las
-- ventas más antiguas no tienen fila y se leen con metodo_pago y el total.
CREATE FUNCTION sp_venta_cobros(p_venta_id integer)
RETURNS TABLE (metodo text, monto numeric, orden integer)
LANGUAGE sql STABLE
AS $$
    SELECT vp.metodo::text, vp.monto, vp.id FROM venta_pago vp WHERE vp.venta_id = p_venta_id
    UNION ALL
    SELECT v.metodo_pago::text, v.total, 0 FROM venta v
    WHERE v.id = p_venta_id AND NOT EXISTS (SELECT 1 FROM venta_pago vp WHERE vp.venta_id = p_venta_id)
$$;

-- Importe escrito en un formulario de caja: número de 2 decimales, no negativo.
CREATE FUNCTION sp_monto(p_valor jsonb, p_campo text)
RETURNS numeric
LANGUAGE plpgsql IMMUTABLE
AS $$
DECLARE
    v numeric := round(sp_json_numero(p_valor), 2);
BEGIN
    IF v IS NULL THEN
        PERFORM sp_error('monto_invalido', 'El ' || p_campo || ' debe ser un número.', 400);
    END IF;
    IF v < 0 THEN
        PERFORM sp_error('monto_invalido', 'El ' || p_campo || ' no puede ser negativo.', 400);
    END IF;
    RETURN v;
END
$$;

-- -------------------------------------------------------------------------------------
-- sp_caja_resumen (FUNCTION): totales del turno.
--   Efectivo esperado = fondo inicial + cobros en efectivo - devoluciones pagadas en
--   efectivo - retiros. Las ventas anuladas no suman. Cada venta suma en el medio con
--   que se cobró; las devoluciones restan en el medio con que se reembolsó (en la caja
--   donde se atendió): así tarjeta, Yape y Plin cuadran con el cierre del POS o la app.
-- -------------------------------------------------------------------------------------
CREATE FUNCTION sp_caja_resumen(p_caja_id integer, p_cfg jsonb)
RETURNS jsonb
LANGUAGE sql STABLE
AS $$
    WITH ventas AS (
        SELECT v.id, v.estado, v.total, v.descuento FROM venta v WHERE v.caja_id = p_caja_id
    ),
    cobros AS (
        SELECT c.metodo, c.monto, ARRAY[0, v.id, c.orden] AS orden
        FROM ventas v CROSS JOIN LATERAL sp_venta_cobros(v.id) c
        WHERE v.estado <> 'anulada'
    ),
    devoluciones AS (
        SELECT d.id, d.metodo_reembolso AS metodo, d.total FROM devolucion d WHERE d.caja_id = p_caja_id
    ),
    movimientos AS (
        SELECT c.metodo, 1 AS ventas, c.monto AS total, 0::numeric AS devuelto, c.orden FROM cobros c
        UNION ALL
        SELECT d.metodo, 0, -d.total, d.total, ARRAY[1, d.id, 0] FROM devoluciones d
    ),
    por_metodo AS (
        SELECT m.metodo, sum(m.ventas) AS ventas, sum(m.total) AS total, sum(m.devuelto) AS devuelto, min(m.orden) AS orden
        FROM movimientos m GROUP BY m.metodo
    ),
    totales AS (
        SELECT
            (SELECT count(v.id) FROM ventas v WHERE v.estado <> 'anulada') AS completadas,
            (SELECT count(v.id) FROM ventas v WHERE v.estado = 'anulada') AS anuladas,
            (SELECT coalesce(sum(v.total), 0) FROM ventas v WHERE v.estado <> 'anulada') AS total,
            (SELECT coalesce(sum(v.total), 0) FROM ventas v WHERE v.estado = 'anulada') AS total_anulado,
            (SELECT coalesce(sum(v.descuento), 0) FROM ventas v WHERE v.estado <> 'anulada') AS descuentos,
            (SELECT coalesce(sum(c.monto), 0) FROM cobros c WHERE c.metodo = 'efectivo') AS efectivo_ventas,
            (SELECT count(d.id) FROM devoluciones d) AS devoluciones,
            (SELECT coalesce(sum(d.total), 0) FROM devoluciones d) AS devuelto,
            (SELECT coalesce(sum(d.total), 0) FROM devoluciones d WHERE d.metodo = 'efectivo') AS devuelto_efectivo,
            (SELECT coalesce(sum(m.monto), 0) FROM movimiento_caja m WHERE m.caja_id = p_caja_id AND m.tipo = 'retiro') AS retiros,
            (SELECT c.monto_apertura FROM caja c WHERE c.id = p_caja_id) AS apertura,
            sp_cfg_num(p_cfg, 'limite_efectivo', 1500) AS limite
    )
    SELECT jsonb_build_object(
        'ventas_completadas', t.completadas,
        'ventas_anuladas', t.anuladas,
        'total_vendido', round(t.total, 2)::float8,
        'total_anulado', round(t.total_anulado, 2)::float8,
        'total_descuentos', round(t.descuentos, 2)::float8,
        'efectivo_ventas', round(t.efectivo_ventas, 2)::float8,
        'devoluciones', t.devoluciones,
        'total_devuelto', round(t.devuelto, 2)::float8,
        'devuelto_efectivo', round(t.devuelto_efectivo, 2)::float8,
        'retiros', round(t.retiros, 2)::float8,
        'efectivo_esperado', round(t.apertura + t.efectivo_ventas - t.devuelto_efectivo - t.retiros, 2)::float8,
        'limite_efectivo', t.limite::float8,
        'requiere_retiro', round(t.apertura + t.efectivo_ventas - t.devuelto_efectivo - t.retiros, 2) > t.limite,
        'por_metodo', coalesce((SELECT jsonb_agg(jsonb_build_object(
                          'metodo', pm.metodo, 'ventas', pm.ventas, 'total', round(pm.total, 2)::float8,
                          'devuelto', round(pm.devuelto, 2)::float8) ORDER BY pm.total DESC, pm.orden)
                      FROM por_metodo pm), '[]'::jsonb))
    FROM totales t
$$;

-- Retiro de efectivo (sangría) en JSON.
CREATE FUNCTION sp_movimiento_caja_json(m movimiento_caja)
RETURNS jsonb
LANGUAGE sql STABLE
AS $$
    SELECT jsonb_build_object(
        'id', m.id, 'tipo', m.tipo, 'monto', m.monto::float8, 'motivo', m.motivo,
        'usuario_nombre', sp_nombre_usuario(m.usuario_id), 'supervisor_nombre', sp_nombre_usuario(m.supervisor_id),
        'fecha', sp_iso(m.fecha))
$$;

-- -------------------------------------------------------------------------------------
-- sp_caja_json (FUNCTION): la caja con su resumen, conteo, conciliación, retiros y
--   devoluciones; con p_ventas también sus ventas y autorizaciones (reporte de cierre).
--   p_ciego oculta lo esperado mientras la caja está abierta (cuadre ciego).
-- -------------------------------------------------------------------------------------
CREATE FUNCTION sp_caja_json(p_caja_id integer, p_cfg jsonb, p_ventas boolean, p_ciego boolean)
RETURNS jsonb
LANGUAGE plpgsql STABLE
AS $$
DECLARE
    v jsonb;
    v_estado text;
    v_resumen jsonb;
    v_efectivo jsonb;
BEGIN
    SELECT jsonb_build_object(
               'id', c.id, 'codigo', c.codigo, 'usuario_id', c.usuario_id,
               'usuario_nombre', sp_nombre_usuario(c.usuario_id), 'estado', c.estado,
               'fecha_apertura', sp_iso(c.fecha_apertura), 'monto_apertura', c.monto_apertura::float8,
               'fecha_cierre', sp_iso(c.fecha_cierre), 'efectivo_esperado', c.efectivo_esperado::float8,
               'efectivo_contado', c.efectivo_contado::float8, 'diferencia', c.diferencia::float8,
               'observacion_cierre', c.observacion_cierre,
               'resumen', sp_caja_resumen(c.id, p_cfg),
               'conteo', CASE WHEN coalesce(c.conteo_json, '') <> '' THEN c.conteo_json::jsonb END,
               'conciliacion', CASE WHEN coalesce(c.conciliacion_json, '') <> '' THEN c.conciliacion_json::jsonb END,
               'retiros', coalesce((SELECT jsonb_agg(sp_movimiento_caja_json(m) ORDER BY m.id)
                                    FROM movimiento_caja m WHERE m.caja_id = c.id), '[]'::jsonb),
               'devoluciones', coalesce((SELECT jsonb_agg(sp_devolucion_json(d, false) ORDER BY d.id)
                                         FROM devolucion d WHERE d.caja_id = c.id), '[]'::jsonb)),
           c.estado
    INTO v, v_estado
    FROM caja c WHERE c.id = p_caja_id;

    IF p_ventas THEN
        v := v || jsonb_build_object(
            'ventas', coalesce((SELECT jsonb_agg(sp_venta_json(x, false) ORDER BY x.id)
                                FROM venta x WHERE x.caja_id = p_caja_id), '[]'::jsonb),
            'autorizaciones', coalesce((SELECT jsonb_agg(sp_autorizacion_json(a) ORDER BY a.fecha, a.id)
                                        FROM autorizacion a WHERE a.caja_id = p_caja_id), '[]'::jsonb));
    END IF;

    IF p_ciego AND v_estado = 'abierta' THEN
        v_resumen := v -> 'resumen';
        SELECT m INTO v_efectivo FROM jsonb_array_elements(v_resumen -> 'por_metodo') m WHERE m ->> 'metodo' = 'efectivo';
        v_resumen := v_resumen || jsonb_build_object(
            'cuadre_ciego', true, 'efectivo_esperado', NULL, 'efectivo_ventas', NULL,
            'por_metodo', coalesce((SELECT jsonb_agg(m ORDER BY o) FROM jsonb_array_elements(v_resumen -> 'por_metodo')
                                    WITH ORDINALITY AS x(m, o) WHERE m ->> 'metodo' <> 'efectivo'), '[]'::jsonb)
                          || CASE WHEN v_efectivo IS NULL THEN '[]'::jsonb
                                  ELSE jsonb_build_array(jsonb_build_object('metodo', 'efectivo',
                                           'ventas', v_efectivo -> 'ventas', 'total', NULL)) END);
        v := v || jsonb_build_object('resumen', v_resumen);
    END IF;
    RETURN v;
END
$$;

-- ¿Se oculta lo esperado? Solo a quien opera la caja (no a quien la supervisa) y si
-- CUADRE_CIEGO está activo.
CREATE FUNCTION sp_cuadre_ciego(p_rol_id integer, p_cfg jsonb)
RETURNS boolean
LANGUAGE sql STABLE
AS $$
    SELECT coalesce((p_cfg ->> 'cuadre_ciego')::boolean, true) AND NOT sp_rol_tiene(p_rol_id, 'caja.supervisar')
$$;

-- Caja abierta del cajero y vigente (del mismo día). La usan las ventas y devoluciones.
CREATE FUNCTION sp_caja_exigir(p_usuario_id integer, p_cfg jsonb)
RETURNS integer
LANGUAGE plpgsql STABLE
AS $$
DECLARE
    v record;
BEGIN
    SELECT c.id, c.codigo, c.fecha_apertura INTO v
    FROM caja c WHERE c.id = sp_caja_abierta_id(p_usuario_id);
    IF v.id IS NULL THEN
        PERFORM sp_error('caja_cerrada', 'Debe abrir su caja antes de registrar ventas.', 409);
    END IF;
    -- La caja se cierra el mismo día: una caja olvidada de ayer no recibe ventas nuevas.
    IF sp_fecha_local(v.fecha_apertura, sp_zona(p_cfg)) < sp_fecha_local(sp_ahora(), sp_zona(p_cfg)) THEN
        PERFORM sp_error('caja_vencida', 'Su caja ' || v.codigo
            || ' es de un día anterior. Ciérrela con su arqueo antes de vender.', 409);
    END IF;
    RETURN v.id;
END
$$;

CREATE FUNCTION sp_mi_caja(p_usuario_id integer, p_rol_id integer, p_cfg jsonb)
RETURNS TABLE (caja jsonb)
LANGUAGE sql STABLE
AS $$
    SELECT sp_caja_json(sp_caja_abierta_id(p_usuario_id), p_cfg, false, sp_cuadre_ciego(p_rol_id, p_cfg))
$$;

-- sp_caja_abrir (PROCEDURE): abre el turno con el fondo inicial (máximo CAJA_FONDO_MAXIMO).
CREATE PROCEDURE sp_caja_abrir(p_usuario_id integer, p_rol_id integer, p_datos jsonb, p_cfg jsonb, INOUT p_caja jsonb DEFAULT NULL)
LANGUAGE plpgsql
AS $$
DECLARE
    v_monto numeric;
    v_maximo numeric := sp_cfg_num(p_cfg, 'fondo_maximo', 5000);
    v_id integer;
BEGIN
    -- Se bloquea la fila del usuario: un doble clic no abre dos cajas.
    PERFORM 1 FROM usuario WHERE id = p_usuario_id FOR UPDATE;
    IF sp_caja_abierta_id(p_usuario_id) IS NOT NULL THEN
        PERFORM sp_error('caja_ya_abierta', 'Ya tiene una caja abierta. Ciérrela antes de abrir otra.', 409);
    END IF;
    IF coalesce(p_datos ->> 'monto_apertura', '') = '' THEN
        PERFORM sp_error('monto_requerido', 'Indique el fondo inicial de la caja.', 400);
    END IF;
    v_monto := sp_monto(p_datos -> 'monto_apertura', 'fondo inicial');
    IF v_monto > v_maximo THEN
        PERFORM sp_error('monto_invalido', 'El fondo inicial no puede superar S/ ' || sp_float_txt(v_maximo) || '.', 400);
    END IF;
    INSERT INTO caja (codigo, usuario_id, estado, fecha_apertura, monto_apertura)
    VALUES ('TMP', p_usuario_id, 'abierta', sp_ahora(), v_monto)   -- el código C-000001 lo pone el trigger
    RETURNING id INTO v_id;
    p_caja := sp_caja_json(v_id, p_cfg, false, sp_cuadre_ciego(p_rol_id, p_cfg));
END
$$;

-- -------------------------------------------------------------------------------------
-- sp_caja_retiro (PROCEDURE): retiro parcial de efectivo con el PIN de un supervisor.
--   No se retira más de lo que debería haber en la gaveta.
-- -------------------------------------------------------------------------------------
CREATE PROCEDURE sp_caja_retiro(
    p_usuario_id integer, p_rol_id integer, p_datos jsonb, p_token_hash text, p_cfg jsonb,
    INOUT p_movimiento jsonb DEFAULT NULL, INOUT p_caja jsonb DEFAULT NULL
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_caja integer := sp_caja_exigir(p_usuario_id, p_cfg);
    v_monto numeric;
    v_aut integer;
    v_supervisor integer;
    v_comentario text;
    v_id integer;
BEGIN
    PERFORM 1 FROM caja WHERE id = v_caja FOR UPDATE;
    v_monto := sp_monto(p_datos -> 'monto', 'monto del retiro');
    IF v_monto <= 0 THEN
        PERFORM sp_error('monto_invalido', 'El monto del retiro debe ser mayor a cero.', 400);
    END IF;
    IF v_monto > (sp_caja_resumen(v_caja, p_cfg) ->> 'efectivo_esperado')::numeric THEN
        PERFORM sp_error('monto_invalido', 'El retiro supera el efectivo registrado en la caja.', 400);
    END IF;
    CALL sp_autorizacion_consumir(p_token_hash, 'RETIRO_EFECTIVO', p_usuario_id, NULL, v_monto, v_aut, v_supervisor, v_comentario);
    INSERT INTO movimiento_caja (caja_id, tipo, monto, motivo, usuario_id, supervisor_id, autorizacion_id, fecha)
    VALUES (v_caja, 'retiro', v_monto,
            left(coalesce(nullif(p_datos ->> 'motivo', ''), v_comentario, 'Retiro parcial de efectivo'), 240),
            p_usuario_id, v_supervisor, v_aut, sp_ahora())
    RETURNING id INTO v_id;
    SELECT sp_movimiento_caja_json(m) INTO p_movimiento FROM movimiento_caja m WHERE m.id = v_id;
    p_caja := sp_caja_json(v_caja, p_cfg, false, sp_cuadre_ciego(p_rol_id, p_cfg));
END
$$;

-- -------------------------------------------------------------------------------------
-- sp_caja_cerrar (PROCEDURE): arqueo y cierre del turno.
--   diferencia = contado - esperado (positiva = sobrante, negativa = faltante).
--   Conciliación: lo que marcan el POS / la app frente a lo que registró el sistema.
--   Si hay diferencia se exige observación (mínimo 10 caracteres) y el PIN de un
--   supervisor; la primera vez se responde 409 "diferencia_detectada" con el detalle del
--   arqueo para que el cajero vuelva a contar o llame al supervisor.
-- -------------------------------------------------------------------------------------
CREATE PROCEDURE sp_caja_cerrar(p_usuario_id integer, p_datos jsonb, p_token_hash text, p_cfg jsonb, INOUT p_caja jsonb DEFAULT NULL)
LANGUAGE plpgsql
AS $$
DECLARE
    v_caja integer;
    v_conteo jsonb := CASE WHEN sp_json_verdad(p_datos -> 'conteo') THEN p_datos -> 'conteo' ELSE '{}'::jsonb END;
    v_declarado jsonb := CASE WHEN sp_json_verdad(p_datos -> 'declarado') THEN p_datos -> 'declarado' ELSE '{}'::jsonb END;
    v_malo record;
    v_limpio jsonb;
    v_contado numeric;
    v_resumen jsonb;
    v_esperado numeric;
    v_diferencia numeric;
    v_conciliacion jsonb;
    v_dif_electronica text;
    v_observacion text := btrim(coalesce(p_datos ->> 'observacion', ''), E' \t\n\r\f\v');
    v_partes text[] := '{}';
    v_aut integer;
    v_supervisor integer;
    v_comentario text;
BEGIN
    SELECT c.id INTO v_caja FROM caja c
    WHERE c.usuario_id = p_usuario_id AND c.estado = 'abierta' ORDER BY c.id LIMIT 1 FOR UPDATE;
    IF v_caja IS NULL THEN
        PERFORM sp_error('caja_cerrada', 'No tiene una caja abierta para cerrar.', 409);
    END IF;

    -- 1) Conteo de efectivo por denominación (todas las denominaciones en una consulta).
    IF jsonb_typeof(v_conteo) <> 'object' THEN
        PERFORM sp_error('conteo_invalido', 'El conteo de efectivo no tiene un formato válido.', 400);
    END IF;
    SELECT d.den, d.cantidad INTO v_malo
    FROM (SELECT x.den, x.o,
                 CASE WHEN NOT sp_json_verdad(v_conteo -> x.den) THEN 0 ELSE sp_json_entero(v_conteo -> x.den) END AS cantidad
          FROM unnest(sp_denominaciones()) WITH ORDINALITY AS x(den, o)) d
    WHERE d.cantidad IS NULL OR d.cantidad < 0 OR d.cantidad > 10000
    ORDER BY d.o LIMIT 1;
    IF v_malo.den IS NOT NULL THEN
        IF v_malo.cantidad IS NULL THEN
            PERFORM sp_error('conteo_invalido', 'La cantidad para S/ ' || v_malo.den || ' debe ser un número entero.', 400);
        END IF;
        PERFORM sp_error('conteo_invalido', 'La cantidad para S/ ' || v_malo.den || ' no es válida.', 400);
    END IF;
    SELECT coalesce(jsonb_object_agg(d.den, d.cantidad) FILTER (WHERE d.cantidad <> 0), '{}'::jsonb),
           round(coalesce(sum(d.den::numeric * d.cantidad), 0), 2)
    INTO v_limpio, v_contado
    FROM (SELECT x.den, CASE WHEN NOT sp_json_verdad(v_conteo -> x.den) THEN 0 ELSE sp_json_entero(v_conteo -> x.den) END AS cantidad
          FROM unnest(sp_denominaciones()) AS x(den)) d;

    -- 2) Esperado y diferencia.
    v_resumen := sp_caja_resumen(v_caja, p_cfg);
    v_esperado := (v_resumen ->> 'efectivo_esperado')::numeric;
    v_diferencia := round(v_contado - v_esperado, 2);

    -- 3) Conciliación de medios electrónicos (tarjeta, QR, Yape, Plin), en ese orden.
    WITH sistema AS (
        SELECT m ->> 'metodo' AS metodo, (m ->> 'total')::numeric AS total
        FROM jsonb_array_elements(v_resumen -> 'por_metodo') m
    ),
    medios AS (
        SELECT x.metodo, x.o, v_declarado -> x.metodo AS valor, s.total AS sistema
        FROM unnest(ARRAY['tarjeta', 'qr', 'yape', 'plin']) WITH ORDINALITY AS x(metodo, o)
        LEFT JOIN sistema s ON s.metodo = x.metodo
    ),
    filas AS (
        SELECT m.metodo, m.o, round(coalesce(m.sistema, 0), 2) AS sistema,
               sp_monto(CASE WHEN coalesce(m.valor ->> 0, m.valor #>> '{}', '') = '' THEN to_jsonb(coalesce(m.sistema, 0)) ELSE m.valor END,
                        'monto declarado de ' || m.metodo) AS declarado
        FROM medios m
        WHERE NOT (coalesce(m.valor #>> '{}', '') = '' AND m.sistema IS NULL)
    )
    SELECT coalesce(jsonb_object_agg(f.metodo, jsonb_build_object(
               'sistema', f.sistema::float8, 'declarado', f.declarado::float8,
               'diferencia', (f.declarado - f.sistema)::float8)), '{}'::jsonb),
           string_agg(f.metodo, ', ' ORDER BY f.o) FILTER (WHERE f.declarado <> f.sistema)
    INTO v_conciliacion, v_dif_electronica
    FROM filas f;

    -- 4) Con diferencia: observación y autorización del supervisor.
    IF v_diferencia <> 0 OR v_dif_electronica IS NOT NULL THEN
        IF p_token_hash IS NULL OR length(v_observacion) < 10 THEN
            IF v_diferencia <> 0 THEN
                v_partes := v_partes || ((CASE WHEN v_diferencia > 0 THEN 'sobrante' ELSE 'faltante' END)
                                         || ' de S/ ' || abs(v_diferencia) || ' en efectivo');
            END IF;
            IF v_dif_electronica IS NOT NULL THEN
                v_partes := v_partes || ('diferencias en ' || v_dif_electronica);
            END IF;
            PERFORM sp_error('diferencia_detectada',
                'Hay ' || array_to_string(v_partes, ' y ')
                || '. Vuelva a contar o cierre con observación y autorización del supervisor.', 409,
                jsonb_build_object('arqueo', jsonb_build_object(
                    'efectivo_esperado', v_esperado::float8, 'efectivo_contado', v_contado::float8,
                    'diferencia', v_diferencia::float8, 'conciliacion', v_conciliacion)));
        END IF;
        CALL sp_autorizacion_consumir(p_token_hash, 'CIERRE_DIFERENCIA', p_usuario_id, NULL, NULL, v_aut, v_supervisor, v_comentario);
    END IF;

    -- 5) Cierre.
    UPDATE caja SET
        efectivo_esperado = v_esperado, efectivo_contado = v_contado, diferencia = v_diferencia,
        conteo_json = v_limpio::text,
        conciliacion_json = CASE WHEN v_conciliacion <> '{}'::jsonb THEN v_conciliacion::text END,
        observacion_cierre = left(nullif(v_observacion, ''), 240),
        autorizacion_cierre_id = v_aut,
        fecha_cierre = sp_ahora(), estado = 'cerrada'
    WHERE id = v_caja;
    p_caja := sp_caja_json(v_caja, p_cfg, true, false);
END
$$;

-- Últimos 15 turnos del cajero.
CREATE FUNCTION sp_cajas_mias(p_usuario_id integer, p_cfg jsonb)
RETURNS TABLE (caja jsonb)
LANGUAGE sql STABLE
AS $$
    SELECT sp_caja_json(c.id, p_cfg, false, false)
    FROM caja c WHERE c.usuario_id = p_usuario_id
    ORDER BY c.fecha_apertura DESC, c.id DESC
    LIMIT 15
$$;

-- Detalle de un turno: el dueño ve su caja; quien tiene caja.supervisar ve todas.
CREATE FUNCTION sp_caja_detalle(p_caja_id integer, p_usuario_id integer, p_rol_id integer, p_cfg jsonb)
RETURNS TABLE (caja jsonb)
LANGUAGE plpgsql STABLE
AS $$
DECLARE
    v_dueno integer;
BEGIN
    SELECT c.usuario_id INTO v_dueno FROM caja c WHERE c.id = p_caja_id;
    IF v_dueno IS NULL OR NOT (sp_rol_tiene(p_rol_id, 'caja.supervisar')
                               OR (sp_rol_tiene(p_rol_id, 'caja.operar') AND v_dueno = p_usuario_id)) THEN
        PERFORM sp_error('caja_no_encontrada', 'La caja no existe o no tiene acceso a ella.', 404);
    END IF;
    caja := sp_caja_json(p_caja_id, p_cfg, true, sp_cuadre_ciego(p_rol_id, p_cfg));
    RETURN NEXT;
END
$$;

-- -------------------------------------------------------------------------------------
-- sp_cajas_control (FUNCTION): cajas de todos los cajeros (supervisor), con indicadores.
--   Filtros opcionales (NULL = sin filtro): desde, hasta, estado, cajero.
-- -------------------------------------------------------------------------------------
CREATE FUNCTION sp_cajas_control(p_desde text, p_hasta text, p_estado text, p_usuario_id integer, p_cfg jsonb)
RETURNS TABLE (cajas jsonb, indicadores jsonb, vendedores jsonb)
LANGUAGE sql STABLE
AS $$
    WITH sel AS (
        SELECT c.id, c.estado, c.diferencia, c.usuario_id, c.fecha_apertura,
               sp_nombre_usuario(c.usuario_id) AS nombre, sp_caja_json(c.id, p_cfg, false, false) AS j
        FROM caja c, sp_rango(p_desde, p_hasta, sp_zona(p_cfg)) r
        WHERE (r.inicio IS NULL OR c.fecha_apertura >= r.inicio)
          AND (r.fin IS NULL OR c.fecha_apertura < r.fin)
          AND (p_estado NOT IN ('abierta', 'cerrada') OR p_estado IS NULL OR c.estado = p_estado)
          AND (coalesce(p_usuario_id, 0) = 0 OR c.usuario_id = p_usuario_id)
        ORDER BY c.fecha_apertura DESC, c.id DESC
        LIMIT 200
    )
    SELECT coalesce((SELECT jsonb_agg(s.j ORDER BY s.fecha_apertura DESC, s.id DESC) FROM sel s), '[]'::jsonb),
           jsonb_build_object(
               'abiertas', (SELECT count(s.id) FROM sel s WHERE s.estado = 'abierta'),
               'cerradas', (SELECT count(s.id) FROM sel s WHERE s.estado = 'cerrada'),
               'total_vendido', (SELECT round(coalesce(sum((s.j -> 'resumen' ->> 'total_vendido')::numeric), 0), 2)::float8 FROM sel s),
               'sobrantes', (SELECT round(coalesce(sum(s.diferencia), 0), 2)::float8 FROM sel s WHERE s.estado = 'cerrada' AND s.diferencia > 0),
               'faltantes', (SELECT round(coalesce(sum(-s.diferencia), 0), 2)::float8 FROM sel s WHERE s.estado = 'cerrada' AND s.diferencia < 0),
               'con_diferencia', (SELECT count(s.id) FROM sel s WHERE s.estado = 'cerrada' AND s.diferencia <> 0)),
           coalesce((SELECT jsonb_agg(jsonb_build_object('id', v.usuario_id, 'nombre', v.nombre) ORDER BY v.nombre COLLATE "C", v.usuario_id)
                     FROM (SELECT DISTINCT s.usuario_id, s.nombre FROM sel s) v), '[]'::jsonb)
$$;


-- =====================================================================================
-- 7. Ventas en caja: registro, anulación, historial y devoluciones con nota de crédito
--
--    Una venta (cabecera, detalle, pago, descuento de stock y su traza) se registra en
--    UNA sola transacción dentro de sp_venta_registrar: si algo falla no queda nada a
--    medias. Los precios los calcula la base de datos (precio de lista + promociones
--    vigentes): el navegador solo envía producto_id y cantidad. Cada venta se cobra con
--    UN solo medio de pago (efectivo, tarjeta, Yape o Plin).
-- =====================================================================================

-- Medios de pago, POS y tarjetas aceptados (los mismos para la caja y la tienda online).
CREATE FUNCTION sp_pagos_catalogo()
RETURNS TABLE (metodos_cobro text[], metodos_pago text[], proveedores_pos text[], marcas_tarjeta text[], tipos_tarjeta text[])
LANGUAGE sql IMMUTABLE
AS $$
    SELECT ARRAY['efectivo', 'tarjeta', 'yape', 'plin'],              -- se cobran hoy en caja
           ARRAY['efectivo', 'tarjeta', 'qr', 'yape', 'plin'],        -- "qr" solo en ventas antiguas
           ARRAY['OpenPay', 'Niubiz', 'Izipay', 'Culqi', 'Otro'],
           ARRAY['Visa', 'Mastercard', 'American Express', 'Diners Club'],
           ARRAY['debito', 'credito']
$$;

-- Detalle de una devolución en caja.
CREATE FUNCTION sp_devolucion_json(d devolucion, p_detalles boolean DEFAULT true)
RETURNS jsonb
LANGUAGE sql STABLE
AS $$
    SELECT jsonb_build_object(
               'id', d.id, 'codigo', d.codigo, 'venta_id', d.venta_id,
               'venta_codigo', (SELECT v.codigo FROM venta v WHERE v.id = d.venta_id),
               'caja_codigo', (SELECT c.codigo FROM caja c WHERE c.id = d.caja_id),
               'usuario_nombre', sp_nombre_usuario(d.usuario_id),
               'autorizada_por', sp_nombre_usuario(d.autorizada_por_id),
               'fecha', sp_iso(d.fecha), 'motivo', d.motivo, 'cod_motivo', d.cod_motivo, 'total', d.total::float8,
               'metodo_reembolso', d.metodo_reembolso, 'nro_operacion', d.nro_operacion,
               'nota_credito', CASE WHEN coalesce(d.comprobante_serie, '') <> ''
                                    THEN d.comprobante_serie || '-' || coalesce(d.comprobante_numero, 'None') END,
               'estado_sunat', d.estado_sunat, 'sunat_mensaje', d.sunat_mensaje,
               'tiene_pdf', coalesce(d.comprobante_pdf, '') <> '', 'tiene_xml', coalesce(d.comprobante_xml, '') <> '',
               'tiene_cdr', coalesce(d.comprobante_cdr, '') <> '')
           || CASE WHEN p_detalles THEN jsonb_build_object('detalles', coalesce((
                  SELECT jsonb_agg(jsonb_build_object(
                             'id', dd.id, 'venta_detalle_id', dd.venta_detalle_id, 'producto_nombre', p.nombre,
                             'producto_sku', p.sku, 'cantidad', dd.cantidad, 'monto', dd.monto::float8,
                             'reingresa_stock', dd.reingresa_stock) ORDER BY dd.id)
                  FROM devolucion_detalle dd
                  LEFT JOIN venta_detalle vd ON vd.id = dd.venta_detalle_id
                  LEFT JOIN producto p ON p.id = vd.producto_id
                  WHERE dd.devolucion_id = d.id), '[]'::jsonb))
              ELSE '{}'::jsonb END
$$;

-- -------------------------------------------------------------------------------------
-- sp_venta_json (FUNCTION): la venta como la muestra el sistema (ticket, historial).
--   Con p_detalles incluye los productos y las devoluciones.
-- -------------------------------------------------------------------------------------
CREATE FUNCTION sp_venta_json(v venta, p_detalles boolean DEFAULT true)
RETURNS jsonb
LANGUAGE sql STABLE
AS $$
    WITH det AS (
        SELECT vd.id, vd.producto_id, vd.cantidad, vd.precio_unitario, vd.subtotal, vd.descuento, vd.promocion_nombre,
               p.sku, p.codigo, p.nombre, p.imagen_url,
               coalesce((SELECT sum(dd.cantidad) FROM devolucion_detalle dd WHERE dd.venta_detalle_id = vd.id), 0) AS devuelta
        FROM venta_detalle vd LEFT JOIN producto p ON p.id = vd.producto_id
        WHERE vd.venta_id = v.id
    )
    SELECT jsonb_build_object(
               'id', v.id, 'codigo', v.codigo, 'usuario_id', v.usuario_id,
               'usuario_nombre', sp_nombre_usuario(v.usuario_id),
               'rol', (SELECT r.nombre FROM rol r WHERE r.id = v.rol_id),
               'fecha', sp_iso(v.fecha),
               'cliente_nombre', v.cliente_nombre, 'cliente_documento', v.cliente_documento,
               'cliente_direccion', v.cliente_direccion, 'cliente_verificado', v.cliente_verificado,
               'metodo_pago', v.metodo_pago,
               'pagos', coalesce((SELECT jsonb_agg(jsonb_build_object(
                                     'id', vp.id, 'metodo', vp.metodo, 'monto', vp.monto::float8,
                                     'monto_recibido', vp.monto_recibido::float8, 'vuelto', vp.vuelto::float8,
                                     'proveedor', vp.proveedor, 'tipo_tarjeta', vp.tipo_tarjeta,
                                     'marca_tarjeta', vp.marca_tarjeta, 'nro_operacion', vp.nro_operacion) ORDER BY vp.id)
                                  FROM venta_pago vp WHERE vp.venta_id = v.id),
                                 jsonb_build_array(jsonb_build_object(
                                     'metodo', v.metodo_pago, 'monto', v.total::float8, 'proveedor', NULL,
                                     'nro_operacion', NULL, 'monto_recibido', v.monto_recibido::float8,
                                     'vuelto', v.vuelto::float8))),
               'descuento', coalesce(v.descuento, 0)::float8, 'subtotal', v.subtotal::float8,
               'igv', v.igv::float8, 'total', v.total::float8,
               'monto_recibido', v.monto_recibido::float8, 'vuelto', v.vuelto::float8,
               'estado', v.estado,
               'anulada_por', sp_nombre_usuario(v.anulada_por_id),
               'fecha_anulacion', sp_iso(v.fecha_anulacion), 'motivo_anulacion', v.motivo_anulacion,
               'autorizada_por', sp_nombre_usuario(v.autorizada_por_id),
               'cantidad_items', (SELECT coalesce(sum(d.cantidad), 0) FROM det d),
               'caja_id', v.caja_id,
               'caja_codigo', (SELECT c.codigo FROM caja c WHERE c.id = v.caja_id),
               'caja_estado', (SELECT c.estado FROM caja c WHERE c.id = v.caja_id),
               'tipo_comprobante', v.tipo_comprobante,
               'comprobante', CASE WHEN coalesce(v.comprobante_serie, '') <> ''
                                   THEN v.comprobante_serie || '-' || coalesce(v.comprobante_numero, 'None') END,
               'estado_sunat', v.estado_sunat, 'sunat_mensaje', v.sunat_mensaje,
               'tiene_pdf', coalesce(v.comprobante_pdf, '') <> '', 'tiene_xml', coalesce(v.comprobante_xml, '') <> '',
               'tiene_cdr', coalesce(v.comprobante_cdr, '') <> '',
               'monto_devuelto', (SELECT coalesce(sum(d.total), 0) FROM devolucion d WHERE d.venta_id = v.id)::float8,
               'estado_devolucion', CASE
                   WHEN NOT EXISTS (SELECT 1 FROM devolucion d WHERE d.venta_id = v.id) THEN 'ninguna'
                   WHEN NOT EXISTS (SELECT 1 FROM det d WHERE d.devuelta < d.cantidad) THEN 'total'
                   ELSE 'parcial' END)
           || CASE WHEN p_detalles THEN jsonb_build_object(
                  'detalles', coalesce((SELECT jsonb_agg(jsonb_build_object(
                                  'id', d.id, 'cantidad_devuelta', d.devuelta, 'producto_id', d.producto_id,
                                  'producto_sku', d.sku, 'producto_codigo', d.codigo, 'producto_nombre', d.nombre,
                                  'producto_imagen_url', d.imagen_url, 'cantidad', d.cantidad,
                                  'precio_unitario', d.precio_unitario::float8, 'subtotal', d.subtotal::float8,
                                  'descuento', coalesce(d.descuento, 0)::float8, 'promocion_nombre', d.promocion_nombre)
                                  ORDER BY d.producto_id, d.id) FROM det d), '[]'::jsonb),
                  'devoluciones', coalesce((SELECT jsonb_agg(sp_devolucion_json(x) ORDER BY x.id)
                                            FROM devolucion x WHERE x.venta_id = v.id), '[]'::jsonb))
              ELSE '{}'::jsonb END
$$;

CREATE FUNCTION sp_venta_obtener(p_id integer)
RETURNS TABLE (venta jsonb)
LANGUAGE sql STABLE
AS $$
    SELECT sp_venta_json(v) FROM venta v WHERE v.id = p_id
$$;

-- -------------------------------------------------------------------------------------
-- sp_ventas_listar (FUNCTION): historial con filtros opcionales (NULL = sin filtro) y
--   paginación. El total de filas se devuelve aparte (count(v.id), sin asterisco).
-- -------------------------------------------------------------------------------------
CREATE FUNCTION sp_ventas_listar(
    p_desde text, p_hasta text, p_estado text, p_metodo text, p_usuario_id integer, p_q text,
    p_pagina integer, p_por_pagina integer, p_cfg jsonb
)
RETURNS TABLE (ventas jsonb, total bigint)
LANGUAGE sql STABLE
AS $$
    WITH sel AS (
        SELECT v.id, v.fecha
        FROM venta v, sp_rango(p_desde, p_hasta, sp_zona(p_cfg)) r
        WHERE (r.inicio IS NULL OR v.fecha >= r.inicio)
          AND (r.fin IS NULL OR v.fecha < r.fin)
          AND (p_estado IS NULL OR p_estado NOT IN ('completada', 'anulada') OR v.estado = p_estado)
          AND (p_metodo IS NULL OR NOT p_metodo = ANY ((SELECT c.metodos_pago FROM sp_pagos_catalogo() c)::text[])
               OR v.metodo_pago = p_metodo
               OR EXISTS (SELECT 1 FROM venta_pago vp WHERE vp.venta_id = v.id AND vp.metodo = p_metodo))
          AND (coalesce(p_usuario_id, 0) = 0 OR v.usuario_id = p_usuario_id)
          AND (sp_limpio(p_q) IS NULL
               OR v.codigo ILIKE sp_like(p_q, 100) OR v.cliente_nombre ILIKE sp_like(p_q, 100)
               OR v.cliente_documento ILIKE sp_like(p_q, 100)
               OR EXISTS (SELECT 1 FROM venta_pago vp WHERE vp.venta_id = v.id AND vp.nro_operacion ILIKE sp_like(p_q, 100)))
    ),
    pagina AS (
        SELECT s.id, s.fecha FROM sel s
        ORDER BY s.fecha DESC, s.id DESC
        OFFSET (p_pagina - 1) * p_por_pagina LIMIT p_por_pagina
    )
    SELECT coalesce((SELECT jsonb_agg(sp_venta_json(v, false) ORDER BY pg.fecha DESC, pg.id DESC)
                     FROM pagina pg JOIN venta v ON v.id = pg.id), '[]'::jsonb),
           (SELECT count(s.id) FROM sel s)
$$;

-- Cajeros que registraron ventas (filtro del historial).
CREATE FUNCTION sp_ventas_vendedores()
RETURNS TABLE (vendedor jsonb)
LANGUAGE sql STABLE
AS $$
    SELECT jsonb_build_object('id', u.id, 'nombre', btrim(u.nombres || ' ' || u.apellido_paterno || ' ' || u.apellido_materno))
    FROM usuario u
    WHERE u.id IN (SELECT v.usuario_id FROM venta v)
    ORDER BY u.nombres
$$;

-- Datos del cliente que el servidor consultó en RENIEC / SUNAT (o tomó del maestro). Solo
-- valen si el cajero no cambió el nombre que trajo la consulta.
CREATE FUNCTION sp_datos_verificados(p_info jsonb, p_nombre text)
RETURNS jsonb
LANGUAGE sql IMMUTABLE
AS $$
    SELECT CASE
        WHEN p_info IS NULL OR jsonb_typeof(p_info) <> 'object'
             OR upper(coalesce(sp_texto(p_info ->> 'nombre', 100000), '')) <> upper(coalesce(sp_texto(p_nombre, 100000), ''))
        THEN jsonb_build_object('nombres', NULL, 'apellidos', NULL, 'direccion', NULL, 'ubigeo', NULL, 'verificado', NULL)
        ELSE jsonb_build_object(
            'nombres', left(nullif(p_info ->> 'nombres', ''), 120),
            'apellidos', left(nullif(coalesce(nullif(p_info ->> 'apellidos', ''),
                              concat_ws(' ', nullif(p_info ->> 'apellido_paterno', ''), nullif(p_info ->> 'apellido_materno', ''))), ''), 160),
            'direccion', left(nullif(p_info ->> 'direccion', ''), 240),
            'ubigeo', CASE WHEN coalesce(p_info ->> 'ubigeo', '') ~ '^[0-9]{6}$' THEN p_info ->> 'ubigeo' END,
            'verificado', CASE WHEN p_info ->> 'fuente' IN ('RENIEC', 'SUNAT', 'CLIENTES') THEN p_info ->> 'fuente' END)
    END
$$;

-- -------------------------------------------------------------------------------------
-- sp_venta_pago (FUNCTION): valida el ÚNICO pago de la venta y devuelve la fila para
--   venta_pago. El monto SIEMPRE es el total que calculó la base de datos; si el
--   navegador envía otro (p. ej. cambió una promoción mientras cobraba) -> 409.
-- -------------------------------------------------------------------------------------
CREATE FUNCTION sp_venta_pago(p_pagos jsonb, p_total numeric, p_cfg jsonb)
RETURNS jsonb
LANGUAGE plpgsql STABLE
AS $$
DECLARE
    v_cat record;
    p jsonb;
    v_metodo text;
    v_monto numeric;
    v_recibido numeric;
    v_nro text;
    v_proveedor text;
    v_marca text;
    v_tipo text;
    v_repetida text;
BEGIN
    SELECT c.metodos_cobro, c.proveedores_pos, c.marcas_tarjeta, c.tipos_tarjeta INTO v_cat FROM sp_pagos_catalogo() c;
    IF jsonb_typeof(p_pagos) IS DISTINCT FROM 'array' OR jsonb_array_length(p_pagos) <> 1
       OR jsonb_typeof(p_pagos -> 0) <> 'object' THEN
        PERFORM sp_error('pago_unico', 'Cada venta se cobra con un solo medio de pago: envíe exactamente un pago '
                         || '(efectivo, tarjeta, Yape o Plin).', 400);
    END IF;
    p := p_pagos -> 0;
    v_metodo := lower(btrim(coalesce(p ->> 'metodo', ''), E' \t\n\r\f\v'));
    IF NOT v_metodo = ANY (v_cat.metodos_cobro) THEN
        PERFORM sp_error('metodo_invalido', 'Método de pago no soportado (efectivo, tarjeta, Yape o Plin).', 400);
    END IF;
    IF coalesce(p ->> 'monto', '') <> '' THEN
        v_monto := round(sp_json_numero(p -> 'monto'), 2);
        IF v_monto IS NULL THEN
            PERFORM sp_error('monto_invalido', 'El monto del pago debe ser numérico.', 400);
        END IF;
        IF v_monto <> p_total THEN
            PERFORM sp_error('monto_distinto', 'El total de la venta es S/ ' || p_total || ' y el pago indicado es S/ '
                             || v_monto || '. Vuelva a cobrar el total actualizado.', 409);
        END IF;
    END IF;

    IF v_metodo = 'efectivo' THEN
        IF coalesce(p ->> 'monto_recibido', '') <> '' THEN
            v_recibido := round(sp_json_numero(p -> 'monto_recibido'), 2);
            IF v_recibido IS NULL THEN
                PERFORM sp_error('monto_invalido', 'El monto recibido debe ser numérico.', 400);
            END IF;
            IF v_recibido < p_total THEN
                PERFORM sp_error('monto_insuficiente', 'El efectivo recibido no cubre S/ ' || p_total || '.', 400);
            END IF;
        END IF;
        RETURN jsonb_build_object('metodo', v_metodo, 'monto', p_total, 'monto_recibido', v_recibido,
                                  'vuelto', v_recibido - p_total);
    END IF;

    -- Tarjeta, Yape o Plin: N° de operación del voucher o de la app.
    v_nro := upper(regexp_replace(coalesce(p ->> 'nro_operacion', ''), '\s+', '', 'g'));
    IF v_nro !~ '^[A-Z0-9-]{4,30}$' THEN
        PERFORM sp_error('operacion_requerida', 'Ingrese el N° de operación del pago con ' || v_metodo
                         || ' (4 a 30 caracteres, letras o números).', 400);
    END IF;
    IF v_metodo = 'tarjeta' THEN
        v_proveedor := btrim(coalesce(nullif(p ->> 'proveedor', ''), p_cfg ->> 'pos_proveedor', ''), E' \t\n\r\f\v');
        IF NOT v_proveedor = ANY (v_cat.proveedores_pos) THEN
            PERFORM sp_error('proveedor_invalido', 'El POS indicado no está registrado.', 400);
        END IF;
        v_marca := nullif(btrim(coalesce(p ->> 'marca_tarjeta', ''), E' \t\n\r\f\v'), '');
        IF v_marca IS NOT NULL AND NOT v_marca = ANY (v_cat.marcas_tarjeta) THEN
            PERFORM sp_error('marca_tarjeta_invalida', 'Marca de tarjeta no válida.', 400);
        END IF;
        v_tipo := lower(btrim(coalesce(p ->> 'tipo_tarjeta', ''), E' \t\n\r\f\v'));
        IF NOT v_tipo = ANY (v_cat.tipos_tarjeta) THEN
            PERFORM sp_error('tipo_tarjeta_requerido', 'Indique si la tarjeta es de débito o crédito.', 400);
        END IF;
    END IF;
    -- Un mismo N° de operación no se cobra dos veces (p. ej. una captura de Yape reutilizada).
    SELECT v.codigo INTO v_repetida
    FROM venta_pago vp JOIN venta v ON v.id = vp.venta_id
    WHERE vp.metodo = v_metodo AND vp.nro_operacion = v_nro AND v.estado = 'completada'
    ORDER BY vp.id LIMIT 1;
    IF v_repetida IS NOT NULL THEN
        PERFORM sp_error('operacion_repetida', 'El N° de operación ' || v_nro || ' ya fue usado en la venta ' || v_repetida || '.', 409);
    END IF;
    RETURN jsonb_build_object('metodo', v_metodo, 'monto', p_total, 'nro_operacion', v_nro, 'proveedor', v_proveedor,
                              'marca_tarjeta', v_marca, 'tipo_tarjeta', v_tipo);
END
$$;

-- -------------------------------------------------------------------------------------
-- sp_venta_registrar (PROCEDURE): registra una venta completa en UNA transacción.
--   p_datos: {"items": [{"producto_id", "cantidad"}], "cliente_documento", "cliente_nombre",
--             "pagos": [{...un solo pago...}]}
--   p_verificados: lo que el servidor consultó en RENIEC/SUNAT para ese documento.
--   Pasos: caja abierta -> cliente -> ítems -> bloqueo de productos y stock -> precios con
--   promociones -> IGV -> pago -> cabecera, pago, detalle y salida de stock.
-- -------------------------------------------------------------------------------------
CREATE PROCEDURE sp_venta_registrar(
    p_usuario_id integer, p_rol_id integer, p_datos jsonb, p_verificados jsonb, p_cfg jsonb,
    INOUT p_venta_id integer DEFAULT NULL
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_mov jsonb;   -- movimientos de stock (producto y cantidad)
    v_caja integer := sp_caja_exigir(p_usuario_id, p_cfg);
    v_items jsonb := p_datos -> 'items';
    v_nombre text := sp_limpio(p_datos ->> 'cliente_nombre', 180);
    v_documento text := nullif(regexp_replace(coalesce(p_datos ->> 'cliente_documento', ''), '\D', '', 'g'), '');
    v_malo record;
    v_lineas jsonb;
    v_cot jsonb;
    v_total numeric;
    v_base numeric;
    v_pago jsonb;
    v_ver jsonb;
    v_codigo text;
    v_cliente integer;
    v_accion text;
BEGIN
    p_venta_id := NULL;
    IF jsonb_typeof(v_items) IS DISTINCT FROM 'array' OR jsonb_array_length(v_items) = 0 THEN
        PERFORM sp_error('datos_invalidos', 'Debe agregar al menos un producto a la venta.', 400);
    END IF;
    -- Toda boleta o factura identifica al cliente: documento y nombre son obligatorios.
    IF v_documento IS NULL THEN
        PERFORM sp_error('documento_requerido', 'Ingrese el DNI, CE o RUC del cliente para emitir el comprobante.', 400);
    END IF;
    IF v_nombre IS NULL THEN
        PERFORM sp_error('cliente_requerido', 'Ingrese el nombre o razón social del cliente.', 400);
    END IF;
    IF length(v_documento) NOT IN (8, 9, 11) THEN
        PERFORM sp_error('documento_invalido', 'El documento debe ser DNI (8 dígitos), CE (9) o RUC (11).', 400);
    END IF;

    -- Ítems: el primero que no es válido detiene la venta; el mismo producto se suma.
    SELECT t.orden, sp_json_entero(t.e -> 'producto_id') AS producto_id,
           CASE WHEN NOT sp_json_verdad(t.e -> 'cantidad') THEN 0 ELSE sp_json_entero(t.e -> 'cantidad') END AS cantidad
    INTO v_malo
    FROM jsonb_array_elements(v_items) WITH ORDINALITY AS t(e, orden)
    WHERE jsonb_typeof(t.e) <> 'object' OR sp_json_entero(t.e -> 'producto_id') IS NULL
       OR (sp_json_verdad(t.e -> 'cantidad') AND sp_json_entero(t.e -> 'cantidad') IS NULL)
       OR NOT sp_json_verdad(t.e -> 'cantidad') OR sp_json_entero(t.e -> 'cantidad') <= 0
    ORDER BY t.orden LIMIT 1;
    IF v_malo.orden IS NOT NULL THEN
        IF v_malo.producto_id IS NULL OR v_malo.cantidad IS NULL THEN
            PERFORM sp_error('datos_invalidos', 'Cada ítem debe incluir producto_id y cantidad numéricos.', 400);
        END IF;
        PERFORM sp_error('cantidad_invalida', 'La cantidad de cada ítem debe ser mayor a cero.', 400);
    END IF;
    SELECT jsonb_agg(jsonb_build_object('producto_id', g.producto_id, 'cantidad', g.cantidad) ORDER BY g.orden)
    INTO v_lineas
    FROM (SELECT sp_json_entero(t.e -> 'producto_id') AS producto_id, sum(sp_json_entero(t.e -> 'cantidad')) AS cantidad,
                 min(t.orden) AS orden
          FROM jsonb_array_elements(v_items) WITH ORDINALITY AS t(e, orden)
          GROUP BY 1) g;

    -- Se bloquean los productos (en orden de id) para que dos cajas no vendan el mismo stock.
    PERFORM 1 FROM producto p
    WHERE p.id IN (SELECT (l ->> 'producto_id')::integer FROM jsonb_array_elements(v_lineas) l)
    ORDER BY p.id FOR UPDATE;
    SELECT l.orden, (l.e ->> 'producto_id') AS pid, (l.e ->> 'cantidad')::integer AS cantidad,
           p.id, p.activo, p.stock, p.nombre, coalesce(p.sku, p.codigo) AS ref
    INTO v_malo
    FROM jsonb_array_elements(v_lineas) WITH ORDINALITY AS l(e, orden)
    LEFT JOIN producto p ON p.id = (l.e ->> 'producto_id')::integer
    WHERE p.id IS NULL OR NOT p.activo OR p.stock < (l.e ->> 'cantidad')::integer
    ORDER BY l.orden LIMIT 1;
    IF v_malo.orden IS NOT NULL THEN
        IF v_malo.id IS NULL THEN
            PERFORM sp_error('producto_no_encontrado', 'El producto ' || v_malo.pid || ' no existe.', 404);
        ELSIF NOT v_malo.activo THEN
            PERFORM sp_error('producto_inactivo', 'El producto ' || v_malo.ref || ' no está disponible.', 400);
        END IF;
        PERFORM sp_error('stock_insuficiente', 'Stock insuficiente para ' || v_malo.nombre || '. Disponible: ' || v_malo.stock || '.', 409);
    END IF;

    -- Precios: lista + promociones vigentes en tienda (la mejor por línea).
    v_cot := sp_cotizar(v_lineas, 'tienda', NULL, sp_ahora());
    -- En caja no se aplican descuentos manuales: solo rigen las promociones de la empresa.
    IF sp_json_verdad(p_datos -> 'descuento') AND coalesce(p_datos ->> 'descuento', '') NOT IN ('0', '') THEN
        PERFORM sp_error('descuento_no_permitido',
            'En caja no se aplican descuentos: solo rigen las promociones vigentes de la empresa.', 400);
    END IF;

    -- Precios con IGV incluido (Perú): se separa la base imponible.
    v_total := round((v_cot ->> 'total')::numeric, 2);
    v_base := round(v_total / (1 + sp_cfg_num(p_cfg, 'igv', 0.18)), 2);
    v_pago := sp_venta_pago(p_datos -> 'pagos', v_total, p_cfg);
    v_ver := sp_datos_verificados(p_verificados, v_nombre);

    -- El cajero cambió a mano el nombre que trajo RENIEC/SUNAT: la venta queda con lo que
    -- escribió, pero la cartera de clientes guarda los datos oficiales (el trigger de la
    -- venta después solo completa lo vacío y no los reemplaza por el nombre escrito a mano).
    IF v_ver ->> 'verificado' IS NULL AND jsonb_typeof(p_verificados) = 'object'
       AND p_verificados ->> 'fuente' IN ('RENIEC', 'SUNAT') THEN
        BEGIN
            CALL sp_cliente_registrar(
                sp_tipo_por_longitud(v_documento), v_documento,
                CASE WHEN length(v_documento) <> 11 THEN coalesce(p_verificados ->> 'nombres', p_verificados ->> 'nombre') END,
                CASE WHEN length(v_documento) <> 11 THEN nullif(concat_ws(' ', p_verificados ->> 'apellido_paterno',
                                                                          p_verificados ->> 'apellido_materno'), '') END,
                CASE WHEN length(v_documento) = 11 THEN p_verificados ->> 'nombre' END,
                NULL, NULL, p_verificados ->> 'direccion', 'caja', 'Venta en caja', true, v_cliente, v_accion);
        EXCEPTION WHEN OTHERS THEN
            RAISE WARNING 'Maestro de clientes: no se registraron los datos oficiales de %: %', v_documento, SQLERRM;
        END;
    END IF;

    -- Cabecera (el código V-000001 lo asigna el trigger tg_codigo), pago y detalle.
    INSERT INTO venta (
        codigo, usuario_id, rol_id, fecha, cliente_nombre, cliente_documento, cliente_nombres, cliente_apellidos,
        cliente_direccion, cliente_ubigeo, cliente_verificado, metodo_pago, descuento, subtotal, igv, total,
        monto_recibido, vuelto, estado, caja_id, estado_sunat, sunat_intentos
    )
    VALUES (
        'TMP', p_usuario_id, p_rol_id, sp_ahora(), v_nombre, v_documento, v_ver ->> 'nombres', v_ver ->> 'apellidos',
        v_ver ->> 'direccion', v_ver ->> 'ubigeo', v_ver ->> 'verificado', v_pago ->> 'metodo', 0, v_base,
        v_total - v_base, v_total, (v_pago ->> 'monto_recibido')::numeric, (v_pago ->> 'vuelto')::numeric,
        'completada', v_caja, 'pendiente', 0
    )
    RETURNING id, codigo INTO p_venta_id, v_codigo;

    INSERT INTO venta_pago (venta_id, metodo, monto, monto_recibido, vuelto, proveedor, tipo_tarjeta, marca_tarjeta, nro_operacion)
    VALUES (p_venta_id, v_pago ->> 'metodo', v_total, (v_pago ->> 'monto_recibido')::numeric, (v_pago ->> 'vuelto')::numeric,
            v_pago ->> 'proveedor', v_pago ->> 'tipo_tarjeta', v_pago ->> 'marca_tarjeta', v_pago ->> 'nro_operacion');

    INSERT INTO venta_detalle (venta_id, producto_id, cantidad, precio_unitario, subtotal, descuento, promocion_id, promocion_nombre)
    SELECT p_venta_id, (i ->> 'producto_id')::integer, (i ->> 'cantidad')::integer, (i ->> 'precio')::numeric,
           (i ->> 'neto')::numeric, (i ->> 'descuento')::numeric, (i -> 'promocion' ->> 'id')::integer, i -> 'promocion' ->> 'nombre'
    FROM jsonb_array_elements(v_cot -> 'items') i;

    -- Salida de stock con su traza (por conjuntos).
    v_mov := (SELECT jsonb_agg(jsonb_build_object('producto_id', i ->> 'producto_id', 'cantidad', -(i ->> 'cantidad')::integer))
         FROM jsonb_array_elements(v_cot -> 'items') i);
    CALL sp_stock_mover(
        v_mov,
        'venta', p_usuario_id, 'Venta ' || v_codigo, p_venta_id);
END
$$;

-- -------------------------------------------------------------------------------------
-- sp_venta_anular (PROCEDURE): anula una venta del turno (caja aún abierta).
--   Supervisor o Administrador (permiso ventas.anular): directo. Cajero: solo ventas de
--   SU caja y con el token del PIN de un supervisor. El stock vuelve con su traza.
-- -------------------------------------------------------------------------------------
CREATE PROCEDURE sp_venta_anular(
    p_venta_id integer, p_usuario_id integer, p_rol_id integer, p_datos jsonb, p_token_hash text,
    INOUT p_venta jsonb DEFAULT NULL
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_mov jsonb;   -- movimientos de stock (producto y cantidad)
    v record;
    v_motivo text := btrim(coalesce(p_datos ->> 'motivo', ''), E' \t\n\r\f\v');
    v_aut integer;
    v_supervisor integer;
    v_comentario text;
BEGIN
    -- Se bloquea la venta: si dos supervisores anulan a la vez, el segundo la encuentra anulada.
    SELECT x.id, x.codigo, x.estado, x.caja_id, c.estado AS caja_estado, c.codigo AS caja_codigo, c.usuario_id AS cajero
    INTO v FROM venta x LEFT JOIN caja c ON c.id = x.caja_id
    WHERE x.id = p_venta_id FOR UPDATE OF x;
    IF v.id IS NULL THEN
        PERFORM sp_error('venta_no_encontrada', 'La venta no existe.', 404);
    END IF;
    IF v.estado = 'anulada' THEN
        PERFORM sp_error('venta_anulada', 'La venta ya se encuentra anulada.', 409);
    END IF;
    IF EXISTS (SELECT 1 FROM devolucion d WHERE d.venta_id = v.id) THEN
        PERFORM sp_error('venta_con_devoluciones',
            'La venta tiene devoluciones con nota de crédito; registre el resto como otra devolución.', 409);
    END IF;
    -- Después del arqueo el dinero ya se entregó: el caso se trata como devolución.
    IF v.caja_estado = 'cerrada' THEN
        PERFORM sp_error('caja_cerrada', 'La caja ' || v.caja_codigo || ' ya fue cerrada; la venta no puede anularse.', 409);
    END IF;
    IF length(v_motivo) < 10 THEN
        PERFORM sp_error('motivo_requerido', 'Indique el motivo de la anulación (mínimo 10 caracteres).', 400);
    END IF;
    IF NOT sp_rol_tiene(p_rol_id, 'ventas.anular') THEN  -- anulación desde la caja del cajero
        IF v.cajero IS DISTINCT FROM p_usuario_id THEN
            PERFORM sp_error('venta_ajena', 'Solo puede anular ventas cobradas en su propia caja.', 403);
        END IF;
        CALL sp_autorizacion_consumir(p_token_hash, 'ANULAR_VENTA', p_usuario_id, v.id, NULL, v_aut, v_supervisor, v_comentario);
    END IF;

    v_mov := (SELECT coalesce(jsonb_agg(jsonb_build_object('producto_id', vd.producto_id, 'cantidad', vd.cantidad) ORDER BY vd.id), '[]'::jsonb)
         FROM venta_detalle vd WHERE vd.venta_id = v.id);
    CALL sp_stock_mover(
        v_mov,
        'anulacion', p_usuario_id, 'Anulación de ' || v.codigo, v.id);
    UPDATE venta SET estado = 'anulada', anulada_por_id = p_usuario_id,
           autorizada_por_id = CASE WHEN v_aut IS NOT NULL THEN v_supervisor ELSE autorizada_por_id END,
           fecha_anulacion = sp_ahora(), motivo_anulacion = left(v_motivo, 240)
    WHERE id = v.id;
    p_venta := (SELECT sp_venta_json(x) FROM venta x WHERE x.id = v.id);
END
$$;

-- -------------------------------------------------------------------------------------
-- sp_devolucion_registrar (PROCEDURE): devolución de productos de una venta cobrada.
--   Reglas: se atiende en caja abierta y con PIN de supervisor; solo ventas con boleta o
--   factura aceptada por SUNAT; plazo DEVOLUCION_DIAS_MAX desde la compra; nunca más de
--   lo vendido; importe proporcional a lo cobrado (promociones incluidas); reembolso por
--   un medio usado en la compra y sin superar lo pagado por ese medio; cada producto
--   vuelve al stock o no (si llega con falla). Motivo SUNAT 06 si devuelve toda la venta
--   de una vez, 07 en los demás casos. La nota de crédito la emite el backend después.
-- -------------------------------------------------------------------------------------
CREATE PROCEDURE sp_devolucion_registrar(
    p_venta_id integer, p_usuario_id integer, p_datos jsonb, p_token_hash text, p_cfg jsonb,
    INOUT p_devolucion_id integer DEFAULT NULL
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_mov jsonb;   -- movimientos de stock (producto y cantidad)
    v_caja integer := sp_caja_exigir(p_usuario_id, p_cfg);
    v record;
    v_motivo text := btrim(coalesce(p_datos ->> 'motivo', ''), E' \t\n\r\f\v');
    v_items jsonb := p_datos -> 'items';
    v_dias integer := sp_cfg_num(p_cfg, 'devolucion_dias', 7);
    v_malo record;
    v_factor numeric;
    v_completa boolean;
    v_total numeric;
    v_metodo text := lower(btrim(coalesce(p_datos ->> 'metodo_reembolso', ''), E' \t\n\r\f\v'));
    v_pagado numeric;
    v_usados text;
    v_ya numeric;
    v_disponible numeric;
    v_nro text;
    v_aut integer;
    v_supervisor integer;
    v_comentario text;
    v_codigo text;
BEGIN
    -- Se bloquea la venta: dos devoluciones simultáneas no pueden superar lo vendido.
    SELECT x.id, x.codigo, x.estado, x.estado_sunat, x.comprobante_serie, x.fecha, x.total
    INTO v FROM venta x WHERE x.id = p_venta_id FOR UPDATE;
    IF v.id IS NULL THEN
        PERFORM sp_error('venta_no_encontrada', 'La venta no existe.', 404);
    END IF;
    IF v.estado <> 'completada' THEN
        PERFORM sp_error('venta_anulada', 'La venta está anulada; no hay nada que devolver.', 409);
    END IF;
    IF v.estado_sunat <> 'aceptado' OR coalesce(v.comprobante_serie, '') = '' THEN
        PERFORM sp_error('comprobante_requerido', 'La venta no tiene boleta o factura aceptada por SUNAT. '
            || 'Emita el comprobante primero; si es del turno actual, puede anularla.', 409);
    END IF;
    IF sp_fecha_local(sp_ahora(), sp_zona(p_cfg)) - sp_fecha_local(v.fecha, sp_zona(p_cfg)) > v_dias THEN
        PERFORM sp_error('plazo_vencido', 'El plazo de devolución es de ' || v_dias || ' días desde la compra.', 409);
    END IF;
    IF length(v_motivo) < 10 THEN
        PERFORM sp_error('motivo_requerido', 'Describa el motivo de la devolución (mínimo 10 caracteres).', 400);
    END IF;
    IF jsonb_typeof(v_items) IS DISTINCT FROM 'array' OR jsonb_array_length(v_items) = 0 THEN
        PERFORM sp_error('datos_invalidos', 'Seleccione al menos un producto a devolver.', 400);
    END IF;

    -- Productos a devolver, validados por conjuntos contra lo vendido y lo ya devuelto.
    DROP TABLE IF EXISTS tmp_devolucion;
    CREATE TEMP TABLE tmp_devolucion ON COMMIT DROP AS
    SELECT t.orden,
           jsonb_typeof(t.e) = 'object' AND sp_json_entero(t.e -> 'venta_detalle_id') IS NOT NULL
               AND (NOT sp_json_verdad(t.e -> 'cantidad') OR sp_json_entero(t.e -> 'cantidad') IS NOT NULL) AS valido,
           sp_json_entero(t.e -> 'venta_detalle_id')::integer AS detalle_id,
           CASE WHEN NOT sp_json_verdad(t.e -> 'cantidad') THEN 0 ELSE sp_json_entero(t.e -> 'cantidad') END::integer AS cantidad,
           CASE WHEN t.e ? 'reingresa_stock' THEN sp_json_verdad(t.e -> 'reingresa_stock') ELSE true END AS reingresa,
           NULL::integer AS producto_id, NULL::text AS nombre, NULL::integer AS disponible,
           NULL::numeric AS subtotal, NULL::integer AS vendida, false AS repetido, NULL::numeric AS monto
    FROM jsonb_array_elements(v_items) WITH ORDINALITY AS t(e, orden);

    UPDATE tmp_devolucion t SET producto_id = vd.producto_id, nombre = p.nombre, subtotal = vd.subtotal, vendida = vd.cantidad,
           disponible = vd.cantidad - coalesce((SELECT sum(dd.cantidad) FROM devolucion_detalle dd WHERE dd.venta_detalle_id = vd.id), 0)
    FROM venta_detalle vd LEFT JOIN producto p ON p.id = vd.producto_id
    WHERE vd.id = t.detalle_id AND vd.venta_id = v.id AND t.valido AND t.cantidad > 0;
    UPDATE tmp_devolucion t SET repetido = true
    FROM (SELECT x.orden, row_number() OVER (PARTITION BY x.detalle_id ORDER BY x.orden) AS n
          FROM tmp_devolucion x WHERE x.valido AND x.cantidad > 0) r
    WHERE r.orden = t.orden AND r.n > 1;

    SELECT t.orden, t.valido, t.vendida, t.repetido, t.cantidad, t.disponible, t.nombre INTO v_malo
    FROM tmp_devolucion t
    WHERE NOT t.valido OR (t.cantidad > 0 AND (t.vendida IS NULL OR t.repetido OR t.cantidad > t.disponible))
    ORDER BY t.orden LIMIT 1;
    IF v_malo.orden IS NOT NULL THEN
        IF NOT v_malo.valido THEN
            PERFORM sp_error('datos_invalidos', 'Cada producto debe indicar venta_detalle_id y cantidad.', 400);
        ELSIF v_malo.vendida IS NULL OR v_malo.repetido THEN
            PERFORM sp_error('datos_invalidos', 'Un producto no pertenece a la venta o está repetido.', 400);
        END IF;
        PERFORM sp_error('cantidad_invalida', 'De ' || coalesce(v_malo.nombre, 'el producto') || ' solo quedan '
                         || v_malo.disponible || ' unidad(es) por devolver.', 409);
    END IF;
    DELETE FROM tmp_devolucion WHERE cantidad <= 0;
    IF NOT EXISTS (SELECT 1 FROM tmp_devolucion) THEN
        PERFORM sp_error('datos_invalidos', 'Indique la cantidad a devolver.', 400);
    END IF;

    -- Importes proporcionales a lo cobrado. Si con esta devolución vuelve toda la venta,
    -- la última línea absorbe los céntimos para que lo devuelto sume exactamente lo cobrado.
    SELECT CASE WHEN sum(vd.subtotal) > 0 THEN v.total / sum(vd.subtotal) ELSE 1 END INTO v_factor
    FROM venta_detalle vd WHERE vd.venta_id = v.id;
    UPDATE tmp_devolucion SET monto = round(subtotal / vendida * cantidad * coalesce(v_factor, 1), 2);
    SELECT bool_and(vd.cantidad <= coalesce((SELECT sum(dd.cantidad) FROM devolucion_detalle dd WHERE dd.venta_detalle_id = vd.id), 0)
                                   + coalesce((SELECT t.cantidad FROM tmp_devolucion t WHERE t.detalle_id = vd.id), 0))
    INTO v_completa
    FROM venta_detalle vd WHERE vd.venta_id = v.id;
    IF v_completa THEN
        UPDATE tmp_devolucion SET monto = monto + (v.total - coalesce((SELECT sum(d.total) FROM devolucion d WHERE d.venta_id = v.id), 0))
                                         - (SELECT sum(x.monto) FROM tmp_devolucion x)
        WHERE orden = (SELECT max(x.orden) FROM tmp_devolucion x);
    END IF;
    SELECT sum(t.monto) INTO v_total FROM tmp_devolucion t;
    IF v_total <= 0 THEN
        PERFORM sp_error('monto_invalido', 'El importe a devolver debe ser mayor a cero.', 400);
    END IF;

    -- Reembolso por un medio usado en la compra, sin superar lo pagado por ese medio.
    SELECT sum(c.monto) FILTER (WHERE c.metodo = v_metodo),
           string_agg(DISTINCT c.metodo, ', ' ORDER BY c.metodo)
    INTO v_pagado, v_usados
    FROM sp_venta_cobros(v.id) c;
    IF v_pagado IS NULL THEN
        PERFORM sp_error('metodo_invalido', 'El reembolso debe hacerse por un medio usado en la compra (' || coalesce(v_usados, '') || ').', 400);
    END IF;
    SELECT coalesce(sum(d.total), 0) INTO v_ya FROM devolucion d WHERE d.venta_id = v.id AND d.metodo_reembolso = v_metodo;
    IF v_total > v_pagado - v_ya THEN
        PERFORM sp_error('monto_excede_medio', 'Por ' || v_metodo || ' solo quedan S/ ' || (v_pagado - v_ya)
                         || ' por devolver. Elija otro medio.', 409);
    END IF;
    IF v_metodo = 'efectivo' THEN
        v_disponible := (sp_caja_resumen(v_caja, p_cfg) ->> 'efectivo_esperado')::numeric;
        IF v_total > v_disponible THEN
            PERFORM sp_error('efectivo_insuficiente', 'La gaveta no tiene efectivo suficiente (S/ ' || sp_float_txt(v_disponible)
                             || '). Use otro medio.', 409);
        END IF;
    ELSE
        v_nro := upper(regexp_replace(coalesce(p_datos ->> 'nro_operacion', ''), '\s+', '', 'g'));
        IF v_nro !~ '^[A-Z0-9-]{4,30}$' THEN
            PERFORM sp_error('operacion_requerida', 'Ingrese el N° de operación del extorno (4 a 30 caracteres).', 400);
        END IF;
    END IF;
    CALL sp_autorizacion_consumir(p_token_hash, 'DEVOLUCION', p_usuario_id, v.id, v_total, v_aut, v_supervisor, v_comentario);

    -- Cabecera (código D-000001 por trigger), detalle y reingreso al stock con su traza.
    INSERT INTO devolucion (
        codigo, venta_id, caja_id, usuario_id, autorizada_por_id, fecha, motivo, cod_motivo, total,
        metodo_reembolso, nro_operacion, estado_sunat, sunat_intentos
    )
    VALUES (
        'TMP', v.id, v_caja, p_usuario_id, v_supervisor, sp_ahora(), left(v_motivo, 240),
        CASE WHEN v_completa AND NOT EXISTS (SELECT 1 FROM devolucion d WHERE d.venta_id = v.id) THEN '06' ELSE '07' END,
        v_total, v_metodo, v_nro, 'pendiente', 0
    )
    RETURNING id, codigo INTO p_devolucion_id, v_codigo;

    INSERT INTO devolucion_detalle (devolucion_id, venta_detalle_id, cantidad, monto, reingresa_stock)
    SELECT p_devolucion_id, t.detalle_id, t.cantidad, t.monto, t.reingresa FROM tmp_devolucion t ORDER BY t.orden;

    v_mov := (SELECT coalesce(jsonb_agg(jsonb_build_object('producto_id', t.producto_id, 'cantidad', t.cantidad) ORDER BY t.orden), '[]'::jsonb)
         FROM tmp_devolucion t WHERE t.reingresa AND t.producto_id IS NOT NULL);
    CALL sp_stock_mover(
        v_mov,
        'devolucion', p_usuario_id, 'Devolución ' || v_codigo || ' de ' || v.codigo, v.id);
    DROP TABLE tmp_devolucion;
END
$$;

CREATE FUNCTION sp_devolucion_obtener(p_id integer)
RETURNS TABLE (devolucion jsonb, venta jsonb)
LANGUAGE sql STABLE
AS $$
    SELECT sp_devolucion_json(d), (SELECT sp_venta_json(v) FROM venta v WHERE v.id = d.venta_id)
    FROM devolucion d WHERE d.id = p_id
$$;


-- =====================================================================================
-- 8. Comprobantes electrónicos (boleta, factura y nota de crédito)
--
--    La llamada HTTP a la API de facturación (fact_api -> SUNAT) se hace en Python; la
--    base de datos le entrega los datos del documento ya calculados (cliente, líneas con
--    su precio con IGV, documento que modifica) y después guarda el resultado: serie,
--    número, estado SUNAT y rutas del PDF, XML y CDR.
--    Clases de documento: venta, devolucion (caja), pedido_comprobante (boleta o nota de
--    un pedido online) y pedido_devolucion (devolución de un pedido entregado).
-- =====================================================================================

-- Cliente de una venta en caja para el comprobante (catálogo 06: 6 RUC, 1 DNI, 4 CE).
CREATE FUNCTION sp_cliente_comprobante(p_documento text, p_nombre text, p_direccion text, p_ubigeo text)
RETURNS jsonb
LANGUAGE sql IMMUTABLE
AS $$
    SELECT CASE WHEN coalesce(btrim(p_documento), '') = '' THEN NULL ELSE
        jsonb_build_object(
            'tipo_documento', CASE length(btrim(p_documento)) WHEN 11 THEN '6' WHEN 8 THEN '1' ELSE '4' END,
            'numero_documento', btrim(p_documento), 'razon_social', p_nombre)
        || CASE WHEN coalesce(p_direccion, '') <> '' THEN jsonb_build_object('direccion', left(p_direccion, 240)) ELSE '{}'::jsonb END
        || CASE WHEN coalesce(p_ubigeo, '') <> '' THEN jsonb_build_object('ubigeo', p_ubigeo) ELSE '{}'::jsonb END
    END
$$;

-- Cliente de un pedido online (la tienda solo pide DNI, CE o pasaporte).
CREATE FUNCTION sp_cliente_pedido(p pedido)
RETURNS jsonb
LANGUAGE sql IMMUTABLE
AS $$
    SELECT jsonb_build_object(
        'tipo_documento', CASE p.tipo_documento WHEN 'CE' THEN '4' WHEN 'PASAPORTE' THEN '7' ELSE '1' END,
        'numero_documento', p.nro_documento,
        'razon_social', left(p.nombres || ' ' || p.apellidos, 180))
$$;

-- Líneas de un pedido con el cupón repartido entre ellas (para que el comprobante cuadre).
-- El precio por unidad (con IGV) va como texto para no perder decimales en el JSON.
CREATE FUNCTION sp_lineas_pedido(p_pedido_id integer)
RETURNS jsonb
LANGUAGE sql STABLE
AS $$
    SELECT coalesce(jsonb_agg(jsonb_build_object(
               'codigo', coalesce(p.sku, d.producto_id::text), 'descripcion', coalesce(p.nombre, 'Producto'),
               'cantidad', d.cantidad,
               'precio', (d.subtotal / d.cantidad * (SELECT CASE WHEN sum(x.subtotal) > 0 THEN pe.total / sum(x.subtotal) ELSE 1 END
                                                     FROM pedido_detalle x WHERE x.pedido_id = d.pedido_id))::text)
           ORDER BY d.id), '[]'::jsonb)
    FROM pedido_detalle d
    JOIN pedido pe ON pe.id = d.pedido_id
    LEFT JOIN producto p ON p.id = d.producto_id
    WHERE d.pedido_id = p_pedido_id
$$;

-- -------------------------------------------------------------------------------------
-- sp_documento_json (FUNCTION): todo lo que necesita el backend para emitir, guardar o
--   recuperar los archivos de un documento. p_completo agrega cliente y líneas.
-- -------------------------------------------------------------------------------------
CREATE FUNCTION sp_documento_json(p_clase text, p_id integer, p_cfg jsonb, p_completo boolean)
RETURNS jsonb
LANGUAGE plpgsql STABLE
AS $$
DECLARE
    v jsonb;
    v_extra jsonb := '{}'::jsonb;
    v_zona integer := sp_zona(p_cfg);
BEGIN
    IF p_clase = 'venta' THEN
        SELECT jsonb_build_object(
                   'documento', coalesce(x.tipo_comprobante, CASE WHEN length(coalesce(x.cliente_documento, '')) = 11 THEN 'factura' ELSE 'boleta' END),
                   'tipo_comprobante', x.tipo_comprobante,
                   'emitible', coalesce(btrim(x.cliente_documento), '') <> '',
                   'id', x.id, 'codigo', x.codigo, 'fecha_local', sp_fecha_local(x.fecha, v_zona),
                   'comprobante_api_id', x.comprobante_api_id, 'comprobante_serie', x.comprobante_serie,
                   'comprobante_numero', x.comprobante_numero, 'comprobante_pdf', x.comprobante_pdf,
                   'comprobante_xml', x.comprobante_xml, 'comprobante_cdr', x.comprobante_cdr,
                   'estado_sunat', x.estado_sunat, 'sunat_mensaje', x.sunat_mensaje, 'sunat_intentos', x.sunat_intentos,
                   'meta', jsonb_build_object('cliente_documento', x.cliente_documento,
                                              'cliente_nombre', left(coalesce(x.cliente_nombre, ''), 200),
                                              'origen', 'venta', 'origen_codigo', x.codigo))
               || CASE WHEN p_completo THEN jsonb_build_object(
                      'cliente', sp_cliente_comprobante(x.cliente_documento, x.cliente_nombre, x.cliente_direccion, x.cliente_ubigeo),
                      'detalles', coalesce((SELECT jsonb_agg(jsonb_build_object(
                                     'codigo', coalesce(p.sku, d.producto_id::text), 'descripcion', coalesce(p.nombre, 'Producto'),
                                     'cantidad', d.cantidad,
                                     'precio', (d.subtotal / d.cantidad * (SELECT CASE WHEN sum(y.subtotal) > 0 THEN x.total / sum(y.subtotal) ELSE 1 END
                                                                           FROM venta_detalle y WHERE y.venta_id = x.id))::text)
                                     ORDER BY d.id)
                                  FROM venta_detalle d LEFT JOIN producto p ON p.id = d.producto_id
                                  WHERE d.venta_id = x.id), '[]'::jsonb))
                  ELSE '{}'::jsonb END
        INTO v FROM venta x WHERE x.id = p_id;

    ELSIF p_clase = 'devolucion' THEN
        SELECT jsonb_build_object(
                   'documento', 'nota_credito', 'id', d.id, 'codigo', d.codigo, 'fecha_local', sp_fecha_local(d.fecha, v_zona),
                   'comprobante_api_id', d.comprobante_api_id, 'comprobante_serie', d.comprobante_serie,
                   'comprobante_numero', d.comprobante_numero, 'comprobante_pdf', d.comprobante_pdf,
                   'comprobante_xml', d.comprobante_xml, 'comprobante_cdr', d.comprobante_cdr,
                   'estado_sunat', d.estado_sunat, 'sunat_mensaje', d.sunat_mensaje, 'sunat_intentos', d.sunat_intentos,
                   'afecta_factura', x.tipo_comprobante = 'factura',
                   'meta', jsonb_build_object('cliente_documento', x.cliente_documento,
                                              'cliente_nombre', left(coalesce(x.cliente_nombre, ''), 200),
                                              'origen', 'devolucion', 'origen_codigo', d.codigo))
               || CASE WHEN p_completo THEN jsonb_build_object(
                      'doc_afectado', jsonb_build_object('tipo', CASE WHEN x.tipo_comprobante = 'factura' THEN '01' ELSE '03' END,
                                                         'numero', concat(x.comprobante_serie, '-', x.comprobante_numero)),
                      'cod_motivo', d.cod_motivo, 'des_motivo', left(d.motivo, 250),
                      'cliente', sp_cliente_comprobante(x.cliente_documento, x.cliente_nombre, x.cliente_direccion, x.cliente_ubigeo),
                      'detalles', coalesce((SELECT jsonb_agg(jsonb_build_object(
                                     'codigo', coalesce(p.sku, vd.producto_id::text), 'descripcion', coalesce(p.nombre, 'Producto'),
                                     'cantidad', dd.cantidad, 'precio', (dd.monto / dd.cantidad)::text) ORDER BY dd.id)
                                  FROM devolucion_detalle dd
                                  JOIN venta_detalle vd ON vd.id = dd.venta_detalle_id
                                  LEFT JOIN producto p ON p.id = vd.producto_id
                                  WHERE dd.devolucion_id = d.id), '[]'::jsonb))
                  ELSE '{}'::jsonb END
        INTO v FROM devolucion d JOIN venta x ON x.id = d.venta_id WHERE d.id = p_id;

    ELSIF p_clase = 'pedido_comprobante' THEN
        SELECT jsonb_build_object(
                   'documento', c.tipo, 'tipo', c.tipo, 'id', c.id, 'pedido_id', pe.id,
                   'codigo', pe.codigo || CASE WHEN c.tipo = 'nota_credito' THEN '-NC' ELSE '-BV' END,
                   'fecha_local', sp_fecha_local(c.fecha, v_zona),
                   'comprobante_api_id', c.comprobante_api_id, 'comprobante_serie', c.comprobante_serie,
                   'comprobante_numero', c.comprobante_numero, 'comprobante_pdf', c.comprobante_pdf,
                   'comprobante_xml', c.comprobante_xml, 'comprobante_cdr', c.comprobante_cdr,
                   'estado_sunat', c.estado_sunat, 'sunat_mensaje', c.sunat_mensaje, 'sunat_intentos', c.sunat_intentos,
                   'meta', jsonb_build_object('cliente_documento', pe.nro_documento,
                                              'cliente_nombre', left(pe.nombres || ' ' || pe.apellidos, 200),
                                              'origen', 'pedido', 'origen_codigo', pe.codigo))
               || CASE WHEN p_completo THEN jsonb_build_object(
                      'cliente', sp_cliente_pedido(pe),
                      'detalles', sp_lineas_pedido(pe.id),
                      'cod_motivo', '01', 'des_motivo', left(coalesce(c.motivo, 'Anulación del pedido'), 250),
                      'doc_afectado', (SELECT jsonb_build_object('tipo', '03', 'numero', concat(b.comprobante_serie, '-', b.comprobante_numero))
                                       FROM pedido_comprobante b WHERE b.pedido_id = pe.id AND b.tipo = 'boleta'))
                  ELSE '{}'::jsonb END
        INTO v FROM pedido_comprobante c JOIN pedido pe ON pe.id = c.pedido_id WHERE c.id = p_id;

    ELSIF p_clase = 'pedido_devolucion' THEN
        SELECT jsonb_build_object(
                   'documento', 'nota_credito', 'id', d.id, 'pedido_id', pe.id, 'codigo', d.codigo,
                   'fecha_local', sp_fecha_local(d.fecha, v_zona),
                   'comprobante_api_id', d.comprobante_api_id, 'comprobante_serie', d.comprobante_serie,
                   'comprobante_numero', d.comprobante_numero, 'comprobante_pdf', d.comprobante_pdf,
                   'comprobante_xml', d.comprobante_xml, 'comprobante_cdr', d.comprobante_cdr,
                   'estado_sunat', d.estado_sunat, 'sunat_mensaje', d.sunat_mensaje, 'sunat_intentos', d.sunat_intentos,
                   'meta', jsonb_build_object('cliente_documento', pe.nro_documento,
                                              'cliente_nombre', left(pe.nombres || ' ' || pe.apellidos, 200),
                                              'origen', 'pedido_devolucion', 'origen_codigo', d.codigo))
               || CASE WHEN p_completo THEN jsonb_build_object(
                      'cliente', sp_cliente_pedido(pe),
                      'cod_motivo', d.cod_motivo, 'des_motivo', left(d.motivo, 250),
                      'doc_afectado', (SELECT jsonb_build_object('tipo', '03', 'numero', concat(b.comprobante_serie, '-', b.comprobante_numero))
                                       FROM pedido_comprobante b WHERE b.pedido_id = pe.id AND b.tipo = 'boleta'),
                      'detalles', coalesce((SELECT jsonb_agg(jsonb_build_object(
                                     'codigo', coalesce(p.sku, pd.producto_id::text), 'descripcion', coalesce(p.nombre, 'Producto'),
                                     'cantidad', dd.cantidad, 'precio', (dd.monto / dd.cantidad)::text) ORDER BY dd.id)
                                  FROM pedido_devolucion_detalle dd
                                  JOIN pedido_detalle pd ON pd.id = dd.pedido_detalle_id
                                  LEFT JOIN producto p ON p.id = pd.producto_id
                                  WHERE dd.devolucion_id = d.id), '[]'::jsonb))
                  ELSE '{}'::jsonb END
        INTO v FROM pedido_devolucion d JOIN pedido pe ON pe.id = d.pedido_id WHERE d.id = p_id;
    ELSE
        RAISE EXCEPTION 'Clase de documento desconocida: %', p_clase;
    END IF;
    RETURN v || jsonb_build_object('clase', p_clase);
END
$$;

CREATE FUNCTION sp_documento_datos(p_clase text, p_id integer, p_cfg jsonb)
RETURNS TABLE (documento jsonb)
LANGUAGE sql STABLE
AS $$
    SELECT d FROM (SELECT sp_documento_json(p_clase, p_id, p_cfg, true) AS d) x WHERE x.d IS NOT NULL
$$;

-- -------------------------------------------------------------------------------------
-- sp_documento_guardar (PROCEDURE): guarda el resultado de la emisión (o de la
--   recuperación de archivos). Solo se cambian las columnas presentes en p_datos.
-- -------------------------------------------------------------------------------------
CREATE PROCEDURE sp_documento_guardar(p_clase text, p_id integer, p_datos jsonb)
LANGUAGE plpgsql
AS $$
BEGIN
    IF p_clase = 'venta' THEN
        UPDATE venta SET
            tipo_comprobante = CASE WHEN p_datos ? 'tipo_comprobante' THEN p_datos ->> 'tipo_comprobante' ELSE tipo_comprobante END,
            comprobante_api_id = CASE WHEN p_datos ? 'comprobante_api_id' THEN (p_datos ->> 'comprobante_api_id')::integer ELSE comprobante_api_id END,
            comprobante_serie = CASE WHEN p_datos ? 'comprobante_serie' THEN p_datos ->> 'comprobante_serie' ELSE comprobante_serie END,
            comprobante_numero = CASE WHEN p_datos ? 'comprobante_numero' THEN p_datos ->> 'comprobante_numero' ELSE comprobante_numero END,
            comprobante_pdf = CASE WHEN p_datos ? 'comprobante_pdf' THEN p_datos ->> 'comprobante_pdf' ELSE comprobante_pdf END,
            comprobante_xml = CASE WHEN p_datos ? 'comprobante_xml' THEN p_datos ->> 'comprobante_xml' ELSE comprobante_xml END,
            comprobante_cdr = CASE WHEN p_datos ? 'comprobante_cdr' THEN p_datos ->> 'comprobante_cdr' ELSE comprobante_cdr END,
            estado_sunat = CASE WHEN p_datos ? 'estado_sunat' THEN p_datos ->> 'estado_sunat' ELSE estado_sunat END,
            sunat_mensaje = CASE WHEN p_datos ? 'sunat_mensaje' THEN left(p_datos ->> 'sunat_mensaje', 300) ELSE sunat_mensaje END,
            sunat_intentos = CASE WHEN p_datos ? 'sunat_intentos' THEN (p_datos ->> 'sunat_intentos')::integer ELSE sunat_intentos END
        WHERE id = p_id;
    ELSIF p_clase = 'devolucion' THEN
        UPDATE devolucion SET
            comprobante_api_id = CASE WHEN p_datos ? 'comprobante_api_id' THEN (p_datos ->> 'comprobante_api_id')::integer ELSE comprobante_api_id END,
            comprobante_serie = CASE WHEN p_datos ? 'comprobante_serie' THEN p_datos ->> 'comprobante_serie' ELSE comprobante_serie END,
            comprobante_numero = CASE WHEN p_datos ? 'comprobante_numero' THEN p_datos ->> 'comprobante_numero' ELSE comprobante_numero END,
            comprobante_pdf = CASE WHEN p_datos ? 'comprobante_pdf' THEN p_datos ->> 'comprobante_pdf' ELSE comprobante_pdf END,
            comprobante_xml = CASE WHEN p_datos ? 'comprobante_xml' THEN p_datos ->> 'comprobante_xml' ELSE comprobante_xml END,
            comprobante_cdr = CASE WHEN p_datos ? 'comprobante_cdr' THEN p_datos ->> 'comprobante_cdr' ELSE comprobante_cdr END,
            estado_sunat = CASE WHEN p_datos ? 'estado_sunat' THEN p_datos ->> 'estado_sunat' ELSE estado_sunat END,
            sunat_mensaje = CASE WHEN p_datos ? 'sunat_mensaje' THEN left(p_datos ->> 'sunat_mensaje', 300) ELSE sunat_mensaje END,
            sunat_intentos = CASE WHEN p_datos ? 'sunat_intentos' THEN (p_datos ->> 'sunat_intentos')::integer ELSE sunat_intentos END
        WHERE id = p_id;
    ELSIF p_clase = 'pedido_comprobante' THEN
        UPDATE pedido_comprobante SET
            comprobante_api_id = CASE WHEN p_datos ? 'comprobante_api_id' THEN (p_datos ->> 'comprobante_api_id')::integer ELSE comprobante_api_id END,
            comprobante_serie = CASE WHEN p_datos ? 'comprobante_serie' THEN p_datos ->> 'comprobante_serie' ELSE comprobante_serie END,
            comprobante_numero = CASE WHEN p_datos ? 'comprobante_numero' THEN p_datos ->> 'comprobante_numero' ELSE comprobante_numero END,
            comprobante_pdf = CASE WHEN p_datos ? 'comprobante_pdf' THEN p_datos ->> 'comprobante_pdf' ELSE comprobante_pdf END,
            comprobante_xml = CASE WHEN p_datos ? 'comprobante_xml' THEN p_datos ->> 'comprobante_xml' ELSE comprobante_xml END,
            comprobante_cdr = CASE WHEN p_datos ? 'comprobante_cdr' THEN p_datos ->> 'comprobante_cdr' ELSE comprobante_cdr END,
            estado_sunat = CASE WHEN p_datos ? 'estado_sunat' THEN p_datos ->> 'estado_sunat' ELSE estado_sunat END,
            sunat_mensaje = CASE WHEN p_datos ? 'sunat_mensaje' THEN left(p_datos ->> 'sunat_mensaje', 300) ELSE sunat_mensaje END,
            sunat_intentos = CASE WHEN p_datos ? 'sunat_intentos' THEN (p_datos ->> 'sunat_intentos')::integer ELSE sunat_intentos END
        WHERE id = p_id;
    ELSIF p_clase = 'pedido_devolucion' THEN
        UPDATE pedido_devolucion SET
            comprobante_api_id = CASE WHEN p_datos ? 'comprobante_api_id' THEN (p_datos ->> 'comprobante_api_id')::integer ELSE comprobante_api_id END,
            comprobante_serie = CASE WHEN p_datos ? 'comprobante_serie' THEN p_datos ->> 'comprobante_serie' ELSE comprobante_serie END,
            comprobante_numero = CASE WHEN p_datos ? 'comprobante_numero' THEN p_datos ->> 'comprobante_numero' ELSE comprobante_numero END,
            comprobante_pdf = CASE WHEN p_datos ? 'comprobante_pdf' THEN p_datos ->> 'comprobante_pdf' ELSE comprobante_pdf END,
            comprobante_xml = CASE WHEN p_datos ? 'comprobante_xml' THEN p_datos ->> 'comprobante_xml' ELSE comprobante_xml END,
            comprobante_cdr = CASE WHEN p_datos ? 'comprobante_cdr' THEN p_datos ->> 'comprobante_cdr' ELSE comprobante_cdr END,
            estado_sunat = CASE WHEN p_datos ? 'estado_sunat' THEN p_datos ->> 'estado_sunat' ELSE estado_sunat END,
            sunat_mensaje = CASE WHEN p_datos ? 'sunat_mensaje' THEN left(p_datos ->> 'sunat_mensaje', 300) ELSE sunat_mensaje END,
            sunat_intentos = CASE WHEN p_datos ? 'sunat_intentos' THEN (p_datos ->> 'sunat_intentos')::integer ELSE sunat_intentos END
        WHERE id = p_id;
    ELSE
        RAISE EXCEPTION 'Clase de documento desconocida: %', p_clase;
    END IF;
END
$$;

-- Comprobantes aceptados por la SUNAT (sincronización del gestor documental y respaldo).
-- Filtros opcionales: serie y número (sin ceros a la izquierda).
CREATE FUNCTION sp_documentos_aceptados(p_serie text, p_numero text, p_cfg jsonb)
RETURNS TABLE (documento jsonb)
LANGUAGE sql STABLE
AS $$
    SELECT sp_documento_json(d.clase, d.id, p_cfg, false)
    FROM (
        SELECT 'venta' AS clase, v.id, 1 AS grupo, v.comprobante_serie AS serie, v.comprobante_numero AS numero
        FROM venta v WHERE v.estado_sunat = 'aceptado'
        UNION ALL
        SELECT 'devolucion', d.id, 2, d.comprobante_serie, d.comprobante_numero FROM devolucion d WHERE d.estado_sunat = 'aceptado'
        UNION ALL
        SELECT 'pedido_devolucion', d.id, 3, d.comprobante_serie, d.comprobante_numero FROM pedido_devolucion d WHERE d.estado_sunat = 'aceptado'
        UNION ALL
        SELECT 'pedido_comprobante', c.id, 4, c.comprobante_serie, c.comprobante_numero FROM pedido_comprobante c WHERE c.estado_sunat = 'aceptado'
    ) d
    WHERE (p_serie IS NULL OR d.serie = p_serie)
      AND (p_numero IS NULL OR ltrim(coalesce(d.numero, ''), '0') = ltrim(p_numero, '0'))
    ORDER BY d.grupo, d.id
$$;

-- Archivos del índice que ya ningún comprobante usa (p. ej. la copia que quedó cuando un
-- comprobante se volvió a descargar en su carpeta nueva). Se respetan los guardados en
-- los últimos p_minutos por si hay una emisión en curso.
CREATE FUNCTION sp_archivos_huerfanos(p_minutos integer)
RETURNS TABLE (ruta text)
LANGUAGE sql STABLE
AS $$
    WITH en_uso AS (
        SELECT unnest(ARRAY[v.comprobante_pdf, v.comprobante_xml, v.comprobante_cdr]) AS ruta FROM venta v
        UNION SELECT unnest(ARRAY[d.comprobante_pdf, d.comprobante_xml, d.comprobante_cdr]) FROM devolucion d
        UNION SELECT unnest(ARRAY[d.comprobante_pdf, d.comprobante_xml, d.comprobante_cdr]) FROM pedido_devolucion d
        UNION SELECT unnest(ARRAY[c.comprobante_pdf, c.comprobante_xml, c.comprobante_cdr]) FROM pedido_comprobante c
    )
    SELECT a.ruta::text
    FROM comprobante_archivo a
    WHERE a.fecha_guardado < sp_ahora() - make_interval(mins => p_minutos)
      AND NOT EXISTS (SELECT 1 FROM en_uso u WHERE u.ruta = a.ruta)
    ORDER BY a.id
$$;


-- =====================================================================================
-- 9. Tienda online: catálogo público, carrito, cuentas de clientes y pedidos
--
--    El cliente usa su propio correo (Gmail, Outlook...) y entra con contraseña, con
--    Google o con un código enviado a su correo. Compra con recojo en sede (sin delivery).
--    En Python quedan: el hash de la contraseña y del código, la validación del token de
--    Google, el envío de correos y los números aleatorios (CIP de PagoEfectivo, operación
--    de la pasarela de pruebas). Todo lo demás (precios, stock, reglas) se hace aquí.
-- =====================================================================================

-- Producto para la tienda (tarjeta del catálogo) con su precio de oferta.
CREATE FUNCTION sp_producto_publico(p producto, p_momento timestamptz)
RETURNS jsonb
LANGUAGE sql STABLE
AS $$
    SELECT jsonb_build_object(
               'id', p.id, 'sku', p.sku, 'codigo', p.codigo, 'nombre', p.nombre,
               'marca', m.nombre, 'marca_id', p.marca_id,
               'familia', f.nombre, 'familia_id', p.categoria_id, 'familia_codigo', f.codigo,
               'subfamilia', s.nombre, 'imagen_url', p.imagen_url, 'stock', p.stock, 'disponible', p.stock > 0)
           || sp_precio_info(p, 'online', p_momento)
    FROM (SELECT 1) AS uno
    LEFT JOIN categoria f ON f.id = p.categoria_id
    LEFT JOIN subfamilia s ON s.id = p.subfamilia_id
    LEFT JOIN marca m ON m.id = p.marca_id
$$;

-- Venta cruzada: qué familias complementan a cada familia (por código de familia).
CREATE FUNCTION sp_familias_complemento(p_codigo text)
RETURNS text[]
LANGUAGE sql IMMUTABLE
AS $$
    SELECT CASE p_codigo
        WHEN '10' THEN ARRAY['80', '50', '15']   -- laptops -> mouse/teclado/monitor, audífonos, impresoras
        WHEN '15' THEN ARRAY['10', '80']
        WHEN '20' THEN ARRAY['80', '50', '60']   -- celulares -> cargadores, audífonos, smartwatch
        WHEN '30' THEN ARRAY['50', '80']
        WHEN '40' THEN ARRAY['50', '90', '70']   -- TV -> audio, smart home, consolas
        WHEN '50' THEN ARRAY['20', '60']
        WHEN '60' THEN ARRAY['20', '50']
        WHEN '70' THEN ARRAY['50', '40', '80']
        WHEN '80' THEN ARRAY['50', '80', '60']
        WHEN '90' THEN ARRAY['90', '15', '50']
        ELSE ARRAY[]::text[]
    END
$$;

-- -------------------------------------------------------------------------------------
-- sp_venta_cruzada (FUNCTION): productos de familias complementarias a los que el cliente
--   ve o lleva, primero los que tienen promoción. Más baratos que lo que ya lleva (a un
--   cargador no se le sugiere una laptop) y como máximo 3 por familia.
-- -------------------------------------------------------------------------------------
CREATE FUNCTION sp_venta_cruzada(p_base integer[], p_excluir integer[], p_limite integer, p_momento timestamptz)
RETURNS jsonb
LANGUAGE sql STABLE
AS $$
    WITH base AS (
        SELECT p.id, p.precio, p.subfamilia_id, f.codigo AS familia
        FROM producto p LEFT JOIN categoria f ON f.id = p.categoria_id
        WHERE p.id = ANY (p_base)
    ),
    codigos AS (  -- familias complementarias en orden de preferencia
        SELECT c.codigo, min(c.pos) AS pos
        FROM (SELECT x.codigo, row_number() OVER (ORDER BY b.familia, x.o) AS pos
              FROM (SELECT DISTINCT familia FROM base WHERE familia IS NOT NULL) b
              CROSS JOIN LATERAL unnest(sp_familias_complemento(b.familia)) WITH ORDINALITY AS x(codigo, o)) c
        GROUP BY c.codigo
    ),
    candidatos AS (
        SELECT p.id, p.categoria_id, p.precio, k.pos, sp_producto_publico(p, p_momento) AS j
        FROM producto p
        JOIN categoria f ON f.id = p.categoria_id
        JOIN codigos k ON k.codigo = f.codigo
        WHERE p.activo AND p.sku IS NOT NULL AND p.stock > 0
          AND NOT p.id = ANY (coalesce(p_excluir, '{}'))
          AND p.precio <= (SELECT greatest(max(b.precio) * 0.6, 150.0) FROM base b)
          AND NOT EXISTS (SELECT 1 FROM base b WHERE b.subfamilia_id IS NOT DISTINCT FROM p.subfamilia_id)
    ),
    orden AS (
        SELECT c.j, c.pos, c.precio, c.id,
               jsonb_typeof(c.j -> 'promocion') = 'null' AS sin_promo,
               row_number() OVER (PARTITION BY c.categoria_id
                                  ORDER BY jsonb_typeof(c.j -> 'promocion') = 'null', c.pos, c.precio, c.id) AS n
        FROM candidatos c
    )
    SELECT coalesce(jsonb_agg(x.j ORDER BY x.sin_promo, x.pos, x.precio, x.id), '[]'::jsonb)
    FROM (SELECT o.j, o.sin_promo, o.pos, o.precio, o.id FROM orden o WHERE o.n <= 3
          ORDER BY o.sin_promo, o.pos, o.precio, o.id LIMIT p_limite) x
$$;

-- Familias y marcas que tienen productos a la venta (menú de la tienda).
CREATE FUNCTION sp_tienda_catalogo()
RETURNS TABLE (familias jsonb, marcas jsonb)
LANGUAGE sql STABLE
AS $$
    SELECT coalesce((SELECT jsonb_agg(jsonb_build_object(
                         'id', f.id, 'codigo', f.codigo, 'nombre', f.nombre, 'productos', c.n,
                         'subfamilias', coalesce((SELECT jsonb_agg(jsonb_build_object('id', s.id, 'nombre', s.nombre) ORDER BY s.codigo)
                                                  FROM subfamilia s WHERE s.familia_id = f.id), '[]'::jsonb))
                         ORDER BY f.codigo)
                     FROM categoria f
                     JOIN (SELECT p.categoria_id, count(p.id) AS n FROM producto p WHERE p.activo GROUP BY p.categoria_id) c
                       ON c.categoria_id = f.id), '[]'::jsonb),
           coalesce((SELECT jsonb_agg(jsonb_build_object('id', m.id, 'nombre', m.nombre, 'productos', c.n) ORDER BY m.nombre)
                     FROM marca m
                     JOIN (SELECT p.marca_id, count(p.id) AS n FROM producto p WHERE p.activo GROUP BY p.marca_id) c
                       ON c.marca_id = m.id), '[]'::jsonb)
$$;

-- -------------------------------------------------------------------------------------
-- sp_tienda_inicio (FUNCTION): portada de la tienda: banners de las promociones
--   destacadas, ofertas, últimos productos, los más vendidos y las promociones vigentes.
-- -------------------------------------------------------------------------------------
CREATE FUNCTION sp_tienda_inicio()
RETURNS TABLE (banners jsonb, ofertas jsonb, ultimos jsonb, mas_vendidos jsonb, promociones jsonb)
LANGUAGE sql STABLE
AS $$
    WITH pub AS (
        SELECT p.id, p.stock, p.marca_id, p.categoria_id, sp_producto_publico(p, sp_ahora()) AS j
        FROM producto p WHERE p.activo AND p.sku IS NOT NULL
    ),
    promos AS (
        SELECT pr.id, pr.fecha_fin, pr.destacada, sp_promo_publica(pr) AS j, pr AS fila
        FROM promocion pr WHERE sp_promo_vigente(pr, 'online', sp_ahora())
    ),
    banner AS (
        SELECT pr.id, pr.fecha_fin, pr.j, b.productos, b.maximo
        FROM promos pr
        CROSS JOIN LATERAL (
            SELECT jsonb_agg(t.j ORDER BY t.pct DESC, t.id) FILTER (WHERE t.n <= 3) AS productos, max(t.pct) AS maximo
            FROM (SELECT u.id, u.j, (u.j ->> 'descuento_pct')::integer AS pct,
                         row_number() OVER (ORDER BY (u.j ->> 'descuento_pct')::integer DESC, u.id) AS n
                  FROM pub u
                  WHERE u.stock > 0 AND sp_promo_aplica(pr.fila, u.id, u.marca_id, u.categoria_id)) t
        ) b
        WHERE pr.destacada AND b.productos IS NOT NULL
    ),
    vendidos AS (
        SELECT vd.producto_id, row_number() OVER (ORDER BY sum(vd.cantidad) DESC, vd.producto_id) AS n
        FROM venta_detalle vd JOIN venta v ON v.id = vd.venta_id
        WHERE v.estado = 'completada'
        GROUP BY vd.producto_id
        ORDER BY sum(vd.cantidad) DESC, vd.producto_id
        LIMIT 12
    ),
    top AS (
        SELECT u.j, row_number() OVER (ORDER BY v.n) AS n FROM vendidos v JOIN pub u ON u.id = v.producto_id
    ),
    relleno AS (  -- sin ventas suficientes: los de más stock (mayor rotación esperada)
        SELECT u.j, (SELECT count(t.n) FROM top t) + row_number() OVER (ORDER BY u.stock DESC, u.id) AS n
        FROM pub u WHERE u.id NOT IN (SELECT v.producto_id FROM vendidos v)
    )
    SELECT coalesce((SELECT jsonb_agg(b.j || jsonb_build_object('max_descuento', b.maximo, 'productos', b.productos)
                                      ORDER BY b.fecha_fin, b.id) FROM banner b), '[]'::jsonb),
           coalesce((SELECT jsonb_agg(x.j ORDER BY x.pct DESC, x.id) FROM (
                         SELECT u.j, u.id, (u.j ->> 'descuento_pct')::integer AS pct FROM pub u
                         WHERE (u.j ->> 'descuento_pct')::integer > 0 AND u.stock > 0
                         ORDER BY (u.j ->> 'descuento_pct')::integer DESC, u.id LIMIT 12) x), '[]'::jsonb),
           coalesce((SELECT jsonb_agg(x.j ORDER BY x.id DESC) FROM (
                         SELECT u.j, u.id FROM pub u WHERE u.stock > 0 ORDER BY u.id DESC LIMIT 12) x), '[]'::jsonb),
           coalesce((SELECT jsonb_agg(x.j ORDER BY x.n) FROM (
                         SELECT t.j, t.n FROM top t
                         UNION ALL
                         SELECT r.j, r.n FROM relleno r WHERE (SELECT count(t.n) FROM top t) < 8 AND r.n <= 12) x
                     WHERE x.n <= 12), '[]'::jsonb),
           coalesce((SELECT jsonb_agg(pr.j ORDER BY pr.fecha_fin, pr.id) FROM promos pr), '[]'::jsonb)
$$;

-- -------------------------------------------------------------------------------------
-- sp_tienda_buscar (FUNCTION): búsqueda del catálogo con filtros opcionales (NULL = sin
--   filtro), orden y paginación. Cada palabra (hasta 5) debe aparecer en el nombre, SKU,
--   código o marca. El total se devuelve aparte.
-- -------------------------------------------------------------------------------------
CREATE FUNCTION sp_tienda_buscar(
    p_q text, p_familia integer, p_marca integer, p_promocion integer, p_ofertas boolean, p_orden text,
    p_pagina integer, p_por_pagina integer
)
RETURNS TABLE (productos jsonb, total bigint, pages integer)
LANGUAGE sql STABLE
AS $$
    WITH palabras AS (
        SELECT w FROM unnest((regexp_split_to_array(btrim(coalesce(p_q, ''), E' \t\n\r'), '\s+'))[1:5]) AS w WHERE w <> ''
    ),
    sel AS (
        SELECT p.id, sp_producto_publico(p, sp_ahora()) AS j
        FROM producto p LEFT JOIN marca m ON m.id = p.marca_id
        WHERE p.activo AND p.sku IS NOT NULL
          AND (coalesce(p_familia, 0) = 0 OR p.categoria_id = p_familia)
          AND (coalesce(p_marca, 0) = 0 OR p.marca_id = p_marca)
          AND NOT EXISTS (SELECT 1 FROM palabras x
                          WHERE NOT (p.nombre ILIKE sp_like(x.w, 100) OR p.sku ILIKE sp_like(x.w, 100)
                                     OR p.codigo ILIKE sp_like(x.w, 100) OR coalesce(m.nombre ILIKE sp_like(x.w, 100), false)))
    ),
    fil AS (
        SELECT s.id, s.j, (s.j ->> 'precio')::numeric AS precio, (s.j ->> 'descuento_pct')::integer AS pct,
               jsonb_typeof(s.j -> 'promocion') <> 'null' AS con_promo, (s.j ->> 'disponible')::boolean AS disponible
        FROM sel s
        WHERE (coalesce(p_promocion, 0) = 0 OR (s.j -> 'promocion' ->> 'id')::integer = p_promocion)
          AND (NOT coalesce(p_ofertas, false) OR jsonb_typeof(s.j -> 'promocion') <> 'null')
    ),
    ordenado AS (
        SELECT f.j, row_number() OVER (ORDER BY
                   CASE WHEN p_orden = 'precio_asc' THEN f.precio END,
                   CASE WHEN p_orden = 'precio_desc' THEN f.precio END DESC,
                   CASE WHEN p_orden = 'descuento' THEN f.pct END DESC,
                   CASE WHEN p_orden = 'nuevos' THEN f.id END DESC,
                   CASE WHEN coalesce(p_orden, '') NOT IN ('precio_asc', 'precio_desc', 'descuento', 'nuevos')
                        THEN ARRAY[(NOT f.disponible)::integer, (NOT f.con_promo)::integer, -f.pct] END,
                   f.id) AS n
        FROM fil f
    )
    SELECT coalesce((SELECT jsonb_agg(o.j ORDER BY o.n) FROM ordenado o
                     WHERE o.n > (p_pagina - 1) * p_por_pagina AND o.n <= p_pagina * p_por_pagina), '[]'::jsonb),
           (SELECT count(f.id) FROM fil f),
           greatest(1, ceil((SELECT count(f.id) FROM fil f)::numeric / p_por_pagina)::integer)
$$;

-- Detalle de un producto (por SKU o código) con productos relacionados.
CREATE FUNCTION sp_tienda_producto(p_sku text)
RETURNS TABLE (producto jsonb, llevalos_juntos jsonb, misma_marca jsonb, misma_familia jsonb)
LANGUAGE plpgsql STABLE
AS $$
DECLARE
    v record;
BEGIN
    SELECT p.id, p.marca_id, p.categoria_id, p.descripcion, sp_producto_publico(p, sp_ahora()) AS j, p AS fila
    INTO v FROM producto p
    WHERE p.activo AND p.sku IS NOT NULL AND (p.sku = p_sku OR p.codigo = p_sku)
    ORDER BY p.id LIMIT 1;
    IF v.id IS NULL THEN
        PERFORM sp_error('producto_no_encontrado', 'El producto no existe o ya no está a la venta.', 404);
    END IF;
    -- Todas las promociones que aplican (por ejemplo 2x1 además de un precio especial).
    producto := v.j || jsonb_build_object('descripcion', v.descripcion, 'promociones', coalesce((
        SELECT jsonb_agg(sp_promo_publica(pr) ORDER BY pr.id) FROM promocion pr
        WHERE sp_promo_vigente(pr, 'online', sp_ahora()) AND sp_promo_aplica(pr, v.id, v.marca_id, v.categoria_id)), '[]'::jsonb));
    llevalos_juntos := sp_venta_cruzada(ARRAY[v.id], ARRAY[v.id], 3, sp_ahora());
    misma_marca := coalesce((SELECT jsonb_agg(x.j ORDER BY x.otra, x.id) FROM (
        SELECT sp_producto_publico(p, sp_ahora()) AS j, p.categoria_id <> v.categoria_id AS otra, p.id
        FROM producto p WHERE p.activo AND p.sku IS NOT NULL AND p.marca_id = v.marca_id AND p.id <> v.id AND p.stock > 0
        ORDER BY p.categoria_id <> v.categoria_id, p.id LIMIT 10) x), '[]'::jsonb);
    misma_familia := coalesce((SELECT jsonb_agg(x.j ORDER BY x.id) FROM (
        SELECT sp_producto_publico(p, sp_ahora()) AS j, p.id
        FROM producto p WHERE p.activo AND p.sku IS NOT NULL AND p.categoria_id = v.categoria_id AND p.id <> v.id
          AND p.marca_id <> v.marca_id AND p.stock > 0
        ORDER BY p.id LIMIT 10) x), '[]'::jsonb);
    RETURN NEXT;
END
$$;

-- -------------------------------------------------------------------------------------
-- sp_lineas_tienda (FUNCTION): ítems del carrito online. Hasta 50 ítems; un dato no
--   válido rechaza el carrito; máximo 20 unidades por producto; solo productos activos.
--   p_bloquear: al crear el pedido se bloquean las filas de los productos (FOR UPDATE).
-- -------------------------------------------------------------------------------------
CREATE FUNCTION sp_lineas_tienda(p_items jsonb)
RETURNS jsonb
LANGUAGE plpgsql STABLE
AS $$
DECLARE
    v_lineas jsonb;
BEGIN
    IF jsonb_typeof(p_items) IS DISTINCT FROM 'array' OR jsonb_array_length(p_items) = 0 THEN
        PERFORM sp_error('carrito_vacio', 'Tu carrito está vacío.', 400);
    END IF;
    IF EXISTS (SELECT 1 FROM jsonb_array_elements(p_items) WITH ORDINALITY AS t(e, orden)
               WHERE t.orden <= 50 AND (jsonb_typeof(t.e) <> 'object' OR sp_json_entero(t.e -> 'producto_id') IS NULL
                                        OR (sp_json_verdad(t.e -> 'cantidad') AND sp_json_entero(t.e -> 'cantidad') IS NULL))) THEN
        PERFORM sp_error('carrito_invalido', 'El carrito tiene datos no válidos.', 400);
    END IF;
    SELECT coalesce(jsonb_agg(jsonb_build_object('producto_id', g.producto_id, 'cantidad', g.cantidad) ORDER BY g.orden), '[]'::jsonb)
    INTO v_lineas
    FROM (
        SELECT x.producto_id, least(sum(x.cantidad), 20) AS cantidad, min(x.orden) AS orden
        FROM (SELECT t.orden, sp_json_entero(t.e -> 'producto_id') AS producto_id,
                     CASE WHEN sp_json_verdad(t.e -> 'cantidad') THEN sp_json_entero(t.e -> 'cantidad') ELSE 0 END AS cantidad
              FROM jsonb_array_elements(p_items) WITH ORDINALITY AS t(e, orden) WHERE t.orden <= 50) x
        WHERE x.cantidad > 0
        GROUP BY x.producto_id
    ) g
    JOIN producto p ON p.id = g.producto_id AND p.activo;
    RETURN v_lineas;
END
$$;

-- Cotización en formato de la tienda: cada línea con los datos del producto y la promoción aplicada.
CREATE FUNCTION sp_cotizacion_publica(p_cot jsonb)
RETURNS jsonb
LANGUAGE sql STABLE
AS $$
    SELECT jsonb_build_object(
        'items', coalesce((SELECT jsonb_agg(sp_producto_publico(p, sp_ahora()) || jsonb_build_object(
                     'cantidad', (i ->> 'cantidad')::integer, 'bruto', (i ->> 'bruto')::float8,
                     'descuento', (i ->> 'descuento')::float8, 'neto', (i ->> 'neto')::float8,
                     'sin_stock', p.stock < (i ->> 'cantidad')::integer,
                     'promocion_aplicada', CASE WHEN jsonb_typeof(i -> 'promocion') = 'object'
                                                THEN jsonb_build_object('nombre', i -> 'promocion' ->> 'nombre',
                                                                        'etiqueta', i -> 'promocion' ->> 'etiqueta') END)
                     ORDER BY o)
                   FROM jsonb_array_elements(p_cot -> 'items') WITH ORDINALITY AS x(i, o)
                   JOIN producto p ON p.id = (i ->> 'producto_id')::integer), '[]'::jsonb),
        'subtotal', (p_cot ->> 'subtotal')::float8, 'descuento', (p_cot ->> 'descuento')::float8,
        'descuento_cupon', (p_cot ->> 'descuento_cupon')::float8, 'total', (p_cot ->> 'total')::float8,
        'cupon', p_cot -> 'cupon',
        'cantidad', (SELECT coalesce(sum((i ->> 'cantidad')::integer), 0) FROM jsonb_array_elements(p_cot -> 'items') i))
$$;

-- -------------------------------------------------------------------------------------
-- sp_tienda_carrito (FUNCTION): precios del carrito con promociones y cupón, más
--   sugerencias de venta cruzada. Un cupón no válido no impide ver el carrito: se
--   informa en cupon_error y se cotiza sin él.
-- -------------------------------------------------------------------------------------
CREATE FUNCTION sp_tienda_carrito(p_datos jsonb)
RETURNS TABLE (carrito jsonb)
LANGUAGE plpgsql
AS $$
DECLARE
    v_lineas jsonb;
    v_cupon text := CASE WHEN sp_json_verdad(p_datos -> 'cupon') THEN p_datos ->> 'cupon' END;
    v_cot jsonb;
    v_error text;
    v_ids integer[];
BEGIN
    IF NOT sp_json_verdad(p_datos -> 'items') THEN
        carrito := jsonb_build_object('items', '[]'::jsonb, 'subtotal', 0, 'descuento', 0, 'descuento_cupon', 0,
                                      'total', 0, 'cupon', NULL, 'cantidad', 0, 'sugerencias', '[]'::jsonb);
        RETURN NEXT;
        RETURN;
    END IF;
    v_lineas := sp_lineas_tienda(p_datos -> 'items');
    BEGIN
        v_cot := sp_cotizar(v_lineas, 'online', v_cupon, sp_ahora());
    EXCEPTION WHEN SQLSTATE 'P0001' THEN
        IF v_cupon IS NULL THEN
            RAISE;
        END IF;
        GET STACKED DIAGNOSTICS v_error = PG_EXCEPTION_DETAIL;
        v_cot := sp_cotizar(v_lineas, 'online', NULL, sp_ahora());
    END;
    SELECT coalesce(array_agg((l ->> 'producto_id')::integer), '{}') INTO v_ids FROM jsonb_array_elements(v_lineas) l;
    carrito := sp_cotizacion_publica(v_cot)
               || jsonb_build_object('cupon_error', v_error, 'sugerencias', sp_venta_cruzada(v_ids, v_ids, 8, sp_ahora()));
    RETURN NEXT;
END
$$;

-- Sedes de recojo (la más cercana primero si se indica la ubicación).
CREATE FUNCTION sp_sedes(p_lat float8, p_lng float8)
RETURNS TABLE (sede jsonb)
LANGUAGE sql STABLE
AS $$
    SELECT jsonb_build_object('id', s.id, 'codigo', s.codigo, 'nombre', s.nombre, 'direccion', s.direccion,
                              'distrito', s.distrito, 'lat', s.lat, 'lng', s.lng, 'horario', s.horario, 'activa', s.activa)
           || CASE WHEN p_lat IS NOT NULL AND p_lng IS NOT NULL
                   THEN jsonb_build_object('distancia_km', round(d.km::numeric, 2)::float8) ELSE '{}'::jsonb END
    FROM sede s
    CROSS JOIN LATERAL (  -- distancia en km (fórmula del haversine)
        SELECT 2 * 6371.0 * asin(sqrt(
                   power(sin(radians(s.lat - p_lat) / 2), 2)
                   + cos(radians(p_lat)) * cos(radians(s.lat)) * power(sin(radians(s.lng - p_lng) / 2), 2))) AS km
    ) d
    WHERE s.activa
    ORDER BY CASE WHEN p_lat IS NOT NULL AND p_lng IS NOT NULL THEN d.km END, s.nombre COLLATE "C", s.id
$$;

-- ----- Cuentas de clientes -----

CREATE FUNCTION sp_cuenta_json(c cliente)
RETURNS jsonb
LANGUAGE sql IMMUTABLE
AS $$
    SELECT jsonb_build_object(
        'id', c.id, 'email', c.email, 'nombres', c.nombres, 'apellidos', c.apellidos,
        'tipo_documento', c.tipo_documento, 'nro_documento', c.nro_documento, 'celular', c.celular,
        'acepta_terminos', c.acepta_terminos, 'acepta_promociones', c.acepta_promociones,
        'tiene_password', coalesce(c.password_hash, '') <> '', 'con_google', coalesce(c.google_sub, '') <> '',
        'perfil_completo', coalesce(c.nombres, '') <> '' AND coalesce(c.apellidos, '') <> '' AND coalesce(c.tipo_documento, '') <> ''
                           AND coalesce(c.nro_documento, '') <> '' AND coalesce(c.celular, '') <> '')
$$;

CREATE FUNCTION sp_cuenta_json_id(p_id integer)
RETURNS jsonb
LANGUAGE sql STABLE
AS $$
    SELECT sp_cuenta_json(c) FROM cliente c WHERE c.id = p_id
$$;

-- Correo del cliente: formato válido y aviso de errores típicos (gmial.com -> gmail.com).
CREATE FUNCTION sp_email_validar(p_email text)
RETURNS TABLE (email text)
LANGUAGE plpgsql IMMUTABLE
AS $$
DECLARE
    v text := lower(btrim(coalesce(p_email, ''), E' \t\n\r\f\v'));
    v_correcto text;
BEGIN
    IF v !~ '^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$' OR length(v) > 160 THEN
        PERFORM sp_error('email_invalido', 'Ingresa un correo electrónico válido (por ejemplo nombre@gmail.com).', 400);
    END IF;
    v_correcto := CASE split_part(v, '@', 2)
        WHEN 'gmial.com' THEN 'gmail.com' WHEN 'gmai.com' THEN 'gmail.com' WHEN 'gmail.co' THEN 'gmail.com'
        WHEN 'gamil.com' THEN 'gmail.com' WHEN 'hotmial.com' THEN 'hotmail.com' WHEN 'hotmail.co' THEN 'hotmail.com'
        WHEN 'outlok.com' THEN 'outlook.com' WHEN 'outlook.co' THEN 'outlook.com' WHEN 'yahoo.co' THEN 'yahoo.com'
        WHEN 'yaho.com' THEN 'yahoo.com' END;
    IF v_correcto IS NOT NULL THEN
        PERFORM sp_error('email_sospechoso', '¿Quisiste decir ' || split_part(v, '@', 1) || '@' || v_correcto || '?', 400);
    END IF;
    email := v;
    RETURN NEXT;
END
$$;

-- Un documento pertenece a una sola cuenta de la tienda (con contraseña o Google).
CREATE FUNCTION sp_documento_libre(p_tipo text, p_nro text, p_cliente_id integer)
RETURNS void
LANGUAGE plpgsql STABLE
AS $$
BEGIN
    IF EXISTS (SELECT 1 FROM cliente c
               WHERE c.tipo_documento = p_tipo AND c.nro_documento = p_nro
                 AND (c.password_hash IS NOT NULL OR c.google_sub IS NOT NULL)
                 AND c.id IS DISTINCT FROM p_cliente_id) THEN
        PERFORM sp_error('documento_registrado', 'Ese documento ya está asociado a otra cuenta. Inicia sesión con ella.', 409);
    END IF;
END
$$;

-- Datos del perfil de compra: nombres, documento (DNI, CE o pasaporte) y celular.
CREATE FUNCTION sp_perfil_validar(p_datos jsonb)
RETURNS jsonb
LANGUAGE plpgsql IMMUTABLE
AS $$
DECLARE
    v_nombres text := btrim(coalesce(p_datos ->> 'nombres', ''), E' \t\n\r\f\v');
    v_apellidos text := btrim(coalesce(p_datos ->> 'apellidos', ''), E' \t\n\r\f\v');
    v_tipo text := upper(coalesce(nullif(p_datos ->> 'tipo_documento', ''), 'DNI'));
    v_nro text := upper(btrim(coalesce(p_datos ->> 'nro_documento', ''), E' \t\n\r\f\v'));
    v_celular text := regexp_replace(coalesce(p_datos ->> 'celular', ''), '\D', '', 'g');
BEGIN
    IF length(v_nombres) < 2 OR length(v_apellidos) < 2 THEN
        PERFORM sp_error('perfil_incompleto', 'Ingresa tus nombres y apellidos.', 400);
    END IF;
    IF v_tipo = 'DNI' AND v_nro !~ '^[0-9]{8}$' THEN
        PERFORM sp_error('documento_invalido', 'El DNI debe tener 8 dígitos.', 400);
    END IF;
    IF v_tipo = 'CE' AND v_nro !~ '^[A-Z0-9]{9,12}$' THEN
        PERFORM sp_error('documento_invalido', 'El carné de extranjería debe tener de 9 a 12 caracteres.', 400);
    END IF;
    IF v_tipo = 'PASAPORTE' AND v_nro !~ '^[A-Z0-9]{6,12}$' THEN
        PERFORM sp_error('documento_invalido', 'El pasaporte debe tener de 6 a 12 caracteres.', 400);
    END IF;
    IF v_tipo NOT IN ('DNI', 'CE', 'PASAPORTE') THEN
        PERFORM sp_error('documento_invalido', 'Tipo de documento no válido.', 400);
    END IF;
    IF v_celular !~ '^9[0-9]{8}$' THEN
        PERFORM sp_error('celular_invalido', 'El celular debe tener 9 dígitos y empezar con 9.', 400);
    END IF;
    RETURN jsonb_build_object('nombres', left(v_nombres, 120), 'apellidos', left(v_apellidos, 160),
                              'tipo_documento', v_tipo, 'nro_documento', v_nro, 'celular', v_celular);
END
$$;

-- -------------------------------------------------------------------------------------
-- sp_cuenta_registrar (PROCEDURE): crea la cuenta (o completa la de un comprador
--   invitado) con la contraseña ya convertida en hash. p_oficiales: nombres y apellidos
--   de RENIEC si el servidor ya consultó ese DNI.
-- -------------------------------------------------------------------------------------
CREATE PROCEDURE sp_cuenta_registrar(
    p_email text, p_hash text, p_datos jsonb, p_oficiales jsonb, p_correo_disponible boolean,
    INOUT p_cliente jsonb DEFAULT NULL, INOUT p_cliente_id integer DEFAULT NULL
)
LANGUAGE plpgsql
AS $$
DECLARE
    c record;
    v_dni text := regexp_replace(coalesce(p_datos ->> 'nro_documento', ''), '\D', '', 'g');
BEGIN
    SELECT x.id, x.password_hash, x.google_sub, x.email_verificado,
           EXISTS (SELECT 1 FROM pedido pe WHERE pe.cliente_id = x.id) AS con_pedidos
    INTO c FROM cliente x WHERE x.email = p_email FOR UPDATE;
    IF c.id IS NOT NULL AND (c.password_hash IS NOT NULL OR c.google_sub IS NOT NULL) THEN
        PERFORM sp_error('email_registrado', 'Ya existe una cuenta con ese correo. Inicia sesión.', 409);
    END IF;
    -- Un correo con compras como invitado se reclama probando que es suyo (código por correo).
    IF c.id IS NOT NULL AND c.con_pedidos AND NOT c.email_verificado AND p_correo_disponible THEN
        PERFORM sp_error('verificar_correo', 'Ese correo ya tiene compras. Ingresa con el código que te enviamos por correo.', 409);
    END IF;
    IF NOT sp_json_verdad(p_datos -> 'acepta_terminos') THEN
        PERFORM sp_error('terminos_requeridos', 'Debes aceptar los términos y condiciones.', 400);
    END IF;
    p_cliente_id := c.id;
    IF p_cliente_id IS NULL THEN
        INSERT INTO cliente (email, acepta_terminos, acepta_promociones, email_verificado, fecha_registro)
        VALUES (p_email, false, false, false, sp_ahora())
        RETURNING id INTO p_cliente_id;
    END IF;
    IF v_dni <> '' THEN
        IF length(v_dni) <> 8 THEN
            PERFORM sp_error('documento_invalido', 'El DNI debe tener 8 dígitos.', 400);
        END IF;
        PERFORM sp_documento_libre('DNI', v_dni, p_cliente_id);
    END IF;
    UPDATE cliente SET
        password_hash = p_hash, acepta_terminos = true,
        acepta_promociones = sp_json_verdad(p_datos -> 'acepta_promociones'),
        tipo_documento = CASE WHEN v_dni <> '' THEN 'DNI' ELSE tipo_documento END,
        nro_documento = CASE WHEN v_dni <> '' THEN v_dni ELSE nro_documento END,
        nombres = CASE WHEN p_oficiales IS NOT NULL THEN p_oficiales ->> 'nombres'
                       WHEN sp_json_verdad(p_datos -> 'nombres') THEN left(btrim(p_datos ->> 'nombres', E' \t\n\r\f\v'), 120)
                       ELSE nombres END,
        apellidos = CASE WHEN p_oficiales IS NOT NULL THEN p_oficiales ->> 'apellidos'
                         WHEN sp_json_verdad(p_datos -> 'apellidos') THEN left(btrim(p_datos ->> 'apellidos', E' \t\n\r\f\v'), 160)
                         ELSE apellidos END,
        ultimo_acceso = sp_ahora()
    WHERE id = p_cliente_id;
    p_cliente := sp_cuenta_json_id(p_cliente_id);
END
$$;

-- Hash de la contraseña del cliente (inicio de sesión en la tienda).
CREATE FUNCTION sp_cuenta_login_datos(p_email text)
RETURNS TABLE (id integer, password_hash text)
LANGUAGE sql STABLE
AS $$
    SELECT c.id, c.password_hash::text FROM cliente c WHERE c.email = lower(btrim(coalesce(p_email, '')))
$$;

-- sp_cuenta_acceso (PROCEDURE): registra el ingreso del cliente y devuelve su cuenta.
CREATE PROCEDURE sp_cuenta_acceso(p_id integer, INOUT p_cliente jsonb DEFAULT NULL)
LANGUAGE plpgsql
AS $$
BEGIN
    UPDATE cliente SET ultimo_acceso = sp_ahora() WHERE id = p_id;
    p_cliente := sp_cuenta_json_id(p_id);
END
$$;

-- sp_cuenta_google (PROCEDURE): ingreso con Google (el backend ya validó el token con
-- Google). Si no hay cuenta se crea; el correo queda verificado.
CREATE PROCEDURE sp_cuenta_google(
    p_email text, p_sub text, p_nombres text, p_apellidos text,
    INOUT p_cliente jsonb DEFAULT NULL, INOUT p_cliente_id integer DEFAULT NULL
)
LANGUAGE plpgsql
AS $$
BEGIN
    SELECT c.id INTO p_cliente_id FROM cliente c WHERE c.google_sub = p_sub;
    IF p_cliente_id IS NULL THEN
        SELECT c.id INTO p_cliente_id FROM cliente c WHERE c.email = lower(p_email);
    END IF;
    IF p_cliente_id IS NULL THEN
        INSERT INTO cliente (email, acepta_terminos, acepta_promociones, email_verificado, fecha_registro)
        VALUES (lower(p_email), false, false, false, sp_ahora())
        RETURNING id INTO p_cliente_id;
    END IF;
    UPDATE cliente SET google_sub = p_sub, email_verificado = true,
           nombres = coalesce(nombres, nullif(left(coalesce(p_nombres, ''), 120), '')),
           apellidos = coalesce(apellidos, nullif(left(coalesce(p_apellidos, ''), 160), '')),
           ultimo_acceso = sp_ahora()
    WHERE id = p_cliente_id;
    p_cliente := sp_cuenta_json_id(p_cliente_id);
END
$$;

-- sp_codigo_registrar (PROCEDURE): guarda el hash del código de acceso enviado por correo
-- (máximo CODIGO_MAX_ENVIOS en CODIGO_MINUTOS).
CREATE PROCEDURE sp_codigo_registrar(p_email text, p_hash text, p_minutos integer, p_max_envios integer)
LANGUAGE plpgsql
AS $$
BEGIN
    IF (SELECT count(c.id) FROM codigo_acceso c
        WHERE c.email = p_email AND c.creado_en > sp_ahora() - make_interval(mins => p_minutos)) >= p_max_envios THEN
        PERFORM sp_error('demasiados_codigos', 'Ya enviamos varios códigos. Espera unos minutos.', 429);
    END IF;
    INSERT INTO codigo_acceso (email, codigo_hash, intentos, usado, expira_en, creado_en)
    VALUES (p_email, p_hash, 0, false, sp_ahora() + make_interval(mins => p_minutos), sp_ahora());
END
$$;

-- Último código vigente del correo (el backend compara el hash).
CREATE FUNCTION sp_codigo_vigente(p_email text, p_max_intentos integer)
RETURNS TABLE (id integer, codigo_hash text)
LANGUAGE plpgsql STABLE
AS $$
DECLARE
    v record;
BEGIN
    SELECT c.id, c.codigo_hash, c.intentos INTO v FROM codigo_acceso c
    WHERE c.email = lower(btrim(coalesce(p_email, ''))) AND NOT c.usado AND c.expira_en > sp_ahora()
    ORDER BY c.id DESC LIMIT 1;
    IF v.id IS NULL OR v.intentos >= p_max_intentos THEN
        PERFORM sp_error('codigo_invalido', 'El código venció. Pide uno nuevo.', 401);
    END IF;
    id := v.id; codigo_hash := v.codigo_hash;
    RETURN NEXT;
END
$$;

CREATE PROCEDURE sp_codigo_fallido(p_id integer)
LANGUAGE sql
AS $$
    UPDATE codigo_acceso SET intentos = intentos + 1 WHERE id = p_id
$$;

-- sp_codigo_usar (PROCEDURE): código correcto: se marca usado y se entra (o se crea la cuenta).
CREATE PROCEDURE sp_codigo_usar(p_id integer, INOUT p_cliente jsonb DEFAULT NULL, INOUT p_cliente_id integer DEFAULT NULL)
LANGUAGE plpgsql
AS $$
DECLARE
    v_email text;
BEGIN
    UPDATE codigo_acceso SET usado = true WHERE id = p_id RETURNING email INTO v_email;
    SELECT c.id INTO p_cliente_id FROM cliente c WHERE c.email = v_email;
    IF p_cliente_id IS NULL THEN
        INSERT INTO cliente (email, acepta_terminos, acepta_promociones, email_verificado, fecha_registro)
        VALUES (v_email, false, false, false, sp_ahora())
        RETURNING id INTO p_cliente_id;
    END IF;
    UPDATE cliente SET email_verificado = true, ultimo_acceso = sp_ahora() WHERE id = p_cliente_id;
    p_cliente := sp_cuenta_json_id(p_cliente_id);
END
$$;

CREATE FUNCTION sp_cuenta_obtener(p_id integer)
RETURNS TABLE (cliente jsonb)
LANGUAGE plpgsql STABLE
AS $$
BEGIN
    cliente := sp_cuenta_json_id(p_id);
    IF cliente IS NULL THEN
        PERFORM sp_error('sesion_cliente_requerida', 'Tu sesión ya no es válida. Ingresa de nuevo.', 401);
    END IF;
    RETURN NEXT;
END
$$;

-- sp_cuenta_actualizar (PROCEDURE): el cliente completa o corrige su perfil.
CREATE PROCEDURE sp_cuenta_actualizar(p_id integer, p_datos jsonb, INOUT p_cliente jsonb DEFAULT NULL)
LANGUAGE plpgsql
AS $$
DECLARE
    v_perfil jsonb;
BEGIN
    PERFORM 1 FROM cliente WHERE id = p_id FOR UPDATE;
    IF NOT FOUND THEN
        PERFORM sp_error('sesion_cliente_requerida', 'Tu sesión ya no es válida. Ingresa de nuevo.', 401);
    END IF;
    v_perfil := sp_perfil_validar(p_datos);
    PERFORM sp_documento_libre(v_perfil ->> 'tipo_documento', v_perfil ->> 'nro_documento', p_id);
    UPDATE cliente SET
        nombres = v_perfil ->> 'nombres', apellidos = v_perfil ->> 'apellidos',
        tipo_documento = v_perfil ->> 'tipo_documento', nro_documento = v_perfil ->> 'nro_documento',
        celular = v_perfil ->> 'celular',
        acepta_promociones = CASE WHEN p_datos ? 'acepta_promociones' THEN sp_json_verdad(p_datos -> 'acepta_promociones')
                                  ELSE acepta_promociones END,
        acepta_terminos = CASE WHEN sp_json_verdad(p_datos -> 'acepta_terminos') THEN true ELSE acepta_terminos END
    WHERE id = p_id;
    p_cliente := sp_cuenta_json_id(p_id);
END
$$;

-- ----- Pedidos online -----

-- Devolución de un pedido entregado, en JSON.
CREATE FUNCTION sp_pedido_devolucion_json(d pedido_devolucion)
RETURNS jsonb
LANGUAGE sql STABLE
AS $$
    SELECT jsonb_build_object(
        'id', d.id, 'codigo', d.codigo, 'fecha', sp_iso(d.fecha), 'motivo', d.motivo, 'cod_motivo', d.cod_motivo,
        'total', d.total::float8, 'metodo_reembolso', d.metodo_reembolso, 'nro_operacion', d.nro_operacion,
        'usuario_nombre', sp_nombre_usuario(d.usuario_id), 'autorizada_por', sp_nombre_usuario(d.autorizada_por_id),
        'nota_credito', CASE WHEN coalesce(d.comprobante_serie, '') <> ''
                             THEN d.comprobante_serie || '-' || coalesce(d.comprobante_numero, 'None') END,
        'estado_sunat', d.estado_sunat, 'sunat_mensaje', d.sunat_mensaje,
        'tiene_pdf', coalesce(d.comprobante_pdf, '') <> '', 'tiene_xml', coalesce(d.comprobante_xml, '') <> '',
        'tiene_cdr', coalesce(d.comprobante_cdr, '') <> '',
        'detalles', coalesce((SELECT jsonb_agg(jsonb_build_object(
                        'id', dd.id, 'pedido_detalle_id', dd.pedido_detalle_id, 'producto_nombre', p.nombre,
                        'producto_sku', p.sku, 'cantidad', dd.cantidad, 'monto', dd.monto::float8,
                        'reingresa_stock', dd.reingresa_stock) ORDER BY dd.id)
                     FROM pedido_devolucion_detalle dd
                     LEFT JOIN pedido_detalle pd ON pd.id = dd.pedido_detalle_id
                     LEFT JOIN producto p ON p.id = pd.producto_id
                     WHERE dd.devolucion_id = d.id), '[]'::jsonb))
$$;

-- Pedido en JSON (cuenta del cliente, seguimiento y pantallas del personal).
CREATE FUNCTION sp_pedido_json(p pedido, p_detalles boolean DEFAULT true)
RETURNS jsonb
LANGUAGE sql STABLE
AS $$
    WITH det AS (
        SELECT d.id, d.producto_id, d.cantidad, d.precio_unitario, d.descuento, d.subtotal, d.promocion_nombre,
               pr.sku, pr.nombre, pr.imagen_url, m.nombre AS marca,
               coalesce((SELECT sum(dd.cantidad) FROM pedido_devolucion_detalle dd WHERE dd.pedido_detalle_id = d.id), 0) AS devuelta
        FROM pedido_detalle d
        LEFT JOIN producto pr ON pr.id = d.producto_id
        LEFT JOIN marca m ON m.id = pr.marca_id
        WHERE d.pedido_id = p.id
    )
    SELECT jsonb_build_object(
               'id', p.id, 'codigo', p.codigo, 'estado', p.estado, 'email', p.email,
               'nombres', p.nombres, 'apellidos', p.apellidos, 'cliente_nombre', p.nombres || ' ' || p.apellidos,
               'tipo_documento', p.tipo_documento, 'nro_documento', p.nro_documento, 'celular', p.celular,
               'sede', (SELECT jsonb_build_object('id', s.id, 'codigo', s.codigo, 'nombre', s.nombre, 'direccion', s.direccion,
                                                  'distrito', s.distrito, 'lat', s.lat, 'lng', s.lng, 'horario', s.horario,
                                                  'activa', s.activa)
                        FROM sede s WHERE s.id = p.sede_id),
               'subtotal', p.subtotal::float8, 'descuento', coalesce(p.descuento, 0)::float8,
               'descuento_cupon', coalesce(p.descuento_cupon, 0)::float8, 'cupon', p.cupon,
               'total', p.total::float8, 'base', p.base::float8, 'igv', p.igv::float8,
               'metodo_pago', p.metodo_pago, 'marca_tarjeta', p.marca_tarjeta, 'ultimos4', p.ultimos4,
               'nro_operacion', p.nro_operacion, 'cip', p.cip, 'cip_expira', sp_iso(p.cip_expira),
               'fecha', sp_iso(p.fecha), 'fecha_pago', sp_iso(p.fecha_pago), 'fecha_listo', sp_iso(p.fecha_listo),
               'fecha_entrega', sp_iso(p.fecha_entrega), 'entregado_por', sp_nombre_usuario(p.entregado_por_id),
               'motivo_cancelacion', p.motivo_cancelacion,
               'cantidad_items', (SELECT coalesce(sum(d.cantidad), 0) FROM det d),
               'comprobantes', coalesce((SELECT jsonb_agg(jsonb_build_object(
                                    'id', c.id, 'tipo', c.tipo,
                                    'numero', CASE WHEN coalesce(c.comprobante_serie, '') <> ''
                                                   THEN c.comprobante_serie || '-' || coalesce(c.comprobante_numero, 'None') END,
                                    'estado_sunat', c.estado_sunat, 'sunat_mensaje', c.sunat_mensaje,
                                    'tiene_pdf', coalesce(c.comprobante_pdf, '') <> '', 'tiene_xml', coalesce(c.comprobante_xml, '') <> '',
                                    'tiene_cdr', coalesce(c.comprobante_cdr, '') <> '', 'fecha', sp_iso(c.fecha)) ORDER BY c.id)
                                 FROM pedido_comprobante c WHERE c.pedido_id = p.id), '[]'::jsonb),
               'devoluciones', coalesce((SELECT jsonb_agg(sp_pedido_devolucion_json(d) ORDER BY d.id)
                                         FROM pedido_devolucion d WHERE d.pedido_id = p.id), '[]'::jsonb),
               'monto_devuelto', (SELECT coalesce(sum(d.total), 0) FROM pedido_devolucion d WHERE d.pedido_id = p.id)::float8,
               'estado_devolucion', CASE
                   WHEN NOT EXISTS (SELECT 1 FROM pedido_devolucion d WHERE d.pedido_id = p.id) THEN NULL
                   WHEN NOT EXISTS (SELECT 1 FROM det d WHERE d.devuelta < d.cantidad) THEN 'total'
                   ELSE 'parcial' END)
           || CASE WHEN p_detalles THEN jsonb_build_object('detalles', coalesce((
                  SELECT jsonb_agg(jsonb_build_object(
                             'id', d.id, 'producto_id', d.producto_id, 'sku', d.sku, 'nombre', d.nombre, 'marca', d.marca,
                             'imagen_url', d.imagen_url, 'cantidad', d.cantidad, 'precio_unitario', d.precio_unitario::float8,
                             'descuento', coalesce(d.descuento, 0)::float8, 'subtotal', d.subtotal::float8,
                             'promocion_nombre', d.promocion_nombre, 'cantidad_devuelta', d.devuelta) ORDER BY d.id)
                  FROM det d), '[]'::jsonb))
              ELSE '{}'::jsonb END
$$;

CREATE FUNCTION sp_pedido_json_id(p_id integer)
RETURNS jsonb
LANGUAGE sql STABLE
AS $$
    SELECT sp_pedido_json(p) FROM pedido p WHERE p.id = p_id
$$;

CREATE FUNCTION sp_cuenta_pedidos(p_cliente_id integer)
RETURNS TABLE (pedido jsonb)
LANGUAGE sql STABLE
AS $$
    SELECT sp_pedido_json(p) FROM pedido p WHERE p.cliente_id = p_cliente_id ORDER BY p.id DESC
$$;

-- Seguimiento: con el código y el correo de la compra, o desde la cuenta del cliente.
CREATE FUNCTION sp_pedido_seguimiento(p_codigo text, p_email text, p_cliente_id integer)
RETURNS TABLE (pedido jsonb)
LANGUAGE plpgsql STABLE
AS $$
BEGIN
    SELECT sp_pedido_json(p) INTO pedido FROM pedido p
    WHERE p.codigo = upper(p_codigo)
      AND (p.email = lower(btrim(coalesce(p_email, ''))) OR (p_cliente_id IS NOT NULL AND p.cliente_id = p_cliente_id));
    IF pedido IS NULL THEN
        PERFORM sp_error('pedido_no_encontrado', 'No encontramos un pedido con ese código y correo.', 404);
    END IF;
    RETURN NEXT;
END
$$;

-- -------------------------------------------------------------------------------------
-- sp_pedido_crear (PROCEDURE): compra online con recojo en sede, en una transacción.
--   Valida el perfil, la sede y el medio de pago; actualiza el perfil de la cuenta;
--   cotiza (promociones online y cupón); separa el stock para la sede y registra el
--   pedido. Pagado con tarjeta, Yape o Plin queda "pagado" (el backend emite la boleta);
--   con PagoEfectivo queda "pendiente_pago" con su CIP (vence en PAGOEFECTIVO_HORAS).
--   p_aleatorios: números que genera el backend (operación de la pasarela de pruebas, CIP).
-- -------------------------------------------------------------------------------------
CREATE PROCEDURE sp_pedido_crear(
    p_cliente_id integer, p_datos jsonb, p_aleatorios jsonb, p_cfg jsonb,
    INOUT p_pedido_id integer DEFAULT NULL, INOUT p_estado text DEFAULT NULL
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_mov jsonb;   -- movimientos de stock (producto y cantidad)
    v_email text;
    v_perfil jsonb;
    v_sede record;
    v_pago jsonb := CASE WHEN sp_json_verdad(p_datos -> 'pago') AND jsonb_typeof(p_datos -> 'pago') = 'object'
                         THEN p_datos -> 'pago' ELSE '{}'::jsonb END;
    v_metodo text;
    v_lineas jsonb;
    v_cot jsonb;
    v_total numeric;
    v_base numeric;
    v_codigo text;
BEGIN
    SELECT c.email INTO v_email FROM cliente c WHERE c.id = p_cliente_id FOR UPDATE;
    IF v_email IS NULL THEN
        PERFORM sp_error('sesion_cliente_requerida', 'Tu sesión ya no es válida. Ingresa de nuevo.', 401);
    END IF;
    v_perfil := sp_perfil_validar(p_datos);
    IF NOT sp_json_verdad(p_datos -> 'acepta_terminos') THEN
        PERFORM sp_error('terminos_requeridos', 'Debes aceptar los términos y condiciones y la política de privacidad.', 400);
    END IF;
    SELECT s.id, s.nombre, s.activa INTO v_sede FROM sede s WHERE s.id = sp_json_entero(p_datos -> 'sede_id');
    IF v_sede.id IS NULL OR NOT v_sede.activa THEN
        PERFORM sp_error('sede_invalida', 'Elige la tienda donde recogerás tu pedido.', 400);
    END IF;

    v_metodo := lower(coalesce(v_pago ->> 'metodo', ''));
    IF v_metodo NOT IN ('tarjeta', 'yape', 'plin', 'pagoefectivo') THEN
        PERFORM sp_error('pago_invalido', 'Elige un método de pago.', 400);
    END IF;
    IF v_metodo = 'tarjeta' AND (NOT coalesce(v_pago ->> 'marca', '') = ANY ((SELECT c.marcas_tarjeta FROM sp_pagos_catalogo() c)::text[])
                                 OR coalesce(v_pago ->> 'ultimos4', '') !~ '^[0-9]{4}$') THEN
        PERFORM sp_error('pago_invalido', 'Los datos de la tarjeta no son válidos.', 400);
    END IF;
    IF v_metodo IN ('yape', 'plin') AND coalesce(v_pago ->> 'nro_operacion', '') !~ '^[0-9]{6,12}$' THEN
        PERFORM sp_error('pago_invalido', 'Ingresa el número de operación de ' || initcap(v_metodo) || ' (6 a 12 dígitos).', 400);
    END IF;

    -- Los datos del checkout actualizan el perfil de la cuenta.
    UPDATE cliente SET
        nombres = v_perfil ->> 'nombres', apellidos = v_perfil ->> 'apellidos',
        tipo_documento = v_perfil ->> 'tipo_documento', nro_documento = v_perfil ->> 'nro_documento',
        celular = v_perfil ->> 'celular', acepta_terminos = true,
        acepta_promociones = acepta_promociones OR sp_json_verdad(p_datos -> 'acepta_promociones')
    WHERE id = p_cliente_id;

    -- Precios (promociones online y cupón). Las filas de los productos se bloquean.
    v_lineas := sp_lineas_tienda(p_datos -> 'items');
    IF jsonb_array_length(v_lineas) = 0 THEN
        PERFORM sp_error('carrito_vacio', 'Tu carrito está vacío.', 400);
    END IF;
    PERFORM 1 FROM producto p WHERE p.id IN (SELECT (l ->> 'producto_id')::integer FROM jsonb_array_elements(v_lineas) l)
    ORDER BY p.id FOR UPDATE;
    v_cot := sp_cotizar(v_lineas, 'online', CASE WHEN sp_json_verdad(p_datos -> 'cupon') THEN p_datos ->> 'cupon' END, sp_ahora());
    v_total := (v_cot ->> 'total')::numeric;
    v_base := round(v_total / (1 + sp_cfg_num(p_cfg, 'igv', 0.18)), 2);

    INSERT INTO pedido (
        codigo, cliente_id, sede_id, estado, email, nombres, apellidos, tipo_documento, nro_documento, celular,
        subtotal, descuento, descuento_cupon, cupon, total, base, igv, metodo_pago, marca_tarjeta, ultimos4,
        nro_operacion, cip, cip_expira, fecha, fecha_pago
    )
    VALUES (
        'TMP', p_cliente_id, v_sede.id, CASE WHEN v_metodo = 'pagoefectivo' THEN 'pendiente_pago' ELSE 'pagado' END,
        v_email, v_perfil ->> 'nombres', v_perfil ->> 'apellidos', v_perfil ->> 'tipo_documento',
        v_perfil ->> 'nro_documento', v_perfil ->> 'celular',
        (v_cot ->> 'subtotal')::numeric, (v_cot ->> 'descuento')::numeric, (v_cot ->> 'descuento_cupon')::numeric,
        v_cot -> 'cupon' ->> 'codigo', v_total, v_base, v_total - v_base, v_metodo,
        CASE WHEN v_metodo = 'tarjeta' THEN v_pago ->> 'marca' END,
        CASE WHEN v_metodo = 'tarjeta' THEN v_pago ->> 'ultimos4' END,
        CASE WHEN v_metodo = 'tarjeta' THEN p_aleatorios ->> 'nro_operacion'
             WHEN v_metodo IN ('yape', 'plin') THEN v_pago ->> 'nro_operacion' END,
        CASE WHEN v_metodo = 'pagoefectivo' THEN p_aleatorios ->> 'cip' END,
        CASE WHEN v_metodo = 'pagoefectivo' THEN sp_ahora() + make_interval(hours => sp_cfg_num(p_cfg, 'pagoefectivo_horas', 24)::integer) END,
        sp_ahora(),
        CASE WHEN v_metodo <> 'pagoefectivo' THEN sp_ahora() END
    )
    RETURNING id, codigo, estado INTO p_pedido_id, v_codigo, p_estado;

    INSERT INTO pedido_detalle (pedido_id, producto_id, cantidad, precio_unitario, descuento, subtotal, promocion_id, promocion_nombre)
    SELECT p_pedido_id, (i ->> 'producto_id')::integer, (i ->> 'cantidad')::integer, (i ->> 'precio')::numeric,
           (i ->> 'descuento')::numeric, (i ->> 'neto')::numeric, (i -> 'promocion' ->> 'id')::integer, i -> 'promocion' ->> 'nombre'
    FROM jsonb_array_elements(v_cot -> 'items') i;

    -- El stock se separa para la sede desde que se hace el pedido.
    v_mov := (SELECT jsonb_agg(jsonb_build_object('producto_id', i ->> 'producto_id', 'cantidad', -(i ->> 'cantidad')::integer))
         FROM jsonb_array_elements(v_cot -> 'items') i);
    CALL sp_stock_mover(
        v_mov,
        'pedido_web', NULL, 'Pedido online ' || v_codigo || ' (recojo en ' || v_sede.nombre || ')');
END
$$;

-- Comprobante de un pedido (boleta o nota de crédito), por id del pedido o por su código
-- dentro de la cuenta del cliente. NULL si no existe.
CREATE FUNCTION sp_pedido_comprobante_id(p_pedido_id integer, p_codigo text, p_cliente_id integer, p_tipo text)
RETURNS integer
LANGUAGE sql STABLE
AS $$
    SELECT c.id FROM pedido_comprobante c JOIN pedido p ON p.id = c.pedido_id
    WHERE c.tipo = p_tipo
      AND (p_pedido_id IS NULL OR p.id = p_pedido_id)
      AND (p_codigo IS NULL OR (p.codigo = upper(p_codigo) AND p.cliente_id = p_cliente_id))
    ORDER BY c.id LIMIT 1
$$;

-- Devolución de un pedido de la cuenta del cliente (nota de crédito descargable). NULL si no es suya.
CREATE FUNCTION sp_cuenta_devolucion_id(p_codigo text, p_cliente_id integer, p_devolucion_id integer)
RETURNS integer
LANGUAGE sql STABLE
AS $$
    SELECT d.id FROM pedido_devolucion d JOIN pedido p ON p.id = d.pedido_id
    WHERE d.id = p_devolucion_id AND p.codigo = upper(p_codigo) AND p.cliente_id = p_cliente_id
$$;

-- -------------------------------------------------------------------------------------
-- sp_pedido_boleta (PROCEDURE): crea (si no existe) la fila de la boleta del pedido
--   pagado. El backend la emite después con la API de facturación.
-- -------------------------------------------------------------------------------------
CREATE PROCEDURE sp_pedido_boleta(p_pedido_id integer, INOUT p_comprobante_id integer DEFAULT NULL, INOUT p_aceptado boolean DEFAULT NULL)
LANGUAGE plpgsql
AS $$
BEGIN
    INSERT INTO pedido_comprobante (pedido_id, tipo, fecha, estado_sunat, sunat_intentos)
    SELECT p.id, 'boleta', coalesce(p.fecha_pago, sp_ahora()), 'pendiente', 0
    FROM pedido p WHERE p.id = p_pedido_id
    ON CONFLICT (pedido_id, tipo) DO NOTHING;
    SELECT c.id, c.estado_sunat = 'aceptado' INTO p_comprobante_id, p_aceptado
    FROM pedido_comprobante c WHERE c.pedido_id = p_pedido_id AND c.tipo = 'boleta';
END
$$;


-- =====================================================================================
-- 10. Pedidos online para el personal de la sede (recojo en tienda) y su devolución
--
--    Estados: pendiente_pago (PagoEfectivo sin pagar) -> pagado -> listo -> entregado.
--    También cancelado (el stock vuelve). Un CIP de PagoEfectivo vencido cancela el
--    pedido automáticamente. Un pedido entregado se puede devolver (todo o parte) dentro
--    de DEVOLUCION_DIAS_MAX días, con el PIN de un supervisor.
-- =====================================================================================

-- sp_pedidos_vencer (PROCEDURE): cancela los pedidos PagoEfectivo cuyo CIP venció sin pago
-- y devuelve su stock (por conjuntos: todos los pedidos vencidos en una sola pasada).
CREATE PROCEDURE sp_pedidos_vencer()
LANGUAGE plpgsql
AS $$
DECLARE
    v_items jsonb;
BEGIN
    -- Se bloquean los pedidos vencidos: dos pantallas abiertas no los cancelan dos veces.
    PERFORM 1 FROM pedido p WHERE p.estado = 'pendiente_pago' AND p.cip_expira < sp_ahora() ORDER BY p.id FOR UPDATE;
    SELECT jsonb_agg(jsonb_build_object(
               'producto_id', d.producto_id, 'cantidad', d.cantidad,
               'motivo', 'Pedido ' || p.codigo || ' cancelado: CIP de PagoEfectivo vencido sin pago') ORDER BY p.id, d.id)
    INTO v_items
    FROM pedido p JOIN pedido_detalle d ON d.pedido_id = p.id
    WHERE p.estado = 'pendiente_pago' AND p.cip_expira < sp_ahora();
    IF v_items IS NOT NULL THEN
        CALL sp_stock_mover(v_items, 'cancel_web', NULL, NULL);
    END IF;
    UPDATE pedido SET estado = 'cancelado', motivo_cancelacion = 'CIP de PagoEfectivo vencido sin pago'
    WHERE estado = 'pendiente_pago' AND cip_expira < sp_ahora();
END
$$;

-- Pedidos para la sede con filtros opcionales (NULL = sin filtro), cantidad por estado y sedes.
CREATE FUNCTION sp_pedidos_listar(p_estado text, p_sede integer, p_q text, p_desde text, p_hasta text, p_cfg jsonb)
RETURNS TABLE (pedidos jsonb, conteo jsonb, sedes jsonb)
LANGUAGE sql STABLE
AS $$
    SELECT coalesce((SELECT jsonb_agg(x.j ORDER BY x.id DESC) FROM (
               SELECT sp_pedido_json(p) AS j, p.id
               FROM pedido p, sp_rango(p_desde, p_hasta, sp_zona(p_cfg)) r
               WHERE (coalesce(p_estado, '') = '' OR p.estado = p_estado)
                 AND (coalesce(p_sede, 0) = 0 OR p.sede_id = p_sede)
                 AND (sp_limpio(p_q) IS NULL
                      OR p.codigo ILIKE sp_like(p_q, 100) OR p.nro_documento ILIKE sp_like(p_q, 100)
                      OR p.email ILIKE sp_like(p_q, 100) OR p.nombres ILIKE sp_like(p_q, 100)
                      OR p.apellidos ILIKE sp_like(p_q, 100))
                 AND (r.inicio IS NULL OR p.fecha >= r.inicio)
                 AND (r.fin IS NULL OR p.fecha < r.fin)
               ORDER BY p.id DESC LIMIT 200) x), '[]'::jsonb),
           coalesce((SELECT jsonb_object_agg(c.estado, c.n) FROM
                     (SELECT p.estado, count(p.id) AS n FROM pedido p GROUP BY p.estado) c), '{}'::jsonb),
           coalesce((SELECT jsonb_agg(jsonb_build_object('id', s.id, 'nombre', s.nombre) ORDER BY s.nombre) FROM sede s), '[]'::jsonb)
$$;

CREATE FUNCTION sp_pedido_obtener(p_id integer)
RETURNS TABLE (pedido jsonb)
LANGUAGE plpgsql STABLE
AS $$
BEGIN
    pedido := sp_pedido_json_id(p_id);
    IF pedido IS NULL THEN
        PERFORM sp_error('pedido_no_encontrado', 'El pedido no existe.', 404);
    END IF;
    RETURN NEXT;
END
$$;

-- Bloquea el pedido para cambiar su estado (o avisa que no existe).
CREATE FUNCTION sp_pedido_bloquear(p_id integer)
RETURNS TABLE (id integer, codigo text, estado text, nro_documento text, tipo_documento text, nombres text, apellidos text)
LANGUAGE plpgsql
AS $$
BEGIN
    RETURN QUERY
    SELECT p.id, p.codigo::text, p.estado::text, p.nro_documento::text, p.tipo_documento::text, p.nombres::text, p.apellidos::text
    FROM pedido p WHERE p.id = p_id FOR UPDATE;
    IF NOT FOUND THEN
        PERFORM sp_error('pedido_no_encontrado', 'El pedido no existe.', 404);
    END IF;
END
$$;

-- sp_pedido_confirmar_pago (PROCEDURE): PagoEfectivo pagado (el backend emite la boleta).
CREATE PROCEDURE sp_pedido_confirmar_pago(p_id integer, INOUT p_mensaje text DEFAULT NULL)
LANGUAGE plpgsql
AS $$
DECLARE
    v record;
BEGIN
    SELECT b.codigo, b.estado INTO v FROM sp_pedido_bloquear(p_id) b;
    IF v.estado <> 'pendiente_pago' THEN
        PERFORM sp_error('estado_invalido', 'Solo se confirma el pago de pedidos pendientes de pago.', 409);
    END IF;
    UPDATE pedido SET estado = 'pagado', fecha_pago = sp_ahora() WHERE id = p_id;
    p_mensaje := 'Pago del pedido ' || v.codigo || ' confirmado.';
END
$$;

-- sp_pedido_listo (PROCEDURE): pedido preparado en la sede para su recojo.
CREATE PROCEDURE sp_pedido_listo(p_id integer, INOUT p_pedido jsonb DEFAULT NULL, INOUT p_mensaje text DEFAULT NULL)
LANGUAGE plpgsql
AS $$
DECLARE
    v record;
BEGIN
    SELECT b.codigo, b.estado INTO v FROM sp_pedido_bloquear(p_id) b;
    IF v.estado <> 'pagado' THEN
        PERFORM sp_error('estado_invalido', 'Solo se preparan pedidos pagados.', 409);
    END IF;
    UPDATE pedido SET estado = 'listo', fecha_listo = sp_ahora() WHERE id = p_id;
    p_pedido := sp_pedido_json_id(p_id);
    p_mensaje := 'Pedido ' || v.codigo || ' listo para recojo.';
END
$$;

-- sp_pedido_entregar (PROCEDURE): entrega en la sede; solo el titular (se valida su documento).
CREATE PROCEDURE sp_pedido_entregar(p_id integer, p_usuario_id integer, p_datos jsonb,
                                    INOUT p_pedido jsonb DEFAULT NULL, INOUT p_mensaje text DEFAULT NULL)
LANGUAGE plpgsql
AS $$
DECLARE
    v record;
BEGIN
    SELECT b.codigo, b.estado, b.nro_documento, b.tipo_documento, b.nombres, b.apellidos INTO v FROM sp_pedido_bloquear(p_id) b;
    IF v.estado NOT IN ('pagado', 'listo') THEN
        PERFORM sp_error('estado_invalido', 'Solo se entregan pedidos pagados.', 409);
    END IF;
    IF upper(btrim(coalesce(p_datos ->> 'nro_documento', ''), E' \t\n\r\f\v')) IS DISTINCT FROM v.nro_documento THEN
        PERFORM sp_error('documento_no_coincide', 'El documento no coincide con el del comprador (' || v.tipo_documento
                         || '). Solo el titular recoge el pedido.', 400);
    END IF;
    UPDATE pedido SET estado = 'entregado', fecha_entrega = sp_ahora(), entregado_por_id = p_usuario_id WHERE id = p_id;
    p_pedido := sp_pedido_json_id(p_id);
    p_mensaje := 'Pedido ' || v.codigo || ' entregado a ' || v.nombres || ' ' || v.apellidos || '.';
END
$$;

-- -------------------------------------------------------------------------------------
-- sp_pedido_cancelar (PROCEDURE): cancela un pedido no entregado y devuelve el stock.
--   Con boleta ya emitida, la anulación ante la SUNAT se hace con nota de crédito: se
--   crea su fila (p_nota_id) y el backend la emite. Si la boleta nunca llegó a la API,
--   queda "anulado".
-- -------------------------------------------------------------------------------------
CREATE PROCEDURE sp_pedido_cancelar(p_id integer, p_usuario_id integer, p_datos jsonb,
                                    INOUT p_nota_id integer DEFAULT NULL, INOUT p_mensaje text DEFAULT NULL)
LANGUAGE plpgsql
AS $$
DECLARE
    v_mov jsonb;   -- movimientos de stock (producto y cantidad)
    v record;
    v_motivo text := btrim(coalesce(p_datos ->> 'motivo', ''), E' \t\n\r\f\v');
    v_boleta record;
BEGIN
    p_nota_id := NULL;
    SELECT b.codigo, b.estado INTO v FROM sp_pedido_bloquear(p_id) b;
    IF v.estado IN ('entregado', 'cancelado') THEN
        PERFORM sp_error('estado_invalido', 'Este pedido ya no se puede cancelar.', 409);
    END IF;
    IF length(v_motivo) < 5 THEN
        PERFORM sp_error('motivo_requerido', 'Indique el motivo de la cancelación.', 400);
    END IF;
    v_mov := (SELECT coalesce(jsonb_agg(jsonb_build_object('producto_id', d.producto_id, 'cantidad', d.cantidad) ORDER BY d.id), '[]'::jsonb)
         FROM pedido_detalle d WHERE d.pedido_id = p_id);
    CALL sp_stock_mover(
        v_mov,
        'cancel_web', p_usuario_id, 'Pedido ' || v.codigo || ' cancelado: ' || v_motivo);
    UPDATE pedido SET estado = 'cancelado', motivo_cancelacion = left(v_motivo, 240) WHERE id = p_id;

    SELECT c.id, c.comprobante_api_id INTO v_boleta FROM pedido_comprobante c WHERE c.pedido_id = p_id AND c.tipo = 'boleta';
    IF v_boleta.id IS NOT NULL AND coalesce(v_boleta.comprobante_api_id, 0) = 0 THEN
        UPDATE pedido_comprobante SET estado_sunat = 'anulado', sunat_mensaje = 'Pedido cancelado antes de emitir la boleta.'
        WHERE id = v_boleta.id;
    ELSIF v_boleta.id IS NOT NULL THEN
        INSERT INTO pedido_comprobante (pedido_id, tipo, fecha, motivo, estado_sunat, sunat_intentos)
        VALUES (p_id, 'nota_credito', sp_ahora(), left(v_motivo, 240), 'pendiente', 0)
        RETURNING id INTO p_nota_id;
    END IF;
    p_mensaje := 'Pedido ' || v.codigo || ' cancelado. El stock volvió al inventario.';
END
$$;

-- -------------------------------------------------------------------------------------
-- sp_pedido_devolver (PROCEDURE): devolución de productos de un pedido ya entregado.
--   p_items: [{"pedido_detalle_id": 1, "cantidad": 1, "reingresa_stock": true}, ...]
--   Reglas: token del PIN de un supervisor (acción DEVOLUCION), pedido entregado, boleta
--   aceptada por SUNAT, dentro del plazo desde la entrega, sin devolver más de lo
--   comprado, reembolso por el mismo medio de pago (PagoEfectivo se devuelve por
--   transferencia), importe proporcional a lo cobrado (promociones y cupón incluidos).
--   Todo por conjuntos (tabla temporal), en una transacción. La nota de crédito la emite
--   el backend.
-- -------------------------------------------------------------------------------------
CREATE PROCEDURE sp_pedido_devolver(
    p_pedido_id integer, p_usuario_id integer, p_token_hash text, p_motivo text,
    p_metodo text, p_nro_operacion text, p_items jsonb, p_cfg jsonb,
    INOUT p_devolucion_id integer DEFAULT NULL   -- salida: id de la devolución
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_mov jsonb;   -- movimientos de stock (producto y cantidad)
    v_pedido record;
    v_metodo text;
    v_nro text := upper(regexp_replace(coalesce(p_nro_operacion, ''), '\s', '', 'g'));
    v_dias integer := sp_cfg_num(p_cfg, 'devolucion_dias', 7);
    v_zona integer := sp_zona(p_cfg);
    v_malo record;
    v_factor numeric;
    v_completa boolean;
    v_ya_devuelto numeric;
    v_total numeric;
    v_codigo text;
    v_aut integer;
    v_supervisor integer;
    v_comentario text;
BEGIN
    -- 1) Pedido bloqueado (FOR UPDATE) mientras se registra la devolución, y PIN del supervisor.
    SELECT p.id, p.codigo, p.estado, p.total, p.metodo_pago, p.fecha_entrega
    INTO v_pedido FROM pedido p WHERE p.id = p_pedido_id FOR UPDATE;
    IF v_pedido.id IS NULL THEN
        PERFORM sp_error('pedido_no_encontrado', 'El pedido no existe.', 404);
    END IF;
    CALL sp_autorizacion_consumir(p_token_hash, 'DEVOLUCION', p_usuario_id, NULL, NULL, v_aut, v_supervisor, v_comentario);
    IF v_pedido.estado <> 'entregado' THEN
        PERFORM sp_error('estado_invalido', 'Solo se devuelven pedidos ya entregados. Si aún no se entregó, cancélelo.', 409);
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pedido_comprobante WHERE pedido_id = p_pedido_id AND tipo = 'boleta' AND estado_sunat = 'aceptado') THEN
        PERFORM sp_error('comprobante_requerido', 'El pedido no tiene boleta aceptada por SUNAT. Emita la boleta antes de la devolución.', 409);
    END IF;
    IF sp_fecha_local(sp_ahora(), v_zona) - sp_fecha_local(v_pedido.fecha_entrega, v_zona) > v_dias THEN
        PERFORM sp_error('plazo_vencido', 'El plazo de devolución es de ' || v_dias || ' días desde la entrega.', 409);
    END IF;
    IF length(btrim(coalesce(p_motivo, ''))) < 10 THEN
        PERFORM sp_error('motivo_requerido', 'Describa el motivo de la devolución (mínimo 10 caracteres).', 400);
    END IF;
    v_metodo := CASE v_pedido.metodo_pago WHEN 'pagoefectivo' THEN 'transferencia' ELSE v_pedido.metodo_pago END;
    IF lower(coalesce(p_metodo, '')) <> v_metodo THEN
        PERFORM sp_error('metodo_invalido', 'El reembolso se hace por el mismo medio de pago del pedido (' || v_metodo || ').', 400);
    END IF;
    IF v_nro !~ '^[A-Z0-9-]{4,30}$' THEN
        PERFORM sp_error('operacion_requerida', 'Ingrese el N° de operación del extorno (4 a 30 caracteres).', 400);
    END IF;
    IF jsonb_typeof(p_items) IS DISTINCT FROM 'array' OR jsonb_array_length(p_items) = 0 THEN
        PERFORM sp_error('datos_invalidos', 'Seleccione al menos un producto a devolver.', 400);
    END IF;

    -- 2) Productos a devolver, validados por conjuntos contra lo comprado y lo ya devuelto.
    DROP TABLE IF EXISTS tmp_pedido_devolucion;
    CREATE TEMP TABLE tmp_pedido_devolucion ON COMMIT DROP AS
    SELECT t.orden,
           (t.e ->> 'cantidad') IS NULL OR btrim(t.e ->> 'cantidad') ~ '^[+-]?[0-9]+$' AS cantidad_valida,
           CASE WHEN btrim(coalesce(t.e ->> 'cantidad', '')) ~ '^[+-]?[0-9]+$' THEN btrim(t.e ->> 'cantidad')::integer ELSE 0 END AS cantidad,
           sp_json_entero(t.e -> 'pedido_detalle_id')::integer AS detalle_id,
           CASE WHEN t.e ? 'reingresa_stock' AND jsonb_typeof(t.e -> 'reingresa_stock') <> 'null'
                THEN sp_json_verdad(t.e -> 'reingresa_stock') ELSE true END AS reingresa,
           NULL::integer AS producto_id, NULL::text AS nombre, NULL::integer AS comprada, NULL::integer AS disponible,
           NULL::numeric AS subtotal, false AS repetido, NULL::numeric AS monto
    FROM jsonb_array_elements(p_items) WITH ORDINALITY AS t(e, orden);

    UPDATE tmp_pedido_devolucion t SET producto_id = d.producto_id, nombre = p.nombre, comprada = d.cantidad, subtotal = d.subtotal,
           disponible = d.cantidad - coalesce((SELECT sum(dd.cantidad) FROM pedido_devolucion_detalle dd WHERE dd.pedido_detalle_id = d.id), 0)
    FROM pedido_detalle d LEFT JOIN producto p ON p.id = d.producto_id
    WHERE d.id = t.detalle_id AND d.pedido_id = p_pedido_id AND t.cantidad > 0;
    UPDATE tmp_pedido_devolucion t SET repetido = true
    FROM (SELECT x.orden, row_number() OVER (PARTITION BY x.detalle_id ORDER BY x.orden) AS n
          FROM tmp_pedido_devolucion x WHERE x.cantidad_valida AND x.cantidad > 0) r
    WHERE r.orden = t.orden AND r.n > 1;

    SELECT t.orden, t.cantidad_valida, t.comprada, t.repetido, t.disponible, t.nombre INTO v_malo
    FROM tmp_pedido_devolucion t
    WHERE NOT t.cantidad_valida OR (t.cantidad > 0 AND (t.comprada IS NULL OR t.repetido OR t.cantidad > t.disponible))
    ORDER BY t.orden LIMIT 1;
    IF v_malo.orden IS NOT NULL THEN
        IF NOT v_malo.cantidad_valida THEN
            PERFORM sp_error('datos_invalidos', 'La cantidad a devolver no es válida.', 400);
        ELSIF v_malo.comprada IS NULL OR v_malo.repetido THEN
            PERFORM sp_error('datos_invalidos', 'Un producto no pertenece al pedido o está repetido.', 400);
        END IF;
        PERFORM sp_error('cantidad_invalida', 'De ' || coalesce(v_malo.nombre, 'el producto') || ' solo quedan '
                         || v_malo.disponible || ' unidad(es) por devolver.', 409);
    END IF;
    DELETE FROM tmp_pedido_devolucion WHERE cantidad <= 0;
    IF NOT EXISTS (SELECT 1 FROM tmp_pedido_devolucion) THEN
        PERFORM sp_error('datos_invalidos', 'Indique la cantidad a devolver.', 400);
    END IF;

    -- 3) Importes proporcionales a lo cobrado. Si con esta devolución vuelve todo el pedido,
    --    la última línea absorbe los céntimos para que lo devuelto sume exactamente lo cobrado.
    SELECT CASE WHEN sum(d.subtotal) > 0 THEN v_pedido.total / sum(d.subtotal) ELSE 1 END INTO v_factor
    FROM pedido_detalle d WHERE d.pedido_id = p_pedido_id;
    UPDATE tmp_pedido_devolucion SET monto = round(subtotal / comprada * cantidad * coalesce(v_factor, 1), 2);
    SELECT bool_and(d.cantidad <= coalesce((SELECT sum(dd.cantidad) FROM pedido_devolucion_detalle dd WHERE dd.pedido_detalle_id = d.id), 0)
                                  + coalesce((SELECT t.cantidad FROM tmp_pedido_devolucion t WHERE t.detalle_id = d.id), 0))
    INTO v_completa
    FROM pedido_detalle d WHERE d.pedido_id = p_pedido_id;
    SELECT coalesce(sum(total), 0) INTO v_ya_devuelto FROM pedido_devolucion WHERE pedido_id = p_pedido_id;
    IF v_completa THEN
        UPDATE tmp_pedido_devolucion SET monto = monto + (v_pedido.total - v_ya_devuelto) - (SELECT sum(x.monto) FROM tmp_pedido_devolucion x)
        WHERE orden = (SELECT max(x.orden) FROM tmp_pedido_devolucion x);
    END IF;
    SELECT sum(t.monto) INTO v_total FROM tmp_pedido_devolucion t;
    IF v_total <= 0 THEN
        PERFORM sp_error('monto_invalido', 'El importe a devolver debe ser mayor a cero.', 400);
    END IF;

    -- 4) Cabecera (código DW-000001 por trigger), detalle y reingreso de stock con su traza.
    INSERT INTO pedido_devolucion (
        codigo, pedido_id, usuario_id, autorizada_por_id, fecha, motivo, cod_motivo, total,
        metodo_reembolso, nro_operacion, estado_sunat, sunat_intentos
    )
    VALUES (
        'TMP', p_pedido_id, p_usuario_id, v_supervisor, sp_ahora(), left(btrim(p_motivo), 240),
        CASE WHEN v_completa AND v_ya_devuelto = 0 THEN '06' ELSE '07' END,
        v_total, v_metodo, v_nro, 'pendiente', 0
    )
    RETURNING id, codigo INTO p_devolucion_id, v_codigo;

    INSERT INTO pedido_devolucion_detalle (devolucion_id, pedido_detalle_id, cantidad, monto, reingresa_stock)
    SELECT p_devolucion_id, t.detalle_id, t.cantidad, t.monto, t.reingresa FROM tmp_pedido_devolucion t ORDER BY t.orden;

    v_mov := (SELECT coalesce(jsonb_agg(jsonb_build_object('producto_id', t.producto_id, 'cantidad', t.cantidad) ORDER BY t.orden), '[]'::jsonb)
         FROM tmp_pedido_devolucion t WHERE t.reingresa);
    CALL sp_stock_mover(
        v_mov,
        'devolucion', p_usuario_id, 'Devolución ' || v_codigo || ' del pedido online ' || v_pedido.codigo);
    DROP TABLE tmp_pedido_devolucion;
END
$$;

-- Devolución de un pedido con el pedido completo (respuesta de las pantallas).
CREATE FUNCTION sp_pedido_devolucion_obtener(p_id integer)
RETURNS TABLE (devolucion jsonb, pedido jsonb, codigo text, total text)
LANGUAGE sql STABLE
AS $$
    SELECT sp_pedido_devolucion_json(d), sp_pedido_json_id(d.pedido_id), d.codigo::text, d.total::text
    FROM pedido_devolucion d WHERE d.id = p_id
$$;


-- =====================================================================================
-- 11. Reportes de operación (Supervisor de Caja y Administrador)
-- =====================================================================================

-- -------------------------------------------------------------------------------------
-- sp_reporte_resumen (FUNCTION): indicadores, ventas por día, por medio de pago, por
--   cajero, por familia, cuadre de cajas y los productos más vendidos del periodo.
--   Sin fechas: los últimos 30 días (días del negocio, hora de Lima).
-- -------------------------------------------------------------------------------------
CREATE FUNCTION sp_reporte_resumen(p_desde text, p_hasta text, p_cfg jsonb)
RETURNS TABLE (reporte jsonb)
LANGUAGE sql STABLE
AS $$
    WITH fechas AS (
        SELECT coalesce(nullif(p_desde, ''), to_char(sp_fecha_local(sp_ahora(), sp_zona(p_cfg)) - 29, 'YYYY-MM-DD')) AS desde,
               coalesce(nullif(p_hasta, ''), to_char(sp_fecha_local(sp_ahora(), sp_zona(p_cfg)), 'YYYY-MM-DD')) AS hasta
    ),
    rango AS (
        SELECT f.desde, f.hasta, r.inicio, r.fin FROM fechas f, sp_rango(f.desde, f.hasta, sp_zona(p_cfg)) r
    ),
    ventas AS (
        SELECT v.id, v.estado, v.total, v.igv, v.descuento, v.usuario_id, v.fecha
        FROM venta v, rango r WHERE v.fecha >= r.inicio AND v.fecha < r.fin
    ),
    completadas AS (SELECT v.id, v.total, v.igv, v.descuento, v.usuario_id, v.fecha FROM ventas v WHERE v.estado = 'completada'),
    detalles AS (
        SELECT d.producto_id, d.cantidad, d.subtotal, p.nombre, p.sku, p.imagen_url, coalesce(f.nombre, 'Sin familia') AS familia
        FROM completadas c JOIN venta_detalle d ON d.venta_id = c.id
        LEFT JOIN producto p ON p.id = d.producto_id
        LEFT JOIN categoria f ON f.id = p.categoria_id
    ),
    devoluciones AS (SELECT d.id, d.total FROM devolucion d, rango r WHERE d.fecha >= r.inicio AND d.fecha < r.fin),
    cajas AS (SELECT c.id, c.usuario_id, c.estado, coalesce(c.diferencia, 0) AS dif FROM caja c, rango r
              WHERE c.fecha_apertura >= r.inicio AND c.fecha_apertura < r.fin),
    tot AS (
        SELECT coalesce(sum(c.total), 0) AS total, coalesce(sum(c.igv), 0) AS igv, count(c.id) AS n,
               coalesce(sum(c.descuento), 0) AS descuentos
        FROM completadas c
    ),
    dias AS (
        SELECT d::date AS dia FROM rango r,
               generate_series(sp_fecha_texto(r.desde), sp_fecha_texto(r.hasta), interval '1 day') WITH ORDINALITY AS g(d, n)
        WHERE g.n <= 366
    )
    SELECT jsonb_build_object(
        'desde', r.desde,
        'hasta', r.hasta,
        'total_facturado', t.total::float8,     -- claves históricas (las usa el panel anterior)
        'ventas_completadas', t.n,
        'ventas_anuladas', (SELECT count(v.id) FROM ventas v WHERE v.estado = 'anulada'),
        'indicadores', jsonb_build_object(
            'total_vendido', t.total::float8,
            'igv', t.igv::float8,
            'base_imponible', (t.total - t.igv)::float8,
            'ventas_completadas', t.n,
            'ventas_anuladas', (SELECT count(v.id) FROM ventas v WHERE v.estado = 'anulada'),
            'monto_anulado', (SELECT coalesce(sum(v.total), 0) FROM ventas v WHERE v.estado = 'anulada')::float8,
            'ticket_promedio', CASE WHEN t.n > 0 THEN round(t.total / t.n, 2) ELSE 0 END::float8,
            'unidades_vendidas', (SELECT coalesce(sum(d.cantidad), 0) FROM detalles d),
            'cajas', (SELECT count(c.id) FROM cajas c),
            'cajas_abiertas', (SELECT count(c.id) FROM cajas c WHERE c.estado = 'abierta'),
            'cajas_con_diferencia', (SELECT count(c.id) FROM cajas c WHERE c.estado = 'cerrada' AND c.dif <> 0),
            'descuentos', t.descuentos::float8,
            'devoluciones', (SELECT count(d.id) FROM devoluciones d),
            'monto_devuelto', (SELECT coalesce(sum(d.total), 0) FROM devoluciones d)::float8,
            'total_neto', (t.total - (SELECT coalesce(sum(d.total), 0) FROM devoluciones d))::float8),
        'por_dia', coalesce((SELECT jsonb_agg(jsonb_build_object(
                                 'fecha', to_char(x.dia, 'YYYY-MM-DD'),
                                 'total', coalesce((SELECT sum(c.total) FROM completadas c WHERE sp_fecha_local(c.fecha, sp_zona(p_cfg)) = x.dia), 0)::float8,
                                 'ventas', (SELECT count(c.id) FROM completadas c WHERE sp_fecha_local(c.fecha, sp_zona(p_cfg)) = x.dia))
                                 ORDER BY x.dia) FROM dias x), '[]'::jsonb),
        'por_metodo', coalesce((SELECT jsonb_agg(jsonb_build_object('metodo', m.metodo, 'total', m.total::float8, 'ventas', m.ventas)
                                                 ORDER BY m.total DESC, m.metodo)
                                FROM (SELECT k.metodo, sum(k.monto) AS total, count(k.orden) AS ventas
                                      FROM completadas c CROSS JOIN LATERAL sp_venta_cobros(c.id) k GROUP BY k.metodo) m), '[]'::jsonb),
        'por_vendedor', coalesce((SELECT jsonb_agg(jsonb_build_object('usuario_id', x.usuario_id, 'nombre', coalesce(sp_nombre_usuario(x.usuario_id), '—'),
                                                                     'total', x.total::float8, 'ventas', x.ventas)
                                                   ORDER BY x.total DESC, x.usuario_id)
                                  FROM (SELECT c.usuario_id, sum(c.total) AS total, count(c.id) AS ventas FROM completadas c GROUP BY c.usuario_id) x), '[]'::jsonb),
        'por_familia', coalesce((SELECT jsonb_agg(jsonb_build_object('familia', x.familia, 'total', x.total::float8, 'unidades', x.unidades)
                                                  ORDER BY x.total DESC, x.familia)
                                 FROM (SELECT d.familia, sum(d.subtotal) AS total, sum(d.cantidad) AS unidades FROM detalles d GROUP BY d.familia) x), '[]'::jsonb),
        'cuadre_cajas', coalesce((SELECT jsonb_agg(jsonb_build_object(
                                      'usuario_id', x.usuario_id, 'nombre', coalesce(sp_nombre_usuario(x.usuario_id), '—'),
                                      'cajas', x.cajas, 'abiertas', x.abiertas, 'cuadradas', x.cuadradas,
                                      'sobrante', x.sobrante::float8, 'faltante', x.faltante::float8)
                                      ORDER BY x.faltante DESC, x.usuario_id)
                                  FROM (SELECT c.usuario_id, count(c.id) AS cajas,
                                               count(c.id) FILTER (WHERE c.estado = 'abierta') AS abiertas,
                                               count(c.id) FILTER (WHERE c.estado <> 'abierta' AND c.dif = 0) AS cuadradas,
                                               coalesce(sum(c.dif) FILTER (WHERE c.estado <> 'abierta' AND c.dif > 0), 0) AS sobrante,
                                               coalesce(sum(-c.dif) FILTER (WHERE c.estado <> 'abierta' AND c.dif < 0), 0) AS faltante
                                        FROM cajas c GROUP BY c.usuario_id) x), '[]'::jsonb),
        'top_productos', coalesce((SELECT jsonb_agg(jsonb_build_object(
                                       'producto_id', x.producto_id, 'nombre', x.nombre, 'sku', x.sku, 'imagen_url', x.imagen_url,
                                       'unidades', x.unidades, 'total', x.total::float8) ORDER BY x.unidades DESC, x.producto_id)
                                   FROM (SELECT d.producto_id, max(d.nombre) AS nombre, max(d.sku) AS sku, max(d.imagen_url) AS imagen_url,
                                                sum(d.cantidad) AS unidades, sum(d.subtotal) AS total
                                         FROM detalles d GROUP BY d.producto_id
                                         ORDER BY sum(d.cantidad) DESC, d.producto_id LIMIT 10) x), '[]'::jsonb))
    FROM rango r, tot t
$$;

-- Valorización del inventario y productos con stock bajo o agotado.
CREATE FUNCTION sp_reporte_inventario()
RETURNS TABLE (reporte jsonb)
LANGUAGE sql STABLE
AS $$
    SELECT jsonb_build_object(
        'productos_activos', count(p.id),
        'unidades_en_stock', coalesce(sum(p.stock), 0),
        'valor_inventario', coalesce(sum(p.precio * p.stock), 0)::float8,
        'agotados', count(p.id) FILTER (WHERE p.stock <= 0),
        'stock_bajo', count(p.id) FILTER (WHERE p.stock > 0 AND p.stock <= p.stock_minimo),
        'criticos', coalesce((SELECT jsonb_agg(sp_producto_json(x) ORDER BY x.stock, x.nombre COLLATE "C", x.id)
                              FROM producto x WHERE x.activo AND x.stock <= x.stock_minimo), '[]'::jsonb))
    FROM producto p
    WHERE p.activo
$$;


-- =====================================================================================
-- 12. Maestro de clientes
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
        p_origen, sp_texto(p_origen_detalle, 80), true, sp_ahora(), sp_ahora()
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
            'manual', 'Registro en el sistema', true, sp_ahora(), sp_ahora()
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
           'tienda', 'Cuenta de la tienda online', true, c.fecha_registro, sp_ahora()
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
           'caja', 'Venta en caja ' || v.codigo, true, v.fecha, sp_ahora()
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
-- 13. Integración de clientes con el grupo pareado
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
        0, 0, 0, 0, 0, 0, p_usuario_id, sp_ahora()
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
           'pendiente', sp_ahora()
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
            t.telefono, t.direccion, 'integracion', sp_texto(v_origen, 80), true, sp_ahora(), sp_ahora()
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
        fecha_fin = sp_ahora()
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
        fecha_fin = coalesce(fecha_fin, sp_ahora())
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
        sp_texto(p_mensaje, 300), sp_texto(p_ip, 64), p_lote, sp_ahora()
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
            p_datos->'mapeo', true, p_usuario_id, sp_ahora(), sp_ahora()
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
        fecha_actualizacion = sp_ahora()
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
    SET entrada_hash = p_hash, entrada_sufijo = left(p_sufijo, 4), fecha_actualizacion = sp_ahora()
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
-- 14. Gestor documental de comprobantes (PDF, XML y CDR de la SUNAT)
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
        coalesce((p_datos->>'en_nube')::boolean, false), sp_ahora()
    )
    ON CONFLICT (ruta) DO UPDATE SET
        bytes = EXCLUDED.bytes,
        sha256 = EXCLUDED.sha256,
        en_nube = EXCLUDED.en_nube OR comprobante_archivo.en_nube AND comprobante_archivo.sha256 = EXCLUDED.sha256,
        cliente_documento = coalesce(EXCLUDED.cliente_documento, comprobante_archivo.cliente_documento),
        cliente_nombre = coalesce(EXCLUDED.cliente_nombre, comprobante_archivo.cliente_nombre),
        fecha_guardado = sp_ahora()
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
        greatest(coalesce((p_datos->>'errores')::integer, 0), 0), sp_ahora()
    )
    ON CONFLICT (equipo) DO UPDATE SET
        carpeta = EXCLUDED.carpeta, archivos = EXCLUDED.archivos, bytes = EXCLUDED.bytes,
        descargados = EXCLUDED.descargados, pendientes = EXCLUDED.pendientes,
        errores = EXCLUDED.errores, ultimo_contacto = sp_ahora();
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
-- 15. Triggers
--    Un trigger se escribe como FUNCTION que devuelve "trigger" (así lo exige PostgreSQL).
--    Reglas automáticas:
--      * Código correlativo de ventas (V-), cajas (C-), devoluciones (D-), pedidos (P-) y
--        devoluciones de pedidos (DW-), a partir del id que asigna la base de datos.
--      * Normalización del maestro de clientes y su fecha de modificación.
--      * Cada comprador de la caja y cada cuenta de la tienda pasa al maestro de clientes
--        (llaman al procedimiento sp_cliente_registrar con CALL).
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
        NEW.fecha_registro := coalesce(NEW.fecha_registro, sp_ahora());
        NEW.fecha_actualizacion := coalesce(NEW.fecha_actualizacion, sp_ahora());
    ELSIF (NEW.tipo_documento, NEW.nro_documento, NEW.nombres, NEW.apellidos, NEW.razon_social,
           NEW.email, NEW.telefono, NEW.direccion, NEW.activo)
          IS DISTINCT FROM
          (OLD.tipo_documento, OLD.nro_documento, OLD.nombres, OLD.apellidos, OLD.razon_social,
           OLD.email, OLD.telefono, OLD.direccion, OLD.activo) THEN
        NEW.fecha_actualizacion := sp_ahora();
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


-- Código correlativo legible a partir del id: V-000001, C-000001, D-000001, P-000001, DW-000001.
-- El procedimiento inserta un código provisional ('TMP') y este trigger, ANTES de guardar la
-- fila, lo reemplaza: dos cajas pueden registrar a la vez sin chocar con el índice único.
CREATE FUNCTION tg_codigo_correlativo()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.codigo IS NULL OR NEW.codigo = 'TMP' OR NEW.codigo LIKE 'TMP-%' THEN
        NEW.codigo := TG_ARGV[0] || CASE WHEN length(NEW.id::text) >= 6 THEN NEW.id::text ELSE lpad(NEW.id::text, 6, '0') END;
    END IF;
    RETURN NEW;
END
$$;

CREATE TRIGGER trg_venta_codigo BEFORE INSERT ON venta
FOR EACH ROW EXECUTE FUNCTION tg_codigo_correlativo('V-');

CREATE TRIGGER trg_caja_codigo BEFORE INSERT ON caja
FOR EACH ROW EXECUTE FUNCTION tg_codigo_correlativo('C-');

CREATE TRIGGER trg_devolucion_codigo BEFORE INSERT ON devolucion
FOR EACH ROW EXECUTE FUNCTION tg_codigo_correlativo('D-');

CREATE TRIGGER trg_pedido_codigo BEFORE INSERT ON pedido
FOR EACH ROW EXECUTE FUNCTION tg_codigo_correlativo('P-');

CREATE TRIGGER trg_pedido_devolucion_codigo BEFORE INSERT ON pedido_devolucion
FOR EACH ROW EXECUTE FUNCTION tg_codigo_correlativo('DW-');


-- =====================================================================================
-- 16. Datos mínimos de arranque (idempotentes: se pueden ejecutar muchas veces)
--     Solo lo que el sistema necesita en una base vacía: permisos, roles y el primer
--     administrador. El catálogo de negocio (familias, marcas, productos, sedes,
--     promociones) NO se escribe en el código: se mantiene desde las pantallas.
-- =====================================================================================

-- -------------------------------------------------------------------------------------
-- sp_seed_seguridad (PROCEDURE): sincroniza permisos y roles con el catálogo que envía el
--   backend (app/services/roles.py), todo por conjuntos:
--     1. permisos nuevos se insertan y los existentes actualizan su descripción;
--     2. los permisos que ya no están en el catálogo se borran (antes se quitan de los roles);
--     3. los roles se crean o actualizan y quedan con EXACTAMENTE sus permisos.
--   p_permisos: [{"codigo", "descripcion"}]   p_roles: [{"codigo", "nombre", "descripcion",
--   "es_admin", "permisos": [...]}]
-- -------------------------------------------------------------------------------------
CREATE PROCEDURE sp_seed_seguridad(p_permisos jsonb, p_roles jsonb)
LANGUAGE plpgsql
AS $$
BEGIN
    INSERT INTO permiso (codigo, descripcion)
    SELECT e ->> 'codigo', e ->> 'descripcion' FROM jsonb_array_elements(p_permisos) e
    ON CONFLICT (codigo) DO UPDATE SET descripcion = EXCLUDED.descripcion
    WHERE permiso.descripcion IS DISTINCT FROM EXCLUDED.descripcion;

    DELETE FROM rol_permiso rp USING permiso p
    WHERE p.id = rp.permiso_id
      AND p.codigo NOT IN (SELECT e ->> 'codigo' FROM jsonb_array_elements(p_permisos) e);
    DELETE FROM permiso p
    WHERE p.codigo NOT IN (SELECT e ->> 'codigo' FROM jsonb_array_elements(p_permisos) e);

    INSERT INTO rol (codigo, nombre, descripcion, es_admin)
    SELECT e ->> 'codigo', e ->> 'nombre', e ->> 'descripcion', (e ->> 'es_admin')::boolean
    FROM jsonb_array_elements(p_roles) e
    ON CONFLICT (codigo) DO UPDATE SET nombre = EXCLUDED.nombre, descripcion = EXCLUDED.descripcion, es_admin = EXCLUDED.es_admin
    WHERE (rol.nombre, rol.descripcion, rol.es_admin) IS DISTINCT FROM (EXCLUDED.nombre, EXCLUDED.descripcion, EXCLUDED.es_admin);

    -- Permisos de cada rol del catálogo: se quitan los que sobran y se agregan los que faltan.
    WITH deseado AS (
        SELECT r.id AS rol_id, p.id AS permiso_id
        FROM jsonb_array_elements(p_roles) e
        JOIN rol r ON r.codigo = e ->> 'codigo'
        CROSS JOIN LATERAL jsonb_array_elements_text(e -> 'permisos') AS c(codigo)
        JOIN permiso p ON p.codigo = c.codigo
    )
    DELETE FROM rol_permiso rp
    USING rol r
    WHERE r.id = rp.rol_id
      AND r.codigo IN (SELECT e ->> 'codigo' FROM jsonb_array_elements(p_roles) e)
      AND NOT EXISTS (SELECT 1 FROM deseado d WHERE d.rol_id = rp.rol_id AND d.permiso_id = rp.permiso_id);

    INSERT INTO rol_permiso (rol_id, permiso_id)
    SELECT r.id, p.id
    FROM jsonb_array_elements(p_roles) e
    JOIN rol r ON r.codigo = e ->> 'codigo'
    CROSS JOIN LATERAL jsonb_array_elements_text(e -> 'permisos') AS c(codigo)
    JOIN permiso p ON p.codigo = c.codigo
    ON CONFLICT DO NOTHING;
END
$$;

-- -------------------------------------------------------------------------------------
-- sp_admin_inicial (PROCEDURE): si la base no tiene ningún administrador, crea uno con
--   ADMIN_INICIAL_EMAIL y la contraseña (ya en hash) de ADMIN_INICIAL_PASSWORD. Debe
--   cambiarla en su primer ingreso. Resultado: existe | creado | sin_datos | dni_ocupado.
-- -------------------------------------------------------------------------------------
CREATE PROCEDURE sp_admin_inicial(p_email text, p_hash text, INOUT p_resultado text DEFAULT NULL)
LANGUAGE plpgsql
AS $$
DECLARE
    v_id integer;
BEGIN
    IF EXISTS (SELECT 1 FROM usuario_rol ur JOIN rol r ON r.id = ur.rol_id WHERE r.codigo = 'administrador') THEN
        p_resultado := 'existe';
        RETURN;
    END IF;
    IF coalesce(p_email, '') = '' OR coalesce(p_hash, '') = '' THEN
        p_resultado := 'sin_datos';
        RETURN;
    END IF;
    IF EXISTS (SELECT 1 FROM usuario u WHERE u.dni = '00000001') THEN
        p_resultado := 'dni_ocupado';  -- el DNI reservado ya existe (no se toca un usuario registrado)
        RETURN;
    END IF;
    INSERT INTO usuario (
        dni, nombres, apellido_paterno, apellido_materno, email, password_hash, estado, fecha_ingreso, creado_en,
        debe_cambiar_password, intentos_fallidos, pin_intentos
    )
    VALUES ('00000001', 'Administrador', 'Sistema', 'Coolbox', lower(p_email), p_hash, 'activo', sp_ahora()::date, sp_ahora(),
            true, 0, 0)
    RETURNING id INTO v_id;
    INSERT INTO usuario_rol (usuario_id, rol_id) SELECT v_id, r.id FROM rol r WHERE r.codigo = 'administrador';
    p_resultado := 'creado';
END
$$;

-- ¿Hay que crear el administrador inicial? (el backend solo calcula el hash si hace falta)
CREATE FUNCTION sp_hay_administrador()
RETURNS boolean
LANGUAGE sql STABLE
AS $$
    SELECT EXISTS (SELECT 1 FROM usuario_rol ur JOIN rol r ON r.id = ur.rol_id WHERE r.codigo = 'administrador')
$$;


-- =====================================================================================
-- 17. Seguridad de Supabase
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

-- Las funciones y procedimientos de "public" también se publican en esa API (/rpc). Solo
-- el backend (dueño de los objetos) puede ejecutarlos: se quita el permiso a PUBLIC y a los
-- roles anon y authenticated de Supabase (si existen).
DO $$
DECLARE
    f record;
    r text;
BEGIN
    FOR f IN
        SELECT p.oid::regprocedure AS firma
        FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
        WHERE n.nspname = 'public' AND (p.proname LIKE 'sp\_%' OR p.proname LIKE 'tg\_%')
    LOOP
        EXECUTE 'REVOKE EXECUTE ON ROUTINE ' || f.firma || ' FROM PUBLIC';
        FOREACH r IN ARRAY ARRAY['anon', 'authenticated'] LOOP
            IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r) THEN
                EXECUTE 'REVOKE EXECUTE ON ROUTINE ' || f.firma || ' FROM ' || quote_ident(r);
            END IF;
        END LOOP;
    END LOOP;
END
$$;

-- Clientes que ya existían antes del maestro (idempotente).
CALL sp_maestro_sincronizar();
