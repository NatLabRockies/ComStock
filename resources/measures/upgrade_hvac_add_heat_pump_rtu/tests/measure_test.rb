# frozen_string_literal: true

# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.

# *******************************************************************************
# OpenStudio(R), Copyright (c) 2008-2018, Alliance for Sustainable Energy, LLC.
# All rights reserved.
# Redistribution and use in source and binary forms, with or without
# modification, are permitted provided that the following conditions are met:
#
# (1) Redistributions of source code must retain the above copyright notice,
# this list of conditions and the following disclaimer.
#
# (2) Redistributions in binary form must reproduce the above copyright notice,
# this list of conditions and the following disclaimer in the documentation
# and/or other materials provided with the distribution.
#
# (3) Neither the name of the copyright holder nor the names of any contributors
# may be used to endorse or promote products derived from this software without
# specific prior written permission from the respective party.
#
# (4) Other than as required in clauses (1) and (2), distributions in any form
# of modifications or other derivative works may not use the "OpenStudio"
# trademark, "OS", "os", or any other confusingly similar designation without
# specific prior written permission from Alliance for Sustainable Energy, LLC.
#
# THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDER(S) AND ANY CONTRIBUTORS
# "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO,
# THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE
# ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER(S), ANY CONTRIBUTORS, THE
# UNITED STATES GOVERNMENT, OR THE UNITED STATES DEPARTMENT OF ENERGY, NOR ANY OF
# THEIR EMPLOYEES, BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL,
# EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT
# OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS
# INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT,
# STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY
# OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
# *******************************************************************************

# dependencies
require 'openstudio'
require 'openstudio/measure/ShowRunnerOutput'
require 'fileutils'
require 'minitest/autorun'
require 'json'
require_relative '../measure'
require_relative '../../../../test/helpers/minitest_helper'

