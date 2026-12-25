# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.

# dependencies
require 'fileutils'
require 'minitest/autorun'
require 'openstudio'
require 'openstudio/measure/ShowRunnerOutput'
require 'comstock-typical'
require 'json'
require_relative '../measure'

class ComStockSensitivityReportsTest < Minitest::Test
  def run_dir(test_name)
    # always generate test output in specially named 'output' directory so result files are not made part of the measure
    return "#{__dir__}/output/#{test_name}"
  end

  def model_output_path(test_name)
    return "#{run_dir(test_name)}/out.osm"
  end

  def workspace_path(test_name)
    return "#{run_dir(test_name)}/run/in.idf"
  end

  def sql_path(test_name)
    return "#{run_dir(test_name)}/run/eplusout.sql"
  end

  def report_path(test_name)
    return "#{run_dir(test_name)}/reports/eplustbl.html"
  end

  # setup_model: optional block applied to the test model before it is saved and simulated
  # @return [OpenStudio::Measure::OSResult] the measure result (truthy)
  def run_test(test_name, osm_path, epw_path, setup_model: nil)
    # create run directory if it does not exist
    FileUtils.mkdir_p(run_dir(test_name))
    assert(File.exist?(run_dir(test_name)))

    # change into run directory for tests
    start_dir = Dir.pwd
    begin
      Dir.chdir run_dir(test_name)

      # create an instance of the measure
      measure = ComStockSensitivityReports.new

      # create an instance of a runner
      runner = OpenStudio::Measure::OSRunner.new(OpenStudio::WorkflowJSON.new)

      # Load the input model to set up runner, this will happen automatically when measure is run in PAT or OpenStudio
      translator = OpenStudio::OSVersion::VersionTranslator.new
      model = translator.loadModel(osm_path)
      assert(model.is_initialized)
      model = model.get
      runner.setLastOpenStudioModel(model)

      # get arguments
      arguments = measure.arguments
      argument_map = OpenStudio::Measure.convertOSArgumentVectorToMap(arguments)

      # get the energyplus output requests, this will be done automatically by OS App and PAT
      idf_output_requests = measure.energyPlusOutputRequests(runner, argument_map)

      # convert output requests to OSM for testing, OS App and PAT will add these to the E+ Idf
      workspace = OpenStudio::Workspace.new('Draft'.to_StrictnessLevel, 'EnergyPlus'.to_IddFileType)
      workspace.addObjects(idf_output_requests)
      rt = OpenStudio::EnergyPlus::ReverseTranslator.new
      request_model = rt.translateWorkspace(workspace)

      # load the test model and add output requests
      translator = OpenStudio::OSVersion::VersionTranslator.new
      model = translator.loadModel(OpenStudio::Path.new(osm_path))
      assert(!model.empty?)
      model = model.get
      model.addObjects(request_model.objects)
      setup_model&.call(model)
      model.save(model_output_path(test_name), true)

      # set model weather file
      assert(File.exist?(epw_path))
      epw_file = OpenStudio::EpwFile.new(OpenStudio::Path.new(epw_path))
      OpenStudio::Model::WeatherFile.setWeatherFile(model, epw_file)
      assert(model.weatherFile.is_initialized)

      # run the simulation if necessary
      unless File.exist?(sql_path(test_name))
        puts "\nRUNNING ANNUAL RUN FOR #{test_name}..."

        std = Standard.build('90.1-2013')
        std.model_run_simulation_and_log_errors(model, run_dir(test_name))
      end
      assert(File.exist?(model_output_path(test_name)))
      assert(File.exist?(sql_path(test_name)))

      # set up runner, this will happen automatically when measure is run in PAT or OpenStudio
      runner.setLastOpenStudioModelPath(OpenStudio::Path.new(model_output_path(test_name)))
      runner.setLastEnergyPlusWorkspacePath(OpenStudio::Path.new(workspace_path(test_name)))
      runner.setLastEpwFilePath(epw_path)
      runner.setLastEnergyPlusSqlFilePath(OpenStudio::Path.new(sql_path(test_name)))

      # delete the output if it exists

      FileUtils.rm_f(report_path(test_name))

      assert(!File.exist?(report_path(test_name)))

      # run the measure
      puts "\nRUNNING MEASURE RUN FOR #{test_name}..."
      measure.run(runner, argument_map)
      result = runner.result
      show_output(result)

      # log result to file for comparisons
      values = result.stepValues.map(&:string)
      File.write("#{run_dir(test_name)}/output.txt", "[\n#{values.join(',').strip}\n]")

      assert_equal('Success', result.value.valueName)
    ensure
      # change back directory
      Dir.chdir(start_dir)
    end

    return result
  end

  def test_number_of_arguments_and_argument_names
    # this test ensures that the current test is matched to the measure inputs
    puts "\n######\nTEST:#{__method__}\n######\n"

    # create an instance of the measure
    measure = ComStockSensitivityReports.new

    # get arguments and test that they are what we are expecting
    arguments = measure.arguments
    assert_equal(0, arguments.size)
  end

  def test_bldg25
    # retail_resforcedair
    puts "\n######\nTEST:#{__method__}\n######\n"
    osm_path = "#{__dir__}/bldg0000025.osm"
    epw_path = "#{__dir__}/USA_MI_Detroit.City.725375_2012.epw"
    assert(run_test(__method__, osm_path, epw_path))
  end

  def test_bldg31
    # quick_service_restaurant_pthp
    puts "\n######\nTEST:#{__method__}\n######\n"
    osm_path = "#{__dir__}/bldg0000031.osm"
    epw_path = "#{__dir__}/USA_OH_Toledo.Express.725360_2012.epw"
    assert(run_test(__method__, osm_path, epw_path))
  end

  def test_bldg43
    # warehouse_baseboardelec
    puts "\n######\nTEST:#{__method__}\n######\n"
    osm_path = "#{__dir__}/bldg0000043.osm"
    epw_path = "#{__dir__}/USA_NV_Nellis.Afb.723865_2012.epw"
    assert(run_test(__method__, osm_path, epw_path))
  end

  def test_bldg45
    # stripmall_windowac
    puts "\n######\nTEST:#{__method__}\n######\n"
    osm_path = "#{__dir__}/bldg0000045.osm"
    epw_path = "#{__dir__}/USA_TX_San.Marcos.Muni.722539_2012.epw"
    assert(run_test(__method__, osm_path, epw_path))
  end

  def test_bldg53
    # smallhotel_pszac
    puts "\n######\nTEST:#{__method__}\n######\n"
    osm_path = "#{__dir__}/bldg0000053.osm"
    epw_path = "#{__dir__}/USA_MI_Cherry.Capital.726387_2012.epw"
    assert(run_test(__method__, osm_path, epw_path))
  end

  def test_bldg82
    # hospital_vav
    puts "\n######\nTEST:#{__method__}\n######\n"
    osm_path = "#{__dir__}/bldg0000082.osm"
    epw_path = "#{__dir__}/USA_KY_Bowman.Fld.724235_2012.epw"
    assert(run_test(__method__, osm_path, epw_path))
  end

  def test_bldg03
    # smalloffice_pszac
    puts "\n######\nTEST:#{__method__}\n######\n"
    osm_path = "#{__dir__}/bldg0000003.osm"
    epw_path = "#{__dir__}/FortCollins2016.epw"
    assert(run_test(__method__, osm_path, epw_path))
  end

  def test_bldg04
    # retail_pszacnoheat
    puts "\n######\nTEST:#{__method__}\n######\n"
    osm_path = "#{__dir__}/bldg0000004.osm"
    epw_path = "#{__dir__}/FortCollins2016.epw"
    assert(run_test(__method__, osm_path, epw_path))
  end

  def test_fuel_oil_boiler
    # fuel_oil_boiler
    puts "\n######\nTEST:#{__method__}\n######\n"
    osm_path = "#{__dir__}/bldg0000034.osm"
    epw_path = "#{__dir__}/USA_MD_Baltimore-Washington.Intl.AP.724060_TMY3.epw"
    assert(run_test(__method__, osm_path, epw_path))
  end

  # sql file with hourly values for a design day and the annual run period, in the EnergyPlus schema
  # @param annual_values [Hash{Array(String, String) => Array<Double>}] values by [variable, key]
  def create_sql_file(test_name, annual_values)
    FileUtils.mkdir_p(run_dir(test_name))
    path = "#{run_dir(test_name)}/hourly.sql"
    FileUtils.rm_f(path)
    epw_file = OpenStudio::EpwFile.new(OpenStudio::Path.new("#{__dir__}/USA_MI_Detroit.City.725375_2012.epw"))
    sql = OpenStudio::SqlFile.new(OpenStudio::Path.new(path), epw_file, OpenStudio::DateTime.now, OpenStudio::Calendar.new(2012))
    sql.execute('DELETE FROM EnvironmentPeriods')
    sql.execute("INSERT INTO EnvironmentPeriods (EnvironmentPeriodIndex, EnvironmentName) VALUES (1, 'DESIGN DAY'), (2, 'ANNUAL')")
    sql.execute('DELETE FROM ReportDataDictionary')
    sql.execute('DELETE FROM ReportData')
    sql.execute('DELETE FROM Time')
    num_hours = annual_values.values.map(&:size).max
    (0..num_hours).each { |i| sql.execute("INSERT INTO Time (TimeIndex, EnvironmentPeriodIndex) VALUES (#{i + 1}, #{i.zero? ? 1 : 2})") }
    annual_values.each_with_index do |((variable, key), values), i|
      sql.execute("INSERT INTO ReportDataDictionary (ReportDataDictionaryIndex, Name, KeyValue, ReportingFrequency) VALUES (#{i + 1}, '#{variable}', '#{key.gsub("'", "''")}', 'Hourly')")
      # the design day value must not be included in annual results
      [99.0, *values].each_with_index { |value, t| sql.execute("INSERT INTO ReportData (TimeIndex, ReportDataDictionaryIndex, Value) VALUES (#{t + 1}, #{i + 1}, #{value})") }
    end
    return sql
  end

  def output_values(test_name)
    return JSON.parse(File.read("#{run_dir(test_name)}/output.txt")).to_h { |v| [v['name'], v['value']] }
  end

  # hourly output requests as arrays of [key, variable]
  def hourly_requests(model)
    runner = OpenStudio::Measure::OSRunner.new(OpenStudio::WorkflowJSON.new)
    runner.setLastOpenStudioModel(model)
    requests = ComStockSensitivityReports.new.energyPlusOutputRequests(runner, OpenStudio::Measure::OSArgumentMap.new)
    requests = requests.map { |r| (0...r.numFields).map { |i| r.getString(i).to_s } }
    return requests.select { |fields| fields.last.casecmp?('Hourly') }.map { |fields| fields.first(2) }
  end

  def test_average_of_empty_array_is_zero
    measure = ComStockSensitivityReports.new
    assert_equal(0.0, measure.get_average_from_array([]))
    assert_in_delta(2.0, measure.get_average_from_array([1, 2, 3]))
  end

  def test_hourly_outputs_only_requested_where_used
    model = OpenStudio::Model::Model.new
    single_speed = OpenStudio::Model::AirLoopHVACUnitarySystem.new(model)
    single_speed.setName('Single Speed')
    single_speed.setCoolingCoil(OpenStudio::Model::CoilCoolingDXSingleSpeed.new(model))
    two_speed = OpenStudio::Model::AirLoopHVACUnitarySystem.new(model)
    two_speed.setName('Two Speed')
    two_speed.setCoolingCoil(OpenStudio::Model::CoilCoolingDXTwoSpeed.new(model))
    multi_speed = OpenStudio::Model::AirLoopHVACUnitarySystem.new(model)
    multi_speed.setName('Multi (1)')
    multi_speed.setCoolingCoil(OpenStudio::Model::CoilCoolingDXMultiSpeed.new(model))
    multi_speed.setHeatingCoil(OpenStudio::Model::CoilHeatingDXMultiSpeed.new(model))
    { 'CAV Loop' => OpenStudio::Model::FanConstantVolume, 'VAV Loop' => OpenStudio::Model::FanVariableVolume }.each do |name, fan_class|
      air_loop_hvac = OpenStudio::Model::AirLoopHVAC.new(model)
      air_loop_hvac.setName(name)
      fan_class.new(model).addToNode(air_loop_hvac.supplyOutletNode)
    end

    requests = hourly_requests(model).reject { |_key, variable| variable.start_with?('Site') }
    # names with regular expression characters are escaped because EnergyPlus would treat them as a pattern
    expected = [
      ['VAV Loop', 'Air System Mixed Air Mass Flow Rate'],
      ['Two Speed', 'Unitary System Cycling Ratio'],
      ['Two Speed', 'Unitary System Total Cooling Rate'],
      ['Two Speed', 'Unitary System Part Load Ratio'],
      ['Multi \\(1\\)', 'Unitary System DX Coil Cycling Ratio'],
      ['Multi \\(1\\)', 'Unitary System Total Cooling Rate'],
      ['Multi \\(1\\)', 'Unitary System Total Heating Rate'],
      ['Multi \\(1\\)', 'Unitary System Part Load Ratio']
    ]
    assert_equal(expected.sort, requests.sort)
  end

  def test_output_variable_key
    measure = ComStockSensitivityReports.new
    assert_equal('PSZ-AC 1 100% OA', measure.output_variable_key('PSZ-AC 1 100% OA'))
    assert_equal('RTU \\(1\\) \\[a\\]', measure.output_variable_key('RTU (1) [a]'))
  end

  def test_timeseries_aggregate
    measure = ComStockSensitivityReports.new
    sql = create_sql_file(__method__, { ['Air System Mixed Air Mass Flow Rate', "BOB'S LOOP"] => [0.0, 2.0, 4.0], ['Site Outdoor Air Drybulb Temperature', 'Environment'] => [1.0, 2.0, 3.0] })

    # keys are matched regardless of case
    flow = measure.get_timeseries_index(sql, 'Hourly', 'Air System Mixed Air Mass Flow Rate', "Bob's Loop")
    refute_nil(flow)
    refute_nil(measure.get_timeseries_index(sql, 'Hourly', 'Site Outdoor Air Drybulb Temperature', 'Environment'))
    assert_nil(measure.get_timeseries_index(sql, 'Hourly', 'Air System Mixed Air Mass Flow Rate', 'Other Loop'))

    assert_in_delta(3.0, measure.get_timeseries_aggregate(sql, 'ANNUAL', { flow: flow }, 'AVG(flow)', 'flow <> 0'), 1e-9)
    assert_nil(measure.get_timeseries_aggregate(sql, 'ANNUAL', { flow: flow }, 'AVG(flow)', 'flow > 1000'))
  ensure
    sql&.close
  end

  def test_unitary_system_cycling_averages
    measure = ComStockSensitivityReports.new
    runner = OpenStudio::Measure::OSRunner.new(OpenStudio::WorkflowJSON.new)
    model = OpenStudio::Model::Model.new
    # part load fraction = 0.8 + 0.2 * part load ratio
    curve = OpenStudio::Model::CurveLinear.new(model)
    curve.setCoefficient1Constant(0.8)
    curve.setCoefficient2x(0.2)
    cycling_ratio = 'Unitary System DX Coil Cycling Ratio'
    cooling_rate = 'Unitary System Total Cooling Rate'
    part_load_ratio = 'Unitary System Part Load Ratio'
    timeseries = {
      [cycling_ratio, 'RUNS'] => [0.9, 0.2, 0.4], [cooling_rate, 'RUNS'] => [0.0, 100.0, 200.0], [part_load_ratio, 'RUNS'] => [0.9, 0.5, 1.0],
      [cycling_ratio, 'NEVER RUNS'] => [0.0, 0.0, 0.0], [cooling_rate, 'NEVER RUNS'] => [0.0, 0.0, 0.0], [part_load_ratio, 'NEVER RUNS'] => [0.0, 0.0, 0.0],
      [cycling_ratio, 'NOT REPORTED'] => [0.9, 0.2, 0.4]
    }
    sql = create_sql_file(__method__, timeseries)
    averages = lambda do |name|
      unitary_system = OpenStudio::Model::AirLoopHVACUnitarySystem.new(model)
      unitary_system.setName(name)
      measure.get_unitary_system_cycling_averages(runner, sql, 'ANNUAL', unitary_system, cycling_ratio, cooling_rate, curve)
    end

    # only hours with cooling are included
    avg_cycling_ratio, avg_excess_electricity_pcnt = averages.call('Runs')
    assert_in_delta(0.3, avg_cycling_ratio, 1e-9)
    assert_in_delta(5.0, avg_excess_electricity_pcnt, 1e-9)
    # a system that never cools has no average, rather than NaN
    assert_nil(averages.call('Never Runs'))
    # missing timeseries are skipped rather than raising
    assert_nil(averages.call('Not Reported'))
  ensure
    sql&.close
  end

  def test_propane_boiler
    # propane_boiler
    puts "\n######\nTEST:#{__method__}\n######\n"
    osm_path = "#{__dir__}/bldg0000090.osm"
    epw_path = "#{__dir__}/USA_NV_Nellis.Afb.723865_2012.epw"
    assert(run_test(__method__, osm_path, epw_path))
  end

  def test_vrf
    # vrf
    puts "\n######\nTEST:#{__method__}\n######\n"
    osm_path = "#{__dir__}/bldg0146294.osm"
    epw_path = "#{__dir__}/USA_MD_Baltimore-Washington.Intl.AP.724060_TMY3.epw"
    assert(run_test(__method__, osm_path, epw_path))

    # a capacity averaged over systems can not exceed their combined capacity
    values = output_values(__method__)
    ['indoor_unit_cooling', 'indoor_unit_heating', 'outdoor_unit_cooling', 'outdoor_unit_heating'].each do |type|
      average = values["com_report_hvac_vrf_area_average_#{type}_capacity_w"]
      assert(average.positive?)
      assert_operator(average, :<, values["com_report_hvac_vrf_total_#{type}_capacity_w"])
    end
  end

  def test_multispeed_heat_pump
    # multispeed_heat_pump
    puts "\n######\nTEST:#{__method__}\n######\n"
    osm_path = "#{__dir__}/multispeed_hps.osm"
    epw_path = "#{__dir__}/USA_MI_Detroit.City.725375_2012.epw"
    assert(run_test(__method__, osm_path, epw_path))
  end

  def test_heat_pump_boiler_1
    # heat_pump_boiler_1
    puts "\n######\nTEST:#{__method__}\n######\n"
    osm_path = "#{__dir__}/heat_pump_boiler_1.osm"
    epw_path = "#{__dir__}/USA_MN_Duluth.Intl.AP.727450_TMY.epw"
    assert(run_test(__method__, osm_path, epw_path))
  end

  def test_heat_pump_boiler_2
    # heat_pump_boiler_2
    puts "\n######\nTEST:#{__method__}\n######\n"
    osm_path = "#{__dir__}/heat_pump_boiler_2.osm"
    epw_path = "#{__dir__}/USA_KY_Bowman.Fld.724235_2012.epw"
    assert(run_test(__method__, osm_path, epw_path))
  end

  def test_shw_hpwh
    # shw_hpwh
    puts "\n######\nTEST:#{__method__}\n######\n"
    osm_path = "#{__dir__}/hpwh002.osm"
    epw_path = "#{__dir__}/USA_NV_Nellis.Afb.723865_2012.epw"
    assert(run_test(__method__, osm_path, epw_path))
  end

  def test_ghx_outputs
    # ground_heat_exchanger_outputs
    puts "\n######\nTEST:#{__method__}\n######\n"
    osm_path = "#{__dir__}/ground_heat_exchanger.osm"
    epw_path = "#{__dir__}/USA_MI_Detroit.City.725375_2012.epw"
    assert(run_test(__method__, osm_path, epw_path))
  end

  def test_hp_rtu_gas_backup
    # hp_rtu_gas_backup
    puts "\n######\nTEST:#{__method__}\n######\n"
    osm_path = "#{__dir__}/hp_rtu_gas_backup.osm"
    epw_path = "#{__dir__}/USA_AL_Mobile-Downtown.AP.722235_TMY3.epw"
    result = run_test(__method__, osm_path, epw_path)
    assert(result)

    # the model carries no counts from upgrade_hvac_add_heat_pump_rtu, so each is reported as 0
    values = result.stepValues.to_h { |v| [v.name, v.valueAsVariant.to_s] }
    HPRTU_COUNTS.each_key do |name|
      assert_equal('0', values["com_report_hvac_#{name}"], "#{name} should be reported as 0 when not stored on the building")
    end
  end

  # output names checked for a fuel-burning backup (supplemental) coil, per system type
  BACKUP_FUEL_OUTPUTS = {
    dx: { heat: 'dx_heating_total_supplemental_load_gas_j', fuel: 'dx_heating_total_supplemental_gas_j',
          total_cop: 'dx_heating_average_total_cop', heat_pump_cop: 'dx_heating_average_cop' },
    vrf: { heat: 'vrf_total_heating_supplemental_load_gas_j', fuel: 'vrf_total_heating_supplemental_gas_j',
           total_cop: 'vrf_heating_average_total_cop', heat_pump_cop: 'vrf_heating_average_cop' }
  }.freeze

  # the fuel a backup coil burns (natural gas, propane, or fuel oil) must be counted in the total heating COP:
  # fuel > 0, fuel ~ heat / burner efficiency, and total COP below the heat pump's own COP
  def assert_backup_fuel_counted(result, system, burner_efficiencies)
    refute_empty(burner_efficiencies, 'test model has no backup coils to change')
    assert_equal(1, burner_efficiencies.uniq.size, 'test assumes all backup coils share one burner efficiency')
    values = result.stepValues.to_h { |v| [v.name, v.valueAsVariant.to_s.to_f] }
    value = ->(key) { values["com_report_hvac_#{BACKUP_FUEL_OUTPUTS[system][key]}"] }
    assert_operator(value[:heat], :>, 0.0, 'the backup coils should run in a Duluth winter')
    assert_operator(value[:fuel], :>, 0.0, 'fuel burned by the backup coils is not counted')
    assert_in_delta(value[:heat] / burner_efficiencies.first, value[:fuel], 0.05 * value[:fuel])
    assert_operator(value[:total_cop], :<, value[:heat_pump_cop])
  end

  # hp_rtu_gas_backup.osm in Duluth with every CoilHeatingGas backup switched to fuel_type
  def run_hp_rtu_fuel_backup_test(test_name, fuel_type)
    puts "
