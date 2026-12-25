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
require 'comstock-typical'
require_relative '../../upgrade_hvac_console_gshp/measure' # first: the last one loaded sets the helpers they share
require_relative '../measure'
require_relative '../../../../test/helpers/minitest_helper'

class PackagedGTHPTest < Minitest::Test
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
      # { sizes: ->(model, run) { [[type, name, description, value, units]] }, loads: [W], fail: name of the run that fails }, or nil.
      # The type 'Zone Sensible Heating' is a table of the report on sizes.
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
        loads_of_zones, sizes = sizes.partition { |type, *| type == 'Zone Sensible Heating' }
        loads_of_zones.each do |table, zone, column, value, units|
          db.execute("INSERT INTO TabularDataWithStrings (Value, ReportName, ReportForString, TableName, RowName, ColumnName, Units) VALUES (?, 'HVACSizingSummary', 'Entire Facility', ?, ?, ?, ?)", [value.to_s, table, zone.upcase, column, units])
        end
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
      StubbedRuns.write(path, StubbedRuns.results[:sizes].call(model, run), run == 'AnnualGHELoadsRun' ? StubbedRuns.results[:loads] : [])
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

  # Applies the measure to a model with the EnergyPlus runs and GHEDesigner stubbed
  #
  # @param sizes [Proc] gives the design sizes of a run, from the model and the name of the run
  # @return [Array] the result, and the GHEDesigner stub
  def apply_with_stubbed_runs(test_name, model, args: {}, sizes: method(:unit_sizes), loads: [10_000.0, -20_000.0] * 4380, boreholes: 40, ghedesigner_succeeds: true, fail: nil, measure: AddPackagedGSHP.new)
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

  # Catalog of the heat pump at its rating point: outputs and power (W), air and water flow (m3/s)
  CATALOG = { file: 'Trane_10_ton_GWSC120E', total_w: 36_458.04, sensible_w: 29_570.87, cooling_power_w: 6160.0, heating_w: 26_991.85, heating_power_w: 6440.0, air_flow: 4000 / 2118.88, water_flow: 30 / 15_850.323 }.freeze

  # Flow of the condenser loop and the ground pump, of the fans and of the units in heating, that the stubbed sizing run
  # finds (m3/s), and the capacity it gives the supplemental coils (W)
  PLANT_FLOW = 0.005
  FAN_FLOW = 0.3
  HEATING_FLOW = 0.2
  SUPPLEMENTAL_W = 5000.0

  # the least air flow of the units, from the turndown of the catalog unit
  TURNDOWN = 0.66

  # What a sizing run reports. The maximum supply air temperature is the one EnergyPlus gives, which is not to stay.
  def unit_sizes(model, run)
    return [] unless run == 'coil_curving_scaling_SR'

    units = model.getAirLoopHVACUnitarySystems.select { |unit| unit.nameString.end_with?('Unitary HP') }
    units.flat_map do |unit|
      [['AirLoopHVAC:UnitarySystem', unit.nameString, 'Design Size Maximum Supply Air Temperature', 16.7, 'C'],
       ['AirLoopHVAC:UnitarySystem', unit.nameString, 'Design Size Cooling Supply Air Flow Rate', FAN_FLOW, 'm3/s'],
       ['AirLoopHVAC:UnitarySystem', unit.nameString, 'Design Size Heating Supply Air Flow Rate', HEATING_FLOW, 'm3/s'],
       ['AirLoopHVAC', unit.airLoopHVAC.get.nameString, 'Design Supply Air Flow Rate', FAN_FLOW, 'm3/s'],
       ['Fan:VariableVolume', unit.supplyFan.get.nameString, 'Design Size Maximum Flow Rate', FAN_FLOW, 'm3/s'],
       ['Coil:Heating:Electric', unit.supplementalHeatingCoil.get.nameString, 'Design Size Nominal Capacity', SUPPLEMENTAL_W, 'W']]
    end + model.getAirTerminalSingleDuctVAVHeatAndCoolNoReheats.map { |terminal| ['AirTerminal:SingleDuct:VAV:HeatAndCool:NoReheat', terminal.nameString, 'Design Size Maximum Air Flow Rate', FAN_FLOW, 'm3/s'] } +
      [['PlantLoop', 'Condenser Loop', 'Maximum Loop Flow Rate', PLANT_FLOW, 'm3/s'], ['Pump:VariableSpeed', 'Ground loop circulation pump', 'Design Flow Rate', PLANT_FLOW, 'm3/s']]
  end

  # The measures for demand controlled ventilation and economizers are tests of their own
  UNITS_ONLY = { 'dcv' => false, 'econ' => false }.freeze

  def zone_names(model)
    model.getThermalZones.map(&:nameString).sort
  end

  def only(objects)
    assert_equal(1, objects.size, objects.map(&:nameString).join(', '))
    objects.first
  end

  def only_message(messages)
    assert_equal(1, messages.size, messages.join(' | '))
    messages.first
  end

  def plant_loop(model, name)
    loop = model.getPlantLoopByName(name)
    assert(loop.is_initialized, "no plant loop '#{name}'")
    loop.get
  end

  # the types of the components, without nodes, splitters and mixers
  def equipment_types(components)
    components.map { |component| component.iddObjectType.valueName }.grep_v(/Node|Connector/)
  end

  def types_of(loop, side)
    equipment_types(side == :supply ? loop.supplyComponents : loop.demandComponents).sort
  end

  def assert_setpoints(loop, low_c, high_c)
    manager = only(loop.supplyOutletNode.setpointManagers).to_SetpointManagerScheduledDualSetpoint.get
    assert_equal("#{loop.nameString} Setpoint Manager", manager.nameString)
    assert_equal('Temperature', manager.controlVariable)
    { 'Low' => [manager.lowSetpointSchedule.get, low_c], 'High' => [manager.highSetpointSchedule.get, high_c] }.each do |end_of_range, (schedule, value)|
      assert_equal("#{loop.nameString} #{end_of_range} Temp Schedule", schedule.nameString)
      assert_in_delta(value, schedule.to_ScheduleConstant.get.value, 0.001, schedule.nameString)
    end
  end

  def assert_pump(loop, name, control_type)
    pump = only(loop.supplyComponents(OpenStudio::Model::PumpVariableSpeed.iddObjectType)).to_PumpVariableSpeed.get
    assert_equal([name, control_type], [pump.nameString, pump.pumpControlType])
    assert_equal(loop.supplyInletNode, pump.inletModelObject.get)
    assert_in_delta(44_834.7, pump.ratedPumpHead, 0.1)
    # 90.1 'VSD DP Reset': 18.5% power at 50% flow
    assert_equal([0.0, 0.0205, 0.4101, 0.5753], [pump.coefficient1ofthePartLoadPerformanceCurve, pump.coefficient2ofthePartLoadPerformanceCurve,
                                                 pump.coefficient3ofthePartLoadPerformanceCurve, pump.coefficient4ofthePartLoadPerformanceCurve])
    pump
  end

  # Checks the loops between the heat pumps and the ground.
  #
  # @param units [Integer] number of heat pump units on the condenser loop
  # @param borefield [Hash, nil] the 'ghe_system' part of the summary of GHEDesigner; nil for a plant that kept the temperature source
  # @param plant_flow [Float, nil] design flow of the ground pump; nil for whatever the sizing run found
  def assert_ground_source_plant(model, units:, borefield:, plant_flow: PLANT_FLOW)
    condenser_loop = plant_loop(model, 'Condenser Loop')
    ground_loop = plant_loop(model, 'Ground Loop')
    [condenser_loop, ground_loop].each do |loop|
      assert_equal([10.0, 100.0], [loop.minimumLoopTemperature, loop.maximumLoopTemperature], loop.nameString)
      assert_equal(['PropyleneGlycol', 20, 'SequentialLoad'], [loop.fluidType, loop.glycolConcentration, loop.loadDistributionScheme], loop.nameString)
      assert_equal('Condenser', loop.sizingPlant.loopType, loop.nameString)
    end
    assert_equal(['OS_HeatExchanger_FluidToFluid', 'OS_Pump_VariableSpeed'], types_of(condenser_loop, :supply))
    assert_equal((['OS_Coil_Cooling_WaterToAirHeatPump_EquationFit'] * units) + (['OS_Coil_Heating_WaterToAirHeatPump_EquationFit'] * units), types_of(condenser_loop, :demand))
    assert_in_delta(18.3, condenser_loop.sizingPlant.designLoopExitTemperature, 0.001)
    assert_in_delta(4.9, condenser_loop.sizingPlant.loopDesignTemperatureDifference, 0.001)
    assert_setpoints(condenser_loop, 4.44, 29.44)
    assert_pump(condenser_loop, 'Condenser loop circulation pump', 'Continuous')

    heat_exchanger = only(model.getHeatExchangerFluidToFluids.reject { |object| object.nameString.include?('Booster') })
    assert_equal('HX for heat pump', heat_exchanger.nameString)
    assert_equal([condenser_loop, ground_loop], [heat_exchanger.plantLoop.get, heat_exchanger.secondaryPlantLoop.get])
    assert_equal(['Ideal', 'UncontrolledOn', 'LoopToLoop'], [heat_exchanger.heatExchangeModelType, heat_exchanger.controlType, heat_exchanger.heatTransferMeteringEndUseType])
    assert_in_delta(-40.0, heat_exchanger.operationMinimumTemperatureLimit.get, 0.001)

    source = borefield.nil? ? 'OS_PlantComponent_TemperatureSource' : 'OS_GroundHeatExchanger_Vertical'
    assert_equal([source, 'OS_Pump_VariableSpeed'].sort, types_of(ground_loop, :supply))
    assert_equal(['OS_HeatExchanger_FluidToFluid'], types_of(ground_loop, :demand))
    assert_in_delta(18.33, ground_loop.sizingPlant.designLoopExitTemperature, 0.001)
    assert_setpoints(ground_loop, 12.78, 24.0)
    pump = assert_pump(ground_loop, 'Ground loop circulation pump', 'Continuous')
    # the ground flow never stops
    plant_flow ||= pump.ratedFlowRate.get
    assert_operator(plant_flow, :>, 0)
    assert_in_delta(plant_flow, pump.ratedFlowRate.get, 1e-9)
    assert_in_delta(0.3 * plant_flow, pump.minimumFlowRate, 1e-9)

    if borefield.nil?
      source = only(ground_loop.supplyComponents(OpenStudio::Model::PlantComponentTemperatureSource.iddObjectType)).to_PlantComponentTemperatureSource.get
      assert_equal('Constant', source.temperatureSpecificationType)
      assert_in_delta(12.78, source.sourceTemperature.get, 0.001)
    else
      assert_empty(ground_loop.supplyComponents(OpenStudio::Model::PlantComponentTemperatureSource.iddObjectType))
      assert_borefield(only(model.getGroundHeatExchangerVerticals), borefield)
    end
    # the ground loads are asked for every hour
    output = model.getOutputVariables.select { |variable| variable.variableName == 'Plant Temperature Source Component Heat Transfer Rate' }
    assert_equal(['Hourly'], output.map(&:reportingFrequency))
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
  end

  # the summary GHEDesigner, or what stands in for it, wrote for a test
  def borefield_summary(test_name)
    JSON.parse(File.read("#{@stubbed_run_dir || run_dir(test_name)}/GHEDesigner/SimulationSummary.json"))['ghe_system']
  end

  # the rows of a catalog table: the state of the air and the water, and the output
  def catalog_rows(name)
    @catalog_rows ||= {}
    @catalog_rows[name] ||= File.readlines(File.join(__dir__, '../resources', "#{CATALOG[:file]}_#{name}.csv")).drop(1).map { |line| line.split(',').map(&:to_f) }
  end

  # Checks that a coil's table has the catalog value at a sample of the catalog points, over the value at the rating point.
  # EnergyPlus looks the tables up at temperatures (K) over 283.15 and at flows over the rated flow.
  def assert_catalog_table(curve, name, rated_w, unit_type)
    table = curve.to_TableLookup.get
    axes = table.independentVariables.to_a
    axes.each { |axis| assert_equal(['Cubic', 'Constant', 'Dimensionless'], [axis.interpolationMethod, axis.extrapolationMethod, axis.unitType], name) }
    values = axes.map { |axis| axis.values.to_a }
    outputs = table.outputValues.to_a
    rows = catalog_rows(name)
    assert_equal(rows.size, outputs.size, name)
    assert_equal(['DivisorOnly', unit_type], [table.normalizationMethod, table.outputUnitType], name)
    assert_in_delta(rated_w, table.normalizationDivisor, 0.01, name)
    # a prime step, so that every value of every axis comes up
    0.step(rows.size - 1, 97) do |i|
      *temperatures_k, air_flow, water_flow, output_w = rows[i]
      point = temperatures_k.map { |t| t / 283.15 } + [air_flow / CATALOG[:air_flow], water_flow / CATALOG[:water_flow]]
      position = point.zip(values).inject(0) do |sum, (x, axis)|
        index = axis.index { |value| (value - x).abs < 1e-9 }
        refute_nil(index, "#{name}: #{x} is not on the axis #{axis.minmax}")
        (sum * axis.size) + index
      end
      assert_in_delta(output_w, outputs[position], 1e-6, "#{name} row #{i}")
    end
  end

  def assert_new_baseboard(model, zone_name)
    baseboard = only(model.getThermalZoneByName(zone_name).get.equipment.to_a).to_ZoneHVACBaseboardConvectiveElectric.get
    assert_equal("#{zone_name} Electric Baseboard", baseboard.nameString)
    assert_equal([1.0, model.alwaysOnDiscreteSchedule], [baseboard.efficiency, baseboard.availabilitySchedule])
    assert(baseboard.isNominalCapacityAutosized)
  end

  # A model without all but a few zones, to keep a test short, and with sizes for the terminals of these, which the measure asks for
  def small_model(osm_name, zones:, terminal_flow: 0.5)
    model = load_model(model_input_path(osm_name))
    model.getThermalZones.sort_by(&:nameString).each { |zone| zone.remove unless zones.call(zone) }
    # air loops without zones
    model.getAirLoopHVACs.each { |loop| loop.remove if loop.thermalZones.empty? }
    model.getThermalZones.each do |zone|
      terminal = zone.airLoopHVACTerminal
      next if terminal.empty?

      terminal = [:to_AirTerminalSingleDuctConstantVolumeNoReheat, :to_AirTerminalSingleDuctVAVReheat].map { |type| terminal.get.public_send(type) }.find(&:is_initialized).get
      terminal.setMaximumAirFlowRate(terminal_flow)
    end
    model.getFanOnOffs.each { |fan| fan.setMaximumFlowRate(FAN_FLOW) }
    model
  end

  # Three zones, each with a packaged unit
  def small_psz_model
    names = ['Zone Office WholeBuilding - Sm Office A  - Story Ground', 'Zone Office WholeBuilding - Sm Office A end_a - Story Ground', 'Zone Office WholeBuilding - Sm Office A end_b - Story Ground']
    small_model('Small_Office_psz_gas_3a.osm', zones: ->(zone) { names.include?(zone.nameString) })
  end

  # Three zones on one variable volume system
  def small_pvav_model
    count = 0
    model = small_model('PVAV_gas_heat_electric_reheat.osm', zones: ->(zone) { zone.airLoopHVAC.get.nameString.start_with?('12 Zone') && zone.equipment.size == 1 && (count += 1) <= 3 })
    # the outdoor air of the system, which the measure reads
    only(model.getAirLoopHVACs).airLoopHVACOutdoorAirSystem.get.getControllerOutdoorAir.setMinimumOutdoorAirFlowRate(0.25)
    model
  end

  # Checks the unit of a zone and its air loop.
  #
  # @param air_loop [String] name of the air loop
  # @param new_loop [Boolean] whether the loop is one the measure made, in place of a variable volume system
  # @param availability [String] name of the availability schedule of the air loop
  # @param operation [String] name of the schedule of the hours in which the fan runs all the time
  # @param fan_availability [String] name of the availability schedule of the fan
  # @param supplemental_w [Float] capacity of the supplemental coil
  # @param no_load_flow [Float] air flow without a load
  # @param heating_flow [Float] air flow in heating
  # @return [OpenStudio::Model::AirLoopHVAC] the air loop
  def assert_packaged_unit(model, zone_name, air_loop:, new_loop:, availability: model.alwaysOnDiscreteSchedule.nameString, operation: model.alwaysOnDiscreteSchedule.nameString, fan_availability: availability,
                           supplemental_w: SUPPLEMENTAL_W, no_load_flow: nil, heating_flow: HEATING_FLOW)
    zone = model.getThermalZoneByName(zone_name).get
    loop = only(zone.airLoopHVACs)
    assert_equal(air_loop, loop.nameString)
    assert_equal([zone], loop.thermalZones.to_a)
    assert_equal(['OS_AirLoopHVAC_OutdoorAirSystem', 'OS_Coil_Heating_Electric', 'OS_AirLoopHVAC_UnitarySystem'], equipment_types(loop.supplyComponents), zone_name)
    assert_equal(availability, loop.availabilitySchedule.nameString)

    # the air is preheated to 10 C, and then heated or cooled for the zone
    preheat = only(loop.supplyComponents(OpenStudio::Model::CoilHeatingElectric.iddObjectType)).to_CoilHeatingElectric.get
    assert_match(/\AElectric Preheat Coil( \d+)?\z/, preheat.nameString)
    assert_in_delta(0.95, preheat.efficiency, 0.0001)
    preheat_manager = only(preheat.outletModelObject.get.to_Node.get.setpointManagers).to_SetpointManagerScheduled.get
    assert_match(/\AOA Preheat Coil Setpoint Manager( \d+)?\z/, preheat_manager.nameString)
    assert_equal('Temperature', preheat_manager.controlVariable)
    assert_match(/\APreheat Coil Temp Schedule( \d+)?\z/, preheat_manager.schedule.nameString)
    assert_in_delta(10.0, preheat_manager.schedule.to_ScheduleConstant.get.value, 0.001)
    supply_manager = only(loop.supplyOutletNode.setpointManagers).to_SetpointManagerSingleZoneReheat.get
    assert_match(/\AHP Supply Temp Setpoint Manager( \d+)?\z/, supply_manager.nameString)
    assert_equal([12.78, 50.0], [supply_manager.minimumSupplyAirTemperature, supply_manager.maximumSupplyAirTemperature])
    assert_equal(zone, supply_manager.controlZone.get)

    # a terminal of variable volume on a new loop; a packaged unit's own stays
    type = new_loop ? 'OS_AirTerminal_SingleDuct_VAV_HeatAndCool_NoReheat' : 'OS_AirTerminal_SingleDuct_ConstantVolume_NoReheat'
    assert_equal([type], equipment_types(zone.equipment) - ['OS_Fan_ZoneExhaust'])

    unit = only(loop.supplyComponents(OpenStudio::Model::AirLoopHVACUnitarySystem.iddObjectType)).to_AirLoopHVACUnitarySystem.get
    assert_unitary_heat_pump(unit, zone, operation)
    supplemental = unit.supplementalHeatingCoil.get.to_CoilHeatingElectric.get
    assert_match(/\ASupplemental Heating Coil( \d+)?\z/, supplemental.nameString)
    assert_in_delta(1.0, supplemental.efficiency, 0.0001)
    assert_in_delta(supplemental_w, supplemental.nominalCapacity.get, 0.01) unless supplemental_w.nil?
    assert_unit_flows(unit, no_load_flow, heating_flow) unless heating_flow.nil?
    fan = unit.supplyFan.get.to_FanVariableVolume.get
    assert_equal(["#{air_loop} Fan", fan_availability], [fan.nameString, fan.availabilitySchedule.nameString])
    # the curve of a fan with a variable speed drive in a single zone system
    assert_equal([0.027828, 0.026583, -0.087069, 1.030920, 0.0], (1..5).map { |i| fan.public_send("fanPowerCoefficient#{i}").get.round(6) })
    loop
  end

  def assert_unit_flows(unit, no_load_flow, heating_flow)
    assert_equal(['SupplyAirFlowRate'] * 3, [unit.supplyAirFlowRateMethodDuringCoolingOperation.to_s, unit.supplyAirFlowRateMethodDuringHeatingOperation.to_s,
                                             unit.supplyAirFlowRateMethodWhenNoCoolingorHeatingisRequired.to_s])
    assert_in_delta(FAN_FLOW, unit.supplyAirFlowRateDuringCoolingOperation.get, 1e-9)
    assert_in_delta(heating_flow, unit.supplyAirFlowRateDuringHeatingOperation.get, 1e-9)
    assert_in_delta(no_load_flow || (TURNDOWN * FAN_FLOW), unit.supplyAirFlowRateWhenNoCoolingorHeatingisRequired.get, 1e-6)
  end

  def assert_unitary_heat_pump(unit, zone, operation)
    air_loop = unit.airLoopHVAC.get.nameString
    assert_equal("#{air_loop} Unitary HP", unit.nameString)
    assert_equal(['Load', 'DrawThrough'], [unit.controlType, unit.fanPlacement.get])
    assert_equal(zone, unit.controllingZoneorThermostatLocation.get)
    assert_equal(operation, unit.supplyAirFanOperatingModeSchedule.get.nameString)
    assert_in_delta(50.0, unit.maximumSupplyAirTemperature.get, 0.001)
    assert_in_delta(21.0, unit.maximumOutdoorDryBulbTemperatureforSupplementalHeaterOperation, 0.001)
    cooling = unit.coolingCoil.get.to_CoilCoolingWaterToAirHeatPumpEquationFit.get
    heating = unit.heatingCoil.get.to_CoilHeatingWaterToAirHeatPumpEquationFit.get
    assert_equal(["#{air_loop} Heat Pump Cooling Coil", "#{air_loop} Heat Pump Heating Coil"], [cooling.nameString, heating.nameString])
    assert_equal(['Condenser Loop'] * 2, [cooling, heating].map { |coil| coil.plantLoop.get.nameString })
    # rated at 80.6 F dry bulb, 66.2 F wet bulb and 75 F water for cooling, and 68 F dry bulb and 32 F water for heating
    assert_in_delta(CATALOG[:total_w] / CATALOG[:cooling_power_w], cooling.ratedCoolingCoefficientofPerformance, 0.001)
    assert_in_delta(CATALOG[:heating_w] / CATALOG[:heating_power_w], heating.ratedHeatingCoefficientofPerformance, 0.001)
    assert_in_delta(27.0, cooling.ratedEnteringAirDryBulbTemperature, 0.001)
    assert_in_delta(19.0, cooling.ratedEnteringAirWetBulbTemperature, 0.001)
    assert_in_delta(23.889, cooling.ratedEnteringWaterTemperature, 0.001)
    assert_in_delta(20.0, heating.ratedEnteringAirDryBulbTemperature, 0.001)
    assert_in_delta(0.0, heating.ratedEnteringWaterTemperature, 0.001)
    assert_catalog_table(cooling.totalCoolingCapacityCurve, 'tot_clg_cap', CATALOG[:total_w], 'Capacity')
    assert_catalog_table(cooling.sensibleCoolingCapacityCurve, 'sen_clg_cap', CATALOG[:sensible_w], 'Capacity')
    assert_catalog_table(cooling.coolingPowerConsumptionCurve, 'clg_pow', CATALOG[:cooling_power_w], 'Power')
    assert_catalog_table(heating.heatingCapacityCurve, 'htg_cap', CATALOG[:heating_w], 'Capacity')
    assert_catalog_table(heating.heatingPowerConsumptionCurve, 'htg_pow', CATALOG[:heating_power_w], 'Power')
  end

  # Checks what a test with real EnergyPlus runs left
  #
  # @param units [Hash] name of the air loop by zone
  def assert_replaced_by_packaged_units(test_name, result, units, new_loop:)
    assert_equal('Success', result.value.valueName)
    model = load_model(model_output_path(test_name))
    units.each { |zone, air_loop| assert_packaged_unit(model, zone, air_loop: air_loop, new_loop: new_loop, supplemental_w: nil, heating_flow: nil) }
    assert_equal(units.size, model.getAirLoopHVACUnitarySystems.size)
    assert_ground_source_plant(model, units: units.size, borefield: borefield_summary(test_name), plant_flow: nil)
    model
  end

  def test_number_of_arguments_and_argument_names
    # Create an instance of the measure
    measure = AddPackagedGSHP.new

    # Make an empty model
    model = OpenStudio::Model::Model.new

    # Get arguments and test that they are what we are expecting
    arguments = measure.arguments(model)
    assert_equal(6, arguments.size)
  end

  def test_ptac_with_gas_coil_heat
    osm_name = 'PTAC_with_gas_coil_heat_3B.osm'
    epw_name = 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16.epw'
    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)
    measure = AddPackagedGSHP.new
    args_hash = {}
    argument_map = populate_argument_map(measure, osm_path, args_hash)
    # Apply the measure and check if before/after results are identical
    result = apply_measure_and_run(__method__, measure, argument_map, osm_path, epw_path, run_model: true)
    assert_equal('NA', result.value.valueName)
  end

  def test_pvav_gas_heat_electric_reheat_no_econ
    osm_name = 'PVAV_gas_heat_electric_reheat.osm'
    epw_name = 'NY_New_York_John_F_Ke_744860_16.epw'
    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)
    measure = AddPackagedGSHP.new
    args_hash = {}
    argument_map = populate_argument_map(measure, osm_path, args_hash)
    # Apply the measure and check if before/after results are identical
    apply_measure_and_run(__method__, measure, argument_map, osm_path, epw_path, run_model: true)
  end

  def test_vav
    osm_name = 'VAV_chiller_boiler_4A.osm'
    epw_name = 'NY_New_York_John_F_Ke_744860_16.epw'
    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)
    measure = AddPackagedGSHP.new
    args_hash = {}
    argument_map = populate_argument_map(measure, osm_path, args_hash)
    # Apply the measure and check if before/after results are identical
    result = apply_measure_and_run(__method__, measure, argument_map, osm_path, epw_path, run_model: true)
    assert_equal('NA', result.value.valueName)
  end

  def test_pszhp
    osm_name = 'PSZ-HP_gthp.osm'
    epw_name = 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16.epw'
    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)
    measure = AddPackagedGSHP.new
    args_hash = {}
    argument_map = populate_argument_map(measure, osm_path, args_hash)
    # Apply the measure and check if before/after results are identical
    result = apply_measure_and_run(__method__, measure, argument_map, osm_path, epw_path, run_model: true)
    assert_replaced_by_packaged_units(__method__, result, load_model(osm_path).getAirLoopHVACs.to_h { |loop| [loop.thermalZones.first.nameString, loop.nameString] }, new_loop: false)
  end

  def test_vav_pfp
    osm_name = 'VAV_with_PFP.osm'
    epw_name = 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16.epw'
    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)
    measure = AddPackagedGSHP.new
    args_hash = {}
    argument_map = populate_argument_map(measure, osm_path, args_hash)
    # Apply the measure and check if before/after results are identical
    result = apply_measure_and_run(__method__, measure, argument_map, osm_path, epw_path, run_model: true)
    assert_equal('NA', result.value.valueName)
  end

  def test_pvav_pfp
    osm_name = 'PVAV_with_PFP.osm'
    epw_name = 'NY_New_York_John_F_Ke_744860_16.epw'
    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)
    measure = AddPackagedGSHP.new
    args_hash = {}
    argument_map = populate_argument_map(measure, osm_path, args_hash)
    # Apply the measure and check if before/after results are identical
    apply_measure_and_run(__method__, measure, argument_map, osm_path, epw_path, run_model: true)
  end

  # the models the measure leaves alone

  # the sizing run wants surfaces in each zone
  def zone_with_floor(model, name)
    zone = OpenStudio::Model::ThermalZone.new(model)
    zone.setName(name)
    space = OpenStudio::Model::Space.new(model)
    space.setThermalZone(zone)
    OpenStudio::Model::Surface.new([[0, 0], [0, 5], [5, 5], [5, 0]].map { |x, y| OpenStudio::Point3d.new(x, y, 0) }, model).setSpace(space)
    zone
  end

  # A zone on an air loop with outdoor air, with the unit of a packaged system unless `unit` is false
  def single_zone_air_loop_model(name: 'Zone 1 PSZ-AC', unit: true, model: OpenStudio::Model::Model.new, zone_name: 'Zone 1')
    zone = OpenStudio::Model::ThermalZone.new(model)
    zone.setName(zone_name)
    air_loop = OpenStudio::Model::AirLoopHVAC.new(model)
    air_loop.setName(name)
    OpenStudio::Model::AirLoopHVACOutdoorAirSystem.new(model, OpenStudio::Model::ControllerOutdoorAir.new(model)).addToNode(air_loop.supplyInletNode)
    if unit
      system = OpenStudio::Model::AirLoopHVACUnitarySystem.new(model)
      fan = OpenStudio::Model::FanOnOff.new(model)
      fan.setMaximumFlowRate(FAN_FLOW)
      system.setSupplyFan(fan)
      system.setAvailabilitySchedule(model.alwaysOnDiscreteSchedule)
      system.setControllingZoneorThermostatLocation(zone)
      system.setSupplyAirFanOperatingModeSchedule(model.alwaysOnDiscreteSchedule)
      system.addToNode(air_loop.supplyOutletNode)
    end
    terminal = OpenStudio::Model::AirTerminalSingleDuctConstantVolumeNoReheat.new(model, model.alwaysOnDiscreteSchedule)
    terminal.setMaximumAirFlowRate(FAN_FLOW)
    air_loop.addBranchForZone(zone, terminal)
    [model, zone, air_loop]
  end

  # the parts of the systems of a model, by type
  def hvac(model)
    model.modelObjects.map { |object| object.iddObjectType.valueName }.grep(/AirLoop|AirTerminal|Zone|Coil|Fan|Node|Loop|Controller|GroundHeat|Equip|Setpoint|Sizing_/).grep_v(/ClimateZones/).tally
  end

  def test_models_the_measure_leaves_alone
    second_zone = lambda do |model, air_loop|
      air_loop.addBranchForZone(OpenStudio::Model::ThermalZone.new(model), OpenStudio::Model::AirTerminalSingleDuctConstantVolumeNoReheat.new(model, model.alwaysOnDiscreteSchedule))
    end
    chilled_water = lambda do |model, air_loop|
      air_loop.setName('Zone 1 PVAV')
      OpenStudio::Model::CoilCoolingWater.new(model).addToNode(air_loop.supplyOutletNode)
    end
    screens = [
      ['already contains a GroundHeatExchanger:Vertical', ->(model, _, _) { OpenStudio::Model::GroundHeatExchangerVertical.new(model) }],
      ['Model has no air loops', ->(_, _, air_loop) { air_loop.remove }],
      ['served by district energy', lambda { |model, _, air_loop|
        plant = OpenStudio::Model::PlantLoop.new(model)
        plant.addSupplyBranchForComponent(OpenStudio::Model::DistrictHeatingWater.new(model))
        coil = OpenStudio::Model::CoilHeatingWater.new(model)
        coil.addToNode(air_loop.supplyOutletNode)
        plant.addDemandBranchForComponent(coil)
      }],
      ['has a chilled water coil', ->(model, _, air_loop) { chilled_water.call(model, air_loop) }],
      ['has a chilled water coil', lambda { |model, _, air_loop|
        chilled_water.call(model, air_loop)
        second_zone.call(model, air_loop)
      }],
      ['Model has VAV system', ->(_, _, air_loop) { air_loop.setName('Zone 1 VAV') }],
      ['Model has VAV system', lambda { |model, _, air_loop|
        air_loop.setName('Zone 1 VAV')
        second_zone.call(model, air_loop)
      }],
      # residential systems have no outdoor air
      ['no applicable air loops', ->(_, _, air_loop) { air_loop.airLoopHVACOutdoorAirSystem.get.remove }],
      ['no applicable air loops', ->(model, _, air_loop) { OpenStudio::Model::EvaporativeCoolerDirectResearchSpecial.new(model, model.alwaysOnDiscreteSchedule).addToNode(air_loop.supplyOutletNode) }],
      # a new loop is sized for outdoor air only
      ['no applicable air loops', ->(_, _, air_loop) { air_loop.setName('Zone 1 DOAS') }],
      # another kind of system for more than one zone
      ['no applicable air loops', ->(model, _, air_loop) { second_zone.call(model, air_loop) }]
    ]
    screens.each_with_index do |(message, screen), i|
      model, zone, air_loop = single_zone_air_loop_model
      screen.call(model, zone, air_loop)
      before = hvac(model)
      result, = apply_with_stubbed_runs(__method__, model, args: UNITS_ONLY)
      assert_equal('NA', result.value.valueName, "#{i} #{message}")
      assert_includes(result.stepInfo.join, message)
      assert_empty(StubbedRuns.runs)
      assert_equal(before, hvac(model), "#{i} #{message}")
    end
  end

  # Buildings with packaged units in some zones and other systems in the rest stay as they are, whatever else was asked for
  def test_buildings_with_other_systems_too
    others = {
      'PTAC' => lambda { |model|
        zone = OpenStudio::Model::ThermalZone.new(model)
        OpenStudio::Model::ZoneHVACPackagedTerminalAirConditioner.new(model, model.alwaysOnDiscreteSchedule, OpenStudio::Model::FanOnOff.new(model), OpenStudio::Model::CoilHeatingElectric.new(model),
                                                                      OpenStudio::Model::CoilCoolingDXSingleSpeed.new(model)).addToThermalZone(zone)
      },
      'residential' => lambda { |model|
        _, _, air_loop = single_zone_air_loop_model(model: model, name: 'Zone 2 Split', zone_name: 'Zone 2')
        air_loop.airLoopHVACOutdoorAirSystem.get.remove
      },
      # TODO: a packaged system of a fan and coils that are not in a unitary system is one the measure reads and replaces, but it
      # does not note the zone, so that the whole building is left alone
      'no unitary system' => lambda { |model|
        _, _, air_loop = single_zone_air_loop_model(model: model, name: 'Zone 2 PSZ-AC', zone_name: 'Zone 2', unit: false)
        fan = OpenStudio::Model::FanConstantVolume.new(model)
        fan.setMaximumFlowRate(FAN_FLOW)
        fan.addToNode(air_loop.supplyOutletNode)
      }
    }
    others.each do |label, other|
      model, = single_zone_air_loop_model
      other.call(model)
      ['Hot Water Loop', 'Office Service Water Loop'].each { |name| OpenStudio::Model::PlantLoop.new(model).setName(name) }
      before = hvac(model)
      measure = AddPackagedGSHP.new
      others_asked = %w[walls roof windows lighting]
      others_asked.each { |name| measure.define_singleton_method("call_#{name}") { |_, _| raise "#{name} ran" } }
      result, = apply_with_stubbed_runs(__method__, model, args: UNITS_ONLY.merge(others_asked.to_h { |name| [name, true] }), measure: measure)
      assert_equal('NA', result.value.valueName, label)
      assert_includes(result.stepInfo.join, 'are served by HVAC this measure does not replace')
      assert_empty(StubbedRuns.runs)
      assert_equal(before, hvac(model), label)
      assert_equal(['Hot Water Loop', 'Office Service Water Loop'], model.getPlantLoops.map(&:nameString).sort, label)
    end
  end

  # the units that replace the systems of the zones

  def test_packaged_units_replace_packaged_units
    model = small_psz_model
    first, second, third = zone_names(model)
    loops = zone_names(model).to_h { |name| [name, model.getThermalZoneByName(name).get.airLoopHVAC.get] }
    units = loops.transform_values { |loop| only(loop.supplyComponents(OpenStudio::Model::AirLoopHVACUnitarySystem.iddObjectType)).to_AirLoopHVACUnitarySystem.get }
    constant, night = %w[Fan\ Availability Night\ Cycling].map do |name|
      schedule = OpenStudio::Model::ScheduleConstant.new(model)
      schedule.setName(name)
      schedule.setValue(1.0)
      schedule
    end
    hours = OpenStudio::Model::ScheduleRuleset.new(model)
    hours.setName('Office Hours')
    # one that runs in office hours, at night with the load, and one with a pressure of its own
    loops[second].setAvailabilitySchedule(hours)
    units[second].setSupplyAirFanOperatingModeSchedule(night)
    units[second].supplyFan.get.to_FanOnOff.get.setAvailabilitySchedule(constant)
    pressures = { first => 500.0, second => 600.0, third => 700.0 }
    pressures.each { |name, pressure| units[name].supplyFan.get.to_FanOnOff.get.setPressureRise(pressure) }
    # one with much outdoor air, for more than the turndown of the unit
    outdoor_air = OpenStudio::Model::DesignSpecificationOutdoorAir.new(model)
    outdoor_air.setOutdoorAirMethod('Sum')
    outdoor_air.setOutdoorAirFlowRate(0.25)
    model.getThermalZoneByName(third).get.spaces.each { |space| space.setDesignSpecificationOutdoorAir(outdoor_air) }
    ventilation = 0.25 * model.getThermalZoneByName(third).get.spaces.size
    sizing = loops.transform_values { |loop| [loop.sizingSystem.allOutdoorAirinCooling, loop.sizingSystem.centralHeatingDesignSupplyAirTemperature, loop.airLoopHVACOutdoorAirSystem.get.nameString, loop.availabilityManagers.size] }
    # the heating load of one zone is more than the heat pump's
    limits = nil
    sizes = lambda do |sized, run|
      next unit_sizes(sized, run) unless run == 'coil_curving_scaling_SR'

      limits = sized.getAirLoopHVACUnitarySystems.map { |unit| unit.maximumSupplyAirTemperature.get }
      unit_sizes(sized, run) + [['Zone Sensible Heating', first, 'User Design Load', 9000.0, 'W'], ['Zone Sensible Heating', second, 'User Design Load', 4000.0, 'W']]
    end

    result, = apply_with_stubbed_runs(__method__, model, args: UNITS_ONLY, sizes: sizes)
    assert_equal('Success', result.value.valueName)
    assert_empty(result.stepWarnings)
    assert_equal(%w[coil_curving_scaling_SR AnnualGHELoadsRun], StubbedRuns.runs)
    # the limit is there when the units are sized, too
    assert_equal([50.0] * 3, limits)
    names = loops.transform_values(&:nameString)
    assert_packaged_unit(model, first, air_loop: names[first], new_loop: false, supplemental_w: 9000.0)
    assert_packaged_unit(model, second, air_loop: names[second], new_loop: false, availability: 'Office Hours', operation: 'Night Cycling', fan_availability: 'Fan Availability')
    assert_packaged_unit(model, third, air_loop: names[third], new_loop: false, no_load_flow: ventilation)
    assert_equal([3, 3], [model.getAirLoopHVACs.size, model.getAirLoopHVACUnitarySystems.size])
    # the rest of the systems is as it was
    assert_equal(sizing, loops.transform_values { |loop| [loop.sizingSystem.allOutdoorAirinCooling, loop.sizingSystem.centralHeatingDesignSupplyAirTemperature, loop.airLoopHVACOutdoorAirSystem.get.nameString, loop.availabilityManagers.size] })
    assert_empty(model.getCoilHeatingGass.to_a + model.getCoilCoolingDXSingleSpeeds.to_a + model.getFanOnOffs.to_a)
    # the pressure of the fan before, and the efficiency of one of its size today
    pressures.each do |name, pressure|
      fan = model.getFanVariableVolumeByName("#{names[name]} Fan").get
      assert_in_delta(pressure, fan.pressureRise, 0.01)
      assert_operator(fan.motorEfficiency, :>=, 0.8)
      assert_in_delta(0.65 * fan.motorEfficiency, fan.fanTotalEfficiency, 0.0001)
      # TODO: the least flow of the fan's power is that of the curve, and not the turndown of the unit, which the curve overwrites
      assert_equal(['Fraction', 0.1], [fan.fanPowerMinimumFlowRateInputMethod, fan.fanPowerMinimumFlowFraction])
    end
    assert_ground_source_plant(model, units: 3, borefield: borefield_summary(__method__))
    # service hot water stays
    assert_equal(['Condenser Loop', 'Ground Loop', 'Office Shared Service Water Loop'], model.getPlantLoops.map(&:nameString).sort)
    # the borefield has the g-function GHEDesigner found, at the temperature of the borehole wall
    ghx = only(model.getGroundHeatExchangerVerticals)
    assert_equal([[-8.5, 1.5], [-4.0, 3.25], [1.0, 6.75]], ghx.gFunctions.map { |pair| [pair.lnValue, pair.gValue] })
  end

  # Each zone of a variable volume system gets a unit with an air loop of its own, with the settings of the system
  def test_packaged_units_replace_a_variable_volume_system
    model = small_pvav_model
    first, second, third = zone_names(model)
    zone = ->(name) { model.getThermalZoneByName(name).get }
    pvav = only(model.getAirLoopHVACs)
    schedule = pvav.availabilitySchedule.nameString
    minimum = OpenStudio::Model::ScheduleConstant.new(model)
    minimum.setName('Damper')
    controller = pvav.airLoopHVACOutdoorAirSystem.get.getControllerOutdoorAir
    controller.setMinimumOutdoorAirSchedule(minimum)
    controller.setMinimumLimitType('ProportionalMinimum')
    ventilation_hours = OpenStudio::Model::ScheduleConstant.new(model)
    ventilation_hours.setName('Ventilation Hours')
    controller.controllerMechanicalVentilation.setAvailabilitySchedule(ventilation_hours)
    assert(controller.controllerMechanicalVentilation.setSystemOutdoorAirMethod('Standard62.1VentilationRateProcedure'))
    pvav.sizingSystem.setCentralCoolingDesignSupplyAirTemperature(12.3)
    pvav.sizingSystem.setCentralHeatingDesignSupplyAirTemperature(13.4)
    only(model.getFanVariableVolumes).setPressureRise(100.0)
    # an EMS program of the system goes with it
    program = OpenStudio::Model::EnergyManagementSystemProgram.new(model)
    program.setName('PVAV_Economizer')
    # exhaust that the unit has to make up, for one of two zones like it; and one that gets its air from elsewhere
    zone.call(second).setMultiplier(2)
    exhaust = [second, third].to_h { |name| [name, OpenStudio::Model::FanZoneExhaust.new(model)] }
    exhaust.each do |name, fan|
      fan.setMaximumFlowRate(0.28)
      fan.addToThermalZone(zone.call(name))
    end
    exhaust[third].setBalancedExhaustFractionSchedule(model.alwaysOnDiscreteSchedule)
    # and exhaust (of both copies of a zone) that is more than the outdoor air of one copy, but not than that of both: the
    # unit brings enough
    zone.call(first).setMultiplier(2)
    outdoor_air = OpenStudio::Model::DesignSpecificationOutdoorAir.new(model)
    outdoor_air.setOutdoorAirMethod('Sum')
    outdoor_air.setOutdoorAirFlowRate(0.05 / zone.call(first).spaces.size)
    zone.call(first).spaces.each { |space| space.setDesignSpecificationOutdoorAir(outdoor_air) }
    exhaust[first] = OpenStudio::Model::FanZoneExhaust.new(model)
    exhaust[first].setMaximumFlowRate(0.08)
    exhaust[first].addToThermalZone(zone.call(first))
    zone.call(second).spaces.each(&:resetDesignSpecificationOutdoorAir)
    zone.call(second).spaces.each { |space| space.spaceType.get.resetDesignSpecificationOutdoorAir if space.spaceType.is_initialized }

    result, = apply_with_stubbed_runs(__method__, model, args: UNITS_ONLY)
    assert_equal('Success', result.value.valueName)
    assert_empty(result.stepWarnings)
    loops = { first => {}, second => { no_load_flow: 0.28, heating_flow: 0.28 }, third => {} }.to_h do |name, flows|
      [name, assert_packaged_unit(model, name, air_loop: "#{name} Air Loop", new_loop: true, availability: schedule, **flows)]
    end
    assert_equal(3, model.getAirLoopHVACs.size)
    assert(model.getEnergyManagementSystemProgramByName('PVAV_Economizer').empty?)
    assert_ground_source_plant(model, units: 3, borefield: borefield_summary(__method__))
    loops.each do |name, loop|
      sizing = loop.sizingSystem
      assert_equal([false, false, 12.3, 13.4], [sizing.allOutdoorAirinCooling, sizing.allOutdoorAirinHeating, sizing.centralCoolingDesignSupplyAirTemperature, sizing.centralHeatingDesignSupplyAirTemperature])
      sizing = zone.call(name).sizingZone
      assert_equal(['SupplyAirTemperature'] * 2, [sizing.zoneCoolingDesignSupplyAirTemperatureInputMethod, sizing.zoneHeatingDesignSupplyAirTemperatureInputMethod])
      assert_in_delta((57.0 - 32) / 1.8, sizing.zoneCoolingDesignSupplyAirTemperature, 0.001)
      assert_in_delta(50.0, sizing.zoneHeatingDesignSupplyAirTemperature, 0.001)
      assert_equal([0.008, 0.008], [sizing.zoneCoolingDesignSupplyAirHumidityRatio, sizing.zoneHeatingDesignSupplyAirHumidityRatio])
      # no less than EnergyPlus needs, or than the exhaust of one zone
      assert_equal(['DesignDayWithLimit', 0.0, 0.0, name == second ? 0.14 : 0.0012],
                   [sizing.coolingDesignAirFlowMethod, sizing.coolingMinimumAirFlowperZoneFloorArea, sizing.coolingMinimumAirFlowFraction, sizing.coolingMinimumAirFlow])

      oa_system = loop.airLoopHVACOutdoorAirSystem.get
      controller = oa_system.getControllerOutdoorAir
      assert_equal(["#{loop.nameString} OA System", "#{loop.nameString} OA System Controller"], [oa_system.nameString, controller.nameString])
      assert_equal(['Damper', 'ProportionalMinimum', 'NoEconomizer'], [controller.minimumOutdoorAirSchedule.get.nameString, controller.getMinimumLimitType, controller.getEconomizerControlType])
      assert(controller.getEconomizerMinimumLimitDryBulbTemperature.empty?)
      mechanical = controller.controllerMechanicalVentilation
      assert_equal(['Ventilation Hours', false, 'Standard62.1VentilationRateProcedure'], [mechanical.availabilitySchedule.nameString, mechanical.demandControlledVentilation, mechanical.systemOutdoorAirMethod])
      # the unit is sized for the exhaust; its least outdoor air is that of the zone
      assert_equal(name == second ? 0.28 : nil, loop.sizingSystem.designOutdoorAirFlowRate.then { |flow| flow.is_initialized ? flow.get : nil })
      assert_equal(name == second ? 0.0 : nil, controller.minimumOutdoorAirFlowRate.then { |flow| flow.is_initialized ? flow.get : nil })

      terminal = zone.call(name).airLoopHVACTerminal.get.to_AirTerminalSingleDuctVAVHeatAndCoolNoReheat.get
      assert_equal("#{loop.nameString} Diffuser", terminal.nameString)
      assert_in_delta(name == second ? 0.28 / FAN_FLOW : TURNDOWN, terminal.zoneMinimumAirFlowFraction, 1e-6)
      # no more pressure than the fan of the system had, which its air went through too
      fan = model.getFanVariableVolumeByName("#{loop.nameString} Fan").get
      assert_in_delta(100.0, fan.pressureRise, 0.01)
      assert_operator(fan.motorEfficiency, :>=, 0.8)
      assert_in_delta(0.65 * fan.motorEfficiency, fan.fanTotalEfficiency, 0.0001)
    end
    assert_equal([0.28, 0.28, 0.08], exhaust.values.map { |fan| fan.maximumFlowRate.get })
  end

  # What turns a variable volume system on outside its hours turns on the units, each for its zone
  def test_operation_outside_the_schedule
    model = small_pvav_model
    first, second, third = zone_names(model)
    zone = ->(name) { model.getThermalZoneByName(name).get }
    pvav = only(model.getAirLoopHVACs)
    # DCV: the system has no least outdoor air
    controller = pvav.airLoopHVACOutdoorAirSystem.get.getControllerOutdoorAir
    controller.setMinimumOutdoorAirFlowRate(0.0)
    controller.controllerMechanicalVentilation.setDemandControlledVentilation(true)
    applicability = OpenStudio::Model::ScheduleConstant.new(model)
    night_cycle = only(pvav.availabilityManagers).to_AvailabilityManagerNightCycle.get
    night_cycle.setApplicabilitySchedule(applicability)
    night_cycle.setControlType('CycleOnAnyCoolingOrHeatingZone')
    night_cycle.setThermostatTolerance(1.5)
    night_cycle.setCyclingRunTimeControlType('FixedRunTime')
    night_cycle.setCyclingRunTime(1800)
    night_cycle.setCoolingControlThermalZones([zone.call(first), zone.call(second)])
    night_cycle.setHeatingControlThermalZones([zone.call(first)])
    night_cycle.setHeatingZoneFansOnlyThermalZones([zone.call(second)])
    optimum_start = OpenStudio::Model::AvailabilityManagerOptimumStart.new(model)
    optimum_start.setApplicabilitySchedule(applicability)
    optimum_start.setControlType('ControlZone')
    optimum_start.setControlZone(zone.call(first))
    optimum_start.setMaximumValueforOptimumStartTime(5.0)
    optimum_start.setControlAlgorithm('ConstantTemperatureGradient')
    optimum_start.setConstantTemperatureGradientduringCooling(3.1)
    optimum_start.setConstantTemperatureGradientduringHeating(2.1)
    optimum_start.setInitialTemperatureGradientduringCooling(1.1)
    optimum_start.setInitialTemperatureGradientduringHeating(1.2)
    optimum_start.setConstantStartTime(1.3)
    optimum_start.setNumberofPreviousDays(4)
    pvav.addAvailabilityManager(optimum_start)
    pvav.addAvailabilityManager(OpenStudio::Model::AvailabilityManagerLowTemperatureTurnOn.new(model))

    result, = apply_with_stubbed_runs(__method__, model, args: UNITS_ONLY)
    assert_equal('Success', result.value.valueName)
    assert_includes(only_message(result.stepWarnings), 'is not carried over to the packaged GSHP loops')
    names = ->(list) { list.map(&:nameString) }
    { first => [[first], [first]], second => [[second], [second]], third => [[], []] }.each do |name, controls|
      loop = model.getAirLoopHVACByName("#{name} Air Loop").get
      assert_equal(2, loop.availabilityManagers.size)
      night_cycle = loop.availabilityManagers.first.to_AvailabilityManagerNightCycle.get
      assert_equal(['CycleOnAnyCoolingOrHeatingZone', 1.5, 'FixedRunTime', 1800.0, applicability],
                   [night_cycle.controlType, night_cycle.thermostatTolerance, night_cycle.cyclingRunTimeControlType, night_cycle.cyclingRunTime, night_cycle.applicabilitySchedule])
      assert_equal(controls + [[]], [names.call(night_cycle.coolingControlThermalZones), names.call(night_cycle.heatingControlThermalZones), names.call(night_cycle.heatingZoneFansOnlyThermalZones)])
      start = loop.availabilityManagers.last.to_AvailabilityManagerOptimumStart.get
      assert_equal([applicability, 'ControlZone', name, 5.0, 'ConstantTemperatureGradient', 3.1, 2.1, 1.1, 1.2, 1.3, 4],
                   [start.applicabilitySchedule, start.controlType, start.controlZone.get.nameString, start.maximumValueforOptimumStartTime, start.controlAlgorithm, start.constantTemperatureGradientduringCooling,
                    start.constantTemperatureGradientduringHeating, start.initialTemperatureGradientduringCooling, start.initialTemperatureGradientduringHeating, start.constantStartTime, start.numberofPreviousDays])
      controller = loop.airLoopHVACOutdoorAirSystem.get.getControllerOutdoorAir
      assert_equal([0.0, true], [controller.minimumOutdoorAirFlowRate.get, controller.controllerMechanicalVentilation.demandControlledVentilation])
    end
  end

  # The terminals variable volume systems can have; the ventilation of a zone over the flow of its terminal is the unit's least flow
  def test_terminals_of_variable_volume_systems
    always_on = ->(model) { model.alwaysOnDiscreteSchedule }
    coil = ->(model) { OpenStudio::Model::CoilHeatingElectric.new(model) }
    terminals = [
      ->(model) { OpenStudio::Model::AirTerminalSingleDuctConstantVolumeReheat.new(model, always_on.call(model), coil.call(model)) },
      ->(model) { OpenStudio::Model::AirTerminalSingleDuctVAVHeatAndCoolNoReheat.new(model) },
      ->(model) { OpenStudio::Model::AirTerminalSingleDuctVAVHeatAndCoolReheat.new(model, coil.call(model)) },
      ->(model) { OpenStudio::Model::AirTerminalSingleDuctVAVNoReheat.new(model, always_on.call(model)) },
      ->(model) { OpenStudio::Model::AirTerminalSingleDuctParallelPIUReheat.new(model, always_on.call(model), OpenStudio::Model::FanConstantVolume.new(model), coil.call(model)) }
    ]
    terminals.each_slice(3) do |types|
      model = small_pvav_model
      pvav = only(model.getAirLoopHVACs)
      outdoor_air = OpenStudio::Model::DesignSpecificationOutdoorAir.new(model)
      outdoor_air.setOutdoorAirFlowRate(0.4)
      zones = zone_names(model).zip(types).to_h.compact
      flows = {}
      zones.each_with_index do |(name, type), i|
        zone = model.getThermalZoneByName(name).get
        pvav.removeBranchForZone(zone)
        terminal = type.call(model)
        pvav.addBranchForZone(zone, terminal)
        zone.spaces.each { |space| space.setDesignSpecificationOutdoorAir(outdoor_air) }
        # one terminal had less air than the zone is to have from outdoors
        flow = types.size == 3 && i == 2 ? 0.3 : 0.48 + (0.01 * i)
        flows[name] = 0.4 * zone.spaces.size / flow
        setter = terminal.respond_to?(:setMaximumPrimaryAirFlowRate) ? :setMaximumPrimaryAirFlowRate : :setMaximumAirFlowRate
        terminal.public_send(setter, flow)
      end
      result, = apply_with_stubbed_runs(__method__, model, args: UNITS_ONLY)
      assert_equal('Success', result.value.valueName)
      zones.each_key do |name|
        terminal = model.getThermalZoneByName(name).get.airLoopHVACTerminal.get.to_AirTerminalSingleDuctVAVHeatAndCoolNoReheat.get
        # TODO: a fraction over 1 is refused, which leaves the terminal without a minimum; it should be 1
        assert_in_delta(flows[name] > 1 ? 0.0 : flows[name], terminal.zoneMinimumAirFlowFraction, 1e-6)
      end
    end
  end

  # TODO: a terminal that is autosized in a model without results stops the measure with an error of Ruby
  def test_terminals_without_a_size
    model = small_pvav_model
    model.getAirTerminalSingleDuctVAVReheats.each(&:autosizeMaximumAirFlowRate)
    assert_raises(RuntimeError) { apply_with_stubbed_runs(__method__, model, args: UNITS_ONLY) }
  end

  # Data centers keep the units they have, unless these use hot or chilled water of the building
  def test_data_centers
    model = small_psz_model
    first, second, third = zone_names(model)
    zone = ->(name) { model.getThermalZoneByName(name).get }
    zone.call(first).setName('Zone Data Center')
    loops = ['Zone Data Center', second, third].to_h { |name| [name, zone.call(name).airLoopHVAC.get.nameString] }
    kept = only(zone.call('Zone Data Center').airLoopHVAC.get.supplyComponents(OpenStudio::Model::AirLoopHVACUnitarySystem.iddObjectType)).nameString
    # the second has a hot water coil
    zone.call(second).setName('Zone Computer Room')
    unit = only(zone.call('Zone Computer Room').airLoopHVAC.get.supplyComponents(OpenStudio::Model::AirLoopHVACUnitarySystem.iddObjectType)).to_AirLoopHVACUnitarySystem.get
    coil = OpenStudio::Model::CoilHeatingWater.new(model)
    unit.setHeatingCoil(coil)
    plant = OpenStudio::Model::PlantLoop.new(model)
    plant.setName('Hot Water Loop')
    plant.addDemandBranchForComponent(coil)
    zone.call('Zone Computer Room').airLoopHVAC.get.setDesignSupplyAirFlowRate(0.0005)
    # an open system of a server room is kept for its name
    zone.call(third).airLoopHVAC.get.setName('Server Room CRAC')
    # the flow of the loop is sized anew
    flow_to_size = nil
    sizes = lambda do |sized, run|
      flow_to_size = sized.getAirLoopHVACByName(loops[second]).get.isDesignSupplyAirFlowRateAutosized if run == 'coil_curving_scaling_SR'
      unit_sizes(sized, run)
    end

    result, = apply_with_stubbed_runs(__method__, model, args: UNITS_ONLY, sizes: sizes)
    assert_equal('Success', result.value.valueName)
    assert_equal(kept, only(zone.call('Zone Data Center').airLoopHVAC.get.supplyComponents(OpenStudio::Model::AirLoopHVACUnitarySystem.iddObjectType)).nameString)
    assert_empty(zone.call(third).airLoopHVAC.get.supplyComponents(OpenStudio::Model::AirLoopHVACUnitarySystem.iddObjectType).select { |object| object.nameString.end_with?('Unitary HP') })
    assert_packaged_unit(model, 'Zone Computer Room', air_loop: loops[second], new_loop: false)
    sizing = zone.call('Zone Computer Room').sizingZone
    assert_equal(['DesignDayWithLimit', 0.0, 0.0, 0.0012], [sizing.coolingDesignAirFlowMethod, sizing.coolingMinimumAirFlowperZoneFloorArea, sizing.coolingMinimumAirFlowFraction, sizing.coolingMinimumAirFlow])
    assert(flow_to_size)
    # the zone's other temperatures are not those of a new loop
    assert_equal('DesignDay', zone.call('Zone Data Center').sizingZone.coolingDesignAirFlowMethod)
    assert_ground_source_plant(model, units: 1, borefield: borefield_summary(__method__))
  end

  # A data closet on a system of several zones has no unit of its own to keep. (The system has no hot water coil here, for
  # which the closet would be converted anyway.)
  def test_data_closet_on_a_variable_volume_system
    model = small_pvav_model
    model.getCoilHeatingWaters.each(&:remove)
    closet, second, third = zone_names(model)
    model.getThermalZoneByName(closet).get.setName('Zone Data Center')
    result, = apply_with_stubbed_runs(__method__, model, args: UNITS_ONLY)
    assert_equal('Success', result.value.valueName)
    refute_includes(result.stepInfo.join, 'Data center zones')
    ['Zone Data Center', second, third].each { |name| assert_packaged_unit(model, name, air_loop: "#{name} Air Loop", new_loop: true, availability: '12 Zone PVAV Occ Sch') }
    assert_equal(3, model.getAirLoopHVACs.size)
    assert_ground_source_plant(model, units: 3, borefield: borefield_summary(__method__))
  end

  # Zones with baseboards or unit heaters keep them, and zones without equipment stay without
  def test_zones_that_get_no_unit
    model = small_psz_model
    first, = zone_names(model)
    new_zone = lambda do |name, *equipment|
      zone = zone_with_floor(model, name)
      equipment.each { |object| object.addToThermalZone(zone) }
      zone
    end
    ptac = lambda do
      OpenStudio::Model::ZoneHVACPackagedTerminalAirConditioner.new(model, model.alwaysOnDiscreteSchedule, OpenStudio::Model::FanOnOff.new(model), OpenStudio::Model::CoilHeatingElectric.new(model),
                                                                    OpenStudio::Model::CoilCoolingDXSingleSpeed.new(model))
    end
    zones = {
      empty: new_zone.call('Zone Empty'),
      electric: new_zone.call('Zone Electric', OpenStudio::Model::ZoneHVACBaseboardConvectiveElectric.new(model)),
      heater: new_zone.call('Zone Heater', OpenStudio::Model::ZoneHVACUnitHeater.new(model, model.alwaysOnDiscreteSchedule, OpenStudio::Model::FanConstantVolume.new(model), OpenStudio::Model::CoilHeatingGas.new(model))),
      bulk: new_zone.call('Zone Bulk 1', ptac.call),
      entry: new_zone.call('Zone Entry 1', ptac.call),
      exhaust: new_zone.call('Zone Entry 2', ptac.call, OpenStudio::Model::FanZoneExhaust.new(model))
    }
    result, = apply_with_stubbed_runs(__method__, model, args: UNITS_ONLY)
    assert_equal('Success', result.value.valueName)
    assert_equal(3, model.getAirLoopHVACs.size)
    assert_packaged_unit(model, first, air_loop: "#{first} PSZ-AC", new_loop: false)
    assert_ground_source_plant(model, units: 3, borefield: borefield_summary(__method__))
    equipment = zones.transform_values { |zone| equipment_types(zone.equipment) }
    assert_equal([[], ['OS_ZoneHVAC_Baseboard_Convective_Electric'], ['OS_ZoneHVAC_UnitHeater']], equipment.values_at(:empty, :electric, :heater))
    [:bulk, :entry].each { |key| assert_new_baseboard(model, zones[key].nameString) }
    # TODO: a zone with an exhaust fan gets no baseboard in the place of its unit, so it has no heat any more
    assert_equal(['OS_Fan_ZoneExhaust'], equipment[:exhaust])
  end

  # A name that is taken is no reason to stop: OpenStudio puts a number after the new one
  def test_names_that_are_taken
    model = small_pvav_model
    first, second, third = zone_names(model)
    ['Condenser Loop', 'Ground Loop'].product(%w[High Low]).each do |loop, end_of_range|
      schedule = OpenStudio::Model::ScheduleConstant.new(model)
      schedule.setName("#{loop} #{end_of_range} Temp Schedule")
      schedule.setValue(99.0)
    end
    prefix = "#{first} Air Loop"
    { OpenStudio::Model::ScheduleConstant => ['Preheat Coil Temp Schedule'],
      OpenStudio::Model::CoilHeatingElectric => ['Electric Preheat Coil', 'Supplemental Heating Coil'],
      OpenStudio::Model::FanVariableVolume => ["#{prefix} Fan"],
      OpenStudio::Model::PumpVariableSpeed => ['Ground loop circulation pump', 'Condenser loop circulation pump'],
      OpenStudio::Model::HeatExchangerFluidToFluid => ['HX for heat pump'],
      OpenStudio::Model::CoilCoolingWaterToAirHeatPumpEquationFit => ["#{prefix} Heat Pump Cooling Coil"],
      OpenStudio::Model::CoilHeatingWaterToAirHeatPumpEquationFit => ["#{prefix} Heat Pump Heating Coil"],
      OpenStudio::Model::SetpointManagerSingleZoneReheat => ['HP Supply Temp Setpoint Manager'],
      OpenStudio::Model::AirTerminalSingleDuctVAVHeatAndCoolNoReheat => ["#{prefix} Diffuser"],
      # the tables of another measure, for example
      OpenStudio::Model::TableLookup => %w[table_lookup_tot_clg_cap table_lookup_htg_pow] }.each do |type, names|
      names.each { |name| type.new(model).setName(name) }
    end
    schedule = only(model.getAirLoopHVACs).availabilitySchedule.nameString
    sizes = ->(sized, run) { unit_sizes(sized, run) + model.getPumpVariableSpeeds.map { |pump| ['Pump:VariableSpeed', pump.nameString, 'Design Flow Rate', PLANT_FLOW, 'm3/s'] } }
    result, = apply_with_stubbed_runs(__method__, model, args: UNITS_ONLY, sizes: sizes)
    assert_equal('Success', result.value.valueName)
    [second, third].each { |name| assert_packaged_unit(model, name, air_loop: "#{name} Air Loop", new_loop: true, availability: schedule) }
    air_loop = model.getAirLoopHVACByName(prefix).get
    unit = only(air_loop.supplyComponents(OpenStudio::Model::AirLoopHVACUnitarySystem.iddObjectType)).to_AirLoopHVACUnitarySystem.get
    assert_equal(["#{prefix} Fan 1", "#{prefix} Heat Pump Cooling Coil 1", "#{prefix} Heat Pump Heating Coil 1"], [unit.supplyFan, unit.coolingCoil, unit.heatingCoil].map { |part| part.get.nameString })
    # the setpoints are those of the measure, not those of the schedules with its names
    { 'Condenser Loop' => [4.44, 29.44], 'Ground Loop' => [12.78, 24.0] }.each do |name, range|
      manager = only(plant_loop(model, name).supplyOutletNode.setpointManagers).to_SetpointManagerScheduledDualSetpoint.get
      assert_equal(range, [manager.lowSetpointSchedule, manager.highSetpointSchedule].map { |low_or_high| low_or_high.get.to_ScheduleConstant.get.value })
    end
    assert_equal("#{prefix} Diffuser 1", only(air_loop.thermalZones).airLoopHVACTerminal.get.nameString)
    # its own pump keeps the ground flow up
    pump = only(plant_loop(model, 'Ground Loop').supplyComponents(OpenStudio::Model::PumpVariableSpeed.iddObjectType)).to_PumpVariableSpeed.get
    assert_in_delta(0.3 * PLANT_FLOW, pump.minimumFlowRate, 1e-9)
  end

  # What upgrade_hvac_hydronic_gshp leaves when GHEDesigner fails: its loops, with a temperature source and no borefield
  def add_earlier_ground_source_plant(model)
    schedule = lambda do |name|
      constant = OpenStudio::Model::ScheduleConstant.new(model)
      constant.setName(name)
      constant.setValue(33.0)
      constant
    end
    ground_loop, condenser_loop = ['Ground Loop', 'Condenser Loop'].map do |name|
      loop = OpenStudio::Model::PlantLoop.new(model)
      loop.setName(name)
      prefix = name.sub('Condenser', 'Cond')
      manager = OpenStudio::Model::SetpointManagerScheduledDualSetpoint.new(model)
      manager.setName("#{name} Supply Temp Setpoint Manager")
      manager.setHighSetpointSchedule(schedule.call("#{prefix} Supply High Temp Schedule"))
      manager.setLowSetpointSchedule(schedule.call("#{prefix} Supply Low Temp Schedule"))
      manager.addToNode(loop.supplyOutletNode)
      loop
    end
    pump = OpenStudio::Model::PumpVariableSpeed.new(model)
    pump.setName('Ground loop circulation pump')
    pump.addToNode(ground_loop.supplyInletNode)
    source = OpenStudio::Model::PlantComponentTemperatureSource.new(model)
    source.setName('Ground Loop Temperature Source (Ground Heat Exchanger Placeholder)')
    ground_loop.addSupplyBranchForComponent(source)
    heat_exchanger = OpenStudio::Model::HeatExchangerFluidToFluid.new(model)
    heat_exchanger.setName('HX for heat pump')
    condenser_loop.addSupplyBranchForComponent(heat_exchanger)
    ground_loop.addDemandBranchForComponent(heat_exchanger)
    OpenStudio::Model::OutputVariable.new('Plant Temperature Source Component Heat Transfer Rate', model).setReportingFrequency('Hourly')
  end

  # The three ground source measures run one after the other on a building ('Comprehensive GHP' in ymls/national.yml)
  def test_after_the_hydronic_measure
    model = small_psz_model
    add_earlier_ground_source_plant(model)
    result, ghedesigner = apply_with_stubbed_runs(__method__, model, args: UNITS_ONLY)
    assert_equal('Success', result.value.valueName)
    assert_equal(1, ghedesigner.inputs.size)
    zone_names(model).each { |name| assert_packaged_unit(model, name, air_loop: "#{name} PSZ-AC", new_loop: false) }
    # the loops of the hydronic measure went with the other plant loops, so that those of this one have the usual names
    assert_equal(['Condenser Loop', 'Ground Loop', 'Office Shared Service Water Loop'], model.getPlantLoops.map(&:nameString).sort)
    # TODO: the output variable is there twice
    assert_equal(2, model.getOutputVariables.size)
    model.getOutputVariables.last.remove
    assert_ground_source_plant(model, units: 3, borefield: borefield_summary(__method__))
  end

  def test_with_the_console_measure
    model = small_psz_model
    result, = apply_with_stubbed_runs(__method__, model, args: UNITS_ONLY)
    assert_equal('Success', result.value.valueName)
    assert_ground_source_plant(model, units: 3, borefield: borefield_summary(__method__))
    # a second borefield is not for either of them
    [AddConsoleGSHP, AddPackagedGSHP].each do |type|
      result, = apply_with_stubbed_runs(__method__, model, measure: type.new)
      assert_equal('NA', result.value.valueName, type.name)
      assert_empty(StubbedRuns.runs)
    end
    assert_equal(1, model.getGroundHeatExchangerVerticals.size)

    # units without a borefield, as after a design that failed: they are not for the console units either
    model = small_psz_model
    apply_with_stubbed_runs(__method__, model, args: UNITS_ONLY, ghedesigner_succeeds: false)
    result, = apply_with_stubbed_runs(__method__, model, measure: AddConsoleGSHP.new)
    assert_equal('NA', result.value.valueName)
    assert_includes(result.stepInfo.join, 'Model has unitary systems')
    assert_ground_source_plant(model, units: 3, borefield: nil)
  end

  # Console units without a borefield, as after a design that failed, are packaged units for this measure.
  # TODO: they have no availability schedule, which the measure reads and does not use, so it stops with an error of Ruby.
  # ('Comprehensive GHP' runs this measure before that one, and that one leaves packaged units alone.)
  def test_after_console_units_without_a_borefield
    model = load_model(model_input_path('Residential_AC.osm'))
    console_sizes = lambda do |sized, _|
      sized.getFanOnOffs.map { |fan| ['Fan:OnOff', fan.nameString, 'Design Size Maximum Flow Rate', FAN_FLOW, 'm3/s'] } +
        sized.getAirTerminalSingleDuctConstantVolumeNoReheats.map { |terminal| ['AirTerminal:SingleDuct:ConstantVolume:NoReheat', terminal.nameString, 'Design Size Maximum Air Flow Rate', FAN_FLOW, 'm3/s'] }
    end
    # in a workflow each measure loads its helpers just before it runs
    helpers = ->(measure) { load File.expand_path("../../#{measure}/resources/performance_curves.rb", __dir__) }
    helpers.call('upgrade_hvac_console_gshp')
    result, = apply_with_stubbed_runs(__method__, model, measure: AddConsoleGSHP.new, sizes: console_sizes, ghedesigner_succeeds: false)
    helpers.call('upgrade_hvac_packaged_gshp')
    assert_equal('NA', result.value.valueName)
    assert_equal(3, model.getAirLoopHVACUnitarySystems.size)
    error = assert_raises(RuntimeError) { apply_with_stubbed_runs(__method__, model, args: UNITS_ONLY) }
    assert_includes(error.message, 'Optional not initialized')
  end

  # the borefield

  def test_borefield_is_designed_for_the_ground_loads
    model = small_psz_model
    model.getBuilding.additionalProperties.setFeature('Soil Conductivity', 1.234)
    model.getBuilding.additionalProperties.setFeature('Undisturbed Ground Temperature', 9.876)
    loads = Array.new(8760) { |i| (i % 3 * 1000.0) - 500.0 }
    # more flow than two boreholes can take at 0.2 L/s each
    result, ghedesigner = apply_with_stubbed_runs(__method__, model, args: UNITS_ONLY, loads: loads, boreholes: 2)
    assert_equal('Success', result.value.valueName)
    assert_equal(2, ghedesigner.inputs.size)
    first, second = ghedesigner.inputs
    assert_equal(['BOREHOLE', 0.2], first['design'].values_at('flow_type', 'flow_rate'))
    assert_equal('SYSTEM', second['design']['flow_type'])
    assert_in_delta(PLANT_FLOW * 1000, second['design']['flow_rate'], 0.0001)
    ghedesigner.inputs.each do |input|
      assert_equal([1.23, 9.88], input['soil'].values_at('conductivity', 'undisturbed_temp'))
      assert_equal(loads, input['loads']['ground_loads'])
    end
    assert_ground_source_plant(model, units: 3, borefield: borefield_summary(__method__))

    # without properties of the soil at the building the defaults count, and enough boreholes need one design only
    model = small_psz_model
    ['Soil Conductivity', 'Undisturbed Ground Temperature'].each { |feature| model.getBuilding.additionalProperties.resetFeature(feature) }
    _, ghedesigner = apply_with_stubbed_runs(__method__, model, args: UNITS_ONLY, boreholes: 25)
    defaults = JSON.parse(File.read(File.join(__dir__, '../resources/borefield_defaults.json')))
    assert_equal(1, ghedesigner.inputs.size)
    assert_equal(defaults['soil'], ghedesigner.inputs.first['soil'])
  end

  def test_runs_that_fail
    { 'coil_curving_scaling_SR' => 'Sizing run to scale coil performance data failed', 'AnnualGHELoadsRun' => 'Sizing run failed' }.each do |run, message|
      result, ghedesigner = apply_with_stubbed_runs(__method__, small_psz_model, args: UNITS_ONLY, fail: run)
      assert_equal('Fail', result.value.valueName, run)
      assert_includes(only_message(result.stepErrors), message)
      assert_empty(ghedesigner.inputs)
    end
    # fans without a size
    result, = apply_with_stubbed_runs(__method__, small_psz_model, args: UNITS_ONLY, sizes: ->(_, _) { [] })
    assert_equal('Fail', result.value.valueName)
    assert_includes(only_message(result.stepErrors), 'Unable to retrieve maximum air flow for fan')
    # a ground pump without a size
    model = small_psz_model
    result, = apply_with_stubbed_runs(__method__, model, args: UNITS_ONLY, sizes: ->(sized, run) { unit_sizes(sized, run).reject { |type, *| type.start_with?('P') } })
    assert_equal('Success', result.value.valueName)
    assert_includes(only_message(result.stepWarnings), 'design flow was not sized; its minimum flow stays at zero')
    assert_in_delta(0.0, model.getPumpVariableSpeedByName('Ground loop circulation pump').get.minimumFlowRate, 1e-9)
    # TODO: the building has the units by now, and a temperature source in place of a borefield, so this should be an error
    model = small_psz_model
    result, = apply_with_stubbed_runs(__method__, model, args: UNITS_ONLY, ghedesigner_succeeds: false)
    assert_equal('NA', result.value.valueName)
    assert(result.stepInfo.any? { |entry| entry.include?('Error running ghedesigner') })
    assert_ground_source_plant(model, units: 3, borefield: nil)
  end

  def test_other_measures_run_as_asked
    # the envelope and lighting before the units come, so that these are sized for the better building; ventilation controls on the units
    { 'walls' => [0, 0], 'roof' => [0, 0], 'windows' => [0, 0], 'lighting' => [0, 0], 'dcv' => [3, 3], 'econ' => [3, 3] }.each do |argument, units|
      measure = AddPackagedGSHP.new
      called = []
      %w[walls roof windows lighting dcv econ].each do |name|
        measure.define_singleton_method("call_#{name}") do |model, runner|
          called << [name, [model.getCoilCoolingWaterToAirHeatPumpEquationFits.size, model.getPlantLoops.map(&:nameString).include?('Ground Loop') ? 3 : 0], StubbedRuns.runs.size]
          [OpenStudio::Measure::OSRunner.new(OpenStudio::WorkflowJSON.new).result, runner]
        end
      end
      result, = apply_with_stubbed_runs(__method__, small_psz_model, args: UNITS_ONLY.merge(argument => true), measure: measure)
      assert_equal('Success', result.value.valueName, argument)
      assert_equal([[argument, units, 0]], called)
    end
  end

  # Demand controlled ventilation and economizers go on the units unless the user says otherwise
  def test_ventilation_measures_are_on_by_default
    model = small_pvav_model
    result, = apply_with_stubbed_runs(__method__, model)
    assert_equal('Success', result.value.valueName)
    controllers = model.getAirLoopHVACs.map { |loop| loop.airLoopHVACOutdoorAirSystem.get.getControllerOutdoorAir }
    assert_equal(3, controllers.size)
    refute_includes(controllers.map(&:getEconomizerControlType), 'NoEconomizer')
    assert_includes(controllers.map { |controller| controller.controllerMechanicalVentilation.demandControlledVentilation }, true)
  end
end
