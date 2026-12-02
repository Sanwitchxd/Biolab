-- =====================================================================
-- BioLab - 06_correcciones_u4.sql  (versión 2.1 · U4-E3)
-- Correcciones de los defectos reportados por el Equipo 10 en U4-E2:
--   * DEF-01  La bitácora guarda el paciente y los datos que cambiaron (RF-06, RF-13)
--   * DEF-03  El inicio de sesión del Gerente queda en la bitácora (RF-05, RF-06)
--   * DEF-04  Recepción recibe un aviso al validar cada estudio, no solo al liberar la orden (RF-02)
--   * DEF-05  La corrección de un valor capturado deja su propia fila en la bitácora (RF-06, RF-11)
-- Se ejecuta UNA vez, después de 01..05 (los instaladores lo hacen solos; si la base ya
-- existía, la actualizan sin borrar datos). Requiere MySQL 8.x y cuenta root.
-- =====================================================================
USE biolab;

-- ---------------------------------------------------------------------
-- DEF-01: la bitácora puede apuntar a un paciente aunque el movimiento no tenga orden
-- (las filas anteriores no se modifican: BITACORA es inmutable)
-- ---------------------------------------------------------------------
ALTER TABLE BITACORA
  ADD COLUMN id_paciente INT NULL AFTER id_orden,
  ADD CONSTRAINT fk_bit_paciente FOREIGN KEY (id_paciente) REFERENCES PACIENTE (id_paciente);

CREATE OR REPLACE VIEW vw_bitacora AS
SELECT b.id_bitacora, b.fecha_hora, u.nombre_usuario, u.rol, b.accion, o.folio,
       COALESCE(o.id_paciente, b.id_paciente) AS id_paciente, b.detalle
  FROM BITACORA b
  JOIN USUARIO u      ON u.id_usuario = b.id_usuario
  LEFT JOIN ORDEN o   ON o.id_orden   = b.id_orden;

-- ---------------------------------------------------------------------
-- DEF-04: nuevo tipo de aviso para Recepción («Resultado validado»)
-- ---------------------------------------------------------------------
ALTER TABLE NOTIFICACION DROP CHECK ck_notif_tipo;
ALTER TABLE NOTIFICACION ADD CONSTRAINT ck_notif_tipo
  CHECK (tipo IN ('Recordatorio','Resultado listo','Alerta de retoma','Resultado validado'));

-- ---------------------------------------------------------------------
-- DEF-03: el Gerente también registra su inicio de sesión (solo por el procedimiento;
-- sigue sin INSERT, UPDATE ni DELETE directos sobre BITACORA)
-- ---------------------------------------------------------------------
GRANT EXECUTE ON PROCEDURE biolab.sp_registrar_bitacora TO 'rol_gerente';

DELIMITER $$

-- ---------------------------------------------------------------------
-- DEF-01: alta y modificación del paciente con id_paciente y detalle de lo que cambió
-- ---------------------------------------------------------------------
DROP TRIGGER IF EXISTS trg_paciente_ai$$
CREATE TRIGGER trg_paciente_ai AFTER INSERT ON PACIENTE FOR EACH ROW
BEGIN
  INSERT INTO BITACORA (id_usuario, id_paciente, accion, detalle)
  VALUES (fn_actor(), NEW.id_paciente, 'REGISTRAR_PACIENTE',
          CONCAT('Paciente P-', LPAD(NEW.id_paciente, 4, '0')));
END$$

DROP TRIGGER IF EXISTS trg_paciente_au$$
CREATE TRIGGER trg_paciente_au AFTER UPDATE ON PACIENTE FOR EACH ROW
BEGIN
  DECLARE v_cambios VARCHAR(400) DEFAULT NULL;
  IF NOT (NEW.nombre_completo <=> OLD.nombre_completo) THEN
    SET v_cambios = CONCAT('nombre: ', OLD.nombre_completo, ' -> ', NEW.nombre_completo);
  END IF;
  IF NOT (NEW.telefono <=> OLD.telefono) THEN
    SET v_cambios = CONCAT_WS('; ', v_cambios,
      CONCAT('teléfono: ', COALESCE(OLD.telefono, 'sin teléfono'), ' -> ', COALESCE(NEW.telefono, 'sin teléfono')));
  END IF;
  IF NOT (NEW.tiene_whatsapp <=> OLD.tiene_whatsapp) THEN
    SET v_cambios = CONCAT_WS('; ', v_cambios,
      IF(NEW.tiene_whatsapp = 1, 'autoriza WhatsApp', 'sin autorización de WhatsApp'));
  END IF;
  INSERT INTO BITACORA (id_usuario, id_paciente, accion, detalle)
  VALUES (fn_actor(), NEW.id_paciente, 'MODIFICAR_PACIENTE',
          LEFT(CONCAT_WS(' · ', CONCAT('Paciente P-', LPAD(NEW.id_paciente, 4, '0')), v_cambios), 255));
