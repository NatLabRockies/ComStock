# Commercial gap model changes, December 2026

## 1. Scope

Branch `gap_model_fixes` (code in `postprocessing/comstockpostproc/gap/`) has these changes:

- Corrections to errors in the original model.
- A port from pandas to polars.
- Versioned outputs, a summary report and an OEDI upload function.
- Support for new ComStock and ResStock releases.
- A new industrial model that uses data from Evolved Energy Research (EER).
- A correction for bad data in the first hours of the year.

Commits 29c89531, b2dda611 and 5efb1aec contain the first three items. Commit 5e725565 adds the ResStock release support, b3bd0f07 the EER industrial model and eddecac9 the first-hours correction. No results are on OEDI yet.

## 2. Gap definition

The model calculates the gap for each balancing authority (BA) and for each hour. The model then divides the gap among counties.

**Gap = EIA-930 demand − T&D losses − transportation − ResStock − ComStock − industrial**

All the data uses one clock: Eastern Standard Time, hour-ending, 2018.

## 3. Error corrections (Phase 1)

- **T&D losses.** EIA-930 demand includes transmission and distribution (T&D) losses. The original gap kept these losses. The model now subtracts them. It uses the annual losses for each BA from the EIA-861 Operational Data. The hourly losses follow the load: 70% of the losses go with the square of the load and 30% go in proportion to the load.
- **Transportation.** The model now subtracts EIA-861 transportation sales, with a flat hourly shape.
- **EIA-861 sales.** The model now uses one shared filter for EIA-861 sales. The model keeps the utility 99999 rows, because EIA uses them to reconcile the retail-choice sales. If the model removes these rows, PJM industrial sales decrease by 81 TWh.
- **Missing BAs.** Three BAs (GVL, HST and NSB) no longer drop out of the gap when one component is missing. The model now sets a missing component to zero.
- **Behind-the-meter rows.** The filter for EIA-861 behind-the-meter rows did not match the EIA text. It now matches.
- **Retail marketers.** Eight retail-marketer utilities have sales in two BAs. Before, the model counted those sales in both BAs. The model now divides them by customer share.
- **County fractions.** The county allocation counted motels and large grocery stores as gap buildings. It now counts them as ComStock buildings. This change has no effect on BA or national totals.
- **Saved files.** The names of the saved intermediate files now include the dataset versions. Before, a run could use files from a different version.

**Result:** the published gap decreased from 670.1 TWh to 486.9 TWh. Almost all of this decrease comes from the losses (196.9 TWh) and transportation (7.7 TWh). Negative BA-hours increased from 86,899 to 122,046.

## 4. Polars port (Phase 2)

- All hourly data is now in long polars tables, and all allocation steps check that energy is conserved.
- The model saves the processed data as parquet files. It uses a saved file again only if the run parameters are the same.
- The port found one more error, in the original ResStock calibration. The calibration used integer temperatures, so the model predictions were rounded down to whole kWh per day. The new code uses decimal values. Result: the gap changes by −2.5 TWh.
- The run time decreased from 76 s to approximately 40 s.

## 5. Outputs, report and upload

- Each run writes its outputs to its own folder. The folder name includes the ComStock, ResStock and industrial versions.
- A manifest file records the versions, the run options and the git commit.
- Each run writes a summary report. The report includes:
  - Negative hours, with their distribution across BAs and counties.
  - The average national daily gap profile.
  - The stacked components on the peak day.
  - Monthly totals and a load duration curve.
  - A comparison with EIA-861 commercial sales.
- A comparison tool writes a report that compares two runs.
- An upload function copies a run to the OEDI folder for its ComStock release. By default, it does not upload (it only shows the files). It does not replace an existing upload unless you tell it to. It does not upload a run that uses restricted data.

## 6. New ComStock and ResStock releases

