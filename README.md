# Enterprise Schema & DML Error Foundation (MySQL 8.0)

A MySQL Workbench project that builds a normalized transactional schema, composite status indexes for batch filtering, and an automated DML error-logging table generator. It reproduces the idea of Oracle's `DBMS_ERRLOG` using native MySQL stored procedures.

> **Why not PL/SQL?** PL/SQL and `DBMS_ERRLOG` are Oracle-only. MySQL Workbench connects to MySQL, so this project uses MySQL stored procedures and dynamic SQL instead.

| Oracle concept | MySQL implementation |
|---|---|
| PL/SQL procedure | Stored procedure |
| `DBMS_ERRLOG.CREATE_ERROR_LOG` | `sp_create_error_log` |
| `LOG ERRORS INTO … REJECT LIMIT n` | `sp_load_orders_from_staging` (cursor + `SQLEXCEPTION` handler + `GET DIAGNOSTICS`) |

## Requirements

- MySQL Server **8.0.16 or later** (earlier versions parse but ignore `CHECK` constraints)
- MySQL Workbench (any recent version)
- A user with privileges to `CREATE DATABASE`, `CREATE PROCEDURE` and `CREATE VIEW`

## How to run

1. Open MySQL Workbench and connect to your server.
2. Choose **File → Open SQL Script** and select `enterprise_dml_error_foundation.sql`.
3. Run the whole script with **Ctrl+Shift+Enter** (the lightning icon without the cursor).
4. Review the result tabs in the Result Grid.

The script begins with `DROP DATABASE IF EXISTS enterprise_dml`, so it can be re-run safely. It will delete any existing database of that name.

## Schema

```
customers 1───< orders 1───< order_items >───1 products
                   ^
stg_orders ──(sp_load_orders_from_staging)──> orders
                                    └──(rejects)──> err_orders
```

| Table | Purpose | Key integrity rules |
|---|---|---|
| `customers` | Customer master | `UNIQUE(email)`, status `CHECK` (`ACTIVE`, `SUSPENDED`, `CLOSED`), email format `CHECK` |
| `products` | Product master | `UNIQUE(sku)`, `list_price >= 0`, `is_active IN (0,1)` |
| `orders` | Order header | FK to `customers`, status `CHECK`, `total_amount >= 0` |
| `order_items` | Order lines | FKs to `orders` (`ON DELETE CASCADE`) and `products`, `UNIQUE(order_id, product_id)`, `quantity > 0`, stored generated `line_total` |
| `stg_orders` | Raw text landing table | `processed_flag` is `N` (new), `Y` (loaded) or `E` (error) |
| `err_orders`, `err_order_items` | Generated error logs | Created by `sp_create_error_log` |

### Composite indexes

| Index | Columns | Use |
|---|---|---|
| `idx_orders_status_date` | `(status, order_date)` | Batch filters such as "all `NEW` orders since a date" |
| `idx_orders_cust_status` | `(customer_id, status, order_date)` | Per-customer status lookups |
| `idx_stg_flag` | `(processed_flag, stg_id)` | Picking up unprocessed staging rows |

## Stored procedures

### `sp_create_error_log(p_table_name, p_log_table)`

Generates an error-log table for any table in the current schema.

- Pass `NULL` as `p_log_table` to get the default name `err_<table>`.
- The log table has fixed columns: `err_log_id`, `err_code`, `err_sqlstate`, `err_message`, `err_operation`, `err_tag`, `err_ts`.
- It adds one nullable `TEXT` column per source column, so rejected rows keep their original (even invalid) values.
- It raises `SQLSTATE 45000` if the source table does not exist.

```sql
CALL sp_create_error_log('orders', 'err_orders');
CALL sp_create_error_log('order_items', NULL);   -- creates err_order_items
```

### `sp_load_orders_from_staging(p_tag, p_reject_limit, OUT o_loaded, OUT o_rejected)`

Loads `stg_orders` rows with `processed_flag = 'N'` into `orders` one row at a time.

- A failed insert does not stop the batch. The error code, SQLSTATE, message and original values are written to `err_orders`, and the staging row is marked `E`.
- `p_tag` labels the batch in the log (for example `BATCH_2026_12_02`).
- `p_reject_limit` is the maximum number of rejects allowed. `NULL` means unlimited. Once the limit is exceeded the load stops and the remaining rows stay `N`.
- Everything runs in one transaction that is committed at the end.

```sql
CALL sp_load_orders_from_staging('BATCH_2026_12_02', NULL, @loaded, @rejected);
SELECT @loaded, @rejected;
```

## Demo data and expected result

The script loads 8 staging rows:

| Row | Problem | Expected error |
|---|---|---|
| 1, 2, 8 | None | Loaded |
| 3 | Status `LOST` | 3819 (`ck_orders_status`) |
| 4 | Total `-25.00` | 3819 (`ck_orders_total`) |
| 5 | Customer `999` does not exist | 1452 (foreign key) |
| 6 | Customer `abc` | 1366 (incorrect integer) |
| 7 | Date `2026-13-45` | 1292 (incorrect datetime) |

Expected output: **3 rows loaded, 5 rows rejected**.

## Useful queries

```sql
-- Errors grouped by batch and code
SELECT * FROM v_error_summary;

-- Rejected rows with their original values
SELECT err_code, err_message, customer_id, order_date, status, total_amount
  FROM err_orders
 WHERE err_tag = 'BATCH_2026_12_02';

-- Re-queue a fixed staging row
UPDATE stg_orders SET status = 'NEW', processed_flag = 'N' WHERE stg_id = 3;
```

## Notes

- The script sets a strict `sql_mode` for its session so that bad values raise errors instead of silent warnings. Without strict mode, the invalid integer and date rows would be coerced rather than rejected.
- The error log uses `TEXT` shadow columns. `VARCHAR(4000)` in `utf8mb4` exceeds MySQL's 65,535-byte row limit on tables with more than a few columns.
- `CHECK` constraints are not placed on foreign key columns that use referential actions, because MySQL does not allow that combination.
- To extend the project, call `sp_create_error_log` for another table and write a loader procedure modelled on `sp_load_orders_from_staging`.

## Files

| File | Description |
|---|---|
| `enterprise_dml_error_foundation.sql` | Full script: schema, procedures, demo data, verification queries |
| `README.md` | This document |
