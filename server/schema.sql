CREATE DATABASE IF NOT EXISTS wisata_tiket_app
  CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;

CREATE TABLE IF NOT EXISTS wisata_tiket_app.app_records (
  record_type VARCHAR(24) NOT NULL,
  record_key VARCHAR(191) NOT NULL,
  position INT UNSIGNED NOT NULL DEFAULT 0,
  payload LONGTEXT NOT NULL,
  PRIMARY KEY (record_type, record_key),
  KEY idx_record_order (record_type, position)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

CREATE TABLE IF NOT EXISTS wisata_tiket_app.app_payment_proofs (
  ticket_number VARCHAR(191) NOT NULL,
  image LONGTEXT NOT NULL,
  captured_at VARCHAR(40) NOT NULL DEFAULT '',
  captured_by VARCHAR(80) NOT NULL DEFAULT '',
  PRIMARY KEY (ticket_number)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

-- Provision a separate application account with only the privileges needed
-- by server/main.dart. Set a unique password and keep it outside source control.
-- GRANT SELECT, INSERT, UPDATE, DELETE ON wisata_tiket_app.* TO 'wisata_app'@'127.0.0.1';
