-- Drug Supply Risk Intelligence: star schema for PostgreSQL
-- Safe to run more than once (IF NOT EXISTS everywhere).
-- Run: psql -U postgres -d drug_risk -f sql/schema.sql

CREATE SCHEMA IF NOT EXISTS dw;
SET search_path TO dw;

-- ---------------------------------------------------------------
-- Dimensions
-- ---------------------------------------------------------------

CREATE TABLE IF NOT EXISTS dim_date (
    date_key     INTEGER PRIMARY KEY,           -- YYYYMMDD
    full_date    DATE    NOT NULL UNIQUE,
    year_num     SMALLINT NOT NULL,
    quarter_num  SMALLINT NOT NULL,
    month_num    SMALLINT NOT NULL,
    month_name   TEXT     NOT NULL,
    day_num      SMALLINT NOT NULL,
    iso_week     SMALLINT NOT NULL,
    weekday_num  SMALLINT NOT NULL,             -- 1 = Monday ... 7 = Sunday
    is_weekend   BOOLEAN  NOT NULL
);

-- Built with plain DATE arithmetic (not timestamps) so the result does not
-- depend on the session time zone (daylight saving used to drop the last day).
INSERT INTO dim_date
SELECT to_char(d, 'YYYYMMDD')::INT,
       d,
       EXTRACT(YEAR FROM d),
       EXTRACT(QUARTER FROM d),
       EXTRACT(MONTH FROM d),
       trim(to_char(d, 'Month')),
       EXTRACT(DAY FROM d),
       EXTRACT(WEEK FROM d),
       EXTRACT(ISODOW FROM d),
       EXTRACT(ISODOW FROM d) IN (6, 7)
FROM (SELECT DATE '2010-01-01' + n AS d
      FROM generate_series(0, DATE '2030-12-31' - DATE '2010-01-01') AS n) AS days
ON CONFLICT (date_key) DO NOTHING;

-- One row per real-world company (recalling firm or shortage company).
CREATE TABLE IF NOT EXISTS dim_company (
    company_key          INTEGER GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    company_name_norm    TEXT NOT NULL UNIQUE,  -- lower-case, no Inc/LLC/punctuation
    company_name_display TEXT NOT NULL
);

-- Every raw spelling we saw -> the company it maps to (audit trail for cleaning).
CREATE TABLE IF NOT EXISTS company_alias (
    alias_raw   TEXT PRIMARY KEY,
    company_key INTEGER NOT NULL REFERENCES dim_company (company_key)
);

