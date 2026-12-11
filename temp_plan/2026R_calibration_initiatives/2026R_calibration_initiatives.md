# 2026R calibration initiatives

Ten model-side items to calibrate, add or refine in ComStock for the release after 2026 R1. This file gives the
evidence behind each item and the context a later session needs to continue the work.

| | |
|---|---|
| Written | 2026-12-11, at the end of the 2026 R1 release work |
| Status | Proposal only. Nothing is implemented. No simulation was run. |
| Branch | `ccaradon/2026R_calibration_initiatives`, cut from the 2026 R1 release branch `ccaradon/sdr_2026_r1` at `099e5181`, no upstream |
| Code read | ComStock `099e5181`. ComStock-Typical `c444e474` (the commit that `resources/Gemfile` pins). Sampling tables `sampling/tsvs/tsvs-v34.zip`. |
| Data read | The published 2026 R1 comparison package (CBECS 2018 and meter data, with 2025 R3 beside it) and the CBECS 2018 microdata as processed by comstockpostproc |
| Plan | The owner intends to pick this up a few weeks after 2026-12-11 |

## Summary

- 2026 R1 is closer to the references than 2025 R3 on the totals. Electricity is +12.6% against CBECS (2025 R3:
  +26.3%). Natural gas is -6.7% (-3.4%). Site energy of the fuels CBECS surveys is +4.2% (+13.6%) and inside the
  CBECS 95% interval. The daily load shape differs from the meters by a median 5.8% (8.0%).
- The remaining differences are in the split: by end use, by building type, by building size, and between day
  and night. The ten items below address the largest of them.
- Every cause in this file is read from code and data. None is tested by simulation. Each item says what the
  evidence is, what the code does, what to try first, and how sure the reading is.
- Some items push energy up (hospitals, refrigeration, hot water, plug loads) and some push it down (schools,
  restaurants, electric heating). The national totals may move little while the split improves.
- Four statements changed after the list was first given in conversation. See "Corrections".
- To continue the work, read "Request and scope" and "Working rules that apply" first, then the item you work
  on. "Supporting numbers" and `outputs/` hold the tables.

## Folder contents

| Path | Contents |
|---|---|
| `2026R_calibration_initiatives.md` | This file |
| `scripts/` | Six read-only analysis scripts. They make every number in this file. |
| `outputs/` | The scripts' text output on 2026-12-11: the full tables by building type and by region |

The folder is under `temp_plan/`. The repository's shared `.git/info/exclude` ignores `temp_plan/`, so add new
files with `git add -f`. Planning files are removed from a branch before its pull request.

## Request and scope

The owner's words on 2026-12-11:

> "I am curious if you could make a list of 10 things you would try to calibrate/add/refine in the models to make
> comstock better for the next release. You can look at the repo itself too, as well as the dashboard, and
> comstock-typical."

> "Our sampling data used in comstock is possibly more reliable than CBECs for more granular sampling details, so
> we have less confidence in following that too heavily."

> "no need to test right now, just curious."

What follows from this:

- The items are changes to the models, their inputs and their schedules.
- No item re-weights or re-samples the stock to CBECS by vintage, size or region. CBECS floor area in those cuts
  is a weak reference. The scaling of the weights to CBECS floor area by building type stays as it is.
- CBECS is used here in two ways only: fuel totals by building type, and operating characteristics by building
  type (hours open, months in use, share cooled, equipment present).
- Nothing was run. The first step of the later work is the owner's choice of items.

## The references and their weight

| Reference | What it is | Weight | Limits |
|---|---|---|---|
| CBECS fuel totals (`cbecs_value_type = measured`) | Electricity, natural gas, district heating and fuel oil, mainly from supplier billing records | Strong at national and building-type level | Sampling error (95% intervals from replicate weights). About a quarter of the values are imputed. |
| CBECS end uses (`EIA end-use estimate`) | EIA model estimates, not measurements | Weak. Use them to find where to look. | The owner's wording in the package: end-use gaps are "possible suggestions rather than measured ground truth". |
| Meters (AMI) | Interval electricity in 9 regions, 13 building types, 92 type-region cells | Strong for shape, seasonal change and day-night change. Weaker for level. | Electricity only. Meter years 2016, 2018 or 2019 against ComStock's 2018 weather, with no weather normalization. Recorded floor area and building type are not always reliable. Some cells are thin. |
| CBECS characteristics | Survey answers on operation and equipment | Used by building type only | Small samples for grocery (38 records), small hotel (32) and quick-service restaurant (54) |
| ComStock design parameters | Weighted means of the models' own inputs and outputs | Not a reference. It shows what the model does. | |

Two facts that shape every reading:

- By design, ComStock 2026 R1 has the CBECS floor area of each building type. A difference in a building type's
  energy is therefore a difference in intensity.
- An end-use difference against EIA's estimate is not proof of an error. Cooling is the example: +99% against
  the estimate, but the meters do not show an excess of that size (item 8). Check the meters' seasonal change
  in `ami_hourly_profiles.csv` before calling an electric end use wrong.

## The ten items

The order is a rough priority: size of the gap, strength of the evidence, and effect on upgrade results.

### 1. Electric heating intensity

**Evidence**

- Electric heating is 280.6 TBtu against EIA's estimate of 152.0 (+84.6%). 2025 R3 was 244.6 (+60.9%), so it
  moved further away.
- The fuel mix is not the cause nationally. Electricity is the main heating fuel for 35.7% of heated floor area
  in ComStock and 33.4% in CBECS. By type the share differs: quick-service restaurant -20.2 points, small hotel
  -17.5, outpatient +10.3, grocery +8.8, standalone retail +8.6, medium office +7.5.
- The meters agree in direction. From shoulder to winter weekdays, daily electricity rises by a median
  3.3 Wh/ft2 per day in ComStock and falls by 0.6 in the meters. ComStock's change is higher in 56 of 92 cells:
  warehouse 8 of 9, small office 7 of 9, full-service restaurant 8 of 9, quick-service restaurant 7 of 7.
  ComStock is lower for small hotels (0 of 5) and large offices (1 of 6).
- By type against EIA's estimate: warehouse +31 TBtu (+158%), primary school +18 (+160%), secondary school +17
  (+186%), medium office +13 (+134%), standalone retail +13 (+124%), small office +13 (+104%), full-service
  restaurant +9 (+163%), outpatient +9 (+220%).

**Code**

- Unitary heat pumps allow supplemental heat below 40 F outdoor temperature (ComStock-Typical
  `prototypes/common/objects/Prototype.hvac_systems.rb` lines 2929, 2942, 3346, 4002, 5606). The single-speed
  DX heating coil stops the compressor below -12.2 C, which is 10 F (`hvac/components/coil_heating_dx_single_speed.rb:169`).
  The values are verified. Which call builds each ComStock system type is not traced.
- Every warehouse space type is heated. A spec override heats both storage space types to 61 F
  (`resources/create_custom/comstock_building_types.json:3548`). Warehouse offices are at 68 F. CBECS has 52.6%
  of warehouse floor area heated.
- Heating is sized at 1.25 times the design load and cooling at 1.15 (`standards/Standards.Model.rb:2466`, called
  at `create_typical/create_typical.rb:1055` for every system but ideal air loads).
