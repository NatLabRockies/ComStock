# ComStock™, Copyright (c) 2025 Alliance for Sustainable Energy, LLC. All rights reserved.
# See top level LICENSE.txt file for license terms.


require 'openstudio'
require 'openstudio/measure/ShowRunnerOutput'
require 'minitest/autorun'
require 'minitest/mock'
require_relative '../measure'
require_relative '../../../../test/helpers/minitest_helper'
require 'fileutils'

class HvacDoasHpMinisplitsTest < Minitest::Test
  # def setup
  # end

  # def teardown
  # end

  def test_number_of_arguments_and_argument_names
    # create an instance of the measure
    measure = HvacDoasHpMinisplits.new

    # make an empty model
    model = OpenStudio::Model::Model.new

    # get arguments and test that they are what we are expecting
    arguments = measure.arguments(model)
    assert_equal(3, arguments.size)
    assert_equal(['area_limit_sf', 'doas_htg_fuel', 'performance_oversizing_factor'], arguments.map(&:name))
  end

  def test_bad_argument_values
    # create an instance of the measure
    measure = HvacDoasHpMinisplits.new

    # make an empty model
    model = OpenStudio::Model::Model.new

    # get arguments
    arguments = measure.arguments(model)

    # create hash of argument values: a DOAS heating fuel that is not one of the choices
    args_hash = {}
    args_hash['doas_htg_fuel'] = 'district_heating'

    # the measure checks no argument values itself, so a bad value is one the argument refuses
    arguments.each do |arg|
      temp_arg_var = arg.clone
      if args_hash.key?(arg.name)
        refute(temp_arg_var.setValue(args_hash[arg.name]))
      end
    end
  end

  def test_good_argument_values
    # create an instance of the measure
    measure = HvacDoasHpMinisplits.new

    # create runner with empty OSW
    osw = OpenStudio::WorkflowJSON.new
    runner = OpenStudio::Measure::OSRunner.new(osw)

    # load a small office with packaged single-zone units from the shared test models
    translator = OpenStudio::OSVersion::VersionTranslator.new
    path = File.expand_path('../../../tests/models/380_Small_Office_PSZ_Gas_2A.osm', __dir__)
    model = translator.loadModel(path)
    assert(!model.empty?)
    model = model.get

    # the measure runs a sizing run, which needs a weather file
    epw_path = File.expand_path('../../../tests/weather/SC_Columbia_Metro_723100_12.epw', __dir__)
    OpenStudio::Model::WeatherFile.setWeatherFile(model, OpenStudio::EpwFile.new(OpenStudio::Path.new(epw_path)))

    # get arguments
    arguments = measure.arguments(model)
    argument_map = OpenStudio::Measure.convertOSArgumentVectorToMap(arguments)

    # create hash of argument values: the values the options lookup uses
    args_hash = {}
    args_hash['area_limit_sf'] = 20000.0
    args_hash['doas_htg_fuel'] = 'electric_resistance'
    args_hash['performance_oversizing_factor'] = 0.35

    # populate argument with specified hash value if specified
    arguments.each do |arg|
      temp_arg_var = arg.clone
      if args_hash.key?(arg.name)
        assert(temp_arg_var.setValue(args_hash[arg.name]))
      end
      argument_map[arg.name] = temp_arg_var
    end

    # run the measure in the test output directory, where its sizing run writes
    output_dir = File.join(__dir__, 'output', 'test_good_argument_values')
    FileUtils.mkdir_p(output_dir)
    Dir.chdir(output_dir) { measure.run(model, runner, argument_map) }
    result = runner.result

    # show the output
    show_output(result)

    # assert that it ran correctly and added the zone minisplits
    assert_equal('Success', result.value.valueName)
    refute_empty(model.getAirLoopHVACUnitarySystems.select { |unit| unit.name.to_s.end_with?('Zone Mini Split Heat Pump') })

    # save the model to test output directory
    output_file_path = File.join(output_dir, 'test_output.osm')
    model.save(output_file_path, true)
  end

  # The performance of the ResStock 33 SEER minisplit that the measure models, by stage
  COOLING_CAPACITY_FRACTIONS = [0.41, 0.56, 0.70, 1.0].freeze
  HEATING_CAPACITY_FRACTIONS = [0.33, 0.50, 0.67, 1.0].freeze
  FLOW_FRACTIONS = [0.53, 0.65, 0.76, 1.0].freeze
  COOLING_COPS = [11.478, 9.909, 8.286, 6.090].freeze
  HEATING_COPS = [8.197, 6.522, 5.979, 5.449].freeze
  SENSIBLE_HEAT_RATIOS = [0.8626, 0.7987, 0.7571, 0.7026].freeze

  # load a shared test model with its weather file, which the sizing run of the measure needs
  def load_test_model(osm_name, epw_name)
    path = File.expand_path("../../../tests/models/#{osm_name}", __dir__)
    model = OpenStudio::OSVersion::VersionTranslator.new.loadModel(path).get
    epw_path = File.expand_path("../../../tests/weather/#{epw_name}", __dir__)
    OpenStudio::Model::WeatherFile.setWeatherFile(model, OpenStudio::EpwFile.new(OpenStudio::Path.new(epw_path)))
    model
  end

  # run the measure in the output directory of the test, where its sizing run writes
  # @param args [Hash] argument values that are not the default
  # @return [Array] what the measure returned, and the result of the runner
  def run_measure(model, test_name, args = {})
    measure = HvacDoasHpMinisplits.new
    runner = OpenStudio::Measure::OSRunner.new(OpenStudio::WorkflowJSON.new)
    arguments = measure.arguments(model)
    argument_map = OpenStudio::Measure.convertOSArgumentVectorToMap(arguments)
    arguments.each do |arg|
      next unless args.key?(arg.name)

      value = arg.clone
      assert(value.setValue(args[arg.name]))
      argument_map[arg.name] = value
    end
    output_dir = File.join(__dir__, 'output', test_name)
    FileUtils.mkdir_p(output_dir)
    returned = Dir.chdir(output_dir) { measure.run(model, runner, argument_map) }
    [returned, runner.result]
  end

  # a value EnergyPlus sized in the sizing run of the measure
  def sized(model, component_name, description)
    query = "SELECT Value FROM ComponentSizes WHERE CompName = '#{component_name.upcase}' AND Description = '#{description}'"
    value = model.sqlFile.get.execAndReturnFirstDouble(query)
    assert(value.is_initialized, "no #{description} of #{component_name} in the sizing run")
    value.get
  end

  # the loads and the air flow the sizing run gives for the minisplit of a zone, by its name
  def minisplit_design(model, unit_name)
    { cooling_w: sized(model, unit_name, 'Design Size Nominal Cooling Capacity'),
      heating_w: sized(model, unit_name, 'Design Size Nominal Heating Capacity'),
      flow_m3s: %w[Cooling Heating].map { |mode| sized(model, unit_name, "Design Size #{mode} Supply Air Flow Rate") }.max }
  end

  def loop_named(model, name)
    air_loop = model.getAirLoopHVACByName(name)
    assert(air_loop.is_initialized, "no air loop #{name}")
    air_loop.get
  end

  # the types and names of what is on the supply side of an air loop, in airflow order
  def supply_equipment(air_loop)
    air_loop.supplyComponents.reject { |component| component.to_Node.is_initialized }
            .map { |component| [component.iddObject.name.delete_prefix('OS:'), component.nameString] }
  end

  # the unitary system of a rooftop unit
  def unitary(air_loop)
    air_loop.supplyComponents.map(&:to_AirLoopHVACUnitarySystem).find(&:is_initialized).get
  end

  def unit_fan_pressure(air_loop)
    unitary(air_loop).supplyFan.get.to_FanOnOff.get.pressureRise
  end

  def heat_exchangers(air_loop)
    air_loop.oaComponents.map(&:to_HeatExchangerAirToAirSensibleAndLatent).select(&:is_initialized).map(&:get).uniq(&:handle)
  end

  # the types of a zone's equipment, in the order they run in for cooling, which has to be that for heating
  def equipment_order(zone)
    cooling, heating = [zone.equipmentInCoolingOrder, zone.equipmentInHeatingOrder].map { |order| order.map { |unit| unit.iddObject.name.split(':')[1] } }
    assert_equal(cooling, heating)
    cooling
  end

  def minisplit(zone)
    units = zone.equipment.map(&:to_AirLoopHVACUnitarySystem).select(&:is_initialized).map(&:get)
    assert_equal(1, units.size, "minisplits of #{zone.name}")
    units.first
  end

  # check that an air loop has become a dedicated outdoor air system
  # @param name [String] name the loop had
  # @param cooling_c [Double] supply air temperature it has for cooling
  # @param type [Symbol] :erv or :hrv
  # @param efficiency [String] of the cooling coil, in its name
  # @return [OpenStudio::Model::AirLoopHVAC] the loop
  def check_doas(model, name, cooling_c, type, fan_pressure_pa, efficiency = '13.4SEER')
    assert(model.getAirLoopHVACByName(name).empty?)
    doas = loop_named(model, "#{name} DOAS Airloop")
    assert_equal(['AirLoopHVAC:OutdoorAirSystem', 'Coil:Cooling:DX:SingleSpeed', 'Coil:Heating:Electric', 'Fan:ConstantVolume'], supply_equipment(doas).map(&:first))
    assert_equal('CycleOnAnyZoneFansOnly', doas.nightCycleControlType)

    # sized for the ventilation air, and none of the sizes of the rooftop unit is left
    sizing = doas.sizingSystem
    assert_equal('VentilationRequirement', sizing.typeofLoadtoSizeOn)
    assert(sizing.allOutdoorAirinCooling && sizing.allOutdoorAirinHeating)
    assert_in_delta(cooling_c, sizing.centralCoolingDesignSupplyAirTemperature, 0.001)
    assert_in_delta(19.444, sizing.centralHeatingDesignSupplyAirTemperature, 0.001)
    assert(sizing.isCoolingDesignCapacityAutosized && sizing.isHeatingDesignCapacityAutosized)
    assert(sizing.isDesignOutdoorAirFlowRateAutosized)
    assert(doas.isDesignSupplyAirFlowRateAutosized)
    terminal = doas.thermalZones[0].airLoopHVACTerminal.get.to_AirTerminalSingleDuctConstantVolumeNoReheat.get
    assert(terminal.isMaximumAirFlowRateAutosized)

    # supply air is colder in warm weather: 70F and above, against 60F and below
    managers = doas.supplyOutletNode.setpointManagers
    assert_equal(1, managers.size)
    reset = managers[0].to_SetpointManagerOutdoorAirReset.get
    assert_equal('Temperature', reset.controlVariable)
    [[reset.outdoorHighTemperature, 21.111], [reset.setpointatOutdoorHighTemperature, cooling_c],
     [reset.outdoorLowTemperature, 15.556], [reset.setpointatOutdoorLowTemperature, 19.444]].each { |value, expected| assert_in_delta(expected, value, 0.001) }

    # nothing but outdoor air, at all hours
    controller = doas.airLoopHVACOutdoorAirSystem.get.getControllerOutdoorAir
    assert_equal(model.alwaysOnDiscreteSchedule, controller.minimumFractionofOutdoorAirSchedule.get)
    assert(controller.maximumFractionofOutdoorAirSchedule.empty?)
    assert_equal('NoEconomizer', controller.getEconomizerControlType)
    refute(controller.controllerMechanicalVentilation.demandControlledVentilation)

    check_heat_exchanger(heat_exchangers(doas).find { |hx| hx.nameString == "#{name} DOAS Airloop ERV" }, type)

    coil = doas.supplyComponents.filter_map { |component| component.to_CoilCoolingDXSingleSpeed.get if component.to_CoilCoolingDXSingleSpeed.is_initialized }.first
    # the efficiency the standard asks of a unit of its size
    assert_match(/\A#{Regexp.escape(name)} 1spd DX AC Clg Coil .*kBtu\/hr #{Regexp.escape(efficiency)}\z/, coil.nameString)
    assert_in_delta(3.72, coil.ratedCOP.to_f, 0.01) if efficiency == '13.4SEER'
    fan = doas.supplyFan.get.to_FanConstantVolume.get
    assert_in_delta(fan_pressure_pa, fan.pressureRise, 0.01)
    assert_operator(fan.motorEfficiency, :<, 0.9)
    # an impeller of 65%
    assert_in_delta(0.65 * fan.motorEfficiency, fan.fanEfficiency, 0.001)
    doas
  end

  def check_heat_exchanger(heat_exchanger, type)
    refute_nil(heat_exchanger)
    sensible, latent, kind = type == :erv ? [0.78, 0.65, 'Rotary'] : [0.82, 0.001, 'Plate']
    assert_equal(kind, heat_exchanger.heatExchangerType)
    %w[Heating Cooling].each do |mode|
      assert_in_delta(sensible, heat_exchanger.public_send("sensibleEffectivenessat100#{mode}AirFlow"), 1e-6)
      assert_in_delta(latent, heat_exchanger.public_send("latentEffectivenessat100#{mode}AirFlow"), 1e-6)
      # the same at less air flow
      %w[sensible latent].each do |heat|
        curve = heat_exchanger.public_send("#{heat}Effectivenessof#{mode}AirFlowCurve")
        assert_in_delta(1.0, curve.get.evaluate(0.75) / curve.get.evaluate(1.0), 1e-6) if curve.is_initialized
      end
    end
    assert(heat_exchanger.economizerLockout && heat_exchanger.supplyAirOutletTemperatureControl)
    assert_equal('ExhaustOnly', heat_exchanger.frostControlType)
    assert_in_delta(0.0, heat_exchanger.thresholdTemperature, 1e-6)
    assert_in_delta(0.083, heat_exchanger.initialDefrostTimeFraction.get, 1e-6)
    assert_in_delta(0.024, heat_exchanger.rateofDefrostTimeFractionIncrease.get, 1e-6)
    assert_equal(heat_exchanger.model.alwaysOnDiscreteSchedule, heat_exchanger.availabilitySchedule)
  end

  # check that a zone is sized with a dedicated outdoor air system and a heat pump
  def check_zone_sizing(zone, doas_cooling_c)
    sizing = zone.sizingZone
    assert(sizing.accountforDedicatedOutdoorAirSystem)
    assert_equal('NeutralSupplyAir', sizing.dedicatedOutdoorAirSystemControlStrategy)
    assert_in_delta(doas_cooling_c, sizing.dedicatedOutdoorAirLowSetpointTemperatureforDesign.get, 0.001)
    assert_in_delta(19.444, sizing.dedicatedOutdoorAirHighSetpointTemperatureforDesign.get, 0.001)
    # 55F and 105F
    assert_equal(%w[SupplyAirTemperature SupplyAirTemperature], [sizing.zoneCoolingDesignSupplyAirTemperatureInputMethod, sizing.zoneHeatingDesignSupplyAirTemperatureInputMethod])
    assert_in_delta(12.778, sizing.zoneCoolingDesignSupplyAirTemperature, 0.001)
    assert_in_delta(40.556, sizing.zoneHeatingDesignSupplyAirTemperature, 0.001)
    assert_in_delta(1.0, sizing.coolingMinimumAirFlowFraction, 1e-6)
  end

  # check the minisplit of a zone
  # @param design [Hash] its loads and air flow, see minisplit_design
  # @param capacity_w [Double] rated capacity it should have, for cooling and for heating
  # @param sizing_ratio [Double] DX heating coil sizing ratio
  def check_minisplit(zone, design, capacity_w, sizing_ratio)
    unit = minisplit(zone)
    model = unit.model
    assert_equal('Load', unit.controlType)
    assert_equal(zone, unit.controllingZoneorThermostatLocation.get)
    assert_equal('None', unit.dehumidificationControlType)
    assert_equal('SensibleOnlyLoadControl', unit.latentLoadControl)
    assert_equal('BlowThrough', unit.fanPlacement.get)
    assert_equal(model.alwaysOnDiscreteSchedule, unit.availabilitySchedule.get)
    # the fan cycles with the load
    assert_equal(model.alwaysOffDiscreteSchedule, unit.supplyAirFanOperatingModeSchedule.get)
    assert_in_delta(40.556, unit.maximumSupplyAirTemperature.get, 0.001)
    assert_in_delta(25.0, unit.maximumOutdoorDryBulbTemperatureforSupplementalHeaterOperation, 1e-6)
    assert_in_delta(sizing_ratio, unit.dXHeatingCoilSizingRatio, 1e-6)
    flow = design[:flow_m3s]
    assert_in_epsilon(flow, unit.supplyAirFlowRateDuringCoolingOperation.get, 1e-3)
    assert_in_epsilon(flow, unit.supplyAirFlowRateDuringHeatingOperation.get, 1e-3)
    assert_in_epsilon(0.53 * flow, unit.supplyAirFlowRateWhenNoCoolingorHeatingisRequired.get, 1e-3)

    fan = unit.supplyFan.get.to_FanVariableVolume.get
    assert(fan.isMaximumFlowRateAutosized)
    assert_in_delta(0.75, fan.fanTotalEfficiency, 1e-6)
    assert_in_delta(1.0, fan.motorEfficiency, 1e-6)
    # the power falls with the air flow all the way down
    assert_equal('Fraction', fan.fanPowerMinimumFlowRateInputMethod)
    assert_in_delta(0.0, fan.fanPowerMinimumFlowFraction, 1e-6)
    # TODO: the default of OpenStudio, as the measure gives no pressure rise. It is far more than that of a ductless unit
    assert_in_delta(1017.592, fan.pressureRise, 0.001)
    coefficients = (1..5).map { |i| fan.public_send("fanPowerCoefficient#{i}").get }
    # fraction of the design power at half and at all of the air flow
    assert_in_delta(0.2602, coefficients.each_with_index.sum { |value, i| value * (0.5**i) }, 1e-3)
    assert_in_delta(0.9329, coefficients.sum, 1e-3)

    backup = unit.supplementalHeatingCoil.get.to_CoilHeatingElectric.get
    assert_in_epsilon(design[:heating_w], backup.nominalCapacity.get, 1e-3)
    assert_in_delta(1.0, backup.efficiency, 1e-6)

    check_cooling_coil(unit.coolingCoil.get.to_CoilCoolingDXMultiSpeed.get, flow, capacity_w)
    check_heating_coil(unit.heatingCoil.get.to_CoilHeatingDXMultiSpeed.get, flow, capacity_w)
    unit
  end

  def check_cooling_coil(coil, flow, capacity_w)
    assert_equal('AirCooled', coil.condenserType)
    assert_in_delta(-25.0, coil.minimumOutdoorDryBulbTemperatureforCompressorOperation, 1e-6)
    refute(coil.applyPartLoadFractiontoSpeedsGreaterthan1)
    refute(coil.applyLatentDegradationtoSpeedsGreaterthan1)
    assert_equal(4, coil.stages.size)
    coil.stages.each_with_index do |stage, i|
      assert_in_epsilon(capacity_w * COOLING_CAPACITY_FRACTIONS[i], stage.grossRatedTotalCoolingCapacity.get, 1e-3)
      assert_in_epsilon(flow * FLOW_FRACTIONS[i], stage.ratedAirFlowRate.get, 1e-3)
      assert_in_delta(COOLING_COPS[i], stage.grossRatedCoolingCOP, 0.001)
      assert_in_delta(SENSIBLE_HEAT_RATIOS[i], stage.grossRatedSensibleHeatRatio.get, 0.001)
      assert_in_delta(773.3, stage.ratedEvaporatorFanPowerPerVolumeFlowRate2017, 1e-6)
      assert_equal([1000.0, 1.5, 45.0, 0.9],
                   [stage.nominalTimeforCondensateRemovaltoBegin, stage.ratioofInitialMoistureEvaporationRateandSteadyStateLatentCapacity,
                    stage.latentCapacityTimeConstant, stage.evaporativeCondenserEffectiveness])
      # both 1 at rated conditions (67F wet bulb, 95F outdoors). In 80F weather more capacity for less energy
      capacity = stage.totalCoolingCapacityFunctionofTemperatureCurve
      eir = stage.energyInputRatioFunctionofTemperatureCurve
      assert_in_delta(1.000, capacity.evaluate(19.444, 35.0), 0.002)
      assert_in_delta(1.000, eir.evaluate(19.444, 35.0), 0.002)
      assert_in_delta(1.0817, capacity.evaluate(19.444, 26.667), 0.002)
      assert_in_delta(0.8878, eir.evaluate(19.444, 26.667), 0.002)
      [stage.totalCoolingCapacityFunctionofFlowFractionCurve, stage.energyInputRatioFunctionofFlowFractionCurve].each { |curve| assert_in_delta(1.0, curve.evaluate(0.6), 1e-6) }
      assert_in_delta(0.875, stage.partLoadFractionCorrelationCurve.evaluate(0.5), 1e-6)
    end
  end

  def check_heating_coil(coil, flow, capacity_w)
    # the compressor stops at -15F
    assert_in_delta(-26.111, coil.minimumOutdoorDryBulbTemperatureforCompressorOperation, 0.001)
    assert_equal(%w[ReverseCycle OnDemand], [coil.defrostStrategy, coil.defrostControl])
    assert_in_delta(4.444, coil.maximumOutdoorDryBulbTemperatureforDefrostOperation, 0.001)
    assert_in_delta(0.058333, coil.defrostTimePeriodFraction, 1e-6)
    assert_in_delta(0.1528, coil.defrostEnergyInputRatioFunctionofTemperatureCurve.get.evaluate(15.0, 2.0), 1e-6)
    refute(coil.applyPartLoadFractiontoSpeedsGreaterthan1)
    assert_equal(4, coil.stages.size)
    coil.stages.each_with_index do |stage, i|
      assert_in_epsilon(capacity_w * HEATING_CAPACITY_FRACTIONS[i], stage.grossRatedHeatingCapacity.get, 1e-3)
      assert_in_epsilon(flow * FLOW_FRACTIONS[i], stage.ratedAirFlowRate.get, 1e-3)
      assert_in_delta(HEATING_COPS[i], stage.grossRatedHeatingCOP, 0.001)
      assert_in_delta(773.3, stage.ratedSupplyAirFanPowerPerVolumeFlowRate2017, 1e-6)
      # full capacity at 70F indoors and 47F outdoors, and 76% of it at 17F for more energy
      capacity = stage.heatingCapacityFunctionofTemperatureCurve
      eir = stage.energyInputRatioFunctionofTemperatureCurve
      assert_in_delta(1.000, capacity.evaluate(21.111, 8.333), 0.002)
      assert_in_delta(0.758, capacity.evaluate(21.111, -8.333), 0.002)
      assert_in_delta(0.979, eir.evaluate(21.111, 8.333), 0.002)
      assert_in_delta(1.380, eir.evaluate(21.111, -8.333), 0.002)
      [stage.heatingCapacityFunctionofFlowFractionCurve, stage.energyInputRatioFunctionofFlowFractionCurve].each { |curve| assert_in_delta(1.0, curve.evaluate(0.6), 1e-6) }
      assert_in_delta(0.8, stage.partLoadFractionCorrelationCurve.evaluate(0.5), 1e-6)
    end
  end

  # humid climate, and a zone that needs more cooling than heating
  def test_humid_climate
    model = load_test_model('380_Small_Office_psz_gas_1zone_4a.osm', 'VA_MANASSAS_724036_12.epw')
    air_loop = model.getAirLoopHVACs[0]
    name = air_loop.nameString
    zone = air_loop.thermalZones[0]
    air_loop.airLoopHVACOutdoorAirSystem.get.getControllerOutdoorAir.setMinimumOutdoorAirFlowRate(0.1)
    model.getDesignDays.select { |day| day.dayType == 'WinterDesignDay' }.each { |day| day.setMaximumDryBulbTemperature(-5.0) }
    pressure = unit_fan_pressure(air_loop)
    # settings that the measure has to change
    air_loop.airLoopHVACOutdoorAirSystem.get.getControllerOutdoorAir.controllerMechanicalVentilation.setDemandControlledVentilation(true)
    zone.sizingZone.setZoneCoolingDesignSupplyAirTemperatureInputMethod('TemperatureDifference')
    zone.sizingZone.setZoneHeatingDesignSupplyAirTemperatureInputMethod('TemperatureDifference')

    returned, result = run_measure(model, 'test_humid_climate')
    show_output(result)
    assert(returned)
    assert_equal('Success', result.value.valueName)
    assert_match(/has 1 applicable air loops .* representing 100\.0% of the building floor area/, result.stepInitialCondition.get)

    doas = check_doas(model, name, 12.778, :erv, pressure)
    # 212.5 Pa of supply air and 162.5 Pa of 90% as much exhaust air by a fan of 55%, and 50 W for the motor of the wheel
    assert_in_delta(115.23, heat_exchangers(doas)[0].nominalElectricPower, 0.01)
    check_zone_sizing(zone, 12.778)
    # the outdoor air comes first, so that the minisplit sees the load that is left
    assert_equal(%w[AirTerminal AirLoopHVAC], equipment_order(zone))

    unit_name = "#{name} DOAS Airloop Zone Mini Split Heat Pump"
    assert_equal(unit_name, minisplit(zone).nameString)
    design = minisplit_design(model, unit_name)
    assert_operator(design[:cooling_w], :>, design[:heating_w])
    # the capacity it needs for cooling is more than enough for heating
    check_minisplit(zone, design, design[:cooling_w], 1.35)
    assert_equal(1, model.getAirLoopHVACUnitarySystems.size)
    # what the first sizing run was made with is gone
    assert_equal(1, model.getCoilCoolingDXSingleSpeeds.size)
  end

  # dry climate, and a zone that needs more heating than cooling on a design day too cold for the compressor
  def test_dry_climate_sized_for_heating
    model = load_test_model('380_Small_Office_psz_gas_1zone_6b.osm', 'NE_Kearney_Muni_725526_16.epw')
    model.getDesignDays.select { |day| day.dayType == 'WinterDesignDay' }.each { |day| day.setMaximumDryBulbTemperature(-31.1111) }
    loops = model.getAirLoopHVACs.sort_by(&:nameString)
    names = loops.map(&:nameString)
    zones = loops.map { |air_loop| air_loop.thermalZones[0] }
    pressures = loops.map { |air_loop| unit_fan_pressure(air_loop) }
    loops.each { |air_loop| air_loop.airLoopHVACOutdoorAirSystem.get.getControllerOutdoorAir.autosizeMinimumOutdoorAirFlowRate }

    returned, result = run_measure(model, 'test_dry_climate_sized_for_heating', 'performance_oversizing_factor' => 10.0)
    show_output(result)
    assert(returned)
    assert_equal('Success', result.value.valueName)
    assert(result.stepInfo.any? { |message| message.include?('design day temperature is -24F') && message.include?('compressor lockout temperature will be used') })

    names.each_with_index do |name, i|
      doas = check_doas(model, name, 15.556, :hrv, pressures[i])
      # 62.21 Pa of supply air and of 90% as much exhaust air by a fan of 55%, for 500 ft2 of office at 50 cfm
      assert_in_delta(5.07, heat_exchangers(doas)[0].nominalElectricPower, 0.01)
      check_zone_sizing(zones[i], 15.556)
      design = minisplit_design(model, "#{name} DOAS Airloop Zone Mini Split Heat Pump")
      # the load falls from that of the design day at -24F to none at 60F, so at -15F it is 0.893 of it. There the heat pump has 0.471 of its rated capacity
      required = design[:heating_w] * 0.8929 / 0.4711
      assert_operator(required, :>, 1.35 * design[:cooling_w])
      check_minisplit(zones[i], design, required, 11.0)
    end
  end

  # as above with a limit to how much more than for cooling the heat pump is sized for heating
  def test_oversizing_limit
    model = load_test_model('380_Small_Office_psz_gas_1zone_6b.osm', 'NE_Kearney_Muni_725526_16.epw')
    zones = model.getAirLoopHVACs.to_h { |air_loop| [air_loop.nameString, air_loop.thermalZones[0]] }
    returned, result = run_measure(model, 'test_oversizing_limit', 'performance_oversizing_factor' => 0.2)
    show_output(result)
    assert(returned)
    zones.each do |name, zone|
      design = minisplit_design(model, "#{name} DOAS Airloop Zone Mini Split Heat Pump")
      assert_operator(design[:heating_w], :>, 1.2 * design[:cooling_w])
      check_minisplit(zone, design, 1.2 * design[:cooling_w], 1.2)
    end
  end

  # a restaurant with air loops of several kinds: some the measure changes and some it leaves alone
  def test_restaurant_with_several_kinds_of_air_loops
    model = load_test_model('380_full_service_restaurant_psz_gas_coil_single_erv_3A.osm', 'GA_ROBINS_AFB_722175_12.epw')
    dining = 'Zone FullServiceRestaurant Dining'
    with_erv, with_vav_fan, with_hrv, without_oa, loose_coils, data_center =
      ['A ', 'A end_a', 'B ', 'B end_a', 'C ', 'C end_a'].map { |part| loop_named(model, "#{dining} #{part} - Story Ground PSZ-AC") }
    kitchens = model.getAirLoopHVACs.select { |air_loop| air_loop.nameString.include?('Kitchen') }
    assert_equal(6, kitchens.size)

    # a variable volume fan in the unit
    vav_fan = OpenStudio::Model::FanVariableVolume.new(model, model.alwaysOnDiscreteSchedule)
    vav_fan.setPressureRise(500.0)
    unitary(with_vav_fan).setSupplyFan(vav_fan)
    # heat recovery that is not called an ERV. A new one, as OpenStudio cannot insert another beside one from this older model
    heat_exchangers(with_hrv)[0].remove
    hrv = OpenStudio::Model::HeatExchangerAirToAirSensibleAndLatent.new(model)
    hrv.setName('Dining B HRV')
    assert(hrv.addToNode(with_hrv.airLoopHVACOutdoorAirSystem.get.outboardOANode.get))
    # a zone that needs little outdoor air, which is still enough for a DOAS
    with_vav_fan.thermalZones[0].spaces.each_with_index do |space, i|
      outdoor_air = OpenStudio::Model::DesignSpecificationOutdoorAir.new(model)
      outdoor_air.setOutdoorAirFlowRate(i.zero? ? 0.002 : 0.0)
      space.setDesignSpecificationOutdoorAir(outdoor_air)
    end
    # a zone that needs no outdoor air
    without_oa.thermalZones[0].spaces.each { |space| space.setDesignSpecificationOutdoorAir(OpenStudio::Model::DesignSpecificationOutdoorAir.new(model)) }
    # coils and a fan on the air loop itself, not in a unit
    unitary(loose_coils).remove
    [OpenStudio::Model::CoilCoolingDXSingleSpeed.new(model), OpenStudio::Model::CoilHeatingGas.new(model), OpenStudio::Model::FanConstantVolume.new(model)]
      .each { |component| assert(component.addToNode(loose_coils.supplyOutletNode)) }
    data_center.setName('Data Center PSZ-AC')

    left_alone = kitchens + [data_center]
    before = left_alone.map { |air_loop| [air_loop.nameString, supply_equipment(air_loop), heat_exchangers(air_loop).map(&:nameString), equipment_order(air_loop.thermalZones[0])] }
    zones = { with_erv: with_erv, with_vav_fan: with_vav_fan, with_hrv: with_hrv, without_oa: without_oa, loose_coils: loose_coils }.transform_values { |air_loop| air_loop.thermalZones[0] }
    names = { with_erv: with_erv, with_vav_fan: with_vav_fan, with_hrv: with_hrv, without_oa: without_oa, loose_coils: loose_coils }.transform_values(&:nameString)
    loose_equipment = supply_equipment(loose_coils).map(&:first)
    pressure = unit_fan_pressure(with_erv)
    hrv_pressure = unit_fan_pressure(with_hrv)

    returned, result = run_measure(model, 'test_restaurant_with_several_kinds_of_air_loops')
    show_output(result)
    assert(returned)
    assert_equal('Success', result.value.valueName)

    # kitchens and data centers are as they were
    assert_equal(before, left_alone.map { |air_loop| [air_loop.nameString, supply_equipment(air_loop), heat_exchangers(air_loop).map(&:nameString), equipment_order(air_loop.thermalZones[0])] })

    # the energy recovery the unit had gives way to new
    doas = check_doas(model, names[:with_erv], 12.778, :erv, pressure)
    assert_equal(1, heat_exchangers(doas).size)
    # the outdoor air comes before the exhaust fan that was first, and the minisplit last
    assert_equal(%w[AirTerminal Fan AirLoopHVAC], equipment_order(zones[:with_erv]))

    # a constant volume fan with the pressure rise of the variable volume one takes its place
    check_doas(model, names[:with_vav_fan], 12.778, :erv, 500.0)

    # TODO: a heat exchanger without ERV in its name stays, in series with the new one
    doas = check_doas(model, names[:with_hrv], 12.778, :erv, hrv_pressure, '14.2IEER')
    # both have the power for all of the air
    powers = heat_exchangers(doas).map { |hx| hx.nominalElectricPower.round(3) }
    assert_equal(1, powers.uniq.size)
    assert_operator(powers[0], :>, 100.0)
    assert_equal(['Dining B HRV', "#{names[:with_hrv]} DOAS Airloop ERV"], heat_exchangers(doas).map(&:nameString).sort)

    # no outdoor air system for the zone that needs no outdoor air. It has a minisplit all the same
    assert(model.getAirLoopHVACs.none? { |air_loop| air_loop.nameString.start_with?(names[:without_oa]) })
    assert(zones[:without_oa].airLoopHVACs.empty?)
    assert_equal(['AirLoopHVAC'], equipment_order(zones[:without_oa]))
    assert_equal(1, result.stepWarnings.count { |message| message.include?("#{names[:without_oa]} DOAS Airloop has an outdoor air flow rate of 0.0 m3/s") && message.include?('DOAS will be deleted') })
    assert_equal(1, result.stepWarnings.count { |message| message.include?('DOAS will be deleted') })

    # TODO: a loop with coils and a fan of its own counts as changed, and is left with the equipment it had
    assert_match(/has 5 applicable air loops/, result.stepInitialCondition.get)
    assert_equal(loose_equipment, supply_equipment(loop_named(model, names[:loose_coils])).map(&:first))
    assert_equal(%w[Fan AirTerminal], equipment_order(zones[:loose_coils]))

    %i[with_erv with_vav_fan with_hrv without_oa].each do |key|
      check_zone_sizing(zones[key], 12.778)
      design = minisplit_design(model, "#{names[key]} DOAS Airloop Zone Mini Split Heat Pump")
      check_minisplit(zones[key], design, minisplit(zones[key]).coolingCoil.get.to_CoilCoolingDXMultiSpeed.get.stages[3].grossRatedTotalCoolingCapacity.get, 1.35)
    end
    # the exchanged unit of each, and those of the loops left alone
    assert_equal(4 + 7, model.getAirLoopHVACUnitarySystems.size)
  end

  # Each of these makes the only air loop of the building one the measure is not for
  INAPPLICABLE = {
    'a heat pump by name' => ->(air_loop, _unit) { air_loop.setName('Office PSZ-HP') },
    'a heat pump' => ->(_air_loop, unit) { unit.setHeatingCoil(OpenStudio::Model::CoilHeatingDXSingleSpeed.new(unit.model)) },
    'hot water heat' => ->(_air_loop, unit) { unit.setHeatingCoil(OpenStudio::Model::CoilHeatingWater.new(unit.model)) },
    'chilled water' => ->(_air_loop, unit) { unit.setCoolingCoil(OpenStudio::Model::CoilCoolingWater.new(unit.model)) },
    'no heating coil' => ->(_air_loop, unit) { unit.resetHeatingCoil },
    'a data center' => ->(air_loop, _unit) { air_loop.setName('Data Center PSZ-AC') },
    'a CRAC' => ->(air_loop, _unit) { air_loop.setName('Office CRAC 1') },
    'a VAV system' => ->(air_loop, _unit) { air_loop.setName('Office PSZ-VAV') },
    'a DOAS' => lambda { |air_loop, _unit|
      air_loop.setName('Office DOAS')
      air_loop.sizingSystem.setAllOutdoorAirinCooling(true)
      air_loop.sizingSystem.setAllOutdoorAirinHeating(true)
    },
    'no outdoor air' => ->(air_loop, _unit) { air_loop.airLoopHVACOutdoorAirSystem.get.remove },
    'an evaporative cooler' => ->(air_loop, _unit) { OpenStudio::Model::EvaporativeCoolerDirectResearchSpecial.new(air_loop.model, air_loop.model.alwaysOnDiscreteSchedule).addToNode(air_loop.supplyOutletNode) },
    'a zone without a thermostat' => ->(air_loop, _unit) { air_loop.thermalZones[0].resetThermostat },
    'two zones' => ->(air_loop, _unit) { air_loop.addBranchForZone(OpenStudio::Model::ThermalZone.new(air_loop.model)) }
  }.freeze

  def test_inapplicable_air_loops
    original = load_test_model('380_Small_Office_psz_gas_1zone_4a.osm', 'VA_MANASSAS_724036_12.epw')
    INAPPLICABLE.each do |kind, change|
      model = original.clone(true).to_Model
      air_loop = model.getAirLoopHVACs[0]
      change.call(air_loop, model.getAirLoopHVACUnitarySystems[0])
      objects = model.objects.map(&:to_s).sort
      returned, result = run_measure(model, 'test_inapplicable_air_loops')
      refute(returned, kind)
      assert_equal('NA', result.value.valueName, kind)
      assert_equal('No applicable air loops in model. No changes will be made.', result.stepInfo.last || result.stepFinalCondition.get, kind)
      assert_equal(objects, model.objects.map(&:to_s).sort, kind)
      assert_equal(kind == 'no heating coil', result.stepWarnings.any? { |message| message.include?("No heating coil was found for air loop: #{air_loop.name}") }, kind)
    end
  end

  # a building larger than the limit is left alone
  def test_area_limit
    model = load_test_model('380_Small_Office_psz_gas_1zone_4a.osm', 'VA_MANASSAS_724036_12.epw')
    objects = model.objects.map(&:to_s).sort
    returned, result = run_measure(model, 'test_area_limit', 'area_limit_sf' => 990.0)
    refute(returned)
    assert_equal('NA', result.value.valueName)
    assert_equal('Applicable building area of 1000 exceeds user-defined maximum limit of 990.0 square feet. Measure will not be applied.', result.stepInfo.last || result.stepFinalCondition.get)
    assert_equal(objects, model.objects.map(&:to_s).sort)
  end

  # only the area of the air loops that are applicable counts for the limit
  def test_area_limit_with_an_inapplicable_air_loop
    original = load_test_model('380_Small_Office_psz_gas_1zone_6b.osm', 'NE_Kearney_Muni_725526_16.epw')
    left_alone, replaced = original.getAirLoopHVACs.sort_by(&:nameString)
    left_alone.setName('HP Unit')
    area, total = [[replaced], [left_alone, replaced]].map { |loops| loops.sum { |air_loop| air_loop.thermalZones[0].floorArea } * 10.7639 }
    assert_operator(total, :>, area + 100.0)

    returned, result = run_measure(original.clone(true).to_Model, 'test_area_limit_with_an_inapplicable_air_loop', 'area_limit_sf' => area + 10.0)
    show_output(result)
    assert(returned)
    assert_equal('Success', result.value.valueName)

    returned, result = run_measure(original.clone(true).to_Model, 'test_area_limit_with_an_inapplicable_air_loop', 'area_limit_sf' => area - 10.0)
    refute(returned)
    assert_equal('NA', result.value.valueName)
    # TODO: the message gives the area of both
    message = result.stepInfo.last || result.stepFinalCondition.get
    assert_match(/\AApplicable building area of #{total.round} exceeds/, message)
  end

  # energy recovery and cooler outdoor air in humid and in cold climates, heat recovery in the others
  def test_heat_recovery_by_climate_zone
    original = load_test_model('380_Small_Office_psz_gas_1zone_4a.osm', 'VA_MANASSAS_724036_12.epw')
    # TODO: CEC7 and CEC8, on the coast of southern California, count as 7 and 8
    climates = { 'ASHRAE' => { '7' => ['7A', :erv], '8' => ['8A', :erv], '6B' => ['6B', :hrv] },
                 'CEC' => { '7' => ['CEC7', :erv], '8' => ['CEC8', :erv], '9' => ['CEC9', :hrv] } }
    climates.each do |institution, zones|
      zones.each do |zone, (classification, type)|
        model = original.clone(true).to_Model
        model.getClimateZones.clear
        model.getClimateZones.setClimateZone(institution, zone)
        assert_match(/-#{classification}\z/, OpenstudioStandards::Weather.model_get_climate_zone(model))
        returned, = run_measure(model, "test_heat_recovery_by_climate_zone/#{classification}")
        assert(returned, "#{institution} #{zone}")
        air_loop = model.getAirLoopHVACs[0]
        assert_equal([type == :erv ? 'Rotary' : 'Plate'], heat_exchangers(air_loop).map(&:heatExchangerType), "#{institution} #{zone}")
        assert_in_delta(type == :erv ? 12.778 : 15.556, air_loop.sizingSystem.centralCoolingDesignSupplyAirTemperature, 0.001, "#{institution} #{zone}")
      end
    end
  end

  # the heat pumps cannot be sized without a winter design day
  def test_no_winter_design_day
    model = load_test_model('380_Small_Office_psz_gas_1zone_4a.osm', 'VA_MANASSAS_724036_12.epw')
    model.getDesignDays.select { |day| day.dayType == 'WinterDesignDay' }.each(&:remove)
    returned, result = run_measure(model, 'test_no_winter_design_day')
    refute(returned)
    assert_equal(['No winter design day was found, which is required for sizing the heat pumps.'], result.stepErrors.to_a)
  end

  # the measure stops at a spec that cannot be built, be it the first or the one after the sizing run
  def test_refused_spec
    original = load_test_model('380_Small_Office_psz_gas_1zone_4a.osm', 'VA_MANASSAS_724036_12.epw')
    build = OpenstudioStandards::HVAC.method(:apply_hvac)
    [1, 2].each do |refused|
      specs = 0
      builder = lambda do |model, spec, **options|
        specs += 1
        raise ArgumentError, "spec #{specs} is wrong" if specs == refused

        build.call(model, spec, **options)
      end
      returned, result = OpenstudioStandards::HVAC.stub(:apply_hvac, builder) { run_measure(original.clone(true).to_Model, 'test_refused_spec') }
      refute(returned)
      assert_equal('Fail', result.value.valueName)
      assert_equal(["Could not make the HVAC changes: spec #{refused} is wrong"], result.stepErrors.to_a)
      assert_equal(refused, specs)
    end
  end

  # there has never been a gas coil in the DOAS
  def test_gas_heating_of_the_doas
    model = load_test_model('380_Small_Office_psz_gas_1zone_4a.osm', 'VA_MANASSAS_724036_12.epw')
    returned, result = run_measure(model, 'test_gas_heating_of_the_doas', 'doas_htg_fuel' => 'gas_furnace')
    refute(returned)
    assert_equal(['A gas furnace in the DOAS is not supported. Use electric_resistance as the DOAS heating fuel source.'], result.stepErrors.to_a)
  end

  # equipment the measure does not know is an error that names the air loop
  def test_unsupported_equipment
    original = load_test_model('380_Small_Office_psz_gas_1zone_4a.osm', 'VA_MANASSAS_724036_12.epw')
    name = original.getAirLoopHVACs[0].nameString

    model = original.clone(true).to_Model
    model.getAirLoopHVACUnitarySystems[0].setSupplyFan(OpenStudio::Model::FanSystemModel.new(model))
    returned, result = run_measure(model, 'test_unsupported_equipment')
    refute(returned)
    assert_equal('Fail', result.value.valueName)
    assert_equal(["Supply fan type for #{name} not supported."], result.stepErrors.to_a)

    model = original.clone(true).to_Model
    air_loop = model.getAirLoopHVACs[0]
    zone = air_loop.thermalZones[0]
    air_loop.removeBranchForZone(zone)
    assert(air_loop.addBranchForZone(zone, OpenStudio::Model::AirTerminalSingleDuctVAVNoReheat.new(model, model.alwaysOnDiscreteSchedule)))
    returned, result = run_measure(model, 'test_unsupported_equipment')
    refute(returned)
    assert_equal('Fail', result.value.valueName)
    assert_equal(1, result.stepErrors.size)
    assert_match(/\ATerminal box type for air loop #{Regexp.escape(name)}.* not supported\.\z/, result.stepErrors[0])
  end
end
