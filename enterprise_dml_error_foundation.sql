/* =====================================================================
   ENTERPRISE SCHEMA & DML ERROR FOUNDATION  (MySQL 8.0.16+ / Workbench)
   ---------------------------------------------------------------------
   Oracle concept            ->  MySQL implementation in this script
   ---------------------------------------------------------------------
   PL/SQL procedure          ->  Stored procedure
   DBMS_ERRLOG.CREATE_ERROR_LOG -> sp_create_error_log (dynamic DDL
                                    generated from information_schema)
   LOG ERRORS INTO ... REJECT LIMIT -> sp_load_orders_from_staging
                                    (cursor + SQLEXCEPTION handler +
                                     GET DIAGNOSTICS + reject limit)
   Run the whole file (lightning icon / Ctrl+Shift+Enter). Re-runnable.
   ===================================================================== */

SET SESSION sql_mode = 'ONLY_FULL_GROUP_BY,STRICT_TRANS_TABLES,NO_ZERO_IN_DATE,NO_ZERO_DATE,ERROR_FOR_DIVISION_BY_ZERO,NO_ENGINE_SUBSTITUTION';
SET FOREIGN_KEY_CHECKS = 1;

DROP DATABASE IF EXISTS enterprise_dml;
CREATE DATABASE enterprise_dml CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci;
USE enterprise_dml;

/* ---------------------------------------------------------------------
   1. NORMALIZED TRANSACTIONAL TABLES (declarative integrity)
   --------------------------------------------------------------------- */
CREATE TABLE customers (
    customer_id  INT UNSIGNED  NOT NULL AUTO_INCREMENT,
    email        VARCHAR(255)  NOT NULL,
    full_name    VARCHAR(150)  NOT NULL,
    status       VARCHAR(10)   NOT NULL DEFAULT 'ACTIVE',
    created_at   TIMESTAMP     NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT pk_customers        PRIMARY KEY (customer_id),
    CONSTRAINT uq_customers_email  UNIQUE (email),
    CONSTRAINT ck_customers_status CHECK (status IN ('ACTIVE','SUSPENDED','CLOSED')),
    CONSTRAINT ck_customers_email  CHECK (email LIKE '%_@_%.__%')
) ENGINE=InnoDB;

CREATE TABLE products (
    product_id   INT UNSIGNED  NOT NULL AUTO_INCREMENT,
    sku          VARCHAR(40)   NOT NULL,
    product_name VARCHAR(200)  NOT NULL,
    list_price   DECIMAL(10,2) NOT NULL,
    is_active    TINYINT(1)    NOT NULL DEFAULT 1,
    CONSTRAINT pk_products       PRIMARY KEY (product_id),
    CONSTRAINT uq_products_sku   UNIQUE (sku),
    CONSTRAINT ck_products_price CHECK (list_price >= 0),
    CONSTRAINT ck_products_flag  CHECK (is_active IN (0,1))
) ENGINE=InnoDB;

CREATE TABLE orders (
    order_id     BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    customer_id  INT UNSIGNED    NOT NULL,
    order_date   DATETIME        NOT NULL,
    status       VARCHAR(12)     NOT NULL DEFAULT 'NEW',
    total_amount DECIMAL(12,2)   NOT NULL DEFAULT 0.00,
    created_at   TIMESTAMP       NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at   TIMESTAMP       NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    CONSTRAINT pk_orders          PRIMARY KEY (order_id),
    CONSTRAINT fk_orders_customer FOREIGN KEY (customer_id)
        REFERENCES customers (customer_id),
    CONSTRAINT ck_orders_status   CHECK (status IN ('NEW','PROCESSING','SHIPPED','DELIVERED','CANCELLED')),
    CONSTRAINT ck_orders_total    CHECK (total_amount >= 0),
    /* composite status indexes for batch filtering */
    INDEX idx_orders_status_date  (status, order_date),
    INDEX idx_orders_cust_status  (customer_id, status, order_date)
) ENGINE=InnoDB;

CREATE TABLE order_items (
    item_id      BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    order_id     BIGINT UNSIGNED NOT NULL,
    product_id   INT UNSIGNED    NOT NULL,
    quantity     INT             NOT NULL,
    unit_price   DECIMAL(10,2)   NOT NULL,
    line_total   DECIMAL(14,2)   GENERATED ALWAYS AS (quantity * unit_price) STORED,
    CONSTRAINT pk_order_items         PRIMARY KEY (item_id),
    CONSTRAINT uq_order_items_line    UNIQUE (order_id, product_id),
    CONSTRAINT fk_items_order         FOREIGN KEY (order_id)
        REFERENCES orders (order_id) ON DELETE CASCADE,
    CONSTRAINT fk_items_product       FOREIGN KEY (product_id)
        REFERENCES products (product_id),
    CONSTRAINT ck_items_qty           CHECK (quantity > 0),
    CONSTRAINT ck_items_price         CHECK (unit_price >= 0),
    INDEX idx_items_product (product_id)
) ENGINE=InnoDB;