- PTHP units use OpenStudio defaults for these limits (subagent's reading, not re-read).

**Try first**

- Split ComStock's electric heating by HVAC system type and by building type from the published metadata. This
  needs no simulation. Then split a few models into heat pump compressor, supplemental heat and resistance
  heat with coil-level outputs.
- Review the 40 F supplemental-heat limit and the supplemental-heat control (staging and lockout). These decide
  how much of a heat pump building's heating is resistance heat.
- Sample a heated share of floor area for warehouses, together with the setpoint of the heated part.

**Cautions**

- Warehouse natural gas now matches CBECS (-4.6%; 2025 R3 was -47.3%) after the 61 F storage setpoint. A heated
  share alone would lower both fuels again. CBECS's half-heated warehouses imply a heated half that is warmer
  than 61 F.
- This item sets the baseline of every heat pump measure. A baseline with too much resistance heat overstates
  heat pump savings.

### 2. Schools

**Evidence**

- Electricity is +65.9% for primary schools (253.6 against 152.9 TBtu) and +31.3% for secondary schools (230.4
  against 175.5). Together that is +156 TBtu, the largest gap of any building type. 2025 R3 was +83.3% and +45.4%.
- Natural gas is +44.9% for secondary schools (outside the CBECS interval) and +18.3% for primary schools (inside).
- Against EIA's estimates (primary / secondary): cooling +117% / +101%, fans +169% / +95%, electric heating
  +160% / +186%, gas heating +23% / +69%, interior equipment -25% / -45%.
- Meters, primary schools, 7 regions. ComStock's annual level is within -1% to +11% of the meters in four
  northern regions (Pepco, VEIC, PGE, Fort Collins). It is 1.8 to 2.0 times the meters in the three southern
  regions (EPB, Tallahassee, Horry).
- In the southern regions the excess is in every season. In EPB and Horry it is largest in winter. EPB winter
  weekdays: 52.4 against 19.9 Wh/ft2 per day, of which 21.9 is ComStock electric heating. Horry: 56.8 against
  27.5, with 24.4 of electric heating. Horry is a thin cell (80% uncertainty 0.77). In Tallahassee the excess
  is 20 to 24 Wh/ft2 per day in every season.
- CBECS: 72.0% of primary school floor area and 65.3% of secondary school floor area is in buildings used fewer
  than 12 months a year. Schools are open 53 and 60 hours a week. 17.0% of secondary school buildings have no
  cooling.

**Code**

- The default occupancy, lighting and equipment schedules for schools have a summer period (2018-06-01 to
  2018-09-01) with lower peaks, and weekend and holiday rows with a peak of 0
  (`schedules/data/default_occupancy_schedules.json`).
- The thermostat schedules do not. They have one weekday profile and one Saturday and Sunday rule for the whole
  year (`thermal_zone/thermostat_schedules.rb:152-182`). The rule is built from the sampled operating hours
  (`thermal_zone/thermostat_schedules.rb:424-435`, `create_typical/create_typical.rb:850-857`). Every
  `weekend_start_time` option but NA turns it on (`national/housing_characteristics/options_lookup.tsv:3955-3958`).
- The sampled hours for schools are 10.1 h on weekdays and 10.4 h on weekend days (tsvs-v34).
- So school HVAC holds occupied setpoints for about 10 hours on weekend days, on holidays and through the summer,
  while occupancy is zero or low. ComStock school HVAC electricity on a weekend day is 75% of a weekday's.
- Design outdoor air is 0.40 cfm/ft2 (primary) and 0.50 (secondary). The mean of all types is 0.24.

**What the meters say about the schedule finding**

- Summer is not confirmed as an electricity error. In the four northern regions, ComStock's summer weekdays are
  6 to 7% below the meters (Fort Collins 30.8 against 33.2 Wh/ft2 per day, PGE 26.8 against 28.5, Pepco 42.3
  against 45.5, VEIC 29.3 against 31.1). The metered schools use more on summer weekdays than on shoulder
  weekdays in all 7 regions, including Vermont, where the summer months are July and August.
- Weekends are not visible in total electricity. The weekend-to-weekday ratio of total electricity is 0.65 in
  ComStock and 0.64 in the meters.
- Natural gas is not metered, so the effect of weekend and holiday setpoints on gas heating is untested.

**Try first**

1. Find why southern schools use so much electric heat: the heating fuel and system mix by region, heat pump
   supplemental heat (item 1) and outdoor air.
2. Give thermostats and HVAC availability the weekend and holiday rows of the occupancy schedules, and measure
   the effect on gas heating first.
3. Treat the summer calendar as a lower priority for electricity. The meters do not ask for less summer use.

**Cautions**

- EnergyPlus 25.1 to 26.1 has a defect in `AvailabilityManager:OptimumStart`: a fan-schedule day that is all off
  gives garbage setpoints and fatal errors that depend on the machine. A tested workaround is one "on" timestep
  from 00:00 to 00:15 on all-off days. Any change that gives school air loops all-off days is exposed.
- The DOE Ref fixed-damper rule (item 4) lowers outdoor air in older multizone VAV schools and hides part of the
  school gas excess. Removing the rule would add 8 to 20% to school gas.
- Both school types report many unmet heating hours (528 and 334 h per year). The metric counts every hour and
  any zone (see item 4).

### 3. Hospitals

**Evidence**

- Electricity is -18.7% (180.5 against 222.1 TBtu) and natural gas is -43.0% (97.0 against 170.1). Both are
  outside the CBECS interval. 2025 R3 was -13.6% and -25.9%, so both moved further away.
- District heating is -57.7% (15.3 against 36.3 TBtu). District heat serves 21.6% of heated hospital floor area
  in ComStock and 29.0% in CBECS.
- Against EIA's estimates: fans -62% (-40 TBtu), gas heating -29% (-30), gas water heating -80% (-20), gas
  equipment -52% (-22), electric equipment -17% (-15), refrigeration -90% (-8). Cooling is +37%.
- Meters, 2 regions. ComStock's annual level is 0.41 of the meters in Pepco (80% uncertainty 0.12) and 0.83 in
  EPB (a thin cell, 0.54). The night load is 1.82 against 4.48 W/ft2. The midday load is 3.96 against 5.33.
  The base load is 54% of the peak in ComStock and 85% in the meters.
- Site EUI by building: the ComStock median is 152 kBtu/ft2 and the CBECS median is 205.
- CBECS: every hospital is open 168 hours a week. Data centers are in buildings with 60% of hospital floor area,
  servers 94%, walk-in refrigeration 95%, a building automation system 94%.

**Code**

- Hospitals sample operating hours like every other type: 9.4 h expected on weekdays (no option above 14.75 h)
  and 10.4 h on weekend days. The design parameter table shows 9.54 and 10.67 h.
- In the building spec (`comstock_building_types.json:326-513`), five space types have occupancy that does not
  follow the building hours: nurses station, patient room, exam/treatment, emergency room and food preparation.
  They are 44% of hospital floor area. The other 56% follows the sampled hours: corridor, electrical/mechanical,
  lobby, dining, office, operating room, laboratory, physical therapy and imaging.
- A thermostat override for every space type sets both setbacks to 0, so setpoints hold all day.
- Thermostat setpoints, lighting and plug-load base levels, and night fan operation are not sampled for hospitals.
- The kitchen hot water draw is overridden to 0.006 gph/ft2 (`comstock_building_types.json:498`).
- There are no humidifiers (2026 R1 has them only on large-office data center units), and no laundry,
  sterilization or steam process loads (subagent's search, not re-read).

**Try first**

- Make 24-hour operation the default for hospitals: equipment, lighting, fans and ventilation in clinical areas,
  with minimum airflow set by air-change rates.
- Add the process loads: sterilization, laundry, imaging equipment, and a data center share.
- Review the hot water draw (item 7) and the heating fuel shares.

**Cautions**

- Only two metered regions have hospitals, and one is thin. The CBECS fuel totals are the stronger evidence here.
- Hospitals are 3.7% of floor area but 436 TBtu of CBECS site energy, and ComStock is 139 TBtu (-31.9%) below it.

### 4. Heating in large buildings

**Evidence**

- Natural gas intensity against CBECS by building size: +80.5% (1,000 to 5,000 ft2), +53.0% (5,000 to 10,000),
  +24.3% (10,000 to 25,000), -6.7% (25,000 to 50,000), -26.7% (50,000 to 100,000), -25.0% (100,000 to 200,000),
  -54.7% (200,000 to 500,000), -55.0% (500,000 to 1 million), -33.6% (above 1 million). These are intensities,
  so a different floor-area mix does not explain them.
- Natural gas by type: medium office -42.3%, large office -36.7%, hospital -43.0%, strip mall -27.7%. All four
  are outside the CBECS interval.
- District heating is -59.1% (39.5 against 96.6 TBtu; 2025 R3 -55.3%). For large offices it is -37.0%, although
  district heat serves a larger share of heated floor area in ComStock (20.1%) than in CBECS (17.0%).
- Large-office site energy matches CBECS (-0.5%) because electricity (+13.1%) offsets the heating shortfall.
- Against EIA's estimates, large and medium offices have low fans (-51%, -28%) and low gas heating (-26%, -36%)
  together with high cooling (+198%, +113%).
- Unmet heating hours per year: large office 566, primary school 528, hospital 355, secondary school 334, medium
  office 294 (2025 R3: 817, 720, 515, 773, 280).

**Code**

- The VAV box minimum is 0.3 in the DOE Ref and 90.1-2004 and 90.1-2007 prototypes. Newer templates set it by
  reheat type (subagent's reading: 0.2 for hot-water reheat). The models' average VAV flow is 32% of design.
- The DOE Ref fixed-damper rule (ComStock-Typical `d73a42c`, healthcare exempt in `f328daa`) lets outdoor air
  fall with supply flow in multizone VAV systems with DOE Ref HVAC templates. Measured on 2026-11-02 and
  2026-11-04: outdoor air -28 to -44% in two test buildings, and heating gas -36 to -43% in the affected
  buildings nationally. Removing the rule would add 11 to 13% to office gas. Option b (apply the rule only
  before the state's mechanical code required the control) would add 2.6 to 3.3%. Option b is implemented but
  not committed, and it waits for sign-off.
- The hot water loop supplies 180 F with a 20 R temperature difference and no reset. The reset call is commented
  out at `standards/Standards.PlantLoop.rb:11` (`prototypes/common/objects/Prototype.hvac_systems.rb:42-109`).
- Templates before 90.1-2004 use a constant boiler efficiency curve (`standards/Standards.BoilerHotWater.rb:99`),
  with no standby, cycling or distribution loss.

**Try first**

- Trace the unmet heating hours by zone and hour in a few large offices. An under-heated zone is under-counted
  heating energy.
- Test higher VAV box minimums by vintage and control type. Low fans and low reheat with high cooling is the
  pattern that minimums below field practice would give.
- Add plant losses for older systems: standby, cycling and distribution.
- Settle the outdoor-air rule.

**Cautions**

- ComStock's unmet hours count every hour of the year and any zone, not occupied hours. Read the datapoint's
  "Time Setpoint Not Met" table by zone before you blame capacity or controls.
- The outdoor-air rule alone cannot close the office gap: it is worth 11 to 13% against a gap of 37 to 42%.
  It also raises school gas, which is already high. In the November test run, option b moved primary-school
  gas from just inside the CBECS interval to just above it.
- The CBECS size bins are a granular cut. The gas pattern is in intensities and is consistent across five bins,
  but treat the size of each bin's gap with care.

### 5. Restaurant kitchens, in restaurants and strip malls

**Evidence**

- Fans against EIA's estimates: full-service restaurant +220% (+30 TBtu), quick-service restaurant +114% (+9),
  strip mall +107% (+54, the largest fan gap of any type).
- ComStock restaurant fans use 36.2 (full service) and 44.4 (quick service) Wh/ft2 per day in every season.
  That is more than a full-service restaurant's electric plug and cooking load (33.5). The fans stay at 1.03
  and 1.23 W/ft2 from midnight to 05:00.
- In the meters, restaurant electricity falls from shoulder to winter weekdays (-8.7 and -24.1 Wh/ft2 per day).
  In ComStock it rises (+12.7 and +15.7), on electric heating of 32.9 and 43.9 Wh/ft2 per day in winter.
- Gas heating against EIA's estimates: full-service restaurant +159% (+30 TBtu), quick-service +89%.
- CBECS fuel totals: full-service electricity +29.1% (outside the interval) and gas +19.3%; quick-service
  electricity +10.2% and gas +40.2% (outside).
- Strip malls: the sampling puts restaurant space in 95% of them, 20% of floor area on average, and every strip
  mall gets a kitchen type. Strip-mall electricity is +19.4% against CBECS and gas is -27.7%.

**Code**

- Design outdoor air is 1.03 cfm/ft2 for full-service restaurants, 0.83 for quick-service and 0.44 for strip
  malls. The mean of all types is 0.24. My reading is that kitchen exhaust make-up sets these values. It is not
  traced.
- Night fan operation is sampled for restaurants: fan on with ventilation 36%, cycling with ventilation 54%,
  cycling without ventilation 10%. 44% (full service) and 53% (quick service) have no thermostat setback.

**Try first**

- Tie kitchen hood exhaust and make-up air to cooking hours, and check what runs from midnight to 05:00.
- Review how make-up air is heated, and to what temperature.
- Check the restaurant share of strip malls against tenant data.

**Cautions**

- ComStock strip malls are 1.4 to 5.2 times the metered level in all 9 regions. Do not read this as a factor-of-two
  error. Strip-mall tenants often have their own meters, so the floor area matched to a meter is very uncertain.
  CBECS, with whole-building bills, has strip-mall electricity at +19.4%.
- Quick-service restaurants are 0.68 of the metered level (median), with a night load of 4.8 against 7.0 W/ft2.
  The fan excess and a refrigeration and equipment shortfall (item 6) may hide each other in the total.

### 6. Refrigeration and other always-on loads outside grocery

**Evidence**

- Refrigeration is 80.3 TBtu against EIA's estimate of 250.4 (-67.9%). This is the largest shortfall of any
  electric end use. 2025 R3 had 108.0.
- By type against EIA: strip mall -55 TBtu (ComStock has 0; 2025 R3 had 25), full-service restaurant -25 (-69%),
  standalone retail -16 (ComStock has 0), large hotel -14 (-86%), warehouse -13 (0), hospital -8 (-90%),
  quick-service restaurant -8 (-58%). Grocery matches (+1%).
- Electric plug and process loads are -16.0% (-138 TBtu): standalone retail -29 (-47%), grocery -27 (-62%),
  secondary school -27 (-45%), medium office -17, large hotel -16, hospital -15. Large office is +19 (+20%).
- Standalone retail has the lowest plug-load density of all types, 0.39 W/ft2. The mean is 1.00 (2025 R3: 1.29).
- Meters: ComStock's base load is a smaller share of its peak than the meters' in 73 of 92 cells (median
  -10.6 points; 2025 R3 had 81 cells and -16.5). After hospitals (item 3), standalone retail has the largest
  gap: 24% against 52%, with a night load of 0.56 against 0.96 W/ft2.
- CBECS: walk-in units are in buildings with 68% of strip-mall floor area and 29% of standalone retail floor
  area. Refrigerated cases: 73% and 39%. Servers are in buildings with 61% of all floor area, and data centers 14%.

**Code**

- Refrigerated cases exist only for grocery and supermarket (`refrigeration/data/typical_refrigerated_cases.csv`).
- Walk-ins exist only for restaurants, hospitals, large hotels, schools and grocery
  (`refrigeration/data/typical_refrigerated_walkins.csv`). There are no rows for strip malls, standalone retail,
  offices, warehouses, outpatient or small hotels.
- The sampling switch `include_refrigeration_technology_level` is "no" for strip malls, standalone retail,
  offices, outpatient, small hotels and warehouses.
- Reach-in units, vending machines and ice makers are not modeled as refrigeration.
- Data centers are an office subtype only (38% of large offices and 20% of medium offices).

**Try first**

- Find why strip-mall refrigeration went from 25 TBtu in 2025 R3 to 0 in 2026 R1, and give strip-mall food
  tenants walk-ins again.
- Add plug-in refrigeration by building type as a schedule that runs all day.
- Add a sampled server-room load outside large offices.

**Cautions**

- Leave retail lighting at night alone. 55% of retail is sampled with lighting all off at night, and CBECS has
  22% of standalone retail floor area lit during off hours.
- The by-type refrigeration targets are EIA estimates. The meters' night load is the measured check.

### 7. Service water heating

**Evidence**

- Water heating of all fuels is 127.4 TBtu against EIA's estimate of 234.5 (-45.7%). 2025 R3 had 308.4 (+31.5%),
  so the release went from above the estimate to well below it.
- Hot water use fell from 8.41 to 2.67 gal/ft2 per year. Full-service restaurant: 67.5 to 11.3. Hospital: 14.3
  to 2.95. Large hotel: 21.3 to 9.05. Strip mall: 17.1 to 3.03. Large office: 4.68 to 0.76.
- Gas water heating against EIA's estimates: hospital -80% (-20 TBtu), strip mall -63% (-20), large hotel -40% (-17).

**Code**

- Most of the drop is real fixes in ComStock-Typical (`service_water_heating/create_typical.rb:129-162`). Offices
  had matched an assembly-hall record with 70 times the flow. Zone multipliers were counted twice. Point-of-use
  tanks were oversized.
- The rest is new kitchen draws in the building spec: 0.009 gph/ft2 for full-service restaurant food preparation
  (`comstock_building_types.json:66`) against 0.036 in the gem's table
  (`service_water_heating/data/typical_water_use_equipment.json`), and 0.006 for hospitals (line 498). ComStock
  commit `5e9895f1` (2026-10-01) added the restaurant override.

**Try first**

- Keep the fixes. Check the kitchen draws against measured hot water use.
- A plausibility check: 11.3 gal/ft2 per year is about 170 gal a day for a 5,500 ft2 restaurant. The ASHRAE
  handbook value is about 2.4 gal per meal, as I recall it, which gives several times that. Confirm the handbook
  number before you use it.

**Cautions**

- The reference is an EIA estimate. No meter data covers hot water or gas.

### 8. Cooling: settle the target before tuning

**Evidence**

- Cooling is 666.6 TBtu against EIA's estimate of 335.2 (+98.8%). It is high in 14 of 15 types. 2025 R3 was +125.3%.
- The meters do not confirm an error of that size. From shoulder to summer weekdays, daily electricity rises by
  a median 8.4 Wh/ft2 per day in ComStock and 8.1 in the meters. ComStock's rise is higher in 47 of 92 cells.
  As a share of the shoulder level, ComStock's rise is lower: 18.2% against 22.4%.
- By type, ComStock's summer rise is higher than the meters' for large offices (6 of 6 regions), outpatient (7 of
  7), strip malls (9 of 9), standalone retail (7 of 9) and small offices (7 of 9). It is lower for primary schools
  (0 of 7), restaurants (1 of 9 and 1 of 7), hotels and warehouses.
- Against EIA's estimates, the cooling excess is largest where cooling is least used. Intensity by census
  division: New England +224%, West North Central +168%, Pacific +152%, against +56 to +69% in the three southern
  divisions. By vintage: +225% before 1946 and +160% for 1946 to 1959, against +71 to +106% after 1960.
- CBECS: 70.0% of floor area is cooled (ComStock 81.1%). 20.0% of buildings have no cooling: standalone retail
  10.7%, secondary schools 17.0%, grocery 9.1%.

**Code**

- Every type but warehouses cools 99 to 100% of its floor area. CBECS has 76 to 96% by type. The only sampled
  system type without cooling is the residential forced air furnace.
- The most common sampled cooling setpoint is 72 F for retail, schools and restaurants, and 75 F for offices.
- Economizer faults are sampled at 30% (changeover limit) and 35% (damper closed for one month of the year).

**Try first**

- Add a temperature-response comparison from the meter data: daily electricity against outdoor temperature by
  building type and region. It separates cooling from base load without EIA's split. A new dashboard panel
  needs the owner's yes.
- Adjust the cooled share, the setpoints and the economizers only where that comparison shows a gap. The cooled
  share of old buildings in cool climates is the first candidate.

**Cautions**

- My first answer on 2026-12-11 called cooling "about twice too high" as a fact. That holds against EIA's
  estimate only.
- The summer months differ by region (`ami_regions.csv`). In Oregon the summer is August only.

### 9. Buildings that are partly used or partly conditioned

**Evidence**

- ComStock's EUI distributions are too narrow on the low side. With buildings counted equally, ComStock's
  25th-percentile site EUI is above the CBECS median in 7 of 15 types: full-service restaurant, outpatient,
  primary school, standalone retail, secondary school, small office and warehouse. 2025 R3 had 9.
- With floor-area weighting it is 3 of 15 (full-service restaurant, outpatient, primary school). So the missing
  low tail is mostly small buildings, which fits the gas pattern by size in item 4.
- All types together, by building count: the CBECS quartiles are 27, 50 and 87 kBtu/ft2. ComStock's are 52, 77
  and 115.
- CBECS: occupancy is below 90% in buildings with 34 to 42% of the floor area of large offices, medium offices
  and strip malls. CBECS asks this only of some types. 14.3% of all floor area is in buildings used fewer than
  12 months. 70.0% of floor area is cooled and 79.2% is heated.

**Code**

- A search found no vacancy, partial occupancy, months in use or conditioned-area share in the sampling tables
  or the measures (subagent's search, not re-read).
- Occupancy is one national factor: both `baseline_hvac_sizing` options run `adjust_occupancy_schedule` with
  `peak_occ_frac=0.231` (`national/housing_characteristics/options_lookup.tsv:4582` and `:4584`).
- Hospitals, hotels, outpatient and warehouses sample no lighting or plug-load base level. Hospitals, hotels and
  outpatient sample no thermostat setpoint or setback.

**Try first**

- Sample an occupancy level, months in use and a conditioned share by building type. Use CBECS at building-type
  level only.
- Extend the thermostat and base-load sampling to hotels and outpatient.

**Cautions**

- Part of the CBECS low tail may be data quality: imputed bills and partial meters. Do not match the tail exactly.
- These inputs lower energy. Combine them with the items that raise it, or the national electricity total falls
  below CBECS in the types that are already low.

### 10. California operation and efficiency

**Evidence**

- Pacific electricity is +40.9% against CBECS. Floor area explains +18.3% of it, and intensity is +19.2%.
  Pacific cooling intensity is +152% against EIA's estimate.
- One store tested on 2026-11-19 (building 6751, retail, Santa Clara, open 6.75 h a day): the baseline fans run
  at full power for all 8,760 hours. With night cycling applied, baseline fans fall from 33,164 to 9,797 kWh
  (3.4 times) and baseline electricity from 56,006 to 31,197 kWh (1.8 times). Upgrade 1's savings fall from 64.5%
  to 39.8%.
- In the 10k test run, the median baseline fan energy per kW of cooling capacity in California was 1.7 to 3.0
  times the value elsewhere, for every sampled night setting.

**Code**

- The DEER class returns false for `air_loop_hvac_unoccupied_fan_shutoff_required?` for every vintage before
  DEER 2020 (`standards/deer/deer.AirLoopHVAC.rb:4-12`; the comment calls it an LA100 calibration default). So
  California air loops keep an always-on availability schedule.
- ComStock's night-operation measure skips an air loop whose availability schedule is a constant
  (`resources/measures/add_hvac_nighttime_operation_variability/measure.rb:240` and `:273`). So the sampled night
  setting does nothing in California.
- DEER 2017 has a unitary AC efficiency row for split systems only
  (`standards/deer/deer_2017/data/deer_2017.unitary_acs.json`: one row, SEER 14). DEER 2003 and DEER 2020 have a
  single-package row as well. A failed lookup warns and leaves the coil as it was.
- On 2026-11-19 the DEER 2017 buildings had a cooling COP of 2.97 (about SEER 9.7, the DEER 2003 value) on
  PSZ-AC, PTAC, PTHP and residential AC units. DEER 2015 gives 3.82 (SEER 14). PSZ-HP is not affected. 2025 R3
  has the same values. The missing row fits the PSZ-AC result. It does not explain residential AC, which is a
  split system. The cause is not traced. It affects 145 of about 8,600 buildings in the 10k test sample, so
  it is the smaller of the two California findings.

**Try first**

- Let the sampled night operation apply in California. Two routes: require the shutoff for the DEER vintages
  that ComStock uses, or have the night measure build an occupancy-based schedule when the loop schedule is a
  constant.
- Trace the DEER 2017 efficiency lookup for each affected system type, then add the missing rows.

**Cautions**

- Both changes move the baseline of every California upgrade result. California was 26% of upgrade 1's baseline
  fan energy and 31% of its fan savings in the 10k test run.
- The store tested is open about 7 hours a day. Other buildings will change less.
- All-off days on air loops with optimum start are exposed to the EnergyPlus defect in item 2.

## Order of work and expected direction

| Group | Items | Why |
|---|---|---|
| Cause readable in the code | 3, 5, 10, and the weekend part of 2 | Cheapest to try |
| Needs a diagnosis step first | 1, 4, 8, and the southern part of 2 | The data shows the gap but not the cause |
| Additions | 6, 7, 9 | New loads or new sampled inputs |

| Direction | Items |
|---|---|
| Adds energy | 3 (hospitals), 4 (large-building heating), 6 (refrigeration and plug loads), 7 (hot water) |
| Removes energy | 1 (electric heating), 2 (schools), 5 (restaurant fans and heating), 9 (partial use), 10 (California fans) |
| Unknown until measured | 8 (cooling) |

## Corrections since the list was first given (2026-12-11)

1. **Cooling.** My first top-3 answer stated the cooling excess (+99%) as a fact. The reference is EIA's estimate,
   and the meters do not show an excess of that size. Item 8 now starts with the target.
2. **Warehouse heating.** The list said warehouses heat all floor area to 61 F. Precisely: every warehouse space
   type is heated, storage to 61 F and offices to 68 F.
3. **Schools in summer.** The list said schools hold occupied setpoints through the summer and proposed the
   occupancy calendar for thermostats. The code reading stands. The meters do not confirm it as an electricity
   error: ComStock is 6 to 7% below the meters on summer weekdays in the four northern regions. The confirmed
   school excess is in the three southern regions, in every season.
4. **EUI percentiles.** "The 25th percentile is above the CBECS median in 7 of 15 types" holds with buildings
   counted equally. With floor-area weighting it is 3 of 15.
5. **Script.** The `eui` step of `calib_look.py` printed a mean over building types under the label "All". It now
   prints each building type.

## What was looked at and left off the list

- **Floor area by vintage, size and region.** ComStock has +54% floor area before 1946, -48% for 2013 to 2018,
  +69% for 5,000 to 10,000 ft2, and -62 to -75% above 500,000 ft2 against CBECS. The owner's direction is not to
  re-weight to these.
- **Electricity intensity by vintage.** Electricity intensity is 48 to 58% above CBECS before 1960 and within
  -4 to +16% after. It supports items 8 and 9 (old buildings that are less cooled and less equipped), but it is a
  granular CBECS cut, so it is not an item.
- **Lighting.** Interior plus exterior lighting is +21.3% against EIA's estimate (+98 TBtu). Interior lighting
  alone equals the estimate. The night-load evidence points the other way for retail, so no item.
- **Occupant hours.** Occupant equivalent full-load hours fell from 2,200 (2025 R3) to 580 (2026 R1). The 0.231
  occupancy factor was in both releases. The cause is not found.
- **Roll-up doors in exterior lighting.** `exterior_lighting/information.rb:139` divides by doors per 10,000 ft2
  where it should multiply, but no code uses the value. It is dead code.
- **Exterior lighting and elevators.** Exterior lighting uses one default record and one lighting zone.
  Elevators are sized by floor area per elevator. Neither has a reference to compare with (subagent's reading).
- **Two CBECS columns in `outputs/cbecs_inputs.txt`.** `htg_not_reduced` and `clg_not_reduced` mix "not
  applicable" with "no setback" (large office 92%). Do not read them as the share of buildings without a setback.

## How each fact was verified

| Fact | Status |
|---|---|
| Every number from the comparison package, CBECS and the sampling tables | Re-run on 2026-12-11 from `scripts/`; output in `outputs/` |
| DEER fan shutoff, DEER 2017 efficiency row, sizing factors, hot water loop, boiler curve, thermostat schedule rules, school schedule rows, 0.231 occupancy factor, hot water overrides, walk-in and case tables, hospital spec, warehouse override, heat pump 40 F and 10 F limits, night-measure skip | Read by me in the code at the commits above |
| California store test, fixed-damper measurements, warehouse setpoints in built models, humidifiers only on data center units, DEER 2017 COP values | From earlier sessions (2026-11-02 to 2026-11-25), verified then by simulation or by reading run outputs |
| PTHP defaults, no hospital process loads, no vacancy or months-in-use inputs, VAV minimum 0.2 for newer hot-water reheat, boiler efficiencies 0.73 to 0.76 for DOE Ref Pre-1980, exterior lighting and elevator rules, kitchen equipment details | An Explore subagent's reading only. Re-read before you rely on them. |
| Kitchen exhaust as the cause of restaurant outdoor air; the missing walk-in rows as the cause of zero strip-mall refrigeration | My inference, not traced |
| ASHRAE hot water per meal (2.4 gal) | From memory. Confirm in the handbook. |

## Supporting numbers

The full tables are in `outputs/`. All values are 2026 R1 unless a column says otherwise.

### Fuel totals by building type against CBECS 2018 (TBtu)

"In" means inside the CBECS 95% interval.

| Building type | Electricity ComStock | CBECS | Difference | 2025 R3 | In | Gas ComStock | CBECS | Difference | 2025 R3 | In |
|---|---|---|---|---|---|---|---|---|---|---|
| FullServiceRestaurant | 165.5 | 128.3 | +29.1% | +58.9% | no | 132.5 | 111.1 | +19.3% | +53.3% | yes |
| Grocery | 105.9 | 116.3 | -8.9% | -6.6% | yes | 32.2 | 29.6 | +8.8% | -35.9% | yes |
| Hospital | 180.5 | 222.1 | -18.7% | -13.6% | no | 97.0 | 170.1 | -43.0% | -25.9% | no |
| LargeHotel | 137.6 | 157.9 | -12.9% | +12.8% | yes | 98.0 | 108.3 | -9.5% | +18.5% | yes |
| LargeOffice | 294.3 | 260.1 | +13.1% | -7.5% | yes | 40.5 | 63.9 | -36.7% | -32.4% | no |
| MediumOffice | 190.5 | 183.2 | +4.0% | +6.4% | yes | 39.6 | 68.7 | -42.3% | -47.7% | no |
| Outpatient | 116.4 | 104.6 | +11.3% | +30.8% | yes | 38.8 | 36.4 | +6.5% | -5.4% | yes |
| PrimarySchool | 253.6 | 152.9 | +65.9% | +83.3% | no | 144.0 | 121.7 | +18.3% | +31.8% | yes |
| QuickServiceRestaurant | 68.8 | 62.4 | +10.2% | +18.6% | yes | 45.5 | 32.4 | +40.2% | +31.8% | no |
| RetailStandalone | 263.7 | 242.6 | +8.7% | +28.4% | yes | 73.9 | 86.9 | -15.0% | -15.7% | yes |
| RetailStripmall | 411.7 | 344.9 | +19.4% | +42.8% | no | 173.2 | 239.5 | -27.7% | -6.5% | no |
| SecondarySchool | 230.4 | 175.5 | +31.3% | +45.4% | no | 210.6 | 145.4 | +44.9% | +47.2% | no |
| SmallHotel | 27.3 | 30.9 | -11.8% | +16.7% | yes | 13.5 | 16.4 | -17.6% | -44.5% | yes |
| SmallOffice | 199.5 | 160.1 | +24.6% | +44.7% | no | 64.4 | 63.3 | +1.7% | -12.1% | yes |
| Warehouse | 319.9 | 291.5 | +9.7% | +33.9% | yes | 188.3 | 197.5 | -4.6% | -47.3% | yes |
| All | 2,965.7 | 2,633.2 | +12.6% | +26.3% | no | 1,391.9 | 1,491.2 | -6.7% | -3.4% | yes |

### National end uses against EIA's estimates (TBtu)

| End use | ComStock | 2025 R3 | EIA estimate | Difference | 2025 R3 difference |
|---|---|---|---|---|---|
| Electricity: cooling | 666.6 | 755.4 | 335.2 | +98.8% | +125.3% |
| Electricity: heating | 280.6 | 244.6 | 152.0 | +84.6% | +60.9% |
| Electricity: fans | 561.3 | 673.6 | 519.2 | +8.1% | +29.7% |
| Electricity: interior and exterior lighting | 556.7 | 597.2 | 459.0 | +21.3% | +30.1% |
| Electricity: interior equipment | 723.7 | 782.8 | 861.5 | -16.0% | -9.1% |
| Electricity: refrigeration | 80.3 | 108.0 | 250.4 | -67.9% | -56.9% |
| Electricity: water heating | 44.8 | 114.4 | 55.8 | -19.7% | +105.0% |
| Natural gas: heating | 1,026.6 | 944.4 | 947.6 | +8.3% | -0.3% |
| Natural gas: water heating | 77.2 | 182.1 | 165.5 | -53.4% | +10.1% |
| Natural gas: interior equipment | 288.2 | 314.0 | 374.1 | -23.0% | -16.1% |
| All fuels: heating | 1,446.6 | 1,315.6 | 1,230.2 | +17.6% | +6.9% |
| All fuels: water heating | 127.4 | 308.4 | 234.5 | -45.7% | +31.5% |
| District heating: all end uses (measured) | 39.5 | 43.2 | 96.6 | -59.1% | -55.3% |

### End uses by building type: ComStock minus EIA's estimate (TBtu)

Percent differences and levels are in `outputs/calib_enduse.txt`.

| Building type | Cooling | Electric heating | Fans | Interior lighting | Electric equipment | Refrigeration | Electric water heating | Gas heating | Gas water heating | Gas equipment |
|---|---|---|---|---|---|---|---|---|---|---|
| FullServiceRestaurant | +16 | +9 | +30 | +2 | 0 | -25 | +1 | +30 | -3 | -6 |
| Grocery | +5 | +4 | +4 | +1 | -27 | +1 | 0 | +6 | 0 | -4 |
| Hospital | +10 | -4 | -40 | +6 | -15 | -8 | -1 | -30 | -20 | -22 |
| LargeHotel | +22 | +6 | -28 | +2 | -16 | -14 | -2 | +8 | -17 | -1 |
| LargeOffice | +40 | +5 | -40 | -1 | +19 | -6 | -1 | -13 | -1 | -9 |
| MediumOffice | +23 | +13 | -14 | 0 | -17 | -5 | 0 | -22 | -2 | -6 |
| Outpatient | +20 | +9 | -16 | -11 | +5 | -3 | +3 | -2 | -1 | +6 |
| PrimarySchool | +41 | +18 | +34 | +5 | -12 | -3 | +3 | +22 | -2 | +3 |
| QuickServiceRestaurant | +4 | +1 | +9 | +1 | 0 | -8 | -2 | +5 | 0 | +8 |
| RetailStandalone | +39 | +13 | +7 | -5 | -29 | -16 | +2 | +4 | -1 | -16 |
| RetailStripmall | +62 | -5 | +54 | +12 | -10 | -55 | -13 | -20 | -20 | -25 |
| SecondarySchool | +37 | +17 | +25 | -4 | -27 | -6 | 0 | +79 | -8 | -4 |
| SmallHotel | +2 | 0 | -2 | -2 | -2 | -2 | +1 | 0 | -7 | +5 |
| SmallOffice | +20 | +13 | +7 | 0 | -7 | -6 | +1 | +5 | -1 | -3 |
| Warehouse | -9 | +31 | +12 | -9 | -1 | -13 | -2 | +6 | -5 | -10 |
| All | +331 | +129 | +42 | -2 | -138 | -170 | -11 | +79 | -88 | -86 |

### Natural gas and electricity intensity by building size against CBECS

| Size bin (ft2) | Gas intensity | Electricity intensity | Floor area |
|---|---|---|---|
| 1k-5k | +80.5% | +50.7% | -19.2% |
| 5k-10k | +53.0% | +28.6% | +68.8% |
| 10k-25k | +24.3% | +15.2% | -4.6% |
| 25k-50k | -6.7% | +25.4% | +4.9% |
| 50k-100k | -26.7% | +20.9% | -1.1% |
| 100k-200k | -25.0% | -12.9% | +6.0% |
| 200k-500k | -54.7% | -6.7% | +0.7% |
| 500k-1M | -55.0% | -10.8% | -62.0% |
| >1M | -33.6% | +7.4% | -74.6% |

### Meters by building type (medians over the regions)

ComStock first, meters second. Changes are in Wh/ft2 per weekday. "Cells" is the number of regions where
ComStock's change is above the meters'. The night load is 00:00 to 05:00 on shoulder weekdays.

| Building type | Regions | Annual level, ComStock / meters (range) | Shoulder to summer | Cells | Shoulder to winter | Cells | Night load, W/ft2 | Base load as % of peak | Weekend / weekday |
|---|---|---|---|---|---|---|---|---|---|
| FullServiceRestaurant | 9 | 1.12 (1.05-2.92) | 18.1 / 28.3 | 1 | +12.7 / -8.7 | 8 | 3.58 / 3.00 | 54 / 43 | 0.95 / 1.02 |
| Hospital | 2 | 0.62 (0.41-0.83) | 10.6 / 20.3 | 1 | -7.4 / -14.6 | 1 | 1.82 / 4.48 | 54 / 85 | 0.82 / 0.94 |
| LargeHotel | 6 | 1.05 (0.75-1.18) | 6.5 / 7.3 | 1 | +2.9 / +3.2 | 3 | 0.81 / 0.96 | 57 / 75 | 0.94 / 1.00 |
| LargeOffice | 6 | 1.15 (0.85-2.16) | 6.3 / 4.6 | 6 | -1.8 / +1.8 | 1 | 1.42 / 1.11 | 58 / 66 | 0.79 / 0.76 |
| MediumOffice | 7 | 0.97 (0.73-1.39) | 6.3 / 7.2 | 4 | -1.7 / +0.1 | 4 | 0.99 / 0.98 | 55 / 63 | 0.73 / 0.75 |
| Outpatient | 7 | 1.45 (1.14-2.03) | 13.1 / 9.7 | 7 | +4.7 / +0.9 | 4 | 1.48 / 1.01 | 56 / 63 | 0.77 / 0.77 |
| PrimarySchool | 7 | 1.11 (0.99-1.97) | 0.0 / 8.2 | 0 | -0.4 / +0.2 | 4 | 0.76 / 0.60 | 34 / 54 | 0.65 / 0.64 |
| QuickServiceRestaurant | 7 | 0.68 (0.42-1.64) | 24.6 / 52.5 | 1 | +15.7 / -24.1 | 7 | 4.82 / 6.98 | 58 / 51 | 0.94 / 0.99 |
| RetailStandalone | 9 | 1.13 (0.71-2.12) | 10.5 / 10.3 | 7 | -0.9 / -1.4 | 6 | 0.56 / 0.96 | 24 / 52 | 0.94 / 0.90 |
| RetailStripmall | 9 | 2.09 (1.40-5.15) | 13.0 / 9.4 | 9 | -1.3 / -0.9 | 3 | 1.31 / 0.88 | 36 / 50 | 0.97 / 0.88 |
| SmallHotel | 5 | 1.36 (1.33-1.93) | 4.0 / 8.0 | 1 | +5.2 / +8.7 | 0 | 1.21 / 0.73 | 64 / 78 | 0.97 / 1.05 |
| SmallOffice | 9 | 1.24 (0.90-1.90) | 6.7 / 7.8 | 7 | +6.5 / +1.8 | 7 | 0.96 / 0.81 | 55 / 58 | 0.76 / 0.69 |
| Warehouse | 9 | 0.97 (0.66-1.81) | 1.5 / 2.9 | 2 | +4.4 / +0.6 | 8 | 0.34 / 0.34 | 50 / 55 | 0.58 / 0.59 |
| All cells (92) | | | 8.4 / 8.1 | 47 | +3.3 / -0.6 | 56 | | | |

Thin cells (80% relative uncertainty of the metered profile above 0.4): Horry primary schools 0.77, VEIC large
offices 0.56, EPB hospitals 0.54, Cherryland restaurants 0.53, Horry quick-service restaurants 0.47, Cherryland
small hotels 0.44, Fort Collins large offices 0.42, VEIC primary schools 0.41.

### CBECS 2018 characteristics by ComStock building type

Shares are of floor area unless the column says buildings.

| Building type | Records | Area cooled | Buildings with no cooling | Area heated | Hours open per week | Open 24 h | Used under 12 months | Lit in off hours | Walk-ins | Cases | Servers | Data center |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| FullServiceRestaurant | 132 | 83.6% | 5.7% | 85.1% | 76 | 2% | 17% | 10% | 89% | 68% | 20% | 0% |
| Grocery | 38 | 75.6% | 9.1% | 88.0% | 114 | 25% | 0% | 40% | 96% | 86% | 46% | 8% |
| Hospital | 276 | 96.1% | 0.0% | 95.0% | 168 | 100% | 0% | 47% | 95% | 79% | 94% | 60% |
| LargeHotel | 272 | 89.8% | 1.0% | 86.7% | 167 | 99% | 4% | 32% | 50% | 55% | 63% | 23% |
| LargeOffice | 475 | 89.5% | 0.0% | 90.7% | 78 | 19% | 1% | 24% | 41% | 44% | 90% | 44% |
| MediumOffice | 262 | 87.7% | 1.1% | 88.9% | 63 | 7% | 3% | 18% | 8% | 13% | 76% | 15% |
| Outpatient | 217 | 94.6% | 0.5% | 93.6% | 65 | 10% | 0% | 21% | 10% | 17% | 70% | 13% |
| PrimarySchool | 315 | 82.8% | 4.7% | 95.1% | 53 | 0% | 72% | 15% | 66% | 43% | 73% | 10% |
| QuickServiceRestaurant | 54 | 91.4% | 0.0% | 76.9% | 108 | 16% | 11% | 13% | 96% | 70% | 27% | 0% |
| RetailStandalone | 339 | 76.0% | 10.7% | 80.1% | 90 | 19% | 6% | 22% | 29% | 39% | 34% | 2% |
| RetailStripmall | 208 | 92.7% | 0.0% | 88.8% | 71 | 2% | 0% | 17% | 68% | 73% | 89% | 4% |
| SecondarySchool | 405 | 81.9% | 17.0% | 96.6% | 60 | 0% | 65% | 18% | 77% | 54% | 83% | 17% |
| SmallHotel | 32 | 91.4% | 0.0% | 81.9% | 168 | 100% | 10% | 46% | 4% | 9% | 4% | 0% |
| SmallOffice | 339 | 87.4% | 3.0% | 87.7% | 52 | 4% | 2% | 13% | 1% | 4% | 49% | 3% |
| Warehouse | 753 | 28.4% | 53.1% | 52.6% | 75 | 15% | 3% | 12% | 4% | 9% | 40% | 8% |
| All ComStock types | 4,117 | 70.0% | 20.0% | 79.2% | 81 | 19% | 14% | 19% | 35% | 34% | 61% | 14% |

Occupancy below 90% (asked of five types only): strip mall 41.6% of floor area, medium office 40.1%, large office
33.8%, small office 21.3%, outpatient 15.0%.

### ComStock design parameters by building type

2025 R3 in parentheses where it differs much.

| Building type | Weekday hours | Weekend hours | Outdoor air, cfm/ft2 | Plug load, W/ft2 | Hot water, gal/ft2 per year | Unmet heating hours | Unmet cooling hours | Area cooled |
|---|---|---|---|---|---|---|---|---|
| FullServiceRestaurant | 11.3 | 11.1 | 1.03 | 7.34 (12.23) | 11.3 (67.5) | 7 | 37 | 100% |
| Grocery | 15.0 | 14.3 | 0.28 | 1.61 | 0.50 | 50 | 81 (448) | 100% |
| Hospital | 9.5 | 10.7 | 0.27 | 2.37 | 2.95 (14.3) | 355 (515) | 25 (507) | 100% |
| LargeHotel | 13.2 | 12.8 | 0.19 | 1.15 (1.95) | 9.05 (21.3) | 7 (98) | 25 | 100% |
| LargeOffice | 10.9 | 12.0 | 0.14 | 1.26 | 0.76 (4.68) | 566 (817) | 118 (44) | 100% |
| MediumOffice | 9.4 | 10.2 | 0.16 | 0.80 | 0.40 (1.18) | 294 (280) | 160 (44) | 100% |
| Outpatient | 9.7 | 10.4 | 0.22 | 1.49 | 2.47 | 146 (653) | 64 (766) | 100% |
| PrimarySchool | 10.1 | 10.5 | 0.40 | 0.65 | 2.39 | 528 (720) | 157 | 100% |
| QuickServiceRestaurant | 13.5 | 13.1 | 0.83 | 11.71 (16.42) | 22.1 | 6 | 26 | 100% |
| RetailStandalone | 10.4 | 10.4 | 0.27 | 0.39 | 1.37 | 7 (118) | 33 | 100% |
| RetailStripmall | 9.9 | 10.5 | 0.44 | 1.87 | 3.03 (17.1) | 3 | 45 | 100% |
| SecondarySchool | 10.1 | 10.4 | 0.50 | 0.57 | 1.41 | 334 (773) | 95 (235) | 100% |
| SmallHotel | 12.1 | 11.3 | 0.10 | 1.12 (2.00) | 12.5 | 28 (95) | 13 | 99.2% |
| SmallOffice | 9.6 | 10.5 | 0.17 | 0.70 | 0.60 | 78 (11) | 64 (17) | 100% |
| Warehouse | 9.3 | 10.5 | 0.07 | 0.43 (0.77) | none | 13 | 10 | 33.5% |
| All | 10.1 | 10.7 | 0.24 | 1.00 (1.29) | 2.67 (8.41) | 66 (108) | 45 (64) | 81.1% |

Other national means: lighting power density 0.62 W/ft2; average VAV flow 32% of design; air-loop fan power
1.06 W/cfm; unitary fan power 0.52 W/cfm (2025 R3: 0.67); occupied heating setpoint 66.1 F (63.3); occupant
equivalent full-load hours 580 (2,200).

### Sampling tables (tsvs-v34)

The full output is `outputs/tsv_check.txt`.

- **Operating hours.** No option is 24 hours. The longest is 18.75 h. Expected weekday / weekend hours: grocery
  15.1 / 14.2, quick-service restaurant 13.6 / 13.1, large hotel 13.2 / 12.7, small hotel 12.0 / 11.5, full-service
  restaurant 11.3 / 11.2, large office 11.0 / 12.2, retail 10.4 / 10.5, strip mall 10.2 / 10.4, schools 10.1 / 10.4,
  outpatient 9.6 / 10.4, offices 9.5 / 10.2 to 10.4, warehouse 9.5 / 10.3, hospital 9.4 / 10.4.
- **Thermostats.** Not sampled (999) for hospitals, large and small hotels, outpatient and midrise apartments.
  Warehouse setpoints are 999 and its setbacks are sampled. Most common cooling setpoint: 72 F for retail, strip
  mall and grocery (53%), schools (43%) and restaurants (32%); 75 F for offices (28%). Most common heating
  setpoint: 68 F (retail 55%, schools 51%, restaurants 47%); 69 F for offices (31%).
- **No setback.** Quick-service restaurant 53%, full-service restaurant 44%, warehouse 43%, retail and grocery
  37%, offices 23%, strip mall 10%, primary school 9%, secondary school 5%.
- **Night fan operation** (fan on with ventilation / cycling with ventilation / cycling without ventilation), for
  29 of 81 system types: offices 54 / 35 / 11%, restaurants 36 / 54 / 10%, retail and strip mall 14 / 56 / 30%,
  outpatient and warehouse 27 / 50 / 23%, grocery 27 / 37 / 36%. Hospitals, hotels and schools are 100% "no change".
- **Economizer faults.** Changeover limit: 30% of applicable buildings. Damper fully closed: 35%, as one month
  of the year each (2.9% per month).
- **Lighting at night.** Retail, strip mall and grocery: all off 55%, no strict schedule 38%, almost off 7.5%.
  Hospitals, hotels, outpatient and warehouses are not modified.
- **Building subtypes.** Strip malls: restaurant share of floor area 0 / 10 / 20 / 30 / 40% with probability
  0.05 / 0.25 / 0.40 / 0.25 / 0.05. Data center: 38% of large offices and 20% of medium offices.
- **Kitchens.** A kitchen type for every restaurant, hospital, large hotel and strip mall, and for 30% of primary
  and 35% of secondary schools.

## How to rebuild the numbers

The scripts need Python with pandas and numpy only. They read files and write nothing. Run them from this folder.

**Data**

- The comparison package is public:
  `https://oedi-data-lake.s3.amazonaws.com/nrel-pds-building-stock/end-use-load-profiles-for-us-building-stock/2026/comstock_amy2018_release_1/comparison_plots/`
  (`README.md`, `data_dictionary.tsv`, `provenance.json`, `comparison_dashboard.html`, and 13 CSVs under `data/`).
  Its README describes every table and the limits of the references.
- `CBECS wide.csv` is written by comstockpostproc's CBECS loader to `postprocessing/output/CBECS 2018/` on any
  postprocessing run that loads CBECS 2018.
- On the owner's laptop on 2026-12-11, both were in the worktree folder `dashboard-weighted-savings-distributions`,
  under `postprocessing/output/` (`ComStock r1_2026/results_dashboard/comparison_plots/` and `CBECS 2018/`).

**Commands** (`<package>` is the comparison package folder)

```
python scripts/calib_look.py <package> national
python scripts/calib_look.py <package> types
python scripts/calib_look.py <package> bytype
python scripts/calib_look.py <package> enduse
python scripts/calib_look.py <package> sqft
python scripts/calib_look.py <package> fuel2
python scripts/calib_look.py <package> ami
python scripts/calib_look.py <package> eui
python scripts/calib_look.py <package> params
python scripts/calib_look.py <package> paramvals wk_hours,we_hours,oa_flow,epd,hw_ft2,unmet_htg,unmet_clg,fr_cooled
python scripts/ami_season.py <package>/data
python scripts/ami_season2.py <package>/data
python scripts/ami_weekend.py <package>/data
python scripts/cbecs_inputs.py "<path>/CBECS wide.csv"
python scripts/tsv_check.py ../../sampling/tsvs/tsvs-v34.zip
```

The AMI scripts select the release label "2026 R1", and `calib_look.py` selects the releases by "2026" and
"2025". Change these for a later release.

## Where things are

| What | Where |
|---|---|
| Building spec (space types, overrides) | `resources/create_custom/comstock_building_types.json`. Since ComStock `6e960be9` (2026-09-15) a building type is adjusted here. |
| Baseline measures | `resources/measures/` |
| Sampling tables | `sampling/tsvs/tsvs-v34.zip` (98 tables, prefix `tsvs-v34/`); sampler `sampling/tsv_sampling.py` |
| Option-to-measure lookup | `national/housing_characteristics/options_lookup.tsv` and `resources/options_lookup.tsv`. The two copies differ. |
| ComStock-Typical | `https://github.com/NatLabRockies/ComStock-Typical`, pinned in `resources/Gemfile`. Paths in this file are relative to its `lib/openstudio-standards/`. |
| Comparison dashboard code | `postprocessing/comstockpostproc/results_dashboard/`; driver `postprocessing/results_dashboard_from_athena.py.template` |
| 2025 R3 code | ComStock `ad22f4fb` |

Earlier work that these items touch:

| Item | Earlier work | Where |
|---|---|---|
| 4 | Fixed-damper rule research: 50-state mechanical code table, findings and an implementation brief | `temp_plan/measure_failures_2026r1/state_codes_research/` in the worktree of `ccaradon/spacetype_refactor_measure_failures` (untracked) |
| 4 | Option b implementation, not committed | ComStock branch `ccaradon/vav-fixed-damper-48d43c`; ComStock-Typical branch `ccaradon/vav-min-oa-state-code` |
| 10 | Fan shutoff what-if on building 6751 | `C:/tmp/hprtu_env/deer_shutoff_build.rb` and build folder `c6751` on the owner's laptop |
| 1, 5, 10 | Local build harness: rebuilds one sampled building with every baseline measure | `C:/tmp/hprtu_env/faithful_build.rb` on the owner's laptop, with the gem bundle `C:/tmp/csgems2` |

The session notes of earlier work (the agent memory of this project) hold the details under these names:
`typical-fixed-damper-rule-under-ventilates`, `vav-min-oa-state-code-branches`,
`california-deer-baseline-fans-run-24-7`, `deer-2017-hvac-efficiency-falls-back-to-2003`,
`warehouse-office-heating-setpoint-61f`, `comstock-unmet-hours-are-all-hours`,
`energyplus-251-optimum-start-all-off-day-garbage`, `kestrel-image-carries-comstock-typical-commit`,
`comstock-tsv-integration-traps`, `local-building-build-harness`, `cbecs-weak-reference-for-granular-stock`.

## How to test a change

1. **No simulation.** Cut the published 2026 R1 metadata by HVAC system type, heating fuel and floor area. This
   can split the excess of items 1, 2, 4 and 5 before any run.
2. **One building.** Rebuild a sampled building locally with every baseline measure, with and without the change.
   California buildings need TMY3 weather locally: the CZ2010 design-day files give no cooling design day.
3. **A 10k test run** with and without the change, compared in the results dashboard against CBECS and the meters
   the same way the release package does. The 10k sample has 41 states only and is not nationally
   representative. Use a national run for national numbers.
4. **Upgrades.** A baseline change moves every measure's savings. Check the upgrade results after a baseline change.

## Working rules that apply

- No re-weighting or re-sampling to CBECS floor area by vintage, size or region (owner, 2026-12-11).
- Test runs and Kestrel jobs start only on the owner's go. Kestrel jobs use whole nodes.
- The owner manages commits and pushes. Branches have no upstream on `main`.
- A change in ComStock-Typical needs a new container image. Kestrel runs use the gem inside the image that the
  yml names (`os_sha`), not `resources/Gemfile`. Compare the two before any run.
- Sampling tables live in versioned zips. In `options_lookup.tsv`, add rows and do not delete rows. Published
  column names stay stable; document changes in `comstock_column_changes.csv`.
- Upgrades keep the baseline's outdoor air and schedules unless the measure is about them.
- A baseline assumption that acts like a fault makes the measures that fix it look like they add energy. Its
  prevalence and impact must be well supported (owner's principle, 2026-11-02).
- Compare results with the last published dataset. That is 2026 R1 once it is released.
- When you report a fix, say first what it leaves wrong.
- New dashboard panels need the owner's yes.

## Open items

- The owner chooses the items and their order.
- The outdoor-air rule (item 4) waits for sign-off.
- ComStock-Typical changes (items 1, 2, 3, 4, 10): decide whether they go to the gem's main line or to a branch.
- The cause of the occupant-hours change from 2025 R3 to 2026 R1 is not found.
- The cause of zero strip-mall refrigeration in 2026 R1 is not traced.
- The ASHRAE hot water value in item 7 is not confirmed.
- The comparison package does not yet mark type-region cells that rest on few meters.