class AddHeatPumpRtuTest < Minitest::Test
  # ---------------------------------------------------------
  # constants
  # ---------------------------------------------------------

  # design days kept from the ddy file
  DESIGN_DAY_NAME_REGEXES = [
    /Htg 99.6. Condns DB/, # annual heating 99.6%
    /Clg .4. Condns WB=>MDB/, # annual humidity (for cooling towers and evap coolers)
    /Clg .4. Condns DB=>MWB/, # annual cooling
    /August .4. Condns DB=>MCWB/, # monthly cooling DB=>MCWB (to handle solar-gain-driven cooling)
    /September .4. Condns DB=>MCWB/,
    /October .4. Condns DB=>MCWB/
  ].freeze

  # output variables added to every saved model for debugging
  OUTPUT_VARIABLES = [
    'Air System Mixed Air Mass Flow Rate',
    'Fan Air Mass Flow Rate',
    'Unitary System Predicted Sensible Load to Setpoint Heat Transfer Rate',
    'Cooling Coil Total Cooling Rate',
    'Cooling Coil Electricity Rate',
    'Cooling Coil Runtime Fraction',
    'Heating Coil Heating Rate',
    'Heating Coil Electricity Rate',
    'Heating Coil Runtime Fraction',
    'Unitary System DX Coil Cycling Ratio',
    'Unitary System DX Coil Speed Ratio',
    'Unitary System DX Coil Speed Level',
    'Unitary System Total Cooling Rate',
    'Unitary System Total Heating Rate',
    'Unitary System Electricity Rate',
    'HVAC System Solver Iteration Count',
    'Site Outdoor Air Drybulb Temperature',
    'Heating Coil Crankcase Heater Electricity Rate',
    'Heating Coil Defrost Electricity Rate',
    'Zone Windows Total Transmitted Solar Radiation Rate'
  ].freeze

  # rated cfm/ton limits checked on the new coils
  CFM_PER_TON_MIN = 300
  CFM_PER_TON_MAX = 450

  # biquadratic curves checked for sensible temperature bounds, with the mode each belongs to
  BIQUADRATIC_CURVE_MODES = {
    'cool_cap_ft1' => 'cooling', 'cool_cap_ft2' => 'cooling', 'cool_cap_ft3' => 'cooling', 'cool_cap_ft4' => 'cooling',
    'cool_eir_ft1' => 'cooling', 'cool_eir_ft2' => 'cooling', 'cool_eir_ft3' => 'cooling', 'cool_eir_ft4' => 'cooling',
    'defrost_eir' => 'heating',
    'heat_cap_ft1' => 'heating', 'heat_cap_ft2' => 'heating', 'heat_cap_ft3' => 'heating', 'heat_cap_ft4' => 'heating',
    'heat_eir_ft1' => 'heating', 'heat_eir_ft2' => 'heating', 'heat_eir_ft3' => 'heating', 'heat_eir_ft4' => 'heating'
  }.freeze

  # scenario performance json holding each scenario's staging and fan_data records
  SCENARIO_PERFORMANCE_JSON = AddHeatPumpRtu::SCENARIO_PERFORMANCE_JSON

  # 90.1-2019 enclosed 4-pole nominal full-load motor efficiencies; total fan efficiency must be an impeller efficiency times one of these
  ASHRAE_MOTOR_EFFICIENCIES = [0.855, 0.865, 0.895, 0.917, 0.924, 0.93, 0.936, 0.941, 0.95, 0.954, 0.958].freeze

  # thermal zone name fragments identifying kitchens
  KITCHEN_NAME_WORDS = ['Kitchen', 'kitchen', 'KITCHEN'].freeze

  # ---------------------------------------------------------
  # path and model helpers
  # ---------------------------------------------------------

  # test output goes in the 'output' directory so result files are not made part of the measure
  def run_dir(test_name)
    "#{File.dirname(__FILE__)}/output/#{test_name}"
  end

  def model_input_path(osm_name)
    File.join(File.dirname(__FILE__), '../../../tests/models', osm_name)
  end

  def epw_input_path(epw_name)
    File.join(File.dirname(__FILE__), '../../../tests/weather', epw_name)
  end

  def model_output_path(test_name)
    "#{run_dir(test_name)}/#{test_name}.osm"
  end

  def sql_path(test_name)
    "#{run_dir(test_name)}/run/eplusout.sql"
  end

  def report_path(test_name)
    "#{run_dir(test_name)}/reports/eplustbl.html"
  end

  def load_model(osm_path)
    translator = OpenStudio::OSVersion::VersionTranslator.new
    model = translator.loadModel(OpenStudio::Path.new(osm_path))
    assert(!model.empty?)
    model.get
  end

  def announce_test(test_name)
    puts "\n######\nTEST:#{test_name}\n######\n"
  end

  # return an argument map with every argument at its default, overridden by the given name => value hash
  def build_argument_map(arguments, overrides = {})
    argument_map = OpenStudio::Measure.convertOSArgumentVectorToMap(arguments)
    arguments.each do |arg|
      cloned = arg.clone
      cloned.setValue(overrides[arg.name]) if overrides.key?(arg.name)
      argument_map[arg.name] = cloned
    end
    argument_map
  end

  # set the weather file and design days, optionally apply the measure, save the model, and optionally run it
  # @return [OpenStudio::Measure::OSResult, nil] measure result, or nil if the measure was not applied
  def set_weather_and_apply_measure_and_run(test_name, measure, argument_map, osm_path, epw_path, run_model: false, model: nil, apply: true, expected_results: 'Success')
    assert(File.exist?(osm_path))
    assert(File.exist?(epw_path))
    ddy_path = "#{epw_path.gsub('.epw', '')}.ddy"

    # create run directory if it does not exist
    FileUtils.mkdir_p(run_dir(test_name))
    assert(File.exist?(run_dir(test_name)))

    # change into run directory for tests
    start_dir = Dir.pwd
    Dir.chdir run_dir(test_name)

    # remove prior runs if they exist
    FileUtils.rm_f(model_output_path(test_name))
    FileUtils.rm_f(report_path(test_name))

    # copy the osm and epw to the test directory
    new_osm_path = "#{run_dir(test_name)}/#{File.basename(osm_path)}"
    FileUtils.cp(osm_path, new_osm_path)
    new_epw_path = "#{run_dir(test_name)}/#{File.basename(epw_path)}"
    FileUtils.cp(epw_path, new_epw_path)

    # create an instance of a runner
    runner = OpenStudio::Measure::OSRunner.new(OpenStudio::WorkflowJSON.new)

    # load the test model
    model = load_model(new_osm_path) if model.nil?

    # set model weather file
    epw_file = OpenStudio::EpwFile.new(OpenStudio::Path.new(new_epw_path))
    OpenStudio::Model::WeatherFile.setWeatherFile(model, epw_file)
    assert(model.weatherFile.is_initialized)

    # replace the design days with the relevant ones from the ddy file
    if File.exist?(ddy_path)
      model.getObjectsByType('OS:SizingPeriod:DesignDay'.to_IddObjectType).each(&:remove)
      ddy_model = OpenStudio::EnergyPlus.loadAndTranslateIdf(ddy_path).get
      ddy_model.getDesignDays.sort.each do |d|
        next unless DESIGN_DAY_NAME_REGEXES.any? { |regex| d.name.get.to_s.match?(regex) }

        runner.registerInfo("Adding object #{d.name}")
        model.addObject(d.clone)
      end
      assert_equal(false, model.getDesignDays.empty?)
    end

    # apply the measure
    result = nil
    if apply
      puts "\nAPPLYING MEASURE..."
      measure.run(model, runner, argument_map)
      result = runner.result
      assert_equal(expected_results, result.value.valueName)
      show_output(result)
    end

    # add output variables for debugging
    OUTPUT_VARIABLES.each do |out_var_name|
      ov = OpenStudio::Model::OutputVariable.new('ov', model)
      ov.setKeyValue('*')
      ov.setReportingFrequency('hourly')
      ov.setVariableName(out_var_name)
    end
    model.getOutputControlFiles.setOutputCSV(true)

    # save model
    model.save(model_output_path(test_name), true)

    if run_model
      puts "\nRUNNING MODEL..."
      std = Standard.build('90.1-2013')
      std.model_run_simulation_and_log_errors(model, run_dir(test_name))
      assert(File.exist?(sql_path(test_name)))
    end

    # change back directory
    Dir.chdir(start_dir)

    result
  end

  # run a sizing run and apply the sizing values so the model reads as hard sized
  def mimic_hardsize_model(model, test_dir)
    standard = Standard.build('ComStock DOE Ref Pre-1980')
    if standard.model_run_sizing_run(model, test_dir.to_s) == false
      puts('Sizing run for Hardsize model failed, cannot hard-size model.')
      return false
    end
    model.applySizingValues

    # TODO: remove once this functionality is added to the OpenStudio C++ for hard sizing UnitarySystems
    if model.version < OpenStudio::VersionString.new('3.7.0')
      model.getAirLoopHVACUnitarySystems.each do |unitary|
        unitary.setSupplyAirFlowRateMethodDuringCoolingOperation('SupplyAirFlowRate')
        unitary.setSupplyAirFlowRateMethodDuringHeatingOperation('SupplyAirFlowRate')
      end
    end
    # TODO: remove once this functionality is added to the OpenStudio C++ for hard sizing Sizing:System
    model.getSizingSystems.each do |sizing_system|
      next if sizing_system.isDesignOutdoorAirFlowRateAutosized

      sizing_system.setSystemOutdoorAirMethod('ZoneSum')
    end

    model
  end

  # the hprtu_scenario argument value recorded in a measure result
  def scenario_from_result(result)
    step_value = result.stepValues.find { |input_arg| input_arg.name == 'hprtu_scenario' }
    step_value&.valueAsString
  end

  # parsed scenario performance json
  def scenario_json(scenario)
    path = File.join(File.dirname(__FILE__), '../resources', SCENARIO_PERFORMANCE_JSON.fetch(scenario))
    JSON.parse(File.read(path))
  end

  # the fan_data record of a scenario's performance json
  def fan_data_for(scenario)
    scenario_json(scenario)['tables']['curves']['table'].find { |e| e['name'] == 'fan_data' }
  end

  # the turndown a scenario's json specifies, before any cfm/ton adjustment
  # the measure clamps the fan power minimum flow fraction at this value, so the tests read it from the same place:
  # fan_data minimum_flow_fraction for variable-speed fans, the lowest stage flow fraction in the staging data for two-speed fans
  def specified_min_flow_fraction_for(scenario)
    fan_data = fan_data_for(scenario)
    return fan_data['minimum_flow_fraction'] if fan_data && fan_data['fan_type'] == 'variable_speed'

    rec = scenario_json(scenario)['tables']['curves']['table'].find { |e| e.key?('stage_flow_fractions_heating') }
    return nil if rec.nil?

    fracs = eval(rec['stage_flow_fractions_heating']).values + eval(rec['stage_flow_fractions_cooling']).values
    fracs.select { |v| v.is_a?(Numeric) && v > 0 }.min
  end

  # OpenStudio returns some fan getters as plain Floats and some as Optionals depending on version; unwrap either
  def unwrap_optional(value)
    return value if value.nil? || value.is_a?(Numeric)
    return value unless value.respond_to?(:is_initialized)

    value.is_initialized ? value.get : nil
  end

  # evaluate a fan power polynomial at a flow fraction
  def fan_power_at(coefficients, flow_fraction)
    coefficients.each_with_index.sum { |c, i| c * (flow_fraction**i) }
  end

  # ---------------------------------------------------------
  # coil capacity helpers
  # ---------------------------------------------------------

  # rated capacity and COP of a DX cooling coil; multispeed coils use the highest capacity stage
  def get_cooling_coil_capacity_and_cop(model, coil)
    capacity_w = 0.0
    coil_design_cop = 0.0

    if coil.to_CoilCoolingDXSingleSpeed.is_initialized
      coil = coil.to_CoilCoolingDXSingleSpeed.get
      if coil.ratedTotalCoolingCapacity.is_initialized
        capacity_w = coil.ratedTotalCoolingCapacity.get
      elsif coil.autosizedRatedTotalCoolingCapacity.is_initialized
        capacity_w = coil.autosizedRatedTotalCoolingCapacity.get
      else
        raise "Cooling coil capacity not available for coil '#{coil.name}'."
      end

      if model.version > OpenStudio::VersionString.new('3.4.0')
        coil_design_cop = coil.ratedCOP
      elsif coil.ratedCOP.is_initialized
        coil_design_cop = coil.ratedCOP.get
      else
        raise "'Rated COP' not available for DX coil '#{coil.name}'."
      end
    elsif coil.to_CoilCoolingDXTwoSpeed.is_initialized
      coil = coil.to_CoilCoolingDXTwoSpeed.get
      if coil.ratedHighSpeedTotalCoolingCapacity.is_initialized
        capacity_w = coil.ratedHighSpeedTotalCoolingCapacity.get
      elsif coil.autosizedRatedHighSpeedTotalCoolingCapacity.is_initialized
        capacity_w = coil.autosizedRatedHighSpeedTotalCoolingCapacity.get
      else
        raise "Cooling coil capacity not available for coil '#{coil.name}'."
      end

      if model.version > OpenStudio::VersionString.new('3.4.0')
        coil_design_cop = coil.ratedHighSpeedCOP
      elsif coil.ratedHighSpeedCOP.is_initialized
        coil_design_cop = coil.ratedHighSpeedCOP.get
      else
        raise "'Rated High Speed COP' not available for DX coil '#{coil.name}'."
      end
    elsif coil.to_CoilCoolingDXMultiSpeed.is_initialized
      coil = coil.to_CoilCoolingDXMultiSpeed.get
      coil.stages.each do |stage|
        if stage.grossRatedTotalCoolingCapacity.is_initialized
          temp_capacity_w = stage.grossRatedTotalCoolingCapacity.get
        elsif stage.autosizedGrossRatedTotalCoolingCapacity.is_initialized
          temp_capacity_w = stage.autosizedGrossRatedTotalCoolingCapacity.get
        else
          raise "Cooling coil capacity not available for coil stage '#{stage.name}'."
        end
        coil_design_cop = stage.grossRatedCoolingCOP if temp_capacity_w >= capacity_w
        capacity_w = temp_capacity_w if temp_capacity_w > capacity_w
      end
    elsif coil.to_CoilCoolingDXVariableSpeed.is_initialized
      coil = coil.to_CoilCoolingDXVariableSpeed.get
      coil.speeds.each do |speed|
        temp_capacity_w = speed.referenceUnitGrossRatedTotalCoolingCapacity
        coil_design_cop = speed.referenceUnitGrossRatedCoolingCOP if temp_capacity_w >= capacity_w
        capacity_w = temp_capacity_w if temp_capacity_w > capacity_w
      end
    else
      raise 'Design capacity is only available for DX cooling coil types CoilCoolingDXSingleSpeed, CoilCoolingDXTwoSpeed, CoilCoolingDXMultiSpeed, CoilCoolingDXVariableSpeed.'
    end

    [capacity_w, coil_design_cop]
  end

  # rated capacity and COP of a DX heating coil; multispeed coils use the highest capacity stage
  def get_heating_coil_capacity_and_cop(_model, coil)
    capacity_w = 0.0
    coil_design_cop = 0.0

    if coil.to_CoilHeatingDXSingleSpeed.is_initialized
      coil = coil.to_CoilHeatingDXSingleSpeed.get
      if coil.ratedTotalHeatingCapacity.is_initialized
        capacity_w = coil.ratedTotalHeatingCapacity.get
      elsif coil.autosizedRatedTotalHeatingCapacity.is_initialized
        capacity_w = coil.autosizedRatedTotalHeatingCapacity.get
      else
        raise "Heating coil capacity not available for coil '#{coil.name}'."
      end
      coil_design_cop = coil.ratedCOP
    elsif coil.to_CoilHeatingDXMultiSpeed.is_initialized
      coil = coil.to_CoilHeatingDXMultiSpeed.get
      coil.stages.each do |stage|
        if stage.grossRatedHeatingCapacity.is_initialized
          temp_capacity_w = stage.grossRatedHeatingCapacity.get
        elsif stage.autosizedGrossRatedHeatingCapacity.is_initialized
          temp_capacity_w = stage.autosizedGrossRatedHeatingCapacity.get
        else
          raise "Heating coil capacity not available for coil stage '#{stage.name}'."
        end
        coil_design_cop = stage.grossRatedHeatingCOP if temp_capacity_w >= capacity_w
        capacity_w = temp_capacity_w if temp_capacity_w > capacity_w
      end
    elsif coil.to_CoilHeatingDXVariableSpeed.is_initialized
      coil = coil.to_CoilHeatingDXVariableSpeed.get
      coil.speeds.each do |speed|
        temp_capacity_w = speed.referenceUnitGrossRatedHeatingCapacity
        coil_design_cop = speed.referenceUnitGrossRatedHeatingCOP if temp_capacity_w >= capacity_w
        capacity_w = temp_capacity_w if temp_capacity_w > capacity_w
      end
    else
      raise 'Design COP and capacity for DX heating coil unavailable because of unrecognized coil type.'
    end

    [capacity_w, coil_design_cop]
  end

  # ---------------------------------------------------------
  # assertion helpers
  # ---------------------------------------------------------

  # assert whether the roof and window upgrade measures registered their values in the result
  def assert_envelope_measures_applied(result, roof_expected:, window_expected:)
    step_value_names = JSON.parse(result.to_s)['step_values'].map { |step_value| step_value['name'] }
    assert_equal(roof_expected, step_value_names.include?('env_roof_insul_roof_area_ft_2'),
                 "roof upgrade measure value env_roof_insul_roof_area_ft_2 presence should be #{roof_expected}")
    assert_equal(window_expected, step_value_names.include?('env_secondary_window_fen_area_ft_2'),
                 "window upgrade measure value env_secondary_window_fen_area_ft_2 presence should be #{window_expected}")
  end

  # assert the interpolated value of a TableLookup in the model matches the reference value
  def verify_lookup_table_value(model, lookup_table_test)
    lookup_table_name = lookup_table_test[:table_name]
    lookup_table = model.getTableLookups.find { |table| table.name.to_s == lookup_table_name }
    refute_nil(lookup_table, "Cannot find table named #{lookup_table_name} from model.")

    runner = OpenStudio::Measure::OSRunner.new(OpenStudio::WorkflowJSON.new)
    dep_var_ref = lookup_table_test[:dep]
    dep_var = AddHeatPumpRtu.get_dep_var_from_lookup_table_with_interpolation(runner, lookup_table, lookup_table_test[:ind1], lookup_table_test[:ind2])
    assert_in_epsilon(dep_var_ref, dep_var, 0.001, "Table lookup value test didn't pass: table name = #{lookup_table_name} | ind_var1 = #{lookup_table_test[:ind1]} | ind_var2 = #{lookup_table_test[:ind2]} | expected #{dep_var_ref} but got #{dep_var}")
  end

  # assert the rated cfm/ton of every coil is within the limits; the block returns the rated capacity (W) of a coil
  def assert_cfm_per_ton_within_limits(coils, label)
    refute_equal(coils.size, 0)
    coils.each do |coil|
      rated_capacity_w = yield(coil)
      rated_airflow_m_3_per_sec = coil.ratedAirFlowRate.get if coil.ratedAirFlowRate.is_initialized
      rated_capacity_ton = OpenStudio.convert(rated_capacity_w, 'W', 'ton').get
      rated_airflow_cfm = OpenStudio.convert(rated_airflow_m_3_per_sec, 'm^3/s', 'cfm').get
      cfm_per_ton = rated_airflow_cfm / rated_capacity_ton
      assert(cfm_per_ton.round(0) >= CFM_PER_TON_MIN, "cfm_per_ton (#{cfm_per_ton}) is not larger than the threshold of cfm_per_ton_min (#{CFM_PER_TON_MIN}) | #{label} = #{coil.name}")
      assert(cfm_per_ton.round(0) <= CFM_PER_TON_MAX, "cfm_per_ton (#{cfm_per_ton}) is not smaller than the threshold of cfm_per_ton_max (#{CFM_PER_TON_MAX}) | #{label} = #{coil.name}")
    end
  end

  def assert_cfm_per_ton_singlespeed_heating(model)
    assert_cfm_per_ton_within_limits(model.getCoilHeatingDXSingleSpeeds, 'heating_coil') do |coil|
      coil.ratedTotalHeatingCapacity.get if coil.ratedTotalHeatingCapacity.is_initialized
    end
  end

  def assert_cfm_per_ton_multispeed_heating(model)
    assert_cfm_per_ton_within_limits(model.getCoilHeatingDXMultiSpeedStageDatas, 'heating_coil') do |coil|
      coil.grossRatedHeatingCapacity.get if coil.grossRatedHeatingCapacity.is_initialized
    end
  end

  def assert_cfm_per_ton_multispeed_cooling(model)
    assert_cfm_per_ton_within_limits(model.getCoilCoolingDXMultiSpeedStageDatas, 'cooling_coil') do |coil|
      coil.grossRatedTotalCoolingCapacity.get if coil.grossRatedTotalCoolingCapacity.is_initialized
    end
  end

  # check cfm/ton of the new coils for the coil types the scenario creates
  def verify_cfm_per_ton(model, result)
    performance_category = scenario_from_result(result)
    refute_nil(performance_category)

    if performance_category.include?('high_eff')
      assert_cfm_per_ton_multispeed_cooling(model)
      assert_cfm_per_ton_multispeed_heating(model)
    elsif performance_category.include?('standard')
      assert_cfm_per_ton_multispeed_cooling(model)
      assert_cfm_per_ton_singlespeed_heating(model)
    end
  end

  # outdoor air schedule and minimum flow rate of each air loop, keyed by thermal zone name
  def get_outdoor_air_summary(model)
    dict_oa_sched_min = {}
    dict_min_oa = {}
    model.getAirLoopHVACs.sort.each do |air_loop_hvac|
      zone_name = air_loop_hvac.thermalZones[0].name.to_s
      controller_oa = air_loop_hvac.airLoopHVACOutdoorAirSystem.get.getControllerOutdoorAir
      dict_oa_sched_min[zone_name] = controller_oa.minimumOutdoorAirSchedule.get
      dict_min_oa[zone_name] = controller_oa.minimumOutdoorAirFlowRate.get
    end
    [dict_oa_sched_min, dict_min_oa]
  end

  # apply the measure to a hard-sized version of the model and check the new heat pump RTUs:
  # - gas heating coils are removed unless gas backup heat is expected
  # - the number of unitary systems and the outdoor air settings are unchanged
  # - each unitary system has a variable speed fan and 4-stage multispeed DX coils with descending flow rates and capacities
  # - the supplemental coil type and, when given, the compressor lockout temperature match the backup heat type
  # @param expect_gas_backup [Boolean] true when the measure is expected to create gas (dual fuel) backup coils
  # @param expected_lockout_temp_f [Double, nil] when given, asserts the compressor lockout temperature on each new DX heating coil
  # @return [OpenStudio::Measure::OSResult] measure result
  def verify_hp_rtu(test_name, measure, argument_map, osm_path, epw_path, expect_gas_backup: false, expected_lockout_temp_f: nil)
    # set weather file without applying the measure, then hardsize the model
    set_weather_and_apply_measure_and_run(test_name, measure, argument_map, osm_path, epw_path, run_model: false, apply: false)
    model = load_model(model_output_path(test_name))
    model = mimic_hardsize_model(model, "#{run_dir(test_name)}/SR_before")

    # initial unitary systems and outdoor air settings, compared against the applied HP-RTU systems
    li_unitary_sys_initial = model.getAirLoopHVACUnitarySystems
    dict_oa_sched_min_initial, dict_min_oa_initial = get_outdoor_air_summary(model)

    # set weather file and apply the measure, then hardsize the model
    result = set_weather_and_apply_measure_and_run(test_name, measure, argument_map, osm_path, epw_path, run_model: false, apply: true)
    model = load_model(model_output_path(test_name))
    model = mimic_hardsize_model(model, "#{run_dir(test_name)}/SR_after")

    # assert gas heating coils have been removed, unless gas backup heat was requested
    li_gas_htg_coils_final = model.getCoilHeatingGass
    if expect_gas_backup
      refute_empty(li_gas_htg_coils_final, 'expected gas backup heating coils to be present when backup heat matches an original gas heating fuel')
    else
      assert_equal(li_gas_htg_coils_final.size, 0)
    end

    # assert same number of unitary systems as initial
    li_unitary_sys_final = model.getAirLoopHVACUnitarySystems
    assert_equal(li_unitary_sys_initial.size, li_unitary_sys_final.size)

    # assert outdoor air values match between initial and new system
    dict_oa_sched_min_final, dict_min_oa_final = get_outdoor_air_summary(model)
    model.getThermalZones.sort.each do |thermal_zone|
      assert_equal(dict_oa_sched_min_initial[thermal_zone.name.to_s], dict_oa_sched_min_final[thermal_zone.name.to_s])
      assert_in_epsilon(dict_min_oa_initial[thermal_zone.name.to_s].to_f, dict_min_oa_final[thermal_zone.name.to_s].to_f, 0.001)
    end

    # assert characteristics of new unitary systems
    li_unitary_sys_final.sort.each do |system|
      # variable speed fan
      fan = system.supplyFan.get
      assert(fan.to_FanVariableVolume.is_initialized)

      # heating: 4-stage multispeed DX coil with the top stage at the design flow rate, and descending flow rates and capacities
      htg_coil = system.heatingCoil.get
      assert(htg_coil.to_CoilHeatingDXMultiSpeed.is_initialized)
      htg_coil = htg_coil.to_CoilHeatingDXMultiSpeed.get
      assert_equal(htg_coil.numberOfStages, 4)
      htg_coil_spd1, htg_coil_spd2, htg_coil_spd3, htg_coil_spd4 = htg_coil.stages
      htg_dsn_flowrate = system.supplyAirFlowRateDuringHeatingOperation
      assert_in_delta(htg_dsn_flowrate.to_f, htg_coil_spd4.ratedAirFlowRate.get, 0.000001)
      assert(htg_coil_spd4.ratedAirFlowRate.get > htg_coil_spd3.ratedAirFlowRate.get)
      assert(htg_coil_spd3.ratedAirFlowRate.get > htg_coil_spd2.ratedAirFlowRate.get)
      assert(htg_coil_spd2.ratedAirFlowRate.get > htg_coil_spd1.ratedAirFlowRate.get)
      assert(htg_coil_spd4.grossRatedHeatingCapacity.get > htg_coil_spd3.grossRatedHeatingCapacity.get)
      assert(htg_coil_spd3.grossRatedHeatingCapacity.get > htg_coil_spd2.grossRatedHeatingCapacity.get)
      assert(htg_coil_spd2.grossRatedHeatingCapacity.get > htg_coil_spd1.grossRatedHeatingCapacity.get)

      # compressor lockout temperature matches the value expected for the backup heat type
      unless expected_lockout_temp_f.nil?
        expected_lockout_temp_c = OpenStudio.convert(expected_lockout_temp_f, 'F', 'C').get
        assert_in_delta(expected_lockout_temp_c, htg_coil.minimumOutdoorDryBulbTemperatureforCompressorOperation, 0.01,
                        "compressor lockout temperature for #{system.name} does not match the expected #{expected_lockout_temp_f}F")
      end

      # supplemental heating coil type matches the backup heat type
      sup_htg_coil = system.supplementalHeatingCoil.get
      if expect_gas_backup
        assert(sup_htg_coil.to_CoilHeatingGas.is_initialized, "expected a gas backup heating coil for #{system.name}")
      else
        assert(sup_htg_coil.to_CoilHeatingElectric.is_initialized, "expected an electric resistance backup heating coil for #{system.name}")
      end

      # cooling: 4-stage multispeed DX coil with the top stage at the design flow rate, and descending flow rates and capacities
      clg_coil = system.coolingCoil.get
      assert(clg_coil.to_CoilCoolingDXMultiSpeed.is_initialized)
      clg_coil = clg_coil.to_CoilCoolingDXMultiSpeed.get
      assert_equal(clg_coil.numberOfStages, 4)
      clg_coil_spd1, clg_coil_spd2, clg_coil_spd3, clg_coil_spd4 = clg_coil.stages
      clg_dsn_flowrate = system.supplyAirFlowRateDuringCoolingOperation
      assert_in_delta(clg_dsn_flowrate.to_f, clg_coil_spd4.ratedAirFlowRate.get, 0.000001)
      assert(clg_coil_spd4.ratedAirFlowRate.get > clg_coil_spd3.ratedAirFlowRate.get)
      assert(clg_coil_spd3.ratedAirFlowRate.get > clg_coil_spd2.ratedAirFlowRate.get)
      assert(clg_coil_spd2.ratedAirFlowRate.get > clg_coil_spd1.ratedAirFlowRate.get)
      assert(clg_coil_spd4.grossRatedTotalCoolingCapacity.get > clg_coil_spd3.grossRatedTotalCoolingCapacity.get)
      assert(clg_coil_spd3.grossRatedTotalCoolingCapacity.get > clg_coil_spd2.grossRatedTotalCoolingCapacity.get)
      assert(clg_coil_spd2.grossRatedTotalCoolingCapacity.get > clg_coil_spd1.grossRatedTotalCoolingCapacity.get)
    end

    # check the minimum OA airflow floors on the measure's output model, which is what EnergyPlus runs after the upgrade;
    # hard-sizing writes EnergyPlus's default stage airflows (25/50/75/100% of design) over the measure's values
    assert_airflows_meet_min_oa(load_model(model_output_path(test_name)), test_name)
    result
  end

  # load a model, apply the measure with the given argument overrides, verify the heat pump RTUs, and check the envelope measures
  def run_hp_rtu_test(test_name, osm_name, epw_name, overrides, roof_expected:, window_expected:)
    announce_test(osm_name)
    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)
    measure = AddHeatPumpRtu.new
    model = load_model(osm_path)
    argument_map = build_argument_map(measure.arguments(model), overrides)

    result = verify_hp_rtu(test_name, measure, argument_map, osm_path, epw_path)
    assert_envelope_measures_applied(result, roof_expected: roof_expected, window_expected: window_expected)
  end

  # apply the measure with the given argument overrides and assert it registers as not applicable
  def assert_measure_not_applicable(test_name, osm_name, epw_name, overrides = {})
    announce_test(osm_name)
    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)
    measure = AddHeatPumpRtu.new
    model = load_model(osm_path)
    argument_map = build_argument_map(measure.arguments(model), overrides)

    set_weather_and_apply_measure_and_run(test_name, measure, argument_map, osm_path, epw_path, run_model: false, apply: true, expected_results: 'NA')
  end

  # apply the measure with the given argument overrides and assert the existing ERVs are unchanged
  # @return [OpenStudio::Measure::OSResult] measure result
  def assert_existing_ervs_unchanged(test_name, osm_name, epw_name, overrides)
    announce_test(osm_name)
    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)
    measure = AddHeatPumpRtu.new
    model = load_model(osm_path)
    argument_map = build_argument_map(measure.arguments(model), overrides)

    ervs_baseline = model.getHeatExchangerAirToAirSensibleAndLatents
    result = set_weather_and_apply_measure_and_run(test_name, measure, argument_map, osm_path, epw_path, run_model: false, apply: true)
    model = load_model(model_output_path(test_name))
    ervs_upgrade = model.getHeatExchangerAirToAirSensibleAndLatents
    assert_equal(ervs_baseline, ervs_upgrade)
    result
  end

  # apply the measure without hard sizing and check the backup coil type and compressor lockout temperature on every new RTU
  # @param expect_gas_backup [Boolean] true when a gas backup coil is expected, false for electric resistance
  # @param expected_lockout_temp_f [Double] expected compressor lockout temperature on each new DX heating coil
  # @param expected_backup_fuel_type [String, nil] when given, the fuel type expected on a gas backup coil
  def verify_backup_heat_and_lockout(test_name, measure, argument_map, osm_path, epw_path, expect_gas_backup:, expected_lockout_temp_f:,
                                     expected_backup_fuel_type: nil, model: nil)
    set_weather_and_apply_measure_and_run(test_name, measure, argument_map, osm_path, epw_path, run_model: false, apply: true, model: model)
    applied = load_model(model_output_path(test_name))
    unitary_systems = applied.getAirLoopHVACUnitarySystems
    refute_empty(unitary_systems, "no unitary systems after applying the measure in #{test_name}")

    expected_lockout_temp_c = OpenStudio.convert(expected_lockout_temp_f, 'F', 'C').get
    unitary_systems.each do |system|
      sup_htg_coil = system.supplementalHeatingCoil.get
      if expect_gas_backup
        assert(sup_htg_coil.to_CoilHeatingGas.is_initialized, "expected a gas backup heating coil for #{system.name}")
        unless expected_backup_fuel_type.nil?
          assert_equal(expected_backup_fuel_type, sup_htg_coil.to_CoilHeatingGas.get.fuelType,
                       "backup coil for #{system.name} should burn #{expected_backup_fuel_type}")
        end
      else
        assert(sup_htg_coil.to_CoilHeatingElectric.is_initialized, "expected an electric resistance backup heating coil for #{system.name}")
      end

      htg_coil = system.heatingCoil.get
      htg_coil = htg_coil.to_CoilHeatingDXMultiSpeed.is_initialized ? htg_coil.to_CoilHeatingDXMultiSpeed.get : htg_coil.to_CoilHeatingDXSingleSpeed.get
      assert_in_delta(expected_lockout_temp_c, htg_coil.minimumOutdoorDryBulbTemperatureforCompressorOperation, 0.01,
                      "compressor lockout temperature for #{system.name} does not match the expected #{expected_lockout_temp_f}F")
    end
  end

  # ---------------------------------------------------------
  # sizing comparison helpers
  # ---------------------------------------------------------

  # airflows and coil capacities of the unitary systems, air loops, and OA controllers
  def get_sizing_summary(model)
    sizing_summary = { 'AirLoopHVACUnitarySystem' => {}, 'AirLoopHVAC' => {}, 'ControllerOutdoorAir' => {} }
    model.getAirLoopHVACUnitarySystems.each do |airloophvacunisys|
      name_obj = airloophvacunisys.name.to_s
      cooling_capacity_w, = get_cooling_coil_capacity_and_cop(model, airloophvacunisys.coolingCoil.get)
      heating_capacity_w, = get_heating_coil_capacity_and_cop(model, airloophvacunisys.heatingCoil.get)
      sizing_summary['AirLoopHVACUnitarySystem'][name_obj] = {
        'supplyAirFlowRateDuringCoolingOperation' => airloophvacunisys.supplyAirFlowRateDuringCoolingOperation.get,
        'supplyAirFlowRateDuringHeatingOperation' => airloophvacunisys.supplyAirFlowRateDuringHeatingOperation.get,
        'cooling_coil_capacity_w' => cooling_capacity_w,
        'heating_coil_capacity_w' => heating_capacity_w
      }
    end
    model.getAirLoopHVACs.each do |airloophvac|
      sizing_summary['AirLoopHVAC'][airloophvac.name.to_s] = { 'designSupplyAirFlowRate' => airloophvac.designSupplyAirFlowRate.get }
    end
    model.getControllerOutdoorAirs.each do |ctrloa|
      sizing_summary['ControllerOutdoorAir'][ctrloa.name.to_s] = { 'maximumOutdoorAirFlowRate' => ctrloa.maximumOutdoorAirFlowRate.get }
    end
    sizing_summary
  end

  # compare a regularly sized model against an upsized model where upsizing has no impact (hot region)
  def check_sizing_results_no_upsizing(model, sizing_summary_reference)
    model.getAirLoopHVACUnitarySystems.each do |airloophvacunisys|
      name_obj = airloophvacunisys.name.to_s
      reference = sizing_summary_reference['AirLoopHVACUnitarySystem'][name_obj]

      value_after = airloophvacunisys.supplyAirFlowRateDuringCoolingOperation.get
      assert_in_epsilon(reference['supplyAirFlowRateDuringCoolingOperation'], value_after, 0.000001, "values do not match: AirLoopHVACUnitarySystem | #{name_obj} | supplyAirFlowRateDuringCoolingOperation")

      value_after = airloophvacunisys.supplyAirFlowRateDuringHeatingOperation.get
      assert_in_epsilon(reference['supplyAirFlowRateDuringHeatingOperation'], value_after, 0.000001, "values do not match: AirLoopHVACUnitarySystem | #{name_obj} | supplyAirFlowRateDuringHeatingOperation")

      value_after, = get_cooling_coil_capacity_and_cop(model, airloophvacunisys.coolingCoil.get)
      assert_in_epsilon(reference['cooling_coil_capacity_w'], value_after, 0.000001, "values do not match: AirLoopHVACUnitarySystem | #{name_obj} | cooling_coil_capacity_w")

      value_after, = get_heating_coil_capacity_and_cop(model, airloophvacunisys.heatingCoil.get)
      assert_in_epsilon(reference['heating_coil_capacity_w'], value_after, 0.000001, "values do not match: AirLoopHVACUnitarySystem | #{name_obj} | heating_coil_capacity_w")
    end
    model.getAirLoopHVACs.each do |airloophvac|
      name_obj = airloophvac.name.to_s
      value_before = sizing_summary_reference['AirLoopHVAC'][name_obj]['designSupplyAirFlowRate']
      assert_in_epsilon(value_before, airloophvac.designSupplyAirFlowRate.get, 0.000001, "values do not match: AirLoopHVAC | #{name_obj} | designSupplyAirFlowRate")
    end
    model.getControllerOutdoorAirs.each do |ctrloa|
      name_obj = ctrloa.name.to_s
      value_before = sizing_summary_reference['ControllerOutdoorAir'][name_obj]['maximumOutdoorAirFlowRate']
      assert_in_epsilon(value_before, ctrloa.maximumOutdoorAirFlowRate.get, 0.000001, "values do not match: ControllerOutdoorAir | #{name_obj} | maximumOutdoorAirFlowRate")
    end
  end

  # compare a regularly sized model against an upsized model where upsizing has an impact (cold region)
  def check_sizing_results_upsizing(model, sizing_summary_reference)
    model.getAirLoopHVACUnitarySystems.each do |airloophvacunisys|
      name_obj = airloophvacunisys.name.to_s
      reference = sizing_summary_reference['AirLoopHVACUnitarySystem'][name_obj]

      value_before = reference['cooling_coil_capacity_w']
      value_after, = get_cooling_coil_capacity_and_cop(model, airloophvacunisys.coolingCoil.get)
      relative_difference = (value_after - value_before) / value_before
      assert_in_epsilon(relative_difference, 0.25, 0.01, "values difference not close to threshold: AirLoopHVACUnitarySystem | #{name_obj} | cooling_coil_capacity_w")

      value_before = reference['heating_coil_capacity_w']
      value_after, = get_heating_coil_capacity_and_cop(model, airloophvacunisys.heatingCoil.get)
      relative_difference = (value_after - value_before) / value_before
      assert_in_epsilon(relative_difference, 0.25, 0.01, "values difference not close to threshold: AirLoopHVACUnitarySystem | #{name_obj} | heating_coil_capacity_w")
    end
    model.getAirLoopHVACs.each do |airloophvac|
      name_obj = airloophvac.name.to_s
      value_before = sizing_summary_reference['AirLoopHVAC'][name_obj]['designSupplyAirFlowRate']
      assert_in_epsilon(airloophvac.designSupplyAirFlowRate.get, value_before, 0.01, "values difference not within threshold: AirLoopHVAC | #{name_obj} | designSupplyAirFlowRate")
    end
    model.getControllerOutdoorAirs.each do |ctrloa|
      name_obj = ctrloa.name.to_s
      value_before = sizing_summary_reference['ControllerOutdoorAir'][name_obj]['maximumOutdoorAirFlowRate']
      assert_in_epsilon(ctrloa.maximumOutdoorAirFlowRate.get, value_before, 0.01, "values difference not within threshold: AirLoopHVAC | #{name_obj} | maximumOutdoorAirFlowRate")
    end
  end

  # apply the measure with a sizing run at no oversizing, then at 25% oversizing
  # @return [Array] sizing summary of the regularly sized model, measure result and model of the upsized run
  def run_sizing_comparison(test_name, osm_name, epw_name, scenario)
    announce_test(osm_name)
    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)
    measure = AddHeatPumpRtu.new
    model = load_model(osm_path)
    arguments = measure.arguments(model)

    # regular sizing
    argument_map = build_argument_map(arguments, 'sizing_run' => true, 'hprtu_scenario' => scenario, 'performance_oversizing_factor' => 0.0)
    set_weather_and_apply_measure_and_run("#{test_name}_b", measure, argument_map, osm_path, epw_path, run_model: false, apply: true)
    model = load_model(model_output_path("#{test_name}_b"))
    sizing_summary_reference = get_sizing_summary(model)

    # upsizing
    argument_map = build_argument_map(arguments, 'sizing_run' => true, 'hprtu_scenario' => scenario, 'performance_oversizing_factor' => 0.25)
    result = set_weather_and_apply_measure_and_run("#{test_name}_a", measure, argument_map, osm_path, epw_path, run_model: false, apply: true)
    model = load_model(model_output_path("#{test_name}_a"))

    [sizing_summary_reference, result, model]
  end

  # ---------------------------------------------------------
  # performance json format helpers
  # ---------------------------------------------------------

  # parse every performance json in the resources directory and yield its hash and path
  def each_performance_json
    Dir.glob("#{__dir__}/../resources/*.json").each do |file_path|
      hash = JSON.parse(File.read(file_path), symbolize_names: true)
      assert(hash[:tables], "Missing :tables key in #{file_path}")
      yield hash, file_path
    rescue JSON::ParserError => e
      flunk "JSON parsing failed for #{file_path}: #{e.message}"
    end
  end

  # assert the data points of each lookup table vary the second independent variable before the first
  def data_point_ordering_check(lookup_table_in_hash)
    lookup_table_in_hash[:tables][:curves][:table].each do |table|
      next unless table[:form] == 'MultiVariableLookupTable'

      puts("--- checking table format: #{table[:name]}")

      # data point coordinates sorted by data point number
      points = table.select { |k, _| k.to_s.match?(/^data_point\d+$/) }
                    .sort_by { |k, _| k.to_s.match(/\d+/)[0].to_i }
                    .map { |_, v| v.split(',').first(2).map(&:to_f) }

      # count which variable changes between consecutive points
      x1_first_changes = 0
      x2_first_changes = 0
      points.each_cons(2) do |(x1a, x2a), (x1b, x2b)|
        if x1a != x1b && x2a == x2b
          x1_first_changes += 1
        elsif x1a == x1b && x2a != x2b
          x2_first_changes += 1
        end
      end

      # if x1 changes more frequently while x2 is stable, the ordering is wrong
      assert(x2_first_changes >= x1_first_changes, 'Invalid data point order: x1 varies before x2 in some cases')
    end
  end

  # assert the temperature bounds of each biquadratic curve are sensible for its mode
  def biquadratic_format_check(lookup_table_in_hash, file_path)
    lookup_table_in_hash[:tables][:curves][:table].each do |table|
      next unless table[:form] == 'BiQuadratic'
      next unless BIQUADRATIC_CURVE_MODES.key?(table[:name])

      case BIQUADRATIC_CURVE_MODES[table[:name]]
      when 'cooling'
        puts("--- checking biquadratic cooling curve format: #{table[:name]}")
        max_oat = table[:maximum_independent_variable_2]
        max_iat = table[:maximum_independent_variable_1]
        assert(max_oat > max_iat,
               "Maximum OAT (#{max_oat}) for cooling curve seems to be lower than Maximum IAT (#{max_iat}). " \
               "Check curve (#{table[:name]}) or mode classification in BIQUADRATIC_CURVE_MODES. File: #{file_path}")
      when 'heating'
        puts("--- checking biquadratic heating curve format: #{table[:name]}")
        min_oat = table[:minimum_independent_variable_2]
        min_iat = table[:minimum_independent_variable_1]
        assert(min_oat < min_iat,
               "Minimum OAT (#{min_oat}) for heating curve seems to be higher than Minimum IAT (#{min_iat}). " \
               "Check curve (#{table[:name]}) or mode classification in BIQUADRATIC_CURVE_MODES. File: #{file_path}")
      end
    end
  end

  # ---------------------------------------------------------
  # fan helpers
  # ---------------------------------------------------------

  # apply the measure for one scenario and return the applied model and the variable volume supply fans it created
  def apply_and_get_supply_fans(test_name, osm_name, epw_name, scenario, extra_args: {})
    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)
    measure = AddHeatPumpRtu.new
    model = load_model(osm_path)
    argument_map = build_argument_map(measure.arguments(model), { 'hprtu_scenario' => scenario }.merge(extra_args))

    set_weather_and_apply_measure_and_run(test_name, measure, argument_map, osm_path, epw_path, run_model: false, apply: true)
    applied = load_model(model_output_path(test_name))
    fans = applied.getAirLoopHVACUnitarySystems.map do |us|
      next nil unless us.supplyFan.is_initialized

      f = us.supplyFan.get
      f.to_FanVariableVolume.is_initialized ? f.to_FanVariableVolume.get : nil
    end.compact
    [applied, fans]
  end

  # assert the fan power coefficients match and return design power at design flow
  def assert_fan_coefficients(fan, expected, label)
    actual = [fan.fanPowerCoefficient1, fan.fanPowerCoefficient2, fan.fanPowerCoefficient3,
              fan.fanPowerCoefficient4, fan.fanPowerCoefficient5].map { |c| unwrap_optional(c) || 0.0 }
    expected.each_with_index do |exp, i|
      assert_in_delta(exp, actual[i], 1e-6, "#{label}: fan power coefficient #{i + 1} is #{actual[i]}, expected #{exp}")
    end
    # the curve must return design power at design flow, or the fan is mis-scaled
    full_flow_power = fan_power_at(actual, 1.0)
    assert_in_delta(1.0, full_flow_power, 0.01, "#{label}: part-load curve returns #{full_flow_power.round(4)} at full flow, expected 1.0")
  end

  # assert total efficiency is the impeller efficiency times a real 90.1 motor efficiency, not a literal
  def assert_efficiency_from_standards(fan, expected_impeller, label)
    total = fan.fanEfficiency
    motor = fan.motorEfficiency
    assert(ASHRAE_MOTOR_EFFICIENCIES.any? { |m| (m - motor).abs < 1e-6 }, "#{label}: motor efficiency #{motor} is not a 90.1 table value")
    assert_in_delta(expected_impeller * motor, total, 1e-6, "#{label}: total efficiency #{total} is not impeller #{expected_impeller} x motor #{motor}")
  end

  # assert the fan power minimum flow fraction is at least the turndown the scenario json specifies, and no more than 1.0
  # adjust_cfm_per_ton_per_limits can push the realised lowest stage below the specified turndown to keep cfm/ton inside the
  # EnergyPlus operating range, but that guard is not a statement of equipment turndown, so the measure clamps the fan power curve
  def assert_fan_min_flow_at_least_specified(fan, scenario, expected_specified, label)
    min_flow = unwrap_optional(fan.fanPowerMinimumFlowFraction)
    specified = specified_min_flow_fraction_for(scenario)
    assert_in_delta(expected_specified, specified, 1e-6, "the #{scenario} staging json should specify a #{expected_specified} lowest stage, got #{specified}")
    assert(min_flow >= specified - 1e-6,
           "#{label}: minimum flow fraction #{min_flow.round(4)} is below the specified turndown #{specified}; " \
           "the cfm/ton guard must not lower the fan's claimed turndown")
    assert(min_flow <= 1.0 + 1e-6, "#{label}: minimum flow fraction #{min_flow.round(4)} exceeds 1.0")
  end

  # the measure's debug_verbose fan summary lines, keyed by air loop name, each a field => value hash
  def fan_summaries(result)
    result.info.map(&:logMessage).select { |m| m.start_with?('fan summary: ') }.to_h do |m|
      fields = m.delete_prefix('fan summary: ').split(' | ').to_h { |f| f.split('=', 2) }
      [fields['air_loop'], fields]
    end
  end

  # ---------------------------------------------------------
  # minimum outdoor air helpers
  # ---------------------------------------------------------

  # minimum outdoor air flow of an air loop's outdoor air controller, hard-sized or autosized
  def min_oa_flow_m3_per_s(air_loop_hvac)
    controller_oa = air_loop_hvac.airLoopHVACOutdoorAirSystem.get.getControllerOutdoorAir
    unwrap_optional(controller_oa.minimumOutdoorAirFlowRate) || unwrap_optional(controller_oa.autosizedMinimumOutdoorAirFlowRate)
  end

  # rated airflow of every stage of a single speed or multispeed DX coil
  def dx_coil_stage_airflows(coil)
    if coil.to_CoilHeatingDXMultiSpeed.is_initialized
      coil.to_CoilHeatingDXMultiSpeed.get.stages.map { |st| unwrap_optional(st.ratedAirFlowRate) }
    elsif coil.to_CoilCoolingDXMultiSpeed.is_initialized
      coil.to_CoilCoolingDXMultiSpeed.get.stages.map { |st| unwrap_optional(st.ratedAirFlowRate) }
    elsif coil.to_CoilHeatingDXSingleSpeed.is_initialized
      [unwrap_optional(coil.to_CoilHeatingDXSingleSpeed.get.ratedAirFlowRate)]
    elsif coil.to_CoilCoolingDXSingleSpeed.is_initialized
      [unwrap_optional(coil.to_CoilCoolingDXSingleSpeed.get.ratedAirFlowRate)]
    else
      []
    end
  end

  # assert the five air loop counts are stored on the output model's building, matching the measure's registered values,
  # since comstock_sensitivity_reports reads them from there to put them in the ComStock results
  HPRTU_COUNT_NAMES = ['hprtu_air_loops_replaced', 'hprtu_air_loops_outside_cfm_per_ton', 'hprtu_air_loops_outside_cfm_per_ton_min_oa',
                       'hprtu_air_loops_with_removed_stages', 'hprtu_air_loops_with_removed_stages_min_oa'].freeze
  def assert_counts_stored_on_building(model, result, label)
    values = result.stepValues.to_h { |v| [v.name, v.valueAsVariant.to_s.to_i] }
    props = model.getBuilding.additionalProperties
    HPRTU_COUNT_NAMES.each do |name|
      stored = props.getFeatureAsInteger(name)
      assert(stored.is_initialized, "#{label}: #{name} not stored on the building")
      assert_equal(values[name], stored.get, "#{label}: #{name} on the building differs from the registered value")
    end
  end

  # unitary systems the measure made into heat pump RTUs: on an air loop, with a DX heating coil
  # unitary systems the measure skipped (no DX heating coil, e.g. kitchens) are left out
  def heat_pump_rtus(model)
    model.getAirLoopHVACUnitarySystems.sort.select do |us|
      us.airLoopHVAC.is_initialized && us.heatingCoil.is_initialized &&
        (us.heatingCoil.get.to_CoilHeatingDXMultiSpeed.is_initialized || us.heatingCoil.get.to_CoilHeatingDXSingleSpeed.is_initialized)
    end
  end

  # assert every heat pump RTU moves at least its minimum outdoor air (OA) flow whenever its fan runs: the no-load airflow,
  # every heating and cooling stage airflow, the fan power floor (fan power minimum flow fraction x loop design airflow),
  # and the terminal's minimum airflow, which must also equal the no-load airflow (a terminal that asks for less than the
  # fan moves can leave the outdoor air controller with no airflow, which closes the outdoor air while the fan runs)
  # @return [Array<Hash>] per RTU: air loop name, OA flow, loop design airflow, no-load airflow, fan power minimum flow
  #   fraction and terminal minimum airflow
  def assert_airflows_meet_min_oa(model, label)
    rtus = heat_pump_rtus(model)
    refute_empty(rtus, "#{label}: no heat pump RTUs to check")

    rtus.map do |us|
      air_loop_hvac = us.airLoopHVAC.get
      name = "#{label} #{air_loop_hvac.name}"
      oa = min_oa_flow_m3_per_s(air_loop_hvac)
      design = unwrap_optional(air_loop_hvac.designSupplyAirFlowRate)
      no_load = unwrap_optional(us.supplyAirFlowRateWhenNoCoolingorHeatingisRequired)
      fan_floor = unwrap_optional(us.supplyFan.get.to_FanVariableVolume.get.fanPowerMinimumFlowFraction)
      refute_nil(oa, "#{name}: no minimum OA flow")
      refute_nil(design, "#{name}: no design supply airflow")
      refute_nil(no_load, "#{name}: no no-load supply airflow")
      tol = oa * 1e-6

      assert(no_load >= oa - tol, "#{name}: no-load airflow #{no_load.round(4)} m3/s is below the minimum OA flow #{oa.round(4)} m3/s")
      stage_flows = dx_coil_stage_airflows(us.heatingCoil.get) + dx_coil_stage_airflows(us.coolingCoil.get)
      stage_flows.each do |flow|
        refute_nil(flow, "#{name}: a DX coil stage has no rated airflow")
        assert(flow >= oa - tol, "#{name}: a DX coil stage airflow #{flow.round(4)} m3/s is below the minimum OA flow #{oa.round(4)} m3/s")
      end
      assert(fan_floor * design >= oa - tol,
             "#{name}: fan power floor #{fan_floor.round(4)} x design airflow #{design.round(4)} m3/s is below the minimum OA flow #{oa.round(4)} m3/s")

      terminal = air_loop_hvac.demandComponents.map(&:to_AirTerminalSingleDuctVAVHeatAndCoolNoReheat).find(&:is_initialized)
      refute_nil(terminal, "#{name}: no VAV heat and cool terminal on the air loop")
      terminal_max = unwrap_optional(terminal.get.maximumAirFlowRate)
      refute_nil(terminal_max, "#{name}: the terminal's maximum airflow is not hard-sized")
      terminal_min = terminal.get.zoneMinimumAirFlowFraction * terminal_max
      assert(terminal_min >= oa - tol,
             "#{name}: terminal minimum airflow #{terminal_min.round(4)} m3/s is below the minimum OA flow #{oa.round(4)} m3/s")
      assert_in_delta(no_load, terminal_min, no_load * 1e-6,
                      "#{name}: terminal minimum airflow #{terminal_min.round(4)} m3/s differs from the no-load airflow #{no_load.round(4)} m3/s")

      { air_loop: air_loop_hvac.name.to_s, oa: oa, design: design, no_load: no_load, fan_floor: fan_floor, terminal_min: terminal_min }
    end
  end

  # assert EnergyPlus never cut an air loop's outdoor air because its supply (mixed) airflow was too small,
  # from the Outdoor Air Controller Limiting Factors by AirLoop table of an annual run
  def assert_oa_never_limited_by_mixed_air_flow(test_name)
    sql = OpenStudio::SqlFile.new(OpenStudio::Path.new(sql_path(test_name)))
    query = "SELECT Value FROM TabularDataWithStrings WHERE ReportName = 'OutdoorAirDetails' " \
            "AND TableName = 'Outdoor Air Controller Limiting Factors by AirLoop' AND ColumnName = 'Mixed Air Flow' AND RowName != ''"
    hours = sql.execAndReturnVectorOfString(query).get.map(&:to_f)
    refute_empty(hours, "#{test_name}: no Outdoor Air Controller Limiting Factors rows in the sql")
    assert(hours.all?(&:zero?), "#{test_name}: outdoor air limited by the mixed air flow for up to #{hours.max} hours in an air loop")
  ensure
    sql&.close
  end

  # assert the outdoor air controller of every heat pump RTU air loop saw airflow whenever the supply fan ran,
  # from the hourly Fan Air Mass Flow Rate and Air System Mixed Air Mass Flow Rate of an annual run.
  # With a terminal minimum of 0 the terminal asks for no air while its zone has no load. In a model with no zone
  # exhaust fan, EnergyPlus then reports no mixed air flow and delivers no outdoor air in those timesteps, although
  # the fan runs at its no-load airflow. This test model has no exhaust fan: that was 3,200 to 4,100 hours a year per
  # air loop, with annual mixed air at 0.51 to 0.62 of the fan's airflow. A model used with this check must not have a
  # zone exhaust fan, or the check passes whatever the terminal minimum is.
  def assert_oa_controller_sees_fan_airflow(model, test_name)
    sql = OpenStudio::SqlFile.new(OpenStudio::Path.new(sql_path(test_name)))
    series = lambda do |variable, key|
      'SELECT r.TimeIndex AS ti, r.Value AS v FROM ReportData r ' \
        'JOIN ReportDataDictionary d ON d.ReportDataDictionaryIndex = r.ReportDataDictionaryIndex ' \
        'JOIN Time t ON t.TimeIndex = r.TimeIndex ' \
        "WHERE d.Name = '#{variable}' AND d.KeyValue = '#{key.upcase.gsub("'", "''")}' AND t.WarmupFlag = 0 " \
        'AND t.EnvironmentPeriodIndex IN (SELECT EnvironmentPeriodIndex FROM EnvironmentPeriods WHERE EnvironmentType = 3)'
    end
    rtus = heat_pump_rtus(model)
    refute_empty(rtus, "#{test_name}: no heat pump RTUs to check")

    rtus.each do |us|
      air_loop_hvac = us.airLoopHVAC.get
      fan = series.call('Fan Air Mass Flow Rate', us.supplyFan.get.name.to_s)
      mixed = series.call('Air System Mixed Air Mass Flow Rate', air_loop_hvac.name.to_s)
      joined = "FROM (#{fan}) f JOIN (#{mixed}) m ON m.ti = f.ti"
      fan_hours = sql.execAndReturnFirstInt("SELECT COUNT(*) #{joined} WHERE f.v > 0").get
      assert(fan_hours.positive?, "#{test_name} #{air_loop_hvac.name}: no hours with the supply fan running in the sql")

      # hours the controller saw no airflow while the fan ran, and the year's mixed air over the year's fan airflow.
      # The two flows need not match hour by hour: the terminal can sit at its minimum while the unit's fan runs at a
      # stage airflow, and the terminal minimum still carries the minimum outdoor air.
      no_air_hours = sql.execAndReturnFirstInt("SELECT COUNT(*) #{joined} WHERE f.v > 0 AND m.v < 0.01 * f.v").get
      ratio = sql.execAndReturnFirstDouble("SELECT SUM(m.v) / SUM(f.v) #{joined}").get
      assert_equal(0, no_air_hours,
                   "#{test_name} #{air_loop_hvac.name}: the outdoor air controller saw no airflow in #{no_air_hours} of #{fan_hours} fan hours")
      assert(ratio >= 0.9, "#{test_name} #{air_loop_hvac.name}: annual mixed air flow is #{ratio.round(3)} of the fan's airflow")
    end
  ensure
    sql&.close
  end

  # ---------------------------------------------------------
  # setback helpers
  # ---------------------------------------------------------

  # apply the measure with the given setback value and return the applied model
  def apply_with_setback(test_name, osm_name, epw_name, setback_val)
    announce_test(test_name)
    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)
    measure = AddHeatPumpRtu.new
    model = load_model(osm_path)
    argument_map = build_argument_map(measure.arguments(model), 'setback_value' => setback_val)

    result = set_weather_and_apply_measure_and_run(test_name, measure, argument_map, osm_path, epw_path, run_model: false)
    assert_equal('Success', result.value.valueName)
    load_model(model_output_path(test_name))
  end

  # heating setpoint day profiles of every zone served by an air loop
  def heating_setpoint_profiles(model)
    profiles = []
    model.getAirLoopHVACs.sort.each do |air_loop_hvac|
      air_loop_hvac.thermalZones.sort.each do |thermal_zone|
        next unless thermal_zone.thermostatSetpointDualSetpoint.is_initialized

        htg_schedule = thermal_zone.thermostatSetpointDualSetpoint.get.heatingSetpointTemperatureSchedule
        if htg_schedule.empty?
          puts("Heating setpoint schedule not found for zone '#{thermal_zone.name.get}'")
          next
        elsif htg_schedule.get.to_ScheduleRuleset.empty?
          puts("Schedule '#{htg_schedule.get.name.get}' is not a ScheduleRuleset, will not be adjusted")
          next
        end
        htg_schedule = htg_schedule.get.to_ScheduleRuleset.get
        profiles << htg_schedule.defaultDaySchedule
        htg_schedule.scheduleRules.each { |rule| profiles << rule.daySchedule }
      end
    end
    profiles
  end

  # assert no profile's setback exceeds the expected value; the block returns the values of a profile to compare
  def assert_setback_deltas_within(profiles, setback_value_c)
    # any change in a profile during the day is assumed to be a nighttime setback
    schedule_deltas = profiles.map do |tstat_profile|
      values = yield(tstat_profile)
      values.max - values.min
    end
    deltas_out_of_range = schedule_deltas.any? { |x| x > setback_value_c }
    puts("Temperature deltas in schedule match expected values: #{deltas_out_of_range == false}")
    assert_equal(deltas_out_of_range, false)
  end

  # ---------------------------------------------------------
  # options lookup helpers
  # ---------------------------------------------------------

  # read one hvac_add_heat_pump_rtu row from the options lookup and return its measure arguments as a name => value string hash
  def options_lookup_args_for(option_name)
    path = File.join(File.dirname(__FILE__), '../../../options_lookup.tsv')
    row = File.readlines(path, chomp: true).map { |l| l.split("\t") }.find do |cols|
      cols[0] == 'hvac_add_heat_pump_rtu' && cols[1] == option_name
    end
    refute_nil(row, "options lookup has no hvac_add_heat_pump_rtu row named #{option_name}")
    assert_equal('upgrade_hvac_add_heat_pump_rtu', row[2], "#{option_name} points to the wrong measure")
    row[3..].reject(&:empty?).to_h { |a| a.split('=', 2) }
  end

  # an argument map for one options lookup row, each string value converted to its argument's type
  # every argument in the row must be a measure argument, or the run would silently ignore it
  def options_lookup_argument_map(measure, model, lookup_args)
    arguments = measure.arguments(model)
    unknown_args = lookup_args.keys - arguments.map(&:name)
    assert_empty(unknown_args, "options lookup arguments not defined by the measure: #{unknown_args}")

    typed_args = lookup_args.to_h do |name, value|
      arg = arguments.find { |a| a.name == name }
      typed_value =
        case arg.type.valueName
        when 'Double' then value.to_f
        when 'Integer' then value.to_i
        when 'Boolean' then value == 'true'
        else value
        end
      [name, typed_value]
    end
    build_argument_map(arguments, typed_args)
  end

  # the new DX heating coil of one RTU, once its type and stage count are checked, and the names of its heating capacity curves
  def dx_heating_coil_and_capacity_curves(system, expected_heating_stages)
    htg_coil = system.heatingCoil.get
    if expected_heating_stages == 1
      assert(htg_coil.to_CoilHeatingDXSingleSpeed.is_initialized, "expected a single speed DX heating coil for #{system.name}")
      htg_coil = htg_coil.to_CoilHeatingDXSingleSpeed.get
      [htg_coil, [htg_coil.totalHeatingCapacityFunctionofTemperatureCurve.name.get]]
    else
      assert(htg_coil.to_CoilHeatingDXMultiSpeed.is_initialized, "expected a multispeed DX heating coil for #{system.name}")
      htg_coil = htg_coil.to_CoilHeatingDXMultiSpeed.get
      assert_equal(expected_heating_stages, htg_coil.stages.size, "heating stage count for #{system.name}")
      [htg_coil, htg_coil.stages.map { |st| st.heatingCapacityFunctionofTemperatureCurve.name.get }]
    end
  end

  # apply one original fuel options lookup row to a gas-heated model and to an all-electric one, and check every RTU it
  # creates: the gas model keeps natural gas backup at the row's gas backup lockout, the all-electric model keeps electric
  # resistance backup at the row's electric backup lockout, and both get the expected heating coil type, stage count and
  # heating capacity curves from the row's scenario
  # apply-only, so each model runs in well under a minute
  def verify_orig_fuel_options_lookup_row(test_name, option_name, expected_hprtu_scenario, expected_heating_stages, expected_heating_cap_curves)
    announce_test(test_name)
    lookup_args = options_lookup_args_for(option_name)
    assert_equal('match_original_primary_heating_fuel', lookup_args['backup_ht_fuel_scheme'])
    assert_equal(expected_hprtu_scenario, lookup_args['hprtu_scenario'])

    epw_path = epw_input_path('NE_Kearney_Muni_725526_16.epw')
    cases = [
      { name: "#{test_name}_gas", osm: '380_small_office_psz_gas_coil_7A.osm', gas_backup: true,
        lockout_arg: 'hp_min_comp_lockout_temp_gas_backup_f' },
      { name: "#{test_name}_elec", osm: '310_PSZ-AC with electric coil.osm', gas_backup: false,
        lockout_arg: 'hp_min_comp_lockout_temp_elec_backup_f' }
    ]
    cases.each do |c|
      osm_path = model_input_path(c[:osm])
      measure = AddHeatPumpRtu.new
      model = load_model(osm_path)
      argument_map = options_lookup_argument_map(measure, model, lookup_args)

      set_weather_and_apply_measure_and_run(c[:name], measure, argument_map, osm_path, epw_path, run_model: false, apply: true, model: model)
      applied = load_model(model_output_path(c[:name]))
      unitary_systems = applied.getAirLoopHVACUnitarySystems
      refute_empty(unitary_systems, "no unitary systems after applying #{option_name} to #{c[:osm]}")

      expected_lockout_temp_c = OpenStudio.convert(lookup_args[c[:lockout_arg]].to_f, 'F', 'C').get
      unitary_systems.each do |system|
        sup_htg_coil = system.supplementalHeatingCoil.get
        if c[:gas_backup]
          assert(sup_htg_coil.to_CoilHeatingGas.is_initialized, "expected a gas backup coil for #{system.name}")
          assert_equal('NaturalGas', sup_htg_coil.to_CoilHeatingGas.get.fuelType,
                       "backup coil for #{system.name} should keep the original natural gas")
        else
          assert(sup_htg_coil.to_CoilHeatingElectric.is_initialized, "expected an electric resistance backup coil for #{system.name}")
        end

        htg_coil, curve_names = dx_heating_coil_and_capacity_curves(system, expected_heating_stages)
        assert_in_delta(expected_lockout_temp_c, htg_coil.minimumOutdoorDryBulbTemperatureforCompressorOperation, 0.01,
                        "compressor lockout for #{system.name} should be #{c[:lockout_arg]} in #{option_name}")
        assert(curve_names.all? { |n| expected_heating_cap_curves.include?(n) },
               "heating coil for #{system.name} uses #{curve_names}, expected #{expected_hprtu_scenario} curves #{expected_heating_cap_curves}")
      end
      assert_airflows_meet_min_oa(applied, "#{option_name} on #{c[:osm]}")
    end
  end

  # ##########################################################################
  # measure arguments and performance json format
  # ##########################################################################

  # ensure the test is matched to the measure inputs
  def test_number_of_arguments_and_argument_names
    announce_test('test_number_of_arguments_and_argument_names')
    measure = AddHeatPumpRtu.new
    model = OpenStudio::Model::Model.new

    arguments = measure.arguments(model)
    assert_equal(17, arguments.size)
    assert_equal('backup_ht_fuel_scheme', arguments[0].name)
    assert_equal('performance_oversizing_factor', arguments[1].name)
    assert_equal('htg_sizing_option', arguments[2].name)
    assert_equal('clg_oversizing_estimate', arguments[3].name)
    assert_equal('htg_to_clg_hp_ratio', arguments[4].name)
    assert_equal('hp_min_comp_lockout_temp_elec_backup_f', arguments[5].name)
    assert_equal('hp_min_comp_lockout_temp_gas_backup_f', arguments[6].name)
    assert_equal('hprtu_scenario', arguments[7].name)
    assert_equal('hr', arguments[8].name)
    assert_equal('dcv', arguments[9].name)
    assert_equal('econ', arguments[10].name)
    assert_equal('roof', arguments[11].name)
    assert_equal('window', arguments[12].name)
    assert_equal('sizing_run', arguments[13].name)
    assert_equal('debug_verbose', arguments[14].name)
    assert_equal('modify_setbacks', arguments[15].name)
    assert_equal('setback_value', arguments[16].name)

    # default lockout temperatures; electric backup allows the compressor to run much colder than gas backup,
    # where the furnace is intended to take over at a milder outdoor temperature
    assert_equal(0.0, arguments[5].defaultValueAsDouble)
    assert_equal(25.0, arguments[6].defaultValueAsDouble)
  end

  # ensure the format of lookup tables in the performance jsons
  def test_table_lookup_format
    announce_test('test_table_lookup_format')
    each_performance_json do |hash, file_path|
      puts("### checking json file: #{file_path}")
      data_point_ordering_check(hash)
    end
  end

  # ensure the format of biquadratic curves used in DX units
  def test_biquadratic_format
    announce_test('test_biquadratic_format')
    each_performance_json do |hash, file_path|
      biquadratic_format_check(hash, file_path)
    end
  end

  # ##########################################################################
  # upsizing algorithm
  # compares a regularly sized model against an upsized model in a cold region (upsizing applies)
  # and in a hot region (upsizing has no impact)
  # ##########################################################################

  def test_sizing_model_in_alaska
    sizing_summary_reference, _result, model = run_sizing_comparison('test_sizing_model_in_alaska', 'small_office_psz_not_hard_sized.osm',
                                                                     'USA_AK_Fairbanks.Intl.AP.702610_TMY3.epw', 'two_speed_standard_eff')
    verify_lookup_table_value(model, table_name: 'c_cap_high_T', ind1: 22.22, ind2: 29.44, dep: 1.1677)
    check_sizing_results_upsizing(model, sizing_summary_reference)
  end

  def test_sizing_model_in_hawaii
    sizing_summary_reference, _result, model = run_sizing_comparison('test_sizing_model_in_hawaii', 'small_office_psz_not_hard_sized.osm',
                                                                     'USA_HI_Honolulu.Intl.AP.911820_TMY3.epw', 'variable_speed_high_eff')
    check_sizing_results_no_upsizing(model, sizing_summary_reference)
  end

  # ##########################################################################
  # fully applicable models
  # checks that the measure runs successfully, applies the user-specified backup heating, removes gas heating coils,
  # creates multispeed coils with ascending stage capacities and flow rates within the E+ cfm/ton ranges,
  # and that the roof/window measure values are saved in the result only when those upgrades are selected
  # ##########################################################################

  def test_380_Small_Office_PSZ_Gas_2A
    run_hp_rtu_test('test_380_Small_Office_PSZ_Gas_2A', '380_Small_Office_PSZ_Gas_2A.osm', 'SC_Columbia_Metro_723100_12.epw',
                    { 'hprtu_scenario' => 'variable_speed_high_eff', 'roof' => true, 'window' => true },
                    roof_expected: true, window_expected: true)
  end

  def test_380_small_office_psz_gas_coil_7A
    run_hp_rtu_test('test_380_small_office_psz_gas_coil_7A', '380_small_office_psz_gas_coil_7A.osm', 'NE_Kearney_Muni_725526_16.epw',
                    { 'hprtu_scenario' => 'variable_speed_high_eff' },
                    roof_expected: false, window_expected: false)
  end

  def test_small_office_psz_not_hard_sized
    run_hp_rtu_test('test_small_office_psz_not_hard_sized', 'small_office_psz_not_hard_sized.osm', 'USA_AK_Fairbanks.Intl.AP.702610_TMY3.epw',
                    { 'hprtu_scenario' => 'variable_speed_high_eff', 'roof' => true },
                    roof_expected: true, window_expected: false)
  end

  def test_380_retail_psz_gas_6B
    run_hp_rtu_test('test_380_retail_psz_gas_6B', '380_retail_psz_gas_6B.osm', 'NE_Kearney_Muni_725526_16.epw',
                    { 'hprtu_scenario' => 'variable_speed_high_eff', 'window' => true },
                    roof_expected: false, window_expected: true)
  end

  # ##########################################################################
  # compressor lockout temperature by backup heat type
  # ##########################################################################

  # the dual fuel compressor lockout temperature applies when the backup heating coil is a gas furnace
  # the electric backup lockout is deliberately set to a different value so this test fails if the wrong argument is used
  # apply-only: the lockout and backup coil type do not depend on hard sizing, which test_380_small_office_psz_gas_coil_7A covers
  def test_gas_backup_lockout_7A
    osm_name = '380_small_office_psz_gas_coil_7A.osm'
    announce_test(osm_name)
    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path('NE_Kearney_Muni_725526_16.epw')
    measure = AddHeatPumpRtu.new
    model = load_model(osm_path)

    # a non-default gas backup lockout confirms the argument is actually read
    elec_backup_lockout_temp_f = 0.0
    gas_backup_lockout_temp_f = 30.0
    argument_map = build_argument_map(measure.arguments(model),
                                      'hprtu_scenario' => 'variable_speed_high_eff',
                                      'backup_ht_fuel_scheme' => 'match_original_primary_heating_fuel',
                                      'hp_min_comp_lockout_temp_elec_backup_f' => elec_backup_lockout_temp_f,
                                      'hp_min_comp_lockout_temp_gas_backup_f' => gas_backup_lockout_temp_f)

    # the original model heats with gas, so matching the original fuel gives gas backup coils
    # and the compressor should lock out at the gas backup temperature
    verify_backup_heat_and_lockout('test_gas_backup_lockout_7A', measure, argument_map, osm_path, epw_path,
                                   expect_gas_backup: true, expected_lockout_temp_f: gas_backup_lockout_temp_f)
  end

  # the gas backup lockout temperature is ignored when the backup heating coil is electric resistance,
  # even though the original model heats with gas
  # apply-only, like test_gas_backup_lockout_7A
  def test_elec_backup_lockout_7A
    osm_name = '380_small_office_psz_gas_coil_7A.osm'
    announce_test(osm_name)
    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path('NE_Kearney_Muni_725526_16.epw')
    measure = AddHeatPumpRtu.new
    model = load_model(osm_path)

    elec_backup_lockout_temp_f = 0.0
    gas_backup_lockout_temp_f = 30.0
    argument_map = build_argument_map(measure.arguments(model),
                                      'hprtu_scenario' => 'variable_speed_high_eff',
                                      'backup_ht_fuel_scheme' => 'electric_resistance_backup',
                                      'hp_min_comp_lockout_temp_elec_backup_f' => elec_backup_lockout_temp_f,
                                      'hp_min_comp_lockout_temp_gas_backup_f' => gas_backup_lockout_temp_f)

    # electric resistance backup was requested, so the electric lockout temperature applies
    verify_backup_heat_and_lockout('test_elec_backup_lockout_7A', measure, argument_map, osm_path, epw_path,
                                   expect_gas_backup: false, expected_lockout_temp_f: elec_backup_lockout_temp_f)
  end

  # ##########################################################################
  # partially applicable building types and cfm/ton checks
  # ##########################################################################

  # kitchens are skipped while the other zones get heat pump RTUs
  def test_380_full_service_restaurant_psz_gas_coil
    osm_name = '380_full_service_restaurant_psz_gas_coil.osm'
    announce_test(osm_name)
    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path('GA_ROBINS_AFB_722175_12.epw')
    measure = AddHeatPumpRtu.new
    model = load_model(osm_path)
    argument_map = build_argument_map(measure.arguments(model), 'hprtu_scenario' => 'variable_speed_high_eff')

    # kitchen unitary systems before the measure
    tz_kitchens, = model.getAirLoopHVACUnitarySystems.sort.partition { |unitary_sys| KITCHEN_NAME_WORDS.any? { |word| unitary_sys.name.to_s.include?(word) } }

    result = set_weather_and_apply_measure_and_run(__method__, measure, argument_map, osm_path, epw_path, run_model: false, apply: true)
    assert_equal('Success', result.value.valueName)
    model = load_model(model_output_path(__method__))

    # kitchen and non kitchen unitary systems after the measure
    tz_kitchens_final, tz_all_other_final = model.getAirLoopHVACUnitarySystems.sort.partition { |unitary_sys| KITCHEN_NAME_WORDS.any? { |word| unitary_sys.name.to_s.include?(word) } }

    # assert no changes to kitchen unitary systems
    assert_equal(tz_kitchens_final, tz_kitchens)

    # assert non kitchen spaces contain multispeed DX heating coils
    tz_all_other_final.each do |unitary_sys|
      assert(unitary_sys.heatingCoil.get.to_CoilHeatingDXMultiSpeed.is_initialized)
    end

    # assert kitchen spaces still contain gas coils
    tz_kitchens_final.each do |unitary_sys|
      assert(unitary_sys.heatingCoil.get.to_CoilHeatingGas.is_initialized)
    end

    verify_cfm_per_ton(model, result)
  end

  # dining air loops of the full service restaurant model; all six night cycle and are hard sized, and the measure
  # selects all six (the kitchen loops are skipped for their space type)
  def restaurant_dining_air_loops(model)
    model.getAirLoopHVACs.sort.select { |air_loop| air_loop.name.to_s.include?('Dining') }
  end

  # raise the minimum outdoor air flow of these air loops to 0.6 x their design supply air flow, above the measure's
  # 0.55 limit for night cycling units
  def make_high_oa(air_loops)
    air_loops.each do |air_loop|
      controller_oa = air_loop.airLoopHVACOutdoorAirSystem.get.getControllerOutdoorAir
      oa_flow_m3_per_s = 0.6 * air_loop.designSupplyAirFlowRate.get
      controller_oa.setMinimumOutdoorAirFlowRate(oa_flow_m3_per_s)
      max_oa = controller_oa.maximumOutdoorAirFlowRate
      controller_oa.setMaximumOutdoorAirFlowRate(oa_flow_m3_per_s) if max_oa.is_initialized && max_oa.get < oa_flow_m3_per_s
    end
  end

  # heating coil of the unitary system on this air loop, looked up by the air loop's name after the measure
  def unitary_heating_coil(model, air_loop_name)
    air_loop = model.getAirLoopHVACByName(air_loop_name).get
    unitary = air_loop.supplyComponents.map(&:to_AirLoopHVACUnitarySystem).find(&:is_initialized).get
    unitary.heatingCoil.get
  end

  # Every night cycling air loop above the outdoor air limit must be left out, whatever order the model lists the
  # air loops in. Four of the six dining loops are made high OA: four cannot sit among six places without two of them
  # next to each other, which is the case where removing items from a list while looping over it skips one.
  def test_380_full_service_restaurant_high_oa_night_cycling_loops_all_left_out
    osm_name = '380_full_service_restaurant_psz_gas_coil.osm'
    announce_test(__method__)
    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path('GA_ROBINS_AFB_722175_12.epw')
    measure = AddHeatPumpRtu.new
    model = load_model(osm_path)
    argument_map = build_argument_map(measure.arguments(model), 'hprtu_scenario' => 'two_speed_standard_eff')

    dining = restaurant_dining_air_loops(model)
    assert_equal(6, dining.size)
    high_oa_names = dining.first(4).map { |air_loop| air_loop.name.to_s }
    other_names = dining.last(2).map { |air_loop| air_loop.name.to_s }
    make_high_oa(dining.first(4))

    result = set_weather_and_apply_measure_and_run(__method__, measure, argument_map, osm_path, epw_path, run_model: false, model: model, apply: true)
    assert_equal('Success', result.value.valueName)

    # one warning for each high OA loop left out
    warnings = result.warnings.map(&:logMessage).select { |message| message.include?('night cycling operations') }
    assert_equal(4, warnings.size, warnings.join("\n"))

    model = load_model(model_output_path(__method__))
    high_oa_names.each do |name|
      assert(unitary_heating_coil(model, name).to_CoilHeatingGas.is_initialized, "#{name} should keep its gas coil")
    end
    other_names.each do |name|
      coil_type = unitary_heating_coil(model, name).iddObjectType.valueName.to_s
      assert(coil_type.include?('Heating_DX'), "#{name} should become a heat pump, has #{coil_type}")
    end
  end

  # with every selected air loop high OA and night cycling, nothing is left to convert
  def test_380_full_service_restaurant_all_dining_high_oa_night_cycling_not_applicable
    osm_name = '380_full_service_restaurant_psz_gas_coil.osm'
    announce_test(__method__)
    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path('GA_ROBINS_AFB_722175_12.epw')
    measure = AddHeatPumpRtu.new
    model = load_model(osm_path)
    argument_map = build_argument_map(measure.arguments(model), 'hprtu_scenario' => 'two_speed_standard_eff')

    make_high_oa(restaurant_dining_air_loops(model))

    set_weather_and_apply_measure_and_run(__method__, measure, argument_map, osm_path, epw_path, run_model: false, model: model, apply: true, expected_results: 'NA')
  end

  # cfm/ton check for the standard performance unit, with a lookup table value check
  def test_380_full_service_restaurant_psz_gas_coil_std_perf
    osm_name = '380_full_service_restaurant_psz_gas_coil.osm'
    announce_test(osm_name)
    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path('GA_ROBINS_AFB_722175_12.epw')
    measure = AddHeatPumpRtu.new
    model = load_model(osm_path)
    argument_map = build_argument_map(measure.arguments(model), 'hprtu_scenario' => 'two_speed_standard_eff')

    result = set_weather_and_apply_measure_and_run(__method__, measure, argument_map, osm_path, epw_path, run_model: false, apply: true)
    assert_equal('Success', result.value.valueName)
    model = load_model(model_output_path(__method__))

    verify_lookup_table_value(model, table_name: 'h_cap_T', ind1: 21.11, ind2: -17.78, dep: 0.3974)
    verify_cfm_per_ton(model, result)
  end

  # cfm/ton check for the upsized unit
  def test_380_full_service_restaurant_psz_gas_coil_upsizing
    osm_name = '380_full_service_restaurant_psz_gas_coil.osm'
    announce_test(osm_name)
    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path('GA_ROBINS_AFB_722175_12.epw')
    measure = AddHeatPumpRtu.new
    model = load_model(osm_path)
    argument_map = build_argument_map(measure.arguments(model),
                                      'sizing_run' => false, 'hprtu_scenario' => 'variable_speed_high_eff', 'performance_oversizing_factor' => 0.25)

    result = set_weather_and_apply_measure_and_run(__method__, measure, argument_map, osm_path, epw_path, run_model: false, apply: true)
    assert_equal('Success', result.value.valueName)
    model = load_model(model_output_path(__method__))

    verify_cfm_per_ton(model, result)
  end

  # cfm/ton check for the upsized advanced unit with a sizing run and an annual simulation
  def test_380_small_office_psz_gas_coil_7A_upsizing_adv
    osm_name = '380_small_office_psz_gas_coil_7A.osm'
    announce_test(osm_name)
    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path('USA_AK_Fairbanks.Intl.AP.702610_TMY3.epw')
    measure = AddHeatPumpRtu.new
    model = load_model(osm_path)
    argument_map = build_argument_map(measure.arguments(model),
                                      'sizing_run' => true, 'hprtu_scenario' => 'variable_speed_high_eff', 'debug_verbose' => true,
                                      'performance_oversizing_factor' => 0.25)

    result = set_weather_and_apply_measure_and_run(__method__, measure, argument_map, osm_path, epw_path, run_model: true)
    assert_equal('Success', result.value.valueName)
    model = load_model(model_output_path(__method__))

    verify_cfm_per_ton(model, result)
    assert_airflows_meet_min_oa(model, __method__)
    assert_oa_never_limited_by_mixed_air_flow(__method__)
    assert_oa_controller_sees_fan_airflow(model, __method__)
  end

  # cfm/ton check for the upsized standard unit with a sizing run and an annual simulation, with a lookup table value check
  def test_380_small_office_psz_gas_coil_7A_upsizing_std
    osm_name = '380_small_office_psz_gas_coil_7A.osm'
    announce_test(osm_name)
    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path('USA_AK_Fairbanks.Intl.AP.702610_TMY3.epw')
    measure = AddHeatPumpRtu.new
    model = load_model(osm_path)
    argument_map = build_argument_map(measure.arguments(model),
                                      'sizing_run' => true, 'hprtu_scenario' => 'two_speed_standard_eff', 'debug_verbose' => true,
                                      'performance_oversizing_factor' => 0.25)

    result = set_weather_and_apply_measure_and_run(__method__, measure, argument_map, osm_path, epw_path, run_model: true)
    assert_equal('Success', result.value.valueName)
    model = load_model(model_output_path(__method__))

    verify_lookup_table_value(model, table_name: 'c_eir_high_T', ind1: 22.22, ind2: 35.0, dep: 0.9438)
    verify_cfm_per_ton(model, result)
    assert_airflows_meet_min_oa(model, __method__)
    assert_oa_never_limited_by_mixed_air_flow(__method__)
    assert_oa_controller_sees_fan_airflow(model, __method__)
  end

  # ##########################################################################
  # non applicable HVAC systems register as NA
  # ##########################################################################

  def test_380_StripMall_Residential_AC_with_residential_forced_air_furnace_2A
    assert_measure_not_applicable(__method__, '380_StripMall_Residential AC with residential forced air furnace_2A.osm', 'TN_KNOXVILLE_723260_12.epw')
  end

  def test_380_warehouse_pvav_gas_boiler_reheat_2A
    assert_measure_not_applicable(__method__, '380_warehouse_pvav_gas_boiler_reheat_2A.osm', 'TN_KNOXVILLE_723260_12.epw',
                                  'hprtu_scenario' => 'variable_speed_high_eff')
  end

  def test_380_medium_office_doas_fan_coil_acc_boiler_3A
    assert_measure_not_applicable(__method__, '380_medium_office_doas_fan_coil_acc_boiler_3A.osm', 'TN_KNOXVILLE_723260_12.epw',
                                  'hprtu_scenario' => 'variable_speed_high_eff')
  end

  # ##########################################################################
  # existing ERVs
  # ##########################################################################

  # existing ERVs are not affected when the ERV argument is NOT toggled
  def test_380_full_service_restaurant_psz_gas_coil_single_erv_3A
    assert_existing_ervs_unchanged(__method__, '380_full_service_restaurant_psz_gas_coil_single_erv_3A.osm', 'SC_Columbia_Metro_723100_12.epw',
                                   'hprtu_scenario' => 'variable_speed_high_eff')
  end

  # existing ERVs are not affected when energy recovery IS requested on a building type that is excluded from it
  # (full service restaurants); the measure warns and leaves the ERVs in place
  def test_380_full_service_restaurant_psz_gas_coil_single_erv_3A_na
    result = assert_existing_ervs_unchanged(__method__, '380_full_service_restaurant_psz_gas_coil_single_erv_3A.osm', 'SC_Columbia_Metro_723100_12.epw',
                                            'hprtu_scenario' => 'variable_speed_high_eff', 'hr' => true)
    assert(result.warnings.any? { |w| w.logMessage.include?('not applicable for energy recovery') },
           'expected a warning that the building type is not applicable for energy recovery')
  end

  # ##########################################################################
  # heating setbacks
  # ##########################################################################

  # confirm that any heating setbacks are now 2F for square wave profiles
  def test_confirm_heating_setback_change_square_wave
    setback_val = 2.0
    setback_value_c = setback_val * 5 / 9
    model = apply_with_setback(__method__, 'Retail_PSZ-AC.osm', 'NE_Kearney_Muni_725526_16.epw', setback_val)

    assert_setback_deltas_within(heating_setpoint_profiles(model), setback_value_c, &:values)
  end

  # confirm that any heating setbacks are now 2F on a model whose Sunday profile has an optimum start ramp
  # (an intermediate setpoint step before the occupied setpoint), and check the ramp branch of the measure directly:
  # every step below the new minimum is raised to it and the occupied setpoint is untouched
  def test_confirm_heating_setback_change_opt_start
    setback_val = 2.0
    setback_value_c = setback_val * 5 / 9
    osm_name = 'Retail_PSZ-AC_updated_39_opt_start.osm'

    # ramp profiles in the input model have more than two unique values
    ramp_profiles_before = heating_setpoint_profiles(load_model(model_input_path(osm_name))).select { |p| p.values.uniq.size > 2 }
    refute_empty(ramp_profiles_before, 'expected the opt-start model to contain a heating setpoint profile with a ramp')

    model = apply_with_setback(__method__, osm_name, 'NE_Kearney_Muni_725526_16.epw', setback_val)
    profiles_after = heating_setpoint_profiles(model)
    assert_setback_deltas_within(profiles_after, setback_value_c, &:values)

    # the measure modifies the day schedules in place, so pair them by name
    ramp_profiles_before.each do |before|
      after = profiles_after.find { |p| p.name.to_s == before.name.to_s }
      refute_nil(after, "profile #{before.name} is missing after the measure")
      new_min = before.values.max - setback_value_c
      assert_in_delta(before.values.max, after.values.max, 1e-6, "occupied setpoint of #{before.name} should be untouched")
      assert_equal(before.values.size, after.values.size, "#{before.name} should keep its time steps")
      before.values.zip(after.values).each do |value_before, value_after|
        expected = [value_before, new_min].max
        assert_in_delta(expected, value_after, 1e-6, "#{before.name}: #{value_before} C should become #{expected} C")
      end
    end
  end

  # ##########################################################################
  # supply fan representation and backup fuel type
  # these cover behaviour that used to be shared across every hprtu_scenario: one variable-speed part-load curve,
  # one flat fan efficiency, and a backup coil that was always natural gas
  # each assertion pins a value to the source it comes from, so an edit that collapses the scenarios back together,
  # or that reintroduces a literal, fails here
  # ##########################################################################

  # data-only check of the fan_data records; runs in milliseconds so a bad curve in a json is caught immediately
  def test_fan_data_records_are_present_and_sane
    announce_test('test_fan_data_records_are_present_and_sane')
    SCENARIO_PERFORMANCE_JSON.each_key do |scenario|
      fd = fan_data_for(scenario)
      refute_nil(fd, "#{scenario}: no fan_data record in its performance json")

      assert(['two_speed', 'variable_speed'].include?(fd['fan_type']), "#{scenario}: fan_type #{fd['fan_type'].inspect} is not a recognised type")

      coeffs = fd['fan_power_coefficients']
      assert_equal(5, coeffs.size, "#{scenario}: expected 5 fan power coefficients")
      coeffs.each { |c| assert_kind_of(Numeric, c, "#{scenario}: non-numeric fan power coefficient") }

      # the curve must return design power at design flow or the fan is mis-scaled
      full = fan_power_at(coeffs, 1.0)
      assert_in_delta(1.0, full, 0.01, "#{scenario}: part-load curve gives #{full.round(4)} at full flow, expected 1.0")

      # power must not exceed design anywhere in the operating range, and must increase with flow; a curve that dips is a fitting error
      prev = nil
      (20..100).step(5) do |pct|
        x = pct / 100.0
        pwr = fan_power_at(coeffs, x)
        assert(pwr <= 1.02, "#{scenario}: power #{pwr.round(3)} exceeds design at flow #{x}")
        assert(pwr >= -0.01, "#{scenario}: negative power #{pwr.round(3)} at flow #{x}")
        assert(prev.nil? || pwr >= prev - 1e-6, "#{scenario}: power decreases between flow #{(x - 0.05).round(2)} and #{x}")
        prev = pwr
      end

      imp = fd['impeller_efficiency']
      assert(imp.is_a?(Numeric) && imp > 0.4 && imp < 0.85, "#{scenario}: impeller efficiency #{imp.inspect} is outside a plausible range")

      # each value should carry its provenance, so a reviewer can trace it
      refute_empty(fd['fan_power_coefficients_notes'].to_s, "#{scenario}: fan_power_coefficients has no source note")
      refute_empty(fd['impeller_efficiency_notes'].to_s, "#{scenario}: impeller_efficiency has no source note")
    end

    # a two-speed unit must not be given the variable-speed curve; compare at the 90.1 low-speed point, where the two differ most
    two = fan_data_for('two_speed_standard_eff')['fan_power_coefficients']
    var = fan_data_for('variable_speed_high_eff')['fan_power_coefficients']
    assert(fan_power_at(two, 0.66) > fan_power_at(var, 0.66) + 0.05,
           'two-speed and variable-speed fan curves are too close; they may have been collapsed')

    # 90.1 6.5.3.2.1 caps two-speed low-speed power at 40% of full-speed power
    assert_in_delta(0.401, fan_power_at(two, 0.66), 0.01, 'two-speed curve does not land on the 90.1 low-speed power point at 0.66 flow')
  end

  # data-only check of the rated COP regression records the measure falls back to when a json leaves the final rated COPs as false
  def test_rated_cop_regression_records
    announce_test('test_rated_cop_regression_records')
    measure = AddHeatPumpRtu.new
    w_per_ton = 3516.852842
    # rated COP at 3, 10 and 30 tons from the two lines each json holds, each held inside its own fitted capacity range:
    # two-speed (Carrier/Lennox, 2023 federal minimum), cooling 10.26-81.47 kW and heating 9.73-80.30 kW, and variable-speed
    # (the ten lab-tested Challenge units plus Daikin Rebel and NEXIO Max DVH, used by variable_speed_high_eff, cchpc_2027_spec and
    # cchpc_2027_typical), cooling 10.55-96.71 kW and heating 18.76-89.61 kW
    expected = {
      'two_speed_standard_eff' => { 'cooling' => [3.77192, 3.51737, 3.03857], 'heating' => [3.86802, 3.65872, 3.275] },
      'two_speed_lab_data' => { 'cooling' => [3.77192, 3.51737, 3.03857], 'heating' => [3.86802, 3.65872, 3.275] },
      'variable_speed_high_eff' => { 'cooling' => [4.03845, 3.89862, 3.54905], 'heating' => [3.97754, 3.84479, 3.40438] },
      'cchpc_2027_spec' => { 'cooling' => [4.03845, 3.89862, 3.54905], 'heating' => [3.97754, 3.84479, 3.40438] },
      'cchpc_2027_typical' => { 'cooling' => [4.03845, 3.89862, 3.54905], 'heating' => [3.97754, 3.84479, 3.40438] }
    }
    SCENARIO_PERFORMANCE_JSON.each_key do |scenario|
      table = scenario_json(scenario)['tables']['curves']['table']
      ['cooling', 'heating'].each do |mode|
        rec = table.find { |e| e['name'] == "rated_#{mode}_cop_regression" }
        refute_nil(rec, "#{scenario}: no rated_#{mode}_cop_regression record in its performance json")
        assert_equal('Linear', rec['form'], "#{scenario}: rated_#{mode}_cop_regression should be Linear")
        assert(rec['minimum_independent_variable_1'] < rec['maximum_independent_variable_1'],
               "#{scenario}: rated_#{mode}_cop_regression capacity limits are not in order")
        refute_empty(rec['notes'].to_s, "#{scenario}: rated_#{mode}_cop_regression has no source note")

        [3, 10, 30].zip(expected.fetch(scenario).fetch(mode)).each do |tons, cop|
          actual = measure.rated_cop_from_regression(tons * w_per_ton, rec)
          assert_in_delta(cop, actual, 1e-4, "#{scenario}: rated #{mode} COP at #{tons} tons is #{actual.round(5)}, expected #{cop}")
        end
      end
    end
  end

  # two-speed units cannot modulate continuously; the fan floor must come from the lowest stage flow fraction
  # in the scenario's staging data (0.59 in cooling), or the outdoor air ratio when that is higher
  def test_fan_two_speed_standard_eff
    test_name = 'test_fan_two_speed_standard_eff'
    announce_test(test_name)
    _model, fans = apply_and_get_supply_fans(test_name, '380_small_office_psz_gas_coil_7A.osm', 'NE_Kearney_Muni_725526_16.epw', 'two_speed_standard_eff')
    refute_empty(fans, 'no variable volume supply fans were created')

    fan_data = fan_data_for('two_speed_standard_eff')
    fans.each do |fan|
      label = "two_speed_standard_eff #{fan.name}"
      assert_fan_coefficients(fan, fan_data['fan_power_coefficients'], label)
      assert_efficiency_from_standards(fan, fan_data['impeller_efficiency'], label)
      # the cfm/ton guard moved the realised lowest stage of this model to 0.50; the floor must still be the specified 0.59
      assert_fan_min_flow_at_least_specified(fan, 'two_speed_standard_eff', 0.59, label)

      # power at the low stage should land on the 90.1 code point, not below it
      power_at_low = fan_power_at(fan_data['fan_power_coefficients'], 0.66)
      assert_in_delta(0.401, power_at_low, 0.005, "#{label}: power at 0.66 flow is #{power_at_low.round(4)}, expected the 90.1 point 0.401")
    end
  end

  # variable-speed units get the 90.1 Single Zone VAV curve and can turn down to the 0.3 minimum_flow_fraction in their fan_data
  def test_fan_variable_speed_high_eff
    test_name = 'test_fan_variable_speed_high_eff'
    announce_test(test_name)
    model, fans = apply_and_get_supply_fans(test_name, '380_small_office_psz_gas_coil_7A.osm', 'NE_Kearney_Muni_725526_16.epw', 'variable_speed_high_eff')
    refute_empty(fans, 'no variable volume supply fans were created')

    fan_data = fan_data_for('variable_speed_high_eff')
    fans.each do |fan|
      label = "variable_speed_high_eff #{fan.name}"
      assert_fan_coefficients(fan, fan_data['fan_power_coefficients'], label)
      assert_efficiency_from_standards(fan, fan_data['impeller_efficiency'], label)
      assert_fan_min_flow_at_least_specified(fan, 'variable_speed_high_eff', 0.3, label)

      # the fan floor is the no-load airflow fraction (0.3, or the minimum OA ratio when higher), not the 0.40 lowest compressor stage,
      # so fan power follows the airflow all the way down
      unitary = model.getAirLoopHVACUnitarySystems.find { |us| us.supplyFan.is_initialized && us.supplyFan.get.handle == fan.handle }
      no_load_flow = unwrap_optional(unitary.supplyAirFlowRateWhenNoCoolingorHeatingisRequired)
      design_flow = unwrap_optional(unitary.airLoopHVAC.get.designSupplyAirFlowRate)
      assert_in_delta(no_load_flow / design_flow, unwrap_optional(fan.fanPowerMinimumFlowFraction), 1e-6,
                      "#{label}: fan power minimum flow fraction is not the no-load airflow fraction #{(no_load_flow / design_flow).round(4)}")

      # the variable-speed advantage must come from the part-load curve, not from an efficiency uplift:
      # the impeller is held at the openstudio-standards value for every scenario, so at design flow all these fans draw the same power
      vs_coeffs = fan_data['fan_power_coefficients']
      ts_coeffs = fan_data_for('two_speed_standard_eff')['fan_power_coefficients']
      assert(fan_power_at(vs_coeffs, 0.5) < fan_power_at(ts_coeffs, 0.5) - 0.02,
             "#{label}: variable-speed power at half flow #{fan_power_at(vs_coeffs, 0.5).round(4)} is not " \
             "meaningfully below two-speed #{fan_power_at(ts_coeffs, 0.5).round(4)}")
    end
    # guard that the 0.3 reaches the fan: before 2026-10-28 every fan here was floored at the 0.40 lowest stage
    assert(fans.any? { |fan| unwrap_optional(fan.fanPowerMinimumFlowFraction) < 0.40 - 1e-6 },
           'no variable_speed_high_eff fan is floored below 0.40; the fan_data minimum_flow_fraction is not reaching the fan')
  end

  # regression guard: the two scenarios must not share a fan representation
  def test_fan_scenarios_are_differentiated
    announce_test('test_fan_scenarios_are_differentiated')
    _m1, two_speed = apply_and_get_supply_fans('test_fan_diff_two_speed', '380_small_office_psz_gas_coil_7A.osm', 'NE_Kearney_Muni_725526_16.epw', 'two_speed_standard_eff')
    _m2, var_speed = apply_and_get_supply_fans('test_fan_diff_var_speed', '380_small_office_psz_gas_coil_7A.osm', 'NE_Kearney_Muni_725526_16.epw', 'variable_speed_high_eff')
    refute_empty(two_speed)
    refute_empty(var_speed)
    assert_equal(two_speed.size, var_speed.size, 'the scenarios should create the same number of supply fans')

    # compare fan by fan: the fans are named after their air loops, which are the same in both scenarios, and the motor
    # efficiency bin varies by air loop (larger zones get a bigger motor), so comparing by position in an unordered list is not valid
    two_speed_by_name = two_speed.to_h { |fan| [fan.name.to_s, fan] }
    var_speed.each do |vs|
      ts = two_speed_by_name[vs.name.to_s]
      refute_nil(ts, "no two-speed fan named #{vs.name}")

      refute_in_delta(unwrap_optional(ts.fanPowerCoefficient4), unwrap_optional(vs.fanPowerCoefficient4), 1e-6,
                      "#{vs.name}: two-speed and variable-speed scenarios share a part-load curve")
      # deliberately EQUAL, not better: openstudio-standards does not distinguish fan types, and no source was found for a higher
      # impeller on a variable-speed wheel, so the scenarios share one impeller and the advantage rests on the curve and the turndown floor
      assert_in_delta(ts.fanEfficiency, vs.fanEfficiency, 1e-6,
                      "#{vs.name}: the scenarios should share an impeller efficiency; two-speed #{ts.fanEfficiency} vs variable-speed #{vs.fanEfficiency}")
      assert(unwrap_optional(vs.fanPowerMinimumFlowFraction) <= unwrap_optional(ts.fanPowerMinimumFlowFraction) + 1e-6,
             "#{vs.name}: variable speed should turn down at least as far as two-speed")

      # static pressure is a property of the duct system, not the equipment, and must be identical between scenarios and unchanged from the original fan
      assert_in_delta(ts.pressureRise, vs.pressureRise, 1e-6, "#{vs.name}: static pressure should not differ between scenarios")
    end
  end

  # the minimum outdoor air (OA) wins over the json's minimum airflow (minimum_flow_fraction: 0.3 variable speed, 0.40 two-speed)
  # the restaurant's OA is up to about half its design airflow, so its no-load airflow and fan power floor must come out at the OA ratio
  # the measure's OA ratio is OA / heating design airflow but is applied to the loop design airflow (the larger of heating and cooling),
  # so the floor is at least the OA flow; the debug_verbose fan summary line gives each air loop's ratio
  def test_min_oa_overrides_min_airflow
    announce_test('test_min_oa_overrides_min_airflow')
    osm_path = model_input_path('380_full_service_restaurant_psz_gas_coil.osm')
    epw_path = epw_input_path('GA_ROBINS_AFB_722175_12.epw')
    ['variable_speed_high_eff', 'cchpc_2027_spec', 'cchpc_2027_typical', 'two_speed_standard_eff'].each do |scenario|
      test_name = "test_min_oa_overrides_min_airflow_#{scenario}"
      measure = AddHeatPumpRtu.new
      argument_map = build_argument_map(measure.arguments(load_model(osm_path)), 'hprtu_scenario' => scenario, 'debug_verbose' => true)
      result = set_weather_and_apply_measure_and_run(test_name, measure, argument_map, osm_path, epw_path, run_model: false, apply: true)
      output_model = load_model(model_output_path(test_name))
      rtus = assert_airflows_meet_min_oa(output_model, scenario)
      assert_counts_stored_on_building(output_model, result, scenario)

      fan_data = fan_data_for(scenario)
      min_flow = fan_data['minimum_flow_fraction']
      summaries = fan_summaries(result)
      oa_wins = 0
      rtus.each do |rtu|
        label = "#{scenario} #{rtu[:air_loop]}"
        summary = summaries[rtu[:air_loop]]
        refute_nil(summary, "#{label}: no fan summary line")
        assert_in_delta(min_flow, summary['min_flow'].to_f, 1e-6, "#{label}: the measure did not use the json's minimum_flow_fraction")
        oa_ratio = summary['min_oa_ratio'].to_f
        expected_floor = [oa_ratio, min_flow].max

        # the heating design airflow is no larger than the loop design airflow, so the measure's ratio is at least the model's OA / design
        assert(oa_ratio >= (rtu[:oa] / rtu[:design]) - 1e-3,
               "#{label}: OA ratio #{oa_ratio} is below the model's OA / design airflow #{(rtu[:oa] / rtu[:design]).round(4)}")
        assert_in_delta(expected_floor, rtu[:no_load] / rtu[:design], 1e-3,
                        "#{label}: no-load airflow fraction should be the larger of the OA ratio #{oa_ratio} and the minimum airflow #{min_flow}")
        if fan_data['fan_type'] == 'variable_speed'
          assert_in_delta(expected_floor, rtu[:fan_floor], 1e-3,
                          "#{label}: fan power floor should be the larger of the OA ratio #{oa_ratio} and the minimum airflow #{min_flow}")
        else
          assert(rtu[:fan_floor] >= oa_ratio - 1e-3, "#{label}: fan power floor #{rtu[:fan_floor].round(4)} is below the OA ratio #{oa_ratio}")
        end
        oa_wins += 1 if oa_ratio > min_flow + 0.01
      end
      assert(oa_wins.positive?, "#{scenario}: no RTU has an OA ratio above the minimum airflow #{min_flow}, so OA winning is not tested")

      # the counts reported for the ComStock results: OA holds no stage outside the cfm/ton limits here
      # (the CCHP heating stages above the rated one can be out of range for other reasons, so the total is not checked)
      values = result.stepValues.to_h { |v| [v.name, v.valueAsVariant.to_s] }
      assert_equal(rtus.size.to_s, values['hprtu_air_loops_replaced'], "#{scenario}: replaced air loop count")
      refute_nil(values['hprtu_air_loops_outside_cfm_per_ton'], "#{scenario}: no count of air loops outside the cfm/ton limits")
      assert_equal('0', values['hprtu_air_loops_outside_cfm_per_ton_min_oa'], "#{scenario}: air loops held outside the cfm/ton limits by OA")
      refute_nil(values['hprtu_air_loops_with_removed_stages'], "#{scenario}: no count of air loops with removed stages")
      refute_nil(values['hprtu_air_loops_with_removed_stages_min_oa'], "#{scenario}: no count of air loops with stages removed due to OA")
    end
  end

  # a lower stage whose cfm/ton is too high may be cut to 450 cfm/ton, but never below the minimum OA flow
  # the minimum airflow ratio is OA / heating design airflow while the cooling cut is judged against the cooling design airflow,
  # so this checks the case where the heating design airflow is the larger: heating 1.0, cooling 0.8, OA 0.5 m3/s, json minimum 0.3,
  # cooling rated at 400 cfm/ton; stage 1 (half the rated capacity) starts at the 0.5 m3/s floor, which is above 450 cfm/ton
  def test_stage_cut_keeps_min_oa_airflow
    announce_test('test_stage_cut_keeps_min_oa_airflow')
    measure = AddHeatPumpRtu.new
    runner = OpenStudio::Measure::OSRunner.new(OpenStudio::WorkflowJSON.new)
    heating_airflow = 1.0
    cooling_airflow = 0.8
    oa_flow = 0.5
    min_airflow_ratio = [oa_flow / heating_airflow, 0.3].max
    min_airflow = min_airflow_ratio * [heating_airflow, cooling_airflow].max
    rated_cooling_cap = cooling_airflow / measure.cfm_per_ton_to_m_3_per_sec_watts(400)

    stage_cap_fractions = { 1 => 0.5, 2 => 0.65, 3 => 0.8, 4 => 1.0 }
    stage_flow_fractions = { 1 => 0.3, 2 => 0.5, 3 => 0.75, 4 => 1.0 }
    stage_flows = stage_flow_fractions.transform_values { |ratio| [ratio * cooling_airflow, min_airflow].max }
    stage_flows, = measure.adjust_cfm_per_ton_per_limits(stage_cap_fractions, stage_flows, stage_flow_fractions, rated_cooling_cap, 4,
                                                         cooling_airflow, min_airflow_ratio, oa_flow, nil, 'cooling', runner, false)
    stage_flows.each do |stage, flow|
      next if flow == false

      assert(flow >= oa_flow - 1e-9, "cooling stage #{stage} airflow #{flow.round(4)} m3/s is below the minimum OA flow #{oa_flow} m3/s")
    end
  end

  # when OA holds a lower stage above 450 cfm/ton, its capacity is raised; the allowance (65% of the way to the next stage) and
  # the capacity needed for 450 cfm/ton must both be fractions of the same capacity, also when the rated stage's fraction isn't 1
  # typical heating fractions (rated stage 2 at 0.901), so stage 1 may grow from 0.4838 to 0.4838 + 0.65 * (0.901 - 0.4838) = 0.755:
  # needing 0.711 raises stage 1 to exactly 450 cfm/ton; needing 0.80 is past the allowance, so it is set to 0.755 and left above 450
  def test_raised_stage_capacity_uses_one_capacity_basis
    announce_test('test_raised_stage_capacity_uses_one_capacity_basis')
    measure = AddHeatPumpRtu.new
    runner = OpenStudio::Measure::OSRunner.new(OpenStudio::WorkflowJSON.new)
    design_airflow = 1.0
    rated_heating_cap = design_airflow / measure.cfm_per_ton_to_m_3_per_sec_watts(400)
    max_m_3_per_s_per_w = measure.cfm_per_ton_to_m_3_per_sec_watts(AddHeatPumpRtu::CFM_PER_TON_MAX_RATED)
    allowance = 0.4838 + ((0.901 - 0.4838) * 0.65)

    { 0.711 => [0.711, 450], 0.80 => [allowance, 0.80 / allowance * 450] }.each do |needed_fraction, (expected_fraction, expected_cfm_per_ton)|
      stage_cap_fractions = { 1 => 0.4838, 2 => 0.901, 3 => 1.2179, 4 => 1.525 }
      stage_flow_fractions = { 1 => 0.3, 2 => 1.0, 3 => 1.0, 4 => 1.0 }
      # stage 1 is held at the OA flow, so its airflow can't be cut
      oa_flow = needed_fraction * rated_heating_cap * max_m_3_per_s_per_w
      stage_flows = stage_flow_fractions.transform_values { |ratio| [ratio * design_airflow, oa_flow].max }
      _, stage_caps, _, new_cap_fractions, = measure.adjust_cfm_per_ton_per_limits(stage_cap_fractions, stage_flows, stage_flow_fractions,
                                                                                   rated_heating_cap, 2, design_airflow, oa_flow / design_airflow,
                                                                                   oa_flow, nil, 'heating', runner, false)
      label = "needing #{needed_fraction} of the base capacity"
      assert_in_delta(expected_fraction * rated_heating_cap, stage_caps[1], 1e-6 * rated_heating_cap, "#{label}: stage 1 capacity")
      assert_in_delta(expected_fraction, new_cap_fractions[1], 1e-9, "#{label}: stored stage 1 capacity fraction")
      cfm_per_ton = measure.m_3_per_sec_watts_to_cfm_per_ton(stage_flows[1] / stage_caps[1])
      assert_in_delta(expected_cfm_per_ton, cfm_per_ton, 0.01, "#{label}: stage 1 cfm/ton")
      [2, 3, 4].each { |stage| assert_in_delta(stage_cap_fractions[stage] * rated_heating_cap, stage_caps[stage], 1e-6, "#{label}: stage #{stage} capacity") }
    end
  end

  # with OA at 80% or 95% of the design airflow, the lower stages can't be cut to the maximum cfm/ton, so stages are removed;
  # at 95% the stage below the rated one also can't be raised enough, so it is held at the OA flow above the maximum cfm/ton
  # OA still wins (every airflow at least the OA flow), and the measure warns about and counts both kinds of air loop
  def test_min_oa_held_stage_is_counted
    announce_test('test_min_oa_held_stage_is_counted')
    osm_path = model_input_path('380_small_office_psz_gas_coil_7A.osm')
    epw_path = epw_input_path('NE_Kearney_Muni_725526_16.epw')
    { 0.8 => false, 0.95 => true }.each do |oa_fraction, expect_held|
      test_name = "test_min_oa_held_stage_is_counted_#{(oa_fraction * 100).round}pct"
      model = load_model(osm_path)
      model.getAirLoopHVACs.each do |air_loop_hvac|
        design_flow = unwrap_optional(air_loop_hvac.designSupplyAirFlowRate) || unwrap_optional(air_loop_hvac.autosizedDesignSupplyAirFlowRate)
        air_loop_hvac.airLoopHVACOutdoorAirSystem.get.getControllerOutdoorAir.setMinimumOutdoorAirFlowRate(oa_fraction * design_flow)
      end
      measure = AddHeatPumpRtu.new
      argument_map = build_argument_map(measure.arguments(model), 'hprtu_scenario' => 'variable_speed_high_eff')
      result = set_weather_and_apply_measure_and_run(test_name, measure, argument_map, osm_path, epw_path, run_model: false, apply: true, model: model)
      output_model = load_model(model_output_path(test_name))
      rtus = assert_airflows_meet_min_oa(output_model, test_name)
      assert_counts_stored_on_building(output_model, result, test_name)
      values = result.stepValues.to_h { |v| [v.name, v.valueAsVariant.to_s.to_i] }
      warnings = result.warnings.map(&:logMessage)

      # every unit loses stages to OA
      assert_equal(rtus.size, values['hprtu_air_loops_with_removed_stages_min_oa'], "#{test_name}: air loops with stages removed due to OA")
      assert_equal(rtus.size, values['hprtu_air_loops_with_removed_stages'], "#{test_name}: air loops with stages removed")
      assert_equal(rtus.size, warnings.count { |w| w.include?(' removed, above ') }, "#{test_name}: one removal warning per air loop")

      held = values['hprtu_air_loops_outside_cfm_per_ton_min_oa']
      if expect_held
        assert(held.positive?, "#{test_name}: no air loop counted as held outside the cfm/ton limits by OA")
      else
        assert_equal(0, held, "#{test_name}: at 80% OA the remaining stages should be inside the cfm/ton limits")
      end
      assert(held <= values['hprtu_air_loops_outside_cfm_per_ton'], "#{test_name}: more OA-held air loops than air loops outside the limits")
      assert_equal(held, warnings.count { |w| w.include?('(held at the minimum OA flow)') }, "#{test_name}: one warning per OA-held air loop")
    end
  end

  # the measure warns about and counts stages left outside the cfm/ton limits (the minimum OA flow wins over them)
  def test_stages_outside_cfm_per_ton_limits
    announce_test('test_stages_outside_cfm_per_ton_limits')
    measure = AddHeatPumpRtu.new
    cap_w = 10_000.0
    flow_at = ->(cfm_per_ton) { measure.cfm_per_ton_to_m_3_per_sec_watts(cfm_per_ton) * cap_w }
    stage_flows = { 1 => flow_at.call(600), 2 => false, 3 => flow_at.call(450), 4 => flow_at.call(250) }
    stage_caps = { 1 => cap_w, 2 => false, 3 => cap_w, 4 => cap_w }
    out_of_range = measure.stages_outside_cfm_per_ton_limits(stage_flows, stage_caps)
    assert_equal([1, 4], out_of_range.map(&:first), 'stages 1 (600 cfm/ton) and 4 (250 cfm/ton) are out of range; 2 is removed, 3 is at the limit')
    assert_in_delta(600, out_of_range.first.last, 1e-6)
  end

  # a backup coil matching the original fuel must burn the building's original fuel; fuel oil and propane coils are
  # CoilHeatingGas objects distinguished only by a fuelType field, so they were previously all rebuilt as natural gas
  def test_backup_coil_matches_original_fuel
    announce_test('test_backup_coil_matches_original_fuel')
    ['FuelOilNo2', 'Propane', 'NaturalGas'].each do |fuel|
      test_name = "test_backup_fuel_#{fuel}"
      osm_path = model_input_path('380_small_office_psz_gas_coil_7A.osm')
      epw_path = epw_input_path('NE_Kearney_Muni_725526_16.epw')

      # restate the original model as burning this fuel
      model = load_model(osm_path)
      coils = model.getCoilHeatingGass
      refute_empty(coils, 'test model has no gas heating coils to relabel')
      coils.each { |c| c.setFuelType(fuel) }

      measure = AddHeatPumpRtu.new
      argument_map = build_argument_map(measure.arguments(model),
                                        'hprtu_scenario' => 'two_speed_standard_eff', 'backup_ht_fuel_scheme' => 'match_original_primary_heating_fuel')

      set_weather_and_apply_measure_and_run(test_name, measure, argument_map, osm_path, epw_path, run_model: false, apply: true, model: model)
      applied = load_model(model_output_path(test_name))
      backup_coils = applied.getCoilHeatingGass
      refute_empty(backup_coils, "no backup gas-type coil was created for original fuel #{fuel}")
      backup_coils.each do |c|
        assert_equal(fuel, c.fuelType, "backup coil #{c.name} burns #{c.fuelType} but the original equipment burned #{fuel}")
      end
    end
  end

  # dual fuel backup is always a natural gas coil, regardless of the original heating fuel,
  # and the gas backup compressor lockout temperature is used
  def test_dual_fuel_backup_is_natural_gas
    announce_test('test_dual_fuel_backup_is_natural_gas')
    gas_backup_lockout_temp_f = 30.0
    cases = [
      { name: 'FuelOilNo2', osm: '380_small_office_psz_gas_coil_7A.osm', relabel_fuel: 'FuelOilNo2' },
      { name: 'Propane', osm: '380_small_office_psz_gas_coil_7A.osm', relabel_fuel: 'Propane' },
      { name: 'electric', osm: '310_PSZ-AC with electric coil.osm', relabel_fuel: nil }
    ]
    cases.each do |c|
      test_name = "test_dual_fuel_backup_#{c[:name]}"
      osm_path = model_input_path(c[:osm])
      epw_path = epw_input_path('NE_Kearney_Muni_725526_16.epw')

      model = load_model(osm_path)
      model.getCoilHeatingGass.each { |coil| coil.setFuelType(c[:relabel_fuel]) } unless c[:relabel_fuel].nil?

      measure = AddHeatPumpRtu.new
      argument_map = build_argument_map(measure.arguments(model),
                                        'hprtu_scenario' => 'two_speed_standard_eff',
                                        'backup_ht_fuel_scheme' => 'dual_fuel_gas_furnace_backup',
                                        'hp_min_comp_lockout_temp_elec_backup_f' => 0.0,
                                        'hp_min_comp_lockout_temp_gas_backup_f' => gas_backup_lockout_temp_f)

      # dual fuel always gives a natural gas backup coil and the gas backup lockout, whatever the original fuel
      verify_backup_heat_and_lockout(test_name, measure, argument_map, osm_path, epw_path,
                                     model: model, expect_gas_backup: true, expected_lockout_temp_f: gas_backup_lockout_temp_f,
                                     expected_backup_fuel_type: 'NaturalGas')
    end
  end

  # give one unit of the model an electric resistance heating coil of the same capacity in place of its fuel-burning
  # one, as comstock-typical does for an extreme-load zone in a fuel-heated building
  # @return [String] name of the air loop whose heating is now electric
  def make_one_air_loop_electric(model)
    unitary = model.getAirLoopHVACUnitarySystems.min_by { |u| u.name.to_s }
    fuel_coil = unitary.heatingCoil.get.to_CoilHeatingGas.get
    elec_coil = OpenStudio::Model::CoilHeatingElectric.new(model)
    elec_coil.setName("#{unitary.name} Electric Htg Coil")
    elec_coil.setNominalCapacity(fuel_coil.nominalCapacity.get)
    unitary.setHeatingCoil(elec_coil)
    fuel_coil.remove
    unitary.airLoopHVAC.get.name.to_s
  end

  # apply original fuel backup to the gas small office relabelled to burn the given fuel, with one unit switched to
  # electric heat, and check every new RTU against its own original heating: the electric unit gets electric resistance
  # backup at the electric backup lockout, every other unit a backup burning the original fuel at the fuel backup lockout
  def verify_orig_fuel_backup_per_air_loop(test_name, fuel)
    announce_test(test_name)
    osm_path = model_input_path('380_small_office_psz_gas_coil_7A.osm')
    epw_path = epw_input_path('NE_Kearney_Muni_725526_16.epw')
    model = load_model(osm_path)
    model.getCoilHeatingGass.each { |coil| coil.setFuelType(fuel) }
    electric_loop_name = make_one_air_loop_electric(model)

    # different lockouts, so a unit given the wrong one fails
    elec_backup_lockout_temp_f = 0.0
    fuel_backup_lockout_temp_f = 30.0
    measure = AddHeatPumpRtu.new
    argument_map = build_argument_map(measure.arguments(model),
                                      'hprtu_scenario' => 'two_speed_standard_eff',
                                      'backup_ht_fuel_scheme' => 'match_original_primary_heating_fuel',
                                      'hp_min_comp_lockout_temp_elec_backup_f' => elec_backup_lockout_temp_f,
                                      'hp_min_comp_lockout_temp_gas_backup_f' => fuel_backup_lockout_temp_f)
    result = set_weather_and_apply_measure_and_run(test_name, measure, argument_map, osm_path, epw_path, run_model: false, apply: true, model: model)
    refute(result.warnings.any? { |w| w.logMessage.include?('Could not determine the original') },
           "#{test_name}: a unit fell back to a default backup instead of matching its own original heating")

    applied = load_model(model_output_path(test_name))
    unitary_systems = applied.getAirLoopHVACUnitarySystems
    assert_equal(18, unitary_systems.size, "#{test_name}: every unit of the small office should be replaced")
    unitary_systems.each do |system|
      loop_name = system.airLoopHVAC.get.name.to_s
      sup_htg_coil = system.supplementalHeatingCoil.get
      if loop_name == electric_loop_name
        expected_lockout_temp_f = elec_backup_lockout_temp_f
        assert(sup_htg_coil.to_CoilHeatingElectric.is_initialized, "the electric unit #{loop_name} should get electric resistance backup")
      else
        expected_lockout_temp_f = fuel_backup_lockout_temp_f
        assert(sup_htg_coil.to_CoilHeatingGas.is_initialized, "the fuel-burning unit #{loop_name} should get a fuel backup coil")
        assert_equal(fuel, sup_htg_coil.to_CoilHeatingGas.get.fuelType, "backup coil for #{loop_name} should burn #{fuel}")
      end
      htg_coil = system.heatingCoil.get
      htg_coil = htg_coil.to_CoilHeatingDXMultiSpeed.is_initialized ? htg_coil.to_CoilHeatingDXMultiSpeed.get : htg_coil.to_CoilHeatingDXSingleSpeed.get
      assert_in_delta(OpenStudio.convert(expected_lockout_temp_f, 'F', 'C').get, htg_coil.minimumOutdoorDryBulbTemperatureforCompressorOperation, 0.01,
                      "compressor lockout for #{loop_name} should be #{expected_lockout_temp_f}F")
    end

    # one electric backup, and no fuel other than the original one; a propane building gets no natural gas
    assert_equal(1, unitary_systems.count { |s| s.supplementalHeatingCoil.get.to_CoilHeatingElectric.is_initialized })
    assert_equal([fuel], applied.getCoilHeatingGass.map(&:fuelType).uniq, "#{test_name}: backup coils should burn only #{fuel}")
  end

  # a gas-heated building with one electric unit: the electric unit gets electric resistance backup at the electric
  # backup lockout and the gas units keep natural gas at the fuel backup lockout
  def test_orig_fuel_backup_per_air_loop_gas_and_electric
    verify_orig_fuel_backup_per_air_loop('test_orig_fuel_backup_per_air_loop_gas_and_electric', 'NaturalGas')
  end

  # a propane building with one electric unit: no unit is given natural gas, and the electric unit gets electric
  # resistance
  def test_orig_fuel_backup_per_air_loop_propane_and_electric
    verify_orig_fuel_backup_per_air_loop('test_orig_fuel_backup_per_air_loop_propane_and_electric', 'Propane')
  end

  # ##########################################################################
  # original fuel options lookup rows (scenarios 1 to 3)
  # ##########################################################################

  # 2026 R1 standard performance RTU with original fuel backup: a fuel backup at a 30F lockout in a gas-heated building,
  # electric resistance backup at a 0F lockout in an all-electric one, and the single stage two_speed_standard_eff heating curve
  def test_orig_fuel_backup_std_perf_gas_lockout_30F_option
    verify_orig_fuel_options_lookup_row('test_orig_fuel_backup_std_perf_gas_lockout_30F_option', 'orig_fuel_backup_std_perf_gas_lockout_30F',
                                        'two_speed_standard_eff', 1, ['h_cap_T'])
  end

  # 2026 R1 CCHPC challenge spec RTU with original fuel backup: a -10F lockout with either backup and the four
  # cchpc_2027_spec heating stages
  def test_orig_fuel_backup_cchpc_spec_lockout_neg10F_option
    verify_orig_fuel_options_lookup_row('test_orig_fuel_backup_cchpc_spec_lockout_neg10F_option', 'orig_fuel_backup_cchpc_spec_lockout_neg10F',
                                        'cchpc_2027_spec', 4, ['h_cap_low', 'h_cap_medium', 'h_cap_high', 'h_cap_boost'])
  end

  # 2026 R1 CCHPC typical RTU with original fuel backup: a -10F lockout with either backup and the four
  # cchpc_2027_typical heating stages
  def test_orig_fuel_backup_cchpc_typical_lockout_neg10F_option
    test_name = 'test_orig_fuel_backup_cchpc_typical_lockout_neg10F_option'
    verify_orig_fuel_options_lookup_row(test_name, 'orig_fuel_backup_cchpc_typical_lockout_neg10F',
                                        'cchpc_2027_typical', 4, ['h_cap_low', 'h_cap_medium', 'h_cap_high', 'h_cap_boost'])

    # the spec and typical jsons share curve names, so check that the boost stage's
    # table holds the typical json's values, in the order the measure sorts them
    rec = scenario_json('cchpc_2027_typical')['tables']['curves']['table'].find { |e| e['name'] == 'h_cap_boost' }
    expected = rec.select { |k, _v| k.include?('data_point') }.values.map { |v| v.split(',').map(&:to_f) }.sort.map(&:last)
    ['gas', 'elec'].each do |model_case|
      applied = load_model(model_output_path("#{test_name}_#{model_case}"))
      applied.getAirLoopHVACUnitarySystems.each do |system|
        boost = system.heatingCoil.get.to_CoilHeatingDXMultiSpeed.get.stages.last
        actual = boost.heatingCapacityFunctionofTemperatureCurve.to_TableLookup.get.outputValues
        assert_equal(expected.size, actual.size, "boost heating table size for #{system.name}")
        expected.zip(actual).each { |e, a| assert_in_delta(e, a, 1e-6, "boost heating table for #{system.name} is not the typical json's") }
      end
    end
  end

  # 2026 R1 standard performance RTU with roof insulation or new windows: the rows keep the baseline's hard-sized
  # equipment, as the measure documentation describes (sizing constant from baseline to measure case). With a sizing
  # run, the hard-sized capacities stayed while the heating airflow came from the upgraded building's sizing run.
  # The rows differ from the earlier sizing-run rows only in sizing_run. Lookup only, no simulation.
  def test_envelope_rows_keep_baseline_sizing
    announce_test('test_envelope_rows_keep_baseline_sizing')
    measure = AddHeatPumpRtu.new
    model = OpenStudio::Model::Model.new
    { 'standard_performance_w_roof_baseline_sizing' => 'standard_performance_w_roof',
      'standard_performance_w_window_baseline_sizing' => 'standard_performance_w_window' }.each do |new_name, old_name|
      new_args = options_lookup_args_for(new_name)
      old_args = options_lookup_args_for(old_name)
      assert_equal('false', new_args['sizing_run'], "#{new_name} must not request a sizing run")
      assert_equal(old_args.merge('sizing_run' => 'false'), new_args, "#{new_name} differs from #{old_name} beyond sizing_run")
      options_lookup_argument_map(measure, model, new_args)
    end
  end

  # the fan power and the outdoor air of a converted unit follow the backup coil while the heat pump is locked out
  # (workaround for EnergyPlus issue 11903); apply-only
  def test_backup_heat_fan_cycling_7A
    osm_name = '380_small_office_psz_gas_coil_7A.osm'
    announce_test(osm_name)
    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path('NE_Kearney_Muni_725526_16.epw')
    measure = AddHeatPumpRtu.new
    model = load_model(osm_path)
    argument_map = build_argument_map(measure.arguments(model),
                                      'hprtu_scenario' => 'variable_speed_high_eff',
                                      'backup_ht_fuel_scheme' => 'match_original_primary_heating_fuel',
                                      'hp_min_comp_lockout_temp_gas_backup_f' => 30.0)
    test_name = 'test_backup_heat_fan_cycling_7A'
    set_weather_and_apply_measure_and_run(test_name, measure, argument_map, osm_path, epw_path, run_model: false, apply: true)
    applied = load_model(model_output_path(test_name))
    unitary_systems = applied.getAirLoopHVACUnitarySystems
    refute_empty(unitary_systems, 'no unitary systems after applying the measure')

    programs = applied.getEnergyManagementSystemPrograms.select { |p| p.name.to_s.match?(/\Abkp_fan_\d+_program\z/) }
    assert_equal(unitary_systems.size, programs.size, 'one fan cycling program for each converted unit')
    actuators = applied.getEnergyManagementSystemActuators
    unitary_systems.each do |system|
      fan = system.supplyFan.get
      fan_actuators = actuators.select { |a| a.actuatedComponent.is_initialized && a.actuatedComponent.get.handle == fan.handle }
      assert_equal(['Fan Pressure Rise'], fan_actuators.map(&:actuatedComponentControlType), "fan actuator of #{system.name}")
      controller_oa = system.airLoopHVAC.get.airLoopHVACOutdoorAirSystem.get.getControllerOutdoorAir
      oa_actuators = actuators.select { |a| a.actuatedComponent.is_initialized && a.actuatedComponent.get.handle == controller_oa.handle }
      assert_equal(['Air Mass Flow Rate'], oa_actuators.map(&:actuatedComponentControlType), "outdoor air actuator of #{system.name}")

      # the program switches at the temperature at which EnergyPlus locks out the heat pump coil
      htg_coil = system.heatingCoil.get
      htg_coil = htg_coil.to_CoilHeatingDXMultiSpeed.is_initialized ? htg_coil.to_CoilHeatingDXMultiSpeed.get : htg_coil.to_CoilHeatingDXSingleSpeed.get
      lockout_c = format('%.15g', htg_coil.minimumOutdoorDryBulbTemperatureforCompressorOperation)
      assert_in_delta(OpenStudio.convert(30.0, 'F', 'C').get, lockout_c.to_f, 0.01)
      fan_name = fan_actuators.first.name.to_s
      program = programs.find { |p| p.body.include?("SET #{fan_name} =") }
      refute_nil(program, "no program sets the fan actuator of #{system.name}")
      assert_includes(program.body, "(bkp_fan_oat <= #{lockout_c})", "lockout temperature in the program of #{system.name}")
      assert_includes(program.body, "SET #{oa_actuators.first.name} =", "the program of #{system.name} sets its outdoor air actuator")

      # in the hours the fan runs all the time, the fan power is full power for the backup coil's run fraction and,
      # for the rest, the power the fan uses at the unit's no-load airflow (from the fan's own curve)
      vav_fan = fan.to_FanVariableVolume.get
      htg_flow = system.supplyAirFlowRateDuringHeatingOperation.get
      fan_max = [system.supplyAirFlowRateDuringCoolingOperation.get, htg_flow].max
      power = lambda do |flow|
        f = [[flow / fan_max, 1.0].min, vav_fan.fanPowerMinimumFlowFraction].max
        (1..5).sum { |i| vav_fan.send("fanPowerCoefficient#{i}").get * (f**(i - 1)) }
      end
      idle_share = power.call(system.supplyAirFlowRateWhenNoCoolingorHeatingisRequired.get) / power.call(htg_flow)
      assert(idle_share > 0.0 && idle_share < 1.0, "idle power share of #{system.name}: #{idle_share}")
      slow_fan = /SET #{fan_name} = [\d.]+ \* \(\w+_r \+ \(1\.0 - \w+_r\) \* ([\d.]+)\)/
      fan_on_cold = /ELSEIF \(\w+_mode <> 0\.0\) && \(bkp_fan_oat <= #{Regexp.escape(lockout_c)}\)/
      fan_on = program.body.match(/#{fan_on_cold} && \(\w+_load > 0\.0\)\s+#{slow_fan}/)
      refute_nil(fan_on, "no fan-on branch in the program of #{system.name}")
      assert_in_delta(idle_share, fan_on[1].to_f, 1.0e-5, "idle power share in the program of #{system.name}")
      # the same when the backup coil only warms the ventilation air: it ran in the timestep before, and the zone does not ask for cooling
      vent = program.body.match(/#{fan_on_cold} && \((\w+)_bkp > 1\.0\) && \((\w+_cool) > 0\.0\)\s+#{slow_fan}/)
      refute_nil(vent, "no ventilation-air branch in the program of #{system.name}")
      assert_in_delta(idle_share, vent[3].to_f, 1.0e-5, "idle power share in the ventilation-air branch of #{system.name}")
      cool_sensor = applied.getEnergyManagementSystemSensors.find { |sensor| sensor.name.to_s == vent[2] }
      refute_nil(cool_sensor, "no cooling-load sensor for #{system.name}")
      assert_equal('Zone Predicted Sensible Load to Cooling Setpoint Heat Transfer Rate', cool_sensor.outputVariableOrMeterName)
      assert_equal(system.controllingZoneorThermostatLocation.get.name.to_s, cool_sensor.keyName)
      # the cycling branch tests the fan mode the way EnergyPlus does: cycling only at a schedule value of zero
      assert_match(/IF \(\w+_mode == 0\.0\) && \(bkp_fan_oat <= /, program.body)
    end

    managers = applied.getEnergyManagementSystemProgramCallingManagers
    step = managers.find { |m| m.name.to_s == 'Backup Heat Fan Cycling' }
    refute_nil(step)
    assert_equal('AfterPredictorAfterHVACManagers', step.callingPoint)
    assert_equal(programs.map { |p| p.name.to_s }.sort, step.programs.map { |p| p.name.to_s }.sort)
    start = managers.find { |m| m.name.to_s == 'Backup Heat Fan Cycling Start' }
    refute_nil(start)
    assert_equal('BeginNewEnvironment', start.callingPoint)
    # every value the programs keep between timesteps is set to zero at the start
    start_body = start.programs.first.body
    applied.getEnergyManagementSystemGlobalVariables.select { |v| v.name.to_s.start_with?('bkp_fan_') }.each do |v|
      assert_match(/SET #{v.name} = 0\.0/i, start_body)
    end
  end
end
