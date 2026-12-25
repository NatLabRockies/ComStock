# frozen_string_literal: true

# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.

# see the URL below for information on how to write OpenStudio measures
# http://nrel.github.io/OpenStudio-user-documentation/reference/measure_writing_guide/
require 'comstock-typical'
require 'json'

# start the measure
class UpgradeHvacRtuAdv < OpenStudio::Measure::ModelMeasure
  # ASHRAE 90.1-2016 Appendix G, System Type 11 (Single Zone VAV) fan part-load curve -
  # the reference case for packaged single-zone equipment, and the same coefficients
  # OpenstudioStandards::HVAC.fan_variable_volume_set_control_type installs for control
  # type 'Single Zone VAV'.
  #
  # This replaces a curve previously carried inline here as
  # [0.259905264, -1.569867715, 4.819732387, -3.904544154, 1.394774218], commented only
  # as "from Daikin Rebel E+ file" - one vendor's numbers of unknown provenance, taken from an
  # EnergyPlus file the manufacturer sent, with no record of how they were derived, in a file
  # not in this repository and so not checkable. The two curves differ materially: at 40%
  # flow the Daikin curve returns 0.189 against 0.091 here, a factor of 2.1. Standardising
  # on the citable source keeps this measure and upgrade_hvac_add_heat_pump_rtu, which
  # both install variable-speed RTU fans, on one representation.
  #
  # Note the direction: this LOWERS part-load fan power and so increases the fan savings
  # this measure reports.
  SINGLE_ZONE_VAV_FAN_POWER_COEFFICIENTS = [0.027827882, 0.026583195, -0.0870687,
                                            1.03091975, 0.0].freeze

  # rated airflow per capacity limits EnergyPlus applies to DX cooling coils, as in upgrade_hvac_add_heat_pump_rtu
  CFM_PER_TON_MIN_RATED = 300
  CFM_PER_TON_MAX_RATED = 450

  # capacity and airflow of the low, medium and high cooling stage as fractions of the high stage, before the unit's
  # minimum airflow and the cfm/ton limits are applied (see cooling_stage_flows_and_capacities)
  COOLING_STAGE_FRACTIONS = { 1 => 0.333, 2 => 0.666, 3 => 1.0 }.freeze
  RATED_COOLING_STAGE = 3

  # name of the part-load fraction curve the cooling coils share (see cooling_part_load_fraction_curve_spec)
  COOLING_PLF_CURVE_NAME = 'rtu_adv_cool_plf_fplr'

  # labels of the size classes (see get_capacity_category) and of the cooling stages (see get_stage_category) in the names of
  # the performance curves in the resources folder
  CURVE_SIZE_LABELS = ['0_11', '11_20', '20_9999'].freeze
  CURVE_STAGE_LABELS = { 'low_stage' => 'low', 'medium_stage' => 'med', 'high_stage' => 'high' }.freeze

  # type of an HVAC creator curve, and its number of coefficients, by the form of a performance curve record
  CURVE_FORMS = { 'Linear' => ['Linear', 2], 'Quadratic' => ['Quadratic', 3], 'Cubic' => ['Cubic', 4], 'BiQuadratic' => ['Biquadratic', 6], 'BiCubic' => ['Bicubic', 10] }.freeze

  # effectiveness at 100% air flow that the standards give an energy recovery wheel
  STANDARDS_WHEEL_EFFECTIVENESS = { sens_eff_heat: 0.7, lat_eff_heat: 0.6, sens_eff_cool: 0.75, lat_eff_cool: 0.6 }.freeze

  # human readable name
  def name
    return 'upgrade_hvac_rtu_adv'
  end

  # human readable description
  def description
    return 'replaces exisiting RTUs with top-of-the-line RTUs in the current (as of 7/30/2025)'\
           ' market. Improvements are from increased rated efficiencies, off-rated performances,'\
           ' and part-load performances.'
  end

  # human readable description of modeling approach
  def modeler_description
    return 'The high-efficiency RTU measure is applicable to ComStock models with either gas'\
           ' furnace RTUs (“PSZ-AC with gas coil”), electric resistance RTUs (“PSZ-AC with'\
           ' electric coil”), gas boilers (“PSZ-AC with gas boiler”), or district heating'\
           ' (“PSZ-AC with district hot water”). This analysis includes only products that'\
           ' meet or exceed current building energy'\
           ' codes while representing the highest-performing'\
           ' models available on the market today. If the building currently uses gas for space'\
           ' heating, the upgraded RTU will be equipped with a gas furnace. If the building uses'\
           ' electricity for space heating, the RTU will include electric resistance heating.'\
           ' Heat/Energy Recovery Ventilator (H/ERVs) can be included in this measure,'\
           ' and the implementation and modeling will follow'\
           ' the approach used in previous H/ERV work.'\
           ' Demand Control Ventilation (DCV) can be included in this measure,'\
           ' and the implementation and modeling will follow'\
           ' the approach used in previous DCV work.'
  end

  # define the arguments that the user will input
  def arguments(_model)
    args = OpenStudio::Measure::OSArgumentVector.new

    # add heat recovery option
    hr = OpenStudio::Measure::OSArgument.makeBoolArgument('hr', true)
    hr.setDisplayName('Add Energy Recovery?')
    hr.setDefaultValue(false)
    args << hr

    # add dcv option
    dcv = OpenStudio::Measure::OSArgument.makeBoolArgument('dcv', true)
    dcv.setDisplayName('Add Demand Control Ventilation?')
    dcv.setDefaultValue(false)
    args << dcv

    # enable/disable debugging outputs
    debug_verbose = OpenStudio::Measure::OSArgument.makeBoolArgument('debug_verbose', true)
    debug_verbose.setDisplayName('Enable Debugging Outputs?')
    debug_verbose.setDefaultValue(false)
    args << debug_verbose

    args
  end

  # define the outputs that the measure will create
  def outputs
    # outs = OpenStudio::Measure::OSOutputVector.new
    output_names = []

    result = OpenStudio::Measure::OSOutputVector.new
    output_names.each do |output|
      result << OpenStudio::Measure::OSOutput.makeDoubleOutput(output)
    end

    result
  end

  # Returns true if the air loop is residential (no outdoor air system), false otherwise.
  def air_loop_res?(air_loop_hvac)
    is_res_system = true
    air_loop_hvac.supplyComponents.each do |component|
      obj_type = component.iddObjectType.valueName.to_s
      case obj_type
      when 'OS_AirLoopHVAC_OutdoorAirSystem'
        is_res_system = false
      end
    end
    is_res_system
  end

  # Returns true if the air loop contains an evaporative cooler, false otherwise.
  def air_loop_evaporative_cooler?(air_loop_hvac)
    is_evap = false
    air_loop_hvac.supplyComponents.each do |component|
      obj_type = component.iddObjectType.valueName.to_s
      case obj_type
      when 'OS_EvaporativeCooler_Direct_ResearchSpecial',
          'OS_EvaporativeCooler_Indirect_ResearchSpecial',
          'OS_EvaporativeFluidCooler_SingleSpeed',
          'OS_EvaporativeFluidCooler_TwoSpeed'
        is_evap = true
      end
    end
    is_evap
  end

  # Returns true if the air loop contains a unitary system, false otherwise.
  def air_loop_hvac_unitary_system?(air_loop_hvac)
    is_unitary_system = false
    air_loop_hvac.supplyComponents.each do |component|
      obj_type = component.iddObjectType.valueName.to_s
      case obj_type
      when 'OS_AirLoopHVAC_UnitarySystem',
        'OS_AirLoopHVAC_UnitaryHeatPump_AirToAir',
        'OS_AirLoopHVAC_UnitaryHeatPump_AirToAir_MultiSpeed',
        'OS_AirLoopHVAC_UnitaryHeatCool_VAVChangeoverBypass'
        is_unitary_system = true
      end
    end
    is_unitary_system
  end

  # Returns combined performance curves from resources folder
  def combine_all_performance_curves
    combined_data = {
      'tables' => {
        'curves' => {
          'table' => []
        }
      }
    }

    Dir[File.join(File.dirname(__FILE__), 'resources', '*.json')].each do |file_path|
      json_data = JSON.parse(File.read(file_path))
      tables = json_data.dig('tables', 'curves', 'table')
      raise "Unexpected JSON structure in #{file_path}" unless tables.is_a?(Array)

      combined_data['tables']['curves']['table'].concat(tables)
    end
    combined_data
  end

  # names of the performance curves of a cooling stage
  # @param size_label [String] an entry of CURVE_SIZE_LABELS
  # @param stage_label [String] a value of CURVE_STAGE_LABELS
  # @return [Hash] curve names, by the key of an HVAC creator cooling stage
  def stage_curve_names(size_label, stage_label)
    # there are no energy input ratio data for the lower stages of the large units, so those of their high stage are assumed
    eir_stage_label = size_label == '20_9999' ? 'high' : stage_label
    { cap_ft: "lookup_rtu_adv_capacity_#{size_label}_#{stage_label}", cap_ff: "poly_rtu_adv_capacity_#{size_label}_#{stage_label}",
      eir_ft: "lookup_rtu_adv_eir_#{size_label}_#{eir_stage_label}", eir_ff: "poly_rtu_adv_eir_#{size_label}_#{eir_stage_label}",
      plf_fplr: COOLING_PLF_CURVE_NAME }
  end

  # the curves section of an HVAC creator spec: the performance curves of every size class, whichever the building's units are in
  # @return [Array<Hash>] curves, which coils of the spec refer to by name
  def curve_specs(performance_data, std)
    names = CURVE_STAGE_LABELS.values.reverse.product(CURVE_SIZE_LABELS).flat_map { |stage_label, size_label| stage_curve_names(size_label, stage_label).values }.uniq
    (names - [COOLING_PLF_CURVE_NAME]).map do |curve_name|
      data = std.model_find_object(performance_data['tables']['curves'], 'name' => curve_name)
      raise ArgumentError, "the resources folder has no curve '#{curve_name}'" if data.nil?

      data['form'] == 'MultiVariableLookupTable' ? table_spec(data) : curve_spec(data)
    end << cooling_part_load_fraction_curve_spec
  end

  # the spec of a curve given by its coefficients
  def curve_spec(data)
    type, num_coefficients = CURVE_FORMS.fetch(data['form'])
    {
      name: data['name'],
      type: type,
      coefficients: (1..num_coefficients).map { |i| data["coeff_#{i}"] || 0 },
      min_x: data['minimum_independent_variable_1'],
      max_x: data['maximum_independent_variable_1'],
      min_y: data['minimum_independent_variable_2'],
      max_y: data['maximum_independent_variable_2'],
      min_out: data['minimum_dependent_variable_output'],
      max_out: data['maximum_dependent_variable_output']
    }.compact
  end

  # the spec of a lookup table; each data point is a string of its independent variables and then its output
  def table_spec(data)
    num_ind_var = data['number_independent_variables'].to_i
    # data points are sorted in ascending order of the independent variables
    points = data.select { |key, _value| key.include?('data_point') }.values.map { |value| value.split(',').map(&:to_f) }.sort
    variables = (0...num_ind_var).map do |i|
      { values: points.map { |point| point[i] }.uniq,
        min: data["minimum_independent_variable_#{i + 1}"].to_f,
        max: data["maximum_independent_variable_#{i + 1}"].to_f,
        unit_type: data["input_unit_type_x#{i + 1}"] }
    end
    spec = { name: data['name'], type: 'TableLookup', independent_variables: variables, output_values: points.map { |point| point[num_ind_var] },
             output_unit_type: data['output_unit_type'] }
    spec[:normalization_divisor] = data['normalization_reference'].to_f unless data['normalization_reference'].to_f == 1.0
    spec
  end

  # Return capacity category based on rated capacity
  def self.get_capacity_category(runner, rated_capacity_w)
    if rated_capacity_w <= 0
      runner.registerError("Invalid rated capacity: #{rated_capacity_w}. Must be greater than 0.")
      return nil, nil
    end

    case rated_capacity_w
    when 0.00001..39_564.59445
      label_curve = '0_11'
      label_category = 'small_unit'
    when 39_564.59446..70_337.0568
      label_curve = '11_20'
      label_category = 'medium_unit'
    else # anything above 70,337.0568
      label_curve = '20_9999'
      label_category = 'large_unit'
    end

    return label_curve, label_category
  end

  # Return stage category based on stage number
  def self.get_stage_category(runner, stage_number)
    case stage_number
    when 3
      label_stage = 'high_stage'
    when 2
      label_stage = 'medium_stage'
    when 1
      label_stage = 'low_stage'
    else
      runner.registerError("Invalid stage number: #{stage_number}. Must be 1, 2, or 3.")
      return nil
    end
    return label_stage
  end

  # Return a cooling stage's gross rated sensible heat ratio (SHR) from its rated airflow per rated capacity.
  # This is EnergyPlus' relation for an autosized DX cooling coil, a regression of actual coils that gives 0.676 at
  # 300 cfm/ton and 0.798 at 450 cfm/ton. It sized the SHR of the coil this unit replaces, so a stage with the same
  # airflow per ton removes moisture as that coil did. At the airflows of the manufacturer data behind this measure it
  # also returns that data's SHRs: 0.72 at 350 cfm/ton (data: 0.73 at the high stage) and 0.80 at 450 cfm/ton (data:
  # 0.81 at the low stage, which moves more air per ton).
  # Fixed values of 0.626, 0.637 and 0.700 (high to low stage) were used before, lowered from the data so that the
  # coil outlet stayed below saturation at a low airflow per ton.
  def self.stage_rated_shr(airflow_m_3_per_s, capacity_w)
    m_3_per_s_per_w_per_cfm_per_ton = OpenStudio.convert(OpenStudio.convert(1.0, 'cfm', 'm^3/s').get, 'W', 'ton').get
    cfm_per_ton = airflow_m_3_per_s / capacity_w / m_3_per_s_per_w_per_cfm_per_ton
    cfm_per_ton = cfm_per_ton.clamp(CFM_PER_TON_MIN_RATED, CFM_PER_TON_MAX_RATED)
    0.431 + (6086.0 * cfm_per_ton * m_3_per_s_per_w_per_cfm_per_ton)
  end

  # Return reference COP ratio based on stage
  # ratio values averaged from rated conditions of manufacturer data
  def self.get_reference_cop_ratio(runner, stage_number)
    case stage_number
    when 3
      return 1.0
    when 2
      return 1.096739
    when 1
      return 1.130014
    else
      runner.registerError("Invalid stage number: #{stage_number}. Must be 1, 2, or 3.")
      return nil
    end
  end

  # Return rated cfm/ton value that best represents actual product
  def self.get_rated_cfm_per_ton(runner, rated_capacity_w)
    # Determine capacity category once to avoid repeated calls
    _, capacity_category = UpgradeHvacRtuAdv.get_capacity_category(runner, rated_capacity_w)

    # Assign reference CFM/ton based on capacity category
    rated_cfm_per_ton = case capacity_category
                        when 'small_unit'
                          (-3.0642e-03 * rated_capacity_w) + 457.77
                        when 'medium_unit'
                          (3.1376e-05 * rated_capacity_w) + 353.36
                        when 'large_unit'
                          (-2.1111e-04 * rated_capacity_w) + 368.08
                        else
                          runner.registerError("Invalid capacity category: #{
                            capacity_category
                          } for capacity value of #{rated_capacity_w} W.")
                          return nil
                        end

    # Cap the output between 324 and 400
    rated_cfm_per_ton.clamp(324, 400)
  end

  # Returns the rated cooling COP for advanced RTU given the rated capacity (W).
  def self.get_rated_cop_cooling_adv(runner, rated_capacity_w)
    intercept = nil
    coef_1 = nil
    min_cop = nil
    max_cop = nil
    _, label_category = UpgradeHvacRtuAdv.get_capacity_category(runner, rated_capacity_w)
    case label_category
    when 'small_unit'
      intercept = 4.26
      coef_1 = -0.0000027392
      min_cop = 4.15
      max_cop = 4.26
    when 'medium_unit'
      intercept = 4.24
      coef_1 = -0.0000057962
      min_cop = 3.83
      max_cop = 4.01
    when 'large_unit'
      intercept = 3.68
      coef_1 = -1.6479e-07
      min_cop = 3.62
      max_cop = 3.67
    else
      runner.registerError("Invalid capacity category: #{
        label_category
      } for capacity value of #{
          rated_capacity_w
        } W.")
      return nil
    end
    rated_cop_cooling = intercept + (coef_1 * rated_capacity_w)
    rated_cop_cooling.clamp(min_cop, max_cop)
  end

  # Converts CFM/ton to m^3/s per W.
  def cfm_per_ton_to_m_3_per_sec_watts(cfm_per_ton)
    OpenStudio.convert(OpenStudio.convert(cfm_per_ton, 'cfm', 'm^3/s').get, 'W', 'ton').get
  end

  # Adjusts the rated COP based on EnergyPlus-sized airflow and
  # a reference airflow derived from manufacturer-based CFM/ton.
  def adjust_rated_cop_from_ref_cfm_per_ton(runner, airflow_sized_m_3_per_s, rated_capacity_w,
                                            original_rated_cop, eir_modifier_curve_flow)
    reference_cfm_per_ton = UpgradeHvacRtuAdv.get_rated_cfm_per_ton(runner, rated_capacity_w)

    # Convert reference CFM/ton to m³/s
    airflow_reference_m_3_per_s = cfm_per_ton_to_m_3_per_sec_watts(reference_cfm_per_ton) *
                                  rated_capacity_w

    # Prevent divide-by-zero
    if airflow_reference_m_3_per_s <= 0
      runner.registerError("Reference airflow is zero or negative (#{
        airflow_reference_m_3_per_s
      }). Cannot compute flow fraction.")
      return nil
    end

    # Calculate flow fraction (actual/reference)
    flow_fraction = airflow_sized_m_3_per_s / airflow_reference_m_3_per_s

    # Evaluate the energy input ratio (EIR) modifier based on flow fraction
    modifier_eir = nil
    if eir_modifier_curve_flow.to_CurveBiquadratic.is_initialized
      modifier_eir = eir_modifier_curve_flow.evaluate(flow_fraction, 0)
    elsif eir_modifier_curve_flow.to_CurveCubic.is_initialized ||
          eir_modifier_curve_flow.to_CurveQuadratic.is_initialized
      modifier_eir = eir_modifier_curve_flow.evaluate(flow_fraction)
    else
      runner.registerError("Unsupported curve type for EIR modifier: #{
        eir_modifier_curve_flow.name
      }. Must be CurveBiquadratic, CurveQuadratic, or CurveCubic.")
      return nil
    end

    # Adjust rated COP (COP = 1 / EIR)
    adjusted_cop = original_rated_cop * (1.0 / modifier_eir)
    return adjusted_cop
  end

  # Converts m^3/s per W to CFM/ton.
  def m_3_per_sec_watts_to_cfm_per_ton(m_3_per_sec_watts)
    m_3_per_sec_watts / cfm_per_ton_to_m_3_per_sec_watts(1.0)
  end

  # Return the HVAC creator spec of the part-load fraction curve the cooling coils share: the cycling losses of a
  # compressor that cycles below its lowest stage. It is the curve upgrade_hvac_add_heat_pump_rtu uses (cool_plf_plr1
  # in its performance files), 0.75 + 0.25 x part-load ratio and not below 0.7, so both RTU upgrades are charged alike.
  # A fit of normalized power against part-load ratio was used before (Figure 11 of the measure documentation, from
  # catalog data between 33% and 100% of a unit's load: 0.098 + 0.911 x part-load ratio for the smaller units; the
  # eir_*_plr files in resources). EnergyPlus reads this curve as the part-load fraction, the efficiency while cycling
  # over the steady-state efficiency, applies it below the lowest stage, and holds it at 0.7 or above. The fit is below
  # 0.7 for part-load ratios under two thirds, so there the compressor drew 43% more electricity than in proportion to
  # its load; the heat pump RTU curve gives 14% more at half load and the coils of the units this one replaces 4% to
  # 9% more. Between 33% and 100% of the unit's load the stages and their COP ratios carry the part-load efficiency.
  def cooling_part_load_fraction_curve_spec
    { name: COOLING_PLF_CURVE_NAME, type: 'Quadratic', coefficients: [0.75, 0.25, 0.0], min_x: 0.0, max_x: 1.0, min_out: 0.7, max_out: 1.0 }
  end

  # Return the airflow (m3/s) and capacity (W) of each cooling stage, as two hashes keyed by stage number, following
  # upgrade_hvac_add_heat_pump_rtu.
  # Each stage starts at its COOLING_STAGE_FRACTIONS share of the high stage's capacity and airflow. A lower stage's
  # airflow is then raised to the unit's minimum airflow where it is below it, so the unit never moves less than its
  # minimum airflow, and with it the minimum outdoor air, while it cools. Before, the low stage ran at a third of the
  # design airflow whatever the minimum was.
  # That raises the stage's airflow per capacity, which is kept within the rated cfm/ton limits where possible. The
  # high stage keeps the capacity and airflow of the coil it replaces. A lower stage, in order of preference:
  #   - below the minimum cfm/ton: its airflow is raised to the minimum cfm/ton
  #   - above the maximum cfm/ton: its airflow is lowered to the maximum cfm/ton if the unit's minimum airflow allows;
  #     otherwise its capacity is raised, by up to 65% of the step to the next stage; otherwise the stage is removed.
  #     The medium stage is never removed, because a multispeed coil needs two stages: it takes the full capacity
  #     allowance and can stay above the maximum cfm/ton.
  # The unit's minimum airflow is at least its minimum outdoor air flow, so no stage airflow is below that either.
  # @return [Array<Hash>] stage airflows and stage capacities; a removed stage is in neither
  def cooling_stage_flows_and_capacities(rated_capacity_w, rated_airflow_m3_per_s, min_airflow_m3_per_s)
    flow_per_w_min = cfm_per_ton_to_m_3_per_sec_watts(CFM_PER_TON_MIN_RATED)
    flow_per_w_max = cfm_per_ton_to_m_3_per_sec_watts(CFM_PER_TON_MAX_RATED)
    stage_flows = {}
    stage_caps = {}
    COOLING_STAGE_FRACTIONS.sort.each do |stage, fraction|
      capacity = fraction * rated_capacity_w
      if stage == RATED_COOLING_STAGE
        stage_flows[stage] = rated_airflow_m3_per_s
        stage_caps[stage] = capacity
        next
      end

      # a lower stage never moves more air than the high stage, also where the minimum airflow is above that
      airflow = [fraction * rated_airflow_m3_per_s, min_airflow_m3_per_s].max
      airflow = rated_airflow_m3_per_s if airflow > rated_airflow_m3_per_s
      flow_per_w = airflow / capacity
      if flow_per_w.round(8) < flow_per_w_min.round(8)
        airflow = [flow_per_w_min * capacity, rated_airflow_m3_per_s].min
      elsif flow_per_w.round(8) > flow_per_w_max.round(8)
        airflow_at_limit = flow_per_w_max * capacity
        fraction_required = airflow / flow_per_w_max / rated_capacity_w
        fraction_allowed = fraction + ((COOLING_STAGE_FRACTIONS[stage + 1] - fraction) * 0.65)
        if airflow_at_limit >= min_airflow_m3_per_s
          airflow = airflow_at_limit
        elsif fraction_required <= fraction_allowed
          capacity = fraction_required * rated_capacity_w
        elsif stage == RATED_COOLING_STAGE - 1
          capacity = fraction_allowed * rated_capacity_w
        else
          next
        end
      end
      stage_flows[stage] = airflow
      stage_caps[stage] = capacity
    end
    [stage_flows, stage_caps]
  end

  # ---------------------------------------------------------
  # existing equipment
  # ---------------------------------------------------------

  # The fans, coils and unitary systems on the supply side of an air loop, which the new unit replaces.
  def replaced_components(air_loop_hvac)
    air_loop_hvac.supplyComponents.select { |component| ['Fan', 'Unitary', 'Coil'].any? { |word| component.iddObjectType.valueName.to_s.include?(word) } }
  end

  # The unitary system of an air loop.
  # @return [OpenStudio::Model::AirLoopHVACUnitarySystem, nil] nil if it has none, or a unitary system of another type
  def unitary_system_on(air_loop_hvac)
    units = air_loop_hvac.supplyComponents.map(&:to_AirLoopHVACUnitarySystem).select(&:is_initialized)
    units.empty? ? nil : units.last.get
  end

  # Read the parts and settings of a unitary system that its replacement takes over.
  # @return [Hash, nil] them, or nil after registering an error if one is missing or not supported
  def existing_unit_properties(runner, air_loop_hvac, unitary_sys)
    needed = { 'availability schedule' => unitary_sys.availabilitySchedule,
               'control zone' => unitary_sys.controllingZoneorThermostatLocation,
               'supply fan operating mode schedule' => unitary_sys.supplyAirFanOperatingModeSchedule,
               'supply fan' => unitary_sys.supplyFan,
               'supply airflow during cooling' => unitary_sys.supplyAirFlowRateDuringCoolingOperation,
               'supply airflow during heating' => unitary_sys.supplyAirFlowRateDuringHeatingOperation,
               'cooling coil' => unitary_sys.coolingCoil,
               'heating coil' => unitary_sys.heatingCoil }
    missing = needed.select { |_part, value| value.empty? }.keys
    unless missing.empty?
      runner.registerError("The unitary system of #{air_loop_hvac.name} has no #{missing.join(', no ')}, which this measure needs.")
      return nil
    end

    fan_schedule, fan_static_pressure = supply_fan_properties(runner, air_loop_hvac, unitary_sys.supplyFan.get)
    return nil if fan_schedule.nil?

    cooling_capacity_w, cooling_airflow_m3_per_s = original_cooling_coil_properties(runner, air_loop_hvac, unitary_sys.coolingCoil.get)
    return nil if cooling_capacity_w.nil? || cooling_airflow_m3_per_s.nil?

    heating_capacity_w, heating_fuel_type = original_heating_coil_properties(runner, air_loop_hvac, unitary_sys.heatingCoil.get)
    return nil if heating_capacity_w.nil?

    { name: unitary_sys.name.to_s,
      availability_schedule: unitary_sys.availabilitySchedule.get.name.to_s,
      control_zone: unitary_sys.controllingZoneorThermostatLocation.get.name.to_s,
      dehumidification_control_type: unitary_sys.dehumidificationControlType,
      fan_operating_mode_schedule: unitary_sys.supplyAirFanOperatingModeSchedule.get.name.to_s,
      fan_schedule: fan_schedule,
      fan_static_pressure: fan_static_pressure,
      airflow_during_cooling_m3_per_s: unitary_sys.supplyAirFlowRateDuringCoolingOperation.get,
      airflow_during_heating_m3_per_s: unitary_sys.supplyAirFlowRateDuringHeatingOperation.get,
      cooling_capacity_w: cooling_capacity_w,
      cooling_airflow_m3_per_s: cooling_airflow_m3_per_s,
      heating_coil: unitary_sys.heatingCoil.get,
      heating_capacity_w: heating_capacity_w,
      heating_fuel_type: heating_fuel_type }
  end

  # @return [Array, nil] name of the availability schedule, and pressure rise; nil after registering an error if not supported
  def supply_fan_properties(runner, air_loop_hvac, supply_fan)
    supply_fan = [supply_fan.to_FanConstantVolume, supply_fan.to_FanOnOff, supply_fan.to_FanVariableVolume].find(&:is_initialized)
    if supply_fan.nil?
      runner.registerError("Supply fan type for #{air_loop_hvac.name} not supported.")
      return nil
    end
    supply_fan = supply_fan.get

    schedule = supply_fan.availabilitySchedule
    unless schedule.to_ScheduleConstant.is_initialized || schedule.to_ScheduleRuleset.is_initialized
      runner.registerError("Supply fan availability schedule type for #{supply_fan.name} not supported.")
      return nil
    end

    [schedule.name.to_s, supply_fan.pressureRise]
  end

  # @return [Array] capacity (W) and rated airflow (m3/s), each nil after registering an error if it is not available
  def original_cooling_coil_properties(runner, air_loop_hvac, coil)
    if coil.to_CoilCoolingDXSingleSpeed.is_initialized
      coil = coil.to_CoilCoolingDXSingleSpeed.get
      # TODO: to_f of an OpenStudio optional number has single precision only, so these and the heating capacity differ from the
      # coil's from the eighth digit. get would return them as they are
      capacity_w = if coil.isRatedTotalCoolingCapacityAutosized
                     value_or_nil(coil.autosizedRatedTotalCoolingCapacity)
                   elsif coil.ratedTotalCoolingCapacity.is_initialized
                     coil.ratedTotalCoolingCapacity.to_f
                   end
      # TODO: an autosized airflow is not looked up in the results of a sizing run, unlike the capacity
      airflow_m3_per_s = coil.ratedAirFlowRate.is_initialized ? coil.ratedAirFlowRate.to_f : nil
    elsif coil.to_CoilCoolingDXTwoSpeed.is_initialized
      coil = coil.to_CoilCoolingDXTwoSpeed.get
      capacity_w = value_or_nil(coil.autosizedRatedHighSpeedTotalCoolingCapacity) || value_or_nil(coil.ratedHighSpeedTotalCoolingCapacity)
      airflow_m3_per_s = value_or_nil(coil.autosizedRatedHighSpeedAirFlowRate) || value_or_nil(coil.ratedHighSpeedAirFlowRate)
    else
      runner.registerError("Original cooling coil of #{air_loop_hvac.name} is of type #{coil.iddObjectType.valueDescription} which is not currently supported by this measure.")
      return [nil, nil]
    end

    { 'capacity' => capacity_w, 'airflow' => airflow_m3_per_s }.each do |quantity, value|
      next unless value.nil?

      runner.registerError("Original cooling coil #{quantity} for #{air_loop_hvac.name} not found. Either it was not directly specified, or sizing run data is not available.")
    end
    [capacity_w, airflow_m3_per_s]
  end

  # @return [Array] capacity (W), nil after registering an error if it is not available, and the fuel type of a coil that burns one
  def original_heating_coil_properties(runner, air_loop_hvac, coil)
    fuel_type = nil
    if coil.to_CoilHeatingElectric.is_initialized
      coil = coil.to_CoilHeatingElectric.get
      autosized, sizing_run_value, value = coil.isNominalCapacityAutosized, coil.autosizedNominalCapacity, coil.nominalCapacity
    elsif coil.to_CoilHeatingGas.is_initialized
      # CoilHeatingGas covers natural gas, propane and fuel oil - the fuel is a
      # field, not a separate class. Read as-is so it is by construction a valid
      # fuel string for this model's OpenStudio version.
      coil = coil.to_CoilHeatingGas.get
      fuel_type = coil.fuelType
      autosized, sizing_run_value, value = coil.isNominalCapacityAutosized, coil.autosizedNominalCapacity, coil.nominalCapacity
    elsif coil.to_CoilHeatingWater.is_initialized
      coil = coil.to_CoilHeatingWater.get
      autosized, sizing_run_value, value = coil.isRatedCapacityAutosized, coil.autosizedRatedCapacity, coil.ratedCapacity
    else
      runner.registerError("Heating coil for #{air_loop_hvac.name} is of an unsupported type. This measure currently supports CoilHeatingElectric, CoilHeatingGas and CoilHeatingWater object types.")
      return [nil, nil]
    end

    capacity_w = if autosized
                   value_or_nil(sizing_run_value)
                 elsif value.is_initialized
                   value.to_f
                 end
    if capacity_w.nil?
      runner.registerError("Original heating coil capacity for #{air_loop_hvac.name} not found. Either it was not directly specified, or sizing run data is not available.")
    end
    [capacity_w, fuel_type]
  end

  def value_or_nil(optional)
    optional.is_initialized ? optional.get : nil
  end

  # terminals that the new unit's no reheat VAV terminal can replace
  # @return [String, nil] name of the zone's terminal, or nil after registering an error if there is none of a supported type
  def replaced_terminal_name(runner, air_loop_hvac, thermal_zone)
    terminal = thermal_zone.airLoopHVACTerminal
    supported = terminal.is_initialized && [:to_AirTerminalSingleDuctConstantVolumeReheat, :to_AirTerminalSingleDuctConstantVolumeNoReheat,
                                            :to_AirTerminalSingleDuctVAVHeatAndCoolNoReheat, :to_AirTerminalSingleDuctVAVHeatAndCoolReheat,
                                            :to_AirTerminalSingleDuctVAVNoReheat, :to_AirTerminalSingleDuctVAVReheat].any? { |cast| terminal.get.public_send(cast).is_initialized }
    return terminal.get.name.to_s if supported

    runner.registerError("Terminal box type for air loop #{air_loop_hvac.name} not supported.")
    nil
  end

  # get the minimum outdoor air flow rate from the controller, hard-sized or autosized
  # @return [Double, nil] flow rate m3/s, or nil after registering an error if unavailable
  def min_outdoor_air_flow_m3_per_s(runner, controller_oa)
    flow = value_or_nil(controller_oa.minimumOutdoorAirFlowRate) || value_or_nil(controller_oa.autosizedMinimumOutdoorAirFlowRate)
    if flow.nil?
      runner.registerError("No outdoor air sizing information was found for #{controller_oa.name}, which is required for setting ERV wheel power consumption.")
    end
    flow
  end

  # get the design supply air flow rate of the air loop, hard-sized or autosized
  # @return [Double, nil] flow rate m3/s, or nil after registering an error if unavailable
  def design_supply_air_flow_m3_per_s(runner, air_loop_hvac)
    flow = value_or_nil(air_loop_hvac.designSupplyAirFlowRate) || value_or_nil(air_loop_hvac.autosizedDesignSupplyAirFlowRate)
    runner.registerError("No sizing data available for air loop #{air_loop_hvac.name} zone terminal box.") if flow.nil?
    flow
  end

  # ---------------------------------------------------------
  # HVAC creator specs
  # ---------------------------------------------------------

  # HVAC creator spec of the supply fan
  # @param design_airflow_m3_per_s [Double] design airflow of the air loop
  # @param min_airflow_ratio [Double] minimum airflow of the unit as a fraction of the design airflow
  # @param curve_model [OpenStudio::Model::Model] a model for the fan that the standards look up efficiencies for
  def supply_fan_spec(runner, air_loop_hvac, unit, design_airflow_m3_per_s, min_airflow_ratio, std, curve_model, debug_verbose)
    # Total fan efficiency is impeller x motor, and it has to be set explicitly.
    #
    # Impeller comes from openstudio-standards and the motor from the 90.1 table by
    # brake horsepower, so the motor tracks fan size. Brake horsepower is air power
    # divided by impeller efficiency, which is what that lookup expects. This matches
    # upgrade_hvac_add_heat_pump_rtu so the two RTU measures represent fans the same way.
    fan_for_lookup = OpenStudio::Model::FanVariableVolume.new(curve_model)
    fan_impeller_efficiency = std.fan_baseline_impeller_efficiency(fan_for_lookup)
    fan_brake_hp = (unit[:fan_static_pressure] * design_airflow_m3_per_s) / (fan_impeller_efficiency * 745.7)
    # Size the motor the way openstudio-standards sizes BASELINE fan motors, or the
    # upgraded fan can come out less efficient than the fan it replaces. The 90.1
    # motor table is indexed by nominal nameplate size, and brake horsepower is about
    # 90% of it (Thornton et al. 2011), so prototype_fan_apply_prototype_fan_efficiency
    # looks up at brake_hp * 1.1. Looking up at brake horsepower instead lands one
    # motor size low near a bin boundary: at 2 bhp that is motor 0.865 against the
    # baseline's 0.895, and at 5 bhp 0.895 against 0.917. The rounding nudge is copied
    # from that method so ties break the same way.
    fan_nominal_motor_hp = fan_brake_hp * 1.1
    if fan_nominal_motor_hp > 0.1
      fan_nominal_motor_hp = fan_nominal_motor_hp.round(2) + 0.0001
    elsif fan_nominal_motor_hp < 0.01
      fan_nominal_motor_hp = 0.01
    end
    fan_motor_efficiency, fan_nominal_hp = std.fan_standard_minimum_motor_efficiency_and_size(fan_for_lookup, fan_nominal_motor_hp)
    if debug_verbose
      runner.registerInfo("fan summary: #{air_loop_hvac.name} | impeller=#{fan_impeller_efficiency.round(3)} | "                             "bhp=#{fan_brake_hp.round(2)} | nominal_hp=#{fan_nominal_hp} | "                             "motor_eff=#{fan_motor_efficiency.round(3)} | "                             "total_eff=#{(fan_impeller_efficiency * fan_motor_efficiency).round(4)}")
    end

    {
      obj_type: 'FanVariableVolume',
      name: "#{air_loop_hvac.name} VFD Fan",
      schedule_name: unit[:fan_schedule],
      pressure_rise_pa: unit[:fan_static_pressure], # from the original fan
      motor_eff: fan_motor_efficiency,
      fan_total_eff: fan_impeller_efficiency * fan_motor_efficiency,
      # 90.1-2016 Appendix G Single Zone VAV; see the constant for provenance.
      fan_power_coefficients: SINGLE_ZONE_VAV_FAN_POWER_COEFFICIENTS,
      # the fan power minimum is the unit's minimum airflow
      # TODO: a unit with more outdoor air than its design airflow should have a minimum of 1. OpenStudio refuses a fraction above 1, so
      # such a fan has always been left with the 0 of a new one
      fan_power_min_flow_frac: min_airflow_ratio <= 1.0 ? min_airflow_ratio : 0.0
    }
  end

  # HVAC creator spec of the cooling coil: up to three stages (low, medium, high) of a variable-capacity compressor, as a
  # multispeed DX coil object. The variable-speed coil object with three speeds was used before; EnergyPlus stages
  # both the same way in a unitary system (it blends neighboring stages and cycles at the lowest), but the unit's
  # no-load airflow can only be set through its UnitarySystemPerformance:Multispeed object, and OpenStudio 3.10
  # writes that object with one cooling speed for a variable-speed coil once the model assigns it, which stops
  # EnergyPlus.
  # One thing EnergyPlus 25.1 does differently with the same inputs: the multispeed coil runs its crankcase heater
  # whenever the compressor is off below the temperature limit (the variable-speed coil only counted it in
  # timesteps with the compressor on).
  # @param min_airflow_ratio [Double] minimum airflow of the unit as a fraction of the design airflow
  # @param min_airflow_m3_per_s [Double] minimum airflow of the unit
  # @param curve_model [OpenStudio::Model::Model] a model with the performance curves, to evaluate them
  def cooling_coil_spec(runner, air_loop_hvac, unit, min_airflow_ratio, min_airflow_m3_per_s, curve_model, debug_verbose)
    capacity_w = unit[:cooling_capacity_w]
    airflow_m3_per_s = unit[:cooling_airflow_m3_per_s]
    size_label, = UpgradeHvacRtuAdv.get_capacity_category(runner, capacity_w)
    return nil if size_label.nil?

    # airflow and capacity of each stage: no stage moves less air than the unit's minimum airflow, and the lower
    # stages are kept within the rated cfm/ton limits where that allows (see the method)
    stage_flows_cooling, stage_caps_cooling = cooling_stage_flows_and_capacities(capacity_w, airflow_m3_per_s, min_airflow_m3_per_s)
    removed_stages = COOLING_STAGE_FRACTIONS.keys - stage_caps_cooling.keys
    unless removed_stages.empty?
      runner.registerWarning("#{air_loop_hvac.name}: cooling stage #{removed_stages.join(', ')} removed, above #{CFM_PER_TON_MAX_RATED} cfm/ton at the unit's minimum airflow (#{min_airflow_ratio.round(3)} of the design airflow).")
    end
    stages_out_of_range = stage_caps_cooling.sort.filter_map do |stage, stage_capacity_w|
      cfm_per_ton = m_3_per_sec_watts_to_cfm_per_ton(stage_flows_cooling[stage] / stage_capacity_w).round(0)
      "stage #{stage} at #{cfm_per_ton.to_i} cfm/ton" if cfm_per_ton < CFM_PER_TON_MIN_RATED || cfm_per_ton > CFM_PER_TON_MAX_RATED
    end
    unless stages_out_of_range.empty?
      runner.registerWarning("#{air_loop_hvac.name}: cooling #{stages_out_of_range.join(', ')} left outside the #{CFM_PER_TON_MIN_RATED} to #{CFM_PER_TON_MAX_RATED} cfm/ton limits (minimum airflow #{min_airflow_ratio.round(3)} of the design airflow).")
    end

    # estimate rated COP
    high_stage_eir_ff = curve_model.getCurveByName(stage_curve_names(size_label, 'high')[:eir_ff]).get
    rated_cop = adjust_rated_cop_from_ref_cfm_per_ton(runner, airflow_m3_per_s, capacity_w, UpgradeHvacRtuAdv.get_rated_cop_cooling_adv(runner, capacity_w), high_stage_eir_ff)
    return nil if rated_cop.nil?

    # the stages that are kept; a stage keeps its own curves and COP ratio whatever its position
    stages = stage_caps_cooling.sort.map do |stage, stage_capacity_w|
      stage_airflow_m3_per_s = stage_flows_cooling[stage]
      if debug_verbose
        runner.registerInfo("--- stage #{stage} | reference_capacity_w = #{stage_capacity_w}")
        runner.registerInfo("--- stage #{stage} | reference_airflow_m_3_per_s = #{stage_airflow_m3_per_s}")
      end

      # no latent degradation inputs (moisture that evaporates from the coil while the compressor is off and the fan
      # runs): the stage data's defaults of 0 leave that model off, as it is for the coils of the units this one
      # replaces and for the coils of upgrade_hvac_add_heat_pump_rtu. Modeled for this unit alone, it lowered the
      # compressor's electricity by up to 5% in test buildings against units that are not charged the same effect,
      # and left the zones more humid than the baseline's.
      # To model it, set all four: nominal time for condensate removal to begin (1000 s), ratio of initial moisture
      # evaporation rate and steady state latent capacity (1.5), maximum cycling rate (2.5 per hour; the stage
      # data's default of 0 turns the model off whatever the other three are) and latent capacity time constant (45 s).
      { capacity_w: stage_capacity_w,
        flow_m3s: stage_airflow_m3_per_s,
        shr: UpgradeHvacRtuAdv.stage_rated_shr(stage_airflow_m3_per_s, stage_capacity_w),
        cop: rated_cop * UpgradeHvacRtuAdv.get_reference_cop_ratio(runner, stage),
        evap_fan_power_2017_w_per_m3s: 773.3,
        evap_cond_effectiveness: 0.9,
        curves: stage_curve_names(size_label, CURVE_STAGE_LABELS.fetch(UpgradeHvacRtuAdv.get_stage_category(runner, stage))) }
    end

    { obj_type: 'CoilCoolingDXMultiSpeed',
      name: "#{air_loop_hvac.name} Adv RTU Cooling Coil",
      schedule_name: 'AlwaysOn',
      condenser_type: 'AirCooled',
      fuel_type: 'Electricity',
      min_oadb_temp_c: -25,
      # the stages represent a variable-speed compressor: above the lowest stage it modulates between two stages and
      # does not cycle, so cycling losses (the part-load fraction curve) apply only below the lowest stage
      apply_plf_to_speeds_above_1: false,
      apply_latent_degradation_above_1: false,
      # methods from "TECHNICAL SUPPORT DOCUMENT: ENERGY EFFICIENCY PROGRAM FOR CONSUMER PRODUCTS
      # AND COMMERCIAL AND INDUSTRIAL EQUIPMENT AIR-COOLED COMMERCIAL UNITARY AIR CONDITIONERS
      # AND COMMERCIAL UNITARY HEAT PUMPS"
      crankcase: { heater_w: 60 * ((capacity_w * 0.0002843451 / 10)**0.67), max_oat_c: 4.4 },
      stages: stages }
  end

  # HVAC creator spec of the backup heating coil, which meets the full heating load
  # @param prim_ht_fuel_type [String] 'gas' if an air loop of the building burns a fuel, otherwise 'electric'
  def backup_heating_coil_spec(runner, air_loop_hvac, unit, prim_ht_fuel_type)
    # supplemental: the unit's heating coil is the one it keeps
    backup = { capacity_w: unit[:heating_capacity_w], role: 'supplemental' }
    # TODO: this goes by the building and not by the air loop, so where another air loop has a gas coil, a unit with electric or hot water
    # heating gets a gas backup, which burns natural gas whatever the fuel of the building is
    if prim_ht_fuel_type == 'electric'
      return backup.merge(obj_type: 'CoilHeatingElectric', name: "#{air_loop_hvac.name} electric resistance backup coil")
    end

    # Match the air loop's original combustion fuel rather than defaulting to natural gas. prim_ht_fuel_type only
    # distinguishes 'electric' from 'gas', and a fuel oil or propane building is not to be switched to gas.
    fuel_type = unit[:heating_fuel_type]
    if fuel_type.to_s.empty?
      fuel_type = 'NaturalGas'
      runner.registerWarning("Could not determine the original combustion fuel for #{air_loop_hvac.name}; backup coil defaults to #{fuel_type}.")
    end
    backup.merge(obj_type: 'CoilHeatingGas', name: "#{air_loop_hvac.name} #{fuel_type} backup coil", fuel_type: fuel_type, eff_percent: 80.0)
  end

  # HVAC creator spec that replaces the unit and the terminal of a single zone air loop with a high-efficiency RTU
  # @param prim_ht_fuel_type [String] 'gas' if an air loop of the building burns a fuel, otherwise 'electric'
  # @param curve_model [OpenStudio::Model::Model] a model with the performance curves, to evaluate them
  # @return [Hash, nil] the spec, or nil after registering an error if the air loop is not supported
  def high_efficiency_rtu_spec(runner, air_loop_hvac, prim_ht_fuel_type, std, curve_model, debug_verbose)
    thermal_zone = air_loop_hvac.thermalZones[0]
    unit = existing_unit_properties(runner, air_loop_hvac, unitary_system_on(air_loop_hvac))
    return nil if unit.nil?

    if debug_verbose
      runner.registerInfo("--- found unitary system object: #{air_loop_hvac.name}")
      runner.registerInfo("--- found existing heating coil in unitary system object: #{unit[:heating_coil].name}")
      runner.registerInfo('--- deleting applicable equipment from the air loop')
    end

    controller_oa = air_loop_hvac.airLoopHVACOutdoorAirSystem.get.getControllerOutdoorAir
    oa_flow_m3_per_s = min_outdoor_air_flow_m3_per_s(runner, controller_oa)
    old_terminal = replaced_terminal_name(runner, air_loop_hvac, thermal_zone)
    design_airflow_m3_per_s = design_supply_air_flow_m3_per_s(runner, air_loop_hvac)
    return nil if oa_flow_m3_per_s.nil? || old_terminal.nil? || design_airflow_m3_per_s.nil?

    # minimum airflow of the unit: 0.40 of the design airflow, or higher as needed to maintain outdoor air requirements
    min_airflow_ratio = [oa_flow_m3_per_s / design_airflow_m3_per_s, 0.40].max
    min_airflow_m3_per_s = min_airflow_ratio * design_airflow_m3_per_s

    supply_fan = supply_fan_spec(runner, air_loop_hvac, unit, design_airflow_m3_per_s, min_airflow_ratio, std, curve_model, debug_verbose)
    runner.registerInfo('--- adding new cooling coil') if debug_verbose
    cooling_coil = cooling_coil_spec(runner, air_loop_hvac, unit, min_airflow_ratio, min_airflow_m3_per_s, curve_model, debug_verbose)
    return nil if cooling_coil.nil?

    runner.registerInfo('--- adding new backup heating coil') if debug_verbose
    backup_coil = backup_heating_coil_spec(runner, air_loop_hvac, unit, prim_ht_fuel_type)
    if debug_verbose
      runner.registerInfo('--- adding existing main water heating coil back to the hot water loop') if unit[:heating_coil].to_CoilHeatingWater.is_initialized
      runner.registerInfo('--- adding new unitary system')
      runner.registerInfo("--- and re-applying existing heating coil to the new unitary system: #{unit[:heating_coil].name}")
    end

    new_unit = {
      obj_type: 'AirLoopHVACUnitarySystem',
      name: "#{thermal_zone.name} RTU SZ-VAV high-efficiency",
      # the heating coil is the one of the unit it replaces
      components: [supply_fan, cooling_coil, backup_coil],
      schedule_name: unit[:availability_schedule],
      control_type: 'Load',
      control_zone_name: unit[:control_zone],
      dehum_ctrl_type: unit[:dehumidification_control_type],
      fan_operation: { placement: 'DrawThrough', op_mode_sch_name: unit[:fan_operating_mode_schedule] },
      max_supply_air_temp_c: 50,
      dx_heating_sizing_ratio: 1,
      operating_airflows: { cooling_m3s: unit[:airflow_during_cooling_m3_per_s], heating_m3s: unit[:airflow_during_heating_m3_per_s], no_load_m3s: min_airflow_m3_per_s },
      # EnergyPlus ignores the no-load airflow above in a unit with a multispeed coil: it takes the cooling airflow times the no-load
      # ratio of the unit's UnitarySystemPerformance:Multispeed object. OpenStudio generates the object at translation when there is
      # none, with the ratio blank (EnergyPlus default 1), so the units ran at full design airflow whenever the fan ran with no load.
      # The ratios follow from the airflows of the unit and its stages, and are 1.0 for the single-speed heating coil.
      multispeed_performance: { single_mode_operation: false }
    }
    # a no reheat VAV terminal box replaces the terminal box
    # the new terminal's maximum flow is the loop design flow, as the terminal it replaces had, and its minimum flow is
    # the unit's minimum airflow, so the terminal minimum equals the unit's no-load airflow.
    # Left to autosize, EnergyPlus sizes the maximum from the zone design loads, which can come out below the unit's
    # airflow. Left at its default of 0, the minimum lets the terminal ask for no air when its zone has no load. In
    # models with no zone exhaust fan EnergyPlus then passes zero flow to the outdoor air controller, which closes the
    # outdoor air while the unit's fan keeps running at its no-load airflow.
    new_terminal = {
      air_terminal_type: 'AirTerminalSingleDuctVAVHeatAndCoolNoReheat',
      name: "#{thermal_zone.name} VAV Terminal",
      max_airflow_m3s: design_airflow_m3_per_s,
      vav: { min_flow_frac: [min_airflow_ratio, 1.0].min }
    }

    system = { existing: true, name: air_loop_hvac.name.to_s, design_info: { central_clg_capacity_ctrl_method: 'VAV' } }
    # a limit on the outdoor air fraction would hold the unit below its minimum outdoor air
    system[:oa_control] = { economizer: { reset_max_oa_frac_sch: true } } if controller_oa.maximumFractionofOutdoorAirSchedule.is_initialized

    air_loop = { what: 'air_loop', name: air_loop_hvac.name.to_s }
    operations = [
      { operation: 'replace', select: { what: 'component', name: unit[:name], of: air_loop }, keep: ['heating_coil'], with: new_unit },
      { operation: 'replace', select: { what: 'component', name: old_terminal, role: 'air_terminal', of: air_loop }, with: new_terminal }
    ]
    # fans and coils beside the unit are not replaced one by one
    others = replaced_components(air_loop_hvac).map { |component| component.name.to_s } - [unit[:name]]
    operations.unshift({ operation: 'remove', select: { what: 'component', name: others, of: air_loop } }) unless others.empty?
    { air_system_info: [system], retrofit_info: operations }
  end

  # HVAC creator spec that gives air loops an energy recovery wheel in their outdoor air, in place of what they have
  # Real energy recovery units stop the wheel and open bypass dampers when recovery would not help (90.1 section 6.5.6.1),
  # which removes the wheel's added fan pressure; EnergyPlus charges Nominal Electric Power whenever the HX is available.
  # An EMS program keeps the HX available only when it would warm or cool the outdoor air toward its outlet setpoint.
  # @param air_loops [Array<OpenStudio::Model::AirLoopHVAC>] the air loops
  # @param climate_zone [String] ASHRAE climate zone
  # @param doas_type [String] 'ERV' for sensible and latent recovery, 'HRV' for sensible recovery alone
  # @param deadband_c [Double] temperature margin before the wheel runs, deg C
  # @return [Hash] the spec
  def energy_recovery_spec(model, air_loops, climate_zone, doas_type, std, deadband_c = 0.5)
    spec = { schedules: [], air_system_info: [], retrofit_info: [], ems_info: [] }
    first_tag = model.getEnergyManagementSystemPrograms.size + 1
    air_loops.each_with_index do |air_loop_hvac, i|
      air_loop_name = air_loop_hvac.name.to_s
      hx_name = "#{air_loop_name} #{std.air_loop_hvac_energy_recovery_ventilator_type(air_loop_hvac, climate_zone)}"
      bypass_schedule_name = "#{hx_name} Bypass Control"
      spec[:schedules] << { name: bypass_schedule_name, value: 1.0, constant_object: true }

      # a system sized on all outdoor air bypasses the wheel only while economizing
      sizing_system = air_loop_hvac.sizingSystem
      bypass_type = sizing_system.allOutdoorAirinCooling && sizing_system.allOutdoorAirinHeating ? 'BypassWhenWithinEconomizerLimits' : 'BypassWhenOAFlowGreaterThanMinimum'
      spec[:air_system_info] << { existing: true, name: air_loop_name, oa_control: { economizer: { heat_recovery_bypass_ctrl_type: bypass_type } } }

      # existing energy recovery is replaced, also a wheel without ERV in its name: a second wheel would go in series with it
      old_components = air_loop_hvac.oaComponents.reject { |component| component.to_Node.is_initialized }.select do |component|
        component.name.to_s.include?('ERV') || component.to_HeatExchangerAirToAirSensibleAndLatent.is_initialized
      end
      old_components = old_components.map { |component| component.name.to_s }.uniq
      unless old_components.empty?
        spec[:retrofit_info] << { operation: 'remove', select: { what: 'component', name: old_components, of: { what: 'air_loop', name: air_loop_name } } }
      end

      # design outdoor air flow rate, used to size the wheel and to estimate wheel "fan" power
      # design OA via the standards helper: it honours the Maximum method (Title 24 zones) and divides air changes
      # per hour by 3600; the old hand sum always added per-area and per-person and divided air changes by 60
      oa_flow_m3_per_s = air_loop_hvac.thermalZones.sum { |z| OpenstudioStandards::ThermalZone.thermal_zone_get_outdoor_airflow_rate(z) * z.multiplier }
      hx = heat_exchanger_spec(hx_name, doas_type, oa_flow_m3_per_s).merge(schedule_name: bypass_schedule_name)
      # setpoint manager OA pretreat, on the outlet of the wheel, to control it
      spm = { spm_type: 'OAPretreat', min_setpt_c: -99.0, max_setpt_c: 99.0, min_setpt_hr_kgpkg: 0.00001, max_setpt_hr_kgpkg: 1.0 }
      spec[:retrofit_info] << { operation: 'add_to', select: { what: 'air_loop', name: air_loop_name }, oa_components: [hx, spm] }

      spec[:ems_info] << bypass_control_spec("erv_bypass_#{first_tag + i}", air_loop_name, hx_name, bypass_schedule_name, deadband_c)
    end
    spec
  end

  # HVAC creator spec of an energy recovery wheel, as in upgrade_hvac_exhaust_air_energy_or_heat_recovery
  def heat_exchanger_spec(name, doas_type, oa_flow_m3_per_s, default_fan_efficiency = 0.55)
    # rated effectiveness at 100% and 75% of the nominal air flow
    rated =
      case doas_type
      when 'ERV'
        { sens_eff_heat_100: 0.75, sens_eff_heat_75: 0.78, lat_eff_heat_100: 0.61, lat_eff_heat_75: 0.68,
          sens_eff_cool_100: 0.75, sens_eff_cool_75: 0.78, lat_eff_cool_100: 0.55, lat_eff_cool_75: 0.60 }
      when 'HRV'
        { sens_eff_heat_100: 0.84, sens_eff_heat_75: 0.86, lat_eff_heat_100: 0.0, lat_eff_heat_75: 0.0,
          sens_eff_cool_100: 0.83, sens_eff_cool_75: 0.84, lat_eff_cool_100: 0.0, lat_eff_cool_75: 0.0 }
      end

    # assumes 90% of airflow returned to the unit
    effectiveness = rated.transform_values { |value| value * 0.9 }
    # scale the values at 75% air flow so that the wheel performs as this measure has always had it: the values used to be set
    # on a wheel with the curves of the standards, which stayed divided by the standards' effectiveness at 100% air flow
    # TODO: the wheel should have the rated values at 75% air flow. EnergyPlus divides the air flow of a wheel by the part load ratio
    # of a cycling fan, so it also sees many times the nominal air flow, where the sensible effectiveness of the HRV for heating falls
    # to zero, which stops the wheel, and the effectiveness of the ERV for cooling rises above 1. eff_max_flow_frac: 1.0 prevents both
    STANDARDS_WHEEL_EFFECTIVENESS.each { |type, default| effectiveness[:"#{type}_75"] *= effectiveness[:"#{type}_100"] / default }

    spec = {
      obj_type: 'HeatExchangerAirToAirSensibleAndLatent',
      name: name,
      hx_type: 'Rotary', # rotary is used for fan power modulation when bypass is active. Only affects supply temp control with bypass.
      sa_temp_ctrl: true,
      economizer_lockout: true,
      frost_control_type: 'MinimumExhaustTemperature',
      threshold_temp_c: 1.66667, # 35F, from E+ recommendation
      initial_defrost_time_fraction: 0.167,
      defrost_time_increase_rate: 1.44,
      # power that accounts for the added static pressure of the wheel; fan efficiency ranges from 40-60%
      # (Energy Modeling Guide for Very High Efficiency DOAS Final Report)
      nom_elec_power_w: (oa_flow_m3_per_s * 174.188 / default_fan_efficiency) + ((oa_flow_m3_per_s * 0.9 * 124.42) / default_fan_efficiency),
      **effectiveness
    }
    # size the wheel to the outdoor air it handles; autosizing used the supply air flow, about 4x larger
    spec[:nom_flow_m3s] = oa_flow_m3_per_s if oa_flow_m3_per_s > 0
    spec
  end

  # HVAC creator spec of the EMS program that stops the wheel of an air loop
  def bypass_control_spec(tag, air_loop_name, hx_name, schedule_name, deadband_c)
    {
      sensors: [
        { name: "#{tag}_toa", variable: 'System Node Temperature', key_node: { air_loop_name: air_loop_name, node: 'outdoor_air' } },
        { name: "#{tag}_tra", variable: 'System Node Temperature', key_node: { air_loop_name: air_loop_name, node: 'return_air' } },
        { name: "#{tag}_tsp", variable: 'System Node Setpoint Temperature', key_node: { component_name: hx_name } }
      ],
      actuators: [{ name: "#{tag}_avail", component_name: schedule_name, component_type: 'Schedule:Constant', control_type: 'Schedule Value' }],
      # heating: outdoor air below both the return air and the HX outlet setpoint; cooling: above both
      programs: [{ name: "#{tag}_program", body: <<~ERL }],
        IF (#{tag}_toa < (#{tag}_tra - #{deadband_c})) && (#{tag}_toa < (#{tag}_tsp - #{deadband_c}))
          SET #{tag}_avail = 1
        ELSEIF (#{tag}_toa > (#{tag}_tra + #{deadband_c})) && (#{tag}_toa > (#{tag}_tsp + #{deadband_c}))
          SET #{tag}_avail = 1
        ELSE
          SET #{tag}_avail = 0
        ENDIF
      ERL
      calling_managers: [{ name: 'ERV Bypass Control', calling_point: 'AfterPredictorAfterHVACManagers', program_names: ["#{tag}_program"] }]
    }
  end

  # add the entries of one HVAC creator spec to those of another
  def merge_spec(spec, other)
    spec.merge!(other) { |_section, entries, more| entries + more }
  end

  # rubocop:disable Naming/PredicateMethod
  # make the changes of an HVAC creator spec to the model
  # @return [Boolean] false after registering an error if the spec cannot be built
  def apply_spec(model, runner, spec)
    # strict, so that a part of the spec that would have no effect is an error too. No trial build in a copy of the model: a measure
    # that fails stops the workflow, so the model need not be kept as it was
    OpenstudioStandards::HVAC.apply_hvac(model, spec, strict: true, trial: false)
    true
  rescue ArgumentError => e
    runner.registerError("Could not make the HVAC changes: #{e.message}")
    false
  end

  # define what happens when the measure is run
  def run(model, runner, user_arguments)
    super

    # ---------------------------------------------------------
    # use the built-in error checking
    # ---------------------------------------------------------
    return false unless runner.validateUserArguments(arguments(model), user_arguments)

    # ---------------------------------------------------------
    # assign the user inputs to variables
    # ---------------------------------------------------------
    hr = runner.getBoolArgumentValue('hr', user_arguments)
    dcv = runner.getBoolArgumentValue('dcv', user_arguments)
    debug_verbose = runner.getBoolArgumentValue('debug_verbose', user_arguments)

    # ---------------------------------------------------------
    # build standard to use OS standards methods
    # ---------------------------------------------------------
    template = 'ComStock 90.1-2019'
    std = Standard.build(template)

    # ---------------------------------------------------------
    # get applicable psz hvac air loops
    # ---------------------------------------------------------
    selected_air_loops = []
    applicable_area_m2 = 0
    prim_ht_fuel_type = 'electric' # we assume electric unless we find a gas coil in any air loop
    is_sizing_run_needed = true
    model.getAirLoopHVACs.each do |air_loop_hvac|
      # skip units that are not single zone
      next if air_loop_hvac.thermalZones.length > 1

      # skip DOAS units; check sizing for all OA and for DOAS in name
      sizing_system = air_loop_hvac.sizingSystem
      if sizing_system.allOutdoorAirinCooling &&
         sizing_system.allOutdoorAirinHeating &&
         (air_loop_res?(air_loop_hvac) == false) &&
         (air_loop_hvac.name.to_s.include?('DOAS') ||
           air_loop_hvac.name.to_s.include?('doas'))
        next
      end

      # skip if already heat pump RTU
      # loop throug air loop components to check for heat pump or water coils
      is_hp = false
      is_water_cooling_coil = false
      has_heating_coil = true
      air_loop_hvac.supplyComponents.each do |component|
        obj_type = component.iddObjectType.valueName.to_s
        # flag system if contains water coil; this will cause air loop to be skipped
        is_water_cooling_coil = true if ['Coil_Cooling_Water'].any? do |word|
          obj_type.include?(word)
        end
        # flag gas heating as true if gas coil is found in any airloop
        prim_ht_fuel_type = 'gas' if ['Gas', 'GAS', 'gas'].any? { |word| obj_type.include?(word) }
        # check unitary systems for DX heating
        if obj_type == 'OS_AirLoopHVAC_UnitarySystem'
          unitary_sys = component.to_AirLoopHVACUnitarySystem.get

          # check if heating coil is DX or water-based; if so, flag the air loop to be skipped
          if unitary_sys.heatingCoil.is_initialized
            htg_coil = unitary_sys.heatingCoil.get.iddObjectType.valueName.to_s
            # check for DX heating coil
            if ['Heating_DX'].any? { |word| htg_coil.include?(word) }
              is_hp = true
            # check for gas heating
            elsif ['Gas', 'GAS', 'gas'].any? { |word| htg_coil.include?(word) }
              prim_ht_fuel_type = 'gas'
            end
          else
            runner.registerWarning("No heating coil was found for air loop: #{
              air_loop_hvac.name
            } - this equipment will be skipped.")
            has_heating_coil = false
          end
          # check if cooling coil is water-based
          if unitary_sys.coolingCoil.is_initialized
            clg_coil = unitary_sys.coolingCoil.get.iddObjectType.valueName.to_s
            # skip unless coil is water based
            next unless ['Water'].any? { |word| clg_coil.include?(word) }

            is_water_cooling_coil = true
          end
        # flag as hp if air loop contains a heating dx coil
        elsif ['Heating_DX'].any? { |word| obj_type.include?(word) }
          is_hp = true
        end
      end
      # also skip based on string match, or if dx heating component existed
      if (is_hp == true) |
         (air_loop_hvac.name.to_s.include?('HP') ||
           air_loop_hvac.name.to_s.include?('hp') ||
             air_loop_hvac.name.to_s.include?('heat pump') ||
               air_loop_hvac.name.to_s.include?('Heat Pump'))
        next
      end
      # skip data centers
      next if ['Data Center', 'DataCenter', 'data center', 'datacenter', 'DATACENTER',
               'DATA CENTER'].any? do |word|
                air_loop_hvac.name.get.include?(word)
              end
      # skip kitchens
      next if OpenstudioStandards::SpaceType.air_loop_hvac_serves_space_types?(air_loop_hvac, ['food preparation'])
      # skip VAV sysems
      next if ['VAV', 'PVAV'].any? { |word| air_loop_hvac.name.get.include?(word) }
      # skip if residential system
      next if air_loop_res?(air_loop_hvac)
      # skip if system has no outdoor air, also indication of residential system
      next unless air_loop_hvac.airLoopHVACOutdoorAirSystem.is_initialized
      # skip if evaporative cooling systems
      next if air_loop_evaporative_cooler?(air_loop_hvac)
      # skip if water cooling or cooled system
      next if is_water_cooling_coil == true
      # skip if space is not heated and cooled
      unless OpenstudioStandards::ThermalZone.thermal_zone_heated?(air_loop_hvac.thermalZones[0]) &&
             OpenstudioStandards::ThermalZone.thermal_zone_cooled?(air_loop_hvac.thermalZones[0])
        next
      end
      # next if no heating coil
      next if has_heating_coil == false

      # add applicable air loop to list
      selected_air_loops << air_loop_hvac
      # add area served by air loop
      thermal_zone = air_loop_hvac.thermalZones[0]
      applicable_area_m2 += thermal_zone.floorArea * thermal_zone.multiplier

      ############# Determine if equipment has been hardsized to avoid sizing run
      oa_flow_m3_per_s = nil
      old_terminal_sa_flow_m3_per_s = nil
      orig_clg_coil_gross_cap = nil
      orig_htg_coil_gross_cap = nil

      # determine if sizing run is needed
      oa_system = air_loop_hvac.airLoopHVACOutdoorAirSystem.get
      controller_oa = oa_system.getControllerOutdoorAir
      if controller_oa.minimumOutdoorAirFlowRate.is_initialized
        oa_flow_m3_per_s = controller_oa.minimumOutdoorAirFlowRate.get
      end

      # get design supply air flow rate
      if air_loop_hvac.designSupplyAirFlowRate.is_initialized
        old_terminal_sa_flow_m3_per_s = air_loop_hvac.designSupplyAirFlowRate.get
      end

      # get previous cooling coil capacity
      unitary_sys = unitary_system_on(air_loop_hvac)
      if unitary_sys.nil? || unitary_sys.coolingCoil.empty?
        runner.registerError("#{air_loop_hvac.name} has no unitary system with a cooling coil. This measure replaces unitary systems only.")
        return false
      end
      orig_clg_coil = unitary_sys.coolingCoil.get
      if orig_clg_coil.to_CoilCoolingDXSingleSpeed.is_initialized
        orig_clg_coil = orig_clg_coil.to_CoilCoolingDXSingleSpeed.get
        # get either autosized or specified cooling capacityet
        if orig_clg_coil.ratedTotalCoolingCapacity.is_initialized
          orig_clg_coil_gross_cap = orig_clg_coil.ratedTotalCoolingCapacity.to_f
        end
      end

      # get original heating coil capacity
      orig_htg_coil = unitary_sys.heatingCoil.get
      if orig_htg_coil.to_CoilHeatingElectric.is_initialized
        orig_htg_coil = orig_htg_coil.to_CoilHeatingElectric.get
        if orig_htg_coil.nominalCapacity.is_initialized
          orig_htg_coil_gross_cap = orig_htg_coil.nominalCapacity.to_f
        end
      elsif orig_htg_coil.to_CoilHeatingGas.is_initialized
        orig_htg_coil = orig_htg_coil.to_CoilHeatingGas.get
        if orig_htg_coil.nominalCapacity.is_initialized
          orig_htg_coil_gross_cap = orig_htg_coil.nominalCapacity.to_f
        end
      elsif orig_htg_coil.to_CoilHeatingWater.is_initialized
        orig_htg_coil = orig_htg_coil.to_CoilHeatingWater.get
        if orig_htg_coil.ratedCapacity.is_initialized
          orig_htg_coil_gross_cap = orig_htg_coil.ratedCapacity.to_f
        end
      end

      # only require sizing run if required attributes have not been hardsized.
      # TODO: one air loop with all of them is enough to skip the sizing run, whatever the others lack
      next if oa_flow_m3_per_s.nil?
      next if old_terminal_sa_flow_m3_per_s.nil?
      next if orig_clg_coil_gross_cap.nil?
      next if orig_htg_coil_gross_cap.nil?

      is_sizing_run_needed = false
    end

    # ---------------------------------------------------------
    # do sizing run if model is not hard-sized
    # ---------------------------------------------------------
    # TODO: this also runs, and hard-sizes the model, when no air loop is applicable
    if is_sizing_run_needed == true
      runner.registerInfo('sizing summary: sizing run needed')
      return false if std.model_run_sizing_run(model, "#{Dir.pwd}/SR1") == false

      model.applySizingValues
    end

    # ---------------------------------------------------------
    # remove units with high OA fractions and night cycling
    # ---------------------------------------------------------
    # add systems with high outdoor air ratios to a list for non-applicability
    oa_ration_allowance = 0.55
    selected_air_loops.each do |air_loop_hvac|
      thermal_zone = air_loop_hvac.thermalZones[0]

      # get the min OA flow rate for calculating unit OA fraction
      oa_system = air_loop_hvac.airLoopHVACOutdoorAirSystem.get
      controller_oa = oa_system.getControllerOutdoorAir
      oa_flow_m3_per_s = min_outdoor_air_flow_m3_per_s(runner, controller_oa)
      return false if oa_flow_m3_per_s.nil?

      # get design supply air flow rate
      old_terminal_sa_flow_m3_per_s = design_supply_air_flow_m3_per_s(runner, air_loop_hvac)
      return false if old_terminal_sa_flow_m3_per_s.nil?

      # define minimum flow rate needed to maintain ventilation - add in max fraction if in model
      min_oa_flow_ratio = (oa_flow_m3_per_s / old_terminal_sa_flow_m3_per_s)

      # check to see if there is night cycling operation for unit
      night_cyc_sched_vals = []
      air_loop_hvac.supplyComponents.each do |component|
        # convert component to string name
        obj_type = component.iddObjectType.valueName.to_s
        # skip unless component is of relevant type
        next unless ['Unitary'].any? { |word| obj_type.include?(word) }

        unitary_sys = component.to_AirLoopHVACUnitarySystem.get
        # get supply fan operating schedule
        next unless unitary_sys.supplyAirFanOperatingModeSchedule.is_initialized

        sf_sched = unitary_sys.supplyAirFanOperatingModeSchedule.get
        if sf_sched.to_ScheduleRuleset.is_initialized
          sf_sched = sf_sched.to_ScheduleRuleset.get
        elsif sf_sched.to_ScheduleConstant.is_initialized
          sf_sched = sf_sched.to_ScheduleConstant.get
        end

        if sf_sched.to_ScheduleRuleset.is_initialized
          sf_sched_rules_ar = sf_sched.scheduleRules
          # loop through schedules in ruleset
          sf_sched_rules_ar.each do |sched_rule|
            sched_values = sched_rule.daySchedule.values
            # loop through schedule values and add to array
            sched_values.each do |value|
              night_cyc_sched_vals << value
            end
          end
        elsif sf_sched.to_ScheduleConstant.is_initialized
          value = sf_sched.value
          night_cyc_sched_vals << value
        end
      end

      # if supply operating schedule does not include a 0, the unit does not night cycle
      # TODO: this looks for the array [0, 0.0] among the values, so it is never true, and units with more outdoor air than the
      # limit that cycle at night are replaced as well. any?(&:zero?) would find them, as in upgrade_hvac_add_heat_pump_rtu
      unit_night_cycles = night_cyc_sched_vals.include? [0, 0.0]

      # register as not applicable if OA limit exceeded and unit has night cycling schedules
      next unless (min_oa_flow_ratio > oa_ration_allowance) && (unit_night_cycles == true)

      runner.registerWarning("Air loop #{
        air_loop_hvac.name
      } has night cycling operations and an outdoor air ratio of #{
          min_oa_flow_ratio.round(2)
        } which exceeds the maximum allowable limit of #{
            oa_ration_allowance
          } (due to an EnergyPlus night cycling bug with multispeed coils)"\
            ' making this RTU not applicable at this time.')
      # remove air loop from applicable list
      selected_air_loops.delete(air_loop_hvac)
      applicable_area_m2 -= thermal_zone.floorArea * thermal_zone.multiplier
      # remove area served by air loop from applicability
    end

    # ---------------------------------------------------------
    # check if any air loops are applicable to measure
    # ---------------------------------------------------------
    if selected_air_loops.empty?
      runner.registerAsNotApplicable('No applicable air loops in model. No changes will be made.')
      return true
    end

    # ---------------------------------------------------------
    # get model conditioned square footage for reporting
    # ---------------------------------------------------------
    # report initial condition of model
    condition = "The building has #{
      selected_air_loops.size
    } applicable air loops (out of the total #{
        model.getAirLoopHVACs.size
      } airloops in the model) that will be replaced with high-efficiency RTUs, serving #{
          applicable_area_m2.round(0)
        } m2 of floor area. The remaning airloops were determined to be not applicable."
    runner.registerInitialCondition(condition)

    # ---------------------------------------------------------
    # applicability checks for heat recovery; building type
    # ---------------------------------------------------------
    # building type not applicable to ERVs as part of this measure will receive
    # no additional or modification of ERV systems
    # this is only relevant if the user selected to add ERVs
    # space type applicability is handled later
    # in the code when looping through individual air loops
    building_types_to_exclude = ['RFF', 'RSD', 'QuickServiceRestaurant', 'FullServiceRestaurant']
    # determine building type applicability for ERV
    btype_erv_applicable = true
    building_types_to_exclude = building_types_to_exclude.map(&:downcase)
    # get Standards building type name and check against building type applicability list
    model_building_type = nil
    if model.getBuilding.standardsBuildingType.is_initialized
      model_building_type = model.getBuilding.standardsBuildingType.get
    else
      # TODO: the error stops a workflow, but the measure returns true
      runner.registerError('Building type not found.')
      return true
    end
    # register applicability; this will be used in code section where ERV is added
    btype_erv_applicable = false if building_types_to_exclude.include?(model_building_type.downcase)
    # warn user if they selected to add ERV but building type is not applicable for ERV
    if (hr == true) && (btype_erv_applicable == false)
      runner.registerWarning('The user chose to include energy recovery in the'\
                              ' high-efficiency RTUs,'\
                             " but the building type -#{
                              model_building_type
                            }- is not applicable for energy recovery."\
                             ' Energy recovery will not be added.')
    end

    # get climate full string and classification (i.e. "5A")
    climate_zone = OpenstudioStandards::Weather.model_get_climate_zone(model)
    climate_zone_classification = climate_zone.split('-')[-1]

    # Get ER/HR type from climate zone
    _, _, doas_type =
      if ['1A', '2A', '3A', '4A', '5A', '6A', '7', '7A', '8',
          '8A'].include?(climate_zone_classification)
        [12.7778, 19.4444, 'ERV']
      else
        [15.5556, 19.4444, 'HRV']
      end

    # ---------------------------------------------------------
    # ---------------------------------------------------------
    # load the performance curves
    # ---------------------------------------------------------
    if debug_verbose
      runner.registerInfo('--- gathering custom data into a variable')
    end
    curves = curve_specs(combine_all_performance_curves, std)
    # a model with the curves alone is used to evaluate them
    curve_model = OpenStudio::Model::Model.new
    return false unless apply_spec(curve_model, runner, { curves: curves })

    # ---------------------------------------------------------
    # compose the spec that replaces the units with high-efficiency RTUs; nothing is changed until all of them are worked out
    # ---------------------------------------------------------
    # the DCV measure's eligibility and per-loop changes, so this option matches upgrade_hvac_dcv
    require_relative '../upgrade_hvac_dcv/measure' if dcv
    spec = { curves: curves, air_system_info: [], retrofit_info: [] }
    dcv_air_loops = []
    erv_air_loops = []
    selected_air_loops.sort.each do |air_loop_hvac|
      if debug_verbose
        runner.registerInfo('### ----------------------------------------------------------------')
        runner.registerInfo("### processing air loop: #{air_loop_hvac.name} ")
        runner.registerInfo('### ----------------------------------------------------------------')
      end

      rtu_spec = high_efficiency_rtu_spec(runner, air_loop_hvac, prim_ht_fuel_type, std, curve_model, debug_verbose)
      return false if rtu_spec.nil?

      merge_spec(spec, rtu_spec)

      # add dcv to air loop if dcv flag is true
      if dcv
        runner.registerInfo('--- adding DCV') if debug_verbose
        reason = HVACDCV.building_ineligibility(model) || HVACDCV.air_loop_ineligibility(air_loop_hvac)
        if reason.nil?
          dcv_air_loops << air_loop_hvac
        else
          runner.registerInfo("DCV not added to '#{air_loop_hvac.name}': #{HVACDCV::INELIGIBILITY_TEXT[reason]}.")
        end
      end

      # add energy recovery if specified by user and if the building type is applicable
      # existing ERV components are replaced if the ERV flag is selected; otherwise they remain in place as-is
      next unless hr && btype_erv_applicable

      # check for space type applicability: no energy recovery on kitchens and dining
      thermal_zone = air_loop_hvac.thermalZones[0]
      if OpenstudioStandards::SpaceType.thermal_zone_serves_space_types?(thermal_zone, ['food preparation', 'dining'])
        runner.registerWarning('The user selected to add energy recovery to the HP-RTUs,'\
        " but thermal zone #{
          thermal_zone.name
        } is a non-applicable space type for energy recovery. Any existing energy recovery will"\
          ' remain for consistancy, but no new energy recovery will be added.')
      else
        runner.registerInfo('--- adding H/ERV') if debug_verbose
        erv_air_loops << air_loop_hvac
      end
    end
    merge_spec(spec, HVACDCV.dcv_spec(model, dcv_air_loops, runner)) unless dcv_air_loops.empty?

    # ---------------------------------------------------------
    # replace the units, with demand control ventilation if selected
    # ---------------------------------------------------------
    return false unless apply_spec(model, runner, spec)

    # ---------------------------------------------------------
    # energy recovery
    # ---------------------------------------------------------
    # composed after the changes above are made, because demand control ventilation can change the design outdoor air the wheels are sized for
    return false unless erv_air_loops.empty? || apply_spec(model, runner, energy_recovery_spec(model, erv_air_loops, climate_zone, doas_type, std))

    # report final condition of model
    condition_final = 'The building finished with high-efficiency RTUs replacing'\
                      " the HVAC equipment for #{selected_air_loops.size} air loops."
    runner.registerFinalCondition(condition_final)

    true
  end
  # rubocop:enable Naming/PredicateMethod
end

# register the measure to be used by the application
UpgradeHvacRtuAdv.new.registerWithApplication
