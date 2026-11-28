WITH diagnosis_flags AS (
    SELECT
        hadm_id,
        bool_or(
            (icd_version = 10 AND icd_code LIKE 'I63%')
            OR (icd_version = 9 AND (icd_code LIKE '434%' OR icd_code = '436'))
        ) AS ischemic_stroke,
        bool_or(
            (icd_version = 9 AND icd_code = '42731')
            OR (
                icd_version = 10
                AND icd_code IN ('I480','I481','I4811','I4819','I482','I4820','I4821','I4891')
            )
        ) AS atrial_fibrillation
    FROM mimiciv_hosp.diagnoses_icd
    GROUP BY hadm_id
),
all_icu_stays AS (
    SELECT
        ie.subject_id,
        ie.hadm_id,
        ie.stay_id,
        ie.intime,
        COALESCE(dx.ischemic_stroke, FALSE) AS ischemic_stroke,
        COALESCE(dx.atrial_fibrillation, FALSE) AS atrial_fibrillation,
        det.admission_age AS age
    FROM mimiciv_icu.icustays AS ie
    LEFT JOIN diagnosis_flags AS dx
        ON dx.hadm_id = ie.hadm_id
    LEFT JOIN mimiciv_derived.icustay_detail AS det
        ON det.stay_id = ie.stay_id
),
adult_qualifying_stays AS (
    SELECT
        *,
        row_number() OVER (
            PARTITION BY subject_id
            ORDER BY intime, stay_id
        ) AS patient_stay_number
    FROM all_icu_stays
    WHERE ischemic_stroke
      AND atrial_fibrillation
      AND age >= 18
),
cohort AS (
    SELECT *
    FROM adult_qualifying_stays
    WHERE patient_stay_number = 1
),
model_variables AS (
    SELECT
        c.subject_id,
        c.hadm_id,
        c.stay_id,
        lab.albumin_min,
        lab.abs_lymphocytes_min,
        det.gender,
        det.admission_age AS age,
        com.myocardial_infarct,
        com.congestive_heart_failure,
        com.renal_disease,
        sofa.sofa,
        lab.wbc_max,
        lab.hemoglobin_min,
        lab.inr_max
    FROM cohort AS c
    LEFT JOIN mimiciv_derived.first_day_lab AS lab
        ON lab.stay_id = c.stay_id
    LEFT JOIN mimiciv_derived.icustay_detail AS det
        ON det.stay_id = c.stay_id
    LEFT JOIN mimiciv_derived.charlson AS com
        ON com.hadm_id = c.hadm_id
    LEFT JOIN mimiciv_derived.first_day_sofa AS sofa
        ON sofa.stay_id = c.stay_id
)
SELECT step, n_stays, n_patients
FROM (
    SELECT 1 AS step_order, 'All ICU records'::text AS step,
           count(*)::bigint AS n_stays,
           count(DISTINCT subject_id)::bigint AS n_patients
    FROM all_icu_stays

    UNION ALL
    SELECT 2, 'ICU records with ischemic stroke',
           count(*), count(DISTINCT subject_id)
    FROM all_icu_stays
    WHERE ischemic_stroke

    UNION ALL
    SELECT 3, 'ICU records with ischemic stroke and AF',
           count(*), count(DISTINCT subject_id)
    FROM all_icu_stays
    WHERE ischemic_stroke AND atrial_fibrillation

    UNION ALL
    SELECT 4, 'Adult qualifying ICU records',
           count(*), count(DISTINCT subject_id)
    FROM adult_qualifying_stays

    UNION ALL
    SELECT 5, 'First qualifying ICU record per patient',
           count(*), count(DISTINCT subject_id)
    FROM cohort

    UNION ALL
    SELECT 6, 'PNI calculable', count(*), count(DISTINCT subject_id)
    FROM model_variables
    WHERE albumin_min IS NOT NULL
      AND abs_lymphocytes_min IS NOT NULL

    UNION ALL
    SELECT 7, 'Final Model 3 complete cases', count(*), count(DISTINCT subject_id)
    FROM model_variables
    WHERE albumin_min IS NOT NULL
      AND abs_lymphocytes_min IS NOT NULL
      AND gender IS NOT NULL
      AND age IS NOT NULL
      AND myocardial_infarct IS NOT NULL
      AND congestive_heart_failure IS NOT NULL
      AND renal_disease IS NOT NULL
      AND sofa IS NOT NULL
      AND wbc_max IS NOT NULL
      AND hemoglobin_min IS NOT NULL
      AND inr_max IS NOT NULL
) AS flow
ORDER BY step_order;

