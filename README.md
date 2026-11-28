# MIMIC_PNI_Mortality_extraction
These files are pure PostgreSQL scripts that can be pasted directly into or loaded into the Navicat query editor; no Python or R is required.

Before Running:
1. Connect to the PostgreSQL database containing the MIMIC-IV v3.0 data within Navicat.
2. Ensure that the current database is set to `mimic-iv`.
3. Confirm that you have read access to the `mimiciv_hosp`, `mimiciv_icu`, and `mimiciv_derived` schemas. 
