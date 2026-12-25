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

# Measure distributed under NREL Copyright terms, see LICENSE.md file.

# Author: Amy Allen, Marley Praprost, Andrew Parker
# Date: Nov 2022 - Dec 2022

# References:
# EnergyPlus InputOutput Reference, Sections:
# https://www.nrcan.gc.ca/sites/nrcan/files/canmetenergy/pdf/ASHP%20Sizing%20and%20Selection%20Guide%20(EN).pdf

# require all .rb files in resources folder
Dir["#{File.dirname(__FILE__)}/resources/*.rb"].sort.each { |file| require file }

# start the measure
class HVACHydronicGSHP < OpenStudio::Measure::ModelMeasure
  require 'comstock-typical'
  require 'json'
  require 'open3'
  require 'csv'
  require 'time'

  # resource file modules
  include MakePerformanceCurves

  # Stands in for the ground heat exchanger until that is sized
  GROUND_TEMPERATURE_SOURCE = 'Ground Loop Temperature Source (Ground Heat Exchanger Placeholder)'.freeze

  # openstudio-standards 'VSD DP Reset' curve (18.5% power at 50% flow; 90.1 allows at most 30%)
  PUMP_PLR_COEFFICIENTS = [0.0, 0.0205, 0.4101, 0.5753].freeze

  # human readable name
  def name
    # Measure name should be the title case of the class name.
    'Replace Boiler and Chiller with Hydronic GSHP'
  end

  # human readable description
  def description
    'This measure replaces an exising natural gas boiler with a water source heat pump. An electric resister element or the existing boiler could be used as a back up heater. The heat pump could be sized to handle the entire heating load or a percentage of the heating load with a back up system handling the rest. '
  end

  # human readable description of modeling approach
  def modeler_description
    'This measure replaces an exising natural gas boiler with a water source heat pump. An electric resister element or the existing boiler could be used as a back up heater. The heat pump could be sized to handle the entire heating load or a percentage of the heating load with a back up system handling the rest.'
  end

  # define the arguments that the user will input
  def arguments(_model)
    args = OpenStudio::Measure::OSArgumentVector.new

    # Create argument for keeping the hot water loop temperature setpoint
    keep_setpoint = OpenStudio::Measure::OSArgument.makeBoolArgument('keep_setpoint', true)
    keep_setpoint.setDisplayName('Keep existing hot water loop setpoint?')
    keep_setpoint.setDescription('')
    keep_setpoint.setDefaultValue(false)
    args << keep_setpoint

    # Create argument to modify the hot water loop temperature setpoint
    hw_setpoint_f = OpenStudio::Measure::OSArgument.makeDoubleArgument('hw_setpoint_F', true)
    hw_setpoint_f.setDisplayName('Hot water setpoint')
    hw_setpoint_f.setUnits('F')
    hw_setpoint_f.setDescription('Applicable only if user chooses to change the existing hot water setpoint')
    hw_setpoint_f.setDefaultValue(140)
    args << hw_setpoint_f

    chw_setpoint_f = OpenStudio::Measure::OSArgument.makeDoubleArgument('chw_setpoint_F', true)
    chw_setpoint_f.setDisplayName('Chilled water setpoint')
    chw_setpoint_f.setUnits('F')
    chw_setpoint_f.setDescription('Chilled water temperature setpoint')
    chw_setpoint_f.setDefaultValue(44)
    args << chw_setpoint_f

    # Create argument for re-sizing heating coils
    autosize_hc = OpenStudio::Measure::OSArgument.makeBoolArgument('autosize_hc', true)
    autosize_hc.setDisplayName('Autosize heating coils?')
    autosize_hc.setDescription('Applicable only if user chooses to change the hot water setpoint')
    autosize_hc.setDefaultValue(true)
    args << autosize_hc

    # Max design heat pump capacity at the design condition.
    # Default is 1500MBH (439kW) based on Trane Ascend air-to-water heat pump series
    hp_des_cap_htg = OpenStudio::Measure::OSArgument.makeDoubleArgument('hp_des_cap_htg', true)
    hp_des_cap_htg.setDisplayName('Rated capacity per heating heat pump--maximum')
    hp_des_cap_htg.setUnits('kW')
    hp_des_cap_htg.setDescription('Rated capacity per heat pump used for heating')
    hp_des_cap_htg.setDefaultValue(40.0) # TODO: change this for GTHP
    args << hp_des_cap_htg


    hp_des_cap_clg = OpenStudio::Measure::OSArgument.makeDoubleArgument('hp_des_cap_clg', true)
    hp_des_cap_clg.setDisplayName('Rated capacity per cooling heat pump--maximum')
    hp_des_cap_clg.setUnits('kW')
    hp_des_cap_clg.setDescription('Rated capacity per heat pump used for cooling')
    hp_des_cap_clg.setDefaultValue(40.0) # TODO: change this for GTHP
    args << hp_des_cap_clg

    # create argument for heat pump rated COP
    cop = OpenStudio::Measure::OSArgument.makeDoubleArgument('cop', true)
    cop.setDisplayName('Set heat pump rated COP (heating)')
    cop.setDescription('Applicable if Custom Performance Data is selected')
    cop.setDefaultValue(2.85)
    args << cop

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

  def vav_terminals?(air_loop_hvac)
    air_loop_hvac.thermalZones.each do |thermal_zone| # iterate thru thermal zones and modify zone-level terminal units
      thermal_zone.equipment.each do |equip|
        if equip.to_AirTerminalSingleDuctVAVHeatAndCoolNoReheat.is_initialized
          return true
        elsif equip.to_AirTerminalSingleDuctVAVHeatAndCoolReheat.is_initialized
          return true
        elsif equip.to_AirTerminalSingleDuctVAVReheat.is_initialized
          return true
        elsif equip.to_AirTerminalSingleDuctVAVNoReheat.is_initialized
          return true
        elsif equip.to_AirTerminalDualDuctVAV.is_initialized
          return true
        elsif equip.to_AirTerminalDualDuctVAVOutdoorAir.is_initialized
          return true
        end
      end
    end
    false
  end

  def hhw_reheat?(air_loop_hvac)
    air_loop_hvac.thermalZones.each do |thermal_zone| # iterate thru thermal zones and modify zone-level terminal units
      thermal_zone.equipment.each do |equip|
        next if equip.to_AirTerminalSingleDuctVAVHeatAndCoolNoReheat.is_initialized
        next if equip.to_AirTerminalSingleDuctVAVNoReheat.is_initialized
        next if equip.to_AirTerminalDualDuctVAV.is_initialized
        next if equip.to_AirTerminalDualDuctVAVOutdoorAir.is_initialized

        if equip.to_AirTerminalSingleDuctVAVHeatAndCoolReheat.is_initialized
          term = equip.to_AirTerminalSingleDuctVAVHeatAndCoolReheat.get
          return true if term.reheatCoil.to_CoilHeatingWater.is_initialized
        elsif equip.to_AirTerminalSingleDuctVAVReheat.is_initialized
          term = equip.to_AirTerminalSingleDuctVAVReheat.get
          return true if term.reheatCoil.to_CoilHeatingWater.is_initialized
        end
      end
    end
    false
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

  # Hard-size only what is still autosized. OpenStudio's Model#applySizingValues writes EnergyPlus's 'Design Size'
  # value into every autosizable field that has one, also where the field already holds a hard-sized value and
  # EnergyPlus reported both (VAV and PIU minimum flow fractions, DX coil capacities, unitary maximum supply air
  # temperature, Sizing:System capacities). Keep every autosizable field that held a number before the call.
  #
  # @param model [OpenStudio::Model::Model] model with the sizing run SQL attached
  # @return [Integer] number of hard-sized fields kept
  def apply_sizing_values_to_autosized_fields(model)
    field_cache = {}
    kept = []
    model.modelObjects.each do |obj|
      fields = field_cache[obj.iddObjectType.valueName] ||= begin
        idd = obj.iddObject
        (0...idd.numFields).select do |i|
          f = idd.getField(i)
          f.is_initialized && (f.get.properties.autosizable || f.get.properties.autocalculatable)
        end
      end
      fields.each do |i|
        v = obj.getDouble(i)
        kept << [obj, i, v.get] if v.is_initialized
      end
    end
    model.applySizingValues
    restored = 0
    kept.each do |obj, i, v|
      now = obj.getDouble(i)
      next if now.is_initialized && (now.get - v).abs <= 1e-9 * [1.0, v.abs].max

      obj.setDouble(i, v)
      restored += 1
    end
    restored
  end

  # Data center CRAC and CRAH units stay as they are (same test as the other HVAC measures)
  def data_center_air_loop?(air_loop_hvac)
    air_loop_hvac.name.to_s.match?(/\b(CRAC|CRAH)\b/i) || air_loop_hvac.thermalZones.any? { |z| OpenstudioStandards::HVAC.thermal_zone_data_center?(z) }
  end

  # The name an object gets when it is called this: OpenStudio puts a number after a name that is taken.
  def free_name(model, name)
    return name if model.getObjectsByName(name, true).empty?

    number = 1
    number += 1 until model.getObjectsByName("#{name} #{number}", true).empty?
    "#{name} #{number}"
  end

  # Names for new coils, numbered on from the last one that has the name OpenStudio gives by default
  def default_names(name, objects, count)
    last = objects.map { |object| object.nameString[/\A#{name} (\d+)\z/i, 1].to_i }.max || 0
    (1..count).map { |number| "#{name} #{last + number}" }
  end

  # The capacities of the heat pumps that meet a load: as many as it takes of the largest size, or one of the size of
  # the load. A load that is not known gets one of the largest size.
  def heat_pump_capacities(load_w, max_capacity_w)
    return [max_capacity_w] * (load_w / max_capacity_w).ceil if load_w > max_capacity_w

    [load_w.positive? ? load_w : max_capacity_w]
  end

  # A water source heat pump for one of the intermediate loops, with a source pump of its own: EnergyPlus floors an EIR
  # heat pump's source flow only at a pump on its own branch (without one it fell to ~1% and the loop ran away) and
  # allows no pumps on both loop sides
  def heat_pump_spec(mode, name, capacity_w)
    performance = heat_pump_performance(mode, capacity_w)
    source_flow = performance[:source_flow_m3s]
    {
      obj_type: "HeatPumpPlantLoopEIR#{mode.capitalize}",
      name: name,
      condenser_type: 'WaterSource',
      condenser_loop_name: 'Condenser Loop',
      condenser_inlet_components: [{
        obj_type: 'PumpVariableSpeed',
        name: "#{name} Source Pump",
        pump_flow_m3s: source_flow,
        min_flow_m3s: 0.3 * source_flow, # within the Carrier 30WG/61WG minimums and above the 90.1 25% floor
        pump_head_pa: 44_834.7, # 15 ftf for primary pump for a primary-secondary system based on Appendix G
        pump_ctrl_type: 'Intermittent',
        plr_coeffs: PUMP_PLR_COEFFICIENTS
      }],
      **performance
    }
  end

  # An ideal heat exchanger that joins a loop to the one that heats or cools it
  def heat_exchanger_spec(name, source_loop_name)
    { obj_type: 'HeatExchangerFluidToFluid', name: name, plant_loop_name: source_loop_name, hx_mode_type: 'Ideal',
      control_type: 'UncontrolledOn', hx_end_use: 'LoopToLoop' }
  end

  # The ground loop, and the condenser loop of the heat pumps that draws on it. Initially, a PlantLoop:TemperatureSource
  # object is on the ground loop. After a GHEDesigner simulation is run it is replaced with a vertical ground heat
  # exchanger with borehole properties and G-functions per the GHEDesigner output (see borefield_spec).
  #
  # @param source_flow [Float] total source side flow of the heat pumps, m3/s. EnergyPlus registers each EIR heat pump's
  #   source flow twice for loop sizing ('/ 0.5' where its comment says half, PlantLoopHeatPumpEIR.cc), so the condenser
  #   and ground side design flows are set to it
  def ground_loop_specs(source_flow)
    low_c = 7.5 # deg c #45.5F
    high_c = 30.0 # #AA modified for test 8/10 #26.6667 #deg C #80F
    ground_loop = {
      name: 'Ground Loop',
      fluid_type: 'PropyleneGlycol',
      glycol_percent: 0.2,
      min_loop_temp_c: 10.0,
      max_loop_temp_c: 100.0,
      load_distribution_scheme: 'SequentialLoad',
      loop_pipes: false,
      design_info: { loop_type: 'Condenser', supply_temp_c: (low_c + high_c) / 2 }, # averaging the range
      # Variable speed, as the measure documentation specifies for the ground loop. It runs continuously at no less than
      # 30% of design flow. EnergyPlus requests ground-side flow through the UncontrolledOn heat exchanger only while it
      # sees condenser-side flow, and a minimum-temperature trip clears both; a ground pump that stops (the earlier
      # constant speed 'Intermittent' pump) then never restarts and the condenser loop runs away cold. The documented
      # control to a 5-10 F differential across the heat exchanger has no EnergyPlus pump equivalent: flow is the heat
      # exchanger's design flow while any heat pump runs, and the minimum otherwise.
      supply_inlet_components: [{
        obj_type: 'PumpVariableSpeed',
        name: 'Ground loop circulation pump',
        pump_head_pa: 66_955.1, # #Set this based on modified version of example in Table 6.15 in ASHRAE geothermal design guide (subtracted out heat pumps and headers to them)
        pump_ctrl_type: 'Continuous',
        # OpenStudio cannot autosize a variable speed pump's minimum flow, and the zero it writes would let the ground flow stop
        min_flow_m3s: 0.3 * source_flow,
        plr_coeffs: PUMP_PLR_COEFFICIENTS
      }],
      supply_branches: [[{
        obj_type: 'PlantComponentTemperatureSource', name: GROUND_TEMPERATURE_SOURCE, temp_spec_type: 'Constant',
        source_temp_c: (low_c + high_c) / 2 # average of temp range of loop
      }]],
      # TODO determine if a schedule that follows the monthly ground temperature
      # would result in significantly different loads
      controls: [{ spm_type: 'ScheduledDual', name: 'Ground Loop Supply Temp Setpoint Manager',
                   spm_hi_sch_name: 'Ground Loop Supply High Temp Schedule', spm_lo_sch_name: 'Ground Loop Supply Low Temp Schedule' }]
    }
    condenser_loop = {
      name: 'Condenser Loop',
      # the heat pumps pull this loop below 0 C in cold climates; use the ground loop's 20% propylene glycol
      fluid_type: 'PropyleneGlycol',
      glycol_percent: 0.2,
      min_loop_temp_c: 10.0,
      max_loop_temp_c: 100.0,
      max_loop_flow_m3s: source_flow,
      loop_pipes: false,
      # TODO: this should be a Condenser loop. The measure asked for the type 'Condenser Loop', which OpenStudio does not
      # have, so the loop kept the default. The supply temperature is the middle of 6 C and 35 C rounded down, not 20.5 C.
      design_info: { loop_type: 'Heating', supply_temp_c: 20.0 },
      supply_branches: [[{
        **heat_exchanger_spec('HX for heat pump', 'Ground Loop'),
        # An inlet below the operation minimum temperature limit switches the ideal HX off and the condenser loop runs away
        # cold. OpenStudio's 0 C default tripped it, and so did -6 C (above 20% propylene glycol's -7 C freeze point) on a
        # momentary inlet dip during a sizing run. -40 C keeps the HX on; it does not model freeze protection.
        min_operation_temp_c: -40.0,
        supply_flow_m3s: source_flow,
        demand_flow_m3s: source_flow
      }]],
      controls: [{ spm_type: 'ScheduledDual', name: 'Condenser Loop Supply Temp Setpoint Manager',
                   spm_hi_sch_name: 'Cond Loop Supply Temp Schedule High', spm_lo_sch_name: 'Cond Loop Supply Temp Schedule Low' }]
    }
    { loops: [ground_loop, condenser_loop],
      schedules: { 'Ground Loop Supply Low Temp Schedule' => low_c, 'Ground Loop Supply High Temp Schedule' => high_c,
                   'Cond Loop Supply Temp Schedule Low' => 6.0, 'Cond Loop Supply Temp Schedule High' => 35.0 } } # deg C, 43F and 95F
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
          # ratio of borehole radius to active length
          g_function_reference_ratio: ghe_sys['borehole_diameter']['value'] / 2 / ghe_sys['active_borehole_length']['value'],
          g_functions: g_functions.map { |r| [r['ln(t/ts)'].to_f, r[1].to_f] }
        }
      }]
    }
  end

  # The loop between the heat pumps and the hot or chilled water loop, which keeps their flows apart. It would not
  # actually exist, so its pump has a nominal head.
  def intermediate_loop_spec(mode, supply_temp_c, setpoint_schedule, heat_pumps)
    heating = mode == 'heating'
    {
      name: "Intermediate #{heating ? 'Htg' : 'Clg'} Condenser Loop",
      min_loop_temp_c: heating ? 10.0 : 3.0, # appropriate for CHW supply temperature
      max_loop_temp_c: 100.0,
      load_distribution_scheme: 'SequentialLoad', # #AA could revisit this, consistent with original approach for hp loop
      loop_pipes: false,
      design_info: { loop_type: mode.capitalize, supply_temp_c: supply_temp_c },
      supply_inlet_components: [{ obj_type: 'PumpConstantSpeed', name: "Intermediate #{mode} loop circulation Pump", pump_head_pa: 100.0, pump_ctrl_type: 'Continuous' }],
      supply_branches: heat_pumps.map { |heat_pump| [heat_pump] },
      controls: [{ spm_type: 'Scheduled', name: "Intermediate #{heating ? 'Htg' : 'Clg'} Cond Loop Supply Temp Setpoint Manager", spm_sch_name: setpoint_schedule }]
    }
  end

  # The heat exchanger of an intermediate loop, on the loop it serves in place of the boilers or chillers
  def join_loop_operation(loop_name, heat_exchanger)
    { operation: 'add_to', select: { what: 'plant_loop', name: loop_name }, supply_branches: [[heat_exchanger]] }
  end

  def remove_operation(objects)
    { operation: 'remove', select: { what: 'component', name: objects.map(&:nameString) } }
  end

  # What cools: the chillers, the DX coils that are replaced with chilled water coils, and the heat pumps for them.
  #
  # @return [Hash, nil] the parts of the spec, nil when an error was registered
  def cooling_spec(model, runner, chw_setpoint_c, hp_des_cap_clg_w)
    chillers = model.getChillerElectricEIRs.sort
    # TODO: the loop is found by name, so a second one is made in a model that calls it something else
    chw_loop_name = 'Chilled Water Loop'
    new_loop = model.getPlantLoopByName(chw_loop_name).empty?
    chw_schedule = free_name(model, 'Chilled Water Loop Setpoint')
    coil = { obj_type: 'CoilCoolingWater', plant_loop_name: chw_loop_name, ewt_c: chw_setpoint_c }
    retrofits = []
    capacities = []

    # single speed DX coils of unitary systems; the typical models also carry other unitary types
    unitary_systems = model.getAirLoopHVACUnitarySystems.select do |sys|
      next false if sys.airLoopHVAC.is_initialized && data_center_air_loop?(sys.airLoopHVAC.get)

      sys.coolingCoil.is_initialized && sys.coolingCoil.get.to_CoilCoolingDXSingleSpeed.is_initialized
    end
    supplemental_coils = unitary_systems.map(&:supplementalHeatingCoil).select(&:is_initialized).map { |c| c.get.to_CoilHeatingElectric }.select(&:is_initialized).map(&:get)
    retrofits << remove_operation(supplemental_coils) unless supplemental_coils.empty?
    # TODO: a coil that was autosized before the sizing run has its capacity counted twice, once as the rated capacity the
    # sizing run gave it and once as the autosized one
    unitary_coils = unitary_systems.map { |sys| sys.coolingCoil.get.to_CoilCoolingDXSingleSpeed.get }
    unitary_cap = unitary_coils.sum(0.0) { |c| [c.ratedTotalCoolingCapacity, c.autosizedRatedTotalCoolingCapacity].select(&:is_initialized).sum(0.0, &:get) }

    # TODO: a model with any unitary system keeps its two speed DX coils
    two_speed_coils = chillers.empty? && model.getAirLoopHVACUnitarySystems.empty? ? model.getCoilCoolingDXTwoSpeeds.to_a : []
    two_speed_cap = two_speed_coils.map(&:autosizedRatedHighSpeedTotalCoolingCapacity).select(&:is_initialized).sum(0.0, &:get)

    names = default_names('Coil Cooling Water', model.getCoilCoolingWaters, unitary_coils.size + two_speed_coils.size)
    unitary_coils.each do |dx_coil|
      retrofits << { operation: 'replace', select: { what: 'component', name: dx_coil.nameString }, with: { **coil, name: names.shift } }
    end
    two_speed_coils.each do |dx_coil|
      first = first_component_after_mixed_air(dx_coil)
      if first.nil?
        runner.registerError("DX cooling coil '#{dx_coil.name}' is not on an air loop with a mixed air node; cannot replace it with a chilled water coil.")
        return nil
      end
      # TODO: the new coil goes to the mixed air node, whatever is between that and the old one
      retrofits << { operation: 'add_to', select: { what: 'air_loop', name: dx_coil.airLoopHVAC.get.nameString },
                     before: { what: 'component', name: first.nameString }, supply_components: [{ **coil, name: names.shift }] }
      retrofits << remove_operation([dx_coil])
    end

    heat_exchanger = heat_exchanger_spec('Intermediate heat ex--clg', 'Intermediate Clg Condenser Loop')
    loop = nil
    if new_loop
      loop = {
        name: chw_loop_name,
        loop_pipes: false,
        design_info: { loop_type: 'Cooling', supply_temp_c: chw_setpoint_c },
        supply_inlet_components: [{ obj_type: 'PumpConstantSpeed', name: free_name(model, 'Chilled Water Loop Pump') }],
        controls: [{ spm_type: 'Scheduled', name: free_name(model, 'CHW Loop Supply Temp Setpoint Manager'), spm_sch_name: chw_schedule }]
      }
    end

    if chillers.empty?
      new_loop ? loop[:supply_branches] = [[heat_exchanger]] : retrofits << join_loop_operation(chw_loop_name, heat_exchanger)
      capacities = heat_pump_capacities(two_speed_cap + unitary_cap, hp_des_cap_clg_w)
      hp_names = capacities.each_index.map { |i| i.zero? ? 'Cooling HeatPump' : "Cooling HeatPump #{i}" }
    else
      # TODO: the DX coils of unitary systems are not counted here
      capacities = chillers.flat_map do |chiller|
        load = chiller.autosizedReferenceCapacity
        heat_pump_capacities(load.is_initialized ? load.get : 0.0, hp_des_cap_clg_w)
      end
      hp_names = capacities.each_index.map { |i| "Cooling HeatPump #{i + 1}" }
      served = chillers.last.plantLoop.get
      retrofits << remove_operation(chillers.select { |chiller| chiller.plantLoop.get.handle == served.handle })
      retrofits.concat(condenser_loops(chillers).reject { |cw_loop| serves_others?(cw_loop) }.map { |cw_loop| { operation: 'remove', select: { what: 'plant_loop', name: cw_loop.nameString } } })
      retrofits << join_loop_operation(served.nameString, heat_exchanger)
    end

    { schedules: { chw_schedule => chw_setpoint_c }, loop: loop, retrofits: retrofits,
      heat_pumps: capacities.zip(hp_names).map { |capacity, name| heat_pump_spec('cooling', name, capacity) } }
  end

  # The component that follows the mixed air node of the air loop a coil is on
  def first_component_after_mixed_air(coil)
    return nil if coil.airLoopHVAC.empty? || coil.airLoopHVAC.get.mixedAirNode.empty?

    after = coil.airLoopHVAC.get.mixedAirNode.get.outletModelObject
    after.is_initialized ? after.get : nil
  end

  # The condenser water loops of water cooled chillers, which go with them
  def condenser_loops(chillers)
    chillers.select { |c| c.condenserType == 'WaterCooled' }.map { |c| c.condenserWaterLoop.get }.uniq(&:handle)
  end

  # Whether a condenser water loop has something else than chillers on it
  def serves_others?(condenser_loop)
    condenser_loop.demandComponents.any? { |c| !c.iddObjectType.valueName.match?(/\AOS_(?:Chiller|Node|Connector|Pipe|Pump|HeaderedPumps)/) }
  end

  # What the measure leaves without the plant it needs. A strict build refuses to do that, so it is done before.
  def strand_other_equipment(model)
    chillers = model.getChillerElectricEIRs.sort
    # TODO: the condenser water loop goes also when it serves something else, a waterside economizer for one, which is left without it
    condenser_loops(chillers).select { |loop| serves_others?(loop) }.each(&:remove)
    # TODO: with boilers or chillers on more than one loop, the heat exchanger ends up on the loop of the last one and
    # nothing heats or cools the others
    [chillers, model.getBoilerHotWaters.sort].reject(&:empty?).each do |equipment|
      served = equipment.last.plantLoop.get
      equipment.reject { |object| object.plantLoop.get.handle == served.handle }.each(&:remove)
    end
  end

  # What keeps the boilers and chillers of a model from being replaced
  #
  # @return [String, nil]
  def loop_problem(model, keep_setpoint)
    boilers = model.getBoilerHotWaters.to_a
    without_loop = (boilers + model.getChillerElectricEIRs.to_a).select { |object| object.plantLoop.empty? }
    return "#{without_loop.map(&:nameString).sort.join(', ')} not on a plant loop" unless without_loop.empty?

    managers = boilers.flat_map { |boiler| boiler.plantLoop.get.supplyOutletNode.setpointManagers.to_a }
    # TODO: keep_setpoint has only worked for a model without a boiler, where there is no setpoint to keep
    return 'keep_setpoint cannot be used with a boiler: the measure has no other setpoint for the hot water loop' if keep_setpoint && !managers.empty?

    other = managers.reject { |manager| manager.to_SetpointManagerScheduled.is_initialized }
    "#{other.map(&:nameString).sort.join(', ')} of a hot water loop with a boiler not a scheduled setpoint manager" unless other.empty?
  end

  # What heats: the boilers, the electric coils that are replaced with hot water coils in a model without boilers, and
  # the heat pumps for them.
  #
  # @param hw_schedule [String, nil] the new setpoint schedule of the hot water loops, nil to keep theirs
  # @return [Hash, nil] the parts of the spec, nil when an error was registered
  def heating_spec(model, runner, hw_setpoint_c, hw_schedule, hp_des_cap_htg_w)
    heat_exchanger = heat_exchanger_spec('Intermediate heat ex--htg', 'Intermediate Htg Condenser Loop')
    boilers = model.getBoilerHotWaters.sort
    return electric_heating_spec(model, runner, hw_setpoint_c, hp_des_cap_htg_w, heat_exchanger) if boilers.empty?

    capacities = boilers.flat_map do |boiler|
      load = boiler.autosizedNominalCapacity
      heat_pump_capacities(load.is_initialized ? load.get : 0.0, hp_des_cap_htg_w)
    end
    served = boilers.last.plantLoop.get
    loops = boilers.map { |boiler| boiler.plantLoop.get }.uniq(&:handle).map do |loop|
      entry = { existing: true, name: loop.nameString, design_info: { supply_temp_c: hw_setpoint_c, temp_delta_k: 11.1 } }
      managers = loop.supplyOutletNode.setpointManagers
      entry[:controls] = managers.map { |manager| { spm_type: 'Scheduled', name: manager.nameString, spm_sch_name: hw_schedule } } unless managers.empty?
      entry
    end
    { schedules: {}, loops: loops, new_loop: nil,
      retrofits: [remove_operation(boilers.select { |boiler| boiler.plantLoop.get.handle == served.handle }), join_loop_operation(served.nameString, heat_exchanger)],
      heat_pumps: capacities.each_with_index.map { |capacity, i| heat_pump_spec('heating', "Heating HeatPump #{i + 1}", capacity) } }
  end

  # A model without boilers gets a hot water loop, with a coil behind each chilled water coil of an air loop and in each
  # parallel fan powered terminal, for the capacity of its electric coils
  def electric_heating_spec(model, runner, hw_setpoint_c, hp_des_cap_htg_w, heat_exchanger)
    hw_loop_name = free_name(model, 'Hot Water Loop')
    hw_schedule = free_name(model, 'Hot Water Loop Setpoint')
    coil = { obj_type: 'CoilHeatingWater', plant_loop_name: hw_loop_name, ewt_c: hw_setpoint_c, lwt_c: hw_setpoint_c - 10 }

    chw_coils = main_chilled_water_coils(model)
    names = default_names('Coil Heating Water', model.getCoilHeatingWaters, chw_coils.size)
    retrofits = chw_coils.zip(names).map do |chw_coil, name|
      { operation: 'add_to', select: { what: 'air_loop', name: chw_coil.airLoopHVAC.get.nameString },
        after: { what: 'component', name: chw_coil.nameString }, supply_components: [{ **coil, name: name }] }
    end

    # the supplemental coils of the unitary systems that change to chilled water go without a replacement (see cooling_spec)
    electric_coils = model.getCoilHeatingElectrics.reject { |c| replaced_supplemental_coil?(model, c) }
    unsized = electric_coils.select { |c| c.nominalCapacity.empty? }
    unless unsized.empty?
      runner.registerError("Electric heating coils without a capacity after the sizing run: #{unsized.map(&:nameString).sort.join(', ')}. Cannot size heat pumps for them.")
      return nil
    end
    electric_cap = electric_coils.sum(0.0) { |c| c.nominalCapacity.get }
    # TODO: the electric coils of unitary systems, VAV reheat terminals and zone units are counted, and stay
    free_coils = electric_coils.select { |c| c.containingHVACComponent.empty? && c.containingZoneHVACComponent.empty? }
    retrofits << remove_operation(free_coils) unless free_coils.empty?

    model.getAirTerminalSingleDuctParallelPIUReheats.each_with_index do |term, i|
      retrofits << { operation: 'replace', select: { what: 'component', name: term.reheatCoil.nameString }, with: { **coil, name: "reheat coil #{i + 1}" } }
    end

    { schedules: { hw_schedule => hw_setpoint_c }, loops: [], retrofits: retrofits,
      new_loop: {
        name: hw_loop_name,
        loop_pipes: false,
        design_info: { loop_type: 'Heating', supply_temp_c: hw_setpoint_c, temp_delta_k: 11.1 },
        supply_inlet_components: [{ obj_type: 'PumpVariableSpeed', name: free_name(model, 'Hot Water Loop Pump') }],
        supply_branches: [[heat_exchanger]],
        controls: [{ spm_type: 'Scheduled', name: free_name(model, 'HHW Loop Supply Temp Setpoint Manager'), spm_sch_name: hw_schedule }]
      },
      heat_pumps: heat_pump_capacities(electric_cap, hp_des_cap_htg_w).each_with_index.map { |capacity, i| heat_pump_spec('heating', "Heating HeatPump #{i + 1}", capacity) } }
  end

  # The chilled water coils that sit directly on an air loop. Coils inside fan coil units, coil systems or data center
  # CRAH units, and coils without a node outlet, are left alone.
  def main_chilled_water_coils(model)
    model.getCoilCoolingWaters.select do |coil|
      next false if coil.containingZoneHVACComponent.is_initialized || coil.containingHVACComponent.is_initialized
      next false if coil.airLoopHVAC.empty? || data_center_air_loop?(coil.airLoopHVAC.get)

      coil.airOutletModelObject.is_initialized && coil.airOutletModelObject.get.to_Node.is_initialized
    end
  end

  # Whether an electric coil is the supplemental coil of a unitary system that cooling_spec changes
  def replaced_supplemental_coil?(model, coil)
    model.getAirLoopHVACUnitarySystems.any? do |sys|
      next false if sys.supplementalHeatingCoil.empty? || sys.supplementalHeatingCoil.get.handle != coil.handle
      next false if sys.airLoopHVAC.is_initialized && data_center_air_loop?(sys.airLoopHVAC.get)

      sys.coolingCoil.is_initialized && sys.coolingCoil.get.to_CoilCoolingDXSingleSpeed.is_initialized
    end
  end

  # Reads the model and writes the spec of the change to its HVAC systems. Changes nothing.
  #
  # @param hw_schedule [String, nil] the new setpoint schedule of the hot water loops, nil to keep theirs
  # @param intermediate_schedules [Array<String>] setpoint schedules of the intermediate heating and cooling loop
  # @return [Hash, nil] the spec, nil when an error was registered
  def upgrade_spec(model, runner, hw_setpoint_c:, chw_setpoint_c:, hw_schedule:, intermediate_schedules:, hp_des_cap_htg_w:, hp_des_cap_clg_w:)
    cooling = cooling_spec(model, runner, chw_setpoint_c, hp_des_cap_clg_w)
    heating = cooling && heating_spec(model, runner, hw_setpoint_c, hw_schedule, hp_des_cap_htg_w)
    return nil if heating.nil?

    ground = ground_loop_specs((heating[:heat_pumps] + cooling[:heat_pumps]).sum { |heat_pump| heat_pump[:source_flow_m3s] })
    # slight offset from the setpoints of the loops they serve
    intermediate = [intermediate_loop_spec('heating', hw_setpoint_c + 2, intermediate_schedules[0], heating[:heat_pumps]),
                    intermediate_loop_spec('cooling', chw_setpoint_c - 2, intermediate_schedules[1], cooling[:heat_pumps])]
    # the heat pumps are numbered, and are on the condenser loop, in this order
    intermediate.reverse! if heating[:new_loop].nil?
    {
      schedules: ground[:schedules].merge(cooling[:schedules], heating[:schedules]).map { |name, value| { name: name, value: value, constant_object: true } },
      plant_loop_info: ground[:loops] + intermediate + [cooling[:loop], heating[:new_loop]].compact + heating[:loops],
      retrofit_info: cooling[:retrofits] + heating[:retrofits]
    }
  end

  # Sizes again the pumps, coils and terminals that worked with the plant that was replaced.
  # In Ruby: an HVAC creator spec cannot autosize a component the model has. Its autosize_flows for a plant loop autosizes
  # less (no rated water temperatures) and more (baseboards) than this.
  #
  # @param chw_loops [Array<OpenStudio::Model::PlantLoop>] the loops that had chillers
  # @param hw_loops [Array<OpenStudio::Model::PlantLoop>] the loops that had boilers
  def autosize_for_new_plant(model, chw_loops, hw_loops, hw_setpoint_c, resize_heating_coils)
    # TODO: the variable speed pumps of the chilled water loops keep their sizes
    chw_loops.flat_map { |loop| loop.supplyComponents(OpenStudio::Model::PumpConstantSpeed.iddObjectType).to_a }.each do |component|
      component.to_PumpConstantSpeed.get.autosizeRatedFlowRate
      component.to_PumpConstantSpeed.get.autosizeRatedPowerConsumption
    end
    hw_loops.flat_map { |loop| loop.supplyComponents(OpenStudio::Model::PumpVariableSpeed.iddObjectType).to_a }.each do |component|
      component.to_PumpVariableSpeed.get.autosizeRatedFlowRate
      component.to_PumpVariableSpeed.get.autosizeRatedPowerConsumption
    end
    hw_loops.each { |loop| autosize_heating_coils(model, loop, hw_setpoint_c) } if resize_heating_coils
    autosize_for_new_heating_coils(model) if hw_loops.empty?
    model.getAirLoopHVACs.each { |air_loop| autosize_air_loop(air_loop) }
  end

  # The heating coils of a hot water loop that has a new temperature
  def autosize_heating_coils(model, htg_loop, hw_setpoint_c)
    delta_t_coil = 8 # deg C, slightly reduced from OS typical value of 10C for higher HHW supply water temps
    htg_loop.demandComponents(OpenStudio::Model::CoilHeatingWater.iddObjectType).each do |dem_comp|
      h_coil = dem_comp.to_CoilHeatingWater.get
      h_coil.setRatedInletWaterTemperature(hw_setpoint_c) # AA added
      h_coil.setRatedOutletWaterTemperature(hw_setpoint_c - delta_t_coil)
      h_coil.autosizeUFactorTimesAreaValue
      h_coil.autosizeMaximumWaterFlowRate
      h_coil.autosizeRatedCapacity # #AA added 8/10
    end
    htg_loop.autosizeMaximumLoopFlowRate # #AA added 8/10
    htg_loop.autocalculatePlantLoopVolume # #AA added 8/10
    # zone equipment and terminals keep their hot water flow hard-sized from the baseline (180 F); EnergyPlus sizes each
    # re-rated coil to that flow and fails ('Autosizing of heating coil UA failed', fan coils with the envelope options)
    # once the load has dropped, so autosize those flows too, as the heat pump boiler measure does
    on_htg_loop = lambda do |coil|
      hw_coil = coil.to_CoilHeatingWater
      hw_coil.is_initialized && hw_coil.get.plantLoop.is_initialized && hw_coil.get.plantLoop.get.handle.to_s == htg_loop.handle.to_s
    end
    (model.getZoneHVACFourPipeFanCoils + model.getZoneHVACUnitHeaters + model.getAirTerminalSingleDuctConstantVolumeFourPipeInductions).each do |equip|
      equip.autosizeMaximumHotWaterFlowRate if on_htg_loop.call(equip.heatingCoil)
    end
    (model.getAirTerminalSingleDuctConstantVolumeReheats + model.getAirTerminalSingleDuctParallelPIUReheats +
     model.getAirTerminalSingleDuctSeriesPIUReheats + model.getAirTerminalSingleDuctVAVHeatAndCoolReheats).each do |term|
      term.autosizeMaximumHotWaterorSteamFlowRate if on_htg_loop.call(term.reheatCoil)
    end
  end

  # The new heating coils, the chilled water coils and the fan powered terminals of a model whose heating was electric
  def autosize_for_new_heating_coils(model)
    hw_loop = model.getHeatExchangerFluidToFluidByName('Intermediate heat ex--htg').get.plantLoop.get
    hw_loop.demandComponents(OpenStudio::Model::CoilHeatingWater.iddObjectType).each do |coil|
      # leave the convergence tolerance to EnergyPlus, which finds it from the water flow; the HVAC creator gives 0.1 K
      controller = coil.to_CoilHeatingWater.get.controllerWaterCoil
      controller.get.resetControllerConvergenceTolerance if controller.is_initialized
    end
    main_chilled_water_coils(model).each do |coil|
      coil.autosizeDesignWaterFlowRate
      coil.autosizeDesignAirFlowRate
    end
    model.getAirTerminalSingleDuctParallelPIUReheats.each do |term|
      term.autosizeMaximumPrimaryAirFlowRate
      term.autosizeMaximumSecondaryAirFlowRate
      term.autosizeMinimumPrimaryAirFlowFraction
      term.autosizeFanOnFlowFraction
      term.autosizeMaximumHotWaterorSteamFlowRate
      fan = term.fan.to_FanConstantVolume
      fan.get.autosizeMaximumFlowRate if fan.is_initialized
    end
  end

  # resize flow rates in vav terminal and air loops generally
  def autosize_air_loop(air_loop)
    air_loop.autosizeDesignSupplyAirFlowRate
    air_loop_sizing = air_loop.sizingSystem
    air_loop_sizing.autosizeCoolingDesignCapacity
    air_loop_sizing.autosizeHeatingDesignCapacity
    air_loop.supplyComponents(OpenStudio::Model::FanVariableVolume.iddObjectType).each { |fan| fan.to_FanVariableVolume.get.autosizeMaximumFlowRate }
    air_loop.demandComponents(OpenStudio::Model::AirTerminalSingleDuctVAVReheat.iddObjectType).each do |dem_comp|
      term = dem_comp.to_AirTerminalSingleDuctVAVReheat.get
      term.autosizeMaximumHotWaterOrSteamFlowRate
      term.autosizeFixedMinimumAirFlowRate
      term.autosizeMaximumAirFlowRate
    end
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

  # define what happens when the measure is run
  def run(model, runner, user_arguments)
    super(model, runner, user_arguments)

    # Use the built-in error checking
    return false unless runner.validateUserArguments(arguments(model), user_arguments)

    # Report initial condition of model
    hpwh_ic = model.getBoilerHotWaters.size
    runner.registerInitialCondition("The building started with #{hpwh_ic} hot water boilers.")

    # Assign the user inputs to variables
    keep_setpoint = runner.getBoolArgumentValue('keep_setpoint', user_arguments)
    hw_setpoint_f = runner.getDoubleArgumentValue('hw_setpoint_F', user_arguments)
    chw_setpoint_f = runner.getDoubleArgumentValue('chw_setpoint_F', user_arguments)
    autosize_hc = runner.getBoolArgumentValue('autosize_hc', user_arguments)
    hp_des_cap_htg = runner.getDoubleArgumentValue('hp_des_cap_htg', user_arguments)
    hp_des_cap_clg = runner.getDoubleArgumentValue('hp_des_cap_clg', user_arguments)
    # TODO: the measure does not use this one, the heat pumps have the COP of their performance data
    runner.getDoubleArgumentValue('cop', user_arguments)
    walls = runner.getBoolArgumentValue('walls', user_arguments)
    roof = runner.getBoolArgumentValue('roof', user_arguments)
    windows = runner.getBoolArgumentValue('windows', user_arguments)
    lighting = runner.getBoolArgumentValue('lighting', user_arguments)

    # Get chw setpoint
    chw_setpoint_c = OpenStudio.convert(chw_setpoint_f, 'F', 'C').get
    hw_setpoint_c = OpenStudio.convert(hw_setpoint_f, 'F', 'C').get

    # unit conversions
    tons_per_watt = 0.000284345 # m3/s per gpm

    # high level assumptions # per Mescher et al

    runner.registerInfo("Start time: #{Time.now} ")

    # check for measure applicability
    # check for different types of chillers in measure as well
    if hw_setpoint_f > 145
      runner.registerWarning("#{hw_setpoint_f}F is above or near the limit of the HP performance curves. If the simulation fails with cooling capacity less than 0, you have exceeded performance limits. Consider setting max temp to less than 145F.")
    end

    # use openstudio-standards utility methods, choice of standard does not impact results
    std = Standard.build('NREL ZNE Ready 2017')

    # TODO: a model the measure turns out not to apply to is left with these two or three schedules
    if keep_setpoint == false
      # sched = OpenStudio::Model::ScheduleRuleset.new(model, hw_setpoint_c)
      # #AA revised to the below for purposes of use in a SetpointManagerScheduled
      sched = OpenStudio::Model::ScheduleConstant.new(model) # , hw_setpoint_c)
      sched.setValue(hw_setpoint_c)
      sched.setName('Heat Pump Heating Temperature Setpoint')
      # sched.defaultDaySchedule.setName('Heat Pump Heating Temperature Setpoint Default')
    end

    # Create offset schedules for intermediate loops
    sched_htg_intermed = OpenStudio::Model::ScheduleConstant.new(model) # , hw_setpoint_c)
    sched_htg_intermed.setValue(hw_setpoint_c + 2)
    sched_htg_intermed.setName('Intermediate Heating Loop Temperature Setpoint')

    sched_clg_intermed = OpenStudio::Model::ScheduleConstant.new(model) # , hw_setpoint_c)
    sched_clg_intermed.setValue(chw_setpoint_c - 2)
    sched_clg_intermed.setName('Intermediate Cooling Loop Temperature Setpoint')

    # Find all hot water loops in the model
    # boilers = []
    no_ht_pump_htg_coils = model.getCoilHeatingWaterToAirHeatPumpEquationFits.size
    no_ht_pump_clg_coils = model.getCoilCoolingWaterToAirHeatPumpEquationFits.size

    no_boilers = model.getBoilerHotWaters.size
    no_chillers = model.getChillerElectricEIRs.size

    if (no_ht_pump_htg_coils > 0) || (no_ht_pump_clg_coils > 0)
      runner.registerAsNotApplicable('Heat pumps already present in model--measure will not be applied.')
      return true
    end

    # measure not applied if neither a boiler or a chiller
    if (no_boilers == 0) && (no_chillers == 0)
      runner.registerAsNotApplicable('No boilers or chillers in model--measure will not be applied.')
      return true
    end

    no_evap_coolers = model.getEvaporativeCoolerIndirectResearchSpecials.size + model.getEvaporativeCoolerDirectResearchSpecials.size

    if no_evap_coolers > 0
      runner.registerAsNotApplicable('Evaporative coolers in model--measure will not be applied.')
      return true
    end

    no_baseboards = model.getZoneHVACBaseboardConvectiveElectrics.size

    if no_baseboards > 0
      runner.registerAsNotApplicable('Baseboard heaters in model--measure will not be applied.')
      return true
    end

    # Screen out PTAC systems
    if model.getAirLoopHVACs.empty?
      runner.registerAsNotApplicable('No air loops in model--measure will not be applied.')
      return true
    end

    # Screen out packaged single zone with gas boiler, district HVAC systems, and PVAV with hot water reheat
    model.getAirLoopHVACs.each do |air_loop_hvac|
      supply_comp = air_loop_hvac.supplyComponents
      # screen out district energy
      if air_loop_hvac_served_by_district_energy?(air_loop_hvac)
        runner.registerAsNotApplicable('HVAC system served by district energy-measure will not be applied.')
        return true
      elsif air_loop_hvac_unitary_system?(air_loop_hvac)
        supply_comp.each do |component|
          obj_type = component.iddObjectType.valueName.to_s
          case obj_type
          # screen out PSZ with hot water heating
          when 'OS_AirLoopHVAC_UnitarySystem', 'OS_AirLoopHVAC_UnitaryHeatPump_AirToAir', 'OS_AirLoopHVAC_UnitaryHeatPump_AirToAir_MultiSpeed', 'OS_AirLoopHVAC_UnitaryHeatCool_VAVChangeoverBypass'
            component = component.to_AirLoopHVACUnitarySystem.get
            if (air_loop_hvac.thermalZones.length == 1) && !vav_terminals?(air_loop_hvac) && component.coolingCoil.is_initialized
              clg_coil = component.coolingCoil.get
              if component.heatingCoil.is_initialized
                htg_coil = component.heatingCoil.get
                if htg_coil.to_CoilHeatingWater.is_initialized && (clg_coil.to_CoilCoolingDXSingleSpeed.is_initialized || clg_coil.to_CoilCoolingDXTwoSpeed.is_initialized)
                  runner.registerAsNotApplicable('Packaged single zone system with hot water heating--measure will not be applied.')
                  return true
                end
              end
            end
          end
        end
      # Screen out PSZ with hot water heating not modeled as unitary
      # TODO: this finds single speed coils only, 'A' || 'B' is 'A', and does not look at what heats
      elsif (air_loop_hvac.thermalZones.length == 1) && !vav_terminals?(air_loop_hvac) # identify single zone systems with no VAV terminals
        if supply_comp.map do |x|
          x.iddObjectType.valueName.to_s
        end.include?(('OS_Coil_Cooling_DX_SingleSpeed' || 'OS_Coil_Cooling_DX_TwoSpeed'))
          runner.registerAsNotApplicable('Packaged single zone system with hot water heating--measure will not be applied.')
          return true
        end
      # Screen out packaged VAV with hot water heating and hot water reheat
      # TODO: this finds two speed coils only, 'A' || 'B' is 'A'
      elsif vav_terminals?(air_loop_hvac)
        if supply_comp.map do |x|
          x.iddObjectType.valueName.to_s
        end.include?(('OS_Coil_Cooling_DX_TwoSpeed' || 'OS_Coil_Cooling_DX_SingleSpeed')) && hhw_reheat?(air_loop_hvac)
          runner.registerAsNotApplicable('Packaged VAV with hot water reheat system--measure will not be applied.')
          return true
        end
      end
    end

    problem = loop_problem(model, keep_setpoint)
    unless problem.nil?
      runner.registerError("Cannot replace the boilers and chillers: #{problem}.")
      return false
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

    # change to model.getBoilers....
    # runner.registerInfo("Start time of first loop: #{Time.now} ")

    # #AA added this to refactor 7/24

    # runner.registerInfo("end time of first loop: #{Time.now()} ")

    #### unitary systems consideration #####
    # if the model has unitary systems that are autosized without specifying the flow rate method during heating operation, running the 'autosizing' measure will crush with
    # the following error "Blank field not allowed for this coil type when cooling coil air flow rate is not AutoSized". To avoid this, if the flow rate method is blank, a default method
    # called "SupplyAirFlowRate" is assigned

    # runner.registerInfo("looping thru unitary systems: #{Time.now} ")
    model.getAirLoopHVACUnitarySystems.each do |unit|
      # OpenStudio 3.7+ returns a String here (older SDKs an optional); .get raised on every model with a
      # unitary system. Accept either shape; blank becomes '' so the branch below assigns a method.
      flowmethod_raw = unit.supplyAirFlowRateMethodDuringHeatingOperation
      flowmethod = if flowmethod_raw.respond_to?(:is_initialized)
                     flowmethod_raw.is_initialized ? flowmethod_raw.get.to_s : ''
                   else
                     flowmethod_raw.to_s
                   end
      # runner.registerInfo("flow method is #{flowmethod} ")
      if flowmethod == ''
        if model.version < OpenStudio::VersionString.new('3.7.0')
          unit.setSupplyAirFlowRateMethodDuringHeatingOperation('SupplyAirFlowRate')
          runner.registerInfo("SupplyAirFlowRateMethodDuringHeatingOperation reset to use 'SupplyAirFlowRate' method")
        else
          unit.autosizeSupplyAirFlowRateDuringHeatingOperation
          runner.registerInfo("SupplyAirFlowRateMethodDuringHeatingOperation reset to use 'Autosize' method")
        end


      end
    end

    # runner.registerInfo("end of looping thru unitary systems: #{Time.now} ")
    #------------------------------------------------

    # Sizing run to calculate boiler capacity if no autosized or hard sized capacities were found
    # #AA commented out to move later on after capacity calculated
    # if tot_blr_cap.zero?
    # # Run a sizing run to determine equipment capacities and flow rates
    standard = Standard.build('ComStock DOE Ref Pre-1980')
    if standard.model_run_sizing_run(model, "#{Dir.pwd}/replace_boiler_with_gthp_SR") == false
      runner.registerError('Sizing run for Hardsize model failed, cannot hard-size model.')
      puts('Sizing run for Hardsize model failed, cannot hard-size model.')
      puts("directory: #{Dir.pwd}")
      return false
    end

    # apply sizing values to what is still autosized (chillers and boilers when they are not hard-sized). A plain
    # model.applySizingValues also wrote EnergyPlus's design sizes over the baseline's hard-sized inputs: VAV minimum
    # flow fractions came back as anything from 1% to 45% instead of 30%, mostly lower, and zones went cold; on other
    # systems it cut DX coil capacities, CRAH fan flows and humidifier capacities.
    apply_sizing_values_to_autosized_fields(model)
    # end

    # # Hard size the equipment based on the sizing run if not already hardsized
    # unless model_already_hardsized
    # model.applySizingValues
    # end

    # Replace the boilers and chillers with heat pumps on a ground loop
    spec = upgrade_spec(model, runner,
                        hw_setpoint_c: hw_setpoint_c, chw_setpoint_c: chw_setpoint_c, hw_schedule: sched&.nameString,
                        intermediate_schedules: [sched_htg_intermed.nameString, sched_clg_intermed.nameString],
                        hp_des_cap_htg_w: hp_des_cap_htg * 1000, hp_des_cap_clg_w: hp_des_cap_clg * 1000)
    return false if spec.nil?

    chw_loops = model.getChillerElectricEIRs.map { |chiller| chiller.plantLoop.get }.uniq(&:handle)
    hw_loops = model.getBoilerHotWaters.map { |boiler| boiler.plantLoop.get }.uniq(&:handle)
    strand_other_equipment(model)
    return false unless apply_spec(model, runner, spec, 'replace the boilers and chillers with ground source heat pumps')

    runner.registerInfo('Ground Loop added.')
    runner.registerInfo('Condenser Loop added.')
    runner.registerInfo('Intermediate Condenser Loop added.')
    runner.registerInfo('Intermediate Cooling Condenser Loop added.')
    autosize_for_new_plant(model, chw_loops, hw_loops, hw_setpoint_c, !keep_setpoint && autosize_hc)

    # EnergyPlus 25.1 updates an EIR heating heat pump's source outlet with the wrong sign (fixed in 26.1); at the default
    # 2-8 plant iterations 9-51% of the condenser loop's heat went unbalanced, at 10-20 it closes within the pump heat
    convergence = model.getConvergenceLimits
    convergence.setMinimumSystemTimestep(1) # blank would mean the zone timestep and switch off HVAC sub-stepping
    convergence.setMaximumHVACIterations(20)
    convergence.setMinimumPlantIterations(10)
    convergence.setMaximumPlantIterations(20)

    # Register final condition
    # move down
    whs_ic = model.getBoilerHotWaters.size
    hp_ic =  model.getHeatPumpPlantLoopEIRHeatings.size

    # runner.registerInfo("main part of measure done  #{Time.now} ")

    runner.registerFinalCondition("The building finished with #{whs_ic} hot water boilers and " \
                                  "and #{hp_ic} heat pump water heater(s).")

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
                                     GROUND_TEMPERATURE_SOURCE)
    runner.registerInfo("Ground loads = #{ground_loads_ts}")
    if ground_loads_ts.is_initialized
      ground_loads = []
      vals = ground_loads_ts.get.values
      for i in 0..(vals.size - 1)
        ground_loads << vals[i]
      end
    end


    # TODO: without the series (ground_loads is nil then) this is a crash, not an error message
    # Calculate maximum load on ground loop
    ground_loads_abs = ground_loads.map(&:abs)
    max_ground_loop_load = ground_loads_abs.max

    # Convert to tons
    max_ground_loop_load_tons = tons_per_watt * max_ground_loop_load
    runner.registerInfo("max ground loop load tons: #{max_ground_loop_load_tons}")

    # source flow rate

    # #AA commenting this out for now, 9/14

    # for heatpump in heating_heatpumps
    # heatpump.setSourceSideReferenceFlowRate(source_side_mcs)
    # end

    # for heatpump in cooling_heatpumps
    # heatpump.setSourceSideReferenceFlowRate(source_side_mcs)
    # end


    # Make directory for GHEDesigner simulation
    # ghedesigner_run_dir = "C:/Users/mprapros/Desktop/ghedesigner"
    ghedesigner_run_dir = "#{Dir.pwd}/GHEDesigner"
    FileUtils.mkdir_p(ghedesigner_run_dir)

    # Make json input file for GHEDesigner
    borefield_defaults_json_path = "#{File.dirname(__FILE__)}/resources/borefield_defaults.json" # #AA updated for this run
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
    ghx_design_flow = model.getPlantLoopByName('Condenser Loop').get.maximumLoopFlowRate.get

    # add timeseries ground loads to json file
    borefield_defaults['loads'] = {}
    borefield_defaults['loads']['ground_loads'] = ground_loads
    ghe_in_path = "#{ghedesigner_run_dir}/ghedesigner_input.json"
    2.times do
      File.write(ghe_in_path, JSON.pretty_generate(borefield_defaults))
      runner.registerInfo('GHEDesigner input JSON file created.')
      runner.registerInfo("ghe in path: #{ghe_in_path}") # #AA added
      runner.registerInfo("ann env pd #{ann_env_pd}") # #AA added

      # Make system call to run GHEDesigner
      start_time = Time.new
      require 'open3'
      require 'etc'
      # TODO: remove conda activate andrew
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

    # Get some information from borefield inputs to set GHX param values
    pipe_thermal_conductivity_w_per_m_k = borefield_defaults['pipe']['conductivity']

    # Read GHEDesigner simulation summary file
    sim_summary = JSON.parse(File.read("#{ghedesigner_run_dir}/SimulationSummary.json"))
    ghe_sys = sim_summary['ghe_system']

    number_of_boreholes = ghe_sys['number_of_boreholes']
    runner.registerInfo("Number of boreholes = #{number_of_boreholes}")

    gfunc_data = CSV.read("#{ghedesigner_run_dir}/Gfunction.csv", headers: true)

    # Replace temperature source with a ground heat exchanger with properties based on GHEDesigner simulation
    ghx_name = default_names('Ground Heat Exchanger Vertical', model.getGroundHeatExchangerVerticals, 1).first
    spec = borefield_spec(GROUND_TEMPERATURE_SOURCE, ghx_name, ghe_sys, gfunc_data, pipe_thermal_conductivity_w_per_m_k)
    return false unless apply_spec(model, runner, spec, 'put the ground heat exchanger on the ground loop')

    ghx = model.getGroundHeatExchangerVerticalByName(ghx_name).get
    runner.registerInfo("Replaced temporary ground temperature source with vertical ground heat exchanger #{ghx}.")

    runner.registerInfo("end of ghx measure #{Time.now} ")

    true
  end
end


# register the measure to be used by the application
HVACHydronicGSHP.new.registerWithApplication
