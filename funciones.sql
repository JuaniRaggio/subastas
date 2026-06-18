CREATE TABLE usuario (
email VARCHAR(255) PRIMARY KEY CHECK (email LIKE '%_@_%._%')
);

CREATE TABLE subasta (
id INTEGER PRIMARY KEY,
descripcion TEXT NOT NULL,
categoria VARCHAR(100) NOT NULL,
email_vendedor VARCHAR(255) NOT NULL, --un mail puede tener hasta 254 caracteres
fecha_inicio TIMESTAMP NOT NULL, --es TS y no DATE porque el csv tiene hora
fecha_cierre TIMESTAMP NOT NULL,
precio_base DECIMAL(9,2) NOT NULL CHECK (precio_base >= 0),
incremento_min DECIMAL(9,2) NOT NULL CHECK (incremento_min > 0),
email_ganador VARCHAR(255),
monto_ganador DECIMAL(9,2),
--DECIMAL(9,2) llega hasta 9999999.99 y el csv tiene hasta 600000 aprox y precision de 2 decimales
CHECK (fecha_inicio <= fecha_cierre),
CHECK ((email_ganador IS NULL AND monto_ganador IS NULL) OR (email_ganador IS NOT NULL AND monto_ganador IS NOT NULL)),
CHECK (email_ganador IS NULL OR email_ganador <> email_vendedor),
FOREIGN KEY (email_vendedor) REFERENCES usuario(email),
FOREIGN KEY (email_ganador) REFERENCES usuario(email)
);

CREATE TABLE oferta (
id_subasta INTEGER NOT NULL,
nro_oferta INTEGER NOT NULL CHECK (nro_oferta > 0),
email_usuario VARCHAR(255) NOT NULL,
fecha_hora TIMESTAMP NOT NULL,
monto DECIMAL(9,2) NOT NULL CHECK(monto >= 0),
PRIMARY KEY (id_subasta, nro_oferta),
FOREIGN KEY (id_subasta) REFERENCES subasta(id) ON DELETE CASCADE ON UPDATE CASCADE,
FOREIGN KEY (email_usuario) REFERENCES usuario(email)
);

CREATE OR REPLACE FUNCTION func_subasta()
RETURNS TRIGGER AS $func_subasta$
BEGIN
 IF NOT EXISTS (
     SELECT 1
     FROM usuario
     WHERE email = NEW.email_vendedor
 ) THEN
     INSERT INTO usuario(email) VALUES (NEW.email_vendedor);
 END IF;

 RETURN NEW;
END;
$func_subasta$ LANGUAGE plpgsql;

CREATE TRIGGER trigger_subasta
BEFORE INSERT ON subasta
FOR EACH ROW
EXECUTE FUNCTION func_subasta();

CREATE OR REPLACE FUNCTION func_oferta()
RETURNS TRIGGER AS $func_oferta$
DECLARE
    v_email_vendedor subasta.email_vendedor%TYPE;
    v_fecha_inicio subasta.fecha_inicio%TYPE;
    v_fecha_cierre subasta.fecha_cierre%TYPE;
    v_precio_base subasta.precio_base%TYPE;
    v_incremento_min subasta.incremento_min%TYPE;
    v_cant_ofertas INTEGER;
    v_mayor_monto oferta.monto%TYPE;
    v_ultimo_email_usuario oferta.email_usuario%TYPE;
    v_ultimo_nro oferta.nro_oferta%TYPE;
