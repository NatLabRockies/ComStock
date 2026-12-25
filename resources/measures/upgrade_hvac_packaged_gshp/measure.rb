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

require 'comstock-typical'
require 'csv'

# require all .rb files in resources folder
Dir["#{File.dirname(__FILE__)}/resources/*.rb"].sort.each { |file| require file }

# start the measure
class AddPackagedGSHP < OpenStudio::Measure::ModelMeasure
  # resource file modules
  include MakePerformanceCurves

  # Stands in for the ground heat exchanger until that is sized
  GROUND_TEMPERATURE_SOURCE = 'Ground Loop Temperature Source (Ground Heat Exchanger Placeholder)'.freeze

  # openstudio-standards 'VSD DP Reset' curve (18.5% power at 50% flow; 90.1 6.5.4.5.2 allows at most 30% for water-loop
  # heat pumps); the default linear curve gave 50%
  PUMP_PLR_COEFFICIENTS = [0.0, 0.0205, 0.4101, 0.5753].freeze

  # Zone sizing that keeps a cooling design airflow of 1.2 L/s or more, above the least flow of an air loop in EnergyPlus
  COOLING_AIRFLOW_FLOOR = { clg_dsgn_airflow_method: 'DesignDayWithLimit', clg_min_airflow_per_area_m3s_per_m2: 0.0,
                            clg_min_airflow_fraction: 0.0, clg_min_airflow_m3s: 0.0012 }.freeze

  # human readable name
  def name
    # Measure name should be the title case of the class name.
    'add_packaged_gshp'
  end

  # human readable description
  def description
    'Measure replaces existing packaged single-zone RTU system types with ground source heat pump RTUs.'
  end

  # human readable description of modeling approach
  def modeler_description
    'Modeler has option to set backup heat source, prevelence of heat pump oversizing, heat pump oversizing limit, and addition of energy recovery. This measure will work on unitary PSZ systems as well as single-zone, constant air volume air loop PSZ systems.'
  end

  # Define the name and description that will appear in the OpenStudio application
  def name
    'add_packaged_gshp'
  end

  def description
    'This measure replaces packaged single zone systems with a packaged water-to-air ground source heat pump system.'
  end

  def modeler_description
    'This measure identifies all packaged single zone systems in the model and replaces them with a packaged water-to-air ground source heat pump system.'
  end

  # Define the arguments that the user will input
  def arguments(_model)
    args = OpenStudio::Measure::OSArgumentVector.new

    # add options for envelope and lighting measures for measure packages
    # add wall insulation option
    walls = OpenStudio::Measure::OSArgument.makeBoolArgument('walls', true)
    walls.setDisplayName('Upgrade Wall Insulation?')
    walls.setDefaultValue(false)
    args << walls

    # add roof insulation option
    roof = OpenStudio::Measure::OSArgument.makeBoolArgument('roof', true)
    roof.setDisplayName('Upgrade Roof Insulation?')
    roof.setDefaultValue(false)
    args << roof

    # add new windows option
    windows = OpenStudio::Measure::OSArgument.makeBoolArgument('windows', true)
    windows.setDisplayName('Upgrade to New Windows?')
    windows.setDefaultValue(false)
    args << windows

    # add LED lighting option
    lighting = OpenStudio::Measure::OSArgument.makeBoolArgument('lighting', true)
    lighting.setDisplayName('Upgrade to LED Lighting?')
    lighting.setDefaultValue(false)
    args << lighting

    # add options for efficiency measures to be combined with GHP
    # add dcv option
    dcv = OpenStudio::Measure::OSArgument.makeBoolArgument('dcv', true)
    dcv.setDisplayName('Add Demand Control Ventilation?')
    dcv.setDefaultValue(true)
    args << dcv

    # add economizer option
    econ = OpenStudio::Measure::OSArgument.makeBoolArgument('econ', true)
    econ.setDisplayName('Add Economizer?')
    econ.setDefaultValue(true)
    args << econ

    args
  end

  #### Predefined functions
  def thermal_zone_outdoor_airflow_rate(thermal_zone)
    tot_oa_flow_rate = 0.0

    spaces = thermal_zone.spaces.sort

    sum_floor_area = 0.0
    sum_number_of_people = 0.0
    sum_volume = 0.0

    # Variables for merging outdoor air
    sum_oa_for_people = 0.0
    sum_oa_for_floor_area = 0.0
    sum_oa_rate = 0.0
    sum_oa_for_volume = 0.0

    # Find common variables for the new space
    spaces.each do |space|
      floor_area = space.floorArea
      sum_floor_area += floor_area

      number_of_people = space.numberOfPeople
      sum_number_of_people += number_of_people

      volume = space.volume
      sum_volume += volume

      dsn_oa = space.designSpecificationOutdoorAir
      next if dsn_oa.empty?

      dsn_oa = dsn_oa.get

      # compute outdoor air rates in case we need them
      oa_for_people = number_of_people * dsn_oa.outdoorAirFlowperPerson
      oa_for_floor_area = floor_area * dsn_oa.outdoorAirFlowperFloorArea
      oa_rate = dsn_oa.outdoorAirFlowRate
      oa_for_volume = volume * dsn_oa.outdoorAirFlowAirChangesperHour / 3600

      # First check if this space uses the Maximum method and other spaces do not
      if dsn_oa.outdoorAirMethod == 'Maximum'
        sum_oa_rate += [oa_for_people, oa_for_floor_area, oa_rate, oa_for_volume].max
      elsif dsn_oa.outdoorAirMethod == 'Sum'
        sum_oa_for_people += oa_for_people
        sum_oa_for_floor_area += oa_for_floor_area
        sum_oa_rate += oa_rate
        sum_oa_for_volume += oa_for_volume
      end
    end

    tot_oa_flow_rate += sum_oa_for_people
    tot_oa_flow_rate += sum_oa_for_floor_area
    tot_oa_flow_rate += sum_oa_rate
    tot_oa_flow_rate += sum_oa_for_volume

    tot_oa_flow_rate
  end

  # Zone exhaust that the zone's air system has to make up with outdoor air: the maximum flows of the zone's
  # Fan:ZoneExhaust objects. Like the loop's flows, these cover every copy of a multiplied zone (openstudio-standards
  # sizes them from the floor area times the zone multiplier). Exhaust with a balanced exhaust fraction schedule (the
  # baseline's kitchen transfer air) is made up elsewhere and is skipped, as in the Advanced RTU Controls measure.
  def thermal_zone_exhaust_makeup_flow(thermal_zone)
    thermal_zone.equipment.to_a.sum do |equip|
      exhaust_fan = equip.to_FanZoneExhaust
      next 0.0 unless exhaust_fan.is_initialized

      exhaust_fan = exhaust_fan.get
      next 0.0 if exhaust_fan.balancedExhaustFractionSchedule.is_initialized || !exhaust_fan.maximumFlowRate.is_initialized

      exhaust_fan.maximumFlowRate.get
    end
  end

  # Raise a unitary system's supplemental electric coil to its zone's heating design load from the last sizing run when
  # that load is larger than the coil's sized capacity. The load is the Zone Sensible Heating 'User Design Load', which
  # includes the zone heating sizing factor and, like the unit capacities, the zone multiplier. Returns the new capacity
  # in W, or nil when the coil is left as sized.
  def raise_supplemental_coil_to_zone_heating_load(model, unitary_sys, runner)
    supp = unitary_sys.supplementalHeatingCoil
    zone = unitary_sys.controllingZoneorThermostatLocation
    return nil unless supp.is_initialized && supp.get.to_CoilHeatingElectric.is_initialized && zone.is_initialized && model.sqlFile.is_initialized

    coil = supp.get.to_CoilHeatingElectric.get
    return nil unless coil.nominalCapacity.is_initialized

    zone_name = zone.get.name.get.upcase.gsub("'", "''")
    query = "SELECT Value FROM TabularDataWithStrings WHERE ReportName='HVACSizingSummary' AND " \
            "ReportForString='Entire Facility' AND TableName='Zone Sensible Heating' AND " \
            "ColumnName='User Design Load' AND Units='W' AND RowName='#{zone_name}'"
    design_load = model.sqlFile.get.execAndReturnFirstDouble(query)
    return nil unless design_load.is_initialized && design_load.get > coil.nominalCapacity.get

    runner.registerInfo("#{coil.name} raised from #{coil.nominalCapacity.get.round} W to the heating design load of #{zone.get.name}, #{design_load.get.round} W.")
    coil.setNominalCapacity(design_load.get)
    design_load.get
  end

  # determine if the air loop is residential (checks to see if there is outdoor air system object)
  def air_loop_res?(air_loop_hvac)
    is_res_system = true
    air_loop_hvac.supplyComponents.each do |component|
      obj_type = component.iddObjectType.valueName.to_s
      case obj_type
      when 'OS_AirLoopHVAC_OutdoorAirSystem'
        is_res_system = false
      end
    end
    is_res_system
  end

  # Determine if is evaporative cooler
  def air_loop_evaporative_cooler?(air_loop_hvac)
    is_evap = false
    air_loop_hvac.supplyComponents.each do |component|
      obj_type = component.iddObjectType.valueName.to_s
      case obj_type
      when 'OS_EvaporativeCooler_Direct_ResearchSpecial', 'OS_EvaporativeCooler_Indirect_ResearchSpecial', 'OS_EvaporativeFluidCooler_SingleSpeed', 'OS_EvaporativeFluidCooler_TwoSpeed'
        is_evap = true
      end
    end
    is_evap
  end

  # Determine if the air loop is a unitary system
  # @return [Bool] Returns true if a unitary system is present, false if not.
  def air_loop_hvac_unitary_system?(air_loop_hvac)
    is_unitary_system = false
    air_loop_hvac.supplyComponents.each do |component|
      obj_type = component.iddObjectType.valueName.to_s
      case obj_type
      when 'OS_AirLoopHVAC_UnitarySystem', 'OS_AirLoopHVAC_UnitaryHeatPump_AirToAir', 'OS_AirLoopHVAC_UnitaryHeatPump_AirToAir_MultiSpeed', 'OS_AirLoopHVAC_UnitaryHeatCool_VAVChangeoverBypass'
        is_unitary_system = true
      end
    end
    is_unitary_system
  end

  # check if air loop uses district energy
  def air_loop_hvac_served_by_district_energy?(air_loop_hvac)
    served_by_district_energy = false
    thermalzones = air_loop_hvac.thermalZones
    district_energy_types = []
    thermalzones.each do |thermalzone|
      zone_fuels = ''
      htg_fuels = thermalzone.heatingFuelTypes.map(&:valueName)
      if htg_fuels.include?('DistrictHeating')
        zone_fuels = 'DistrictHeating'
        district_energy_types << zone_fuels
      end
      clg_fuels = thermalzone.coolingFuelTypes.map(&:valueName)
      if clg_fuels.include?('DistrictCooling')
        zone_fuels += 'DistrictCooling'
        district_energy_types << zone_fuels
      end
    end
    served_by_district_energy = true unless district_energy_types.empty?
    served_by_district_energy
  end

  # Availability managers of a multizone (PVAV) air loop, recorded as settings so they outlive the loop's removal and
  # can be given to the single-zone loops that replace it. Night cycle zone lists are kept as zone names.
  def pvav_availability_settings(air_loop_hvac, runner)
    settings = []
    air_loop_hvac.availabilityManagers.each do |avm|
      if avm.to_AvailabilityManagerNightCycle.is_initialized
        nc = avm.to_AvailabilityManagerNightCycle.get
        settings << { 'type' => 'NightCycle', 'applicability_schedule' => nc.applicabilitySchedule,
                      'control_type' => nc.controlType, 'thermostat_tolerance' => nc.thermostatTolerance,
                      'cycling_run_time_control_type' => nc.cyclingRunTimeControlType, 'cycling_run_time' => nc.cyclingRunTime,
                      'cooling_zones' => nc.coolingControlThermalZones.map { |z| z.name.get },
                      'heating_zones' => nc.heatingControlThermalZones.map { |z| z.name.get },
                      'heating_fans_only_zones' => nc.heatingZoneFansOnlyThermalZones.map { |z| z.name.get } }
      elsif avm.to_AvailabilityManagerOptimumStart.is_initialized
        os = avm.to_AvailabilityManagerOptimumStart.get
        settings << { 'type' => 'OptimumStart', 'applicability_schedule' => os.applicabilitySchedule,
                      'control_type' => os.controlType, 'maximum_start_time' => os.maximumValueforOptimumStartTime,
                      'control_algorithm' => os.controlAlgorithm, 'constant_gradient_cooling' => os.constantTemperatureGradientduringCooling,
                      'constant_gradient_heating' => os.constantTemperatureGradientduringHeating,
                      'initial_gradient_cooling' => os.initialTemperatureGradientduringCooling,
                      'initial_gradient_heating' => os.initialTemperatureGradientduringHeating,
                      'constant_start_time' => os.constantStartTime, 'number_of_previous_days' => os.numberofPreviousDays }
      else
        runner.registerWarning("Availability manager #{avm.name} (#{avm.iddObjectType.valueName}) on #{air_loop_hvac.name} is not carried over to the packaged GSHP loops.")
      end
    end
    settings
  end

  # Give a single-zone loop that replaces a PVAV the PVAV's availability managers. The night cycle keeps its control
  # type, tolerance, cycling run time and applicability schedule, with the zone lists cut to this loop's zone; types that
  # cycle only zone terminal fans (PFP box fans) cycle the heat pump unit instead, the zone's only fan and heat source.
  def add_pvav_availability_managers(model, air_loop_hvac, thermal_zone, settings)
    zone_name = thermal_zone.name.get
    settings.each do |s|
      case s['type']
      when 'NightCycle'
        control_type = { 'CycleOnAnyZoneFansOnly' => 'CycleOnAny', 'CycleOnAnyHeatingZoneFansOnly' => 'CycleOnAnyHeatingZone' }.fetch(s['control_type'], s['control_type'])
        nc = OpenStudio::Model::AvailabilityManagerNightCycle.new(model)
        nc.setApplicabilitySchedule(s['applicability_schedule'])
        nc.setControlType(control_type)
        nc.setThermostatTolerance(s['thermostat_tolerance'])
        nc.setCyclingRunTimeControlType(s['cycling_run_time_control_type'])
        nc.setCyclingRunTime(s['cycling_run_time'])
        case control_type
        when 'CycleOnControlZone'
          nc.setControlThermalZones([thermal_zone])
        when 'CycleOnAnyCoolingOrHeatingZone', 'CycleOnAnyCoolingZone', 'CycleOnAnyHeatingZone'
          nc.setCoolingControlThermalZones([thermal_zone]) if s['cooling_zones'].include?(zone_name)
          heating = s['heating_zones'].include?(zone_name) || s['heating_fans_only_zones'].include?(zone_name)
          nc.setHeatingControlThermalZones([thermal_zone]) if heating
        end
        air_loop_hvac.addAvailabilityManager(nc)
      when 'OptimumStart'
        os = OpenStudio::Model::AvailabilityManagerOptimumStart.new(model)
        os.setApplicabilitySchedule(s['applicability_schedule'])
        os.setControlType(s['control_type'])
        os.setControlZone(thermal_zone) if s['control_type'] == 'ControlZone'
        os.setMaximumValueforOptimumStartTime(s['maximum_start_time'])
        os.setControlAlgorithm(s['control_algorithm'])
        os.setConstantTemperatureGradientduringCooling(s['constant_gradient_cooling'])
        os.setConstantTemperatureGradientduringHeating(s['constant_gradient_heating'])
        os.setInitialTemperatureGradientduringCooling(s['initial_gradient_cooling'])
        os.setInitialTemperatureGradientduringHeating(s['initial_gradient_heating'])
        os.setConstantStartTime(s['constant_start_time'])
        os.setNumberofPreviousDays(s['number_of_previous_days'])
        air_loop_hvac.addAvailabilityManager(os)
      end
    end
  end

  # Outdoor air and system sizing settings of a multizone (PVAV) air loop, for the single-zone loops that replace it:
  # the minimum outdoor air schedule, minimum limit type and minimum flow (split across the zones below), the
  # mechanical ventilation controller's availability, DCV and method, and the Sizing:System supply air temperatures
  # and outdoor air flags (the outdoor air entries are left out when the loop has no outdoor air system).
  def pvav_outdoor_air_settings(air_loop_hvac, runner)
    settings = {}
    sizing = air_loop_hvac.sizingSystem
    settings['sizing'] = { 'heating_sat' => sizing.centralHeatingDesignSupplyAirTemperature,
                           'cooling_sat' => sizing.centralCoolingDesignSupplyAirTemperature,
                           'all_oa_cooling' => sizing.allOutdoorAirinCooling, 'all_oa_heating' => sizing.allOutdoorAirinHeating }
    return settings unless air_loop_hvac.airLoopHVACOutdoorAirSystem.is_initialized

    oa_controller = air_loop_hvac.airLoopHVACOutdoorAirSystem.get.getControllerOutdoorAir
    min_oa_flow = if oa_controller.minimumOutdoorAirFlowRate.is_initialized
                    oa_controller.minimumOutdoorAirFlowRate.get
                  elsif oa_controller.autosizedMinimumOutdoorAirFlowRate.is_initialized
                    oa_controller.autosizedMinimumOutdoorAirFlowRate.get
                  end
    runner.registerWarning("No minimum outdoor air flow found for #{oa_controller.name}; the replacing loops autosize theirs.") if min_oa_flow.nil?
    controller_mv = oa_controller.controllerMechanicalVentilation
    settings['min_oa_sched'] = oa_controller.minimumOutdoorAirSchedule.is_initialized ? oa_controller.minimumOutdoorAirSchedule.get : nil
    settings['min_limit_type'] = oa_controller.getMinimumLimitType
    settings['min_oa_flow'] = min_oa_flow
    settings['mv_avail_sched'] = controller_mv.availabilitySchedule
    settings['mv_dcv'] = controller_mv.demandControlledVentilation
    settings['mv_method'] = controller_mv.systemOutdoorAirMethod
    settings
  end

  # True when the zone is heated or cooled through a plant loop this measure removes (every plant loop except service
  # water heating): a water coil on its air loop (supply side, outdoor air system, unitary system children, its
  # terminal) or in its zone equipment. Such a unit cannot be kept as it is.
  def zone_uses_removed_plant_loop?(thermal_zone)
    parts = thermal_zone.equipment.to_a
    if thermal_zone.airLoopHVAC.is_initialized
      air_loop = thermal_zone.airLoopHVAC.get
      parts += air_loop.supplyComponents.to_a + air_loop.demandComponents.to_a
      parts += air_loop.airLoopHVACOutdoorAirSystem.get.oaComponents.to_a if air_loop.airLoopHVACOutdoorAirSystem.is_initialized
    end
    seen = {}
    until parts.empty?
      part = parts.shift
      next if seen[part.handle.to_s]

      seen[part.handle.to_s] = true
      parts += part.to_ParentObject.get.children.to_a if part.to_ParentObject.is_initialized
      water_coil = part.to_WaterToAirComponent
      plant_loop = if water_coil.is_initialized
                     water_coil.get.plantLoop
                   elsif part.to_CoilHeatingWaterBaseboard.is_initialized
                     part.to_CoilHeatingWaterBaseboard.get.plantLoop
                   end
      return true if !plant_loop.nil? && plant_loop.is_initialized && !plant_loop.get.name.get.include?('Service')
    end
    false
  end

  # The name an object gets when it is called this: OpenStudio puts a number after a name that is taken.
  #
  # @param given [Array<String>] names the spec gives already; the new one is added
  def free_name(model, name, given = [])
    taken = ->(candidate) { given.any? { |other| other.casecmp?(candidate) } || !model.getObjectsByName(candidate, true).empty? }
    free = name
    number = 0
    free = "#{name} #{number += 1}" while taken.call(free)
    given << free
    free
  end

  # The ground loop, and the condenser loop of the heat pumps that draws on it through a heat exchanger. At first a
  # PlantComponent:TemperatureSource stands in for the borefield. After a GHEDesigner simulation it is replaced with a
  # vertical ground heat exchanger with borehole properties and G-functions per the GHEDesigner output (see borefield_spec).
  #
  # @param names [Hash] the names of the loops and of what is on them, as ground_source_names gives them
  # @return [Hash] the plant_loop_info and the schedules of the spec
  def ground_source_plant_spec(names)
    condenser_low_c = 4.44
    condenser_high_c = 29.44
    ground_low_c = 12.78
    ground_high_c = 24.0
    common = {
      # the heat pumps pull the loops below 0 C in cold climates, so they have 20% propylene glycol
      fluid_type: 'PropyleneGlycol',
      glycol_percent: 0.2,
      min_loop_temp_c: 10.0,
      max_loop_temp_c: 100.0,
      load_distribution_scheme: 'SequentialLoad',
      loop_pipes: false
    }
    pump = {
      obj_type: 'PumpVariableSpeed',
      pump_head_pa: 44_834.7, # 15 ft for primary pump for a primary-secondary system based on Appendix G; does this need to change?
      plr_coeffs: PUMP_PLR_COEFFICIENTS
    }
    ground_loop = {
      name: names[:ground_loop],
      **common,
      design_info: { loop_type: 'Condenser', supply_temp_c: 18.33 }, # is this right? does this need to change to ~140F?
      # Variable speed, as the measure documentation specifies for the ground loop. It runs continuously at no less than
      # 30% of design flow (set after sizing). EnergyPlus requests ground-side flow through the UncontrolledOn heat
      # exchanger only while it sees condenser-side flow, and a minimum-temperature trip clears both; a ground pump that
      # stops (the earlier constant speed pump, 'Intermittent' by default) then never restarts and the condenser loop runs
      # away cold. The documented control to a 5-10 F differential across the heat exchanger has no EnergyPlus pump
      # equivalent: flow is the heat exchanger's design flow while any heat pump runs, and the minimum otherwise.
      supply_inlet_components: [{ **pump, name: names[:ground_pump], pump_ctrl_type: 'Continuous' }],
      supply_branches: [[{ obj_type: 'PlantComponentTemperatureSource', name: names[:temperature_source], temp_spec_type: 'Constant',
                           source_temp_c: ground_low_c }]],
      # TODO determine if a schedule that follows the monthly ground temperature
      # would result in significantly different loads
      controls: [{ spm_type: 'ScheduledDual', name: names[:ground_setpoint_manager],
                   spm_hi_sch_name: names[:ground_high_schedule], spm_lo_sch_name: names[:ground_low_schedule] }]
    }
    condenser_loop = {
      name: names[:condenser_loop],
      **common,
      # EnergyPlus sizes the heat pump water flow as heating capacity / (delta T rho cp), with heating sized to cooling;
      # 4.9 K gives the Trane rated flow (30 gpm at 124.4 kBtu/h cooling, 20% propylene glycol), about 3 gpm/ton
      design_info: { loop_type: 'Condenser', supply_temp_c: 18.3, temp_delta_k: 4.9 }, # 65F
      supply_inlet_components: [{ **pump, name: names[:condenser_pump], pump_ctrl_type: 'Continuous' }],
      supply_branches: [[{
        obj_type: 'HeatExchangerFluidToFluid', name: names[:heat_exchanger], plant_loop_name: names[:ground_loop],
        hx_mode_type: 'Ideal', control_type: 'UncontrolledOn', hx_end_use: 'LoopToLoop',
        # An inlet below the operation minimum temperature limit switches the ideal HX off and the condenser loop runs away
        # cold. OpenStudio's 0 C default tripped it, and so did -6 C (above 20% propylene glycol's -7 C freeze point) on a
        # momentary inlet dip during a sizing run. -40 C keeps the HX on; it does not model freeze protection.
        min_operation_temp_c: -40.0
      }]],
      controls: [{ spm_type: 'ScheduledDual', name: names[:condenser_setpoint_manager],
                   spm_hi_sch_name: names[:condenser_high_schedule], spm_lo_sch_name: names[:condenser_low_schedule] }]
    }
    schedules = { condenser_high_schedule: condenser_high_c, condenser_low_schedule: condenser_low_c,
                  ground_high_schedule: ground_high_c, ground_low_schedule: ground_low_c }
    { plant_loop_info: [ground_loop, condenser_loop],
      schedules: schedules.map { |name, value| { name: names[name], value: value, constant_object: true } } }
  end

  # Names for the loops between the heat pumps and the ground. Another ground source measure can have run on the model
  # before and have left its schedules.
  def ground_source_names(model, given)
    {
      condenser_loop: 'Condenser Loop', condenser_pump: 'Condenser loop circulation pump', condenser_setpoint_manager: 'Condenser Loop Setpoint Manager',
      condenser_high_schedule: 'Condenser Loop High Temp Schedule', condenser_low_schedule: 'Condenser Loop Low Temp Schedule',
      heat_exchanger: 'HX for heat pump',
      ground_loop: 'Ground Loop', ground_pump: 'Ground loop circulation pump', ground_setpoint_manager: 'Ground Loop Setpoint Manager',
      ground_high_schedule: 'Ground Loop High Temp Schedule', ground_low_schedule: 'Ground Loop Low Temp Schedule',
      temperature_source: GROUND_TEMPERATURE_SOURCE
    }.transform_values { |name| free_name(model, name, given) }
  end

  # The parts of a packaged heat pump unit, for the supply_components of an air loop in an HVAC creator spec: an electric
  # preheat coil, the unit, and the setpoint managers of the two
  #
  # @param names [Hash] the names of what the unit is made of
  # @param fan [Hash] what the unit before the change says of the fan and its schedules
  # @param operation_schedule [String] name of the availability schedule of the zone's system
  # @param performance [Hash] what catalog_performance gives
  # @return [Array<Hash>]
  def packaged_unit_components(zone_name, names, condenser_loop_name:, fan:, operation_schedule:, performance:)
    # A unit that replaces a PSZ unitary system runs as that unit did: its fan availability (always on in the
    # baselines) and its fan operating mode schedule, so in the sampled night fan-cycling modes it runs its
    # fan continuously while the loop's schedule is on and cycles on load otherwise, holding the setback setpoints
    # as the baseline unit does; fan-on baselines stay continuous. With the fan available only on the occupancy
    # schedule and an always-on operating mode, the night cycle manager held zones about 1 C below their setpoints
    # and zones with no occupancy (storage, restrooms) never got occupied operation.
    # A unit that replaces a PVAV is available on the PVAV's availability schedule, as the PVAV supply fan was, and
    # runs continuously while available; outside it the PVAV's night cycle (or optimum start) manager turns it on.
    baseline_fan_op_sched = fan['baseline_fan_op_sched']
    fan_spec = {
      obj_type: 'FanVariableVolume',
      name: names[:fan],
      schedule_name: baseline_fan_op_sched.nil? ? operation_schedule : fan['baseline_fan_avail_sched'].nameString,
      # The old 'Single Zone VAV Fan ' string matched nothing (no-op through 2025R3); 'Single Zone VAV' applies the intended
      # curve. Leave it out for 2025R3 parity.
      # TODO: the least flow of the fan's power is that of the curve (10%), and not the turndown of the unit (min_fan_flow_ratio)
      curve_type: 'Single Zone VAV'
    }
    # set pressure rise based on previous fan, since assuming distribution system characteristics remain basically the same
    # check for a similar fan in the baseline to set these parameters based on--otherwise, will do so after sizing
    unless fan['pressure_rise'].nil?
      # Set fan motor eff and fan total eff based on current standards applied to previous fan sizing, assuming sizing will be similar and new fan being installed
      fan_spec.merge!(pressure_rise_pa: fan['pressure_rise'], motor_eff: fan['fan_motor_eff'], fan_total_eff: fan['fan_eff'] * fan['fan_motor_eff'])
    end
    unit = {
      obj_type: 'AirLoopHVACUnitarySystem',
      name: names[:unit],
      control_type: 'Load',
      control_zone_name: zone_name,
      # the replaced PSZ unit's fan operating mode schedule (see the fan above); continuous for PVAV replacements
      fan_operation: { placement: 'DrawThrough', op_mode_sch_name: baseline_fan_op_sched.nil? ? 'AlwaysOn' : baseline_fan_op_sched.nameString },
      # the flow without a load is set after sizing
      operating_airflows: { autosize: true, no_load_m3s: 0.0 },
      # Supplemental electric heating for heating loads above what the heat pump, sized to the cooling load, can meet
      # (measure documentation sec. 3.2.1). It is autosized in the sizing run and raised to the zone's heating design
      # load after sizing below; Load control runs it only after the heat pump. Its outlet is capped by the maximum
      # supply air temperature, 50 C: the zone heating design supply air temperature the sizing uses (122 F below) and
      # the HP setpoint manager's maximum, so the units can deliver the heating airflow they are sized for. A
      # ground-source unit has no air-source low-temperature lockout, so the 4.4 C (40 F) limit is raised to 21 C, as in
      # the console measure.
      max_supply_air_temp_c: 50.0,
      supplemental_max_oat_c: 21.0,
      # The coils have the catalog performance tables and rating conditions before the sizing run, so EnergyPlus sizes
      # them with these instead of OpenStudio's default curves
      components: [
        fan_spec,
        { obj_type: 'CoilCoolingWaterToAirHeatPump', name: names[:cooling_coil], plant_loop_name: condenser_loop_name, **performance[:cooling_coil] },
        { obj_type: 'CoilHeatingWaterToAirHeatPump', name: names[:heating_coil], plant_loop_name: condenser_loop_name, **performance[:heating_coil] },
        { obj_type: 'CoilHeatingElectric', name: names[:supplemental_coil], role: 'supplemental', efficiency: 1.0 }
      ]
    }
    [
      # electric preheat coil to temper ventilation air
      { obj_type: 'CoilHeatingElectric', name: names[:preheat_coil], efficiency: 0.95 },
      unit,
      { spm_type: 'SingleZoneReheat', name: names[:supply_setpoint_manager], control_zone_name: zone_name, min_setpt_c: 12.78, max_setpt_c: 50.0 },
      { spm_type: 'Scheduled', name: names[:preheat_setpoint_manager], spm_node: names[:preheat_coil], spm_sch_name: names[:preheat_schedule] }
    ]
  end

  # The air loop and the zone of a unit that takes the place of a PVAV system in a zone, as parts of the HVAC creator spec
  #
  # @param oa_settings [Hash, nil] the outdoor air and sizing settings of the PVAV system, from pvav_outdoor_air_settings
  # @param terminal_name [String] name for the terminal
  # @param operation_schedule [String] name of the availability schedule of the PVAV system
  # @param min_flow_ratio [Float] the least air flow of the unit, as a fraction of its design air flow
  # @param exhaust_flow [Float, nil] the exhaust of the zone the unit has to be sized for, if any (all copies of the zone)
  # @param zone_oa_flow [Float] design outdoor air of the zone (one copy)
  # @return [Array<Hash>] the air_system_info entry, without its supply components, and the zone_info entry
  def packaged_air_loop_specs(thermal_zone, air_loop_name, terminal_name:, oa_settings:, operation_schedule:, min_flow_ratio:, exhaust_flow:, zone_oa_flow:)
    # OpenStudio's Sizing:System defaults for a new loop are 100% outdoor air in cooling and heating and a 16.7 C
    # central heating supply air temperature, which sized the heat pumps and preheat coil as if they supplied only
    # outdoor air at design; take the PVAV loop's settings (mixed air, 12.8 C, the 55 F preheat target of the doc)
    design_info = {}
    unless oa_settings.nil?
      design_info = { all_oa_in_cooling: oa_settings['sizing']['all_oa_cooling'], all_oa_in_heating: oa_settings['sizing']['all_oa_heating'],
                      des_cool_sat_c: oa_settings['sizing']['cooling_sat'], des_heat_sat_c: oa_settings['sizing']['heating_sat'] }
    end
    # A loop that replaces a PVAV keeps the PVAV's outdoor air controls: its minimum outdoor air
    # schedule (occupancy, or constant 1 where the baseline ventilates during night cycling), minimum limit type and
    # its mechanical ventilation controller (off for a fixed-damper baseline); its minimum outdoor air flow is
    # autosized to the zone's own design outdoor air (see above). OpenStudio writes the minimum outdoor air schedule
    # into an always-on mechanical ventilation availability, and the economizer measure's EMS reads it. The dcv and
    # econ options then change it on purpose.
    ventilation = { min_oa_sch_name: 'AlwaysOn' }
    unless oa_settings.nil? || oa_settings['min_limit_type'].nil?
      ventilation[:min_oa_sch_name] = oa_settings['min_oa_sched'].nameString unless oa_settings['min_oa_sched'].nil?
      ventilation[:min_oa_flow_m3s] = oa_settings['min_oa_flow'] unless oa_settings['min_oa_flow'].nil?
      ventilation.merge!(min_limit_type: oa_settings['min_limit_type'], controller_mv_sch_name: oa_settings['mv_avail_sched'].nameString,
                         dcv: oa_settings['mv_dcv'], sys_oa_method: oa_settings['mv_method'])
    end
    # Floor the zone's cooling design airflow at 1.2 L/s. A sliver zone on a PVAV (e.g. a 1.8 m2 data closet) gets its
    # own loop here; sized on mixed air its design flow fell below EnergyPlus's 1 L/s branch minimum and the sizing
    # run failed (NaN flows). Only the absolute minimum applies (no per-area or fractional minimum), so zones that
    # size above 1.2 L/s are unchanged; the system and unit airflows follow the larger cooling design flow.
    zone_sizing = {
      # adjusted zone design temperatures for ptac
      clg_dsgn_sup_air_temp_c: OpenStudio.convert(57.0, 'F', 'C').get, htg_dsgn_sup_air_temp_c: OpenStudio.convert(122.0, 'F', 'C').get,
      clg_dsgn_sup_air_humidity_ratio_kgpkg: 0.008, htg_dsgn_sup_air_humidity_ratio_kgpkg: 0.008, **COOLING_AIRFLOW_FLOOR
    }
    # A zone whose exhaust the PVAV's outdoor air made up (restrooms) now gets that make-up air from its own unit:
    # EnergyPlus holds a loop's outdoor air at no less than its zones' exhaust. Size the unit for it, as the baseline
    # PVAV conditioned it: the zone's cooling design airflow is at least the exhaust and the loop's design outdoor
    # air is the exhaust, so the coils are sized for that outdoor air. The minimum outdoor air stays the zone's own,
    # which an autosized minimum would not (EnergyPlus raises the outdoor air to the
    # exhaust while the exhaust fan runs), and the airflows after sizing stay at or above the exhaust. The exhaust flow covers all
    # copies of a multiplied zone, as the loop's flows do; Sizing:Zone's absolute minimum is for one copy (EnergyPlus
    # multiplies it by the zone multiplier), as are the 1.2 L/s floor and the zone's design outdoor air.
    unless exhaust_flow.nil?
      zone_sizing[:clg_min_airflow_m3s] = exhaust_flow / thermal_zone.multiplier
      design_info[:des_outdoor_airflow_m3s] = exhaust_flow
      ventilation[:min_oa_flow_m3s] ||= zone_oa_flow * thermal_zone.multiplier
    end
    # TODO: a zone with more outdoor air than its terminal had air gets no minimum; OpenStudio refuses a fraction over 1, which should be 1
    terminal = { air_terminal_type: 'AirTerminalSingleDuctVAVHeatAndCoolNoReheat', name: terminal_name }
    terminal[:vav] = { min_flow_frac: min_flow_ratio } if min_flow_ratio <= 1.0
    air_loop = {
      name: air_loop_name,
      design_info: design_info,
      oa_control: { ventilation: ventilation, economizer: { reset_min_db: true } },
      # Set schedule based on that zone's previous schedule
      availability: { schedule_name: operation_schedule }
    }
    [air_loop, { zone_name: thermal_zone.nameString, air_loop_name: air_loop_name, air_terminal_info: terminal, zone_sizing: zone_sizing }]
  end

  # Names for the parts of a unit on an air loop. Those without the name of the loop in them are the same for every unit,
  # and get the numbers OpenStudio would give them.
  def packaged_unit_names(model, air_loop_name, given)
    {
      unit: "#{air_loop_name} Unitary HP", fan: "#{air_loop_name} Fan",
      cooling_coil: "#{air_loop_name} Heat Pump Cooling Coil", heating_coil: "#{air_loop_name} Heat Pump Heating Coil",
      supplemental_coil: 'Supplemental Heating Coil', preheat_coil: 'Electric Preheat Coil',
      supply_setpoint_manager: 'HP Supply Temp Setpoint Manager', preheat_setpoint_manager: 'OA Preheat Coil Setpoint Manager',
      preheat_schedule: 'Preheat Coil Temp Schedule'
    }.transform_values { |name| free_name(model, name, given) }
  end

  # Applies a spec, and reports what it cannot do
  #
  # @return [Boolean]
  def apply_spec(model, runner, spec, purpose)
    OpenstudioStandards::HVAC.apply_hvac(model, spec, strict: true, trial: false)
    true
  rescue ArgumentError => e
    runner.registerError("Could not #{purpose}: #{e.message}")
    false
  end

  # The borefield that GHEDesigner designed, in the place of the temperature source that stood in for it in the annual run.
  # The fluid of the ground loop stays as it is.
  #
  # @param temperature_source_name [String] the PlantComponentTemperatureSource on the ground loop
  # @param name [String] name for the ground heat exchanger
  # @param ghe_sys [Hash] the 'ghe_system' part of GHEDesigner's SimulationSummary.json
  # @param g_functions [CSV::Table] GHEDesigner's Gfunction.csv
  # @param pipe_thermal_conductivity_w_per_m_k [Float] from the input of GHEDesigner, whose summary does not have it
  # @return [Hash] the spec
  def borefield_spec(temperature_source_name, name, ghe_sys, g_functions, pipe_thermal_conductivity_w_per_m_k)
    # Check unit strings for all numeric values in case GHEDesigner changes units
    number_of_boreholes = ghe_sys['number_of_boreholes']

    throw 'Unexpected units' unless ghe_sys['fluid_mass_flow_rate_per_borehole']['units'] == 'kg/s'
    fluid_mass_flow_rate_per_borehole_kg_per_s = ghe_sys['fluid_mass_flow_rate_per_borehole']['value']

    throw 'Unexpected units' unless ghe_sys['fluid_density']['units'] == 'kg/m3'
    fluid_density_kg_per_m3 = ghe_sys['fluid_density']['value']
    fluid_vol_flow_rate_per_borehole_m3_per_s = fluid_mass_flow_rate_per_borehole_kg_per_s / fluid_density_kg_per_m3
    fluid_vol_flow_rate_sum_all_boreholes_m3_per_s = fluid_vol_flow_rate_per_borehole_m3_per_s * number_of_boreholes

    throw 'Unexpected units' unless ghe_sys['active_borehole_length']['units'] == 'm'
    active_borehole_length_m = ghe_sys['active_borehole_length']['value']

    throw 'Unexpected units' unless ghe_sys['soil_thermal_conductivity']['units'] == 'W/m-K'
    soil_thermal_conductivity_w_per_m_k = ghe_sys['soil_thermal_conductivity']['value']

    throw 'Unexpected units' unless ghe_sys['soil_volumetric_heat_capacity']['units'] == 'kJ/m3-K'
    soil_volumetric_heat_capacity_kj_per_m3_k = ghe_sys['soil_volumetric_heat_capacity']['value']
    soil_volumetric_heat_capacity_j_per_m3_k = OpenStudio.convert(soil_volumetric_heat_capacity_kj_per_m3_k,
                                                                  'kJ/m^3*K', 'J/m^3*K').get

    throw 'Unexpected units' unless ghe_sys['soil_undisturbed_ground_temp']['units'] == 'C'
    soil_undisturbed_ground_temp_c = ghe_sys['soil_undisturbed_ground_temp']['value']

    # TODO: remove W/mK once https://github.com/BETSRG/GHEDesigner/issues/76 is fixed
    throw 'Unexpected units' unless ['W/mK', 'W/m-K'].include?(ghe_sys['grout_thermal_conductivity']['units'])
    grout_thermal_conductivity_w_per_m_k = ghe_sys['grout_thermal_conductivity']['value']

    throw 'Unexpected units' unless ghe_sys['pipe_geometry']['pipe_outer_diameter']['units'] == 'm'
    pipe_outer_diameter_m = ghe_sys['pipe_geometry']['pipe_outer_diameter']['value']
    throw 'Unexpected units' unless ghe_sys['pipe_geometry']['pipe_inner_diameter']['units'] == 'm'
    pipe_inner_diameter_m = ghe_sys['pipe_geometry']['pipe_inner_diameter']['value']
    pipe_thickness_m = (pipe_outer_diameter_m - pipe_inner_diameter_m) / 2.0

    throw 'Unexpected units' unless ghe_sys['shank_spacing']['units'] == 'm'
    u_tube_shank_spacing_m = ghe_sys['shank_spacing']['value']

    # GHEDesigner names the g-function column after the borehole length (H:118.85); the fixed 'H:79.59' key read nil, so every g value was 0
    g_col = g_functions.headers.find { |h| h.to_s.start_with?('H:') && !h.to_s.end_with?('_bhw') } || g_functions.headers[1]

    {
      retrofit_info: [{
        operation: 'replace',
        select: { what: 'component', name: temperature_source_name },
        with: {
          obj_type: 'GroundHeatExchangerVertical',
          name: name,
          design_flow_m3s: fluid_vol_flow_rate_sum_all_boreholes_m3_per_s, # total for borefield
          num_boreholes: number_of_boreholes,
          borehole_length_m: active_borehole_length_m, # Depth of 1 borehole ##AA confirm this is correct
          ground_conductivity_w_per_mk: soil_thermal_conductivity_w_per_m_k,
          ground_heat_capacity_j_per_m3k: soil_volumetric_heat_capacity_j_per_m3_k,
          ground_temp_c: soil_undisturbed_ground_temp_c,
          grout_conductivity_w_per_mk: grout_thermal_conductivity_w_per_m_k,
          pipe_conductivity_w_per_mk: pipe_thermal_conductivity_w_per_m_k,
          pipe_outer_diameter_m: pipe_outer_diameter_m,
          pipe_thickness_m: pipe_thickness_m,
          u_tube_distance_m: u_tube_shank_spacing_m,
          # TODO: check with Matt Mitchell whether g_function_reference_ratio is necessary
          g_functions: g_functions.map { |r| [r['ln(t/ts)'].to_f, r[g_col].to_f] }
        }
      }]
    }
  end

  # Define the main method that will be called by the OpenStudio application
  def run(model, runner, user_arguments)
    super(model, runner, user_arguments)

    # build standard to use OS standards methods
    template = 'ComStock 90.1-2019'
    std = Standard.build(template)
    # get climate zone value
    OpenstudioStandards::Weather.model_get_climate_zone(model)

    # assign user inputs to variables
    dcv = runner.getBoolArgumentValue('dcv', user_arguments)
    econ = runner.getBoolArgumentValue('econ', user_arguments)
    walls = runner.getBoolArgumentValue('walls', user_arguments)
    roof = runner.getBoolArgumentValue('roof', user_arguments)
    windows = runner.getBoolArgumentValue('windows', user_arguments)
    lighting = runner.getBoolArgumentValue('lighting', user_arguments)

    # check if GroundHeatExchanger:Vertical is present (for package runs)
    if !model.getObjectsByType(OpenStudio::Model::GroundHeatExchangerVertical.iddObjectType).empty?
      runner.registerAsNotApplicable('Model already contains a GroundHeatExchanger:Vertical, upgrade is not applicable.')
      return true
    end

    # check if model has airloops, if not register not applicable
    all_air_loops = model.getAirLoopHVACs
    if all_air_loops.empty?
      runner.registerAsNotApplicable('Model has no air loops, meaning existing HVAC system is not PSZ, PVAV, or VAV and measure is not applicable.')
      return true
    end

    # check if any air loops are served by district energy, if so register not applicable
    all_air_loops.each do |air_loop_hvac|
      if air_loop_hvac_served_by_district_energy?(air_loop_hvac)
        runner.registerAsNotApplicable('Existing building served by district energy, measure is not applicable.')
        return true
      end
    end

    # make list of zone equipment to delete
    equip_to_delete = []
    # Data center zones keep their own units (the typical builders give them their own unit): their loop is left out
    # of the inventory, their equipment is kept and they are skipped below. High-ITE data centers have CRAC/CRAH loops;
    # small 'datacenter/low ITE' IT closets (outpatients) fall below the gem's equipment density test, so a closet on
    # its own single-zone unit (PSZ-AC) is matched by name and keeps it; a closet on a multizone PVAV is converted with
    # the rest of that loop. Loop name is the fallback test. A data center unit heated or cooled through a plant loop
    # (a PSZ-AC with a boiler's hot water coil) is converted with the rest of the building instead: the plant loops are
    # removed below, which would leave its water coils unconnected and stop EnergyPlus.
    data_centers_on_plant = []
    data_center_zone_names = model.getThermalZones.select do |thermal_zone|
      named_crac = thermal_zone.airLoopHVAC.is_initialized && thermal_zone.airLoopHVAC.get.name.to_s.match?(/\b(CRAC|CRAH)\b/i)
      space_type_names = thermal_zone.spaces.map do |space|
        next '' unless space.spaceType.is_initialized

        space_type = space.spaceType.get
        "#{space_type.name} #{space_type.standardsSpaceType.is_initialized ? space_type.standardsSpaceType.get : ''}"
      end
      single_zone_loop = thermal_zone.airLoopHVAC.is_initialized && thermal_zone.airLoopHVAC.get.thermalZones.size == 1
      named_data_center = single_zone_loop && ([thermal_zone.name.get] + space_type_names).any? { |name| name.match?(/data ?center|computer room/i) }
      data_center = named_crac || named_data_center ||
                    (OpenstudioStandards::HVAC.respond_to?(:thermal_zone_data_center?) && OpenstudioStandards::HVAC.thermal_zone_data_center?(thermal_zone))
      if data_center && zone_uses_removed_plant_loop?(thermal_zone)
        data_centers_on_plant << thermal_zone.name.get
        next false
      end
      data_center
    end.map { |thermal_zone| thermal_zone.name.get }
    runner.registerInfo("Data center zones kept on their CRAC/CRAH and not given a packaged GSHP: #{data_center_zone_names.join(', ')}") unless data_center_zone_names.empty?
    runner.registerInfo("Data center zones converted with the building because their units use a plant loop this measure removes: #{data_centers_on_plant.join(', ')}") unless data_centers_on_plant.empty?
    # if zone has baseboard electric (typically small, storage style space types), skip this zone and do not add GHP here
    zones_to_skip = []
    unconditioned_zones = []
    # check for baseboard electric and add to array of zone equipment to delete
    model.getThermalZones.each do |thermal_zone|
      # data center zones keep everything they have
      if data_center_zone_names.include?(thermal_zone.name.get)
        zones_to_skip << thermal_zone.name.get
        next
      end
      # if original zone has no equipment (unconditioned), skip this zone entirely
      if thermal_zone.equipment.empty?
        unconditioned_zones << thermal_zone.name.get
      # if original zone is typically conditioned with baseboards (as opposed to an RTU), maintain this
      elsif ['Bulk', 'Entry'].any? { |word| thermal_zone.name.get.include?(word) }
        zones_to_skip << thermal_zone.name.get
      end

      # delete old zone equipment except if its a baseboard or unit heater
      thermal_zone.equipment.each do |equip|
        # dont delete diffusers from PSZs, these will be reused
        next if equip.to_AirTerminalSingleDuctConstantVolumeNoReheat.is_initialized
        # zone exhaust fans (kitchen hoods, restrooms, labs) are not part of the replaced system; keep them and their
        # schedules so exhaust and makeup air stay as in the baseline
        next if equip.to_FanZoneExhaust.is_initialized

        if equip.to_ZoneHVACBaseboardConvectiveElectric.is_initialized
          zones_to_skip << thermal_zone.name.get
        elsif equip.to_ZoneHVACUnitHeater.is_initialized
          zones_to_skip << thermal_zone.name.get
        else
          equip_to_delete << equip
        end
      end
    end

    # get applicable psz hvac air loops
    psz_air_loops = []
    pvav_air_loops = []
    all_air_loops.each do |air_loop_hvac|
      # skip CRAC/CRAH loops serving data center zones; they stay as they are
      next if air_loop_hvac.thermalZones.any? { |thermal_zone| data_center_zone_names.include?(thermal_zone.name.get) }
      # skip units that are not single zone
      if air_loop_hvac.thermalZones.length == 1

        # skip DOAS units; check sizing for all OA and for DOAS in name
        sizing_system = air_loop_hvac.sizingSystem
        if sizing_system.allOutdoorAirinCooling && sizing_system.allOutdoorAirinHeating && (air_loop_res?(air_loop_hvac) == false) && (air_loop_hvac.name.to_s.include?('DOAS') || air_loop_hvac.name.to_s.include?('doas'))
          next
        end

        # skip if residential system
        next if air_loop_res?(air_loop_hvac)
        # skip if system has no outdoor air, also indication of residential system
        next unless air_loop_hvac.airLoopHVACOutdoorAirSystem.is_initialized
        # skip if evaporative cooling systems
        next if air_loop_evaporative_cooler?(air_loop_hvac)

        # look for PVAV and VAV systems (some might only have 1 zone per air loop)
        if ['PVAV'].any? { |word| air_loop_hvac.name.get.include?(word) }
          air_loop_hvac.supplyComponents.each do |component|
            # filter out VAV with PFP boxes, which are labeled as PVAV systems but are actually VAV
            if component.to_CoilCoolingWater.is_initialized
              runner.registerAsNotApplicable('Air loop has a chilled water coil, indicating that it is a VAV chiller with PFP boxes system. Measure is not applicable.')
              return true
            end
          end
          runner.registerInfo("pvav air loop #{air_loop_hvac.name}")
          runner.registerInfo('Model has a PVAV system, measure will be applicable.')
          pvav_air_loops << air_loop_hvac
        elsif ['VAV'].any? { |word| air_loop_hvac.name.get.include?(word) }
          runner.registerAsNotApplicable('Model has VAV system, measure is not applicable.')
          return true
        else
          # add applicable air loop to list
          psz_air_loops << air_loop_hvac
        end
        # add area served by air loop
      elsif air_loop_hvac.thermalZones.length > 1
        # look for PVAV and VAV systems
        if ['PVAV'].any? { |word| air_loop_hvac.name.get.include?(word) }
          air_loop_hvac.supplyComponents.each do |component|
            # filter out VAV with PFP boxes, which are labeled as PVAV systems but are actually VAV
            if component.to_CoilCoolingWater.is_initialized
              runner.registerAsNotApplicable('Air loop has a chilled water coil, indicating that it is a VAV chiller with PFP boxes system. Measure is not applicable.')
              return true
            end
          end
          runner.registerInfo('Model has a PVAV system, measure will be applicable.')
          runner.registerInfo("pvav air loop #{air_loop_hvac.name}")
          pvav_air_loops << air_loop_hvac
        elsif ['VAV'].any? { |word| air_loop_hvac.name.get.include?(word) }
          runner.registerAsNotApplicable('Model has VAV system, measure is not applicable.')
          return true
        end
      end
    end

    # check if there are any packaged single zone systems in the model
    if psz_air_loops.empty? && pvav_air_loops.empty?
      runner.registerAsNotApplicable('Model has no applicable air loops, measure is not applicable.')
      return true
    end

    preheat_coil_min_temp = 10.0 # 50F

    # get necessary schedules, etc. from unitary system object
    # initialize variables before loop
    unitary_availability_sched = 'tmp'
    control_zone = 'tmp'
    dehumid_type = 'tmp'
    supply_fan_op_sched = 'tmp'
    supply_fan_avail_sched = 'tmp'
    fan_tot_eff = 0.63
    fan_mot_eff = 0.29
    fan_static_pressure = 50.0

    min_flow = 0.66 # based on airflow turndown for Trane GWS 10-ton unit
    zone_data = {} # create a hash to store zone level hvac data

    # Get ventilation rates for PVAV systems
    pvav_air_loops.each do |pvav_air_loop|
      pvav_air_loop.thermalZones
      # get the air loop HVAC availability schedule
      hvac_operation_sched = pvav_air_loop.availabilitySchedule
      if hvac_operation_sched.to_ScheduleConstant.is_initialized
        hvac_operation_sched = hvac_operation_sched.to_ScheduleConstant.get
      elsif hvac_operation_sched.to_ScheduleRuleset.is_initialized
        hvac_operation_sched = hvac_operation_sched.to_ScheduleRuleset.get
      else
        # TODO: air_loop_hvac does not exist here, so this and the errors below stop with an error of Ruby
        runner.registerError("Air loop availability schedule for #{air_loop_hvac.name} not supported.")
        return false
      end
      prev_pressure_rise = 0
      if pvav_air_loop.supplyFan.is_initialized
        fan = pvav_air_loop.supplyFan.get
        runner.registerInfo("fan #{fan}")
        if fan.to_FanVariableVolume.is_initialized
          fan = fan.to_FanVariableVolume.get
          prev_pressure_rise = fan.pressureRise
        end
      end

      # the PVAV's operation outside its schedule (night cycling, optimum start), its outdoor air controls and its sizing
      # temperatures, for the single-zone loops that replace it; read now because the PVAV loop is removed below.
      pvav_avail_settings = pvav_availability_settings(pvav_air_loop, runner)
      pvav_oa_settings = pvav_outdoor_air_settings(pvav_air_loop, runner)

      pvav_air_loop.thermalZones.each do |thermal_zone|
        zone_data[thermal_zone.name.to_s] = {} # creating as a placeholder
        zone_data["#{thermal_zone.name} schedule"] = hvac_operation_sched # save operation schedule from main air loop for use later
        zone_data["#{thermal_zone.name} pvav_avail_settings"] = pvav_avail_settings
        # Each replacing unit is a single-zone system, so its minimum outdoor air is autosized to its own zone's design
        # outdoor air, as for a new PSZ unit (and the baseline's PSZ systems). The PVAV's minimum is not split across
        # the zones: for multizone VAV the typical workflow raises it for system ventilation efficiency (up to 1/0.6 of
        # the zone sum in newer vintages), which a single-zone unit does not need; a split share could also exceed a
        # unit's own airflow, which stopped EnergyPlus ('maximum outdoor air flow rate < minimum'). The PVAV's minimum
        # outdoor air schedule, limit type and ventilation controller settings still carry over. A PVAV with DCV keeps
        # its zero minimum (as openstudio-standards sets it when enabling DCV), so the ventilation controller sets each
        # unit's outdoor air from its zone's occupancy, as before.
        zone_oa_settings = pvav_oa_settings.dup
        zone_oa_settings['min_oa_flow'] = pvav_oa_settings['mv_dcv'] == true ? pvav_oa_settings['min_oa_flow'] : nil
        zone_data["#{thermal_zone.name} pvav_oa_settings"] = zone_oa_settings
        pfp_box = false

        zone_data[thermal_zone.name.to_s]['prev_pressure_rise'] = prev_pressure_rise if prev_pressure_rise > 0

        zone_oa_flow = thermal_zone_outdoor_airflow_rate(thermal_zone)
        zone_data["#{thermal_zone.name} zone_oa_flow"] = zone_oa_flow
        runner.registerInfo("zone oa flow for #{thermal_zone.name} zone #{zone_oa_flow}")
        # the PVAV's outdoor air made up this zone's exhaust; its replacing unit has to (see the zone sizing below)
        zone_data["#{thermal_zone.name} exhaust_flow"] = thermal_zone_exhaust_makeup_flow(thermal_zone)
        if thermal_zone.airLoopHVACTerminal.get.to_AirTerminalSingleDuctConstantVolumeReheat.is_initialized
          old_terminal = thermal_zone.airLoopHVACTerminal.get.to_AirTerminalSingleDuctConstantVolumeReheat.get
        elsif thermal_zone.airLoopHVACTerminal.get.to_AirTerminalSingleDuctConstantVolumeNoReheat.is_initialized
          old_terminal = thermal_zone.airLoopHVACTerminal.get.to_AirTerminalSingleDuctConstantVolumeNoReheat.get
        elsif thermal_zone.airLoopHVACTerminal.get.to_AirTerminalSingleDuctVAVHeatAndCoolNoReheat.is_initialized
          old_terminal = thermal_zone.airLoopHVACTerminal.get.to_AirTerminalSingleDuctVAVHeatAndCoolNoReheat.get
        elsif thermal_zone.airLoopHVACTerminal.get.to_AirTerminalSingleDuctVAVHeatAndCoolReheat.is_initialized
          old_terminal = thermal_zone.airLoopHVACTerminal.get.to_AirTerminalSingleDuctVAVHeatAndCoolReheat.get
        elsif thermal_zone.airLoopHVACTerminal.get.to_AirTerminalSingleDuctVAVNoReheat.is_initialized
          old_terminal = thermal_zone.airLoopHVACTerminal.get.to_AirTerminalSingleDuctVAVNoReheat.get
        elsif thermal_zone.airLoopHVACTerminal.get.to_AirTerminalSingleDuctVAVReheat.is_initialized
          old_terminal = thermal_zone.airLoopHVACTerminal.get.to_AirTerminalSingleDuctVAVReheat.get
        elsif thermal_zone.airLoopHVACTerminal.get.to_AirTerminalSingleDuctParallelPIUReheat.is_initialized
          old_terminal = thermal_zone.airLoopHVACTerminal.get.to_AirTerminalSingleDuctParallelPIUReheat.get
          pfp_box = true
        else
          runner.registerError("Terminal box type for air loop #{air_loop_hvac.name} not supported.")
          return false
        end
        # get design oa flow rate for previous terminal box to set min oa ratio
        old_terminal_sa_flow_m3_per_s = nil
        if !pfp_box
          if old_terminal.maximumAirFlowRate.is_initialized
            old_terminal_sa_flow_m3_per_s = old_terminal.maximumAirFlowRate.get
          elsif old_terminal.isMaximumAirFlowRateAutosized
            # TODO: without sizes in the model this stops with an error of Ruby, and the message below cannot come
            old_terminal_sa_flow_m3_per_s = old_terminal.autosizedMaximumAirFlowRate.get
          else
            runner.registerError("No sizing data available for air loop #{air_loop_hvac.name} zone terminal box.")
          end
        elsif pfp_box
          if old_terminal.maximumPrimaryAirFlowRate.is_initialized
            old_terminal_sa_flow_m3_per_s = old_terminal.maximumPrimaryAirFlowRate.get
          elsif old_terminal.isMaximumPrimaryAirFlowRateAutosized
            old_terminal_sa_flow_m3_per_s = old_terminal.autosizedMaximumPrimaryAirFlowRate.get
          else
            runner.registerError("No sizing data available for air loop #{air_loop_hvac.name} zone terminal box.")
          end
        end

        zone_data["#{thermal_zone.name} min_oa_flow_ratio"] = zone_oa_flow / old_terminal_sa_flow_m3_per_s
        zone_data["#{thermal_zone.name} old_term_sa_flow_m3_per_s"] = old_terminal_sa_flow_m3_per_s
      end
    end

    # Loop through each packaged single zone system and replace it with a water-to-air ground source heat pump system
    psz_air_loops.each do |air_loop_hvac|
      # TODO: stays false for a fan powered box too, which then stops the measure with an error of Ruby (it has no maximumAirFlowRate)
      pfp_box = false
      thermal_zone = air_loop_hvac.thermalZones[0]
      # get OA system data for use later
      oa_system = air_loop_hvac.airLoopHVACOutdoorAirSystem.get
      oa_system.getControllerOutdoorAir

      # get old terminal box
      if thermal_zone.airLoopHVACTerminal.get.to_AirTerminalSingleDuctConstantVolumeReheat.is_initialized
        old_terminal = thermal_zone.airLoopHVACTerminal.get.to_AirTerminalSingleDuctConstantVolumeReheat.get
      elsif thermal_zone.airLoopHVACTerminal.get.to_AirTerminalSingleDuctConstantVolumeNoReheat.is_initialized
        old_terminal = thermal_zone.airLoopHVACTerminal.get.to_AirTerminalSingleDuctConstantVolumeNoReheat.get
      elsif thermal_zone.airLoopHVACTerminal.get.to_AirTerminalSingleDuctVAVHeatAndCoolNoReheat.is_initialized
        old_terminal = thermal_zone.airLoopHVACTerminal.get.to_AirTerminalSingleDuctVAVHeatAndCoolNoReheat.get
      elsif thermal_zone.airLoopHVACTerminal.get.to_AirTerminalSingleDuctVAVHeatAndCoolReheat.is_initialized
        old_terminal = thermal_zone.airLoopHVACTerminal.get.to_AirTerminalSingleDuctVAVHeatAndCoolReheat.get
      elsif thermal_zone.airLoopHVACTerminal.get.to_AirTerminalSingleDuctVAVNoReheat.is_initialized
        old_terminal = thermal_zone.airLoopHVACTerminal.get.to_AirTerminalSingleDuctVAVNoReheat.get
      elsif thermal_zone.airLoopHVACTerminal.get.to_AirTerminalSingleDuctVAVReheat.is_initialized
        old_terminal = thermal_zone.airLoopHVACTerminal.get.to_AirTerminalSingleDuctVAVReheat.get
      elsif thermal_zone.airLoopHVACTerminal.get.to_AirTerminalSingleDuctParallelPIUReheat.is_initialized
        old_terminal = thermal_zone.airLoopHVACTerminal.get.to_AirTerminalSingleDuctParallelPIUReheat.get
      else
        runner.registerError("Terminal box type for air loop #{air_loop_hvac.name} not supported.")
        return false
      end

      # get design outdoor air flow rate
      # loop through thermal zones
      oa_flow_m3_per_s = thermal_zone_outdoor_airflow_rate(thermal_zone)

      # get design supply air flow rate
      old_terminal_sa_flow_m3_per_s = nil
      if !pfp_box
        if old_terminal.maximumAirFlowRate.is_initialized
          old_terminal_sa_flow_m3_per_s = old_terminal.maximumAirFlowRate.get
        elsif old_terminal.isMaximumAirFlowRateAutosized
          old_terminal_sa_flow_m3_per_s = old_terminal.autosizedMaximumAirFlowRate.get
        else
          runner.registerError("No sizing data available for air loop #{air_loop_hvac.name} zone terminal box.")
        end
      elsif pfp_box
        if old_terminal.maximumPrimaryAirFlowRate.is_initialized
          old_terminal_sa_flow_m3_per_s = old_terminal.maximumPrimaryAirFlowRate.get
        elsif old_terminal.isMaximumPrimaryAirFlowRateAutosized
          old_terminal_sa_flow_m3_per_s = old_terminal.autosizedMaximumPrimaryAirFlowRate.get
        else
          runner.registerError("No sizing data available for air loop #{air_loop_hvac.name} zone terminal box.")
        end
      end

      # define minimum flow rate needed to maintain ventilation
      zone_data["#{thermal_zone.name} zone_oa_flow"] = oa_flow_m3_per_s
      min_oa_flow_ratio = (oa_flow_m3_per_s / old_terminal_sa_flow_m3_per_s)
      zone_data["#{thermal_zone.name} min_oa_flow_ratio"] = min_oa_flow_ratio
      runner.registerInfo("zone #{thermal_zone.name}" + "old term sa flow #{old_terminal_sa_flow_m3_per_s}")
      runner.registerInfo("zone #{thermal_zone.name}" + "oa flow  #{oa_flow_m3_per_s}")
      runner.registerInfo("zone #{thermal_zone.name}" + "min airflow ratio #{min_oa_flow_ratio}")
      zone_data["#{thermal_zone.name} old_term_sa_flow_m3_per_s"] = old_terminal_sa_flow_m3_per_s

      # get the air loop HVAC availability schedule and save it
      hvac_operation_sched = air_loop_hvac.availabilitySchedule
      if hvac_operation_sched.to_ScheduleConstant.is_initialized
        hvac_operation_sched = hvac_operation_sched.to_ScheduleConstant.get
      elsif hvac_operation_sched.to_ScheduleRuleset.is_initialized
        hvac_operation_sched = hvac_operation_sched.to_ScheduleRuleset.get
      else
        runner.registerError("Air loop availability schedule for #{air_loop_hvac.name} not supported.")
        return false
      end
      zone_data["#{thermal_zone.name} schedule"] = hvac_operation_sched

      # for unitary systems
      if air_loop_hvac_unitary_system?(air_loop_hvac)

        # loop through each relevant component.
        # store information needed as variable
        # remove the existing equipment
        air_loop_hvac.supplyComponents.each do |component|
          # convert component to string name
          obj_type = component.iddObjectType.valueName.to_s
          # skip unless component is of relevant type
          next unless ['Fan', 'Unitary', 'Coil'].any? { |word| obj_type.include?(word) }

          # make list of equipment to delete
          equip_to_delete << component

          # get information specifically from unitary system object
          next unless ['Unitary'].any? do |word|
                        obj_type.include?(word)
                      end
          # TODO: There are more unitary systems types we are not including here

          # get unitary system
          unitary_sys = component.to_AirLoopHVACUnitarySystem.get
          # get availability schedule
          # TODO: not used, and a unit without one stops the measure with an error of Ruby
          unitary_availability_sched = unitary_sys.availabilitySchedule.get
          # get control zone
          control_zone = unitary_sys.controllingZoneorThermostatLocation.get
          # get dehumidification control type
          dehumid_type = unitary_sys.dehumidificationControlType
          # get supply fan operation schedule
          supply_fan_op_sched = unitary_sys.supplyAirFanOperatingModeSchedule.get
          # get supply fan availability schedule
          supply_fan = unitary_sys.supplyFan.get
          # convert supply fan to appropriate object to access methods
          if supply_fan.to_FanConstantVolume.is_initialized
            supply_fan = supply_fan.to_FanConstantVolume.get
          elsif supply_fan.to_FanOnOff.is_initialized
            supply_fan = supply_fan.to_FanOnOff.get
          elsif supply_fan.to_FanVariableVolume.is_initialized
            supply_fan = supply_fan.to_FanVariableVolume.get
          else
            runner.registerError("Supply fan type for #{air_loop_hvac.name} not supported.")
            return false
          end
          # Get attributes from exisitng supply fan
          pressure_rise = supply_fan.pressureRise
          zone_data[thermal_zone.name.to_s] = {}
          zone_data[thermal_zone.name.to_s]['pressure_rise'] = pressure_rise
          std.fan_motor_horsepower(supply_fan) # based on existing fan
          motor_bhp = std.fan_brake_horsepower(supply_fan)
          fan_motor_eff = std.fan_standard_minimum_motor_efficiency_and_size(supply_fan, motor_bhp)[0]
          zone_data[thermal_zone.name.to_s]['fan_motor_eff'] = fan_motor_eff
          fan_eff = std.fan_baseline_impeller_efficiency(supply_fan)
          zone_data[thermal_zone.name.to_s]['fan_eff'] = fan_eff
          # the replacing unit keeps this unit's operation: its fan availability and fan operating mode schedules
          # (continuous while the loop's schedule is on and cycling on load otherwise for the sampled night fan-cycling
          # modes, constant for the fan-on mode)
          zone_data[thermal_zone.name.to_s]['baseline_fan_op_sched'] = supply_fan_op_sched
          zone_data[thermal_zone.name.to_s]['baseline_fan_avail_sched'] = supply_fan.availabilitySchedule

          # get the availability schedule
          supply_fan_avail_sched = supply_fan.availabilitySchedule
          if supply_fan_avail_sched.to_ScheduleConstant.is_initialized
            supply_fan_avail_sched = supply_fan_avail_sched.to_ScheduleConstant.get
          elsif supply_fan_avail_sched.to_ScheduleRuleset.is_initialized
            # TODO: a schedule with rules is no constant schedule, so this stops with an error of Ruby
            supply_fan_avail_sched = supply_fan_avail_sched.to_ScheduleConstant.get
          else
            runner.registerError("Supply fan availability schedule type for #{supply_fan.name} not supported.")
            return false
          end
          # TODO: figure out if fan and coils should be hardsized or autosized; if autosized, can probably delete this section of code
          # get supply fan motor efficiency
          fan_tot_eff = supply_fan.fanTotalEfficiency
          # get supply motor efficiency
          fan_mot_eff = supply_fan.motorEfficiency
          # get supply fan static pressure
          fan_static_pressure = supply_fan.pressureRise
        end

      # get non-unitary system objects.
      else
        # loop through components
        air_loop_hvac.supplyComponents.each do |component|
          # convert component to string name
          obj_type = component.iddObjectType.valueName.to_s
          # skip unless component is of relevant type
          next unless ['Fan', 'Unitary', 'Coil'].any? { |word| obj_type.include?(word) }

          # make list of equipment to delete
          equip_to_delete << component

          # check for fan
          next unless ['Fan'].any? { |word| obj_type.include?(word) }

          supply_fan = component
          if supply_fan.to_FanConstantVolume.is_initialized
            supply_fan = supply_fan.to_FanConstantVolume.get
          elsif supply_fan.to_FanOnOff.is_initialized
            supply_fan = supply_fan.to_FanOnOff.get
          elsif supply_fan.to_FanVariableVolume.is_initialized
            supply_fan = supply_fan.to_FanVariableVolume.get
          else
            runner.registerError("Supply fan type for #{air_loop_hvac.name} not supported.")
            return false
          end
          # get the availability schedule
          supply_fan_avail_sched = supply_fan.availabilitySchedule
          if supply_fan_avail_sched.to_ScheduleConstant.is_initialized
            supply_fan_avail_sched = supply_fan_avail_sched.to_ScheduleConstant.get
          elsif supply_fan_avail_sched.to_ScheduleRuleset.is_initialized
            supply_fan_avail_sched = supply_fan_avail_sched.to_ScheduleConstant.get
          else
            runner.registerError("Supply fan availability schedule type for #{supply_fan.name} not supported.")
            return false
          end
          # get supply fan motor efficiency
          fan_tot_eff = supply_fan.fanTotalEfficiency
          # get supply motor efficiency
          fan_mot_eff = supply_fan.motorEfficiency
          # get supply fan static pressure
          fan_static_pressure = supply_fan.pressureRise
          # set unitary supply fan operating schedule equal to system schedule for non-unitary systems
          supply_fan_op_sched = hvac_operation_sched
          # set dehumidification type
          dehumid_type = 'None'
          # set control zone to the thermal zone. This will be used in new unitary system object
          control_zone = air_loop_hvac.thermalZones[0]
          # set unitary availability schedule to be always on. This will be used in new unitary system object.
          # unitary_availability_sched = model.alwaysOnDiscreteSchedule ##AA no longer needed since setting schedule based on previous air loop's schedule
        end
      end

      # # Get the min OA flow rate from the OA; this is used below
      # oa_system = air_loop_hvac.airLoopHVACOutdoorAirSystem.get
      # controller_oa = oa_system.getControllerOutdoorAir
      # oa_flow_m3_per_s = nil
      # if controller_oa.minimumOutdoorAirFlowRate.is_initialized
      # 	oa_flow_m3_per_s = controller_oa.minimumOutdoorAirFlowRate.get
      # elsif controller_oa.autosizedMinimumOutdoorAirFlowRate.is_initialized
      # 	oa_flow_m3_per_s = controller_oa.autosizedMinimumOutdoorAirFlowRate.get
      # else
      # 	runner.registerError("No outdoor air sizing information was found for #{controller_oa.name}, which is required for setting ERV wheel power consumption.")
      # 	return false
      # end
    end

    # Zones not inventoried above sit on systems this measure does not replace (DOAS, residential, PTAC/PTHP,
    # WSHP); typical models mix them with PSZ/PVAV loops. The whole system is replaced, so register NA. Nothing is changed
    # before this check.
    # TODO: a PSZ system without a unitary system (fan and coils on the air loop) is read above, but not noted for its zone
    # TODO: a building with a variable volume system and residential units keeps both here. Where the console measure runs next, it
    # replaces the residential units and removes the hot water loop that the variable volume system still uses, and EnergyPlus
    # stops on the unconnected coils. ComStock is not expected to make such buildings.
    uninventoried_zones = model.getThermalZones.reject do |zone|
      zones_to_skip.include?(zone.name.get) || unconditioned_zones.include?(zone.name.get) ||
        (zone_data.key?("#{zone.name} schedule") && zone_data.key?(zone.name.to_s))
    end
    unless uninventoried_zones.empty?
      runner.registerAsNotApplicable("Zones #{uninventoried_zones.map { |z| z.name.get }.join(', ')} are served by HVAC this measure does not replace (DOAS, residential, evaporative, PTAC/PTHP or other zone equipment); measure is not applicable.")
      return true
    end

    # initialize variables for reporting
    condition_final_walls = ''
    condition_final_roof = ''
    condition_final_windows = ''
    condition_final_lighting = ''

    # after finished checking for non applicable models, and before the model is changed otherwise, run envelope measures as package if user arguments are true
    # run wall insulation measure if user argument is true
    if walls == true
      runner.registerInfo('Running Wall Insulation measure....')
      results_walls, runner = call_walls(model, runner)
      results_walls.stepInitialCondition.get if results_walls.stepInitialCondition.is_initialized
      condition_final_walls = results_walls.stepFinalCondition.get if results_walls.stepFinalCondition.is_initialized
    end

    # run roof insulation measure if user argument is true
    if roof == true
      runner.registerInfo('Running Roof Insulation measure....')
      results_roof, runner = call_roof(model, runner)
      results_roof.stepInitialCondition.get if results_roof.stepInitialCondition.is_initialized
      condition_final_roof = results_roof.stepFinalCondition.get if results_roof.stepFinalCondition.is_initialized
    end

    # run new windows measure if user argument is true
    if windows == true
      runner.registerInfo('Running New Windows measure....')
      results_windows, runner = call_windows(model, runner)
      results_windows.stepInitialCondition.get if results_windows.stepInitialCondition.is_initialized
      if results_windows.stepFinalCondition.is_initialized
        condition_final_windows = results_windows.stepFinalCondition.get
      end
    end

    # run lighting measure if user argument is true
    if lighting == true
      runner.registerInfo('Running LED Lighting measure....')
      results_lighting, runner = call_lighting(model, runner)
      results_lighting.stepInitialCondition.get if results_lighting.stepInitialCondition.is_initialized
      if results_lighting.stepFinalCondition.is_initialized
        condition_final_lighting = results_lighting.stepFinalCondition.get
      end
    end

    # Remove what the units replace. This is not an operation of the spec: a removal in a spec comes after the new loops are
    # built, which would then find the names of the old ones taken.
    # remove existing plant loops from model
    plant_loops = model.getPlantLoops
    if plant_loops.size >> 0
      plant_loops.each do |plant_loop|
        # do not delete service water heating loops
        next if ['Service'].any? { |word| plant_loop.name.get.include?(word) }

        runner.registerInfo("Removed existing plant loop #{plant_loop.name}.")
        plant_loop.remove
      end
    end

    # what is on a plant loop can be gone with it
    equip_to_delete.each { |equip| equip.remove if equip.initialized }

    # remove old PVAV air loops; this must be done after removing zone equipment or it will cause segmentation fault
    pvav_air_loops.each(&:remove)

    # also remove any EMS objects tied to PVAV air loops that are being removed
    # Get all EMS objects in the model
    ems_objects = model.getEnergyManagementSystemSensors.to_a + model.getEnergyManagementSystemActuators.to_a + model.getEnergyManagementSystemPrograms.to_a + model.getEnergyManagementSystemProgramCallingManagers.to_a + model.getEnergyManagementSystemInternalVariables.to_a

    # Filter EMS objects that contain "pvav"
    ems_objects_to_remove = ems_objects.select { |ems_object| ems_object.name.to_s.include?('PVAV') }

    # Remove each matching EMS object from the model
    ems_objects_to_remove.each do |object_to_remove|
      # Remove the EMS object from the model
      runner.registerInfo('Removing unused PVAV EMS objects from the model.')
      object_to_remove.remove
    end

    # Work out the names first: the HVAC creator refuses one that is taken, where OpenStudio puts a number after it
    given_names = []
    plant_names = ground_source_names(model, given_names)
    performance = catalog_performance('Trane_10_ton_GWSC120E') { |name| free_name(model, name, given_names) }
    spec = { **ground_source_plant_spec(plant_names), curves: performance[:curves], air_system_info: [], retrofit_info: [], zone_info: [] }
    runner.registerInfo('Condenser Loop added.')
    runner.registerInfo('Ground Loop added.')

    # loop through thermal zones and add
    pvav_replacements = {}
    model.getThermalZones.each do |thermal_zone|
      # skip if zone has baseboards and should not get a GHP
      next if zones_to_skip.include? thermal_zone.name.get
      next if unconditioned_zones.include? thermal_zone.name.get

      operation_schedule = zone_data["#{thermal_zone.name} schedule"].nameString
      # to account for turndown limitations and ventilation requirements
      min_fan_flow_ratio = if zone_data["#{thermal_zone.name} min_oa_flow_ratio"].nil?
                             min_flow
                           else
                             [zone_data["#{thermal_zone.name} min_oa_flow_ratio"], min_flow].max
                           end
      if thermal_zone.airLoopHVAC.is_initialized
        air_loop_name = thermal_zone.airLoopHVAC.get.nameString
        air_loop = { name: air_loop_name, existing: true, availability: { schedule_name: operation_schedule } }
        runner.registerInfo('setting schedule')
        # A data closet converted with the building (data_centers_on_plant above) keeps its own single-zone loop. With no
        # design load its loop sized below EnergyPlus's 1 L/s minimum, the heat pump capacities failed to size and the
        # condenser loop overheated. Give it the 1.2 L/s cooling design airflow floor of the zones on new loops,
        # and autosize the loop's design flow, which the hard-sized baseline holds at the old sub-1 L/s value.
        if data_centers_on_plant.include?(thermal_zone.name.get)
          spec[:zone_info] << { zone_name: thermal_zone.name.get, zone_sizing: { **COOLING_AIRFLOW_FLOOR } }
          air_loop[:design_info] = { des_supply_airflow_m3s: nil }
          runner.registerInfo("#{thermal_zone.name}: data closet unit's cooling design airflow floored at 1.2 L/s.")
        end
        names = packaged_unit_names(model, air_loop_name, given_names)
        components = packaged_unit_components(thermal_zone.name.get, names, condenser_loop_name: plant_names[:condenser_loop], fan: zone_data[thermal_zone.name.to_s],
                                                                            operation_schedule: operation_schedule, performance: performance)
        spec[:retrofit_info] << { operation: 'add_to', select: { what: 'air_loop', name: air_loop_name }, supply_components: components }
      else
        # new air loop for unitary system
        air_loop_name = free_name(model, "#{thermal_zone.name} Air Loop", given_names)
        exhaust_flow = zone_data["#{thermal_zone.name} exhaust_flow"].to_f
        if exhaust_flow > [0.0012, zone_data["#{thermal_zone.name} zone_oa_flow"].to_f].max * thermal_zone.multiplier
          runner.registerInfo("#{thermal_zone.name}: unit sized to make up #{exhaust_flow.round(4)} m3/s of zone exhaust.")
        else
          exhaust_flow = nil
        end
        terminal_name = free_name(model, "#{air_loop_name} Diffuser", given_names)
        air_loop, zone = packaged_air_loop_specs(thermal_zone, air_loop_name, terminal_name: terminal_name, oa_settings: zone_data["#{thermal_zone.name} pvav_oa_settings"],
                                                                              operation_schedule: operation_schedule, min_flow_ratio: min_fan_flow_ratio, exhaust_flow: exhaust_flow,
                                                                              zone_oa_flow: zone_data["#{thermal_zone.name} zone_oa_flow"].to_f)
        spec[:zone_info] << zone
        pvav_replacements[air_loop_name] = thermal_zone
        names = packaged_unit_names(model, air_loop_name, given_names)
        air_loop[:supply_components] = packaged_unit_components(thermal_zone.name.get, names, condenser_loop_name: plant_names[:condenser_loop], fan: zone_data[thermal_zone.name.to_s],
                                                                                              operation_schedule: operation_schedule, performance: performance)
      end
      spec[:air_system_info] << air_loop
      spec[:schedules] << { name: names[:preheat_schedule], value: preheat_coil_min_temp, constant_object: true }
      zone_data["#{thermal_zone.name} min_fan_flow_ratio"] = min_fan_flow_ratio
    end

    # for zones that got skipped, check if there are already baseboards. if not, add them.
    model.getThermalZones.each do |thermal_zone|
      if unconditioned_zones.include? thermal_zone.name.get
        runner.registerInfo("Thermal zone #{thermal_zone} was unconditioned in the baseline, and will not receive a packaged GHP.")
      elsif zones_to_skip.include? thermal_zone.name.get
        # TODO: a zone with an exhaust fan is not empty, so it does not get a baseboard for the unit it lost
        if thermal_zone.equipment.empty?
          spec[:zone_info] << { zone_name: thermal_zone.name.get,
                                zone_equipment: [{ obj_type: 'ZoneHVACBaseboardConvectiveElectric',
                                                   name: free_name(model, "#{thermal_zone.name} Electric Baseboard", given_names) }] }
        end
      end
    end

    spec.delete(:retrofit_info) if spec[:retrofit_info].empty?
    return false unless apply_spec(model, runner, spec, 'add the packaged ground source heat pumps')

    pvav_replacements.each do |air_loop_name, thermal_zone|
      air_loop_hvac = model.getAirLoopHVACByName(air_loop_name).get
      pvav_oa_settings = zone_data["#{thermal_zone.name} pvav_oa_settings"]
      unless pvav_oa_settings.nil? || pvav_oa_settings['min_limit_type'].nil?
        minimum_schedule = air_loop_hvac.airLoopHVACOutdoorAirSystem.get.getControllerOutdoorAir.minimumOutdoorAirSchedule.get
        runner.registerInfo("#{air_loop_hvac.name}: minimum outdoor air #{pvav_oa_settings['min_oa_flow'].nil? ? 'autosized' : pvav_oa_settings['min_oa_flow'].round(5)} m3/s, " \
                            "#{pvav_oa_settings['min_limit_type']}, schedule #{minimum_schedule.name}, mechanical ventilation DCV #{pvav_oa_settings['mv_dcv']}, #{pvav_oa_settings['mv_method']}.")
      end
      # A loop that replaces a PVAV gets the PVAV's night cycle (and optimum start) managers. Without them OpenStudio
      # translates the availability schedule into AvailabilityManager:Scheduled, which forces the unit off outside the
      # schedule, so zones occupied outside it (evenings, weekends) could not be conditioned. (A spec has the control type
      # and the run time of a night cycle only.)
      pvav_avail_settings = zone_data["#{thermal_zone.name} pvav_avail_settings"]
      add_pvav_availability_managers(model, air_loop_hvac, thermal_zone, pvav_avail_settings) unless pvav_avail_settings.nil?
    end
    condenser_loop = model.getPlantLoopByName(plant_names[:condenser_loop]).get
    ground_pump = model.getPumpVariableSpeedByName(plant_names[:ground_pump]).get

    # set initial and final conditions for reporting

    # add dcv to air loop if dcv arg is true
    if dcv == true
      runner.registerInfo('Running DCV measure....')
      results_dcv, runner = call_dcv(model, runner)
      results_dcv.stepInitialCondition.get if results_dcv.stepInitialCondition.is_initialized
      results_dcv.stepFinalCondition.get if results_dcv.stepFinalCondition.is_initialized
    end

    # add economizer if economizer arg is true
    if econ == true
      runner.registerInfo('Running Economizer measure....')
      results_econ, runner = call_econ(model, runner)
      results_econ.stepInitialCondition.get if results_econ.stepInitialCondition.is_initialized
      results_econ.stepFinalCondition.get if results_econ.stepFinalCondition.is_initialized
    end

    # do sizing run to get coil capacities to scale coil performance data
    if std.model_run_sizing_run(model, "#{Dir.pwd}/coil_curving_scaling_SR") == false
      runner.registerError('Sizing run to scale coil performance data failed, cannot hard-size model.')
      # puts("Sizing run to scale coil performance data failed, cannot hard-size model.")
      # puts("directory: #{Dir.pwd}/CoilCurveScalingSR")
      return false
    end

    # apply sizing values
    model.applySizingValues

    # hold the ground pump at no less than 30% of its design flow, now hard-sized: OpenStudio cannot autosize a
    # variable speed pump's minimum flow, and the zero it writes would let the ground flow stop
    if ground_pump.ratedFlowRate.is_initialized
      ground_pump.setMinimumFlowRate(0.3 * ground_pump.ratedFlowRate.get)
    else
      runner.registerWarning("#{ground_pump.name} design flow was not sized; its minimum flow stays at zero.")
    end

    # finish the heat pump systems after sizing
    model.getAirLoopHVACUnitarySystems.each do |unitary_sys|
      # units kept on data center zones are not heat pumps
      next if unitary_sys.airLoopHVAC.is_initialized && unitary_sys.airLoopHVAC.get.thermalZones.any? { |z| data_center_zone_names.include?(z.name.get) }

      # set the maximum supply air temperature back to 50 C, because applying the sizing values may have changed it.
      # EnergyPlus caps both the heat pump and the supplemental coil outlets at this value (UnitarySystem.cc); at its
      # cooling-sized airflow the heat pump alone warms the air only about 15 C, so supply air above about 40 C comes
      # from the supplemental coil.
      unitary_sys.setMaximumSupplyAirTemperature(50.0)

      # EnergyPlus sizes an air loop unitary system's supplemental coil to the heat pump's heating capacity, not the
      # zone's heating load (UnitarySystem.cc, SuppHeatCap = m_DesignHeatingCapacity outside zone equipment). Raise it
      # to the zone heating design load where that is larger, so it covers what the cooling-sized heat pump cannot.
      raise_supplemental_coil_to_zone_heating_load(model, unitary_sys, runner)

      # the catalog performance tables were assigned at coil creation, before the sizing run
      unless unitary_sys.heatingCoil.is_initialized && unitary_sys.heatingCoil.get.to_CoilHeatingWaterToAirHeatPumpEquationFit.is_initialized &&
             unitary_sys.coolingCoil.is_initialized && unitary_sys.coolingCoil.get.to_CoilCoolingWaterToAirHeatPumpEquationFit.is_initialized
        runner.registerError("Expecting water-to-air heat pump heating and cooling coils for unitary system (#{unitary_sys.name})")
        return false
      end

      # fan
      if unitary_sys.supplyFan.is_initialized
        if unitary_sys.supplyFan.get.to_FanVariableVolume.is_initialized
          fan = unitary_sys.supplyFan.get.to_FanVariableVolume.get
          air_loop = unitary_sys.airLoopHVAC.get
          thermal_zone = air_loop.thermalZones[0] # single zone system
          if zone_data[thermal_zone.name.to_s]['pressure_rise'].nil? # set fan parameters if haven't been already set due to not having a comparable fan in the baseline
            std.fan_motor_horsepower(fan)
            motor_bhp = std.fan_brake_horsepower(fan)
            fan_motor_eff = std.fan_standard_minimum_motor_efficiency_and_size(fan, motor_bhp)[0]
            fan_eff = std.fan_baseline_impeller_efficiency(fan)
            fan.setMotorEfficiency(fan_motor_eff)
            fan.setFanTotalEfficiency(fan_motor_eff * fan_eff)
            fan.setPressureRise(622.1) # pressure rise in pascals for Packaged_RTU_SZ_AC_CAV_Fan object
            # adjust pressure rise if needed
            allowable_fan_bhp = std.air_loop_hvac_allowable_system_brake_horsepower(air_loop) # need to make sure type is named appropriately
            allowable_power_w = allowable_fan_bhp * 746 / fan.motorEfficiency
            std.fan_adjust_pressure_rise_to_meet_fan_power(fan, allowable_power_w)
            new_pressure_rise = fan.pressureRise
            unless zone_data[thermal_zone.name.to_s]['prev_pressure_rise'].nil? # cap at previous fan pressure rise in PVAV systems
              fan.setPressureRise([new_pressure_rise, zone_data[thermal_zone.name.to_s]['prev_pressure_rise']].min)
            end
          end
          # air flow
          if fan.maximumFlowRate.is_initialized
            fan.maximumFlowRate.get
          else
            runner.registerError("Unable to retrieve maximum air flow for fan (#{fan.name})")
            return false
          end
        else
          runner.registerError("Expecting fan of type FanVariableVolume for (#{unitary_sys.name})")
          return false
        end
      else
        runner.registerError("Could not find fan for unitary system (#{unitary_sys.name})")
        return false
      end
      next unless unitary_sys.airLoopHVAC.is_initialized

      air_loop_hvac = unitary_sys.airLoopHVAC
      thermal_zone = air_loop_hvac.get.thermalZones[0]
      # Set airflow for operation when neither hearing or cooling required based on the maximum of the ratio of the required ventilation airflow, or the fan minimum turndown
      if zone_data["#{thermal_zone.name} zone_oa_flow"].nil?
        runner.registerInfo("zone #{thermal_zone.name} autosizing airflow for vent only")
        unitary_sys.autosizeSupplyAirFlowRateWhenNoCoolingorHeatingisRequired
      else
        if unitary_sys.autosizedSupplyAirFlowRateDuringCoolingOperation.is_initialized
          design_airflow_rate = unitary_sys.autosizedSupplyAirFlowRateDuringCoolingOperation.get
          min_fan_turndown_airflow = min_flow * design_airflow_rate
          min_system_flow = [min_fan_turndown_airflow, zone_data["#{thermal_zone.name} zone_oa_flow"]].max
          unitary_sys.setSupplyAirFlowRateWhenNoCoolingorHeatingisRequired(min_system_flow)
          runner.registerInfo("zone name for oa  #{thermal_zone.name}")
          runner.registerInfo("min zone oa flow  #{zone_data["#{thermal_zone.name} zone_oa_flow"]}")
          runner.registerInfo("min_fan_turndown_airflow #{min_fan_turndown_airflow}")
          runner.registerInfo("min system flow #{min_system_flow}")
        elsif unitary_sys.supplyAirFlowRateDuringCoolingOperation.is_initialized
          design_airflow_rate = unitary_sys.autosizedSupplyAirFlowRateDuringCoolingOperation.get
          min_fan_turndown_airflow = min_flow * design_airflow_rate
          min_system_flow = [min_fan_turndown_airflow, zone_data["#{thermal_zone.name} zone_oa_flow"]].max
          # TODO: governing_min_ratio does not exist
          unitary_sys.setSupplyAirFlowRateWhenNoCoolingorHeatingisRequired(governing_min_ratio * design_airflow_rate)
          runner.registerInfo("min system flow #{min_system_flow}")
        else
          unitary_sys.autosizeSupplyAirFlowRateWhenNoCoolingorHeatingisRequired
          runner.registerInfo("zone #{thermal_zone.name} autosizing airflow for vent only")
        end
      end
      # A unit that makes up its zone's exhaust (PVAV replacements, see the zone sizing) keeps its no-load and heating
      # supply flows and its zone terminal's minimum at or above that exhaust, so its outdoor air can match the exhaust
      # at part load too. The exhaust flow, like the unit's and the terminal's flows, covers all copies of a multiplied
      # zone.
      exhaust_flow = zone_data["#{thermal_zone.name} exhaust_flow"].to_f
      if exhaust_flow > 0.0
        no_load_flow = unitary_sys.supplyAirFlowRateWhenNoCoolingorHeatingisRequired
        if no_load_flow.is_initialized && no_load_flow.get < exhaust_flow
          unitary_sys.setSupplyAirFlowRateWhenNoCoolingorHeatingisRequired(exhaust_flow)
        end
        heating_flow = unitary_sys.supplyAirFlowRateDuringHeatingOperation
        if heating_flow.is_initialized && heating_flow.get < exhaust_flow
          unitary_sys.setSupplyAirFlowRateDuringHeatingOperation(exhaust_flow)
        end
        terminal = thermal_zone.airLoopHVACTerminal
        if terminal.is_initialized && terminal.get.to_AirTerminalSingleDuctVAVHeatAndCoolNoReheat.is_initialized
          terminal = terminal.get.to_AirTerminalSingleDuctVAVHeatAndCoolNoReheat.get
          terminal_max = terminal.maximumAirFlowRate
          if terminal_max.is_initialized && terminal_max.get > 0.0 && terminal.zoneMinimumAirFlowFraction < exhaust_flow / terminal_max.get
            terminal.setZoneMinimumAirFlowFraction([exhaust_flow / terminal_max.get, 1.0].min)
          end
        end
      end
    end
    # add output variable for GHEDesigner
    reporting_frequency = 'Hourly'
    output_variable = OpenStudio::Model::OutputVariable.new('Plant Temperature Source Component Heat Transfer Rate', model)
    output_variable.setReportingFrequency(reporting_frequency)
    runner.registerInfo("Adding output variable for 'Plant Temperature Source Component Heat Transfer Rate' reporting at the hourly timestep.")

    # retrieve or perform annual run to get hourly thermal loads
    ann_loads_run_dir = "#{Dir.pwd}/AnnualGHELoadsRun"
    ann_loads_sql_path = "#{ann_loads_run_dir}/run/eplusout.sql"
    if File.exist?(ann_loads_sql_path)
      runner.registerInfo('Reloading sql file from previous run.')
      sql_path = OpenStudio::Path.new(ann_loads_sql_path)
      sql = OpenStudio::SqlFile.new(sql_path)
      model.setSqlFile(sql)
    else
      runner.registerInfo('Running an annual simulation to determine thermal loads for ground heat exchanger.')
      if std.model_run_simulation_and_log_errors(model, ann_loads_run_dir) == false
        runner.registerError('Sizing run failed. See errors in sizing run directory or this measure')
        return false
      end
    end

    # get timeseries output variable values
    # check for sql file
    if model.sqlFile.empty?
      runner.registerError('Model did not have an sql file; cannot get loads for ground heat exchanger.')
      return false
    end
    sql = model.sqlFile.get

    # get weather file run period (as opposed to design day run period)
    ann_env_pd = nil
    sql.availableEnvPeriods.each do |env_pd|
      env_type = sql.environmentType(env_pd)
      if env_type.is_initialized && (env_type.get == OpenStudio::EnvironmentType.new('WeatherRunPeriod'))
        ann_env_pd = env_pd
      end
    end

    # add timeseries ground loads to array
    ground_loads_ts = sql.timeSeries(ann_env_pd, 'Hourly', 'Plant Temperature Source Component Heat Transfer Rate',
                                     plant_names[:temperature_source].upcase)
    if ground_loads_ts.is_initialized
      ground_loads = []
      vals = ground_loads_ts.get.values
      for i in 0..(vals.size - 1)
        ground_loads << vals[i]
      end
    end

    # TODO: without the series, GHEDesigner gets no loads (ground_loads is nil then); this should be an error
    # Make directory for GHEDesigner simulation
    ghedesigner_run_dir = "#{Dir.pwd}/GHEDesigner"
    FileUtils.mkdir_p(ghedesigner_run_dir)

    # Make json input file for GHEDesigner
    borefield_defaults_json_path = "#{File.dirname(__FILE__)}/resources/borefield_defaults.json"
    borefield_defaults = JSON.parse(File.read(borefield_defaults_json_path))

    # get soil properties from building additional properties and set them in json file
    building = model.getBuilding
    soil_conductivity = building.additionalProperties.getFeatureAsDouble('Soil Conductivity')
    undisturbed_ground_temp = building.additionalProperties.getFeatureAsDouble('Undisturbed Ground Temperature')
    # only overwrite the default from the json file if a value was found in building additional properties
    if !soil_conductivity.empty?
      borefield_defaults['soil']['conductivity'] = soil_conductivity.to_f.round(2)
    end
    if !undisturbed_ground_temp.empty?
      borefield_defaults['soil']['undisturbed_temp'] = undisturbed_ground_temp.to_f.round(2)
    end

    # design the borefield at 0.2 L/s per borehole, or at the heat pumps' flow where that carries more: at 0.2 L/s small
    # fields starved the condenser loop through the heat exchanger, at the full flow large fields went laminar
    ghx_design_flow = condenser_loop.maximumLoopFlowRate
    ghx_design_flow = condenser_loop.autosizedMaximumLoopFlowRate if ghx_design_flow.empty?
    ghx_design_flow = ghx_design_flow.is_initialized ? ghx_design_flow.get : 0.0

    borefield_defaults['loads'] = {}
    borefield_defaults['loads']['ground_loads'] = ground_loads
    ghe_in_path = "#{ghedesigner_run_dir}/ghedesigner_input.json"
    2.times do
      File.write(ghe_in_path, JSON.pretty_generate(borefield_defaults))
      runner.registerInfo('GHEDesigner input JSON file created.')

      # Make system call to run GHEDesigner
      start_time = Time.new
      # TODO: remove conda activate andrew
      # require 'open3'
      # require 'etc'
      # command = "C:/Users/#{Etc.getlogin}/Anaconda3/Scripts/activate.bat && conda activate #{envname} && ghedesigner #{ghe_in_path} #{ghedesigner_run_dir}"
      # command = "conda activate base && ghedesigner '#{ghe_in_path}' '#{ghedesigner_run_dir}'"
      command = "ghedesigner #{ghe_in_path} #{ghedesigner_run_dir}"
      _, _, status = Open3.capture3(command, chdir: ghedesigner_run_dir)
      if status.success?
        runner.registerInfo("Successfully ran ghedesigner: #{command}")
      else
        # runner.registerError("Error running ghedesigner: #{command}")
        # runner.registerError("stdout: #{stdout_str}")
        # runner.registerError("stderr: #{stderr_str}")
        # return false
        # TODO: the model has the heat pumps by now, and a temperature source in place of a borefield, so this should be an error
        runner.registerAsNotApplicable("Error running ghedesigner: #{command}. Measure will be logged as not applicable.")
        return true
      end
      end_time = Time.new
      runner.registerInfo("Running GHEDesigner took #{end_time - start_time} seconds")

      number_of_boreholes = JSON.parse(File.read("#{ghedesigner_run_dir}/SimulationSummary.json"))['ghe_system']['number_of_boreholes']
      break if borefield_defaults['design']['flow_type'] == 'SYSTEM' ||
               number_of_boreholes * borefield_defaults['design']['flow_rate'] / 1000.0 >= ghx_design_flow

      borefield_defaults['design']['flow_rate'] = (ghx_design_flow * 1000.0).round(4) # L/s
      borefield_defaults['design']['flow_type'] = 'SYSTEM'
    end

    # Get some information from borefield inputs
    pipe_thermal_conductivity_w_per_m_k = borefield_defaults['pipe']['conductivity']

    # Read GHEDesigner simulation summary file
    # Check unit strings for all numeric values in case GHEDesigner changes units
    sim_summary = JSON.parse(File.read("#{ghedesigner_run_dir}/SimulationSummary.json"))
    ghe_sys = sim_summary['ghe_system']

    number_of_boreholes = ghe_sys['number_of_boreholes']
    runner.registerInfo("Number of boreholes = #{number_of_boreholes}")

    # Replace temperature source with a ground heat exchanger with properties based on GHEDesigner simulation
    gfunc_data = CSV.read("#{ghedesigner_run_dir}/Gfunction.csv", headers: true)
    ghx_name = free_name(model, 'Ground Heat Exchanger Vertical 1')
    spec = borefield_spec(plant_names[:temperature_source], ghx_name, ghe_sys, gfunc_data, pipe_thermal_conductivity_w_per_m_k)
    return false unless apply_spec(model, runner, spec, 'put the ground heat exchanger on the ground loop')

    ghx = model.getGroundHeatExchangerVerticalByName(ghx_name).get
    runner.registerInfo("Replaced temporary ground temperature source with vertical ground heat exchanger #{ghx}.")

    # report final condition
    condition_final_ghp = "Replaced #{psz_air_loops.size} packaged single zone RTUs  and #{pvav_air_loops.size} PVAVs with packaged water-to-air ground source heat pumps."
    condition_final = [condition_final_ghp, condition_final_walls, condition_final_roof, condition_final_windows,
                       condition_final_lighting].reject(&:empty?).join(' | ')
    runner.registerFinalCondition(condition_final)
    true
  end
end

# register the measure to be used by the application
AddPackagedGSHP.new.registerWithApplication
