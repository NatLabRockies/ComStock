# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.


# see the URL below for information on how to write OpenStudio measures
# http://nrel.github.io/OpenStudio-user-documentation/reference/measure_writing_guide/
require 'comstock-typical'

# start the measure
class HvacDoasHpMinisplits < OpenStudio::Measure::ModelMeasure
  # human readable name
  def name
    return "hvac_doas_hp_minisplits"
  end

  # human readable description
  def description
    return "TODO"
  end

  # human readable description of modeling approach
  def modeler_description
    return "TODO"
  end

  # define the arguments that the user will input
  def arguments(model)
    args = OpenStudio::Measure::OSArgumentVector.new

    # make argument for area maximum
    area_limit_sf = OpenStudio::Measure::OSArgument.makeDoubleArgument('area_limit_sf', true)
    area_limit_sf.setDefaultValue('20000')
    area_limit_sf.setDisplayName('Building Maximum Area for Applicability, SF')
    area_limit_sf.setDescription('Maximum building size for applicability of measure. Mini-split heat pumps are often only appropriate for small commerical applications, so it is recommended to keep this value under 20,000sf.')
    args << area_limit_sf

    # make list of backup heat options
    li_doas_heat_options = ["gas_furnace", "electric_resistance"]
    v_doas_heat_options = OpenStudio::StringVector.new
    li_doas_heat_options.each do |option|
      v_doas_heat_options << option
    end
    # add backup heat option arguments
    doas_htg_fuel = OpenStudio::Measure::OSArgument.makeChoiceArgument('doas_htg_fuel', v_doas_heat_options, true)
    doas_htg_fuel.setDisplayName('DOAS Heating Fuel Source')
    doas_htg_fuel.setDescription('Heating fuel source for DOAS, either gas furnace or electric resistance. DOAS will provide minimal preheating to provide reasonable nuetral air supplied to zone. The ERV/HRV will first try to accomodate this, with the heating coil addressing any additional load. Note that the zone heat pumps are still responsible for maintaining thermostat setpoints.')
    doas_htg_fuel.setDefaultValue("electric_resistance")
    args << doas_htg_fuel

    # add RTU oversizing factor for heating
    performance_oversizing_factor = OpenStudio::Measure::OSArgument.makeDoubleArgument('performance_oversizing_factor', true)
    performance_oversizing_factor.setDisplayName('Maximum Performance Oversizing Factor')
    performance_oversizing_factor.setDefaultValue(0.35)
    performance_oversizing_factor.setDescription('When heating design load exceeds cooling design load, the design cooling capacity of the unit will only be allowed to increase up to this factor to accomodate additional heating capacity. Oversizing the compressor beyond 25% can cause cooling cycling issues, even with variable speed compressors. Set this value to 10 if you do not want a limit placed on oversizing, noting that backup heat may still occur if the design temperature is below the compressor cutoff temperature of -15F.')
    args << performance_oversizing_factor

    return args
  end

  # define the outputs that the measure will create
  def outputs

    # outs = OpenStudio::Measure::OSOutputVector.new
    output_names = []

    result = OpenStudio::Measure::OSOutputVector.new
    output_names.each do |output|
      result << OpenStudio::Measure::OSOutput.makeDoubleOutput(output)
    end

    return result
  end

  #### Predefined functions
  # determine if the air loop is residential (checks to see if there is outdoor air system object)
  def air_loop_res?(air_loop_hvac)
    is_res_system = true
    air_loop_hvac.supplyComponents.each do |component|
      obj_type = component.iddObjectType.valueName.to_s
      case obj_type
      when 'OS_AirLoopHVAC_OutdoorAirSystem'
        is_res_system = false
      end
    end
    return is_res_system
  end

  # Determine if is evaporative cooler
  def air_loop_evaporative_cooler?(air_loop_hvac)
    is_evap = false
    air_loop_hvac.supplyComponents.each do |component|
      obj_type = component.iddObjectType.valueName.to_s
      case obj_type
      when 'OS_EvaporativeCooler_Direct_ResearchSpecial', 'OS_EvaporativeCooler_Indirect_ResearchSpecial', 'OS_EvaporativeFluidCooler_SingleSpeed', 'OS_EvaporativeFluidCooler_TwoSpeed'
        is_evap = true
      end
    end
    return is_evap
  end

  # Determine if the air loop is a unitary system
  # @return [Bool] Returns true if a unitary system is present, false if not.
  def air_loop_hvac_unitary_system?(air_loop_hvac)
    is_unitary_system = false
    air_loop_hvac.supplyComponents.each do |component|
      obj_type = component.iddObjectType.valueName.to_s
      case obj_type
      when 'OS_AirLoopHVAC_UnitarySystem', 'OS_AirLoopHVAC_UnitaryHeatPump_AirToAir', 'OS_AirLoopHVAC_UnitaryHeatPump_AirToAir_MultiSpeed', 'OS_AirLoopHVAC_UnitaryHeatCool_VAVChangeoverBypass'
        is_unitary_system = true
      end
    end
    return is_unitary_system
  end

  # The performance of the minisplit, by compressor stage; values from ResStock 33 SEER mini split heat pump IDF
  # capacities and air flows are fractions of the ones at the highest stage
  AIRFLOW_FRACTIONS = [0.53, 0.65, 0.76, 1.0].freeze
  COOLING_STAGES = [
    { capacity: 0.41, shr: 0.862559284540077, cop: 11.4780478940814 },
    { capacity: 0.56, shr: 0.798701661239655, cop: 9.90930781571145 },
    { capacity: 0.70, shr: 0.757094338262211, cop: 8.28586766038408 },
    { capacity: 1.0, shr: 0.702551992573952, cop: 6.08994923070552 }
  ].freeze
  HEATING_STAGES = [
    { capacity: 0.33, cop: 8.19679327210812 },
    { capacity: 0.50, cop: 6.52227368173976 },
    { capacity: 0.67, cop: 5.97879338773049 },
    { capacity: 1.0, cop: 5.44890502454945 }
  ].freeze

  # The performance curves of the minisplit. A curve that differs by stage would be a list; these are the same at all of them.
  # functions of temperature, of the entering air (x: wet bulb in cooling, dry bulb in heating) and outdoor air (y)
  TEMPERATURE_CURVES = {
    'cool_cap_ft' => [1.00899352190587, 0.006512749025457, 0, 0.003917565735935, -0.000222646705889, 0],
    'cool_eir_ft' => [0.429214441601141, -0.003604841598515, 4.5783162727e-05, 0.026490875804937, -0.000159212286878, -0.000159062656483],
    'heat_cap_ft' => [1.09830653306452, -0.010386676170938, 0, 0.0145161290322581, 0, 0],
    'heat_eir_ft' => [0.966475472847719, 0.005914950101249, 0.000191201688297, -0.012965668198361, 4.2253229429e-05, -0.000524002558712]
  }.freeze
  FLOW_FRACTION_CURVES = %w[cool_cap_fff_all_stages cool_eir_fff heat_cap_fff_all_stages heat_eir_fff].freeze
  PART_LOAD_CURVES = { 'cool_plf_fplr' => [0.75, 0.25, 0], 'heat_plf_fplr' => [0.6, 0.4, 0] }.freeze

  # Read what there is to convert on an air loop with a unitary system
  # @return [Hash, nil] nil after registering an error, if the air loop has equipment the measure does not know
  def read_air_loop(air_loop_hvac, runner)
    name = air_loop_hvac.name.to_s
    thermal_zone = air_loop_hvac.thermalZones[0]

    # any coils and fans on the air loop, and its unitary system
    old_equipment = air_loop_hvac.supplyComponents.select { |component| ['Fan', 'Coil'].any? { |word| component.iddObjectType.valueName.to_s.include?(word) } }
    unitary_systems = air_loop_hvac.supplyComponents.map(&:to_AirLoopHVACUnitarySystem).select(&:is_initialized).map(&:get)
    # TODO: other unitary equipment (AirLoopHVACUnitaryHeatPumpAirToAir, AirLoopHVACUnitaryHeatCoolVAVChangeoverBypass) stays on the air loop, which gets the
    # settings of a DOAS around it, and neither new coils, a new name nor the night cycle control of the others
    fan_static_pressure = nil
    unless unitary_systems.empty?
      # get supply fan - will send error if not onoff, variable, or constant types
      # VAV fans will be replaced with CV fan
      supply_fan = unitary_systems[0].supplyFan
      supply_fan = [supply_fan.get.to_FanConstantVolume, supply_fan.get.to_FanOnOff, supply_fan.get.to_FanVariableVolume].find(&:is_initialized) if supply_fan.is_initialized
      if supply_fan.nil? || supply_fan.empty?
        runner.registerError("Supply fan type for #{name} not supported.")
        return nil
      end
      fan_static_pressure = supply_fan.get.pressureRise
    end

    # TODO: this is the first terminal of the zone, which is that of another air loop if the zone is on two. The measure used to autosize that one,
    # so the terminal of this loop kept the size of the rooftop unit's; now the terminals of this loop are autosized. No known building has such a zone
    terminal = thermal_zone.airLoopHVACTerminal
    doas_name = unitary_systems.empty? ? name : "#{name} DOAS Airloop"
    if terminal.empty? || terminal.get.to_AirTerminalSingleDuctConstantVolumeNoReheat.empty?
      runner.registerError("Terminal box type for air loop #{doas_name} not supported.")
      return nil
    end

    # ERV components will be removed and replaced
    # TODO: energy recovery without ERV in its name stays, in series with the new one
    old_erv_components = air_loop_hvac.oaComponents.reject { |component| component.name.to_s.include?('Node') }.select { |component| component.name.to_s.include?('ERV') }

    # design OA via the standards helper: it honours the Maximum method (Title 24 zones) and divides air changes
    # per hour by 3600; the old hand sum always added per-area and per-person and divided air changes by 60
    dsn_oa_m3_per_s = OpenstudioStandards::ThermalZone.thermal_zone_get_outdoor_airflow_rate(thermal_zone) * thermal_zone.multiplier

    {
      air_loop_hvac: air_loop_hvac,
      name: name,
      doas_name: doas_name,
      thermal_zone: thermal_zone,
      old_equipment: (old_equipment + unitary_systems + old_erv_components).map { |component| component.name.to_s }.uniq,
      fan_static_pressure: fan_static_pressure,
      dsn_oa_m3_per_s: dsn_oa_m3_per_s,
      # air loop is removed if OA is below threshold limit; this will be relevant for some very small zones or zones with no design OA
      remove: dsn_oa_m3_per_s < 1.0000E-003
    }
  end

  # HVAC creator spec that makes a DOAS of each air loop and adds a minisplit to its zone, both for a sizing run. See
  # OpenstudioStandards::HVAC.apply_hvac, and docs/HVACCreator.md of comstock-typical, for what it can hold
  # @param air_loops [Array<Hash>] what read_air_loop gives for each
  # @return [Hash] the spec
  def doas_spec(air_loops, doas_type, doas_dat_clg_c, doas_dat_htg_c)
    spec = { air_system_info: [], retrofit_info: [], zone_info: [] }
    air_loops.each do |loop|
      name = loop[:name]
      doas_name = loop[:doas_name]
      air_loop = { what: 'air_loop', name: name }

      if loop[:remove]
        spec[:retrofit_info] << { operation: 'remove', select: air_loop }
      else
        spec[:air_system_info] << {
          existing: true, name: name,
          # the sizes of a hard sized baseline are those of the rooftop unit
          autosize: true,
          design_info: { load_type: 'VentilationRequirement', des_cool_sat_c: doas_dat_clg_c, des_heat_sat_c: doas_dat_htg_c,
                         all_oa_in_cooling: true, all_oa_in_heating: true },
          controls: [{ spm_type: 'OutdoorAirReset', name: "#{doas_name} DOAS Outdoor Air Reset Manager",
                       oat_low_c: 15.5556, setpoint_at_oat_low_c: doas_dat_htg_c, oat_high_c: 21.1111, setpoint_at_oat_high_c: doas_dat_clg_c }],
          # 100% outdoor air operation; economizer and demand control ventilation are not applicable with DOAS
          # TODO: the outdoor air flows of the controller stay, also when they are those of a hard sized rooftop unit
          oa_control: { ventilation: { min_oa_frac_sch_name: 'AlwaysOn', dcv: false },
                        economizer: { type: 'NoEconomizer', reset_max_oa_frac_sch: true } }
        }
        unless loop[:old_equipment].empty?
          spec[:retrofit_info] << { operation: 'remove', select: { what: 'component', name: loop[:old_equipment], of: air_loop } }
        end
        additions = { oa_components: [heat_recovery_spec("#{doas_name} ERV", doas_type)] }
        unless loop[:fan_static_pressure].nil?
          # change airloop to only cycle zone equipment
          spec[:air_system_info].last[:availability] = { night_cycle: { control_type: 'CycleOnAnyZoneFansOnly' } }
          # TODO: the heating coil is always electric, see doas_htg_fuel below
          additions[:supply_components] = [
            { obj_type: 'CoilCoolingDXSingleSpeed', name: "#{name} 1spd DX AC Clg Coil", preset: 'PSZ-AC' },
            { obj_type: 'CoilHeatingElectric', name: "#{name} Electric Htg Coil" },
            { obj_type: 'FanConstantVolume', name: "#{name} Constant Volume Supply Fan", pressure_rise_pa: loop[:fan_static_pressure] }
          ]
        end
        spec[:retrofit_info] << { operation: 'add_to', select: air_loop, **additions }
      end

      # placeholder coils that give the cooling and heating loads
      unit_name = "#{doas_name} Zone Mini Split Heat Pump"
      cooling_coil = { obj_type: 'CoilCoolingDXSingleSpeed', name: "#{unit_name} Dummy Clg Coil" }
      heating_coil = { obj_type: 'CoilHeatingElectric', name: "#{unit_name} Dummy Electric Htg Coil" }
      zone_name = loop[:thermal_zone].name.to_s
      spec[:zone_info] << {
        zone_name: zone_name,
        # TODO: the zone of an air loop that is removed is sized for a DOAS too
        # heat pump discharge air temperatures of 55F and 105F
        zone_sizing: { account_for_doas: true, doas_control_strategy: 'NeutralSupplyAir',
                       doas_low_setpoint_c: doas_dat_clg_c, doas_high_setpoint_c: doas_dat_htg_c,
                       clg_dsgn_sup_air_temp_c: 12.7778, htg_dsgn_sup_air_temp_c: 40.5556, clg_min_airflow_fraction: 1 },
        zone_equipment: [minisplit_unit_spec(unit_name, zone_name, cooling_coil, heating_coil, {}, { no_load_m3s: 0 }, 1)]
      }
    end
    spec
  end

  # HVAC creator spec of the heat recovery of a DOAS. Its power depends on the outdoor air flow, see minisplit_spec
  def heat_recovery_spec(name, doas_type)
    # From p.96 of https://www.pnnl.gov/main/publications/external/technical_reports/PNNL-20405.pdf
    hx_type, sensible, latent = doas_type == 'HRV' ? ['Plate', 0.82, 0.001] : ['Rotary', 0.78, 0.65]
    {
      obj_type: 'HeatExchangerAirToAirSensibleAndLatent',
      name: name,
      hx_type: hx_type,
      sens_eff_heat_100: sensible, sens_eff_heat_75: sensible, lat_eff_heat_100: latent, lat_eff_heat_75: latent,
      sens_eff_cool_100: sensible, sens_eff_cool_75: sensible, lat_eff_cool_100: latent, lat_eff_cool_75: latent,
      sa_temp_ctrl: true,
      economizer_lockout: true,
      frost_control_type: 'ExhaustOnly',
      threshold_temp_c: 0, # 32F, from Daikin
      initial_defrost_time_fraction: 0.083, # 5 minutes every 60 minutes, from Daikin
      defrost_time_increase_rate: 0.024 # from E+ recommended values
    }
  end

  # HVAC creator spec of the unit of a minisplit, whatever its coils
  # @param backup_size [Hash] the capacity of the electric backup coil, or nothing to autosize it
  def minisplit_unit_spec(name, zone_name, cooling_coil, heating_coil, backup_size, airflows, sizing_ratio)
    {
      obj_type: 'AirLoopHVACUnitarySystem',
      name: name,
      schedule_name: 'AlwaysOn',
      control_type: 'Load',
      control_zone_name: zone_name,
      dehum_ctrl_type: 'None',
      latent_ctrl: 'SensibleOnlyLoadControl',
      fan_operation: { placement: 'BlowThrough', op_mode_sch_name: 'AlwaysOff' }, # for cycling
      operating_airflows: airflows,
      dx_heating_sizing_ratio: sizing_ratio,
      max_supply_air_temp_c: 40.5556,
      supplemental_max_oat_c: 25,
      components: [
        # TODO: no pressure rise is given, so the fan has the OpenStudio default of 1018 Pa, far more than a ductless unit
        { obj_type: 'FanVariableVolume', name: "#{name} Supply Fan", fan_total_eff: 0.75, motor_eff: 1, # ResStock E+ file
          fan_power_coefficients: [0.242469, -1.46455, 4.496391, -3.6426, 1.301203], fan_power_min_flow_frac: 0 }, # from Daikin Rebel E+ file
        cooling_coil,
        heating_coil,
        { obj_type: 'CoilHeatingElectric', name: "#{name} Electric Backup Htg Coil", role: 'supplemental', **backup_size }
      ]
    }
  end

  # HVAC creator spec that puts what the sizing run found in the model: the power of the heat recovery, and the multispeed heat pumps
  # in place of the units with placeholder coils
  # @param wheel_powers [Array<Array>] name of the air loop, name of the heat exchanger and power in W
  # @param minisplits [Array<Hash>] of each: unit_name, zone_name, clg_capacity_w and htg_capacity_w at the highest stage, dsn_airflow, dsn_htg_load
  # @param sizing_ratio [Double] what the heating load is multiplied by to size the heat pump
  # @return [Hash] the spec
  def minisplit_spec(wheel_powers, minisplits, sizing_ratio)
    wheels = wheel_powers.map do |air_loop_name, hx_name, power|
      { operation: 'change', select: { what: 'component', name: hx_name, type: 'HeatExchangerAirToAirSensibleAndLatent', of: { what: 'air_loop', name: air_loop_name } },
        set: { obj_type: 'HeatExchangerAirToAirSensibleAndLatent', nom_elec_power_w: power } }
    end
    units = minisplits.map do |minisplit|
      zone_name = minisplit[:zone_name]
      dsn_airflow = minisplit[:dsn_airflow]
      unit = minisplit_unit_spec(minisplit[:unit_name], zone_name, cooling_coil_spec(zone_name, minisplit[:clg_capacity_w], dsn_airflow),
                                 heating_coil_spec(zone_name, minisplit[:htg_capacity_w], dsn_airflow),
                                 { capacity_w: minisplit[:dsn_htg_load] }, # backup heat to meet design heating load
                                 { cooling_m3s: dsn_airflow, heating_m3s: dsn_airflow, no_load_m3s: dsn_airflow * AIRFLOW_FRACTIONS[0] }, sizing_ratio)
      { operation: 'replace', select: { what: 'component', name: minisplit[:unit_name], of: { what: 'zone', name: zone_name } }, with: unit }
    end
    { curves: minisplits.flat_map { |minisplit| curve_specs(minisplit[:zone_name]) }, retrofit_info: wheels + units }
  end

  # HVAC creator specs of the performance curves of the minisplit of a zone, which each has for itself
  def curve_specs(zone_name)
    temperature = { type: 'Biquadratic', min_x: -100, max_x: 100, min_y: -100, max_y: 100 }
    by_stage = TEMPERATURE_CURVES.flat_map do |name, coefficients|
      (1..4).map { |stage| { name: "#{zone_name} #{name}#{stage}", coefficients: coefficients, **temperature } }
    end
    defrost = { name: "#{zone_name} defrost_eir", coefficients: [0.1528, 0, 0, 0, 0, 0], **temperature }
    flow_fraction = FLOW_FRACTION_CURVES.map do |name|
      { type: 'Quadratic', name: "#{zone_name} #{name}", coefficients: [1, 0, 0], min_x: 0, max_x: 2, min_out: 0, max_out: 2 }
    end
    part_load = PART_LOAD_CURVES.map do |name, coefficients|
      { type: 'Quadratic', name: "#{zone_name} #{name}", coefficients: coefficients, min_x: 0, max_x: 1, min_out: 0.7, max_out: 1 }
    end
    by_stage + [defrost] + flow_fraction + part_load
  end

  # HVAC creator spec of the cooling coil of the minisplit of a zone
  def cooling_coil_spec(zone_name, capacity_w, dsn_airflow)
    stages = COOLING_STAGES.each_with_index.map do |stage, i|
      {
        capacity_w: capacity_w * stage[:capacity], shr: stage[:shr], cop: stage[:cop], flow_m3s: dsn_airflow * AIRFLOW_FRACTIONS[i],
        evap_fan_power_2017_w_per_m3s: 773.3, condensate_begin_s: 1000, init_moisture_ratio: 1.5, latent_time_constant_s: 45, evap_cond_effectiveness: 0.9,
        curves: { cap_ft: "#{zone_name} cool_cap_ft#{i + 1}", cap_ff: "#{zone_name} cool_cap_fff_all_stages",
                  eir_ft: "#{zone_name} cool_eir_ft#{i + 1}", eir_ff: "#{zone_name} cool_eir_fff", plf_fplr: "#{zone_name} cool_plf_fplr" }
      }
    end
    { obj_type: 'CoilCoolingDXMultiSpeed', name: "#{zone_name} Heat Pump Cooling Coil", schedule_name: 'AlwaysOn', condenser_type: 'AirCooled', fuel_type: 'Electricity',
      min_oadb_temp_c: -25, apply_plf_to_speeds_above_1: false, apply_latent_degradation_above_1: false, stages: stages }
  end

  # HVAC creator spec of the heating coil of the minisplit of a zone
  def heating_coil_spec(zone_name, capacity_w, dsn_airflow)
    stages = HEATING_STAGES.each_with_index.map do |stage, i|
      {
        capacity_w: capacity_w * stage[:capacity], cop: stage[:cop], flow_m3s: dsn_airflow * AIRFLOW_FRACTIONS[i], supply_fan_power_2017_w_per_m3s: 773.3,
        curves: { cap_ft: "#{zone_name} heat_cap_ft#{i + 1}", cap_ff: "#{zone_name} heat_cap_fff_all_stages",
                  eir_ft: "#{zone_name} heat_eir_ft#{i + 1}", eir_ff: "#{zone_name} heat_eir_fff", plf_fplr: "#{zone_name} heat_plf_fplr" }
      }
    end
    { obj_type: 'CoilHeatingDXMultiSpeed', name: "#{zone_name} Heat Pump Coil", schedule_name: 'AlwaysOn', fuel_type: 'Electricity',
      min_oadb_temp_c: -26.1111, # -15F is lowest default available, Mitsu unit
      apply_plf_to_speeds_above_1: false,
      defrost: { strategy: 'ReverseCycle', control: 'OnDemand', max_oat_defrost_c: 4.444, time_period_fraction: 0.058333, eir_curve: "#{zone_name} defrost_eir" },
      stages: stages }
  end

  # let a standard name a component that a spec built, which would keep the name of the spec otherwise
  def forget_stated_name(component)
    OpenstudioStandards::HVAC::StatedValues.forget(component, ['setName'])
  end

  # make the changes of an HVAC creator spec to the model
  # @return [Boolean] false after registering an error if the spec cannot be built
  def apply_spec(model, runner, spec)
    OpenstudioStandards::HVAC.apply_hvac(model, spec, strict: true, trial: false)
    true
  rescue ArgumentError => e
    runner.registerError("Could not make the HVAC changes: #{e.message}")
    false
  end
  #### End predefined functions

  # define what happens when the measure is run
  def run(model, runner, user_arguments)
    super(model, runner, user_arguments)

    # use the built-in error checking
    if !runner.validateUserArguments(arguments(model), user_arguments)
      return false
    end

    # assign the user inputs to variables
    # backup_ht_scheme = runner.getStringArgumentValue('backup_ht_scheme', user_arguments)
    area_limit_sf = runner.getDoubleArgumentValue('area_limit_sf', user_arguments)
    doas_htg_fuel = runner.getStringArgumentValue('doas_htg_fuel', user_arguments)
    performance_oversizing_factor = runner.getDoubleArgumentValue('performance_oversizing_factor', user_arguments)

    # convert area limit
    area_limit_m2 = OpenStudio.convert(area_limit_sf, 'ft^2', 'm^2').get

    # build standard to use OS standards methods
    template = 'ComStock 90.1-2019'
    std = Standard.build(template)
    # get climate full string and classification (i.e. "5A")
    climate_zone = OpenstudioStandards::Weather.model_get_climate_zone(model)
    climate_zone_classification = climate_zone.split('-')[-1]


    # DOAS temperature supply settings - colder cooling discharge air for humid climates
    doas_dat_clg_c=nil
    doas_dat_htg_c=nil
    doas_type=nil
    doas_includes_clg=nil
    # TODO: the CEC climate zones 7 and 8, on the mild coast of southern California, count as the cold ASHRAE zones, as 'CEC7' and 'CEC8' include '7' and '8'
    if ['1A', '2A', '3A', '4A', '5A', '6A', '7', '7A', '8', '8A'].any? { |word| (climate_zone_classification).include?(word) }
      doas_dat_clg_c = 12.7778
      doas_dat_htg_c = 19.4444
      doas_type = 'ERV'
      doas_includes_clg=true
    else
      doas_dat_clg_c = 15.5556
      doas_dat_htg_c = 19.4444
      doas_type = 'HRV'
      doas_includes_clg=false
    end

    # heat pump discharge air temperatures
    hp_dat_htg = 40.5556
    hp_dat_clg = 12.7778

    # get applicable psz hvac air loops
    selected_air_loops = []
    applicable_area_m2 = 0
    total_area_m2 = 0
    prim_ht_fuel_type = 'electric' # we assume electric unless we find a gas coil in any air loop
    model.getAirLoopHVACs.each do |air_loop_hvac|
      # skip units that are not single zone
      next if air_loop_hvac.thermalZones.length > 1

      # add area
      # TODO: an air loop without a zone crashes the measure here
      thermal_zone = air_loop_hvac.thermalZones[0]
      total_area_m2 += thermal_zone.floorArea * thermal_zone.multiplier
      # skip DOAS units; check sizing for all OA and for DOAS in name
      sizing_system = air_loop_hvac.sizingSystem
      next if sizing_system.allOutdoorAirinCooling && sizing_system.allOutdoorAirinHeating && (air_loop_res?(air_loop_hvac) == false) && (air_loop_hvac.name.to_s.include?("DOAS") || air_loop_hvac.name.to_s.include?("doas"))
      # skip if already heat pump RTU
      # loop throug air loop components to check for heat pump or water coils
      is_hp=false
      is_water_coil=false
      has_heating_coil=true
      air_loop_hvac.supplyComponents.each do |component|
        obj_type = component.iddObjectType.valueName.to_s
        # flag system if contains water coil; this will cause air loop to be skipped
        is_water_coil=true if ['Coil_Heating_Water', 'Coil_Cooling_Water'].any? { |word| (obj_type).include?(word) }
        # flag gas heating as true if gas coil is found in any airloop
        prim_ht_fuel_type= 'gas' if ['Gas', 'GAS', 'gas'].any? { |word| (obj_type).include?(word) }
        # check unitary systems for DX heating or water coils
        if  obj_type=='OS_AirLoopHVAC_UnitarySystem'
          unitary_sys = component.to_AirLoopHVACUnitarySystem.get

          # check if heating coil is DX or water-based; if so, flag the air loop to be skipped
          if unitary_sys.heatingCoil.is_initialized
            htg_coil = unitary_sys.heatingCoil.get.iddObjectType.valueName.to_s
            # check for DX heating coil
            if ['Heating_DX'].any? { |word| (htg_coil).include?(word) }
              is_hp=true
            # check for water heating coil
            elsif ['Water'].any? { |word| (htg_coil).include?(word) }
              is_water_coil=true
            # check for gas heating
            elsif ['Gas', 'GAS', 'gas'].any? { |word| (htg_coil).include?(word) }
              prim_ht_fuel_type='gas'
            end
          else
            runner.registerWarning("No heating coil was found for air loop: #{air_loop_hvac.name} - this equipment will be skipped.")
            has_heating_coil = false
          end
          # check if cooling coil is water-based
          if unitary_sys.coolingCoil.is_initialized
            clg_coil = unitary_sys.coolingCoil.get.iddObjectType.valueName.to_s
            # skip unless coil is water based
            next unless ['Water'].any? { |word| (clg_coil).include?(word) }
            is_water_coil=true
          end
        # flag as hp if air loop contains a heating dx coil
        elsif ['Heating_DX'].any? { |word| (obj_type).include?(word) }
          is_hp=true
        end
      end
      # also skip based on string match, or if dx heating component existed
      next if (is_hp==true) | (((air_loop_hvac.name.to_s.include?("HP")) || (air_loop_hvac.name.to_s.include?("hp")) || (air_loop_hvac.name.to_s.include?("heat pump")) || (air_loop_hvac.name.to_s.include?("Heat Pump"))))
      # skip data centers
      next if ['Data Center', 'DataCenter', 'data center', 'datacenter', 'DATACENTER', 'DATA CENTER'].any? { |word| (air_loop_hvac.name.get).include?(word) }
      # typical models put data centers on their own CRAC/CRAH; the fork helper also catches computer/server room names
      next if air_loop_hvac.name.to_s.match?(/\b(CRAC|CRAH)\b/i) || (OpenstudioStandards::HVAC.respond_to?(:thermal_zone_data_center?) && OpenstudioStandards::HVAC.thermal_zone_data_center?(thermal_zone))
      # skip kitchens
      next if OpenstudioStandards::SpaceType.air_loop_hvac_serves_space_types?(air_loop_hvac, ['food preparation'])
      # skip VAV sysems
      next if ['VAV', 'PVAV'].any? { |word| (air_loop_hvac.name.get).include?(word) }
      # skip if residential system
      next if air_loop_res?(air_loop_hvac)
      # skip if system has no outdoor air, also indication of residential system
      next unless air_loop_hvac.airLoopHVACOutdoorAirSystem.is_initialized
      # skip if evaporative cooling systems
      next if air_loop_evaporative_cooler?(air_loop_hvac)
      # skip if water heating or cooled system
      next if is_water_coil==true
      # skip if space is not heated and cooled
      next unless (OpenstudioStandards::ThermalZone.thermal_zone_heated?(air_loop_hvac.thermalZones[0])) && (OpenstudioStandards::ThermalZone.thermal_zone_cooled?(air_loop_hvac.thermalZones[0]))
      # next if no heating coil
      next if has_heating_coil == false
      # add applicable air loop to list
      selected_air_loops << air_loop_hvac
      # add area served by air loop
      thermal_zone = air_loop_hvac.thermalZones[0]
      applicable_area_m2 += thermal_zone.floorArea * thermal_zone.multiplier
    end

    # fraction of conditioned floorspace
    if total_area_m2 >0
      applicable_floorspace_frac = applicable_area_m2 / total_area_m2
    else
      applicable_floorspace_frac = 0
    end

    # convert total area
    total_area_ft2 = OpenStudio.convert(total_area_m2, 'm^2', 'ft^2').get

    # check if any air loops are applicable to measure
    if (selected_air_loops.empty?)
      runner.registerAsNotApplicable('No applicable air loops in model. No changes will be made.')
      return false
    elsif (applicable_area_m2 > area_limit_m2)
      # TODO: the message gives the area of all single zone air loops, not of the applicable ones
      runner.registerAsNotApplicable("Applicable building area of #{total_area_ft2.round()} exceeds user-defined maximum limit of #{area_limit_sf} square feet. Measure will not be applied.")
      return false
    end

    # report initial condition of model
    runner.registerInitialCondition("The building has #{selected_air_loops.size} applicable air loops that will be replaced with a DOAS-ERV/HRV and heat pump ductless minisplits, representing #{(applicable_floorspace_frac*100).round(2)}% of the building floor area.")


    # work out what to do with all of the air loops before changing any
    # TODO: an air loop with coils and a fan of its own and no unitary system counts as replaced above, and is not converted. All it gets are
    # the efficiencies and the wheel power below
    air_loops = []
    selected_air_loops.sort.each do |air_loop_hvac|
      next unless air_loop_hvac_unitary_system?(air_loop_hvac)

      air_loop = read_air_loop(air_loop_hvac, runner)
      return false if air_loop.nil?

      air_loops << air_loop
    end

    # replace existing applicable air loops with DOAS and minisplits
    unless air_loops.empty?
      # TODO: a gas coil was never put on the DOAS, only left loose in the model, which made the sizing run fail
      if doas_htg_fuel == 'gas_furnace'
        runner.registerError('A gas furnace in the DOAS is not supported. Use electric_resistance as the DOAS heating fuel source.')
        return false
      end
      return false unless apply_spec(model, runner, doas_spec(air_loops, doas_type, doas_dat_clg_c, doas_dat_htg_c))
    end
    air_loops.each do |air_loop|
      if air_loop[:remove]
        runner.registerWarning("#{air_loop[:doas_name]} has an outdoor air flow rate of #{air_loop[:dsn_oa_m3_per_s].round(3)} m3/s which is less than the required 0.001 m3/s. This DOAS will be deleted, but these zone equipment will remain.")
        selected_air_loops.delete(air_loop[:air_loop_hvac])
        next
      end
      air_loop_hvac = air_loop[:air_loop_hvac]
      air_loop_hvac.setName(air_loop[:doas_name])

      # zone equipment sequence as per EnergyPlus I/O:
      # For example, with a dedicated outdoor air system (DOAS), the air terminal for the
      # DOAS should be assigned Heating Sequence = 1 and Cooling Sequence = 1. Any other equipment should be
      # assigned sequence 2 or higher so that it will see the net load after the DOAS air is added to the zone.
      # the DOAS air terminal takes sequence 1; the minisplit and any other zone equipment follow in their order
      # a spec gives a sequence to the equipment it adds, not to a terminal that is there already
      thermal_zone = air_loop[:thermal_zone]
      doas_terminal = thermal_zone.airLoopHVACTerminals.find do |terminal|
        terminal_loop = terminal.to_HVACComponent.get.airLoopHVAC
        terminal_loop.is_initialized && terminal_loop.get.handle.to_s == air_loop_hvac.handle.to_s
      end
      if doas_terminal.nil?
        runner.registerWarning("No DOAS air terminal found in #{thermal_zone.name}; zone equipment sequence not changed.")
      else
        thermal_zone.setCoolingPriority(doas_terminal, 1)
        thermal_zone.setHeatingPriority(doas_terminal, 1)
      end
    end

    # perform sizing run to get sizing values
    if std.model_run_sizing_run(model, "#{Dir.pwd}/SR_HP") == false
      # TODO: there is no error that says that the sizing run failed
      return false
    end

    # loop through airloops to get the parameters that require sizing values
    wheel_powers = []
    selected_air_loops.sort.each do |air_loop_hvac|

      # set DOAS wheel power
      # get DOAS outdoor air flow rate; this will be used to set heat recovery wheel power
      oa_system = air_loop_hvac.airLoopHVACOutdoorAirSystem.get
      controller_oa = oa_system.getControllerOutdoorAir
      doas_oa_flow_m3_per_s = nil
      if controller_oa.minimumOutdoorAirFlowRate.is_initialized
        doas_oa_flow_m3_per_s = controller_oa.minimumOutdoorAirFlowRate.get
      elsif controller_oa.autosizedMinimumOutdoorAirFlowRate.is_initialized
        doas_oa_flow_m3_per_s = controller_oa.autosizedMinimumOutdoorAirFlowRate.get
      else
        runner.registerError("No outdoor air sizing information was found for #{controller_oa.name}, which is required for setting ERV wheel power consumption.")
        return false
      end

      # get wheel power of DOAS HRV/ERV system using sized DOAS OA values
      air_loop_hvac.oaComponents.each do |component|
        component_name = component.name.to_s
        next if component_name.include? "Node"
        if ['ERV', 'HRV'].any? { |word| (component_name).include?(word) }
          next if component.to_HeatExchangerAirToAirSensibleAndLatent.empty?

          # for HRV systems
          if doas_type == 'HRV'
            # add 0.5 inches total static pressure
            # From p.96 of https://www.pnnl.gov/main/publications/external/technical_reports/PNNL-20405.pdf
            default_fan_efficiency = 0.55
            power = (doas_oa_flow_m3_per_s * 62.21 / default_fan_efficiency) + (doas_oa_flow_m3_per_s * 0.9 * 62.21 / default_fan_efficiency)
            wheel_powers << [air_loop_hvac.name.to_s, component_name, power]
          else
            # add 0.65 inches static pressure to both supply and return
            # From p.96 of https://www.pnnl.gov/main/publications/external/technical_reports/PNNL-20405.pdf
            default_fan_efficiency = 0.55
            power = (doas_oa_flow_m3_per_s * 212.5 / default_fan_efficiency) + (doas_oa_flow_m3_per_s * 0.9 * 162.5 / default_fan_efficiency) + 50
            wheel_powers << [air_loop_hvac.name.to_s, component_name, power]
          end
        end
      end
    end

    # loop through thermal zones to size the zone equipment
    minisplits = []
    air_loops.each do |air_loop|
      thermal_zone = air_loop[:thermal_zone]
      # get zone unitary system in thermal zone equipment
      unitary_sys = model.getAirLoopHVACUnitarySystemByName("#{air_loop[:doas_name]} Zone Mini Split Heat Pump").get

      # get design airflow of zone unitary system object
      dsn_clg_airflow=nil
      dsn_htg_airflow=nil
      # get cooling airflow
      if unitary_sys.autosizedSupplyAirFlowRateDuringCoolingOperation.is_initialized
        dsn_clg_airflow=unitary_sys.autosizedSupplyAirFlowRateDuringCoolingOperation.get
      else
        runner.registerError("Unitary system cooling airflow rates not found for #{unitary_sys}")
        return false
      end
      # get heating airflow
      if unitary_sys.autosizedSupplyAirFlowRateDuringHeatingOperation.is_initialized
        dsn_htg_airflow=unitary_sys.autosizedSupplyAirFlowRateDuringHeatingOperation.get
      else
        runner.registerError("Unitary system heating airflow rates not found for #{unitary_sys}")
        return false
      end

      # design airflow will be max of heating and cooling airflows
      dsn_airflow = [dsn_clg_airflow, dsn_htg_airflow].max()

      # get design cooling and heating load of zone unitary system; this will set multispeed coil stage parameters
      dsn_clg_load=nil
      dsn_htg_load=nil
      # for cooling
      dummy_clg_coil= unitary_sys.coolingCoil.get.to_CoilCoolingDXSingleSpeed.get
      if dummy_clg_coil.autosizedRatedTotalCoolingCapacity.is_initialized
        dsn_clg_load = dummy_clg_coil.autosizedRatedTotalCoolingCapacity.get
      else
        runner.registerError("Unitary system cooling capacity not found for cooling coil in #{unitary_sys.name}")
        return false
      end
      # for heating
      dummy_htg_coil= unitary_sys.heatingCoil.get.to_CoilHeatingElectric.get
      if dummy_htg_coil.autosizedNominalCapacity.is_initialized
        dsn_htg_load = dummy_htg_coil.autosizedNominalCapacity.get
      else
        runner.registerError("Unitary system heating capacity not found for cooling coil in #{unitary_sys.name}")
        return false
      end

      #################################### Start Sizing Logic

      # minimum temperature for compressor operation (-15F from mitsubishi 33 SEER unit)
      min_comp_lockout_temp = -26.1111

      # get heating design day temperatures into list
      li_design_days = model.getDesignDays
      li_htg_dsgn_day_temps = []
      # loop through list of design days, add heating temps
      li_design_days.sort.each do |dd|
        day_type = dd.dayType
        # add design day drybulb temperature if winter design day
        next unless day_type == 'WinterDesignDay'
        li_htg_dsgn_day_temps << dd.maximumDryBulbTemperature
      end
      if li_htg_dsgn_day_temps.empty?
        runner.registerError('No winter design day was found, which is required for sizing the heat pumps.')
        return false
      end
      # get coldest design day temp for manual sizing
      wntr_design_day_temp_c = li_htg_dsgn_day_temps.min()

      # set heat pump sizing temp based on user-input value and design day
      hp_sizing_temp_c=nil
      if wntr_design_day_temp_c < min_comp_lockout_temp
        hp_sizing_temp_c = min_comp_lockout_temp
        runner.registerInfo("For heat pump sizing, heating design day temperature is #{OpenStudio.convert(wntr_design_day_temp_c, 'C', 'F').get.round(0)}F while the minimum compressor lockout temperature of the heat pumps is #{OpenStudio.convert(min_comp_lockout_temp, 'C', 'F').get.round(0)}F. Since the design day temperature is lower than the compressor lockout temperature, the compressor lockout temperature will be used for sizing the heat pump. Backup electric resistance heating will accomodate the remaining load.")
      else
        hp_sizing_temp_c = wntr_design_day_temp_c
        runner.registerInfo("For heat pump sizing, heating design day temperature is #{OpenStudio.convert(wntr_design_day_temp_c, 'C', 'F').get.round(0)}F while the minimum compressor lockout temperature of the heat pumps is #{OpenStudio.convert(min_comp_lockout_temp, 'C', 'F').get.round(0)}F. The heating design day temperature is above the compressor lockout temperature, so the heat pump will be sized according to the design day temperature.")
      end

      # determine heating load curve; y=mx+b
      # assumes 0 load at 60F (15.556 C)
      htg_load_slope = (0-dsn_htg_load) / (15.5556-wntr_design_day_temp_c)
      htg_load_intercept = dsn_htg_load - (htg_load_slope * wntr_design_day_temp_c)

      # calculate heat pump design load, derate factors, and required rated capacities (at stage 4) for different OA temperatures; assumes 75F interior temp (23.8889C)
      ia_temp_c = 23.8889
      # design - temperature determined by design days in specified weather file
      oa_temp_c = wntr_design_day_temp_c
      dns_htg_load_at_dsn_temp = dsn_htg_load
      hp_derate_factor_at_dsn = 1.09830653306452 + -0.010386676170938*ia_temp_c + 0*ia_temp_c**2 + 0.0145161290322581*oa_temp_c + 0*oa_temp_c**2 + 0*ia_temp_c*oa_temp_c
      req_rated_hp_cap_at_47f_to_meet_load_at_dsn = dns_htg_load_at_dsn_temp / hp_derate_factor_at_dsn
      # 0F
      oa_temp_c = -17.7778
      dns_htg_load_at_0f = htg_load_slope*(-17.7778) + htg_load_intercept
      hp_derate_factor_at_0f = 1.09830653306452 + -0.010386676170938*ia_temp_c + 0*ia_temp_c**2 + 0.0145161290322581*oa_temp_c + 0*oa_temp_c**2 + 0*ia_temp_c*oa_temp_c
      req_rated_hp_cap_at_47f_to_meet_load_at_0f = dns_htg_load_at_0f / hp_derate_factor_at_0f
      # 17F
      oa_temp_c = -8.33333
      dns_htg_load_at_17f = htg_load_slope*(-8.33333) + htg_load_intercept
      hp_derate_factor_at_17f = 1.09830653306452 + -0.010386676170938*ia_temp_c + 0*ia_temp_c**2 + 0.0145161290322581*oa_temp_c + 0*oa_temp_c**2 + 0*ia_temp_c*oa_temp_c
      req_rated_hp_cap_at_47f_to_meet_load_at_17f = dns_htg_load_at_17f / hp_derate_factor_at_17f
      # 47F - note that this is rated conditions, so "derate" factor is either 1 from the curve, or will be normlized to 1 by E+ during simulation
      oa_temp_c = 8.33333
      # TODO: the load is that at 17F, not 47F. It is only in the message below
      dns_htg_load_at_47f = htg_load_slope*(-8.33333) + htg_load_intercept
      hp_derate_factor_at_47f = 1
      req_rated_hp_cap_at_47f_to_meet_load_at_47f = dns_htg_load_at_47f / hp_derate_factor_at_47f
      # user-specified design
      oa_temp_c = hp_sizing_temp_c
      dns_htg_load_at_user_dsn_temp = htg_load_slope*hp_sizing_temp_c + htg_load_intercept
      hp_derate_factor_at_user_dsn = 1.09830653306452 + -0.010386676170938*ia_temp_c + 0*ia_temp_c**2 + 0.0145161290322581*oa_temp_c + 0*oa_temp_c**2 + 0*ia_temp_c*oa_temp_c
      req_rated_hp_cap_at_user_dsn_to_meet_load_at_user_dsn = dns_htg_load_at_user_dsn_temp / hp_derate_factor_at_user_dsn

      # determine heat pump system sizing based on user-specified sizing temperature and user-specified maximum upsizing limits
      # get maximum cooling capacity with user-specified upsizing
      max_cool_cap_w_upsize = dsn_clg_load * (performance_oversizing_factor+1)
      max_heat_cap_w_upsize = max_cool_cap_w_upsize

      # set derate factor to 0 if less than -13F (-25 C)
      # TODO: this is after the required capacity was found with the factor of the curve, so it is only in the message below
      if wntr_design_day_temp_c < -25
        hp_derate_factor_at_user_dsn = 0
      end

      # cooling capacity
      cool_cap_oversize_pct_actual=nil
      if req_rated_hp_cap_at_user_dsn_to_meet_load_at_user_dsn < dsn_clg_load
        cool_cap_oversize_pct_actual = 0
      else
        cool_cap_oversize_pct_actual = (((dsn_clg_load - req_rated_hp_cap_at_user_dsn_to_meet_load_at_user_dsn) / dsn_clg_load).abs() * 100).round(2)
      end

      # set heat pump heating and cooling capacities based on design loads, user-specified backup heating, and design oversizing.
      dx_rated_clg_cap_applied = nil
      dx_rated_htg_cap_applied = nil
      # If required heat pump size for heating is less than what is required for cooling, size to cooling
      if req_rated_hp_cap_at_user_dsn_to_meet_load_at_user_dsn <= dsn_clg_load
        # set rated heating capacity equal to upsized cooling capacity times the user-specified heating to cooling sizing ratio
        dx_rated_htg_cap_applied = dsn_clg_load
        # set rated cooling capacity
        dx_rated_clg_cap_applied = dsn_clg_load
        # print register
        runner.registerInfo("For air loop #{thermal_zone.name}:
                            Design Heating Load: #{OpenStudio.convert(dsn_htg_load, 'W', 'ton').get.round(1)} tons
                            Design Cooling Load: #{OpenStudio.convert(dsn_clg_load, 'W', 'ton').get.round(1)} tons
                            Heating to Cooling Load Ratio: #{(dsn_htg_load/dsn_clg_load).round(2)}
                            Weather File Design Day Temperature: #{OpenStudio.convert(wntr_design_day_temp_c, 'C', 'F').get.round(0)}F
                            Design Sizing Temperature Accounting for -15F Compressor Lockout: #{OpenStudio.convert(hp_sizing_temp_c, 'C', 'F').get.round(0)}F
                            Heat Pump Derate Factor at Design Sizing Temperature (#{OpenStudio.convert(hp_sizing_temp_c, 'C', 'F').get.round(0)}F): #{hp_derate_factor_at_user_dsn.round(2)}
                            Heat Pump Capacity at Rated Condition (47F) Required to Meet Load at Design Sizing Temperature: #{OpenStudio.convert(req_rated_hp_cap_at_user_dsn_to_meet_load_at_user_dsn, 'W', 'ton').get.round(1)} tons
                            Sizing % increase required to Meet Load at Design Sizing Temperature vs. Cooling Sizing Requirement: #{cool_cap_oversize_pct_actual}%
                            User-Defined Maximum Heat Pump Oversizing Limit: #{performance_oversizing_factor*100}%
                            Applied Heat Pump Sizing at Rated Conditions (47F): #{OpenStudio.convert(dx_rated_htg_cap_applied, 'W', 'ton').get.round(1)} tons
                            % of Design Heating Load Met at Design Sizing Temperature (#{OpenStudio.convert(hp_sizing_temp_c, 'C', 'F').get.round(0)}F) with Applied Sizing: #{(dx_rated_htg_cap_applied/req_rated_hp_cap_at_user_dsn_to_meet_load_at_user_dsn).round(2)*100}%
                            % of Design Heating Load Met at 0F with Applied Sizing: #{(dx_rated_htg_cap_applied/req_rated_hp_cap_at_47f_to_meet_load_at_0f).round(1)*100}%
                            % of Design Heating Load Met at 17F with Applied Sizing: #{(dx_rated_htg_cap_applied/req_rated_hp_cap_at_47f_to_meet_load_at_17f).round(1)*100}%
                            % of Design Heating Load Met at 47F with Applied Sizing: #{((dx_rated_htg_cap_applied/req_rated_hp_cap_at_47f_to_meet_load_at_47f)*100).round(1)}%
                            ")
      # If required heat pump size for heating is greater than design cooling load, but less than user-defined oversizing limit, size to required heating load
      elsif req_rated_hp_cap_at_user_dsn_to_meet_load_at_user_dsn <= max_heat_cap_w_upsize
        # set rated heating coil equal to desired sized value, which should be below the suer-input limit
        dx_rated_htg_cap_applied = req_rated_hp_cap_at_user_dsn_to_meet_load_at_user_dsn
        # set cooling capacity to appropriate ratio based on heating capacity needs
        cool_cap = req_rated_hp_cap_at_user_dsn_to_meet_load_at_user_dsn
        cool_cap_oversize_pct_actual = (((dsn_clg_load-cool_cap) / dsn_clg_load).abs() * 100).round(2)
        dx_rated_clg_cap_applied = cool_cap
        # print register
        runner.registerInfo("For air loop #{thermal_zone.name}:
                            Design Heating Load: #{OpenStudio.convert(dsn_htg_load, 'W', 'ton').get.round(1)} tons
                            Design Cooling Load: #{OpenStudio.convert(dsn_clg_load, 'W', 'ton').get.round(1)} tons
                            Heating to Cooling Load Ratio: #{(dsn_htg_load/dsn_clg_load).round(2)}
                            Weather File Design Day Temperature: #{OpenStudio.convert(wntr_design_day_temp_c, 'C', 'F').get.round(0)}F
                            Design Sizing Temperature Accounting for -15F Compressor Lockout: #{OpenStudio.convert(hp_sizing_temp_c, 'C', 'F').get.round(0)}F
                            Heat Pump Derate Factor at Design Sizing Temperature (#{OpenStudio.convert(hp_sizing_temp_c, 'C', 'F').get.round(0)}F): #{hp_derate_factor_at_user_dsn.round(2)}
                            Heat Pump Capacity at Rated Condition (47F) Required to Meet Load at Design Sizing Temperature: #{OpenStudio.convert(req_rated_hp_cap_at_user_dsn_to_meet_load_at_user_dsn, 'W', 'ton').get.round(1)} tons
                            Sizing % increase required to Meet Load at Design Sizing Temperature vs. Cooling Sizing Requirement: #{cool_cap_oversize_pct_actual}%
                            User-Defined Maximum Heat Pump Oversizing Limit: #{performance_oversizing_factor*100}%
                            Applied Heat Pump Sizing at Rated Conditions (47F): #{OpenStudio.convert(dx_rated_htg_cap_applied, 'W', 'ton').get.round(1)} tons
                            % of Design Heating Load Met at Design Sizing Temperature (#{OpenStudio.convert(hp_sizing_temp_c, 'C', 'F').get.round(0)}F) with Applied Sizing: #{(dx_rated_htg_cap_applied/req_rated_hp_cap_at_user_dsn_to_meet_load_at_user_dsn).round(2)*100}%
                            % of Design Heating Load Met at 0F with Applied Sizing: #{(dx_rated_htg_cap_applied/req_rated_hp_cap_at_47f_to_meet_load_at_0f).round(1)*100}%
                            % of Design Heating Load Met at 17F with Applied Sizing: #{(dx_rated_htg_cap_applied/req_rated_hp_cap_at_47f_to_meet_load_at_17f).round(1)*100}%
                            % of Design Heating Load Met at 47F with Applied Sizing: #{((dx_rated_htg_cap_applied/req_rated_hp_cap_at_47f_to_meet_load_at_47f)*100).round(1)}%
                            ")
      else
        # set rated heating capacity to maximum allowable based on cooling capacity maximum limit
        dx_rated_htg_cap_applied = max_cool_cap_w_upsize
        # set rated cooling capacity to maximum allowable based on oversizing limit
        dx_rated_clg_cap_applied = max_cool_cap_w_upsize
        # print register
        # runner.registerInfo("For air loop #{air_loop_hvac.name}:
        #   >>Heating Sizing Information: Total heating requirement at design conditions is #{OpenStudio.convert(req_rated_hp_cap_at_user_dsn_to_meet_load_at_user_dsn, 'W', 'ton').get.round(2)} tons. User-input HP heating design temperature is #{OpenStudio.convert(hp_sizing_temp_c, 'C', 'F').get.round(0)}F, which yields a HP capacity derate factor of #{hp_derate_factor_at_user_dsn.round(2)} from the performance curve and a resulting heating capacity of #{OpenStudio.convert((req_rated_hp_cap_at_user_dsn_to_meet_load_at_user_dsn * hp_derate_factor_at_user_dsn), 'W', 'ton').get.round(2)} tons at #{OpenStudio.convert(hp_sizing_temp_c, 'C', 'F').get.round(0)}F. For the heat pump to meet the design heating load of #{OpenStudio.convert(req_rated_hp_cap_at_user_dsn_to_meet_load_at_user_dsn, 'W', 'ton').get.round(2)} tons at the design temperature of #{OpenStudio.convert(hp_sizing_temp_c, 'C', 'F').get.round(0)}F, the rated heat pump size (at 47F) must be greater than #{OpenStudio.convert(req_rated_hp_cap_at_user_dsn_to_meet_load_at_user_dsn, 'W', 'ton').get.round(2)} tons.
        #   >>Cooling Sizing Information: Total cooling requirement is #{OpenStudio.convert(dsn_clg_load, 'W', 'ton').get.round(2)} tons.
        #   >>Sizing Limits: Increasing the HP total capacity to accomodate potential additional heating capacity is capped such that the resulting cooling capacity does not exceed the user-input oversizing factor of #{performance_oversizing_factor+1} times the required cooling load of #{OpenStudio.convert(dsn_clg_load, 'W', 'ton').get.round(2)} tons. Therefore, the cooling capacity cannot exceed #{OpenStudio.convert(dsn_clg_load * (performance_oversizing_factor+1), 'W', 'ton').get.round(2)} tons, the final hp heating capacity cannot exceed #{OpenStudio.convert(dsn_clg_load*(performance_oversizing_factor+1), 'W', 'ton').get.round(2)} tons.
        #   >>Sizing Results: To meet the design heating load of #{OpenStudio.convert((req_rated_hp_cap_at_user_dsn_to_meet_load_at_user_dsn), 'W', 'ton').get.round(2)} tons at#{OpenStudio.convert(hp_sizing_temp_c, 'C', 'F').get.round(0)}F, the compressor needs to be oversized by #{cool_cap_oversize_pct_actual}%, which is beyond the user-input maximum value of #{(performance_oversizing_factor*100).round(2)}%. Therefore, the unit will be sized to the user-input maximum allowable, which results in a rated cooling capacity of#{OpenStudio.convert(max_cool_cap_w_upsize, 'W', 'ton').get.round(2)} tons, a rated heating capacity (at 47F) of #{OpenStudio.convert((max_cool_cap_w_upsize), 'W', 'ton').get.round(2)} tons, and a heating capacity at design temperature(#{OpenStudio.convert(hp_sizing_temp_c, 'C', 'F').get.round(0)}F) of #{OpenStudio.convert(((max_cool_cap_w_upsize) * hp_derate_factor_at_user_dsn), 'W', 'ton').get.round(2)} tons, which is #{((((max_cool_cap_w_upsize) * hp_derate_factor_at_user_dsn) / (req_rated_hp_cap_at_user_dsn_to_meet_load_at_user_dsn))*100).round(2)}% of the design heating load at this temperature. For reference, the WEATHER FILE heating design day temperature of #{OpenStudio.convert(wntr_design_day_temp_c, 'C', 'F').get.round(0)}F yields a derate factor of#{hp_derate_factor_at_user_dsn.round(2)}, which results in a heating capacity of #{OpenStudio.convert((max_cool_cap_w_upsize * hp_derate_factor_at_user_dsn), 'W', 'ton').get.round(2)} tons at this temperature, which is #{(((max_cool_cap_w_upsize * hp_derate_factor_at_user_dsn) / req_rated_hp_cap_at_user_dsn_to_meet_load_at_user_dsn) * 100).round(2)}% of the design heating load at this temperature.")
        runner.registerInfo("For air loop #{thermal_zone.name}:
                            Design Heating Load: #{OpenStudio.convert(dsn_htg_load, 'W', 'ton').get.round(1)} tons
                            Design Cooling Load: #{OpenStudio.convert(dsn_clg_load, 'W', 'ton').get.round(1)} tons
                            Heating to Cooling Load Ratio: #{(dsn_htg_load/dsn_clg_load).round(2)}
                            Weather File Design Day Temperature: #{OpenStudio.convert(wntr_design_day_temp_c, 'C', 'F').get.round(0)}F
                            Design Sizing Temperature Accounting for -15F Compressor Lockout: #{OpenStudio.convert(hp_sizing_temp_c, 'C', 'F').get.round(0)}F
                            Heat Pump Derate Factor at Design Sizing Temperature (#{OpenStudio.convert(hp_sizing_temp_c, 'C', 'F').get.round(0)}F): #{hp_derate_factor_at_user_dsn.round(2)}
                            Heat Pump Capacity at Rated Condition (47F) Required to Meet Load at Design Sizing Temperature: #{OpenStudio.convert(req_rated_hp_cap_at_user_dsn_to_meet_load_at_user_dsn, 'W', 'ton').get.round(1)} tons
                            Sizing % increase required to Meet Load at Design Sizing Temperature vs. Cooling Sizing Requirement: #{cool_cap_oversize_pct_actual}%
                            User-Defined Maximum Heat Pump Oversizing Limit: #{performance_oversizing_factor*100}%
                            Applied Heat Pump Sizing at Rated Conditions (47F): #{OpenStudio.convert(dx_rated_htg_cap_applied, 'W', 'ton').get.round(1)} tons
                            % of Design Heating Load Met at Design Sizing Temperature (#{OpenStudio.convert(hp_sizing_temp_c, 'C', 'F').get.round(0)}F) with Applied Sizing: #{(dx_rated_htg_cap_applied/req_rated_hp_cap_at_user_dsn_to_meet_load_at_user_dsn).round(2)*100}%
                            % of Design Heating Load Met at 0F with Applied Sizing: #{(dx_rated_htg_cap_applied/req_rated_hp_cap_at_47f_to_meet_load_at_0f).round(1)*100}%
                            % of Design Heating Load Met at 17F with Applied Sizing: #{(dx_rated_htg_cap_applied/req_rated_hp_cap_at_47f_to_meet_load_at_17f).round(1)*100}%
                            % of Design Heating Load Met at 47F with Applied Sizing: #{((dx_rated_htg_cap_applied/req_rated_hp_cap_at_47f_to_meet_load_at_47f)*100).round(1)}%
                            ")
      end

      #################################### End Sizing Logic

      minisplits << {
        unit_name: unitary_sys.name.to_s, zone_name: thermal_zone.name.to_s,
        clg_capacity_w: dx_rated_clg_cap_applied, htg_capacity_w: dx_rated_htg_cap_applied,
        dsn_airflow: dsn_airflow, dsn_htg_load: dsn_htg_load
      }
    end

    # set wheel power, and replace the placeholder coils with multispeed heat pumps
    unless wheel_powers.empty? && minisplits.empty?
      return false unless apply_spec(model, runner, minisplit_spec(wheel_powers, minisplits, 1 + performance_oversizing_factor))
    end

    selected_air_loops.sort.each do |air_loop_hvac|
      # set DOAS fan and DX cooling coil to code standards
      air_loop_hvac.supplyComponents.each do |component|
        if component.to_CoilCoolingDXSingleSpeed.is_initialized
          doas_clg_coil = component.to_CoilCoolingDXSingleSpeed.get
          forget_stated_name(doas_clg_coil)
          std.coil_cooling_dx_single_speed_apply_efficiency_and_curves(doas_clg_coil, {})
        elsif component.to_FanOnOff.is_initialized
          doas_sf = component.to_FanOnOff.get
          forget_stated_name(doas_sf)
          std.prototype_fan_apply_prototype_fan_efficiency(doas_sf)
        elsif component.to_FanConstantVolume.is_initialized
          doas_sf = component.to_FanConstantVolume.get
          forget_stated_name(doas_sf)
          std.prototype_fan_apply_prototype_fan_efficiency(doas_sf)
        end
      end
    end

    return true
  end
end

# register the measure to be used by the application
HvacDoasHpMinisplits.new.registerWithApplication
