# insert your copyright here

require 'openstudio'
require 'openstudio/measure/ShowRunnerOutput'
require 'minitest/autorun'
require 'fileutils'

require_relative '../measure'

class FanStaticPressureResetTest < Minitest::Test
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

  def model_input_path(osm_name)
    # return models_for_tests.select { |x| set[:model] == osm_name }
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

  # applies the measure and then runs the model
  def set_weather_and_apply_measure_and_run(test_name, measure, argument_map, osm_path, epw_path, run_model: false,
                                            model: nil, apply: true, expected_results: 'Success')
    assert(File.exist?(osm_path))
    assert(File.exist?(epw_path))
    ddy_path = "#{epw_path.gsub('.epw', '')}.ddy"

    # create run directory if it does not exist
    FileUtils.mkdir_p(run_dir(test_name)) unless File.exist?(run_dir(test_name))
    assert(File.exist?(run_dir(test_name)))

    # change into run directory for tests
    start_dir = Dir.pwd
    Dir.chdir run_dir(test_name)

    # remove prior runs if they exist
    FileUtils.rm(model_output_path(test_name)) if File.exist?(model_output_path(test_name))
    FileUtils.rm(report_path(test_name)) if File.exist?(report_path(test_name))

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

    # set design days
    if File.exist?(ddy_path)

      # remove all the Design Day objects that are in the file
      model.getObjectsByType('OS:SizingPeriod:DesignDay'.to_IddObjectType).each(&:remove)

      # load ddy
      ddy_model = OpenStudio::EnergyPlus.loadAndTranslateIdf(ddy_path).get

      ddy_model.getDesignDays.sort.each do |d|
        # grab only the ones that matter
        ddy_list = [
          /Htg 99.6. Condns DB/, # Annual heating 99.6%
          /Clg .4. Condns WB=>MDB/, # Annual humidity (for cooling towers and evap coolers)
          /Clg .4. Condns DB=>MWB/, # Annual cooling
          /August .4. Condns DB=>MCWB/, # Monthly cooling DB=>MCWB (to handle solar-gain-driven cooling)
          /September .4. Condns DB=>MCWB/,
          /October .4. Condns DB=>MCWB/
        ]
        ddy_list.each do |ddy_name_regex|
          next unless d.name.get.to_s.match?(ddy_name_regex)

          runner.registerInfo("Adding object #{d.name}")

          # add the object to the existing model
          model.addObject(d.clone)
          break
        end
      end

      # assert
      assert_equal(false, model.getDesignDays.size.zero?)
    end

    if apply
      # run the measure
      puts "\nAPPLYING MEASURE..."
      measure.run(model, runner, argument_map)
      result = runner.result
      result.value.valueName
      assert_equal(expected_results, result.value.valueName)

      # Show the output
      show_output(result)
    end
    model.getOutputControlFiles.setOutputCSV(true)

    # Save model
    model.save(model_output_path(test_name), true)

    if run_model
      puts "\nRUNNING MODEL..."

      std = Standard.build('90.1-2013')
      std.model_run_simulation_and_log_errors(model, run_dir(test_name))

      # Check that the model ran successfully
      assert(File.exist?(sql_path(test_name)))
    end

    # change back directory
    Dir.chdir(start_dir)

    result
  end

  def test_confirm_fan_curve_change
    osm_name = 'SP_reset_measure_Test.osm'
    epw_name = 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16.epw'

    test_name = 'confirm_fan_curve_change'

    puts "\n######\nTEST:#{test_name}\n######\n"

    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)

    # Create an instance of the measure
    measure = FanStaticPressureReset.new

    # Load the model
    model = load_model(osm_path)

    # get arguments
    arguments = measure.arguments(model)
    argument_map = OpenStudio::Measure.convertOSArgumentVectorToMap(arguments)

    # run the measure
    result = set_weather_and_apply_measure_and_run(__method__, measure, argument_map, osm_path, epw_path,
                                                   run_model: false)
    assert_equal('Success', result.value.valueName)
    model = load_model(model_output_path(__method__))

    # Coefficients for fan curve emulating SP reset
    reset_coeff_1 = 0.040759894
    reset_coeff_2 = 0.08804497
    reset_coeff_3 = -0.07292612
    reset_coeff_4 = 0.943739823

    reset_arr = [reset_coeff_1, reset_coeff_2, reset_coeff_3, reset_coeff_4]

    vs_fans = model.getFanVariableVolumes
    assert_equal(1, vs_fans.size)

    vs_fans.each do |fan|
      fan = fan.to_FanVariableVolume.get
      coeff_1 = fan.fanPowerCoefficient1.get
      coeff_2 = fan.fanPowerCoefficient2.get
      coeff_3 = fan.fanPowerCoefficient3.get
      coeff_4 = fan.fanPowerCoefficient4.get
      fan_coeff_arr = [coeff_1, coeff_2, coeff_3, coeff_4]

      print(coeff_1)
      print(coeff_2)
      assert_equal(reset_arr, fan_coeff_arr, 'Fan coefficients do not match expected reset values')
    end
  end

  # Fan power of a fan with static pressure reset, 90.1-2016 Appendix G: power = c1 + c2 x flow + c3 x flow^2 + c4 x flow^3
  RESET_CURVE = [0.040759894, 0.08804497, -0.07292612, 0.943739823].freeze
  # of a fan that rides a discharge damper, which is what a fan has in the test models that do not have the reset
  DAMPER_CURVE = [0.18984763, 0.31447014, 0.49568211, 0.0].freeze

  def fan_curve(fan)
    [fan.fanPowerCoefficient1, fan.fanPowerCoefficient2, fan.fanPowerCoefficient3, fan.fanPowerCoefficient4].map(&:get)
  end

  # Everything about a fan except its first four fan power coefficients
  def rest_of_fan(fan)
    fan.to_s.lines.grep_v(/Fan Power Coefficient [1-4]$/)
  end

  # @return [OpenStudio::Measure::OSResult] what the measure reports
  def apply(model)
    runner = OpenStudio::Measure::OSRunner.new(OpenStudio::WorkflowJSON.new)
    @returned = FanStaticPressureReset.new.run(model, runner, OpenStudio::Measure::OSArgumentMap.new)
    runner.result
  end

  # An air loop with an outdoor air system and a fan with the damper curve, whose name ends in the name of the loop.
  #
  # @param terminals [Array<String>] the types of the air terminals, one for each zone
  # @param outdoor_air [Boolean] with an outdoor air system
  # @return [OpenStudio::Model::AirLoopHVAC] the air loop
  def add_air_loop(model, name, terminals, outdoor_air: true, fan: 'FanVariableVolume')
    dual_duct = terminals.first.include?('DualDuct')
    air_loop = OpenStudio::Model::AirLoopHVAC.new(model, dual_duct)
    air_loop.setName(name)
    # a new air loop is one for outdoor air only
    all_outdoor_air(air_loop, cooling: false, heating: false)
    fan = OpenStudio::Model.const_get(fan).new(model)
    fan.setName("Fan of #{name}")
    if fan.to_FanVariableVolume.is_initialized
      DAMPER_CURVE.each_with_index { |value, i| fan.public_send("setFanPowerCoefficient#{i + 1}", value) }
      fan.setFanPowerCoefficient5(0.0)
      fan.setFanPowerMinimumFlowRateInputMethod('Fraction')
      fan.setFanPowerMinimumFlowFraction(0.25)
      fan.setMaximumFlowRate(3.0)
    end
    assert(fan.addToNode(dual_duct ? air_loop.supplyInletNode : air_loop.supplyOutletNode))
    if outdoor_air
      controller = OpenStudio::Model::ControllerOutdoorAir.new(model)
      assert(OpenStudio::Model::AirLoopHVACOutdoorAirSystem.new(model, controller).addToNode(air_loop.supplyInletNode))
    end
    terminals.each_with_index do |type, i|
      zone = OpenStudio::Model::ThermalZone.new(model)
      zone.setName("Zone #{i + 1} of #{name}")
      assert(air_loop.addBranchForZone(zone, new_terminal(model, type)))
    end
    air_loop
  end

  def new_terminal(model, type)
    always_on = model.alwaysOnDiscreteSchedule
    coil = -> { OpenStudio::Model::CoilHeatingElectric.new(model, always_on) }
    terminal = OpenStudio::Model.const_get(type)
    case type
    when 'AirTerminalSingleDuctParallelPIUReheat'
      terminal.new(model, always_on, OpenStudio::Model::FanConstantVolume.new(model, always_on), coil.call)
    when 'AirTerminalSingleDuctVAVReheat'
      terminal.new(model, always_on, coil.call)
    when 'AirTerminalSingleDuctVAVHeatAndCoolReheat'
      terminal.new(model, coil.call)
    when 'AirTerminalSingleDuctVAVHeatAndCoolNoReheat', 'AirTerminalDualDuctVAV', 'AirTerminalDualDuctVAVOutdoorAir'
      terminal.new(model)
    else
      terminal.new(model, always_on)
    end
  end

  def all_outdoor_air(air_loop, cooling: true, heating: true)
    air_loop.sizingSystem.setAllOutdoorAirinCooling(cooling)
    air_loop.sizingSystem.setAllOutdoorAirinHeating(heating)
    air_loop
  end

  # All that is not a variable volume fan, apart from additional properties, where the library notes what it has set
  def other_objects(model)
    model.objects.reject { |object| object.to_FanVariableVolume.is_initialized || object.to_AdditionalProperties.is_initialized }.map(&:to_s).sort
  end

  # Checks which loops of a model the measure gives the curve, and that it changes nothing else.
  #
  # @param model [OpenStudio::Model::Model] a model whose fans all have the damper curve
  # @param changed [Array<String>] the names of the fans that get the reset curve
  def assert_only_changes(model, changed)
    before = model.getFanVariableVolumes.to_h { |fan| [fan.nameString, rest_of_fan(fan)] }
    others = other_objects(model)
    result = apply(model)
    assert(@returned)
    assert_equal(changed.empty? ? 'NA' : 'Success', result.value.valueName)
    assert_empty(result.stepErrors.to_a)
    model.getFanVariableVolumes.each do |fan|
      assert_equal(changed.include?(fan.nameString) ? RESET_CURVE : DAMPER_CURVE, fan_curve(fan), fan.nameString)
      assert_equal(before[fan.nameString], rest_of_fan(fan))
    end
    assert_empty(changed - before.keys)
    assert_equal(others, other_objects(model))
    result
  end

  VAV_TERMINALS = %w[AirTerminalSingleDuctVAVReheat AirTerminalSingleDuctVAVNoReheat AirTerminalSingleDuctVAVHeatAndCoolReheat
                     AirTerminalSingleDuctVAVHeatAndCoolNoReheat AirTerminalDualDuctVAV AirTerminalDualDuctVAVOutdoorAir].freeze

  # Every kind of loop the measure is for beside every kind it is not for, in one model
  def test_changes_multizone_vav_loops_only
    model = OpenStudio::Model::Model.new
    # by its terminals, whatever its name. One VAV terminal is enough
    VAV_TERMINALS.each { |type| add_air_loop(model, "System with #{type.sub('VAV', '')} #{VAV_TERMINALS.index(type)}", [type, type]) }
    constant = 'AirTerminalSingleDuctConstantVolumeNoReheat'
    add_air_loop(model, 'System with one variable zone', [constant, 'AirTerminalSingleDuctVAVNoReheat'])
    # by its name. The terminals with parallel fans are not among the types it looks for
    powered = 'AirTerminalSingleDuctParallelPIUReheat'
    add_air_loop(model, '2 Zone PVAV with PFP Boxes', [powered, powered])
    # all outdoor air in one season only is not a dedicated outdoor air system
    all_outdoor_air(add_air_loop(model, 'VAV Summer', [constant, constant]), heating: false)
    all_outdoor_air(add_air_loop(model, 'VAV Winter', [constant, constant]), cooling: false)
    changed = model.getFanVariableVolumes.map(&:nameString)
    assert_equal(10, changed.size)

    vav = %w[AirTerminalSingleDuctVAVNoReheat AirTerminalSingleDuctVAVNoReheat]
    add_air_loop(model, 'VAV Single Zone', vav.first(1))
    add_air_loop(model, 'Constant Volume', [constant, constant])
    add_air_loop(model, 'Powered Boxes', [powered, powered])
    add_air_loop(model, 'VAV without Outdoor Air', vav, outdoor_air: false)
    add_air_loop(model, 'Residential VAV', vav)
    add_air_loop(model, 'VAV of residential units', vav)
    all_outdoor_air(add_air_loop(model, 'DOAS VAV', vav))
    all_outdoor_air(add_air_loop(model, 'VAV Ventilation', vav))
    always_on = model.alwaysOnDiscreteSchedule
    { 'Direct' => OpenStudio::Model::EvaporativeCoolerDirectResearchSpecial.new(model, always_on),
      'Indirect' => OpenStudio::Model::EvaporativeCoolerIndirectResearchSpecial.new(model) }.each do |kind, cooler|
      assert(cooler.addToNode(add_air_loop(model, "VAV #{kind} Evaporative", vav).supplyOutletNode))
    end
    assert_equal(20, model.getFanVariableVolumes.size)

    assert_only_changes(model, changed)
  end

  # A multizone VAV loop whose supply fan is of another type stays as it is, and the measure says nothing about it.
  # @todo The fan of a unitary system is not found either. The measure reports Success in each case though it changed nothing.
  def test_loops_with_other_supply_fans
    vav = %w[AirTerminalSingleDuctVAVNoReheat AirTerminalSingleDuctVAVNoReheat]
    %w[FanConstantVolume FanSystemModel].each do |type|
      model = OpenStudio::Model::Model.new
      add_air_loop(model, 'VAV', vav, fan: type)
      before = model.objects.map(&:to_s).sort
      assert_equal('Success', apply(model).value.valueName)
      assert_equal(before, model.objects.map(&:to_s).sort)
    end

    model = OpenStudio::Model::Model.new
    air_loop = add_air_loop(model, 'VAV', vav)
    fan = air_loop.supplyFan.get.to_FanVariableVolume.get
    fan.removeFromLoop
    unitary = OpenStudio::Model::AirLoopHVACUnitarySystem.new(model)
    assert(unitary.setSupplyFan(fan))
    assert(unitary.addToNode(air_loop.supplyOutletNode))
    assert_equal('Success', apply(model).value.valueName)
    assert_equal(DAMPER_CURVE, fan_curve(fan))
  end

  def test_not_applicable_without_vav_loops
    model = OpenStudio::Model::Model.new
    result = assert_only_changes(model, [])
    assert(result.stepInfo.any? { |text| text.include?('No applicable air loops found in model') })
    add_air_loop(model, 'VAV Single Zone', ['AirTerminalSingleDuctVAVNoReheat'])
    result = assert_only_changes(model, [])
    assert(result.stepInfo.any? { |text| text.include?('No applicable air loops found in model') })
  end

  # Coefficients that are all within 0.01 of the reset curve are the reset curve. One that is further away is not.
  def test_fan_that_has_the_reset_already
    vav = %w[AirTerminalSingleDuctVAVNoReheat AirTerminalSingleDuctVAVNoReheat]
    model = OpenStudio::Model::Model.new
    fan = add_air_loop(model, 'VAV', vav).supplyFan.get.to_FanVariableVolume.get
    # as rounded in the data of older versions of the standards library
    rounded = [0.04076, 0.0881, -0.0729, 0.9437]
    rounded.each_with_index { |value, i| fan.public_send("setFanPowerCoefficient#{i + 1}", value) }
    result = apply(model)
    assert_equal('NA', result.value.valueName)
    assert(result.stepInfo.any? { |text| text.include?('Fan curve already represents an SP reset') })
    assert_equal(rounded, fan_curve(fan))

    [1, 2, 3, 4].each do |coefficient|
      [0.0098, 0.0102].each do |offset|
        curve = RESET_CURVE.dup
        curve[coefficient - 1] = (curve[coefficient - 1] - offset).round(9)
        curve.each_with_index { |value, i| fan.public_send("setFanPowerCoefficient#{i + 1}", value) }
        result = apply(model)
        assert_equal(offset < 0.01 ? 'NA' : 'Success', result.value.valueName, "coefficient #{coefficient}, off by #{offset}")
        assert_equal(offset < 0.01 ? curve : RESET_CURVE, fan_curve(fan))
      end
    end
  end

  # @todo The first loop that has the reset ends the measure: loops that come after it, by name, keep the curve they have, and
  #   the measure reports not applicable even when it has changed the loops before it. This states what it does, not what it should do.
  def test_loops_after_one_that_has_the_reset
    model = OpenStudio::Model::Model.new
    vav = %w[AirTerminalSingleDuctVAVNoReheat AirTerminalSingleDuctVAVNoReheat]
    first, second, third = ['VAV 1', 'VAV 2', 'VAV 3'].map { |name| add_air_loop(model, name, vav).supplyFan.get.to_FanVariableVolume.get }
    RESET_CURVE.each_with_index { |value, i| second.public_send("setFanPowerCoefficient#{i + 1}", value) }
    result = apply(model)
    assert_equal('NA', result.value.valueName)
    assert_equal([RESET_CURVE, RESET_CURVE, DAMPER_CURVE], [first, second, third].map { |fan| fan_curve(fan) })
  end

  # a fifth coefficient is left as it is
  def test_fifth_coefficient_stays
    model = OpenStudio::Model::Model.new
    vav = %w[AirTerminalSingleDuctVAVNoReheat AirTerminalSingleDuctVAVNoReheat]
    fifth = [1.301203, 0.0].each_with_index.to_h do |value, i|
      fan = add_air_loop(model, "VAV #{i}", vav).supplyFan.get.to_FanVariableVolume.get
      fan.setFanPowerCoefficient5(value)
      [fan, value]
    end
    assert_equal('Success', apply(model).value.valueName)
    fifth.each do |fan, value|
      assert_equal(RESET_CURVE, fan_curve(fan))
      assert_equal(value, fan.fanPowerCoefficient5.get)
      assert_equal(0.25, fan.fanPowerMinimumFlowFraction)
    end
  end

  # Whole buildings: several VAV loops with central plants, loops with fan powered boxes, a building without VAV
  def test_buildings
    { 'LargeOffice_VAV_chiller_boiler.osm' => 7, 'Outpatient_VAV_chiller_PFP_boxes.osm' => 2, '370_small_office_psz_gas_2A.osm' => 0 }.each do |osm, count|
      model = load_model(model_input_path(osm))
      fans = model.getFanVariableVolumes.map(&:nameString)
      assert_equal(count, fans.size, osm)
      assert_only_changes(model, fans)
    end
    # the fans of this one have the curve already
    model = load_model(model_input_path('380_vav_chiller_with_gas_boiler_reheat.osm'))
    before = model.getFanVariableVolumes.map(&:to_s).sort
    assert_equal(3, before.size)
    assert_equal('NA', apply(model).value.valueName)
    assert_equal(before, model.getFanVariableVolumes.map(&:to_s).sort)
  end

  # a fan without a curve cannot be compared with the reset curve. No fan is changed
  def test_fan_without_coefficients
    model = OpenStudio::Model::Model.new
    vav = %w[AirTerminalSingleDuctVAVNoReheat AirTerminalSingleDuctVAVNoReheat]
    first, second = ['VAV 1', 'VAV 2'].map { |name| add_air_loop(model, name, vav).supplyFan.get.to_FanVariableVolume.get }
    second.resetFanPowerCoefficient2
    result = apply(model)
    assert_equal('Fail', result.value.valueName)
    refute(@returned)
    assert_equal(["Fan 'Fan of VAV 2' of air loop 'VAV 2' has no fan power coefficients."], result.stepErrors.to_a)
    assert_equal(DAMPER_CURVE, fan_curve(first))
  end

  # Has the HVAC creator refuse whatever spec it is given
  def with_failing_creator
    original = OpenstudioStandards::HVAC.method(:apply_hvac)
    OpenstudioStandards::HVAC.define_singleton_method(:apply_hvac) { |*_args, **_options| raise ArgumentError, 'the reason' }
    yield
  ensure
    OpenstudioStandards::HVAC.define_singleton_method(:apply_hvac, original)
  end

  def test_failed_build_is_an_error
    model = OpenStudio::Model::Model.new
    add_air_loop(model, 'VAV', %w[AirTerminalSingleDuctVAVNoReheat AirTerminalSingleDuctVAVNoReheat])
    result = with_failing_creator { apply(model) }
    assert_equal('Fail', result.value.valueName)
    refute(@returned)
    assert_equal(['Could not change the fan curves: the reason'], result.stepErrors.to_a)
  end
end
