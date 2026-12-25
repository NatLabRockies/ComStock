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

class CondensingBoilerTest < Minitest::Test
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
    File.join(File.dirname(__FILE__), 'output', test_name.to_s)
  end

  def model_input_path(osm_name)
    # return models_for_tests.select { |x| set[:model] == osm_name }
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
    # if File.exist?(model_output_path(test_name))
    # FileUtils.rm(model_output_path(test_name))
    # end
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
    measure = CondensingBoilers.new

    # Make an empty model
    model = OpenStudio::Model::Model.new

    # Get arguments and test that they are what we are expecting
    arguments = measure.arguments(model)
    assert_equal(0, arguments.size)
  end

  def test_pvav_gas_boiler_model
    osm_name = '370_warehouse_pvav_gas_boiler_reheat_2A.osm'
    epw_name = 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16.epw'

    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)

    # Create an instance of the measure
    measure = CondensingBoilers.new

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

    check_condensing_boilers(model)

    # confirm that boilers in model are now condensing (95% efficiency)
    boilers = model.getBoilerHotWaters
    if boilers.empty?
      runner.registerInfo('Model does not have any boilers. Measure not applicable.')
    else
      boilers.each do |boiler|
        boiler_fuel_type = boiler.fuelType
        boiler_efficiency = boiler.nominalThermalEfficiency
        boiler_name = boiler.name
        assert_equal('NaturalGas', boiler_fuel_type)
        assert_equal(0.95, boiler_efficiency)
        assert(boiler_name.get.include?('Condensing'))
      end
    end
  end

  def test_wshp_boiler_model
    osm_name = '380_wshp_boiler.osm'
    epw_name = 'NE_Kearney_Muni_725526_16.epw'

    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)

    # Create an instance of the measure
    measure = CondensingBoilers.new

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

    check_condensing_boilers(model)

    # confirm that boilers in model are now condensing (95% efficiency)
    boilers = model.getBoilerHotWaters
    if boilers.empty?
      runner.registerInfo('Model does not have any boilers. Measure not applicable.')
    else
      boilers.each do |boiler|
        boiler_fuel_type = boiler.fuelType
        boiler_efficiency = boiler.nominalThermalEfficiency
        boiler.name
        assert_equal('NaturalGas', boiler_fuel_type)
        assert_equal(0.95, boiler_efficiency)
        assert(boiler.name.get.include?('Condensing'))
      end
    end
  end

  def test_ptac_boiler_model
    osm_name = '380_ptac_with_gas_boiler.osm'
    epw_name = 'NE_Kearney_Muni_725526_16.epw'

    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)

    # Create an instance of the measure
    measure = CondensingBoilers.new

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

    check_condensing_boilers(model)

    # confirm that boilers in model are now condensing (95% efficiency)
    boilers = model.getBoilerHotWaters
    if boilers.empty?
      runner.registerInfo('Model does not have any boilers. Measure not applicable.')
    else
      boilers.each do |boiler|
        boiler_fuel_type = boiler.fuelType
        boiler_efficiency = boiler.nominalThermalEfficiency
        boiler_name = boiler.name
        assert_equal('NaturalGas', boiler_fuel_type)
        assert_equal(0.95, boiler_efficiency)
        assert(boiler_name.get.include?('Condensing'))
      end
    end
  end

  def test_psz_ac_boiler_model
    osm_name = '380_psz_ac_with_gas_boiler.osm'
    epw_name = 'NE_Kearney_Muni_725526_16.epw'

    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)

    # Create an instance of the measure
    measure = CondensingBoilers.new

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

    check_condensing_boilers(model)

    # confirm that boilers in model are now condensing (95% efficiency)
    boilers = model.getBoilerHotWaters
    if boilers.empty?
      runner.registerInfo('Model does not have any boilers. Measure not applicable.')
    else
      boilers.each do |boiler|
        boiler_fuel_type = boiler.fuelType
        boiler_efficiency = boiler.nominalThermalEfficiency
        boiler_name = boiler.name
        assert_equal('FuelOilNo2', boiler_fuel_type)
        assert_equal(0.95, boiler_efficiency)
        assert(boiler_name.get.include?('Condensing'))
      end
    end
  end

  def test_vav_air_cooled_chiller_boiler_model
    osm_name = '380_vav_air_cooled_chiller_with_gas_boiler_reheat.osm'
    epw_name = 'NE_Kearney_Muni_725526_16.epw'

    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)

    # Create an instance of the measure
    measure = CondensingBoilers.new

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

    check_condensing_boilers(model)

    # confirm that boilers in model are now condensing (95% efficiency)
    boilers = model.getBoilerHotWaters
    if boilers.empty?
      runner.registerInfo('Model does not have any boilers. Measure not applicable.')
    else
      boilers.each do |boiler|
        boiler_fuel_type = boiler.fuelType
        boiler_efficiency = boiler.nominalThermalEfficiency
        boiler_name = boiler.name
        assert_equal('NaturalGas', boiler_fuel_type)
        assert_equal(0.95, boiler_efficiency)
        assert(boiler_name.get.include?('Condensing'))
      end
    end
  end

  def test_doas_fcu_chiller_boiler_model
    osm_name = '380_doas_with_fan_coil_air_cooled_chiller_with_boiler.osm'
    epw_name = 'CO_FortCollins_16.epw'

    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)

    # Create an instance of the measure
    measure = CondensingBoilers.new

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

    check_condensing_boilers(model)

    # confirm that boilers in model are now condensing (95% efficiency)
    boilers = model.getBoilerHotWaters
    if boilers.empty?
      runner.registerInfo('Model does not have any boilers. Measure not applicable.')
    else
      boilers.each do |boiler|
        boiler_fuel_type = boiler.fuelType
        boiler_efficiency = boiler.nominalThermalEfficiency
        boiler_name = boiler.name
        assert_equal('NaturalGas', boiler_fuel_type)
        assert_equal(0.95, boiler_efficiency)
        assert(boiler_name.get.include?('Condensing'))
      end
    end
  end

  def test_vav_chiller_boiler_model
    osm_name = '380_vav_chiller_with_gas_boiler_reheat.osm'
    epw_name = 'NE_Kearney_Muni_725526_16.epw'

    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)

    # Create an instance of the measure
    measure = CondensingBoilers.new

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

    check_condensing_boilers(model)

    # confirm that boilers in model are now condensing (95% efficiency)
    boilers = model.getBoilerHotWaters
    if boilers.empty?
      runner.registerInfo('Model does not have any boilers. Measure not applicable.')
    else
      boilers.each do |boiler|
        boiler_fuel_type = boiler.fuelType
        boiler_efficiency = boiler.nominalThermalEfficiency
        boiler_name = boiler.name
        assert_equal('NaturalGas', boiler_fuel_type)
        assert_equal(0.95, boiler_efficiency)
        assert(boiler_name.get.include?('Condensing'))
      end
    end
  end

  def test_baseboard_gas_boiler_model
    osm_name = '380_direct_evap_cooler_baseboard_gas_boiler.osm'
    epw_name = 'NE_Kearney_Muni_725526_16.epw'

    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)

    # Create an instance of the measure
    measure = CondensingBoilers.new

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

    check_condensing_boilers(model)

    # confirm that boilers in model are now condensing (95% efficiency)
    boilers = model.getBoilerHotWaters
    if boilers.empty?
      runner.registerInfo('Model does not have any boilers. Measure not applicable.')
    else
      boilers.each do |boiler|
        boiler_fuel_type = boiler.fuelType
        boiler_efficiency = boiler.nominalThermalEfficiency
        boiler_name = boiler.name
        assert_equal('NaturalGas', boiler_fuel_type)
        assert_equal(0.95, boiler_efficiency)
        assert(boiler_name.get.include?('Condensing'))
      end
    end
  end

  def test_not_applicable_model
    osm_name = '361_Retail_PSZ_Gas_5a.osm'
    epw_name = 'NE_Kearney_Muni_725526_16.epw'

    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)

    # Create an instance of the measure
    measure = CondensingBoilers.new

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

  # supporting method: a hot water loop with hard sized boilers, and with a fixed setpoint of 75 C
  def add_boiler_loop(model, name, boilers)
    plant_loop = OpenStudio::Model::PlantLoop.new(model)
    plant_loop.setName(name)
    plant_loop.setMaximumLoopFlowRate(0.01)
    plant_loop.sizingPlant.setDesignLoopExitTemperature(75.0)
    plant_loop.sizingPlant.setLoopDesignTemperatureDifference(11.0)
    setpoint = OpenStudio::Model::ScheduleConstant.new(model)
    setpoint.setName("#{name} Setpoint")
    setpoint.setValue(75.0)
    manager = OpenStudio::Model::SetpointManagerScheduled.new(model, setpoint)
    manager.setName("#{name} Setpoint Manager")
    manager.addToNode(plant_loop.supplyOutletNode)
    pump = OpenStudio::Model::PumpVariableSpeed.new(model)
    pump.setName("#{name} Pump")
    pump.setRatedFlowRate(0.01)
    pump.addToNode(plant_loop.supplyInletNode)
    boilers.each do |boiler_name, fuel, efficiency|
      boiler = OpenStudio::Model::BoilerHotWater.new(model)
      boiler.setName(boiler_name)
      boiler.setFuelType(fuel)
      boiler.setNominalThermalEfficiency(efficiency)
      boiler.setNominalCapacity(100_000.0)
      boiler.setDesignWaterFlowRate(0.004)
      boiler.setMaximumPartLoadRatio(1.1)
      boiler.setSizingFactor(0.6)
      boiler.setWaterOutletUpperTemperatureLimit(95.0)
      plant_loop.addSupplyBranchForComponent(boiler)
    end
    plant_loop
  end

  # supporting method: a hot water coil with sizes and rated temperatures of its own
  def add_coil(model, name, plant_loop)
    coil = OpenStudio::Model::CoilHeatingWater.new(model)
    coil.setName(name)
    coil.setMaximumWaterFlowRate(0.001)
    coil.setUFactorTimesAreaValue(500.0)
    coil.setRatedInletWaterTemperature(75.0)
    coil.setRatedOutletWaterTemperature(64.0)
    coil.setRatedInletAirTemperature(12.8)
    coil.setRatedOutletAirTemperature(32.2)
    plant_loop.addDemandBranchForComponent(coil)
    coil
  end

  # supporting method: a building with every arrangement of boilers the measure tells apart, and hot water coils in an
  # air loop, in terminals and in fan coils, and a baseboard
  def building_with_boilers
    model = OpenStudio::Model::Model.new
    main = add_boiler_loop(model, 'Hot Water Loop', [['Boiler 1', 'NaturalGas', 0.76], ['Boiler 2', 'FuelOilNo2', 0.81]])
    second = add_boiler_loop(model, 'Second Hot Water Loop', [['Boiler 3', 'Propane', 0.79]])
    add_boiler_loop(model, 'Heat Pump Loop', [['Heat Pump Loop Supplemental Boiler', 'NaturalGas', 0.8]])
    district = add_boiler_loop(model, 'District Loop', [])
    district.addSupplyBranchForComponent(OpenStudio::Model::DistrictHeatingWater.new(model))
    # TODO: the measure gives the coils of loops without a boiler, as this one, the rated temperatures of condensing boilers too
    add_coil(model, 'District Coil', district)

    air_loop = OpenStudio::Model::AirLoopHVAC.new(model)
    OpenStudio::Model::FanVariableVolume.new(model).addToNode(air_loop.supplyOutletNode)
    add_coil(model, 'Preheat Coil', main).addToNode(air_loop.supplyOutletNode)
    zone = OpenStudio::Model::ThermalZone.new(model)
    terminal = OpenStudio::Model::AirTerminalSingleDuctVAVReheat.new(model, model.alwaysOnDiscreteSchedule, add_coil(model, 'Reheat Coil', main))
    air_loop.addBranchForZone(zone, terminal)
    fan_coil = OpenStudio::Model::ZoneHVACFourPipeFanCoil.new(model, model.alwaysOnDiscreteSchedule, OpenStudio::Model::FanOnOff.new(model),
                                                               OpenStudio::Model::CoilCoolingWater.new(model), add_coil(model, 'Fan Coil Coil', second))
    fan_coil.addToThermalZone(zone)
    baseboard = OpenStudio::Model::CoilHeatingWaterBaseboard.new(model)
    baseboard.setMaximumWaterFlowRate(0.002)
    second.addDemandBranchForComponent(baseboard)
    OpenStudio::Model::ZoneHVACBaseboardConvectiveWater.new(model, model.alwaysOnDiscreteSchedule, baseboard).addToThermalZone(zone)
    model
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
    measure = CondensingBoilers.new
    runner = OpenStudio::Measure::OSRunner.new(OpenStudio::WorkflowJSON.new)
    returned = measure.run(model, runner, OpenStudio::Measure.convertOSArgumentVectorToMap(measure.arguments(model)))
    [returned, runner.result]
  end

  # supporting method: a model has condensing boilers, and the loops of all but the supplemental ones run at their temperatures.
  # 180 F is 82.22 C, 140 F is 60 C, 50 F is 10 C and 20 F is -6.67 C; the design return water is 22.2 K colder than the supply.
  def check_condensing_boilers(model)
    refute_empty(model.getBoilerHotWaters)
    curves = model.getBoilerHotWaters.map { |boiler| boiler.normalizedBoilerEfficiencyCurve.get }
    assert_equal(1, curves.uniq(&:handle).size)
    assert_equal('Condensing Boiler Biquadratic Curve', curves.first.nameString)
    model.getBoilerHotWaters.each do |boiler|
      assert_in_delta(0.95, boiler.nominalThermalEfficiency)
      assert_equal('EnteringBoiler', boiler.efficiencyCurveTemperatureEvaluationVariable.get)
      assert_in_delta(82.222, boiler.waterOutletUpperTemperatureLimit, 0.001)
      next if boiler.nameString.start_with?('Supplemental Condensing Boiler Thermal Eff 0.95')

      assert(boiler.nameString.start_with?('Main Condensing Boiler Thermal Eff 0.95'), boiler.nameString)
      plant_loop = boiler.plantLoop.get
      assert_in_delta(82.222, plant_loop.sizingPlant.designLoopExitTemperature, 0.001)
      assert_in_delta(22.2, plant_loop.sizingPlant.loopDesignTemperatureDifference, 0.001)
      managers = plant_loop.supplyOutletNode.setpointManagers
      assert_equal(1, managers.size, "#{plant_loop.name} has one setpoint manager")
      reset = managers.first.to_SetpointManagerOutdoorAirReset.get
      assert_equal('Temperature', reset.controlVariable)
      assert_in_delta(60.0, reset.setpointatOutdoorHighTemperature, 0.001)
      assert_in_delta(10.0, reset.outdoorHighTemperature, 0.001)
      assert_in_delta(82.222, reset.setpointatOutdoorLowTemperature, 0.001)
      assert_in_delta(-6.667, reset.outdoorLowTemperature, 0.001)
    end
    model.getCoilHeatingWaters.each do |coil|
      assert_in_delta(82.222, coil.ratedInletWaterTemperature, 0.001, coil.nameString)
      assert_in_delta(60.022, coil.ratedOutletWaterTemperature, 0.001, coil.nameString)
    end
  end

  # every boiler becomes a condensing one of its own fuel and size. The loops of all but supplemental boilers get the
  # temperatures of condensing boilers. Everything else stays.
  def test_main_and_supplemental_boilers
    model = with_fixed_handles(building_with_boilers, __method__)
    # what the measure has no business with
    changed = /Boiler|Curve|CoilHeatingWater\z|SetpointManager|SizingPlant|ScheduleConstant|AdditionalProperties|Connection|Node/
    others = ->(from) { from.objects.reject { |object| object.iddObject.name.delete(':').match?(changed) }.map { |object| object.to_s.gsub(/\{[-0-9a-f]+\}/, '') }.sort }
    other_loops = -> { ['Heat Pump Loop', 'District Loop'].flat_map { |name| model.getPlantLoopByName(name).get.then { |plant_loop| [plant_loop.sizingPlant.to_s, *plant_loop.supplyOutletNode.setpointManagers.map(&:to_s)] } } }
    before = [others.call(model), other_loops.call]
    boilers = model.getBoilerHotWaters.to_h { |boiler| [boiler.handle.to_s, [boiler.plantLoop.get.nameString, boiler.fuelType]] }

    returned, result = run_measure(model)
    assert(returned)
    assert_equal('Success', result.value.valueName)
    check_condensing_boilers(model)
    assert_equal(before, [others.call(model), other_loops.call], 'pumps, baseboards, terminals, fans and the loops of other sources are left alone')
    assert_equal(4, model.getSetpointManagers.size, 'no setpoint manager is left over')

    # each boiler is where it was, of the size and the fuel it was
    assert_equal(boilers, model.getBoilerHotWaters.to_h { |boiler| [boiler.handle.to_s, [boiler.plantLoop.get.nameString, boiler.fuelType]] })
    model.getBoilerHotWaters.each do |boiler|
      assert_equal([100_000.0, 0.004, 1.1, 0.6], [boiler.nominalCapacity.get, boiler.designWaterFlowRate.get, boiler.maximumPartLoadRatio, boiler.sizingFactor])
    end
    assert_equal(['Main Condensing Boiler Thermal Eff 0.95', 'Main Condensing Boiler Thermal Eff 0.95 1', 'Main Condensing Boiler Thermal Eff 0.95 2',
                  'Supplemental Condensing Boiler Thermal Eff 0.95'], model.getBoilerHotWaters.map(&:nameString).sort)
    supplemental = model.getBoilerHotWaters.find { |boiler| boiler.nameString.start_with?('Supplemental') }
    assert_equal('Heat Pump Loop', supplemental.plantLoop.get.nameString)

    # part load ratio and entering water temperature (C) to normalized efficiency, worked out apart from the measure. The boiler condenses
    # with cold water, and the temperature stops at 90 F (32.2 C) and 160 F (71.1 C).
    curve = supplemental.normalizedBoilerEfficiencyCurve.get.to_CurveBiquadratic.get
    { [1.0, 60.0] => 0.937544, [0.5, 40.0] => 0.992289, [0.1, 32.2222] => 1.021537, [0.1, 20.0] => 1.021537, [1.0, 71.1111] => 0.920812, [1.0, 80.0] => 0.920812 }.each do |(ratio, temperature_c), efficiency|
      assert_in_delta(efficiency, curve.evaluate(ratio, temperature_c), 1e-5, "at #{ratio} and #{temperature_c} C")
    end
    assert_equal([0.05, 1.0, 1.032], [curve.minimumValueofx, curve.maximumValueofx, curve.maximumCurveOutput.get])

    # the coils keep their sizes and their air temperatures
    model.getCoilHeatingWaters.each do |coil|
      assert_equal([0.001, 500.0, 12.8, 32.2], [coil.maximumWaterFlowRate.get, coil.uFactorTimesAreaValue.get, coil.ratedInletAirTemperature, coil.ratedOutletAirTemperature])
    end

    # reporting
    assert_equal('The building started with 4 hot water boilers.', result.stepInitialCondition.get)
    assert_equal('The building finished with 4 condensing boilers.', result.stepFinalCondition.get)
    assert_includes(result.stepInfo, 'Existing boiler Boiler 2 has nominal efficiency 0.81, fuel type FuelOilNo2, and nominal capacity 100000 W.')
    assert_equal(4, result.stepInfo.count { |info| info.start_with?('Existing boiler') })
    assert_equal(3, result.stepInfo.count { |info| info.start_with?('Added outdoor air reset setpoint manager') })
  end

  # a building with other sources of hot water only is left as it was
  def test_no_boiler_changes_nothing
    model = OpenStudio::Model::Model.new
    district = add_boiler_loop(model, 'District Loop', [])
    district.addSupplyBranchForComponent(OpenStudio::Model::DistrictHeatingWater.new(model))
    add_coil(model, 'District Coil', district)
    before = model.to_s
    returned, result = run_measure(model)
    assert(returned)
    assert_equal('NA', result.value.valueName)
    assert_match(/No hot water boilers found/, result.stepInfo.join)
    assert_equal(before, model.to_s)
  end

  # the measure changes the model through an HVAC creator spec: every part of it has to be valid and have an effect
  def test_spec_is_valid
    model = building_with_boilers
    check = OpenstudioStandards::HVAC.check_hvac_spec(model, CondensingBoilers.new.upgrade_spec(model))
    assert(check[:valid], check[:errors].join("\n"))
    assert_empty(check[:warnings])
    assert_equal([model.getBoilerHotWaters, model.getCoilHeatingWaters].map { |objects| objects.map(&:nameString).sort }, check[:retrofits].map { |record| record[:selected] })
  end

  # a boiler that is on no loop is an error that names it, and the model is left as it was
  def test_boiler_on_no_loop_changes_nothing
    model = building_with_boilers
    OpenStudio::Model::BoilerHotWater.new(model).setName('Loose Boiler')
    before = model.to_s
    returned, result = run_measure(model)
    refute(returned)
    assert_equal('Fail', result.value.valueName)
    assert_match(/Loose Boiler is not on a plant loop/, result.stepErrors.join)
    assert_equal(before, model.to_s)
  end

  # an upgrade that cannot be built stops the workflow
  def test_failed_build_fails_the_measure
    model = building_with_boilers
    OpenstudioStandards::HVAC.stub(:apply_hvac, ->(*_args, **_options) { raise ArgumentError, 'refused' }) do
      returned, result = run_measure(model)
      refute(returned)
      assert_equal('Fail', result.value.valueName)
      assert_equal(['Could not upgrade the boilers: refused'], result.stepErrors.to_a)
    end
  end
end
