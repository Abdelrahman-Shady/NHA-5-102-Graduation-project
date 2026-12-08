/* ============================================================================
   STEAM GAMING INSIGHTS - MEDALLION ARCHITECTURE (MSSQL )
   Layers: bronze (in the python script) -> silver -> gold
   ============================================================================ */

-- 0. CREATE DATABASE
   IF DB_ID(N'STEAM GAMING') IS NULL
BEGIN
    CREATE DATABASE [STEAM GAMING];
END
GO

USE [STEAM GAMING];
GO

-- 1. CREATE SCHEMAS
IF NOT EXISTS (SELECT 1 FROM sys.schemas WHERE name = 'bronze') EXEC('CREATE SCHEMA bronze');
IF NOT EXISTS (SELECT 1 FROM sys.schemas WHERE name = 'silver') EXEC('CREATE SCHEMA silver');
IF NOT EXISTS (SELECT 1 FROM sys.schemas WHERE name = 'gold')   EXEC('CREATE SCHEMA gold');
GO

/* ============================================================================
   2. SILVER REFERENCE TABLE: FX RATES TO USD
   Populate with your target FX rates (1 unit of currency = usd_per_unit USD)
   and subunit divisor (default 100 for cents).
   ============================================================================ */
IF OBJECT_ID('silver.fx_rates_to_usd', 'U') IS NOT NULL
    DROP TABLE silver.fx_rates_to_usd;
GO

CREATE TABLE silver.fx_rates_to_usd (
    currency_code   NVARCHAR(10)  NOT NULL PRIMARY KEY,
    usd_per_unit    DECIMAL(18,8) NOT NULL,
    subunit_divisor DECIMAL(18,4) NOT NULL DEFAULT 100.0
);
GO
TRUNCATE TABLE silver.fx_rates_to_usd;

INSERT INTO silver.fx_rates_to_usd (currency_code, usd_per_unit, subunit_divisor)
VALUES
    -- Major Western & Oceania
    (N'USD', 1.00000000, 100.0),
    (N'EUR', 1.08000000, 100.0),
    (N'GBP', 1.27000000, 100.0),
    (N'CAD', 0.72000000, 100.0),
    (N'AUD', 0.65000000, 100.0),
    (N'NZD', 0.59000000, 100.0),
    (N'CHF', 1.13000000, 100.0),
    -- European Non-Euro & CIS
    (N'PLN', 0.25000000, 100.0),
    (N'SEK', 0.09500000, 100.0),
    (N'NOK', 0.09200000, 100.0),
    (N'DKK', 0.14500000, 100.0),
    (N'RUB', 0.01100000, 100.0),
    (N'UAH', 0.02400000, 100.0),
    (N'KZT', 0.00200000, 100.0),
    (N'TRY', 0.02900000, 100.0),
    -- East & Southeast Asia
    (N'JPY', 0.00650000, 100.0),
    (N'CNY', 0.13800000, 100.0),
    (N'KRW', 0.00072000, 100.0),
    (N'TWD', 0.03100000, 100.0),
    (N'HKD', 0.12800000, 100.0),
    (N'SGD', 0.74500000, 100.0),
    (N'MYR', 0.22500000, 100.0),
    (N'THB', 0.02900000, 100.0),
    (N'PHP', 0.01720000, 100.0),
    (N'IDR', 0.00006200, 100.0),
    (N'VND', 0.00004000, 100.0),
    (N'INR', 0.01180000, 100.0),
    -- Latin America & MENA / Africa
    (N'BRL', 0.17500000, 100.0),
    (N'MXN', 0.05000000, 100.0),
    (N'CLP', 0.00105000, 100.0),
    (N'COP', 0.00023000, 100.0),
    (N'PEN', 0.26600000, 100.0),
    (N'UYU', 0.02400000, 100.0),
    (N'CRC', 0.00195000, 100.0),
    (N'ARS', 0.00100000, 100.0),
    (N'SAR', 0.26660000, 100.0),
    (N'AED', 0.27230000, 100.0),
    (N'QAR', 0.27470000, 100.0),
    (N'KWD', 3.25000000, 100.0),
    (N'ILS', 0.27000000, 100.0),
    (N'ZAR', 0.05500000, 100.0);
