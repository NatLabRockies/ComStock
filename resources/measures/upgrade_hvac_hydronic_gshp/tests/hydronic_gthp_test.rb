# ComStock™, Copyright (c) 2020 Alliance for Sustainable Energy, LLC. All rights reserved.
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
require 'open3'
require 'json'
require 'sqlite3'
require 'minitest/mock'
require_relative '../measure'
require_relative '../../../../test/helpers/minitest_helper'


class HydronicGTHPTest < Minitest::Test
  def setup
    # Check that the test is being run in an environment that has the GHEdesigner package
    command = 'ghedesigner --help'
    begin
      Open3.capture3(command)
    rescue StandardError
      msg = 'GHEDesigner python package not found in this test environment, pip install GHEDesigner and retry'
      raise LoadError.new msg
    end
  end

  # return file paths to test models in test directory
  def models_for_tests
    paths = Dir.glob(File.join(__dir__, '../../../tests/models/*.osm'))
    paths.map { |path| File.expand_path(path) }
  end

  # return file paths to epw files in test directory
  def epws_for_tests
    paths = Dir.glob(File.join(__dir__, '../../../tests/weather/*.epw'))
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
    rd = File.absolute_path(File.join(__dir__, 'output', test_name.to_s))
    puts "caller: #{caller[0]} run_dir(#{test_name}) = #{rd}"
    File.absolute_path(File.join(__dir__, 'output', test_name.to_s))
  end

  def model_input_path(osm_name)
    File.absolute_path(File.join(__dir__, '../../../tests/models', osm_name))
  end

  def epw_input_path(epw_name)
    File.absolute_path(File.join(__dir__, '../../../tests/weather', epw_name))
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

  def populate_argument_map(measure, osm_path, args_hash)
    # Load the model; only used here for populating arguments
    model = load_model(osm_path)
    arguments = measure.arguments(model)
    argument_map = OpenStudio::Measure::OSArgumentMap.new

    # populate argument with specified hash value if specified
    arguments.each do |arg|
      temp_arg_var = arg.clone
      assert(temp_arg_var.setValue(args_hash[arg.name])) if args_hash.key?(arg.name)
      argument_map[arg.name] = temp_arg_var
    end

    argument_map
  end

  # Runs the model, applies the measure, reruns the model, and checks that
  # before/after annual energy consumption results are identical
  def apply_measure_and_run(test_name, measure, argument_map, osm_path, epw_path, run_model: false, model: nil)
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

    # copy the osm and epw to the test directory
    puts File.basename(osm_path)
    puts run_dir(test_name)
    new_osm_path = File.join(run_dir(test_name), File.basename(osm_path))
    puts "Copying #{osm_path}"
    puts "To #{new_osm_path}"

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

    # If the sql file from the sizing run exists, assign
    # it to the model for faster test runtime
    siz_sql_path = "#{run_dir(test_name)}/AnnualGHELoadsRun/run/eplusout.sql"
    puts "size_sql_path = #{siz_sql_path}"
    if File.exist?(siz_sql_path)
      puts('Reloading sql file from sizing run to speed testing')
      sql_path = OpenStudio::Path.new(siz_sql_path)
      sql = OpenStudio::SqlFile.new(sql_path)
      model.setSqlFile(sql)
    end

    # Run the measure
    puts "\nAPPLYING MEASURE..."
    measure.run(model, runner, argument_map)
    result = runner.result
    result_success = result.value.valueName == 'Success'

    # Show the output
    show_output(result)

    # Save model
    model.save(model_output_path(test_name), true)

    # Run the model after applying the measure and get annual energy consumption
    std = Standard.build('90.1-2013')
    if run_model && result_success
      puts "\nRUNNING MODEL AFTER MEASURE..."
      assert(std.model_run_simulation_and_log_errors(model, File.join(run_dir(test_name), 'AnnualRunRealGHEObjects')))
    end

    # change back directory
    Dir.chdir(start_dir)

    result
  end

  # Stands in for the EnergyPlus runs of the measure while StubbedRuns.results is set: the run writes the results file it
  # would have written, with the design sizes and the ground loads the test gives. The measure reads it as it reads any other.
  module StubbedRuns
    class << self
      # { sizes: [[type, name, description, value, units]], loads: [W], fail: name of the run that fails }, or nil
      attr_accessor :results
      # the folders of the runs that were asked for
      attr_accessor :runs
    end

    TABLES = <<~SQL.freeze
      CREATE TABLE Simulations (SimulationIndex INTEGER PRIMARY KEY, EnergyPlusVersion TEXT, TimeStamp TEXT, NumTimestepsPerHour INTEGER, Completed BOOL, CompletedSuccessfully BOOL);
      CREATE TABLE EnvironmentPeriods (EnvironmentPeriodIndex INTEGER PRIMARY KEY, SimulationIndex INTEGER, EnvironmentName TEXT, EnvironmentType INTEGER);
      CREATE TABLE Time (TimeIndex INTEGER PRIMARY KEY, Year INTEGER, Month INTEGER, Day INTEGER, Hour INTEGER, Minute INTEGER, Dst INTEGER, Interval INTEGER, IntervalType INTEGER, SimulationDays INTEGER, DayType TEXT, EnvironmentPeriodIndex INTEGER, WarmupFlag INTEGER);
      CREATE TABLE ReportDataDictionary (ReportDataDictionaryIndex INTEGER PRIMARY KEY, IsMeter INTEGER, Type TEXT, IndexGroup TEXT, TimestepType TEXT, KeyValue TEXT, Name TEXT, ReportingFrequency TEXT, ScheduleName TEXT, Units TEXT);
      CREATE TABLE ReportData (ReportDataIndex INTEGER PRIMARY KEY, TimeIndex INTEGER, ReportDataDictionaryIndex INTEGER, Value REAL);
      CREATE TABLE ComponentSizes (ComponentSizesIndex INTEGER PRIMARY KEY, CompType TEXT, CompName TEXT, Description TEXT, Value REAL, Units TEXT);
      CREATE TABLE TabularDataWithStrings (TabularDataIndex INTEGER PRIMARY KEY, Value TEXT, ReportName TEXT, ReportForString TEXT, TableName TEXT, RowName TEXT, ColumnName TEXT, Units TEXT);
      CREATE VIEW ReportVariableData AS SELECT ReportDataIndex As rowid, TimeIndex, ReportDataDictionaryIndex As ReportVariableDataDictionaryIndex, Value As VariableValue, NULL As ReportVariableExtendedDataIndex FROM ReportData;
      CREATE VIEW ReportVariableDataDictionary AS SELECT ReportDataDictionaryIndex As ReportVariableDataDictionaryIndex, Type As VariableType, IndexGroup, TimestepType, KeyValue, Name As VariableName, ReportingFrequency, ScheduleName, Units As VariableUnits FROM ReportDataDictionary;
      CREATE VIEW ReportMeterData AS SELECT rowid, TimeIndex, ReportVariableDataDictionaryIndex As ReportMeterDataDictionaryIndex, VariableValue, ReportVariableExtendedDataIndex FROM ReportVariableData WHERE 0;
      CREATE VIEW ReportMeterDataDictionary AS SELECT ReportVariableDataDictionaryIndex As ReportMeterDataDictionaryIndex, VariableType, IndexGroup, TimestepType, KeyValue, VariableName, ReportingFrequency, ScheduleName, VariableUnits FROM ReportVariableDataDictionary WHERE 0;
      INSERT INTO Simulations VALUES (1, 'EnergyPlus, Version 25.1.0', '', 4, 'TRUE', 'TRUE');
      INSERT INTO EnvironmentPeriods VALUES (1, 1, 'RUN PERIOD 1', 3);
    SQL

    def self.write(path, sizes, loads)
      FileUtils.rm_f(path)
      db = SQLite3::Database.new(path)
      db.execute_batch(TABLES)
      db.transaction do
        sizes.each { |type, name, description, value, units| db.execute('INSERT INTO ComponentSizes (CompType, CompName, Description, Value, Units) VALUES (?, ?, ?, ?, ?)', [type, name.upcase, description, value, units]) }
        db.execute("INSERT INTO ReportDataDictionary VALUES (1, 0, 'Avg', 'System', 'HVAC System', 'GROUND LOOP TEMPERATURE SOURCE (GROUND HEAT EXCHANGER PLACEHOLDER)', " \
                   "'Plant Temperature Source Component Heat Transfer Rate', 'Hourly', NULL, 'W')")
        loads.each_with_index do |load, i|
          hour = Time.utc(2009, 1, 1) + (i * 3600)
          db.execute('INSERT INTO Time VALUES (?, 2009, ?, ?, ?, 0, 0, 60, 1, ?, ?, 1, 0)', [i + 1, hour.month, hour.day, hour.hour + 1, (i / 24) + 1, hour.strftime('%A')])
          db.execute('INSERT INTO ReportData VALUES (?, ?, 1, ?)', [i + 1, i + 1, load])
        end
      end
      db.close
    end

    def model_run_simulation_and_log_errors(model, run_dir = "#{Dir.pwd}/Run")
      return super if StubbedRuns.results.nil?

      run = File.basename(run_dir)
      StubbedRuns.runs << run
      return false if StubbedRuns.results[:fail] == run

      FileUtils.mkdir_p("#{run_dir}/run")
      path = "#{run_dir}/run/eplusout.sql"
      model.resetSqlFile
      StubbedRuns.write(path, StubbedRuns.results[:sizes], run == 'AnnualGHELoadsRun' ? StubbedRuns.results[:loads] : [])
      model.setSqlFile(OpenStudio::SqlFile.new(OpenStudio::Path.new(path)))
    end
  end
  Standard.prepend(StubbedRuns)

  # Stands in for the program GHEDesigner: writes the files of a borefield of so many boreholes. The other values differ
  # from the defaults of the measure, so that a value which is not read shows.
  class StubbedGHEDesigner
    attr_reader :inputs

    def initialize(boreholes, succeeds: true)
      @boreholes = boreholes
      @succeeds = succeeds
      @inputs = []
    end

    def call(command, chdir: nil)
      _, input, folder = command.split
      @inputs << JSON.parse(File.read(input))
      value = ->(number, units) { { 'units' => units, 'value' => number } }
      summary = { 'number_of_boreholes' => @boreholes, 'active_borehole_length' => value.call(120.0, 'm'), 'borehole_diameter' => value.call(0.15, 'm'), 'shank_spacing' => value.call(0.033, 'm'),
                  'pipe_geometry' => { 'pipe_outer_diameter' => value.call(0.042, 'm'), 'pipe_inner_diameter' => value.call(0.034, 'm') }, 'grout_thermal_conductivity' => value.call(1.1, 'W/mK'),
                  'soil_thermal_conductivity' => value.call(2.2, 'W/m-K'), 'soil_volumetric_heat_capacity' => value.call(2300.0, 'kJ/m3-K'), 'soil_undisturbed_ground_temp' => value.call(13.5, 'C'),
                  'fluid_density' => value.call(1000.0, 'kg/m3'), 'fluid_mass_flow_rate_per_borehole' => value.call(0.25, 'kg/s') }
      File.write("#{folder}/SimulationSummary.json", JSON.generate('ghe_system' => summary))
      File.write("#{folder}/Gfunction.csv", "ln(t/ts),H:120.00,H:120.00_bhw\n-8.5,1.5,1.4\n-4.0,3.25,3.1\n1.0,6.75,6.6\n")
      ['', '', Struct.new(:success?).new(@succeeds)]
    end
  end

  # Applies the measure to a model with the two EnergyPlus runs and GHEDesigner stubbed
  #
  # @return [Array] the result, and the GHEDesigner stub
  def apply_with_stubbed_runs(test_name, model, args: {}, sizes: [], loads: [10_000.0, -20_000.0] * 4380, boreholes: 40, ghedesigner_succeeds: true, fail: nil, measure: HVACHydronicGSHP.new)
    # a folder for each application in a test: the results file of the one before can still be open, which keeps Windows
    # from deleting it, and the measure takes the annual run as done when it finds one
    FileUtils.rm_rf(run_dir(test_name)) if @stubbed_run_dir.nil?
    @applications = @applications.to_i + 1
    @stubbed_run_dir = "#{run_dir(test_name)}/#{@applications}"
    FileUtils.mkdir_p(@stubbed_run_dir)
    argument_map = OpenStudio::Measure::OSArgumentMap.new
    measure.arguments(model).each do |arg|
      arg = arg.clone
      assert(arg.setValue(args[arg.name]), "argument #{arg.name}") if args.key?(arg.name)
      argument_map[arg.name] = arg
    end
    runner = OpenStudio::Measure::OSRunner.new(OpenStudio::WorkflowJSON.new)
    ghedesigner = StubbedGHEDesigner.new(boreholes, succeeds: ghedesigner_succeeds)
    StubbedRuns.results = { sizes: sizes, loads: loads, fail: fail }
    StubbedRuns.runs = []
    Dir.chdir(@stubbed_run_dir) { Open3.stub(:capture3, ghedesigner.method(:call)) { measure.run(model, runner, argument_map) } }
    [runner.result, ghedesigner]
  ensure
    model.resetSqlFile
    StubbedRuns.results = nil
  end

  # a building of three zones: one VAV air loop with reheat, an air cooled chiller and a boiler
  def small_vav_model
    load_model(model_input_path('380_vav_air_cooled_chiller_with_gas_boiler_reheat.osm'))
  end

  # what a sizing run reports for a chiller and a boiler
  def chiller_size(chiller, capacity_w)
    ['Chiller:Electric:EIR', chiller.nameString, 'Design Size Reference Capacity', capacity_w, 'W']
  end

  def boiler_size(boiler, capacity_w)
    ['Boiler:HotWater', boiler.nameString, 'Design Size Nominal Capacity', capacity_w, 'W']
  end

  def only(objects)
    assert_equal(1, objects.size, objects.map(&:nameString).join(', '))
    objects.first
  end

  def plant_loop(model, name)
    loop = model.getPlantLoopByName(name)
    assert(loop.is_initialized, "no plant loop '#{name}'")
    loop.get
  end

  # the types of the components on one side of a plant loop, without nodes, splitters, mixers and pipes
  def equipment_types(components)
    components.map { |component| component.iddObjectType.valueName }.grep_v(/Node|Connector|Pipe/).sort
  end

  def types_of(loop, side)
    equipment_types(side == :supply ? loop.supplyComponents : loop.demandComponents)
  end

  def assert_setpoint(loop, *temperatures_c)
    manager = only(loop.supplyOutletNode.setpointManagers)
    schedules = if manager.to_SetpointManagerScheduledDualSetpoint.is_initialized
                  manager = manager.to_SetpointManagerScheduledDualSetpoint.get
                  [manager.lowSetpointSchedule.get, manager.highSetpointSchedule.get]
                else
                  manager = manager.to_SetpointManagerScheduled.get
                  [manager.schedule]
                end
    assert_equal('Temperature', manager.controlVariable)
    values = schedules.map { |schedule| schedule.to_ScheduleConstant.get.value }
    assert_equal(temperatures_c.size, values.size, loop.nameString)
    temperatures_c.zip(values).each { |expected, value| assert_in_delta(expected, value, 0.01, loop.nameString) }
  end

  def assert_part_load_curve(pump)
    # 90.1 'VSD DP Reset': 18.5% power at 50% flow
    share = pump.coefficient1ofthePartLoadPerformanceCurve + (0.5 * pump.coefficient2ofthePartLoadPerformanceCurve) + (0.25 * pump.coefficient3ofthePartLoadPerformanceCurve) +
            (0.125 * pump.coefficient4ofthePartLoadPerformanceCurve)
    assert_in_delta(0.185, share, 0.001, pump.nameString)
  end

  # the value of a table of two variables at one of its points, over the divisor
  def table_value(curve, load_side_c, source_side_c)
    table = curve.to_TableLookup.get
    load_side, source_side = table.independentVariables.to_a
    [load_side, source_side].each { |variable| assert_equal(['Cubic', 'Constant'], [variable.interpolationMethod, variable.extrapolationMethod]) }
    row = load_side.values.to_a.index(load_side_c)
    column = source_side.values.to_a.index(source_side_c)
    assert_equal('DivisorOnly', table.normalizationMethod)
    table.outputValues.to_a[(row * source_side.values.size) + column] / table.normalizationDivisor
  end

  # Catalog values of the heat pumps: the output (W) at 90 kW class rating conditions, the EIR there, the source flow
  # (m3/s) per W of output, and two other points of the tables: temperatures (C) of the leaving load side water and of the entering
  # source side water, output (W) and EIR
  HEATING_HEAT_PUMP = { rated_w: 86_700.0, eir: 0.23419, flow_per_w: 6.907e-8, points: [[60.0, 0.0, 78_100.0, 0.398406375], [35.0, 10.0, 110_186.5, 0.184501845]], eir_fplr: [1.25, -0.25, 0.0] }.freeze
  COOLING_HEAT_PUMP = { rated_w: 94_100.0, eir: 0.21505, flow_per_w: 4.7078e-8, points: [[5.0, 25.0, 92_400.0, 0.193423598], [7.0, 30.0, 94_100.0, 0.215053763]], eir_fplr: [0.5203969, -0.77759, 1.255394] }.freeze

  def assert_heat_pump(heat_pump, catalog, capacity_w, load_loop)
    label = heat_pump.nameString
    assert_in_delta(capacity_w, heat_pump.referenceCapacity.get, 0.01 * capacity_w / 100, label)
    assert_in_delta(1 / catalog[:eir], heat_pump.referenceCoefficientofPerformance, 0.001, label)
    assert(heat_pump.isLoadSideReferenceFlowRateAutosized, label)
    assert_in_delta(catalog[:flow_per_w], heat_pump.sourceSideReferenceFlowRate.get / capacity_w, 0.001 * catalog[:flow_per_w], label)
    assert_equal('VariableSpeedPumping', heat_pump.flowMode, label)
    assert_equal('WaterSource', heat_pump.condenserType, label)
    assert_equal(load_loop, heat_pump.plantLoop.get, label)
    assert_equal('Condenser Loop', heat_pump.secondaryPlantLoop.get.nameString, label)
    catalog[:points].each do |load_c, source_c, output_w, eir|
      assert_in_delta(output_w / catalog[:rated_w], table_value(heat_pump.capacityModifierFunctionofTemperatureCurve, load_c, source_c), 0.0001, label)
      assert_in_delta(eir / catalog[:eir], table_value(heat_pump.electricInputtoOutputRatioModifierFunctionofTemperatureCurve, load_c, source_c), 0.0001, label)
    end
    curve = heat_pump.electricInputtoOutputRatioModifierFunctionofPartLoadRatioCurve.to_CurveQuadratic.get
    assert_equal(catalog[:eir_fplr], [curve.coefficient1Constant, curve.coefficient2x, curve.coefficient3xPOW2], label)

    # a pump of its own right before the source side of the heat pump
    pump = heat_pump.sourceSideWaterInletNode.get.inletModelObject.get.to_PumpVariableSpeed
    assert(pump.is_initialized, "#{label} has no source pump")
    pump = pump.get
    source_flow = heat_pump.sourceSideReferenceFlowRate.get
    assert_in_delta(source_flow, pump.ratedFlowRate.get, 1e-9, label)
    assert_in_delta(0.3 * source_flow, pump.minimumFlowRate, 1e-9, label)
    assert_in_delta(44_834.7, pump.ratedPumpHead, 0.1, label)
    assert_equal('Intermittent', pump.pumpControlType, label)
    assert_part_load_curve(pump)
    source_flow
  end

  def assert_heat_exchanger(heat_exchanger, supply_loop, demand_loop)
    assert_equal(supply_loop, heat_exchanger.plantLoop.get)
    assert_equal(demand_loop, heat_exchanger.secondaryPlantLoop.get)
    assert_equal(['Ideal', 'UncontrolledOn', 'LoopToLoop'], [heat_exchanger.heatExchangeModelType, heat_exchanger.controlType, heat_exchanger.heatTransferMeteringEndUseType])
  end

  # Checks the whole ground source heat pump plant.
  #
  # @param heating [Array<Float>, nil] the capacity (W) of each heating heat pump; nil for any number of the default 40 kW
  # @param cooling [Array<Float>, nil] the same for cooling
  # @param borefield [Hash] the 'ghe_system' part of the summary of GHEDesigner
  def assert_ground_source_plant(model, heating:, cooling:, borefield:, hot_water_c: 60.0, chilled_water_c: 6.667, hot_water_loop: 'Hot Water Loop')
    assert_empty(model.getBoilerHotWaters)
    assert_empty(model.getChillerElectricEIRs)
    ground_loop, source_loop, heating_loop, cooling_loop =
      ['Ground Loop', 'Condenser Loop', 'Intermediate Htg Condenser Loop', 'Intermediate Clg Condenser Loop'].map { |name| plant_loop(model, name) }

    # the heat pumps, on loops of their own
    heating ||= [40_000.0] * model.getHeatPumpPlantLoopEIRHeatings.size
    cooling ||= [40_000.0] * model.getHeatPumpPlantLoopEIRCoolings.size
    refute_empty(heating)
    refute_empty(cooling)
    assert_equal(heating.size, model.getHeatPumpPlantLoopEIRHeatings.size)
    assert_equal(cooling.size, model.getHeatPumpPlantLoopEIRCoolings.size)
    flows = model.getHeatPumpPlantLoopEIRHeatings.zip(heating).map { |heat_pump, capacity_w| assert_heat_pump(heat_pump, HEATING_HEAT_PUMP, capacity_w, heating_loop) }
    flows += model.getHeatPumpPlantLoopEIRCoolings.zip(cooling).map { |heat_pump, capacity_w| assert_heat_pump(heat_pump, COOLING_HEAT_PUMP, capacity_w, cooling_loop) }
    total_flow = flows.sum
    { heating_loop => ['OS_HeatPump_PlantLoop_EIR_Heating', heating, hot_water_c + 2, 10.0], cooling_loop => ['OS_HeatPump_PlantLoop_EIR_Cooling', cooling, chilled_water_c - 2, 3.0] }.each do |loop, (type, heat_pumps, temperature_c, minimum_c)|
      assert_equal(([type] * heat_pumps.size) + ['OS_Pump_ConstantSpeed'], types_of(loop, :supply))
      assert_equal(['OS_HeatExchanger_FluidToFluid'], types_of(loop, :demand))
      assert_equal('SequentialLoad', loop.loadDistributionScheme)
      assert_equal(loop == heating_loop ? 'Heating' : 'Cooling', loop.sizingPlant.loopType)
      assert_in_delta(temperature_c, loop.sizingPlant.designLoopExitTemperature, 0.01)
      assert_in_delta(minimum_c, loop.minimumLoopTemperature, 0.01)
      assert_in_delta(100.0, loop.maximumLoopTemperature, 0.01)
      assert_setpoint(loop, temperature_c)
      # these loops are not there in the building, so their pumps use next to nothing
      pump = only(loop.supplyComponents(OpenStudio::Model::PumpConstantSpeed.iddObjectType).map { |component| component.to_PumpConstantSpeed.get })
      assert_equal([100.0, 'Continuous'], [pump.ratedPumpHead, pump.pumpControlType])
    end

    # the source loop, whose only pumps are those of the heat pumps, takes and gives its heat through one heat exchanger
    assert_equal(['OS_HeatExchanger_FluidToFluid'], types_of(source_loop, :supply))
    assert_equal((['OS_HeatPump_PlantLoop_EIR_Cooling'] * cooling.size) + (['OS_HeatPump_PlantLoop_EIR_Heating'] * heating.size) + (['OS_Pump_VariableSpeed'] * (heating + cooling).size), types_of(source_loop, :demand))
    assert_in_delta(total_flow, source_loop.maximumLoopFlowRate.get, 1e-9)
    assert_setpoint(source_loop, 6.0, 35.0)
    # TODO: the middle of the two is 20.5 C, and the loop should be of the type Condenser
    assert_in_delta(20.0, source_loop.sizingPlant.designLoopExitTemperature, 0.01)
    assert_equal('Heating', source_loop.sizingPlant.loopType)
    ground_exchanger = source_loop.supplyComponents(OpenStudio::Model::HeatExchangerFluidToFluid.iddObjectType).first.to_HeatExchangerFluidToFluid.get
    assert_heat_exchanger(ground_exchanger, source_loop, ground_loop)
    assert_in_delta(-40.0, ground_exchanger.operationMinimumTemperatureLimit.get, 0.01)
    assert_in_delta(total_flow, ground_exchanger.loopSupplySideDesignFlowRate.get, 1e-9)
    assert_in_delta(total_flow, ground_exchanger.loopDemandSideDesignFlowRate.get, 1e-9)

    # the ground loop, with the borefield in the place of the temperature source
    assert_empty(model.getPlantComponentTemperatureSources.select { |source| source.nameString.include?('Placeholder') })
    assert_equal(['OS_GroundHeatExchanger_Vertical', 'OS_Pump_VariableSpeed'], types_of(ground_loop, :supply))
    assert_equal(['OS_HeatExchanger_FluidToFluid'], types_of(ground_loop, :demand))
    assert_setpoint(ground_loop, 7.5, 30.0)
    assert_equal('Condenser', ground_loop.sizingPlant.loopType)
    assert_in_delta(18.75, ground_loop.sizingPlant.designLoopExitTemperature, 0.01)
    pump = ground_loop.supplyComponents(OpenStudio::Model::PumpVariableSpeed.iddObjectType).first.to_PumpVariableSpeed.get
    assert_in_delta(66_955.1, pump.ratedPumpHead, 0.1)
    assert_equal('Continuous', pump.pumpControlType)
    assert_in_delta(0.3 * total_flow, pump.minimumFlowRate, 1e-9)
    assert_part_load_curve(pump)
    [ground_loop, source_loop].each { |loop| assert_equal([10.0, 100.0], [loop.minimumLoopTemperature, loop.maximumLoopTemperature], loop.nameString) }
    [ground_loop, source_loop].each { |loop| assert_equal(['PropyleneGlycol', 20], [loop.fluidType, loop.glycolConcentration]) }
    assert_borefield(only(model.getGroundHeatExchangerVerticals), borefield)

    # the building's loops get their heat and cold from the loops of the heat pumps
    { hot_water_loop => heating_loop, 'Chilled Water Loop' => cooling_loop }.each do |name, heat_pump_loop|
      loop = plant_loop(model, name)
      exchanger = only(loop.supplyComponents(OpenStudio::Model::HeatExchangerFluidToFluid.iddObjectType).map { |component| component.to_HeatExchangerFluidToFluid.get })
      assert_heat_exchanger(exchanger, loop, heat_pump_loop)
      assert_equal(['OS_HeatExchanger_FluidToFluid'], types_of(loop, :supply).grep_v(/Pump/))
    end
    assert_in_delta(hot_water_c, plant_loop(model, hot_water_loop).sizingPlant.designLoopExitTemperature, 0.01)
    assert_in_delta(11.1, plant_loop(model, hot_water_loop).sizingPlant.loopDesignTemperatureDifference, 0.01)

    limits = model.getConvergenceLimits
    assert_equal([1, 20, 10, 20], [limits.minimumSystemTimestep.get, limits.maximumHVACIterations, limits.minimumPlantIterations, limits.maximumPlantIterations])
  end

  def assert_borefield(ghx, borefield)
    value = ->(key) { borefield[key]['value'] }
    boreholes = borefield['number_of_boreholes']
    assert_equal(boreholes, ghx.numberofBoreHoles.get)
    assert_in_delta(boreholes * value.call('fluid_mass_flow_rate_per_borehole') / value.call('fluid_density'), ghx.designFlowRate.get, 1e-6)
    assert_in_delta(value.call('active_borehole_length'), ghx.boreHoleLength.get, 0.01)
    assert_in_delta(value.call('soil_thermal_conductivity'), ghx.groundThermalConductivity.get, 0.001)
    assert_in_delta(value.call('soil_volumetric_heat_capacity') * 1000, ghx.groundThermalHeatCapacity.get, 1.0)
    # EnergyPlus reads the ground temperature from the undisturbed ground temperature model
    assert_in_delta(value.call('soil_undisturbed_ground_temp'), ghx.undisturbedGroundTemperatureModel.to_SiteGroundTemperatureUndisturbedKusudaAchenbach.get.averageSoilSurfaceTemperature.get, 0.001)
    assert_in_delta(value.call('grout_thermal_conductivity'), ghx.groutThermalConductivity.get, 0.001)
    assert_in_delta(0.4, ghx.pipeThermalConductivity.get, 0.001)
    outer_m, inner_m = borefield['pipe_geometry'].values_at('pipe_outer_diameter', 'pipe_inner_diameter').map { |entry| entry['value'] }
    assert_in_delta(outer_m, ghx.pipeOutDiameter.get, 1e-6)
    assert_in_delta((outer_m - inner_m) / 2, ghx.pipeThickness.get, 1e-6)
    assert_in_delta(value.call('shank_spacing'), ghx.uTubeDistance.get, 1e-6)
    assert_in_delta(value.call('borehole_diameter') / 2 / value.call('active_borehole_length'), ghx.gFunctionReferenceRatio, 1e-9)
  end

  # Checks what a test with real EnergyPlus runs left
  def assert_replaced_by_ground_source_heat_pumps(test_name, result)
    assert_equal('Success', result.value.valueName)
    assert_ground_source_plant(load_model(model_output_path(test_name)), heating: nil, cooling: nil, borefield: borefield_summary(test_name))
  end

  # the summary GHEDesigner, or what stands in for it, wrote for a test
  def borefield_summary(test_name)
    JSON.parse(File.read("#{@stubbed_run_dir || run_dir(test_name)}/GHEDesigner/SimulationSummary.json"))['ghe_system']
  end

  def test_number_of_arguments_and_argument_names
    # Create an instance of the measure
    measure = HVACHydronicGSHP.new

    # Make an empty model
    model = OpenStudio::Model::Model.new

    # Get arguments and test that they are what we are expecting
    arguments = measure.arguments(model)
    assert_equal(11, arguments.size)
  end

  # test all applicable system types
  def test_pszac_gas_boiler
    osm_name = 'PSZ-AC_with_gas_boiler.osm'
    epw_name = 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16.epw'
    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)
    measure = HVACHydronicGSHP.new
    args_hash = {}
    argument_map = populate_argument_map(measure, osm_path, args_hash)
    result = apply_measure_and_run(__method__, measure, argument_map, osm_path, epw_path, run_model: true)
    assert_equal('NA', result.value.valueName)
  end

  def test_pvav_gas_boiler_reheat
    osm_name = 'PVAV_with_gas_boiler_reheat.osm'
    epw_name = 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16.epw'
    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)
    measure = HVACHydronicGSHP.new
    args_hash = {}
    argument_map = populate_argument_map(measure, osm_path, args_hash)
    result = apply_measure_and_run(__method__, measure, argument_map, osm_path, epw_path, run_model: true)
    assert_equal('NA', result.value.valueName)
  end

  def test_vav_air_cooled_chiller_with_gas_boiler_reheat
    osm_name = 'VAV_air_cooled_chiller_with_gas_boiler_reheat.osm'
    epw_name = 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16.epw'
    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)
    measure = HVACHydronicGSHP.new
    args_hash = {}
    argument_map = populate_argument_map(measure, osm_path, args_hash)
    result = apply_measure_and_run(__method__, measure, argument_map, osm_path, epw_path, run_model: true)
    assert_replaced_by_ground_source_heat_pumps(__method__, result)
  end

  def test_vav_chiller_pfp_boxes
    osm_name = 'Outpatient_VAV_chiller_PFP_boxes.osm'
    epw_name = 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16.epw'
    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)
    measure = HVACHydronicGSHP.new
    args_hash = {}
    argument_map = populate_argument_map(measure, osm_path, args_hash)
    result = apply_measure_and_run(__method__, measure, argument_map, osm_path, epw_path, run_model: true)
    assert_replaced_by_ground_source_heat_pumps(__method__, result)
  end

  def test_doas_fan_coil_air_cooled_chiller_boiler
    osm_name = 'DOAS_fan_coil_air_cooled_chiller_with_boiler.osm'
    epw_name = 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16.epw'
    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)
    measure = HVACHydronicGSHP.new
    args_hash = {}
    argument_map = populate_argument_map(measure, osm_path, args_hash)
    result = apply_measure_and_run(__method__, measure, argument_map, osm_path, epw_path, run_model: true)
    assert_replaced_by_ground_source_heat_pumps(__method__, result)
  end

  # test non-applicable system types
  def test_pszhp
    osm_name = 'PSZ-HP_gthp.osm'
    epw_name = 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16.epw'
    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)
    measure = HVACHydronicGSHP.new
    args_hash = {}
    argument_map = populate_argument_map(measure, osm_path, args_hash)
    result = apply_measure_and_run(__method__, measure, argument_map, osm_path, epw_path, run_model: true)
    assert_equal('NA', result.value.valueName)
  end

  # the models the measure leaves alone

  # a building with a boiler, a chiller and an air loop, for the screens of the measure
  def screened_model
    model = OpenStudio::Model::Model.new
    zone = OpenStudio::Model::ThermalZone.new(model)
    hot_water_loop = OpenStudio::Model::PlantLoop.new(model)
    hot_water_loop.addSupplyBranchForComponent(OpenStudio::Model::BoilerHotWater.new(model))
    chilled_water_loop = OpenStudio::Model::PlantLoop.new(model)
    chilled_water_loop.setName('Chilled Water Loop')
    chilled_water_loop.addSupplyBranchForComponent(OpenStudio::Model::ChillerElectricEIR.new(model))
    [model, zone, OpenStudio::Model::AirLoopHVAC.new(model), hot_water_loop, chilled_water_loop]
  end

  # @param speed [Symbol] :single or :two
  def dx_cooling_coil(model, speed)
    speed == :two ? OpenStudio::Model::CoilCoolingDXTwoSpeed.new(model) : OpenStudio::Model::CoilCoolingDXSingleSpeed.new(model)
  end

  def hot_water_coil(model, hot_water_loop)
    coil = OpenStudio::Model::CoilHeatingWater.new(model)
    hot_water_loop.addDemandBranchForComponent(coil)
    coil
  end

  def test_models_the_measure_leaves_alone
    screens = {
      'Heat pumps already present' => lambda { |model, zone, _, _, _|
        coils = [OpenStudio::Model::CoilHeatingWaterToAirHeatPumpEquationFit.new(model), OpenStudio::Model::CoilCoolingWaterToAirHeatPumpEquationFit.new(model)]
        fan = OpenStudio::Model::FanOnOff.new(model)
        OpenStudio::Model::ZoneHVACWaterToAirHeatPump.new(model, model.alwaysOnDiscreteSchedule, fan, *coils, OpenStudio::Model::CoilHeatingElectric.new(model)).addToThermalZone(zone)
      },
      'No boilers or chillers' => ->(model, _, _, _, _) { (model.getBoilerHotWaters + model.getChillerElectricEIRs).each(&:remove) },
      'Evaporative coolers' => ->(model, _, air_loop, _, _) { OpenStudio::Model::EvaporativeCoolerDirectResearchSpecial.new(model, model.alwaysOnDiscreteSchedule).addToNode(air_loop.supplyOutletNode) },
      'Baseboard heaters' => ->(model, zone, _, _, _) { OpenStudio::Model::ZoneHVACBaseboardConvectiveElectric.new(model).addToThermalZone(zone) },
      'No air loops' => ->(_, _, air_loop, _, _) { air_loop.remove },
      'district energy' => lambda { |model, zone, air_loop, _, chilled_water_loop|
        coil = OpenStudio::Model::CoilCoolingWater.new(model)
        coil.addToNode(air_loop.supplyOutletNode)
        chilled_water_loop.addDemandBranchForComponent(coil)
        chilled_water_loop.addSupplyBranchForComponent(OpenStudio::Model::DistrictCooling.new(model))
        air_loop.addBranchForZone(zone, OpenStudio::Model::AirTerminalSingleDuctVAVNoReheat.new(model, model.alwaysOnDiscreteSchedule))
      }
    }
    # packaged single zone units with hot water heat, as one unit or as coils on the air loop
    %i[single two].each do |speed|
      screens["single zone system with hot water heating #{speed} speed, unitary"] = lambda { |model, zone, air_loop, hot_water_loop, _|
        unit = OpenStudio::Model::AirLoopHVACUnitarySystem.new(model)
        unit.setCoolingCoil(dx_cooling_coil(model, speed))
        unit.setHeatingCoil(hot_water_coil(model, hot_water_loop))
        unit.addToNode(air_loop.supplyOutletNode)
        air_loop.addBranchForZone(zone, OpenStudio::Model::AirTerminalSingleDuctConstantVolumeNoReheat.new(model, model.alwaysOnDiscreteSchedule))
      }
    end
    screens['single zone system with hot water heating'] = lambda { |model, zone, air_loop, hot_water_loop, _|
      dx_cooling_coil(model, :single).addToNode(air_loop.supplyOutletNode)
      hot_water_coil(model, hot_water_loop).addToNode(air_loop.supplyOutletNode)
      air_loop.addBranchForZone(zone, OpenStudio::Model::AirTerminalSingleDuctConstantVolumeNoReheat.new(model, model.alwaysOnDiscreteSchedule))
    }
    screens['VAV with hot water reheat'] = lambda { |model, zone, air_loop, hot_water_loop, _|
      dx_cooling_coil(model, :two).addToNode(air_loop.supplyOutletNode)
      air_loop.addBranchForZone(zone, OpenStudio::Model::AirTerminalSingleDuctVAVReheat.new(model, model.alwaysOnDiscreteSchedule, hot_water_coil(model, hot_water_loop)))
    }
    # the schedules the measure makes before it looks are left in the model
    hvac = ->(model) { model.modelObjects.map { |object| object.iddObjectType.valueName }.reject { |type| type.start_with?('OS_Schedule', 'OS_Rendering') }.tally }
    screens.each do |label, screen|
      parts = screened_model
      screen.call(*parts)
      before = hvac.call(parts.first)
      result, = apply_with_stubbed_runs(__method__, parts.first)
      assert_equal('NA', result.value.valueName, label)
      assert_includes(result.stepInfo.join, label.sub(/ (single|two) speed.*/, ''))
      assert_empty(StubbedRuns.runs, label)
      assert_equal(before, hvac.call(parts.first), label)
    end
  end

  # the plant that replaces boilers and chillers

  def test_heat_pumps_replace_chiller_and_boiler
    model = small_vav_model
    chiller = only(model.getChillerElectricEIRs)
    boiler = only(model.getBoilerHotWaters)
    # sizes for the hotter water, which are not to stay
    hot_water_pump = only(model.getPumpVariableSpeeds.select { |pump| pump.plantLoop.get.nameString == 'Hot Water Loop' })
    hot_water_pump.setRatedFlowRate(0.001)
    hot_water_pump.setRatedPowerConsumption(500.0)
    plant_loop(model, 'Hot Water Loop').setPlantLoopVolume(1.0)
    # more than two heat pumps of 40 kW for cooling, less than one for heating
    result, = apply_with_stubbed_runs(__method__, model, sizes: [chiller_size(chiller, 100_000.0), boiler_size(boiler, 31_000.0)])
    assert_equal('Success', result.value.valueName)
    assert_equal('The building started with 1 hot water boilers.', result.stepInitialCondition.get)
    assert_equal('The building finished with 0 hot water boilers and and 1 heat pump water heater(s).', result.stepFinalCondition.get)
    assert_equal(%w[replace_boiler_with_gthp_SR AnnualGHELoadsRun], StubbedRuns.runs)
    assert_ground_source_plant(model, heating: [31_000.0], cooling: [40_000.0] * 3, borefield: borefield_summary(__method__))
    assert_setpoint(plant_loop(model, 'Hot Water Loop'), 60.0)
    # the ground loads are asked for every hour
    output = model.getOutputVariables.select { |variable| variable.variableName == 'Plant Temperature Source Component Heat Transfer Rate' }
    assert_equal(['Hourly'], output.map(&:reportingFrequency))
    # the borefield has the g-function GHEDesigner found, at the temperature of the borehole wall
    ghx = only(model.getGroundHeatExchangerVerticals)
    assert_equal([[-8.5, 1.5], [-4.0, 3.25], [1.0, 6.75]], ghx.gFunctions.map { |pair| [pair.lnValue, pair.gValue] })
    assert_in_delta(40 * 0.25 / 1000, ghx.designFlowRate.get, 1e-9)

    # the coils are sized again for the cooler water, and what the water flows through with them
    coils = model.getCoilHeatingWaters
    refute_empty(coils)
    coils.each do |coil|
      assert_in_delta(60.0, coil.ratedInletWaterTemperature, 0.01)
      assert_in_delta(52.0, coil.ratedOutletWaterTemperature, 0.01)
      assert(coil.isUFactorTimesAreaValueAutosized && coil.isMaximumWaterFlowRateAutosized && coil.isRatedCapacityAutosized, coil.nameString)
    end
    assert(plant_loop(model, 'Hot Water Loop').isMaximumLoopFlowRateAutosized)
    assert(plant_loop(model, 'Hot Water Loop').isPlantLoopVolumeAutocalculated)
    assert(hot_water_pump.isRatedFlowRateAutosized && hot_water_pump.isRatedPowerConsumptionAutosized)
    terminals = model.getAirTerminalSingleDuctVAVReheats
    refute_empty(terminals)
    terminals.each { |terminal| assert(terminal.isMaximumHotWaterOrSteamFlowRateAutosized && terminal.isMaximumAirFlowRateAutosized, terminal.nameString) }
    air_loop = only(model.getAirLoopHVACs)
    assert(air_loop.isDesignSupplyAirFlowRateAutosized && air_loop.sizingSystem.isCoolingDesignCapacityAutosized && air_loop.sizingSystem.isHeatingDesignCapacityAutosized)
    assert(only(model.getFanVariableVolumes).isMaximumFlowRateAutosized)
  end

  def test_arguments_change_setpoints_and_heat_pump_sizes
    model = small_vav_model
    before = model.getCoilHeatingWaters.to_h { |coil| [coil.nameString, coil.ratedInletWaterTemperature] }
    sizes = [chiller_size(only(model.getChillerElectricEIRs), 100_000.0), boiler_size(only(model.getBoilerHotWaters), 80_000.0)]
    args = { 'hw_setpoint_F' => 131.0, 'chw_setpoint_F' => 50.0, 'autosize_hc' => false, 'hp_des_cap_htg' => 20.0, 'hp_des_cap_clg' => 50.0 }
    result, = apply_with_stubbed_runs(__method__, model, args: args, sizes: sizes)
    assert_equal('Success', result.value.valueName)
    assert_empty(result.stepWarnings)
    # 80 kW is four heat pumps of 20 kW, not five
    assert_ground_source_plant(model, heating: [20_000.0] * 4, cooling: [50_000.0] * 2, borefield: borefield_summary(__method__), hot_water_c: 55.0, chilled_water_c: 10.0)
    assert_setpoint(plant_loop(model, 'Hot Water Loop'), 55.0)
    assert_equal(before, model.getCoilHeatingWaters.to_h { |coil| [coil.nameString, coil.ratedInletWaterTemperature] })
    refute(model.getCoilHeatingWaters.any?(&:isRatedCapacityAutosized))

    # water hotter than the performance data reaches
    result, = apply_with_stubbed_runs(__method__, small_vav_model, args: { 'hw_setpoint_F' => 146.0 })
    assert_equal('Success', result.value.valueName)
    assert_includes(only_message(result.stepWarnings), '146.0F is above or near the limit')
  end

  def only_message(messages)
    assert_equal(1, messages.size)
    messages.first
  end

  def test_borefield_is_designed_for_the_ground_loads
    model = small_vav_model
    chiller = only(model.getChillerElectricEIRs)
    boiler = only(model.getBoilerHotWaters)
    model.getBuilding.additionalProperties.setFeature('Soil Conductivity', 1.234)
    model.getBuilding.additionalProperties.setFeature('Undisturbed Ground Temperature', 9.876)
    loads = Array.new(8760) { |i| (i % 3 * 1000.0) - 500.0 }
    # 4 x 40 kW of heating: more than two boreholes can take at 0.2 L/s each
    result, ghedesigner = apply_with_stubbed_runs(__method__, model, sizes: [chiller_size(chiller, 30_000.0), boiler_size(boiler, 160_000.0)], loads: loads, boreholes: 2)
    assert_equal('Success', result.value.valueName)
    assert_equal(2, ghedesigner.inputs.size)
    first, second = ghedesigner.inputs
    assert_equal(['BOREHOLE', 0.2], first['design'].values_at('flow_type', 'flow_rate'))
    flow_l_per_s = plant_loop(model, 'Condenser Loop').maximumLoopFlowRate.get * 1000
    assert_equal('SYSTEM', second['design']['flow_type'])
    assert_in_delta(flow_l_per_s, second['design']['flow_rate'], 0.0001)
    ghedesigner.inputs.each do |input|
      assert_equal([1.23, 9.88], input['soil'].values_at('conductivity', 'undisturbed_temp'))
      assert_equal(loads, input['loads']['ground_loads'])
    end
    assert_ground_source_plant(model, heating: [40_000.0] * 4, cooling: [30_000.0], borefield: borefield_summary(__method__))

    # without properties of the soil at the building the defaults count, and enough boreholes need one design only
    model = small_vav_model
    %w[Soil\ Conductivity Undisturbed\ Ground\ Temperature].each { |feature| model.getBuilding.additionalProperties.resetFeature(feature) }
    _, ghedesigner = apply_with_stubbed_runs(__method__, model, boreholes: 40)
    defaults = JSON.parse(File.read(File.join(__dir__, '../resources/borefield_defaults.json')))
    assert_equal(1, ghedesigner.inputs.size)
    assert_equal(defaults['soil'], ghedesigner.inputs.first['soil'])
  end

  def test_runs_that_fail
    { 'replace_boiler_with_gthp_SR' => 'Sizing run for Hardsize model failed', 'AnnualGHELoadsRun' => 'Sizing run failed' }.each do |run, message|
      result, ghedesigner = apply_with_stubbed_runs(__method__, small_vav_model, fail: run)
      assert_equal('Fail', result.value.valueName, run)
      assert_includes(only_message(result.stepErrors), message)
      assert_empty(ghedesigner.inputs)
    end
    model = small_vav_model
    result, = apply_with_stubbed_runs(__method__, model, ghedesigner_succeeds: false)
    assert_equal('NA', result.value.valueName)
    assert(result.stepInfo.any? { |entry| entry.include?('Error running ghedesigner') })
    # what stands in for the borefield in the annual run is still there, at the middle of the setpoints of the ground loop
    source = only(model.getPlantComponentTemperatureSources.select { |object| object.nameString.include?('Placeholder') })
    assert_equal('Ground Loop', source.plantLoop.get.nameString)
    assert_equal('Constant', source.temperatureSpecificationType)
    assert_in_delta(18.75, source.sourceTemperature.get, 0.001)
  end

  def test_envelope_and_lighting_measures_run_as_asked
    %w[walls roof windows lighting].each do |argument|
      measure = HVACHydronicGSHP.new
      called = []
      %w[walls roof windows lighting].each do |name|
        measure.define_singleton_method("call_#{name}") do |model, runner|
          called << [name, model.getBoilerHotWaters.size]
          [OpenStudio::Measure::OSRunner.new(OpenStudio::WorkflowJSON.new).result, runner]
        end
      end
      result, = apply_with_stubbed_runs(__method__, small_vav_model, args: { argument => true }, measure: measure)
      assert_equal('Success', result.value.valueName, argument)
      # before the sizing run, so before the boiler is replaced
      assert_equal([[argument, 1]], called)
    end
  end

  # An air loop that had its coils changed is sized again
  def assert_air_loop_autosized(air_loop)
    assert(air_loop.isDesignSupplyAirFlowRateAutosized, air_loop.nameString)
    assert(air_loop.sizingSystem.isCoolingDesignCapacityAutosized && air_loop.sizingSystem.isHeatingDesignCapacityAutosized, air_loop.nameString)
  end

  def assert_new_hot_water_coil(coil, hot_water_c)
    assert_equal('Hot Water Loop', coil.plantLoop.get.nameString)
    assert_in_delta(hot_water_c, coil.ratedInletWaterTemperature, 0.01)
    assert_in_delta(hot_water_c - 10, coil.ratedOutletWaterTemperature, 0.01)
    assert(coil.isUFactorTimesAreaValueAutosized && coil.isMaximumWaterFlowRateAutosized, coil.nameString)
  end

  def assert_new_chilled_water_coil(coil, chilled_water_c)
    assert_equal('Chilled Water Loop', coil.plantLoop.get.nameString)
    assert_in_delta(chilled_water_c, coil.designInletWaterTemperature.get, 0.01)
    assert(coil.isDesignWaterFlowRateAutosized && coil.isDesignAirFlowRateAutosized, coil.nameString)
  end

  # The hard sizes of the building stay when the sizes of the sizing run are taken over
  def test_sizing_run_fills_in_autosized_fields_only
    model = small_vav_model
    terminals = model.getAirTerminalSingleDuctVAVReheats
    refute_empty(terminals)
    cooling_coil = only(model.getCoilCoolingWaters)
    cooling_coil.autosizeDesignWaterFlowRate
    sizes = terminals.map { |terminal| ['AirTerminal:SingleDuct:VAV:Reheat', terminal.nameString, 'Design Size Constant Minimum Air Flow Fraction', 0.05, ''] }
    sizes << ['Coil:Cooling:Water', cooling_coil.nameString, 'Design Size Design Water Flow Rate', 0.00123, 'm3/s']
    apply_with_stubbed_runs(__method__, model, sizes: sizes)
    terminals.each { |terminal| assert_in_delta(0.3, terminal.constantMinimumAirFlowFraction.get, 1e-9) }
    assert_in_delta(0.00123, cooling_coil.designWaterFlowRate.get, 1e-9)
  end

  # A building with a chiller and no boiler: hot water takes the place of the electric heat
  def test_electric_heat_becomes_hot_water_without_a_boiler
    model = load_model(model_input_path('VAV_with_PFP.osm'))
    terminals = model.getAirTerminalSingleDuctParallelPIUReheats
    assert_equal(9, terminals.size)
    # one coil on the air loop and one in each terminal, all hard sized: 72.8 kW, so two heat pumps
    electric_w = model.getCoilHeatingElectrics.sum { |coil| coil.nominalCapacity.get }
    assert_in_delta(72_848.0, electric_w, 1.0)
    # a second air loop, of a data center, keeps its coils
    crac = OpenStudio::Model::AirLoopHVAC.new(model)
    crac.setName('Data Center CRAC')
    crac_coil = OpenStudio::Model::CoilCoolingWater.new(model)
    crac_coil.addToNode(crac.supplyOutletNode)
    plant_loop(model, 'Chilled Water Loop').addDemandBranchForComponent(crac_coil)

    # the setpoint of a loop that is not there cannot be kept, so keep_setpoint makes no difference
    result, = apply_with_stubbed_runs(__method__, model, args: { 'hw_setpoint_F' => 122.0, 'keep_setpoint' => true })
    assert_equal('Success', result.value.valueName)
    assert_equal('The building started with 0 hot water boilers.', result.stepInitialCondition.get)
    assert_ground_source_plant(model, heating: [40_000.0] * 2, cooling: [40_000.0], borefield: borefield_summary(__method__), hot_water_c: 50.0)
    hot_water_loop = plant_loop(model, 'Hot Water Loop')
    assert_equal('Heating', hot_water_loop.sizingPlant.loopType)
    assert_setpoint(hot_water_loop, 50.0)
    assert_equal(['OS_HeatExchanger_FluidToFluid', 'OS_Pump_VariableSpeed'], types_of(hot_water_loop, :supply))

    # the coil right after the chilled water coil
    air_loop = only(model.getAirLoopHVACs.reject { |loop| loop == crac })
    coils = air_loop.supplyComponents.map(&:to_CoilHeatingWater).select(&:is_initialized).map(&:get)
    assert_new_hot_water_coil(only(coils), 50.0)
    # EnergyPlus finds the tolerance of its controller
    assert(coils.first.controllerWaterCoil.get.isControllerConvergenceToleranceDefaulted)
    cooling_coil = air_loop.supplyComponents.map(&:to_CoilCoolingWater).find(&:is_initialized).get
    assert_equal(cooling_coil.airOutletModelObject.get, coils.first.airInletModelObject.get)
    assert(cooling_coil.isDesignWaterFlowRateAutosized && cooling_coil.isDesignAirFlowRateAutosized)
    assert_empty(air_loop.supplyComponents(OpenStudio::Model::CoilHeatingElectric.iddObjectType))
    assert_equal(['OS_Coil_Cooling_Water'], crac.supplyComponents.map { |component| component.iddObjectType.valueName }.grep(/Coil/))

    terminals.each do |terminal|
      coil = terminal.reheatCoil.to_CoilHeatingWater
      assert(coil.is_initialized, terminal.nameString)
      assert_new_hot_water_coil(coil.get, 50.0)
      assert(terminal.isMaximumPrimaryAirFlowRateAutosized && terminal.isMaximumSecondaryAirFlowRateAutosized && terminal.isMinimumPrimaryAirFlowFractionAutosized, terminal.nameString)
      assert(terminal.isFanOnFlowFractionAutosized && terminal.isMaximumHotWaterorSteamFlowRateAutosized, terminal.nameString)
      assert(terminal.fan.to_FanConstantVolume.get.isMaximumFlowRateAutosized, terminal.nameString)
    end
    # nothing of the electric coils is left
    assert_empty(model.getCoilHeatingElectrics)
    assert_equal((1..9).map { |i| "reheat coil #{i}" }, terminals.map { |terminal| terminal.reheatCoil.nameString }.sort)
    assert_air_loop_autosized(air_loop)
  end

  # A building with a boiler and two speed DX coils: chilled water takes their place
  def test_two_speed_dx_coils_become_chilled_water_coils
    model = load_model(model_input_path('PVAV_gas_heat_electric_reheat.osm'))
    dx_coils = model.getCoilCoolingDXTwoSpeeds
    assert_equal(2, dx_coils.size)
    sizes = dx_coils.map { |coil| ['Coil:Cooling:DX:TwoSpeed', coil.nameString, 'Design Size High Speed Gross Rated Total Cooling Capacity', 50_000.0, 'W'] }
    result, = apply_with_stubbed_runs(__method__, model, sizes: sizes, args: { 'chw_setpoint_F' => 41.0 })
    assert_equal('Success', result.value.valueName)
    assert_empty(model.getCoilCoolingDXTwoSpeeds)
    # 100 kW of cooling in all
    assert_ground_source_plant(model, heating: [40_000.0], cooling: [40_000.0] * 3, borefield: borefield_summary(__method__), chilled_water_c: 5.0)
    chilled_water_loop = plant_loop(model, 'Chilled Water Loop')
    assert_equal('Cooling', chilled_water_loop.sizingPlant.loopType)
    assert_in_delta(5.0, chilled_water_loop.sizingPlant.designLoopExitTemperature, 0.01)
    assert_setpoint(chilled_water_loop, 5.0)
    assert_equal(['OS_HeatExchanger_FluidToFluid', 'OS_Pump_ConstantSpeed'], types_of(chilled_water_loop, :supply))
    assert_equal(['OS_Coil_Cooling_Water'] * 2, types_of(chilled_water_loop, :demand))
    model.getAirLoopHVACs.each do |air_loop|
      coil = only(air_loop.supplyComponents(OpenStudio::Model::CoilCoolingWater.iddObjectType)).to_CoilCoolingWater.get
      assert_new_chilled_water_coil(coil, 5.0)
      # right after the outdoor air system
      assert_equal(air_loop.mixedAirNode.get, coil.airInletModelObject.get)
      assert_air_loop_autosized(air_loop)
    end
  end

  # A building with a boiler and unitary systems with single speed DX coils
  def test_unitary_systems_cool_with_chilled_water
    model = load_model(model_input_path('Small_Office_psz_gas_3a.osm'))
    hot_water_loop = OpenStudio::Model::PlantLoop.new(model)
    hot_water_loop.setName('Hot Water Loop')
    hot_water_loop.addSupplyBranchForComponent(OpenStudio::Model::BoilerHotWater.new(model))
    hot_water_coil(model, hot_water_loop)
    units = model.getAirLoopHVACUnitarySystems.sort_by(&:nameString)
    assert_equal(9, units.size)
    # the unit of a data center keeps its DX coil; the others have 80 kW in all, which is two heat pumps
    units.first.airLoopHVAC.get.setName('Data Center CRAC')
    units.each { |unit| unit.coolingCoil.get.to_CoilCoolingDXSingleSpeed.get.setRatedTotalCoolingCapacity(10_000.0) }
    electric_heat = units.map { |unit| unit.supplementalHeatingCoil.get.nameString }

    result, = apply_with_stubbed_runs(__method__, model)
    assert_equal('Success', result.value.valueName)
    assert_ground_source_plant(model, heating: [40_000.0], cooling: [40_000.0] * 2, borefield: borefield_summary(__method__))
    assert_equal('OS_Coil_Cooling_DX_SingleSpeed', units.first.coolingCoil.get.iddObjectType.valueName)
    assert_equal(1, model.getCoilCoolingDXSingleSpeeds.size)
    units.drop(1).each do |unit|
      assert_new_chilled_water_coil(unit.coolingCoil.get.to_CoilCoolingWater.get, 6.667)
      assert_equal('OS_Coil_Heating_Gas', unit.heatingCoil.get.iddObjectType.valueName)
      assert(unit.supplementalHeatingCoil.empty?, unit.nameString)
    end
    assert_equal([electric_heat.first], model.getCoilHeatingElectrics.map(&:nameString))
    model.getAirLoopHVACs.each { |air_loop| assert_air_loop_autosized(air_loop) }

    # TODO: a capacity that the sizing run reports counts twice, as the capacity taken over from it and as the design size
    model = load_model(model_input_path('Small_Office_psz_gas_3a.osm'))
    OpenStudio::Model::PlantLoop.new(model).addSupplyBranchForComponent(OpenStudio::Model::BoilerHotWater.new(model))
    sizes = model.getCoilCoolingDXSingleSpeeds.map { |coil| ['Coil:Cooling:DX:SingleSpeed', coil.nameString, 'Design Size Gross Rated Total Cooling Capacity', 10_000.0, 'W'] }
    apply_with_stubbed_runs(__method__, model, sizes: sizes)
    assert_equal((2 * 9 * 10_000.0 / 40_000.0).ceil, model.getHeatPumpPlantLoopEIRCoolings.size)
  end

  # The supplemental heat of a unit that changes to chilled water goes without a replacement, so no heat pump is for it
  def test_supplemental_heat_that_goes_is_not_in_the_heating_capacity
    model = load_model(model_input_path('Small_Office_psz_gas_3a.osm'))
    chilled_water_loop = OpenStudio::Model::PlantLoop.new(model)
    chilled_water_loop.setName('Chilled Water Loop')
    chilled_water_loop.addSupplyBranchForComponent(OpenStudio::Model::ChillerElectricEIR.new(model))
    units = model.getAirLoopHVACUnitarySystems.sort_by(&:nameString)
    units.first.airLoopHVAC.get.setName('Data Center CRAC')
    units.each { |unit| unit.supplementalHeatingCoil.get.to_CoilHeatingElectric.get.setNominalCapacity(10_000.0) }
    result, = apply_with_stubbed_runs(__method__, model)
    assert_equal('Success', result.value.valueName)
    # the coil of the data center, which stays
    assert_equal([10_000.0], model.getHeatPumpPlantLoopEIRHeatings.map { |heat_pump| heat_pump.referenceCapacity.get })
  end

  # A water cooled chiller goes with its condenser loop and cooling tower, and fan coils are sized again
  def test_water_cooled_chiller_and_fan_coils
    model = load_model(model_input_path('380_doas_with_fan_coil_chiller_with_boiler.osm'))
    assert_equal('WaterCooled', only(model.getChillerElectricEIRs).condenserType)
    condenser_loop = only(model.getChillerElectricEIRs).condenserWaterLoop.get.nameString
    towers = model.getCoolingTowerSingleSpeeds.size + model.getCoolingTowerTwoSpeeds.size + model.getCoolingTowerVariableSpeeds.size
    assert_equal(1, towers)
    fan_coils = model.getZoneHVACFourPipeFanCoils
    refute_empty(fan_coils)
    fan_coils.each { |fan_coil| fan_coil.setMaximumHotWaterFlowRate(0.001) }

    result, = apply_with_stubbed_runs(__method__, model)
    assert_equal('Success', result.value.valueName)
    assert_ground_source_plant(model, heating: [40_000.0], cooling: [40_000.0], borefield: borefield_summary(__method__))
    assert(model.getPlantLoopByName(condenser_loop).empty?) unless condenser_loop == 'Condenser Loop'
    assert_empty(model.getCoolingTowerSingleSpeeds.to_a + model.getCoolingTowerTwoSpeeds.to_a + model.getCoolingTowerVariableSpeeds.to_a)
    fan_coils.each { |fan_coil| assert(fan_coil.isMaximumHotWaterFlowRateAutosized, fan_coil.nameString) }
    model.getCoilHeatingWaters.each { |coil| assert_in_delta(52.0, coil.ratedOutletWaterTemperature, 0.01) }
    # the constant speed pump of the chiller, not the one that serves the coils
    pump = only(plant_loop(model, 'Chilled Water Loop').supplyComponents(OpenStudio::Model::PumpConstantSpeed.iddObjectType)).to_PumpConstantSpeed.get
    assert(pump.isRatedFlowRateAutosized && pump.isRatedPowerConsumptionAutosized)
  end

  # Terminals and unit heaters keep no hot water flow of the hotter loop, but on the loop of the boiler only
  def test_other_hot_water_equipment_is_sized_again
    model = small_vav_model
    hot_water_loop = plant_loop(model, 'Hot Water Loop')
    other_loop = OpenStudio::Model::PlantLoop.new(model)
    always_on = model.alwaysOnDiscreteSchedule
    make = lambda do |loop|
      coils = Array.new(6) { hot_water_coil(model, loop) }
      cooling_coil = OpenStudio::Model::CoilCoolingWater.new(model)
      heater = OpenStudio::Model::ZoneHVACUnitHeater.new(model, always_on, OpenStudio::Model::FanConstantVolume.new(model), coils[0])
      induction = OpenStudio::Model::AirTerminalSingleDuctConstantVolumeFourPipeInduction.new(model, coils[1])
      induction.setCoolingCoil(cooling_coil)
      reheat = [OpenStudio::Model::AirTerminalSingleDuctConstantVolumeReheat.new(model, always_on, coils[2]),
                OpenStudio::Model::AirTerminalSingleDuctParallelPIUReheat.new(model, always_on, OpenStudio::Model::FanConstantVolume.new(model), coils[3]),
                OpenStudio::Model::AirTerminalSingleDuctSeriesPIUReheat.new(model, OpenStudio::Model::FanConstantVolume.new(model), coils[4]),
                OpenStudio::Model::AirTerminalSingleDuctVAVHeatAndCoolReheat.new(model, coils[5])]
      [heater, induction].each { |unit| unit.setMaximumHotWaterFlowRate(0.001) }
      reheat.each { |terminal| terminal.setMaximumHotWaterorSteamFlowRate(0.001) }
      [heater, induction].map { |unit| -> { unit.isMaximumHotWaterFlowRateAutosized } } + reheat.map { |terminal| -> { terminal.isMaximumHotWaterorSteamFlowRateAutosized } }
    end
    on_loop = make.call(hot_water_loop)
    on_other_loop = make.call(other_loop)
    result, = apply_with_stubbed_runs(__method__, model)
    assert_equal('Success', result.value.valueName)
    assert_equal([true] * 6, on_loop.map(&:call))
    assert_equal([false] * 6, on_other_loop.map(&:call))
  end

  def test_several_boilers_and_chillers
    model = small_vav_model
    boilers = [only(model.getBoilerHotWaters)]
    boilers << boilers.first.clone(model).to_BoilerHotWater.get
    chillers = [only(model.getChillerElectricEIRs)]
    chillers << chillers.first.clone(model).to_ChillerElectricEIR.get
    boilers.first.plantLoop.get.addSupplyBranchForComponent(boilers.last)
    chillers.first.plantLoop.get.addSupplyBranchForComponent(chillers.last)
    sizes = [boiler_size(boilers.first, 50_000.0), boiler_size(boilers.last, 30_000.0), chiller_size(chillers.first, 50_000.0), chiller_size(chillers.last, 25_000.0)]
    result, = apply_with_stubbed_runs(__method__, model, sizes: sizes)
    assert_equal('Success', result.value.valueName)
    # each boiler and chiller has heat pumps of its own, behind one heat exchanger on each loop
    assert_equal([30_000.0, 40_000.0, 40_000.0], model.getHeatPumpPlantLoopEIRHeatings.map { |heat_pump| heat_pump.referenceCapacity.get }.sort)
    assert_equal([25_000.0, 40_000.0, 40_000.0], model.getHeatPumpPlantLoopEIRCoolings.map { |heat_pump| heat_pump.referenceCapacity.get }.sort)
    assert_equal(['OS_HeatExchanger_FluidToFluid', 'OS_Pump_VariableSpeed'], types_of(plant_loop(model, 'Hot Water Loop'), :supply))
    assert_equal(1, types_of(plant_loop(model, 'Chilled Water Loop'), :supply).count('OS_HeatExchanger_FluidToFluid'))

    # TODO: with boilers or chillers on two loops the only heat exchanger ends on the last loop, and the first has no heat or cold
    model = small_vav_model
    { 'Second Hot Water Loop' => OpenStudio::Model::BoilerHotWater, 'Second Chilled Water Loop' => OpenStudio::Model::ChillerElectricEIR }.each do |name, type|
      loop = OpenStudio::Model::PlantLoop.new(model)
      loop.setName(name)
      equipment = type.new(model)
      equipment.setName("Z #{name}")
      loop.addSupplyBranchForComponent(equipment)
      loop.addDemandBranchForComponent(name.include?('Hot') ? OpenStudio::Model::CoilHeatingWater.new(model) : OpenStudio::Model::CoilCoolingWater.new(model))
    end
    result, = apply_with_stubbed_runs(__method__, model)
    assert_equal('Success', result.value.valueName)
    assert_empty(model.getBoilerHotWaters.to_a + model.getChillerElectricEIRs.to_a)
    assert_equal([2, 2], [model.getHeatPumpPlantLoopEIRHeatings.size, model.getHeatPumpPlantLoopEIRCoolings.size])
    ['Second Hot Water Loop', 'Second Chilled Water Loop'].each { |name| assert_equal(['OS_HeatExchanger_FluidToFluid'], types_of(plant_loop(model, name), :supply)) }
  end

  def test_loops_with_other_names_and_other_equipment
    # TODO: the chilled water loop is found by its name, so a model that calls it something else gets a second one, which nothing cools and which serves nothing
    model = small_vav_model
    plant_loop(model, 'Chilled Water Loop').setName('CHW')
    result, = apply_with_stubbed_runs(__method__, model)
    assert_equal('Success', result.value.valueName)
    assert_includes(types_of(plant_loop(model, 'CHW'), :supply), 'OS_HeatExchanger_FluidToFluid')
    assert_equal([['OS_Pump_ConstantSpeed'], []], [types_of(plant_loop(model, 'Chilled Water Loop'), :supply), types_of(plant_loop(model, 'Chilled Water Loop'), :demand)])

    # a hot water loop without a boiler is not the one for the heat pumps
    model = small_vav_model
    only(model.getBoilerHotWaters).remove
    plant_loop(model, 'Hot Water Loop').addSupplyBranchForComponent(OpenStudio::Model::PlantComponentTemperatureSource.new(model))
    result, = apply_with_stubbed_runs(__method__, model)
    assert_equal('Success', result.value.valueName)
    assert_includes(types_of(plant_loop(model, 'Hot Water Loop'), :supply), 'OS_PlantComponent_TemperatureSource')
    assert_equal(['OS_HeatExchanger_FluidToFluid', 'OS_Pump_VariableSpeed'], types_of(plant_loop(model, 'Hot Water Loop 1'), :supply))

    # a chilled water loop without a chiller is the one for the coils that take the place of DX coils
    model = load_model(model_input_path('PVAV_gas_heat_electric_reheat.osm'))
    loop = OpenStudio::Model::PlantLoop.new(model)
    loop.setName('Chilled Water Loop')
    result, = apply_with_stubbed_runs(__method__, model)
    assert_equal('Success', result.value.valueName)
    assert_equal([['OS_HeatExchanger_FluidToFluid'], ['OS_Coil_Cooling_Water'] * 2], [types_of(loop, :supply), types_of(loop, :demand)])

    # TODO: a waterside economizer loses the condenser water loop of the chiller, and stays on the chilled water loop
    model = load_model(model_input_path('380_doas_with_fan_coil_chiller_with_boiler.osm'))
    condenser_loop = only(model.getChillerElectricEIRs).condenserWaterLoop.get
    economizer = OpenStudio::Model::HeatExchangerFluidToFluid.new(model)
    plant_loop(model, 'Chilled Water Loop').addSupplyBranchForComponent(economizer)
    condenser_loop.addDemandBranchForComponent(economizer)
    result, = apply_with_stubbed_runs(__method__, model)
    assert_equal('Success', result.value.valueName)
    assert_empty(model.getCoolingTowerSingleSpeeds.to_a + model.getCoolingTowerTwoSpeeds.to_a + model.getCoolingTowerVariableSpeeds.to_a)
    assert(economizer.plantLoop.is_initialized && economizer.secondaryPlantLoop.empty?)
  end

  # The scheme of a loop keeps what stays on the loop. The heat exchanger is not in it and does without, as nothing controls it
  def test_loops_with_an_operation_scheme
    model = small_vav_model
    boiler = only(model.getBoilerHotWaters)
    chiller = only(model.getChillerElectricEIRs)
    hot_water_loop = plant_loop(model, 'Hot Water Loop')
    chilled_water_loop = plant_loop(model, 'Chilled Water Loop')
    heating = OpenStudio::Model::PlantComponentTemperatureSource.new(model)
    cooling = OpenStudio::Model::PlantComponentTemperatureSource.new(model)
    hot_water_loop.addSupplyBranchForComponent(heating)
    chilled_water_loop.addSupplyBranchForComponent(cooling)
    heating_scheme = OpenStudio::Model::PlantEquipmentOperationHeatingLoad.new(model)
    [boiler, heating].each { |equipment| heating_scheme.addEquipment(equipment) }
    hot_water_loop.setPlantEquipmentOperationHeatingLoad(heating_scheme)
    cooling_scheme = OpenStudio::Model::PlantEquipmentOperationCoolingLoad.new(model)
    [chiller, cooling].each { |equipment| cooling_scheme.addEquipment(equipment) }
    chilled_water_loop.setPlantEquipmentOperationCoolingLoad(cooling_scheme)
    result, = apply_with_stubbed_runs(__method__, model)
    assert_equal('Success', result.value.valueName, result.stepErrors.join)
    { hot_water_loop => [hot_water_loop.plantEquipmentOperationHeatingLoad, heating],
      chilled_water_loop => [chilled_water_loop.plantEquipmentOperationCoolingLoad, cooling] }.each do |loop, (scheme, stays)|
      assert_equal([stays.handle], scheme.get.equipment(scheme.get.maximumUpperLimit).map(&:handle), loop.nameString)
      exchanger = only(loop.supplyComponents('OS:HeatExchanger:FluidToFluid'.to_IddObjectType))
      assert_equal('UncontrolledOn', exchanger.to_HeatExchangerFluidToFluid.get.controlType)
    end
  end

  # There is no other setpoint to give the hot water loop, so this is an error, and one before the first run
  def test_keep_setpoint_with_a_boiler
    model = small_vav_model
    loops = model.getPlantLoops.size
    result, = apply_with_stubbed_runs(__method__, model, args: { 'keep_setpoint' => true })
    assert_equal('Fail', result.value.valueName)
    assert_includes(result.stepErrors.join, 'keep_setpoint cannot be used with a boiler')
    assert_empty(StubbedRuns.runs)
    assert_equal([1, 1, loops], [model.getBoilerHotWaters.size, model.getChillerElectricEIRs.size, model.getPlantLoops.size])
  end

  # An error that says what is wrong, where the measure has no way to go on
  def test_models_the_measure_cannot_change
    unscheduled = small_vav_model
    unscheduled.getSetpointManagerScheduleds.each { |manager| manager.remove if manager.setpointNode.get == plant_loop(unscheduled, 'Hot Water Loop').supplyOutletNode }
    OpenStudio::Model::SetpointManagerOutdoorAirReset.new(unscheduled).addToNode(plant_loop(unscheduled, 'Hot Water Loop').supplyOutletNode)
    loose_boiler = small_vav_model
    OpenStudio::Model::BoilerHotWater.new(loose_boiler).setName('Loose Boiler')
    loose_coil = small_vav_model
    only(loose_coil.getChillerElectricEIRs).remove
    dx_cooling_coil(loose_coil, :two).setName('Loose Coil')
    unsized = load_model(model_input_path('VAV_with_PFP.osm'))
    OpenStudio::Model::CoilHeatingElectric.new(unsized).setName('Unsized Coil')
    { unscheduled => 'not a scheduled setpoint manager', loose_boiler => 'Loose Boiler not on a plant loop', loose_coil => "'Loose Coil' is not on an air loop",
      unsized => 'without a capacity after the sizing run: Unsized Coil' }.each do |model, message|
      loops = model.getPlantLoops.size
      result, = apply_with_stubbed_runs(__method__, model)
      assert_equal('Fail', result.value.valueName, message)
      assert_includes(result.stepErrors.join, message)
      assert_equal(loops, model.getPlantLoops.size)
    end
  end
end