- **ComStock amy2018_r1_2026:** ComStock total energy decreased from 967 TWh to 862 TWh. Most of the decrease is at summer midday. Some states changed much more than others, for example Idaho ×0.55 and Virginia ×0.60. The ComStock team must confirm that these changes are correct.
- **ResStock amy2018_r1_2025:** the new release uses new table names. It also includes Alaska and Hawaii. These two states have no daily degree-day data, so the model does not use them in the calibration. The calibration keeps the annual ResStock energy for each BA the same as before. Only the shape within the day changes: the evening peak is sharper.

## 7. EER industrial model

- **Model.** The model fits a calendar shape for each state. The shape uses month, day type (with a separate type for holidays) and hour. A daily factor, from heating and cooling degree days, adjusts this shape. The model then scales its result to EIA-861 industrial sales for each state and BA.
- **Fit.** The fit does not use the 2018 data. Against the 2018 EER data, the hourly error (CV(RMSE)) is 4.7% for the median state. The error of the old industrial model (from FirstEnergy load research data) at BA level is 13.1%.
- **Effect.** The annual industrial energy does not change. Approximately 30 TWh of gap moves from summer to winter.
- **Restrictions.**
  - The model uses restricted EER data. Do not publish results from this model until EER approves.
  - The coefficient file stays in the restricted OneDrive folder. It is not in the repository.
  - The upload function does not upload a run that uses this model.
- **Known issue.** The EER model's seasonal difference (summer to winter) is approximately two times the difference in the EIA-861 monthly industrial sales. A monthly calibration to EIA-861 is a possible correction. This correction is not done.

## 8. Correction for the first hours of the year

- **Problem.** The ComStock and ResStock simulations use local standard time. The OEDI data uses Eastern time. So in each state, the hours before local midnight on 1 January contain data from the evening of 31 December. This affects:

  | Time zone | Bad hours |
  |---|---|
  | Central | 1 |
  | Mountain | 2 |
  | Pacific | 3 |
  | Alaska | 4 |
  | Hawaii | 5 |

  This problem is in the OEDI data, not in the gap model code.
- **Effect.** The problem caused a gap peak at 01:00 on 1 January. In one run, this hour was the national gap peak (137.5 GW).
- **Correction.** For each state, the model replaces the bad hours with the same hours from 2 January. The model uses the time zone that has most of the state's load.
- **Result.** Annual totals change by less than 0.03 TWh, and the false peak is gone.
- **Limit.** In states that are in two time zones, a small error stays in the counties of the second zone.

## 9. Results: old run compared with new runs

| | Old run | New run, FirstEnergy industrial | New run, EER industrial |
|---|---|---|---|
| ComStock version | amy2018_r3_2025 | amy2018_r1_2026 | amy2018_r1_2026 |
| ResStock version | 2024 release 2 | amy2018_r1_2025 | amy2018_r1_2025 |
| ComStock (TWh) | 967.0 | 862.2 | 862.2 |
| Published gap (TWh) | 484.4 | 575.2 | 575.5 |
| Gap share of EIA-930 demand | 11.8% | 14.1% | 14.1% |
| Negative BA-hours | 26.4% | 22.0% | 21.7% |
| National hours with a negative gap | 252 | 16 | 14 |
| Gap at the EIA-930 peak hour (GW) | 64.1 | 86.7 | 56.8 |

## 10. Open items

1. Get EER approval before you publish results from the EER industrial model.
2. Decide if the EER monthly totals must be calibrated to EIA-861 monthly industrial sales.
3. Tell the ComStock and ResStock data teams about the bad first hours in the OEDI data.
4. Ask the ComStock team to confirm the state totals that changed in amy2018_r1_2026.
5. For 31 of 53 BAs, the EIA-861 BA codes do not agree well with the EIA-930 BA areas. This limits the accuracy of the gap for each BA.
6. Make the runs again from the committed code, so that each manifest shows the correct commit.
7. Upload to OEDI only when you approve it.