GO
-- Add the remaining currencies from bronze.applications.mat_currency as needed.
GO

/* ============================================================================
   3. SILVER LAYER: CLEANED LOOKUP DIMENSIONS
   Fixes: Missing entity names -> 'Unknown' (Defect 8)
   ============================================================================ */
CREATE OR ALTER VIEW silver.dim_genres AS
SELECT
    TRY_CAST(id AS INT) AS genre_id,
    COALESCE(NULLIF(LTRIM(RTRIM(name)), N''), N'Unknown') AS genre_name
FROM bronze.genres
WHERE TRY_CAST(id AS INT) IS NOT NULL;
GO

CREATE OR ALTER VIEW silver.dim_categories AS
SELECT
    TRY_CAST(id AS INT) AS category_id,
    COALESCE(NULLIF(LTRIM(RTRIM(name)), N''), N'Unknown') AS category_name
FROM bronze.categories
WHERE TRY_CAST(id AS INT) IS NOT NULL;
GO

CREATE OR ALTER VIEW silver.dim_developers AS
SELECT
    TRY_CAST(id AS INT) AS developer_id,
    COALESCE(NULLIF(LTRIM(RTRIM(name)), N''), N'Unknown') AS developer_name
FROM bronze.developers
WHERE TRY_CAST(id AS INT) IS NOT NULL;
GO

CREATE OR ALTER VIEW silver.dim_publishers AS
SELECT
    TRY_CAST(id AS INT) AS publisher_id,
    COALESCE(NULLIF(LTRIM(RTRIM(name)), N''), N'Unknown') AS publisher_name
FROM bronze.publishers
WHERE TRY_CAST(id AS INT) IS NOT NULL;
GO

/* ============================================================================
   4. SILVER LAYER: APPLICATIONS
   Fixes:
   - Multi-currency & cents -> USD + is_free = 0.00 (Defect 2)
   - release_date string ("Coming Soon", "TBD", etc.) -> DATE, year, flag (Defect 3)
   - required_age string ("18+") -> INT (Defect 5)
   - Missing application name -> 'Unknown' (Defect 8)
   - Sparse metrics kept NULL with indicator flags; exclude mat_pc_* (Defect 10)
   ============================================================================ */
