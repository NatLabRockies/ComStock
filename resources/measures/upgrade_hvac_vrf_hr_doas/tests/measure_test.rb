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
require 'json'
require 'fileutils'
require 'minitest/autorun'
require_relative '../measure'
require_relative '../../../../test/helpers/minitest_helper'

# only necessary to include here if annual simulation request and the measure doesn't require openstudio-standards
# require 'comstock-typical'

class HvacVrfHrDoasTest < Minitest::Test
  # return file paths to test models in test directory
  def models_for_tests
    paths = Dir.glob(File.join(File.dirname(__FILE__), '../../../tests/models/*.osm'))
    paths.map { |path| File.expand_path(path) }
  end

  # return file paths to epw files in test directory
  def epws_for_tests
    paths = Dir.glob(File.join(File.dirname(__FILE__), '../../../tests/weather/*.epw'))
    paths.map { |path| File.expand_path(path) }
  end

  def load_model(osm_path)
    translator = OpenStudio::OSVersion::VersionTranslator.new
    model = translator.loadModel(OpenStudio::Path.new(osm_path))
    assert(!model.empty?)
    model.get
  end

  def run_dir(test_name)
    # always generate test output in specially named 'output' directory so result files are not made part of the measure
    "#{File.dirname(__FILE__)}/output/#{test_name}"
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

  # applies the measure and then runs the model
  def apply_measure_and_run(test_name, measure, argument_map, osm_path, epw_path, run_model: false)
    assert(File.exist?(osm_path))
    assert(File.exist?(epw_path))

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
    model = load_model(new_osm_path)

    # set model weather file
    epw_file = OpenStudio::EpwFile.new(OpenStudio::Path.new(new_epw_path))
    OpenStudio::Model::WeatherFile.setWeatherFile(model, epw_file)
    assert(model.weatherFile.is_initialized)

    # run the measure
    puts "\nAPPLYING MEASURE..."
    measure.run(model, runner, argument_map)
    result = runner.result
    result_success = result.value.valueName == 'Success'

    # show the output
    show_output(result)

    # save model
    model.save(model_output_path(test_name), true)

    if run_model && result_success
      puts "\nRUNNING MODEL..."

      std = Standard.build('90.1-2013')
      std.model_run_simulation_and_log_errors(model, run_dir(test_name))

      # check that the model ran successfully
      assert(File.exist?(sql_path(test_name)))
    end

    # change back directory
    Dir.chdir(start_dir)

    result
  end

  def test_number_of_arguments_and_argument_names
    # This test ensures that the current test is matched to the measure inputs
    test_name = 'test_number_of_arguments_and_argument_names'
    puts "\n######\nTEST:#{test_name}\n######\n"

    # Create an instance of the measure
    measure = HvacVrfHrDoas.new

    # Make an empty model
    model = OpenStudio::Model::Model.new

    # Get arguments and test that they are what we are expecting
    arguments = measure.arguments(model)
    assert_equal(4, arguments.size)
    assert_equal('vrf_defrost_strategy', arguments[0].name)
    assert_equal('disable_defrost', arguments[1].name)
    assert_equal('upsizing_allowance_pct', arguments[2].name)
    assert_equal('apply_measure', arguments[3].name)
  end

  def data_point_ordering_check(lookup_table_in_hash)
    tables = lookup_table_in_hash[:tables][:curves][:table]

    tables.each do |table|
      next unless table[:form] == 'MultiVariableLookupTable'

      puts("--- checking table format: #{table[:name]}")

      # Extract and sort data_point keys numerically
      points = table.select { |k, _| k.to_s.match?(/^data_point\d+$/) }
                    .sort_by { |k, _| k.to_s.match(/\d+/)[0].to_i }
                    .map { |_, v| v.split(',').first(2).map(&:to_f) }

      # Now check if x2 varies first (should see repeated x1s for several rows)
      points.transpose

      # Build pairs and check how they vary
      points[0]
      x1_first_changes = 0
      x2_first_changes = 0

      points.each_cons(2) do |(x1a, x2a), (x1b, x2b)|
        if x1a != x1b && x2a == x2b
          x1_first_changes += 1
        elsif x1a == x1b && x2a != x2b
          x2_first_changes += 1
        end
      end

      # If x1 changes more frequently while x2 is stable, the ordering is wrong
      assert(x2_first_changes >= x1_first_changes, 'Invalid data point order: x1 varies before x2 in some cases')
    end
  end

  def test_table_lookup_format
    # This test ensures the format of lookup tables
    test_name = 'test_lookup_table_format'
    puts "\n######\nTEST:#{test_name}\n######\n"

    path_to_jsons = "#{__dir__}/../resources/*.json"
    json_files = Dir.glob(path_to_jsons)
    json_files.each do |file_path|
      content = File.read(file_path)
      hash = JSON.parse(content, symbolize_names: true)

      # Now `hash` is your Ruby hash from JSON
      # You can insert your test logic here
      assert(hash[:tables], "Missing :tables key in #{file_path}")

      # check lookup table format
      data_point_ordering_check(hash)
    rescue JSON::ParserError => e
      flunk "JSON parsing failed for #{file_path}: #{e.message}"
    end
  end

  # The 25 % upsizing allowance must raise outdoor unit capacity in a heating-dominant climate. From 2025-04 it had no
  # effect: the capacity curves became TableLookup objects, and Curve#evaluate returns -9999 for those, which inverted
  # the heating-dominant check.
  def test_upsizing_raises_capacity_in_heating_dominant_climate
    test_name = 'test_upsizing_heating_dominant'
    puts "\n######\nTEST:#{test_name}\n######\n"

    base_osm_path = models_for_tests.find { |x| File.basename(x, '.osm') == 'Small_Office_2A' }
    epw_path = epws_for_tests.find { |x| File.basename(x, '.epw') == 'USA_AK_Fairbanks.Intl.AP.702610_TMY3' }
    refute_nil(base_osm_path)
    refute_nil(epw_path)

    # the sizing run uses the model's design days, not the weather file, so give the model Fairbanks design days
    model = load_model(base_osm_path)
    assert(OpenstudioStandards::Weather.model_set_design_days(model, ddy_file_path: epw_path.sub('.epw', '.ddy')))
    FileUtils.mkdir_p(run_dir("#{test_name}_input"))
    osm_path = "#{run_dir("#{test_name}_input")}/Small_Office_2A_Fairbanks_design_days.osm"
    model.save(osm_path, true)

    measure = HvacVrfHrDoas.new
    arguments = measure.arguments(model)
    values = { 'vrf_defrost_strategy' => 'reverse-cycle', 'disable_defrost' => false,
               'upsizing_allowance_pct' => 25.0, 'apply_measure' => true }
    argument_map = OpenStudio::Measure::OSArgumentMap.new
    arguments.each do |arg|
      next unless values.key?(arg.name)

      new_arg = arg.clone
      assert(new_arg.setValue(values[arg.name]))
      argument_map[arg.name] = new_arg
    end

    result = apply_measure_and_run(test_name, measure, argument_map, osm_path, epw_path, run_model: false)
    assert_equal('Success', result.value.valueName)

    # the measure logs each outdoor unit's heating capacity before (autosized) and after upsizing
    infos = result.info.map(&:logMessage)
    before = infos.filter_map { |m| m[/outdoor unit heating capacity before = ([\d.eE+-]+) W/, 1]&.to_f }
    after = infos.filter_map { |m| m[/outdoor unit heating capacity after = ([\d.eE+-]+) W/, 1]&.to_f }
    refute_empty(before)
    assert_equal(before.size, after.size)
    ratios = before.zip(after).map { |b, a| a / b }
    puts "outdoor unit heating capacity after / before: #{ratios.map { |r| r.round(3) }}"
    assert(ratios.any? { |r| r > 1.01 }, 'No outdoor unit was upsized in a heating-dominant climate')
    assert(ratios.all? { |r| r <= 1.26 }, 'An outdoor unit was upsized beyond the 25 % allowance')
  end

  # create an array of hashes with model name, weather, and expected result
  def models_to_test
    test_sets = []

    # test: warm weather
    test_sets << {
      model: 'Small_Office_2A',
      weather: 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16',
      result: 'Success',
      lookup_table_test: {
        table_name: 'HCAPFT_Daikin_RELQ_100CR_120MBH',
        ind1: 16.111,
        ind2: -30.0,
        dep: 0.579
      }
    }
    # test: cold weather
    test_sets << {
      model: 'Small_Office_2A',
      weather: 'USA_AK_Fairbanks.Intl.AP.702610_TMY3',
      result: 'Success',
      lookup_table_test: {
        table_name: 'CCAPFT_Daikin_RELQ_100CR_120MBH',
        ind1: 13.889,
        ind2: -39.444,
        dep: 0.587
      }
    }
    # test: too many indoor units
    test_sets << {
      model: 'Outpatient_VAV_chiller_PFP_boxes',
      weather: 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16',
      result: 'NA'
    }
    # test: floor area too large
    test_sets << {
      model: 'SecondarySchool_PTHP',
      weather: 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16',
      result: 'NA'
    }
    # test: not applicable building type
    test_sets << {
      model: 'Quick_Service_Restaurant_CA',
      weather: 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16',
      result: 'NA'
    }
    # test: not applicable building type
    test_sets << {
      model: 'Restaurant_5B',
      weather: 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16',
      result: 'NA'
    }
    # test: not applicable hvac type
    test_sets << {
      model: 'Residential_AC_with_electric_baseboard_heat_3B',
      weather: 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16',
      result: 'NA'
    }
    # test: not applicable hvac type
    test_sets << {
      model: 'LargeOffice_VAV_district_chw_hw',
      weather: 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16',
      result: 'NA'
    }

    test_sets
  end

  def test_models
    test_name = 'test_models'
    puts "\n######\nTEST:#{test_name}\n######\n"

    models_to_test.each do |set|
      # a folder for each run: that of an earlier run of the same model can still be in use
      instance_test_name = "#{set[:model]}_#{set[:weather].split('_').first}"
      puts "instance test name: #{instance_test_name}"
      osm_path = models_for_tests.select { |x| set[:model] == File.basename(x, '.osm') }
      epw_path = epws_for_tests.select { |x| set[:weather] == File.basename(x, '.epw') }
      assert(!osm_path.empty?)
      assert(!epw_path.empty?)
      osm_path = osm_path[0]
      epw_path = epw_path[0]

      # create an instance of the measure
      measure = HvacVrfHrDoas.new

      # load the model; only used here for populating arguments
      model = load_model(osm_path)

      # set arguments here; will vary by measure
      arguments = measure.arguments(model)
      argument_map = OpenStudio::Measure::OSArgumentMap.new

      # set arguments: choice of economizer
      vrf_defrost_strategy = arguments[0].clone
      assert(vrf_defrost_strategy.setValue('reverse-cycle'))
      argument_map['vrf_defrost_strategy'] = vrf_defrost_strategy

      # set arguments: changeover temperature C
      disable_defrost = arguments[1].clone
      assert(disable_defrost.setValue(false))
      argument_map['disable_defrost'] = disable_defrost

      # set arguments: changeover temperature C
      upsizing_allowance_pct = arguments[2].clone
      assert(upsizing_allowance_pct.setValue(25.0))
      argument_map['upsizing_allowance_pct'] = upsizing_allowance_pct

      # set arguments: apply measure
      apply_measure = arguments[3].clone
      assert(apply_measure.setValue(true))
      argument_map['apply_measure'] = apply_measure

      # apply the measure to the model and optionally run the model
      result = apply_measure_and_run(instance_test_name, measure, argument_map, osm_path, epw_path, run_model: false)
      model = load_model(model_output_path(instance_test_name))

      # check the measure result; result values will equal Success, Fail, or Not Applicable (NA)
      # also check the amount of warnings, info, and error messages
      # use if or case statements to change expected assertion depending on model characteristics
      assert(result.value.valueName == set[:result])

      next unless set[:result] == 'Success'

      runner = OpenStudio::Measure::OSRunner.new(OpenStudio::WorkflowJSON.new)
      # Check if lookup table is available
      lookup_table_name = set[:lookup_table_test][:table_name]
      table_multivar_lookups = model.getTableLookups
      lookup_table = table_multivar_lookups.find { |table| table.name.to_s == lookup_table_name }
      refute_nil(lookup_table, "Cannot find table named #{lookup_table_name} from model.")

      # Compare table lookup value against hard-coded values
      dep_var_ref = set[:lookup_table_test][:dep]
      dep_var = HvacVrfHrDoas.get_dep_var_from_lookup_table_with_two_ind_var(runner, lookup_table,
                                                                             set[:lookup_table_test][:ind1], set[:lookup_table_test][:ind2])
      puts('### lookup table test')
      puts("--- lookup_table_name = #{lookup_table_name}")
      puts("--- input_var1 = #{set[:lookup_table_test][:ind1]} | input_var2 = #{set[:lookup_table_test][:ind2]}")
      puts("--- dep_var reference = #{dep_var_ref} | dep_var from model = #{dep_var}")
      assert_in_epsilon(dep_var_ref, dep_var, 0.01,
                        "Table lookup value test didn't pass: table name = #{lookup_table_name} | ind_var1 = #{set[:lookup_table_test][:ind1]} | ind_var2 = #{set[:lookup_table_test][:ind2]} | expected #{dep_var_ref} but got #{dep_var}")
    end
  end

  # ---------------------------------------------------------------------------------------------------------------------
  # what the measure builds. A sizing run takes most of the time of a test, and nothing but capacities, air flows and
  # efficiencies depends on it, so these tests answer for it
  # ---------------------------------------------------------------------------------------------------------------------

  # answers for the sizing run of the measure. In place of the results of one, the equipment the measure added gets sizes, which
  # the standard needs to give it efficiencies
  module SkipSizingRun
    COOLING_W = 40_000.0
    AIR_FLOW_M3_PER_S = 1.0
    UNIT_W = 40_000.0

    class << self
      attr_accessor :answer, :runs, :there_before

      def size(model)
        added = ->(objects) { objects.reject { |object| there_before.include?(object.handle.to_s) } }
        added.call(model.getCoilCoolingDXTwoSpeeds).each { |coil| coil.setRatedHighSpeedTotalCoolingCapacity(COOLING_W) }
        added.call(model.getCoilCoolingDXSingleSpeeds).each { |coil| coil.setRatedTotalCoolingCapacity(COOLING_W) }
        added.call(model.getFanConstantVolumes + model.getFanOnOffs).each { |fan| fan.setMaximumFlowRate(AIR_FLOW_M3_PER_S) }
        added.call(model.getAirConditionerVariableRefrigerantFlows).each do |unit|
          unit.setGrossRatedTotalCoolingCapacity(UNIT_W)
          unit.setGrossRatedHeatingCapacity(UNIT_W)
        end
      end
    end

    def model_run_sizing_run(model, *arguments)
      SkipSizingRun.runs = SkipSizingRun.runs.to_i + 1
      return super if SkipSizingRun.answer.nil?

      SkipSizingRun.size(model)
      SkipSizingRun.answer == 'success'
    end
  end
  Standard.prepend(SkipSizingRun)

  def teardown
    SkipSizingRun.answer = nil
  end

  # load a test model by its name
  def load_test_model(name)
    load_model(models_for_tests.find { |path| File.basename(path, '.osm') == name })
  end

  # give a model a weather file that is there, which a sizing run needs. The design days stay the model's own
  def set_weather_file(model)
    path = epws_for_tests.find { |epw_path| File.basename(epw_path, '.epw') == 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16' }
    refute_nil(path)
    assert(OpenStudio::Model::WeatherFile.setWeatherFile(model, OpenStudio::EpwFile.new(OpenStudio::Path.new(File.expand_path(path)))).is_initialized)
  end

  # apply the measure to a model
  # @param sizing [String, nil] how the sizing run ends, 'success' or 'failure', or nil to make one
  # @param values [Hash] arguments of the measure that are not the default
  # @return [Array] result of the measure, and what the measure returned
  def apply_measure(model, sizing: 'success', measure: HvacVrfHrDoas.new, values: {})
    SkipSizingRun.answer = sizing
    SkipSizingRun.runs = 0
    SkipSizingRun.there_before = model.modelObjects.to_set { |object| object.handle.to_s }
    argument_map = OpenStudio::Measure::OSArgumentMap.new
    measure.arguments(model).each do |argument|
      argument = argument.clone
      assert(argument.setValue(values[argument.name])) if values.key?(argument.name)
      argument_map[argument.name] = argument
    end
    runner = OpenStudio::Measure::OSRunner.new(OpenStudio::WorkflowJSON.new)
    returned = measure.run(model, runner, argument_map)
    [runner.result, returned]
  end

  def assert_success(result)
    assert_equal('Success', result.value.valueName, result.stepErrors.join("\n"))
    assert_empty(result.stepErrors)
  end

  def set_climate_zone(model, climate_zone)
    model.getClimateZones.clear
    model.getClimateZones.setClimateZone('ASHRAE', climate_zone)
  end

  # give every space of a zone an outdoor air flow rate and nothing else
  def set_outdoor_air(zone, flow_m3_per_s)
    zone.spaces.each do |space|
      outdoor_air = OpenStudio::Model::DesignSpecificationOutdoorAir.new(space.model)
      assert(outdoor_air.setOutdoorAirFlowRate(flow_m3_per_s))
      assert(space.setDesignSpecificationOutdoorAir(outdoor_air))
    end
  end

  # give a zone a space type of its own
  def set_space_type(zone, building_type, space_type_name, equipment_w_per_m2: 0.0)
    space_type = OpenStudio::Model::SpaceType.new(zone.model)
    space_type.setStandardsBuildingType(building_type)
    space_type.setStandardsSpaceType(space_type_name)
    definition = OpenStudio::Model::ElectricEquipmentDefinition.new(zone.model)
    definition.setWattsperSpaceFloorArea(equipment_w_per_m2)
    OpenStudio::Model::ElectricEquipment.new(definition).setSpaceType(space_type)
    zone.spaces.each { |space| assert(space.setSpaceType(space_type)) }
  end

  def sorted_air_loops(model)
    model.getAirLoopHVACs.sort_by(&:nameString)
  end

  def sorted_units(model)
    model.getAirConditionerVariableRefrigerantFlows.sort_by(&:nameString)
  end

  # components of an air loop between its nodes, in the order of the air stream
  def supply_components(air_loop)
    air_loop.supplyComponents.reject { |component| component.to_Node.is_initialized }
  end

  # the DOAS of a model that has one
  def doas_of(model)
    loops = model.getAirLoopHVACs.select { |air_loop| air_loop.nameString.end_with?('Zone DOAS') }
    assert_equal(1, loops.size)
    loops.first
  end

  def zone_terminals(zone)
    zone.equipment.filter_map { |equipment| equipment.to_ZoneHVACTerminalUnitVariableRefrigerantFlow }.select(&:is_initialized).map(&:get)
  end

  # zone of a terminal unit in the terminal list of an outdoor unit
  def zone_of(terminal)
    terminal.thermalZone.get
  end

  # text of the objects of a model, by handle
  def object_texts(model)
    model.modelObjects.to_h { |object| [object.handle.to_s, object.to_s] }
  end

  # check that no object of a type hangs loose: everything on the air or water side belongs to something
  def assert_no_orphans(model)
    coils = model.getCoilHeatingWaters + model.getCoilCoolingWaters
    loose = coils.reject { |coil| coil.airLoopHVAC.is_initialized || coil.containingHVACComponent.is_initialized || coil.containingZoneHVACComponent.is_initialized }
    assert_empty(loose.map(&:nameString), 'water coils without an air loop')
    loose = model.getAirTerminalSingleDuctVAVReheats.reject { |terminal| terminal.airLoopHVAC.is_initialized }
    assert_empty(loose.map(&:nameString), 'air terminals without an air loop')
  end

  # curves of the outdoor unit that are formulas: coefficients, limits of x and y and limits of the output.
  # They are from the component of the Daikin REYQ 72 in resources, but the first, which the measure states
  FORMULA_CURVES = {
    'coolingEnergyInputRatioModifierFunctionofLowPartLoadRatioCurve' =>
      { cubic: [0.431522, -2.159775, 6.030002, -3.301749], x: [0.25, 1.0], out: [0.272542771, 1.0] },
    'coolingCombinationRatioCorrectionFactorCurve' => { cubic: [0.24034, -0.21873, 1.97941, -1.02636], x: [0.5, 2.0], out: [0.5, 1.056] },
    'coolingPartLoadFractionCorrelationCurve' => { cubic: [0.85, 0.15, 0.0, 0.0], x: [1.0, 1.0] },
    'heatingEnergyInputRatioModifierFunctionofLowPartLoadRatioCurve' =>
      { cubic: [0.0750915750915747, 0.650183150183151, 0.274725274725274, 0.0], x: [0.25, 1.0], out: [0.0, 1.0] },
    'heatingCombinationRatioCorrectionFactorCurve' => { cubic: [0.1798, 0.27582, 0.9283, -0.38], x: [0.5, 2.0], out: [0.5, 1.267] },
    'heatingPartLoadFractionCorrelationCurve' => { cubic: [0.85, 0.15, 0.0, 0.0], x: [1.0, 1.0] },
    'defrostEnergyInputRatioModifierFunctionofTemperatureCurve' =>
      { biquadratic: [-1.62029136837914, 0.185729298564168, -0.00388350127991693, -0.00812300236385988, 0.000283499777116409, 0.000458343817756018],
        x: [13.9, 23.9], y: [-5.0, 50.0], out: [0.27, 1.15] },
    'pipingCorrectionFactorforLengthinCoolingModeCurve' =>
      { biquadratic: [2.0388158625, -0.0024260645, 3.5512e-06, -1.6858129772, 0.668703358, -4.5706e-05], x: [7.62, 182.88], y: [0.8, 1.5] }
  }.freeze

  # curves of the outdoor unit that are tables, from performance_maps_Daikin_RELQ_100CR_120MBH.json
  TABLE_CURVES = {
    'coolingCapacityRatioModifierFunctionofLowTemperatureCurve' => 'CCAPFT_Daikin_RELQ_100CR_120MBH',
    'coolingEnergyInputRatioModifierFunctionofLowTemperatureCurve' => 'CEIRFT_Daikin_RELQ_100CR_120MBH',
    'heatingCapacityRatioModifierFunctionofLowTemperatureCurve' => 'HCAPFT_Daikin_RELQ_100CR_120MBH',
    'heatingEnergyInputRatioModifierFunctionofLowTemperatureCurve' => 'HEIRFT_Daikin_RELQ_100CR_120MBH'
  }.freeze

  # curves the outdoor unit must not have: one curve covers the whole range of temperature or part load ratio
  NO_CURVES = %w[
    coolingCapacityRatioBoundaryCurve coolingCapacityRatioModifierFunctionofHighTemperatureCurve
    coolingEnergyInputRatioBoundaryCurve coolingEnergyInputRatioModifierFunctionofHighTemperatureCurve
    coolingEnergyInputRatioModifierFunctionofHighPartLoadRatioCurve
    heatingCapacityRatioBoundaryCurve heatingCapacityRatioModifierFunctionofHighTemperatureCurve
    heatingEnergyInputRatioBoundaryCurve heatingEnergyInputRatioModifierFunctionofHighTemperatureCurve
    heatingEnergyInputRatioModifierFunctionofHighPartLoadRatioCurve
    pipingCorrectionFactorforLengthinHeatingModeCurve
  ].freeze

  # what the outdoor unit has beside its curves, capacities, COPs and pipe lengths
  UNIT_SETTINGS = {
    'minimumOutdoorTemperatureinCoolingMode' => -5.0, 'maximumOutdoorTemperatureinCoolingMode' => 43.0,
    'minimumOutdoorTemperatureinHeatingMode' => -30.0, 'maximumOutdoorTemperatureinHeatingMode' => 30.0,
    'minimumOutdoorTemperatureinHeatRecoveryMode' => 0.0, 'maximumOutdoorTemperatureinHeatRecoveryMode' => 20.0,
    'heatingPerformanceCurveOutdoorTemperatureType' => 'WetBulbTemperature', 'minimumHeatPumpPartLoadRatio' => 0.25,
    'masterThermostatPriorityControlType' => 'LoadPriority', 'heatPumpWasteHeatRecovery' => true, 'fuelType' => 'Electricity',
    'initialHeatRecoveryCoolingCapacityFraction' => 0.5, 'heatRecoveryCoolingCapacityTimeConstant' => 0.083,
    'initialHeatRecoveryCoolingEnergyFraction' => 1.0, 'heatRecoveryCoolingEnergyTimeConstant' => 0.0,
    'initialHeatRecoveryHeatingCapacityFraction' => 0.5, 'heatRecoveryHeatingCapacityTimeConstant' => 0.083,
    'initialHeatRecoveryHeatingEnergyFraction' => 0.5, 'heatRecoveryHeatingEnergyTimeConstant' => 0.0,
    'ratedHeatingCapacitySizingRatio' => 1.0, 'pipingCorrectionFactorforHeightinCoolingModeCoefficient' => -0.000386,
    'pipingCorrectionFactorforHeightinHeatingModeCoefficient' => 0.0, 'crankcaseHeaterPowerperCompressor' => 15.0,
    # TODO: the data of the Daikin unit has 1 compressor, which the measure reads and does not apply
    'numberofCompressors' => 3, 'ratioofCompressorSizetoTotalCompressorCapacity' => 0.33,
    'maximumOutdoorDrybulbTemperatureforCrankcaseHeater' => 7.0, 'defrostStrategy' => 'ReverseCycle', 'defrostControl' => 'OnDemand',
    'defrostTimePeriodFraction' => 0.058333, 'resistiveDefrostHeaterCapacity' => 1.0e-7,
    'maximumOutdoorDrybulbTemperatureforDefrostOperation' => 7.0
  }.freeze

  # check the performance and the controls of an outdoor unit, whose capacity is that of SkipSizingRun
  # @param table_names [Boolean] whether its tables have the names of the data, which only those of the first unit of a model have
  def check_unit(unit, table_names: true)
    # COPs of an air cooled heat recovery unit of 40 kW, on the lines of 5.520555 - 0.022 / kW and 4.829407 - 0.009 / kW
    assert_in_delta(4.641, unit.grossRatedCoolingCOP, 1e-9)
    assert_in_delta(4.469, unit.ratedHeatingCOP, 1e-9)
    UNIT_SETTINGS.each do |name, expected|
      value = unit.public_send(name)
      value = value.get if value.respond_to?(:is_initialized)
      expected.is_a?(Numeric) ? assert_in_delta(expected, value, 1e-9, name) : assert_equal(expected, value, name)
    end
    NO_CURVES.each { |name| refute(unit.public_send(name).is_initialized, name) }
    # the master zone, which load priority does not use, is the one of the first terminal
    assert_equal(zone_of(unit.terminals.first).nameString, unit.zoneforMasterThermostatLocation.get.nameString)

    FORMULA_CURVES.each do |name, expected|
      curve = unit.public_send(name).get
      kind = expected.key?(:cubic) ? :cubic : :biquadratic
      curve = kind == :cubic ? curve.to_CurveCubic.get : curve.to_CurveBiquadratic.get
      ys = expected.fetch(:y, [0.0])
      # inside the limits, at them and beyond them, where the curve has its value at the limit
      [expected[:x].first - 1.0, expected[:x].first, expected[:x].sum / 2, expected[:x].last, expected[:x].last + 1.0].each do |x|
        [ys.first - 1.0, ys.first, ys.sum / ys.size, ys.last, ys.last + 1.0].uniq.each do |y|
          c = expected[kind]
          at_x = x.clamp(*expected[:x])
          at_y = y.clamp(ys.first, ys.last)
          value = kind == :cubic ? c[0] + (c[1] * at_x) + (c[2] * (at_x**2)) + (c[3] * (at_x**3)) : c[0] + (c[1] * at_x) + (c[2] * (at_x**2)) + (c[3] * at_y) + (c[4] * (at_y**2)) + (c[5] * at_x * at_y)
          value = value.clamp(*expected[:out]) if expected.key?(:out)
          assert_in_delta(value, kind == :cubic ? curve.evaluate(x) : curve.evaluate(x, y), 1e-9, "#{name} at #{x}, #{y}")
        end
      end
    end

    data = JSON.parse(File.read("#{__dir__}/../resources/performance_maps_Daikin_RELQ_100CR_120MBH.json"))['tables']['curves']['table']
    TABLE_CURVES.each do |name, table_name|
      expected = data.find { |table| table['name'] == table_name }
      table = unit.public_send(name).get.to_TableLookup.get
      assert_equal(table_name, table.nameString) if table_names
      assert_in_delta(1.0, table.normalizationDivisor, 1e-9)
      refute(table.minimumOutput.is_initialized)
      refute(table.maximumOutput.is_initialized)
      assert_equal('Dimensionless', table.outputUnitType)
      variables = table.independentVariables
      assert_equal(2, variables.size)
      variables.each_with_index do |variable, index|
        assert_equal(expected.values_at("minimum_independent_variable_#{index + 1}", "maximum_independent_variable_#{index + 1}").map(&:to_f), [variable.minimumValue.get, variable.maximumValue.get])
        assert_equal(%w[Linear Constant Temperature], [variable.interpolationMethod, variable.extrapolationMethod, variable.unitType], table_name)
      end
      points = expected.select { |key, _| key.start_with?('data_point') }.values.map { |point| point.split(',').map(&:to_f) }
      assert_equal(points.size, table.outputValues.size)
      first, second = variables.map { |variable| variable.values.to_a }
      assert_equal([first.sort.uniq, second.sort.uniq], [first, second])
      points.each do |x, y, value|
        assert_in_delta(value, table.outputValues[(first.index(x) * second.size) + second.index(y)], 1e-9, "#{table_name} at #{x}, #{y}")
      end
    end
  end

  # effectiveness of the wheel at fractions of the nominal air flow
  # TODO: at 75% the measure states 0.78, 0.68, 0.78 and 0.60 for the ERV and 0.86 and 0.84 for the HRV. The wheels have other
  # values there, because the measure sets the values on curves that stay divided by the 0.7, 0.6, 0.75 and 0.6 the standards
  # give a new wheel. The HRV recovers more than all heat at 75% of the air flow
  EFFECTIVENESS = {
    'ERV' => { ['sensible', 'Heating'] => { 1.0 => 0.75, 0.75 => 0.835714 }, ['latent', 'Heating'] => { 1.0 => 0.61, 0.75 => 0.691333 },
               ['sensible', 'Cooling'] => { 1.0 => 0.75, 0.75 => 0.78 }, ['latent', 'Cooling'] => { 1.0 => 0.55, 0.75 => 0.55 } },
    'HRV' => { ['sensible', 'Heating'] => { 1.0 => 0.84, 0.75 => 1.032 }, ['latent', 'Heating'] => { 1.0 => 0.0, 0.75 => 0.0 },
               ['sensible', 'Cooling'] => { 1.0 => 0.83, 0.75 => 0.9296 }, ['latent', 'Cooling'] => { 1.0 => 0.0, 0.75 => 0.0 } }
  }.freeze

  # check the DOAS: its zones, components, controls and energy recovery
  # @param zones [Array<OpenStudio::Model::ThermalZone>] zones it is to serve
  # @param type [String] 'ERV' or 'HRV'
  # @param tag [String] what the names of the EMS objects of the wheel start with
  # @param zones_in_name [Integer] number of zones its name gives, which counts those without outdoor air
  # @param number [String] what the names of the loop and the fans end with, where the model had such names already
  def check_doas(air_loop, zones, type, tag, zones_in_name: zones.size, number: '')
    name = air_loop.nameString
    model = air_loop.model
    cooling_c = type == 'ERV' ? 12.7778 : 15.5556
    assert_equal("#{zones_in_name} Zone DOAS#{number}", name)
    assert_equal(zones.map(&:nameString).sort, air_loop.thermalZones.map(&:nameString).sort)
    types = supply_components(air_loop).map { |component| component.iddObjectType.valueName }
    assert_equal(%w[OS_Fan_ConstantVolume OS_AirLoopHVAC_OutdoorAirSystem OS_Coil_Cooling_DX_TwoSpeed OS_Coil_Heating_Electric OS_Fan_ConstantVolume], types)
    exhaust_fan, outdoor_air, cooling, heating, supply_fan = supply_components(air_loop)
    assert_equal(["DOAS Exhaust Fan#{number}", "#{name} OA System", "#{name} Backup Htg Coil", "DOAS Supply Fan#{number}"], [exhaust_fan, outdoor_air, heating, supply_fan].map(&:nameString))
    assert(cooling.nameString.start_with?("#{name} 2spd DX Clg Coil"), cooling.nameString)
    # 2.5 in. of water for the supply and 1.5 in. for the exhaust
    pressures = [supply_fan, exhaust_fan].map { |fan| fan.to_FanConstantVolume.get.pressureRise }
    assert_in_delta(622.722, pressures.first, 0.01)
    assert_in_delta(373.633, pressures.last, 0.01)
    [supply_fan, exhaust_fan].map { |fan| fan.to_FanConstantVolume.get }.each do |fan|
      assert_equal('DOAS Fans', fan.endUseSubcategory, fan.nameString)
      assert_always(1.0, fan.availabilitySchedule, fan.nameString)
    end

    # controls
    assert_in_delta(0.9, air_loop.designReturnAirFlowFractionofSupplyAirFlow, 1e-9)
    schedule = air_loop.availabilitySchedule.to_ScheduleRuleset.get
    assert_equal("#{zones.size} zone Occ Sch#{number}", schedule.nameString)
    occupied = OpenstudioStandards::ThermalZone.thermal_zones_get_occupancy_schedule(air_loop.thermalZones, occupied_percentage_threshold: 0.05)
    hours = [occupied, schedule].map { |ruleset| OpenstudioStandards::Schedules.schedule_ruleset_get_hourly_values(ruleset).to_a }
    assert_equal(8760, hours.first.size)
    assert_equal(hours.first, hours.last)
    occupied.remove
    assert_equal('CycleOnAnyZoneFansOnly', air_loop.nightCycleControlType)
    managers = air_loop.supplyOutletNode.setpointManagers
    assert_equal(["#{name} Outdoor Air Reset Manager"], managers.map(&:nameString))
    reset = managers.first.to_SetpointManagerOutdoorAirReset.get
    assert_equal('Temperature', reset.controlVariable)
    assert_equal([15.5556, 19.4444, 21.1111, cooling_c],
                 [reset.outdoorLowTemperature, reset.setpointatOutdoorLowTemperature, reset.outdoorHighTemperature, reset.setpointatOutdoorHighTemperature])
    sizing = air_loop.sizingSystem
    assert_equal([cooling_c, 19.4444, true, true, 'VentilationRequirement', 'Coincident', 'ZoneSum', 1.0],
                 [sizing.centralCoolingDesignSupplyAirTemperature, sizing.centralHeatingDesignSupplyAirTemperature, sizing.allOutdoorAirinCooling, sizing.allOutdoorAirinHeating, sizing.typeofLoadtoSizeOn,
                  sizing.sizingOption, sizing.systemOutdoorAirMethod, sizing.centralHeatingMaximumSystemAirFlowRatio.get])
    controller = outdoor_air.to_AirLoopHVACOutdoorAirSystem.get.getControllerOutdoorAir
    assert_equal(%w[NoEconomizer FixedMinimum BypassWhenWithinEconomizerLimits],
                 [controller.getEconomizerControlType, controller.getMinimumLimitType, controller.getHeatRecoveryBypassControlType.get])
    assert_always(1.0, controller.minimumFractionofOutdoorAirSchedule.get, 'minimum outdoor air fraction')
    refute(controller.maximumFractionofOutdoorAirSchedule.is_initialized)
    limits = [controller.getEconomizerMinimumLimitDryBulbTemperature, controller.getEconomizerMaximumLimitDryBulbTemperature, controller.getEconomizerMaximumLimitEnthalpy]
    assert_equal([false] * 3, limits.map(&:is_initialized))
    assert_equal('ZoneSum', controller.controllerMechanicalVentilation.systemOutdoorAirMethod)
    zones.each do |zone|
      zone_sizing = zone.sizingZone
      assert(zone_sizing.accountforDedicatedOutdoorAirSystem, zone.nameString)
      assert_equal([cooling_c, 19.4444], [zone_sizing.dedicatedOutdoorAirLowSetpointTemperatureforDesign.get, zone_sizing.dedicatedOutdoorAirHighSetpointTemperatureforDesign.get], zone.nameString)
      assert_equal(['NeutralSupplyAir', 1.0], [zone_sizing.dedicatedOutdoorAirSystemControlStrategy, zone_sizing.heatingMaximumAirFlowFraction], zone.nameString)
    end

    # energy recovery
    oa_system = outdoor_air.to_AirLoopHVACOutdoorAirSystem.get
    components = oa_system.oaComponents.reject { |component| component.to_Node.is_initialized }
    assert_equal(["#{name} ERV"], components.map(&:nameString))
    wheel = components.first.to_HeatExchangerAirToAirSensibleAndLatent.get
    EFFECTIVENESS[type].each do |(kind, mode), values|
      full_flow = wheel.public_send("#{kind}Effectivenessat100#{mode}AirFlow")
      assert_in_delta(values[1.0], full_flow, 1e-6, "#{type} #{kind} #{mode}")
      table = wheel.public_send("#{kind}Effectivenessof#{mode}AirFlowCurve").get.to_TableLookup.get
      assert_equal(1, table.independentVariables.size)
      variable = table.independentVariables.first
      assert_equal([[0.75, 1.0], 0.0, 10.0, 'Linear', 'Linear', 'Dimensionless'],
                   [variable.values.to_a, variable.minimumValue.get, variable.maximumValue.get, variable.interpolationMethod, variable.extrapolationMethod, variable.unitType])
      assert_equal([0.0, 10.0, 'Dimensionless'], [table.minimumOutput.get, table.maximumOutput.get, table.outputUnitType])
      assert_in_delta(values[0.75], full_flow * table.outputValues.first / table.normalizationDivisor, 1e-5, "#{type} #{kind} #{mode} at 75%")
    end
    # 174.188 Pa on the supply side and 124.42 Pa on 90% of the air flow on the exhaust side, at 55% fan efficiency
    flow = zones.sum { |zone| OpenstudioStandards::ThermalZone.thermal_zone_get_outdoor_airflow_rate(zone) * zone.multiplier }
    assert_in_delta(flow * (174.188 + (0.9 * 124.42)) / 0.55, wheel.nominalElectricPower.to_f, 1e-3)
    assert(wheel.isNominalSupplyAirFlowRateAutosized)
    assert_equal(['Rotary', true, true, 'MinimumExhaustTemperature'], [wheel.heatExchangerType, wheel.supplyAirOutletTemperatureControl, wheel.economizerLockout, wheel.frostControlType])
    assert_in_delta(1.66667, wheel.thresholdTemperature, 1e-9)
    assert_equal([0.167, 1.44], [wheel.initialDefrostTimeFraction.get, wheel.rateofDefrostTimeFractionIncrease.get])

    # the wheel helps to reach the setpoint of the mixed air
    outlet = wheel.primaryAirOutletModelObject.get.to_Node.get
    pretreat = outlet.setpointManagers.first.to_SetpointManagerOutdoorAirPretreat.get
    mixed_air = oa_system.mixedAirModelObject.get
    assert_equal([mixed_air, mixed_air, oa_system.outboardOANode.get, oa_system.returnAirModelObject.get].map { |node| node.handle.to_s },
                 [pretreat.referenceSetpointNode, pretreat.mixedAirStreamNode, pretreat.outdoorAirStreamNode, pretreat.returnAirStreamNode].map { |node| node.get.handle.to_s })
    assert_equal([-99.0, 99.0, 0.00001, 1.0], [pretreat.minimumSetpointTemperature, pretreat.maximumSetpointTemperature, pretreat.minimumSetpointHumidityRatio, pretreat.maximumSetpointHumidityRatio])

    # EMS makes the wheel available when it helps
    available = wheel.availabilitySchedule.to_ScheduleConstant.get
    assert_equal(["#{name} ERV Bypass Control", 1.0], [available.nameString, available.value])
    { 'toa' => ['System Node Temperature', oa_system.outboardOANode.get], 'tra' => ['System Node Temperature', oa_system.returnAirModelObject.get],
      'tsp' => ['System Node Setpoint Temperature', outlet] }.each do |variable, (output, node)|
      sensor = model.getEnergyManagementSystemSensorByName("#{tag}_#{variable}").get
      assert_equal([output, node.nameString], [sensor.outputVariableOrMeterName, sensor.keyName], variable)
    end
    actuator = model.getEnergyManagementSystemActuatorByName("#{tag}_avail").get
    assert_equal([available.handle.to_s, 'Schedule:Constant', 'Schedule Value'], [actuator.actuatedComponent.get.handle.to_s, actuator.actuatedComponentType, actuator.actuatedComponentControlType])
    program = model.getEnergyManagementSystemProgramByName("#{tag}_program").get
    { [0, 20, 10] => 1, [0, 20, -5] => 0, [0, 0.4, 10] => 0, [0, 20, 0.4] => 0, [0, 0.6, 0.6] => 1, [30, 22, 15] => 1, [30, 22, 35] => 0,
      [30, 29.6, 15] => 0, [30, 22, 29.6] => 0, [30, 29.4, 29.4] => 1, [15, 20, 10] => 0 }.each do |(outdoor, return_air, setpoint), expected|
      assert_equal(expected, availability_from(program, tag, 'toa' => outdoor, 'tra' => return_air, 'tsp' => setpoint), "outdoor air #{outdoor}, return air #{return_air}, setpoint #{setpoint}")
    end
    managers = model.getEnergyManagementSystemProgramCallingManagers.select { |manager| manager.programs.any? { |other| other.handle == program.handle } }
    assert_equal([['ERV Bypass Control', 'AfterPredictorAfterHVACManagers']], managers.map { |manager| [manager.nameString, manager.callingPoint] })
  end

  # run an EMS program of the measure, which is made of IF, ELSEIF, ELSE and SET lines
  def availability_from(program, tag, values)
    ruby = program.lines.map(&:strip).reject(&:empty?).map do |line|
      line = line.sub(/\AELSEIF/, 'elsif').sub(/\AIF/, 'if').sub(/\AELSE\z/, 'else').sub(/\AENDIF/, 'end').sub(/\ASET /, '')
      line.sub(/\A(els)?if (.*)\z/, '\1if (\2)').sub("#{tag}_avail", 'available').gsub(/#{tag}_(toa|tra|tsp)/) { values.fetch(Regexp.last_match(1)).to_f.to_s }
    end
    eval("available = nil\n#{ruby.join("\n")}\navailable") # rubocop:disable Security/Eval
  end

  # check that a schedule has one value all the time
  def assert_always(value, schedule, message)
    constant = schedule.to_ScheduleConstant
    values = constant.is_initialized ? [constant.get.value] : OpenstudioStandards::Schedules.schedule_ruleset_get_hourly_values(schedule.to_ScheduleRuleset.get).uniq
    assert_equal([value], values, message)
  end

  # check the VRF terminals of the zones and what else is in the zones
  # @param on_doas [Array<OpenStudio::Model::ThermalZone>] zones that get outdoor air from the DOAS
  def check_terminals(zones, on_doas: zones)
    zones.each do |zone|
      name = zone.nameString
      terminals = zone_terminals(zone)
      assert_equal(["#{name} VRF Terminal Unit"], terminals.map(&:nameString))
      terminal = terminals.first
      doas = on_doas.include?(zone)
      others = zone.equipment.reject { |equipment| equipment.handle == terminal.handle || equipment.to_FanZoneExhaust.is_initialized }
      assert_equal(doas ? ['OS_AirTerminal_SingleDuct_ConstantVolume_NoReheat'] : [], others.map { |equipment| equipment.iddObjectType.valueName }, name)
      assert_equal(terminal.handle, zone.equipmentInCoolingOrder.first.handle, name)
      assert_equal(terminal.handle, zone.equipmentInHeatingOrder.first.handle, name)
      assert_equal([0.0, 0.0, 0.0],
                   [terminal.outdoorAirFlowRateDuringCoolingOperation, terminal.outdoorAirFlowRateDuringHeatingOperation, terminal.outdoorAirFlowRateWhenNoCoolingorHeatingisNeeded].map { |flow| flow.respond_to?(:get) ? flow.get : flow })

      # the fan runs only while the unit heats or cools
      fan = terminal.supplyAirFan.to_FanOnOff.get
      assert_equal("#{name} VRF Unit Cycling Fan", fan.nameString)
      assert_equal([300.0, 0.6, 0.8], [fan.pressureRise, fan.fanTotalEfficiency, fan.motorEfficiency], name)
      assert_always(0.0, terminal.supplyAirFanOperatingModeSchedule, name)
      assert_always(1.0, terminal.terminalUnitAvailabilityschedule, name)
      # the zone thermostat is met by the terminal. The air terminal gives what outdoor air there is
      fractions = zone.equipment.reject { |equipment| equipment.to_FanZoneExhaust.is_initialized }.to_h do |equipment|
        fraction = ->(schedule) { schedule.is_initialized ? schedule.get.to_ScheduleConstant.get.value : nil }
        [equipment.handle == terminal.handle, [fraction.call(zone.sequentialCoolingFractionSchedule(equipment)), fraction.call(zone.sequentialHeatingFractionSchedule(equipment))]]
      end
      assert_equal(doas ? { true => [nil, nil], false => [0.0, 0.0] } : { true => [nil, nil] }, fractions, name)

      # 55 F for cooling and 104 F for heating
      sizing = zone.sizingZone
      assert_in_delta(12.778, sizing.zoneCoolingDesignSupplyAirTemperature, 0.001, name)
      assert_in_delta(40.0, sizing.zoneHeatingDesignSupplyAirTemperature, 0.001, name)

      # TODO: a zone without outdoor air is not on the DOAS, and its terminal gets no supplemental coil
      assert_equal(doas, terminal.supplementalHeatingCoil.is_initialized, name)
      next unless doas

      coil = terminal.supplementalHeatingCoil.get.to_CoilHeatingElectric.get
      assert_equal("#{name} VRF Terminal Unit Supplemental Electric Htg Coil", coil.nameString)
      assert_in_delta(1.0, coil.efficiency, 1e-9)
      assert(coil.isNominalCapacityAutosized)
    end
  end

  # check a system the measure puts in a zone of a multizone air handler that is not to have VRF
  def check_single_zone_unit(zone, heating_type)
    air_loop = zone.airLoopHVAC.get
    assert_equal([zone.handle.to_s], air_loop.thermalZones.map { |other| other.handle.to_s })
    assert_equal("#{zone.nameString} PSZ-AC", air_loop.nameString)
    assert_empty(zone_terminals(zone))
    unitary = supply_components(air_loop).filter_map { |component| component.to_AirLoopHVACUnitarySystem }.find(&:is_initialized).get
    assert_equal(heating_type, unitary.heatingCoil.get.iddObjectType.valueName, zone.nameString)
    assert(air_loop.airLoopHVACOutdoorAirSystem.is_initialized)
  end

  # rooftop units: those that serve kitchens and dining rooms stay as they are, the others are replaced
  def test_rooftop_units
    model = load_test_model('361_Strip_Mall_PSZ_Gas_3a')
    kept, replaced = sorted_air_loops(model).partition { |air_loop| air_loop.nameString.include?('Restaurant') }
    assert_equal([6, 12], [kept.size, replaced.size])
    zones = replaced.map { |air_loop| air_loop.thermalZones.first }.sort_by(&:nameString)
    kept_names = kept.map(&:nameString)
    kept_components = kept.flat_map { |air_loop| [air_loop] + air_loop.components.to_a }.map { |object| object.handle.to_s }
    # one zone stands for three, one needs no outdoor air, and one has an exhaust fan and a unit heater
    zones[0].setMultiplier(3)
    set_outdoor_air(zones[1], 0.0)
    exhaust_fan = OpenStudio::Model::FanZoneExhaust.new(model)
    assert(exhaust_fan.addToThermalZone(zones[2]))
    heater = OpenStudio::Model::ZoneHVACUnitHeater.new(model, model.alwaysOnDiscreteSchedule, OpenStudio::Model::FanConstantVolume.new(model), OpenStudio::Model::CoilHeatingGas.new(model))
    assert(heater.addToThermalZone(zones[2]))
    before = object_texts(model)
    water_loops = model.getPlantLoops.map(&:nameString).sort

    result, returned = apply_measure(model)
    assert(returned)
    assert_success(result)
    assert_equal(1, SkipSizingRun.runs)
    assert_equal('The building started with 18 air loops and 5 plant loops.', result.stepInitialCondition.get)
    assert(result.stepFinalCondition.get.start_with?('Added 1 VRF outdoor units to model serving 12 zones with '), result.stepFinalCondition.get)
    assert_equal(['this model includes multiple hvac system types'], result.stepValues.select { |value| value.name == 'applicability_msg' }.map(&:valueAsString))

    # what stays is as it was
    after = object_texts(model)
    kept_components.each { |handle| assert_equal(before[handle], after[handle]) }
    assert_equal(water_loops, model.getPlantLoops.map(&:nameString).sort)
    assert_equal((kept_names + ['12 Zone DOAS']).sort, sorted_air_loops(model).map(&:nameString))
    assert_equal([exhaust_fan.handle.to_s], zones[2].equipment.select { |equipment| equipment.to_FanZoneExhaust.is_initialized }.map { |fan| fan.handle.to_s })
    assert_empty(model.getZoneHVACUnitHeaters)

    # what is new
    units = model.getAirConditionerVariableRefrigerantFlows
    assert_equal(['12 Zone VRF System'], units.map(&:nameString))
    assert_equal(zones.map(&:nameString), units.first.terminals.map { |terminal| zone_of(terminal).nameString }.sort)
    check_unit(units.first)
    on_doas = zones - [zones[1]]
    check_terminals(zones, on_doas: on_doas)
    check_doas(doas_of(model), on_doas, 'ERV', 'erv_bypass_2', zones_in_name: 12)
  end

  # a VAV air handler with a hot water and a chilled water plant, that also serves a dining room, which gets a unit of its own
  def test_variable_air_volume_system_with_plants
    model = load_test_model('380_vav_air_cooled_chiller_with_gas_boiler_reheat')
    zones = model.getThermalZones.sort_by(&:nameString)
    dining = zones.shift
    set_space_type(dining, 'FullServiceRestaurant', 'Dining')
    exhaust_fan = OpenStudio::Model::FanZoneExhaust.new(model)
    assert(exhaust_fan.addToThermalZone(dining))
    heater = OpenStudio::Model::ZoneHVACUnitHeater.new(model, model.alwaysOnDiscreteSchedule, OpenStudio::Model::FanConstantVolume.new(model), OpenStudio::Model::CoilHeatingGas.new(model))
    assert(heater.addToThermalZone(dining))
    assert_equal([1, 2], [model.getAirLoopHVACs.size, model.getPlantLoops.size])

    result, returned = apply_measure(model)
    assert(returned)
    assert_success(result)
    assert_empty(model.getPlantLoops)
    assert_empty(model.getBoilerHotWaters)
    assert_empty(model.getChillerElectricEIRs)
    assert_empty(model.getAirTerminalSingleDuctVAVReheats)
    assert_no_orphans(model)
    assert_equal(['2 Zone DOAS', "#{dining.nameString} PSZ-AC"], sorted_air_loops(model).map(&:nameString))
    assert_equal(['2 Zone VRF System'], sorted_units(model).map(&:nameString))
    check_terminals(zones)
    check_doas(doas_of(model), zones, 'ERV', 'erv_bypass_1')
    # hot water reheat stands for gas
    check_single_zone_unit(dining, 'OS_Coil_Heating_Gas')
    # the exhaust fan stays, and the heater goes
    assert_equal([exhaust_fan.handle.to_s], dining.equipment.reject { |equipment| equipment.iddObjectType.valueName.start_with?('OS_AirTerminal') }.map { |equipment| equipment.handle.to_s })
    assert_empty(model.getZoneHVACUnitHeaters)
    assert(result.stepInfo.any? { |info| info.include?('new seperate RTU system with NaturalGas heating') })
    assert(result.stepInfo.any? { |info| info == "Applying standard efficiencies to new (Non applicable) airloop #{dining.nameString} PSZ-AC" })
  end

  # one outdoor unit for a floor, with the pipe lengths from the middle of the roof to the farthest zone
  def test_floors_and_pipe_lengths
    model = load_test_model('310_vav_chiller_with_gas_boiler_reheat')
    zones = model.getThermalZones.sort_by(&:nameString)
    result, returned = apply_measure(model)
    assert(returned)
    assert_success(result)
    # only the service water loop stays
    assert_equal(['Office Shared Service Water Loop'], model.getPlantLoops.map(&:nameString))
    assert_no_orphans(model)
    assert_equal(['27 Zone DOAS'], model.getAirLoopHVACs.map(&:nameString))
    check_terminals(zones)
    # the programs of the three old air handlers stay
    check_doas(doas_of(model), zones, 'ERV', 'erv_bypass_4')

    units = sorted_units(model)
    assert_equal(['9 Zone VRF System', '9 Zone VRF System 1', '9 Zone VRF System 2'], units.map(&:nameString))
    by_story = units.to_h do |unit|
      check_unit(unit)
      stories = unit.terminals.map { |terminal| zone_of(terminal).nameString[/Story (\w+)/, 1] }
      assert_equal([9, 1], [stories.size, stories.uniq.size], unit.nameString)
      lengths = [unit.equivalentPipingLengthusedforPipingCorrectionFactorinCoolingMode, unit.verticalHeightusedforPipingCorrectionFactor]
      assert_in_delta(lengths.first, unit.equivalentPipingLengthusedforPipingCorrectionFactorinHeatingMode, 1e-9)
      [stories.first, lengths]
    end
    assert_equal(%w[ground mid top], by_story.keys.sort)
    # the floors are alike and 3.9624 m high, and the roof is half a floor above the middle of the top floor
    { 'top' => 0.5, 'mid' => 1.5, 'ground' => 2.5 }.each do |story, floors|
      # the height is negative for a unit above its terminals
      assert_in_delta(-floors * 3.9624, by_story[story].last, 1e-3, story)
      assert_in_delta(by_story['top'].first + ((floors - 0.5) * 3.9624), by_story[story].first, 1e-3, story)
    end
    # the building is a square of 52.8 m around the origin, with rooms of 4.57 m by 4.57 m in its corners, and pipes run along its sides
    assert_in_delta((2 * ((52.8 / 2) - (4.57 / 2))) + (3.9624 / 2), by_story['top'].first, 0.05)
  end

  # two air handlers with electric reheat, over two floors, that also serve kitchens and dining rooms
  def test_kitchens_with_electric_reheat
    model = load_test_model('PVAV_gas_heat_electric_reheat')
    food, zones = model.getThermalZones.sort_by(&:nameString).partition { |zone| zone.nameString.include?('Restaurant') }
    assert_equal([9, 21], [food.size, zones.size])
    exhaust_fans = model.getFanZoneExhausts.map { |fan| fan.handle.to_s }.sort
    assert_equal(3, exhaust_fans.size)
    result, returned = apply_measure(model)
    assert(returned)
    assert_success(result)
    refute(model.getPlantLoopByName('Hot Water Loop').is_initialized)
    assert_equal(5, model.getPlantLoops.size)
    assert_equal(10, model.getAirLoopHVACs.size)
    food.each { |zone| check_single_zone_unit(zone, 'OS_Coil_Heating_Electric') }
    assert_equal(exhaust_fans, model.getFanZoneExhausts.map { |fan| fan.handle.to_s }.sort)
    check_terminals(zones)
    check_doas(doas_of(model), zones, 'ERV', 'erv_bypass_2')
    stories = sorted_units(model).map { |unit| [unit.nameString, unit.terminals.map { |terminal| zone_of(terminal).nameString[/Story (\w+)/, 1] }.tally] }
    assert_equal([['12 Zone VRF System', { 'Top' => 12 }], ['9 Zone VRF System', { 'Ground' => 9 }]], stories)
  end

  # humid and cold climates get an enthalpy wheel and colder air than dry and marine ones, which recover sensible heat only
  def test_climate_zones
    { '1A' => 'ERV', '2B' => 'HRV', '3B' => 'HRV', '3C' => 'HRV', '4A' => 'ERV', '4C' => 'HRV', '5B' => 'HRV', '6A' => 'ERV', '7' => 'ERV', '8' => 'ERV' }.each do |climate_zone, type|
      model = load_test_model('380_Small_Office_psz_gas_1zone_6b')
      set_climate_zone(model, climate_zone)
      result, = apply_measure(model)
      assert_success(result)
      zones = model.getThermalZones.sort_by(&:nameString)
      check_doas(doas_of(model), zones, type, 'erv_bypass_1')
      check_terminals(zones)
      assert_equal(['1 Zone VRF System', '1 Zone VRF System 1'], sorted_units(model).map(&:nameString))
    end
  end

  # air loops the measure leaves alone in a building where it changes others, and why
  def test_air_loops_that_stay
    model = load_test_model('361_Strip_Mall_PSZ_Gas_3a')
    loops = sorted_air_loops(model).reject { |air_loop| air_loop.nameString.include?('Restaurant') }
    crac, data_center, direct_evaporative, indirect_evaporative, unitary_heat_pump, heat_pump, all_outdoor_air, no_outdoor_air, unconditioned, water, *replaced = loops
    always_on = model.alwaysOnDiscreteSchedule
    crac.setName('Room 1 CRAC')
    set_space_type(data_center.thermalZones.first, 'Office', 'DataCenter', equipment_w_per_m2: 1000.0)
    assert(OpenStudio::Model::EvaporativeCoolerDirectResearchSpecial.new(model, always_on).addToNode(direct_evaporative.supplyOutletNode))
    assert(OpenStudio::Model::EvaporativeCoolerIndirectResearchSpecial.new(model).addToNode(indirect_evaporative.supplyOutletNode))
    unitary = supply_components(unitary_heat_pump).filter_map { |component| component.to_AirLoopHVACUnitarySystem }.find(&:is_initialized).get
    assert(unitary.setHeatingCoil(OpenStudio::Model::CoilHeatingDXSingleSpeed.new(model)))
    assert(OpenStudio::Model::CoilHeatingDXSingleSpeed.new(model).addToNode(heat_pump.supplyOutletNode))
    all_outdoor_air.sizingSystem.setAllOutdoorAirinCooling(true)
    all_outdoor_air.sizingSystem.setAllOutdoorAirinHeating(true)
    no_outdoor_air.airLoopHVACOutdoorAirSystem.get.remove
    unconditioned.thermalZones.first.resetThermostatSetpointDualSetpoint
    # a loop that is replaced has a coil on a plant that nothing else uses
    plant = OpenStudio::Model::PlantLoop.new(model)
    plant.setName('Heating Plant')
    coil = OpenStudio::Model::CoilHeatingWater.new(model, always_on)
    coil.setName('Water Coil')
    assert(coil.addToNode(water.supplyOutletNode))
    assert(plant.addDemandBranchForComponent(coil))
    left = loops - replaced - [water]
    left_components = left.flat_map { |air_loop| [air_loop] + air_loop.components.to_a }.map { |object| object.handle.to_s }
    left_names = left.map(&:nameString)
    zones = (replaced + [water]).map { |air_loop| air_loop.thermalZones.first }.sort_by(&:nameString)
    before = object_texts(model)

    result, returned = apply_measure(model)
    assert(returned)
    assert_success(result)
    after = object_texts(model)
    # nodes get the name of their loop, which this test gave another one
    left_components.each { |handle| assert_equal(*[before, after].map { |texts| texts[handle].start_with?('OS:Node') ? texts[handle].sub(/^.*!- Name$/, '') : texts[handle] }) }
    assert_equal(3, zones.size)
    assert_empty(left_names - model.getAirLoopHVACs.map(&:nameString))
    assert_equal(6 + left_names.size + 1, model.getAirLoopHVACs.size)
    check_terminals(zones)
    check_doas(doas_of(model), zones, 'ERV', 'erv_bypass_2')
    assert_equal(['3 Zone VRF System'], sorted_units(model).map(&:nameString))
    assert_equal(3, model.getZoneHVACTerminalUnitVariableRefrigerantFlows.size)
    assert_empty(model.getCoilHeatingWaters)
    # TODO: the measure removes no plant when an air loop stays, also when that air loop does not use the plant
    assert(model.getPlantLoopByName('Heating Plant').is_initialized)

    reasons = result.stepInfo.find { |info| info.include?('includes multiple types of HVAC systems') }
    ['Room 1 CRAC) is a CRAC/CRAH', "#{data_center.nameString}) is a CRAC/CRAH", 'is an evaporative cooler', 'already served by a heat pump', 'either 100% outdoor air system',
     'uses a residential system with no outdoor air', 'does not have any applicable thermal zones', 'represents RTU serving single zone'].each { |reason| assert_includes(reasons, reason) }
  end

  # a building where half of the rooftop units got VRF and a DOAS from this measure before, so all the names it gives are taken.
  # Those systems stay, and the other half gets its own
  def test_a_doas_that_stays
    model = load_test_model('361_Strip_Mall_PSZ_Gas_3a')
    loops = sorted_air_loops(model).reject { |air_loop| air_loop.nameString.include?('Restaurant') }
    first, second = loops.map { |air_loop| air_loop.thermalZones.first }.each_slice(6).to_a
    setpoints = second.map do |zone|
      thermostat = zone.thermostatSetpointDualSetpoint.get
      [thermostat.heatingSetpointTemperatureSchedule.get, thermostat.coolingSetpointTemperatureSchedule.get]
    end
    second.each(&:resetThermostatSetpointDualSetpoint)
    result, = apply_measure(model)
    assert_success(result)
    old_doas = doas_of(model)
    old_unit = sorted_units(model).first
    check_doas(old_doas, first, 'ERV', 'erv_bypass_2')
    second.zip(setpoints) do |zone, (heating, cooling)|
      thermostat = OpenStudio::Model::ThermostatSetpointDualSetpoint.new(model)
      assert(thermostat.setHeatingSchedule(heating) && thermostat.setCoolingSchedule(cooling))
      assert(zone.setThermostatSetpointDualSetpoint(thermostat))
    end
    outdoor_air = old_doas.airLoopHVACOutdoorAirSystem.get
    # nodes get the name of the component before them, which the first run of the measure renamed last
    kept = [old_doas, *old_doas.components.to_a, *outdoor_air.components.to_a].reject { |object| object.to_Node.is_initialized }.map { |object| object.handle.to_s }
    kept += first.flat_map { |zone| zone_terminals(zone) }.map { |terminal| terminal.handle.to_s }
    before = object_texts(model)

    result, returned = apply_measure(model)
    assert(returned)
    assert_success(result)
    after = object_texts(model)
    kept.each { |handle| assert_equal(before[handle], after[handle]) }
    assert_equal(6 + 2, model.getAirLoopHVACs.size)
    new_doas = model.getAirLoopHVACs.reject { |air_loop| before.key?(air_loop.handle.to_s) }
    assert_equal(1, new_doas.size)
    check_doas(new_doas.first, second, 'ERV', 'erv_bypass_3', number: ' 1')
    check_terminals(second)
    new_unit = sorted_units(model).find { |unit| unit.handle != old_unit.handle }
    assert_equal(['6 Zone VRF System', '6 Zone VRF System 1'], [old_unit, new_unit].map(&:nameString))
    [[old_unit, first], [new_unit, second]].each do |unit, zones|
      check_unit(unit, table_names: false)
      assert_equal(zones.map(&:nameString).sort, unit.terminals.map { |terminal| zone_of(terminal).nameString }.sort)
    end
    # TODO: the outdoor unit that was there is counted as added, and gets the COPs of a new one
    assert(result.stepFinalCondition.get.start_with?('Added 2 VRF outdoor units to model serving 6 zones with '), result.stepFinalCondition.get)
  end

  # curves the model has already, with the names of those the measure adds, are left alone and are not taken for them
  def test_curves_that_stay
    model = load_test_model('380_Small_Office_psz_gas_1zone_6b')
    names = HvacVrfHrDoas.const_defined?(:DAIKIN_COMPONENT_CURVES) ? HvacVrfHrDoas::DAIKIN_COMPONENT_CURVES.values.map(&:last) + [HvacVrfHrDoas::COOLING_EIR_FPLR[:name]] : []
    others = names.map { |name| OpenStudio::Model::CurveCubic.new(model).tap { |curve| assert_equal(name, curve.setName(name).get) } }
    others += TABLE_CURVES.values.map { |name| OpenStudio::Model::TableLookup.new(model).tap { |table| assert_equal(name, table.setName(name).get) } }
    before = object_texts(model)
    result, = apply_measure(model)
    assert_success(result)
    after = object_texts(model)
    others.each { |curve| assert_equal(before[curve.handle.to_s], after[curve.handle.to_s]) }
    sorted_units(model).each { |unit| check_unit(unit, table_names: false) }
  end

  # the outdoor unit stands beside the building when the top floor is not conditioned
  def test_pipe_lengths_below_an_unconditioned_floor
    model = load_test_model('380_Small_Office_psz_gas_1zone_6b')
    ground, top = model.getThermalZones.sort_by(&:nameString)
    top.resetThermostatSetpointDualSetpoint
    result, = apply_measure(model)
    assert_success(result)
    unit = sorted_units(model).first
    assert_equal([ground.nameString], unit.terminals.map { |terminal| zone_of(terminal).nameString })
    # from the middle of the longest outside wall to the middle of the floor, both at half its height: half the depth of the building
    corners = ground.spaces.flat_map { |space| space.surfaces.flat_map { |surface| surface.vertices.to_a } }
    depth = [corners.map(&:x).minmax, corners.map(&:y).minmax].map { |low, high| high - low }.min
    assert_in_delta(depth / 2, unit.equivalentPipingLengthusedforPipingCorrectionFactorinCoolingMode, 1e-3)
    assert_in_delta(0.0, unit.verticalHeightusedforPipingCorrectionFactor, 1e-3)
  end

  # buildings the measure does not change, and what it says about them
  def test_buildings_that_stay
    cases = {
      ['PSZ-HP_3B', nil] => 'not applicable for the upgrade',
      ['Direct_evap_coolers_furnace', nil] => 'not applicable for the upgrade',
      ['310_vav_district_chilled_water_with_district_hot_water_reheat', 'this air loop is using district energy'] => 'not applicable for the upgrade',
      ['380_medium_office_doas_fan_coil_acc_boiler_3A', 'this air loop is either 100% outdoor air system'] => 'not applicable for the upgrade'
    }
    cases.each do |(name, reason), message|
      model = load_test_model(name)
      check_not_applicable(model, message, reason: reason)
    end

    model = load_test_model('380_Small_Office_psz_gas_1zone_6b')
    check_not_applicable(model, 'Measure is not applied based on user input', values: { 'apply_measure' => false })
    %w[RFF RSD Hsp QuickServiceRestaurant FullServiceRestaurant Hospital].each do |building_type|
      model.getBuilding.setStandardsBuildingType(building_type)
      check_not_applicable(model, "buildings with large exhaust): #{building_type}")
    end
    model.getBuilding.setStandardsBuildingType('Office')
    # the limit is 200000 ft2
    multiplier = (200_000 / OpenStudio.convert(model.getBuilding.floorArea, 'm^2', 'ft^2').get).ceil
    model.getThermalZones.each { |zone| zone.setMultiplier(multiplier) }
    check_not_applicable(model, 'total floor area being too large')
    model.getThermalZones.each { |zone| zone.setMultiplier(1) }
    model.getAirLoopHVACs.each(&:remove)
    check_not_applicable(model, 'does not have an air loop')
  end

  # TODO: buildings with district heating are to stay as they are, but only district cooling is recognized: OpenStudio calls the fuel of
  # the zones DistrictHeating, and the measure looks for DistrictHeatingWater
  def test_district_heating_is_replaced
    model = load_test_model('310_pvav_with_district_hot_water_reheat')
    zones = model.getThermalZones.sort_by(&:nameString)
    assert(zones.all? { |zone| zone.heatingFuelTypes.map(&:valueName).include?('DistrictHeating') })
    result, = apply_measure(model)
    assert_success(result)
    assert_equal(["#{zones.size} Zone DOAS"], model.getAirLoopHVACs.map(&:nameString))
    assert_empty(model.getDistrictHeatingWaters)
    check_terminals(zones)
  end

  # check that the measure is not applicable and changes nothing
  def check_not_applicable(model, message, reason: nil, values: {})
    before = object_texts(model)
    result, returned = apply_measure(model, values: values)
    assert(returned)
    assert_equal('NA', result.value.valueName, message)
    assert_equal(0, SkipSizingRun.runs)
    assert_includes(result.stepInfo.join("\n"), message)
    assert_includes(result.stepInfo.join("\n"), reason) if reason
    assert_equal(before, object_texts(model))
  end

  # what the measure cannot do is an error
  def test_errors
    model = load_test_model('380_Small_Office_psz_gas_1zone_6b')
    result, returned = apply_measure(model, sizing: 'failure')
    refute(returned)
    assert_equal('Fail', result.value.valueName)
    assert(result.stepErrors.any? { |error| error.include?('Sizing run did not succeed') })

    # TODO: the measure goes on after this error and returns true, but the result is a failure
    model = load_test_model('380_Small_Office_psz_gas_1zone_6b')
    model.getBuilding.resetStandardsBuildingType
    before = object_texts(model)
    result, = apply_measure(model)
    assert_equal('Fail', result.value.valueName)
    assert(result.stepErrors.any? { |error| error.include?('standardsBuildingType is empty') })
    assert_equal(before, object_texts(model))

    # TODO: the measure changes the model after these errors
    model = load_test_model('380_Small_Office_psz_gas_1zone_6b')
    result, = apply_measure(model, values: { 'upsizing_allowance_pct' => -1.0 })
    assert_equal('Fail', result.value.valueName)
    assert(result.stepErrors.any? { |error| error.include?('cannot be a negative value') })

    model = load_test_model('380_Small_Office_psz_gas_1zone_6b')
    ground, top = model.getThermalZones.sort_by(&:nameString)
    top.spaces.each { |space| space.setThermalZone(ground) }
    model.getAirLoopHVACs.each { |air_loop| air_loop.remove if air_loop.thermalZones.include?(top) }
    top.remove
    result, = apply_measure(model)
    assert_equal('Fail', result.value.valueName)
    assert(result.stepErrors.any? { |error| error.include?('includes spaces across different floors') })
  end

  # TODO: the two arguments about defrost have no effect. The outdoor units defrost with the reverse cycle, on demand, as check_unit says
  def test_defrost_arguments_have_no_effect
    model = load_test_model('380_Small_Office_psz_gas_1zone_6b')
    result, = apply_measure(model, values: { 'vrf_defrost_strategy' => 'resistive', 'disable_defrost' => true })
    assert_success(result)
    sorted_units(model).each { |unit| check_unit(unit) }
  end

  # results of the sizing run for a terminal: loads at the design conditions, the air flow, the heat of the fan, the capacity and
  # what the capacity at the design conditions is over the rated one, in the names of the report of EnergyPlus
  def sizing_results(cooling_w:, heating_w:, air_flow_m3_per_s:, capacity_w:, fan_w: 100.0, modifier: 0.9)
    { 'Cooling' => { 'Zone Sensible Heat Gain at Ideal Loads Peak' => cooling_w, 'Outdoor Air Drybulb at Ideal Loads Peak' => 35.0,
                     'Coil Final Gross Total Capacity' => capacity_w, 'Coil Air Volume Flow Rate at Ideal Loads Peak' => air_flow_m3_per_s,
                     'Supply Fan Air Heat Gain at Ideal Loads Peak' => fan_w, 'Coil Off-Rating Capacity Modifier at Ideal Loads Peak' => modifier },
      'Heating' => { 'Zone Sensible Heat Gain at Ideal Loads Peak' => heating_w, 'Outdoor Air Drybulb at Ideal Loads Peak' => -10.0 } }
  end

  # capacities, air flows and COPs after the sizing run. This makes one, and gives the measure other results for the terminals
  def test_capacities_after_sizing
    model = load_test_model('380_vav_air_cooled_chiller_with_gas_boiler_reheat')
    set_weather_file(model)
    zones = model.getThermalZones.sort_by(&:nameString)
    cfm = 2118.88
    ton = 0.000284345
    # the first is sized on cooling, the heating of the second is within the allowance of 25%, and that of the third is not
    given = [sizing_results(cooling_w: 9_000.0, heating_w: 2_000.0, air_flow_m3_per_s: 0.5, capacity_w: 10_000.0),
             sizing_results(cooling_w: 8_000.0, heating_w: 9_800.0, air_flow_m3_per_s: 0.1, capacity_w: 10_000.0),
             sizing_results(cooling_w: 8_000.0, heating_w: 40_000.0, air_flow_m3_per_s: 5.0, capacity_w: 12_000.0)]
    expected_w = [nil, (9_800.0 + 100.0) / 0.9, 15_000.0]
    # at least 300 and at most 450 cfm a ton
    expected_m3_per_s = [nil, 300.0 * expected_w[1] * ton / cfm, 450.0 * expected_w[2] * ton / cfm]

    measure = HvacVrfHrDoas.new
    measure.define_singleton_method(:get_tabular_data) do |sized_model, _sql, _report, _for, _table, row, column|
      sized_model.getZoneHVACTerminalUnitVariableRefrigerantFlows.each do |terminal|
        coils = { 'Cooling' => terminal.coolingCoil.get, 'Heating' => terminal.heatingCoil.get }
        mode, = coils.find { |_, coil| coil.nameString.upcase == row }
        return given[zones.index(terminal.thermalZone.get)][mode].fetch(column) unless mode.nil?
      end
      raise "no coil for #{row}"
    end
    result = nil
    FileUtils.mkdir_p(run_dir('test_capacities_after_sizing'))
    Dir.chdir(run_dir('test_capacities_after_sizing')) do
      result, = apply_measure(model, sizing: nil, measure: measure, values: { 'upsizing_allowance_pct' => 25.0 })
    end
    assert_success(result)
    assert_equal(1, SkipSizingRun.runs)

    zones.each_with_index do |zone, index|
      terminal = zone_terminals(zone).first
      cooling = terminal.coolingCoil.get.to_CoilCoolingDXVariableRefrigerantFlow.get
      heating = terminal.heatingCoil.get.to_CoilHeatingDXVariableRefrigerantFlow.get
      if expected_w[index].nil?
        assert([cooling.isRatedTotalCoolingCapacityAutosized, cooling.isRatedAirFlowRateAutosized, heating.isRatedTotalHeatingCapacityAutosized, heating.isRatedAirFlowRateAutosized].all?)
      else
        assert_in_delta(expected_w[index], cooling.ratedTotalCoolingCapacity.get, 1e-6)
        assert_in_delta(expected_w[index], heating.ratedTotalHeatingCapacity.get, 1e-6)
        assert_in_delta(expected_m3_per_s[index], cooling.ratedAirFlowRate.get, 1e-9)
        assert_in_delta(expected_m3_per_s[index], heating.ratedAirFlowRate.get, 1e-9)
      end
    end

    # the outdoor unit has the capacity of its terminals, 36000 W, and the COPs for it
    unit = sorted_units(model).first
    total_w = 10_000.0 + expected_w[1] + expected_w[2]
    assert_in_delta(total_w, unit.grossRatedTotalCoolingCapacity.get, 1e-6)
    assert_in_delta(total_w, unit.grossRatedHeatingCapacity.get, 1e-6)
    assert_in_delta(4.729, unit.grossRatedCoolingCOP, 1e-9)
    assert_in_delta(4.505, unit.ratedHeatingCOP, 1e-9)
    assert(result.stepInfo.any? { |info| info.start_with?('### 3 Zone VRF System | outdoor unit cooling capacity after = 36000') })
    assert_equal('Added 1 VRF outdoor units to model serving 3 zones with 10.2 tons of total cooling capacity and 122.8 MBH of total heating capacity.', result.stepFinalCondition.get)

    # the coil and the fans of the DOAS have the efficiency of the standard for the size they have
    air_loop = doas_of(model)
    coil = supply_components(air_loop).filter_map { |component| component.to_CoilCoolingDXTwoSpeed }.find(&:is_initialized).get
    assert_match(%r{\A3 Zone DOAS 2spd DX Clg Coil \d+kBtu/hr [\d.]+SEER\z}, coil.nameString)
    std = Standard.build('ComStock 90.1-2019')
    cop = [coil.ratedHighSpeedCOP, coil.ratedLowSpeedCOP]
    # the results of the sizing run have the name the coil had then
    coil.setName("3 Zone DOAS 2spd DX Clg Coil")
    std.coil_cooling_dx_two_speed_apply_efficiency_and_curves(coil, {})
    assert_equal(cop, [coil.ratedHighSpeedCOP, coil.ratedLowSpeedCOP])
    fans = supply_components(air_loop).filter_map { |component| component.to_FanConstantVolume }.select(&:is_initialized).map(&:get)
    efficiencies = fans.map { |fan| [fan.fanEfficiency, fan.motorEfficiency] }
    fans.each { |fan| std.prototype_fan_apply_prototype_fan_efficiency(fan) }
    assert_equal(efficiencies, fans.map { |fan| [fan.fanEfficiency, fan.motorEfficiency] })
  end

  # without an allowance the capacities stay for EnergyPlus to size, and the COPs are for the sizes it found
  def test_capacities_without_an_allowance
    model = load_test_model('380_vav_air_cooled_chiller_with_gas_boiler_reheat')
    set_weather_file(model)
    result = nil
    FileUtils.mkdir_p(run_dir('test_capacities_without_an_allowance'))
    Dir.chdir(run_dir('test_capacities_without_an_allowance')) { result, = apply_measure(model, sizing: nil) }
    assert_success(result)
    unit = sorted_units(model).first
    assert(unit.isGrossRatedTotalCoolingCapacityAutosized)
    assert(unit.isGrossRatedHeatingCapacityAutosized)
    assert_in_delta(((-0.000022 * unit.autosizedGrossRatedTotalCoolingCapacity.get) + 5.520555).round(3).clamp(3.974, 5.197), unit.grossRatedCoolingCOP, 1e-9)
    assert_in_delta(((-0.000009 * unit.autosizedGrossRatedHeatingCapacity.get) + 4.829407).round(3).clamp(4.079, 4.655), unit.ratedHeatingCOP, 1e-9)
    assert(result.stepInfo.any? { |info| info == 'upsizing allowance set to 0.0% so skipping upsizing.' })
  end

  # ---------------------------------------------------------------------------------------------------------------------
  # how the measure uses the HVAC creator
  # ---------------------------------------------------------------------------------------------------------------------

  # the HVAC creator can build every part of the spec, without a warning, and every key of it has an effect.
  # The spec is checked against the JSON schema too only where the json_schemer gem is installed, which the OpenStudio CLI does not have
  def test_spec_is_valid
    begin
      require 'json_schemer'
      has_schema_checker = true
    rescue LoadError
      has_schema_checker = false
      puts 'json_schemer is not installed: the spec is built, but not checked against the JSON schema'
    end
    apply_hvac = OpenstudioStandards::HVAC.method(:apply_hvac)
    ['3B', '4A'].each do |climate_zone|
      model = load_test_model('380_vav_air_cooled_chiller_with_gas_boiler_reheat')
      set_climate_zone(model, climate_zone)
      set_space_type(model.getThermalZones.min_by(&:nameString), 'FullServiceRestaurant', 'Dining')
      checks = []
      check_and_apply = lambda do |target, spec, **options|
        # the library builds the single zone units in a copy of the model first, to read their spec
        checks << OpenstudioStandards::HVAC.check_hvac_spec(target, spec) if target.equal?(model)
        apply_hvac.call(target, spec, **options)
      end
      result = nil
      OpenstudioStandards::HVAC.stub(:apply_hvac, check_and_apply) { result, = apply_measure(model) }
      assert_equal([[true, [], [], has_schema_checker]], checks.map { |check| check.values_at(:valid, :errors, :warnings, :schema_checked) }, climate_zone)
      assert_success(result)
    end
  end

  # a fan coil in a zone without an air loop is left alone, and so are the chiller it needs and the loop of the cooling tower.
  # The measure deleted the loop of the tower before it used a spec, and the chiller became an air cooled one
  def test_a_water_cooled_chiller_that_stays
    model = load_test_model('380_vav_air_cooled_chiller_with_gas_boiler_reheat')
    zone, *zones = model.getThermalZones.sort_by(&:nameString)
    assert(zone.airLoopHVAC.get.removeBranchForZone(zone))
    chiller = model.getChillerElectricEIRs.first
    chilled_water = chiller.chilledWaterLoop.get
    condenser_water = OpenStudio::Model::PlantLoop.new(model)
    condenser_water.setName('Condenser Water')
    condenser_water.sizingPlant.setLoopType('Condenser')
    assert(condenser_water.addSupplyBranchForComponent(OpenStudio::Model::CoolingTowerSingleSpeed.new(model)))
    assert(condenser_water.addDemandBranchForComponent(chiller))
    assert_equal('WaterCooled', chiller.condenserType)
    always_on = model.alwaysOnDiscreteSchedule
    cooling_coil = OpenStudio::Model::CoilCoolingWater.new(model, always_on)
    fan_coil = OpenStudio::Model::ZoneHVACFourPipeFanCoil.new(model, always_on, OpenStudio::Model::FanOnOff.new(model, always_on), cooling_coil, OpenStudio::Model::CoilHeatingElectric.new(model, always_on))
    assert(fan_coil.addToThermalZone(zone))
    assert(chilled_water.addDemandBranchForComponent(cooling_coil))

    result, returned = apply_measure(model)
    assert(returned)
    assert_success(result)
    check_terminals(zones)
    assert_equal([fan_coil.handle.to_s], zone.equipment.map { |equipment| equipment.handle.to_s })
    assert_equal([chilled_water, condenser_water].map(&:nameString).sort, model.getPlantLoops.map(&:nameString).sort)
    assert_equal('WaterCooled', chiller.condenserType)
    assert_equal('Condenser Water', chiller.condenserWaterLoop.get.nameString)
    assert_equal(1, model.getCoolingTowerSingleSpeeds.size)
  end

  # a spec that cannot be built, or a part of it that would have no effect, fails the measure, which stops the workflow
  def test_a_wrong_spec_fails_the_measure
    { 'value OpenStudio refuses' => [{ frost_control_type: 'Nonsense' }, 'Nonsense'], 'key that nothing reads' => [{ effectiveness: 0.5 }, "'effectiveness'"] }.each do |what, (change, named)|
      measure = HvacVrfHrDoas.new
      measure.define_singleton_method(:heat_exchanger_spec) { |*arguments| super(*arguments).merge(change) }
      result, returned = apply_measure(load_test_model('380_Small_Office_psz_gas_1zone_6b'), measure: measure)
      refute(returned, what)
      assert_equal('Fail', result.value.valueName, what)
      assert(result.stepErrors.any? { |error| error.include?('Could not replace the HVAC systems') && error.include?(named) }, what)
      assert_equal(0, SkipSizingRun.runs, what)
    end
  end
end
