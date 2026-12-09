-- SESSION 1, task 5: Clean the enrollment extracts             Lead: Data Architect
-- Sources: stg.stg_enroll_students, stg.stg_enroll_courses, stg.stg_enroll_enrollments.
-- Follow class standards (docs/02_grain_and_star_schema.md):
--   student_id = trimmed, upper case, S + 7 digits
--   term code  = 2025-1, 2025-2, 2025-3
--   5 colleges = CCS, CoE, CBA, CAL, CoS
\set ON_ERROR_STOP on

-- ------------------------------------------------------------------ Helper mapping for 5 colleges
DROP TABLE IF EXISTS int.int_college_map;
CREATE TABLE int.int_college_map AS
SELECT DISTINCT
    trim(raw_college) AS raw_college,
    CASE
        WHEN lower(trim(raw_college)) IN ('ccs', 'college of computer studies', 'coll. of computer studies')
            THEN 'CCS'
        WHEN lower(trim(raw_college)) IN ('coe', 'college of engineering', 'coll. of engineering')
            THEN 'CoE'
        WHEN lower(trim(raw_college)) IN ('cba', 'college of business administration', 'college of business admin.')
            THEN 'CBA'
        WHEN lower(trim(raw_college)) IN ('cal', 'college of arts and letters', 'college of arts & letters', 'coll. of arts & letters')
            THEN 'CAL'
        WHEN lower(trim(raw_college)) IN ('cos', 'college of science', 'coll. of science')
            THEN 'CoS'
        ELSE NULL
    END AS college_code
FROM (
    SELECT college AS raw_college FROM stg.stg_enroll_students WHERE NULLIF(trim(college), '') IS NOT NULL
    UNION
    SELECT college AS raw_college FROM stg.stg_enroll_courses WHERE NULLIF(trim(college), '') IS NOT NULL
) c;

-- ------------------------------------------------------------------ 1. Clean colleges (fixed 5 class-standard colleges)
DROP TABLE IF EXISTS int.int_colleges;
CREATE TABLE int.int_colleges (
    college_code text PRIMARY KEY,
    college_name text NOT NULL
);
INSERT INTO int.int_colleges (college_code, college_name) VALUES
    ('CCS', 'College of Computer Studies'),
    ('CoE', 'College of Engineering'),
    ('CBA', 'College of Business Administration'),
    ('CAL', 'College of Arts and Letters'),
    ('CoS', 'College of Science');

-- ------------------------------------------------------------------ 2. Clean programs (deduplicated program_code -> college_code)
DROP TABLE IF EXISTS int.int_programs;
CREATE TABLE int.int_programs AS
WITH raw_prog AS (
    SELECT
        upper(trim(s.program_code)) AS program_code,
        m.college_code
    FROM stg.stg_enroll_students s
    LEFT JOIN int.int_college_map m ON m.raw_college = trim(s.college)
    WHERE NULLIF(trim(s.program_code), '') IS NOT NULL
),
ranked AS (
    SELECT
        program_code,
        college_code,
        count(*) AS cnt,
        row_number() OVER (PARTITION BY program_code ORDER BY count(*) DESC, college_code ASC) AS rn
    FROM raw_prog
    WHERE college_code IS NOT NULL
    GROUP BY program_code, college_code
)
SELECT program_code, college_code
FROM ranked
WHERE rn = 1;

-- ------------------------------------------------------------------ 3. Clean students (dedup on student_id; keep highest year_level, latest row)
DROP TABLE IF EXISTS int.int_students;
CREATE TABLE int.int_students AS
WITH parsed AS (
    SELECT
        ctid AS src_ctid,
        upper(trim(student_id)) AS student_id_clean,
        trim(full_name)         AS full_name_clean,
        NULLIF(upper(trim(program_code)), '') AS program_code_clean,
        CASE
            WHEN lower(trim(year_level)) IN ('1', '1st') THEN 1
            WHEN lower(trim(year_level)) IN ('2', 'two') THEN 2
            WHEN lower(trim(year_level)) = '3'           THEN 3
            WHEN lower(trim(year_level)) = '4'           THEN 4
            WHEN lower(trim(year_level)) = '5'           THEN 5
            ELSE NULL
        END AS year_level_clean
    FROM stg.stg_enroll_students
),
deduped AS (
    SELECT
        *,
        row_number() OVER (
            PARTITION BY student_id_clean
            ORDER BY year_level_clean DESC NULLS LAST, src_ctid DESC
        ) AS rn
    FROM parsed
    WHERE student_id_clean ~ '^S\d{7}$'
)
SELECT
    d.student_id_clean   AS student_id,
    d.full_name_clean    AS full_name,
    d.program_code_clean AS program_code,
    p.college_code       AS college_code,
    d.year_level_clean   AS year_level
FROM deduped d
LEFT JOIN int.int_programs p ON p.program_code = d.program_code_clean
WHERE d.rn = 1;

-- ------------------------------------------------------------------ 4. Clean courses
DROP TABLE IF EXISTS int.int_courses;
CREATE TABLE int.int_courses AS
WITH parsed AS (
    SELECT
        c.ctid AS src_ctid,
        upper(trim(c.course_code)) AS course_code,
        NULLIF(trim(c.course_title), '') AS course_title,
        CASE
            WHEN lower(trim(c.units)) = 'three' THEN 3
            WHEN trim(c.units) ~ '^\d+(\.0)?$' AND trim(c.units)::numeric > 0
                THEN trim(c.units)::numeric::integer
            ELSE NULL
        END AS units,
        m.college_code
    FROM stg.stg_enroll_courses c
    LEFT JOIN int.int_college_map m ON m.raw_college = trim(c.college)
),
ranked AS (
    SELECT
        *,
        row_number() OVER (
            PARTITION BY course_code
            ORDER BY (course_title IS NOT NULL) DESC, (units IS NOT NULL) DESC, (college_code IS NOT NULL) DESC, src_ctid DESC
        ) AS rn
    FROM parsed
)
SELECT course_code, COALESCE(course_title, course_code) AS course_title, units, college_code
FROM ranked
WHERE rn = 1;