CREATE OR ALTER VIEW silver.applications AS
WITH parsed_base AS (
    SELECT
        TRY_CAST(a.appid AS INT) AS appid,
        COALESCE(NULLIF(LTRIM(RTRIM(a.name)), N''), N'Unknown') AS name,
        NULLIF(LTRIM(RTRIM(a.type)), N'') AS type,

        -- Normalize boolean free flag
        CASE
            WHEN LOWER(LTRIM(RTRIM(CAST(a.is_free AS NVARCHAR(20))))) IN (N'1', N'true', N'yes') THEN CAST(1 AS BIT)
            WHEN LOWER(LTRIM(RTRIM(CAST(a.is_free AS NVARCHAR(20))))) IN (N'0', N'false', N'no') THEN CAST(0 AS BIT)
            ELSE CAST(0 AS BIT)
        END AS is_free,

        -- Raw prices & currency
        UPPER(LTRIM(RTRIM(CAST(a.mat_currency AS NVARCHAR(10))))) AS currency_code,
        TRY_CAST(a.mat_initial_price AS DECIMAL(18,2)) AS raw_initial_price,
        TRY_CAST(a.mat_final_price   AS DECIMAL(18,2)) AS raw_final_price,
        fx.usd_per_unit,
        COALESCE(fx.subunit_divisor, 100.0) AS subunit_divisor,

        -- Release date parsing (handles standard dates, text like "Coming Soon"/"TBD", and blanks)
        LTRIM(RTRIM(CAST(a.release_date AS NVARCHAR(100)))) AS raw_release_date_str,
        COALESCE(
            TRY_CONVERT(DATE, NULLIF(LTRIM(RTRIM(CAST(a.release_date AS NVARCHAR(100)))), N''), 103),
            TRY_CONVERT(DATE, NULLIF(LTRIM(RTRIM(CAST(a.release_date AS NVARCHAR(100)))), N''), 101),
            TRY_CAST(NULLIF(LTRIM(RTRIM(CAST(a.release_date AS NVARCHAR(100)))), N'') AS DATE)
        ) AS parsed_release_date,

        -- Strip non-numeric characters from required_age (e.g., '18+' -> '18')
        TRY_CAST(
            NULLIF(
                (
                    SELECT STRING_AGG(SUBSTRING(s, v.number, 1), N'')
                    FROM (SELECT CAST(a.required_age AS NVARCHAR(50)) AS s) src
                    JOIN master..spt_values v
                        ON v.type = 'P'
                       AND v.number BETWEEN 1 AND LEN(src.s)
                    WHERE SUBSTRING(src.s, v.number, 1) LIKE N'[0-9]'
                ),
                N''
            ) AS INT
        ) AS required_age_clean,

        -- Sparse fields kept NULL (do not impute with mean)
        TRY_CAST(a.metacritic_score AS INT) AS metacritic_score,
        TRY_CAST(a.recommendations_total AS BIGINT) AS recommendations_total,
        TRY_CAST(a.mat_achievement_count AS INT) AS achievement_count,

        -- Platform support booleans
        CASE WHEN LOWER(LTRIM(RTRIM(CAST(a.mat_supports_windows AS NVARCHAR(20))))) IN (N'1', N'true', N'yes') THEN CAST(1 AS BIT) ELSE CAST(0 AS BIT) END AS mat_supports_windows,
        CASE WHEN LOWER(LTRIM(RTRIM(CAST(a.mat_supports_mac     AS NVARCHAR(20))))) IN (N'1', N'true', N'yes') THEN CAST(1 AS BIT) ELSE CAST(0 AS BIT) END AS mat_supports_mac,
        CASE WHEN LOWER(LTRIM(RTRIM(CAST(a.mat_supports_linux   AS NVARCHAR(20))))) IN (N'1', N'true', N'yes') THEN CAST(1 AS BIT) ELSE CAST(0 AS BIT) END AS mat_supports_linux
    FROM bronze.applications a
    LEFT JOIN silver.fx_rates_to_usd fx
        ON UPPER(LTRIM(RTRIM(CAST(a.mat_currency AS NVARCHAR(10))))) = fx.currency_code
    WHERE TRY_CAST(a.appid AS INT) IS NOT NULL
),
priced AS (
    SELECT
        *,
        CASE
            WHEN is_free = 1 THEN CAST(0.00 AS DECIMAL(12,2))
            WHEN raw_initial_price IS NULL OR usd_per_unit IS NULL THEN NULL
            ELSE CAST((raw_initial_price / subunit_divisor) * usd_per_unit AS DECIMAL(12,2))
        END AS initial_price_usd,

        CASE
            WHEN is_free = 1 THEN CAST(0.00 AS DECIMAL(12,2))
            WHEN raw_final_price IS NULL OR usd_per_unit IS NULL THEN NULL
            ELSE CAST((raw_final_price / subunit_divisor) * usd_per_unit AS DECIMAL(12,2))
        END AS final_price_usd,

        YEAR(parsed_release_date) AS release_year,

        CASE
            WHEN parsed_release_date IS NULL THEN CAST(1 AS BIT)
            WHEN parsed_release_date > CAST(GETDATE() AS DATE) THEN CAST(1 AS BIT)
            WHEN LOWER(raw_release_date_str) LIKE N'%coming soon%'
              OR LOWER(raw_release_date_str) LIKE N'%tbd%'
              OR LOWER(raw_release_date_str) LIKE N'%tba%'
              OR LOWER(raw_release_date_str) LIKE N'%unreleased%' THEN CAST(1 AS BIT)
            ELSE CAST(0 AS BIT)
        END AS is_unreleased
    FROM parsed_base
)
SELECT
    appid,
    name,
    type,
    is_free,
    currency_code,
    initial_price_usd,
    final_price_usd,
    CASE
        WHEN is_free = 1 OR initial_price_usd IS NULL OR initial_price_usd <= 0 OR final_price_usd IS NULL THEN CAST(0.00 AS DECIMAL(5,2))
        ELSE CAST(((initial_price_usd - final_price_usd) / initial_price_usd) * 100.0 AS DECIMAL(5,2))
    END AS discount_percent,
    parsed_release_date AS release_date,
    release_year,
    is_unreleased,
    required_age_clean AS required_age,
    metacritic_score,
    CASE WHEN metacritic_score IS NOT NULL THEN CAST(1 AS BIT) ELSE CAST(0 AS BIT) END AS has_metacritic,
    recommendations_total,
    achievement_count,
    CASE WHEN achievement_count IS NOT NULL THEN CAST(1 AS BIT) ELSE CAST(0 AS BIT) END AS has_achievements,
    mat_supports_windows,
    mat_supports_mac,
    mat_supports_linux
