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
        ie.subject_id,
        ie.hadm_id,
        ie.stay_id,
        ie.intime,
        ie.outtime,
        ie.first_careunit,
        row_number() OVER (
            PARTITION BY ie.subject_id
            ORDER BY ie.intime, ie.stay_id
        ) AS patient_stay_number
    FROM mimiciv_icu.icustays AS ie
    INNER JOIN diagnosis_flags AS dx
        ON dx.hadm_id = ie.hadm_id
    INNER JOIN mimiciv_derived.icustay_detail AS det
        ON det.stay_id = ie.stay_id
    WHERE dx.ischemic_stroke
      AND dx.atrial_fibrillation
      AND det.admission_age >= 18
),
cohort AS (
    SELECT *
    FROM qualifying_stays
    WHERE patient_stay_number = 1
),
ventilation AS (
    SELECT DISTINCT c.stay_id
    FROM cohort AS c
    INNER JOIN mimiciv_derived.ventilation AS v
        ON v.stay_id = c.stay_id
    WHERE v.starttime >= c.intime
      AND v.starttime < c.intime + interval '1 day'
),
vasoactive_drug AS (
    SELECT DISTINCT c.stay_id
    FROM cohort AS c
    INNER JOIN mimiciv_derived.vasoactive_agent AS va
        ON va.stay_id = c.stay_id
    WHERE va.starttime >= c.intime
      AND va.starttime < c.intime + interval '1 day'
      AND (
          COALESCE(va.dopamine, 0)
        + COALESCE(va.epinephrine, 0)
        + COALESCE(va.norepinephrine, 0)
        + COALESCE(va.phenylephrine, 0)
        + COALESCE(va.vasopressin, 0)
        + COALESCE(va.dobutamine, 0)
        + COALESCE(va.milrinone, 0)
      ) > 0
),
thrombolysis AS (
    SELECT DISTINCT c.stay_id
    FROM cohort AS c
    INNER JOIN mimiciv_hosp.emar AS e
        ON e.hadm_id = c.hadm_id
    WHERE e.charttime >= c.intime - interval '6 hour'
      AND e.charttime <= c.intime + interval '1 day'
      AND lower(trim(e.medication)) = 'alteplase'
      AND e.event_txt IN (
          'Administered', 'Delayed Administered', 'Started',
          'Delayed Started', 'Started in Other Location'
      )

    UNION

    SELECT DISTINCT c.stay_id
    FROM cohort AS c
    INNER JOIN mimiciv_icu.inputevents AS inp
        ON inp.stay_id = c.stay_id
    INNER JOIN mimiciv_icu.d_items AS item
        ON item.itemid = inp.itemid
    WHERE inp.starttime >= c.intime - interval '6 hour'
      AND inp.starttime <= c.intime + interval '1 day'
      AND lower(trim(item.label)) = 'alteplase (tpa)'
      AND COALESCE(inp.amount, 0) > 0
      AND COALESCE(inp.statusdescription, '') <> 'Rewritten'
),
therapeutic_anticoagulation AS (
    SELECT DISTINCT c.stay_id
    FROM cohort AS c
    INNER JOIN mimiciv_hosp.emar AS e
        ON e.hadm_id = c.hadm_id
    WHERE e.charttime >= c.intime - interval '6 hour'
      AND e.charttime <= c.intime + interval '1 day'
      AND (
          (
              lower(trim(e.medication)) IN (
                  'apixaban', 'rivaroxaban', 'dabigatran etexilate',
                  'warfarin', 'enoxaparin sodium'
              )
              AND e.event_txt IN ('Administered', 'Delayed Administered')
          )
          OR (
              lower(trim(e.medication)) IN ('heparin', 'argatroban', 'bivalirudin')
              AND e.event_txt IN (
                  'Started', 'Restarted', 'Delayed Started',
                  'Started in Other Location'
              )
          )
      )

    UNION

    SELECT DISTINCT c.stay_id
    FROM cohort AS c
    INNER JOIN mimiciv_icu.inputevents AS inp
        ON inp.stay_id = c.stay_id
    INNER JOIN mimiciv_icu.d_items AS item
        ON item.itemid = inp.itemid
    WHERE inp.starttime >= c.intime - interval '6 hour'
      AND inp.starttime <= c.intime + interval '1 day'
      AND lower(trim(item.label)) IN (
          'heparin sodium', 'argatroban', 'bivalirudin (angiomax)',
          'enoxaparin (lovenox)', 'coumadin (warfarin)'
      )
      AND COALESCE(inp.amount, 0) > 0
      AND COALESCE(inp.statusdescription, '') <> 'Rewritten'
),
extracted_variables AS (
    SELECT
        c.subject_id,
        c.hadm_id,
        c.stay_id,
        c.intime,
        c.outtime,
        c.first_careunit,
        det.gender,
        det.race,
        det.admission_age AS age,
        det.dod,
        adm.insurance,
        adm.admission_type,
        adm.marital_status,
        lab.albumin_min,
        lab.abs_lymphocytes_min,
        lab.abs_neutrophils_max,
        lab.rdw_max,
        lab.creatinine_max,
        lab.wbc_max,
        lab.hemoglobin_min,
        lab.platelets_min,
        lab.inr_max,
        vit.mbp_mean,
        gcs.gcs_min,
        sofa.sofa,
        com.charlson_comorbidity_index,
        com.myocardial_infarct,
        com.congestive_heart_failure,
        com.cerebrovascular_disease,
        com.dementia,
        com.chronic_pulmonary_disease,
        com.renal_disease,
        com.mild_liver_disease,
        com.malignant_cancer,
        com.severe_liver_disease,
        com.metastatic_solid_tumor,
        wt.weight_admit,
        wt.weight,
        ht.height,
        CASE WHEN vent.stay_id IS NOT NULL THEN 1 ELSE 0 END AS ventilation_24h,
        CASE WHEN vaso.stay_id IS NOT NULL THEN 1 ELSE 0 END AS vasoactive_24h,
        CASE WHEN throm.stay_id IS NOT NULL THEN 1 ELSE 0 END AS thrombolysis_early,
        CASE WHEN anticoag.stay_id IS NOT NULL THEN 1 ELSE 0 END AS therapeutic_anticoagulation_early,
        EXTRACT(EPOCH FROM (det.dod::timestamp - c.intime)) / 86400.0 AS observed_death_days
    FROM cohort AS c
    LEFT JOIN mimiciv_derived.icustay_detail AS det
        ON det.stay_id = c.stay_id
    LEFT JOIN mimiciv_hosp.admissions AS adm
        ON adm.hadm_id = c.hadm_id
    LEFT JOIN mimiciv_derived.first_day_lab AS lab
        ON lab.stay_id = c.stay_id
    LEFT JOIN mimiciv_derived.first_day_vitalsign AS vit
        ON vit.stay_id = c.stay_id
    LEFT JOIN mimiciv_derived.first_day_gcs AS gcs
        ON gcs.stay_id = c.stay_id
    LEFT JOIN mimiciv_derived.first_day_sofa AS sofa
        ON sofa.stay_id = c.stay_id
    LEFT JOIN mimiciv_derived.charlson AS com
        ON com.hadm_id = c.hadm_id
    LEFT JOIN mimiciv_derived.first_day_weight AS wt
        ON wt.stay_id = c.stay_id
    LEFT JOIN mimiciv_derived.first_day_height AS ht
        ON ht.stay_id = c.stay_id
    LEFT JOIN ventilation AS vent
        ON vent.stay_id = c.stay_id
    LEFT JOIN vasoactive_drug AS vaso
        ON vaso.stay_id = c.stay_id
    LEFT JOIN thrombolysis AS throm
        ON throm.stay_id = c.stay_id
    LEFT JOIN therapeutic_anticoagulation AS anticoag
        ON anticoag.stay_id = c.stay_id
),
analysis_dataset AS (
    SELECT
        *,
        COALESCE(observed_death_days, 365.0) AS death_days,
        LEAST(GREATEST(COALESCE(observed_death_days, 365.0), 0.01), 365.0) AS time365,
        CASE WHEN observed_death_days BETWEEN 0 AND 365 THEN 1 ELSE 0 END AS event365,
        CASE WHEN observed_death_days BETWEEN 0 AND 30 THEN 1 ELSE 0 END AS event30,
        CASE WHEN observed_death_days BETWEEN 0 AND 90 THEN 1 ELSE 0 END AS event90,
        CASE WHEN observed_death_days BETWEEN 0 AND 180 THEN 1 ELSE 0 END AS event180,
        10 * albumin_min + 5 * abs_lymphocytes_min AS pni
    FROM extracted_variables
)
SELECT
    subject_id, hadm_id, stay_id, intime, outtime, first_careunit,
    gender, race, age, dod, insurance, admission_type, marital_status,
    albumin_min, abs_lymphocytes_min, abs_neutrophils_max, rdw_max,
    creatinine_max, wbc_max, hemoglobin_min, platelets_min, inr_max,
    mbp_mean, gcs_min, sofa, charlson_comorbidity_index,
    myocardial_infarct, congestive_heart_failure, cerebrovascular_disease,
    dementia, chronic_pulmonary_disease, renal_disease, mild_liver_disease,
    malignant_cancer, severe_liver_disease, metastatic_solid_tumor,
    weight_admit, weight, height,
    ventilation_24h, vasoactive_24h, thrombolysis_early,
    therapeutic_anticoagulation_early,
    death_days, time365, event365, event30, event90, event180, pni
FROM analysis_dataset
ORDER BY subject_id;