######
TEST:#{test_name}
######
"
    burner_efficiencies = []
    set_fuel = lambda do |model|
      model.getCoilHeatingGass.each do |coil|
        assert(coil.setFuelType(fuel_type), "could not set fuel type of '#{coil.name}' to #{fuel_type}")
        burner_efficiencies << coil.gasBurnerEfficiency
      end
    end
    result = run_test(test_name, "#{__dir__}/hp_rtu_gas_backup.osm", "#{__dir__}/USA_MN_Duluth.Intl.AP.727450_TMY.epw",
                      setup_model: set_fuel)
    assert_backup_fuel_counted(result, :dx, burner_efficiencies)
  end

  def test_hp_rtu_propane_backup
    run_hp_rtu_fuel_backup_test(__method__, 'Propane')
  end

  def test_hp_rtu_fuel_oil_backup
    run_hp_rtu_fuel_backup_test(__method__, 'FuelOilNo2')
  end

  # the air loop counts upgrade_hvac_add_heat_pump_rtu stores on the building are reported as they are
  HPRTU_COUNTS = { 'hprtu_air_loops_replaced' => 5, 'hprtu_air_loops_outside_cfm_per_ton' => 4,
                   'hprtu_air_loops_outside_cfm_per_ton_min_oa' => 3, 'hprtu_air_loops_with_removed_stages' => 2,
                   'hprtu_air_loops_with_removed_stages_min_oa' => 1 }.freeze
  def test_hp_rtu_counts_reported
    puts "\n######\nTEST:#{__method__}\n######\n"
    osm_path = "#{__dir__}/hp_rtu_gas_backup.osm"
    epw_path = "#{__dir__}/USA_AL_Mobile-Downtown.AP.722235_TMY3.epw"
    store_counts = lambda do |model|
      HPRTU_COUNTS.each { |name, count| model.getBuilding.additionalProperties.setFeature(name, count) }
    end
    result = run_test(__method__, osm_path, epw_path, setup_model: store_counts)
    assert(result)

    values = result.stepValues.to_h { |v| [v.name, v.valueAsVariant.to_s] }
    HPRTU_COUNTS.each do |name, count|
      assert_equal(count.to_s, values["com_report_hvac_#{name}"], "#{name} reported differently from the value on the building")
    end
  end

  def test_vrf_cold_climate
    # vrf_cold_climate
    puts "\n######\nTEST:#{__method__}\n######\n"
    osm_path = "#{__dir__}/vrf_cold_climate.osm"
    epw_path = "#{__dir__}/USA_MN_Duluth.Intl.AP.727450_TMY.epw"
    assert(run_test(__method__, osm_path, epw_path))
  end

  # vrf_cold_climate.osm with each VRF terminal's backup coil replaced by an 80% efficient propane coil
  def test_vrf_propane_backup
    puts "