FROM priced;
GO

/* ============================================================================
   5. SILVER LAYER: REVIEWS
   Fixes:
   - votes_funny 32-bit overflow (>= 4,000,000,000 -> NULL/0) (Defect 1)
   - Unix timestamps -> DATETIME2 + replace 0 (1970-01-01) with NULL (Defect 4)
   - 3 corrupted rows breaking integer types -> filtered/cast safely (Defect 6)
   - Playtime minutes -> hours + is_playtime_outlier flag (Defect 7)
   - Missing review_text preserved as NULL with has_review_text flag (Defect 8)
   - Zero-variance columns (steam_purchase, created_at) dropped (Defect 9)
   ============================================================================ */
CREATE OR ALTER VIEW silver.reviews AS
WITH cast_reviews AS (
    SELECT
        TRY_CAST(recommendationid AS BIGINT) AS recommendationid,
        TRY_CAST(appid AS INT) AS appid,
        LTRIM(RTRIM(CAST(author_steamid AS NVARCHAR(50)))) AS author_steamid,

        CASE
            WHEN LOWER(LTRIM(RTRIM(CAST(voted_up AS NVARCHAR(20))))) IN (N'1', N'true', N'yes') THEN CAST(1 AS BIT)
            ELSE CAST(0 AS BIT)
        END AS voted_up,

        TRY_CAST(author_playtime_forever AS BIGINT) AS playtime_forever_min,
        TRY_CAST(author_playtime_last_two_weeks AS BIGINT) AS playtime_last_two_weeks_min,
        TRY_CAST(author_playtime_at_review AS BIGINT) AS playtime_at_review_min,

        TRY_CAST(author_last_played AS BIGINT) AS raw_last_played_unix,
        TRY_CAST(timestamp_created AS BIGINT) AS raw_created_unix,
        TRY_CAST(timestamp_updated AS BIGINT) AS raw_updated_unix,

        TRY_CAST(votes_up AS BIGINT) AS votes_up,
        TRY_CAST(votes_funny AS BIGINT) AS raw_votes_funny,
        TRY_CAST(weighted_vote_score AS DECIMAL(10,6)) AS weighted_vote_score,

        NULLIF(LTRIM(RTRIM(CAST(language AS NVARCHAR(50)))), N'') AS language,
        NULLIF(CAST(review_text AS NVARCHAR(MAX)), N'') AS review_text
    FROM bronze.reviews
    WHERE TRY_CAST(recommendationid AS BIGINT) IS NOT NULL
      AND TRY_CAST(appid AS INT) IS NOT NULL
      -- Exclude the 3 corrupted rows where core playtime & last_played metrics are null
      AND TRY_CAST(author_playtime_forever AS BIGINT) IS NOT NULL
      AND TRY_CAST(author_playtime_last_two_weeks AS BIGINT) IS NOT NULL
      AND TRY_CAST(author_last_played AS BIGINT) IS NOT NULL
)
SELECT
    recommendationid,
    appid,
    author_steamid,
    voted_up,

    -- Convert minutes to hours
    CAST(playtime_forever_min / 60.0 AS DECIMAL(12,2)) AS playtime_forever_hours,
    CAST(playtime_last_two_weeks_min / 60.0 AS DECIMAL(12,2)) AS playtime_last_two_weeks_hours,
    CAST(playtime_at_review_min / 60.0 AS DECIMAL(12,2)) AS playtime_at_review_hours,

    -- Flag extreme AFK/bot outliers (e.g., > 25,000 hours) while keeping valid records
    CASE WHEN playtime_forever_min >= 1500000 THEN CAST(1 AS BIT) ELSE CAST(0 AS BIT) END AS is_playtime_outlier,

    COALESCE(votes_up, CAST(0 AS BIGINT)) AS votes_up,

    -- Fix 32-bit unsigned integer wraparound (>= 4,000,000,000)
    CASE
        WHEN raw_votes_funny IS NULL THEN NULL
        WHEN raw_votes_funny >= 4000000000 THEN NULL
        ELSE raw_votes_funny
    END AS votes_funny_clean,

    weighted_vote_score,

    -- Convert Unix epoch seconds to DATETIME2; replace 0 (1970-01-01) with NULL
    CASE
        WHEN raw_last_played_unix IS NULL OR raw_last_played_unix <= 0 THEN NULL
        ELSE DATEADD(SECOND, raw_last_played_unix, CAST('1970-01-01T00:00:00' AS DATETIME2(0)))
    END AS author_last_played_at,

    CASE
        WHEN raw_created_unix IS NULL OR raw_created_unix <= 0 THEN NULL
        ELSE DATEADD(SECOND, raw_created_unix, CAST('1970-01-01T00:00:00' AS DATETIME2(0)))
    END AS review_timestamp,

    CASE
        WHEN raw_updated_unix IS NULL OR raw_updated_unix <= 0 THEN NULL
        ELSE DATEADD(SECOND, raw_updated_unix, CAST('1970-01-01T00:00:00' AS DATETIME2(0)))
    END AS review_updated_at,

    COALESCE(language, N'unknown') AS language,
    review_text,
    CASE WHEN review_text IS NOT NULL THEN CAST(1 AS BIT) ELSE CAST(0 AS BIT) END AS has_review_text