-- One row per drug (normalized generic name).
CREATE TABLE IF NOT EXISTS dim_drug (
    drug_key             INTEGER GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    generic_name_norm    TEXT NOT NULL UNIQUE,
    generic_name_display TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS dim_therapeutic_category (
    category_key  INTEGER GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    category_name TEXT NOT NULL UNIQUE
);

-- ---------------------------------------------------------------
-- Facts
-- ---------------------------------------------------------------

-- Grain: one row per shortage record per daily snapshot.
-- package_ndc is NOT unique inside a snapshot (duplicates seen in the data),
-- so we use a surrogate key and keep dedup rules in the cleaning code.
CREATE TABLE IF NOT EXISTS fact_shortages_snapshots (
    shortage_id              BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    snapshot_date_key        INTEGER NOT NULL REFERENCES dim_date (date_key),
    package_ndc              TEXT,
    drug_key                 INTEGER REFERENCES dim_drug (drug_key),
    company_key              INTEGER REFERENCES dim_company (company_key),
    status                   TEXT,              -- Current / To Be Discontinued / Resolved ...
    availability_raw         TEXT,              -- free text as published
    availability_class       TEXT CHECK (availability_class IN
                                 ('Available', 'Limited', 'Unavailable', 'Unknown')),
    shortage_reason          TEXT,              -- ~71% missing at the source
    dosage_form              TEXT,
    presentation             TEXT,
    initial_posting_date_key INTEGER REFERENCES dim_date (date_key),
    update_date_key          INTEGER REFERENCES dim_date (date_key),
    discontinued_date_key    INTEGER REFERENCES dim_date (date_key),
    record_hash              TEXT,              -- hash of the raw record: detects changes between snapshots
    loaded_at                TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS ix_shortages_snapshot_ndc
    ON fact_shortages_snapshots (snapshot_date_key, package_ndc);
CREATE INDEX IF NOT EXISTS ix_shortages_drug    ON fact_shortages_snapshots (drug_key);
CREATE INDEX IF NOT EXISTS ix_shortages_company ON fact_shortages_snapshots (company_key);

-- A shortage record can have several therapeutic categories (a list in the JSON).
CREATE TABLE IF NOT EXISTS bridge_shortage_category (
    shortage_id  BIGINT  NOT NULL REFERENCES fact_shortages_snapshots (shortage_id) ON DELETE CASCADE,
    category_key INTEGER NOT NULL REFERENCES dim_therapeutic_category (category_key),
    PRIMARY KEY (shortage_id, category_key)
);

-- Grain: one row per recall (recall_number is unique; event_id groups products of one event).
CREATE TABLE IF NOT EXISTS fact_recalls (
    recall_number                 TEXT PRIMARY KEY,
    event_id                      TEXT,
    company_key                   INTEGER REFERENCES dim_company (company_key),
    drug_key                      INTEGER REFERENCES dim_drug (drug_key),   -- NULL when we cannot tell
    classification                TEXT,          -- Class I (most serious) / II / III
    status                        TEXT,
    voluntary_mandated            TEXT,
    reason_for_recall             TEXT,          -- raw text
    reason_group                  TEXT,          -- cleaned category (sterility, CGMP, labeling...)
    product_description           TEXT,
    product_quantity              TEXT,
    distribution_pattern          TEXT,
    recall_initiation_date_key    INTEGER REFERENCES dim_date (date_key),
    center_classification_date_key INTEGER REFERENCES dim_date (date_key),
    report_date_key               INTEGER REFERENCES dim_date (date_key),
    termination_date_key          INTEGER REFERENCES dim_date (date_key),  -- NULL = still ongoing
    openfda_generic_name          TEXT,          -- only ~18% of recalls have it
    extracted_ndcs                TEXT[],        -- product NDCs parsed from product_description
    loaded_at                     TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS ix_recalls_company ON fact_recalls (company_key);
CREATE INDEX IF NOT EXISTS ix_recalls_drug    ON fact_recalls (drug_key);
CREATE INDEX IF NOT EXISTS ix_recalls_report  ON fact_recalls (report_date_key);

-- ---------------------------------------------------------------
-- Link: shortage package <-> recall, with how sure we are
-- ---------------------------------------------------------------
-- Only drug-level evidence is stored here (NDC or drug name).
-- Company-only matches are NOT stored: one company can have hundreds of recalls,
-- which would explode this table. Use company_key joins in views instead.
CREATE TABLE IF NOT EXISTS link_shortage_recall (
    package_ndc     TEXT NOT NULL,   -- refers to fact_shortages_snapshots.package_ndc (not unique there, so no FK)
    recall_number   TEXT NOT NULL REFERENCES fact_recalls (recall_number),
    link_type       TEXT NOT NULL CHECK (link_type IN ('ndc', 'drug_name')),
    link_confidence SMALLINT NOT NULL CHECK (link_confidence IN (2, 3)),  -- 3 = NDC match, 2 = drug name match
    PRIMARY KEY (package_ndc, recall_number, link_type)
);

-- ---------------------------------------------------------------
-- Loading log (makes loads re-runnable) + convenience views
-- ---------------------------------------------------------------
CREATE TABLE IF NOT EXISTS snapshot_load_log (
    snapshot_date DATE PRIMARY KEY,
    source_file   TEXT NOT NULL,
    row_count     INTEGER NOT NULL,
    loaded_at     TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE OR REPLACE VIEW v_latest_shortages AS
SELECT f.*
FROM fact_shortages_snapshots f
WHERE f.snapshot_date_key = (SELECT MAX(snapshot_date_key) FROM fact_shortages_snapshots);

-- Recalls per company: the coarse (company-level) signal for the risk score.
CREATE OR REPLACE VIEW v_company_recall_summary AS
SELECT c.company_key,
       c.company_name_display,
       COUNT(*)                                          AS recalls_total,
       COUNT(*) FILTER (WHERE r.classification = 'Class I') AS recalls_class_i,
       MAX(d.full_date)                                  AS last_recall_report_date
FROM fact_recalls r
JOIN dim_company c ON c.company_key = r.company_key
LEFT JOIN dim_date d ON d.date_key = r.report_date_key
GROUP BY c.company_key, c.company_name_display;