BEGIN
    -- Autocompletar USUARIO
    IF NOT EXISTS (
        SELECT 1
        FROM usuario
        WHERE email = NEW.email_usuario
    ) THEN
        INSERT INTO usuario(email) VALUES (NEW.email_usuario);
    END IF;

    -- Buscar datos de la subasta
    SELECT email_vendedor, fecha_inicio, fecha_cierre, precio_base, incremento_min
    INTO v_email_vendedor, v_fecha_inicio, v_fecha_cierre, v_precio_base, v_incremento_min
    FROM subasta
    WHERE id = NEW.id_subasta;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'La subasta % no existe', NEW.id_subasta;
    END IF;

    -- Validar rango de fechas inclusive
    IF NEW.fecha_hora < v_fecha_inicio OR NEW.fecha_hora > v_fecha_cierre THEN
        RAISE EXCEPTION 'La oferta esta fuera del periodo activo de la subasta %', NEW.id_subasta;
    END IF;

    -- Validar que el vendedor no oferte
    IF NEW.email_usuario = v_email_vendedor THEN
        RAISE EXCEPTION 'El vendedor % no puede ofertar en su propia subasta %', NEW.email_usuario, NEW.id_subasta;
    END IF;

    -- Buscar cantidad de ofertas y mayor monto actual (y poner en variables)
    SELECT COUNT(*), MAX(monto)
    INTO v_cant_ofertas, v_mayor_monto
    FROM oferta
    WHERE id_subasta = NEW.id_subasta;

    -- Buscar ultimo usuario que oferto (y poner en variable v_ultimo_us)
    SELECT MAX(nro_oferta)
    INTO v_ultimo_nro
    FROM oferta
    WHERE id_subasta = NEW.id_subasta;

    IF v_ultimo_nro IS NOT NULL THEN
        SELECT email_usuario
        INTO v_ultimo_email_usuario
        FROM oferta
        WHERE id_subasta = NEW.id_subasta AND nro_oferta = v_ultimo_nro;

        IF v_ultimo_email_usuario = NEW.email_usuario THEN
            RAISE EXCEPTION 'El usuario % ya hizo la ultima oferta en la subasta %', NEW.email_usuario, NEW.id_subasta;
        END IF;
    END IF;

    -- validar monto
    IF v_cant_ofertas = 0 THEN
        IF NEW.monto < v_precio_base THEN
            RAISE EXCEPTION 'La primera oferta debe ser al menos %', v_precio_base;
        END IF;
    ELSE
        IF NEW.monto < v_mayor_monto + v_incremento_min THEN
            RAISE EXCEPTION 'Monto insuficiente. Requiere al menos %', v_mayor_monto + v_incremento_min;
        END IF;
    END IF;

    -- Asignar nro
    SELECT COALESCE(MAX(nro_oferta), 0) + 1
    INTO NEW.nro_oferta
    FROM oferta
    WHERE id_subasta = NEW.id_subasta;

    RETURN NEW;
END;
$func_oferta$ LANGUAGE plpgsql;

CREATE TRIGGER trigger_oferta
BEFORE INSERT ON oferta
FOR EACH ROW
EXECUTE FUNCTION func_oferta();

\COPY subasta(id, descripcion, categoria, email_vendedor, fecha_inicio, fecha_cierre, precio_base, incremento_min) FROM 'data/subasta.csv' DELIMITER ',' CSV HEADER;

\COPY oferta(id_subasta, email_usuario, fecha_hora, monto) FROM 'data/oferta.csv' DELIMITER ',' CSV HEADER;

CREATE OR REPLACE FUNCTION cerrar_subasta(p_id subasta.id%TYPE)
RETURNS VOID AS $cerrar_subasta$
DECLARE
    v_fecha_cierre subasta.fecha_cierre%TYPE;
    v_email_ganador subasta.email_ganador%TYPE;
    v_monto_ganador subasta.monto_ganador%TYPE;
    v_email_mayor_oferta oferta.email_usuario%TYPE;
    v_monto_mayor_oferta oferta.monto%TYPE;
BEGIN
    --Busco la subasta
    SELECT fecha_cierre, email_ganador, monto_ganador
    INTO v_fecha_cierre, v_email_ganador, v_monto_ganador
    FROM subasta
    WHERE id = p_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'La subasta % no existe', p_id;
    END IF;

    -- Valido que ya haya vencido
    IF v_fecha_cierre > CURRENT_TIMESTAMP THEN
        RAISE EXCEPTION 'La subasta % todavía está abierta', p_id;
    END IF;

    -- Si ya tiene ganador ya fue cerrada
    IF v_email_ganador IS NOT NULL THEN
        RAISE EXCEPTION 'La subasta % ya fue cerrada con ganador', p_id;
    END IF;

    -- Busco la mayor oferta
    SELECT MAX(monto)
    INTO v_monto_mayor_oferta
    FROM oferta
    WHERE id_subasta = p_id;

    -- si no hubo ofertas no hago nada y termino normal
    IF v_monto_mayor_oferta IS NULL THEN
        RETURN;
    END IF;

    SELECT email_usuario
    INTO v_email_mayor_oferta
    FROM oferta
    WHERE id_subasta = p_id AND monto = v_monto_mayor_oferta;

    -- Si hubo ofertas actualizo ganador y monto
    UPDATE subasta
    SET email_ganador = v_email_mayor_oferta, monto_ganador = v_monto_mayor_oferta
    WHERE id = p_id;
    RETURN;
