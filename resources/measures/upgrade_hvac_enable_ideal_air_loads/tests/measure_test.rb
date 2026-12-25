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

class UpgradeEnableIdealAirLoads < Minitest::Test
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

  def model_input_path(osm_name)
    # return models_for_tests.select { |x| set[:model] == osm_name }
    return File.join(File.dirname(__FILE__), '../../../tests/models', osm_name)
  end

  def epw_input_path(epw_name)
    return File.join(File.dirname(__FILE__), '../../../tests/weather', epw_name)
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
    FileUtils.rm_f(report_path(test_name))

    # copy the osm and epw to the test directory
    new_osm_path = "#{run_dir(test_name)}/#{File.basename(osm_path)}"
    FileUtils.cp(osm_path, new_osm_path)
    new_epw_path = "#{run_dir(test_name)}/#{File.basename(epw_path)}"
    FileUtils.cp(epw_path, new_epw_path)
    # create an instance of a runner
    runner = OpenStudio::Measure::OSRunner.new(OpenStudio::WorkflowJSON.new)

    # load the test model
    if model.nil?
      model = load_model(new_osm_path)
    end

    # set model weather file
    epw_file = OpenStudio::EpwFile.new(OpenStudio::Path.new(new_epw_path))
    OpenStudio::Model::WeatherFile.setWeatherFile(model, epw_file)
    assert(model.weatherFile.is_initialized)

    # run the measure
    puts "\nAPPLYING MEASURE..."
    measure.run(model, runner, argument_map)
    result = runner.result
    result_success = result.value.valueName == 'Success'

    # Show the output
    show_output(result)

    # Save model
    model.save(model_output_path(test_name), true)

    if run_model && result_success
      puts "\nRUNNING MODEL..."

      std = Standard.build('90.1-2013')
      std.model_run_simulation_and_log_errors(model, run_dir(test_name))

      # Check that the model ran successfully
      assert(File.exist?(sql_path(test_name)))
    end

    # change back directory
    Dir.chdir(start_dir)

    return result
  end

  # Objects of the HVAC systems of a building, which the measure takes out. Pumps, heat exchangers and setpoint managers are not
  # listed: those of the service water loops stay
  HVAC_OBJECTS = /\AOS:(AirLoopHVAC|AirTerminal|AirConditioner|Boiler|Chiller|Coil|CoolingTower|District|EvaporativeCooler|GroundHeatExchanger|HeatPump|HeatExchanger:AirToAir|Fan:(?!ZoneExhaust)|ZoneHVAC:(?!EquipmentList|IdealLoadsAirSystem))/

  # What of a building decides what the measure should leave, taken from the model before the measure runs
  def building_facts(model)
    zones = model.getThermalZones.select { |zone| zone.thermostatSetpointDualSetpoint.is_initialized }
    {
      zones: zones.map(&:nameString).sort,
      outdoor_air: zones.to_h { |zone| [zone.nameString, zone.spaces.max_by(&:floorArea).designSpecificationOutdoorAir.get.nameString] },
      outdoor_air_rates: model.getDesignSpecificationOutdoorAirs.to_h { |oa| [oa.nameString, [oa.outdoorAirMethod, oa.outdoorAirFlowperPerson, oa.outdoorAirFlowperFloorArea, oa.outdoorAirFlowRate]] },
      thermostats: model.getThermostatSetpointDualSetpoints.map(&:to_s).sort,
      service_water_loops: model.getPlantLoops.select { |loop| loop.demandComponents.any? { |component| component.to_WaterUseConnections.is_initialized } }.map(&:nameString).sort,
      exhaust_fans: model.getFanZoneExhausts.map { |fan| [fan.nameString, fan.thermalZone.get.nameString] }.sort
    }
  end

  # The values of a schedule over all its days
  def schedule_values(schedule)
    ruleset = schedule.to_ScheduleRuleset.get
    ([ruleset.defaultDaySchedule] + ruleset.scheduleRules.map(&:daySchedule)).flat_map { |day| day.values.to_a }.uniq.sort
  end

  # @param before [Hash] the facts of the building before the measure, see building_facts
  def verify_ideal_air_loads(model, before)
    # every zone with a thermostat has one ideal air loads object, and nothing else but the exhaust fans it had
    ideal_air_loads_objects = model.getZoneHVACIdealLoadsAirSystems
    refute_empty(before[:zones])
    assert_equal(before[:zones], ideal_air_loads_objects.map { |ial| ial.thermalZone.get.nameString }.sort)
    model.getThermalZones.each do |zone|
      others = zone.equipment.reject { |equipment| equipment.to_ZoneHVACIdealLoadsAirSystem.is_initialized }
      assert(others.all? { |equipment| equipment.to_FanZoneExhaust.is_initialized }, zone.nameString)
    end
    assert_equal(before[:exhaust_fans], model.getFanZoneExhausts.map { |fan| [fan.nameString, fan.thermalZone.get.nameString] }.sort)

    always_on = model.alwaysOnDiscreteSchedule.handle
    ideal_air_loads_objects.each do |ial|
      zone = ial.thermalZone.get
      # the outdoor air of the largest space of the zone, when the zone is occupied
      assert(ial.designSpecificationOutdoorAirObject.is_initialized)
      dsoa = ial.designSpecificationOutdoorAirObject.get
      assert_equal(before[:outdoor_air][zone.nameString], dsoa.nameString)
      assert(dsoa.outdoorAirFlowRateFractionSchedule.is_initialized)
      assert_empty(schedule_values(dsoa.outdoorAirFlowRateFractionSchedule.get) - [0.0, 1.0])

      # as much heating and cooling as the zone needs, at any time, with nothing that would reduce it
      assert_equal(%w[NoLimit NoLimit], [ial.heatingLimit, ial.coolingLimit])
      assert_equal([always_on] * 3, [ial.availabilitySchedule.get, ial.heatingAvailabilitySchedule.get, ial.coolingAvailabilitySchedule.get].map(&:handle))
      assert_equal(%w[ConstantSensibleHeatRatio None], [ial.dehumidificationControlType, ial.humidificationControlType])
      assert_in_delta(0.75, ial.coolingSensibleHeatRatio)
      assert_equal(%w[None NoEconomizer None], [ial.demandControlledVentilationType, ial.outdoorAirEconomizerType, ial.heatRecoveryType])
      assert_in_delta(1.0, zone.sizingZone.heatingMaximumAirFlowFraction)
      assert(ial.nameString.include?(zone.nameString[0, 55].strip), ial.nameString)
    end
    # EnergyPlus reads 100 characters of a name, and OpenStudio makes the names of the nodes from it
    assert_equal(ideal_air_loads_objects.size, ideal_air_loads_objects.map { |ial| ial.nameString[0, 80] }.uniq.size)
    assert_operator(ideal_air_loads_objects.map { |ial| ial.nameString.size }.max, :<=, 80)

    # outdoor air rates and thermostats stay
    assert_equal(before[:outdoor_air_rates], model.getDesignSpecificationOutdoorAirs.to_h { |oa| [oa.nameString, [oa.outdoorAirMethod, oa.outdoorAirFlowperPerson, oa.outdoorAirFlowperFloorArea, oa.outdoorAirFlowRate]] })
    assert_equal(before[:thermostats], model.getThermostatSetpointDualSetpoints.map(&:to_s).sort)

    # verify no fans
    assert_empty(model.getFanVariableVolumes)
    assert_empty(model.getFanConstantVolumes)
    assert_empty(model.getFanOnOffs)
    # verify no air loops
    assert_empty(model.getAirLoopHVACs)
    # no other equipment, and no plant loops but those for service water
    assert_empty(model.objects.map { |object| object.iddObject.name }.grep(HVAC_OBJECTS).uniq)
    assert_equal(before[:service_water_loops], model.getPlantLoops.map(&:nameString).sort)
  end

  # test ideal air loads on PSZ
  def test_psz
    osm_name = '370_small_office_psz_gas_2A.osm'
    epw_name = 'TX_Port_Arthur_Jeffers_722410_16.epw'
    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)

    # Create an instance of the measure
    measure = UpgradeHvacEnableIdealAirLoads.new

    # Load the model; only used here for populating arguments, and for what the building has before the measure
    model = load_model(osm_path)
    before = building_facts(model)
    arguments = measure.arguments(model)
    argument_map = OpenStudio::Measure::OSArgumentMap.new

    # Apply the measure to the model and optionally run the model
    result = apply_measure_and_run(__method__, measure, argument_map, osm_path, epw_path, run_model: false)
    model = load_model(model_output_path(__method__))
    assert_equal('Success', result.value.valueName)

    # verify objects in model
    verify_ideal_air_loads(model, before)
  end

  # test ideal air loads on doas fan coil
  def test_doas_fc
    osm_name = '370_medium_office_doas_fan_coil_acc_boiler_3A.osm'
    epw_name = 'GA_ROBINS_AFB_722175_12.epw'
    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)

    # Create an instance of the measure
    measure = UpgradeHvacEnableIdealAirLoads.new

    # Load the model; only used here for populating arguments, and for what the building has before the measure
    model = load_model(osm_path)
    before = building_facts(model)
    arguments = measure.arguments(model)
    argument_map = OpenStudio::Measure::OSArgumentMap.new

    # Apply the measure to the model and optionally run the model
    result = apply_measure_and_run(__method__, measure, argument_map, osm_path, epw_path, run_model: false)
    model = load_model(model_output_path(__method__))
    assert_equal('Success', result.value.valueName)

    # verify objects in model
    verify_ideal_air_loads(model, before)
  end

  # test ideal air loads on vav
  def test_vav
    osm_name = '370_warehouse_pvav_gas_boiler_reheat_2A.osm'
    epw_name = 'TX_Port_Arthur_Jeffers_722410_16.epw'
    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)

    # Create an instance of the measure
    measure = UpgradeHvacEnableIdealAirLoads.new

    # Load the model; only used here for populating arguments, and for what the building has before the measure
    model = load_model(osm_path)
    before = building_facts(model)
    arguments = measure.arguments(model)
    argument_map = OpenStudio::Measure::OSArgumentMap.new

    # Apply the measure to the model and optionally run the model
    result = apply_measure_and_run(__method__, measure, argument_map, osm_path, epw_path, run_model: false)
    model = load_model(model_output_path(__method__))
    assert_equal('Success', result.value.valueName)

    # verify objects in model
    verify_ideal_air_loads(model, before)
  end

  # test ideal air loads on baseboard
  def test_baseboard
    osm_name = 'Baseboard_electric_heat_3B.osm'
    epw_name = 'CA_LOS-ANGELES-DOWNTOWN-USC_722874S_16.epw'
    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)

    # Create an instance of the measure
    measure = UpgradeHvacEnableIdealAirLoads.new

    # Load the model; only used here for populating arguments, and for what the building has before the measure
    model = load_model(osm_path)
    before = building_facts(model)
    arguments = measure.arguments(model)
    argument_map = OpenStudio::Measure::OSArgumentMap.new

    # Apply the measure to the model and optionally run the model
    result = apply_measure_and_run(__method__, measure, argument_map, osm_path, epw_path, run_model: false)
    model = load_model(model_output_path(__method__))
    assert_equal('Success', result.value.valueName)

    # verify objects in model
    verify_ideal_air_loads(model, before)
  end

  # test ideal air loads on gshp
  # this addresses a failed model found during testing
  def test_gshp
    osm_name = '380_primary_school_gshp_2a.osm'
    epw_name = 'TX_Port_Arthur_Jeffers_722410_16.epw'
    osm_path = model_input_path(osm_name)
    epw_path = epw_input_path(epw_name)

    # Create an instance of the measure
    measure = UpgradeHvacEnableIdealAirLoads.new

    # Load the model; only used here for populating arguments, and for what the building has before the measure
    model = load_model(osm_path)
    before = building_facts(model)
    arguments = measure.arguments(model)
    argument_map = OpenStudio::Measure::OSArgumentMap.new

    # Apply the measure to the model and optionally run the model
    result = apply_measure_and_run(__method__, measure, argument_map, osm_path, epw_path, run_model: true)
    model = load_model(model_output_path(__method__))
    assert_equal('Success', result.value.valueName)

    # verify objects in model
    verify_ideal_air_loads(model, before)
  end

  # @return [OpenStudio::Measure::OSResult] what the measure reports
  def apply(model)
    runner = OpenStudio::Measure::OSRunner.new(OpenStudio::WorkflowJSON.new)
    @returned = UpgradeHvacEnableIdealAirLoads.new.run(model, runner, OpenStudio::Measure::OSArgumentMap.new)
    runner.result
  end

  # other kinds of systems: variable refrigerant flow, central plants, unit heaters, a store with refrigeration,
  # a restaurant with a service water booster loop and energy management programs
  def test_other_systems
    { 'DOAS_VRF_3A.osm' => 27, '380_vav_chiller_with_gas_boiler_reheat.osm' => 33, 'Unit_heaters.osm' => 13, 'Supermarket_5A.osm' => 36, 'Full_Service_Restaurant_4A.osm' => 12 }.each do |osm, count|
      model = load_model(model_input_path(osm))
      before = building_facts(model)
      result = apply(model)
      assert_equal('Success', result.value.valueName, osm)
      assert(@returned)
      assert_equal('The model has 0 ideal air loads objects.', result.stepInitialCondition.get)
      assert_equal("The model has #{count} ideal air loads objects.", result.stepFinalCondition.get)
      verify_ideal_air_loads(model, before)
    end
  end

  # Gives a zone a space type of its own, with people in it during some hours, and outdoor air
  def occupy(zone, from_hour, to_hour)
    model = zone.model
    schedule = OpenStudio::Model::ScheduleRuleset.new(model, 0.0)
    schedule.setName("People from #{from_hour} to #{to_hour}")
    day = schedule.defaultDaySchedule
    day.addValue(OpenStudio::Time.new(0, from_hour, 0, 0), 0.0)
    day.addValue(OpenStudio::Time.new(0, to_hour, 0, 0), 0.8)
    # a cleaner at night, who is below the 5% that count as occupied
    day.addValue(OpenStudio::Time.new(0, 24, 0, 0), 0.04)
    definition = OpenStudio::Model::PeopleDefinition.new(model)
    definition.setPeopleperSpaceFloorArea(0.05)
    people = OpenStudio::Model::People.new(definition)
    people.setNumberofPeopleSchedule(schedule)
    space_type = OpenStudio::Model::SpaceType.new(model)
    space_type.setName("Space Type from #{from_hour} to #{to_hour}")
    people.setSpaceType(space_type)
    outdoor_air = OpenStudio::Model::DesignSpecificationOutdoorAir.new(model)
    outdoor_air.setName("Outdoor Air from #{from_hour} to #{to_hour}")
    outdoor_air.setOutdoorAirFlowperPerson(0.004)
    space_type.setDesignSpecificationOutdoorAir(outdoor_air)
    zone.spaces.each do |space|
      space.people.each(&:remove)
      space.resetDesignSpecificationOutdoorAir
      space.setSpaceType(space_type)
    end
  end

  # the value of a zone's outdoor air schedule at an hour of every one of its days
  def outdoor_air_at(zone, hour)
    schedule = zone.equipment.filter_map { |equipment| equipment.to_ZoneHVACIdealLoadsAirSystem.is_initialized && equipment.to_ZoneHVACIdealLoadsAirSystem.get }.first.designSpecificationOutdoorAirObject.get.outdoorAirFlowRateFractionSchedule.get.to_ScheduleRuleset.get
    ([schedule.defaultDaySchedule] + schedule.scheduleRules.map(&:daySchedule)).map { |day| day.getValue(OpenStudio::Time.new(0, hour, 0, 0)) }.uniq
  end

  def constant_schedule(model, value)
    schedule = OpenStudio::Model::ScheduleRuleset.new(model, value)
    schedule.setName("Always #{value}")
    schedule
  end

  # One building with every kind of zone. From a file, so that its zones come in the same order every time
  #
  # @return [Array<OpenStudio::Model::ThermalZone>] its nine zones
  def zones_of_all_kinds(model)
    zones = model.getThermalZones.sort_by(&:nameString)
    assert_equal(9, zones.size)
    day, evening, long, longer, heated, cooled, unconditioned, plenum, two_spaces = zones
    occupy(day, 8, 18)
    occupy(evening, 17, 23)
    # these are the same in the first 100 characters
    long.setName("#{'Zone Warehouse Bulk Storage ' * 4}North")
    longer.setName("#{'Zone Warehouse Bulk Storage ' * 4}South")
    # conditioned is heated to more than 5C or cooled to less than 33C. Zones usually share a thermostat, these have their own
    { heated => [20.0, 50.0], cooled => [-10.0, 24.0], unconditioned => [2.0, 40.0], plenum => [20.0, 24.0] }.each do |zone, (heating, cooling)|
      thermostat = OpenStudio::Model::ThermostatSetpointDualSetpoint.new(model)
      thermostat.setHeatingSetpointTemperatureSchedule(constant_schedule(model, heating))
      thermostat.setCoolingSetpointTemperatureSchedule(constant_schedule(model, cooling))
      zone.setThermostatSetpointDualSetpoint(thermostat)
    end
    plenum.setName('Zone Return PLENUM')
    corner = [[200, 200], [200, 202], [202, 202], [202, 200]].map { |x, y| OpenStudio::Point3d.new(x, y, 0) }
    closet = OpenStudio::Model::Space.fromFloorPrint(OpenStudio::Point3dVector.new(corner), 3.0, model).get
    closet.setName('AA Closet')
    closet.setThermalZone(two_spaces)
    outdoor_air = OpenStudio::Model::DesignSpecificationOutdoorAir.new(model)
    outdoor_air.setName('Outdoor Air of Closet')
    closet.setDesignSpecificationOutdoorAir(outdoor_air)

    # equipment
    fan = OpenStudio::Model::FanZoneExhaust.new(model)
    fan.setName('Exhaust Fan of Day Zone')
    assert(fan.addToThermalZone(day))
    condensing_unit = OpenStudio::Model::AirConditionerVariableRefrigerantFlow.new(model)
    terminal = OpenStudio::Model::ZoneHVACTerminalUnitVariableRefrigerantFlow.new(model)
    condensing_unit.addTerminal(terminal)
    assert(terminal.addToThermalZone(evening))
    assert(OpenStudio::Model::ZoneHVACIdealLoadsAirSystem.new(model).addToThermalZone(long))
    zones
  end

  # Which zones get ideal air loads, and when they get outdoor air
  def test_zones_of_all_kinds
    model = load_model(model_input_path('Baseboard_electric_heat_3B.osm'))
    day, evening, long, longer, _heated, _cooled, unconditioned, plenum, two_spaces = zones_of_all_kinds(model)
    assert_equal(long.nameString[0, 100], longer.nameString[0, 100])
    before = building_facts(model)
    before[:zones] -= [unconditioned.nameString, plenum.nameString]
    assert_equal(7, before[:zones].size)
    refute_equal('Outdoor Air of Closet', before[:outdoor_air][two_spaces.nameString])

    result = apply(model)
    assert_equal('Success', result.value.valueName)
    assert_equal('The model has 1 ideal air loads objects.', result.stepInitialCondition.get)
    assert_equal('The model has 7 ideal air loads objects.', result.stepFinalCondition.get)
    verify_ideal_air_loads(model, before)

    # outdoor air when more than 5% of the people are there
    assert_equal([[0.0], [1.0], [0.0]], [4, 12, 21].map { |hour| outdoor_air_at(day, hour) })
    assert_equal([[0.0], [0.0], [1.0]], [4, 12, 21].map { |hour| outdoor_air_at(evening, hour) })
    # every space of a conditioned zone, the small one too
    assert(model.getDesignSpecificationOutdoorAirByName('Outdoor Air of Closet').get.outdoorAirFlowRateFractionSchedule.is_initialized)
  end

  # @todo Zones usually have the outdoor air object of their space type between them. It has one schedule, which is that of the
  #   zone that comes last, so the others get outdoor air at that zone's hours. This states what the measure does, not what it should do.
  def test_zones_that_share_an_outdoor_air_object
    model = load_model(model_input_path('Baseboard_electric_heat_3B.osm'))
    day, evening, = model.getThermalZones.sort_by(&:nameString)
    occupy(day, 8, 18)
    occupy(evening, 17, 23)
    shared = model.getDesignSpecificationOutdoorAirByName('Outdoor Air from 8 to 18').get
    evening.spaces.each { |space| space.setDesignSpecificationOutdoorAir(shared) }
    before = building_facts(model)
    assert_equal('Success', apply(model).value.valueName)
    verify_ideal_air_loads(model, before)
    last = model.getThermalZones.select { |zone| [day, evening].include?(zone) }.last
    expected = last == day ? [[0.0], [1.0], [0.0]] : [[0.0], [0.0], [1.0]]
    [day, evening].each { |zone| assert_equal(expected, [4, 12, 21].map { |hour| outdoor_air_at(zone, hour) }) }
  end

  # Programs of the ground heat exchanger and of the VAV systems go with them. Others stay
  # @todo They are found by name. Programs of the systems with other names stay too, without the equipment they control.
  def test_energy_management_programs
    model = load_model(model_input_path('Baseboard_electric_heat_3B.osm'))
    # a loop the measure removes. The sensors are of its outlet, so that the programs that stay are of equipment that is gone
    loop = OpenStudio::Model::PlantLoop.new(model)
    kinds = %w[Ground_HX_1 Core_VAV_Night Unit_Damper]
    kinds.each do |name|
      sensor = OpenStudio::Model::EnergyManagementSystemSensor.new(model, 'System Node Temperature')
      sensor.setKeyName(loop.supplyOutletNode.handle.to_s)
      sensor.setName("#{name}_Sensor")
      schedule = constant_schedule(model, 1.0)
      actuator = OpenStudio::Model::EnergyManagementSystemActuator.new(schedule, 'Schedule:Year', 'Schedule Value')
      actuator.setName("#{name}_Actuator")
      program = OpenStudio::Model::EnergyManagementSystemProgram.new(model)
      program.setName("#{name}_Program")
      program.addLine("SET #{actuator.nameString} = #{sensor.nameString}")
      manager = OpenStudio::Model::EnergyManagementSystemProgramCallingManager.new(model)
      manager.setName("#{name}_Manager")
      manager.addProgram(program)
      variable = OpenStudio::Model::EnergyManagementSystemInternalVariable.new(model, 'Zone Floor Area')
      variable.setName("#{name}_Variable")
    end
    names = -> { model.objects.select { |object| object.iddObject.name.start_with?('OS:EnergyManagementSystem') }.map(&:nameString).sort }
    assert_equal(15, names.call.size)
    assert_equal('Success', apply(model).value.valueName)
    assert_empty(model.getPlantLoops.select { |found| found.handle == loop.handle })
    assert_equal(%w[Unit_Damper_Actuator Unit_Damper_Manager Unit_Damper_Program Unit_Damper_Sensor Unit_Damper_Variable], names.call)
  end

  # @todo The HVAC systems are gone all the same, though the measure reports that it is not applicable
  def test_no_conditioned_zones
    model = load_model(model_input_path('Baseboard_electric_heat_3B.osm'))
    refute_empty(model.getZoneHVACBaseboardConvectiveElectrics)
    model.getThermalZones.each(&:resetThermostatSetpointDualSetpoint)
    result = apply(model)
    assert_equal('NA', result.value.valueName)
    assert(@returned)
    assert_empty(model.getZoneHVACIdealLoadsAirSystems)
    assert_empty(model.getZoneHVACBaseboardConvectiveElectrics)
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
    model = load_model(model_input_path('Baseboard_electric_heat_3B.osm'))
    result = with_failing_creator { apply(model) }
    assert_equal('Fail', result.value.valueName)
    refute(@returned)
    assert_equal(['Failure in creating ideal loads objects: the reason'], result.stepErrors.to_a)
  end
end
