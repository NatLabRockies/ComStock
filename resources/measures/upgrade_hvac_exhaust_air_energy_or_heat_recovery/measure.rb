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
require 'comstock-typical'

# start the measure
class HVACExhaustAirEnergyOrHeatRecovery < OpenStudio::Measure::ModelMeasure
  # human readable name
  def name
    return 'HVAC Exhaust Air Energy or Heat Recovery'
  end

  # human readable description
  def description
    return 'Adds a heat recovery system to all air loops.  Does not replace or update efficiencies for exisiting heat recovery systems. Excludes food service building types.'
  end

  # human readable description of modeling approach
  def modeler_description
    return "Heat/energy recovery added based on climate zone. Energy recovery added to ASHRAE 'humid' climates, heat recovery added to all others. Effectivness is based on Ventacity system. Additional fan static pressure is added as wheel power to capture impact of bypass."
  end

  # define the arguments that the user will input
  def arguments(model)
    args = OpenStudio::Measure::OSArgumentVector.new

    return args
  end

  # effectiveness at 100% air flow that the standards give an energy recovery wheel
  STANDARDS_WHEEL_EFFECTIVENESS = { sens_eff_heat: 0.7, lat_eff_heat: 0.6, sens_eff_cool: 0.75, lat_eff_cool: 0.6 }.freeze

  # design outdoor air flow rate of an air loop, used to size the wheel and to estimate wheel "fan" power
  # design OA via the standards helper: it honours the Maximum method (Title 24 zones) and divides air changes
  # per hour by 3600; the old hand sum always added per-area and per-person and divided air changes by 60
  # @return [Double] flow rate m3/s
  def design_outdoor_air_flow_m3_per_s(air_loop_hvac)
    air_loop_hvac.thermalZones.sum { |z| OpenstudioStandards::ThermalZone.thermal_zone_get_outdoor_airflow_rate(z) * z.multiplier }
  end

  # wheel power that accounts for the added static pressure of the wheel
  # fan efficiency ranges from 40-60% (Energy Modeling Guide for Very High Efficiency DOAS Final Report)
  # @return [Double] power W
  def wheel_power_w(oa_flow_m3_per_s, default_fan_efficiency = 0.55)
    (oa_flow_m3_per_s * 174.188 / default_fan_efficiency) + ((oa_flow_m3_per_s * 0.9 * 124.42) / default_fan_efficiency)
  end

  # HVAC creator spec that gives air loops an energy recovery wheel in their outdoor air
  # Real energy recovery units stop the wheel and open bypass dampers when recovery would not help (90.1 section 6.5.6.1),
  # which removes the wheel's added fan pressure; EnergyPlus charges Nominal Electric Power whenever the HX is available.
  # An EMS program keeps the HX available only when it would warm or cool the outdoor air toward its outlet setpoint.
  # @param model [OpenStudio::Model::Model]
  # @param air_loops [Array<OpenStudio::Model::AirLoopHVAC>] air loops with outdoor air and without energy recovery
  # @param climate_zone [String] ASHRAE climate zone
  # @param doas_type [String] 'ERV' for sensible and latent recovery, 'HRV' for sensible recovery alone
  # @param std [Standard] the standard that names the type of the wheels
  # @param deadband_c [Double] temperature margin before the wheel runs, deg C
  # @return [Hash] the spec
  def energy_recovery_spec(model, air_loops, climate_zone, doas_type, std, deadband_c = 0.5)
    spec = { schedules: [], air_system_info: [], retrofit_info: [], ems_info: [] }
    first_tag = model.getEnergyManagementSystemPrograms.size + 1
    air_loops.each_with_index do |air_loop_hvac, i|
      air_loop_name = air_loop_hvac.name.to_s
      hx_name = "#{air_loop_name} #{std.air_loop_hvac_energy_recovery_ventilator_type(air_loop_hvac, climate_zone)}"
      bypass_schedule_name = "#{hx_name} Bypass Control"
      spec[:schedules] << { name: bypass_schedule_name, value: 1.0, constant_object: true }

      # a system sized on all outdoor air bypasses the wheel only while economizing
      sizing_system = air_loop_hvac.sizingSystem
      bypass_type = sizing_system.allOutdoorAirinCooling && sizing_system.allOutdoorAirinHeating ? 'BypassWhenWithinEconomizerLimits' : 'BypassWhenOAFlowGreaterThanMinimum'
      spec[:air_system_info] << { existing: true, name: air_loop_name, oa_control: { economizer: { heat_recovery_bypass_ctrl_type: bypass_type } } }

      hx = heat_exchanger_spec(hx_name, doas_type, design_outdoor_air_flow_m3_per_s(air_loop_hvac)).merge(schedule_name: bypass_schedule_name)
      # setpoint manager OA pretreat, on the outlet of the wheel, to control it
      spm = { spm_type: 'OAPretreat', min_setpt_c: -99.0, max_setpt_c: 99.0, min_setpt_hr_kgpkg: 0.00001, max_setpt_hr_kgpkg: 1.0 }
      spec[:retrofit_info] << { operation: 'add_to', select: { what: 'air_loop', name: air_loop_name }, oa_components: [hx, spm] }

      spec[:ems_info] << bypass_control_spec("erv_bypass_#{first_tag + i}", air_loop_name, hx_name, bypass_schedule_name, deadband_c)
    end
    spec
  end

  # HVAC creator spec of an energy recovery wheel
  def heat_exchanger_spec(name, doas_type, oa_flow_m3_per_s)
    # rated effectiveness at 100% and 75% of the nominal air flow
    rated =
      case doas_type
      when 'ERV'
        { sens_eff_heat_100: 0.75, sens_eff_heat_75: 0.78, lat_eff_heat_100: 0.61, lat_eff_heat_75: 0.68,
          sens_eff_cool_100: 0.75, sens_eff_cool_75: 0.78, lat_eff_cool_100: 0.55, lat_eff_cool_75: 0.60 }
      when 'HRV'
        { sens_eff_heat_100: 0.84, sens_eff_heat_75: 0.86, lat_eff_heat_100: 0.0, lat_eff_heat_75: 0.0,
          sens_eff_cool_100: 0.83, sens_eff_cool_75: 0.84, lat_eff_cool_100: 0.0, lat_eff_cool_75: 0.0 }
      end

    # assumes 90% of airflow returned to the unit
    effectiveness = rated.transform_values { |value| value * 0.9 }
    # scale the values at 75% air flow so that the wheel performs as this measure has always had it: the values used to be set
    # on a wheel with the curves of the standards, which stayed divided by the standards' effectiveness at 100% air flow
    # TODO: the wheel should have the rated values at 75% air flow. EnergyPlus divides the air flow of a wheel by the part load ratio
    # of a cycling fan, so it also sees many times the nominal air flow, where the sensible effectiveness of the HRV for heating falls
    # to zero, which stops the wheel, and the effectiveness of the ERV for cooling rises above 1. eff_max_flow_frac: 1.0 prevents both
    STANDARDS_WHEEL_EFFECTIVENESS.each { |type, default| effectiveness[:"#{type}_75"] *= effectiveness[:"#{type}_100"] / default }

    spec = {
      obj_type: 'HeatExchangerAirToAirSensibleAndLatent',
      name: name,
      hx_type: 'Rotary', # rotary is used for fan power modulation when bypass is active. Only affects supply temp control with bypass.
      sa_temp_ctrl: true,
      economizer_lockout: true,
      frost_control_type: 'MinimumExhaustTemperature',
      threshold_temp_c: 1.66667, # 35F, from E+ recommendation
      initial_defrost_time_fraction: 0.167,
      defrost_time_increase_rate: 1.44,
      nom_elec_power_w: wheel_power_w(oa_flow_m3_per_s),
      **effectiveness
    }
    # size the wheel to the outdoor air it handles; autosizing used the supply air flow, about 4x larger
    spec[:nom_flow_m3s] = oa_flow_m3_per_s if oa_flow_m3_per_s > 0
    spec
  end

  # HVAC creator spec of the EMS program that stops the wheel of an air loop
  def bypass_control_spec(tag, air_loop_name, hx_name, schedule_name, deadband_c)
    {
      sensors: [
        { name: "#{tag}_toa", variable: 'System Node Temperature', key_node: { air_loop_name: air_loop_name, node: 'outdoor_air' } },
        { name: "#{tag}_tra", variable: 'System Node Temperature', key_node: { air_loop_name: air_loop_name, node: 'return_air' } },
        { name: "#{tag}_tsp", variable: 'System Node Setpoint Temperature', key_node: { component_name: hx_name } }
      ],
      actuators: [{ name: "#{tag}_avail", component_name: schedule_name, component_type: 'Schedule:Constant', control_type: 'Schedule Value' }],
      # heating: outdoor air below both the return air and the HX outlet setpoint; cooling: above both
      programs: [{ name: "#{tag}_program", body: <<~ERL }],
        IF (#{tag}_toa < (#{tag}_tra - #{deadband_c})) && (#{tag}_toa < (#{tag}_tsp - #{deadband_c}))
          SET #{tag}_avail = 1
        ELSEIF (#{tag}_toa > (#{tag}_tra + #{deadband_c})) && (#{tag}_toa > (#{tag}_tsp + #{deadband_c}))
          SET #{tag}_avail = 1
        ELSE
          SET #{tag}_avail = 0
        ENDIF
      ERL
      calling_managers: [{ name: 'ERV Bypass Control', calling_point: 'AfterPredictorAfterHVACManagers', program_names: ["#{tag}_program"] }]
    }
  end

  # define what happens when the measure is run
  def run(model, runner, user_arguments)
    super(model, runner, user_arguments)

    # use the built-in error checking
    if !runner.validateUserArguments(arguments(model), user_arguments)
      return false
    end

    # build standard to access methods
    template = 'ComStock 90.1-2019'
    std = Standard.build(template)

    # applicability
    building_types_to_exclude = [
      # 'Rtl',
      # 'Rt3',
      # 'RtS',
      'RFF',
      'RSD',
      # 'RetailStandalone',
      # 'RetailStripmall',
      'QuickServiceRestaurant',
      'FullServiceRestaurant'
    ]
    # space types, in the typical (all-level) vocabulary, whose zones get no energy recovery
    space_types_to_exclude = ['food preparation', 'dining']

    # check building-type applicability
    building_types_to_exclude = building_types_to_exclude.map(&:downcase)
    model_building_type = nil
    if model.getBuilding.standardsBuildingType.is_initialized
      model_building_type = model.getBuilding.standardsBuildingType.get
    else
      runner.registerError('Building type not found.')
      return true
    end
    if building_types_to_exclude.include?(model_building_type.downcase)
      runner.registerAsNotApplicable("Building type '#{model_building_type}' is not applicable to this measure.")
      return true
    end

    # check
    applicable_air_loops = []
    no_oa_air_loops = 0
    na_space_type_air_loops = 0
    hx_initial = 0
    run_sizing = false
    model.getAirLoopHVACs.each do |air_loop_hvac|
      # check for outdoor air
      oa_sys = air_loop_hvac.airLoopHVACOutdoorAirSystem
      no_oa_air_loops += 1 unless oa_sys.is_initialized
      next unless oa_sys.is_initialized
      # skip data center CRAC/CRAH loops: recirculating units with little outdoor air, counted as inapplicable
      if air_loop_hvac.name.to_s.match?(/\b(CRAC|CRAH)\b/i) || air_loop_hvac.thermalZones.any? { |z| OpenstudioStandards::HVAC.respond_to?(:thermal_zone_data_center?) && OpenstudioStandards::HVAC.thermal_zone_data_center?(z) }
        na_space_type_air_loops += 1
        next
      end

      # check to see if HX already exists
      has_hx = OpenstudioStandards::HVAC.air_loop_hvac_energy_recovery?(air_loop_hvac)
      hx_initial += 1 if has_hx
      # check to see if airloop includes only non applicable thermal zones
      airloop_applicable_thermal_zones = []
      air_loop_hvac.thermalZones.each do |thermal_zone|
        unless OpenstudioStandards::SpaceType.thermal_zone_serves_space_types?(thermal_zone, space_types_to_exclude)
          airloop_applicable_thermal_zones << thermal_zone
        end
      end
      (na_space_type_air_loops += 1) if airloop_applicable_thermal_zones.empty?
      next if airloop_applicable_thermal_zones.empty?
      # skip airloop if HX already exists
      next if has_hx

      # skip if evaporative cooling
      evap = false
      air_loop_hvac.supplyComponents.each do |comp|
        next unless comp.to_EvaporativeCoolerDirectResearchSpecial.is_initialized || comp.to_EvaporativeCoolerIndirectResearchSpecial.is_initialized

        evap = true
      end
      next if evap == true

      # add airloop to applicable list
      applicable_air_loops << air_loop_hvac
      # run sizing if any airloop does not have sizing data
      next if run_sizing

      oa_sys = oa_sys.get
      oa_controller = oa_sys.getControllerOutdoorAir
      unless oa_controller.maximumOutdoorAirFlowRate.is_initialized && oa_controller.autosizedMaximumOutdoorAirFlowRate.is_initialized
        run_sizing = true
        puts 'Performing sizing run....'
      end
    end

    # report initial condition of model
    runner.registerInitialCondition("The model started with #{model.getAirLoopHVACs.size} air loops, of which #{no_oa_air_loops} have no outdoor air, #{na_space_type_air_loops} have no applicable space types, and #{hx_initial} already have heat exchangers. #{applicable_air_loops.size} air loop(s) are applicable for adding an ERV/HRV.")

    if applicable_air_loops.empty?
      runner.registerAsNotApplicable('Model contains no air loops that have outdoor already but do not already contain a heat exchanger.')
      return true
    end

    if run_sizing
      runner.registerInfo('Air loop outdoor air flow rates not sized. Running sizing run.')
      if std.model_run_sizing_run(model, "#{Dir.pwd}/SizingRun") == false
        runner.registerError('Sizing run failed. See errors in sizing run directory or this measure')
        return false
      end
    end

    # get climate full string and classification (i.e. "5A")
    climate_zone = OpenstudioStandards::Weather.model_get_climate_zone(model)
    climate_zone_classification = climate_zone.split('-')[-1]

    # energy recovery in humid climates, heat recovery in all others
    doas_type = ['1A', '2A', '3A', '4A', '5A', '6A', '7', '7A', '8', '8A'].include?(climate_zone_classification) ? 'ERV' : 'HRV'

    # totals to report
    oa_flows_m3_per_s = applicable_air_loops.map { |air_loop_hvac| design_outdoor_air_flow_m3_per_s(air_loop_hvac) }
    hx_added = applicable_air_loops.size
    hx_cfm_added = oa_flows_m3_per_s.sum { |flow| OpenStudio.convert(flow, 'm^3/s', 'cfm').get }
    fan_power_added = oa_flows_m3_per_s.sum { |flow| wheel_power_w(flow) }

    # apply ERVs to applicable air loops in model
    begin
      # strict, so that a part of the spec that would have no effect is an error too. No trial build in a copy of the model: a measure
      # that fails stops the workflow, so the model need not be kept as it was
      OpenstudioStandards::HVAC.apply_hvac(model, energy_recovery_spec(model, applicable_air_loops, climate_zone, doas_type, std), strict: true, trial: false)
    rescue ArgumentError => e
      runner.registerError("Could not add energy recovery: #{e.message}")
      return false
    end

    # report final condition of model
    runner.registerValue('hvac_number_of_loops_affected', hx_added)
    runner.registerFinalCondition("Added #{hx_added} heat exchangers to air loops with #{hx_cfm_added.round(1)} total cfm and #{fan_power_added.round} watts added as rotary wheel power to account for added static pressure. The ASHRAE climate zone of the model is #{climate_zone_classification}, so an #{doas_type} is the recovery type added to applicable air loops.")

    return true
  end
end

# register the measure to be used by the application
HVACExhaustAirEnergyOrHeatRecovery.new.registerWithApplication