/* Raw landing table: everything is text so bad data can arrive */
CREATE TABLE stg_orders (
    stg_id         BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    customer_id    VARCHAR(50)  NULL,
    order_date     VARCHAR(50)  NULL,
    status         VARCHAR(50)  NULL,
    total_amount   VARCHAR(50)  NULL,
    processed_flag CHAR(1)      NOT NULL DEFAULT 'N',
    CONSTRAINT pk_stg_orders PRIMARY KEY (stg_id),
    CONSTRAINT ck_stg_flag   CHECK (processed_flag IN ('N','Y','E')),
    INDEX idx_stg_flag (processed_flag, stg_id)
) ENGINE=InnoDB;

/* ---------------------------------------------------------------------
   2. DBMS_ERRLOG.CREATE_ERROR_LOG EQUIVALENT
      Builds <log table> with fixed error columns + one VARCHAR(4000)
      shadow column per source column (same idea as Oracle's ERR$_ table)
   --------------------------------------------------------------------- */
DELIMITER $$

CREATE PROCEDURE sp_create_error_log (
    IN p_table_name VARCHAR(64),
    IN p_log_table  VARCHAR(64)      -- pass NULL for default 'err_<table>'
)
BEGIN
    DECLARE v_exists INT DEFAULT 0;
    DECLARE v_log    VARCHAR(64);
    DECLARE v_cols   LONGTEXT;

    SELECT COUNT(*) INTO v_exists
      FROM information_schema.tables
     WHERE table_schema = DATABASE()
       AND table_name   = p_table_name
       AND table_type   = 'BASE TABLE';

    IF v_exists = 0 THEN
        SIGNAL SQLSTATE '45000'
           SET MESSAGE_TEXT = 'sp_create_error_log: source table not found in current schema';
    END IF;

    SET v_log = IFNULL(p_log_table, CONCAT('err_', LEFT(p_table_name, 59)));

    SET SESSION group_concat_max_len = 1000000;

    SELECT GROUP_CONCAT(CONCAT('`', column_name, '` TEXT NULL')
                        ORDER BY ordinal_position SEPARATOR ', ')
      INTO v_cols
      FROM information_schema.columns
     WHERE table_schema = DATABASE()
       AND table_name   = p_table_name;

    SET @v_ddl = CONCAT(
        'CREATE TABLE IF NOT EXISTS `', v_log, '` (',
        ' err_log_id   BIGINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,',
        ' err_code     INT            NULL,',
        ' err_sqlstate CHAR(5)        NULL,',
        ' err_message  VARCHAR(2000)  NULL,',
        ' err_operation CHAR(1)       NULL,',
        ' err_tag      VARCHAR(100)   NULL,',
        ' err_ts       TIMESTAMP(6)   NOT NULL DEFAULT CURRENT_TIMESTAMP(6),',
        v_cols,
        ', INDEX `idx_', LEFT(v_log, 50), '_tag` (err_tag, err_ts)',
        ') ENGINE=InnoDB');

    PREPARE stmt FROM @v_ddl;
    EXECUTE stmt;
    DEALLOCATE PREPARE stmt;
END$$

/* ---------------------------------------------------------------------
   3. BATCH LOAD WITH ERROR LOGGING  (LOG ERRORS ... REJECT LIMIT n)
   --------------------------------------------------------------------- */
CREATE PROCEDURE sp_load_orders_from_staging (
    IN  p_tag          VARCHAR(100),
    IN  p_reject_limit INT,              -- NULL = unlimited
    OUT o_loaded       INT,
    OUT o_rejected     INT
)
BEGIN
    DECLARE v_done    TINYINT DEFAULT 0;
    DECLARE v_failed  TINYINT DEFAULT 0;
    DECLARE v_stg_id  BIGINT UNSIGNED;
    DECLARE v_cust    VARCHAR(50);
    DECLARE v_date    VARCHAR(50);
    DECLARE v_status  VARCHAR(50);
    DECLARE v_amt     VARCHAR(50);
    DECLARE v_errno   INT DEFAULT 0;
    DECLARE v_state   CHAR(5) DEFAULT '00000';
    DECLARE v_msg     TEXT;

    DECLARE cur_stg CURSOR FOR
        SELECT stg_id, customer_id, order_date, status, total_amount
          FROM stg_orders
         WHERE processed_flag = 'N'
         ORDER BY stg_id;

    DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_done = 1;

    DECLARE CONTINUE HANDLER FOR SQLEXCEPTION
    BEGIN
        GET DIAGNOSTICS CONDITION 1
            v_errno = MYSQL_ERRNO,
            v_state = RETURNED_SQLSTATE,
            v_msg   = MESSAGE_TEXT;
        SET v_failed = 1;
    END;

    SET o_loaded = 0;
    SET o_rejected = 0;

    START TRANSACTION;
    OPEN cur_stg;

    read_loop: LOOP
        FETCH cur_stg INTO v_stg_id, v_cust, v_date, v_status, v_amt;
        IF v_done = 1 THEN
            LEAVE read_loop;
        END IF;

        SET v_failed = 0;

        INSERT INTO orders (customer_id, order_date, status, total_amount)
        VALUES (v_cust, v_date, v_status, v_amt);

        IF v_failed = 0 THEN
            SET o_loaded = o_loaded + 1;
            UPDATE stg_orders SET processed_flag = 'Y' WHERE stg_id = v_stg_id;
        ELSE
            SET o_rejected = o_rejected + 1;

            INSERT INTO err_orders
                (err_code, err_sqlstate, err_message, err_operation, err_tag,
                 order_id, customer_id, order_date, status, total_amount,
                 created_at, updated_at)
            VALUES
                (v_errno, v_state, LEFT(v_msg, 2000), 'I', p_tag,
                 NULL, v_cust, v_date, v_status, v_amt,
                 NULL, NULL);

            UPDATE stg_orders SET processed_flag = 'E' WHERE stg_id = v_stg_id;

            IF p_reject_limit IS NOT NULL AND o_rejected > p_reject_limit THEN
                LEAVE read_loop;      -- reject limit reached: stop, keep the rest 'N'
            END IF;
        END IF;
    END LOOP read_loop;

    CLOSE cur_stg;
    COMMIT;
