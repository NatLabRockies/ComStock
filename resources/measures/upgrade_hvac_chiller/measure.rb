# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.

require 'comstock-typical'

# start the measure
class UpgradeHvacChiller < OpenStudio::Measure::ModelMeasure
  # human readable name
  def name
    # Measure name should be the title case of the class name.
    'upgrade_hvac_chiller'
  end

  # human readable description
  def description
    'The UpgradeHvacChiller measure is designed to improve the energy efficiency and performance of HVAC systems by upgrading chillers, pumps, and control strategies in a building model. This measure reflects the latest performance of chillers in the current market (as of 2025 May) and provides options for upgrading air-cooled and water-cooled chillers, optimizing pump performance, and implementing advanced control strategies.'
  end

  # human readable description of modeling approach
  def modeler_description
    'Chiller Upgrades: Replaces existing chillers with high-efficiency models. Supports both air-cooled and water-cooled chillers. Updates performance curves and adjusts reference COPs to reflect improved efficiency. Pump Upgrades: Updates pump motor efficiencies to meet ASHRAE 90.1-2019 standards. Optimizes part-load performance for variable-speed pumps. Control Strategy Enhancements: Adds outdoor air temperature reset for chilled water supply temperature (design temperature at 80 F outdoor air, 10 F warmer at 60 F) on chilled water loops; a loop that serves a data center CRAH keeps its design temperature, and hot water and service water loops are not reset. Implements condenser water temperature reset based on Appendix G of ASHRAE 90.1-2019. Detailed Reporting: Provides pre- and post-upgrade specifications for chillers, pumps, and control systems. Includes debugging options for detailed logs during measure execution.'
  end

  # define the arguments that the user will input
  def arguments(_model)
    args = OpenStudio::Measure::OSArgumentVector.new

    # upgrade pumps
    upgrade_pump = OpenStudio::Measure::OSArgument.makeBoolArgument('upgrade_pump', true)
    upgrade_pump.setDisplayName('Update pump specifications based on the latest 90.1 standards?')
    upgrade_pump.setDefaultValue(true)
    args << upgrade_pump

    # add outdoor air temperature reset for chilled water supply temperature
    chw_oat_reset = OpenStudio::Measure::OSArgument.makeBoolArgument('chw_oat_reset', true)
    chw_oat_reset.setDisplayName('Add outdoor air temperature reset for chilled water supply temperature?')
    chw_oat_reset.setDefaultValue(true)
    args << chw_oat_reset

    # add outdoor air temperature reset for condenser water temperature
    cw_oat_reset = OpenStudio::Measure::OSArgument.makeBoolArgument('cw_oat_reset', true)
    cw_oat_reset.setDisplayName('Add outdoor air temperature reset for condenser water temperature?')
    cw_oat_reset.setDefaultValue(true)
    args << cw_oat_reset

    # print out details?
    debug_verbose = OpenStudio::Measure::OSArgument.makeBoolArgument('debug_verbose', true)
    debug_verbose.setDisplayName('Print out detailed debugging logs if this parameter is true')
    debug_verbose.setDefaultValue(false)
    args << debug_verbose

    args
  end

  # get chiller specifications
  def self.chiller_specifications(chillers)
    # initialize variables
    cop_weighted_sum_acc = 0
    capacity_total_w_acc = 0
    counts_chillers_acc = 0
    cop_weighted_sum_wcc = 0
    capacity_total_w_wcc = 0
    counts_chillers_wcc = 0
    curve_summary = {}

    # loop through chillers and get specifications
    chillers.each do |chiller|
      condenser_type = chiller.condenserType

      # get performance specs
      case condenser_type
      when 'AirCooled'
        capacity_w = if chiller.referenceCapacity.is_initialized
                       chiller.referenceCapacity.get
                     elsif chiller.autosizedReferenceCapacity.is_initialized
                       chiller.autosizedReferenceCapacity.get
                     else
                       0.0
                     end
        cop = chiller.referenceCOP
        capacity_total_w_acc += capacity_w
        cop_weighted_sum_acc += cop * capacity_w
        counts_chillers_acc += 1
      when 'WaterCooled'
        capacity_w = if chiller.referenceCapacity.is_initialized
                       chiller.referenceCapacity.get
                     elsif chiller.autosizedReferenceCapacity.is_initialized
                       chiller.autosizedReferenceCapacity.get
                     else
                       0.0
                     end
        cop = chiller.referenceCOP
        capacity_total_w_wcc += capacity_w
        cop_weighted_sum_wcc += cop * capacity_w
        counts_chillers_wcc += 1
      end

      # get curves
      cap_f_t = chiller.coolingCapacityFunctionOfTemperature
      eir_f_t = chiller.electricInputToCoolingOutputRatioFunctionOfTemperature
      eir_f_plr = chiller.electricInputToCoolingOutputRatioFunctionOfPLR
      curve_summary[chiller.name.to_s] = {}
      curve_summary[chiller.name.to_s]['cap_f_t'] = cap_f_t.name.to_s
      curve_summary[chiller.name.to_s]['eir_f_t'] = eir_f_t.name.to_s
      curve_summary[chiller.name.to_s]['eir_f_plr'] = eir_f_plr.name.to_s
    end
    cop_weighted_average_acc = capacity_total_w_acc > 0.0 ? cop_weighted_sum_acc / capacity_total_w_acc : 0.0
    cop_weighted_average_wcc = capacity_total_w_wcc > 0.0 ? cop_weighted_sum_wcc / capacity_total_w_wcc : 0.0

    [
      counts_chillers_acc,
      capacity_total_w_acc,
      cop_weighted_average_acc,
      counts_chillers_wcc,
      capacity_total_w_wcc,
      cop_weighted_average_wcc,
      curve_summary
    ]
  end

  # get pump specifications
  def self.pump_specifications(applicable_pumps, pumps, std)
    # initialize variables
    pump_motor_eff_weighted_sum = 0.0
    pump_motor_bhp_weighted_sum = 0.0
    pump_rated_flow_total = 0.0
    pump_var_part_load_curve_coeff1_weighted_sum = 0.0
    pump_var_part_load_curve_coeff2_weighted_sum = 0.0
    pump_var_part_load_curve_coeff3_weighted_sum = 0.0
    pump_var_part_load_curve_coeff4_weighted_sum = 0.0

    # get pump specs
    pumps.each do |pump|
      # check if this pump is used on chiller systems
      chiller_pump = false
      plant_loop = pump.plantLoop.get
      plant_loop.supplyComponents.each do |sc|
        chiller_pump = true if sc.to_ChillerElectricEIR.is_initialized
      end

      next if chiller_pump == false

      # add pump to applicable pump list
      applicable_pumps << pump

      # get rated flow
      rated_flow_m_3_per_s = if pump.ratedFlowRate.is_initialized
                               pump.ratedFlowRate.get
                             elsif pump.autosizedRatedFlowRate.is_initialized
                               pump.autosizedRatedFlowRate.get
                             else
                               0.0
                             end

      # pump motor efficiency
      pump_motor_eff = pump.motorEfficiency

      # pump motor BHP
      pump_motor_bhp = OpenstudioStandards::HVAC.pump_get_brake_horsepower(pump)

      # get partload curve coefficients from variable speed pump
      if pump.to_PumpVariableSpeed.is_initialized
        pump_var_part_load_curve_coeff1_weighted_sum += pump.coefficient1ofthePartLoadPerformanceCurve * rated_flow_m_3_per_s
        pump_var_part_load_curve_coeff2_weighted_sum += pump.coefficient2ofthePartLoadPerformanceCurve * rated_flow_m_3_per_s
        pump_var_part_load_curve_coeff3_weighted_sum += pump.coefficient3ofthePartLoadPerformanceCurve * rated_flow_m_3_per_s
        pump_var_part_load_curve_coeff4_weighted_sum += pump.coefficient4ofthePartLoadPerformanceCurve * rated_flow_m_3_per_s
      end

      # calc weighted sums
      pump_rated_flow_total += rated_flow_m_3_per_s
      pump_motor_eff_weighted_sum += pump_motor_eff * rated_flow_m_3_per_s
      pump_motor_bhp_weighted_sum += pump_motor_bhp * rated_flow_m_3_per_s
    end

    # calc weghted averages
    pump_motor_eff_weighted_average = pump_rated_flow_total > 0.0 ? pump_motor_eff_weighted_sum / pump_rated_flow_total : 0.0
    pump_motor_bhp_weighted_average = pump_rated_flow_total > 0.0 ? pump_motor_bhp_weighted_sum / pump_rated_flow_total : 0.0
    pump_var_part_load_curve_coeff1_weighted_avg = pump_rated_flow_total > 0.0 ? pump_var_part_load_curve_coeff1_weighted_sum / pump_rated_flow_total : 0.0
    pump_var_part_load_curve_coeff2_weighted_avg = pump_rated_flow_total > 0.0 ? pump_var_part_load_curve_coeff2_weighted_sum / pump_rated_flow_total : 0.0
    pump_var_part_load_curve_coeff3_weighted_avg = pump_rated_flow_total > 0.0 ? pump_var_part_load_curve_coeff3_weighted_sum / pump_rated_flow_total : 0.0
    pump_var_part_load_curve_coeff4_weighted_avg = pump_rated_flow_total > 0.0 ? pump_var_part_load_curve_coeff4_weighted_sum / pump_rated_flow_total : 0.0

    [
      applicable_pumps,
      pump_rated_flow_total,
      pump_motor_eff_weighted_average,
      pump_motor_bhp_weighted_average,
      pump_var_part_load_curve_coeff1_weighted_avg,
      pump_var_part_load_curve_coeff2_weighted_avg,
      pump_var_part_load_curve_coeff3_weighted_avg,
      pump_var_part_load_curve_coeff4_weighted_avg
    ]
  end

  # get control specifications
  def self.control_specifications(model)
    # initialize variables
    total_count_spm_chw = 0.0
    total_count_spm_cw = 0.0
    fraction_chw_oat_reset_enabled_sum = 0.0
    fraction_cw_oat_reset_enabled_sum = 0.0

    # get plant loops
    plant_loops = model.getPlantLoops

    # get pump specs
    plant_loops.each do |plant_loop|
      # get loop type
      sizing_plant = plant_loop.sizingPlant
      loop_type = sizing_plant.loopType

      # get setpoint managers
      spms = plant_loop.supplyOutletNode.setpointManagers

      case loop_type
      when 'Cooling'
        # get control specifications
        spms.each do |spm|
          total_count_spm_chw += 1
          fraction_chw_oat_reset_enabled_sum += 1 if spm.to_SetpointManagerOutdoorAirReset.is_initialized
        end
      when 'Condenser'
        # get control specifications
        spms.each do |spm|
          total_count_spm_cw += 1
          fraction_cw_oat_reset_enabled_sum += 1 if spm.to_SetpointManagerFollowOutdoorAirTemperature.is_initialized
        end
      end
    end

    # calculate fractions
    fraction_chw_oat_reset_enabled = total_count_spm_chw > 0.0 ? fraction_chw_oat_reset_enabled_sum / total_count_spm_chw : 0.0
    fraction_cw_oat_reset_enabled = total_count_spm_cw > 0.0 ? fraction_cw_oat_reset_enabled_sum / total_count_spm_cw : 0.0

    [fraction_chw_oat_reset_enabled, fraction_cw_oat_reset_enabled]
  end

  # Whether a chilled water loop serves a data center: a chilled water coil on a CRAC/CRAH air loop, or a coil serving a
  # data center zone. comstock-typical serves data center zones with a 'Data Center CRAH' air loop on the building's
  # chilled water plant. That load does not fall with the outdoor temperature, so with the outdoor air reset (design + 10 F
  # at 60 F outdoors) the CRAH coil cannot hold its 55 F supply air.
  #
  # @param plant_loop [OpenStudio::Model::PlantLoop] chilled water loop
  # @return [Boolean] true if any chilled water coil on the loop serves a data center
  def self.plant_loop_serves_data_center?(plant_loop)
    plant_loop.demandComponents.any? do |component|
      next false unless component.to_CoilCoolingWater.is_initialized

      coil = component.to_CoilCoolingWater.get
      zones = []
      if coil.airLoopHVAC.is_initialized
        air_loop_hvac = coil.airLoopHVAC.get
        next true if air_loop_hvac.name.to_s.match?(/\b(CRAC|CRAH)\b/i)

        zones = air_loop_hvac.thermalZones
      elsif coil.containingZoneHVACComponent.is_initialized && coil.containingZoneHVACComponent.get.thermalZone.is_initialized
        zones = [coil.containingZoneHVACComponent.get.thermalZone.get]
      end
      OpenstudioStandards::HVAC.respond_to?(:thermal_zone_data_center?) &&
        zones.any? { |thermal_zone| OpenstudioStandards::HVAC.thermal_zone_data_center?(thermal_zone) }
    end
  end

  # The performance curves of a chiller as an HVAC creator spec states them, from a results.json file of the measure
  #
  # @param data_set [String] the folder of the file under resources
  # @return [Hash] the cap_ft, eir_ft and eir_fplr keys of a ChillerElectricEIR spec
  def chiller_curve_specs(data_set)
    results = JSON.parse(File.read("#{File.dirname(__FILE__)}/resources/#{data_set}/results.json"))['results']
    { cap_ft: 'cap-f-t', eir_ft: 'eir-f-t', eir_fplr: 'eir-f-plr' }.transform_values do |name|
      curve_spec(results.reverse.find { |entry| entry['out_var'] == name } || raise(ArgumentError, "#{data_set} has no curve '#{name}'"))
    end
  end

  # One curve of a results.json file as an HVAC creator spec states it
  #
  # @param data [Hash] the curve's entry in the file
  # @return [Hash] the curve
  def curve_spec(data)
    type, count = { 'quad' => ['Quadratic', 3], 'bi_quad' => ['Biquadratic', 6] }.fetch(data['type'])
    limits = { min_x: 'x_min', max_x: 'x_max', min_y: 'y_min', max_y: 'y_max', min_out: 'out_min', max_out: 'out_max' }
    limits = limits.slice(:min_x, :max_x, :min_out, :max_out) if type == 'Quadratic'
    { type: type, name: data['out_var'], coefficients: (1..count).map { |i| data["coeff#{i}"] } }.merge(limits.transform_values { |key| data[key] }.compact)
  end

  # What the measure gives a chiller: the data set of its curves, its full load COP and its reference conditions.
  #
  # @return [Hash, nil] nil after registering an error, for a chiller the measure cannot upgrade
  def chiller_upgrade(runner, chiller)
    # get chiller tonnage
    if chiller.referenceCapacity.is_initialized
      capacity_w = chiller.referenceCapacity.get
    elsif chiller.autosizedReferenceCapacity.is_initialized
      capacity_w = chiller.autosizedReferenceCapacity.get
    else
      runner.registerError("Chiller capacity not available for chiller '#{chiller.name}'.")
      return nil
    end
    # TODO: the units are the wrong way round, so every water-cooled chiller gets the curves of the 1500 ton one
    capacity_ton = OpenStudio.convert(capacity_w, 'ton', 'W').get

    case chiller.condenserType
    when 'AirCooled'
      # curve representing IPLV EER of 16.4; COP equivalent to full load EER of 10.8; reference conditions 44F and 95F
      { data_set: '150ton_screw_variablespd_acc', cop: 3.17, leaving_chw_temp_c: 6.67, entering_cw_temp_c: 35.0 }
    when 'WaterCooled'
      # curves representing IPLV EER of 24.8; COP equivalent to full load EER of 23.3; reference conditions 44F and 85F
      data_set = capacity_ton < 150 ? '100ton_centrifugal_variablespd_wcc' : '1500ton_centrifugal_variablespd_wcc'
      { data_set: data_set, cop: 6.83, leaving_chw_temp_c: 6.67, entering_cw_temp_c: 29.4 }
    else
      runner.registerError("#{chiller.condenserType} chiller not supported in this measure. exiting...")
      nil
    end
  end

  # The operations of an HVAC creator spec that upgrade the chillers: the curves and reference conditions of each, and
  # the COP of those whose own is lower. Capacity, flows, name and connections stay as they are.
  #
  # @return [Array<Hash>, nil] retrofit_info entries, or nil after registering an error
  def chiller_operations(runner, chillers, debug_verbose)
    upgrades = chillers.map { |chiller| [chiller, chiller_upgrade(runner, chiller) || (return nil)] }

    operations = upgrades.group_by(&:last).map do |upgrade, group|
      set = upgrade.slice(:leaving_chw_temp_c, :entering_cw_temp_c).merge(chiller_curve_specs(upgrade[:data_set]))
      if debug_verbose
        runner.registerInfo('### ------------------------------------------------------')
        runner.registerInfo("### chiller names = #{group.map { |chiller, _| chiller.name.to_s }}")
        runner.registerInfo("### chiller_condenser_type = #{group.first.first.condenserType}")
        runner.registerInfo("### performance data = #{upgrade[:data_set]}")
        runner.registerInfo("### settings = #{set}")
        runner.registerInfo('### ------------------------------------------------------')
      end
      change_operation(group.map(&:first), 'ChillerElectricEIR', set)
    end

    lower, higher = upgrades.partition { |chiller, upgrade| upgrade[:cop] > chiller.referenceCOP }
    higher.each do |chiller, upgrade|
      runner.registerInfo("Existing chiller COP (#{chiller.referenceCOP.round(2)}) already higher/better than COP from measure (#{upgrade[:cop].round(2)}). So, not replacing COP..")
    end
    operations + lower.group_by { |_, upgrade| upgrade[:cop] }.map { |cop, group| change_operation(group.map(&:first), 'ChillerElectricEIR', { cop: cop }) }
  end

  # The operations of an HVAC creator spec that upgrade the pumps: the minimum motor efficiency of the standard, and the
  # part load performance of 'VSD DP Reset' for variable speed pumps.
  # note code_sections [90.1-2019_6.5.4.2]
  #
  # @return [Array<Hash>, nil] retrofit_info entries, or nil after registering an error
  def pump_operations(runner, pumps, std)
    pumps.map do |pump|
      brake_hp = OpenstudioStandards::HVAC.pump_get_brake_horsepower(pump)
      set = { motor_efficiency: std.pump_standard_minimum_motor_efficiency_and_size(pump, brake_hp).first }
      next change_operation([pump], 'PumpConstantSpeed', set) unless pump.to_PumpVariableSpeed.is_initialized

      if ['Heating', 'Cooling'].include?(pump.plantLoop.get.sizingPlant.loopType)
        # without a rated power there is no brake horsepower to find the motor efficiency with
        unless pump.ratedPowerConsumption.is_initialized || pump.autosizedRatedPowerConsumption.is_initialized
          runner.registerError('could not find rated pump power consumption, cannot determine w per gpm correctly.')
          return nil
        end
        set[:vsd_control_type] = 'VSD DP Reset' # hard-code for EUSS/SDR measure
      end
      change_operation([pump], 'PumpVariableSpeed', set)
    end
  end

  # An operation of an HVAC creator spec that changes components where they are
  #
  # @param components [Array<OpenStudio::Model::ModelObject>] components of one type
  # @param type [String] the type
  # @param set [Hash] the settings to give them
  # @return [Hash] a retrofit_info entry
  def change_operation(components, type, set)
    { operation: 'change', select: { what: 'component', type: type, name: components.map { |component| component.name.to_s } }, set: { obj_type: type, **set } }
  end

  # The entry of an HVAC creator spec that resets the supply temperature of a chilled water loop with the outdoor air
  # temperature: the design temperature at 80 F outdoor air, and 10 F more at 60 F
  #
  # @return [Hash, nil] a plant_loop_info entry, or nil for a loop that is not reset
  def chilled_water_reset(runner, plant_loop)
    # chilled water loops only: hot water and service water loops keep their temperature, and a chilled water loop that
    # serves a data center keeps its design temperature
    return nil unless plant_loop.sizingPlant.loopType == 'Cooling'

    if UpgradeHvacChiller.plant_loop_serves_data_center?(plant_loop)
      runner.registerInfo("#{plant_loop.name} serves a data center CRAH, whose load does not fall with the outdoor temperature; its chilled water supply temperature is not reset.")
      return nil
    end
    return nil if plant_loop.supplyOutletNode.setpointManagers.any? { |spm| spm.to_SetpointManagerOutdoorAirReset.is_initialized }

    design_temp_f = OpenStudio.convert(plant_loop.sizingPlant.designLoopExitTemperature, 'C', 'F').get
    { name: plant_loop.name.to_s, existing: true,
      controls: [{ spm_type: 'OutdoorAirReset', name: "#{plant_loop.name} CHW Temp Reset",
                   setpoint_at_oat_low_f: design_temp_f + 10.0, oat_low_f: 60.0,
                   setpoint_at_oat_high_f: design_temp_f, oat_high_f: 80.0 }] }
  end

  # The design wet bulb temperature for cooling towers, from the design days
  #
  # @return [Float] the temperature in F
  def design_wet_bulb_f(runner, plant_loop)
    # Much of the thought in this section came from @jmarrec

    # Determine the design OATwb from the design days.
    # Per https://unmethours.com/question/16698/which-cooling-design-day-is-most-common-for-sizing-rooftop-units/
    # the WB=>MDB day is used to size cooling towers.
    summer_oat_wbs_f = []
    plant_loop.model.getDesignDays.sort.each do |dd|
      next unless dd.dayType == 'SummerDesignDay'
      next unless dd.name.get.to_s.include?('WB=>MDB')

      if dd.humidityConditionType == 'Wetbulb' && dd.wetBulbOrDewPointAtMaximumDryBulb.is_initialized
        summer_oat_wbs_f << OpenStudio.convert(dd.wetBulbOrDewPointAtMaximumDryBulb.get, 'C', 'F').get
      else
        runner.registerInfo("For #{dd.name}, humidity is specified as #{dd.humidityConditionType}; cannot determine Twb.")
      end
    end

    # Use the value from the design days or 78F, the CTI rating condition, if no design day information is available.
    if summer_oat_wbs_f.empty?
      design_oat_wb_f = 78.0
      runner.registerInfo("For #{plant_loop.name}, no design day OATwb conditions were found.  CTI rating condition of 78F OATwb will be used for sizing cooling towers.")
    else
      # Take worst case condition
      design_oat_wb_f = summer_oat_wbs_f.max
      runner.registerInfo("The maximum design wet bulb temperature from the Summer Design Day WB=>MDB is #{design_oat_wb_f} F")
    end

    # There is an EnergyPlus model limitation that the design_oat_wb_f < 80F for cooling towers
    ep_max_design_oat_wb_f = 80.0
    if design_oat_wb_f > ep_max_design_oat_wb_f
      runner.registerInfo("For #{plant_loop.name}, reduced design OATwb from #{design_oat_wb_f.round(1)} F to E+ model max input of #{ep_max_design_oat_wb_f} F.")
      design_oat_wb_f = ep_max_design_oat_wb_f
    end
    design_oat_wb_f
  end

  # The entries of an HVAC creator spec that give a condenser water loop the temperatures of Appendix G, for the loop,
  # its variable speed cooling towers and its setpoint
  #
  # hard-coding this because of https://github.com/NREL/openstudio-standards/issues/1915
  #
  # @return [Array(Hash, Hash), nil] a plant_loop_info and a retrofit_info entry, or nil for another kind of loop
  def condenser_water_reset(runner, plant_loop)
    return nil unless plant_loop.sizingPlant.loopType == 'Condenser'

    design_oat_wb_f = design_wet_bulb_f(runner, plant_loop)

    # G3.1.3.11 - CW supply temp shall be evaluated at 0.4% evaporative design OATwb
    # per the formulat approach_F = 25.72 - (0.24 * OATwb_F)
    # 55F <= OATwb <= 90F
    # Design range = 10F.
    range_r = 10.0
    limited_oat_wb_f = design_oat_wb_f.clamp(55.0, 90.0)
    if limited_oat_wb_f != design_oat_wb_f
      runner.registerInfo("For #{plant_loop.name}, a design OATwb of #{limited_oat_wb_f.round}F will be used for sizing the cooling towers because the actual design value is outside the limits in G3.1.3.11.")
    end
    approach_r = 25.72 - (0.24 * limited_oat_wb_f)
    leaving_cw_t_f = limited_oat_wb_f + approach_r
    runner.registerInfo("For #{plant_loop.name}, design OATwb = #{design_oat_wb_f.round(1)} F, approach = #{approach_r.round(1)} deltaF, range = #{range_r.round(1)} deltaF, leaving condenser water temperature = #{leaving_cw_t_f.round(1)} F.")

    # E+ has a minimum limit of 68F (20C) for the design wet bulb temperature of a cooling tower.
    tower_oat_wb_f = [design_oat_wb_f, 68.0].max
    if tower_oat_wb_f > design_oat_wb_f
      runner.registerInfo("For #{plant_loop.name}, a design OATwb of 68F will be used for sizing the cooling towers because the actual design value is below the limit EnergyPlus accepts for this input.")
    end

    # G3.1.3.11 - Tower shall be controlled to maintain a 70F LCnWT where weather permits,
    # floating up to leaving water at design conditions.
    float_down_to_f = 70.0
    # At low design OATwb, it is possible to calculate a maximum temperature below the minimum.
    # In this case, make the maximum and minimum the same.
    if leaving_cw_t_f < float_down_to_f
      runner.registerInfo("For #{plant_loop.name}, the maximum leaving temperature of #{leaving_cw_t_f.round(1)} F is below the minimum of #{float_down_to_f.round(1)} F.  The maximum will be set to the same value as the minimum.")
    end

    loop_entry = {
      name: plant_loop.name.to_s, existing: true,
      design_info: { supply_temp_f: leaving_cw_t_f, temp_delta_r: range_r },
      # Typical design of min temp is really around 40F
      # (that's what basin heaters, when used, are sized for usually)
      min_loop_temp_f: 34.0, max_loop_temp_f: 200.0,
      controls: [{ spm_type: 'FollowOutdoorAir', name: "#{plant_loop.name} Setpoint Manager Follow OATwb with #{approach_r.round(1)}F Approach",
                   ref_temp: 'OutdoorAirWetBulb', offset_temp_r: approach_r,
                   min_setpt_f: float_down_to_f, max_setpt_f: [leaving_cw_t_f, float_down_to_f].max }]
    }

    # Only the variable speed cooling tower in E+ allows you to set the design temperatures.
    # http://bigladdersoftware.com/epx/docs/8-4/input-output-reference/group-condenser-equipment.html#field-design-u-factor-times-area-value
    # For CoolingTowerSingleSpeed and CoolingTowerTwoSpeed, E+ sizes with 95F entering water, 95F OATdb, 78F OATwb and
    # the loop design delta-T specified above.
    tower_operation = {
      operation: 'change', optional: true,
      select: { what: 'component', type: 'CoolingTowerVariableSpeed', of: { what: 'plant_loop', name: plant_loop.name.to_s }, side: 'supply' },
      set: { obj_type: 'CoolingTowerVariableSpeed', design_wet_bulb_temp_f: tower_oat_wb_f, design_approach_temp_r: approach_r, design_range_temp_r: range_r }
    }
    [loop_entry, tower_operation]
  end

  # The HVAC creator spec of the upgrade: what the measure changes of the systems in the model. See
  # OpenstudioStandards::HVAC.apply_hvac, and docs/HVACCreator.md of comstock-typical, for what it can hold.
  #
  # @param model [OpenStudio::Model::Model] the model, which this only reads
  # @param pumps [Array<OpenStudio::Model::StraightComponent>] the pumps of the chilled water loops
  # @param options [Hash{Symbol => Boolean}] the measure's arguments
  # @return [Hash, nil] the spec, or nil after registering an error
  def upgrade_spec(model, runner, pumps, std, options)
    operations = chiller_operations(runner, model.getChillerElectricEIRs, options[:debug_verbose])
    return nil if operations.nil?

    if options[:upgrade_pump]
      upgraded_pumps = pump_operations(runner, pumps, std)
      return nil if upgraded_pumps.nil?

      operations += upgraded_pumps
    end

    loops = model.getPlantLoops
    chilled_water = options[:chw_oat_reset] ? loops.filter_map { |plant_loop| chilled_water_reset(runner, plant_loop) } : []
    condenser_water = options[:cw_oat_reset] ? loops.filter_map { |plant_loop| condenser_water_reset(runner, plant_loop) } : []
    { plant_loop_info: chilled_water + condenser_water.map(&:first), retrofit_info: operations + condenser_water.map(&:last) }
  end

  # define what happens when the measure is run
  def run(model, runner, user_arguments)
    super(model, runner, user_arguments) # Do **NOT** remove this line

    # use the built-in error checking
    return false unless runner.validateUserArguments(arguments(model), user_arguments)

    # read input arguments
    upgrade_pump = runner.getBoolArgumentValue('upgrade_pump', user_arguments)
    chw_oat_reset = runner.getBoolArgumentValue('chw_oat_reset', user_arguments)
    cw_oat_reset = runner.getBoolArgumentValue('cw_oat_reset', user_arguments)
    debug_verbose = runner.getBoolArgumentValue('debug_verbose', user_arguments)

    # build standard
    template = 'ComStock 90.1-2019'
    std = Standard.build(template)

    # ------------------------------------------------
    # get chiller specifications before upgrade
    # ------------------------------------------------
    applicable_chillers = model.getChillerElectricEIRs
    results_before = UpgradeHvacChiller.chiller_specifications(applicable_chillers)
    counts_chillers_acc_b = results_before[0]
    capacity_total_w_acc_b = results_before[1]
    cop_weighted_average_acc_b = results_before[2]
    counts_chillers_wcc_b = results_before[3]
    capacity_total_w_wcc_b = results_before[4]
    cop_weighted_average_wcc_b = results_before[5]
    curve_summary_b = results_before[6]
    if debug_verbose
      runner.registerInfo('### ------------------------------------------------------')
      runner.registerInfo('### chiller specs before upgrade')
      runner.registerInfo("### counts_chillers_acc = #{counts_chillers_acc_b}")
      runner.registerInfo("### capacity_total_w_acc= #{capacity_total_w_acc_b}")
      runner.registerInfo("### cop_weighted_average_acc = #{cop_weighted_average_acc_b}")
      runner.registerInfo("### counts_chillers_wcc = #{counts_chillers_wcc_b}")
      runner.registerInfo("### capacity_total_w_wcc = #{capacity_total_w_wcc_b}")
      runner.registerInfo("### cop_weighted_average_wcc = #{cop_weighted_average_wcc_b}")
      runner.registerInfo("### curve_summary = #{curve_summary_b}")
      runner.registerInfo('### ------------------------------------------------------')
    end

    # ------------------------------------------------
    # get pump specifications before upgrade
    # ------------------------------------------------
    applicable_pumps = []
    pumps_const_spd = model.getPumpConstantSpeeds
    pumps_var_spd = model.getPumpVariableSpeeds
    pump_specs_cst_spd_before = UpgradeHvacChiller.pump_specifications(applicable_pumps, pumps_const_spd, std)
    applicable_pumps = pump_specs_cst_spd_before[0]
    pump_rated_flow_total_c = pump_specs_cst_spd_before[1]
    pump_motor_eff_weighted_average_c = pump_specs_cst_spd_before[2]
    pump_motor_bhp_weighted_average_c = pump_specs_cst_spd_before[3]
    pump_specs_var_spd_before = UpgradeHvacChiller.pump_specifications(applicable_pumps, pumps_var_spd, std)
    applicable_pumps = pump_specs_var_spd_before[0]
    pump_rated_flow_total_v = pump_specs_var_spd_before[1]
    pump_motor_eff_weighted_average_v = pump_specs_var_spd_before[2]
    pump_motor_bhp_weighted_average_v = pump_specs_var_spd_before[3]
    pump_var_part_load_curve_coeff1_weighted_avg = pump_specs_var_spd_before[4]
    pump_var_part_load_curve_coeff2_weighted_avg = pump_specs_var_spd_before[5]
    pump_var_part_load_curve_coeff3_weighted_avg = pump_specs_var_spd_before[6]
    pump_var_part_load_curve_coeff4_weighted_avg = pump_specs_var_spd_before[7]
    if debug_verbose
      runner.registerInfo('### ------------------------------------------------------')
      runner.registerInfo('### pump (used for chillers) specs before upgrade')
      runner.registerInfo("### pump_rated_flow_total_c = #{pump_rated_flow_total_c.round(6)}")
      runner.registerInfo("### pump_motor_eff_weighted_average_c = #{pump_motor_eff_weighted_average_c.round(2)}")
      runner.registerInfo("### pump_motor_bhp_weighted_average_c = #{pump_motor_bhp_weighted_average_c.round(6)}")
      runner.registerInfo("### pump_rated_flow_total_v = #{pump_rated_flow_total_v.round(6)}")
      runner.registerInfo("### pump_motor_eff_weighted_average_v = #{pump_motor_eff_weighted_average_v.round(2)}")
      runner.registerInfo("### pump_motor_bhp_weighted_average_v = #{pump_motor_bhp_weighted_average_v.round(6)}")
      runner.registerInfo("### pump_var_part_load_curve_coeff1_weighted_avg = #{pump_var_part_load_curve_coeff1_weighted_avg}")
      runner.registerInfo("### pump_var_part_load_curve_coeff2_weighted_avg = #{pump_var_part_load_curve_coeff2_weighted_avg}")
      runner.registerInfo("### pump_var_part_load_curve_coeff3_weighted_avg = #{pump_var_part_load_curve_coeff3_weighted_avg}")
      runner.registerInfo("### pump_var_part_load_curve_coeff4_weighted_avg = #{pump_var_part_load_curve_coeff4_weighted_avg}")
      runner.registerInfo("### total count of applicable pumps = #{applicable_pumps.size}")
      applicable_pumps.each do |applicable_pump|
        runner.registerInfo("### applicable pump name = #{applicable_pump.name}")
      end
      runner.registerInfo('### ------------------------------------------------------')
    end

    # ------------------------------------------------
    # get control specifications before upgrade
    # ------------------------------------------------
    chw_oat_reset_enabled_before = UpgradeHvacChiller.control_specifications(model)
    if debug_verbose
      runner.registerInfo('### ------------------------------------------------------')
      runner.registerInfo('### control specs before upgrade')
      runner.registerInfo("### fraction of CHW OAT reset control = #{chw_oat_reset_enabled_before}")
      runner.registerInfo('### ------------------------------------------------------')
    end

    # ------------------------------------------------
    # applicability
    # ------------------------------------------------
    if counts_chillers_acc_b == 0 && counts_chillers_wcc_b == 0
      runner.registerAsNotApplicable('no chillers are found in the model.')
      return true
    end

    # ------------------------------------------------
    # report initial condition
    # ------------------------------------------------
    runner.registerInitialCondition("found #{counts_chillers_acc_b}/#{counts_chillers_wcc_b} air-cooled/water-cooled chillers with total capacity of #{capacity_total_w_acc_b.round(0)}/#{capacity_total_w_wcc_b.round(0)} W and capacity-weighted average COP of #{cop_weighted_average_acc_b.round(2)}/#{cop_weighted_average_wcc_b.round(2)}.")

    # ------------------------------------------------
    # upgrade chillers, pumps and controls
    # ------------------------------------------------
    begin
      spec = upgrade_spec(model, runner, applicable_pumps, std,
                          { upgrade_pump: upgrade_pump, chw_oat_reset: chw_oat_reset, cw_oat_reset: cw_oat_reset, debug_verbose: debug_verbose })
      return false if spec.nil?

      # strict, so that a part of the spec that would have no effect is an error too. No trial build in a copy of the model: a measure
      # that fails stops the workflow, so the model need not be kept as it was
      OpenstudioStandards::HVAC.apply_hvac(model, spec, strict: true, trial: false)
    rescue ArgumentError => e
      runner.registerError("Could not upgrade the chillers: #{e.message}")
      return false
    end

    # ------------------------------------------------
    # get chiller specifications after upgrade
    # ------------------------------------------------
    upgraded_chillers = model.getChillerElectricEIRs
    results_after = UpgradeHvacChiller.chiller_specifications(upgraded_chillers)
    counts_chillers_acc_a = results_after[0]
    capacity_total_w_acc_a = results_after[1]
    cop_weighted_average_acc_a = results_after[2]
    counts_chillers_wcc_a = results_after[3]
    capacity_total_w_wcc_a = results_after[4]
    cop_weighted_average_wcc_a = results_after[5]
    curve_summary_a = results_after[6]
    if debug_verbose
      runner.registerInfo('### ------------------------------------------------------')
      runner.registerInfo('### chiller specs after upgrade')
      runner.registerInfo("### counts_chillers_acc = #{counts_chillers_acc_a}")
      runner.registerInfo("### capacity_total_w_acc= #{capacity_total_w_acc_a}")
      runner.registerInfo("### cop_weighted_average_acc = #{cop_weighted_average_acc_a}")
      runner.registerInfo("### counts_chillers_wcc = #{counts_chillers_wcc_a}")
      runner.registerInfo("### capacity_total_w_wcc = #{capacity_total_w_wcc_a}")
      runner.registerInfo("### cop_weighted_average_wcc = #{cop_weighted_average_wcc_a}")
      runner.registerInfo("### curve_summary = #{curve_summary_a}")
      runner.registerInfo('### ------------------------------------------------------')
    end

    # ------------------------------------------------
    # get pump specifications after upgrade
    # ------------------------------------------------
    dummy = []
    pumps_const_spd = model.getPumpConstantSpeeds
    pumps_var_spd = model.getPumpVariableSpeeds
    _, pump_rated_flow_total_c, pump_motor_eff_weighted_average_c, pump_motor_bhp_weighted_average_c, = UpgradeHvacChiller.pump_specifications(
      dummy, pumps_const_spd, std
    )
    _, pump_rated_flow_total_v, pump_motor_eff_weighted_average_v, pump_motor_bhp_weighted_average_v, pump_var_part_load_curve_coeff1_weighted_avg, pump_var_part_load_curve_coeff2_weighted_avg, pump_var_part_load_curve_coeff3_weighted_avg, pump_var_part_load_curve_coeff4_weighted_avg = UpgradeHvacChiller.pump_specifications(
      dummy, pumps_var_spd, std
    )
    if debug_verbose
      runner.registerInfo('### ------------------------------------------------------')
      runner.registerInfo('### pump (used for chillers) specs after upgrade')
      runner.registerInfo("### pump_rated_flow_total_c = #{pump_rated_flow_total_c.round(6)}")
      runner.registerInfo("### pump_motor_eff_weighted_average_c = #{pump_motor_eff_weighted_average_c.round(2)}")
      runner.registerInfo("### pump_motor_bhp_weighted_average_c = #{pump_motor_bhp_weighted_average_c.round(6)}")
      runner.registerInfo("### pump_rated_flow_total_v = #{pump_rated_flow_total_v.round(6)}")
      runner.registerInfo("### pump_motor_eff_weighted_average_v = #{pump_motor_eff_weighted_average_v.round(2)}")
      runner.registerInfo("### pump_motor_bhp_weighted_average_v = #{pump_motor_bhp_weighted_average_v.round(6)}")
      runner.registerInfo("### pump_var_part_load_curve_coeff1_weighted_avg = #{pump_var_part_load_curve_coeff1_weighted_avg}")
      runner.registerInfo("### pump_var_part_load_curve_coeff2_weighted_avg = #{pump_var_part_load_curve_coeff2_weighted_avg}")
      runner.registerInfo("### pump_var_part_load_curve_coeff3_weighted_avg = #{pump_var_part_load_curve_coeff3_weighted_avg}")
      runner.registerInfo("### pump_var_part_load_curve_coeff4_weighted_avg = #{pump_var_part_load_curve_coeff4_weighted_avg}")
      runner.registerInfo("### total count of applicable pumps = #{applicable_pumps.size}")
      runner.registerInfo('### ------------------------------------------------------')
    end

    # ------------------------------------------------
    # get control specifications before upgrade
    # ------------------------------------------------
    chw_oat_reset_enabled_after = UpgradeHvacChiller.control_specifications(model)
    if debug_verbose
      runner.registerInfo('### ------------------------------------------------------')
      runner.registerInfo('### control specs after upgrade')
      runner.registerInfo("### fraction of CHW OAT reset control = #{chw_oat_reset_enabled_after}")
      runner.registerInfo('### ------------------------------------------------------')
    end

    # ------------------------------------------------
    # report final condition
    # ------------------------------------------------
    if counts_chillers_acc_b == 0
      msg_acc = 'No air-cooled chillers are upgraded in this building model.'
    else
      msg_acc = "Upgraded air-cooled chillers: count = #{counts_chillers_acc_b} -> #{counts_chillers_acc_a}\n\
Upgraded air-cooled chillers: total capacity = #{capacity_total_w_acc_b} W -> #{capacity_total_w_acc_a}\n\
Upgraded air-cooled chillers: full load COP = #{cop_weighted_average_acc_b} -> #{cop_weighted_average_acc_a}\n\
Upgraded air-cooled chillers: curves before upgrade = #{curve_summary_b}\n\
Upgraded air-cooled chillers: curves after upgrade = #{curve_summary_a}"
    end
    if counts_chillers_wcc_b == 0
      msg_wcc = 'No water-cooled chillers are upgraded in this building model.'
    else
      msg_wcc = "Upgraded water-cooled chillers: count = #{counts_chillers_wcc_b} -> #{counts_chillers_wcc_a}\n\
Upgraded water-cooled chillers: total capacity = #{capacity_total_w_wcc_b} W -> #{capacity_total_w_wcc_a}\n\
Upgraded water-cooled chillers: average weighted full load COP = #{cop_weighted_average_wcc_b} -> #{cop_weighted_average_wcc_a}\n\
Upgraded water-cooled chillers: curves before upgrade = #{curve_summary_b}\n\
Upgraded water-cooled chillers: curves after upgrade = #{curve_summary_a}"
    end
    msg_final_condition = "#{msg_acc}\n#{msg_wcc}"
    runner.registerFinalCondition(msg_final_condition)

    true
  end
end

# register the measure to be used by the application
UpgradeHvacChiller.new.registerWithApplication