END$$

-- ---------------------------------------------------------------------
-- DEF-05: cada corrección de un valor capturado deja su propia fila
-- (el valor solo puede corregirse mientras el resultado está en estado Capturado, RN-03)
-- ---------------------------------------------------------------------
DROP TRIGGER IF EXISTS trg_valor_au$$
CREATE TRIGGER trg_valor_au AFTER UPDATE ON VALOR_RESULTADO FOR EACH ROW
BEGIN
  DECLARE v_ord INT;
  DECLARE v_pac INT;
  DECLARE v_capt INT;
  DECLARE v_param VARCHAR(100);
  IF NOT (NEW.valor <=> OLD.valor) THEN
    SELECT d.id_orden, o.id_paciente, r.id_usuario_captura INTO v_ord, v_pac, v_capt
      FROM RESULTADO r
      JOIN DETALLE_ORDEN d ON d.id_detalle = r.id_detalle
      JOIN ORDEN o         ON o.id_orden   = d.id_orden
     WHERE r.id_resultado = NEW.id_resultado;
    SELECT nombre INTO v_param FROM PARAMETRO_ESTUDIO WHERE id_parametro = NEW.id_parametro;
    INSERT INTO BITACORA (id_usuario, id_orden, id_paciente, accion, detalle)
    VALUES (COALESCE(fn_actor(), v_capt), v_ord, v_pac, 'CORREGIR_RESULTADO',
            LEFT(CONCAT('Resultado ', NEW.id_resultado, ' · ', COALESCE(v_param, 'parámetro'), ': ',
                        OLD.valor, ' -> ', NEW.valor), 255));
  END IF;
END$$

-- ---------------------------------------------------------------------
-- DEF-04: al validar un estudio de una orden que todavía tiene estudios pendientes,
-- Recepción recibe «Resultado validado». Cuando se valida el último, la orden se libera
-- y trg_orden_au genera «Resultado listo» (pantalla + WhatsApp o aviso físico), como antes.
-- ---------------------------------------------------------------------
DROP TRIGGER IF EXISTS trg_resultado_au$$
CREATE TRIGGER trg_resultado_au AFTER UPDATE ON RESULTADO FOR EACH ROW
BEGIN
  DECLARE v_ord INT;
  DECLARE v_total INT DEFAULT 0;
  DECLARE v_val INT DEFAULT 0;
  DECLARE v_lib INT DEFAULT 0;
  IF NEW.estado <> OLD.estado THEN
    SELECT id_orden INTO v_ord FROM DETALLE_ORDEN WHERE id_detalle = NEW.id_detalle;

    IF NEW.estado = 'Validado' THEN
      INSERT INTO BITACORA (id_usuario, id_orden, accion, detalle)
      VALUES (NEW.id_usuario_valida, v_ord, 'VALIDAR_RESULTADO', CONCAT('Resultado ', NEW.id_resultado));
    ELSEIF NEW.estado = 'Liberado' THEN
      INSERT INTO BITACORA (id_usuario, id_orden, accion, detalle)
      VALUES (COALESCE(fn_actor(), NEW.id_usuario_valida), v_ord, 'LIBERAR_RESULTADO',
              CONCAT('Resultado ', NEW.id_resultado));
    END IF;

    -- Estado de la orden según el avance de todos sus estudios
    SELECT COUNT(*) INTO v_total FROM DETALLE_ORDEN WHERE id_orden = v_ord;
    SELECT COALESCE(SUM(r.estado IN ('Validado','Liberado')), 0),
           COALESCE(SUM(r.estado = 'Liberado'), 0)
      INTO v_val, v_lib
      FROM RESULTADO r JOIN DETALLE_ORDEN d ON d.id_detalle = r.id_detalle
     WHERE d.id_orden = v_ord;

    -- RF-02: aviso inmediato en recepción por cada estudio validado (si aún faltan otros)
    IF NEW.estado = 'Validado' AND v_val < v_total THEN
      INSERT INTO NOTIFICACION (id_orden, tipo, canal, estado)
      VALUES (v_ord, 'Resultado validado', 'Pantalla de recepción', 'Pendiente');
    END IF;

    IF v_lib = v_total THEN
      UPDATE ORDEN SET estado = 'Liberada'
       WHERE id_orden = v_ord AND estado IN ('Registrada','En proceso','Validada');
    ELSEIF v_val = v_total THEN
      UPDATE ORDEN SET estado = 'Validada'
       WHERE id_orden = v_ord AND estado IN ('Registrada','En proceso');
    END IF;
  END IF;
END$$

DELIMITER ;
