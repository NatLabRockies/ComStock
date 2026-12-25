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

require 'openstudio'
require 'openstudio/measure/ShowRunnerOutput'
require 'minitest/autorun'
require 'fileutils'
require 'comstock-typical'
require_relative '../measure'

class UpgradeHvacPumpTest < Minitest::Test
  def setup
    # Create a new empty OpenStudio model to pass into the method
    @model = OpenStudio::Model::Model.new
  end

  def test_evaluate_zero
    curve, = UpgradeHvacPump.curve_fraction_of_full_load_power(@model)
    result = curve.evaluate(0.0)
    assert_in_delta 0.0, result, 1e-6, 'Expected curve output at x=0 to be 0'
  end

  def test_evaluate_one
    curve, = UpgradeHvacPump.curve_fraction_of_full_load_power(@model)
    result = curve.evaluate(1.0)
    assert_in_delta 1.0, result, 1e-6, 'Expected curve output at x=1 to be 1'
  end

  def test_output_bounds_over_range
    # Test across input range 350W to 38800W
    (350..38800).step(500).each do |watts|
      eff = UpgradeHvacPump.estimate_motor_efficiency_pcnt(watts)
      assert eff >= 90.53, "Efficiency below lower bound for #{watts} W: #{eff}"
      assert eff <= 95.95, "Efficiency above upper bound for #{watts} W: #{eff}"
    end
  end

  def test_low_power_value
    eff = UpgradeHvacPump.estimate_motor_efficiency_pcnt(350)
    assert_in_delta 90.53, eff, 0.5, 'Expected efficiency close to lower bound'
  end

  def test_high_power_value
    eff = UpgradeHvacPump.estimate_motor_efficiency_pcnt(38800)
    assert_in_delta 95.95, eff, 0.5, 'Expected efficiency close to upper bound'
  end

  def test_exact_breakpoint
    eff = UpgradeHvacPump.estimate_motor_efficiency_pcnt(5000)
    assert eff.between?(90.53, 95.95), "Efficiency at breakpoint not within bounds: #{eff}"
  end

  def test_zero_input
    assert_raises(ArgumentError) do
      UpgradeHvacPump.estimate_motor_efficiency_pcnt(0)
    end
  end

  def test_input_below_range_clipped
    eff = UpgradeHvacPump.estimate_motor_efficiency_pcnt(100) # 0.1 kW
    assert_in_delta 90.53, eff, 1e-6, 'Expected output to be clipped at lower bound for 100W'
  end

  def test_input_above_range_clipped
    eff = UpgradeHvacPump.estimate_motor_efficiency_pcnt(50000) # 50 kW
    assert_in_delta 95.95, eff, 1e-6, 'Expected output to be clipped at upper bound for 50000W'
  end

  # supporting method: return file paths to test models in test directory
  def models_for_tests
    paths = Dir.glob(File.join(File.dirname(__FILE__), '../../../tests/models/*.osm'))
    paths = paths.map { |path| File.expand_path(path) }
    return paths
  end

  # supporting method: return file paths to epw files in test directory
  def epws_for_tests
    paths = Dir.glob(File.join(File.dirname(__FILE__), '../../../tests/weather/*.epw'))
    paths = paths.map { |path| File.expand_path(path) }
    return paths
  end

  # supporting method: load model from osm path
  def load_model(osm_path)
    translator = OpenStudio::OSVersion::VersionTranslator.new
    model = translator.loadModel(OpenStudio::Path.new(osm_path))
    assert(!model.empty?)
    model.get
  end

  # supporting method: return model output path
  def model_output_path(test_name)
    "#{run_dir(test_name)}/#{test_name}.osm"
  end

  # supporting method: return run path
  def run_dir(test_name)
    # always generate test output in specially named 'output' directory so
    # result files are not made part of the measure
    "#{File.dirname(__FILE__)}/output/#{test_name}"
  end

  # supporting method: return results html path
  def report_path(test_name)
    "#{run_dir(test_name)}/reports/eplustbl.html"
  end

  # supporting method: get sql file path
  def sql_path(test_name)
    "#{run_dir(test_name)}/run/eplusout.sql"
  end

  # supporting method: apply measure to model and test,
  def apply_and_test_model(path, instance_test_name)
    # build standard
    template = 'ComStock 90.1-2019'
    std = Standard.build(template)

    # create an instance of the measure
    measure = UpgradeHvacPump.new

    # create runner with empty OSW
    osw = OpenStudio::WorkflowJSON.new
    runner = OpenStudio::Measure::OSRunner.new(osw)

    # load the test model
    translator = OpenStudio::OSVersion::VersionTranslator.new
    # path = "#{File.dirname(__FILE__)}/example_model.osm"
    model = translator.loadModel(path)
    refute_empty(model)
    model = model.get

    # get arguments
    arguments = measure.arguments(model)
    argument_map = OpenStudio::Measure.convertOSArgumentVectorToMap(arguments)

    # populate argument with specified hash value if specified
    arguments.each_with_index do |arg, idx|
      temp_arg_var = arg.clone
      case arg.name
      when 'chw_hw_oat_reset'
        chw_hw_oat_reset = arguments[idx].clone
        chw_hw_oat_reset.setValue(true)
        argument_map[arg.name] = chw_hw_oat_reset
      when 'cw_oat_reset'
        cw_oat_reset = arguments[idx].clone
        cw_oat_reset.setValue(true)
        argument_map[arg.name] = cw_oat_reset
      when 'debug_verbose'
        debug_verbose = arguments[idx].clone
        debug_verbose.setValue(true)
        argument_map[arg.name] = debug_verbose
      else
        argument_map[arg.name] = temp_arg_var
      end
    end

    # get pump specs before measure
    pumps_const_spd = model.getPumpConstantSpeeds
    pump_specs_cst_spd_before = UpgradeHvacPump.pump_specifications([], pumps_const_spd, std)
    pump_rated_flow_total_c_before = pump_specs_cst_spd_before[1]
    pump_motor_eff_weighted_average_c_before = pump_specs_cst_spd_before[2]
    pump_motor_bhp_weighted_average_c_before = pump_specs_cst_spd_before[3]
    pumps_var_spd = model.getPumpVariableSpeeds
    pump_specs_var_spd_before = UpgradeHvacPump.pump_specifications([], pumps_var_spd, std)
    pump_rated_flow_total_v_before = pump_specs_var_spd_before[1]
    pump_motor_eff_weighted_average_v_before = pump_specs_var_spd_before[2]
    pump_motor_bhp_weighted_average_v_before = pump_specs_var_spd_before[3]
    pump_var_part_load_curve_coeff1_weighted_avg_before = pump_specs_var_spd_before[4]
    pump_var_part_load_curve_coeff2_weighted_avg_before = pump_specs_var_spd_before[5]
    pump_var_part_load_curve_coeff3_weighted_avg_before = pump_specs_var_spd_before[6]
    pump_var_part_load_curve_coeff4_weighted_avg_before = pump_specs_var_spd_before[7]

    # get control specs for baseline
    fraction_chw_hw_oat_reset_enabled_b, fraction_cw_oat_reset_enabled_b =
      UpgradeHvacPump.control_specifications(model)

    # run the measure
    measure.run(model, runner, argument_map)
    result = runner.result

    # get pump specs after measure
    pumps_const_spd = model.getPumpConstantSpeeds
    pump_specs_cst_spd_after = UpgradeHvacPump.pump_specifications([], pumps_const_spd, std)
    pump_rated_flow_total_c_after = pump_specs_cst_spd_after[1]
    pump_motor_eff_weighted_average_c_after = pump_specs_cst_spd_after[2]
    pump_motor_bhp_weighted_average_c_after = pump_specs_cst_spd_after[3]
    pumps_var_spd = model.getPumpVariableSpeeds
    pump_specs_var_spd_after = UpgradeHvacPump.pump_specifications([], pumps_var_spd, std)
    pump_rated_flow_total_v_after = pump_specs_var_spd_after[1]
    pump_motor_eff_weighted_average_v_after = pump_specs_var_spd_after[2]
    pump_motor_bhp_weighted_average_v_after = pump_specs_var_spd_after[3]
    pump_var_part_load_curve_coeff1_weighted_avg_after = pump_specs_var_spd_after[4]
    pump_var_part_load_curve_coeff2_weighted_avg_after = pump_specs_var_spd_after[5]
    pump_var_part_load_curve_coeff3_weighted_avg_after = pump_specs_var_spd_after[6]
    pump_var_part_load_curve_coeff4_weighted_avg_after = pump_specs_var_spd_after[7]

    # get control specs for upgrade
    fraction_chw_hw_oat_reset_enabled_a, fraction_cw_oat_reset_enabled_a =
      UpgradeHvacPump.control_specifications(model)

    # show the output
    show_output(result)

    # assert that it ran correctly
    assert_equal('Success', result.value.valueName)

    refute_empty(result.stepInitialCondition)

    refute_empty(result.stepFinalCondition)

    # check chilled water system specs
    puts("### DEBUGGING: pump_motor_eff_weighted_average_c_before = #{
      pump_motor_eff_weighted_average_c_before
    } | pump_motor_eff_weighted_average_c_after = #{
        pump_motor_eff_weighted_average_c_after
      }")
    puts("### DEBUGGING: pump_motor_bhp_weighted_average_c_before = #{
      pump_motor_bhp_weighted_average_c_before
    } | pump_motor_bhp_weighted_average_c_after = #{
        pump_motor_bhp_weighted_average_c_after
      }")
    puts("### DEBUGGING: pump_motor_eff_weighted_average_v_before = #{
      pump_motor_eff_weighted_average_v_before
    } | pump_motor_eff_weighted_average_v_after = #{
        pump_motor_eff_weighted_average_v_after
      }")
    puts("### DEBUGGING: pump_motor_bhp_weighted_average_v_before = #{
      pump_motor_bhp_weighted_average_v_before
    } | pump_motor_bhp_weighted_average_v_after = #{
        pump_motor_bhp_weighted_average_v_after
      }")
    puts("### DEBUGGING: pump part load curve coeffi 1 = #{
      pump_var_part_load_curve_coeff1_weighted_avg_before
    } | coeff1_a = #{
        pump_var_part_load_curve_coeff1_weighted_avg_after
      }")
    puts("### DEBUGGING: pump part load curve coeffi 2 = #{
      pump_var_part_load_curve_coeff2_weighted_avg_before
    } | coeff2_a = #{pump_var_part_load_curve_coeff2_weighted_avg_after}")
    puts("### DEBUGGING: pump part load curve coeffi 3 = #{
      pump_var_part_load_curve_coeff3_weighted_avg_before
    } | coeff3_a = #{pump_var_part_load_curve_coeff3_weighted_avg_after}")
    puts("### DEBUGGING: pump part load curve coeffi 4 = #{
      pump_var_part_load_curve_coeff4_weighted_avg_before
    } | coeff4_a = #{pump_var_part_load_curve_coeff4_weighted_avg_after}")
    coefficient_set_different = false
    if (pump_var_part_load_curve_coeff1_weighted_avg_before !=
        pump_var_part_load_curve_coeff1_weighted_avg_after) ||
       (pump_var_part_load_curve_coeff2_weighted_avg_before !=
        pump_var_part_load_curve_coeff2_weighted_avg_after) ||
       (pump_var_part_load_curve_coeff3_weighted_avg_before !=
        pump_var_part_load_curve_coeff3_weighted_avg_after) ||
       (pump_var_part_load_curve_coeff4_weighted_avg_before !=
        pump_var_part_load_curve_coeff4_weighted_avg_after)
      coefficient_set_different = true
    end
    assert_equal(true, coefficient_set_different,
                 'Pump part load curve coefficients did not change as expected.')

    # check performance improvement
    if pump_motor_eff_weighted_average_v_after < pump_motor_eff_weighted_average_c_before
      assert(
        false,
        "Pump motor efficiency got worse compared to existing constant speed pump. Before: #{
          pump_motor_eff_weighted_average_c_before
        }, After: #{
            pump_motor_eff_weighted_average_c_after
          }"
      )
    end
    if pump_motor_eff_weighted_average_v_after < pump_motor_eff_weighted_average_v_before
      assert(
        false,
        "Pump motor efficiency got worse compared to existing variable speed pump. Before: #{
          pump_motor_eff_weighted_average_v_before
        }, After: #{pump_motor_eff_weighted_average_v_after}"
      )
    end

    # check control specs
    puts("### DEBUGGING: instance_test_name = #{instance_test_name}")
    puts("### DEBUGGING: fraction_chw_hw_oat_reset_enabled_b = #{
      fraction_chw_hw_oat_reset_enabled_b
    } | fraction_chw_hw_oat_reset_enabled_a = #{
        fraction_chw_hw_oat_reset_enabled_a
      }")
    puts("### DEBUGGING: fraction_cw_oat_reset_enabled_b = #{
      fraction_cw_oat_reset_enabled_b
    } | fraction_cw_oat_reset_enabled_a = #{
        fraction_cw_oat_reset_enabled_a
      }")
    refute_equal(fraction_chw_hw_oat_reset_enabled_b, fraction_chw_hw_oat_reset_enabled_a)
    if instance_test_name.include?('air_cooled') ||
       instance_test_name.include?('district') ||
       instance_test_name.include?('water_source') ||
       instance_test_name.include?('ground_source')
      assert_equal(fraction_cw_oat_reset_enabled_a, 0.0,
                   'Fraction CW OAT Reset Enabled A is not equal to 0.0')
    else
      assert_equal(fraction_cw_oat_reset_enabled_a, 1.0,
                   'Fraction CW OAT Reset Enabled A is not equal to 1.0')
    end

    # # save the model to test output directory
    # output_file_path = "#{File.dirname(__FILE__)}/output/#{instance_test_name}.osm"
    # model.save(output_file_path, true)
  end

  # test 1: check measure arguments
  def test_number_of_arguments_and_argument_names
    # create an instance of the measure
    measure = UpgradeHvacPump.new

    # make an empty model
    model = OpenStudio::Model::Model.new

    # get arguments and test that they are what we are expecting
    arguments = measure.arguments(model)
    assert_equal(3, arguments.size)
    assert_equal('chw_hw_oat_reset', arguments[0].name)
    assert_equal('cw_oat_reset', arguments[1].name)
    assert_equal('debug_verbose', arguments[2].name)
  end

  # test 2: check model without simulation
  def test_models_without_simulations
    # test models
    test_sets = []
    # test: 380_doas_with_fan_coil_air_cooled_chiller_with_boiler
    test_sets << {
      model: '380_doas_with_fan_coil_air_cooled_chiller_with_boiler',
      weather: 'NY_New_York_John_F_Ke_744860_16', # weather file does not matter with current tests
      result: 'Success'
    }
    # test: 380_doas_with_fan_coil_chiller_with_boiler
    test_sets << {
      model: '380_doas_with_fan_coil_chiller_with_boiler',
      weather: 'NY_New_York_John_F_Ke_744860_16', # weather file does not matter with current tests
      result: 'Success'
    }
    # test: 380_vav_air_cooled_chiller_with_gas_boiler_reheat
    test_sets << {
      model: '380_vav_air_cooled_chiller_with_gas_boiler_reheat',
      weather: 'NY_New_York_John_F_Ke_744860_16', # weather file does not matter with current tests
      result: 'Success'
    }
    # test: 380_vav_chiller_with_gas_boiler_reheat
    test_sets << {
      model: '380_vav_chiller_with_gas_boiler_reheat',
      weather: 'NY_New_York_John_F_Ke_744860_16', # weather file does not matter with current tests
      result: 'Success'
    }
    # test: 310_vav_district_chilled_water_with_district_hot_water_reheat
    test_sets << {
      model: '310_vav_district_chilled_water_with_district_hot_water_reheat',
      weather: 'NY_New_York_John_F_Ke_744860_16', # weather file does not matter with current tests
      result: 'Success'
    }
    # test: 310_doas_with_water_source_heat_pumps_with_ground_source_heat_pump
    test_sets << {
      model: '310_doas_with_water_source_heat_pumps_with_ground_source_heat_pump',
      weather: 'NY_New_York_John_F_Ke_744860_16', # weather file does not matter with current tests
      result: 'Success'
    }
    # test: 310_psz_ac_with_district_hot_water
    test_sets << {
      model: '310_psz_ac_with_district_hot_water',
      weather: 'NY_New_York_John_F_Ke_744860_16', # weather file does not matter with current tests
      result: 'Success'
    }
    # test: 310_doas_with_fan_coil_district_chilled_water_with_district_hot_water
    test_sets << {
      model: '310_doas_with_fan_coil_district_chilled_water_with_district_hot_water',
      weather: 'NY_New_York_John_F_Ke_744860_16', # weather file does not matter with current tests
      result: 'Success'
    }
    # test: 310_pvav_with_district_hot_water_reheat
    test_sets << {
      model: '310_pvav_with_district_hot_water_reheat',
      weather: 'NY_New_York_John_F_Ke_744860_16', # weather file does not matter with current tests
      result: 'Success'
    }
    # test: 310_doas_with_fan_coil_district_chilled_water_with_baseboard_electric
    test_sets << {
      model: '310_doas_with_fan_coil_district_chilled_water_with_baseboard_electric',
      weather: 'NY_New_York_John_F_Ke_744860_16', # weather file does not matter with current tests
      result: 'Success'
    }

    test_sets.each do |set|
      instance_test_name = set[:model]
      puts "instance test name: #{instance_test_name}"
      osm_path = models_for_tests.select { |x| set[:model] == File.basename(x, '.osm') }
      epw_path = epws_for_tests.select { |x| set[:weather] == File.basename(x, '.epw') }
      assert(!osm_path.empty?)
      assert(!epw_path.empty?)
      osm_path = osm_path[0]
      epw_path = epw_path[0]

      # apply measure to model
      apply_and_test_model(osm_path, instance_test_name)
    end
  end

  # supporting method: a model of the test directory by its name
  def model_named(name)
    load_model(models_for_tests.find { |path| File.basename(path, '.osm') == name })
  end

  # supporting method: run the measure on a model with the defaults of its arguments except the ones given
  def run_measure(model, values = {})
    measure = UpgradeHvacPump.new
    runner = OpenStudio::Measure::OSRunner.new(OpenStudio::WorkflowJSON.new)
    argument_map = OpenStudio::Measure.convertOSArgumentVectorToMap(measure.arguments(model))
    values.each do |name, value|
      argument = argument_map[name.to_s].clone
      assert(argument.setValue(value))
      argument_map[name.to_s] = argument
    end
    measure.run(model, runner, argument_map)
    runner.result
  end

  # supporting method: every pump of the model with its size and performance
  def pumps_by_name(model)
    (model.getPumpConstantSpeeds.to_a + model.getPumpVariableSpeeds.to_a).to_h { |pump| [pump.name.get, pump] }
  end

  # supporting method: hard size a pump
  def size_pump(pump, flow_m3_per_s, head_pa, power_w, motor_efficiency)
    assert(pump.setRatedFlowRate(flow_m3_per_s))
    assert(pump.setRatedPumpHead(head_pa))
    assert(pump.setRatedPowerConsumption(power_w))
    assert(pump.setMotorEfficiency(motor_efficiency))
  end

  # supporting method: what is on each side of a plant loop in order of flow, with a pump of any type as 'Pump'
  def loop_layout(plant_loop)
    [plant_loop.supplyComponents, plant_loop.demandComponents].map do |components|
      components.map { |component| component.iddObjectType.valueName.sub(/\AOS_Pump_.*/, 'Pump') }
    end
  end

  # supporting method: the type and name of the setpoint managers at the supply outlet of each plant loop
  def setpoint_managers(model)
    model.getPlantLoops.to_h do |plant_loop|
      [plant_loop.name.get, plant_loop.supplyOutletNode.setpointManagers.map { |spm| [spm.iddObjectType.valueName, spm.name.get] }]
    end
  end

  # supporting method: the outdoor air reset at the supply outlet of a plant loop, as
  # [outdoor low, setpoint there, outdoor high, setpoint there] in F
  def outdoor_air_reset_f(plant_loop)
    spms = plant_loop.supplyOutletNode.setpointManagers
    assert_equal(1, spms.size, "#{plant_loop.name} should have one setpoint manager")
    assert(spms[0].to_SetpointManagerOutdoorAirReset.is_initialized, "#{plant_loop.name} has no outdoor air reset")
    spm = spms[0].to_SetpointManagerOutdoorAirReset.get
    assert_equal('Temperature', spm.controlVariable)
    [spm.outdoorLowTemperature, spm.setpointatOutdoorLowTemperature, spm.outdoorHighTemperature, spm.setpointatOutdoorHighTemperature].map { |temp_c| (temp_c * 1.8) + 32.0 }
  end

  # supporting method: compare lists of numbers
  def assert_all_in_delta(expected, actual, delta, message)
    assert_equal(expected.size, actual.size, message)
    expected.zip(actual).each { |e, a| assert_in_delta(e, a, delta, "#{message}: expected #{expected}, got #{actual}") }
  end

  # The pumps of the boiler, chiller and cooling tower loops are replaced, each in its place, and nothing else is.
  #
  # The expected motor power P in W and motor efficiency e solve P = flow * head / (0.75 * e) together with the measure's
  # regression of the efficiency in % on P in kW, 92.25875553 + 1.64644705 ln(P) up to 5 kW and
  # e(5 kW) + 50.22494607 (exp(-0.00061996 * 5) - exp(-0.00061996 P)) above, within 90.53 and 95.95. They were worked out
  # by substitution until the values no longer changed. The measure stops at 0.001 of the efficiency.
  def test_pumps_replaced_in_place
    model = model_named('380_vav_chiller_with_gas_boiler_reheat')
    old = pumps_by_name(model)
    # above and below the 5 kW where the regression changes, constant and variable speed, supply and demand side
    size_pump(old['Hot Water Loop Pump'], 0.02, 179_352.0, 6000.0, 0.895)
    size_pump(old['Condenser Water Loop Constant Pump'], 0.1, 250_000.0, 40_000.0, 0.93)
    size_pump(old['Chilled Water Loop Primary Pump'], 0.004, 150_000.0, 2000.0, 0.80)
    # an existing power that is lower than the new one, 176.7 W
    size_pump(old['Chilled Water Loop Secondary Pump'], 0.002, 60_000.0, 100.0, 0.80)
    # names that become the same
    old['Chilled Water Loop Primary Pump'].setName('Plant Constant Pump')
    old['Chilled Water Loop Secondary Pump'].setName('Plant Variable Pump')
    service_pump = 'Office Shared Service Water Loop Circulator Pump'
    service_pump_before = old[service_pump].to_s
    layouts = model.getPlantLoops.to_h { |plant_loop| [plant_loop.name.get, loop_layout(plant_loop)] }
    spms = setpoint_managers(model)

    result = run_measure(model)
    assert_equal('Success', result.value.valueName)
    assert_includes(result.stepInitialCondition.get, '2 constant speed pumps found with 0.104 m3/s')
    assert_includes(result.stepInitialCondition.get, '2 variable speed pumps found with 0.022 m3/s')
    assert_includes(result.stepFinalCondition.get, '0 constant speed pumps updated with 0.0 m3/s')
    assert_includes(result.stepFinalCondition.get, '4 variable speed pumps updated with 0.126 m3/s')
    refute(result.stepInfo.any? { |message| message.include?('###') }, 'debugging messages without debug_verbose')

    new = pumps_by_name(model)
    expected = {
      'Hot Water Loop Pump_upgrade' => ['Hot Water Loop', 0.02, 179_352.0, 5039.2, 0.94910],
      'Condenser Water Loop Variable Pump_upgrade' => ['Condenser Water Loop', 0.1, 250_000.0, 34_785.7, 0.95825],
      'Plant Variable Pump_upgrade' => ['Chilled Water Loop', 0.004, 150_000.0, 869.30, 0.92028],
      # TODO: 'skipping power update' leaves the new pump autosized. It does not keep the power of the existing one.
      'Plant Variable Pump_upgrade 1' => ['Chilled Water Loop', 0.002, 60_000.0, nil, 0.9053]
    }
    assert_equal((expected.keys + [service_pump]).sort, new.keys.sort)
    expected.each do |name, (loop_name, flow, head, power, efficiency)|
      assert(new[name].to_PumpVariableSpeed.is_initialized, "#{name} should have variable speed")
      pump = new[name].to_PumpVariableSpeed.get
      assert_equal(loop_name, pump.plantLoop.get.name.get, name)
      assert_in_delta(flow, pump.ratedFlowRate.get, 1e-9, name)
      assert_in_delta(head, pump.ratedPumpHead, 1e-3, name)
      if power.nil?
        assert(pump.isRatedPowerConsumptionAutosized, name)
      else
        assert_in_epsilon(power, pump.ratedPowerConsumption.get, 0.001, name)
      end
      assert_in_delta(efficiency, pump.motorEfficiency, 0.0001, name)
      assert_all_in_delta([0.0, 0.0, 0.1055, 0.8945],
                          [pump.coefficient1ofthePartLoadPerformanceCurve, pump.coefficient2ofthePartLoadPerformanceCurve,
                           pump.coefficient3ofthePartLoadPerformanceCurve, pump.coefficient4ofthePartLoadPerformanceCurve], 1e-9, name)
      assert_equal('Intermittent', pump.pumpControlType, name)
      assert_equal(0.0, pump.minimumFlowRate, name)
    end

    # in the same places, and nothing else changed: the setpoints neither, as both resets are off by default
    model.getPlantLoops.each { |plant_loop| assert_equal(layouts[plant_loop.name.get], loop_layout(plant_loop), "layout of #{plant_loop.name}") }
    assert_equal(spms, setpoint_managers(model))
    assert_equal(service_pump_before, new[service_pump].to_s)
  end

  # A pump that is better than the measure's is reported as such.
  def test_pumps_better_than_the_upgrade
    # new values for this flow and head: 5039 W and 94.9%
    base = model_named('380_psz_ac_with_gas_boiler')
    { [6000.0, 0.99] => 'Success', [100.0, 0.80] => 'Success', [100.0, 0.99] => 'NA' }.each do |(power, efficiency), status|
      model = base.clone(true).to_Model
      size_pump(pumps_by_name(model)['Hot Water Loop Pump'], 0.02, 179_352.0, power, efficiency)
      spms = setpoint_managers(model)
      result = run_measure(model, chw_hw_oat_reset: true)
      message = "existing power #{power} W, efficiency #{efficiency}"
      assert_equal(status, result.value.valueName, message)
      infos = result.stepInfo.to_a
      assert_equal(power == 100.0, infos.any? { |info| info.include?('skipping power update') }, message)
      assert_equal(efficiency == 0.99, infos.any? { |info| info.include?('skipping efficiency update') }, message)

      # TODO: the pump is replaced also where the measure says that it does not apply, and what is skipped is not taken
      # from the existing pump: the power is autosized, and the efficiency is OpenStudio's default
      pump = pumps_by_name(model)['Hot Water Loop Pump_upgrade']
      power == 100.0 ? assert(pump.isRatedPowerConsumptionAutosized, message) : assert_in_epsilon(5039.2, pump.ratedPowerConsumption.get, 0.001, message)
      assert_in_delta(efficiency == 0.99 ? 0.9 : 0.9491, pump.motorEfficiency, 0.0001, message)
      if status == 'Success'
        assert_all_in_delta([20.0, 180.0, 50.0, 150.0], outdoor_air_reset_f(pump.plantLoop.get), 0.01, message)
      else
        assert_equal(spms, setpoint_managers(model), 'a measure that does not apply should not change the setpoints')
      end
    end
  end

  # A building whose only water loops are for service water is left alone.
  def test_not_applicable_to_service_water
    model = model_named('380_Small_Office_PSZ_Gas_2A')
    before = model.to_s
    result = run_measure(model, chw_hw_oat_reset: true, cw_oat_reset: true)
    assert_equal('NA', result.value.valueName)
    assert_equal(before, model.to_s)
  end

  # Supply temperature reset of the chilled and hot water loops, and only by the argument for it.
  def test_chilled_and_hot_water_reset
    base = model_named('380_vav_chiller_with_gas_boiler_reheat')
    model = base.clone(true).to_Model
    spms = setpoint_managers(model)
    assert_equal('Success', run_measure(model, chw_hw_oat_reset: true).value.valueName)
    # design temperature 44 F at 80 F outdoors and 10 F more at 60 F, 180 F at 20 F outdoors and 30 F less at 50 F
    assert_all_in_delta([60.0, 54.0, 80.0, 44.0], outdoor_air_reset_f(model.getPlantLoopByName('Chilled Water Loop').get), 0.01, 'chilled water')
    assert_all_in_delta([20.0, 180.0, 50.0, 150.0], outdoor_air_reset_f(model.getPlantLoopByName('Hot Water Loop').get), 0.01, 'hot water')
    after = setpoint_managers(model)
    ['Condenser Water Loop', 'Office Shared Service Water Loop'].each { |name| assert_equal(spms[name], after[name]) }

    # a loop that has a reset keeps it, and the design temperature is the loop's own
    model = base.clone(true).to_Model
    model.getPlantLoopByName('Chilled Water Loop').get.sizingPlant.setDesignLoopExitTemperature(10.0)
    reset = OpenStudio::Model::SetpointManagerOutdoorAirReset.new(model)
    reset.setName('Existing Reset')
    reset.setOutdoorLowTemperature(-10.0)
    reset.setSetpointatOutdoorLowTemperature(70.0)
    reset.setOutdoorHighTemperature(10.0)
    reset.setSetpointatOutdoorHighTemperature(60.0)
    reset.addToNode(model.getPlantLoopByName('Hot Water Loop').get.supplyOutletNode)
    assert_equal('Success', run_measure(model, chw_hw_oat_reset: true).value.valueName)
    assert_all_in_delta([60.0, 60.0, 80.0, 50.0], outdoor_air_reset_f(model.getPlantLoopByName('Chilled Water Loop').get), 0.01, 'chilled water of 50 F')
    assert_all_in_delta([14.0, 158.0, 50.0, 140.0], outdoor_air_reset_f(model.getPlantLoopByName('Hot Water Loop').get), 0.01, 'existing reset')
    assert_equal('Existing Reset', setpoint_managers(model)['Hot Water Loop'][0][1])
  end

  # Condenser water temperatures by 90.1 Appendix G: approach = 25.72 - 0.24 x the design wet bulb temperature in F, range
  # 10 F, and a setpoint that follows the wet bulb temperature from 70 F up to the leaving temperature at design.
  def test_condenser_water_reset
    base = model_named('380_vav_chiller_with_gas_boiler_reheat')
    # design day wet bulb in C => wet bulb for the tower, approach, leaving temperature, highest setpoint, in F
    cases = {
      19.0 => [68.0, 9.832, 76.032, 76.032], # 66.2 F, and EnergyPlus takes no less than 68 F for the tower
      25.0 => [77.0, 7.24, 84.24, 84.24],
      28.0 => [80.0, 6.52, 86.52, 86.52],    # 82.4 F, limited to 80 F
      10.0 => [68.0, 12.52, 67.52, 70.0],    # 50 F, below the 55 F of Appendix G, and leaves below 70 F
      nil => [78.0, 7.0, 85.0, 85.0]         # no design day for the wet bulb temperature
    }
    cases.each do |wet_bulb_c, (tower_wet_bulb_f, approach_f, leaving_f, highest_f)|
      model = base.clone(true).to_Model
      design_days = model.getDesignDays.select { |day| day.name.get.include?('WB=>MDB') }
      assert_equal(1, design_days.size)
      wet_bulb_c.nil? ? design_days[0].remove : design_days[0].setWetBulbOrDewPointAtMaximumDryBulb(wet_bulb_c)
      spms = setpoint_managers(model)
      assert_equal('Success', run_measure(model, cw_oat_reset: true).value.valueName)
      message = "design day wet bulb #{wet_bulb_c.inspect} C"

      plant_loop = model.getPlantLoopByName('Condenser Water Loop').get
      assert_in_delta((leaving_f - 32.0) / 1.8, plant_loop.sizingPlant.designLoopExitTemperature, 0.001, message)
      assert_in_delta(10.0 / 1.8, plant_loop.sizingPlant.loopDesignTemperatureDifference, 0.001, message)
      assert_in_delta((34.0 - 32.0) / 1.8, plant_loop.minimumLoopTemperature, 0.001, message)
      assert_in_delta((200.0 - 32.0) / 1.8, plant_loop.maximumLoopTemperature, 0.001, message)

      tower = model.getCoolingTowerVariableSpeeds[0]
      assert_in_delta((tower_wet_bulb_f - 32.0) / 1.8, tower.designInletAirWetBulbTemperature.get, 0.001, message)
      assert_in_delta(approach_f / 1.8, tower.designApproachTemperature.get, 0.001, message)
      assert_in_delta(10.0 / 1.8, tower.designRangeTemperature.get, 0.001, message)

      assert_equal(1, plant_loop.supplyOutletNode.setpointManagers.size, message)
      spm = plant_loop.supplyOutletNode.setpointManagers[0].to_SetpointManagerFollowOutdoorAirTemperature.get
      assert_equal("Condenser Water Loop Setpoint Manager Follow OATwb with #{approach_f.round(1)}F Approach", spm.name.get)
      assert_equal('OutdoorAirWetBulb', spm.referenceTemperatureType)
      assert_in_delta(approach_f / 1.8, spm.offsetTemperatureDifference, 0.001, message)
      assert_in_delta((highest_f - 32.0) / 1.8, spm.maximumSetpointTemperature, 0.001, message)
      assert_in_delta((70.0 - 32.0) / 1.8, spm.minimumSetpointTemperature, 0.001, message)
      assert_equal(spms.except('Condenser Water Loop'), setpoint_managers(model).except('Condenser Water Loop'), message)
    end
  end

  # The loop of water source heat pumps, with a boiler and a cooling tower, has a pump the measure is for.
  def test_heat_pump_loop
    model = model_named('380_wshp_boiler')
    assert_equal('Success', run_measure(model, chw_hw_oat_reset: true, cw_oat_reset: true).value.valueName)
    assert_equal(['Outpatient Shared Service Water Loop Circulator Pump'], model.getPumpConstantSpeeds.map { |pump| pump.name.get })
    # 0.0275199 m3/s at 179344 Pa
    pump = pumps_by_name(model)['Heat Pump Loop Pump_upgrade']
    assert_equal('Heat Pump Loop', pump.plantLoop.get.name.get)
    assert_in_epsilon(6929.4, pump.ratedPowerConsumption.get, 0.001)
    assert_in_delta(0.9497, pump.motorEfficiency, 0.0001)
  end

  # A pump with no sizes is an error, and the pumps stay as they are.
  def test_pump_without_sizes
    model = model_named('380_psz_ac_with_gas_boiler')
    pumps_by_name(model)['Hot Water Loop Pump'].autosizeRatedPowerConsumption
    before = model.to_s
    result = run_measure(model)
    assert_equal('Fail', result.value.valueName)
    assert(result.stepErrors.any? { |error| error.include?('Hot Water Loop Pump') && error.include?('rated power') }, result.stepErrors.to_a.to_s)
    assert_equal(before, model.to_s)
  end

  # # test 3: check model with simulation
  # def test_models_with_simulations
  #   # test models
  #   test_sets = []
  #   # test: 310_vav_chiller_with_gas_boiler_reheat
  #   test_sets << {
  #     model: '310_vav_chiller_with_gas_boiler_reheat',
  #     weather: 'G0101010',
  #     result: 'Success'
  #   }

  #   test_sets.each do |set|
  #     instance_test_name = set[:model]
  #     puts "instance test name: #{instance_test_name}"
  #     osm_path = models_for_tests.select { |x| set[:model] == File.basename(x, '.osm') }
  #     epw_path = epws_for_tests.select { |x| set[:weather] == File.basename(x, '.epw') }
  #     assert(!osm_path.empty?)
  #     assert(!epw_path.empty?)
  #     osm_path = osm_path[0]
  #     epw_path = epw_path[0]

  #     # apply measure to model
  #     result = apply_measure_and_run_simulations(osm_path, epw_path, instance_test_name)
  #   end
  # end

  # # supporting method: define measure and arguments and simulate models with and without measure
  # def apply_measure_and_run_simulations(osm_path, epw_path, test_name)
  #   # build standard
  #   template = 'ComStock 90.1-2019'
  #   std = Standard.build(template)

  #   # Create an instance of the measure
  #   measure = UpgradeHvacPump.new

  #   # Load the model; only used here for populating arguments
  #   model = load_model(osm_path)

  #   # get arguments
  #   arguments = measure.arguments(model)
  #   argument_map = OpenStudio::Measure.convertOSArgumentVectorToMap(arguments)

  #   # populate specific argument for testing
  #   arguments.each_with_index do |arg, idx|
  #     temp_arg_var = arg.clone
  #     case arg.name
  #     when 'chw_hw_oat_reset'
  #       chw_hw_oat_reset = arguments[idx].clone
  #       chw_hw_oat_reset.setValue(true)
  #       argument_map[arg.name] = chw_hw_oat_reset
  #     when 'cw_oat_reset'
  #       cw_oat_reset = arguments[idx].clone
  #       cw_oat_reset.setValue(false)
  #       argument_map[arg.name] = cw_oat_reset
  #     when 'debug_verbose'
  #       debug_verbose = arguments[idx].clone
  #       debug_verbose.setValue(true)
  #       argument_map[arg.name] = debug_verbose
  #     else
  #       argument_map[arg.name] = temp_arg_var
  #     end
  #   end

  #   # Don't apply the measure to the model and run the model: baseline model
  #   result = set_weather_and_apply_measure_and_run(
  #     "#{test_name}_b", measure, argument_map,
  #     osm_path, epw_path, run_model: true, apply: false
  #   )
  #   model = load_model(model_output_path("#{test_name}_b"))

  #   # get pump specs for baseline
  #   pumps_const_spd = model.getPumpConstantSpeeds
  #   pump_specs_cst_spd_before = UpgradeHvacPump.pump_specifications([], pumps_const_spd, std)
  #   pump_rated_flow_total_c_before = pump_specs_cst_spd_before[1]
  #   pump_motor_eff_weighted_average_c_before = pump_specs_cst_spd_before[2]
  #   pump_motor_bhp_weighted_average_c_before = pump_specs_cst_spd_before[3]
  #   pumps_var_spd = model.getPumpVariableSpeeds
  #   pump_specs_var_spd_before = UpgradeHvacPump.pump_specifications([], pumps_var_spd, std)
  #   pump_rated_flow_total_v_before = pump_specs_var_spd_before[1]
  #   pump_motor_eff_weighted_average_v_before = pump_specs_var_spd_before[2]
  #   pump_motor_bhp_weighted_average_v_before = pump_specs_var_spd_before[3]
  #   pump_var_part_load_curve_coeff1_weighted_avg_before = pump_specs_var_spd_before[4]
  #   pump_var_part_load_curve_coeff2_weighted_avg_before = pump_specs_var_spd_before[5]
  #   pump_var_part_load_curve_coeff3_weighted_avg_before = pump_specs_var_spd_before[6]
  #   pump_var_part_load_curve_coeff4_weighted_avg_before = pump_specs_var_spd_before[7]

  #   # get control specs for baseline
  #   fraction_chw_hw_oat_reset_enabled_b, fraction_cw_oat_reset_enabled_b =
  #     UpgradeHvacPump.control_specifications(model)

  #   # Apply the measure to the model and run the model: upgrade model
  #   result = set_weather_and_apply_measure_and_run("#{test_name}_u", measure, argument_map,
  #                                                  osm_path, epw_path, run_model: true, apply: true)
  #   model = load_model(model_output_path("#{test_name}_u"))

  #   # get pump specs for upgrade
  #   pumps_const_spd = model.getPumpConstantSpeeds
  #   pump_specs_cst_spd_after = UpgradeHvacPump.pump_specifications([], pumps_const_spd, std)
  #   pump_rated_flow_total_c_after = pump_specs_cst_spd_after[1]
  #   pump_motor_eff_weighted_average_c_after = pump_specs_cst_spd_after[2]
  #   pump_motor_bhp_weighted_average_c_after = pump_specs_cst_spd_after[3]
  #   pumps_var_spd = model.getPumpVariableSpeeds
  #   pump_specs_var_spd_after = UpgradeHvacPump.pump_specifications([], pumps_var_spd, std)
  #   pump_rated_flow_total_v_after = pump_specs_var_spd_after[1]
  #   pump_motor_eff_weighted_average_v_after = pump_specs_var_spd_after[2]
  #   pump_motor_bhp_weighted_average_v_after = pump_specs_var_spd_after[3]
  #   pump_var_part_load_curve_coeff1_weighted_avg_after = pump_specs_var_spd_after[4]
  #   pump_var_part_load_curve_coeff2_weighted_avg_after = pump_specs_var_spd_after[5]
  #   pump_var_part_load_curve_coeff3_weighted_avg_after = pump_specs_var_spd_after[6]
  #   pump_var_part_load_curve_coeff4_weighted_avg_after = pump_specs_var_spd_after[7]

  #   # get control specs for upgrade
  #   fraction_chw_hw_oat_reset_enabled_a, fraction_cw_oat_reset_enabled_a =
  #     UpgradeHvacPump.control_specifications(model)

  #   # show the output
  #   show_output(result)

  #   # assert that it ran correctly
  #   assert_equal('Success', result.value.valueName)

  #   refute_empty(result.stepInitialCondition)

  #   refute_empty(result.stepFinalCondition)

  #   # check chilled water system specs
  #   puts("### DEBUGGING: pump_motor_eff_weighted_average_c_before = #{
  #     pump_motor_eff_weighted_average_c_before
  #   } | pump_motor_eff_weighted_average_c_after = #{
  #       pump_motor_eff_weighted_average_c_after
  #     }")
  #   puts("### DEBUGGING: pump_motor_bhp_weighted_average_c_before = #{
  #     pump_motor_bhp_weighted_average_c_before
  #   } | pump_motor_bhp_weighted_average_c_after = #{
  #       pump_motor_bhp_weighted_average_c_after
  #     }")
  #   puts("### DEBUGGING: pump_motor_eff_weighted_average_v_before = #{
  #     pump_motor_eff_weighted_average_v_before
  #   } | pump_motor_eff_weighted_average_v_after = #{
  #     pump_motor_eff_weighted_average_v_after
  #   }")
  #   puts("### DEBUGGING: pump_motor_bhp_weighted_average_v_before = #{
  #     pump_motor_bhp_weighted_average_v_before
  #   } | pump_motor_bhp_weighted_average_v_after = #{
  #       pump_motor_bhp_weighted_average_v_after
  #     }")
  #   puts("### DEBUGGING: pump part load curve coeffi 1 = #{
  #     pump_var_part_load_curve_coeff1_weighted_avg_before
  #   } | coeff1_a = #{
  #       pump_var_part_load_curve_coeff1_weighted_avg_after
  #     }")
  #   puts("### DEBUGGING: pump part load curve coeffi 2 = #{
  #     pump_var_part_load_curve_coeff2_weighted_avg_before
  #   } | coeff2_a = #{
  #       pump_var_part_load_curve_coeff2_weighted_avg_after
  #     }")
  #   puts("### DEBUGGING: pump part load curve coeffi 3 = #{
  #     pump_var_part_load_curve_coeff3_weighted_avg_before
  #   } | coeff3_a = #{
  #     pump_var_part_load_curve_coeff3_weighted_avg_after
  #   }")
  #   puts("### DEBUGGING: pump part load curve coeffi 4 = #{
  #     pump_var_part_load_curve_coeff4_weighted_avg_before
  #   } | coeff4_a = #{
  #     pump_var_part_load_curve_coeff4_weighted_avg_after
  #   }")
  #   coefficient_set_different = false
  #   if (pump_var_part_load_curve_coeff1_weighted_avg_before !=
  #       pump_var_part_load_curve_coeff1_weighted_avg_after) ||
  #      (pump_var_part_load_curve_coeff2_weighted_avg_before !=
  #       pump_var_part_load_curve_coeff2_weighted_avg_after) ||
  #      (pump_var_part_load_curve_coeff3_weighted_avg_before !=
  #       pump_var_part_load_curve_coeff3_weighted_avg_after) ||
  #      (pump_var_part_load_curve_coeff4_weighted_avg_before !=
  #       pump_var_part_load_curve_coeff4_weighted_avg_after)
  #     coefficient_set_different = true
  #   end
  #   assert_equal(true, coefficient_set_different)

  #   # # check control specs
  #   # puts("### DEBUGGING: fraction_chw_hw_oat_reset_enabled_b = #{
  #   #   fraction_chw_hw_oat_reset_enabled_b
  #   # } | fraction_chw_hw_oat_reset_enabled_a = #{
  #   #     fraction_chw_hw_oat_reset_enabled_a
  #   #   }")
  #   # puts("### DEBUGGING: fraction_cw_oat_reset_enabled_b = #{
  #   #   fraction_cw_oat_reset_enabled_b
  #   # } | fraction_cw_oat_reset_enabled_a = #{
  #   #     fraction_cw_oat_reset_enabled_a
  #   #   }")
  #   # refute_equal(fraction_chw_hw_oat_reset_enabled_b, fraction_chw_hw_oat_reset_enabled_a)
  #   # assert_equal(fraction_cw_oat_reset_enabled_a, 1.0)
  # end

  # # supporting method: set weather, apply/not-apply measure, run/not-run simulation
  # def set_weather_and_apply_measure_and_run(
  #   test_name, measure, argument_map, osm_path, epw_path,
  #   run_model: false, model: nil, apply: true, expected_results: 'Success'
  # )
  #   assert(File.exist?(osm_path))
  #   assert(File.exist?(epw_path))
  #   ddy_path = "#{epw_path.gsub('.epw', '')}.ddy"

  #   # create run directory if it does not exist
  #   FileUtils.mkdir_p(run_dir(test_name))
  #   assert(File.exist?(run_dir(test_name)))

  #   # change into run directory for tests
  #   start_dir = Dir.pwd
  #   Dir.chdir run_dir(test_name)

  #   # remove prior runs if they exist
  #   FileUtils.rm_f(model_output_path(test_name))
  #   FileUtils.rm_f(report_path(test_name))

  #   # copy the osm and epw to the test directory
  #   new_osm_path = "#{run_dir(test_name)}/#{File.basename(osm_path)}"
  #   FileUtils.cp(osm_path, new_osm_path)
  #   new_epw_path = "#{run_dir(test_name)}/#{File.basename(epw_path)}"
  #   FileUtils.cp(epw_path, new_epw_path)

  #   # create an instance of a runner
  #   runner = OpenStudio::Measure::OSRunner.new(OpenStudio::WorkflowJSON.new)

  #   # load the test model
  #   model = load_model(new_osm_path) if model.nil?

  #   # set model weather file
  #   epw_file = OpenStudio::EpwFile.new(OpenStudio::Path.new(new_epw_path))
  #   OpenStudio::Model::WeatherFile.setWeatherFile(model, epw_file)
  #   assert(model.weatherFile.is_initialized)

  #   # set design days
  #   if File.exist?(ddy_path)

  #     # remove all the Design Day objects that are in the file
  #     model.getObjectsByType('OS:SizingPeriod:DesignDay'.to_IddObjectType).each(&:remove)

  #     # load ddy
  #     ddy_model = OpenStudio::EnergyPlus.loadAndTranslateIdf(ddy_path).get

  #     ddy_model.getDesignDays.sort.each do |d|
  #       # grab only the ones that matter
  #       ddy_list = [
  #         /Htg 99.6. Condns DB/, # Annual heating 99.6%
  #         /Clg .4. Condns WB=>MDB/, # Annual humidity (for cooling towers and evap coolers)
  #         /Clg .4. Condns DB=>MWB/, # Annual cooling
  #         /August .4. Condns DB=>MCWB/, # Monthly cooling DB=>MCWB (for solar-gain-driven cooling)
  #         /September .4. Condns DB=>MCWB/,
  #         /October .4. Condns DB=>MCWB/
  #       ]
  #       ddy_list.each do |ddy_name_regex|
  #         if d.name.get.to_s.match?(ddy_name_regex)
  #           runner.registerInfo("Adding object #{d.name}")

  #           # add the object to the existing model
  #           model.addObject(d.clone)
  #           break
  #         end
  #       end
  #     end

  #     # assert
  #     assert_equal(false, model.getDesignDays.empty?)
  #   end

  #   # adding output variables (for debugging)
  #   out_vars = [
  #     'Site Outdoor Air Drybulb Temperature',
  #     'Pump Electricity Rate',
  #     'Pump Mass Flow Rate',
  #     'Pump Outlet Temperature',
  #     'Chiller Cycling Ratio',
  #     'Chiller Electricity Rate',
  #     'Chiller Evaporator Outlet Temperature',
  #     'Chiller COP',
  #     'Cooling Tower Fan Electricity Rate',
  #     'Cooling Tower Inlet Temperature',
  #     'Cooling Tower Outlet Temperature',
  #     'Cooling Tower Heat Transfer Rate',
  #     'Cooling Tower Mass Flow Rate',
  #     'Cooling Tower Fan Part Load Ratio',
  #     'Cooling Tower Air Flow Rate Ratio',
  #     'Cooling Tower Operating Cells Count',
  #     'Boiler Heating Rate',
  #     'Boiler Inlet Temperature',
  #     'Boiler Outlet Temperature',
  #     'Boiler Mass Flow Rate',
  #     'Boiler Part Load Ratio',
  #     'Boiler Efficiency',
  #     'Boiler NaturalGas Rate'
  #   ]
  #   out_vars.each do |out_var_name|
  #     ov = OpenStudio::Model::OutputVariable.new('ov', model)
  #     ov.setKeyValue('*')
  #     ov.setReportingFrequency('timestep')
  #     ov.setVariableName(out_var_name)
  #   end
  #   model.getOutputControlFiles.setOutputCSV(true)

  #   if apply
  #     # run the measure
  #     puts "\nAPPLYING MEASURE..."
  #     measure.run(model, runner, argument_map)
  #     result = runner.result
  #     result_success = result.value.valueName == 'Success'
  #     assert_equal(expected_results, result.value.valueName)

  #     # Show the output
  #     show_output(result)
  #   end

  #   # Save model
  #   model.save(model_output_path(test_name), true)

  #   if run_model
  #     puts "\nRUNNING MODEL..."

  #     std = Standard.build('90.1-2013')
  #     std.model_run_simulation_and_log_errors(model, run_dir(test_name))

  #     # Check that the model ran successfully
  #     assert(File.exist?(sql_path(test_name)))
  #   end

  #   # change back directory
  #   Dir.chdir(start_dir)

  #   result
  # end
end