-- ------------------------------------------------------------------ 5. Clean enrollments + reject invalid enrollment records
CREATE TABLE IF NOT EXISTS rej.rej_enrollment (
    rej_id          bigserial PRIMARY KEY,
    source_table    text NOT NULL,
    record_id       text,
    raw_payload     text,
    reject_reason   text NOT NULL,
    rejected_at     timestamptz NOT NULL DEFAULT now()
);

DELETE FROM rej.rej_enrollment WHERE source_table = 'stg.stg_enroll_enrollments';

DROP TABLE IF EXISTS int.int_enrollments_parsed;
CREATE TABLE int.int_enrollments_parsed AS
WITH parsed AS (
    SELECT
        e.ctid AS src_ctid,
        trim(e.enrollment_id) AS enrollment_id_clean,
        regexp_replace(upper(trim(e.student_id)), '^STU-', 'S') AS student_id_clean,
        upper(trim(e.course_code)) AS course_code_clean,
        CASE
            WHEN trim(e.academic_term) IN ('2025-1', 'AY2025-26 S1', '1st Semester 2025-2026', '2025-2026 1st Sem') THEN '2025-1'
            WHEN trim(e.academic_term) IN ('2025-2', 'AY2025-26 S2', '2nd Semester 2025-2026', '2025-2026 2nd Sem') THEN '2025-2'
            WHEN trim(e.academic_term) IN ('2025-3', 'AY2025-26 S3', 'Special Term 2025-2026') THEN '2025-3'
            ELSE NULL
        END AS term_code_clean,
        CASE
            WHEN trim(e.enrollment_date) ~ '^\d{4}-\d{2}-\d{2}$'
                 AND split_part(trim(e.enrollment_date), '-', 2)::int BETWEEN 1 AND 12
                 AND split_part(trim(e.enrollment_date), '-', 3)::int BETWEEN 1 AND 31
                THEN trim(e.enrollment_date)::date
            WHEN trim(e.enrollment_date) ~ '^\d{2}/\d{2}/\d{4}$'
                 AND split_part(trim(e.enrollment_date), '/', 1)::int BETWEEN 1 AND 12
                 AND split_part(trim(e.enrollment_date), '/', 2)::int BETWEEN 1 AND 31
                THEN to_date(trim(e.enrollment_date), 'MM/DD/YYYY')
            WHEN trim(e.enrollment_date) ~ '^\d{2}-[A-Za-z]{3}-\d{4}$'
                THEN to_date(trim(e.enrollment_date), 'DD-Mon-YYYY')
            ELSE NULL
        END AS enrollment_date_clean,
        CASE
            WHEN lower(trim(e.status)) IN ('enrolled') THEN 'ENROLLED'
            WHEN lower(trim(e.status)) IN ('completed', 'compleated') THEN 'COMPLETED'
            WHEN lower(trim(e.status)) IN ('dropped', 'drp') THEN 'DROPPED'
            ELSE NULL
        END AS status_clean,
        e.*
    FROM stg.stg_enroll_enrollments e
)
SELECT
    p.*,
    CASE
        WHEN NULLIF(trim(p.student_id), '') IS NULL THEN 'missing_student_id'
        WHEN s.student_id IS NULL THEN 'unknown_student_id'
        WHEN NULLIF(trim(p.course_code), '') IS NULL THEN 'missing_course_code'
        WHEN c.course_code IS NULL THEN 'unknown_course_code'
        WHEN p.term_code_clean IS NULL THEN 'invalid_academic_term'
        WHEN NULLIF(trim(p.enrollment_date), '') IS NOT NULL AND upper(trim(p.enrollment_date)) <> 'N/A' AND p.enrollment_date_clean IS NULL THEN 'invalid_enrollment_date'
        WHEN p.status_clean IS NULL THEN 'invalid_or_missing_status'
        ELSE NULL
    END AS reject_reason
FROM parsed p
LEFT JOIN int.int_students s ON s.student_id = p.student_id_clean
LEFT JOIN int.int_courses c  ON c.course_code = p.course_code_clean;

INSERT INTO rej.rej_enrollment (source_table, record_id, raw_payload, reject_reason)
SELECT
    'stg.stg_enroll_enrollments',
    enrollment_id_clean,
    concat_ws(' | ', enrollment_id_clean, student_id, course_code, academic_term, enrollment_date, status),
    reject_reason
FROM int.int_enrollments_parsed
WHERE reject_reason IS NOT NULL;

DROP TABLE IF EXISTS int.int_enrollments;
CREATE TABLE int.int_enrollments AS
WITH ranked AS (
    SELECT
        *,
        row_number() OVER (
            PARTITION BY student_id_clean, course_code_clean, term_code_clean
            ORDER BY (status_clean = 'DROPPED') DESC, enrollment_date_clean DESC NULLS LAST, src_ctid DESC
        ) AS rn
    FROM int.int_enrollments_parsed
    WHERE reject_reason IS NULL
)
SELECT
    enrollment_id_clean AS enrollment_id,
    student_id_clean AS student_id,
    course_code_clean AS course_code,
    term_code_clean AS term_code,
    enrollment_date_clean AS enrollment_date,
    status_clean AS status
FROM ranked
WHERE rn = 1;

-- Show college spelling mappings (Evidence 1.6)
SELECT raw_college, college_code
FROM int.int_college_map
ORDER BY college_code, raw_college;
