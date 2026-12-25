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
require_relative '../../upgrade_hvac_packaged_gshp/measure' # first: the last one loaded sets the helpers they share
require_relative '../measure'
require_relative '../../../../test/helpers/minitest_helper'


class ConsoleGTHPTest < Minitest::Test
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
      # { sizes: ->(model, run) { [[type, name, description, value, units]] }, loads: [W], fail: name of the run that fails }, or nil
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

    # @param loads [Hash] the heat (W) of every hour from each temperature source, by name
    def self.write(path, sizes, loads)
      FileUtils.rm_f(path)
      db = SQLite3::Database.new(path)
      db.execute_batch(TABLES)
      db.transaction do
        sizes.each { |type, name, description, value, units| db.execute('INSERT INTO ComponentSizes (CompType, CompName, Description, Value, Units) VALUES (?, ?, ?, ?, ?)', [type, name.upcase, description, value, units]) }
        loads.values.map(&:size).max.to_i.times do |i|
          hour = Time.utc(2009, 1, 1) + (i * 3600)
          db.execute('INSERT INTO Time VALUES (?, 2009, ?, ?, ?, 0, 0, 60, 1, ?, ?, 1, 0)', [i + 1, hour.month, hour.day, hour.hour + 1, (i / 24) + 1, hour.strftime('%A')])
        end
        loads.each.with_index(1) do |(source, values), variable|
          db.execute("INSERT INTO ReportDataDictionary VALUES (?, 0, 'Avg', 'System', 'HVAC System', ?, 'Plant Temperature Source Component Heat Transfer Rate', 'Hourly', NULL, 'W')", [variable, source.upcase])
          values.each_with_index { |load, i| db.execute('INSERT INTO ReportData (TimeIndex, ReportDataDictionaryIndex, Value) VALUES (?, ?, ?)', [i + 1, variable, load]) }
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
      # the loads are those of the source on the ground loop; another one is idle
      loads = model.getPlantComponentTemperatureSources.to_h do |source|
        ground = source.plantLoop.is_initialized && source.plantLoop.get.nameString == 'Ground Loop'
        [source.nameString, StubbedRuns.results[:loads].map { |load| ground ? load : 0.0 }]
      end
      StubbedRuns.write(path, StubbedRuns.results[:sizes].call(model, run), run == 'AnnualGHELoadsRun' ? loads : {})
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
  def apply_with_stubbed_runs(test_name, model, args: {}, sizes: method(:unit_sizes), loads: [10_000.0, -20_000.0] * 4380, boreholes: 40, ghedesigner_succeeds: true, fail: nil, measure: AddConsoleGSHP.new)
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

  # flow of the condenser loop and the ground pump, and of the fans, that the stubbed sizing run finds (m3/s)
  PLANT_FLOW = 0.005
  FAN_FLOW = 0.3

  # What a sizing run reports, before or after the change. The maximum supply air temperature is the one EnergyPlus gives, which
  # is not to stay.
  def unit_sizes(model, run)
    fans = model.getFanOnOffs.map { |fan| ['Fan:OnOff', fan.nameString, 'Design Size Maximum Flow Rate', FAN_FLOW, 'm3/s'] }
    return fans unless run == 'coil_curving_scaling_SR'

    fans + model.getAirLoopHVACUnitarySystems.map { |unit| ['AirLoopHVAC:UnitarySystem', unit.nameString, 'Design Size Maximum Supply Air Temperature', 16.7, 'C'] } +
      [['PlantLoop', 'Condenser Loop', 'Maximum Loop Flow Rate', PLANT_FLOW, 'm3/s'], ['Pump:VariableSpeed', 'Ground loop circulation pump', 'Design Flow Rate', PLANT_FLOW, 'm3/s']]
  end

  # buildings of three zones, with PTACs or with residential split systems without outdoor air
  def small_ptac_model
    load_model(model_input_path('PTAC_with_gas_coil_heat_3B.osm'))
  end

  def small_residential_model
    load_model(model_input_path('Residential_AC.osm'))
  end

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
    assert_in_delta(5.9, condenser_loop.sizingPlant.loopDesignTemperatureDifference, 0.001)
    assert_setpoints(condenser_loop, 4.44, 29.44)
    assert_pump(condenser_loop, 'Condenser loop circulation pump', 'Intermittent')

    heat_exchanger = only(model.getHeatExchangerFluidToFluids)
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
      source = only(model.getPlantComponentTemperatureSources)
      assert_equal('Constant', source.temperatureSpecificationType)
      assert_in_delta(12.78, source.sourceTemperature.get, 0.001)
    else
      assert_empty(model.getPlantComponentTemperatureSources)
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

  # Catalog of the heat pump at its rating point: outputs and power (W), air and water flow (m3/s)
  CATALOG = { file: 'Trane_3_ton_GWSC036H', total_w: 13_451.96, sensible_w: 10_433.33, cooling_power_w: 2220.0, heating_w: 9173.12, heating_power_w: 2430.0, air_flow: 1200 / 2118.88, water_flow: 9 / 15_850.323 }.freeze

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

  # Checks the unit of a zone and its air loop.
  #
  # @param operation [String, nil] name of the schedule of the occupied hours; nil for the one of the zone's occupancy
  # @param availability [String] name of the availability schedule of the air loop
  # @param fan [Array<Float>, nil] pressure rise (Pa) and motor efficiency; nil for any
  # @param managers [Integer] number of availability managers
  def assert_console_unit(model, zone_name, operation: nil, availability: model.alwaysOnDiscreteSchedule.nameString, fan: nil, managers: 0)
    zone = model.getThermalZoneByName(zone_name).get
    operation ||= "#{zone_name} Occ Sch"
    always_on = model.alwaysOnDiscreteSchedule
    air_loop = only(zone.airLoopHVACs)
    assert_equal("#{zone_name} Air Loop", air_loop.nameString)
    assert_equal([zone], air_loop.thermalZones.to_a)
    assert_equal(['OS_AirLoopHVAC_OutdoorAirSystem', 'OS_Coil_Heating_Electric', 'OS_AirLoopHVAC_UnitarySystem'], equipment_types(air_loop.supplyComponents), zone_name)
    assert_equal(availability, air_loop.availabilitySchedule.nameString)
    assert_equal(managers, air_loop.availabilityManagers.size)
    # sized on the zone's outdoor air, not on outdoor air only
    assert_equal([false, false], [air_loop.sizingSystem.allOutdoorAirinCooling, air_loop.sizingSystem.allOutdoorAirinHeating])
    sizing = zone.sizingZone
    assert_equal(['SupplyAirTemperature'] * 2, [sizing.zoneCoolingDesignSupplyAirTemperatureInputMethod, sizing.zoneHeatingDesignSupplyAirTemperatureInputMethod])
    assert_in_delta((57.0 - 32) / 1.8, sizing.zoneCoolingDesignSupplyAirTemperature, 0.001)
    assert_in_delta(50.0, sizing.zoneHeatingDesignSupplyAirTemperature, 0.001)
    assert_equal([0.008, 0.008], [sizing.zoneCoolingDesignSupplyAirHumidityRatio, sizing.zoneHeatingDesignSupplyAirHumidityRatio])

    # the zone is ventilated at its design rate while occupied
    oa_system = air_loop.airLoopHVACOutdoorAirSystem.get
    assert_equal("#{air_loop.nameString} OA System", oa_system.nameString)
    controller = oa_system.getControllerOutdoorAir
    assert_equal("#{air_loop.nameString} OA System Controller", controller.nameString)
    assert_equal(operation, controller.minimumOutdoorAirSchedule.get.nameString)
    assert_equal('NoEconomizer', controller.getEconomizerControlType)
    assert(controller.getEconomizerMinimumLimitDryBulbTemperature.empty?)

    # the air is preheated to 10 C, and then heated or cooled for the zone
    preheat = only(air_loop.supplyComponents(OpenStudio::Model::CoilHeatingElectric.iddObjectType)).to_CoilHeatingElectric.get
    assert_match(/\AElectric Preheat Coil( \d+)?\z/, preheat.nameString)
    assert_in_delta(0.95, preheat.efficiency, 0.0001)
    preheat_manager = only(preheat.outletModelObject.get.to_Node.get.setpointManagers).to_SetpointManagerScheduled.get
    assert_match(/\AOA Preheat Coil Setpoint Manager( \d+)?\z/, preheat_manager.nameString)
    assert_equal('Temperature', preheat_manager.controlVariable)
    assert_match(/\APreheat Coil Temp Schedule( \d+)?\z/, preheat_manager.schedule.nameString)
    assert_in_delta(10.0, preheat_manager.schedule.to_ScheduleConstant.get.value, 0.001)
    supply_manager = only(air_loop.supplyOutletNode.setpointManagers).to_SetpointManagerSingleZoneReheat.get
    assert_match(/\AHP Supply Temp Setpoint Manager( \d+)?\z/, supply_manager.nameString)
    assert_equal([12.78, 50.0], [supply_manager.minimumSupplyAirTemperature, supply_manager.maximumSupplyAirTemperature])
    assert_equal(zone, supply_manager.controlZone.get)

    terminal = zone.airLoopHVACTerminal.get.to_AirTerminalSingleDuctConstantVolumeNoReheat.get
    assert_equal("#{air_loop.nameString} Diffuser", terminal.nameString)
    assert_equal(always_on, terminal.availabilitySchedule)

    unit = only(air_loop.supplyComponents(OpenStudio::Model::AirLoopHVACUnitarySystem.iddObjectType)).to_AirLoopHVACUnitarySystem.get
    assert_unitary_heat_pump(unit, zone, operation)
    assert_unit_fan(unit.supplyFan.get.to_FanOnOff.get, zone_name, *fan)
    # nothing else conditions the zone
    assert_equal([], equipment_types(zone.equipment) - ['OS_AirTerminal_SingleDuct_ConstantVolume_NoReheat', 'OS_Fan_ZoneExhaust'])
  end

  def assert_unitary_heat_pump(unit, zone, operation)
    zone_name = zone.nameString
    assert_equal("#{zone_name} Unitary HP", unit.nameString)
    assert_equal(['Load', 'DrawThrough'], [unit.controlType, unit.fanPlacement.get])
    assert_equal(zone, unit.controllingZoneorThermostatLocation.get)
    # the fan runs all the time while occupied, and with the load at other times
    assert_equal(operation, unit.supplyAirFanOperatingModeSchedule.get.nameString)
    assert_in_delta(40.0, unit.maximumSupplyAirTemperature.get, 0.001)
    assert_in_delta(21.0, unit.maximumOutdoorDryBulbTemperatureforSupplementalHeaterOperation, 0.001)
    assert_equal(['SupplyAirFlowRate'] * 3, [unit.supplyAirFlowRateMethodDuringCoolingOperation.to_s, unit.supplyAirFlowRateMethodDuringHeatingOperation.to_s,
                                             unit.supplyAirFlowRateMethodWhenNoCoolingorHeatingisRequired.to_s])

    supplemental = unit.supplementalHeatingCoil.get.to_CoilHeatingElectric.get
    assert_equal("#{zone_name} Supplemental Heating Coil", supplemental.nameString)
    assert_in_delta(1.0, supplemental.efficiency, 0.0001)

    cooling = unit.coolingCoil.get.to_CoilCoolingWaterToAirHeatPumpEquationFit.get
    heating = unit.heatingCoil.get.to_CoilHeatingWaterToAirHeatPumpEquationFit.get
    assert_equal(["#{zone_name} Heat Pump Cooling Coil", "#{zone_name} Heat Pump Heating Coil"], [cooling.nameString, heating.nameString])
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

  def assert_unit_fan(fan, zone_name, pressure_rise = nil, motor_efficiency = nil)
    assert_equal("#{zone_name} Fan", fan.nameString)
    # efficiency of a small fan's impeller, with a motor of the current standard
    assert_in_delta(0.55 * fan.motorEfficiency, fan.fanTotalEfficiency, 0.0001)
    assert_operator(fan.motorEfficiency, :>=, 0.5)
    assert_in_delta(pressure_rise, fan.pressureRise, 0.01) unless pressure_rise.nil?
    assert_in_delta(motor_efficiency, fan.motorEfficiency, 0.0001) unless motor_efficiency.nil?
  end

  # Checks what a test with real EnergyPlus runs left
  #
  # @param zones [Array<String>] the zones with a unit
  # @param unit [Hash] arguments of assert_console_unit; the block gives those that differ from zone to zone
  def assert_replaced_by_console_units(test_name, result, zones, **unit)
    assert_equal('Success', result.value.valueName)
    assert_equal('Replaced existing HVAC system with console water-to-air ground source heat pumps.', result.stepFinalCondition.get)
    model = load_model(model_output_path(test_name))
    zones.each { |name| assert_console_unit(model, name, **unit, **(block_given? ? yield(name) : {})) }
    assert_equal(zones.size, model.getAirLoopHVACUnitarySystems.size)
    assert_ground_source_plant(model, units: zones.size, borefield: borefield_summary(test_name), plant_flow: nil)
    model
  end

  def test_number_of_arguments_and_argument_names
    # Create an instance of the measure
    measure = AddConsoleGSHP.new

    # Make an empty model
    model = OpenStudio::Model::Model.new

    # Get arguments and test that they are what we are expecting
    arguments = measure.arguments(model)
    assert_equal(4, arguments.size)
  end

  def test_pthp
    osm_name = 'PTHP_3B.osm'
    epw_name = 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16.epw'
    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)
    measure = AddConsoleGSHP.new
    args_hash = {}
    argument_map = populate_argument_map(measure, osm_path, args_hash)
    # Apply the measure and check if before/after results are identical
    result = apply_measure_and_run(__method__, measure, argument_map, osm_path, epw_path, run_model: true)
    assert_replaced_by_console_units(__method__, result, zone_names(load_model(osm_path)))
  end

  def test_ptac_electric_heat
    osm_name = 'PTAC_with_electric_coil.osm'
    epw_name = 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16.epw'
    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)
    measure = AddConsoleGSHP.new
    args_hash = {}
    argument_map = populate_argument_map(measure, osm_path, args_hash)
    # Apply the measure and check if before/after results are identical
    result = apply_measure_and_run(__method__, measure, argument_map, osm_path, epw_path, run_model: true)
    assert_replaced_by_console_units(__method__, result, zone_names(load_model(osm_path)))
  end

  # test all applicable system types
  def test_ptac_gas_heat
    osm_name = 'PTAC_with_gas_coil_heat_3B.osm'
    epw_name = 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16.epw'
    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)
    measure = AddConsoleGSHP.new
    args_hash = {}
    argument_map = populate_argument_map(measure, osm_path, args_hash)
    # Apply the measure and check if before/after results are identical
    result = apply_measure_and_run(__method__, measure, argument_map, osm_path, epw_path, run_model: true)
    assert_replaced_by_console_units(__method__, result, zone_names(load_model(osm_path)))
  end

  def test_ptac_gas_boiler
    osm_name = 'PTAC_with_gas_boiler.osm'
    epw_name = 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16.epw'
    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)
    measure = AddConsoleGSHP.new
    args_hash = {}
    argument_map = populate_argument_map(measure, osm_path, args_hash)
    # Apply the measure and check if before/after results are identical
    result = apply_measure_and_run(__method__, measure, argument_map, osm_path, epw_path, run_model: true)
    assert_replaced_by_console_units(__method__, result, zone_names(load_model(osm_path)).grep_v(/Bulk/))
  end

  def test_gas_unit_heaters
    osm_name = 'Unit_heaters.osm'
    epw_name = 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16.epw'
    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)
    measure = AddConsoleGSHP.new
    args_hash = {}
    argument_map = populate_argument_map(measure, osm_path, args_hash)
    # Apply the measure and check if before/after results are identical
    result = apply_measure_and_run(__method__, measure, argument_map, osm_path, epw_path, run_model: true)
    assert_replaced_by_console_units(__method__, result, zone_names(load_model(osm_path)).grep_v(/Bulk/), fan: SMALL_FAN[0, 1])
  end

  def test_baseboard_electric
    osm_name = 'Baseboard_electric.osm'
    epw_name = 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16.epw'
    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)
    measure = AddConsoleGSHP.new
    args_hash = {}
    argument_map = populate_argument_map(measure, osm_path, args_hash)
    # Apply the measure and check if before/after results are identical
    result = apply_measure_and_run(__method__, measure, argument_map, osm_path, epw_path, run_model: true)
    assert_replaced_by_console_units(__method__, result, zone_names(load_model(osm_path)).grep_v(/Bulk/), fan: SMALL_FAN[0, 1])
  end

  def test_residential_ac
    osm_name = 'Residential_AC.osm'
    epw_name = 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16.epw'
    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)
    measure = AddConsoleGSHP.new
    args_hash = {}
    argument_map = populate_argument_map(measure, osm_path, args_hash)
    # Apply the measure and check if before/after results are identical
    result = apply_measure_and_run(__method__, measure, argument_map, osm_path, epw_path, run_model: true)
    before = load_model(osm_path)
    schedules = before.getAirLoopHVACs.to_h { |loop| [loop.thermalZones.first.nameString, loop.availabilitySchedule.nameString] }
    assert_replaced_by_console_units(__method__, result, zone_names(before)) { |zone| { operation: schedules[zone], availability: schedules[zone], managers: 1, fan: SMALL_FAN[0, 1] } }
  end

  # test a few non-applicable system types
  def test_direct_evap_coolers_baseboard_gas_boiler
    osm_name = 'Direct_evap_coolers_boiler.osm'
    epw_name = 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16.epw'
    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)
    measure = AddConsoleGSHP.new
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
    measure = AddConsoleGSHP.new
    args_hash = {}
    argument_map = populate_argument_map(measure, osm_path, args_hash)
    # Apply the measure and check if before/after results are identical
    result = apply_measure_and_run(__method__, measure, argument_map, osm_path, epw_path, run_model: true)
    assert_equal('NA', result.value.valueName)
  end

  def test_pvav_gas_heat_electric_reheat
    osm_name = 'PVAV_gas_heat_electric_reheat.osm'
    epw_name = 'NY_New_York_John_F_Ke_744860_16.epw'
    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)
    measure = AddConsoleGSHP.new
    args_hash = {}
    argument_map = populate_argument_map(measure, osm_path, args_hash)
    # Apply the measure and check if before/after results are identical
    result = apply_measure_and_run(__method__, measure, argument_map, osm_path, epw_path, run_model: true)
    assert_equal('NA', result.value.valueName)
  end

  # A zone exhaust fan stays, marked fully balanced, so the console unit's outdoor air system does not make up the
  # exhaust: the PTHP baseline has no outdoor air system, so EnergyPlus never makes it up there either. Apply only.
  def test_pthp_exhaust_fan_balanced
    osm_path = model_input_path('PTHP_3B.osm')
    epw_path = epw_input_path('CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16.epw')
    model = load_model(osm_path)
    zone = model.getThermalZones.find { |z| z.equipment.any? { |e| e.to_ZoneHVACPackagedTerminalHeatPump.is_initialized } }
    refute_nil(zone, 'the test model has no PTHP zone')
    fan = OpenStudio::Model::FanZoneExhaust.new(model)
    fan.setName('Test Restroom Exhaust Fan')
    fan.setMaximumFlowRate(0.02)
    fan.addToThermalZone(zone)
    measure = AddConsoleGSHP.new
    argument_map = populate_argument_map(measure, osm_path, {})
    result = apply_measure_and_run(__method__, measure, argument_map, osm_path, epw_path, run_model: false, model: model)
    assert_equal('Success', result.value.valueName)

    applied = load_model(model_output_path(__method__))
    exhaust = applied.getFanZoneExhaustByName('Test Restroom Exhaust Fan')
    assert(exhaust.is_initialized, 'the measure removed the zone exhaust fan')
    schedule = exhaust.get.balancedExhaustFractionSchedule
    assert(schedule.is_initialized, 'the exhaust fan has no balanced exhaust fraction schedule')
    assert_equal(applied.alwaysOnDiscreteSchedule.name.get, schedule.get.name.get)
    thermal_zone = exhaust.get.thermalZone.get
    assert(thermal_zone.airLoopHVAC.is_initialized && thermal_zone.airLoopHVAC.get.airLoopHVACOutdoorAirSystem.is_initialized,
           'the exhaust zone has no console unit air loop with an outdoor air system')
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

  # a zone on an air loop with outdoor air
  def single_zone_air_loop_model
    model = OpenStudio::Model::Model.new
    zone = zone_with_floor(model, 'Zone 1')
    air_loop = OpenStudio::Model::AirLoopHVAC.new(model)
    OpenStudio::Model::AirLoopHVACOutdoorAirSystem.new(model, OpenStudio::Model::ControllerOutdoorAir.new(model)).addToNode(air_loop.supplyInletNode)
    air_loop.addBranchForZone(zone, OpenStudio::Model::AirTerminalSingleDuctConstantVolumeNoReheat.new(model, model.alwaysOnDiscreteSchedule))
    [model, zone, air_loop]
  end

  def test_models_the_measure_leaves_alone
    screens = {
      'already contains a GroundHeatExchanger:Vertical' => ->(model, _, _) { OpenStudio::Model::GroundHeatExchangerVertical.new(model) },
      'made up of non-applicable space types' => lambda { |model, zone, air_loop|
        air_loop.remove
        # one zone without equipment, and one of each kind that keeps its heaters
        ['Bulk', 'Entry', 'WarehouseUnCond'].each do |name|
          heated = zone_with_floor(model, "Zone #{name} 1")
          OpenStudio::Model::ZoneHVACBaseboardConvectiveElectric.new(model).addToThermalZone(heated)
        end
        assert_empty(zone.equipment)
      },
      'direct evaporative coolers' => ->(model, _, air_loop) { OpenStudio::Model::EvaporativeCoolerDirectResearchSpecial.new(model, model.alwaysOnDiscreteSchedule).addToNode(air_loop.supplyOutletNode) },
      'unitary systems' => ->(model, _, air_loop) { OpenStudio::Model::AirLoopHVACUnitarySystem.new(model).addToNode(air_loop.supplyOutletNode) },
      'not compatible with console GSHP' => ->(model, _, air_loop) { OpenStudio::Model::CoilCoolingDXSingleSpeed.new(model).addToNode(air_loop.supplyOutletNode) }
    }
    # the settings of the simulation and the climate zone are not part of the building
    hvac = ->(model) { model.modelObjects.map { |object| object.iddObjectType.valueName }.grep(/AirLoop|AirTerminal|Zone|Coil|Fan|Node|Loop|Controller|GroundHeat|Equip|Setpoint|Sizing_/).grep_v(/ClimateZones/).tally }
    screens.each do |label, screen|
      model, zone, air_loop = single_zone_air_loop_model
      screen.call(model, zone, air_loop)
      before = hvac.call(model)
      result, = apply_with_stubbed_runs(__method__, model)
      assert_equal('NA', result.value.valueName, label)
      assert_includes(result.stepInfo.join, label)
      # the sizes of the building are needed for the fans of the units before it is clear that there are any
      assert_equal(label.include?('already contains') ? [] : ['advanced_rtu_control'], StubbedRuns.runs, label)
      assert_equal(before, hvac.call(model), label)
    end
  end

  # TODO: the plant loops go before the measure looks whether it applies, so a building it leaves alone loses its heating and cooling
  def test_plant_loops_go_from_a_model_that_is_not_compatible
    model, = single_zone_air_loop_model
    ['Hot Water Loop', 'Office Service Water Loop'].each { |name| OpenStudio::Model::PlantLoop.new(model).setName(name) }
    result, = apply_with_stubbed_runs(__method__, model)
    assert_equal('NA', result.value.valueName)
    assert_equal(['Office Service Water Loop'], model.getPlantLoops.map(&:nameString))
  end

  # the units that replace the systems of the zones

  # motor efficiency of the current standard for fans of this size
  MOTOR_EFFICIENCY = 0.855

  # pressure rise (Pa) and motor efficiency of a unit in a building that had no fans to go by
  SMALL_FAN = [330.96, MOTOR_EFFICIENCY].freeze

  # gives a PTAC an on/off fan, the type the measure takes the pressure from
  def on_off_fan(ptac)
    fan = OpenStudio::Model::FanOnOff.new(ptac.model)
    fan.setMaximumFlowRate(FAN_FLOW)
    ptac.setSupplyAirFan(fan)
    fan
  end

  def test_console_units_replace_ptacs
    model = small_ptac_model
    names = zone_names(model)
    assert_equal(3, names.size)
    # fans of different pressure
    fans = model.getZoneHVACPackagedTerminalAirConditioners.to_h { |ptac| [ptac.thermalZone.get.nameString, on_off_fan(ptac)] }
    names.each_with_index { |name, i| fans[name].setPressureRise(300.0 + (10 * i)) }
    # exhaust whose make-up air comes from elsewhere, as before
    exhaust_fan = OpenStudio::Model::FanZoneExhaust.new(model)
    exhaust_fan.addToThermalZone(model.getThermalZoneByName(names.last).get)
    OpenStudio::Model::PlantLoop.new(model).setName('Hot Water Loop')
    service_loops = model.getPlantLoops.map(&:nameString) - ['Hot Water Loop']
    assert_equal(1, service_loops.size)

    result, = apply_with_stubbed_runs(__method__, model)
    assert_equal('Success', result.value.valueName)
    assert_empty(result.stepWarnings)
    assert_equal('Replaced existing HVAC system with console water-to-air ground source heat pumps.', result.stepFinalCondition.get)
    assert_equal(%w[advanced_rtu_control coil_curving_scaling_SR AnnualGHELoadsRun], StubbedRuns.runs)
    assert_empty(model.getZoneHVACPackagedTerminalAirConditioners)
    names.each_with_index { |name, i| assert_console_unit(model, name, fan: [300.0 + (10 * i), 0.8289]) }
    assert_equal(names.size, model.getAirLoopHVACs.size)
    assert_ground_source_plant(model, units: names.size, borefield: borefield_summary(__method__))
    assert_equal(model.alwaysOnDiscreteSchedule, exhaust_fan.balancedExhaustFractionSchedule.get)
    # service hot water stays, other plant loops go
    assert_equal((service_loops + ['Condenser Loop', 'Ground Loop']).sort, model.getPlantLoops.map(&:nameString).sort)
    # the borefield has the g-function GHEDesigner found, at the temperature of the borehole wall
    ghx = only(model.getGroundHeatExchangerVerticals)
    assert_equal([[-8.5, 1.5], [-4.0, 3.25], [1.0, 6.75]], ghx.gFunctions.map { |pair| [pair.lnValue, pair.gValue] })

    # the schedule of the occupied hours is on or off
    schedule = model.getAirLoopHVACUnitarySystems.first.supplyAirFanOperatingModeSchedule.get.to_ScheduleRuleset.get
    values = ([schedule.defaultDaySchedule] + schedule.scheduleRules.map(&:daySchedule)).flat_map { |day| day.values.to_a }.uniq.sort
    assert_equal([0.0, 1.0], values)
  end

  # TODO: a zone whose unit has another type of fan than an on/off fan gets a fan with the defaults of OpenStudio when
  # any other zone has an on/off fan; the pressure and efficiency of a small fan are only set when no zone has one
  def test_zones_with_and_without_a_fan_to_go_by
    model = small_ptac_model
    first, *others = zone_names(model)
    with_fan, without = model.getZoneHVACPackagedTerminalAirConditioners.partition { |unit| unit.thermalZone.get.nameString != first }
    with_fan.each { |ptac| on_off_fan(ptac) }
    assert_equal(['OS_Fan_ConstantVolume'], without.map { |ptac| ptac.supplyAirFan.iddObjectType.valueName })
    result, = apply_with_stubbed_runs(__method__, model)
    assert_equal('Success', result.value.valueName)
    defaults = OpenStudio::Model::FanOnOff.new(OpenStudio::Model::Model.new)
    fan = model.getFanOnOffByName("#{first} Fan").get
    assert_equal([defaults.pressureRise, defaults.fanTotalEfficiency, defaults.motorEfficiency], [fan.pressureRise, fan.fanTotalEfficiency, fan.motorEfficiency])
    others.each { |name| assert_console_unit(model, name) }

    model = small_ptac_model
    apply_with_stubbed_runs(__method__, model)
    zone_names(model).each { |name| assert_console_unit(model, name, fan: SMALL_FAN) }
  end

  # Zones with baseboards or unit heaters keep them in a building with PTACs or PTHPs; zones without equipment stay without
  def test_zones_that_get_no_unit
    model = load_model(model_input_path('PTHP_3B.osm'))
    unconditioned, electric, unit_heater, bulk, entry, exhaust_only, conditioned, *others = zone_names(model)
    zone = ->(name) { model.getThermalZoneByName(name).get }
    # the rest goes, to keep the test short
    others.each { |name| zone.call(name).remove }
    [unconditioned, electric, unit_heater].each { |name| zone.call(name).equipment.each(&:remove) }
    OpenStudio::Model::ZoneHVACBaseboardConvectiveElectric.new(model).addToThermalZone(zone.call(electric))
    OpenStudio::Model::ZoneHVACUnitHeater.new(model, model.alwaysOnDiscreteSchedule, OpenStudio::Model::FanConstantVolume.new(model), OpenStudio::Model::CoilHeatingGas.new(model))
                                         .addToThermalZone(zone.call(unit_heater))
    exhaust_fan = OpenStudio::Model::FanZoneExhaust.new(model)
    exhaust_fan.addToThermalZone(zone.call(exhaust_only))
    { bulk => 'Zone Bulk 1', entry => 'Zone Entry 1', exhaust_only => 'Zone Entry 2' }.each { |name, new_name| zone.call(name).setName(new_name) }

    result, = apply_with_stubbed_runs(__method__, model)
    assert_equal('Success', result.value.valueName)
    assert_console_unit(model, conditioned)
    assert_equal(1, model.getAirLoopHVACs.size)
    assert_ground_source_plant(model, units: 1, borefield: borefield_summary(__method__))
    equipment = ->(name) { equipment_types(zone.call(name).equipment) }
    assert_empty(equipment.call(unconditioned))
    assert_includes(result.stepInfo, "Thermal zone #{unconditioned} was unconditioned in the baseline, and will not receive a packaged GHP.")
    assert_equal(['OS_ZoneHVAC_Baseboard_Convective_Electric'], equipment.call(electric))
    assert_equal(['OS_ZoneHVAC_UnitHeater'], equipment.call(unit_heater))
    # a storage or entry zone with a unit gets a baseboard in its place
    ['Zone Bulk 1', 'Zone Entry 1'].each { |name| assert_new_baseboard(model, name) }
    # TODO: but none when the zone has an exhaust fan, so it has no heat any more
    assert_equal(['OS_Fan_ZoneExhaust'], equipment.call('Zone Entry 2'))
    assert(exhaust_fan.balancedExhaustFractionSchedule.empty?)
  end

  def assert_new_baseboard(model, zone_name)
    baseboard = only(model.getThermalZoneByName(zone_name).get.equipment.to_a).to_ZoneHVACBaseboardConvectiveElectric.get
    assert_equal("#{zone_name} Electric Baseboard", baseboard.nameString)
    assert_equal([1.0, model.alwaysOnDiscreteSchedule], [baseboard.efficiency, baseboard.availabilitySchedule])
    assert(baseboard.isNominalCapacityAutosized)
  end

  # Buildings with heaters only, or with PTACs and hot water baseboards. The storage zones get electric baseboards.
  def test_console_units_replace_heaters
    ['Unit_heaters.osm', 'Baseboard_electric.osm', 'PTAC_with_gas_boiler.osm'].each do |osm_name|
      model = load_model(model_input_path(osm_name))
      bulk, others = zone_names(model).partition { |name| name.include?('Bulk') }
      assert_equal([6, 7], [bulk.size, others.size])
      # a few of each are enough
      (bulk.drop(2) + others.drop(2)).each { |name| model.getThermalZoneByName(name).get.remove }
      result, = apply_with_stubbed_runs(__method__, model)
      assert_equal('Success', result.value.valueName, osm_name)
      others.first(2).each { |name| assert_console_unit(model, name, fan: osm_name.start_with?('PTAC') ? nil : SMALL_FAN) }
      bulk.first(2).each { |name| assert_new_baseboard(model, name) }
      assert_empty(model.getZoneHVACUnitHeaters.to_a + model.getZoneHVACBaseboardConvectiveWaters.to_a)
      assert_equal(2, model.getZoneHVACBaseboardConvectiveElectrics.size)
      assert_ground_source_plant(model, units: 2, borefield: borefield_summary(__method__))
      assert_equal(['Condenser Loop', 'Ground Loop'], model.getPlantLoops.map(&:nameString).sort)
    end
  end

  # Residential split systems have no outdoor air. Their units take over when they run, and what turns them on at night.
  def test_console_units_replace_residential_systems
    model = small_residential_model
    first, second, third = zone_names(model)
    loops = model.getAirLoopHVACs.to_h { |loop| [loop.thermalZones.first.nameString, loop] }
    schedules = loops.transform_values { |loop| loop.availabilitySchedule.nameString }
    always = OpenStudio::Model::ScheduleConstant.new(model)
    always.setValue(1.0)
    loops[third].setAvailabilitySchedule(always)
    schedules[third] = always.nameString
    applicability = OpenStudio::Model::ScheduleConstant.new(model)

    night_cycle = loops[first].availabilityManagers.first.to_AvailabilityManagerNightCycle.get
    night_cycle.setApplicabilitySchedule(applicability)
    night_cycle.setControlType('CycleOnAnyZoneFansOnly')
    night_cycle.setThermostatTolerance(1.5)
    night_cycle.setCyclingRunTimeControlType('FixedRunTime')
    night_cycle.setCyclingRunTime(1800)
    night_cycle = loops[second].availabilityManagers.first.to_AvailabilityManagerNightCycle.get
    night_cycle.setControlType('CycleOnAnyCoolingOrHeatingZone')
    night_cycle.setCoolingControlThermalZones(loops[second].thermalZones)
    night_cycle.setHeatingControlThermalZones(model.getThermalZones.select { |zone| zone.nameString == first })
    night_cycle.setHeatingZoneFansOnlyThermalZones(loops[second].thermalZones)
    optimum_start = OpenStudio::Model::AvailabilityManagerOptimumStart.new(model)
    optimum_start.setApplicabilitySchedule(applicability)
    optimum_start.setControlType('ControlZone')
    optimum_start.setControlZone(loops[second].thermalZones.first)
    optimum_start.setMaximumValueforOptimumStartTime(5.0)
    optimum_start.setControlAlgorithm('ConstantTemperatureGradient')
    optimum_start.setConstantTemperatureGradientduringCooling(3.1)
    optimum_start.setConstantTemperatureGradientduringHeating(2.1)
    optimum_start.setInitialTemperatureGradientduringCooling(1.1)
    optimum_start.setInitialTemperatureGradientduringHeating(1.2)
    optimum_start.setConstantStartTime(1.3)
    optimum_start.setNumberofPreviousDays(4)
    loops[second].addAvailabilityManager(optimum_start)
    loops[third].availabilityManagers.each(&:remove)
    loops[third].addAvailabilityManager(OpenStudio::Model::AvailabilityManagerLowTemperatureTurnOn.new(model))
    exhaust_fan = OpenStudio::Model::FanZoneExhaust.new(model)
    exhaust_fan.setMaximumFlowRate(0.05)
    exhaust_fan.addToThermalZone(model.getThermalZoneByName(first).get)

    result, = apply_with_stubbed_runs(__method__, model)
    assert_equal('Success', result.value.valueName)
    assert_includes(only_message(result.stepWarnings), 'is not carried over to the console GSHP loop')
    # the exhaust of the zone is not part of its system
    assert_equal([exhaust_fan], model.getFanZoneExhausts.to_a)
    assert_equal([first, 0.05], [exhaust_fan.thermalZone.get.nameString, exhaust_fan.maximumFlowRate.get])
    assert_equal(3, model.getAirLoopHVACs.size)
    # occupied hours are those of the residential system; a schedule without rules has none
    assert_console_unit(model, first, operation: schedules[first], availability: schedules[first], fan: SMALL_FAN, managers: 1)
    assert_console_unit(model, second, operation: schedules[second], availability: schedules[second], fan: SMALL_FAN, managers: 2)
    assert_console_unit(model, third, availability: schedules[third], fan: SMALL_FAN)
    assert_ground_source_plant(model, units: 3, borefield: borefield_summary(__method__))

    loops = model.getAirLoopHVACs.to_h { |loop| [loop.thermalZones.first.nameString, loop] }
    # the fans of terminals are the fans of the units now
    night_cycle = only(loops[first].availabilityManagers).to_AvailabilityManagerNightCycle.get
    assert_equal(['CycleOnAny', 1.5, 'FixedRunTime', 1800.0, applicability],
                 [night_cycle.controlType, night_cycle.thermostatTolerance, night_cycle.cyclingRunTimeControlType, night_cycle.cyclingRunTime, night_cycle.applicabilitySchedule])
    night_cycle = loops[second].availabilityManagers.first.to_AvailabilityManagerNightCycle.get
    zones = ->(list) { list.map(&:nameString) }
    assert_equal('CycleOnAnyCoolingOrHeatingZone', night_cycle.controlType)
    assert_equal([[second], [second], []], [zones.call(night_cycle.coolingControlThermalZones), zones.call(night_cycle.heatingControlThermalZones), zones.call(night_cycle.heatingZoneFansOnlyThermalZones)])
    start = loops[second].availabilityManagers.last.to_AvailabilityManagerOptimumStart.get
    assert_equal([applicability, 'ControlZone', second, 5.0, 'ConstantTemperatureGradient', 3.1, 2.1, 1.1, 1.2, 1.3, 4],
                 [start.applicabilitySchedule, start.controlType, start.controlZone.get.nameString, start.maximumValueforOptimumStartTime, start.controlAlgorithm, start.constantTemperatureGradientduringCooling,
                  start.constantTemperatureGradientduringHeating, start.initialTemperatureGradientduringCooling, start.initialTemperatureGradientduringHeating, start.constantStartTime, start.numberofPreviousDays])
  end

  # A residential system next to an air loop with outdoor air, which stays
  def test_other_air_loops_stay
    model = small_residential_model
    first, second, third = zone_names(model)
    doas = OpenStudio::Model::AirLoopHVAC.new(model)
    doas.setName('DOAS')
    OpenStudio::Model::AirLoopHVACOutdoorAirSystem.new(model, OpenStudio::Model::ControllerOutdoorAir.new(model)).addToNode(doas.supplyInletNode)
    # one zone has both, one only the DOAS
    model.getThermalZoneByName(second).get.airLoopHVAC.get.remove
    [first, second].each do |name|
      doas.multiAddBranchForZone(model.getThermalZoneByName(name).get, OpenStudio::Model::AirTerminalSingleDuctConstantVolumeNoReheat.new(model, model.alwaysOnDiscreteSchedule).to_HVACComponent.get)
    end
    schedule = model.getThermalZoneByName(third).get.airLoopHVAC.get.availabilitySchedule.nameString
    result, = apply_with_stubbed_runs(__method__, model)
    assert_equal('Success', result.value.valueName)
    assert_console_unit(model, third, operation: schedule, availability: schedule, managers: 1)
    # a zone keeps its place on the DOAS beside the new unit
    loops = [first, second].to_h { |name| [name, model.getThermalZoneByName(name).get.airLoopHVACs.map(&:nameString).sort] }
    assert_equal([first, second].to_h { |name| [name, ['DOAS', "#{name} Air Loop"].sort] }, loops)
    # TODO: the first zone loses its terminal on the DOAS with the equipment of its residential system; this should be 2
    assert_equal(1, equipment_types(doas.demandComponents).count('OS_AirTerminal_SingleDuct_ConstantVolume_NoReheat'))
    assert_ground_source_plant(model, units: 3, borefield: borefield_summary(__method__))
  end

  # A name that is taken is no reason to stop: OpenStudio puts a number after the new one
  def test_names_that_are_taken
    model = small_ptac_model
    first, second, third = zone_names(model)
    ['Condenser Loop', 'Ground Loop'].product(%w[High Low]).each do |loop, end_of_range|
      schedule = OpenStudio::Model::ScheduleConstant.new(model)
      schedule.setName("#{loop} #{end_of_range} Temp Schedule")
      schedule.setValue(99.0)
    end
    { OpenStudio::Model::ScheduleConstant => ['Preheat Coil Temp Schedule', "#{first} Occ Sch"],
      OpenStudio::Model::CoilHeatingElectric => ['Electric Preheat Coil', "#{first} Supplemental Heating Coil"],
      OpenStudio::Model::FanOnOff => ["#{first} Fan"],
      OpenStudio::Model::PumpVariableSpeed => ['Ground loop circulation pump', 'Condenser loop circulation pump'],
      OpenStudio::Model::HeatExchangerFluidToFluid => ['HX for heat pump'],
      OpenStudio::Model::CoilCoolingWaterToAirHeatPumpEquationFit => ["#{first} Heat Pump Cooling Coil"],
      OpenStudio::Model::CoilHeatingWaterToAirHeatPumpEquationFit => ["#{first} Heat Pump Heating Coil"],
      OpenStudio::Model::SetpointManagerSingleZoneReheat => ['HP Supply Temp Setpoint Manager'],
      OpenStudio::Model::AirTerminalSingleDuctVAVHeatAndCoolNoReheat => ["#{first} Air Loop Diffuser"],
      # the tables of another measure, for example
      OpenStudio::Model::TableLookup => %w[table_lookup_tot_clg_cap table_lookup_htg_pow] }.each do |type, names|
      names.each { |name| type.new(model).setName(name) }
    end
    result, = apply_with_stubbed_runs(__method__, model)
    assert_equal('Success', result.value.valueName)
    [second, third].each { |name| assert_console_unit(model, name) }
    air_loop = model.getAirLoopHVACByName("#{first} Air Loop").get
    unit = only(air_loop.supplyComponents(OpenStudio::Model::AirLoopHVACUnitarySystem.iddObjectType)).to_AirLoopHVACUnitarySystem.get
    assert_equal(["#{first} Fan 1", "#{first} Heat Pump Cooling Coil 1", "#{first} Heat Pump Heating Coil 1", "#{first} Supplemental Heating Coil 1"],
                 [unit.supplyFan, unit.coolingCoil, unit.heatingCoil, unit.supplementalHeatingCoil].map { |part| part.get.nameString })
    assert_equal("#{first} Air Loop Diffuser 1", only(air_loop.thermalZones).airLoopHVACTerminal.get.nameString)
    assert_equal(["#{first} Occ Sch 1"] * 2, [unit.supplyAirFanOperatingModeSchedule.get.nameString, air_loop.airLoopHVACOutdoorAirSystem.get.getControllerOutdoorAir.minimumOutdoorAirSchedule.get.nameString])
    # the setpoints are those of the measure, not those of the schedules with its names
    { 'Condenser Loop' => [4.44, 29.44], 'Ground Loop' => [12.78, 24.0] }.each do |name, range|
      manager = only(plant_loop(model, name).supplyOutletNode.setpointManagers).to_SetpointManagerScheduledDualSetpoint.get
      assert_equal(range, [manager.lowSetpointSchedule, manager.highSetpointSchedule].map { |schedule| schedule.get.to_ScheduleConstant.get.value })
    end
    preheat = only(air_loop.supplyComponents(OpenStudio::Model::CoilHeatingElectric.iddObjectType)).to_CoilHeatingElectric.get
    manager = only(preheat.outletModelObject.get.to_Node.get.setpointManagers).to_SetpointManagerScheduled.get
    assert_in_delta(10.0, manager.schedule.to_ScheduleConstant.get.value, 0.001)
  end

  # The borefield is designed for the loads of the measure's own temperature source where another has its name, on a service
  # water loop, which stays. The measure before it used the HVAC creator looked for the usual name here too, and so
  # would have designed the borefield for the loads of the other source.
  def test_ground_loads_where_the_name_of_the_source_is_taken
    model = small_ptac_model
    name = 'Ground Loop Temperature Source (Ground Heat Exchanger Placeholder)'
    other = OpenStudio::Model::PlantComponentTemperatureSource.new(model)
    other.setName(name)
    service_loop = OpenStudio::Model::PlantLoop.new(model)
    service_loop.setName('Other Service Water Loop')
    service_loop.addSupplyBranchForComponent(other)
    sources = nil
    sizes = lambda do |sized, run|
      sources = sized.getPlantComponentTemperatureSources.map(&:nameString).sort
      unit_sizes(sized, run)
    end
    loads = Array.new(8760) { |i| (i % 3 * 1000.0) - 500.0 }
    result, ghedesigner = apply_with_stubbed_runs(__method__, model, sizes: sizes, loads: loads)
    assert_equal('Success', result.value.valueName)
    assert_equal([name, "#{name} 1"], sources)
    assert_equal([loads], ghedesigner.inputs.map { |input| input['loads']['ground_loads'] })
    # the borefield takes the place of the measure's source, not of the other
    assert_equal(other, only(model.getPlantComponentTemperatureSources))
    assert_equal(service_loop, other.plantLoop.get)
    other.remove
    assert_ground_source_plant(model, units: 3, borefield: borefield_summary(__method__))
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
    model = small_residential_model
    add_earlier_ground_source_plant(model)
    result, ghedesigner = apply_with_stubbed_runs(__method__, model)
    assert_equal('Success', result.value.valueName)
    assert_equal(1, ghedesigner.inputs.size)
    schedules = model.getAirLoopHVACs.to_h { |loop| [loop.thermalZones.first.nameString, loop.availabilitySchedule.nameString] }
    zone_names(model).each { |name| assert_console_unit(model, name, operation: schedules[name], availability: schedules[name], fan: SMALL_FAN, managers: 1) }
    # the loops of the hydronic measure went with the other plant loops, so that those of this one have the usual names
    assert_equal(['Condenser Loop', 'Ground Loop'], model.getPlantLoops.map(&:nameString).grep_v(/Service/).sort)
    assert_equal(1, model.getPlantLoops.map(&:nameString).grep(/Service/).size)
    # TODO: the output variable is there twice
    assert_equal(2, model.getOutputVariables.size)
    model.getOutputVariables.last.remove
    assert_ground_source_plant(model, units: 3, borefield: borefield_summary(__method__))
  end

  def test_with_the_packaged_measure
    model = small_residential_model
    result, = apply_with_stubbed_runs(__method__, model, measure: AddPackagedGSHP.new)
    assert_equal('NA', result.value.valueName)
    result, = apply_with_stubbed_runs(__method__, model)
    assert_equal('Success', result.value.valueName)
    assert_equal(3, model.getAirLoopHVACUnitarySystems.size)
    assert_ground_source_plant(model, units: 3, borefield: borefield_summary(__method__))
    # a second borefield is not for either of them
    [AddPackagedGSHP, AddConsoleGSHP].each do |type|
      result, = apply_with_stubbed_runs(__method__, model, measure: type.new)
      assert_equal('NA', result.value.valueName, type.name)
      assert_empty(StubbedRuns.runs)
    end
  end

  # the borefield

  def test_borefield_is_designed_for_the_ground_loads
    model = small_ptac_model
    model.getBuilding.additionalProperties.setFeature('Soil Conductivity', 1.234)
    model.getBuilding.additionalProperties.setFeature('Undisturbed Ground Temperature', 9.876)
    loads = Array.new(8760) { |i| (i % 3 * 1000.0) - 500.0 }
    # more flow than two boreholes can take at 0.2 L/s each
    result, ghedesigner = apply_with_stubbed_runs(__method__, model, loads: loads, boreholes: 2)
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
    model = small_ptac_model
    ['Soil Conductivity', 'Undisturbed Ground Temperature'].each { |feature| model.getBuilding.additionalProperties.resetFeature(feature) }
    _, ghedesigner = apply_with_stubbed_runs(__method__, model, boreholes: 25)
    defaults = JSON.parse(File.read(File.join(__dir__, '../resources/borefield_defaults.json')))
    assert_equal(1, ghedesigner.inputs.size)
    assert_equal(defaults['soil'], ghedesigner.inputs.first['soil'])
  end

  def test_runs_that_fail
    { 'advanced_rtu_control' => 'Sizing run for Hardsize model failed', 'coil_curving_scaling_SR' => 'Sizing run to scale coil performance data failed', 'AnnualGHELoadsRun' => 'Sizing run failed' }.each do |run, message|
      result, ghedesigner = apply_with_stubbed_runs(__method__, small_ptac_model, fail: run)
      assert_equal('Fail', result.value.valueName, run)
      assert_includes(only_message(result.stepErrors), message)
      assert_empty(ghedesigner.inputs)
    end
    # fans without a size
    result, = apply_with_stubbed_runs(__method__, small_ptac_model, sizes: ->(_, _) { [] })
    assert_equal('Fail', result.value.valueName)
    assert_includes(only_message(result.stepErrors), 'Unable to retrieve maximum air flow for fan')
    # a ground pump without a size
    model = small_ptac_model
    result, = apply_with_stubbed_runs(__method__, model, sizes: ->(sized, run) { unit_sizes(sized, run).reject { |type, *| type.start_with?('P') } })
    assert_equal('Success', result.value.valueName)
    assert_includes(only_message(result.stepWarnings), 'design flow was not sized; its minimum flow stays at zero')
    assert_in_delta(0.0, model.getPumpVariableSpeedByName('Ground loop circulation pump').get.minimumFlowRate, 1e-9)
    # TODO: the building has the units by now, and a temperature source in place of a borefield, so this should be an error
    model = small_ptac_model
    result, = apply_with_stubbed_runs(__method__, model, ghedesigner_succeeds: false)
    assert_equal('NA', result.value.valueName)
    assert(result.stepInfo.any? { |entry| entry.include?('Error running ghedesigner') })
    assert_ground_source_plant(model, units: 3, borefield: nil)
  end

  # Sizes the model brings along make the first sizing run needless
  def test_model_with_results
    model = small_ptac_model
    folder = "#{run_dir(__method__)}_before"
    FileUtils.mkdir_p(folder)
    StubbedRuns.write("#{folder}/eplusout.sql", [], [])
    model.setSqlFile(OpenStudio::SqlFile.new(OpenStudio::Path.new("#{folder}/eplusout.sql")))
    result, = apply_with_stubbed_runs(__method__, model)
    assert_equal('Success', result.value.valueName)
    assert_equal(%w[coil_curving_scaling_SR AnnualGHELoadsRun], StubbedRuns.runs)
  end

  def test_envelope_and_lighting_measures_run_as_asked
    %w[walls roof windows lighting].each do |argument|
      measure = AddConsoleGSHP.new
      called = []
      %w[walls roof windows lighting].each do |name|
        measure.define_singleton_method("call_#{name}") do |model, runner|
          called << [name, model.getZoneHVACPackagedTerminalAirConditioners.size, model.getAirLoopHVACs.size]
          [OpenStudio::Measure::OSRunner.new(OpenStudio::WorkflowJSON.new).result, runner]
        end
      end
      result, = apply_with_stubbed_runs(__method__, small_ptac_model, args: { argument => true }, measure: measure)
      assert_equal('Success', result.value.valueName, argument)
      # after the building's equipment went and before the units come, so that these are sized for the better building
      assert_equal([[argument, 0, 0]], called)
    end
  end
end
