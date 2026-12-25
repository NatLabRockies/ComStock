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
require 'comstock-typical'
require_relative '../measure'
require_relative '../../../../test/helpers/minitest_helper'

class ReplaceBoilerWithHeatPumpTest < Minitest::Test
  # answers for the sizing run of the measure, so that a test needs none
  module SkipSizingRun
    class << self
      # a block that gets the model and returns what the sizing run returns, or nil for a real sizing run
      attr_accessor :answer, :runs
    end

    def model_run_sizing_run(model, *arguments)
      SkipSizingRun.runs = SkipSizingRun.runs.to_i + 1
      SkipSizingRun.answer.nil? ? super : SkipSizingRun.answer.call(model)
    end
  end
  Standard.prepend(SkipSizingRun)

  # most tests are on models with hard sized boilers, for which the measure should make no sizing run
  def setup
    SkipSizingRun.runs = 0
    SkipSizingRun.answer = ->(_model) { flunk('the measure made a sizing run') }
  end

  def teardown
    SkipSizingRun.answer = nil
  end

  # ---- helpers ----

  def load_model(osm_path)
    model = OpenStudio::OSVersion::VersionTranslator.new.loadModel(OpenStudio::Path.new(File.expand_path(osm_path)))
    assert(model.is_initialized, "cannot load #{osm_path}")
    model.get
  end

  def load_test_model(name)
    load_model(File.join(File.dirname(__FILE__), '../../../tests/models', "#{name}.osm"))
  end

  # apply the measure
  # @param arguments [Hash] values of arguments, by name. The others have their defaults for the model
  # @return [Array] result of the measure, and what the measure returned
  def apply_measure(model, arguments = {})
    measure = ReplaceBoilerWithHeatPump.new
    argument_map = OpenStudio::Measure.convertOSArgumentVectorToMap(measure.arguments(model))
    arguments.each do |name, value|
      argument = argument_map[name.to_s].clone
      assert(argument.setValue(value), "argument #{name} does not take #{value}")
      argument_map[name.to_s] = argument
    end
    runner = OpenStudio::Measure::OSRunner.new(OpenStudio::WorkflowJSON.new)
    returned = measure.run(model, runner, argument_map)
    show_output(runner.result) if runner.result.value.valueName == 'Fail'
    [runner.result, returned]
  end

  def assert_result(expected, result)
    assert_equal(expected, result.value.valueName, result.stepErrors.join("\n"))
  end

  def assert_info(result, pattern)
    assert(result.stepInfo.any? { |message| message.match?(pattern) }, "no info message like #{pattern}: #{result.stepInfo.join(' | ')}")
  end

  def refute_info(result, pattern)
    refute(result.stepInfo.any? { |message| message.match?(pattern) }, "an info message like #{pattern}")
  end

  # a constant schedule ruleset
  def constant_schedule(model, name, value)
    schedule = OpenStudio::Model::ScheduleRuleset.new(model, value)
    schedule.setName(name)
    schedule
  end

  # a plant loop with a hard sized pump and a scheduled setpoint
  def add_plant_loop(model, name, loop_type, supply_c, delta_k)
    loop = OpenStudio::Model::PlantLoop.new(model)
    loop.setName(name)
    loop.sizingPlant.setLoopType(loop_type)
    loop.sizingPlant.setDesignLoopExitTemperature(supply_c)
    loop.sizingPlant.setLoopDesignTemperatureDifference(delta_k)
    pump = OpenStudio::Model::PumpVariableSpeed.new(model)
    pump.setName("#{name} Pump")
    pump.setRatedFlowRate(0.004)
    pump.setRatedPowerConsumption(500.0)
    assert(pump.addToNode(loop.supplyInletNode))
    assert(loop.addSupplyBranchForComponent(OpenStudio::Model::PipeAdiabatic.new(model)))
    manager = OpenStudio::Model::SetpointManagerScheduled.new(model, constant_schedule(model, "#{name} Setpoint", supply_c))
    manager.setName("#{name} Setpoint Manager")
    assert(manager.addToNode(loop.supplyOutletNode))
    loop
  end

  def add_boiler(loop, name, capacity_w, fuel: 'NaturalGas')
    boiler = OpenStudio::Model::BoilerHotWater.new(loop.model)
    boiler.setName(name)
    boiler.setFuelType(fuel)
    boiler.setNominalThermalEfficiency(0.8)
    boiler.setNominalCapacity(capacity_w) unless capacity_w.nil?
    assert(loop.addSupplyBranchForComponent(boiler))
    boiler
  end

  # A model with a gas boiler of 200 kW on a hot water loop at 82 C with 11 K, and a heating design temperature of -20 C.
  # The least the measure works with, so that a test of its calculations takes no time.
  def boiler_model(capacity_w: 200_000.0, design_temp_c: -20.0, boilers: 1, fuel: 'NaturalGas', loop_name: 'Hot Water Loop')
    model = OpenStudio::Model::Model.new
    unless design_temp_c.nil?
      add_design_day(model, 'Test City Ann Htg 99% Condns DB', design_temp_c + 5.0)
      add_design_day(model, 'Test City Ann Htg 99.6% Condns DB', design_temp_c)
      summer = add_design_day(model, 'Test City Ann Clg .4% Condns DB=>MWB', 35.0)
      summer.setDayType('SummerDesignDay')
    end
    loop = add_plant_loop(model, loop_name, 'Heating', 82.0, 11.0)
    boilers.times { |i| add_boiler(loop, "Boiler #{i + 1}", capacity_w, fuel: fuel) }
    model
  end

  def add_design_day(model, name, temp_c)
    day = OpenStudio::Model::DesignDay.new(model)
    day.setName(name)
    day.setDayType('WinterDesignDay')
    day.setMaximumDryBulbTemperature(temp_c)
    day
  end

  # Put a hard sized load of each kind on the hot water loop of {boiler_model}: the coil of an air loop, a baseboard, and the coil
  # of each zone unit and terminal that states its water flow, with a chilled water loop for the fan coil and the induction
  # terminal, and a service water loop.
  # @return [Hash] the objects by what they are
  def add_loads(model)
    hot = model.getPlantLoopByName('Hot Water Loop').get
    chilled = add_plant_loop(model, 'Chilled Water Loop', 'Cooling', 6.7, 5.6)
    service = add_plant_loop(model, 'Main Service Water Loop', 'Heating', 60.0, 5.0)
    service_pump = service.supplyComponents('OS:Pump:VariableSpeed'.to_IddObjectType).first.to_PumpVariableSpeed.get
    always = model.alwaysOnDiscreteSchedule
    flow = 0.0002
    loads = { coils: [], units: [], hot: hot, chilled: chilled, service_pump: service_pump }

    hot_coil = lambda do |name|
      coil = OpenStudio::Model::CoilHeatingWater.new(model, always)
      coil.setName(name)
      coil.setUFactorTimesAreaValue(500.0)
      coil.setMaximumWaterFlowRate(flow)
      coil.setRatedCapacity(9000.0)
      coil.setRatedInletWaterTemperature(82.0)
      coil.setRatedOutletWaterTemperature(71.0)
      assert(hot.addDemandBranchForComponent(coil))
      loads[:coils] << coil
      coil
    end
    cold_coil = lambda do
      coil = OpenStudio::Model::CoilCoolingWater.new(model, always)
      coil.setDesignWaterFlowRate(0.0003)
      assert(chilled.addDemandBranchForComponent(coil))
      loads[:cooling_coils] = (loads[:cooling_coils] || []) << coil
      coil
    end
    fan = -> { OpenStudio::Model::FanConstantVolume.new(model, always) }

    air_loop = OpenStudio::Model::AirLoopHVAC.new(model)
    air_loop.setName('Air Loop')
    air_loop.sizingSystem.setHeatingDesignCapacity(12_000.0)
    assert(hot_coil.call('Air Loop Coil').addToNode(air_loop.supplyOutletNode))
    loads[:sizing_system] = air_loop.sizingSystem

    # terminals of the air loop
    vav = OpenStudio::Model::AirTerminalSingleDuctVAVReheat.new(model, always, hot_coil.call('VAV Coil'))
    vav.setMaximumHotWaterOrSteamFlowRate(flow)
    constant = OpenStudio::Model::AirTerminalSingleDuctConstantVolumeReheat.new(model, always, hot_coil.call('Constant Volume Coil'))
    constant.setMaximumHotWaterorSteamFlowRate(flow)
    parallel = OpenStudio::Model::AirTerminalSingleDuctParallelPIUReheat.new(model, always, fan.call, hot_coil.call('Parallel PIU Coil'))
    parallel.setMaximumHotWaterorSteamFlowRate(flow)
    series = OpenStudio::Model::AirTerminalSingleDuctSeriesPIUReheat.new(model, fan.call, hot_coil.call('Series PIU Coil'))
    series.setMaximumHotWaterorSteamFlowRate(flow)
    changeover = OpenStudio::Model::AirTerminalSingleDuctVAVHeatAndCoolReheat.new(model, hot_coil.call('Heat and Cool Coil'))
    changeover.setMaximumHotWaterorSteamFlowRate(flow)
    induction = OpenStudio::Model::AirTerminalSingleDuctConstantVolumeFourPipeInduction.new(model, hot_coil.call('Induction Coil'))
    induction.setCoolingCoil(cold_coil.call)
    induction.setMaximumHotWaterFlowRate(flow)
    induction.setMaximumColdWaterFlowRate(flow)
    electric = OpenStudio::Model::AirTerminalSingleDuctParallelPIUReheat.new(model, always, fan.call, OpenStudio::Model::CoilHeatingElectric.new(model, always))
    electric.setMaximumHotWaterorSteamFlowRate(flow)
    loads[:terminals] = [vav, constant, parallel, series, changeover, induction]
    loads[:electric_terminal] = electric
    (loads[:terminals] + [electric]).each do |terminal|
      assert(air_loop.addBranchForZone(OpenStudio::Model::ThermalZone.new(model), terminal))
    end

    # zone equipment
    zone = OpenStudio::Model::ThermalZone.new(model)
    fan_coil = OpenStudio::Model::ZoneHVACFourPipeFanCoil.new(model, always, fan.call, cold_coil.call, hot_coil.call('Fan Coil Coil'))
    fan_coil.setMaximumHotWaterFlowRate(flow)
    fan_coil.setMaximumColdWaterFlowRate(flow)
    heater = OpenStudio::Model::ZoneHVACUnitHeater.new(model, always, fan.call, hot_coil.call('Unit Heater Coil'))
    heater.setMaximumHotWaterFlowRate(flow)
    loads[:zone_units] = [fan_coil, heater]
    loads[:fan_coil] = fan_coil
    loads[:zone_units].each { |unit| assert(unit.addToThermalZone(zone)) }

    baseboard_coil = OpenStudio::Model::CoilHeatingWaterBaseboard.new(model)
    baseboard_coil.setUFactorTimesAreaValue(40.0)
    baseboard_coil.setMaximumWaterFlowRate(flow)
    baseboard_coil.setHeatingDesignCapacity(3000.0)
    assert(hot.addDemandBranchForComponent(baseboard_coil))
    assert(OpenStudio::Model::ZoneHVACBaseboardConvectiveWater.new(model, always, baseboard_coil).addToThermalZone(zone))
    loads[:baseboard_coil] = baseboard_coil
    loads
  end

  def hot_water_loop(model)
    model.getPlantLoopByName('Hot Water Loop').get
  end

  # the loops the heat pumps are on
  def heat_pump_loops(model)
    model.getHeatPumpPlantLoopEIRHeatings.map { |heat_pump| heat_pump.plantLoop.get }.uniq(&:handle).sort_by(&:nameString)
  end

  def heat_pumps(loop)
    loop.supplyComponents('OS:HeatPump:PlantLoop:EIR:Heating'.to_IddObjectType).map { |component| component.to_HeatPumpPlantLoopEIRHeating.get }
  end

  def boilers(model)
    model.getBoilerHotWaters.sort_by(&:nameString)
  end

  # what a loop's setpoint managers ask for all year, one value for each manager
  def setpoints(loop)
    loop.supplyOutletNode.setpointManagers.map do |manager|
      schedule = manager.to_SetpointManagerScheduled.get.schedule
      next schedule.to_ScheduleConstant.get.value if schedule.to_ScheduleConstant.is_initialized

      ruleset = schedule.to_ScheduleRuleset.get
      values = [ruleset.defaultDaySchedule, *ruleset.scheduleRules.map(&:daySchedule)].flat_map(&:values).uniq
      assert_equal(1, values.size)
      values.first
    end
  end

  # what the water comes from that enters a component on the supply side of a loop
  def upstream_of(component)
    inlet = component.respond_to?(:supplyInletModelObject) ? component.supplyInletModelObject : component.inletModelObject
    inlet.get.to_Node.get.inletModelObject.get
  end

  # Check a loop the measure adds: its equipment and where that is, its settings, and the program that turns it off in the cold.
  # @param loop [OpenStudio::Model::PlantLoop] the loop
  # @param setpoint_c [Float] temperature of the hot water
  # @param cutoff_c [Float] outdoor air temperature at and below which the heat pumps are off
  # @param heating_loop [OpenStudio::Model::PlantLoop] the loop the heat pumps heat
  # @return [OpenStudio::Model::HeatExchangerFluidToFluid] the heat exchanger that joins the loop with the hot water loop
  def assert_heat_pump_loop(loop, setpoint_c: 60.0, cutoff_c: -20.555556, heating_loop: hot_water_loop(loop.model))
    assert_equal('Heating', loop.sizingPlant.loopType)
    assert_in_delta(setpoint_c, loop.sizingPlant.designLoopExitTemperature, 1e-6)
    assert_equal(1, setpoints(loop).size)
    assert_in_delta(setpoint_c, setpoints(loop).first, 1e-6)
    assert_equal('SequentialLoad', loop.loadDistributionScheme)
    assert_in_delta(100.0, loop.maximumLoopTemperature, 1e-6)
    assert_in_delta(10.0, loop.minimumLoopTemperature, 1e-6)

    # supply side: one constant speed pump with a head of 15 ft, and nothing but heat pumps, each on a branch of its own
    supply = loop.supplyComponents.map { |component| component.iddObjectType.valueName }.reject { |type| type.match?(/Node|Connector|Pipe/) }
    assert_equal({ 'OS_Pump_ConstantSpeed' => 1, 'OS_HeatPump_PlantLoop_EIR_Heating' => heat_pumps(loop).size }, supply.tally)
    pump = loop.supplyComponents('OS:Pump:ConstantSpeed'.to_IddObjectType).first.to_PumpConstantSpeed.get
    assert_in_delta(15.0, OpenStudio.convert(pump.ratedPumpHead, 'Pa', 'ftH_{2}O').get, 0.01)
    assert(pump.isRatedFlowRateAutosized)
    assert_equal(loop.supplyInletNode.handle, pump.inletModelObject.get.handle)
    heat_pumps(loop).each { |heat_pump| assert_equal('OS_Connector_Splitter', upstream_of(heat_pump).iddObjectType.valueName) }

    # demand side: one heat exchanger, a bypass, and a pipe that loses the heat of the pump to a room of 70 F
    exchangers = loop.demandComponents('OS:HeatExchanger:FluidToFluid'.to_IddObjectType).map { |component| component.to_HeatExchangerFluidToFluid.get }
    assert_equal(1, exchangers.size)
    exchanger = exchangers.first
    assert_equal('Ideal', exchanger.heatExchangeModelType)
    assert_equal('UncontrolledOn', exchanger.controlType)
    assert_equal('LoopToLoop', exchanger.heatTransferMeteringEndUseType)
    assert_equal(heating_loop.handle, exchanger.plantLoop.get.handle)
    assert_equal(loop.handle, exchanger.secondaryPlantLoop.get.handle)
    pipes = loop.demandComponents('OS:Pipe:Indoor'.to_IddObjectType)
    assert_equal(1, pipes.size)
    pipe = pipes.first.to_PipeIndoor.get
    # TODO: 100 m of pipe, whatever the size of the building
    assert_in_delta(100.0, pipe.pipeLength, 1e-6)
    assert_in_delta(0.05, pipe.pipeInsideDiameter, 1e-6)
    assert_equal('Schedule', pipe.environmentType)
    assert_in_delta(21.1111, pipe.ambientTemperatureSchedule.get.to_ScheduleRuleset.get.defaultDaySchedule.values.first, 1e-6)
    assert_in_delta(0.3, pipe.ambientAirVelocitySchedule.get.to_ScheduleRuleset.get.defaultDaySchedule.values.first, 1e-6)
    layers = pipe.construction.get.to_Construction.get.layers.map { |layer| layer.to_StandardOpaqueMaterial.get }
    assert_equal(2, layers.size)
    # half an inch of insulation, and a copper wall of 0.045 in
    assert_in_delta(0.0127, layers[0].thickness, 1e-6)
    assert_in_delta(0.066344, layers[0].thermalConductivity, 1e-5)
    assert_in_delta(0.001143, layers[1].thickness, 1e-6)
    assert_in_delta(386.0, layers[1].thermalConductivity, 1e-6)
    # what enters the demand side goes through it, whether it then takes the bypass or not
    assert_equal('OS_Connector_Splitter', loop.demandSplitter.iddObjectType.valueName)
    assert_equal(loop.demandSplitter.inletModelObject.get.handle, pipe.outletModelObject.get.handle)

    # a bypass beside the heat pumps, and one beside the heat exchanger
    [loop.supplySplitter, loop.demandSplitter].each do |splitter|
      starts = splitter.outletModelObjects.map { |node| node.to_Node.get.outletModelObject.get.iddObjectType.valueName }
      assert_equal(1, starts.count('OS_Pipe_Adiabatic'), starts.join(', '))
    end

    assert_cutoff(loop, cutoff_c)
    exchanger
  end

  # Check that a loop is on while the outdoor air is warmer than a temperature, and off otherwise.
  def assert_cutoff(loop, cutoff_c)
    model = loop.model
    managers = loop.availabilityManagers
    assert_equal(1, managers.size)
    schedule = managers.first.to_AvailabilityManagerScheduled.get.schedule
    assert(schedule.to_ScheduleConstant.is_initialized)
    assert_in_delta(1.0, schedule.to_ScheduleConstant.get.value, 1e-9)
    assert(model.getOutputVariables.any? { |variable| variable.variableName == 'Schedule Value' && variable.keyValue == schedule.nameString })

    actuators = model.getEnergyManagementSystemActuators.select { |actuator| actuator.actuatedComponent.is_initialized && actuator.actuatedComponent.get.handle == schedule.handle }
    assert_equal(1, actuators.size)
    actuator = actuators.first
    assert_equal(['Schedule:Constant', 'Schedule Value'], [actuator.actuatedComponentType, actuator.actuatedComponentControlType])
    programs = model.getEnergyManagementSystemPrograms.select { |program| program.body.include?(actuator.handle.to_s) || program.body.match?(/\b#{actuator.nameString}\b/) }
    assert_equal(1, programs.size)
    program = programs.first
    body = program.body.gsub(/\{[0-9a-f-]{36}\}/i) { |handle| model.getObject(OpenStudio.toUUID(handle)).get.nameString }.split.join(' ')
    parts = body.match(/\AIF (\w+) > (-?[\d.]+) SET #{actuator.nameString} = 1 ELSE SET #{actuator.nameString} = 0 ENDIF\z/)
    refute_nil(parts, body)
    assert_in_delta(cutoff_c, parts[2].to_f, 1e-5)
    sensor = model.getEnergyManagementSystemSensorByName(parts[1]).get
    assert_equal('Site Outdoor Air Drybulb Temperature', sensor.outputVariableOrMeterName)
    assert_equal('Environment', sensor.keyName)
    calling = model.getEnergyManagementSystemProgramCallingManagers.select { |manager| manager.programs.any? { |called| called.handle == program.handle } }
    assert_equal(['BeginZoneTimestepAfterInitHeatBalance'], calling.map(&:callingPoint))
  end

  # check the number and the capacity of the heat pumps of a loop
  def assert_units(loop, count, capacity_w, delta: 0.05)
    assert_equal(count, heat_pumps(loop).size)
    heat_pumps(loop).each { |heat_pump| assert_in_delta(capacity_w, heat_pump.referenceCapacity.get, delta) }
  end

  # ---- arguments ----

  def test_arguments_and_defaults
    # argument defaults without anything in the model to take them from
    expected = { 'keep_setpoint' => 'false', 'hw_setpoint_F' => 140.0, 'autosize_hc' => 'true', 'sizing_method' => 'Outdoor Air Temperature', 'hp_sizing_temp' => 32.0,
                 'hp_sizing_per' => 70.0, 'hp_des_cap' => 40.0, 'bu_type' => 'Existing Boiler', 'hpwh_cutoff_T' => -5.0, 'hpwh_Design_OAT' => 47.0, 'cop' => 2.85 }
    arguments = ReplaceBoilerWithHeatPump.new.arguments(OpenStudio::Model::Model.new)
    assert_equal(expected.keys, arguments.map(&:name))
    arguments.each do |argument|
      default = expected[argument.name]
      value = argument.defaultValueAsString
      default.is_a?(Float) ? assert_in_delta(default, value.to_f, 1e-6, argument.name) : assert_equal(default, value, argument.name)
    end
    choices = {}
    arguments.each { |argument| choices[argument.name] = argument.choiceValues.map(&:to_s) if ['sizing_method', 'bu_type'].include?(argument.name) }
    assert_equal({ 'sizing_method' => ['Percentage of Peak Load', 'Outdoor Air Temperature'], 'bu_type' => ['Existing Boiler', 'New Electric Resistance Heater'] }, choices)

    # sizing temperature: the heating design temperature, but not below 17 F. Percentage: the share of the peak load at -8.6 C,
    # where the load falls from the boiler's capacity at the design temperature to nothing at 60 F
    { -20.0 => [17.0, 67.9], -10.0 => [17.0, 94.5], 0.0 => [32.0, 100.0], 5.0 => [41.0, 100.0] }.each do |design_temp_c, (temp_f, percent)|
      arguments = ReplaceBoilerWithHeatPump.new.arguments(boiler_model(design_temp_c: design_temp_c))
      defaults = arguments.to_h { |argument| [argument.name, argument.defaultValueAsString.to_f] }
      assert_in_delta(temp_f, defaults['hp_sizing_temp'], 1e-6)
      assert_in_delta(percent, defaults['hp_sizing_per'], 1e-6)
    end
  end

  # ---- what the measure does not apply to ----

  def test_not_applicable
    no_boiler = OpenStudio::Model::Model.new
    add_plant_loop(no_boiler, 'Hot Water Loop', 'Heating', 82.0, 11.0)
    models = {
      'no hot water boiler' => [no_boiler, /No hot water boiler found/],
      'an oil boiler' => [boiler_model(fuel: 'FuelOilNo2'), /No natural gas hot water boiler/],
      'an electric boiler' => [boiler_model(fuel: 'Electricity'), /No natural gas hot water boiler/],
      # TODO: the measure finds the loop by this one name, and leaves the boilers of a loop with another name
      'a loop with another name' => [boiler_model(loop_name: 'Heating Water Loop'), /No natural gas hot water boiler/]
    }
    models.each do |what, (model, message)|
      before = [model.getPlantLoops.size, model.getBoilerHotWaters.map { |boiler| [boiler.fuelType, boiler.nominalThermalEfficiency] }]
      result, returned = apply_measure(model)
      assert_result('NA', result)
      assert(returned, what)
      assert(result.stepInfo.any? { |info| info.match?(message) }, what)
      assert_equal(before, [model.getPlantLoops.size, model.getBoilerHotWaters.map { |boiler| [boiler.fuelType, boiler.nominalThermalEfficiency] }], what)
      assert_empty(model.getHeatPumpPlantLoopEIRHeatings, what)
      assert_empty(model.getEnergyManagementSystemPrograms, what)
      model.getPlantLoops.each do |loop|
        assert_in_delta(82.0, setpoints(loop).first, 1e-6)
        assert_in_delta(82.0, loop.sizingPlant.designLoopExitTemperature, 1e-6)
        assert_in_delta(0.004, loop.supplyComponents('OS:Pump:VariableSpeed'.to_IddObjectType).first.to_PumpVariableSpeed.get.ratedFlowRate.get, 1e-9)
      end
    end
  end

  # ---- what the measure adds ----

  def test_heat_pump_loop
    model = boiler_model
    result, returned = apply_measure(model)
    assert_result('Success', result)
    assert(returned)
    assert_equal('The building started with 1 hot water boilers.', result.stepInitialCondition.get)
    assert_equal('The building finished with 1 hot water boilers and 5 heat pump water heater(s).', result.stepFinalCondition.get)
    assert_empty(result.stepWarnings)

    assert_equal(2, model.getPlantLoops.size)
    loops = heat_pump_loops(model)
    assert_equal(1, loops.size)
    assert_equal('Heat Pump Loop', loops.first.nameString)
    exchanger = assert_heat_pump_loop(loops.first)

    # the heat exchanger preheats the water of the boiler, on the same branch
    boiler = boilers(model).first
    assert_equal(exchanger.handle, upstream_of(boiler).handle)
    assert_equal('OS_Connector_Splitter', exchanger.supplyInletModelObject.get.to_Node.get.inletModelObject.get.iddObjectType.valueName)
    assert_equal(hot_water_loop(model).handle, boiler.plantLoop.get.handle)

    # each heat pump
    assert_units(loops.first, 5, 40_000.0)
    heat_pumps(loops.first).each do |heat_pump|
      assert_equal('AirSource', heat_pump.condenserType)
      assert_in_delta(2.85, heat_pump.referenceCoefficientofPerformance, 1e-9)
      assert(heat_pump.isLoadSideReferenceFlowRateAutosized)
      assert(heat_pump.isSourceSideReferenceFlowRateAutosized)
      # functions of the hot water temperature and the outdoor air temperature: at 140 F water, 17 F and 47 F outdoor air
      capacity = heat_pump.capacityModifierFunctionofTemperatureCurve.to_CurveBiquadratic.get
      assert_in_delta(0.695737, capacity.evaluate(60.0, -25.0 / 3.0), 1e-6)
      assert_in_delta(0.980896, capacity.evaluate(60.0, 25.0 / 3.0), 1e-6)
      input = heat_pump.electricInputtoOutputRatioModifierFunctionofTemperatureCurve.to_CurveBiquadratic.get
      assert_in_delta(1.386621, input.evaluate(60.0, -25.0 / 3.0), 1e-6)
      assert_in_delta(1.038688, input.evaluate(60.0, 25.0 / 3.0), 1e-6)
      [capacity, input].each do |curve|
        assert_equal([-40.0, 100.0, -40.0, 100.0], [curve.minimumValueofx, curve.maximumValueofx, curve.minimumValueofy, curve.maximumValueofy])
        assert_equal([0.05, 10.0], [curve.minimumCurveOutput.get, curve.maximumCurveOutput.get])
      end
      part_load = heat_pump.electricInputtoOutputRatioModifierFunctionofPartLoadRatioCurve.to_CurveQuadratic.get
      { 1.0 => 1.0, 0.5 => 1.125, 0.0 => 1.25 }.each { |ratio, value| assert_in_delta(value, part_load.evaluate(ratio), 1e-9) }
    end
  end

  # ---- size of the heat pumps ----

  # The load is taken to fall from the capacity of the boiler at the heating design temperature to nothing at 60 F. The heat pumps
  # carry it at the sizing temperature. Their rated capacity is that divided by the capacity curve there and by a factor for defrost.
  # The capacities were worked out by hand from this, and from the coefficients of the curve.
  def test_heat_pump_capacity
    # one unit for all, so that its capacity is the total. The boiler has 200 kW
    one_unit = { hp_des_cap: 1000.0 }
    percent = { sizing_method: 'Percentage of Peak Load' }
    cases = [
      # sized at 17 F, with a design temperature of -20 C
      [{}, {}, 197_094.18],
      [{ capacity_w: 30_000.0 }, {}, 29_564.13],
      # half the load, which is that at -2.22 C
      [{}, percent.merge(hp_sizing_per: 50.0), 127_873.06],
      [{}, { hp_sizing_per: 50.0 }, 197_094.18],
      [{}, percent.merge(hp_sizing_per: 50.0, hp_sizing_temp: 40.0), 127_873.06],
      # colder water
      [{}, { hw_setpoint_F: 120.0 }, 197_367.57],
      # the heat pumps are off at the sizing temperature: sized for the load at the cutoff of 30 F
      [{}, { hpwh_cutoff_T: 30.0 }, 117_132.81],
      # not colder than the design temperature, where the load is that of the boiler
      [{ design_temp_c: 2.0 }, { hp_sizing_temp: 17.0 }, 234_535.14],
      # without a design temperature it is taken as 0 C
      [{ design_temp_c: nil }, { hp_sizing_temp: 17.0 }, 244_178.40],
      # defrost: none above 47 F, 2% at 47 F, 6.4% at 30 F, 11.7% at 15 F
      # TODO: the factor is that at the temperature the rating is for, and not that at the temperature the heat pumps are sized at
      [{}, { hpwh_Design_OAT: 50.0 }, 193_152.30],
      [{}, { hpwh_Design_OAT: 30.0 }, 206_422.31],
      [{}, { hpwh_Design_OAT: 15.0 }, 218_662.98]
    ]
    cases.each do |building, arguments, capacity_w|
      model = boiler_model(**building)
      result, = apply_measure(model, one_unit.merge(arguments))
      assert_result('Success', result)
      assert_equal(1, heat_pump_loops(model).size)
      assert_units(heat_pump_loops(model).first, 1, capacity_w, delta: 0.5)
    end
  end

  # TODO: of several design days of 99.6% (of two places, say) the first the model gives counts, whichever is the colder. The order
  # is that of their handles, so a model that is built again can give another
  def test_several_design_days
    model = boiler_model
    add_design_day(model, 'Other City Ann Htg 99.6% Condns DB', -10.0)
    temps = model.getDesignDays.select { |day| day.nameString.include?('99.6%') }.map(&:maximumDryBulbTemperature)
    assert_equal([-20.0, -10.0], temps.sort)
    result, = apply_measure(model, hp_des_cap: 1000.0, hp_sizing_temp: 17.0)
    assert_result('Success', result)
    # the load at 17 F is 23.893 K of the 35.56 K or 25.56 K between the design temperature and 60 F
    assert_units(heat_pump_loops(model).first, 1, { -20.0 => 197_094.18, -10.0 => 274_204.72 }[temps.first], delta: 1.0)
  end

  # the original stopped with a NoMethodError here
  def test_heat_pump_capacity_at_a_cold_rating_temperature
    { 5.0 => 227_238.00, -10.0 => 241_440.38 }.each do |rating_temp_f, capacity_w|
      model = boiler_model
      result, = apply_measure(model, hp_des_cap: 1000.0, hpwh_Design_OAT: rating_temp_f)
      assert_result('Success', result)
      assert_units(heat_pump_loops(model).first, 1, capacity_w, delta: 0.5)
    end
  end

  def test_number_of_heat_pumps
    # 197.1 kW in units of the size asked for. One that is enough for all is no larger than needed
    { 40.0 => [5, 40_000.0], 100.0 => [2, 100_000.0], 197.0 => [2, 197_000.0], 198.0 => [1, 197_094.18] }.each do |unit_kw, (count, capacity_w)|
      model = boiler_model
      result, = apply_measure(model, hp_des_cap: unit_kw, cop: 3.1)
      assert_result('Success', result)
      loop = heat_pump_loops(model).first
      assert_units(loop, count, capacity_w, delta: 0.5)
      heat_pumps(loop).each { |heat_pump| assert_in_delta(3.1, heat_pump.referenceCoefficientofPerformance, 1e-9) }
      assert_match(/and #{count} heat pump water heater/, result.stepFinalCondition.get)
    end
  end

  def test_sizing_messages
    cold = /is lower than the cutoff point/
    warm = /is lower than heating design temperatuure/
    result, = apply_measure(boiler_model)
    refute_info(result, cold)
    refute_info(result, warm)
    assert_info(result, /Winter design day temperature is +-20\.0 oC/)
    assert_info(result, /Boiler capacity is equal to 200000\.0 W/)
    assert_info(result, /Target heat pump capacity at the sizing OAT is 134383\.2\d* W/)
    assert_info(result, /The rated heat pump capacity at the design condition is 197094\.1\d* W/)
    result, = apply_measure(boiler_model, hpwh_cutoff_T: 30.0)
    assert_info(result, cold)
    result, = apply_measure(boiler_model(design_temp_c: 2.0), hp_sizing_temp: 17.0)
    assert_info(result, warm)
    result, = apply_measure(boiler_model(design_temp_c: nil))
    assert_info(result, /Winter design day temperature not found/)
  end

  def test_cutoff_temperature
    model = boiler_model
    result, = apply_measure(model, hpwh_cutoff_T: 23.0)
    assert_result('Success', result)
    assert_cutoff(heat_pump_loops(model).first, -5.0)
  end

  # ---- backup ----

  def test_backup
    { 'Existing Boiler' => ['NaturalGas', 0.8], 'New Electric Resistance Heater' => ['Electricity', 1.0] }.each do |type, expected|
      model = boiler_model
      add_boiler(hot_water_loop(model), 'Oil Boiler', 50_000.0, fuel: 'FuelOilNo2')
      other = add_plant_loop(model, 'Other Loop', 'Heating', 82.0, 11.0)
      add_boiler(other, 'Other Boiler', 50_000.0)
      result, = apply_measure(model, bu_type: type)
      assert_result('Success', result)
      state = boilers(model).to_h { |boiler| [boiler.nameString, [boiler.fuelType, boiler.nominalThermalEfficiency]] }
      # the backup is a boiler of the size of the old one. Other boilers stay as they are
      assert_equal({ 'Boiler 1' => expected, 'Oil Boiler' => ['FuelOilNo2', 0.8], 'Other Boiler' => ['NaturalGas', 0.8] }, state)
      assert_in_delta(200_000.0, model.getBoilerHotWaterByName('Boiler 1').get.nominalCapacity.get, 1e-6)
      assert_equal(1, heat_pump_loops(model).size)
      assert_equal(1, model.getHeatExchangerFluidToFluids.size)
      # nothing is put in front of the oil boiler
      assert_equal('OS_Connector_Splitter', upstream_of(model.getBoilerHotWaterByName('Oil Boiler').get).iddObjectType.valueName)
      assert_in_delta(82.0, setpoints(other).first, 1e-6)
    end
  end

  def test_several_boilers
    model = boiler_model(boilers: 2)
    model.getBoilerHotWaterByName('Boiler 2').get.setNominalCapacity(100_000.0)
    result, = apply_measure(model, bu_type: 'New Electric Resistance Heater')
    assert_result('Success', result)
    # each boiler has heat pumps for its own capacity on a loop of its own
    loops = heat_pump_loops(model)
    assert_equal(['Heat Pump Loop', 'Heat Pump Loop 1'], loops.map(&:nameString))
    served = loops.to_h do |loop|
      exchanger = assert_heat_pump_loop(loop)
      [exchanger.supplyOutletModelObject.get.to_Node.get.outletModelObject.get.nameString, heat_pumps(loop).size]
    end
    # 197.1 kW and 98.5 kW, in units of 40 kW
    assert_equal({ 'Boiler 1' => 5, 'Boiler 2' => 3 }, served)
    assert_equal(8, model.getHeatPumpPlantLoopEIRHeatings.map(&:nameString).uniq.size)
    assert_equal([['Electricity', 1.0]] * 2, boilers(model).map { |boiler| [boiler.fuelType, boiler.nominalThermalEfficiency] })
    assert_in_delta(60.0, setpoints(hot_water_loop(model)).first, 1e-6)
    assert_match(/2 hot water boilers and 8 heat pump/, result.stepFinalCondition.get)
  end

  # TODO: one heat pump for a first boiler that needs less than a unit sets the unit size of the boilers after it: the second here
  # has four units of 29.6 kW, and three of 40 kW were meant
  def test_unit_size_after_a_small_boiler
    model = boiler_model(boilers: 2)
    { 'Boiler 1' => 30_000.0, 'Boiler 2' => 100_000.0 }.each { |name, capacity_w| model.getBoilerHotWaterByName(name).get.setNominalCapacity(capacity_w) }
    result, = apply_measure(model)
    assert_result('Success', result)
    loops = heat_pump_loops(model)
    assert_equal(2, loops.size)
    assert_units(loops[0], 1, 29_564.13, delta: 0.5)
    assert_units(loops[1], 4, 29_564.13, delta: 0.5)
  end

  # ---- hot water temperature ----

  # what is hard sized of the loads of {add_loads}, by name
  def hard_sized(loads)
    sized = {}
    loads[:coils].each { |coil| sized["#{coil.nameString} UA"] = !coil.isUFactorTimesAreaValueAutosized }
    loads[:coils].each { |coil| sized["#{coil.nameString} flow"] = !coil.isMaximumWaterFlowRateAutosized }
    loads[:coils].each { |coil| sized["#{coil.nameString} capacity"] = !coil.isRatedCapacityAutosized }
    baseboard = loads[:baseboard_coil]
    sized['baseboard UA'] = !baseboard.isUFactorTimesAreaValueAutosized
    sized['baseboard flow'] = !baseboard.isMaximumWaterFlowRateAutosized
    sized['baseboard capacity'] = !baseboard.isHeatingDesignCapacityAutosized
    (loads[:terminals] + loads[:zone_units]).each do |unit|
      autosized = [:isMaximumHotWaterOrSteamFlowRateAutosized, :isMaximumHotWaterorSteamFlowRateAutosized, :isMaximumHotWaterFlowRateAutosized].find { |reader| unit.respond_to?(reader) }
      sized["#{unit.iddObjectType.valueName} flow"] = !unit.public_send(autosized)
    end
    sized['sizing system'] = !loads[:sizing_system].isHeatingDesignCapacityAutosized
    sized
  end

  def test_new_setpoint_and_autosized_coils
    model = boiler_model
    loads = add_loads(model)
    result, = apply_measure(model)
    assert_result('Success', result)

    # 140 F, and the temperature difference the loop had
    hot = loads[:hot]
    assert_equal(1, setpoints(hot).size)
    assert_in_delta(60.0, setpoints(hot).first, 1e-6)
    assert_in_delta(60.0, hot.sizingPlant.designLoopExitTemperature, 1e-6)
    assert_in_delta(11.0, hot.sizingPlant.loopDesignTemperatureDifference, 1e-6)
    assert_equal(['Hot Water Loop Setpoint Manager'], hot.supplyOutletNode.setpointManagers.map(&:nameString))

    # every coil on it, and the flow of the unit each is in, is sized again for that
    sized = hard_sized(loads)
    assert_equal(27 + 3 + 8 + 1, sized.size)
    assert_empty(sized.select { |_name, hard| hard }.keys)
    loads[:coils].each do |coil|
      assert_in_delta(60.0, coil.ratedInletWaterTemperature, 1e-6)
      assert_in_delta(49.0, coil.ratedOutletWaterTemperature, 1e-6)
    end
    hot_pump = hot.supplyComponents('OS:Pump:VariableSpeed'.to_IddObjectType).first.to_PumpVariableSpeed.get
    assert(hot_pump.isRatedFlowRateAutosized)
    assert(hot_pump.isRatedPowerConsumptionAutosized)

    # what uses no hot water keeps its size
    refute(loads[:electric_terminal].isMaximumHotWaterorSteamFlowRateAutosized)
    refute(loads[:fan_coil].isMaximumColdWaterFlowRateAutosized)
    loads[:cooling_coils].each { |coil| refute(coil.isDesignWaterFlowRateAutosized) }
    assert_in_delta(6.7, setpoints(loads[:chilled]).first, 1e-6)
    assert_in_delta(6.7, loads[:chilled].sizingPlant.designLoopExitTemperature, 1e-6)
    # TODO: the pumps of all loops are autosized, those of chilled and service water too, though nothing changes there
    [loads[:service_pump], loads[:chilled].supplyComponents('OS:Pump:VariableSpeed'.to_IddObjectType).first.to_PumpVariableSpeed.get].each do |pump|
      assert(pump.isRatedFlowRateAutosized)
      assert(pump.isRatedPowerConsumptionAutosized)
    end
  end

  def test_new_setpoint_without_autosizing
    model = boiler_model
    loads = add_loads(model)
    result, = apply_measure(model, hw_setpoint_F: 131.0, autosize_hc: false)
    assert_result('Success', result)
    assert_in_delta(55.0, setpoints(loads[:hot]).first, 1e-6)
    assert_heat_pump_loop(heat_pump_loops(model).first, setpoint_c: 55.0)
    # TODO: the design temperature of the loop stays that of the old setpoint as well
    assert_in_delta(82.0, loads[:hot].sizingPlant.designLoopExitTemperature, 1e-6)
    assert_empty(hard_sized(loads).reject { |_name, hard| hard }.keys)
    loads[:coils].each { |coil| assert_in_delta(82.0, coil.ratedInletWaterTemperature, 1e-6) }
    refute(loads[:service_pump].isRatedFlowRateAutosized)
  end

  def test_keep_setpoint
    model = boiler_model
    loads = add_loads(model)
    loads[:hot].supplyOutletNode.setpointManagers.first.to_SetpointManagerScheduled.get.setSchedule(constant_schedule(model, 'Old Setpoint', 65.0))
    # the setpoint argument is not used, nor is the wish to autosize
    result, = apply_measure(model, keep_setpoint: true, hw_setpoint_F: 131.0, autosize_hc: true, hp_des_cap: 1000.0)
    assert_result('Success', result)
    assert_in_delta(65.0, setpoints(loads[:hot]).first, 1e-6)
    assert_heat_pump_loop(heat_pump_loops(model).first, setpoint_c: 65.0)
    # 134383 W at 17 F, where 65 C water leaves 0.697331 of the capacity, and 2% for defrost
    assert_units(heat_pump_loops(model).first, 1, 196_643.75, delta: 0.5)
    assert_in_delta(82.0, loads[:hot].sizingPlant.designLoopExitTemperature, 1e-6)
    assert_empty(hard_sized(loads).reject { |_name, hard| hard }.keys)
  end

  # TODO: a setpoint that changes over the day becomes constant at its first value
  def test_keep_setpoint_that_changes_over_the_day
    model = boiler_model
    schedule = constant_schedule(model, 'Old Setpoint', 55.0)
    schedule.defaultDaySchedule.addValue(OpenStudio::Time.new(0, 8, 0, 0), 65.0)
    hot_water_loop(model).supplyOutletNode.setpointManagers.first.to_SetpointManagerScheduled.get.setSchedule(schedule)
    result, = apply_measure(model, keep_setpoint: true)
    assert_result('Success', result)
    assert_in_delta(65.0, setpoints(hot_water_loop(model)).first, 1e-6)
    assert_heat_pump_loop(heat_pump_loops(model).first, setpoint_c: 65.0)
  end

  # TODO: a manager that limits the temperature gets the setpoint as well
  def test_several_setpoint_managers
    { { keep_setpoint: false } => 60.0, { keep_setpoint: true } => 82.0 }.each do |arguments, setpoint_c|
      model = boiler_model
      hot = hot_water_loop(model)
      limit = OpenStudio::Model::SetpointManagerScheduled.new(model, constant_schedule(model, 'Highest Temperature', 82.0))
      limit.setName('Hot Water Loop Limit')
      limit.setControlVariable('MaximumTemperature')
      assert(limit.addToNode(hot.supplyOutletNode))
      result, = apply_measure(model, arguments)
      assert_result('Success', result)
      managers = hot.supplyOutletNode.setpointManagers.to_h { |manager| [manager.nameString, manager.to_SetpointManagerScheduled.get.controlVariable] }
      assert_equal({ 'Hot Water Loop Setpoint Manager' => 'Temperature', 'Hot Water Loop Limit' => 'MaximumTemperature' }, managers)
      setpoints(hot).each { |value| assert_in_delta(setpoint_c, value, 1e-6) }
      assert_equal(1, hot.supplyOutletNode.setpointManagers.map { |manager| manager.to_SetpointManagerScheduled.get.schedule.nameString }.uniq.size)
    end
  end

  # pumps of a constant speed are sized again as well
  def test_constant_speed_pump
    { true => true, false => false }.each do |autosize, autosized|
      model = boiler_model
      pump = OpenStudio::Model::PumpConstantSpeed.new(model)
      pump.setRatedFlowRate(0.004)
      pump.setRatedPowerConsumption(500.0)
      hot_water_loop(model).supplyComponents('OS:Pump:VariableSpeed'.to_IddObjectType).each { |old| old.to_PumpVariableSpeed.get.remove }
      assert(pump.addToNode(hot_water_loop(model).supplyInletNode))
      result, = apply_measure(model, autosize_hc: autosize)
      assert_result('Success', result)
      assert_equal([autosized, autosized], [pump.isRatedFlowRateAutosized, pump.isRatedPowerConsumptionAutosized])
    end
  end

  # A unitary system of an old model can have no method for its heating flow, with which the sizing run would stop.
  def test_unitary_system_without_a_heating_flow_method
    model = boiler_model
    blank, stated = Array.new(2) { OpenStudio::Model::AirLoopHVACUnitarySystem.new(model) }
    field = blank.iddObject.getFieldIndex('Supply Air Flow Rate Method During Heating Operation').get
    assert(blank.setString(field, ''))
    assert_equal('', blank.supplyAirFlowRateMethodDuringHeatingOperation)
    stated.setSupplyAirFlowRateDuringHeatingOperation(0.5)
    result, = apply_measure(model)
    assert_result('Success', result)
    assert_equal('SupplyAirFlowRate', blank.supplyAirFlowRateMethodDuringHeatingOperation)
    assert(blank.isSupplyAirFlowRateDuringHeatingOperationAutosized)
    assert_in_delta(0.5, stated.supplyAirFlowRateDuringHeatingOperation.get, 1e-9)
    assert_equal(1, result.stepInfo.count { |message| message.include?('MethodDuringHeatingOperation is reset') })
  end

  def test_hot_setpoint_warning
    result, = apply_measure(boiler_model, hw_setpoint_F: 160.0)
    assert_result('Success', result)
    assert_empty(result.stepWarnings)
    result, = apply_measure(boiler_model, hw_setpoint_F: 165.0)
    assert_result('Success', result)
    assert(result.stepWarnings.any? { |warning| warning.include?('165.0F is above or near the limit of the HP performance curves') })
  end

  # ---- other loops named like the hot water loop, and names that are taken ----

  # TODO: a loop that only has the name of the hot water loop in its own gets the design temperature, and its coils the rating, of a
  # setpoint it does not get
  def test_other_loop_named_like_the_hot_water_loop
    model = boiler_model
    other = add_plant_loop(model, 'Reheat Hot Water Loop 2', 'Heating', 82.0, 20.0)
    coil = OpenStudio::Model::CoilHeatingWater.new(model, model.alwaysOnDiscreteSchedule)
    coil.setUFactorTimesAreaValue(500.0)
    assert(other.addDemandBranchForComponent(coil))
    add_boiler(other, 'Other Boiler', 50_000.0)
    result, = apply_measure(model)
    assert_result('Success', result)
    assert_in_delta(60.0, other.sizingPlant.designLoopExitTemperature, 1e-6)
    assert_in_delta(82.0, setpoints(other).first, 1e-6)
    assert(coil.isUFactorTimesAreaValueAutosized)
    assert_in_delta(60.0, coil.ratedInletWaterTemperature, 1e-6)
    assert_in_delta(40.0, coil.ratedOutletWaterTemperature, 1e-6)
    # it gets no heat pumps
    assert_equal(1, heat_pump_loops(model).size)
    assert_equal(['Boiler 1'], model.getHeatExchangerFluidToFluids.map { |exchanger| exchanger.supplyOutletModelObject.get.to_Node.get.outletModelObject.get.nameString })
  end

  def test_names_that_are_taken
    model = boiler_model
    # names of things from an earlier measure, or of a water source heat pump system
    other = add_plant_loop(model, 'Heat Pump Loop', 'Heating', 25.0, 5.0)
    OpenStudio::Model::EnergyManagementSystemSensor.new(model, 'Site Outdoor Air Drybulb Temperature').setName('OATVestibule')
    model.getEnergyManagementSystemSensors.first.setKeyName('Environment')
    result, = apply_measure(model)
    assert_result('Success', result)
    loops = heat_pump_loops(model)
    assert_equal(1, loops.size)
    assert_equal('Heat Pump Loop 1', loops.first.nameString)
    assert_heat_pump_loop(loops.first)
    assert_equal('Heat Pump Loop', other.nameString)
    assert_in_delta(25.0, setpoints(other).first, 1e-6)
    assert_empty(other.demandComponents('OS:HeatExchanger:FluidToFluid'.to_IddObjectType))
  end

  # ---- refusals ----

  def test_boiler_without_capacity
    # one boiler has a capacity, so the measure makes no sizing run, and the other has none
    model = boiler_model(boilers: 2)
    model.getBoilerHotWaterByName('Boiler 2').get.autosizeNominalCapacity
    before = model.numObjects
    result, returned = apply_measure(model)
    assert_result('Fail', result)
    refute(returned)
    assert_equal(before, model.numObjects, 'the model is left as it was')
    assert(result.stepErrors.any? { |error| error.include?('For Boiler 2 capacity is not available') }, result.stepErrors.join(' | '))
  end

  # Nothing to size heat pumps for. The original reported success, and added a loop with a pump and a heat exchanger but no heat pump
  def test_no_load_for_the_heat_pumps
    percent = { sizing_method: 'Percentage of Peak Load' }
    [{ hp_sizing_temp: 100.0 }, { hpwh_cutoff_T: 70.0 }, percent.merge(hp_sizing_per: 0.0)].each do |arguments|
      model = boiler_model(boilers: 2)
      before = model.numObjects
      result, returned = apply_measure(model, arguments)
      assert_result('Fail', result)
      refute(returned)
      assert_equal(before, model.numObjects, 'the model is left as it was')
      assert(result.stepErrors.any? { |error| error.include?('no load to size the heat pumps of Boiler 1 for') }, result.stepErrors.join(' | '))
    end
  end

  # a spec that cannot be applied
  def test_failed_spec
    refused = ->(*) { raise ArgumentError, 'the spec is wrong' }
    result, returned = OpenstudioStandards::HVAC.stub(:apply_hvac, refused) { apply_measure(boiler_model) }
    assert_result('Fail', result)
    refute(returned)
    assert(result.stepErrors.any? { |error| error.include?('Could not add the heat pumps: the spec is wrong') }, result.stepErrors.join(' | '))
  end

  # hot water loops the measure cannot give a setpoint, or sizes. The original stopped with a NoMethodError or a TypeError here
  def test_setpoints_and_coils_it_cannot_change
    reset = boiler_model
    hot = hot_water_loop(reset)
    hot.supplyOutletNode.setpointManagers.first.remove
    assert(OpenStudio::Model::SetpointManagerOutdoorAirReset.new(reset).addToNode(hot.supplyOutletNode))
    constant = boiler_model
    schedule = OpenStudio::Model::ScheduleConstant.new(constant)
    schedule.setValue(65.0)
    hot_water_loop(constant).supplyOutletNode.setpointManagers.first.to_SetpointManagerScheduled.get.setSchedule(schedule)
    other_coil = boiler_model
    other = add_plant_loop(other_coil, 'Reheat Loop', 'Heating', 82.0, 11.0)
    assert(other.addDemandBranchForComponent(OpenStudio::Model::CoilHeatingWater.new(other_coil, other_coil.alwaysOnDiscreteSchedule)))
    [
      [reset, {}, /setpoint of Hot Water Loop is not on a schedule/],
      [constant, { keep_setpoint: true }, /setpoint of Hot Water Loop is not a schedule ruleset/],
      [other_coil, {}, /on a loop that is not a Hot Water Loop/]
    ].each do |model, arguments, message|
      before = model.numObjects
      result, returned = apply_measure(model, arguments)
      assert_result('Fail', result)
      refute(returned)
      assert(result.stepErrors.any? { |error| error.match?(message) }, result.stepErrors.join(' | '))
      assert_equal(before, model.numObjects, 'the model is left as it was')
    end
  end

  def test_failed_sizing_run
    model = boiler_model(capacity_w: nil)
    SkipSizingRun.answer = ->(_model) { false }
    result, returned = apply_measure(model)
    assert_result('Fail', result)
    refute(returned)
    assert_equal(1, SkipSizingRun.runs)
    assert(result.stepErrors.any? { |error| error.include?('Sizing run for Hardsize model failed') })
    assert_empty(model.getHeatPumpPlantLoopEIRHeatings)
  end

  def test_capacity_from_the_sizing_run
    model = boiler_model(capacity_w: nil)
    SkipSizingRun.answer = ->(sized) { sized.getBoilerHotWaters.all? { |boiler| boiler.setNominalCapacity(200_000.0) } }
    result, = apply_measure(model, hp_des_cap: 1000.0)
    assert_result('Success', result)
    assert_equal(1, SkipSizingRun.runs)
    assert_units(heat_pump_loops(model).first, 1, 197_094.18, delta: 0.5)
  end

  # ---- whole buildings ----

  def test_sizing_run_of_a_building
    SkipSizingRun.answer = nil
    folder = File.expand_path(File.join(File.dirname(__FILE__), 'output', name))
    FileUtils.rm_rf(folder)
    FileUtils.mkdir_p(folder)
    model = load_test_model('Warehouse_5A')
    epw = File.expand_path(File.join(File.dirname(__FILE__), '../../../tests/weather/VA_MANASSAS_724036_12.epw'))
    OpenStudio::Model::WeatherFile.setWeatherFile(model, OpenStudio::EpwFile.new(OpenStudio::Path.new(epw)))
    model.getBoilerHotWaters.each(&:autosizeNominalCapacity)
    result = Dir.chdir(folder) { apply_measure(model).first }
    assert_result('Success', result)
    assert_equal(1, SkipSizingRun.runs)
    capacity_w = model.getBoilerHotWaters.first.nominalCapacity.get
    assert_operator(capacity_w, :>, 1000.0)
    assert_info(result, /Boiler capacity is equal to #{Regexp.escape(capacity_w.to_s)} W/)
    assert_heat_pump_loop(heat_pump_loops(model).first)
    # the sizing run also hard sizes the coils, which the measure then sizes for the new temperature
    model.getCoilHeatingWaters.each { |coil| assert(coil.isUFactorTimesAreaValueAutosized) }
  end

  # boilers and heating coils of kinds of systems of ComStock, with the settings of its upgrades
  def test_buildings
    [
      # VAV reheat, chilled water, and EMS programs of its own
      ['380_vav_chiller_with_gas_boiler_reheat', { bu_type: 'New Electric Resistance Heater' }],
      # fan coils with hot water flows of their own, and a dedicated outdoor air system
      ['380_medium_office_doas_fan_coil_acc_boiler_3A', { bu_type: 'Existing Boiler' }],
      # coils of air loops and baseboards
      ['Warehouse_5A', { bu_type: 'New Electric Resistance Heater' }],
      # coils of unitary systems
      ['310_PSZ-AC with gas boiler', { bu_type: 'Existing Boiler' }]
    ].each do |name, arguments|
      model = load_test_model(name)
      programs = model.getEnergyManagementSystemPrograms.size
      loop_count = model.getPlantLoops.size
      result, = apply_measure(model, arguments)
      assert_result('Success', result)
      assert_equal(loop_count + 1, model.getPlantLoops.size, name)
      assert_equal(programs + 1, model.getEnergyManagementSystemPrograms.size, name)
      exchanger = assert_heat_pump_loop(heat_pump_loops(model).first)
      boiler = model.getBoilerHotWaters.first
      assert_equal(exchanger.handle, upstream_of(boiler).handle, name)
      assert_equal(arguments[:bu_type].start_with?('New') ? 'Electricity' : 'NaturalGas', boiler.fuelType)
      coils = model.getCoilHeatingWaters
      refute_empty(coils)
      coils.each do |coil|
        assert(coil.isUFactorTimesAreaValueAutosized && coil.isMaximumWaterFlowRateAutosized && coil.isRatedCapacityAutosized, name)
        assert_in_delta(60.0, coil.ratedInletWaterTemperature, 1e-6)
        assert_in_delta(60.0 - 11.1111, coil.ratedOutletWaterTemperature, 1e-3)
      end
      model.getCoilHeatingWaterBaseboards.each { |coil| assert(coil.isUFactorTimesAreaValueAutosized, name) }
      model.getZoneHVACFourPipeFanCoils.each { |unit| assert(unit.isMaximumHotWaterFlowRateAutosized, name) }
      model.getAirTerminalSingleDuctVAVReheats.each { |terminal| assert(terminal.isMaximumHotWaterOrSteamFlowRateAutosized, name) }
    end
  end

  # a building with a loop of water source heat pumps, which has the name the measure gives its loop, and a boiler of its own
  def test_building_with_water_source_heat_pumps
    model = load_test_model('380_wshp_boiler')
    water_source = model.getPlantLoopByName('Heat Pump Loop').get
    supplemental = model.getBoilerHotWaterByName('Heat Pump Loop Supplemental Boiler 4172kBtu/hr 0.76 Thermal Eff 4636kBtu/hr 0.8 Combustion Eff').get
    result, = apply_measure(model, bu_type: 'New Electric Resistance Heater')
    assert_result('Success', result)
    loops = heat_pump_loops(model)
    assert_equal(['Heat Pump Loop 1'], loops.map(&:nameString))
    assert_heat_pump_loop(loops.first)
    # the other loop and its boiler are left alone
    assert_equal('NaturalGas', supplemental.fuelType)
    assert_in_delta(0.793, supplemental.nominalThermalEfficiency, 0.001)
    assert_equal(water_source.handle, supplemental.plantLoop.get.handle)
    refute_equal('OS_HeatExchanger_FluidToFluid', upstream_of(supplemental).iddObjectType.valueName)
    assert(water_source.supplyOutletNode.setpointManagers.first.to_SetpointManagerScheduledDualSetpoint.is_initialized)
    assert_equal(1, model.getHeatExchangerFluidToFluids.size)
    assert_equal(['Electricity', 'NaturalGas'], boilers(model).map(&:fuelType).sort)
  end

  # an oil boiler, in a building
  def test_building_with_an_oil_boiler
    model = load_test_model('380_psz_ac_with_gas_boiler')
    loop_count = model.getPlantLoops.size
    result, = apply_measure(model)
    assert_result('NA', result)
    assert_equal(loop_count, model.getPlantLoops.size)
    assert_empty(model.getHeatPumpPlantLoopEIRHeatings)
    assert_equal('FuelOilNo2', model.getBoilerHotWaters.first.fuelType)
  end
end
