/*
QT-26694：数据库端快速核验

本脚本独立复核队列、暴露、结局和治疗变量的关键计数。
预期返回一行：
cohort_n=1613, unique_subjects=1613, unique_stays=1613,
pni_complete_n=617, model3_complete_n=611,
pni_complete_death_30d=196, pni_complete_death_90d=239,
pni_complete_death_180d=271, pni_complete_death_365d=298,
pni_complete_thrombolysis_n=14,
pni_complete_therapeutic_anticoagulation_n=145,
pni_complete_ventilation_n=362, pni_complete_vasoactive_n=121。

上述死亡和治疗计数对应报告表1，故均限定在617例PNI可计算患者中。
*/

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
qualifying_stays AS (
    SELECT
        ie.subject_id, ie.hadm_id, ie.stay_id, ie.intime,
        row_number() OVER (
            PARTITION BY ie.subject_id ORDER BY ie.intime, ie.stay_id
        ) AS patient_stay_number
    FROM mimiciv_icu.icustays AS ie
    INNER JOIN diagnosis_flags AS dx ON dx.hadm_id = ie.hadm_id
    INNER JOIN mimiciv_derived.icustay_detail AS det ON det.stay_id = ie.stay_id
    WHERE dx.ischemic_stroke
      AND dx.atrial_fibrillation
      AND det.admission_age >= 18
),
cohort AS (
    SELECT * FROM qualifying_stays WHERE patient_stay_number = 1
),
ventilation AS (
    SELECT DISTINCT c.stay_id
    FROM cohort AS c
    INNER JOIN mimiciv_derived.ventilation AS v ON v.stay_id = c.stay_id
    WHERE v.starttime >= c.intime AND v.starttime < c.intime + interval '1 day'
),
vasoactive_drug AS (
    SELECT DISTINCT c.stay_id
    FROM cohort AS c
    INNER JOIN mimiciv_derived.vasoactive_agent AS va ON va.stay_id = c.stay_id
    WHERE va.starttime >= c.intime AND va.starttime < c.intime + interval '1 day'
      AND (
          COALESCE(va.dopamine,0) + COALESCE(va.epinephrine,0)
        + COALESCE(va.norepinephrine,0) + COALESCE(va.phenylephrine,0)
        + COALESCE(va.vasopressin,0) + COALESCE(va.dobutamine,0)
        + COALESCE(va.milrinone,0)
      ) > 0
),
thrombolysis AS (
    SELECT DISTINCT c.stay_id
    FROM cohort AS c
    INNER JOIN mimiciv_hosp.emar AS e ON e.hadm_id = c.hadm_id
    WHERE e.charttime >= c.intime - interval '6 hour'
      AND e.charttime <= c.intime + interval '1 day'
      AND lower(trim(e.medication)) = 'alteplase'
      AND e.event_txt IN (
          'Administered','Delayed Administered','Started',
          'Delayed Started','Started in Other Location'
      )
    UNION
    SELECT DISTINCT c.stay_id
    FROM cohort AS c
    INNER JOIN mimiciv_icu.inputevents AS inp ON inp.stay_id = c.stay_id
    INNER JOIN mimiciv_icu.d_items AS item ON item.itemid = inp.itemid
    WHERE inp.starttime >= c.intime - interval '6 hour'
      AND inp.starttime <= c.intime + interval '1 day'
      AND lower(trim(item.label)) = 'alteplase (tpa)'
      AND COALESCE(inp.amount,0) > 0
      AND COALESCE(inp.statusdescription,'') <> 'Rewritten'
),
therapeutic_anticoagulation AS (
    SELECT DISTINCT c.stay_id
    FROM cohort AS c
    INNER JOIN mimiciv_hosp.emar AS e ON e.hadm_id = c.hadm_id
    WHERE e.charttime >= c.intime - interval '6 hour'
      AND e.charttime <= c.intime + interval '1 day'
      AND (
          (
              lower(trim(e.medication)) IN (
                  'apixaban','rivaroxaban','dabigatran etexilate',
                  'warfarin','enoxaparin sodium'
              )
              AND e.event_txt IN ('Administered','Delayed Administered')
          )
          OR (
              lower(trim(e.medication)) IN ('heparin','argatroban','bivalirudin')
              AND e.event_txt IN (
                  'Started','Restarted','Delayed Started','Started in Other Location'
              )
          )
      )
    UNION
    SELECT DISTINCT c.stay_id
    FROM cohort AS c
    INNER JOIN mimiciv_icu.inputevents AS inp ON inp.stay_id = c.stay_id
    INNER JOIN mimiciv_icu.d_items AS item ON item.itemid = inp.itemid
    WHERE inp.starttime >= c.intime - interval '6 hour'
      AND inp.starttime <= c.intime + interval '1 day'
      AND lower(trim(item.label)) IN (
          'heparin sodium','argatroban','bivalirudin (angiomax)',
          'enoxaparin (lovenox)','coumadin (warfarin)'
      )
      AND COALESCE(inp.amount,0) > 0
      AND COALESCE(inp.statusdescription,'') <> 'Rewritten'
),
audit_data AS (
    SELECT
        c.subject_id, c.hadm_id, c.stay_id,
        lab.albumin_min, lab.abs_lymphocytes_min,
        det.gender, det.admission_age AS age,
        com.myocardial_infarct, com.congestive_heart_failure, com.renal_disease,
        sofa.sofa, lab.wbc_max, lab.hemoglobin_min, lab.inr_max,
        CASE WHEN vent.stay_id IS NOT NULL THEN 1 ELSE 0 END AS ventilation_24h,
        CASE WHEN vaso.stay_id IS NOT NULL THEN 1 ELSE 0 END AS vasoactive_24h,
        CASE WHEN throm.stay_id IS NOT NULL THEN 1 ELSE 0 END AS thrombolysis_early,
        CASE WHEN anticoag.stay_id IS NOT NULL THEN 1 ELSE 0 END AS therapeutic_anticoagulation_early,
        EXTRACT(EPOCH FROM (det.dod::timestamp - c.intime)) / 86400.0 AS observed_death_days
    FROM cohort AS c
    LEFT JOIN mimiciv_derived.icustay_detail AS det ON det.stay_id = c.stay_id
    LEFT JOIN mimiciv_derived.first_day_lab AS lab ON lab.stay_id = c.stay_id
    LEFT JOIN mimiciv_derived.first_day_sofa AS sofa ON sofa.stay_id = c.stay_id
    LEFT JOIN mimiciv_derived.charlson AS com ON com.hadm_id = c.hadm_id
    LEFT JOIN ventilation AS vent ON vent.stay_id = c.stay_id
    LEFT JOIN vasoactive_drug AS vaso ON vaso.stay_id = c.stay_id
    LEFT JOIN thrombolysis AS throm ON throm.stay_id = c.stay_id
    LEFT JOIN therapeutic_anticoagulation AS anticoag ON anticoag.stay_id = c.stay_id
)
SELECT
    count(*) AS cohort_n,
    count(DISTINCT subject_id) AS unique_subjects,
    count(DISTINCT stay_id) AS unique_stays,
    count(*) FILTER (
        WHERE albumin_min IS NOT NULL AND abs_lymphocytes_min IS NOT NULL
    ) AS pni_complete_n,
    count(*) FILTER (
        WHERE albumin_min IS NOT NULL AND abs_lymphocytes_min IS NOT NULL
          AND gender IS NOT NULL AND age IS NOT NULL
          AND myocardial_infarct IS NOT NULL
          AND congestive_heart_failure IS NOT NULL
          AND renal_disease IS NOT NULL
          AND sofa IS NOT NULL AND wbc_max IS NOT NULL
          AND hemoglobin_min IS NOT NULL AND inr_max IS NOT NULL
    ) AS model3_complete_n,
    count(*) FILTER (
        WHERE albumin_min IS NOT NULL AND abs_lymphocytes_min IS NOT NULL
          AND observed_death_days BETWEEN 0 AND 30
    ) AS pni_complete_death_30d,
    count(*) FILTER (
        WHERE albumin_min IS NOT NULL AND abs_lymphocytes_min IS NOT NULL
          AND observed_death_days BETWEEN 0 AND 90
    ) AS pni_complete_death_90d,
    count(*) FILTER (
        WHERE albumin_min IS NOT NULL AND abs_lymphocytes_min IS NOT NULL
          AND observed_death_days BETWEEN 0 AND 180
    ) AS pni_complete_death_180d,
    count(*) FILTER (
        WHERE albumin_min IS NOT NULL AND abs_lymphocytes_min IS NOT NULL
          AND observed_death_days BETWEEN 0 AND 365
    ) AS pni_complete_death_365d,
    count(*) FILTER (
        WHERE albumin_min IS NOT NULL AND abs_lymphocytes_min IS NOT NULL
          AND thrombolysis_early = 1
    ) AS pni_complete_thrombolysis_n,
    count(*) FILTER (
        WHERE albumin_min IS NOT NULL AND abs_lymphocytes_min IS NOT NULL
          AND therapeutic_anticoagulation_early = 1
    ) AS pni_complete_therapeutic_anticoagulation_n,
    count(*) FILTER (
        WHERE albumin_min IS NOT NULL AND abs_lymphocytes_min IS NOT NULL
          AND ventilation_24h = 1
    ) AS pni_complete_ventilation_n,
    count(*) FILTER (
        WHERE albumin_min IS NOT NULL AND abs_lymphocytes_min IS NOT NULL
          AND vasoactive_24h = 1
    ) AS pni_complete_vasoactive_n
FROM audit_data;