FROM cast_reviews;
GO

/* ============================================================================
   6. GOLD LAYER: STAR SCHEMA TABLES
   Excludes redundant app_platforms bridge & raw PC specs.
   ============================================================================ */
IF OBJECT_ID('gold.Fact_Reviews', 'U')             IS NOT NULL DROP TABLE gold.Fact_Reviews;
IF OBJECT_ID('gold.Bridge_App_Publishers', 'U')   IS NOT NULL DROP TABLE gold.Bridge_App_Publishers;
IF OBJECT_ID('gold.Bridge_App_Developers', 'U')   IS NOT NULL DROP TABLE gold.Bridge_App_Developers;
IF OBJECT_ID('gold.Bridge_App_Categories', 'U')   IS NOT NULL DROP TABLE gold.Bridge_App_Categories;
IF OBJECT_ID('gold.Bridge_App_Genres', 'U')       IS NOT NULL DROP TABLE gold.Bridge_App_Genres;
IF OBJECT_ID('gold.Dim_Publishers', 'U')           IS NOT NULL DROP TABLE gold.Dim_Publishers;
IF OBJECT_ID('gold.Dim_Developers', 'U')           IS NOT NULL DROP TABLE gold.Dim_Developers;
IF OBJECT_ID('gold.Dim_Categories', 'U')           IS NOT NULL DROP TABLE gold.Dim_Categories;
IF OBJECT_ID('gold.Dim_Genres', 'U')               IS NOT NULL DROP TABLE gold.Dim_Genres;
IF OBJECT_ID('gold.Dim_Applications', 'U')         IS NOT NULL DROP TABLE gold.Dim_Applications;
GO

