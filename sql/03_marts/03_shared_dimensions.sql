-- SESSION 1, task 5: Shared tables                             Lead: Data Architect
-- Build shared.dim_college (5 rows), shared.dim_program, shared.dim_student,
-- and verify shared.dim_term. Idempotent for reruns.
\set ON_ERROR_STOP on

-- 1. shared.dim_college (exactly 5 class-standard colleges)
INSERT INTO shared.dim_college (college_code, college_name)
SELECT college_code, college_name
FROM int.int_colleges
ON CONFLICT (college_code) DO UPDATE SET
    college_name = EXCLUDED.college_name;

-- 2. shared.dim_program
INSERT INTO shared.dim_program (program_code, college_key)
SELECT p.program_code, c.college_key
FROM int.int_programs p
JOIN shared.dim_college c ON c.college_code = p.college_code
ON CONFLICT (program_code) DO UPDATE SET
    college_key = EXCLUDED.college_key;

-- 3. shared.dim_student (Type 2-ready; one current row per student)
INSERT INTO shared.dim_student (student_id, full_name, program_key, year_level, valid_from, valid_to, is_current)
SELECT
    s.student_id,
    s.full_name,
    pr.program_key,
    s.year_level,
    DATE '1900-01-01',
    DATE '9999-12-31',
    true
FROM int.int_students s
LEFT JOIN shared.dim_program pr ON pr.program_code = s.program_code
ON CONFLICT (student_id, valid_from) DO UPDATE SET
    full_name   = EXCLUDED.full_name,
    program_key = EXCLUDED.program_key,
    year_level  = EXCLUDED.year_level,
    valid_to    = EXCLUDED.valid_to,
    is_current  = EXCLUDED.is_current;

-- ------------------------------------------------------------------ Evidence 1.6: Row counts & customer-student join
SELECT 'shared.dim_college' AS shared_table, count(*) AS row_count FROM shared.dim_college
UNION ALL SELECT 'shared.dim_program', count(*) FROM shared.dim_program
UNION ALL SELECT 'shared.dim_student', count(*) FROM shared.dim_student
UNION ALL SELECT 'shared.dim_term',    count(*) FROM shared.dim_term
ORDER BY shared_table;

-- Student buyers joined to shared.dim_student (showing unmatched older-cohort students)
SELECT
    count(*) FILTER (WHERE c.customer_type = 'STUDENT') AS total_student_buyers,
    count(*) FILTER (WHERE c.customer_type = 'STUDENT' AND s.student_key IS NOT NULL) AS matched_in_dim_student,
    count(*) FILTER (WHERE c.customer_type = 'STUDENT' AND s.student_key IS NULL) AS not_in_dim_student
FROM mart.dim_customer c
LEFT JOIN shared.dim_student s
  ON s.student_id = c.student_id AND s.is_current = true;

SELECT c.customer_id, c.student_id, s.full_name, p.program_code, co.college_code
FROM mart.dim_customer c
LEFT JOIN shared.dim_student s ON s.student_id = c.student_id AND s.is_current = true
LEFT JOIN shared.dim_program p ON p.program_key = s.program_key
LEFT JOIN shared.dim_college co ON co.college_key = p.college_key
WHERE c.customer_type = 'STUDENT'
ORDER BY (s.student_key IS NULL) DESC, c.customer_id
LIMIT 10;
