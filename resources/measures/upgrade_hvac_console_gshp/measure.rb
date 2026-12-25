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
class AddConsoleGSHP < OpenStudio::Measure::ModelMeasure
  # resource file modules
  include MakePerformanceCurves

  # Stands in for the ground heat exchanger until that is sized
  GROUND_TEMPERATURE_SOURCE = 'Ground Loop Temperature Source (Ground Heat Exchanger Placeholder)'.freeze

  # openstudio-standards 'VSD DP Reset' curve (18.5% power at 50% flow; 90.1 6.5.4.5.2 allows at most 30% for water-loop
  # heat pumps); the default linear curve gave 50%
  PUMP_PLR_COEFFICIENTS = [0.0, 0.0205, 0.4101, 0.5753].freeze

  # human readable name
  def name
    # Measure name should be the title case of the class name.
    'add_console_gshp'
  end

  # human readable description
  def description
    'Measure replaces existing packaged terminal air conditioner system types with water-to-air heat pumps served by a ground heat exchanger.'
  end

  # human readable description of modeling approach
  def modeler_description
    'This measure will work on packaged terminal systems as well as other non-ducted systems such as baseboards or unit heaters.'
  end

  # determine if the air loop is residential (checks to see if there is outdoor air system object)
  # measure will be applicable to residential AC/residential furnace systems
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
  # measure will be applicable to buildings with direct evap coolers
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

  # Availability managers of a baseline air loop, recorded as settings so they outlive the loop's removal and can be
  # given to the console unit's loop that replaces it. Night cycle zone lists are kept as zone names.
  def availability_manager_settings(air_loop_hvac, runner)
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
        runner.registerWarning("Availability manager #{avm.name} (#{avm.iddObjectType.valueName}) on #{air_loop_hvac.name} is not carried over to the console GSHP loop.")
      end
    end
    settings
  end

  # Give a console unit's loop the availability managers of the loop it replaces. The night cycle keeps its control
  # type, tolerance, cycling run time and applicability schedule, with zone lists cut to this loop's zone; types that
  # cycle only zone terminal fans cycle the console unit instead, the zone's only fan and heat source.
  def add_availability_managers(model, air_loop_hvac, thermal_zone, settings)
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
      # 5.9 K gives the Trane rated flow (9 gpm at 45.9 kBtu/h cooling, 20% propylene glycol), about 3 gpm/ton
      design_info: { loop_type: 'Condenser', supply_temp_c: 18.3, temp_delta_k: 5.9 }, # 65F
      supply_inlet_components: [{ **pump, name: names[:condenser_pump], pump_ctrl_type: 'Intermittent' }],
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

  # The console unit of a zone on an air loop of its own, as parts of the HVAC creator spec
  #
  # @param names [Hash] the names of what the unit is made of
  # @param occupancy_schedule [String] name of the schedule of the occupied hours
  # @param availability_schedule [String, nil] name of the availability schedule of the air loop; nil for always on
  # @param fan [Hash, nil] pressure rise and motor efficiency from the fan of the unit before; nil for a zone without one
  # @param performance [Hash] what catalog_performance gives
  # @return [Array<Hash>] the air_system_info entry and the zone_info entry
  def console_unit_specs(zone_name, names, condenser_loop_name:, occupancy_schedule:, availability_schedule:, fan:, performance:)
    # Fan:OnOff, as the measure documentation specifies, so the unit can cycle its fan outside occupied hours
    fan_spec = { obj_type: 'FanOnOff', name: names[:fan] }
    # a fan without one before it to go by is autosized for now, and then gets fan and motor efficiencies based on sizing
    unless fan.nil?
      fan_spec.merge!(motor_eff: fan['fan_motor_eff'], # assuming similar size to previous fan, but new and subject to current standards
                      fan_total_eff: 0.55 * fan['fan_motor_eff'], # since console unit fans would be considered small, set efficiency based on small fan
                      pressure_rise_pa: fan['pressure_rise']) # based on previous fan, assuming similar pressure drops to before
    end
    unit = {
      obj_type: 'AirLoopHVACUnitarySystem',
      name: names[:unit],
      # load control, as the baseline residential units and the packaged GSHP units use: EnergyPlus allows a cycling
      # fan (needed outside occupied hours) only with load control
      control_type: 'Load',
      control_zone_name: zone_name,
      # the fan runs continuously during occupied hours to ventilate (measure documentation) and cycles with the load
      # otherwise, as the baseline units' fans did
      fan_operation: { placement: 'DrawThrough', op_mode_sch_name: occupancy_schedule },
      operating_airflows: { autosize: true },
      max_supply_air_temp_c: 40.0,
      # Supplemental heater available below 21 C outdoors (the EnergyPlus default) rather than an air-source style 40 F
      # lockout: a ground-source unit's capacity does not fall with outdoor temperature, so a 40 F lockout would leave
      # heating-dominated zones short in mild weather, and load control already keeps the heater off whenever the heat
      # pump alone can meet the load (the ASHRAE 90.1 heat pump auxiliary heat control requirement)
      supplemental_max_oat_c: 21.0,
      # The coils have the catalog performance tables and rating conditions before the sizing run, so EnergyPlus sizes
      # them with these instead of OpenStudio's default curves
      components: [
        fan_spec,
        { obj_type: 'CoilCoolingWaterToAirHeatPump', name: names[:cooling_coil], plant_loop_name: condenser_loop_name, **performance[:cooling_coil] },
        { obj_type: 'CoilHeatingWaterToAirHeatPump', name: names[:heating_coil], plant_loop_name: condenser_loop_name, **performance[:heating_coil] },
        # supplemental electric heat, as the measure documentation specifies where the heating load exceeds the cooling
        # load the heat pump is sized to (heating-only storage zones, for example); load control runs it only when the
        # heat pump alone cannot meet the zone load
        { obj_type: 'CoilHeatingElectric', name: names[:supplemental_coil], role: 'supplemental', efficiency: 1.0 }
      ]
    }
    air_loop = {
      name: names[:air_loop],
      # size the unit on the zone's design outdoor air (measure documentation: capacities and flows from the zone loads
      # including ventilation), not on OpenStudio's 100% outdoor air default for a new loop
      design_info: { all_oa_in_cooling: false, all_oa_in_heating: false },
      # an electric preheat coil tempers the ventilation air
      supply_components: [
        { obj_type: 'CoilHeatingElectric', name: names[:preheat_coil], efficiency: 0.95 },
        unit,
        { spm_type: 'SingleZoneReheat', name: names[:supply_setpoint_manager], control_zone_name: zone_name, min_setpt_c: 12.78, max_setpt_c: 50.0 },
        { spm_type: 'Scheduled', name: names[:preheat_setpoint_manager], spm_node: names[:preheat_coil], spm_sch_name: names[:preheat_schedule] }
      ],
      # the console unit supplies the zone's ventilation (measure documentation) at its design outdoor air rate during
      # occupied hours, and none while it cycles outside them; no minimum outdoor air fraction is added on top of the
      # design rate
      oa_control: { ventilation: { min_oa_sch_name: occupancy_schedule }, economizer: { reset_min_db: true } }
    }
    air_loop[:availability] = { schedule_name: availability_schedule } unless availability_schedule.nil?
    zone = {
      zone_name: zone_name,
      air_loop_name: names[:air_loop],
      # a zone can have a dedicated outdoor air system too
      keep_air_loops: true,
      air_terminal_info: { air_terminal_type: 'AirTerminalSingleDuctConstantVolumeNoReheat', name: names[:terminal] },
      zone_sizing: {
        clg_dsgn_sup_air_temp_c: OpenStudio.convert(57.0, 'F', 'C').get, htg_dsgn_sup_air_temp_c: OpenStudio.convert(122.0, 'F', 'C').get,
        clg_dsgn_sup_air_humidity_ratio_kgpkg: 0.008, htg_dsgn_sup_air_humidity_ratio_kgpkg: 0.008
      }
    }
    [air_loop, zone]
  end

  # Names for the parts of a console unit. Those without the name of the zone in them are the same for every unit, and
  # get the numbers OpenStudio would give them.
  def console_unit_names(model, zone_name, given)
    {
      air_loop: "#{zone_name} Air Loop", terminal: "#{zone_name} Air Loop Diffuser", unit: "#{zone_name} Unitary HP", fan: "#{zone_name} Fan",
      cooling_coil: "#{zone_name} Heat Pump Cooling Coil", heating_coil: "#{zone_name} Heat Pump Heating Coil",
      supplemental_coil: "#{zone_name} Supplemental Heating Coil", preheat_coil: 'Electric Preheat Coil',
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

    args
  end

  # Define the main method that will be called by the OpenStudio application
  def run(model, runner, user_arguments)
    super(model, runner, user_arguments)

    walls = runner.getBoolArgumentValue('walls', user_arguments)
    roof = runner.getBoolArgumentValue('roof', user_arguments)
    windows = runner.getBoolArgumentValue('windows', user_arguments)
    lighting = runner.getBoolArgumentValue('lighting', user_arguments)

    # build standard to use OS standards methods
    template = 'ComStock 90.1-2019'
    std = Standard.build(template)
    # get climate zone value
    OpenstudioStandards::Weather.model_get_climate_zone(model)
    Standard.build('90.1-2019') # to reflect new motors

    # check if GroundHeatExchanger:Vertical is present (for package runs)
    if !model.getObjectsByType(OpenStudio::Model::GroundHeatExchangerVertical.iddObjectType).empty?
      runner.registerAsNotApplicable('Model already contains a GroundHeatExchanger:Vertical, upgrade is not applicable.')
      return true
    end

    # measure will be applicable to some system types that have air loops; need to narrow down to these system types
    selected_air_loops = []
    equip_to_delete = []
    ptacs = []
    pthps = []
    baseboards = []
    unit_heaters = []
    unconditioned_zones = []
    zones_to_skip = []
    all_air_loops = model.getAirLoopHVACs

    # #apply sizing run to get fan autosizing. confirm if this is necessary for comstock.
    if model.sqlFile.empty?
      # runner.registerInfo('Model had no sizing values--running size run')
      if std.model_run_sizing_run(model, "#{Dir.pwd}/advanced_rtu_control") == false
        runner.registerError('Sizing run for Hardsize model failed, cannot hard-size model.')
        return false
      end
      model.applySizingValues
    end


    # if a thermal zone started out with no equipment (aka it is unconditioned), skip this zone
    model.getThermalZones.each do |thermal_zone|
      if thermal_zone.equipment.empty?
        unconditioned_zones << thermal_zone.name.get
      # if original zone is typically conditioned with baseboards or unit heaters (as opposed to primary system), maintain zone equipment in this space
      elsif ['Bulk', 'Entry', 'WarehouseUnCond'].any? { |word| thermal_zone.name.get.include?(word) }
        zones_to_skip << thermal_zone.name.get
      end
    end

    if (zones_to_skip.size + unconditioned_zones.size) == model.getThermalZones.size
      runner.registerAsNotApplicable('Entire building is made up of non-applicable space types. Measure is not applicable.')
      return true
    end

    zone_fan_data = {}

    if all_air_loops.empty?
      runner.registerInfo('Model does not have any air loops. Get list of PTAC, PTHP, Unit Heater, or Baseboard Electric equipment to delete.')

      # check for zone equipment to delete
      model.getThermalZones.each do |thermal_zone|
        thermal_zone.equipment.each do |equip|
          if equip.to_ZoneHVACPackagedTerminalAirConditioner.is_initialized
            # check for PTAC units and add to array of zone equipment to delete
            ptacs << equip.to_ZoneHVACPackagedTerminalAirConditioner.get
            equip_to_delete << equip.to_ZoneHVACPackagedTerminalAirConditioner.get
            ptac_unit = equip.to_ZoneHVACPackagedTerminalAirConditioner.get
            sup_fan = ptac_unit.supplyAirFan
            next unless sup_fan.to_FanOnOff.is_initialized

            sup_fan = sup_fan.to_FanOnOff.get
            pressure_rise = sup_fan.pressureRise
            zone_fan_data[thermal_zone.name.to_s] = {}
            zone_fan_data[thermal_zone.name.to_s]['pressure_rise'] = pressure_rise
            std.fan_motor_horsepower(sup_fan) # based on existing fan
            motor_bhp = std.fan_brake_horsepower(sup_fan)
            fan_motor_eff = std.fan_standard_minimum_motor_efficiency_and_size(sup_fan, motor_bhp)[0]
            zone_fan_data[thermal_zone.name.to_s]['fan_motor_eff'] = fan_motor_eff
            fan_eff = std.fan_baseline_impeller_efficiency(sup_fan)
            zone_fan_data[thermal_zone.name.to_s]['fan_eff'] = fan_eff
          elsif equip.to_ZoneHVACPackagedTerminalHeatPump.is_initialized
            # check for PTHP units and add to array of zone equipment to delete
            pthps << equip.to_ZoneHVACPackagedTerminalHeatPump.get
            equip_to_delete << equip.to_ZoneHVACPackagedTerminalHeatPump.get
            pthp_unit = equip.to_ZoneHVACPackagedTerminalHeatPump.get
            sup_fan = pthp_unit.supplyAirFan
            next unless sup_fan.to_FanOnOff.is_initialized

            sup_fan = sup_fan.to_FanOnOff.get
            pressure_rise = sup_fan.pressureRise
            zone_fan_data[thermal_zone.name.to_s] = {}
            zone_fan_data[thermal_zone.name.to_s]['pressure_rise'] = pressure_rise
            std.fan_motor_horsepower(sup_fan) # based on existing fan
            motor_bhp = std.fan_brake_horsepower(sup_fan)
            fan_motor_eff = std.fan_standard_minimum_motor_efficiency_and_size(sup_fan, motor_bhp)[0]
            zone_fan_data[thermal_zone.name.to_s]['fan_motor_eff'] = fan_motor_eff
            fan_eff = std.fan_baseline_impeller_efficiency(sup_fan)
            zone_fan_data[thermal_zone.name.to_s]['fan_eff'] = fan_eff
          end
        end
      end

      # check for baseboard electric and add to array of zone equipment to delete
      # if there are PTACs or PTHPs in the building, skips zones with baseboards
      model.getThermalZones.each do |thermal_zone|
        thermal_zone.equipment.each do |equip|
          next unless equip.to_ZoneHVACBaseboardConvectiveElectric.is_initialized

          if !ptacs.empty? || !pthps.empty?
            zones_to_skip << thermal_zone.name.get
          else
            baseboards << equip.to_ZoneHVACBaseboardConvectiveElectric.get
            equip_to_delete << equip.to_ZoneHVACBaseboardConvectiveElectric.get
          end
        end
      end

      # check for gas unit heaters and add to array of zone equipment to delete
      # if there are PTACs or PTHPs in the building, skips zones with unit heaters
      model.getThermalZones.each do |thermal_zone|
        thermal_zone.equipment.each do |equip|
          next unless equip.to_ZoneHVACUnitHeater.is_initialized

          if !ptacs.empty? || !pthps.empty?
            zones_to_skip << thermal_zone.name.get
          else
            unit_heaters << equip.to_ZoneHVACUnitHeater.get
            equip_to_delete << equip.to_ZoneHVACUnitHeater.get
          end
        end
      end
    end

    # loop through all air loops and look for residential systems and direct evap coolers
    # then remove any zone equipment associated with existing system
    all_air_loops.each do |air_loop_hvac|
      # check if residential system
      if air_loop_res?(air_loop_hvac)
        selected_air_loops << air_loop_hvac
        thermal_zone = air_loop_hvac.thermalZones[0]
        thermal_zone.equipment.each do |equip|
          # zone exhaust fans (kitchen hoods, restrooms) are not part of the replaced system; keep them and their
          # schedules so exhaust and makeup air stay as in the baseline
          next if equip.to_FanZoneExhaust.is_initialized

          # TODO: this includes the zone's terminal on a dedicated outdoor air system
          equip_to_delete << equip
        end
        runner.registerInfo('Model has residential HVAC system, measure will be applied.')
      # check if evaporative cooling systems
      elsif air_loop_evaporative_cooler?(air_loop_hvac)
        runner.registerAsNotApplicable('Model has direct evaporative coolers; measure is not applicable.')
        return true
      elsif air_loop_hvac_unitary_system?(air_loop_hvac)
        runner.registerAsNotApplicable('Model has unitary systems; measure is not applicable.')
        return true
      end
    end

    # check for PTAC with gas boiler and remove baseboard water from zones
    if !ptacs.empty?
      model.getThermalZones.each do |thermal_zone|
        thermal_zone.equipment.each do |equip|
          next unless equip.to_ZoneHVACBaseboardConvectiveWater.is_initialized

          baseboards << equip.to_ZoneHVACBaseboardConvectiveWater.get
          equip_to_delete << equip.to_ZoneHVACBaseboardConvectiveWater.get
        end
      end
    end

    # delete equipment from original loop
    equip_to_delete.each(&:remove)



    # get plant loops and remove
    # only relevant for direct evap coolers with baseboard gas boiler
    # TODO: this is ahead of the check below, so a building the measure does not apply to loses its plant loops all the same
    # TODO: other air loops stay, but not their plant loops. In a building with a variable volume system and residential units,
    # the variable volume system loses its hot water loop here, and EnergyPlus stops on the unconnected coils. (The packaged
    # measure, if it runs before this one, leaves such a building alone.) ComStock is not expected to make such buildings.
    plant_loops = model.getPlantLoops
    if !plant_loops.empty?
      plant_loops.each do |plant_loop|
        # do not delete service water heating loops
        next if ['Service'].any? { |word| plant_loop.name.get.include?(word) }

        plant_loop.remove
        runner.registerInfo("Removed existing plant loop #{plant_loop.name}.")
      end
    end

    # register as not applicable if not
    if pthps.empty? && ptacs.empty? && baseboards.empty? && unit_heaters.empty? && selected_air_loops.empty?
      runner.registerAsNotApplicable('HVAC system in model is not compatible with console GSHP upgrade.')
      return true
    end

    # initialize variables for reporting

    # after finished checking for non applicable models, run envelope measures as package if user arguments are true
    # run wall insulation measure if user argument is true
    if walls == true
      runner.registerInfo('Running Wall Insulation measure....')
      results_walls, runner = call_walls(model, runner)
      results_walls.stepInitialCondition.get if results_walls.stepInitialCondition.is_initialized
      results_walls.stepFinalCondition.get if results_walls.stepFinalCondition.is_initialized
    end

    # run roof insulation measure if user argument is true
    if roof == true
      runner.registerInfo('Running Roof Insulation measure....')
      results_roof, runner = call_roof(model, runner)
      results_roof.stepInitialCondition.get if results_roof.stepInitialCondition.is_initialized
      results_roof.stepFinalCondition.get if results_roof.stepFinalCondition.is_initialized
    end

    # run new windows measure if user argument is true
    if windows == true
      runner.registerInfo('Running New Windows measure....')
      results_windows, runner = call_windows(model, runner)
      results_windows.stepInitialCondition.get if results_windows.stepInitialCondition.is_initialized
      results_windows.stepFinalCondition.get if results_windows.stepFinalCondition.is_initialized
    end

    # run lighting measure if user argument is true
    if lighting == true
      runner.registerInfo('Running LED Lighting measure....')
      results_lighting, runner = call_lighting(model, runner)
      results_lighting.stepInitialCondition.get if results_lighting.stepInitialCondition.is_initialized
      results_lighting.stepFinalCondition.get if results_lighting.stepFinalCondition.is_initialized
    end

    preheat_coil_min_temp = 10.0 # 50F

    # Record each residential loop's operation before it is removed, for the console unit that replaces it: its
    # availability schedule (the typical occupancy-based HVAC schedule) and its availability managers (night cycle)
    zone_baseline_operation = {}
    selected_air_loops.each do |air_loop_hvac|
      air_loop_hvac.thermalZones.each do |thermal_zone|
        zone_baseline_operation[thermal_zone.name.get] = {
          'availability_schedule' => air_loop_hvac.availabilitySchedule,
          'availability_managers' => availability_manager_settings(air_loop_hvac, runner)
        }
      end
    end

    # Remove the old air loops. This, and the removals above, are not operations of the spec: a removal in a spec comes
    # after the new loops are built, which would then find the names of the old ones taken.
    selected_air_loops.each(&:remove)

    # Work out the names first: the HVAC creator refuses one that is taken, where OpenStudio puts a number after it
    given_names = []
    plant_names = ground_source_names(model, given_names)
    performance = catalog_performance('Trane_3_ton_GWSC036H') { |name| free_name(model, name, given_names) }
    spec = { **ground_source_plant_spec(plant_names), curves: performance[:curves], air_system_info: [], zone_info: [] }
    runner.registerInfo('Condenser Loop added.')
    runner.registerInfo('Ground Loop added.')

    # Put a water-to-air ground source heat pump in each thermal zone
    air_loop_names = {}
    model.getThermalZones.each do |thermal_zone|
      # skip if it has baseboards in baseline
      next if zones_to_skip.include? thermal_zone.name.get
      next if unconditioned_zones.include? thermal_zone.name.get

      OpenStudio.logFree(OpenStudio::Info, 'openstudio.Model.Model',
                         "Adding water-to-air heat pump for #{thermal_zone.name}.")

      # The zone's exhaust fans (restrooms, kitchen hoods) stay, with their make-up air treated as balanced, i.e. supplied
      # outside the HVAC system, as in the baseline: PTAC, PTHP and residential units have no outdoor air system, so
      # EnergyPlus never makes up the exhaust there. On the console unit's air loop EnergyPlus would otherwise hold
      # outdoor air at no less than the zone exhaust (Controller:OutdoorAir), a load the baseline does not carry and the
      # unit is not sized for: restrooms have no design outdoor air, and a 95 cfm restroom exhaust left a 780 W unit
      # running flat out while the zone stayed warm (10k_4). The unit then brings in only the zone's design ventilation.
      # (A spec cannot change an exhaust fan that is there.)
      thermal_zone.equipment.each do |equip|
        next unless equip.to_FanZoneExhaust.is_initialized

        equip.to_FanZoneExhaust.get.setBalancedExhaustFractionSchedule(model.alwaysOnDiscreteSchedule)
      end

      # Operate as the baseline system did. A residential loop's availability schedule and night cycle manager carry
      # over; zones on PTACs, PTHPs, baseboards or unit heaters were available at all hours and stay so. Occupied hours
      # come from the residential loop's occupancy-based availability schedule, else from the zone's occupancy, as the
      # typical models schedule zone equipment that ventilates.
      availability_schedule = zone_baseline_operation.dig(thermal_zone.name.get, 'availability_schedule')
      occupancy_schedule = availability_schedule if !availability_schedule.nil? && availability_schedule.to_ScheduleRuleset.is_initialized
      occupancy_schedule ||= OpenstudioStandards::ThermalZone.thermal_zone_get_occupancy_schedule(thermal_zone,
                                                                                                  sch_name: "#{thermal_zone.name} Occ Sch",
                                                                                                  occupied_percentage_threshold: std.zone_hvac_unoccupied_threshold)

      names = console_unit_names(model, thermal_zone.name.get, given_names)
      air_loop_names[thermal_zone.name.get] = names[:air_loop]
      air_loop, zone = console_unit_specs(thermal_zone.name.get, names,
                                          condenser_loop_name: plant_names[:condenser_loop],
                                          occupancy_schedule: occupancy_schedule.nameString,
                                          availability_schedule: availability_schedule&.nameString,
                                          fan: zone_fan_data[thermal_zone.name.to_s],
                                          performance: performance)
      spec[:schedules] << { name: names[:preheat_schedule], value: preheat_coil_min_temp, constant_object: true }
      spec[:air_system_info] << air_loop
      spec[:zone_info] << zone
    end

    # for zones that got skipped, check if there are already baseboards. if not, add them.
    model.getThermalZones.each do |thermal_zone|
      if unconditioned_zones.include? thermal_zone.name.get
        runner.registerInfo("Thermal zone #{thermal_zone.name} was unconditioned in the baseline, and will not receive a packaged GHP.")
      elsif zones_to_skip.include? thermal_zone.name.get
        # TODO: a zone with an exhaust fan is not empty, so it does not get a baseboard for the unit it lost
        if thermal_zone.equipment.empty?
          runner.registerInfo("Thermal zone #{thermal_zone.name} will not receive a packaged GHP and will receive electric baseboards instead.")
          spec[:zone_info] << { zone_name: thermal_zone.name.get,
                                zone_equipment: [{ obj_type: 'ZoneHVACBaseboardConvectiveElectric',
                                                   name: free_name(model, "#{thermal_zone.name} Electric Baseboard", given_names) }] }
        end
      end
    end

    return false unless apply_spec(model, runner, spec, 'add the console ground source heat pumps')

    # the availability managers of a residential loop go on the loop that replaces it. The spec has the control type and
    # the run time of a night cycle only.
    zone_baseline_operation.each do |zone_name, operation|
      next unless air_loop_names.key?(zone_name)

      add_availability_managers(model, model.getAirLoopHVACByName(air_loop_names[zone_name]).get, model.getThermalZoneByName(zone_name).get, operation['availability_managers'])
    end
    condenser_loop = model.getPlantLoopByName(plant_names[:condenser_loop]).get
    ground_pump = model.getPumpVariableSpeedByName(plant_names[:ground_pump]).get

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
      # applySizingValues writes EnergyPlus's "Design Size Maximum Supply Air Temperature" over the 40 C set above; that
      # design size is the new loop's Sizing:System central heating supply air temperature (OpenStudio default 16.7 C),
      # which capped the heat pumps' supply air at 16.7 C. Set it back, as the packaged GSHP measure does.
      unitary_sys.setMaximumSupplyAirTemperature(40.0)

      # the catalog performance tables were assigned at coil creation, before the sizing run
      unless unitary_sys.heatingCoil.is_initialized && unitary_sys.heatingCoil.get.to_CoilHeatingWaterToAirHeatPumpEquationFit.is_initialized &&
             unitary_sys.coolingCoil.is_initialized && unitary_sys.coolingCoil.get.to_CoilCoolingWaterToAirHeatPumpEquationFit.is_initialized
        runner.registerError("Expecting water-to-air heat pump heating and cooling coils for unitary system (#{unitary_sys.name})")
        return false
      end

      # fan
      if unitary_sys.supplyFan.is_initialized
        if unitary_sys.supplyFan.get.to_FanOnOff.is_initialized
          fan = unitary_sys.supplyFan.get.to_FanOnOff.get
          # air flow
          if fan.maximumFlowRate.is_initialized
            fan.maximumFlowRate.get
            # TODO: with any on/off fan in the building before, the fans of the zones without one keep OpenStudio's defaults
            if zone_fan_data.empty? # case where no fan present previously, need to set efficiencies based on sizing
              std.fan_motor_horsepower(fan)
              motor_bhp = std.fan_brake_horsepower(fan)
              fan_motor_eff = std.fan_standard_minimum_motor_efficiency_and_size(fan, motor_bhp)[0]
              fan.setMotorEfficiency(fan_motor_eff)
              fan_eff = 0.55 # based on "small fan" status
              fan.setFanEfficiency(fan_eff)
              fan.setFanTotalEfficiency(fan_eff * fan_motor_eff)
              # Set pressure rise based on assumption in OS standards for PTACs, a similar unit style
              fan.setPressureRise(330.96) # setting to same value as PTACs in prototype, in PA

            end
          else
            runner.registerError("Unable to retrieve maximum air flow for fan (#{fan.name})")
            return false
          end
        else
          runner.registerError("Expecting fan of type FanOnOff for (#{unitary_sys.name})")
          return false
        end
      else
        runner.registerError("Could not find fan for unitary system (#{unitary_sys.name})")
        return false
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
    # ghedesigner_run_dir = "C:/Users/mprapros/Desktop/ghedesigner"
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
      require 'open3'
      require 'etc'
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

    runner.registerFinalCondition('Replaced existing HVAC system with console water-to-air ground source heat pumps.')
    true
  end
end

# register the measure to be used by the application
AddConsoleGSHP.new.registerWithApplication
