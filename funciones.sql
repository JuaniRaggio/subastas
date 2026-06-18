SET client_min_messages TO NOTICE;
SET client_encoding TO 'UTF8';

DROP TABLE IF EXISTS oferta  CASCADE;
DROP TABLE IF EXISTS subasta CASCADE;
DROP TABLE IF EXISTS usuario CASCADE;

DROP FUNCTION IF EXISTS cerrar_subasta(INTEGER);
DROP FUNCTION IF EXISTS reporte_subastas(DATE, VARCHAR);
DROP FUNCTION IF EXISTS trg_subasta_autopobla_usuario();
DROP FUNCTION IF EXISTS trg_oferta_valida_e_inserta();


CREATE TABLE usuario (
    email VARCHAR(255) PRIMARY KEY
);

CREATE TABLE subasta (
    id              INTEGER         PRIMARY KEY,
    descripcion     TEXT            NOT NULL,
    categoria       TEXT            NOT NULL,
    email_vendedor  VARCHAR(255)    NOT NULL REFERENCES usuario(email),
    fecha_inicio    TIMESTAMP       NOT NULL,
    fecha_cierre    TIMESTAMP       NOT NULL,
    precio_base     NUMERIC(12,2)   NOT NULL,
    incremento_min  NUMERIC(12,2)   NOT NULL,
    email_ganador   VARCHAR(255)    REFERENCES usuario(email),
    monto_ganador   NUMERIC(12,2),
    CONSTRAINT chk_subasta_precio_base    CHECK (precio_base    >= 0),
    CONSTRAINT chk_subasta_incremento_min CHECK (incremento_min >= 0),
    CONSTRAINT chk_subasta_fechas         CHECK (fecha_cierre   >= fecha_inicio),
    CONSTRAINT chk_subasta_monto_ganador  CHECK (monto_ganador IS NULL OR monto_ganador >= 0),
    CONSTRAINT chk_subasta_ganador_coherente
        CHECK ((email_ganador IS NULL AND monto_ganador IS NULL)
            OR (email_ganador IS NOT NULL AND monto_ganador IS NOT NULL))
);

CREATE TABLE oferta (
    id_subasta      INTEGER         NOT NULL REFERENCES subasta(id) ON DELETE CASCADE,
    nro_oferta      INTEGER         NOT NULL,
    email_usuario   VARCHAR(255)    NOT NULL REFERENCES usuario(email),
    fecha_hora      TIMESTAMP       NOT NULL,
    monto           NUMERIC(12,2)   NOT NULL,
    PRIMARY KEY (id_subasta, nro_oferta),
    CONSTRAINT chk_oferta_monto      CHECK (monto >= 0),
    CONSTRAINT chk_oferta_nro_oferta CHECK (nro_oferta > 0)
);


CREATE FUNCTION trg_subasta_autopobla_usuario()
RETURNS TRIGGER AS $$
BEGIN
    INSERT INTO usuario(email)
    VALUES (NEW.email_vendedor)
    ON CONFLICT (email) DO NOTHING;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_subasta_autopobla_usuario
    BEFORE INSERT ON subasta
    FOR EACH ROW
    EXECUTE FUNCTION trg_subasta_autopobla_usuario();


CREATE FUNCTION trg_oferta_valida_e_inserta()
RETURNS TRIGGER AS $$
DECLARE
    v_subasta       subasta%ROWTYPE;
    v_email_ultima  VARCHAR(255);
    v_max_monto     NUMERIC(12,2);
    v_minimo        NUMERIC(12,2);
