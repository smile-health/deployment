-- Dijalankan oleh Job clickhouse-init sebagai ch_admin. Idempotent.
CREATE DATABASE IF NOT EXISTS olap_smile_health ON CLUSTER smile_health;
CREATE DATABASE IF NOT EXISTS olap_smile_health_slave ON CLUSTER smile_health;