END;
$cerrar_subasta$ LANGUAGE plpgsql;



CREATE OR REPLACE FUNCTION reporte_subastas(
    p_desde DATE,
    p_categoria subasta.categoria%TYPE DEFAULT NULL
)
RETURNS VOID AS $reporte_subastas$
DECLARE
    cur_subastas CURSOR FOR
        SELECT s.id,
            s.descripcion,
            s.categoria,
            s.precio_base,
            s.email_ganador,
            s.monto_ganador,
            (SELECT COUNT(*)
            FROM oferta o
            WHERE o.id_subasta = s.id) AS cant_ofertas
        FROM subasta s
        WHERE s.fecha_cierre >= p_desde AND (p_categoria IS NULL OR s.categoria = p_categoria)
        ORDER BY s.categoria, s.id;

    v_reg RECORD;
    v_categoria_actual subasta.categoria%TYPE;
    v_hay_filas BOOLEAN := FALSE;
    v_cant_subastas_categoria INTEGER := 0;
    v_cant_ganador_categoria INTEGER := 0;
    v_monto_categoria DECIMAL(9,2) := 0;
    v_cant_subastas_total INTEGER := 0;
    v_cant_ganador_total INTEGER := 0;
    v_monto_total DECIMAL(9,2) := 0;
BEGIN
    OPEN cur_subastas;
    LOOP
        FETCH cur_subastas INTO v_reg;
        EXIT WHEN NOT FOUND;
        IF v_hay_filas = FALSE THEN
            RAISE NOTICE '====== REPORTE DE SUBASTAS ======';

            IF p_categoria IS NOT NULL THEN
                RAISE NOTICE ' Categoría: %', p_categoria;
            END IF;

            RAISE NOTICE ' Desde: %', p_desde;

            v_hay_filas := TRUE;
        END IF;

        IF v_categoria_actual IS NULL OR v_categoria_actual <> v_reg.categoria THEN
            IF v_categoria_actual IS NOT NULL THEN
                RAISE NOTICE ' -- subtotal %: % subastas, % con ganador, $ % recaudado',
                    v_categoria_actual,
                    v_cant_subastas_categoria,
                    v_cant_ganador_categoria,
                    v_monto_categoria;
            END IF;

            v_categoria_actual := v_reg.categoria;

            v_cant_subastas_categoria := 0;
            v_cant_ganador_categoria := 0;
            v_monto_categoria := 0;

            RAISE NOTICE '== Categoría: % ==', v_categoria_actual;
        END IF;

        IF v_reg.email_ganador IS NOT NULL THEN
            RAISE NOTICE ' [#%] % - base $ % -> ganador % por $ % (% ofertas)',
                v_reg.id,
                v_reg.descripcion,
                v_reg.precio_base,
                v_reg.email_ganador,
                v_reg.monto_ganador,
                v_reg.cant_ofertas;
        ELSE
            RAISE NOTICE ' [#%] % - base $ % -> sin ganador asignado (% ofertas)',
                v_reg.id,
                v_reg.descripcion,
                v_reg.precio_base,
                v_reg.cant_ofertas;
        END IF;

        v_cant_subastas_categoria := v_cant_subastas_categoria + 1;
        v_cant_subastas_total := v_cant_subastas_total + 1;

        IF v_reg.email_ganador IS NOT NULL THEN
            v_cant_ganador_categoria := v_cant_ganador_categoria + 1;
            v_cant_ganador_total := v_cant_ganador_total + 1;

            v_monto_categoria := v_monto_categoria + v_reg.monto_ganador;
            v_monto_total := v_monto_total + v_reg.monto_ganador;
        END IF;

    END LOOP;

    CLOSE cur_subastas;

    IF v_hay_filas = TRUE THEN
        RAISE NOTICE ' -- subtotal %: % subastas, % con ganador, $ % recaudado',
            v_categoria_actual,
            v_cant_subastas_categoria,
            v_cant_ganador_categoria,
            v_monto_categoria;

        RAISE NOTICE '======== TOTAL: % subastas, % con ganador, $ % recaudado ========',
            v_cant_subastas_total,
            v_cant_ganador_total,
            v_monto_total;
    END IF;

    RETURN;
END;
$reporte_subastas$ LANGUAGE plpgsql;