CREATE TABLE gold.Dim_Applications (
    appid                INT           NOT NULL PRIMARY KEY,
    name                 NVARCHAR(500) NOT NULL,
    type                 NVARCHAR(100) NULL,
    is_free              BIT           NOT NULL,
    initial_price_usd    DECIMAL(12,2) NULL,
    final_price_usd      DECIMAL(12,2) NULL,
    discount_percent     DECIMAL(5,2)  NULL,
    release_date         DATE          NULL,
    release_year         INT           NULL,
    is_unreleased        BIT           NOT NULL,
    required_age         INT           NULL,
    metacritic_score     INT           NULL,
    has_metacritic       BIT           NOT NULL,
    recommendations_total BIGINT       NULL,
    achievement_count    INT           NULL,
    has_achievements     BIT           NOT NULL,
    mat_supports_windows BIT           NOT NULL,
    mat_supports_mac     BIT           NOT NULL,
    mat_supports_linux   BIT           NOT NULL
);

CREATE TABLE gold.Dim_Genres (
    genre_id   INT           NOT NULL PRIMARY KEY,
    genre_name NVARCHAR(255) NOT NULL
);

CREATE TABLE gold.Dim_Categories (
    category_id   INT           NOT NULL PRIMARY KEY,
    category_name NVARCHAR(255) NOT NULL
);

CREATE TABLE gold.Dim_Developers (
    developer_id   INT           NOT NULL PRIMARY KEY,
    developer_name NVARCHAR(255) NOT NULL
);

CREATE TABLE gold.Dim_Publishers (
    publisher_id   INT           NOT NULL PRIMARY KEY,
    publisher_name NVARCHAR(255) NOT NULL
);

CREATE TABLE gold.Bridge_App_Genres (
    appid    INT NOT NULL,
    genre_id INT NOT NULL,
    CONSTRAINT PK_Bridge_App_Genres PRIMARY KEY (appid, genre_id),
    CONSTRAINT FK_BAG_App   FOREIGN KEY (appid)    REFERENCES gold.Dim_Applications (appid),
    CONSTRAINT FK_BAG_Genre FOREIGN KEY (genre_id) REFERENCES gold.Dim_Genres (genre_id)
);

CREATE TABLE gold.Bridge_App_Categories (
    appid       INT NOT NULL,
    category_id INT NOT NULL,
    CONSTRAINT PK_Bridge_App_Categories PRIMARY KEY (appid, category_id),
    CONSTRAINT FK_BAC_App      FOREIGN KEY (appid)       REFERENCES gold.Dim_Applications (appid),
    CONSTRAINT FK_BAC_Category FOREIGN KEY (category_id) REFERENCES gold.Dim_Categories (category_id)
);

CREATE TABLE gold.Bridge_App_Developers (
    appid        INT NOT NULL,
    developer_id INT NOT NULL,
    CONSTRAINT PK_Bridge_App_Developers PRIMARY KEY (appid, developer_id),
    CONSTRAINT FK_BAD_App       FOREIGN KEY (appid)        REFERENCES gold.Dim_Applications (appid),
    CONSTRAINT FK_BAD_Developer FOREIGN KEY (developer_id) REFERENCES gold.Dim_Developers (developer_id)
);

CREATE TABLE gold.Bridge_App_Publishers (
    appid        INT NOT NULL,
    publisher_id INT NOT NULL,
    CONSTRAINT PK_Bridge_App_Publishers PRIMARY KEY (appid, publisher_id),
    CONSTRAINT FK_BAP_App       FOREIGN KEY (appid)        REFERENCES gold.Dim_Applications (appid),
    CONSTRAINT FK_BAP_Publisher FOREIGN KEY (publisher_id) REFERENCES gold.Dim_Publishers (publisher_id)
);

CREATE TABLE gold.Fact_Reviews (
    recommendationid       BIGINT        NOT NULL PRIMARY KEY,
    appid                  INT           NOT NULL,
    author_steamid         NVARCHAR(50)  NULL,
    voted_up               BIT           NOT NULL,
    playtime_forever_hours DECIMAL(12,2) NULL,
    playtime_at_review_hours DECIMAL(12,2) NULL,
    votes_up               BIGINT        NOT NULL,
    votes_funny_clean      BIGINT        NULL,
    weighted_vote_score    DECIMAL(10,6) NULL,
    review_timestamp       DATETIME2(0)  NULL,
    language               NVARCHAR(50)  NOT NULL,
    is_playtime_outlier    BIT           NOT NULL,
    has_review_text        BIT           NOT NULL,
    review_text            NVARCHAR(MAX) NULL,
    CONSTRAINT FK_Fact_Reviews_App FOREIGN KEY (appid) REFERENCES gold.Dim_Applications (appid)
);
GO

