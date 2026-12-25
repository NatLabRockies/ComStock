# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.
# *******************************************************************************
# OpenStudio(R), Copyright (c) 2008-2021, Alliance for Sustainable Energy, LLC.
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
require 'minitest/mock'
require_relative '../measure'
require_relative '../../../../test/helpers/minitest_helper'

class ElectricBoilerTest < Minitest::Test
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
    puts "run dir expanded = #{File.expand_path(File.join(File.dirname(__FILE__), 'output', test_name.to_s))}"
    File.join(File.dirname(__FILE__), 'output', test_name.to_s)
  end

  def model_input_path(osm_name)
    # return models_for_tests.select { |x| set[:model] == osm_name }
    puts(__dir__) # expands path relative to current wd, passing abs path back
    File.expand_path(File.join(File.dirname(__FILE__), '../../../tests/models', osm_name))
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

  # applies the measure and then runs the model
  def apply_measure_and_run(test_name, measure, argument_map, osm_path, epw_path, run_model: false, model: nil)
    assert(File.exist?(osm_path))
    assert(File.exist?(epw_path))

    # create run directory if it does not exist
    FileUtils.mkdir_p(run_dir(test_name))
    assert(File.exist?(run_dir(test_name)))

    # remove prior runs if they exist
    # FileUtils.rm_f(model_output_path(test_name))
    FileUtils.rm_f(report_path(test_name))

    # copy the osm and epw to the test directory
    # osm_path = File.expand_path(osm_path)
    puts(osm_path)
    new_osm_path = "#{run_dir(test_name)}/#{File.basename(osm_path)}"
    new_osm_path = File.expand_path(new_osm_path)
    puts(new_osm_path)
    FileUtils.cp(osm_path, new_osm_path)
    new_epw_path = File.expand_path("#{run_dir(test_name)}/#{File.basename(epw_path)}")
    FileUtils.cp(epw_path, new_epw_path)
    # create an instance of a runner
    runner = OpenStudio::Measure::OSRunner.new(OpenStudio::WorkflowJSON.new)

    # load the test model
    model = load_model(new_osm_path) if model.nil?

    # set model weather file
    epw_file = OpenStudio::EpwFile.new(OpenStudio::Path.new(new_epw_path))
    OpenStudio::Model::WeatherFile.setWeatherFile(model, epw_file)
    assert(model.weatherFile.is_initialized)

    # run the simulation if necessary
    unless File.exist?(sql_path(test_name))
      puts "\nRUNNING SIZING RUN FOR #{test_name}..."
      std = Standard.build('90.1-2013')
      std.model_run_sizing_run(model, run_dir(test_name))
    end
    assert(File.exist?(File.join(run_dir(test_name), 'in.osm')))
    assert(File.exist?(sql_path(test_name)))

    # change into run directory for tests
    start_dir = Dir.pwd
    Dir.chdir run_dir(test_name)

    # run the measure
    puts "\nAPPLYING MEASURE..."
    measure.run(model, runner, argument_map)
    result = runner.result
    result_success = result.value.valueName == 'Success'

    # change back directory
    Dir.chdir(start_dir)

    # Show the output
    show_output(result)

    # Save model
    puts "saving model to #{File.expand_path(model_output_path(test_name))}"
    model.save(File.expand_path(model_output_path(test_name)), true)

    if run_model && result_success
      puts "\nRUNNING MODEL..."

      std = Standard.build('90.1-2013')
      std.model_run_simulation_and_log_errors(model, run_dir(test_name))

      # Check that the model ran successfully
      assert(File.exist?(sql_path(test_name)))
    end

    result
  end

  def test_number_of_arguments_and_argument_names
    # This test ensures that the current test is matched to the measure inputs
    test_name = 'test_number_of_arguments_and_argument_names'
    puts "\n######\nTEST:#{test_name}\n######\n"

    # Create an instance of the measure
    measure = ElectricResistanceBoilers.new

    # Make an empty model
    model = OpenStudio::Model::Model.new

    # Get arguments and test that they are what we are expecting
    arguments = measure.arguments(model)
    assert_equal(0, arguments.size)
  end

  def test_boiler_model
    osm_name = '370_warehouse_pvav_gas_boiler_reheat_2A.osm'
    epw_name = 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16.epw'

    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)

    # Create an instance of the measure
    measure = ElectricResistanceBoilers.new

    # Load the model; only used here for populating arguments
    model = load_model(osm_path)
    arguments = measure.arguments(model)
    argument_map = OpenStudio::Measure.convertOSArgumentVectorToMap(arguments)
    # put base case assertions here
    # create hash of argument values
    args_hash = {}
    # populate argument with specified hash value if specified
    arguments.each do |arg|
      temp_arg_var = arg.clone
      if args_hash.key?(arg.name)
        assert(temp_arg_var.setValue(args_hash[arg.name]), "Could not set #{arg.name} to #{args_hash[arg.name]}")
      end
      argument_map[arg.name] = temp_arg_var
    end

    # Apply the measure to the model and optionally run the model
    result = apply_measure_and_run(__method__, measure, argument_map, osm_path, epw_path, run_model: false)
    assert_equal('Success', result.value.valueName)
    model = load_model(File.expand_path(model_output_path(__method__)))

    # confirm that boilers in model are now electric
    boilers = model.getBoilerHotWaters
    if boilers.empty?
      runner.registerInfo('Model does not have any boilers. Measure not applicable.')
    else
      boilers.each do |boiler|
        boiler_fuel_type = boiler.fuelType
        boiler_efficiency = boiler.nominalThermalEfficiency
        assert_equal('Electricity', boiler_fuel_type)
        assert_equal(1.0, boiler_efficiency)
      end
    end
  end

  def test_wshp_model
    osm_name = '380_wshp_boiler.osm'
    epw_name = 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16.epw'

    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)

    # Create an instance of the measure
    measure = ElectricResistanceBoilers.new

    # Load the model; only used here for populating arguments
    model = load_model(osm_path)
    arguments = measure.arguments(model)
    argument_map = OpenStudio::Measure.convertOSArgumentVectorToMap(arguments)
    # put base case assertions here
    # create hash of argument values
    args_hash = {}
    # populate argument with specified hash value if specified
    arguments.each do |arg|
      temp_arg_var = arg.clone
      if args_hash.key?(arg.name)
        assert(temp_arg_var.setValue(args_hash[arg.name]), "Could not set #{arg.name} to #{args_hash[arg.name]}")
      end
      argument_map[arg.name] = temp_arg_var
    end

    # Apply the measure to the model and optionally run the model
    result = apply_measure_and_run(__method__, measure, argument_map, osm_path, epw_path, run_model: false)
    assert_equal('Success', result.value.valueName)
    model = load_model(File.expand_path(model_output_path(__method__)))

    # confirm that boilers in model are now electric
    boilers = model.getBoilerHotWaters
    if boilers.empty?
      runner.registerInfo('Model does not have any boilers. Measure not applicable.')
    else
      boilers.each do |boiler|
        boiler_fuel_type = boiler.fuelType
        boiler_efficiency = boiler.nominalThermalEfficiency
        assert_equal('Electricity', boiler_fuel_type)
        assert_equal(1.0, boiler_efficiency)
      end
    end
  end

  def test_not_applicable_model
    osm_name = '361_Retail_PSZ_Gas_5a.osm'
    epw_name = 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16.epw'

    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)

    # Create an instance of the measure
    measure = ElectricResistanceBoilers.new

    # Load the model; only used here for populating arguments
    model = load_model(osm_path)
    arguments = measure.arguments(model)
    argument_map = OpenStudio::Measure.convertOSArgumentVectorToMap(arguments)
    # put base case assertions here
    # create hash of argument values

    # Apply the measure to the model and optionally run the model
    result = apply_measure_and_run(__method__, measure, argument_map, osm_path, epw_path, run_model: false)
    assert_equal('NA', result.value.valueName)
    load_model(File.expand_path(model_output_path(__method__)))
  end

  # supporting method: a loop with hard sized boilers, each with its own limits
  def add_boiler_loop(model, name, boilers)
    plant_loop = OpenStudio::Model::PlantLoop.new(model)
    plant_loop.setName(name)
    plant_loop.sizingPlant.setDesignLoopExitTemperature(82.0)
    plant_loop.sizingPlant.setLoopDesignTemperatureDifference(11.0)
    OpenStudio::Model::SetpointManagerScheduled.new(model, OpenStudio::Model::ScheduleConstant.new(model)).addToNode(plant_loop.supplyOutletNode)
    boilers.each do |boiler_name, fuel, efficiency, capacity_w|
      boiler = OpenStudio::Model::BoilerHotWater.new(model)
      boiler.setName(boiler_name)
      boiler.setFuelType(fuel)
      boiler.setNominalThermalEfficiency(efficiency)
      boiler.setNominalCapacity(capacity_w) unless capacity_w.nil?
      boiler.setDesignWaterFlowRate(0.004) unless capacity_w.nil?
      boiler.setMaximumPartLoadRatio(1.1)
      boiler.setSizingFactor(0.6)
      boiler.setWaterOutletUpperTemperatureLimit(93.0)
      boiler.setBoilerFlowMode('LeavingSetpointModulated')
      plant_loop.addSupplyBranchForComponent(boiler)
    end
    plant_loop
  end

  # supporting method: the same model with handles that follow from the names of its objects. OpenStudio lists objects in
  # the order of their handles, which are random, and numbers the names of the boilers in that order.
  def with_fixed_handles(model, test_name)
    text = model.to_s
    model.objects.sort_by { |object| [object.iddObject.name, object.name.is_initialized ? object.name.get : ''] }.each_with_index do |object, index|
      text = text.gsub(object.handle.to_s, format('{00000000-0000-4000-8000-%012x}', index + 1))
    end
    FileUtils.mkdir_p(run_dir(test_name))
    path = File.expand_path("#{run_dir(test_name)}/in_fixed.osm")
    File.write(path, text)
    load_model(path)
  end

  # supporting method: run the measure on a model that needs no sizing run
  def run_measure(model)
    measure = ElectricResistanceBoilers.new
    runner = OpenStudio::Measure::OSRunner.new(OpenStudio::WorkflowJSON.new)
    returned = measure.run(model, runner, OpenStudio::Measure.convertOSArgumentVectorToMap(measure.arguments(model)))
    [returned, runner.result]
  end

  # every boiler of the building, whatever its fuel and its loop, becomes an electric one of 100% efficiency whose
  # capacity is found again, and nothing else changes
  def test_every_boiler_becomes_electric
    model = OpenStudio::Model::Model.new
    add_boiler_loop(model, 'Hot Water Loop', [['Boiler 1', 'NaturalGas', 0.76, 100_000.0], ['Boiler 2', 'FuelOilNo2', 0.81, 200_000.0]])
    add_boiler_loop(model, 'Heat Pump Loop', [['Heat Pump Loop Supplemental Boiler', 'Propane', 0.79, 300_000.0]])
    add_boiler_loop(model, 'Not Sized Loop', [['Not Sized Boiler', 'NaturalGas', 0.8, nil]])
    water_heating = add_boiler_loop(model, 'Service Water Loop', [])
    water_heater = OpenStudio::Model::WaterHeaterMixed.new(model)
    water_heater.setHeaterFuelType('NaturalGas')
    water_heating.addSupplyBranchForComponent(water_heater)
    model = with_fixed_handles(model, __method__)
    model.getBoilerHotWaterByName('Boiler 1').get.setNormalizedBoilerEfficiencyCurve(OpenStudio::Model::CurveBiquadratic.new(model))
    loops = model.getBoilerHotWaters.to_h { |boiler| [boiler.handle.to_s, boiler.plantLoop.get.nameString] }
    # what is not a boiler or its curve, without the record the HVAC creator keeps of what it set
    others = ->(changed) { changed.objects.reject { |object| object.iddObject.name.match?(/Boiler|Curve|AdditionalProperties/) }.map(&:to_s).sort }
    before = others.call(model)

    returned, result = run_measure(model)
    assert(returned)
    assert_equal('Success', result.value.valueName)

    boilers = model.getBoilerHotWaters
    assert_equal(loops, boilers.to_h { |boiler| [boiler.handle.to_s, boiler.plantLoop.get.nameString] }, 'each boiler is where it was')
    boilers.each do |boiler|
      assert_equal('Electricity', boiler.fuelType)
      assert_in_delta(1.0, boiler.nominalThermalEfficiency)
      assert(boiler.isNominalCapacityAutosized)
      assert(boiler.isDesignWaterFlowRateAutosized)
      # its limits and its part of the load stay
      assert_equal([1.1, 0.6, 93.0, 'LeavingSetpointModulated'],
                   [boiler.maximumPartLoadRatio, boiler.sizingFactor, boiler.waterOutletUpperTemperatureLimit, boiler.boilerFlowMode])
    end
    assert_equal(['Electric Boiler Thermal Eff 1.0', 'Electric Boiler Thermal Eff 1.0 1', 'Electric Boiler Thermal Eff 1.0 2', 'Electric Boiler Thermal Eff 1.0 3'],
                 boilers.map(&:nameString).sort)

    # one curve for all: 98% of the efficiency with no load and all of it at full load
    curves = boilers.map { |boiler| boiler.normalizedBoilerEfficiencyCurve.get }
    assert_equal(1, curves.uniq(&:handle).size)
    assert_equal('Electric Boiler Efficiency Curve', curves.first.nameString)
    { 0.0 => 0.98, 0.5 => 0.99, 1.0 => 1.0 }.each { |ratio, efficiency| assert_in_delta(efficiency, curves.first.to_CurveLinear.get.evaluate(ratio), 1e-9) }
    assert_equal(before, others.call(model), 'loops, setpoints and water heaters are left alone')

    # reporting
    assert_equal('The building started with 4 hot water boilers.', result.stepInitialCondition.get)
    assert_equal('The building finished with 4 electric boilers.', result.stepFinalCondition.get)
    assert_equal(4, result.stepInfo.size)
    assert_includes(result.stepInfo, 'Existing boiler Boiler 2 has nominal efficiency 0.81, fuel type FuelOilNo2, and nominal capacity 200000 W.')
  end

  # a building with other sources of hot water only is left as it was
  def test_no_boiler_changes_nothing
    model = OpenStudio::Model::Model.new
    add_boiler_loop(model, 'District Loop', []).addSupplyBranchForComponent(OpenStudio::Model::DistrictHeatingWater.new(model))
    add_boiler_loop(model, 'Service Water Loop', []).addSupplyBranchForComponent(OpenStudio::Model::WaterHeaterMixed.new(model))
    before = model.to_s
    returned, result = run_measure(model)
    assert(returned)
    assert_equal('NA', result.value.valueName)
    assert_match(/No hot water boilers found/, result.stepInfo.join)
    assert_equal(before, model.to_s)
  end

  # the measure changes the model through an HVAC creator spec: every part of it has to be valid and have an effect
  def test_spec_is_valid
    model = OpenStudio::Model::Model.new
    add_boiler_loop(model, 'Hot Water Loop', [['Boiler 1', 'NaturalGas', 0.76, 100_000.0], ['Boiler 2', 'NaturalGas', 0.81, nil]])
    check = OpenstudioStandards::HVAC.check_hvac_spec(model, ElectricResistanceBoilers.new.upgrade_spec)
    assert(check[:valid], check[:errors].join("\n"))
    assert_empty(check[:warnings])
    assert_equal([['change', ['Boiler 1', 'Boiler 2']]], check[:retrofits].map { |record| record.values_at(:operation, :selected) })
  end

  # an upgrade that cannot be built stops the workflow
  def test_failed_build_fails_the_measure
    model = OpenStudio::Model::Model.new
    add_boiler_loop(model, 'Hot Water Loop', [['Boiler 1', 'NaturalGas', 0.76, 100_000.0]])
    OpenstudioStandards::HVAC.stub(:apply_hvac, ->(*_args, **_options) { raise ArgumentError, 'refused' }) do
      returned, result = run_measure(model)
      refute(returned)
      assert_equal('Fail', result.value.valueName)
      assert_equal(['Could not upgrade the boilers: refused'], result.stepErrors.to_a)
    end
  end
end