######
TEST:#{__method__}
######
"
    burner_efficiencies = []
    use_propane = lambda do |model|
      model.getZoneHVACTerminalUnitVariableRefrigerantFlows.each do |terminal|
        next unless terminal.supplementalHeatingCoil.is_initialized

        backup_coil = OpenStudio::Model::CoilHeatingGas.new(model)
        assert(backup_coil.setFuelType('Propane'), "could not set fuel type of '#{backup_coil.name}' to Propane")
        backup_coil.setGasBurnerEfficiency(0.8)
        terminal.setSupplementalHeatingCoil(backup_coil)
        burner_efficiencies << backup_coil.gasBurnerEfficiency
      end
    end
    result = run_test(__method__, "#{__dir__}/vrf_cold_climate.osm", "#{__dir__}/USA_MN_Duluth.Intl.AP.727450_TMY.epw",
                      setup_model: use_propane)
    assert_backup_fuel_counted(result, :vrf, burner_efficiencies)
  end

  def test_8172d17_0000008
    # 8172d17_0000008
    puts "\n######\nTEST:#{__method__}\n######\n"
    osm_path = "#{__dir__}/8172d17_0000008.osm"
    epw_path = "#{__dir__}/USA_AL_Mobile-Downtown.AP.722235_TMY3.epw"
    assert(run_test(__method__, osm_path, epw_path))
  end

  def test_base_0000008
    # base_0000008
    puts "\n######\nTEST:#{__method__}\n######\n"
    osm_path = "#{__dir__}/base_0000008.osm"
    epw_path = "#{__dir__}/USA_AL_Mobile-Downtown.AP.722235_TMY3.epw"
    assert(run_test(__method__, osm_path, epw_path))
  end

  def test_grocery_store
    # test_grocery_store
    puts "\n######\nTEST:#{__method__}\n######\n"
    osm_path = "#{__dir__}/grocery.osm"
    epw_path = "#{__dir__}/USA_AL_Mobile-Downtown.AP.722235_TMY3.epw"
    assert(run_test(__method__, osm_path, epw_path))
  end

  def test_pump_spec
    # bldg0006100
    puts "\n######\nTEST:#{__method__}\n######\n"
    osm_path = "#{__dir__}/bldg0006100.osm"
    epw_path = "#{__dir__}/USA_AL_Mobile-Downtown.AP.722235_TMY3.epw"
    result = assert(run_test(__method__, osm_path, epw_path))

    output_txt = JSON.parse(File.read("#{run_dir(__method__)}/output.txt"))
    output_txt.each do |output_var|
      puts("### DEBUGGING: output_var = #{output_var['name']} | value = #{output_var['value']}")

      # check values with values from example model
      if output_var['name'] == 'com_report_pump_flow_weighted_avg_motor_efficiency'
        assert_in_delta(0.9086, output_var['value'].to_f, 0.01)
      end
      if output_var['name'] == 'com_report_pump_flow_weighted_avg_motor_efficiency_const_spd'
        assert_in_delta(0.8011, output_var['value'].to_f, 0.01)
      end
      if output_var['name'] == 'com_report_pump_flow_weighted_avg_motor_efficiency_var_spd'
        assert_in_delta(0.9260, output_var['value'].to_f, 0.01)
      end
      if output_var['name'] == 'com_report_pump_count_hvac_const_spd'
        assert_equal(0, output_var['value'])
      end
      if output_var['name'] == 'com_report_pump_count_hvac_var_spd'
        assert_equal(2, output_var['value'])
      end
      if output_var['name'] == 'com_report_pump_count_swh_const_spd'
        assert_equal(1, output_var['value'])
      end
      if output_var['name'] == 'com_report_pump_count_swh_var_spd'
        assert_equal(1, output_var['value'])
      end
    end
  end
end
