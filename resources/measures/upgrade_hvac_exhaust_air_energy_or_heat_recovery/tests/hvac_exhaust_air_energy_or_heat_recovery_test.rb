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
require_relative '../measure'
require_relative '../../../../test/helpers/minitest_helper'

# only necessary to include here if annual simulation request and the measure doesn't require openstudio-standards
require 'comstock-typical'

class HVACExhaustAirEnergyOrHeatRecoveryTest < Minitest::Test
  # all tests are a sub definition of this class, e.g.:
  # def test_new_kind_of_test
  #   # test content
  # end
  def test_number_of_arguments_and_argument_names
    # this test ensures that the current test is matched to the measure inputs
    test_name = 'test_number_of_arguments_and_argument_names'
    puts "\n######\nTEST:#{test_name}\n######\n"

    # create an instance of the measure
    measure = HVACExhaustAirEnergyOrHeatRecovery.new

    # make an empty model
    model = OpenStudio::Model::Model.new

    # get arguments and test that they are what we are expecting
    arguments = measure.arguments(model)
    assert_equal(0, arguments.size)
  end

  # return file paths to test models in test directory
  def models_for_tests
    paths = Dir.glob(File.join(File.dirname(__FILE__), '../../../tests/models/*.osm'))
    paths = paths.map { |path| File.expand_path(path) }
    return paths
  end

  # return file paths to epw files in test directory
  def epws_for_tests
    paths = Dir.glob(File.join(File.dirname(__FILE__), '../../../tests/weather/*.epw'))
    paths = paths.map { |path| File.expand_path(path) }
    return paths
  end

  def load_model(osm_path)
    translator = OpenStudio::OSVersion::VersionTranslator.new
    model = translator.loadModel(OpenStudio::Path.new(osm_path))
    assert(!model.empty?)
    model = model.get
    return model
  end

  def run_dir(test_name)
    # always generate test output in specially named 'output' directory so result files are not made part of the measure
    return "#{File.dirname(__FILE__)}/output/#{test_name}"
  end

  def model_output_path(test_name)
    return "#{run_dir(test_name)}/#{test_name}.osm"
  end

  def sql_path(test_name)
    return "#{run_dir(test_name)}/run/eplusout.sql"
  end

  def report_path(test_name)
    return "#{run_dir(test_name)}/reports/eplustbl.html"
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

    return result
  end

  # create an array of hashes with model name, weather, and expected result
  def models_to_test
    test_sets = []
    test_sets << { model: 'PSZ-AC_with_gas_coil_heat_3B', weather: 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16', result: 'Success' }
    return test_sets
  end

  def test_models
    test_name = 'test_models'
    puts "\n######\nTEST:#{test_name}\n######\n"

    models_to_test.each do |set|
      instance_test_name = set[:model]
      puts "instance test name: #{instance_test_name}"
      osm_path = models_for_tests.select { |x| set[:model] == File.basename(x, '.osm') }
      epw_path = epws_for_tests.select { |x| set[:weather] == File.basename(x, '.epw') }
      assert(!osm_path.empty?)
      assert(!epw_path.empty?)
      osm_path = osm_path[0]
      epw_path = epw_path[0]

      # create an instance of the measure
      measure = HVACExhaustAirEnergyOrHeatRecovery.new

      # load the model; only used here for populating arguments
      model = load_model(osm_path)

      # set arguments here; will vary by measure
      arguments = measure.arguments(model)
      argument_map = OpenStudio::Measure::OSArgumentMap.new

      # apply the measure to the model and optionally run the model
      result = apply_measure_and_run(instance_test_name, measure, argument_map, osm_path, epw_path, run_model: false)

      # check the measure result; result values will equal Success, Fail, or Not Applicable
      # also check the amount of warnings, info, and error messages
      # use if or case statements to change expected assertion depending on model characteristics
      assert(result.value.valueName == set[:result])

      # to check that something changed in the model, load the model and the check the objects match expected new value
      model = load_model(model_output_path(instance_test_name))

      if model.getAirLoopHVACs.empty?
        assert(result.value.valueName == 'NA')
      else
        model.getAirLoopHVACs.each do |air_loop_hvac|
          oa_sys = air_loop_hvac.airLoopHVACOutdoorAirSystem
          next unless oa_sys.is_initialized

          oa_sys = oa_sys.get
          oa_sys.oaComponents.each do |oa_comp|
            next if oa_comp.name.get.include?('Node')

            assert(oa_comp.to_HeatExchangerAirToAirSensibleAndLatent.is_initialized)
          end
        end
      end
    end
  end

  # answers for the sizing run of the measure, so that a test needs none: nothing the measure adds depends on the results of it
  module SkipSizingRun
    class << self
      attr_accessor :answer, :runs
    end

    def model_run_sizing_run(*arguments)
      return super if SkipSizingRun.answer.nil?

      SkipSizingRun.runs += 1
      SkipSizingRun.answer == 'success'
    end
  end
  Standard.prepend(SkipSizingRun)

  def teardown
    SkipSizingRun.answer = nil
  end

  # effectiveness of the wheels at fractions of the nominal air flow, by air flow fraction. 90% of the air flow returns to the unit.
  # At 100% these are 0.9 times the 0.75, 0.61, 0.75 and 0.55 of the ERV and the 0.84 and 0.83 of the HRV that the measure states.
  # TODO: at 75% the measure states 0.702, 0.612, 0.702 and 0.54 for the ERV and 0.774 and 0.756 for the HRV. The wheels have other
  # values there, because the measure sets the values on curves that stay divided by the 0.7, 0.6, 0.75 and 0.6 the standards
  # give a new wheel. From 3.4 times the nominal air flow on, the HRV recovers no heat, which stops it. EnergyPlus divides the
  # air flow of a wheel by the part load ratio of a cycling fan, so it gets there
  EFFECTIVENESS = {
    'ERV' => { ['sensible', 'Heating'] => { 0.75 => 0.676929, 1.0 => 0.675, 3.4 => 0.656486, 10.0 => 0.605571 },
               ['latent', 'Heating'] => { 0.75 => 0.55998, 1.0 => 0.549, 3.4 => 0.443592, 10.0 => 0.15372 },
               ['sensible', 'Cooling'] => { 0.75 => 0.6318, 1.0 => 0.675, 3.4 => 1.08972, 10.0 => 2.2302 },
               ['latent', 'Cooling'] => { 0.75 => 0.4455, 1.0 => 0.495, 3.4 => 0.9702, 10.0 => 2.277 } },
    'HRV' => { ['sensible', 'Heating'] => { 0.75 => 0.83592, 1.0 => 0.756, 3.4 => 0.0, 10.0 => 0.0 },
               ['latent', 'Heating'] => { 0.75 => 0.0, 1.0 => 0.0, 3.4 => 0.0, 10.0 => 0.0 },
               ['sensible', 'Cooling'] => { 0.75 => 0.752976, 1.0 => 0.747, 3.4 => 0.6896304, 10.0 => 0.531864 },
               ['latent', 'Cooling'] => { 0.75 => 0.0, 1.0 => 0.0, 3.4 => 0.0, 10.0 => 0.0 } }
  }.freeze

  # wheel power for 1 m3/s of outdoor air: 174.188 Pa on the supply side and 124.42 Pa on 90% of the air flow on the exhaust side,
  # at 55% fan efficiency
  WHEEL_W_PER_M3_PER_S = 316.705455 + 203.596364

  # load a test model by its name
  def load_test_model(name)
    load_model(File.expand_path(File.join(File.dirname(__FILE__), '../../../tests/models', "#{name}.osm")))
  end

  # apply the measure to a model without a sizing run
  # @param sizing [String] how the sizing run ends, 'success' or 'failure'
  # @return [Array] result of the measure, and what the measure returned
  def apply_measure(model, sizing: 'success', measure: HVACExhaustAirEnergyOrHeatRecovery.new)
    SkipSizingRun.answer = sizing
    SkipSizingRun.runs = 0
    runner = OpenStudio::Measure::OSRunner.new(OpenStudio::WorkflowJSON.new)
    returned = measure.run(model, runner, OpenStudio::Measure::OSArgumentMap.new)
    [runner.result, returned]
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

  # add an air loop that has outdoor air and serves a new zone with one space of a space type
  def add_air_loop(model, name, building_type, space_type_name)
    zone = OpenStudio::Model::ThermalZone.new(model)
    OpenStudio::Model::Space.new(model).setThermalZone(zone)
    set_space_type(zone, building_type, space_type_name)
    air_loop = OpenStudio::Model::AirLoopHVAC.new(model)
    air_loop.setName(name)
    oa_system = OpenStudio::Model::AirLoopHVACOutdoorAirSystem.new(model, OpenStudio::Model::ControllerOutdoorAir.new(model))
    assert(oa_system.addToNode(air_loop.supplyInletNode))
    assert(air_loop.addBranchForZone(zone, OpenStudio::Model::AirTerminalSingleDuctConstantVolumeNoReheat.new(model, model.alwaysOnDiscreteSchedule)))
    air_loop
  end

  def sorted_air_loops(model)
    model.getAirLoopHVACs.sort_by(&:nameString)
  end

  def outdoor_air_system(air_loop)
    air_loop.airLoopHVACOutdoorAirSystem.get
  end

  # effectiveness of a wheel at a fraction of its nominal air flow, on the line through the values of its table and held outside
  # the limits of the table, as EnergyPlus does
  def wheel_effectiveness(wheel, type, mode, flow_fraction)
    table = wheel.public_send("#{type}Effectivenessof#{mode}AirFlowCurve").get.to_TableLookup.get
    variable = table.independentVariables.first
    assert_equal([1, 'Linear', 'Linear', [0.75, 1.0]], [table.independentVariables.size, variable.interpolationMethod, variable.extrapolationMethod, variable.values.to_a])
    flow_fraction = flow_fraction.clamp(variable.minimumValue.get, variable.maximumValue.get)
    at_75, at_100 = table.outputValues.map { |value| value / table.normalizationDivisor }
    curve = (at_100 + ((at_75 - at_100) * (1.0 - flow_fraction) / 0.25)).clamp(table.minimumOutput.get, table.maximumOutput.get)
    wheel.public_send("#{type}Effectivenessat100#{mode}AirFlow") * curve
  end

  # check the wheel of an air loop, its place, its performance and its controls
  # @param type [String] 'ERV' or 'HRV'
  # @param flow_m3_per_s [Double] outdoor air flow the wheel is to be sized for
  # @param tag [String] what the names of the wheel's EMS objects start with
  # @param after [Array<String>] names of the components the outdoor air goes through after the wheel
  def check_wheel(air_loop, type, flow_m3_per_s, tag, after: [])
    name = air_loop.nameString
    model = air_loop.model
    oa_system = outdoor_air_system(air_loop)
    components = oa_system.oaComponents.reject { |component| component.to_Node.is_initialized }
    assert_equal(["#{name} ERV"] + after, components.map(&:nameString), 'the wheel is the first thing the outdoor air goes through')
    wheel = components.first.to_HeatExchangerAirToAirSensibleAndLatent.get
    assert_equal(oa_system.outboardOANode.get.handle, wheel.primaryAirInletModelObject.get.handle, name)
    assert_equal(oa_system.returnAirModelObject.get.handle, air_loop.supplyComponents[air_loop.supplyComponents.index { |c| c.handle == oa_system.handle } - 1].handle, name)
    relief = oa_system.reliefComponents.reject { |component| component.to_Node.is_initialized }
    assert_equal([wheel.handle], relief.map(&:handle), "#{name}: the relief air goes through the wheel")

    # performance
    EFFECTIVENESS[type].each do |(kind, mode), values|
      values.each do |flow_fraction, value|
        assert_in_delta(value, wheel_effectiveness(wheel, kind, mode, flow_fraction), 1e-5, "#{name}: #{type} #{kind} #{mode} at #{flow_fraction} of the nominal air flow")
      end
    end
    assert_in_delta(flow_m3_per_s * WHEEL_W_PER_M3_PER_S, wheel.nominalElectricPower.to_f, 1e-3, name)
    if flow_m3_per_s > 0
      assert_in_delta(flow_m3_per_s, wheel.nominalSupplyAirFlowRate.get, 1e-9, name)
    else
      assert(wheel.isNominalSupplyAirFlowRateAutosized, name)
    end
    assert_equal('Rotary', wheel.heatExchangerType)
    assert(wheel.supplyAirOutletTemperatureControl)
    assert(wheel.economizerLockout)
    assert_equal('MinimumExhaustTemperature', wheel.frostControlType)
    assert_in_delta(35.0, OpenStudio.convert(wheel.thresholdTemperature, 'C', 'F').get, 1e-3)
    assert_in_delta(0.167, wheel.initialDefrostTimeFraction.get, 1e-9)
    assert_in_delta(1.44, wheel.rateofDefrostTimeFractionIncrease.get, 1e-9)

    # the wheel helps to reach the setpoint of the mixed air
    outlet = wheel.primaryAirOutletModelObject.get.to_Node.get
    assert_equal(1, outlet.setpointManagers.size, name)
    manager = outlet.setpointManagers.first.to_SetpointManagerOutdoorAirPretreat.get
    mixed_air = oa_system.mixedAirModelObject.get
    assert_equal([mixed_air, mixed_air, oa_system.outboardOANode.get, oa_system.returnAirModelObject.get].map { |node| node.handle.to_s },
                 [manager.referenceSetpointNode, manager.mixedAirStreamNode, manager.outdoorAirStreamNode, manager.returnAirStreamNode].map { |node| node.get.handle.to_s }, name)
    assert_equal([-99.0, 99.0, 0.00001, 1.0], [manager.minimumSetpointTemperature, manager.maximumSetpointTemperature, manager.minimumSetpointHumidityRatio, manager.maximumSetpointHumidityRatio])
    all_outdoor_air = air_loop.sizingSystem.allOutdoorAirinCooling && air_loop.sizingSystem.allOutdoorAirinHeating
    assert_equal(all_outdoor_air ? 'BypassWhenWithinEconomizerLimits' : 'BypassWhenOAFlowGreaterThanMinimum', oa_system.getControllerOutdoorAir.getHeatRecoveryBypassControlType.get, name)

    # EMS makes the wheel available when it helps
    schedule = wheel.availabilitySchedule.to_ScheduleConstant.get
    assert_equal("#{name} ERV Bypass Control", schedule.nameString)
    assert_equal(1.0, schedule.value)
    { 'toa' => ['System Node Temperature', oa_system.outboardOANode.get], 'tra' => ['System Node Temperature', oa_system.returnAirModelObject.get],
      'tsp' => ['System Node Setpoint Temperature', outlet] }.each do |variable, (output, node)|
      sensor = model.getEnergyManagementSystemSensorByName("#{tag}_#{variable}").get
      assert_equal([output, node.nameString], [sensor.outputVariableOrMeterName, sensor.keyName], "#{name}: #{variable}")
    end
    actuator = model.getEnergyManagementSystemActuatorByName("#{tag}_avail").get
    assert_equal([schedule.handle.to_s, 'Schedule:Constant', 'Schedule Value'], [actuator.actuatedComponent.get.handle.to_s, actuator.actuatedComponentType, actuator.actuatedComponentControlType])
    program = model.getEnergyManagementSystemProgramByName("#{tag}_program").get
    { [0, 20, 10] => 1, [0, 20, -5] => 0, [0, 0.4, 10] => 0, [0, 20, 0.4] => 0, [0, 0.6, 0.6] => 1, [30, 22, 15] => 1, [30, 22, 35] => 0,
      [30, 29.6, 15] => 0, [30, 22, 29.6] => 0, [30, 29.4, 29.4] => 1, [15, 20, 10] => 0 }.each do |(outdoor, return_air, setpoint), available|
      assert_equal(available, availability_from(program, tag, 'toa' => outdoor, 'tra' => return_air, 'tsp' => setpoint),
                   "outdoor air #{outdoor}, return air #{return_air}, setpoint #{setpoint}")
    end
    managers = model.getEnergyManagementSystemProgramCallingManagers.select { |m| m.programs.any? { |p| p.handle == program.handle } }
    assert_equal([['ERV Bypass Control', 'AfterPredictorAfterHVACManagers']], managers.map { |m| [m.nameString, m.callingPoint] })
  end

  # run an EMS program of the measure, which is made of IF, ELSEIF, ELSE and SET lines
  def availability_from(program, tag, values)
    ruby = program.lines.map(&:strip).reject(&:empty?).map do |line|
      line = line.sub(/\AELSEIF/, 'elsif').sub(/\AIF/, 'if').sub(/\AELSE\z/, 'else').sub(/\AENDIF/, 'end').sub(/\ASET /, '')
      line.sub(/\A(els)?if (.*)\z/, '\1if (\2)').sub("#{tag}_avail", 'available').gsub(/#{tag}_(toa|tra|tsp)/) { values.fetch(Regexp.last_match(1)).to_f.to_s }
    end
    eval("available = nil\n#{ruby.join("\n")}\navailable") # rubocop:disable Security/Eval
  end

  # text of the objects of a model that adding a wheel to the given air loops does not concern
  def other_objects(model, changed_air_loops)
    controllers = changed_air_loops.map { |air_loop| outdoor_air_system(air_loop).getControllerOutdoorAir.handle.to_s }
    objects = model.modelObjects.reject do |object|
      ['OS:Connection', 'OS:Node', 'OS:AirLoopHVAC:OutdoorAirSystem'].include?(object.iddObject.name) || controllers.include?(object.handle.to_s)
    end
    objects.to_h { |object| [object.handle.to_s, object.to_s] }
  end

  # which air loops get a wheel, and what else the measure leaves as it is
  def test_applicable_air_loops
    model = load_test_model('PSZ-AC_with_gas_coil_heat_3B')
    air_loops = sorted_air_loops(model)
    assert_equal(12, air_loops.size)
    has_wheel, crac, data_center, kitchen, part_kitchen, no_zones, direct_evaporative, no_outdoor_air, indirect_evaporative, coil, all_outdoor_air, no_flow = air_loops
    # the model has 12 air loops, too few for all the cases
    add_air_loop(model, 'Room 2 CRAH', 'RetailStandalone', 'RetailSales')
    add_air_loop(model, 'Dining PSZ-AC', 'FullServiceRestaurant', 'Dining')
    model.getThermalZones.each { |zone| set_outdoor_air(zone, 0.1) }

    # left alone, as the two above are
    wheel = OpenStudio::Model::HeatExchangerAirToAirSensibleAndLatent.new(model)
    wheel.setName('Existing wheel')
    assert(wheel.addToNode(outdoor_air_system(has_wheel).outboardOANode.get))
    crac.setName('Room 1 CRAC')
    set_space_type(data_center.thermalZones.first, 'Office', 'DataCenter', equipment_w_per_m2: 1000.0)
    set_space_type(kitchen.thermalZones.first, 'LargeHotel', 'Kitchen')
    always_on = model.alwaysOnDiscreteSchedule
    assert(OpenStudio::Model::EvaporativeCoolerDirectResearchSpecial.new(model, always_on).addToNode(direct_evaporative.supplyOutletNode))
    assert(OpenStudio::Model::EvaporativeCoolerIndirectResearchSpecial.new(model).addToNode(indirect_evaporative.supplyOutletNode))
    outdoor_air_system(no_outdoor_air).remove

    # get a wheel: one with a zone that is not a kitchen, one with a coil in the outdoor air, one sized on all outdoor air, one with no design outdoor air
    set_space_type(part_kitchen.thermalZones.first, 'LargeHotel', 'Kitchen')
    moved = no_zones.thermalZones.first
    terminal = OpenStudio::Model::AirTerminalSingleDuctConstantVolumeNoReheat.new(model, always_on)
    assert(part_kitchen.addBranchForZone(moved, terminal))
    assert_equal([2, 0], [part_kitchen.thermalZones.size, no_zones.thermalZones.size])
    assert(moved.setMultiplier(3))
    preheat = OpenStudio::Model::CoilHeatingElectric.new(model, always_on)
    preheat.setName('Preheat')
    assert(preheat.addToNode(outdoor_air_system(coil).outboardOANode.get))
    all_outdoor_air.sizingSystem.setAllOutdoorAirinCooling(true)
    all_outdoor_air.sizingSystem.setAllOutdoorAirinHeating(true)
    set_outdoor_air(no_flow.thermalZones.first, 0.0)

    changed = [part_kitchen, coil, all_outdoor_air, no_flow]
    before = other_objects(model, changed)
    result, returned = apply_measure(model)
    assert(returned)
    assert_equal('Success', result.value.valueName)
    assert_equal(1, SkipSizingRun.runs)

    assert_equal((changed.map { |air_loop| "#{air_loop.name} ERV" } + ['Existing wheel']).sort, model.getHeatExchangerAirToAirSensibleAndLatents.map(&:nameString).sort)
    # EMS programs are numbered in the order the model gives the air loops
    order = model.getAirLoopHVACs.select { |air_loop| changed.map(&:handle).include?(air_loop.handle) }.map(&:nameString)
    { part_kitchen => 0.4, coil => 0.1, all_outdoor_air => 0.1, no_flow => 0.0 }.each do |air_loop, flow|
      check_wheel(air_loop, 'HRV', flow, "erv_bypass_#{order.index(air_loop.nameString) + 1}", after: air_loop == coil ? ['Preheat'] : [])
    end
    before.delete(preheat.handle.to_s) # its inlet is the wheel's outlet now
    before.each { |handle, text| assert_equal(text, model.getModelObject(OpenStudio.toUUID(handle)).get.to_s) }
    # nothing is left over from adding the wheels
    assert_equal([4, 4, 12, 4, 1], [model.getSetpointManagerOutdoorAirPretreats, model.getEnergyManagementSystemPrograms, model.getEnergyManagementSystemSensors,
                                    model.getEnergyManagementSystemActuators, model.getEnergyManagementSystemProgramCallingManagers].map(&:size))
    assert_equal(4 * 4, model.getTableLookups.size, 'four curves for each wheel')

    assert_equal('The model started with 14 air loops, of which 1 have no outdoor air, 6 have no applicable space types, and 1 already have heat exchangers. ' \
                 '4 air loop(s) are applicable for adding an ERV/HRV.', result.stepInitialCondition.get)
    # 0.6 m3/s is 1271.3 cfm, and the power of the wheels is 0.6 * 520.3 = 312 W
    assert_equal('Added 4 heat exchangers to air loops with 1271.3 total cfm and 312 watts added as rotary wheel power to account for added static pressure. ' \
                 'The ASHRAE climate zone of the model is 3B, so an HRV is the recovery type added to applicable air loops.', result.stepFinalCondition.get)
    assert_equal([['hvac_number_of_loops_affected', 4]], result.stepValues.map { |value| [value.name, value.valueAsInteger] })
  end

  # a dedicated outdoor air system on plant loops, in a model that has EMS programs, one of them a wheel's of another measure
  def test_existing_ems_and_outdoor_air_systems
    model = load_test_model('380_doas_with_fan_coil_chiller_with_boiler')
    assert_equal(1, model.getEnergyManagementSystemPrograms.size)
    other_program = OpenStudio::Model::EnergyManagementSystemProgram.new(model)
    other_program.setName('Other_Wheel_Program')
    calling_manager = OpenStudio::Model::EnergyManagementSystemProgramCallingManager.new(model)
    calling_manager.setName('ERV Bypass Control')
    calling_manager.setCallingPoint('AfterPredictorAfterHVACManagers')
    assert(calling_manager.addProgram(other_program))
    model.getThermalZones.each { |zone| set_outdoor_air(zone, 0.05) }
    air_loops = model.getAirLoopHVACs.to_a
    before = other_objects(model, air_loops).reject { |_, text| text.include?('ERV Bypass Control') }

    result, = apply_measure(model)
    assert_equal('Success', result.value.valueName)
    # one of the air loops serves a kitchen, a cafe and a banquet hall next to other zones
    air_loops.each_with_index { |air_loop, i| check_wheel(air_loop, 'ERV', 0.05 * air_loop.thermalZones.size, "erv_bypass_#{i + 3}") }
    assert_equal(['Other_Wheel_Program'] + (3..5).map { |i| "erv_bypass_#{i}_program" }, calling_manager.programs.map(&:nameString))
    before.each { |handle, text| assert_equal(text, model.getModelObject(OpenStudio.toUUID(handle)).get.to_s) }
  end

  # humid climates get sensible and latent recovery and the others sensible recovery
  def test_recovery_type_by_climate_zone
    { 'ERV' => ['1A', '2A', '3A', '4A', '5A', '6A', '7', '7A', '8', '8A'], 'HRV' => ['2B', '3B', '3C', '4B', '4C', '5B', '5C', '6B', '7B'] }.each do |type, climate_zones|
      climate_zones.each do |climate_zone|
        model = load_test_model('380_Small_Office_psz_gas_1zone_4a')
        model.getClimateZones.clear
        assert(model.getClimateZones.setClimateZone('ASHRAE', climate_zone).value == climate_zone)
        set_outdoor_air(model.getThermalZones.first, 0.2)
        result, = apply_measure(model)
        assert_equal('Success', result.value.valueName, climate_zone)
        check_wheel(model.getAirLoopHVACs.first, type, 0.2, 'erv_bypass_1')
        assert_includes(result.stepFinalCondition.get, "so an #{type} is the recovery type")
      end
    end

    # California's own climate zones
    model = load_test_model('380_Small_Office_psz_gas_1zone_4a')
    model.getClimateZones.clear
    model.getClimateZones.setClimateZone('CEC', '3')
    set_outdoor_air(model.getThermalZones.first, 0.2)
    apply_measure(model)
    check_wheel(model.getAirLoopHVACs.first, 'HRV', 0.2, 'erv_bypass_1')
  end

  # design outdoor air is the sum or the maximum of what the spaces give, and counts multiplied zones as often as they are there
  def test_design_outdoor_air
    # 92.9 m2 of floor; 3 L/s per m2 and 0.1 m3/s
    { 'Sum' => 0.1, 'Maximum' => 0.0 }.each do |method, added|
      model = load_test_model('380_Small_Office_psz_gas_1zone_4a')
      zone = model.getThermalZones.first
      zone.setMultiplier(2)
      set_outdoor_air(zone, 0.1)
      zone.spaces.first.designSpecificationOutdoorAir.get.setOutdoorAirFlowperFloorArea(0.003)
      zone.spaces.first.designSpecificationOutdoorAir.get.setOutdoorAirMethod(method)
      apply_measure(model)
      check_wheel(model.getAirLoopHVACs.first, 'ERV', 2 * ((0.003 * zone.floorArea) + added), 'erv_bypass_1')
    end
  end

  # buildings the measure is not for stay as they are
  def test_not_applicable
    food_service = ['RFF', 'RSD', 'QuickServiceRestaurant', 'FullServiceRestaurant', 'fullservicerestaurant']
    (food_service + ['no outdoor air', 'evaporative cooling', 'all have wheels', 'no air loops']).each do |reason|
      model = load_test_model('380_Small_Office_psz_gas_1zone_4a')
      air_loop = model.getAirLoopHVACs.first
      case reason
      when 'no outdoor air' then outdoor_air_system(air_loop).remove
      when 'evaporative cooling' then assert(OpenStudio::Model::EvaporativeCoolerIndirectResearchSpecial.new(model).addToNode(air_loop.supplyOutletNode))
      when 'all have wheels' then assert(OpenStudio::Model::HeatExchangerAirToAirSensibleAndLatent.new(model).addToNode(outdoor_air_system(air_loop).outboardOANode.get))
      when 'no air loops' then air_loop.remove
      else model.getBuilding.setStandardsBuildingType(reason)
      end
      before = model.to_s
      result, returned = apply_measure(model)
      assert(returned, reason)
      assert_equal('NA', result.value.valueName, reason)
      message = food_service.include?(reason) ? "Building type '#{reason}' is not applicable to this measure." : 'Model contains no air loops'
      assert(result.stepInfo.any? { |info| info.include?(message) }, "#{reason}: #{result.stepInfo.to_a}")
      assert_equal(before, model.to_s, reason)
      assert_equal(0, SkipSizingRun.runs, reason)
    end
  end

  # what the measure cannot do is an error, and leaves the air loops as they were
  def test_errors
    model = load_test_model('380_Small_Office_psz_gas_1zone_4a')
    before = model.to_s
    result, returned = apply_measure(model, sizing: 'failure')
    refute(returned)
    assert_equal('Fail', result.value.valueName)
    assert(result.stepErrors.any? { |error| error.include?('Sizing run failed') })
    assert_equal(before, model.to_s)

    model.getBuilding.resetStandardsBuildingType
    before = model.to_s
    result, = apply_measure(model)
    assert_equal('Fail', result.value.valueName)
    assert(result.stepErrors.any? { |error| error.include?('Building type not found') })
    assert_equal(before, model.to_s)
  end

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
    ['3B', '4A'].each do |climate_zone|
      model = load_test_model('380_doas_with_fan_coil_chiller_with_boiler')
      model.getClimateZones.clear
      model.getClimateZones.setClimateZone('ASHRAE', climate_zone)
      measure = HVACExhaustAirEnergyOrHeatRecovery.new
      checks = []
      measure.define_singleton_method(:energy_recovery_spec) do |target, *arguments|
        spec = super(target, *arguments)
        checks << OpenstudioStandards::HVAC.check_hvac_spec(target, spec)
        spec
      end
      result, = apply_measure(model, measure: measure)
      assert_equal([[true, [], [], has_schema_checker]], checks.map { |check| check.values_at(:valid, :errors, :warnings, :schema_checked) }, climate_zone)
      assert_equal('Success', result.value.valueName)
    end
  end

  # a spec that cannot be built, or a part of it that would have no effect, fails the measure, which stops the workflow
  def test_a_wrong_spec_fails_the_measure
    { 'value OpenStudio refuses' => { frost_control_type: 'Nonsense' }, 'key that nothing reads' => { effectiveness: 0.5 } }.each do |what, change|
      measure = HVACExhaustAirEnergyOrHeatRecovery.new
      measure.define_singleton_method(:heat_exchanger_spec) { |*arguments| super(*arguments).merge(change) }
      result, returned = apply_measure(load_test_model('380_Small_Office_psz_gas_1zone_4a'), measure: measure)
      refute(returned, what)
      assert_equal('Fail', result.value.valueName, what)
      assert(result.stepErrors.any? { |error| error.include?('Could not add energy recovery') }, what)
    end
  end
end