END$$

DELIMITER ;

/* Generate the error log tables */
CALL sp_create_error_log('orders',      'err_orders');
CALL sp_create_error_log('order_items', NULL);          -- default name: err_order_items

/* ---------------------------------------------------------------------
   4. REPORTING VIEW
   --------------------------------------------------------------------- */
CREATE OR REPLACE VIEW v_error_summary AS
SELECT err_tag, err_code, err_sqlstate, COUNT(*) AS error_count,
       MIN(err_ts) AS first_seen, MAX(err_ts) AS last_seen
  FROM err_orders
 GROUP BY err_tag, err_code, err_sqlstate;

/* ---------------------------------------------------------------------
   5. TEST DATA + DEMO RUN
   --------------------------------------------------------------------- */
INSERT INTO customers (email, full_name, status) VALUES
    ('asha@example.com',  'Asha Raman',  'ACTIVE'),
    ('ravi@example.com',  'Ravi Kumar',  'ACTIVE'),
    ('meena@example.com', 'Meena Iyer',  'SUSPENDED');

INSERT INTO products (sku, product_name, list_price) VALUES
    ('SKU-001', 'Keyboard', 1499.00),
    ('SKU-002', 'Monitor',  10999.00),
    ('SKU-003', 'Mouse',    599.00);

INSERT INTO stg_orders (customer_id, order_date, status, total_amount) VALUES
    ('1',   '2026-11-01 10:00:00', 'NEW',        '1499.00'),   -- valid
    ('2',   '2026-11-02 11:30:00', 'PROCESSING', '10999.00'),  -- valid
    ('1',   '2026-11-03 09:15:00', 'LOST',       '500.00'),    -- bad status  (CHECK)
    ('2',   '2026-11-04 14:00:00', 'NEW',        '-25.00'),    -- negative    (CHECK)
    ('999', '2026-11-05 16:45:00', 'NEW',        '100.00'),    -- no customer (FK)
    ('abc', '2026-11-06 08:00:00', 'NEW',        '100.00'),    -- bad integer
    ('3',   '2026-13-45 08:00:00', 'NEW',        '100.00'),    -- bad date
    ('3',   '2026-11-07 12:00:00', 'SHIPPED',    '599.00');    -- valid

CALL sp_load_orders_from_staging('BATCH_2026_12_02', NULL, @loaded, @rejected);

SELECT @loaded AS rows_loaded, @rejected AS rows_rejected;

/* Add line items (exercises FK, UNIQUE, CHECK and the generated column) */
INSERT INTO order_items (order_id, product_id, quantity, unit_price)
SELECT o.order_id, 1, 1, 1499.00 FROM orders o WHERE o.status = 'NEW' LIMIT 1;

/* ---------------------------------------------------------------------
   6. VERIFICATION QUERIES
   --------------------------------------------------------------------- */
SELECT * FROM orders ORDER BY order_id;
SELECT stg_id, status, processed_flag FROM stg_orders ORDER BY stg_id;
SELECT err_log_id, err_code, err_sqlstate, LEFT(err_message, 80) AS err_message,
       customer_id, order_date, status, total_amount
  FROM err_orders ORDER BY err_log_id;
SELECT * FROM v_error_summary;

/* Composite status index is used for batch filtering */
EXPLAIN SELECT order_id FROM orders
 WHERE status = 'NEW' AND order_date >= '2026-11-01';

SELECT table_name, index_name,
       GROUP_CONCAT(column_name ORDER BY seq_in_index) AS index_columns
  FROM information_schema.statistics
 WHERE table_schema = 'enterprise_dml' AND table_name IN ('orders','stg_orders')
 GROUP BY table_name, index_name;

SELECT table_name, constraint_name, constraint_type
  FROM information_schema.table_constraints
 WHERE table_schema = 'enterprise_dml'
 ORDER BY table_name, constraint_type;

DESCRIBE err_orders;
