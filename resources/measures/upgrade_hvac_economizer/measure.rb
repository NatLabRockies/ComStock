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
class HVACEconomizer < OpenStudio::Measure::ModelMeasure
  # human readable name
  def name
    # Measure name should be the title case of the class name.
    return 'HVACEconomizer'
  end

  # human readable description
  def description
    return 'This measure enables air-side economizing in an air system if not already present.'
  end

  # human readable description of modeling approach
  def modeler_description
    return 'This measure enables dry-bulb or enthalpy-based air-side economizing depending on climate zone in the controller outdoor air object.'
  end

  # define the arguments that the user will input
  def arguments(model)
    args = OpenStudio::Measure::OSArgumentVector.new

    return args
  end

  # check if air loop is evaporative cooler
  def air_loop_hvac_include_evaporative_cooler?(air_loop_hvac)
    air_loop_hvac.supplyComponents.each do |comp|
      return true if comp.to_EvaporativeCoolerDirectResearchSpecial.is_initialized
      return true if comp.to_EvaporativeCoolerIndirectResearchSpecial.is_initialized
    end
    false
  end

  # The cooling coil that shows whether there is a cooling load on the air loop, on its own or in a unit
  #
  # @return [OpenStudio::Model::ModelObject, nil] the coil, the last one in air flow direction when there are several
  def main_cooling_coil(air_loop_hvac)
    # TODO: with several cooling coils only the last one counts, so the economizer is held closed while another one cools
    clg_coil = nil
    air_loop_hvac.supplyComponents.each do |component|
      case component.iddObjectType.valueName.to_s
      when 'OS_Coil_Cooling_DX_SingleSpeed', 'OS_Coil_Cooling_DX_TwoSpeed', 'OS_Coil_Cooling_DX_MultiSpeed', 'OS_Coil_Cooling_DX_VariableSpeed',
           'OS_Coil_Cooling_Water', 'OS_Coil_Cooling_WaterToAirHeatPumpEquationFit'
        clg_coil = component
      when 'OS_AirLoopHVAC_UnitarySystem'
        unit_coil = component.to_AirLoopHVACUnitarySystem.get.coolingCoil
        clg_coil = unit_coil.get if unit_coil.is_initialized
      when 'OS_AirLoopHVAC_UnitaryHeatPump_AirToAir'
        clg_coil = component.to_AirLoopHVACUnitaryHeatPumpAirToAir.get.coolingCoil
      when 'OS_AirLoopHVAC_UnitaryHeatPump_AirToAir_MultiSpeed'
        clg_coil = component.to_AirLoopHVACUnitaryHeatPumpAirToAirMultiSpeed.get.coolingCoil
      when 'OS_AirLoopHVAC_UnitaryHeatCool_VAVChangeoverBypass'
        clg_coil = component.to_AirLoopHVACUnitaryHeatCoolVAVChangeoverBypass.get.coolingCoil
      end
    end
    clg_coil
  end

  # Why #main_cooling_coil finds no coil on an air loop that has one
  def cooling_coil_problem(air_loop_hvac)
    coils = cooling_coils(air_loop_hvac)
    supply = air_loop_hvac.supplyComponents.map { |component| component.handle.to_s }
    on_supply_side = coils.select do |coil|
      unit = coil.to_HVACComponent.get.containingHVACComponent
      supply.include?(coil.handle.to_s) || (unit.is_initialized && supply.include?(unit.get.handle.to_s))
    end
    return 'its only cooling coils are in the air terminals of its zones, and this measure reads one on the supply side of the air loop' if on_supply_side.empty?

    "this measure does not know the type of its cooling coil #{on_supply_side.map { |coil| "#{coil.name} (#{coil.iddObjectType.valueDescription})" }.join(', ')}"
  end

  # the cooling coils of an air loop, of any type, those in units and air terminals too
  def cooling_coils(air_loop_hvac)
    OpenstudioStandards::HVAC.select_hvac(air_loop_hvac.model, what: 'component', role: 'cooling_coil', of: { what: 'air_loop', name: air_loop_hvac.name.get })
  end

  # check if air loop has a cooling coil of any type, including one #main_cooling_coil does not know
  def air_loop_hvac_cooling?(air_loop_hvac)
    !main_cooling_coil(air_loop_hvac).nil? || cooling_coils(air_loop_hvac).any?
  end

  # The high limits the standard has for a type of economizer, in IP units: dry bulb, enthalpy, dewpoint.
  # The standard reads the type from an air loop and also changes that air loop, so it is given one of its own.
  def economizer_limits(std, economizer_type, climate_zone)
    model = OpenStudio::Model::Model.new
    oa_control = OpenStudio::Model::ControllerOutdoorAir.new(model)
    oa_control.setEconomizerControlType(economizer_type)
    air_loop_hvac = OpenStudio::Model::AirLoopHVAC.new(model)
    OpenStudio::Model::AirLoopHVACOutdoorAirSystem.new(model, oa_control).addToNode(air_loop_hvac.supplyInletNode)
    std.air_loop_hvac_economizer_limits(air_loop_hvac, climate_zone)
  end

  # The economizer control the climate zone calls for
  #
  # @return [Hash] the economizer part of an oa_control spec
  def economizer_control(std, economizer_type, climate_zone)
    # the economizer has no low limit, and is integrated
    control = { type: economizer_type, reset_min_db: true, lockout_type: 'LockoutWithHeating' }

    # limits of each control type
    case economizer_type
    when 'FixedDryBulb'
      control[:max_db_c] = OpenStudio.convert(economizer_limits(std, economizer_type, climate_zone)[0], 'F', 'C').get
    when 'FixedEnthalpy'
      control[:max_enth_j_per_kg] = OpenStudio.convert(economizer_limits(std, economizer_type, climate_zone)[1], 'Btu/lb', 'J/kg').get
    when 'FixedDewPointAndDryBulb'
      control[:max_db_c] = OpenStudio.convert(75.0, 'F', 'C').get
      control[:max_dewpoint_c] = OpenStudio.convert(55.0, 'F', 'C').get
    when 'DifferentialEnthalpy', 'DifferentialDryBulb'
      # The standard gives no fixed limits for these types, so without this the controller kept whatever limits the
      # baseline left on it: the OpenStudio default of 28C, or on older hydronic VAV systems the 12.8C (55F) supply
      # air temperature that models a non-integrated economizer, which shut the new economizer off above 55F.
      # 90.1-2019 Table 6.5.1.1.3: differential enthalpy pairs with a 75F fixed dry-bulb limit; differential dry
      # bulb uses the return air temperature alone.
      control[:reset_max_enthalpy] = true
      control[:reset_max_dewpoint] = true
      if economizer_type == 'DifferentialEnthalpy'
        control[:max_db_c] = OpenStudio.convert(75.0, 'F', 'C').get
      else
        control[:reset_max_db] = true
      end
    end
    control
  end

  # The EMS objects that let an air loop economize only when it is cooling
  #
  # @return [Hash, nil] an ems_info entry of the spec; nil when the air loop lacks something it needs, which is an error
  def economizer_override(air_loop_hvac, runner)
    oa_controller = air_loop_hvac.airLoopHVACOutdoorAirSystem.get.getControllerOutdoorAir

    # get minimum outdoor air flow rate
    # if the measure is applied on an autosized model, then this part will result in incorrect EMS application.
    min_oa_flow_m_3_per_sec = 0
    if oa_controller.autosizedMinimumOutdoorAirFlowRate.is_initialized
      min_oa_flow_m_3_per_sec = oa_controller.autosizedMinimumOutdoorAirFlowRate.get
    elsif oa_controller.minimumOutdoorAirFlowRate.is_initialized
      min_oa_flow_m_3_per_sec = oa_controller.minimumOutdoorAirFlowRate.get
    else
      runner.registerWarning("cannot get minimum outdoor air flow rate from #{oa_controller.name}. make sure to hardsize the model in order to get the correct sizing information.")
    end
    min_oa_flow_kg_per_sec = min_oa_flow_m_3_per_sec * 1.196621537 # TODO: is temperature dependency not considered for air density?
    runner.registerInfo("#{oa_controller.name}: minimum outdoor air flow rate extracted from the model = #{min_oa_flow_m_3_per_sec} m3/sec")
    runner.registerInfo("#{oa_controller.name}: minimum outdoor air flow rate extracted from the model = #{min_oa_flow_kg_per_sec} kg/sec")

    # nighttime variability ventilation schedule
    min_oa_flow_sch = oa_controller.minimumOutdoorAirSchedule
    if min_oa_flow_sch.empty?
      runner.registerError("cannot get minimum outdoor air schedule from #{oa_controller.name}")
      return nil
    end

    # used to determine if there is a cooling load on the air loop
    clg_coil = main_cooling_coil(air_loop_hvac)
    if clg_coil.nil?
      runner.registerError("cannot read the cooling load of air loop #{air_loop_hvac.name}: #{cooling_coil_problem(air_loop_hvac)}")
      return nil
    end

    air_loop_name = air_loop_hvac.name.get
    ems_name = OpenstudioStandards::HVAC.ems_friendly_name(air_loop_name)
    sensors = [
      # cooling load
      { name: "sens_zn_clg_rate_#{ems_name}", variable: 'Cooling Coil Total Cooling Rate', keyname: clg_coil.name.get },
      # outdoor air the ventilation asks for
      { name: "sens_min_oa_flow_#{ems_name}", variable: 'Air System Outdoor Air Mechanical Ventilation Requested Mass Flow Rate', keyname: air_loop_name },
      { name: "sens_econ_status_#{ems_name}", variable: 'Air System Outdoor Air Economizer Status', keyname: air_loop_name },
      { name: "sens_nighttimevar_#{ems_name}", variable: 'Schedule Value', keyname: min_oa_flow_sch.get.name.get },
      # the zone exhaust the outdoor air has to make up: supply minus return flow, the same quantity EnergyPlus uses as
      # its own outdoor air floor (Controller:OutdoorAir exhaust flow), which an EMS override bypasses
      { name: "sens_sup_flow_#{ems_name}", variable: 'System Node Mass Flow Rate', keyname: air_loop_hvac.supplyOutletNode.name.get },
      { name: "sens_ret_flow_#{ems_name}", variable: 'System Node Mass Flow Rate', keyname: air_loop_hvac.demandOutletNode.name.get }
    ]

    # fixed-damper (ProportionalMinimum) loops take in the baseline damper's share of the current airflow, so at part
    # flow the minimum the override holds is that share of the mixed air flow, as EnergyPlus computes it for the
    # baseline; holding the full design minimum instead raised outdoor air at part flow, mostly in heating hours
    des_sup_flow_m_3_per_sec = 0.0
    if air_loop_hvac.designSupplyAirFlowRate.is_initialized
      des_sup_flow_m_3_per_sec = air_loop_hvac.designSupplyAirFlowRate.get
    elsif air_loop_hvac.autosizedDesignSupplyAirFlowRate.is_initialized
      des_sup_flow_m_3_per_sec = air_loop_hvac.autosizedDesignSupplyAirFlowRate.get
    end
    # TODO: with a design supply air flow but no minimum outdoor air flow (warned about above) the share is 0, and the
    # override holds no more than the ventilation request and the zone exhaust
    if (oa_controller.getMinimumLimitType == 'ProportionalMinimum') && (des_sup_flow_m_3_per_sec > 0)
      sensors << { name: "sens_mix_flow_#{ems_name}", variable: 'Air System Mixed Air Mass Flow Rate', keyname: air_loop_name }
      base_min_expr = "#{format('%.6f', min_oa_flow_m_3_per_sec / des_sup_flow_m_3_per_sec)} * sens_mix_flow_#{ems_name}"
    else
      base_min_expr = "min_oa_mass_#{ems_name}"
    end

    {
      sensors: sensors,
      # controller minimum outdoor air as EnergyPlus converts it (volume x standard density at the site elevation)
      internal_vars: [{ name: "min_oa_mass_#{ems_name}", data_type: 'Outdoor Air Controller Minimum Mass Flow Rate', key_name: oa_controller.name.get }],
      # for debugging: 0 = ems not actuated | 1 = ems actuated (i.e., forced to minimum)
      global_vars: ["dummy_debugging_#{ems_name}"],
      actuators: [{ name: "act_oa_flow_#{ems_name}", component_name: oa_controller.name.get, component_type: 'Outdoor Air Controller', control_type: 'Air Mass Flow Rate' }],
      programs: [{ name: "#{ems_name}_program", body: override_program(ems_name, base_min_expr) }],
      calling_managers: [{ name: "#{ems_name}_Programs_At_Beginning_Of_Timestep", calling_point: 'InsideHVACSystemIterationLoop', program_names: ["#{ems_name}_program"] }]
    }
  end

  # reset OA to min OA
  # economizer only when (1) economizing is favorable and (2) cooling load is present
  # when not economizing, if controlleroutdoorair min OA is higher than requested OA, then use controlleroutdoorair min OA
  # when not economizing, actuate to min OA only when nighttime var sch is non-zero
  # the cooling coil is the cooling-load reference on every loop. Loops with zone exhaust fans used to test
  # "fan_0 || fan_1 || ...", but Erl's || is true only for operands equal to exactly 1, so with two or more
  # exhaust fans the reference was always 0 and the override held the minimum even while the coil was cooling.
  # the held minimum never drops below the zone exhaust flow, which keeps the air loop in mass balance.
  # the held minimum is the baseline's: the controller minimum (fixed) or its share of the mixed air flow
  # (proportional), or the ventilation request where that is larger, times the minimum outdoor air schedule.
  def override_program(ems_name, base_min_expr)
    <<~PROGRAM
      SET act_oa_flow_#{ems_name} = act_oa_flow_#{ems_name}
      SET sens_load_ref = sens_zn_clg_rate_#{ems_name}
      SET sens_min_oa_rate = sens_min_oa_flow_#{ems_name}
      SET sens_econ_status = sens_econ_status_#{ems_name}
      SET sens_nighttimevar = sens_nighttimevar_#{ems_name}
      SET exh_flow = sens_sup_flow_#{ems_name} - sens_ret_flow_#{ems_name}
      SET dummy_debugging_#{ems_name} = dummy_debugging_#{ems_name}
      IF ((sens_econ_status > 0) && (sens_load_ref <= 0))
      SET oa_min = #{base_min_expr}
      IF sens_min_oa_rate > oa_min
      SET oa_min = sens_min_oa_rate
      ENDIF
      SET oa_min = oa_min * sens_nighttimevar
      SET act_oa_flow_#{ems_name} = @Max oa_min exh_flow
      SET dummy_debugging_#{ems_name} = sens_nighttimevar
      ELSE
      SET act_oa_flow_#{ems_name} = Null
      SET dummy_debugging_#{ems_name} = 0
      ENDIF
    PROGRAM
  end

  # The HVAC creator spec that adds the economizers. See OpenstudioStandards::HVAC.apply_hvac, and docs/HVACCreator.md of
  # comstock-typical, for what it can hold. This only reads the model.
  #
  # @return [Hash, nil] the spec; nil after an error
  def upgrade_spec(air_loops, economizer, runner)
    # without an economizer there is nothing to override
    overrides = economizer[:type] == 'NoEconomizer' ? [] : air_loops.map { |air_loop_hvac| economizer_override(air_loop_hvac, runner) }
    return nil if overrides.any?(&:nil?)

    {
      air_system_info: [
        { existing: true, select: { what: 'air_loop', name: air_loops.map { |air_loop_hvac| air_loop_hvac.name.get } }, oa_control: { economizer: economizer } }
      ],
      ems_info: overrides
    }
  end

  # define what happens when the measure is run
  def run(model, runner, user_arguments)
    super(model, runner, user_arguments)

    # ----------------------------------------------------
    # puts("### use the built-in error checking ")
    # ----------------------------------------------------
    if !runner.validateUserArguments(arguments(model), user_arguments)
      return false
    end

    # ----------------------------------------------------
    # puts("### applicability")
    # ----------------------------------------------------
    # check applicability
    no_outdoor_air_loops = 0
    doas_loops = 0
    existing_economizer_loops = 0
    selected_air_loops = []
    model.getAirLoopHVACs.each do |air_loop_hvac|
      oa_system = air_loop_hvac.airLoopHVACOutdoorAirSystem
      if oa_system.is_initialized
        oa_system = oa_system.get
      else
        no_outdoor_air_loops += 1
        runner.registerInfo("Air loop #{air_loop_hvac.name} does not have outdoor air and cannot economize.")
        next
      end

      sizing_system = air_loop_hvac.sizingSystem
      type_of_load = sizing_system.typeofLoadtoSizeOn
      if type_of_load == 'VentilationRequirement'
        doas_loops += 1
        runner.registerInfo("Air loop #{air_loop_hvac.name} is a DOAS system and cannot economize.")
        next
      end

      if air_loop_hvac_include_evaporative_cooler?(air_loop_hvac)
        runner.registerInfo("Air loop #{air_loop_hvac.name} is a evaporative cooler and cannot economize.")
        next
      end
      # skip data center CRAC/CRAH loops: the typical builders already decide their economizer by climate zone
      if air_loop_hvac.name.to_s.match?(/\b(CRAC|CRAH)\b/i) || air_loop_hvac.thermalZones.any? { |z| OpenstudioStandards::HVAC.respond_to?(:thermal_zone_data_center?) && OpenstudioStandards::HVAC.thermal_zone_data_center?(z) }
        runner.registerInfo("Air loop #{air_loop_hvac.name} is a data center CRAC/CRAH; its economizer was decided by the baseline and is left alone.")
        next
      end

      oa_controller = oa_system.getControllerOutdoorAir
      economizer_type = oa_controller.getEconomizerControlType
      if economizer_type == 'NoEconomizer' && !air_loop_hvac_cooling?(air_loop_hvac)
        runner.registerInfo("Air loop #{air_loop_hvac.name} has no cooling coil and cannot economize.")
        next
      end
      if economizer_type == 'NoEconomizer'
        runner.registerInfo("Air loop #{air_loop_hvac.name} does not have an existing economizer.  This measure will add an economizer.")
        selected_air_loops << air_loop_hvac
      else
        existing_economizer_loops += 1
        runner.registerInfo("Air loop #{air_loop_hvac.name} has an existing #{economizer_type} economizer.")
      end
    end
    if selected_air_loops.empty?
      runner.registerAsNotApplicable('Model contains no air loops eligible for adding an outdoor air economizer.')
      return true
    end

    # ----------------------------------------------------
    # puts("### initialization")
    # ----------------------------------------------------
    runner.registerInitialCondition("Out of #{model.getAirLoopHVACs.size} air loops, #{no_outdoor_air_loops} do not have outdoor air, #{doas_loops} are DOAS systems, and #{existing_economizer_loops} have existing economizers, leaving #{selected_air_loops.size} eligible for an economizer.")

    # ----------------------------------------------------
    # puts("### implement economizers")
    # ----------------------------------------------------
    # build standard to access methods
    template = 'ComStock 90.1-2019'
    std = Standard.build(template)

    # get climate zone
    climate_zone = OpenstudioStandards::Weather.model_get_climate_zone(model)
    runner.registerInfo("initial read of climate zone = #{climate_zone}")
    if climate_zone.empty?
      runner.registerError('Unable to determine climate zone for model. Cannot apply economizer without climate zone information.')
      return false
    end

    # check climate zone name validity
    # this happens to example model but maybe not during ComStock model creation?
    substring_count = climate_zone.scan(/ASHRAE 169-2013-/).length
    if substring_count > 1
      runner.registerInfo("climate zone name includes repeated substring of 'ASHRAE 169-2013-'")
      climate_zone = climate_zone.sub(/ASHRAE 169-2013-/, '')
      runner.registerInfo("revised climate zone name = #{climate_zone}")
    end

    # determine economizer type
    economizer_type = std.model_economizer_type(model, climate_zone)
    runner.registerInfo("economizer type for the climate zone = #{economizer_type}")

    # an economizer on each air loop, and EMS for economizing only when cooling
    spec = upgrade_spec(selected_air_loops, economizer_control(std, economizer_type, climate_zone), runner)
    return false if spec.nil?

    # strict, so that a part of the spec that would have no effect is an error too. No trial build in a copy of the model: a measure
    # that fails stops the workflow, so the model need not be kept as it was
    begin
      OpenstudioStandards::HVAC.apply_hvac(model, spec, strict: true, trial: false)
    rescue ArgumentError => e
      runner.registerError("Could not add economizers: #{e.message}")
      return false
    end

    # ----------------------------------------------------
    # puts("### report final condition")
    # ----------------------------------------------------
    # report final condition of model
    runner.registerFinalCondition("Added #{selected_air_loops.size} to the model.")

    return true
  end
end

# register the measure to be used by the application
HVACEconomizer.new.registerWithApplication