BEGIN
    INSERT INTO usuario(email)
    VALUES (NEW.email_usuario)
    ON CONFLICT (email) DO NOTHING;

    SELECT * INTO v_subasta FROM subasta WHERE id = NEW.id_subasta;
    IF NOT FOUND THEN
        RAISE EXCEPTION
            'No existe la subasta % a la que hace referencia la oferta.',
            NEW.id_subasta;
    END IF;

    IF NEW.fecha_hora < v_subasta.fecha_inicio
       OR NEW.fecha_hora > v_subasta.fecha_cierre THEN
        RAISE EXCEPTION
            'La oferta del % está fuera del período de actividad de la subasta % (activa entre % y %).',
            NEW.fecha_hora, NEW.id_subasta, v_subasta.fecha_inicio, v_subasta.fecha_cierre;
    END IF;

    IF NEW.email_usuario = v_subasta.email_vendedor THEN
        RAISE EXCEPTION
            'El usuario % es el vendedor de la subasta % y no puede ofertar en ella.',
            NEW.email_usuario, NEW.id_subasta;
    END IF;

    SELECT email_usuario INTO v_email_ultima
    FROM oferta
    WHERE id_subasta = NEW.id_subasta
    ORDER BY nro_oferta DESC
    LIMIT 1;

    IF FOUND AND v_email_ultima = NEW.email_usuario THEN
        RAISE EXCEPTION
            'El usuario % ya realizó la última oferta de la subasta %; debe esperar a que otro usuario oferte antes de volver a pujar.',
            NEW.email_usuario, NEW.id_subasta;
    END IF;

    SELECT MAX(monto) INTO v_max_monto
    FROM oferta
    WHERE id_subasta = NEW.id_subasta;

    IF v_max_monto IS NULL THEN
        IF NEW.monto < v_subasta.precio_base THEN
            RAISE EXCEPTION
                'La primera oferta de la subasta % es de % y no alcanza el precio base (requiere al menos %).',
                NEW.id_subasta, NEW.monto, v_subasta.precio_base;
        END IF;
    ELSE
        v_minimo := v_max_monto + v_subasta.incremento_min;
        IF NEW.monto < v_minimo THEN
            RAISE EXCEPTION
                'El monto % es insuficiente para la subasta %: debe superar la mayor oferta actual (%) en al menos el incremento mínimo (%), es decir, alcanzar al menos %.',
                NEW.monto, NEW.id_subasta, v_max_monto, v_subasta.incremento_min, v_minimo;
        END IF;
    END IF;

    SELECT COALESCE(MAX(nro_oferta), 0) + 1 INTO NEW.nro_oferta
    FROM oferta
    WHERE id_subasta = NEW.id_subasta;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_oferta_valida_e_inserta
    BEFORE INSERT ON oferta
    FOR EACH ROW
    EXECUTE FUNCTION trg_oferta_valida_e_inserta();


\copy subasta(id, descripcion, categoria, email_vendedor, fecha_inicio, fecha_cierre, precio_base, incremento_min) FROM 'subasta.csv' WITH (FORMAT csv, HEADER true)

\copy oferta(id_subasta, email_usuario, fecha_hora, monto) FROM 'oferta.csv' WITH (FORMAT csv, HEADER true)


CREATE OR REPLACE FUNCTION cerrar_subasta(p_id INTEGER)
RETURNS VOID AS $$
DECLARE
    v_subasta       subasta%ROWTYPE;
    v_email_ganador VARCHAR(255);
    v_monto_ganador NUMERIC(12,2);
BEGIN
    SELECT * INTO v_subasta FROM subasta WHERE id = p_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'No existe la subasta % que se intenta cerrar.', p_id;
    END IF;

    IF v_subasta.fecha_cierre > now() THEN
        RAISE EXCEPTION
            'La subasta % todavía está activa (cierra el %); aún no puede procesarse su cierre.',
            p_id, v_subasta.fecha_cierre;
    END IF;

    IF v_subasta.email_ganador IS NOT NULL THEN
        RAISE EXCEPTION
            'La subasta % ya fue cerrada con ganador (% por un monto de %).',
            p_id, v_subasta.email_ganador, v_subasta.monto_ganador;
    END IF;

    SELECT email_usuario, monto
    INTO v_email_ganador, v_monto_ganador
    FROM oferta
    WHERE id_subasta = p_id
    ORDER BY monto DESC, nro_oferta ASC
    LIMIT 1;

    IF NOT FOUND THEN
        RAISE NOTICE 'La subasta % venció sin ofertas: no se asigna ganador.', p_id;
        RETURN;
    END IF;

    UPDATE subasta
    SET email_ganador = v_email_ganador,
        monto_ganador = v_monto_ganador
    WHERE id = p_id;

    RAISE NOTICE 'Subasta % cerrada: ganador % por un monto de %.',
        p_id, v_email_ganador, v_monto_ganador;