/* ============================================================================
   7. LOAD GOLD LAYER
   ============================================================================ */
INSERT INTO gold.Dim_Applications
SELECT
    appid,
    name,
    type,
    is_free,
    initial_price_usd,
    final_price_usd,
    discount_percent,
    release_date,
    release_year,
    is_unreleased,
    required_age,
    metacritic_score,
    has_metacritic,
    recommendations_total,
    achievement_count,
    has_achievements,
    mat_supports_windows,
    mat_supports_mac,
    mat_supports_linux
FROM silver.applications;

INSERT INTO gold.Dim_Genres
SELECT genre_id, genre_name FROM silver.dim_genres;

INSERT INTO gold.Dim_Categories
SELECT category_id, category_name FROM silver.dim_categories;

INSERT INTO gold.Dim_Developers
SELECT developer_id, developer_name FROM silver.dim_developers;

INSERT INTO gold.Dim_Publishers
SELECT publisher_id, publisher_name FROM silver.dim_publishers;

INSERT INTO gold.Bridge_App_Genres (appid, genre_id)
SELECT DISTINCT
    TRY_CAST(b.appid AS INT),
    TRY_CAST(b.genre_id AS INT)
FROM bronze.application_genres b
JOIN gold.Dim_Applications a ON a.appid = TRY_CAST(b.appid AS INT)
JOIN gold.Dim_Genres g       ON g.genre_id = TRY_CAST(b.genre_id AS INT);

INSERT INTO gold.Bridge_App_Categories (appid, category_id)
SELECT DISTINCT
    TRY_CAST(b.appid AS INT),
    TRY_CAST(b.category_id AS INT)
FROM bronze.application_categories b
JOIN gold.Dim_Applications a  ON a.appid = TRY_CAST(b.appid AS INT)
JOIN gold.Dim_Categories c  ON c.category_id = TRY_CAST(b.category_id AS INT);

INSERT INTO gold.Bridge_App_Developers (appid, developer_id)
SELECT DISTINCT
    TRY_CAST(b.appid AS INT),
    TRY_CAST(b.developer_id AS INT)
FROM bronze.application_developers b
JOIN gold.Dim_Applications a  ON a.appid = TRY_CAST(b.appid AS INT)
JOIN gold.Dim_Developers d  ON d.developer_id = TRY_CAST(b.developer_id AS INT);

INSERT INTO gold.Bridge_App_Publishers (appid, publisher_id)
SELECT DISTINCT
    TRY_CAST(b.appid AS INT),
    TRY_CAST(b.publisher_id AS INT)
FROM bronze.application_publishers b
JOIN gold.Dim_Applications a  ON a.appid = TRY_CAST(b.appid AS INT)
JOIN gold.Dim_Publishers p  ON p.publisher_id = TRY_CAST(b.publisher_id AS INT);

INSERT INTO gold.Fact_Reviews (
    recommendationid,
    appid,
    author_steamid,
    voted_up,
    playtime_forever_hours,
    playtime_at_review_hours,
    votes_up,
    votes_funny_clean,
    weighted_vote_score,
    review_timestamp,
    language,
    is_playtime_outlier,
    has_review_text,
    review_text
)
SELECT
    r.recommendationid,
    r.appid,
    r.author_steamid,
    r.voted_up,
    r.playtime_forever_hours,
    r.playtime_at_review_hours,
    r.votes_up,
    r.votes_funny_clean,
    r.weighted_vote_score,
    r.review_timestamp,
    r.language,
    r.is_playtime_outlier,
    r.has_review_text,
    r.review_text
FROM silver.reviews r
JOIN gold.Dim_Applications a ON a.appid = r.appid;
GO