END;
$$ LANGUAGE plpgsql;


CREATE OR REPLACE FUNCTION reporte_subastas(p_desde DATE, p_categoria VARCHAR DEFAULT NULL)
RETURNS VOID AS $$
DECLARE
    c_subastas CURSOR FOR
        SELECT s.id,
               s.descripcion,
               s.categoria,
               s.precio_base,
               s.email_ganador,
               s.monto_ganador,
               (SELECT COUNT(*) FROM oferta o WHERE o.id_subasta = s.id) AS n_ofertas
        FROM subasta s
        WHERE s.fecha_cierre >= p_desde
          AND (p_categoria IS NULL OR s.categoria = p_categoria)
        ORDER BY s.categoria ASC, s.id ASC;

    r               RECORD;
    v_cat_actual    TEXT    := NULL;
    v_hay_datos     BOOLEAN := FALSE;

    v_cat_subastas  INTEGER := 0;
    v_cat_ganador   INTEGER := 0;
    v_cat_total     NUMERIC(14,2) := 0;

    v_tot_subastas  INTEGER := 0;
    v_tot_ganador   INTEGER := 0;
    v_tot_total     NUMERIC(14,2) := 0;
BEGIN
    OPEN c_subastas;
    LOOP
        FETCH c_subastas INTO r;
        EXIT WHEN NOT FOUND;

        IF NOT v_hay_datos THEN
            v_hay_datos := TRUE;
            RAISE NOTICE '====== REPORTE DE SUBASTAS ======';
            IF p_categoria IS NOT NULL THEN
                RAISE NOTICE '   Categoría: %', p_categoria;
            END IF;
            RAISE NOTICE '   Desde: %', to_char(p_desde, 'YYYY-MM-DD');
        END IF;

        IF v_cat_actual IS NULL OR r.categoria <> v_cat_actual THEN
            IF v_cat_actual IS NOT NULL THEN
                RAISE NOTICE '   -- subtotal %: % subastas, % con ganador, $ % recaudado',
                    v_cat_actual, v_cat_subastas, v_cat_ganador,
                    to_char(v_cat_total, 'FM999999999990.00');
            END IF;
            RAISE NOTICE '';
            RAISE NOTICE '== Categoría: % ==', r.categoria;
            v_cat_actual   := r.categoria;
            v_cat_subastas := 0;
            v_cat_ganador  := 0;
            v_cat_total    := 0;
        END IF;

        IF r.email_ganador IS NOT NULL THEN
            RAISE NOTICE '   [#%] % - base $ % -> ganador % por $ % (% ofertas)',
                r.id, r.descripcion,
                to_char(r.precio_base, 'FM999999999990.00'),
                r.email_ganador,
                to_char(r.monto_ganador, 'FM999999999990.00'),
                r.n_ofertas;
            v_cat_ganador := v_cat_ganador + 1;
            v_tot_ganador := v_tot_ganador + 1;
            v_cat_total   := v_cat_total + r.monto_ganador;
            v_tot_total   := v_tot_total + r.monto_ganador;
        ELSE
            RAISE NOTICE '   [#%] % - base $ % -> sin ganador asignado (% ofertas)',
                r.id, r.descripcion,
                to_char(r.precio_base, 'FM999999999990.00'),
                r.n_ofertas;
        END IF;

        v_cat_subastas := v_cat_subastas + 1;
        v_tot_subastas := v_tot_subastas + 1;
    END LOOP;
    CLOSE c_subastas;

    IF NOT v_hay_datos THEN
        RETURN;
    END IF;

    RAISE NOTICE '   -- subtotal %: % subastas, % con ganador, $ % recaudado',
        v_cat_actual, v_cat_subastas, v_cat_ganador,
        to_char(v_cat_total, 'FM999999999990.00');

    RAISE NOTICE '';
    RAISE NOTICE '======== TOTAL: % subastas, % con ganador, $ % recaudado ========',
        v_tot_subastas, v_tot_ganador, to_char(v_tot_total, 'FM999999999990.00');
END;
$$ LANGUAGE plpgsql;
